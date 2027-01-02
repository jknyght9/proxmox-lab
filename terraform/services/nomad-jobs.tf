# =============================================================================
# Nomad Jobs — deployed via Terraform nomad provider
# Replaces: all deployNomadJob SCP+SSH calls in lib/deploy/nomadJob/*.sh
# =============================================================================

resource "nomad_job" "traefik" {
  count = var.deploy_traefik ? 1 : 0
  depends_on = [
    null_resource.nomad_vault_config,
    vault_policy.traefik,
    vault_jwt_auth_backend_role.traefik,
    vault_pki_secret_backend_role.acme_certs,
    vault_kv_secret_v2.traefik_acme,
    null_resource.traefik_acme_validation,
  ]

  jobspec = templatefile("${path.module}/templates/traefik.nomad.hcl.tpl", {
    dns_server  = var.dns_server_ip
    dns_postfix = var.dns_postfix
    nomad01_ip  = local.nomad01_ip
    nomad_ips   = [for _, ip in var.nomad_node_ips : ip]
    dns01_ip    = var.dns_server_ip

    # Certificate source. When acme_enabled is false the job renders exactly
    # as before: a wildcard minted from Vault PKI as the default cert.
    acme_enabled       = local.acme_active
    acme_provider      = var.traefik_acme_provider
    acme_email         = var.traefik_acme_email
    acme_ca_server     = local.acme_ca_server
    acme_dns_resolvers = var.traefik_acme_dns_resolvers

    # Open the git-SSH TCP entrypoint (:2222) only when Forgejo is deployed.
    forgejo_enabled = var.deploy_forgejo
  })
  detach = false
}

resource "nomad_job" "authentik" {
  count = var.deploy_authentik ? 1 : 0
  depends_on = [
    vault_policy.authentik,
    vault_jwt_auth_backend_role.authentik,
    vault_kv_secret_v2.authentik,
    null_resource.nomad_vault_config,
    nomad_csi_volume_registration.authentik_pg,
    nomad_csi_volume_registration.authentik_data,
  ]

  jobspec = templatefile("${path.module}/templates/authentik.nomad.hcl.tpl", {
    dns_postfix         = var.dns_postfix
    authentik_subdomain = var.authentik_subdomain
    # Gates the CA-bundle override — see the template.
    acme_enabled = local.acme_active
  })
  detach = false

  # First-run pulls postgres + authentik server + worker (~600MB total)
  # and runs initial DB migrations. Default 5m wait isn't enough on
  # most lab connections.
  timeouts {
    create = "20m"
    update = "20m"
  }
}

resource "nomad_job" "samba_ad" {
  count = var.deploy_samba_ad ? 1 : 0
  depends_on = [
    null_resource.samba_directories,
    vault_policy.samba_ad,
    vault_jwt_auth_backend_role.samba_ad,
    vault_kv_secret_v2.samba_ad,
    vault_kv_secret_v2.cluster_config,
    vault_kv_secret_v2.nomad_nodes,
    null_resource.nomad_vault_config,
  ]

  jobspec = templatefile("${path.module}/templates/samba-ad.nomad.hcl.tpl", {
    ad_realm = var.ad_realm
  })
  detach = false

  # First-run provisions the AD directory (samba-tool domain provision)
  # which is slow on top of the image pull. 5m is too tight.
  timeouts {
    create = "20m"
    update = "15m"
  }
}

resource "nomad_job" "uptime_kuma" {
  count = var.deploy_uptime_kuma ? 1 : 0
  depends_on = [
    null_resource.nomad_vault_config,
    nomad_csi_volume_registration.uptime_kuma,
  ]

  jobspec = templatefile("${path.module}/templates/uptime-kuma.nomad.hcl.tpl", {
    dns_postfix = var.dns_postfix
  })
  detach = false
}

