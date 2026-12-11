#!/usr/bin/env bash

# unsealVault - Unseal Vault using stored credentials
#
# Prerequisites:
#   - Vault deployed and running
#   - Credentials saved in VAULT_CREDENTIALS_FILE
#
# Globals read: VAULT_CREDENTIALS_FILE, VM_USER
# Arguments: None
# Returns: 0 on success (or already unsealed), 1 on failure

function unsealVault() {
  doing "Checking Vault seal status..."

  # Check if credentials file exists
  if [ ! -f "$VAULT_CREDENTIALS_FILE" ]; then
    error "Vault credentials file not found: $VAULT_CREDENTIALS_FILE"
    info "Deploy Vault first (option 8) to generate credentials."
    return 1
  fi

  # Read Vault address from credentials file
  local VAULT_ADDR
  VAULT_ADDR=$(jq -r '.vault_address // empty' "$VAULT_CREDENTIALS_FILE")

  if [ -z "$VAULT_ADDR" ]; then
    error "Could not read vault_address from credentials file"
    return 1
  fi

  # Check current seal status
  local HEALTH_RESPONSE
  HEALTH_RESPONSE=$(curl -skf --connect-timeout 5 --max-time 10 \
    "${VAULT_ADDR}/v1/sys/health?uninitcode=200&sealedcode=200" 2>/dev/null)

  if [ -z "$HEALTH_RESPONSE" ]; then
    error "Cannot connect to Vault at $VAULT_ADDR"
    info "Ensure Vault is running: nomad job status vault"
    return 1
  fi

  # jq's `//` coalesces null OR false, so `.sealed // true` returns
  # "true" even when Vault is unsealed. Read raw and treat empty as
  # still-sealed.
  local IS_SEALED
  IS_SEALED=$(echo "$HEALTH_RESPONSE" | jq -r '.sealed' 2>/dev/null)
  [ -z "$IS_SEALED" ] || [ "$IS_SEALED" = "null" ] && IS_SEALED="true"

  if [ "$IS_SEALED" = "false" ]; then
    success "Vault is already unsealed"
    return 0
  fi

  # Vault is sealed, attempt to unseal
  doing "Vault is sealed, attempting to unseal..."

  local UNSEAL_KEY
  UNSEAL_KEY=$(jq -r '.unseal_key // empty' "$VAULT_CREDENTIALS_FILE")

  if [ -z "$UNSEAL_KEY" ]; then
    error "Could not read unseal_key from credentials file"
    return 1
  fi

  local UNSEAL_RESPONSE
  UNSEAL_RESPONSE=$(curl -skf --connect-timeout 5 --max-time 10 -X PUT \
    "${VAULT_ADDR}/v1/sys/unseal" \
    -H "Content-Type: application/json" \
    -d "{\"key\": \"$UNSEAL_KEY\"}" 2>&1)

  if echo "$UNSEAL_RESPONSE" | jq -e '.sealed == false' >/dev/null 2>&1; then
    success "Vault unsealed successfully"
    return 0
  else
    error "Failed to unseal Vault"
    echo "$UNSEAL_RESPONSE" | jq . 2>/dev/null || echo "$UNSEAL_RESPONSE"
    return 1
  fi
}

# Check if Vault is sealed
# Returns: 0 if unsealed, 1 if sealed or error
function isVaultSealed() {
  if [ ! -f "$VAULT_CREDENTIALS_FILE" ]; then
    return 1
  fi

  local VAULT_ADDR
  VAULT_ADDR=$(jq -r '.vault_address // empty' "$VAULT_CREDENTIALS_FILE")

  if [ -z "$VAULT_ADDR" ]; then
    return 1
  fi

  local HEALTH_RESPONSE
  HEALTH_RESPONSE=$(curl -skf --connect-timeout 5 --max-time 10 \
    "${VAULT_ADDR}/v1/sys/health" 2>/dev/null)

  if [ -z "$HEALTH_RESPONSE" ]; then
    return 1
  fi

  # See note above: read raw, don't coalesce false to true.
  local IS_SEALED
  IS_SEALED=$(echo "$HEALTH_RESPONSE" | jq -r '.sealed' 2>/dev/null)
  [ -z "$IS_SEALED" ] || [ "$IS_SEALED" = "null" ] && IS_SEALED="true"

  [ "$IS_SEALED" = "true" ]
}

# Walk every Vault instance in the Raft cluster and unseal each.
# Idempotent — already-unsealed instances return 200 with no change.
# Used after first init (the leader is unsealed but peers come up sealed)
# and after a TLS rollover (all 3 reseal on container restart).
#
# Arguments: $1 = protocol (http or https — defaults to https)
# Reads vault IPs from terraform.tfvars nomad_vm_configs.
# Final gate before a deploy claims success.
#
# Why this exists: setup.sh unseals right after the TLS flip and then keeps
# working — re-applying Layer 2, restarting Nomad for the Vault address, placing
# service jobs. Any of that can bounce the Vault allocs, and a restarted Vault
# comes back SEALED. The deploy then printed "Deployment complete!" over a
# cluster where every peer was sealed, which silently broke every job whose
# templates read from Vault: Traefik died on secret/data/traefik-acme and
# Authentik's tasks never started. Observed 2026-11-01.
#
# So verify at the END, not only at the flip, and fail loudly rather than
# reporting success over a sealed cluster.
# True when ANY Vault peer reports itself active (HTTP 200 on /sys/health).
function _vaultClusterHasLeader() {
  local proto="${1:-https}" ip code
  for ip in $(_vaultPeerIPs 2>/dev/null); do
    code=$(curl -sk -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 \
             "${proto}://${ip}:8200/v1/sys/health" 2>/dev/null)
    [ "$code" = "200" ] && return 0
  done
  return 1
}

