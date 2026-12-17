# =============================================================================
# Vault KV Secrets — generated passwords + cluster config
# Replaces: credentials.sh (syncSecretsToVault, since removed). credentials.sh
# now generates only the two Packer build passwords, which must exist before Vault.
# =============================================================================

# --- KV v2 Secrets Engine ---

resource "vault_mount" "secret" {
  path        = "secret"
  type        = "kv-v2"
  description = "Service secrets and configuration"
}

# --- Random Passwords (stable via keepers) ---

resource "random_password" "pihole_admin" {
  length  = 20
  special = true
  keepers = { service = "pihole" }
}

resource "random_password" "pihole_root" {
  length  = 20
  special = true
  keepers = { service = "pihole" }
}

resource "random_password" "kasm_admin" {
  length           = 20
  special          = true
  override_special = "!@#%^&*" # Avoid shell-unsafe chars: ()=<>?:;'"
  keepers          = { service = "kasm" }
}

resource "random_password" "packer_root" {
  length  = 16
  special = true
  keepers = { service = "packer" }
}

resource "random_password" "packer_ssh" {
  length  = 16
  special = true
  keepers = { service = "packer" }
}

resource "random_password" "template_pass" {
  length  = 16
  special = true
  keepers = { service = "packer" }
}

# prevent_destroy on every password backing a stateful service:
# regenerating these orphans the on-disk Postgres/Samba data that was
# initialized with the old value. If a user genuinely wants to tear a
# service down, they have to `terraform state rm` first — turning a
# silent destruction into an explicit one. (See incident 2026-05-01.)