# SAMADCON - the Samba AD console that replaces LAM.
#
# No vault_policy / vault_jwt_auth_backend_role in depends_on, and no vault
# stanza in the jobspec: it holds no service account and reads no secret.
# Each administrator signs in with their own AD credentials.
resource "nomad_job" "samadcon" {
  count = var.deploy_samadcon ? 1 : 0
  depends_on = [
    nomad_csi_volume_registration.samadcon_tls,
    nomad_csi_volume_registration.samadcon_data,
    nomad_csi_volume_registration.samadcon_logs,
  ]

  jobspec = templatefile("${path.module}/templates/samadcon.nomad.hcl.tpl", {
    dns_postfix    = var.dns_postfix
    samadcon_image = var.samadcon_image
    ad_realm_upper = upper(local.samadcon_realm_effective)
    ad_realm_lower = lower(local.samadcon_realm_effective)

    # Two DIFFERENT things derived from the same effective DC list, and they
    # must NOT be the same value:
    #
    # dc_hosts -> SAMADCON_DC_HOSTS, the LDAP endpoints. These must be the DC
    # FQDNs (dc0N.<realm>), NOT IPs: SAMADCON's LDAPS fallback validates the
    # DC certificate against the lab CA, and that cert's SAN is dc0N.<realm>
    # with no IP SAN. Given IPs, the fallback can never validate, fails on
    # every attempt, and a failed LDAP call deadlocks the single uvicorn
    # worker (observed 2027-01-02: whole console hung on "Loading…"/504 until
    # restarted). The DCs resolve these names through the resolver below, so
    # this works even before a replica's host record has propagated widely.
    # dc0N is by list index: entry 0 is dc01, entry 1 is dc02, matching how
    # samba-ad provisions the DCs and what their certs are issued for.
    #
    # dns_servers -> the container's DNS resolver, which MUST be IPs (a
    # resolver cannot be a hostname). The DCs serve the AD zone, so the FQDNs
    # above resolve through them.
    # _effective honours the parallel-run override (var.samadcon_dc_hosts).
    dc_hosts    = join(",", [for i, ip in local.samadcon_dc_hosts_effective : format("dc%02d.%s", i + 1, lower(local.samadcon_realm_effective))])
    dns_servers = join(", ", [for ip in local.samadcon_dc_hosts_effective : "\"${ip}\""])

    # Every Nomad node, because Traefik is a system job and any of them may
    # be the hop in front, plus the CNI bridge gateway, which is the source
    # address a connection arrives from when Traefik and this alloc are on
    # the same node. 172.26.64.1 is Nomad's default bridge_network_subnet
    # gateway; this cluster does not override it.
    trusted_proxies = join(",", concat(values(var.nomad_node_ips), ["172.26.64.1"]))
  })
  detach = false
}

# SSP — LTB Self-Service-Password (AD change-only portal, part of the AD
# package). Reads a dedicated read-only bind account + token keyphrase from
# Vault at secret/data/ssp/service-account via WIF (role "ssp"). Binds the
# SAME realm/DCs SAMADCON manages (local.ssp_*_effective), not var.ad_realm.
# Intentionally NO authentik@file middleware: see the template header.
resource "nomad_job" "ssp" {
  count = var.deploy_ssp ? 1 : 0
  depends_on = [
    vault_policy.ssp,
    vault_jwt_auth_backend_role.ssp,
    vault_kv_secret_v2.ssp_service_account,
    null_resource.ssp_bind_account,
    null_resource.nomad_vault_config,
    nomad_csi_volume_registration.ssp_state,
  ]

  jobspec = templatefile("${path.module}/templates/ssp.nomad.hcl.tpl", {
    dns_postfix    = var.dns_postfix
    ssp_image      = var.ssp_image
    ad_realm_lower = lower(local.ssp_realm_effective)
    ldap_url       = local.ssp_ldap_url
    bind_dn        = local.ssp_bind_dn
    ldap_base      = local.ssp_base_dn

    # IPs rather than names: the DCs serve the AD zone and the job resolves
    # dcNN.<realm> through them. _effective honours the parallel-run override.
    dns_servers = join(", ", [for ip in local.ssp_dc_hosts_effective : "\"${ip}\""])
  })
  detach = false

  # First run pulls the SSP image. Modest; 10m is ample.
  timeouts {
    create = "10m"
    update = "10m"
  }
}

# Removed: nomad_job.backup. The explicit tar+pg_dump backup Nomad job
# was replaced in Phase 2/3 by ZFS snapshots on the cluster_state NAS
# (configured via storage.snapshots in bootstrap.yml). See
# plans/serene-brewing-cray.md. The bootstrap.yml `backup:` block is
# also deprecated; existing entries are ignored by the tfvars generator.