# waitForVaultActive <proto> <ip> [tries]
# Wait until Vault has an ACTIVE node, not merely an unsealed one.
#
# /v1/sys/health encodes exactly this distinction in its status code:
#   200  initialized, unsealed and ACTIVE (a leader exists)
#   429  unsealed but STANDBY
#   472  DR standby        473  performance standby
#   501  not initialized   503  sealed
#
# Unsealing returns before Raft has finished electing a leader, so a gate that
# only checks sealed=false lets Terraform through too early and the Vault
# provider fails its very first call:
#   GET /v1/auth/token/lookup-self -> 500
#   "local node not active but active cluster node not found"
# That is what broke the post-TLS-flip Layer 2 re-apply: Vault restarted with
# TLS, all three peers unsealed, and the apply started during the election.
function waitForVaultActive() {
  local proto="${1:-https}" ip="$2" tries="${3:-60}"
  [ -z "$ip" ] && { warn "waitForVaultActive: no IP given — skipping"; return 0; }

  doing "Waiting for an active Vault node on ${proto}://${ip}:8200..."
  local i code=""
  for ((i = 1; i <= tries; i++)); do
    code=$(curl -sk -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 \
             "${proto}://${ip}:8200/v1/sys/health" 2>/dev/null)
    case "$code" in
      200) success "Vault is active (leader elected)"; return 0 ;;
      429) # This node is a standby. That is fine on its own: a Vault standby
           # forwards both reads AND writes to the active node, verified
           # against this cluster with token/lookup-self and a KV write
           # through a 429 peer. The condition we actually need is that the
           # CLUSTER has a leader, not that this particular IP is it — the
           # leader often lands on nomad02, and gating on nomad01 alone would
           # spin for the full timeout and fail a perfectly healthy deploy.
           if _vaultClusterHasLeader "$proto"; then
             success "Vault is active (leader elected on another peer; this node forwards)"
             return 0
           fi
           [ $((i % 5)) -eq 0 ] && info "  unsealed but standby — no leader on any peer yet (${i}/${tries})" ;;
      503) [ $((i % 5)) -eq 0 ] && info "  still sealed (${i}/${tries})" ;;
      501) [ $((i % 5)) -eq 0 ] && info "  not initialized yet (${i}/${tries})" ;;
      *)   [ $((i % 5)) -eq 0 ] && info "  HTTP ${code:-no response} (${i}/${tries})" ;;
    esac
    sleep 2
  done

  error "Vault never reported an active node (last HTTP ${code:-none})"
  info  "  Terraform's Vault provider fails its token lookup until a leader exists."
  info  "  Check: nomad alloc logs -job vault | tail -40"
  return 1
}

function verifyVaultUnsealed() {
  local proto="${1:-https}"
  doing "Verifying Vault is unsealed on every peer..."

  local ips
  ips=$(_vaultPeerIPs) || true
  if [ -z "$ips" ]; then
    warn "  Could not determine Vault peer IPs — skipping final seal check"
    return 0
  fi

  local sealed_any=false ip state
  # Read .sealed with has(), never `.sealed // "unknown"`: jq's // is
  # null-OR-FALSE, so an UNSEALED Vault (sealed:false) came back "unknown" and
  # every healthy peer was reported "unreachable", then "still sealed" after a
  # successful re-unseal. That printed a red failure over a perfectly good
  # Vault. The same trap is called out for `// true` at the top of this file.
  for ip in $ips; do
    state=$(curl -sk --max-time 5 "${proto}://${ip}:8200/v1/sys/seal-status" 2>/dev/null \
            | jq -r 'if has("sealed") then .sealed else "unknown" end' 2>/dev/null)
    case "$state" in
      false) info  "  ${ip}: unsealed" ;;
      true)  warn  "  ${ip}: SEALED"; sealed_any=true ;;
      *)     warn  "  ${ip}: unreachable"; sealed_any=true ;;
    esac
  done

  [ "$sealed_any" = false ] && { success "All Vault peers unsealed"; return 0; }

  doing "  Re-unsealing..."
  unsealAllVaults "$proto" || true

  sealed_any=false
  for ip in $ips; do
    state=$(curl -sk --max-time 5 "${proto}://${ip}:8200/v1/sys/seal-status" 2>/dev/null \
            | jq -r 'if has("sealed") then .sealed else "unknown" end' 2>/dev/null)
    [ "$state" = "false" ] || { warn "  ${ip}: still sealed"; sealed_any=true; }
  done

  if [ "$sealed_any" = true ]; then
    error "Vault is still sealed after a second attempt — jobs reading from Vault will fail"
    info  "  Unseal by hand, then re-run: ./setup.sh --dev → d5"
    return 1
  fi
  success "All Vault peers unsealed (recovered)"
  return 0
}

