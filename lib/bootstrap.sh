#!/usr/bin/env bash

# bootstrap.sh - Bootstrap configuration and cluster discovery
#
# Reads bootstrap.yml for minimal input (Proxmox IP, password, network,
# DNS suffix), auto-discovers cluster topology, storage pools, and network
# bridges, then generates Terraform and Packer configuration files.
#
# Replaces the old flow of:
#   cluster-info.json → updateTerraformFromClusterInfo (25+ sed ops)
#   cluster-info.json → updatePackerFromClusterInfo (12+ sed ops)
#
# Dependencies: jq, sshpass (for initial password-based SSH)

# These are set lazily (not at source time) because CRYPTO_DIR and
# SCRIPT_DIR may not be defined yet when this file is sourced.
_bootstrap_init_vars() {
  BOOTSTRAP_FILE="${SCRIPT_DIR}/bootstrap.yml"
  CLUSTER_INFO_FILE="${SCRIPT_DIR}/cluster-info.json"
  CREDENTIALS_FILE="${CRYPTO_DIR}/proxmox-credentials.json"
}

# =============================================================================
# YAML Parsing (uses yq — like jq but for YAML)
# =============================================================================

# Read a value from bootstrap.yml by dot-separated key path.
# Arguments: $1 = dot-separated key path (e.g., "proxmox.ip")
# Returns: value string, or empty if not found
function yamlGet() {
  local key="$1"
  local file="${2:-$BOOTSTRAP_FILE}"

  # Convert dot-separated path to yq path (e.g., "proxmox.ip" → ".proxmox.ip")
  local yq_path=".$key"

  yq -r "$yq_path // \"\"" "$file" 2>/dev/null
}

# =============================================================================
# Bootstrap Configuration
# =============================================================================

# Read and validate bootstrap.yml
# Globals set: PROXMOX_IP, PROXMOX_PASS, NETWORK_CIDR, NETWORK_GATEWAY,
#              NETWORK_BRIDGE, DNS_POSTFIX, STORAGE_TEMPLATES_OVERRIDE,
#              STORAGE_RUNTIME_OVERRIDE
function readBootstrapConfig() {
  if [ ! -f "$BOOTSTRAP_FILE" ]; then
    error "bootstrap.yml not found. Copy bootstrap.yml.example to bootstrap.yml and fill in your values."
    return 1
  fi

  doing "Reading bootstrap configuration..."

  PROXMOX_IP=$(yamlGet "proxmox.ip")
  PROXMOX_PASS=$(yamlGet "proxmox.password")
  NETWORK_CIDR=$(yamlGet "network.cidr")
  NETWORK_GATEWAY=$(yamlGet "network.gateway")
  NETWORK_BRIDGE=$(yamlGet "network.bridge")
  NETWORK_DNS=$(yamlGet "network.dns")
  # network.dns falls back to the gateway — works on most home networks
  # where the router is also the DNS server.
  : "${NETWORK_DNS:=$NETWORK_GATEWAY}"
  DNS_POSTFIX=$(yamlGet "dns_suffix")
  # Storage overrides from bootstrap.yml are used as defaults in the
  # interactive storage selection prompt (not auto-applied)
  STORAGE_TEMPLATES_OVERRIDE=$(yamlGet "storage.templates")
  STORAGE_RUNTIME_OVERRIDE=$(yamlGet "storage.runtime")
  STORAGE_SNIPPETS_OVERRIDE=$(yamlGet "storage.snippets")
  STORAGE_VZTMPL_OVERRIDE=$(yamlGet "storage.vztmpl")
  STORAGE_LXC_OVERRIDE=$(yamlGet "storage.lxc")

  # Validate required fields
  local missing=()
  [ -z "$PROXMOX_IP" ] && missing+=("proxmox.ip")
  [ -z "$PROXMOX_PASS" ] && missing+=("proxmox.password")
  [ -z "$NETWORK_CIDR" ] && missing+=("network.cidr")
  [ -z "$NETWORK_GATEWAY" ] && missing+=("network.gateway")
  [ -z "$DNS_POSTFIX" ] && missing+=("dns_suffix")

  if [ ${#missing[@]} -gt 0 ]; then
    error "Missing required fields in bootstrap.yml: ${missing[*]}"
    return 1
  fi

  # Soft guard: dns_backend selects which backend(s) receive service DNS
  # records (pihole|unifi). Non-fatal — unset defaults to pihole.
  # Normalize the same way writeServicesTfvars (initVault.sh) does — lowercase AND
  # strip whitespace — so a stray-space typo (e.g. "unifi ") warns/applies consistently.
  local DNS_BACKEND_CHOICE
  DNS_BACKEND_CHOICE=$(yamlGet "dns_backend" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
  case "$DNS_BACKEND_CHOICE" in
    ""|pihole)
      : # default / Pi-hole only — nothing to warn about
      ;;
    unifi)
      # The UniFi writer needs BOTH unifi_address and unifi_api_key to authenticate.
      if [ -z "$(yamlGet "unifi_address")" ] || [ -z "$(yamlGet "unifi_api_key")" ]; then
        warn "dns_backend='$DNS_BACKEND_CHOICE' but unifi_address and/or unifi_api_key is unset — the UniFi DNS writer won't run without both."
      fi
      ;;
    *)
      warn "dns_backend='$DNS_BACKEND_CHOICE' is invalid (use pihole|unifi) — defaulting to pihole."
      ;;
  esac

  info "  Proxmox IP:    $PROXMOX_IP"
  info "  Network:       $NETWORK_CIDR (gw: $NETWORK_GATEWAY)"
  info "  Bridge:        ${NETWORK_BRIDGE:-<auto-detect>}"
  info "  DNS Suffix:    $DNS_POSTFIX"
  info "  Storage:       ${STORAGE_TEMPLATES_OVERRIDE:-<interactive>}"

  success "Bootstrap configuration loaded"
}

# =============================================================================
# Cluster Discovery
# =============================================================================

# Discover Proxmox cluster topology by SSH-ing to the bootstrap node.
# Detects single-node vs multi-node cluster, enumerates all nodes + IPs.
#
# Globals set: IS_CLUSTER, CLUSTER_NODES[], CLUSTER_NODE_IPS[], PRIMARY_NODE
# Writes: cluster-info.json (partial — nodes + cluster status)
function discoverCluster() {
  doing "Discovering Proxmox cluster topology..."

  # SSH to the bootstrap node using password auth (first-time only)
  local SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR"

  # Check if we can reach the node
  if ! sshpass -p "$PROXMOX_PASS" ssh $SSH_OPTS root@"$PROXMOX_IP" "true" 2>/dev/null; then
    error "Cannot SSH to $PROXMOX_IP with provided password"
    return 1
  fi

  # Detect cluster membership
  local MEMBERS_JSON
  MEMBERS_JSON=$(sshpass -p "$PROXMOX_PASS" ssh $SSH_OPTS root@"$PROXMOX_IP" \
    "cat /etc/pve/.members 2>/dev/null || echo '{}'" 2>/dev/null)

  IS_CLUSTER=false
  CLUSTER_NODES=()
  CLUSTER_NODE_IPS=()

  local NODE_COUNT
  NODE_COUNT=$(echo "$MEMBERS_JSON" | jq -r '.nodelist | length // 0' 2>/dev/null || echo "0")

  if [ "$NODE_COUNT" -gt 1 ]; then
    IS_CLUSTER=true
    info "  Detected multi-node cluster ($NODE_COUNT nodes)"

    while IFS=$'\t' read -r name ip; do
      [ -z "$name" ] || [ -z "$ip" ] && continue
      CLUSTER_NODES+=("$name")
      CLUSTER_NODE_IPS+=("$ip")
      info "    $name: $ip"
    done < <(echo "$MEMBERS_JSON" | jq -r '.nodelist | to_entries[] | "\(.key)\t\(.value.ip)"' 2>/dev/null)
  else
    IS_CLUSTER=false
    # Single node — get hostname
    local HOSTNAME
    HOSTNAME=$(sshpass -p "$PROXMOX_PASS" ssh $SSH_OPTS root@"$PROXMOX_IP" "hostname" 2>/dev/null)
    CLUSTER_NODES=("${HOSTNAME:-pve}")
    CLUSTER_NODE_IPS=("$PROXMOX_IP")
    info "  Detected single-node setup: ${CLUSTER_NODES[0]} ($PROXMOX_IP)"
  fi

  PRIMARY_NODE="${CLUSTER_NODES[0]}"

  # Write cluster discovery to cluster-info.json
  local NODES_JSON="[]"
  for i in "${!CLUSTER_NODES[@]}"; do
    NODES_JSON=$(echo "$NODES_JSON" | jq --arg name "${CLUSTER_NODES[$i]}" --arg ip "${CLUSTER_NODE_IPS[$i]}" \
      '. += [{"name": $name, "ip": $ip}]')
  done

  jq -n \
    --arg detected_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson is_cluster "$IS_CLUSTER" \
    --argjson nodes "$NODES_JSON" \
    --arg primary "$PRIMARY_NODE" \
    --arg dns_postfix "$DNS_POSTFIX" \
    --arg cidr "$NETWORK_CIDR" \
    --arg gateway "$NETWORK_GATEWAY" \
    '{
      detected_at: $detected_at,
      is_cluster: $is_cluster,
      nodes: $nodes,
      primary_node: $primary,
      dns_postfix: $dns_postfix,
      network: {
        external: {
          cidr: $cidr,
          gateway: $gateway
        }
      }
    }' > "$CLUSTER_INFO_FILE"

  success "Cluster discovery complete ($NODE_COUNT nodes)"
}