resource "nomad_job" "netbox" {
  count = var.deploy_netbox ? 1 : 0
  depends_on = [
    vault_policy.netbox,
    vault_jwt_auth_backend_role.netbox,
    vault_kv_secret_v2.netbox,
    null_resource.nomad_vault_config,
    nomad_csi_volume_registration.netbox_pg,
    nomad_csi_volume_registration.netbox_redis,
    nomad_csi_volume_registration.netbox_data,
  ]

  jobspec = templatefile("${path.module}/templates/netbox.nomad.hcl.tpl", {
    dns_postfix = var.dns_postfix
    # Python set literal of the AD groups that get NetBox admin (staff+superuser);
    # everyone else who can reach NetBox gets the read-only object permission.
    sso_admin_groups_py = "{${join(", ", [for g in var.sso_admin_groups : "\"${g}\""])}}"
    # Gates the CA-bundle override — see the template.
    acme_enabled = local.acme_active
  })
  detach = false

  # First-run pulls postgres:17 + redis:8 + netbox:v4.5.8 (~700MB total)
  # and runs initial DB migrations. Default 5m create timeout isn't enough.
  # The job's own progress_deadline is "15m" — match it here.
  timeouts {
    create = "20m"
    update = "20m"
  }
}

resource "nomad_job" "forgejo" {
  count = var.deploy_forgejo ? 1 : 0
  depends_on = [
    vault_policy.forgejo,
    vault_jwt_auth_backend_role.forgejo,
    vault_kv_secret_v2.forgejo,
    null_resource.nomad_vault_config,
    nomad_csi_volume_registration.forgejo_pg,
    nomad_csi_volume_registration.forgejo_data,
  ]

  jobspec = templatefile("${path.module}/templates/forgejo.nomad.hcl.tpl", {
    dns_postfix = var.dns_postfix
    # Gates the CA-bundle override — see the template.
    acme_enabled = local.acme_active
  })
  detach = false

  # First run pulls postgres:17 + the forgejo image (~400MB) and runs the
  # initial DB migrations. Default 5m create timeout is too tight; match the
  # job's own 15m progress_deadline.
  timeouts {
    create = "20m"
    update = "20m"
  }
}

resource "nomad_job" "kaneo" {
  count = var.deploy_kaneo ? 1 : 0
  depends_on = [
    vault_policy.kaneo,
    vault_jwt_auth_backend_role.kaneo,
    vault_kv_secret_v2.kaneo,
    null_resource.nomad_vault_config,
    nomad_csi_volume_registration.kaneo_pg,
  ]

  jobspec = templatefile("${path.module}/templates/kaneo.nomad.hcl.tpl", {
    dns_postfix         = var.dns_postfix
    authentik_subdomain = var.authentik_subdomain
  })
  detach = false

  # First run pulls postgres:16-alpine + the kaneo image and runs the initial
  # DB migrations. Default 5m create timeout is too tight; match the job's own
  # 15m progress_deadline.
  timeouts {
    create = "20m"
    update = "20m"
  }
}

# Forgejo Actions runner registration-token mint.
#
# Generate an INSTANCE-LEVEL registration token straight from Forgejo's own CLI
# (`forgejo actions generate-runner-token`) via `nomad alloc exec`, and write it
# to Vault at secret/forgejo-runner, where the runner job reads it (Vault
# template) and registers once.
#
# Why the CLI and not the admin API: the API path needs a site-admin access
# token (read:admin). The only admin token we have is created out-of-band in
# the manual Phase 2b step and stored in secret/forgejo — but that KV secret is
# Terraform-managed (vault_kv_secret_v2.forgejo), so a later apply CLOBBERS the
# out-of-band key, breaking the mint. The CLI runs as the server itself (no
# token), so it has no such dependency.
#
# Runs on nomad01, which has the nomad CLI pointed at the local agent. `nomad
# alloc exec -job forgejo` finds the forgejo alloc on whatever node it runs
# (no node pin assumed); `su-exec git` drops from root (Forgejo refuses root).
# generate-runner-token is idempotent — it returns the current unused instance
# token until one is consumed — so re-running on every apply is harmless.
resource "null_resource" "forgejo_runner_token" {
  count = var.deploy_forgejo_runner && var.deploy_forgejo ? 1 : 0
  depends_on = [
    nomad_job.forgejo,
    vault_kv_secret_v2.forgejo_runner,
  ]

  triggers = {
    always = timestamp()
  }

  connection {
    type        = "ssh"
    host        = local.nomad01_ip
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      set -e
      VAULT_ADDR="${var.vault_address}"
      VAULT_TOKEN="${var.vault_token}"

      echo '[+] Generating runner registration token via forgejo CLI...'
      REG_TOKEN=$(nomad alloc exec -task forgejo -job forgejo \
        su-exec git forgejo actions generate-runner-token 2>/dev/null | tr -d '[:space:]')

      if [ -z "$REG_TOKEN" ]; then
        echo "[!] Could not generate a registration token. Is the forgejo job"
        echo "[!] running and reachable from the local Nomad agent? Leaving"
        echo "[!] secret/forgejo-runner.registration_token unchanged."
        exit 0
      fi

      echo '[+] Writing registration token to secret/forgejo-runner...'
      curl -sk -X POST -H "X-Vault-Token: $VAULT_TOKEN" -H "Content-Type: application/json" \
        "$VAULT_ADDR/v1/secret/data/forgejo-runner" \
        -d "{\"data\":{\"registration_token\":\"$REG_TOKEN\"}}" > /dev/null
      echo '[+] Runner registration token stored at secret/forgejo-runner'
      EOT
    ]
  }
}

