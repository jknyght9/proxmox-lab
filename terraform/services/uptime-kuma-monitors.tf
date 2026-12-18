# =============================================================================
# Uptime Kuma monitors — declarative replacement for the hand-clicked
# "Suggested Monitors" list that used to live only in CLAUDE.md.
#
# Managed over Uptime Kuma's Socket.io API from a script on nomad01, NOT with
# a Terraform provider. Two reasons, in order:
#
#   1. Uptime Kuma has no write API over HTTP. At 2.2.1 the entire HTTP
#      surface in server/routers/api-router.js is /api/entry-page plus six
#      read-only /api/badge/* routes; "add", "editMonitor", "getMonitorList"
#      and "deleteMonitor" are all Socket.io events.
#   2. The community provider (breml/uptimekuma) dials Uptime Kuma while
#      Terraform *configures* it, and Terraform configures a provider whenever
#      a resource of its type appears in the configuration — even when every
#      instance is gated to zero. Declaring it here would make Layer 2
#      unplannable whenever Uptime Kuma is absent, which is the default. Same
#      failure mode providers.tf already records for e-breuninger/netbox.
#
# BOOTSTRAP ORDER. Nothing here can create the first admin account, and an
# unconfigured Uptime Kuma accepts no commands. The sequence is:
#   1. deploy_uptime_kuma = true, apply Layer 2 (brings up the Nomad job)
#   2. browse https://status.<dns_postfix>/ and create the first admin
#   3. Settings -> Security -> Disable Auth
#   4. apply Layer 2 again — the monitors are created on that pass
# Steps 2-3 are manual because Uptime Kuma exposes no provisioning API for
# them. A fresh deploy reaches step 1 with nothing to talk to, so the script
# reports and skips (exit 0) on every pre-step-3 state rather than failing.
#
# IDEMPOTENCY is create-if-absent, matched on monitor name — the same
# create_or_get shape as authentik-apps.tf. Re-running never duplicates, and a
# monitor an operator has since tuned in the UI is left alone. The flip side:
# changing a URL here does NOT rewrite an existing monitor. Delete it in the
# UI (or rename it in this file) to have it recreated.
#
# Every URL is derived from the same variables the DNS records and job
# templates use, so there is nothing site-specific here.
# =============================================================================

locals {
  # Monitors keyed by service. Entries carry only what varies between them;
  # the shared scheduling fields are merged in below.
  uptime_kuma_monitors = merge(
    # Vault and Nomad are Layer 1 — always present whenever Layer 2 runs.
    {
      # uninitcode/sealedcode/standbyok keep a Vault that is up but not
      # serving as the active node reported as reachable. Without them Vault
      # answers 501/503 during the two-phase TLS bootstrap and after every
      # unseal-pending restart, and 429 on any Raft standby. Vault here is a
      # 3-node Raft cluster, so leadership moves and vault_address names one
      # fixed node: without standbyok the monitor reads DOWN whenever that
      # node is not the leader, which is normal and healthy. Confirmed
      # 2026-12-18: vault_address answered 429 (initialized, unsealed,
      # standby) while the leader was on another node.
      vault = {
        name                  = "Vault"
        url                   = "${var.vault_address}/v1/sys/health?uninitcode=200&sealedcode=200&standbyok=true"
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

    # Traefik's ping endpoint, and the Vault vhost behind it — the second one
    # is what catches a broken router or an expired wildcard while Vault
    # itself is healthy.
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
        url                   = "https://vault.${var.dns_postfix}/v1/sys/health?uninitcode=200&sealedcode=200&standbyok=true"
        description           = "Vault through Traefik: proves the router and the Vault PKI wildcard cert"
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

  # timeout 48 is what Uptime Kuma's own form assigns for a 60s interval (it
  # clamps to 80% of interval on save), so a monitor edited in the UI later
  # does not come back with a different value than Terraform sent.
  uptime_kuma_monitor_payload = [
    for key, m in local.uptime_kuma_monitors : merge(m, {
      interval       = 60
      timeout        = 48
      max_retries    = 2
      retry_interval = 60
    })
  ]
}

resource "null_resource" "uptime_kuma_monitors" {
  count = var.deploy_uptime_kuma ? 1 : 0

  depends_on = [nomad_job.uptime_kuma]

  triggers = {
    # Re-run when the monitor set, any URL, or the reconcile script changes.
    monitors = jsonencode(local.uptime_kuma_monitor_payload)
    script   = filesha256("${path.module}/templates/uptime-kuma-monitors.sh.tpl")
  }

  connection {
    type        = "ssh"
    host        = local.nomad01_ip
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "file" {
    content = templatefile("${path.module}/templates/uptime-kuma-monitors.sh.tpl", {
      monitors_json = jsonencode(local.uptime_kuma_monitor_payload)
    })
    destination = "/tmp/uptime-kuma-monitors.sh"
  }

  provisioner "remote-exec" {
    # EXIT trap, NOT a trailing rm — a trailing rm returns 0 and masks a
    # non-zero exit from the reconcile, reporting a failed sync as a clean
    # apply. (POSIX-safe: no pipefail, remote-exec may run under dash.)
    inline = [
      "set -e",
      "trap 'rm -f /tmp/uptime-kuma-monitors.sh' EXIT",
      "chmod +x /tmp/uptime-kuma-monitors.sh",
      "bash /tmp/uptime-kuma-monitors.sh",
    ]
  }
}
