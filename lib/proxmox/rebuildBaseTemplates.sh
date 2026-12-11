#!/usr/bin/env bash
# =============================================================================
# Force-rebuild the 99xx base templates against the latest published images
#
# Why a dedicated trigger: deployAll builds a base template ONLY when its VMID
# is absent ("already exists — skipping"), so once 9999 exists it is frozen and
# re-running option 1 never refreshes it. Meanwhile the 98xx server templates
# ARE rebuilt on every option-1 run and clone from that frozen base, so the
# stack drifts: kernel and cloud-init age while apt packages stay current.
#
# Safe with guests running. Guests are FULL clones, not linked — verified on
# Ceph: `rbd info <pool>/vm-905-disk-0` has no parent, and the template's
# protected __base__ snapshot has no children. Destroying and recreating a
# template does not touch any VM already cloned from it.
#
# What it does NOT do: update anything already deployed. A refreshed base only
# affects guests created afterwards. The Nomad VMs deliberately do not
# self-patch (see the needrestart block in vm-nomad/cloudinit), so refresh +
# redeploy is the patching path for them.
# =============================================================================

BASE_BUILDS=(ubuntu debian fedora)

function _baseVmidFor() {
  case "$1" in
    ubuntu) echo "${VMID_BASE_UBUNTU:-9999}" ;;
    debian) echo "${VMID_BASE_DEBIAN:-9997}" ;;
    fedora) echo "${VMID_BASE_FEDORA:-9998}" ;;
    *)      echo "" ;;
  esac
}

# Reject anything that is not one of BASE_BUILDS.
function _validateBaseBuilds() {
  local d
  for d in "$@"; do
    case " ${BASE_BUILDS[*]} " in
      *" $d "*) ;;
      *) error "Unknown base template '$d' (expected: ${BASE_BUILDS[*]})"; return 1 ;;
    esac
  done
  return 0
}