resource "nomad_job" "forgejo_runner" {
  count = var.deploy_forgejo_runner && var.deploy_forgejo ? 1 : 0
  depends_on = [
    vault_policy.forgejo_runner,
    vault_jwt_auth_backend_role.forgejo_runner,
    vault_kv_secret_v2.forgejo_runner,
    null_resource.nomad_vault_config,
    null_resource.forgejo_runner_token,
    nomad_csi_volume_registration.forgejo_runner_data,
  ]

  jobspec = templatefile("${path.module}/templates/forgejo-runner.nomad.hcl.tpl", {
    dns_postfix = var.dns_postfix
    # Gates the CA-bundle override — see the template.
    acme_enabled = local.acme_active
  })
  detach = false

  # First run pulls docker:28-dind + the runner image and registers against
  # Forgejo. Default 5m create timeout is too tight; match the job's own 15m
  # progress_deadline.
  timeouts {
    create = "20m"
    update = "20m"
  }
}

resource "nomad_job" "docs" {
  depends_on = [
    null_resource.nomad_vault_config,
    null_resource.docs_build,
    nomad_csi_volume_registration.docs,
  ]

  jobspec = templatefile("${path.module}/templates/docs.nomad.hcl.tpl", {
    dns_postfix = var.dns_postfix
  })
  detach = false
}

# Periodic Netbox inventory sync. Pulls UniFi devices/networks into
# Netbox on a cron schedule (default every 6 hours). Replaces the
# one-shot null_resource.netbox_unifi_devices in netbox-inventory.tf
# for ongoing refresh — that resource only re-runs when its config
# triggers change, not when the actual UniFi data does.
resource "nomad_job" "netbox_sync" {
  count = var.deploy_netbox && var.unifi_address != "" ? 1 : 0
  depends_on = [
    nomad_job.netbox,
    vault_policy.netbox_sync,
    vault_jwt_auth_backend_role.netbox_sync,
    vault_kv_secret_v2.unifi,
    null_resource.nomad_vault_config,
  ]

  jobspec = templatefile("${path.module}/templates/netbox-sync.nomad.hcl.tpl", {
    sync_cron     = var.netbox_sync_cron
    sync_timezone = var.netbox_sync_timezone
    site_slug     = replace(lower(var.dns_postfix), ".", "-")
  })
  detach = false
}

# unifi-dns — UniFi local-DNS management app (Postgres + FastAPI + nginx SPA).
# Backend/frontend images must be published to GHCR first (they build from
# source; Nomad only pulls). See docs/unifi-dns-integration.md.
resource "nomad_job" "pulse" {
  count = var.deploy_pulse ? 1 : 0
  depends_on = [
    vault_policy.pulse,
    vault_jwt_auth_backend_role.pulse,
    vault_kv_secret_v2.pulse_oidc,
    null_resource.nomad_vault_config,
  ]

  # Reads secret/pulse (read-only PVE token + admin password) via WIF; that
  # secret is written by the infra layer (terraform/pulse-monitoring.tf), so
  # apply the infra layer with deploy_pulse=true first.
  jobspec = templatefile("${path.module}/templates/pulse.nomad.hcl.tpl", {
    dns_postfix = var.dns_postfix
    pulse_image = var.pulse_image
    # Gates the CA-bundle override — see the template.
    acme_enabled = local.acme_active
  })
  detach = false

  timeouts {
    create = "10m"
    update = "10m"
  }
}

