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
#   $1    label shown while building ("the latest published image", say)
#   $2..  distros, each optionally followed by extra packer -var args as a
#         single argument, so a caller can override the pinned version/URL.
#         Layout is distro, args, distro, args, ... - args may be empty.
function _runBaseBuilds() {
  local label="$1"; shift
  local -a want=() extra=()
  while [ $# -gt 0 ]; do
    want+=("$1"); extra+=("$2"); shift 2
  done

  ensureBootstrapComplete || return 1
  ensureClusterContext    || { error "Cannot rebuild — cluster-info.json missing"; return 1; }

  echo
  warn "This DESTROYS and recreates these base templates:"
  local i v
  for i in "${!want[@]}"; do
    v=$(_baseVmidFor "${want[$i]}")
    info "    ${want[$i]}  (VMID $v)  current name: $(_currentTemplateName "$v")"
    [ -n "${extra[$i]}" ] && info "        -> ${extra[$i]}"
  done
  echo
  info "Running guests are NOT affected — they are full clones, not linked."
  info "Guests already deployed keep their current base; only new clones pick this up."
  if printf '%s\n' "${want[@]}" | grep -qx ubuntu; then
    warn "Ubuntu is the parent of the ${VMID_DOCKER_TEMPLATE:-9801}/${VMID_NOMAD_TEMPLATE:-9802} server"
    warn "templates — rebuild those afterwards (--dev -> d2) or they keep the old base."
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
    doing "Rebuilding $d base template from $label..."
    # shellcheck disable=SC2086  # overrides are deliberately word-split
    if docker compose run --rm "${DC_TTY[@]}" packer build ${extra[$i]} -only="base-${d}.*" . ; then
      v=$(_baseVmidFor "$d")
      success "$d rebuilt -> VMID $v, now: $(_currentTemplateName "$v")"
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

  local -a pairs=() d
  for d in "${want[@]}"; do pairs+=("$d" ""); done
  _runBaseBuilds "the pinned image version" "${pairs[@]}"
}

# buildLatestBaseTemplates [distro ...]   (default: all three)
# Asks each publisher what is current and builds THAT, overriding the pins for
# this run only. The pins in packer/variables.pkr.hcl are left alone: moving
# the project's baseline stays a deliberate commit, so the pin lines to copy
# are printed at the end.
function buildLatestBaseTemplates() {
  local -a want=("$@")
  [ ${#want[@]} -eq 0 ] && want=("${BASE_BUILDS[@]}")
  _validateBaseBuilds "${want[@]}" || return 1

  doing "Asking each publisher for its current release..."
  local -a pairs=() summary=()
  local d line version url pinned unresolved=0
  for d in "${want[@]}"; do
    if ! line=$(discoverLatestImage "$d"); then
      error "$d — could not determine the latest version; skipping"
      unresolved=1
      continue
    fi
    read -r version url <<<"$line"
    pinned=$(_pinnedVersionFor "$d")
    if [ "$version" = "$pinned" ]; then
      info "    $d  $version  (already the pinned version)"
    else
      info "    $d  $pinned -> $version"
    fi
    summary+=("$d $version $url")
    pairs+=("$d" "-var ${d}_version=$version -var ${d}_image_url=$url")
  done

  if [ ${#pairs[@]} -eq 0 ]; then
    error "No versions could be resolved — nothing to build"
    return 1
  fi
  [ "$unresolved" = 1 ] && warn "Building only the distros that resolved."

  _runBaseBuilds "its latest published version" "${pairs[@]}" || return 1

  echo
  info "Built from overrides. To make these the project's baseline, update"
  info "packer/variables.pkr.hcl and commit:"
  local s
  for s in "${summary[@]}"; do
    read -r d version url <<<"$s"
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

# Current name of a template, or a placeholder when it does not exist.
function _currentTemplateName() {
  local vmid="$1" name
  name=$(sshRun "$REMOTE_USER" "$PROXMOX_HOST" \
           "qm config $vmid 2>/dev/null | sed -n 's/^name: //p'" 2>/dev/null | tr -d '\r')
  [ -n "$name" ] && printf '%s' "$name" || printf '(absent)'
}
