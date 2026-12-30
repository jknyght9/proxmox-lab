# =============================================================================
# Provider Addresses
# =============================================================================

variable "vault_address" {
  type        = string
  description = "Vault API address (e.g., https://10.1.50.114:8200)"
}

variable "vault_token" {
  type        = string
  sensitive   = true
  description = "Vault root token"
}

variable "nomad_address" {
  type        = string
  description = "Nomad API address (e.g., http://10.1.50.114:4646)"
}

# =============================================================================
# Cluster Configuration
# =============================================================================

variable "dns_postfix" {
  type        = string
  description = "Domain suffix for all services (e.g., mylab.lan)"
}

variable "vault_cert_transition_domains" {
  type        = list(string)
  default     = []
  description = <<-EOT
    Extra domains to add as SANs on the Vault listener cert during a
    dns_postfix cutover, so raft TLS keeps validating across a rolling Vault
    redeploy (the L1 leader_tls_servername flips with dns_postfix). Set to the
    OLD domain (e.g. ["iotvf.lab"]) for the duration of the cutover, then back
    to [] and reissue to drop the stale names. Empty in steady state.
  EOT
}

variable "nomad_node_ips" {
  type        = map(string)
  description = "Map of Nomad node names to IPs (e.g., {nomad01 = \"10.1.50.114\"})"
}

variable "vm_inventory" {
  type = map(object({
    vm_id       = number
    ip          = string
    cores       = number
    memory      = number
    disk_size   = string
    target_node = string
  }))
  description = "All VM configs for Netbox inventory (from Layer 1 vm_configs)"
  default     = {}
}

variable "lxc_inventory" {
  type = map(object({
    ip          = string
    target_node = string
    role        = string
  }))
  description = "All LXC container configs for Netbox inventory"
  default     = {}
}

variable "dns_server_ip" {
  type        = string
  description = "Primary DNS server IP (Pi-hole VIP or dns-01)"
}

variable "network_gateway" {
  type        = string
  description = "Network gateway IP"
}

variable "network_cidr" {
  type        = string
  description = "Network CIDR (e.g., 10.1.50.0/24)"
}

# =============================================================================
# SSH Keys (for null_resource provisioners)
# =============================================================================

variable "ssh_admin_private_key_file" {
  type        = string
  description = "Path to admin SSH private key for Nomad VM access"
}

variable "ssh_admin_public_key_file" {
  type        = string
  description = "Path to admin SSH public key"
}

variable "ssh_enterprise_private_key_file" {
  type        = string
  description = "Path to enterprise SSH private key for Proxmox access"
}

# =============================================================================
# Service Toggles
# =============================================================================

variable "kasm_ip" {
  type        = string
  description = "Kasm Workspaces VM IP (for DNS record). Empty if not deployed."
  default     = ""
}

variable "pihole_admin_password" {
  type        = string
  sensitive   = true
  description = "Pi-hole admin password (for API access)"
  default     = ""
}

variable "authentik_api_token" {
  type        = string
  sensitive   = true
  description = "Authentik API token (bootstrap token for provider auth)"
  default     = "not-configured"
}

variable "deploy_dns_records" {
  type        = bool
  description = "Configure Pi-hole DNS records (requires DNS containers to be deployed first)"
  default     = false
}

variable "deploy_traefik" {
  type    = bool
  default = true
}

variable "deploy_authentik" {
  type        = bool
  description = "Deploy Authentik Nomad job"
  default     = false
}

variable "configure_authentik" {
  type        = bool
  description = "Configure Authentik apps/providers (requires Authentik to be running first)"
  default     = false
}

variable "deploy_samba_ad" {
  type    = bool
  default = false
}

variable "deploy_uptime_kuma" {
  type    = bool
  default = false
}

variable "deploy_samadcon" {
  type        = bool
  description = "Samba AD console (GPO editor, per-admin Kerberos). Replaces LAM."
  default     = false
}

variable "samadcon_image" {
  type        = string
  description = "SAMADCON container image. Pinned, not :latest - this one holds AD."
  default     = "ghcr.io/onlinecrash24/samadcon:0.6.38"
}

