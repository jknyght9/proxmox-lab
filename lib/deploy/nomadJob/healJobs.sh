#!/usr/bin/env bash
# =============================================================================
# Post-apply job health gate
#
# Terraform's nomad_job resource is satisfied once the job is REGISTERED. It
# does not care whether any allocation ever ran, and because a re-apply of an
# unchanged jobspec is a no-op, a job whose allocs died terminally is never
# re-evaluated — `nomad job restart` does nothing for it either, and the deploy
# happily reports success over a stack that is not running.
#
# That is exactly what happened on 2026-11-01: Vault re-sealed mid-deploy, every
# job whose templates read from Vault failed, and recovering each one needed
# `nomad job stop -purge <job>` followed by a targeted apply. This does that
# automatically, once, after the cluster is known healthy.
#
# Deliberately narrow: it only acts on a job that is REGISTERED with ZERO
# running allocations. A job that is merely slow to start is left alone.
# =============================================================================

# Jobs the deploy considers load-bearing. A job absent from Nomad entirely is
# skipped — it was never meant to be deployed in this configuration.
HEAL_JOBS_DEFAULT="traefik authentik docs unifi-dns"

function _jobRunningAllocs() {
  local host="$1" job="$2"
  sshRunAdmin labadmin "$host" \
    "nomad job status '$job' 2>/dev/null | awk '/^[0-9a-f]{8} /{print \$6}' | grep -c running" \
    2>/dev/null | tr -d '[:space:]'
}

function _jobExists() {
  local host="$1" job="$2"
  sshRunAdmin labadmin "$host" "nomad job status '$job' >/dev/null 2>&1 && echo yes" 2>/dev/null \
    | tr -d '[:space:]'
}

# healStuckJobs <nomad01_ip> [job ...]
function healStuckJobs() {
  local host="$1"; shift
  local jobs="${*:-$HEAL_JOBS_DEFAULT}"

  doing "Checking for registered jobs with no running allocations..."

  local stuck=() job
  for job in $jobs; do
    [ "$(_jobExists "$host" "$job")" = "yes" ] || continue
    local n; n=$(_jobRunningAllocs "$host" "$job")
    [ -z "$n" ] && n=0
    if [ "$n" -eq 0 ]; then
      warn "  $job: registered, 0 running allocs"
      stuck+=("$job")
    else
      info "  $job: $n running"
    fi
  done

  if [ ${#stuck[@]} -eq 0 ]; then
    success "All checked jobs have running allocations"
    return 0
  fi

  # Purge so Nomad produces a fresh evaluation, then let Terraform re-register.
  # Purging alone would leave Layer 2 state thinking the job exists, so the
  # targeted apply is what puts it back.
  local targets=() j
  for j in "${stuck[@]}"; do
    doing "  Purging $j so Nomad re-evaluates it..."
    sshRunAdmin labadmin "$host" "nomad job stop -purge '$j' >/dev/null 2>&1" >/dev/null 2>&1 || true
    targets+=("-target=nomad_job.${j//-/_}")
  done

  # The purge above orphans any alloc that was still running: Nomad stops
  # reconciling it, so its container keeps the CSI NFS mounts busy and the
  # replacement alloc can never publish the same volumes. Reap before
  # re-registering, or the new alloc sits in "pending" until the deployment
  # fails on its progress deadline.
  reapOrphanedCSIMounts "$host" || warn "  CSI reap incomplete — see above"

  doing "  Re-applying ${#stuck[@]} job(s) via Terraform..."
  # Keep the output. Discarding it made a real Terraform error unreadable: the
  # deploy printed "Re-apply failed for: authentik docs" and nothing else, so
  # there was no way to tell a Vault timeout from a bad jobspec.
  local _log="${TMPDIR:-/tmp}/proxmox-lab-heal-$$.log"
  if tf-services apply -auto-approve "${targets[@]}" >"$_log" 2>&1; then
    success "Re-applied: ${stuck[*]}"
    rm -f "$_log"
  else
    error "Re-apply failed for: ${stuck[*]}"
    info  "  Terraform said:"
    tail -25 "$_log" 2>/dev/null | sed 's/^/    /'
    info  "  Full output: $_log"
    info  "  By hand:  nomad job stop -purge <job>  then  ./setup.sh --dev → d5"
    return 1
  fi

  # Report, do not re-heal. One pass only — a job that cannot start after a
  # clean re-register has a real problem that a second purge will not fix.
  local still=()
  for j in "${stuck[@]}"; do
    local n; n=$(_jobRunningAllocs "$host" "$j"); [ -z "$n" ] && n=0
    [ "$n" -eq 0 ] && still+=("$j")
  done
  if [ ${#still[@]} -gt 0 ]; then
    warn "  Still starting (may just be slow to pull images): ${still[*]}"
    info "  Check with: nomad job status <job>"
  fi
  return 0
}
