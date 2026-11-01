# =============================================================================
# Uptime Kuma monitors — declarative replacement for the hand-clicked
# "Suggested Monitors" list that used to live only in CLAUDE.md.
#
# Managed with breml/uptimekuma (provider config + the no-credentials
# rationale and its connect-time caveat are in providers.tf).
#
# BOOTSTRAP ORDER. The provider cannot create the first admin account, and an
# unconfigured Uptime Kuma refuses every command. The sequence is:
#   1. deploy_uptime_kuma = true, apply Layer 2 (brings up the Nomad job)
#   2. browse https://status.<dns_postfix>/ and create the first admin
#   3. Settings -> Security -> Disable Auth
#   4. apply Layer 2 again — these monitors are created on that pass
# Steps 2-3 are manual because Uptime Kuma exposes no provisioning API for
# them. A fresh deploy therefore reaches step 1 with nothing to talk to.
#
# Every URL is derived from the same variables the DNS records and job
# templates use, so there is nothing site-specific here.
# =============================================================================

locals {
  # Monitors are keyed by service. Entries carry a uniform shape because
  # for_each requires a consistent object type across the map.
  uptime_kuma_monitors = merge(
    # Vault and Nomad are Layer 1 — always present whenever Layer 2 runs.
    {
      # uninitcode/sealedcode keep an uninitialized or sealed Vault reported
      # as reachable. Without them Vault answers 501/503 during the two-phase
      # TLS bootstrap and after every unseal-pending restart, and the monitor
      # flaps on a Vault that is in fact up.
      vault = {
        name                  = "Vault"
        url                   = "${var.vault_address}/v1/sys/health?uninitcode=200&sealedcode=200"
        description           = "Vault API health (sealed/uninitialized still count as reachable)"
        ignore_tls            = true
        accepted_status_codes = ["200-299"]
      }
      nomad = {
        name                  = "Nomad"
        url                   = "${var.nomad_address}/v1/status/leader"
        description           = "Nomad server cluster has an elected leader"
        ignore_tls            = false
        accepted_status_codes = ["200-299"]
      }
    },

    # Traefik's dashboard/ping port, and the Vault vhost behind it — the
    # second one is what catches a broken router or an expired wildcard
    # while Vault itself is healthy.
    var.deploy_traefik ? {
      traefik = {
        name                  = "Traefik"
        url                   = "http://${local.traefik_ip}:8081/ping"
        description           = "Traefik ping endpoint (VIP when Traefik HA is on)"
        ignore_tls            = false
        accepted_status_codes = ["200-299"]
      }
      vault-pki = {
        name                  = "Vault via Traefik"
        url                   = "https://vault.${var.dns_postfix}/v1/sys/health?uninitcode=200&sealedcode=200"
        description           = "Vault through Traefik — proves the router and the Vault PKI wildcard cert"
        ignore_tls            = true
        accepted_status_codes = ["200-299"]
      }
    } : {},

    # Authentik is pinned to nomad01 by its job constraint.
    var.deploy_authentik ? {
      authentik = {
        name                  = "Authentik"
        url                   = "http://${local.nomad01_ip}:9000/-/health/live/"
        description           = "Authentik liveness probe"
        ignore_tls            = false
        accepted_status_codes = ["200-299"]
      }
    } : {},

    # With the unifi backend there are no Pi-hole LXCs to monitor —
    # module "dns-main" is gated to count = 0 in terraform/main.tf.
    contains(var.dns_backends, "pihole") ? {
      pihole = {
        name        = "Pi-hole"
        url         = "http://${local.dns_target_ip}/admin/"
        description = "Pi-hole web UI (VIP when DNS HA is on)"
        ignore_tls  = false
        # v6 bounces /admin/ to the login page.
        accepted_status_codes = ["200-299", "300-399"]
      }
    } : {},
  )
}

resource "uptimekuma_monitor_http" "lab" {
  for_each = var.deploy_uptime_kuma ? local.uptime_kuma_monitors : {}

  depends_on = [nomad_job.uptime_kuma]

  name                  = each.value.name
  url                   = each.value.url
  description           = each.value.description
  ignore_tls            = each.value.ignore_tls
  accepted_status_codes = each.value.accepted_status_codes

  interval       = 60
  timeout        = 30
  max_retries    = 2
  retry_interval = 60
  active         = true
}
