#!/usr/bin/env bash
# =============================================================================
# Cluster backup job — pool-scoped vzdump/PBS schedule
#
# Why bash and not Terraform: a backup job is a cluster-level Proxmox object
# (/cluster/backup), and the bpg provider exposes no resource for it. The
# project already owns cluster-level config in bash (API user/role, node DNS,
# purge), so this sits with those rather than behind a null_resource shelling
# out from Terraform.
#
# Terraform owns the POOL OBJECT (terraform/pool.tf); this file owns both the
# MEMBERSHIP (ensurePoolMembership) and the SCHEDULE (configureBackupJob).
# Idempotent: the job is identified by a marker in its comment, so re-running
# updates in place instead of duplicating.
#
# Reads from bootstrap.yml:
#   resource_pool                       (fallback pool when pve_backup.pools is unset)
#   pve_backup.enabled | .storage | .schedule | .mode
#   pve_backup.pools[]                  (one managed job per pool; PVE jobs are single-pool)
#   pve_backup.retention.keep_daily | .keep_weekly | .keep_monthly | .keep_last
#
# A PVE backup job targets exactly ONE pool, so backing up several pools means
# several jobs. Each managed job carries BACKUP_JOB_MARKER in its comment and is
# matched back to its pool by the job's own `pool` field, so jobs are found,
# updated and torn down per pool without duplication. Dropping a pool from the
# list removes its job on the next run.
# =============================================================================

BACKUP_JOB_MARKER="managed-by:proxmox-lab"

# Emit "id<TAB>pool" for every backup job carrying our marker. Matches on the
# marker only, never on schedule or storage — those are what the user may tune.
function _managedBackupJobs() {
  local host="$1"
  sshRun "$REMOTE_USER" "$host" \
    "pvesh get /cluster/backup --output-format json 2>/dev/null" 2>/dev/null \
    | python3 -c "
import sys, json
try:    jobs = json.load(sys.stdin)
except Exception: sys.exit(0)
for j in jobs:
    if '${BACKUP_JOB_MARKER}' in (j.get('comment') or ''):
        print('%s\t%s' % (j.get('id',''), j.get('pool') or ''))
" 2>/dev/null
}

