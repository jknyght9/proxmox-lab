# =============================================================================
# Traefik ACME credentials — provider secrets for DNS-01
#
# The credentials never reach the jobspec. They land in Vault here, and the
# Traefik job pulls them at runtime through its existing WIF role, rendering
# them straight into the task environment. Adding a provider (route53,
# azuredns, ...) needs no change to this file — only different keys in
# bootstrap.yml's traefik_acme.credentials map.
# =============================================================================

locals {
  # Let's Encrypt endpoints. An explicit traefik_acme_ca_server wins, so a
  # different CA (ZeroSSL, Buypass, an internal step-ca) just works.
  acme_ca_server = (
    var.traefik_acme_ca_server != "" ? var.traefik_acme_ca_server :
    var.traefik_acme_staging ? "https://acme-staging-v02.api.letsencrypt.org/directory" :
    "https://acme-v02.api.letsencrypt.org/directory"
  )

  # Credentials come from exactly one of two sources: an inline map (written to
  # secret/traefik-acme below) or that same secret pre-placed in Vault by the
  # operator (read by Traefik's existing template stanza, never seen by
  # Terraform).
  acme_creds_inline = length(var.traefik_acme_credentials) > 0
  acme_creds_vault  = var.traefik_acme_credentials_in_vault

  # Only meaningful when the resolver is on AND a credential source was supplied.
  acme_active = var.traefik_acme_enabled && (local.acme_creds_inline || local.acme_creds_vault)
}

resource "vault_kv_secret_v2" "traefik_acme" {
  # Only when credentials are given inline. With the Vault-path source the
  # secret already exists and Terraform must not read or rewrite it.
  count = var.traefik_acme_enabled && local.acme_creds_inline ? 1 : 0
  mount = vault_mount.secret.path
  name  = "traefik-acme"

  data_json = jsonencode(var.traefik_acme_credentials)
}

# Fail early and loudly rather than letting Traefik boot with a resolver it
# cannot use — an ACME failure otherwise surfaces as a silent fallback to
# Traefik's self-signed default cert, which looks like a working deploy.
resource "null_resource" "traefik_acme_validation" {
  count = var.traefik_acme_enabled ? 1 : 0

  lifecycle {
    precondition {
      condition     = var.traefik_acme_provider != ""
      error_message = "traefik_acme_enabled is set but traefik_acme.provider is empty. Set it to a Traefik DNS provider name (e.g. cloudflare)."
    }
    precondition {
      condition     = var.traefik_acme_email != ""
      error_message = "traefik_acme_enabled is set but traefik_acme.email is empty. Public ACME CAs require an account email."
    }
    precondition {
      condition     = local.acme_creds_inline || local.acme_creds_vault
      error_message = "traefik_acme_enabled is set but no credential source was given. Supply traefik_acme.credentials (e.g. CF_DNS_API_TOKEN for cloudflare), or set traefik_acme.credentials_in_vault after placing that secret at secret/traefik-acme."
    }
    precondition {
      condition     = !(local.acme_creds_inline && local.acme_creds_vault)
      error_message = "Set exactly one credential source: traefik_acme.credentials (inline) OR traefik_acme.credentials_in_vault (operator-placed at secret/traefik-acme), not both."
    }
  }
}