variable "deploy_ssp" {
  type        = bool
  description = "LTB Self-Service-Password portal (AD change-only, no SSO gate). Part of the AD package."
  default     = false
}

variable "ssp_image" {
  type        = string
  description = "SSP container image. Pin an exact version - :latest silently moves (same rule as uptime-kuma/samadcon)."
  default     = "ltbproject/self-service-password:1.8.2"
}

# OctoPrint is NOT a service this repo deploys — it's a site-local device. These
# two vars only add a launcher tile + Lab-Users/Lab-Admins gating on the
# Authentik dashboard, and default OFF so the repo stays site-agnostic (no dead
# tile on deployments that have no OctoPrint).
variable "enable_octoprint_tile" {
  type        = bool
  description = "Show an OctoPrint launcher tile on the Authentik dashboard (bookmark only; no SSO, no deployment)."
  default     = false
}

variable "octoprint_url" {
  type        = string
  description = "Launch URL for the OctoPrint tile when enable_octoprint_tile is true. Empty => https://octoprint.<dns_postfix>."
  default     = ""
}

variable "deploy_netbox" {
  type        = bool
  description = "Deploy Netbox inventory management"
  default     = false
}

variable "deploy_forgejo" {
  type        = bool
  description = "Deploy Forgejo (Git hosting + Actions) as a Layer-2 Nomad service"
  default     = false
}

variable "deploy_kaneo" {
  type        = bool
  description = "Deploy Kaneo (project-management board) as a Layer-2 Nomad service"
  default     = false
}

variable "deploy_forgejo_runner" {
  type        = bool
  description = "Deploy the Forgejo Actions runner (CI executor, docker-in-docker) as a Layer-2 Nomad service. Requires deploy_forgejo."
  default     = false
}

variable "deploy_csi" {
  type        = bool
  description = "Deploy the CSI plugin (csi-driver-nfs) that mounts NFS shares from the cluster_state NAS into Nomad jobs. Required before any service can be migrated off GlusterFS."
  default     = false
}

variable "csi_driver_nfs_version" {
  type        = string
  description = "Image tag for registry.k8s.io/sig-storage/nfsplugin"
  default     = "v4.13.6"
}

variable "configure_netbox" {
  type        = bool
  description = "Configure Netbox provider resources (requires Netbox to be running first)"
  default     = false
}

variable "netbox_api_token" {
  type        = string
  sensitive   = true
  description = "Netbox API token (bootstrap token for provider auth)"
  default     = "not-configured"
}



# =============================================================================
# UniFi Controller (for Netbox inventory sync)
# =============================================================================

variable "unifi_address" {
  type        = string
  description = "UniFi Controller IP or FQDN"
  default     = ""
}

variable "unifi_api_key" {
  type        = string
  sensitive   = true
  description = "UniFi Controller API key"
  default     = ""
}

# =============================================================================
# unifi-dns app (feature/unifi-dns) — images published to GHCR by the
# publish-images.yml workflow in github.com/jknyght9/unifi-dns. Nomad pulls
# these (it cannot build from source). Pin a version tag once released; the
# GHCR packages must be public (or Nomad given a pull token). See
# docs/unifi-dns-integration.md.
# =============================================================================

variable "deploy_unifi_dns" {
  type        = bool
  description = "Deploy the unifi-dns management app as a Nomad job"
  default     = false
}

variable "unifi_dns_backend_image" {
  type        = string
  description = "GHCR image ref for the unifi-dns backend (FastAPI)"
  default     = "ghcr.io/jknyght9/unifi-dns-backend:latest"
}

variable "unifi_dns_frontend_image" {
  type        = string
  description = "GHCR image ref for the unifi-dns frontend (nginx SPA)"
  default     = "ghcr.io/jknyght9/unifi-dns-frontend:latest"
}

# =============================================================================
# Pulse monitoring — reads secret/pulse (minted by the infra layer). See
# terraform/pulse-monitoring.tf and docs/services/pulse.md.
# =============================================================================

variable "deploy_pulse" {
  type        = bool
  description = "Deploy the Pulse monitoring app as a Nomad job"
  default     = false
}

