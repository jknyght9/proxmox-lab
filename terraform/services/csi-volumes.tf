# =============================================================================
# CSI volume registrations — one per stateful service migrated off GlusterFS
#
# Each `nomad_csi_volume_registration` resource here tells Nomad about a
# pre-existing NFS share (created by null_resource.nas_share in
# nas-shares.tf) so service jobs can consume it via `volume "data" {}`
# stanzas. csi-driver-nfs doesn't implement CreateVolume — we register
# only — which is fine because the share was provisioned in Phase 0.
#
# Migration is per-service so this file grows one resource at a time as
# we cut services over. Order tracks plans/serene-brewing-cray.md Phase 2.
# =============================================================================

locals {
  csi_server = local.cluster_state_nas != null ? local.cluster_state_nas.address : ""
}

# Helper that other modules might want one day. Centralizes the share-path
# construction so we don't repeat "/mnt/<pool>/<dataset_root>/<svc>" in N
# places. Not used by anything else yet but worth keeping.
locals {
  csi_share_path = {
    for k, _ in local.cluster_state_services :
    k => "/mnt/${local.cluster_state_dataset_root}/${k}"
  }
}

# --- uptime-kuma ------------------------------------------------------------
resource "nomad_csi_volume_registration" "uptime_kuma" {
  count = var.deploy_csi && var.deploy_uptime_kuma ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id = "nfs"
  volume_id = "uptime-kuma-data"
  name      = "uptime-kuma-data"
  # csi-driver-nfs uses external_id as the volume handle for static
  # registrations. Convention: <server>#<share>#<nfs-version>.
  external_id = "${local.csi_server}#${local.csi_share_path["uptime-kuma"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = {
    server = local.csi_server
    share  = local.csi_share_path["uptime-kuma"]
  }

  context = {
    server = local.csi_server
    share  = local.csi_share_path["uptime-kuma"]
  }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

# --- lam (LDAP Account Manager) — three separate shares -----------------------
# LAM has three distinct container mount paths (apache config, server profile,
# PHP sessions). Each gets its own dataset+share since Nomad CSI doesn't
# support subpath mounting.
resource "nomad_csi_volume_registration" "lam_config" {
  count = var.deploy_csi && var.deploy_lam ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "lam-config-data"
  name        = "lam-config-data"
  external_id = "${local.csi_server}#${local.csi_share_path["lam-config"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = {
    server = local.csi_server
    share  = local.csi_share_path["lam-config"]
  }
  context = {
    server = local.csi_server
    share  = local.csi_share_path["lam-config"]
  }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

resource "nomad_csi_volume_registration" "lam_profile" {
  count = var.deploy_csi && var.deploy_lam ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "lam-profile-data"
  name        = "lam-profile-data"
  external_id = "${local.csi_server}#${local.csi_share_path["lam-profile"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = {
    server = local.csi_server
    share  = local.csi_share_path["lam-profile"]
  }
  context = {
    server = local.csi_server
    share  = local.csi_share_path["lam-profile"]
  }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

resource "nomad_csi_volume_registration" "lam_session" {
  count = var.deploy_csi && var.deploy_lam ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "lam-session-data"
  name        = "lam-session-data"
  external_id = "${local.csi_server}#${local.csi_share_path["lam-session"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = {
    server = local.csi_server
    share  = local.csi_share_path["lam-session"]
  }
  context = {
    server = local.csi_server
    share  = local.csi_share_path["lam-session"]
  }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

# --- authentik (Postgres + media/branding) ------------------------------------
resource "nomad_csi_volume_registration" "authentik_pg" {
  count = var.deploy_csi && var.deploy_authentik ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "authentik-pg-data"
  name        = "authentik-pg-data"
  external_id = "${local.csi_server}#${local.csi_share_path["authentik-pg"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = {
    server = local.csi_server
    share  = local.csi_share_path["authentik-pg"]
  }
  context = {
    server = local.csi_server
    share  = local.csi_share_path["authentik-pg"]
  }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

resource "nomad_csi_volume_registration" "authentik_data" {
  count = var.deploy_csi && var.deploy_authentik ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "authentik-data-data"
  name        = "authentik-data-data"
  external_id = "${local.csi_server}#${local.csi_share_path["authentik-data"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = {
    server = local.csi_server
    share  = local.csi_share_path["authentik-data"]
  }
  context = {
    server = local.csi_server
    share  = local.csi_share_path["authentik-data"]
  }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