resource "random_password" "authentik_secret_key" {
  count   = var.deploy_authentik ? 1 : 0
  length  = 50
  special = false
  keepers = { service = "authentik" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "authentik_admin" {
  count            = var.deploy_authentik ? 1 : 0
  length           = 20
  special          = true
  override_special = "!@#%^&*"
  keepers          = { service = "authentik" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "authentik_api_token" {
  count   = var.deploy_authentik ? 1 : 0
  length  = 40
  special = false
  keepers = { service = "authentik" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "authentik_postgres" {
  count   = var.deploy_authentik ? 1 : 0
  length  = 24
  special = false
  keepers = { service = "authentik" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "samba_admin" {
  count   = var.deploy_samba_ad ? 1 : 0
  length  = 24
  special = true
  keepers = { service = "samba-ad" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "netbox_secret_key" {
  count   = var.deploy_netbox ? 1 : 0
  length  = 50
  special = false
  keepers = { service = "netbox" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "netbox_postgres" {
  count   = var.deploy_netbox ? 1 : 0
  length  = 24
  special = false
  keepers = { service = "netbox" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "netbox_admin" {
  count            = var.deploy_netbox ? 1 : 0
  length           = 20
  special          = true
  override_special = "!@#%^&*"
  keepers          = { service = "netbox" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "netbox_api_token" {
  count   = var.deploy_netbox ? 1 : 0
  length  = 40
  special = false
  keepers = { service = "netbox" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "forgejo_postgres" {
  count   = var.deploy_forgejo ? 1 : 0
  length  = 24
  special = false
  keepers = { service = "forgejo" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "forgejo_admin" {
  count            = var.deploy_forgejo ? 1 : 0
  length           = 20
  special          = true
  override_special = "!@#%^&*"
  keepers          = { service = "forgejo" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "kaneo_postgres" {
  count   = var.deploy_kaneo ? 1 : 0
  length  = 32
  special = false
  keepers = { service = "kaneo" }
  lifecycle { prevent_destroy = true }
}

# Kaneo session/token signing secret (upstream suggests `openssl rand -hex 32`).
# special=false keeps it alphanumeric (hex-ish) and shell/env safe.
resource "random_password" "kaneo_auth_secret" {
  count   = var.deploy_kaneo ? 1 : 0
  length  = 32
  special = false
  keepers = { service = "kaneo" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "unifi_dns_postgres" {
  count   = var.deploy_unifi_dns ? 1 : 0
  length  = 24
  special = false
  keepers = { service = "unifi-dns" }
  lifecycle { prevent_destroy = true }
}

# Session cookie signing key (upstream suggests `openssl rand -hex 32`).
# Not stateful — rotating it just invalidates active sessions — so no
# prevent_destroy, but keepers hold it stable across normal applies.
resource "random_password" "unifi_dns_session" {
  count   = var.deploy_unifi_dns ? 1 : 0
  length  = 64
  special = false
  keepers = { service = "unifi-dns" }
}

# LAM master configuration password. Guards LAM's own configuration editor
# (the "LAM configuration" link), NOT the directory: logging in to manage
# accounts uses an AD account from the profile's Admins list. The image
# re-derives the {SSHA} in config.cfg from $LAM_PASSWORD on every start, so
# this is not stateful and needs no prevent_destroy.
resource "random_password" "lam_master" {
  count   = var.deploy_lam ? 1 : 0
  length  = 24
  special = false
  keepers = { service = "lam" }
}

# --- Write Secrets to Vault KV ---

resource "vault_kv_secret_v2" "pihole" {
  mount = vault_mount.secret.path
  name  = "pihole"
  data_json = jsonencode({
    admin_password = random_password.pihole_admin.result
    root_password  = random_password.pihole_root.result
  })
}

resource "vault_kv_secret_v2" "kasm" {
  mount = vault_mount.secret.path
  name  = "kasm"
  data_json = jsonencode({
    admin_password = random_password.kasm_admin.result
  })
}

resource "vault_kv_secret_v2" "lam" {
  count = var.deploy_lam ? 1 : 0
  mount = vault_mount.secret.path
  name  = "lam"
  data_json = jsonencode({
    master_password = random_password.lam_master[0].result
  })
}

resource "vault_kv_secret_v2" "packer" {
  mount = vault_mount.secret.path
  name  = "packer"
  data_json = jsonencode({
    root_password     = random_password.packer_root.result
    ssh_password      = random_password.packer_ssh.result
    template_password = random_password.template_pass.result
  })
}

resource "vault_kv_secret_v2" "ssh_keys" {
  mount = vault_mount.secret.path
  name  = "ssh-keys"
  data_json = jsonencode({
    labadmin       = file(var.ssh_admin_private_key_file)
    labadmin_pub   = file(var.ssh_admin_public_key_file)
    enterprise     = file(var.ssh_enterprise_private_key_file)
    enterprise_pub = file("${var.ssh_enterprise_private_key_file}.pub")
  })
}

resource "vault_kv_secret_v2" "authentik" {
  count = var.deploy_authentik ? 1 : 0
  mount = vault_mount.secret.path
  name  = "authentik"
  data_json = jsonencode({
    secret_key        = random_password.authentik_secret_key[0].result
    postgres_password = random_password.authentik_postgres[0].result
    admin_password    = random_password.authentik_admin[0].result
    admin_email       = "admin@${var.dns_postfix}"
    api_token         = random_password.authentik_api_token[0].result
  })
  lifecycle { prevent_destroy = true }
}

resource "vault_kv_secret_v2" "netbox" {
  count = var.deploy_netbox ? 1 : 0
  mount = vault_mount.secret.path
  name  = "netbox"
  data_json = jsonencode({
    secret_key        = random_password.netbox_secret_key[0].result
    postgres_password = random_password.netbox_postgres[0].result
    admin_password    = random_password.netbox_admin[0].result
    admin_email       = "admin@${var.dns_postfix}"
    api_token         = random_password.netbox_api_token[0].result
  })
  lifecycle { prevent_destroy = true }
}

# Placeholder for Netbox OIDC — populated by authentik_apps after Authentik is running.
# Must exist before Netbox starts so the Vault template doesn't block.
resource "vault_kv_secret_v2" "netbox_oidc" {
  count = var.deploy_netbox ? 1 : 0
  mount = vault_mount.secret.path
  name  = "netbox-oidc"
  data_json = jsonencode({
    oidc_client_id     = ""
    oidc_client_secret = ""
    oidc_endpoint      = ""
  })
  lifecycle {
    ignore_changes = [data_json]
  }
}

# WARNING: this resource's data_json is fixed to {postgres_password, admin_password}
# and is RESET to exactly those two keys on every apply whose target pulls in
# nomad_job.forgejo's dependency tree. Do NOT store the admin automation token or
# admin_username here — any out-of-band keys written to secret/forgejo get
# clobbered on the next apply. The stable home for those is secret/forgejo-admin
# (vault_kv_secret_v2.forgejo_admin below), which uses ignore_changes.
resource "vault_kv_secret_v2" "forgejo" {
  count = var.deploy_forgejo ? 1 : 0
  mount = vault_mount.secret.path
  name  = "forgejo"
  data_json = jsonencode({
    postgres_password = random_password.forgejo_postgres[0].result
    admin_password    = random_password.forgejo_admin[0].result
  })
  lifecycle { prevent_destroy = true }
}

# Stable home for the Forgejo admin automation token (created out-of-band in
# Forgejo Phase 2b: `forgejo admin user generate-access-token ... --scopes all`).
# It lives here — NOT in secret/forgejo — because secret/forgejo is rewritten to
# its fixed {postgres_password, admin_password} on any apply that touches the
# forgejo job's dep tree, which would wipe an automation token stored there.
# ignore_changes keeps the out-of-band value from reverting to the empty
# placeholder on re-apply. See docs/services/forgejo.md.
resource "vault_kv_secret_v2" "forgejo_admin" {
  count = var.deploy_forgejo ? 1 : 0
  mount = vault_mount.secret.path
  name  = "forgejo-admin"
  data_json = jsonencode({
    admin_username   = ""
    automation_token = ""
  })
  lifecycle {
    ignore_changes = [data_json]
  }
}

# Placeholder for Forgejo OIDC — populated by authentik_apps after Authentik is
# running. Must exist before Forgejo starts so the Vault policy/template don't
# block. The Forgejo-side auth source is configured post-deploy (Phase 2b).
resource "vault_kv_secret_v2" "forgejo_oidc" {
  count = var.deploy_forgejo ? 1 : 0
  mount = vault_mount.secret.path
  name  = "forgejo-oidc"
  data_json = jsonencode({
    oidc_client_id     = ""
    oidc_client_secret = ""
    oidc_endpoint      = ""
  })
  lifecycle {
    ignore_changes = [data_json]
  }
}

resource "vault_kv_secret_v2" "kaneo" {
  count = var.deploy_kaneo ? 1 : 0
  mount = vault_mount.secret.path
  name  = "kaneo"
  data_json = jsonencode({
    postgres_password = random_password.kaneo_postgres[0].result
    auth_secret       = random_password.kaneo_auth_secret[0].result
  })
  lifecycle { prevent_destroy = true }
}

# Placeholder for Kaneo OIDC — populated by authentik_apps after Authentik is
# running. Must exist before Kaneo starts so the Vault policy/template don't
# block. The CUSTOM_OAUTH_* env block in the job stays unrendered until
# oidc_endpoint here is non-empty (see kaneo.nomad.hcl.tpl guard).
resource "vault_kv_secret_v2" "kaneo_oidc" {
  count = var.deploy_kaneo ? 1 : 0
  mount = vault_mount.secret.path
  name  = "kaneo-oidc"
  data_json = jsonencode({
    oidc_client_id     = ""
    oidc_client_secret = ""
    oidc_endpoint      = ""
  })
  lifecycle {
    ignore_changes = [data_json]
  }
}

# Kaneo instance-admin service account. Populated out-of-band by
# null_resource.kaneo_admin (not TF) — a separate path from secret/kaneo so apply
# can't clobber it. Holds the dedicated kaneoadmin@<dns_postfix> automation
# identity: its login creds, Kaneo user id, user-scoped API key (x-api-key), and
# the Forgejo PAT used for Kaneo↔Forgejo (Gitea) integration. ignore_changes
# keeps the out-of-band values from reverting to the empty placeholder on
# re-apply. See docs/services/kaneo.md.
resource "vault_kv_secret_v2" "kaneo_admin" {
  count = var.deploy_kaneo ? 1 : 0
  mount = vault_mount.secret.path
  name  = "kaneo-admin"
  data_json = jsonencode({
    admin_email         = ""
    admin_password      = ""
    admin_user_id       = ""
    api_key             = ""
    forgejo_gitea_token = ""
  })
  lifecycle {
    ignore_changes = [data_json]
  }
}

# Placeholder for the Forgejo Actions runner registration token — populated at
# deploy time by null_resource.forgejo_runner_token (which mints an
# instance-level token from the live Forgejo API). Must exist before the runner
# starts so its Vault policy/template don't block; ignore_changes keeps the
# out-of-band value from being reverted to the empty placeholder on re-apply
# (same pattern as the *-oidc placeholders above).
resource "vault_kv_secret_v2" "forgejo_runner" {
  count = var.deploy_forgejo_runner && var.deploy_forgejo ? 1 : 0
  mount = vault_mount.secret.path
  name  = "forgejo-runner"
  data_json = jsonencode({
    registration_token = ""
  })
  lifecycle {
    ignore_changes = [data_json]
  }
}

resource "vault_kv_secret_v2" "unifi" {
  count = var.unifi_address != "" ? 1 : 0
  mount = vault_mount.secret.path
  name  = "unifi"
  data_json = jsonencode({
    address = var.unifi_address
    api_key = var.unifi_api_key
    site    = var.unifi_site
  })
}

# unifi-dns app secrets (Postgres + session key). The UniFi API key is read
# from secret/unifi (above); OIDC creds land in secret/unifi-dns-oidc below.
resource "vault_kv_secret_v2" "unifi_dns" {
  count = var.deploy_unifi_dns ? 1 : 0
  mount = vault_mount.secret.path
  name  = "unifi-dns"
  data_json = jsonencode({
    postgres_password = random_password.unifi_dns_postgres[0].result
    session_secret    = random_password.unifi_dns_session[0].result
  })
  lifecycle { prevent_destroy = true }
}

# Placeholder for unifi-dns OIDC — populated by authentik_apps after Authentik
# is running. Must exist before the app starts so the Vault template doesn't block.
resource "vault_kv_secret_v2" "unifi_dns_oidc" {
  count = var.deploy_unifi_dns ? 1 : 0
  mount = vault_mount.secret.path
  name  = "unifi-dns-oidc"
  data_json = jsonencode({
    oidc_client_id     = ""
    oidc_client_secret = ""
    oidc_endpoint      = ""
  })
  lifecycle {
    ignore_changes = [data_json]
  }
}

# Placeholder for Pulse's Authentik OIDC client credentials. Created empty here
# so the pulse job's template can read it; authentik-apps.tf populates the real
# client_secret after it creates the Authentik provider/app. ignore_changes so
# that population isn't reverted on the next apply.
resource "vault_kv_secret_v2" "pulse_oidc" {
  count = var.deploy_pulse ? 1 : 0
  mount = vault_mount.secret.path
  name  = "pulse-oidc"
  data_json = jsonencode({
    oidc_client_id     = ""
    oidc_client_secret = ""
    oidc_endpoint      = ""
  })
  lifecycle {
    ignore_changes = [data_json]
  }
}

# Removed: vault_kv_secret_v2.backup. The explicit backup job was retired
# in Phase 2/3; ZFS snapshots on the cluster_state NAS handle the backup
# role now. See plans/serene-brewing-cray.md.

# Tailscale auth key. The tailscale system job reads this at runtime via
# WIF and joins the tailnet on every Nomad node, advertising the lab
# subnet so remote clients can reach lab IPs over the tailnet.
resource "vault_kv_secret_v2" "tailscale" {
  count = var.deploy_tailscale ? 1 : 0
  mount = vault_mount.secret.path
  name  = "tailscale"
  data_json = jsonencode({
    auth_key = var.tailscale_auth_key
  })
}

resource "vault_kv_secret_v2" "samba_ad" {
  count = var.deploy_samba_ad ? 1 : 0
  mount = vault_mount.secret.path
  name  = "samba-ad"
  data_json = jsonencode({
    admin_password = random_password.samba_admin[0].result
  })
  lifecycle { prevent_destroy = true }
}

# --- Cluster Configuration ---

locals {
  ad_realm_lower = var.ad_realm != "" ? lower(var.ad_realm) : ""
  ad_base_dn     = var.ad_realm != "" ? join(",", [for part in split(".", local.ad_realm_lower) : "DC=${part}"]) : ""
}

resource "vault_kv_secret_v2" "cluster_config" {
  mount = vault_mount.secret.path
  name  = "config/cluster"
  data_json = jsonencode({
    dns_postfix    = var.dns_postfix
    dns_server     = var.dns_server_ip
    network_cidr   = var.network_cidr
    gateway        = var.network_gateway
    ad_realm       = var.ad_realm
    ad_domain      = var.ad_domain
    ad_realm_lower = local.ad_realm_lower
    base_dn        = local.ad_base_dn
    dns_forwarder  = var.dns_server_ip != "" ? var.dns_server_ip : var.network_gateway
  })
}

resource "vault_kv_secret_v2" "nomad_nodes" {
  mount = vault_mount.secret.path
  name  = "config/nomad-nodes"
  data_json = jsonencode({
    for name, ip in var.nomad_node_ips : "${name}_ip" => ip
  })
}