variable "pulse_image" {
  type        = string
  description = "Pulse container image ref"
  default     = "rcourtman/pulse:v6.10.0"
}

variable "pulse_pve_host" {
  type        = string
  default     = ""
  description = <<-EOT
    Pulse-reachable Proxmox API endpoint for auto-adding the cluster to Pulse,
    e.g. "https://10.10.0.101:8006". MUST be a services-network IP that Pulse
    (running on nomad01) can reach — NOT a mgmt-network IP. One cluster member
    is enough; Pulse auto-discovers the rest. Empty = skip PVE auto-add.
  EOT
}

# Pulse SSO role mapping. SITE-SPECIFIC group names belong in terraform.tfvars,
# not here — these default empty so the tracked repo carries no site values and
# the safe default is "no access restriction, no role elevation" (every
# authenticated SSO user gets Pulse's built-in default role, as before).
#
# When set, pulse-config derives the Authentik OIDC provider's allowedGroups
# (the UNION of both lists — so everyone NOT in one of these groups is denied)
# and its groupRoleMappings (admin groups -> "admin", viewer groups ->
# "viewer"). Requires the "groups" OIDC scope + claim, which pulse-config always
# requests (Authentik emits group NAMES, so these must match exactly).
# --- SSO application role groups (canonical — one source of truth) -----------
# The lab's two role groups, used across every SSO-integrated app. Admin-only
# apps (Vault, Nomad, Traefik, Pi-hole, SAMADCON, UniFi, UniFi DNS) bind ONLY
# sso_admin_groups; shared apps (Netbox, Pulse, Forgejo, Kaneo, Kasm) bind both
# groups and map admins -> admin / users -> basic role inside the app.
#
# These names MUST match the AD groups samba-ad-groups.tf creates and the
# Authentik LDAP source imports — samba-ad-groups.tf seeds them from these same
# variables so a fresh build is self-consistent. The names are generic role
# labels (not site-specific), so they live in the repo rather than the overlay.
variable "sso_admin_groups" {
  type        = list(string)
  default     = ["Lab-Admins"]
  description = "SSO group names granted the ADMIN role in apps and allowed into admin-only apps."
}

variable "sso_user_groups" {
  type        = list(string)
  default     = ["Lab-Users"]
  description = "SSO group names granted the basic/read-only USER role in shared apps."
}

variable "pulse_sso_admin_groups" {
  type        = list(string)
  default     = []
  description = "Override: SSO groups granted the Pulse 'admin' role. Empty => fall back to sso_admin_groups."
}

variable "pulse_sso_viewer_groups" {
  type        = list(string)
  default     = []
  description = "Override: SSO groups granted the Pulse 'viewer' role. Empty => fall back to sso_user_groups."
}

# Removed: backup_type/backup_nfs_*/backup_smb_* variables. The explicit
# backup Nomad job was retired in Phase 2/3 of the storage migration;
# ZFS snapshots on the cluster_state NAS handle the backup role now
# (configured via storage.snapshots in bootstrap.yml).

# =============================================================================
# Tailscale Subnet Routers (optional — every Nomad node runs tailscaled,
# advertising the lab subnet so remote tailnet clients can reach lab IPs)
# =============================================================================

variable "tailscale_auth_key" {
  type        = string
  sensitive   = true
  description = "Reusable Tailscale auth key (login.tailscale.com → Settings → Keys). Stored in Vault."
  default     = ""
}

variable "tailscale_advertise_routes" {
  type        = string
  description = "CSV of subnets the tailnet should reach via these routers (e.g. '10.10.0.0/24'). Defaults to network_cidr."
  default     = ""
}

variable "unifi_site" {
  type        = string
  description = "UniFi site name"
  default     = "default"
}

variable "deploy_tailscale" {
  type    = bool
  default = false
}

# =============================================================================
# HA Configuration (VIP addresses)
# =============================================================================

variable "traefik_ha_vip" {
  type        = string
  description = "Traefik keepalived VIP (e.g., 10.1.50.100/24). Empty if HA disabled."
  default     = ""
}