# Confirm, then destroy and rebuild each requested base template.
#   $1    label shown while building ("its latest published version", say)
#   $2..  triples: distro, target VMID, extra packer -var args as one argument.
#         The args may be empty; the VMID may not, because a latest build
#         deliberately targets a slot below the pins.
function _runBaseBuilds() {
  local label="$1"; shift
  local -a want=() vmids=() extra=()
  while [ $# -gt 0 ]; do
    want+=("$1"); vmids+=("$2"); extra+=("$3"); shift 3
  done

  ensureBootstrapComplete || return 1
  ensureClusterContext    || { error "Cannot rebuild — cluster-info.json missing"; return 1; }

  echo
  warn "This DESTROYS and recreates these base templates:"
  local i v
  for i in "${!want[@]}"; do
    v="${vmids[$i]}"
    info "    ${want[$i]}  (VMID $v)  current name: $(_currentTemplateName "$v")"
    [ -n "${extra[$i]}" ] && info "        -> ${extra[$i]}"
  done
  echo
  info "Running guests are NOT affected — they are full clones, not linked."
  info "Guests already deployed keep their current base; only new clones pick this up."
  if printf '%s\n' "${vmids[@]}" | grep -qx "${VMID_BASE_UBUNTU:-9999}"; then
    warn "VMID ${VMID_BASE_UBUNTU:-9999} is the parent of the ${VMID_DOCKER_TEMPLATE:-9801}/${VMID_NOMAD_TEMPLATE:-9802}"
    warn "server templates — rebuild those afterwards (--dev -> d2) or they keep the old base."
  fi
  echo

  read -rp "$(question "Type REBUILD to confirm: ")" confirm
  if [ "$confirm" != "REBUILD" ]; then
    info "Rebuild cancelled"
    return 0
  fi

  refreshGeneratedConfigs || warn "Could not regenerate pkrvars — using existing values"

  docker compose build packer >/dev/null 2>&1 || true
  docker compose run --rm "${DC_TTY[@]}" packer init . >/dev/null || {
    error "packer init failed"; return 1
  }

  local failed=()
  for i in "${!want[@]}"; do
    local d="${want[$i]}"
    v="${vmids[$i]}"
    doing "Building $d base template (VMID $v) from $label..."
    # shellcheck disable=SC2086  # overrides are deliberately word-split
    if docker compose run --rm "${DC_TTY[@]}" packer build \
         -var "base_${d}_vmid=$v" ${extra[$i]} -only="base-${d}.*" . ; then
      success "$d built -> VMID $v, now: $(_currentTemplateName "$v")"
    else
      error "$d base build FAILED"
      failed+=("$d")
    fi
  done

  echo
  if [ ${#failed[@]} -gt 0 ]; then
    error "Failed: ${failed[*]}"
    info  "The previous template for a failed build was already destroyed — re-run to retry."
    return 1
  fi
  success "Base templates rebuilt"
  info "Each template's notes now carry distro, version, publisher build id, image"
  info "release date, source URL and SHA256 — read them with: qm config <vmid>"
  return 0
}

# rebuildBaseTemplates [distro ...]   (default: all three)
# Rebuilds against the versions PINNED in packer/variables.pkr.hcl.
function rebuildBaseTemplates() {
  local -a want=("$@")
  [ ${#want[@]} -eq 0 ] && want=("${BASE_BUILDS[@]}")
  _validateBaseBuilds "${want[@]}" || return 1

  local -a triples=() d
  for d in "${want[@]}"; do triples+=("$d" "$(_baseVmidFor "$d")" ""); done
  _runBaseBuilds "the pinned image version" "${triples[@]}"
}

# "<vmid> <name>" for every guest in the 99xx base band, across the cluster.
#
# Read from the pmxcfs config tree, NOT from `pvesh get /cluster/resources`.
# That endpoint is a pvestatd-maintained cache and it lags: during this band's
# own rebuilds it reported a template that had been destroyed minutes earlier
# and omitted the one built in its place. The allocator decides whether a slot
# is free from this, so a stale "free" would destroy a live template.
# /etc/pve is replicated by pmxcfs and reflects a create or destroy at once.
#
# LXCs are included because a container occupying a band VMID would collide
# just as surely as a VM.
function _baseBandInventory() {
  local out
  out=$(sshRun "$REMOTE_USER" "$PROXMOX_HOST" '
    for f in /etc/pve/nodes/*/qemu-server/*.conf /etc/pve/nodes/*/lxc/*.conf; do
      [ -e "$f" ] || continue
      v=${f##*/}; v=${v%.conf}
      case "$v" in *[!0-9]*) continue ;; esac
      [ "$v" -ge '"${VMID_BASE_BAND_FLOOR:-9900}"' ] || continue
      [ "$v" -le '"${VMID_BASE_BAND_TOP:-9999}"' ]   || continue
      n=$(sed -n "s/^name: *//p;s/^hostname: *//p" "$f" | head -1)
      printf "%s %s\n" "$v" "$n"
    done' 2>/dev/null | tr -d '\r')

  # An empty band is legitimate (nothing built yet), so emptiness cannot be the
  # failure signal. Confirm the tree was actually readable instead.
  sshRun "$REMOTE_USER" "$PROXMOX_HOST" "test -d /etc/pve/nodes" >/dev/null 2>&1 || return 1
  printf '%s' "$out"
}

# Position of <distro> within a generation, counting down from the top.
# REVERSE alphabetical, so that ASCENDING VMID reads alphabetically - which is
# how the PVE list is sorted by default. Derived from BASE_BUILDS rather than
# hardcoded, so the order follows the list.
function _baseDistroRank() {
  local distro="$1" i=0 d
  for d in $(printf '%s\n' "${BASE_BUILDS[@]}" | sort -r); do
    [ "$d" = "$distro" ] && { printf '%s' "$i"; return 0; }
    i=$((i + 1))
  done
  return 1
}

# _allocateLatestVmid <distro> <inventory>
# Where a LATEST build of <distro> goes.
#
# The band is laid out in GENERATIONS of one slot per distro, counting down
# from the top, each distro always in the same column:
#
#   gen 0   9999 ubuntu   9998 fedora   9997 debian   <- the PINNED bases
#   gen 1   9996 ubuntu   9995 fedora   9994 debian
#   gen 2   9993 ubuntu   9992 fedora   9991 debian
#
# Generation 0 is exactly VMID_BASE_{UBUNTU,FEDORA,DEBIAN}, so the pins are
# this same formula - they are never handed out here, because they hold the
# baseline the 98xx server templates clone from.
#
# A distro takes the first generation at or below 1 whose own column is either
# free or already holds one of its trial templates. Reusing its column means
# running d25 repeatedly replaces that distro'"'"'s previous trial instead of
# walking down the band, and keeps every generation alphabetical by VMID.
function _allocateLatestVmid() {
  local distro="$1" inv="$2"
  local rank; rank=$(_baseDistroRank "$distro") || {
    error "'$distro' is not in BASE_BUILDS — cannot place it in the band"; return 1
  }
  local stride=${#BASE_BUILDS[@]}
  local top=${VMID_BASE_BAND_TOP:-9999}
  local floor=${VMID_BASE_BAND_FLOOR:-9900}
  local g slot occupant

  for ((g = 1; top - g * stride - rank >= floor; g++)); do
    slot=$((top - g * stride - rank))
    occupant=$(printf '%s\n' "$inv" | awk -v v="$slot" '$1 == v { print $2; exit }')
    [ -z "$occupant" ] && { printf '%s' "$slot"; return 0; }
    case "$occupant" in "$distro"-*-base) printf '%s' "$slot"; return 0 ;; esac
  done

  error "No free slot for $distro in the $floor-$top base band"
  return 1
}

# buildLatestBaseTemplates [distro ...]   (default: all three)
# Asks each publisher what is current and builds THAT, into a slot below the
# pinned bases, overriding the pinned version/URL for this run only. The pins
# in packer/variables.pkr.hcl are left alone: promoting a new release to the
# project's baseline stays a deliberate commit, so the pin lines to copy are
# printed at the end.
function buildLatestBaseTemplates() {
  local -a want=("$@")
  [ ${#want[@]} -eq 0 ] && want=("${BASE_BUILDS[@]}")
  _validateBaseBuilds "${want[@]}" || return 1

  ensureBootstrapComplete || return 1
  ensureClusterContext    || { error "Cannot build — cluster-info.json missing"; return 1; }

  local inv
  inv=$(_baseBandInventory) || {
    error "Could not read the cluster's VMID inventory — cannot pick a free slot"
    return 1
  }

  doing "Asking each publisher for its current release..."
  local -a triples=() summary=()
  local d line version url pinned vmid unresolved=0 skipped=0
  for d in "${want[@]}"; do
    if ! line=$(discoverLatestImage "$d"); then
      error "$d — could not determine the latest version; skipping"
      unresolved=1
      continue
    fi
    read -r version url <<<"$line"
    pinned=$(_pinnedVersionFor "$d")

    if [ "$version" = "$pinned" ]; then
      info "    $d  $version  — already the pinned version, nothing to build"
      skipped=1
      continue
    fi

    # The pinned baseline should exist before a trial build sits beside it.
    if [ "$(_currentTemplateName "$(_baseVmidFor "$d")")" = "(absent)" ]; then
      warn "    $d  pinned base (VMID $(_baseVmidFor "$d")) is absent — build it first with d22/d23"
    fi

    vmid=$(_allocateLatestVmid "$d" "$inv") || return 1
    info "    $d  pinned $pinned (VMID $(_baseVmidFor "$d"))  ->  $version (VMID $vmid)"

    # Claim the slot in the local inventory so two distros in one run cannot
    # both be handed the same free VMID.
    inv=$(printf '%s\n%s %s-%s-base\n' "$inv" "$vmid" "$d" "$version")

    summary+=("$d $version $url")
    triples+=("$d" "$vmid" "-var ${d}_version=$version -var ${d}_image_url=$url")
  done

  if [ ${#triples[@]} -eq 0 ]; then
    if [ "$skipped" = 1 ] && [ "$unresolved" = 0 ]; then
      success "Every requested base is already at its latest version"
      return 0
    fi
    error "No versions could be resolved — nothing to build"
    return 1
  fi
  [ "$unresolved" = 1 ] && warn "Building only the distros that resolved."

  _runBaseBuilds "its latest published version" "${triples[@]}" || return 1

  echo
  info "These are TRIAL builds beside the pinned bases, which were not touched."
  info "To promote one to the project's baseline, update packer/variables.pkr.hcl"
  info "and commit, then rebuild the pinned slot with d22/d23:"
  local sline
  for sline in "${summary[@]}"; do
    read -r d version url <<<"$sline"
    echo "    ${d}_version    = \"$version\""
    echo "    ${d}_image_url  = \"$url\""
  done
  return 0
}

# Version currently pinned in packer/variables.pkr.hcl, for the diff above.
function _pinnedVersionFor() {
  awk -v want="variable \"$1_version\"" '
    $0 ~ want { inblock = 1 }
    inblock && /default/ { gsub(/.*= *"|"/, ""); print; exit }
  ' "$SCRIPT_DIR/packer/variables.pkr.hcl" 2>/dev/null
}

# "<node> <ip>" that owns a band VMID, or empty. Needs CLUSTER_NODES /
# CLUSTER_NODE_IPS, which ensureClusterContext has already loaded.
function _nodeForVmid() {
  local vmid="$1" node i
  node=$(sshRun "$REMOTE_USER" "$PROXMOX_HOST" '
    for f in /etc/pve/nodes/*/qemu-server/'"$vmid"'.conf; do
      [ -e "$f" ] || continue
      f=${f#/etc/pve/nodes/}; printf "%s" "${f%%/*}"; break
    done' 2>/dev/null | tr -d '\r')
  [ -z "$node" ] && return 1

  for i in "${!CLUSTER_NODES[@]}"; do
    if [ "${CLUSTER_NODES[$i]}" = "$node" ]; then
      printf '%s %s' "$node" "${CLUSTER_NODE_IPS[$i]}"
      return 0
    fi
  done
  error "VMID $vmid lives on node '$node', which is not in cluster-info.json"
  return 1
}

# VMIDs of guests whose disks are backed by this template's base image, i.e.
# LINKED clones that would break if it were destroyed.
#
# Read from the config tree rather than `rbd children`, so the check works on
# any storage backend, not only Ceph. A linked clone's disk line names the
# parent as "<storage>:base-<vmid>-disk-N/vm-<id>-disk-N".
function _baseTemplateDependants() {
  sshRun "$REMOTE_USER" "$PROXMOX_HOST" '
    for f in $(grep -l "base-'"$1"'-disk" /etc/pve/nodes/*/qemu-server/*.conf \
                 /etc/pve/nodes/*/lxc/*.conf 2>/dev/null); do
      v=${f##*/}; v=${v%.conf}
      [ "$v" = "'"$1"'" ] || printf "%s\n" "$v"
    done' 2>/dev/null | tr -d '\r' | sort -u
}

# retireBaseTrial [distro ...]   (default: all three)
# Destroy a distro's TRIAL base templates — the generation 1+ slots that
# d25/d26 allocate below the pins — so a trial can be retired through the
# project instead of a hand-run qm destroy.
#
# Generation 0 is refused outright: those VMIDs hold the baseline the 98xx
# server templates clone from, and nothing here should be able to take the
# deploy path with it. Use d22/d23 to rebuild a pin, never this.
function retireBaseTrial() {
  local -a want=("$@")
  [ ${#want[@]} -eq 0 ] && want=("${BASE_BUILDS[@]}")
  _validateBaseBuilds "${want[@]}" || return 1

  ensureBootstrapComplete || return 1
  ensureClusterContext    || { error "Cannot retire — cluster-info.json missing"; return 1; }

  local inv
  inv=$(_baseBandInventory) || { error "Could not read the cluster's VMID inventory"; return 1; }

  local pins=" ${VMID_BASE_UBUNTU:-9999} ${VMID_BASE_FEDORA:-9998} ${VMID_BASE_DEBIAN:-9997} "
  local -a targets=() blocked=()
  local d v n deps

  for d in "${want[@]}"; do
    while read -r v n; do
      [ -z "$v" ] && continue
      case "$pins" in *" $v "*) continue ;; esac     # never a pin
      case "$n" in "$d"-*-base) ;; *) continue ;; esac

      deps=$(_baseTemplateDependants "$v")
      if [ -n "$deps" ]; then
        blocked+=("$v|$n|$(printf '%s' "$deps" | tr '\n' ' ')")
      else
        targets+=("$v|$n")
      fi
    done <<<"$inv"
  done

  if [ ${#blocked[@]} -gt 0 ]; then
    local b
    for b in "${blocked[@]}"; do
      IFS='|' read -r v n deps <<<"$b"
      error "$v ($n) is the parent of linked clone(s): $deps — refusing"
    done
    info "Destroy or full-clone those guests first."
  fi

  if [ ${#targets[@]} -eq 0 ]; then
    [ ${#blocked[@]} -gt 0 ] && return 1
    success "No trial base templates to retire for: ${want[*]}"
    return 0
  fi

  echo
  warn "This DESTROYS these TRIAL base templates (the pins are not touched):"
  local t
  for t in "${targets[@]}"; do
    IFS='|' read -r v n <<<"$t"
    info "    VMID $v  $n"
  done
  echo
  info "No guest is cloned from any of them — checked against every guest config."
  echo

  read -rp "$(question "Type RETIRE to confirm: ")" confirm
  if [ "$confirm" != "RETIRE" ]; then
    info "Retire cancelled"
    return 0
  fi

  local failed=() node ip
  for t in "${targets[@]}"; do
    IFS='|' read -r v n <<<"$t"
    read -r node ip <<<"$(_nodeForVmid "$v")" || { failed+=("$v"); continue; }

    doing "Destroying $n (VMID $v) on $node..."
    sshRun "$REMOTE_USER" "$ip" \
      "qm stop $v 2>/dev/null || true; qm destroy $v --purge 1 --destroy-unreferenced-disks 1" \
      >/dev/null 2>&1

    if [ "$(_currentTemplateName "$v")" = "(absent)" ]; then
      success "$n retired — VMID $v is free"
    else
      error "VMID $v still present after destroy"
      failed+=("$v")
    fi
  done

  if [ ${#failed[@]} -gt 0 ]; then
    error "Failed to retire: ${failed[*]}"
    return 1
  fi
  return 0
}

# Current name of a template, or a placeholder when it does not exist.
function _currentTemplateName() {
  local vmid="$1" name
  name=$(sshRun "$REMOTE_USER" "$PROXMOX_HOST" \
           "qm config $vmid 2>/dev/null | sed -n 's/^name: //p'" 2>/dev/null | tr -d '\r')
  [ -n "$name" ] && printf '%s' "$name" || printf '(absent)'
}
