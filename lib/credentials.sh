#!/usr/bin/env bash

# credentials.sh - Password generation for the Packer template builds
#
# Scope is deliberately narrow. Vault is the source of truth for every service
# credential, and terraform/services/vault-secrets.tf generates and writes them
# (random_password + vault_kv_secret_v2). The only passwords that cannot come
# from there are the ones Packer needs, because the templates are built before
# Vault exists: they live in crypto/service-passwords.json and are emitted into
# packer.auto.pkrvars.hcl by generatePackerVarsFromBootstrap().
#
# Do not add a service credential here. A second copy of a password Vault
# already owns diverges from it silently and hands the operator a value that
# does not work — which is exactly what the authentik_admin_password,
# pihole_*, kasm_* and config/* copies removed from this file did.

# Generate a strong random password
# Arguments:
#   $1 - length (optional, default: 24)
# Returns: Password string (alphanumeric + special chars)
function generatePassword() {
  local length="${1:-24}"
  # Generate extra bytes to account for filtering, then take exact length
  openssl rand -base64 48 | tr -dc 'a-zA-Z0-9!@#$%^&*' | head -c "$length"
}

# Generate and save the Packer build passwords to crypto/service-passwords.json
# This function is idempotent - it will not regenerate existing passwords.
#
# Globals read: CRYPTO_DIR
# Arguments: None
# Returns: 0 on success
#
# Side effects:
#   - Creates crypto/service-passwords.json with 600 permissions
function generateServicePasswords() {
  local PASSWORDS_FILE="$CRYPTO_DIR/service-passwords.json"

  # Don't regenerate if file exists (idempotent)
  if [ -f "$PASSWORDS_FILE" ]; then
    info "Service passwords already exist at $PASSWORDS_FILE"
    return 0
  fi

  # Ensure crypto directory exists
  mkdir -p "$CRYPTO_DIR"

  doing "Generating service passwords..."

  # packer_root_password -> pkrvars root_password (root login in the templates)
  # template_password    -> pkrvars ssh_password  (Packer's SSH login)
  local PACKER_ROOT=$(generatePassword 16)
  local TEMPLATE_PASS=$(generatePassword 16)

  jq -n \
    --arg packer_root "$PACKER_ROOT" \
    --arg template_pass "$TEMPLATE_PASS" \
    '{
      packer_root_password: $packer_root,
      template_password: $template_pass,
      generated_at: (now | todate)
    }' > "$PASSWORDS_FILE"

  chmod 600 "$PASSWORDS_FILE"
  success "Service passwords saved to $PASSWORDS_FILE"
}