variable "dns_ha_vip" {
  type        = string
  description = "DNS keepalived VIP (e.g., 10.1.50.3/24). Empty if HA disabled."
  default     = ""
}

variable "proxmox_node_ips" {
  type        = map(string)
  description = "Map of Proxmox node names to IPs (for DNS records)"
  default     = {}
}

# =============================================================================
# AD Configuration (used by samba-dc, samadcon, domain-join)
# =============================================================================

variable "ad_realm" {
  type        = string
  description = "Active Directory realm (e.g., JDCLABS.LAN)"
  default     = ""
}

variable "ad_domain" {
  type        = string
  description = "Active Directory NetBIOS domain (e.g., JDCLABS)"
  default     = ""
}

# SAMADCON realm override. During a parallel-run realm migration the console
# (the go-forward management surface) can be pointed at the NEW realm while the
# legacy services (samba-ad, NAS join, Authentik LDAP source, roaming profiles)
# stay on var.ad_realm. Empty => fall back to var.ad_realm (no migration in
# flight). The real value is site-specific and lives in the gitignored overlay
# tfvars, never in a tracked file.
variable "samadcon_realm" {
  type        = string
  description = "AD realm SAMADCON manages (e.g., MYLAB.LAN). Empty => fall back to ad_realm."
  default     = ""
}

# Public subdomain label for the Authentik host
# (<authentik_subdomain>.<dns_postfix>). Default "login"; override per site if a
# different label is wanted. Consumed by dns-records.tf, authentik-apps.tf (OIDC
# endpoints), and the authentik / authentik-ldap-outpost / kaneo jobspecs.
variable "authentik_subdomain" {
  type        = string
  description = "Subdomain label for the Authentik host, e.g. login or auth."
  default     = "login"
}

variable "samadcon_dc_hosts" {
  type        = list(string)
  description = "DC IPs SAMADCON talks to and resolves through (each must serve the AD zone). Empty => fall back to the samba-ad DC placement."
  default     = []
}

# Removed: var.backup_cron / backup_timezone / backup_retention_days.
# Snapshot cadence + retention now live under storage.snapshots in
# bootstrap.yml; see plans/serene-brewing-cray.md.

# Periodic Netbox inventory sync (UniFi → Netbox).
# Default: every 6 hours. Override in bootstrap.yml as netbox_sync_cron.
variable "netbox_sync_cron" {
  type    = string
  default = "0 */6 * * *"
}

variable "netbox_sync_timezone" {
  type    = string
  default = "UTC"
}

# Periodic profile-folder reconciler (AD users → per-user folders on profile NAS).
# Default: every 15 minutes. Override in bootstrap.yml as profile_reconciler_cron.
variable "profile_reconciler_cron" {
  type    = string
  default = "*/15 * * * *"
}

variable "profile_reconciler_timezone" {
  type    = string
  default = "UTC"
}

# =============================================================================
# NAS Servers (AD domain join via API)
# =============================================================================

variable "nas_servers" {
  type = list(object({
    name           = string
    type           = string # "truenas" or "synology"
    address        = string
    api_key        = optional(string, "")
    admin_user     = optional(string, "")
    admin_password = optional(string, "")
    # ZFS pool name on this NAS. Required if this NAS plays any storage role
    # (cluster_state, profiles). Empty for NASes used only for AD-join
    # discovery or future read-only roles.
    pool = optional(string, "")
    # Roaming-profile fields — opt-in per NAS. If provides_profiles=false (or
    # omitted), the profile-share + reconciler logic is a no-op for this host.
    provides_profiles = optional(bool, false)
    profile_dataset   = optional(string, "")
    profile_ad_group  = optional(string, "Domain Users")
  }))
  description = "NAS servers to join to the AD domain"
  default     = []
}