# Add every guest this project deployed to the resource pool.
#
# Membership is applied here rather than via the provider's pool_id, which is
# unusable on cloned guests: the provider sets the pool during the clone and
# then PUTs it again, so Proxmox returns "already a pool member" (HTTP 500) and
# the resource errors after the guest exists — leaving a VM that is in the pool
# but missing from Terraform state.
#
# Idempotent: only VMIDs that are not already members are added, so re-running
# a deploy is a no-op. --allow-move is NOT passed, so a guest deliberately
# placed in another pool is left alone and reported instead of being hijacked.
function ensurePoolMembership() {
  local host="${1:-$PROXMOX_HOST}"
  local pool
  pool=$(yq -r '.resource_pool // ""' "$SCRIPT_DIR/bootstrap.yml" 2>/dev/null)
  [ -z "$pool" ] && return 0

  # Everything this project deploys, per lib/constants.sh.
  local candidates="${VMID_NOMAD_START}-${VMID_NOMAD_END} ${VMID_DNS_START}-${VMID_DNS_END} ${VMID_KASM}"
  local want=""
  local range
  for range in $candidates; do
    if [[ "$range" == *-* ]]; then
      local lo="${range%-*}" hi="${range#*-}" i
      for ((i=lo; i<=hi; i++)); do want="$want $i"; done
    else
      want="$want $range"
    fi
  done

  local existing_json
  existing_json=$(sshRun "$REMOTE_USER" "$host" \
    "pvesh get /cluster/resources --type vm --output-format json 2>/dev/null" 2>/dev/null)
  [ -z "$existing_json" ] && { warn "Could not read cluster resources — skipping pool membership"; return 0; }

  local to_add=() elsewhere=() vmid
  for vmid in $want; do
    local state
    state=$(printf '%s' "$existing_json" | python3 -c "
import sys, json
try:    rs = json.load(sys.stdin)
except Exception: sys.exit(0)
for r in rs:
    if r.get('vmid') == $vmid:
        print(r.get('pool') or 'none'); break
" 2>/dev/null)
    case "$state" in
      "")      : ;;                       # guest does not exist — nothing to do
      none)    to_add+=("$vmid") ;;
      "$pool") : ;;                       # already correct
      *)       elsewhere+=("$vmid:$state") ;;
    esac
  done

  if [ ${#elsewhere[@]} -gt 0 ]; then
    warn "Not moving guests already in another pool: ${elsewhere[*]}"
  fi
  if [ ${#to_add[@]} -eq 0 ]; then
    info "  Pool '$pool': membership already correct"
    return 0
  fi

  local csv; csv=$(IFS=,; echo "${to_add[*]}")
  doing "Adding to pool '$pool': $csv"
  sshRun "$REMOTE_USER" "$host" "pvesh set /pools/$pool --vms $csv" >/dev/null 2>&1 \
    && success "Pool membership updated" \
    || { error "Failed adding $csv to pool $pool"; return 1; }
  return 0
}

function configureBackupJob() {
  local host="${1:-$PROXMOX_HOST}"

  if ! command -v yq >/dev/null 2>&1; then
    warn "yq not found — skipping backup job configuration"
    return 0
  fi

  local enabled storage schedule mode
  enabled=$(yq -r '.pve_backup.enabled // false' "$SCRIPT_DIR/bootstrap.yml" 2>/dev/null)
  storage=$(yq -r '.pve_backup.storage // ""' "$SCRIPT_DIR/bootstrap.yml" 2>/dev/null)
  schedule=$(yq -r '.pve_backup.schedule // "03:00"' "$SCRIPT_DIR/bootstrap.yml" 2>/dev/null)
  mode=$(yq -r '.pve_backup.mode // "snapshot"' "$SCRIPT_DIR/bootstrap.yml" 2>/dev/null)

  # Desired pools: the explicit pve_backup.pools list, else fall back to the
  # single resource_pool (the historical one-pool behaviour).
  local -a pools=()
  local p
  while IFS= read -r p; do
    [ -n "$p" ] && [ "$p" != "null" ] && pools+=("$p")
  done < <(yq -r '.pve_backup.pools // [] | .[]' "$SCRIPT_DIR/bootstrap.yml" 2>/dev/null)
  if [ ${#pools[@]} -eq 0 ]; then
    local rp; rp=$(yq -r '.resource_pool // ""' "$SCRIPT_DIR/bootstrap.yml" 2>/dev/null)
    [ -n "$rp" ] && [ "$rp" != "null" ] && pools+=("$rp")
  fi

  # Snapshot the jobs we currently own, as "id<TAB>pool" lines.
  local managed; managed=$(_managedBackupJobs "$host")

  # Disabled — tear down EVERY managed job so flipping enabled:false actually
  # stops backups instead of orphaning them.
  if [ "$enabled" != "true" ]; then
    if [ -n "$managed" ]; then
      doing "pve_backup disabled — removing managed backup jobs..."
      local id jp
      while IFS=$'\t' read -r id jp; do
        [ -z "$id" ] && continue
        sshRun "$REMOTE_USER" "$host" "pvesh delete /cluster/backup/$id" >/dev/null 2>&1 \
          && success "Removed backup job (pool '${jp:-?}')" \
          || warn "Could not remove backup job $id"
      done <<< "$managed"
    fi
    return 0
  fi

  if [ ${#pools[@]} -eq 0 ]; then
    error "pve_backup.enabled is true but no pools given (set pve_backup.pools or resource_pool)"
    return 1
  fi
  if [ -z "$storage" ]; then
    error "pve_backup.enabled is true but pve_backup.storage is unset (e.g. a PBS storage id)"
    return 1
  fi

  # Storage must exist and accept backups, or jobs are created and then fail
  # silently every night.
  if ! sshRun "$REMOTE_USER" "$host" \
      "pvesm status --storage '$storage' 2>/dev/null | tail -n +2 | grep -q ." 2>/dev/null; then
    error "Backup storage '$storage' not found on the cluster"
    return 1
  fi

  # Retention is optional: when no keep_* is given, the storage's own prune
  # policy applies (PBS prune jobs, or storage-level prune-backups).
  local retention="" k
  for k in last hourly daily weekly monthly yearly; do
    local v; v=$(yq -r ".pve_backup.retention.keep_${k} // \"\"" "$SCRIPT_DIR/bootstrap.yml" 2>/dev/null)
    [ -n "$v" ] && [ "$v" != "null" ] && retention="${retention}keep-${k}=${v},"
  done
  retention="${retention%,}"

  # Remove managed jobs whose pool is no longer wanted (dropped from the list).
  local id jp d keep
  while IFS=$'\t' read -r id jp; do
    [ -z "$id" ] && continue
    keep=0
    for d in "${pools[@]}"; do [ "$d" = "$jp" ] && keep=1 && break; done
    if [ "$keep" -eq 0 ]; then
      doing "Removing stale managed backup job for pool '${jp:-?}'..."
      sshRun "$REMOTE_USER" "$host" "pvesh delete /cluster/backup/$id" >/dev/null 2>&1 \
        && success "Removed stale job (pool '${jp:-?}')" \
        || warn "Could not remove backup job $id"
    fi
  done <<< "$managed"

  # Create or update one job per desired pool.
  local pool existing
  for pool in "${pools[@]}"; do
    existing=""
    while IFS=$'\t' read -r id jp; do
      [ "$jp" = "$pool" ] && { existing="$id"; break; }
    done <<< "$managed"

    local args="--schedule '$schedule' --storage '$storage' --mode '$mode'"
    args="$args --pool '$pool' --enabled 1"
    args="$args --comment 'proxmox-lab pool \"$pool\" -> $storage | $BACKUP_JOB_MARKER'"
    [ -n "$retention" ] && args="$args --prune-backups '$retention'"

    if [ -n "$existing" ]; then
      doing "Updating backup job (pool=$pool -> $storage, $schedule)..."
      sshRun "$REMOTE_USER" "$host" "pvesh set /cluster/backup/$existing $args" >/dev/null 2>&1 \
        && success "Backup job updated (pool '$pool')" \
        || { error "Failed to update backup job for pool '$pool'"; return 1; }
    else
      doing "Creating backup job (pool=$pool -> $storage, $schedule)..."
      sshRun "$REMOTE_USER" "$host" "pvesh create /cluster/backup $args" >/dev/null 2>&1 \
        && success "Backup job created (pool '$pool')" \
        || { error "Failed to create backup job for pool '$pool'"; return 1; }
    fi
  done

  info "  Pools:     ${pools[*]} (membership managed on the cluster, not here)"
  info "  Storage:   $storage"
  info "  Schedule:  $schedule  (systemd calendar event — '03:00', not 'daily 03:00')"
  [ -n "$retention" ] && info "  Retention: $retention" \
    || info "  Retention: inherited from the storage's own prune policy"
  return 0
}

# Called by the purge path — drops the resource pool.
#
# Why the purge has to do this: Terraform owns the pool object, but the purge
# deletes terraform.tfstate (purgeDeployment.sh Step 8) while the pool itself
# survives on the cluster. The next apply then tries to CREATE a pool that
# already exists and fails. Proxmox refuses to delete a non-empty pool, which is
# the behaviour we want: if a guest this project did not create was added to the
# pool, the delete fails and we say so instead of forcing it.
function removeResourcePool() {
  local host="${1:-$PROXMOX_HOST}"
  local pool
  pool=$(yq -r '.resource_pool // ""' "$SCRIPT_DIR/bootstrap.yml" 2>/dev/null)
  [ -z "$pool" ] || [ "$pool" = "null" ] && return 0

  # Nothing to do if it is not there.
  sshRun "$REMOTE_USER" "$host" "pvesh get /pools/$pool --output-format json >/dev/null 2>&1" \
    >/dev/null 2>&1 || return 0

  local members
  members=$(sshRun "$REMOTE_USER" "$host" \
    "pvesh get /pools/$pool --output-format json 2>/dev/null" 2>/dev/null \
    | python3 -c "
import sys, json
try:    d = json.load(sys.stdin)
except Exception: sys.exit(0)
ms = d.get('members') or []
print(','.join(str(m.get('vmid')) for m in ms if m.get('vmid')))
" 2>/dev/null)

  if [ -n "$members" ]; then
    # Detach ours so an otherwise-empty pool can go. Guests the purge already
    # destroyed are gone from the member list, so whatever is left is foreign.
    warn "  Pool '$pool' still holds guests: $members — leaving the pool in place"
    info "  Remove them or delete it by hand: pvesh delete /pools/$pool"
    return 0
  fi

  if sshRun "$REMOTE_USER" "$host" "pvesh delete /pools/$pool" >/dev/null 2>&1; then
    info "  Removed resource pool '$pool'"
  else
    warn "  Could not remove resource pool '$pool' — delete it before redeploying"
  fi
  return 0
}

# Called by the purge path — removes every job carrying our marker.
function removeBackupJob() {
  local host="${1:-$PROXMOX_HOST}"
  local managed; managed=$(_managedBackupJobs "$host")
  [ -z "$managed" ] && return 0
  local id jp
  while IFS=$'\t' read -r id jp; do
    [ -z "$id" ] && continue
    sshRun "$REMOTE_USER" "$host" "pvesh delete /cluster/backup/$id" >/dev/null 2>&1 \
      && info "  Removed managed backup job (pool '${jp:-?}')" \
      || warn "  Could not remove backup job $id"
  done <<< "$managed"
}
