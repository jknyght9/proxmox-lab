#!/usr/bin/env bash
# =============================================================================
# Reap CSI NFS mounts left behind by allocations Nomad no longer tracks
#
# `nomad job stop -purge` removes the job from Nomad's state. Any alloc still
# running at that moment becomes an orphan: Nomad cannot reconcile an alloc
# whose job no longer exists, so the container keeps running and its CSI NFS
# mounts stay bound under
#   /opt/nomad/data/client/csi/node/<plugin>/per-alloc/<alloc-id>/<vol>/<mode>
#
# The orphan holds the mount busy, so the node plugin's NodeUnpublishVolume
# times out (DeadlineExceeded after 2m, repeatedly) and the REPLACEMENT alloc
# can never publish the same volume. Its tasks sit in "pending" until the
# deployment fails on its progress deadline. Observed exactly this way with
# authentik: orphan alloc bb960b97 held authentik-pg-data and
# authentik-data-data rw, and healStuckJobs' own purge is what created it.
#
# SAFETY: this unmounts and kills containers. It NEVER deletes anything under
# a mount point. umount detaches the NFS export and leaves the data on the
# NAS; an rm -rf under /opt/nomad/data/client would delete NAS data straight
# through a live rw mount.
# =============================================================================

# reapOrphanedCSIMounts <nomad_api_ip>
# Returns 0 when nothing is orphaned or everything was reaped, 1 on failure.
function reapOrphanedCSIMounts() {
  local api_ip="$1"
  [ -z "$api_ip" ] && { warn "reapOrphanedCSIMounts: no Nomad API IP — skipping"; return 0; }

  doing "Checking for CSI mounts owned by untracked allocations..."

  # Every alloc Nomad still knows about, in any state. An alloc that is
  # "complete" or "failed" is still tracked, so Nomad will unpublish it
  # itself; only an alloc missing from this list is truly orphaned.
  local known
  known=$(curl -s --max-time 10 "http://${api_ip}:4646/v1/allocations" 2>/dev/null \
          | jq -r '.[].ID' 2>/dev/null || true)
  if [ -z "$known" ]; then
    warn "  Could not read Nomad allocations — skipping reap rather than guessing"
    return 0
  fi

  # Client node addresses straight from Nomad, so this needs no extra config
  # and covers nodes added later.
  local nodes
  nodes=$(curl -s --max-time 10 "http://${api_ip}:4646/v1/nodes" 2>/dev/null \
          | jq -r '.[] | select(.Status=="ready") | .Address' 2>/dev/null || true)
  [ -z "$nodes" ] && { warn "  No ready Nomad nodes reported — skipping"; return 0; }

  local total_reaped=0 node
  for node in $nodes; do
    # Mount points under any CSI plugin's per-alloc tree.
    local mounts
    local needs_agent_restart=0

    # Containers whose alloc the SERVER no longer knows about. This is the
    # primary signal, and it is checked independently of mounts: once the
    # mounts have been detached, a client still running a purged alloc leaves
    # no mount behind to find, but it still holds the volume CLAIM, which is
    # what keeps the replacement alloc pending.
    local ctr_allocs
    ctr_allocs=$(sshRunAdmin labadmin "$node" \
                   "timeout 20 docker ps --format '{{.Names}}'" 2>/dev/null \
                 | tr -d '\r' \
                 | sed -n 's/.*-\([0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}\)$/\1/p' \
                 | sort -u || true)
    local ca
    for ca in $ctr_allocs; do
      printf '%s\n' "$known" | grep -qx "$ca" && continue
      warn "  ${node}: container for alloc ${ca:0:8}, which the servers no longer track"
      needs_agent_restart=1
    done

    mounts=$(sshRunAdmin labadmin "$node" \
               "timeout 20 mount | awk '\$5 ~ /^nfs/ {print \$3}' | grep '/csi/node/.*/per-alloc/'" \
               2>/dev/null | tr -d '\r' || true)
    local m alloc orphans=()
    while read -r m; do
      [ -z "$mounts" ] && break
      [ -z "$m" ] && continue
      # .../per-alloc/<alloc-id>/<volume>/<access-mode>
      alloc=$(printf '%s' "$m" | sed -n 's#.*/per-alloc/\([^/]*\)/.*#\1#p')
      [ -z "$alloc" ] && continue
      printf '%s\n' "$known" | grep -qx "$alloc" || orphans+=("$alloc|$m")
    done <<<"$mounts"

    if [ ${#orphans[@]} -gt 0 ]; then
    warn "  ${node}: ${#orphans[@]} mount(s) owned by untracked alloc(s)"
    local entry
    for entry in "${orphans[@]}"; do
      alloc="${entry%%|*}"
      m="${entry#*|}"
      info "    alloc ${alloc:0:8} -> ${m##*/per-alloc/}"

      # ORDER MATTERS. Detach the mount BEFORE killing the container.
      #
      # The orphan's process sits in uninterruptible (D-state) I/O on a hung
      # NFS mount, so `docker rm -f` never returns -- the daemon reports
      # "could not kill container: did not receive an exit event" and the ssh
      # hangs forever, which is exactly how the first version of this
      # function wedged. A lazy umount always succeeds: it detaches the tree
      # immediately and releases it once the last reference drops, which lets
      # the stuck I/O fail and the container finally die.
      #
      # Every remote call is wrapped in `timeout` so a single wedged node
      # cannot stall the whole reap.
      sshRunAdmin labadmin "$node" \
        "sudo timeout 20 umount -f '$m' 2>/dev/null \
         || sudo timeout 20 umount -l '$m' 2>/dev/null || true" \
        >/dev/null 2>&1 || true

      sshRunAdmin labadmin "$node" \
        "ids=\$(docker ps -aq --filter name=${alloc} 2>/dev/null); \
         [ -n \"\$ids\" ] && sudo timeout 30 docker rm -f \$ids >/dev/null 2>&1 || true" \
        >/dev/null 2>&1 || true

      if sshRunAdmin labadmin "$node" "timeout 15 mountpoint -q '$m' && echo BUSY || echo GONE" 2>/dev/null \
           | tr -d '\r' | grep -qx GONE; then
        success "    unmounted"
        total_reaped=$((total_reaped + 1))
      else
        error "    still mounted — NodeUnpublishVolume will keep timing out"
        info  "      inspect: ssh labadmin@${node} \"sudo fuser -vm '$m'\""
      fi

      # Unmounting is not enough on its own. `nomad job stop -purge` removes
      # the job SERVER-side, but the CLIENT keeps running the alloc: its
      # alloc_runner retries the tasks forever and, with the CSI paths now
      # detached, fails them with
      #   invalid mount config for type "bind": stat .../per-alloc/... errno 512
      # while still holding the volume claim, so the replacement alloc stays
      # pending. The client only drops an alloc whose job is gone when it
      # reconciles with the servers, which it does on agent restart.
      #
      # Restarting the agent does not stop already-running task containers --
      # they are reattached -- and with three servers and the leader
      # elsewhere, quorum is preserved. Only done when the alloc's containers
      # survived the removal above, i.e. the client really is still running it.
      if sshRunAdmin labadmin "$node" \
           "docker ps -q --filter name=${alloc} 2>/dev/null | head -1" 2>/dev/null \
           | tr -d '\r' | grep -q .; then
        needs_agent_restart=1
      fi
    done
    fi

    if [ "${needs_agent_restart:-0}" = 1 ]; then
      warn "  ${node}: client is still running a purged alloc — restarting the Nomad agent"
      info  "    (forces reconciliation with the servers; running containers are reattached)"
      sshRunAdmin labadmin "$node" "sudo timeout 60 systemctl restart nomad" >/dev/null 2>&1 || true

      local w
      for w in $(seq 1 30); do
        sshRunAdmin labadmin "$node" "timeout 5 systemctl is-active nomad" 2>/dev/null \
          | tr -d '\r' | grep -qx active && break
        sleep 2
      done
      if sshRunAdmin labadmin "$node" "timeout 5 systemctl is-active nomad" 2>/dev/null \
           | tr -d '\r' | grep -qx active; then
        success "    Nomad agent back up on ${node}"
      else
        error "    Nomad agent did not come back on ${node} — check: systemctl status nomad"
      fi
      needs_agent_restart=0
    fi
  done

  if [ "$total_reaped" -gt 0 ]; then
    success "Reaped $total_reaped orphaned CSI mount(s)"
  else
    success "No orphaned CSI mounts"
  fi
  return 0
}