resource "nomad_job" "unifi_dns" {
  count = var.deploy_unifi_dns ? 1 : 0
  depends_on = [
    vault_policy.unifi_dns,
    vault_jwt_auth_backend_role.unifi_dns,
    vault_kv_secret_v2.unifi_dns,
    vault_kv_secret_v2.unifi_dns_oidc,
    vault_kv_secret_v2.unifi,
    null_resource.nomad_vault_config,
  ]

  jobspec = templatefile("${path.module}/templates/unifi-dns.nomad.hcl.tpl", {
    dns_postfix              = var.dns_postfix
    unifi_address            = var.unifi_address
    unifi_site               = var.unifi_site
    unifi_dns_backend_image  = var.unifi_dns_backend_image
    unifi_dns_frontend_image = var.unifi_dns_frontend_image
    # Drives whether the task replaces its CA bundle — see the template.
    acme_enabled = local.acme_active
  })
  detach = false

  # First run pulls postgres:18 + the two GHCR images and runs alembic
  # migrations on backend start. Default 5m create timeout is too tight.
  timeouts {
    create = "20m"
    update = "20m"
  }
}

resource "nomad_job" "tailscale" {
  count = var.deploy_tailscale ? 1 : 0
  depends_on = [
    vault_policy.tailscale,
    vault_jwt_auth_backend_role.tailscale,
    null_resource.nomad_vault_config,
  ]

  jobspec = templatefile("${path.module}/templates/tailscale.nomad.hcl.tpl", {
    tailscale_subnet = coalesce(var.tailscale_advertise_routes, var.network_cidr)
  })
  detach = false
}

# Profile-folder reconciler — pre-creates per-user directories + ACLs on
# every opted-in NAS so AD users can land directly into their roaming
# profile share (no manual TrueNAS UI work per user). Deploys only when
# at least one nas_servers entry has provides_profiles=true.
resource "nomad_job" "profile_reconciler" {
  count = var.deploy_samba_ad && length(local.profile_nases) > 0 ? 1 : 0
  depends_on = [
    vault_policy.profile_reconciler,
    vault_jwt_auth_backend_role.profile_reconciler,
    null_resource.nas_profile_share,
    null_resource.nomad_vault_config,
    null_resource.ad_groups,
  ]

  jobspec = templatefile("${path.module}/templates/profile-reconciler.nomad.hcl.tpl", {
    cron_schedule = var.profile_reconciler_cron
    time_zone     = var.profile_reconciler_timezone
    profile_group = var.profile_group
    profile_nases = [for nas in var.nas_servers : {
      name             = nas.name
      address          = nas.address
      profile_dataset  = nas.profile_dataset
      profile_ad_group = nas.profile_ad_group
    } if nas.provides_profiles && nas.type == "truenas" && nas.profile_dataset != ""]
  })
  detach = false
}


# =============================================================================
# CSI plugin (csi-driver-nfs) — controller + node jobs
# =============================================================================
# Phase 1 of the GlusterFS → NAS-backed-CSI migration. Mounts the per-service
# NFS shares created by null_resource.nas_share into Nomad allocations.
# See plans/serene-brewing-cray.md for migration arc.

resource "nomad_job" "csi_controller" {
  count = var.deploy_csi ? 1 : 0
  # nomad_vault_config restarts the Nomad agents. Without this edge Terraform
  # applies this job in parallel with that restart and fails with
  #   dial tcp <node>:4646: connect: connection refused
  depends_on = [null_resource.nas_share, null_resource.nomad_vault_config]

  jobspec = templatefile("${path.module}/templates/csi-controller.nomad.hcl.tpl", {
    csi_driver_nfs_version = var.csi_driver_nfs_version
  })
  detach = false
}

resource "nomad_job" "csi_node" {
  count      = var.deploy_csi ? 1 : 0
  depends_on = [nomad_job.csi_controller, null_resource.nomad_vault_config]

  jobspec = templatefile("${path.module}/templates/csi-node.nomad.hcl.tpl", {
    csi_driver_nfs_version = var.csi_driver_nfs_version
  })
  detach = false
}