# =============================================================================
# Storage Selection
# =============================================================================

# Helper: present a numbered list of storage pools and let the user pick.
# Arguments: $1 = prompt text, $2 = jq-filtered JSON array of candidates,
#            $3 = default value (pre-selected if user presses Enter)
# Returns: selected storage name in $_SELECTED_STORAGE
function _selectStorage() {
  local prompt="$1" candidates="$2" default="$3"
  local names=() types=() shared_flags=()

  while IFS='|' read -r name type is_shared; do
    names+=("$name")
    types+=("$type")
    shared_flags+=("$is_shared")
  done < <(echo "$candidates" | jq -r '[.[] | {storage, type, shared}] | sort_by(.storage) | .[] | "\(.storage)|\(.type)|\(.shared)"')

  if [ ${#names[@]} -eq 0 ]; then
    warn "  No suitable storage pools found"
    _SELECTED_STORAGE=""
    return 1
  fi

  # Find default index
  local default_idx=""
  for i in "${!names[@]}"; do
    [ "${names[$i]}" = "$default" ] && default_idx=$i
  done

  echo
  echo "  $prompt"
  for i in "${!names[@]}"; do
    local label="${names[$i]} (${types[$i]})"
    [ "${shared_flags[$i]}" = "1" ] && label+=" [shared]"
    local marker=""
    [ "$i" = "$default_idx" ] && marker=" (default)"
    echo "    $((i+1))) ${label}${marker}"
  done

  local selection
  if [ -n "$default_idx" ]; then
    read -rp "$(question "  Select [1-${#names[@]}] (default: $((default_idx+1))): ")" selection
    selection=${selection:-$((default_idx+1))}
  else
    read -rp "$(question "  Select [1-${#names[@]}]: ")" selection
  fi

  # Validate
  if [[ ! "$selection" =~ ^[0-9]+$ ]] || [ "$selection" -lt 1 ] || [ "$selection" -gt ${#names[@]} ]; then
    if [ -n "$default_idx" ]; then
      selection=$((default_idx+1))
      warn "  Invalid selection — using default: ${names[$default_idx]}"
    else
      warn "  Invalid selection — using first option: ${names[0]}"
      selection=1
    fi
  fi

  _SELECTED_STORAGE="${names[$((selection-1))]}"
}

# Verify every Proxmox node can resolve DNS and reach the public
# internet over HTTPS. Without this, Packer base-template builds fail
# silently (cloud-init can't apt-install qemu-guest-agent), or cloud
# images won't download at all. Fail loudly here with a remediation
# hint instead of letting the user discover it 20 minutes into a build.
function verifyClusterInternet() {
  # Escape hatch — useful when a CDN we probe is down but the host is fine.
  if [ "${SETUP_SKIP_CONNECTIVITY_CHECK:-0}" = "1" ]; then
    warn "Skipping connectivity check (SETUP_SKIP_CONNECTIVITY_CHECK=1)"
    return 0
  fi

  doing "Verifying internet connectivity from Proxmox nodes..."

  local SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR"
  # Try multiple HTTPS targets — pass if ANY succeeds. Single-CDN outages
  # (e.g. archive.ubuntu.com having a bad day) shouldn't block bootstrap.
  # Each entry is "host|url" so the DNS probe and HTTPS probe stay aligned.
  local probes=(
    "archive.ubuntu.com|https://archive.ubuntu.com/ubuntu/dists/noble/Release"
    "github.com|https://github.com/robots.txt"
    "download.proxmox.com|https://download.proxmox.com/debian/pve/dists/bookworm/InRelease"
  )
  local errors=0

  local nodes=("$PROXMOX_IP")
  if [ "${#CLUSTER_NODE_IPS[@]}" -gt 0 ]; then
    nodes=("${CLUSTER_NODE_IPS[@]}")
  fi

  for ip in "${nodes[@]}"; do
    local dns_ok=false https_ok=false working_target=""
    # Walk every probe target. First DNS+HTTPS pair that succeeds wins.
    for entry in "${probes[@]}"; do
      local probe_host="${entry%%|*}"
      local probe_url="${entry##*|}"
      if ! sshpass -p "$PROXMOX_PASS" ssh $SSH_OPTS root@"$ip" \
           "getent ahosts $probe_host >/dev/null 2>&1"; then
        continue
      fi
      dns_ok=true
      # -f -s (no -S) so a timeout/4xx is silent — exit code drives logic.
      # 2>/dev/null on the local side suppresses ssh's stray warnings.
      if sshpass -p "$PROXMOX_PASS" ssh $SSH_OPTS root@"$ip" \
           "curl -fs --connect-timeout 5 --max-time 25 -o /dev/null '$probe_url'" 2>/dev/null; then
        https_ok=true
        working_target="$probe_host"
        break
      fi
    done

    if [ "$dns_ok" = true ] && [ "$https_ok" = true ]; then
      info "  $ip: ✓ DNS + HTTPS via ${working_target}"
    elif [ "$dns_ok" = false ]; then
      error "  $ip: cannot resolve any of ${probes[@]%%|*}"
      errors=$((errors + 1))
    else
      error "  $ip: DNS works but HTTPS failed against every target tried"
      errors=$((errors + 1))
    fi
  done

  if [ "$errors" -gt 0 ]; then
    echo
    error "Bootstrap aborted: $errors Proxmox node(s) cannot reach the internet."
    info  "Required for: cloud image downloads, cloud-init package installs (qemu-guest-agent),"
    info  "              VM apt updates during Packer template builds."
    info  ""
    info  "Common causes and fixes:"
    info  "  - /etc/resolv.conf empty or pointing at a stale internal DNS"
    info  "      ssh root@<node> 'echo nameserver $NETWORK_DNS > /etc/resolv.conf'"
    info  "      (network.dns from bootstrap.yml — adjust if that resolver is also down)"
    info  "  - Default route missing"
    info  "      ssh root@<node> 'ip route' (must show: default via $NETWORK_GATEWAY)"
    info  "  - Outbound HTTPS blocked at firewall/router"
    info  ""
    info  "  Or, if you've verified the host has internet but a probed CDN is"
    info  "  down: SETUP_SKIP_CONNECTIVITY_CHECK=1 ./setup.sh"
    info  ""
    info  "After fixing, re-run setup.sh option 1."
    return 1
  fi

  success "All Proxmox nodes have internet connectivity"
  return 0
}

# Validate bootstrap.yml storage.* overrides against the live storage
# pool list from Proxmox. Each override must exist and carry the right
# content type for its role.
#
# Arguments: $1 = STORAGE_JSON from `pvesh get /storage --output-format json`
# Returns:   0 if all overrides are valid (or none set), 1 on validation
#            failure (errors already printed).
function validateStorageOverrides() {
  local storage_json="$1"
  local errors=0

  _checkStorageContent() {
    local name="$1" required_content="$2" field="$3"
    [ -z "$name" ] && return 0  # No override set — skip

    local entry
    entry=$(echo "$storage_json" | jq -r --arg s "$name" '.[] | select(.storage == $s)')
    if [ -z "$entry" ]; then
      error "  $field=\"$name\" — storage pool does not exist on this Proxmox cluster"
      info  "  Available pools:"
      echo "$storage_json" | jq -r '.[] | "    - \(.storage) (\(.type)) content: \(.content)"'
      errors=$((errors + 1))
      return 1
    fi
    local content; content=$(echo "$entry" | jq -r '.content // ""')
    if ! echo ",${content}," | grep -q ",${required_content},"; then
      error "  $field=\"$name\" — pool exists but lacks '${required_content}' content type"
      info  "  Found content: $content"
      info  "  Enable in Proxmox → Datacenter → Storage → Edit ${name} → Content"
      errors=$((errors + 1))
      return 1
    fi
    return 0
  }

  _checkStorageContent "$STORAGE_TEMPLATES_OVERRIDE" "images"   "storage.templates"
  _checkStorageContent "$STORAGE_RUNTIME_OVERRIDE"   "images"   "storage.runtime"
  _checkStorageContent "$STORAGE_LXC_OVERRIDE"       "rootdir"  "storage.lxc"
  _checkStorageContent "$STORAGE_SNIPPETS_OVERRIDE"  "snippets" "storage.snippets"
  _checkStorageContent "$STORAGE_VZTMPL_OVERRIDE"    "vztmpl"   "storage.vztmpl"

  if [ "$errors" -gt 0 ]; then
    error "Bootstrap aborted: $errors storage override(s) invalid in bootstrap.yml"
    return 1
  fi
  return 0
}

# Validate the storage.cluster_state block + reach the NAS. The lab needs
# a working NAS to stand up any stateful service (per Phase 3 of the storage
# migration — see plans/serene-brewing-cray.md). Fail fast here with a
# clear message rather than letting terraform fail mid-deploy.
#
# Globals: BOOTSTRAP_FILE
# Returns: 0 if cluster_state is configured and the NAS is reachable, 1 on
#          missing / unreachable / mismatched.
function validateNASStorage() {
  doing "Validating NAS storage configuration..."

  local cs_nas cs_root
  cs_nas=$(yq -r '.storage.cluster_state.nas // ""' "$BOOTSTRAP_FILE" 2>/dev/null)
  cs_root=$(yq -r '.storage.cluster_state.dataset_root // "nomad"' "$BOOTSTRAP_FILE" 2>/dev/null)

  if [ -z "$cs_nas" ]; then
    error "Missing required field: storage.cluster_state.nas in bootstrap.yml"
    info  "  The lab requires NAS-backed pooled storage for stateful services."
    info  "  Edit bootstrap.yml and add:"
    info  ""
    info  "    storage:"
    info  "      cluster_state:"
    info  "        nas: \"<name-of-nas_servers-entry>\""
    info  "        dataset_root: \"nomad\"   # creates <pool>/nomad/<svc>"
    info  ""
    info  "  See bootstrap.yml.example for the full schema."
    return 1
  fi

  # Cross-check: the named NAS must exist in the nas_servers list with
  # both an api_key (for terraform-driven dataset/share/snapshot creation)
  # and a pool (used to construct dataset paths).
  local nas_count idx=0 found="" pool="" addr="" api_key=""
  nas_count=$(yq '.nas_servers | length // 0' "$BOOTSTRAP_FILE" 2>/dev/null || echo 0)
  while [ "$idx" -lt "$nas_count" ]; do
    local name
    name=$(yq -r ".nas_servers[$idx].name // \"\"" "$BOOTSTRAP_FILE" 2>/dev/null)
    if [ "$name" = "$cs_nas" ]; then
      found="$name"
      addr=$(yq -r ".nas_servers[$idx].address // \"\"" "$BOOTSTRAP_FILE" 2>/dev/null)
      api_key=$(yq -r ".nas_servers[$idx].api_key // \"\"" "$BOOTSTRAP_FILE" 2>/dev/null)
      pool=$(yq -r ".nas_servers[$idx].pool // \"\"" "$BOOTSTRAP_FILE" 2>/dev/null)
      break
    fi
    idx=$((idx + 1))
  done

  if [ -z "$found" ]; then
    error "storage.cluster_state.nas=\"$cs_nas\" — no matching entry in nas_servers"
    info  "  bootstrap.yml has nas_servers entries:"
    yq -r '.nas_servers[] | "    - \(.name) (\(.type) @ \(.address))"' "$BOOTSTRAP_FILE" 2>/dev/null
    return 1
  fi

  local missing=()
  [ -z "$addr" ]    && missing+=("address")
  [ -z "$api_key" ] && missing+=("api_key")
  [ -z "$pool" ]    && missing+=("pool")
  if [ ${#missing[@]} -gt 0 ]; then
    error "nas_servers entry \"$cs_nas\" is missing required fields: ${missing[*]}"
    info  "  Edit bootstrap.yml so that entry has all of: name, type, address, api_key, pool"
    return 1
  fi

  info "  NAS \"$cs_nas\" — $addr (pool=$pool, dataset_root=$cs_root)"

  # Preflight: hit /system/info to confirm reachability + api_key validity.
  # Short timeout — if the NAS is down we want a fast failure, not a hang.
  local sys_info http_code
  sys_info=$(curl -sk --connect-timeout 5 --max-time 15 \
    -H "Authorization: Bearer $api_key" \
    -o /tmp/nas-preflight.json -w '%{http_code}' \
    "https://$addr/api/v2.0/system/info" 2>/dev/null)
  if [ "$sys_info" != "200" ]; then
    error "NAS preflight failed: GET https://$addr/api/v2.0/system/info returned http=$sys_info"
    info  "  Common causes: NAS unreachable, wrong address, invalid api_key,"
    info  "  expired api_key, or NAS web UI not running."
    rm -f /tmp/nas-preflight.json
    return 1
  fi
  local version
  version=$(jq -r '.version // "unknown"' /tmp/nas-preflight.json 2>/dev/null)
  info "  Connected to TrueNAS $version"
  rm -f /tmp/nas-preflight.json

  # Verify the named pool exists. Cheaper to fail here than to spend 10
  # minutes deploying and have nas-shares.tf hit a 404 on every dataset.
  local pool_http
  pool_http=$(curl -sk --connect-timeout 5 --max-time 15 \
    -H "Authorization: Bearer $api_key" \
    -o /dev/null -w '%{http_code}' \
    "https://$addr/api/v2.0/pool/dataset/id/$pool" 2>/dev/null)
  if [ "$pool_http" = "404" ]; then
    error "Pool \"$pool\" does not exist on $addr"
    info  "  Verify the pool name in TrueNAS → Storage → Pools, and update"
    info  "  the pool field of the nas_servers[\"$cs_nas\"] entry in bootstrap.yml."
    return 1
  elif [ "$pool_http" != "200" ]; then
    warn "  Pool lookup returned http=$pool_http (continuing — may be a permissions issue)"
  else
    info "  Pool \"$pool\" exists"
  fi

  return 0
}

# Discover available storage pools from Proxmox and prompt the user to
# select which pools to use for templates, VMs, and LXC containers.
#
# Snippet and vztmpl storage are auto-detected (not user-facing choices)
# since they require specific content types that limit the options.
#
# Globals set: TEMPLATE_STORAGE, TEMPLATE_STORAGE_TYPE, RUNTIME_STORAGE,
#              LXC_STORAGE, SNIPPET_STORAGE
function discoverStorage() {
  doing "Discovering storage pools..."

  # Always fetch the live storage list first so both the saved-config
  # fast path and the interactive path can validate against it.
  local SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR"
  local STORAGE_JSON
  STORAGE_JSON=$(sshpass -p "$PROXMOX_PASS" ssh $SSH_OPTS root@"$PROXMOX_IP" \
    "pvesh get /storage --output-format json" 2>/dev/null)

  if [ -z "$STORAGE_JSON" ]; then
    warn "Could not query storage — using defaults"
    TEMPLATE_STORAGE="local-lvm"
    TEMPLATE_STORAGE_TYPE="lvm"
    RUNTIME_STORAGE="local-lvm"
    LXC_STORAGE="local-lvm"
    SNIPPET_STORAGE="local"
    return 0
  fi

  # Check if storage was already selected in a previous run
  if [ -f "$CLUSTER_INFO_FILE" ]; then
    local saved_templates saved_type saved_runtime saved_lxc saved_snippets saved_vztmpl
    saved_templates=$(jq -r '.storage.templates // empty' "$CLUSTER_INFO_FILE")
    saved_type=$(jq -r '.storage.templates_type // empty' "$CLUSTER_INFO_FILE")
    saved_runtime=$(jq -r '.storage.runtime // empty' "$CLUSTER_INFO_FILE")
    saved_lxc=$(jq -r '.storage.lxc // empty' "$CLUSTER_INFO_FILE")
    saved_snippets=$(jq -r '.storage.snippets // empty' "$CLUSTER_INFO_FILE")
    saved_vztmpl=$(jq -r '.storage.vztmpl // empty' "$CLUSTER_INFO_FILE")

    if [ -n "$saved_templates" ] && [ -n "$saved_runtime" ] && [ -n "$saved_lxc" ]; then
      info "  Previous storage selection found:"
      info "    Templates:       $saved_templates ($saved_type)"
      info "    Operational VMs: $saved_runtime"
      info "    Operational LXC: $saved_lxc"
      info "    Snippets:        $saved_snippets"
      info "    LXC templates:   $saved_vztmpl"

      # Verify saved pools still exist on the cluster — saved values can
      # go stale if Proxmox storage was renamed/removed since the last run.
      local saved_valid=true
      for s in "$saved_templates" "$saved_runtime" "$saved_lxc" "$saved_snippets" "$saved_vztmpl"; do
        [ -z "$s" ] && continue
        if ! echo "$STORAGE_JSON" | jq -e --arg s "$s" '.[] | select(.storage == $s)' >/dev/null 2>&1; then
          warn "    Saved pool '$s' no longer exists — discarding cached selection"
          saved_valid=false
          break
        fi
      done

      if [ "$saved_valid" = true ]; then
        read -rp "$(question "  Keep these settings? [Y/n]: ")" keep_storage
        keep_storage=${keep_storage:-Y}
        if [[ "$keep_storage" =~ ^[Yy]$ ]]; then
          TEMPLATE_STORAGE="$saved_templates"
          TEMPLATE_STORAGE_TYPE="$saved_type"
          RUNTIME_STORAGE="$saved_runtime"
          LXC_STORAGE="$saved_lxc"
          SNIPPET_STORAGE="${saved_snippets:-local}"
          VZTMPL_STORAGE="${saved_vztmpl:-local}"
          success "Storage configuration loaded from previous run"
          return 0
        fi
      fi
    fi
  fi

  # Show all storage pools with their content types (sorted alphabetically)
  info "  Available storage pools:"
  echo "$STORAGE_JSON" | jq -r '[.[] | {storage, type, shared, content}] | sort_by(.storage) | .[] | "    \(.storage) (\(.type)) \(if .shared == 1 then "[shared]" else "[local]" end) content: \(.content)"'

  # Validate any overrides from bootstrap.yml against the live storage list.
  # Each override must (a) exist as a storage pool and (b) carry the right
  # content type. Fail loudly here rather than later in Packer/Terraform.
  if ! validateStorageOverrides "$STORAGE_JSON"; then
    return 1
  fi

  # Filter storage pools that can hold VM disk images
  local IMAGE_STORAGE
  IMAGE_STORAGE=$(echo "$STORAGE_JSON" | jq '[.[] | select(.content | contains("images"))]')

  # --- Auto-detect snippet and vztmpl storage (limited choices) ---
  # bootstrap.yml overrides take priority over auto-detection

  # Identify storage that supports snippets (needed for cloud-init cicustom)
  # Prefer shared snippet storage for clusters so templates work on any node
  # Not local — needed by generatePackerVarsFromBootstrap
  if [ -n "$STORAGE_SNIPPETS_OVERRIDE" ]; then
    SNIPPET_STORAGE="$STORAGE_SNIPPETS_OVERRIDE"
    info "  Snippet storage: $SNIPPET_STORAGE (from bootstrap.yml)"
  else
    SNIPPET_STORAGE=""
    if [ "$IS_CLUSTER" = "true" ]; then
      SNIPPET_STORAGE=$(echo "$STORAGE_JSON" | jq -r '[.[] | select((.content | contains("snippets")) and .shared == 1)] | first | .storage // empty')
    fi
    if [ -z "$SNIPPET_STORAGE" ]; then
      SNIPPET_STORAGE=$(echo "$STORAGE_JSON" | jq -r '[.[] | select(.content | contains("snippets"))] | first | .storage // empty')
    fi
    if [ -n "$SNIPPET_STORAGE" ]; then
      info "  Snippet storage: $SNIPPET_STORAGE$([ "$IS_CLUSTER" = "true" ] && echo " (shared)" || echo "")"
    else
      SNIPPET_STORAGE="local"
      warn "  No storage with 'snippets' content found — falling back to 'local'"
    fi
  fi

  # Identify storage that supports LXC templates (vztmpl)
  # Prefer shared storage for clusters so templates are accessible on all nodes
  # Not local — needed by downloadLXCTemplates
  if [ -n "$STORAGE_VZTMPL_OVERRIDE" ]; then
    VZTMPL_STORAGE="$STORAGE_VZTMPL_OVERRIDE"
    info "  LXC template storage: $VZTMPL_STORAGE (from bootstrap.yml)"
  else
    VZTMPL_STORAGE=""
    if [ "$IS_CLUSTER" = "true" ]; then
      VZTMPL_STORAGE=$(echo "$STORAGE_JSON" | jq -r '[.[] | select((.content | contains("vztmpl")) and .shared == 1)] | sort_by(.storage) | first | .storage // empty')
    fi
    if [ -z "$VZTMPL_STORAGE" ]; then
      VZTMPL_STORAGE=$(echo "$STORAGE_JSON" | jq -r '[.[] | select(.content | contains("vztmpl"))] | sort_by(.storage) | first | .storage // empty')
    fi
    if [ -n "$VZTMPL_STORAGE" ]; then
      info "  LXC template storage: $VZTMPL_STORAGE"
    else
      warn "  No storage with 'vztmpl' content found — LXC template downloads may fail"
    fi
  fi

  # --- Storage selection ---
  #
  # Priority: bootstrap.yml > cluster-info.json > interactive prompt
  # If bootstrap.yml has both templates and runtime, use them directly.
  # If cluster-info.json has saved selections, offer to keep them.
  # Otherwise, prompt interactively.

  local resolved_template="" resolved_vm="" resolved_lxc=""

  # Check bootstrap.yml first — explicit config skips all prompts
  if [ -n "$STORAGE_TEMPLATES_OVERRIDE" ] && [ -n "$STORAGE_RUNTIME_OVERRIDE" ]; then
    resolved_template="$STORAGE_TEMPLATES_OVERRIDE"
    resolved_vm="$STORAGE_RUNTIME_OVERRIDE"
    # LXC: use bootstrap.yml override if set, else fall back to runtime (or first block-level if runtime is file-level)
    if [ -n "$STORAGE_LXC_OVERRIDE" ]; then
      resolved_lxc="$STORAGE_LXC_OVERRIDE"
    else
      local runtime_type
      runtime_type=$(echo "$IMAGE_STORAGE" | jq -r --arg s "$resolved_vm" '.[] | select(.storage == $s) | .type // "lvm"')
      if [[ "$runtime_type" =~ ^(nfs|cifs|glusterfs)$ ]]; then
        # Runtime is file-level — pick first block-level storage
        resolved_lxc=$(echo "$IMAGE_STORAGE" | jq -r '[.[] | select(.type | test("^(nfs|cifs|glusterfs)$") | not)] | sort_by(.storage) | first | .storage // "local-lvm"')
      else
        resolved_lxc="$resolved_vm"
      fi
    fi
    TEMPLATE_STORAGE="$resolved_template"
    TEMPLATE_STORAGE_TYPE=$(echo "$IMAGE_STORAGE" | jq -r --arg s "$TEMPLATE_STORAGE" '.[] | select(.storage == $s) | .type // "lvm"')
    RUNTIME_STORAGE="$resolved_vm"
    LXC_STORAGE="$resolved_lxc"
    info "  Templates:       $TEMPLATE_STORAGE ($TEMPLATE_STORAGE_TYPE) — from bootstrap.yml"
    info "  Operational VMs: $RUNTIME_STORAGE — from bootstrap.yml"
    info "  Operational LXC: $LXC_STORAGE"
  else
    # Fall back to interactive selection with saved defaults

    local default_template="" default_vm="" default_lxc=""

    # Load previous selections as defaults
    if [ -f "$CLUSTER_INFO_FILE" ]; then
      default_template=$(jq -r '.storage.templates // empty' "$CLUSTER_INFO_FILE")
      default_vm=$(jq -r '.storage.runtime // empty' "$CLUSTER_INFO_FILE")
      default_lxc=$(jq -r '.storage.lxc // empty' "$CLUSTER_INFO_FILE")
    fi

    # bootstrap.yml partial overrides
    [ -z "$default_template" ] && [ -n "$STORAGE_TEMPLATES_OVERRIDE" ] && default_template="$STORAGE_TEMPLATES_OVERRIDE"
    [ -z "$default_vm" ] && [ -n "$STORAGE_RUNTIME_OVERRIDE" ] && default_vm="$STORAGE_RUNTIME_OVERRIDE"

    # Heuristic defaults
    if [ -z "$default_template" ]; then
      if [ "$IS_CLUSTER" = "true" ]; then
        default_template=$(echo "$IMAGE_STORAGE" | jq -r '[.[] | select(.shared == 1)] | sort_by(.storage) | first | .storage // empty')
      fi
      [ -z "$default_template" ] && default_template="local-lvm"
    fi
    [ -z "$default_vm" ] && default_vm="local-lvm"
    [ -z "$default_lxc" ] && default_lxc="local-lvm"

    # 1) Template storage
    _selectStorage "Select storage for Packer templates (VM images, LXC templates):" "$IMAGE_STORAGE" "$default_template"
    TEMPLATE_STORAGE="$_SELECTED_STORAGE"
    TEMPLATE_STORAGE_TYPE=$(echo "$IMAGE_STORAGE" | jq -r --arg s "$TEMPLATE_STORAGE" '.[] | select(.storage == $s) | .type // "lvm"')
    info "  Templates: $TEMPLATE_STORAGE ($TEMPLATE_STORAGE_TYPE)"

    # 2) Operational VM storage
    _selectStorage "Select storage for operational VMs (Nomad cluster, Kasm):" "$IMAGE_STORAGE" "$default_vm"
    RUNTIME_STORAGE="$_SELECTED_STORAGE"
    info "  Operational VMs: $RUNTIME_STORAGE"

    # 3) Operational LXC storage (file-level excluded)
    local LXC_CANDIDATES
    LXC_CANDIDATES=$(echo "$IMAGE_STORAGE" | jq '[.[] | select(.type | test("^(nfs|cifs|glusterfs)$") | not)]')
    local lxc_count
    lxc_count=$(echo "$LXC_CANDIDATES" | jq 'length')

    if [ "$lxc_count" -eq 1 ]; then
      LXC_STORAGE=$(echo "$LXC_CANDIDATES" | jq -r '.[0].storage')
      info "  Operational LXC: $LXC_STORAGE (only block-level option)"
    elif [ "$lxc_count" -gt 1 ]; then
      local lxc_default="$default_lxc"
      local lxc_default_type
      lxc_default_type=$(echo "$IMAGE_STORAGE" | jq -r --arg s "$lxc_default" '.[] | select(.storage == $s) | .type // "lvm"')
      if [[ "$lxc_default_type" =~ ^(nfs|cifs|glusterfs)$ ]]; then
        lxc_default="local-lvm"
      fi
      _selectStorage "Select storage for operational LXC containers (file-level storage excluded):" "$LXC_CANDIDATES" "$lxc_default"
      LXC_STORAGE="$_SELECTED_STORAGE"
      info "  Operational LXC: $LXC_STORAGE"
    else
      LXC_STORAGE="local-lvm"
      warn "  No block-level storage found for LXC — using local-lvm"
    fi
  fi

  # Save storage config to cluster-info.json
  SNIPPET_STORAGE="${SNIPPET_STORAGE:-local}"
  VZTMPL_STORAGE="${VZTMPL_STORAGE:-local}"

  local tmp; tmp=$(mktemp)
  jq --arg ts "$TEMPLATE_STORAGE" --arg tt "$TEMPLATE_STORAGE_TYPE" \
    --arg rs "$RUNTIME_STORAGE" --arg ls "$LXC_STORAGE" \
    --arg ss "$SNIPPET_STORAGE" --arg vs "$VZTMPL_STORAGE" \
    --argjson shared "$([ "$IS_CLUSTER" = "true" ] && echo "true" || echo "false")" \
    '.storage = {
      templates: $ts,
      templates_type: $tt,
      runtime: $rs,
      lxc: $ls,
      snippets: $ss,
      vztmpl: $vs,
      is_shared: $shared
    }' "$CLUSTER_INFO_FILE" > "$tmp" && mv "$tmp" "$CLUSTER_INFO_FILE"

  success "Storage selection complete"
}

# =============================================================================
# Network Bridge Discovery
# =============================================================================

# Discover available network bridges and validate the configured one.
# If no bridge is specified in bootstrap.yml, auto-detect the bridge
# with the default route.
#
# Globals set: NETWORK_BRIDGE (updated if auto-detected)
function discoverNetworkBridges() {
  doing "Discovering network bridges..."

  local SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR"

  # Get available bridges
  local BRIDGES
  BRIDGES=$(sshpass -p "$PROXMOX_PASS" ssh $SSH_OPTS root@"$PROXMOX_IP" \
    "pvesh get /nodes/\$(hostname)/network --output-format json 2>/dev/null | jq -r '[.[] | select(.type == \"bridge\")] | .[].iface'" 2>/dev/null)

  if [ -z "$BRIDGES" ]; then
    warn "Could not query network bridges — using ${NETWORK_BRIDGE:-vmbr0}"
    NETWORK_BRIDGE="${NETWORK_BRIDGE:-vmbr0}"
    return 0
  fi

  info "  Available bridges: $(echo $BRIDGES | tr '\n' ' ')"

  if [ -n "$NETWORK_BRIDGE" ]; then
    # Validate user-specified bridge exists
    if echo "$BRIDGES" | grep -q "^${NETWORK_BRIDGE}$"; then
      info "  Using configured bridge: $NETWORK_BRIDGE"
    else
      warn "  Configured bridge '$NETWORK_BRIDGE' not found — auto-detecting"
      NETWORK_BRIDGE=""
    fi
  fi

  if [ -z "$NETWORK_BRIDGE" ]; then
    # Auto-detect: use the bridge with the default route
    NETWORK_BRIDGE=$(sshpass -p "$PROXMOX_PASS" ssh $SSH_OPTS root@"$PROXMOX_IP" \
      "ip route show default | head -1 | awk '{print \$5}'" 2>/dev/null)

    # The default route device might be a bridge member, not the bridge itself
    # Check if it's in our bridge list
    if ! echo "$BRIDGES" | grep -q "^${NETWORK_BRIDGE}$"; then
      # Fall back to first available bridge
      NETWORK_BRIDGE=$(echo "$BRIDGES" | head -1)
    fi

    info "  Auto-detected bridge: $NETWORK_BRIDGE"
  fi

  # Save to cluster-info.json
  local tmp; tmp=$(mktemp)
  jq --arg bridge "$NETWORK_BRIDGE" '.network.selected_bridge = $bridge' "$CLUSTER_INFO_FILE" > "$tmp" && mv "$tmp" "$CLUSTER_INFO_FILE"

  success "Network bridge: $NETWORK_BRIDGE"
}

# =============================================================================
# API Token Creation
# =============================================================================

# Create the hashicorp@pam API user and token on Proxmox.
# This replaces the createHashicorpUser() function from proxmox/setup.sh.
#
# Globals read: PROXMOX_IP, PROXMOX_PASS, CLUSTER_NODE_IPS[]
# Writes: crypto/proxmox-credentials.json
function createAPIToken() {
  doing "Creating Proxmox API token..."

  local SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR"

  # Check if token already exists and is valid
  if [ -f "$CREDENTIALS_FILE" ]; then
    local EXISTING_SECRET
    EXISTING_SECRET=$(jq -r '.proxmox_api_token_secret // ""' "$CREDENTIALS_FILE")
    if [ -n "$EXISTING_SECRET" ] && [ "$EXISTING_SECRET" != "null" ] && [ "$EXISTING_SECRET" != "RETRIEVE_FROM_PROXMOX_OR_REGENERATE" ]; then
      info "  API credentials already exist at $CREDENTIALS_FILE"
      success "API token ready"
      return 0
    fi
  fi

  # Run on the primary node via SSH
  local TOKEN_OUTPUT
  TOKEN_OUTPUT=$(sshpass -p "$PROXMOX_PASS" ssh $SSH_OPTS root@"$PROXMOX_IP" bash <<'REMOTE_SCRIPT'
    USER="hashicorp@pam"
    ROLE="HashicorpBuild"
    TOKEN_NAME="hashicorp-token"

    # Clean up existing user/role/acl if present
    pveum user delete "$USER" 2>/dev/null || true
    pveum role delete "$ROLE" 2>/dev/null || true

    # Base build privileges (VMs, storage, SDN).
    # VM.GuestAgent.* = Packer needs guest agent access to discover VM IP for SSH
    BUILD_PRIVS="Sys.Audit,Sys.Console,Sys.Modify,Sys.PowerMgmt,SDN.Use,Pool.Allocate,Datastore.Allocate,Datastore.AllocateSpace,Datastore.AllocateTemplate,Datastore.Audit,VM.Allocate,VM.Audit,VM.Clone,VM.Config.CDROM,VM.Config.CPU,VM.Config.Cloudinit,VM.Config.Disk,VM.Config.HWType,VM.Config.Memory,VM.Config.Network,VM.Config.Options,VM.Console,VM.GuestAgent.Audit,VM.GuestAgent.Unrestricted,VM.Migrate,VM.PowerMgmt,VM.Snapshot"

    # User/permission administration — required so Terraform (Layer 1) can mint
    # per-service read-only tokens like pulse@pve: create the user + token
    # (Realm.AllocateUser, User.Modify) and assign its ACL (Permissions.Modify).
    ADMIN_PRIVS="Realm.AllocateUser,User.Modify,Permissions.Modify"

    # Proxmox blocks privilege escalation via ACL updates: to *grant* the
    # built-in PVEAuditor role at /, this token must itself hold every privilege
    # PVEAuditor contains. Read them live from the node so this stays correct
    # across PVE versions (Mapping.Audit exists on 8.x, not 7.x) instead of
    # hardcoding a list that drifts. Fallback covers a jq-less/empty read.
    AUDITOR_PRIVS=$(pveum role list --output-format json 2>/dev/null \
      | jq -r '(.[]|select(.roleid=="PVEAuditor")|.privs) | if type=="array" then join(",") else . end')
    [ -z "$AUDITOR_PRIVS" ] && AUDITOR_PRIVS="Sys.Audit,Datastore.Audit,VM.Audit,Pool.Audit,SDN.Audit"

    # Create role with required privileges (pveum de-duplicates)
    pveum role add "$ROLE" -privs "${BUILD_PRIVS},${ADMIN_PRIVS},${AUDITOR_PRIVS}"

    # Create user
    pveum user add "$USER" --enable 1

    # Grant role
    pveum aclmod / -user "$USER" -role "$ROLE"

    # Create API token (no privilege separation)
    TOKEN_JSON=$(pveum user token add "$USER" "$TOKEN_NAME" --privsep=0 --output-format json)
    TOKEN_SECRET=$(echo "$TOKEN_JSON" | jq -r '.value')

    echo "PROXMOX_TOKEN_INFO:${USER}!${TOKEN_NAME}:${TOKEN_SECRET}"
REMOTE_SCRIPT
  ) 2>/dev/null

  # Parse token from output
  local TOKEN_LINE
  TOKEN_LINE=$(echo "$TOKEN_OUTPUT" | grep "^PROXMOX_TOKEN_INFO:" | tail -1)

  if [ -z "$TOKEN_LINE" ]; then
    error "Failed to create API token"
    echo "$TOKEN_OUTPUT"
    return 1
  fi

  local TOKEN_ID TOKEN_SECRET
  TOKEN_ID=$(echo "$TOKEN_LINE" | cut -d: -f2)
  TOKEN_SECRET=$(echo "$TOKEN_LINE" | cut -d: -f3)

  # Save credentials
  mkdir -p "$CRYPTO_DIR"
  jq -n \
    --arg url "https://${PROXMOX_IP}:8006/api2/json" \
    --arg token_id "$TOKEN_ID" \
    --arg token_secret "$TOKEN_SECRET" \
    --arg created_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{
      proxmox_api_url: $url,
      proxmox_api_token_id: $token_id,
      proxmox_api_token_secret: $token_secret,
      created_at: $created_at
    }' > "$CREDENTIALS_FILE"

  chmod 600 "$CREDENTIALS_FILE"
  success "API token created and saved to $CREDENTIALS_FILE"
}

# =============================================================================
# Configuration Generation
# =============================================================================

# Generate terraform.tfvars from bootstrap + discovery data.
# Single clean write — replaces the old 25+ sed_inplace operations.
#
# Reads: cluster-info.json, crypto/proxmox-credentials.json, bootstrap.yml
# Writes: terraform/terraform.tfvars
function generateTfvarsFromBootstrap() {
  doing "Generating terraform.tfvars..."

  local TFVARS_FILE="${SCRIPT_DIR}/terraform/terraform.tfvars"

  # Load API credentials
  local API_URL API_TOKEN_ID API_TOKEN_SECRET
  if [ -f "$CREDENTIALS_FILE" ]; then
    API_URL=$(jq -r '.proxmox_api_url // ""' "$CREDENTIALS_FILE")
    API_TOKEN_ID=$(jq -r '.proxmox_api_token_id // ""' "$CREDENTIALS_FILE")
    API_TOKEN_SECRET=$(jq -r '.proxmox_api_token_secret // ""' "$CREDENTIALS_FILE")
  fi

  # Build the bpg/proxmox API token string: "user@realm!token=secret"
  local BPG_API_TOKEN="${API_TOKEN_ID}=${API_TOKEN_SECRET}"

  # Calculate DNS IPs from network CIDR
  # Convention: .3 = VIP, .4-.6 = DNS nodes, .7+ = services
  local BASE_IP CIDR_MASK
  BASE_IP=$(echo "$NETWORK_CIDR" | cut -d/ -f1 | sed 's/\.[0-9]*$//')
  CIDR_MASK=$(echo "$NETWORK_CIDR" | grep -oE '[0-9]+$')
  local DNS_PRIMARY="${BASE_IP}.4"

  # Resolver the lab's hosts and Nomad-VM containers should point at — follows
  # dns_backend, the same rule as setup.sh _labResolverTarget(). Default (pihole)
  # → the Pi-hole VIP; unifi → network.dns (else the gateway), since with the
  # UniFi backend no Pi-hole LXC is deployed and its VIP answers nothing. Emitted
  # as dns_resolver_ipv4 and consumed by the vm-nomad netplan switch so the
  # durable host resolver tracks whatever DNS provider the operator configured.
  local DNS_BACKEND_CHOICE DNS_RESOLVER
  DNS_BACKEND_CHOICE=$(yq -r '.dns_backend // "pihole"' "${SCRIPT_DIR}/bootstrap.yml" 2>/dev/null \
                       | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
  if [ "$DNS_BACKEND_CHOICE" = "unifi" ]; then
    DNS_RESOLVER="${NETWORK_DNS:-$NETWORK_GATEWAY}"
  else
    DNS_RESOLVER="$DNS_PRIMARY"
  fi

  # Build node IP map
  local NODE_IPS_HCL=""
  for i in "${!CLUSTER_NODES[@]}"; do
    NODE_IPS_HCL+="  ${CLUSTER_NODES[$i]} = \"${CLUSTER_NODE_IPS[$i]}\"\n"
  done

  # Build DNS main nodes list (one per cluster node, starting at .4)
  local DNS_NODES_HCL=""
  local dns_octet=4
  for i in "${!CLUSTER_NODES[@]}"; do
    local dns_ip="${BASE_IP}.${dns_octet}"
    DNS_NODES_HCL+="  {\n    hostname    = \"dns-$(printf '%02d' $((i+1)))\"\n    target_node = \"${CLUSTER_NODES[$i]}\"\n    ip          = \"${dns_ip}/${CIDR_MASK}\"\n    gw          = \"${NETWORK_GATEWAY}\"\n  },\n"
    dns_octet=$((dns_octet + 1))
  done

  # Build Nomad VM configs (3 nodes by convention, IPs at BASE.14/15/16,
  # spread across cluster nodes in round-robin). The vm-nomad module has
  # hardcoded defaults — we override them here so every cluster
  # gets IPs in its own subnet.
  local NOMAD_CONFIGS_HCL=""
  local nomad_octet=14

  # Sizing comes from bootstrap.yml so it survives a re-bootstrap. These used to
  # be hardcoded at 4/8192, which meant any resize made in the Proxmox UI was
  # silently reverted the next time option 1 regenerated terraform.tfvars.
  #
  # 8 GiB is tight in practice: eight service templates pin themselves to nomad01
  # (authentik, csi-controller, netbox-sync, pulse, uptime-kuma, docs,
  # samba-ad DC01, unifi-dns), and with only a few of them deployed Nomad was
  # already reserving 6.0 of 7.8 GiB there. The ceiling that bites first is
  # RESERVABLE memory — the scheduler refuses to place once reservations are
  # exhausted, well before the guest is under real memory pressure.
  local NOMAD_CORES NOMAD_MEMORY NOMAD_CPU_TYPE
  NOMAD_CORES=$(yamlGet "nomad.cores" 2>/dev/null || true)
  NOMAD_MEMORY=$(yamlGet "nomad.memory" 2>/dev/null || true)
  NOMAD_CPU_TYPE=$(yamlGet "nomad.cpu_type" 2>/dev/null || true)
  case "$NOMAD_CORES"    in ''|null) NOMAD_CORES=4 ;; esac
  case "$NOMAD_MEMORY"   in ''|null) NOMAD_MEMORY=8192 ;; esac
  case "$NOMAD_CPU_TYPE" in ''|null) NOMAD_CPU_TYPE="qemu64" ;; esac
  info "  Nomad VMs:    ${NOMAD_CORES} cores, ${NOMAD_MEMORY} MB, cpu ${NOMAD_CPU_TYPE} each"

  for i in 0 1 2; do
    local idx=$((i % ${#CLUSTER_NODES[@]}))
    local target_node="${CLUSTER_NODES[$idx]}"
    local nomad_ip="${BASE_IP}.${nomad_octet}"
    local nomad_name="nomad$(printf '%02d' $((i+1)))"
    local vm_id=$((905 + i))
    NOMAD_CONFIGS_HCL+="  \"${nomad_name}\" = { vm_id = ${vm_id}, name = \"${nomad_name}\", ip = \"${nomad_ip}\", cores = ${NOMAD_CORES}, memory = ${NOMAD_MEMORY}, sockets = 1, cpu_type = \"${NOMAD_CPU_TYPE}\", disk_size = \"100G\", vm_state = \"running\", target_node = \"${target_node}\", target_storage = \"${RUNTIME_STORAGE}\" }\n"
    nomad_octet=$((nomad_octet + 1))
  done

  # Build Kasm VM config — single node at BASE.20 by convention (matches
  # CLAUDE.md VMID 930 and the previous .120 default scheme on 10.1.50.0/24).
  #
  # Sizing comes from bootstrap.yml for the same reason the Nomad block above
  # does: these were hardcoded, so resizing kasm01 in the Proxmox UI was
  # silently reverted the next time option 1 regenerated terraform.tfvars.
  # cpu_type = "host" is worth setting on a loaded Kasm host — it exposes the
  # physical CPU's instruction set instead of the qemu64 baseline.
  local KASM_CORES KASM_MEMORY KASM_CPU_TYPE
  KASM_CORES=$(yamlGet "kasm.cores" 2>/dev/null || true)
  KASM_MEMORY=$(yamlGet "kasm.memory" 2>/dev/null || true)
  KASM_CPU_TYPE=$(yamlGet "kasm.cpu_type" 2>/dev/null || true)
  case "$KASM_CORES"    in ''|null) KASM_CORES=4 ;; esac
  case "$KASM_MEMORY"   in ''|null) KASM_MEMORY=8192 ;; esac
  case "$KASM_CPU_TYPE" in ''|null) KASM_CPU_TYPE="qemu64" ;; esac
  info "  Kasm VM:      ${KASM_CORES} cores, ${KASM_MEMORY} MB, cpu ${KASM_CPU_TYPE}"

  local KASM_CONFIGS_HCL=""
  KASM_CONFIGS_HCL="  \"kasm01\" = { vm_id = 930, name = \"kasm01\", ip = \"${BASE_IP}.20\", cores = ${KASM_CORES}, memory = ${KASM_MEMORY}, sockets = 1, cpu_type = \"${KASM_CPU_TYPE}\", disk_size = \"100G\", vm_state = \"running\", target_node = \"${CLUSTER_NODES[0]}\", target_storage = \"${RUNTIME_STORAGE}\" }\n"

  # Build-runner VM (Forgejo Actions, heavy image builds) — single node at
  # BASE.21 / VMID 935, placed on the second cluster node when there is one.
  local BUILDER_CONFIGS_HCL=""
  local builder_node="${CLUSTER_NODES[$((1 % ${#CLUSTER_NODES[@]}))]}"
  BUILDER_CONFIGS_HCL="  \"builder01\" = { vm_id = 935, name = \"builder01\", ip = \"${BASE_IP}.21\", cores = 8, memory = 16384, disk_size = \"200G\", vm_state = \"running\", target_node = \"${builder_node}\", target_storage = \"${RUNTIME_STORAGE}\" }\n"

  # Layer-1 deploy toggles are set by operators/menus AFTER generation, so
  # carry them forward from the existing file. Without this a regen silently
  # resets them to their variable defaults (false) and the next apply plans to
  # DESTROY the gated VMs. Add every new Layer-1 deploy_* flag here + below.
  _l1_preserve_bool() {
    local key="$1" default="$2" val=""
    if [ -f "$TFVARS_FILE" ]; then
      val=$(sed -n "s/^${key}[[:space:]]*=[[:space:]]*\\([a-z]*\\).*/\\1/p" "$TFVARS_FILE" 2>/dev/null | head -1)
    fi
    [ -z "$val" ] && val="$default"
    echo "$val"
  }
  local PREV_DEPLOY_KASM PREV_DEPLOY_PULSE PREV_DEPLOY_BUILDER
  PREV_DEPLOY_KASM=$(_l1_preserve_bool    "deploy_kasm"    "false")
  PREV_DEPLOY_PULSE=$(_l1_preserve_bool   "deploy_pulse"   "false")
  PREV_DEPLOY_BUILDER=$(_l1_preserve_bool "deploy_builder" "false")

  cat > "$TFVARS_FILE" <<EOF
# =============================================================================
# Terraform Variables — Auto-generated by bootstrap
# Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)
# Source: bootstrap.yml + cluster discovery
# =============================================================================

# Proxmox API (bpg/proxmox provider)
proxmox_endpoint  = "${API_URL}"
proxmox_api_token = "${BPG_API_TOKEN}"

# Target node (primary)
proxmox_target_node = "${PRIMARY_NODE}"

# DNS backend — single knob: "pihole" deploys the DNS LXCs and receives the
# records; "unifi" deploys neither and reconciles against the controller.
dns_backend = "$(yq -r '.dns_backend // "pihole"' "${SCRIPT_DIR}/bootstrap.yml" 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"

# Network
network_cidr             = "${NETWORK_CIDR}"
network_gateway_address  = "${NETWORK_GATEWAY}"
network_interface_bridge  = "${NETWORK_BRIDGE}"
bootstrap_dns            = "${NETWORK_GATEWAY}"

# DNS
dns_postfix     = "${DNS_POSTFIX}"
dns_primary_ipv4 = "${DNS_PRIMARY}"
# Active resolver per dns_backend (pihole VIP, or network.dns/gateway for unifi).
dns_resolver_ipv4 = "${DNS_RESOLVER}"

# Storage
template_storage = "${TEMPLATE_STORAGE}"
vm_storage       = "${RUNTIME_STORAGE}"
lxc_storage      = "${LXC_STORAGE}"
lxc_ostemplate   = "${VZTMPL_STORAGE}:vztmpl/${LXC_DEFAULT_TEMPLATE}"

# Proxmox cluster nodes
proxmox_node_ips = {
$(echo -e "$NODE_IPS_HCL")}

# DNS main cluster nodes
dns_main_nodes = [
$(echo -e "$DNS_NODES_HCL")]

# Nomad VM configs — IPs derived from network.cidr, target_node round-robin
nomad_vm_configs = {
$(echo -e "$NOMAD_CONFIGS_HCL")}

# Pulse monitoring — mints read-only pulse@pve token + writes secret/pulse
deploy_pulse = ${PREV_DEPLOY_PULSE}

# Kasm VM config — single node, IP derived from network.cidr
deploy_kasm = ${PREV_DEPLOY_KASM}
kasm_vm_configs = {
$(echo -e "$KASM_CONFIGS_HCL")}

# Build-runner VM (Forgejo Actions runner for heavy image builds)
deploy_builder = ${PREV_DEPLOY_BUILDER}
builder_vm_configs = {
$(echo -e "$BUILDER_CONFIGS_HCL")}

# HA Configuration (keepalived VIP)
$(
  local dns_ha_enabled dns_ha_vip dns_ha_router_id dns_ha_password
  local traefik_ha_enabled traefik_ha_vip traefik_ha_router_id traefik_ha_password

  dns_ha_enabled=$(yamlGet "ha_dns_enabled" 2>/dev/null || echo "false")
  dns_ha_vip=$(yamlGet "ha_dns_vip" 2>/dev/null || echo "")
  dns_ha_router_id=$(yamlGet "ha_dns_vrrp_router_id" 2>/dev/null || echo "51")
  dns_ha_password=$(yamlGet "ha_dns_vrrp_password" 2>/dev/null || echo "pihole-ha")

  traefik_ha_enabled=$(yamlGet "ha_traefik_enabled" 2>/dev/null || echo "false")
  traefik_ha_vip=$(yamlGet "ha_traefik_vip" 2>/dev/null || echo "")
  traefik_ha_router_id=$(yamlGet "ha_traefik_vrrp_router_id" 2>/dev/null || echo "53")
  traefik_ha_password=$(yamlGet "ha_traefik_vrrp_password" 2>/dev/null || echo "traefik-ha")

  if [ "$dns_ha_enabled" = "true" ] && [ -n "$dns_ha_vip" ]; then
    cat <<HAEOF
enable_dns_ha_vip      = true
dns_ha_vip_address     = "${dns_ha_vip}"
dns_ha_vrrp_router_id  = ${dns_ha_router_id}
dns_ha_vrrp_password   = "${dns_ha_password}"
HAEOF
  fi
  echo ""
  if [ "$traefik_ha_enabled" = "true" ] && [ -n "$traefik_ha_vip" ]; then
    cat <<HAEOF
nomad_traefik_ha_enabled        = true
nomad_traefik_ha_vip            = "${traefik_ha_vip}"
nomad_traefik_ha_vrrp_router_id = ${traefik_ha_router_id}
nomad_traefik_ha_vrrp_password  = "${traefik_ha_password}"
HAEOF
  fi
)

# Resource pool — every guest this project creates joins it, giving the
# pool-scoped backup job (lib/proxmox/backupJob.sh) a stable target.
resource_pool = "$(yq -r '.resource_pool // ""' "${SCRIPT_DIR}/bootstrap.yml" 2>/dev/null || true)"

# Vault — credentials written to terraform/vault.auto.tfvars after Vault deploys
# (empty defaults here so terraform validate works before Vault exists)
vault_address = ""
vault_token   = ""
EOF

  success "terraform.tfvars generated"
}

# Generate packer.auto.pkrvars.hcl from bootstrap + discovery data.
# Single clean write — replaces the old 12+ sed_inplace operations.
#
# Reads: cluster-info.json, crypto/proxmox-credentials.json, bootstrap.yml
# Writes: packer/packer.auto.pkrvars.hcl
function generatePackerVarsFromBootstrap() {
  doing "Generating packer.auto.pkrvars.hcl..."

  local PACKER_FILE="${SCRIPT_DIR}/packer/packer.auto.pkrvars.hcl"

  # Load API credentials
  local API_URL API_TOKEN_ID API_TOKEN_SECRET
  if [ -f "$CREDENTIALS_FILE" ]; then
    API_URL=$(jq -r '.proxmox_api_url // ""' "$CREDENTIALS_FILE")
    API_TOKEN_ID=$(jq -r '.proxmox_api_token_id // ""' "$CREDENTIALS_FILE")
    API_TOKEN_SECRET=$(jq -r '.proxmox_api_token_secret // ""' "$CREDENTIALS_FILE")
  fi

  # Load Vault address if available
  local VAULT_ADDR=""
  if [ -f "$VAULT_CREDENTIALS_FILE" ]; then
    VAULT_ADDR=$(jq -r '.vault_address // ""' "$VAULT_CREDENTIALS_FILE")
  fi

  # Load service passwords if available
  local ROOT_PASS="changeme123" TEMPLATE_PASS="changeme123"
  local PASSWORDS_FILE="$CRYPTO_DIR/service-passwords.json"
  if [ -f "$PASSWORDS_FILE" ]; then
    ROOT_PASS=$(jq -r '.packer_root_password // "changeme123"' "$PASSWORDS_FILE")
    TEMPLATE_PASS=$(jq -r '.template_password // "changeme123"' "$PASSWORDS_FILE")
  fi

  cat > "$PACKER_FILE" <<EOF
# =============================================================================
# Packer Variables — Auto-generated by bootstrap
# Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)
# Source: bootstrap.yml + cluster discovery
# =============================================================================

# Proxmox API
proxmox_url           = "${API_URL}"
proxmox_node          = "${PRIMARY_NODE}"
proxmox_token_id      = "${API_TOKEN_ID}"
proxmox_token_secret  = "${API_TOKEN_SECRET}"

# DNS
dns_postfix = "${DNS_POSTFIX}"
dns_server  = "${NETWORK_DNS}"
# Use DoT (Cloudflare/Quad9) for Pi-hole/Unbound upstream by default.
# Set network.dns_use_dot to false in bootstrap.yml on networks that
# block outbound 853/tcp (e.g. some corp/iot segments) — Unbound will
# fall back to plain UDP/53 against bootstrap_dns instead.
dns_use_dot = $(yq -r '.network.dns_use_dot // true' "${SCRIPT_DIR}/bootstrap.yml" 2>/dev/null || echo "true")

# Storage
template_storage      = "${TEMPLATE_STORAGE}"
template_storage_type = "${TEMPLATE_STORAGE_TYPE}"

# Network
network_bridge = "${NETWORK_BRIDGE}"

# Cloud-init snippet storage (shared — for qemu-guest-agent install)
snippet_storage = "${SNIPPET_STORAGE}"

# Template credentials
root_password = "${ROOT_PASS}"
ssh_password  = "${TEMPLATE_PASS}"

# Vault PKI (for root CA during builds — empty until Vault is deployed)
vault_addr = "${VAULT_ADDR}"
EOF

  chmod 600 "$PACKER_FILE"
  success "packer.auto.pkrvars.hcl generated"
}

# =============================================================================
# LXC Template Download
# =============================================================================

# Download a single LXC template with progress display.
# Uses sshRun (enterprise SSH key) — called after bootstrap when keys are distributed.
# Arguments: $1=node_ip, $2=node_name, $3=storage, $4=search_pattern, $5=filename
# Returns: 0 on success (template verified), 1 on failure
function _downloadOneTemplate() {
  local node_ip="$1" node_name="$2" storage="$3" pattern="$4" filename="$5"
  local display_name="${filename%%_*}"  # e.g. "debian-12-standard"

  # Check if already present
  local template_list
  template_list=$(sshRun "$REMOTE_USER" "$node_ip" "pveam list ${storage}" 2>/dev/null | tail -n +2) || template_list=""

  if echo "$template_list" | grep -q "$pattern"; then
    success "    $display_name — already present"
    return 0
  fi

  # Download (capture output to log, show spinner)
  doing "    $display_name — downloading..."
  local log_file
  log_file=$(mktemp)

  sshRun "$REMOTE_USER" "$node_ip" "pveam download ${storage} $filename 2>&1" > "$log_file" 2>&1 || true

  # Verify the template actually landed — don't trust exit codes
  local verify_list
  verify_list=$(sshRun "$REMOTE_USER" "$node_ip" "pveam list ${storage}" 2>/dev/null | tail -n +2) || verify_list=""

  if echo "$verify_list" | grep -q "$pattern"; then
    success "    $display_name — done"
    rm -f "$log_file"
    return 0
  fi

  # Exact filename failed — try latest available version
  warn "    $display_name — exact version not found, trying latest..."
  local latest
  latest=$(sshRun "$REMOTE_USER" "$node_ip" \
    "pveam available --section system 2>/dev/null | grep '$pattern' | awk '{print \$2}' | tail -1" 2>/dev/null)

  if [ -n "$latest" ]; then
    sshRun "$REMOTE_USER" "$node_ip" "pveam download ${storage} $latest 2>&1" > "$log_file" 2>&1 || true

    verify_list=$(sshRun "$REMOTE_USER" "$node_ip" "pveam list ${storage}" 2>/dev/null | tail -n +2) || verify_list=""

    if echo "$verify_list" | grep -q "$pattern"; then
      success "    $display_name — done ($latest)"
      rm -f "$log_file"
      return 0
    fi
  fi

  # Failed — show the download log so user can see why
  error "    $display_name — download failed"
  if [ -s "$log_file" ]; then
    warn "    Download output:"
    sed 's/^/      /' "$log_file"
  fi
  rm -f "$log_file"
  return 1
}

# Download required LXC templates (Debian for Pi-hole containers).
# Uses enterprise SSH key — must be called after bootstrap distributes keys.
# Uses shared storage detection to avoid redundant downloads on clusters.
#
# Globals read: REMOTE_USER, CLUSTER_NODES[], CLUSTER_NODE_IPS[],
#               LXC_TEMPLATES[], VZTMPL_STORAGE
function downloadLXCTemplates() {
  doing "Downloading LXC templates..."

  # Load VZTMPL_STORAGE from cluster-info.json if not set
  if [ -z "${VZTMPL_STORAGE:-}" ] && [ -f "$CLUSTER_INFO_FILE" ]; then
    VZTMPL_STORAGE=$(jq -r '.storage.vztmpl // "local"' "$CLUSTER_INFO_FILE")
  fi
  local STORAGE="${VZTMPL_STORAGE:-local}"

  # Ensure cluster context is loaded
  if [ ${#CLUSTER_NODE_IPS[@]} -eq 0 ]; then
    ensureClusterContext || return 1
  fi

  # Update the template index first (once, on primary node)
  sshRun "$REMOTE_USER" "${CLUSTER_NODE_IPS[0]}" "pveam update" >/dev/null 2>&1 || warn "  Could not update template index"

  # Detect if storage is shared (only need to download once)
  local check_all=true
  local storage_shared
  storage_shared=$(sshRun "$REMOTE_USER" "${CLUSTER_NODE_IPS[0]}" \
    "pvesh get /storage/${STORAGE} --output-format json 2>/dev/null | jq -r '.shared // 0'" 2>/dev/null)
  if [ "$storage_shared" = "1" ]; then
    check_all=false
    info "  Storage '$STORAGE' is shared — downloading to primary node only"
  fi

  local any_failed=false

  for i in "${!CLUSTER_NODE_IPS[@]}"; do
    local NODE_IP="${CLUSTER_NODE_IPS[$i]}"
    local NODE_NAME="${CLUSTER_NODES[$i]}"

    # For shared storage, skip nodes after the first
    if [ "$check_all" = false ] && [ "$i" -gt 0 ]; then
      continue
    fi

    info "  $NODE_NAME ($NODE_IP):"

    for entry in "${LXC_TEMPLATES[@]}"; do
      local pattern="${entry%%|*}"
      local filename="${entry##*|}"

      if ! _downloadOneTemplate "$NODE_IP" "$NODE_NAME" "$STORAGE" "$pattern" "$filename"; then
        any_failed=true
      fi
    done
  done

  if [ "$any_failed" = true ]; then
    error "  Some templates failed to download. Check DNS/internet on your Proxmox nodes."
    return 1
  fi

  success "LXC templates ready"
}

# =============================================================================
# Main Bootstrap Flow
# =============================================================================

# Run the full bootstrap sequence: read config → discover → generate
function runBootstrap() {
  cat <<EOF

############################################################################
Proxmox Lab Bootstrap

Reading bootstrap.yml, discovering cluster topology, and generating
configuration for Terraform and Packer.
#############################################################################

EOF

  _bootstrap_init_vars

  # Remove completion marker — must finish all steps to re-mark as complete
  rm -f "$SCRIPT_DIR/.bootstrap-complete"

  # Remove stale Vault files from previous deployments — if Vault
  # doesn't exist yet, these would make Terraform/Packer try to connect to it
  if [ -f "$SCRIPT_DIR/terraform/vault.auto.tfvars" ]; then
    warn "Removing stale vault.auto.tfvars from previous deployment"
    rm -f "$SCRIPT_DIR/terraform/vault.auto.tfvars"
  fi
  # vault-credentials.json holds the ONLY copy of the unseal key and root
  # token. Deleting it unconditionally turned a plain re-run of option 1 into
  # total Vault data loss: initAndUnsealVault then found an initialized Vault
  # with no key, took its "previous deployment failed" branch, wiped the Raft
  # store on all three peers and re-initialised. Every secret went with it.
  #
  # So only discard it when it cannot be the key to a live Vault, and move it
  # aside rather than deleting, so even a wrong call here stays recoverable.
  if [ -f "$VAULT_CREDENTIALS_FILE" ]; then
    local _vault_addr _vault_init
    _vault_addr=$(jq -r '.vault_address // ""' "$VAULT_CREDENTIALS_FILE" 2>/dev/null)
    _vault_init=""
    if [ -n "$_vault_addr" ]; then
      _vault_init=$(curl -sk --connect-timeout 3 --max-time 6 \
                      "${_vault_addr}/v1/sys/seal-status" 2>/dev/null \
                    | jq -r '.initialized' 2>/dev/null)
    fi

    if [ "$_vault_init" = "true" ]; then
      info "Keeping vault-credentials.json — Vault at $_vault_addr is initialized"
      info "  and this file holds its only unseal key. Discarding it would force"
      info "  a wipe-and-reinit and lose every secret."
    else
      local _bak="${VAULT_CREDENTIALS_FILE}.bak-$(date -u +%Y%m%dT%H%M%SZ)"
      warn "Vault at ${_vault_addr:-unknown} is not initialized (${_vault_init:-unreachable})"
      warn "  Moving vault-credentials.json aside: $(basename "$_bak")"
      mv -f "$VAULT_CREDENTIALS_FILE" "$_bak" 2>/dev/null || rm -f "$VAULT_CREDENTIALS_FILE"
    fi
  fi

  readBootstrapConfig || return 1
  # Validate NAS reachability + pool existence before doing anything
  # destructive. A bad NAS config caught here saves 10+ min of failed
  # deploys downstream.
  validateNASStorage || return 1
  discoverCluster || return 1
  verifyClusterInternet || return 1
  discoverStorage || return 1
  discoverNetworkBridges || return 1
  createAPIToken || return 1
  # Distribute the labenterpriseadmin SSH key to every cluster member so
  # subsequent steps (downloadLXCTemplates, packer/terraform-driven SSH
  # against secondary nodes) can use key auth. Has to happen *before*
  # downloadLXCTemplates which uses sshRun().
  PROXMOX_HOST="${PROXMOX_HOST:-$PROXMOX_IP}"
  distributeSSHKeys || return 1
  # Generate service passwords *before* tfvars/pkrvars so they aren't
  # left at the changeme123 placeholder on a fresh deployment.
  generateServicePasswords || return 1
  generateTfvarsFromBootstrap || return 1
  generatePackerVarsFromBootstrap || return 1
  # DNS LXC containers (lxc-pihole) reference debian-12-standard*.tar.zst
  # at the configured vztmpl storage. Without this download, Layer 1
  # apply fails with: "volume '<storage>:vztmpl/debian-12-standard...' does not exist"
  downloadLXCTemplates || return 1

  # Mark bootstrap as successfully completed
  date -u +%Y-%m-%dT%H:%M:%SZ > "$SCRIPT_DIR/.bootstrap-complete"

  echo
  success "Bootstrap complete!"
  info "  Cluster:   ${#CLUSTER_NODES[@]} node(s) (${IS_CLUSTER})"
  info "  Storage:   templates=$TEMPLATE_STORAGE, runtime=$RUNTIME_STORAGE, lxc=$LXC_STORAGE"
  info "  Bridge:    $NETWORK_BRIDGE"
  info "  DNS:       $DNS_POSTFIX"
  info "  Terraform: terraform/terraform.tfvars"
  info "  Packer:    packer/packer.auto.pkrvars.hcl"
  echo
}
