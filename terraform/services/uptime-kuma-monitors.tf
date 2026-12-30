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

    # Per-node Nomad agents. The cluster monitor above answers "does the
    # cluster still have a leader"; these answer "which node went away".
    # Without them a single monitor on var.nomad_address reports DOWN when
    # nomad01 dies even though the cluster re-elects and carries on, and
    # reports nothing at all when nomad02 or nomad03 dies.
    { for node, ip in var.nomad_node_ips : "nomad-${node}" => {
      name                  = "Nomad ${node}"
      url                   = "http://${ip}:4646/v1/agent/health"
      description           = "Nomad agent on ${node} (server + client healthy)"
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

    # Traefik is a `system` job, so it runs on every node, but the monitor
    # above follows the keepalived VIP and therefore only ever checks
    # whichever node currently holds it. A Traefik that has died on a backup
    # node never moves the VIP (it is already elsewhere) and so never shows
    # up — until the VIP fails over onto it and everything breaks at once.
    var.deploy_traefik ? {
      for node, ip in var.nomad_node_ips : "traefik-${node}" => {
        name                  = "Traefik ${node}"
        url                   = "http://${ip}:8081/ping"
        description           = "Traefik ping on ${node} (the standby instances the VIP monitor cannot see)"
        ignore_tls            = false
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

    # --- Application tier, checked THROUGH Traefik by hostname ------------
    #
    # These are `service` jobs that Nomad may reschedule onto any node, so a
    # hardcoded node:port monitor would report DOWN every time an allocation
    # moved. The Traefik hostname follows the service, and checking it also
    # proves the router, the wildcard cert and DNS on the way past. The cost
    # is that a failure here does not say WHICH layer broke; the per-node
    # Traefik monitors above are what separate "proxy down" from "app down".
    var.deploy_forgejo ? {
      forgejo = {
        name                  = "Forgejo"
        url                   = "https://git.${var.dns_postfix}/"
        description           = "Forgejo web UI through Traefik"
        ignore_tls            = true
        accepted_status_codes = ["200-299"]
      }
    } : {},

    # /login/ rather than /: Netbox bounces / to the login page, and
    # /api/status/ answers 403 without a token. The login page is the
    # cheapest URL that proves Django and its Postgres are both alive.
    var.deploy_netbox ? {
      netbox = {
        name                  = "Netbox"
        url                   = "https://netbox.${var.dns_postfix}/login/"
        description           = "Netbox login page (proves Django + Postgres)"
        ignore_tls            = true
        accepted_status_codes = ["200-299"]
      }
    } : {},

    # nomad_job.docs carries no count, so the docs site is always deployed
    # and its monitor needs no gate. It is checked through Traefik like the
    # rest of the application tier.
    {
      docs = {
        name                  = "Docs"
        url                   = "https://docs.${var.dns_postfix}/"
        description           = "MkDocs documentation site through Traefik"
        ignore_tls            = true
        accepted_status_codes = ["200-299"]
      }
    },

    var.deploy_pulse ? {
      pulse = {
        name                  = "Pulse"
        url                   = "https://pulse.${var.dns_postfix}/"
        description           = "Pulse Proxmox monitoring UI through Traefik"
        ignore_tls            = true
        accepted_status_codes = ["200-299"]
      }
    } : {},

    # SAMADCON sits behind the authentik@file middleware, so an unauthenticated
    # GET is answered with a 302 to Authentik rather than by SAMADCON itself.
    # That still discriminates: if the allocation dies Traefik deregisters the
    # service and the hostname stops resolving to a router at all. What it
    # does NOT prove is that SAMADCON can still reach the DCs — the LDAPS
    # monitors below cover that half.
    var.deploy_samadcon ? {
      samadcon = {
        name                  = "SAMADCON"
        url                   = "https://samadcon.${var.dns_postfix}/"
        description           = "SAMADCON through Traefik (302 to Authentik is the healthy answer)"
        ignore_tls            = true
        accepted_status_codes = ["200-299", "300-399"]
      }
    } : {},

    # SSP is deliberately NOT behind authentik@file (users reset passwords while
    # logged out), so unlike SAMADCON it answers 200 directly — a redirect here
    # would mean something is wrong.
    var.deploy_ssp ? {
      ssp = {
        name                  = "SSP"
        url                   = "https://passwd.${var.dns_postfix}/"
        description           = "Self-service password portal through Traefik (200, no SSO gate)"
        ignore_tls            = true
        accepted_status_codes = ["200-299"]
      }
    } : {},

    # Kasm is a Layer 1 VM, not a Nomad job, so it is gated on its IP being
    # set rather than on a deploy_* flag. /api/__healthcheck is Kasm's own
    # endpoint and needs no credentials.
    var.kasm_ip != "" ? {
      kasm = {
        name                  = "Kasm"
        url                   = "https://kasm.${var.dns_postfix}/api/__healthcheck"
        description           = "Kasm Workspaces health endpoint"
        ignore_tls            = true
        accepted_status_codes = ["200-299"]
      }
    } : {},

    # The Forgejo Actions runner publishes no HTTP at all: act_runner has no
    # health or metrics listener (confirmed against `forgejo-runner
    # generate-config` on 13.1.0, which exposes only cache ports), and the job
    # deliberately carries no service{} stanza. The authoritative "can it take
    # jobs" answer lives in Forgejo's GET /api/v1/admin/actions/runners, but
    # that needs an admin token, and putting one in Uptime Kuma's database
    # would hand this file its first credential to store and rotate. So this
    # asks Nomad instead, which needs none.
    #
    # It covers the failures that actually happen: the allocation dying, dind
    # failing to start, and a missing or expired registration token (run.sh
    # exits 1, the task fails, Running drops to 0). It does NOT cover a runner
    # that is up while Forgejo has marked it offline - only the Forgejo API
    # sees that, at the cost above.
    #
    # $sum(Summary.*.Running) rather than Summary.runner.Running so renaming
    # the task group does not silently break the query. JSONATA, not JSONPath.
    var.deploy_forgejo_runner ? {
      forgejo-runner = {
        name               = "Forgejo runner"
        type               = "json-query"
        url                = "${var.nomad_address}/v1/job/forgejo-runner/summary"
        json_path          = "$sum(Summary.*.Running)"
        json_path_operator = ">="
        expected_value     = "1"
        description        = "Forgejo Actions runner allocation is running (Nomad job summary)"
      }
    } : {},

    # --- Samba AD domain controllers --------------------------------------
    #
    # The DCs serve no HTTP, so these are the two non-http monitor types.
    # Both halves are needed and they fail independently:
    #   - LDAPS (636) proves Samba is up and serving the directory, which is
    #     what Authentik's LDAP source and SAMADCON actually consume.
    #   - the DNS check proves the AD DNS role, which is a separate failure
    #     mode and the one that actually bit this lab: a DC can hold 636 open
    #     while answering nothing useful for its own zone.
    # Indexed off local.samadcon_dc_hosts_effective so the monitors follow the
    # realm/DC placement the DCs actually serve (the parallel-run override),
    # not the legacy ad_realm/samba_ad placement. A single-node lab gets DC01 only.
    var.deploy_samba_ad ? merge([
      for idx, ip in local.samadcon_dc_hosts_effective : {
        "samba-ldaps-dc0${idx + 1}" = {
          name        = "Samba DC0${idx + 1} LDAPS"
          type        = "port"
          hostname    = ip
          port        = 636
          description = "LDAPS on DC0${idx + 1} (the port Authentik and SAMADCON bind to)"
        }
        "samba-dns-dc0${idx + 1}" = {
          name               = "Samba DC0${idx + 1} DNS"
          type               = "dns"
          hostname           = "dc0${idx + 1}.${lower(local.samadcon_realm_effective)}"
          port               = 53
          dns_resolve_server = ip
          dns_resolve_type   = "A"
          description        = "DC0${idx + 1} resolves its own A record in ${lower(local.samadcon_realm_effective)}"
        }
      }
    ]...) : {},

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
