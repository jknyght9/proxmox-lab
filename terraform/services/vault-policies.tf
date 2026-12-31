# =============================================================================
# Vault Policies — read from nomad/vault-policies/*.hcl
# Replaces: curl-based policy creation in deploy scripts
# =============================================================================

resource "vault_policy" "nomad_server" {
  name   = "nomad-server"
  policy = file("${path.module}/../../nomad/vault-policies/nomad-server.hcl")
}

# Vault human-auth RBAC (the vault-admins policy, the groups-claim OIDC role, and
# the external identity groups that map var.sso_admin_groups -> vault-admins) is
# created in authentik_apps's null_resource, NOT here, because it depends on the
# Authentik OIDC provider + groups scope mapping existing first. See the
# "Configure Vault OIDC auth backend" block in authentik-apps.tf. (The legacy
# blanket "oidc-admin" policy — path "*" sudo for every login — was retired there;
# admin is now group-gated.) Per-project secret/projects/<name>/* RBAC is owned by
# lab-templates' project-bootstrap, not this repo.

resource "vault_policy" "authentik" {
  count  = var.deploy_authentik ? 1 : 0
  name   = "authentik"
  policy = file("${path.module}/../../nomad/vault-policies/authentik.hcl")
}

resource "vault_policy" "samba_ad" {
  count  = var.deploy_samba_ad ? 1 : 0
  name   = "samba-ad"
  policy = file("${path.module}/../../nomad/vault-policies/samba-ad.hcl")
}

resource "vault_policy" "ssp" {
  count  = var.deploy_ssp ? 1 : 0
  name   = "ssp"
  policy = file("${path.module}/../../nomad/vault-policies/ssp.hcl")
}

# Removed: vault_policy.backup. See nomad-jobs.tf for context.

resource "vault_policy" "tailscale" {
  count  = var.deploy_tailscale ? 1 : 0
  name   = "tailscale"
  policy = file("${path.module}/../../nomad/vault-policies/tailscale.hcl")
}

resource "vault_policy" "netbox" {
  count  = var.deploy_netbox ? 1 : 0
  name   = "netbox"
  policy = file("${path.module}/../../nomad/vault-policies/netbox.hcl")
}

resource "vault_policy" "forgejo" {
  count  = var.deploy_forgejo ? 1 : 0
  name   = "forgejo"
  policy = file("${path.module}/../../nomad/vault-policies/forgejo.hcl")
}

resource "vault_policy" "kaneo" {
  count  = var.deploy_kaneo ? 1 : 0
  name   = "kaneo"
  policy = file("${path.module}/../../nomad/vault-policies/kaneo.hcl")
}

resource "vault_policy" "forgejo_runner" {
  count  = var.deploy_forgejo_runner && var.deploy_forgejo ? 1 : 0
  name   = "forgejo-runner"
  policy = file("${path.module}/../../nomad/vault-policies/forgejo-runner.hcl")
}

resource "vault_policy" "netbox_sync" {
  count  = var.deploy_netbox && var.unifi_address != "" ? 1 : 0
  name   = "netbox-sync"
  policy = file("${path.module}/../../nomad/vault-policies/netbox-sync.hcl")
}

resource "vault_policy" "unifi_dns" {
  count  = var.deploy_unifi_dns ? 1 : 0
  name   = "unifi-dns"
  policy = file("${path.module}/../../nomad/vault-policies/unifi-dns.hcl")
}

resource "vault_policy" "pulse" {
  count  = var.deploy_pulse ? 1 : 0
  name   = "pulse"
  policy = file("${path.module}/../../nomad/vault-policies/pulse.hcl")
}

resource "vault_policy" "domain_join" {
  count  = var.deploy_samba_ad ? 1 : 0
  name   = "domain-join"
  policy = file("${path.module}/../../nomad/vault-policies/domain-join.hcl")
}

resource "vault_policy" "profile_reconciler" {
  count  = var.deploy_samba_ad && length(local.profile_nases) > 0 ? 1 : 0
  name   = "profile-reconciler"
  policy = file("${path.module}/../../nomad/vault-policies/profile-reconciler.hcl")
}

resource "vault_policy" "traefik" {
  count  = var.deploy_traefik ? 1 : 0
  name   = "traefik"
  policy = file("${path.module}/../../nomad/vault-policies/traefik.hcl")
}