# =============================================================================
# NAS Storage Roles (cluster_state for Nomad CSI/NFS, plus snapshot policy)
# =============================================================================
# Drives which NAS provides pooled cluster storage and how it's snapshotted.
# Block is generated by lib/bootstrap.sh from the bootstrap.yml `storage:`
# block. cluster_state.nas must reference an entry in var.nas_servers by name.
#
# Deploy refuses to proceed if cluster_state.nas is empty (no fallback to
# GlusterFS — see plans/serene-brewing-cray.md for the migration arc).
variable "nas_storage" {
  type = object({
    cluster_state = object({
      nas          = string # name of entry in var.nas_servers
      dataset_root = optional(string, "nomad")
      allow_hosts  = optional(string, "") # blank = use network_cidr
    })
    snapshots = object({
      schedule          = optional(string, "hourly")
      retention_hourly  = optional(number, 96)
      retention_daily   = optional(number, 30)
      retention_monthly = optional(number, 12)
      replicate_to = optional(object({
        nas  = optional(string, "")
        pool = optional(string, "")
      }), { nas = "", pool = "" })
    })
  })
  description = "NAS storage role bindings — which NAS provides pooled cluster storage, snapshot/retention policy, optional replication target."
  default = {
    cluster_state = { nas = "" }
    snapshots     = {}
  }
}

variable "dns_backends" {
  type        = list(string)
  description = "Which DNS backends receive the lab's local records: any of \"pihole\", \"unifi\". Pi-hole is written via pihole-FTL over SSH; UniFi via the static-dns API (run from nomad01). Use both to write records to each."
  default     = ["pihole"]

  validation {
    condition     = length(var.dns_backends) > 0 && alltrue([for b in var.dns_backends : contains(["pihole", "unifi"], b)])
    error_message = "dns_backends must be a non-empty subset of [\"pihole\", \"unifi\"]."
  }
}

# =============================================================================
# Traefik certificate resolvers (optional — publicly trusted certs via ACME)
#
# Left unset, Traefik keeps using the internal Vault PKI wildcard. Set
# traefik_acme_enabled to issue a wildcard from a public ACME CA instead,
# validated over DNS-01. The provider's credentials are passed as a map of
# environment variable names, so a new DNS provider needs no code change —
# only the right keys (see bootstrap.yml.example).
# =============================================================================

variable "traefik_acme_enabled" {
  type        = bool
  description = "Issue Traefik's wildcard from a public ACME CA via DNS-01 instead of Vault PKI."
  default     = false
}

variable "traefik_acme_provider" {
  type        = string
  description = "Traefik DNS-01 provider name (e.g. cloudflare, route53, azuredns). Must match Traefik's provider code."
  default     = ""
}

variable "traefik_acme_email" {
  type        = string
  description = "Account email registered with the ACME CA. Required when traefik_acme_enabled."
  default     = ""
}

variable "traefik_acme_staging" {
  type        = bool
  description = "Use the CA's staging endpoint. Certs are untrusted but rate limits are far looser — use while iterating."
  default     = false
}

variable "traefik_acme_ca_server" {
  type        = string
  description = "Override the ACME directory URL. Empty uses Let's Encrypt production, or staging when traefik_acme_staging."
  default     = ""
}

variable "traefik_acme_dns_resolvers" {
  type        = string
  description = "CSV of resolvers used to check the DNS-01 TXT record (e.g. '1.1.1.1:53'). Avoids split-horizon DNS seeing the internal zone."
  default     = "1.1.1.1:53,8.8.8.8:53"
}

variable "traefik_acme_credentials" {
  type        = map(string)
  sensitive   = true
  description = "Provider credentials as Traefik env vars, e.g. { CF_DNS_API_TOKEN = \"...\" }. Stored in Vault, injected at runtime."
  default     = {}
}

variable "traefik_acme_credentials_in_vault" {
  type        = bool
  default     = false
  description = <<-EOT
    Read DNS-01 provider credentials from an operator-placed Vault secret at
    secret/traefik-acme — the path Traefik's policy already grants — instead of
    passing them inline via traefik_acme_credentials. Pre-populate that secret
    with the env vars Traefik's provider needs, e.g. field CF_DNS_API_TOKEN for
    cloudflare, so the token lives only in Vault: never in tfvars, Terraform
    state, or the jobspec. Mutually exclusive with a non-empty
    traefik_acme_credentials.
  EOT
}