# Shared peer-IP lookup, so verifyVaultUnsealed and unsealAllVaults cannot
# disagree about which hosts make up the cluster.
function _vaultPeerIPs() {
  awk '/nomad_vm_configs/,/^}/' "$SCRIPT_DIR/terraform/terraform.tfvars" 2>/dev/null \
    | grep -oE '"nomad[0-9]+".*ip = "[^"]+"' \
    | grep -oE 'ip = "[^"]+"' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+'
}

function unsealAllVaults() {
  local proto="${1:-https}"
  if [ ! -f "$VAULT_CREDENTIALS_FILE" ]; then
    error "Cannot unseal cluster — credentials file missing"
    return 1
  fi
  local UNSEAL_KEY
  UNSEAL_KEY=$(jq -r '.unseal_key // empty' "$VAULT_CREDENTIALS_FILE")
  if [ -z "$UNSEAL_KEY" ]; then
    error "unseal_key missing from $VAULT_CREDENTIALS_FILE"
    return 1
  fi

  # Pull Nomad VM IPs from Layer 1 tfvars (where bootstrap wrote them)
  local vault_ips
  vault_ips=$(awk '/nomad_vm_configs/,/^}/' "$SCRIPT_DIR/terraform/terraform.tfvars" 2>/dev/null \
    | grep -oE '"nomad[0-9]+".*ip = "[^"]+"' \
    | grep -oE 'ip = "[^"]+"' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+')
  if [ -z "$vault_ips" ]; then
    error "Could not parse nomad_vm_configs from terraform.tfvars"
    return 1
  fi

  doing "Unsealing all Vault instances (Raft cluster)..."
  local all_ok=true
  for ip in $vault_ips; do
    local addr="${proto}://${ip}:8200"
    # Wait briefly for this instance to be reachable
    local reachable=false
    for i in {1..30}; do
      if curl -sk --connect-timeout 2 --max-time 3 \
           "${addr}/v1/sys/seal-status" >/dev/null 2>&1; then
        reachable=true
        break
      fi
      sleep 2
    done
    if [ "$reachable" != true ]; then
      warn "  ${ip}: not reachable, skipping"
      all_ok=false
      continue
    fi

    # Already unsealed?
    # NOTE: read .sealed raw — `// true` would coalesce a real `false`
    # (Vault unsealed) to "true" because jq's `//` is null-OR-false.
    # See unsealVault.sh:43 above for the same pattern explained.
    local sealed
    sealed=$(curl -sk --max-time 5 "${addr}/v1/sys/seal-status" 2>/dev/null \
              | jq -r '.sealed' 2>/dev/null)
    [ -z "$sealed" ] || [ "$sealed" = "null" ] && sealed="true"
    if [ "$sealed" = "false" ]; then
      info "  ${ip}: already unsealed"
      continue
    fi

    # POST unseal, retry up to 3 times
    local opened=false
    for attempt in 1 2 3; do
      curl -sk --max-time 10 -X PUT "${addr}/v1/sys/unseal" \
        -H "Content-Type: application/json" \
        -d "{\"key\": \"$UNSEAL_KEY\"}" >/dev/null 2>&1
      sleep 2
      sealed=$(curl -sk --max-time 5 "${addr}/v1/sys/seal-status" 2>/dev/null \
                | jq -r '.sealed' 2>/dev/null)
      [ -z "$sealed" ] || [ "$sealed" = "null" ] && sealed="true"
      if [ "$sealed" = "false" ]; then
        opened=true
        break
      fi
      sleep 3
    done
    if [ "$opened" = true ]; then
      info "  ${ip}: ✓ unsealed"
    else
      error "  ${ip}: failed to unseal after 3 attempts"
      all_ok=false
    fi
  done

  if [ "$all_ok" = true ]; then
    success "All Vault instances unsealed"
    return 0
  else
    warn "Some Vault instances are still sealed — see above"
    return 1
  fi
}

# Get Vault address from credentials file
function getVaultAddress() {
  if [ -f "$VAULT_CREDENTIALS_FILE" ]; then
    jq -r '.vault_address // empty' "$VAULT_CREDENTIALS_FILE"
  fi
}

# Get Vault root token from credentials file
function getVaultRootToken() {
  if [ -f "$VAULT_CREDENTIALS_FILE" ]; then
    jq -r '.root_token // empty' "$VAULT_CREDENTIALS_FILE"
  fi
}

# Get Nomad integration token from credentials file
function getNomadVaultToken() {
  if [ -f "$VAULT_CREDENTIALS_FILE" ]; then
    jq -r '.nomad_token // empty' "$VAULT_CREDENTIALS_FILE"
  fi
}