# --- netbox (Postgres + Redis + media) ---------------------------------------
resource "nomad_csi_volume_registration" "netbox_pg" {
  count = var.deploy_csi && var.deploy_netbox ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "netbox-pg-data"
  name        = "netbox-pg-data"
  external_id = "${local.csi_server}#${local.csi_share_path["netbox-pg"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = { server = local.csi_server, share = local.csi_share_path["netbox-pg"] }
  context    = { server = local.csi_server, share = local.csi_share_path["netbox-pg"] }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

resource "nomad_csi_volume_registration" "netbox_redis" {
  count = var.deploy_csi && var.deploy_netbox ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "netbox-redis-data"
  name        = "netbox-redis-data"
  external_id = "${local.csi_server}#${local.csi_share_path["netbox-redis"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = { server = local.csi_server, share = local.csi_share_path["netbox-redis"] }
  context    = { server = local.csi_server, share = local.csi_share_path["netbox-redis"] }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

resource "nomad_csi_volume_registration" "netbox_data" {
  count = var.deploy_csi && var.deploy_netbox ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "netbox-data-data"
  name        = "netbox-data-data"
  external_id = "${local.csi_server}#${local.csi_share_path["netbox-data"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = { server = local.csi_server, share = local.csi_share_path["netbox-data"] }
  context    = { server = local.csi_server, share = local.csi_share_path["netbox-data"] }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

# --- forgejo (Postgres + data) -----------------------------------------------
resource "nomad_csi_volume_registration" "forgejo_pg" {
  count = var.deploy_csi && var.deploy_forgejo ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "forgejo-pg-data"
  name        = "forgejo-pg-data"
  external_id = "${local.csi_server}#${local.csi_share_path["forgejo-pg"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = { server = local.csi_server, share = local.csi_share_path["forgejo-pg"] }
  context    = { server = local.csi_server, share = local.csi_share_path["forgejo-pg"] }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

resource "nomad_csi_volume_registration" "forgejo_data" {
  count = var.deploy_csi && var.deploy_forgejo ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "forgejo-data-data"
  name        = "forgejo-data-data"
  external_id = "${local.csi_server}#${local.csi_share_path["forgejo-data"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = { server = local.csi_server, share = local.csi_share_path["forgejo-data"] }
  context    = { server = local.csi_server, share = local.csi_share_path["forgejo-data"] }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

# --- kaneo (Postgres) --------------------------------------------------------
# Single stateful dataset: the Kaneo Postgres sidecar. The kaneo app container
# itself holds no on-disk state worth persisting (all data lives in Postgres).
resource "nomad_csi_volume_registration" "kaneo_pg" {
  count = var.deploy_csi && var.deploy_kaneo ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "kaneo-pg-data"
  name        = "kaneo-pg-data"
  external_id = "${local.csi_server}#${local.csi_share_path["kaneo-pg"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = { server = local.csi_server, share = local.csi_share_path["kaneo-pg"] }
  context    = { server = local.csi_server, share = local.csi_share_path["kaneo-pg"] }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

# --- forgejo-runner (registration + config state) ----------------------------
# Single small dataset holding the runner's .runner registration file and its
# rendered config. dind storage + CI cache/workdir deliberately live on
# node-local ephemeral disk (overlayfs can't run on NFS), so only this tiny
# durable state needs a CSI volume.
resource "nomad_csi_volume_registration" "forgejo_runner_data" {
  count = var.deploy_csi && var.deploy_forgejo_runner && var.deploy_forgejo ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "forgejo-runner-data"
  name        = "forgejo-runner-data"
  external_id = "${local.csi_server}#${local.csi_share_path["forgejo-runner"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = { server = local.csi_server, share = local.csi_share_path["forgejo-runner"] }
  context    = { server = local.csi_server, share = local.csi_share_path["forgejo-runner"] }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

# --- docs (MkDocs build artifacts) -------------------------------------------
# Read-only multi-node — any Nomad node can serve the docs from the same NFS
# share. access_mode reflects that the consuming job mounts read_only.
resource "nomad_csi_volume_registration" "docs" {
  count = var.deploy_csi ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "docs-data"
  name        = "docs-data"
  external_id = "${local.csi_server}#${local.csi_share_path["docs"]}#"

  capability {
    access_mode     = "multi-node-reader-only"
    attachment_mode = "file-system"
  }

  parameters = {
    server = local.csi_server
    share  = local.csi_share_path["docs"]
  }

  context = {
    server = local.csi_server
    share  = local.csi_share_path["docs"]
  }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard", "ro"]
  }
}

# --- samadcon (Samba AD console) ---------------------------------------------
# Three shares for the same reason LAM needed three: Nomad CSI has no subpath
# semantics, so each container mount path needs its own NFS share. The volumes
# arrive root-owned and the container runs as uid 1000 with every capability
# dropped, so the job's prestart task chowns them before the console starts.
resource "nomad_csi_volume_registration" "samadcon_tls" {
  count = var.deploy_csi && var.deploy_samadcon ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "samadcon-tls-data"
  name        = "samadcon-tls-data"
  external_id = "${local.csi_server}#${local.csi_share_path["samadcon-tls"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = {
    server = local.csi_server
    share  = local.csi_share_path["samadcon-tls"]
  }
  context = {
    server = local.csi_server
    share  = local.csi_share_path["samadcon-tls"]
  }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

resource "nomad_csi_volume_registration" "samadcon_data" {
  count = var.deploy_csi && var.deploy_samadcon ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "samadcon-data"
  name        = "samadcon-data"
  external_id = "${local.csi_server}#${local.csi_share_path["samadcon-data"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = {
    server = local.csi_server
    share  = local.csi_share_path["samadcon-data"]
  }
  context = {
    server = local.csi_server
    share  = local.csi_share_path["samadcon-data"]
  }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}

resource "nomad_csi_volume_registration" "samadcon_logs" {
  count = var.deploy_csi && var.deploy_samadcon ? 1 : 0

  depends_on = [
    nomad_job.csi_controller,
    nomad_job.csi_node,
    null_resource.nas_share,
  ]

  plugin_id   = "nfs"
  volume_id   = "samadcon-logs"
  name        = "samadcon-logs"
  external_id = "${local.csi_server}#${local.csi_share_path["samadcon-logs"]}#"

  capability {
    access_mode     = "multi-node-multi-writer"
    attachment_mode = "file-system"
  }

  parameters = {
    server = local.csi_server
    share  = local.csi_share_path["samadcon-logs"]
  }
  context = {
    server = local.csi_server
    share  = local.csi_share_path["samadcon-logs"]
  }

  mount_options {
    fs_type     = "nfs"
    mount_flags = ["nfsvers=4.1", "hard"]
  }
}
