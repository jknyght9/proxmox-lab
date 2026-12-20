# =============================================================================
# SYSVOL replication between domain controllers
#
# Samba replicates the DIRECTORY but not the SYSVOL share's file contents.
# `samba-tool domain join DC` creates the share's skeleton and nothing else, so
# a replica DC comes up with no Policies/ tree at all. Verified here on
# 2026-12-16: dc01 held both default GPOs and both logon scripts, dc02 held an
# empty scripts/ directory and no Policies/ directory.
#
# Two things break as a result, both silently:
#
#   GPOs            — a client reads the GPO object and its version from LDAP
#                     on whichever DC answered, then fetches gpt.ini and
#                     Registry.pol from that DC's SYSVOL over SMB. Against a
#                     replica those files are absent, so no policy applies and
#                     gpresult reports differently depending on the DC.
#   Roaming profiles — the logon script that maps the profile drive
#                     (samba-ad-profiles.tf) is served from NETLOGON, which IS
#                     sysvol/<realm>/scripts. On a replica it is not there, so
#                     the drive is never mapped.
#
# Upstream ships no replacement for FRS/DFS-R. The documented workaround is
# rsync preserving extended attributes and POSIX ACLs, because the NT ACLs that
# make SYSVOL readable live in the user.NTACL xattr rather than in the mode
# bits. Both Nomad VMs run rsync 3.2.8 built with ACLs and xattrs over ext4, so
# the attributes survive the copy.
#
# Direction is a pull from the PDC emulator, which is where both GPMC and
# samba-tool write by default. Each replica pulls, so adding a DC costs one
# authorized_keys entry rather than a new push target.
# =============================================================================

locals {
  # Mirrors the hardcoded dc01/dc02 groups in templates/samba-ad.nomad.hcl.tpl.
  # The container bind-mounts /opt/samba-dcNN/samba onto /var/lib/samba, so
  # sysvol is reachable on the host without entering the container.
  sysvol_source = {
    name = "DC01"
    host = var.nomad_node_ips["nomad01"]
    path = "/opt/samba-dc01/samba/sysvol"
  }

  sysvol_replicas = var.deploy_samba_ad && contains(keys(var.nomad_node_ips), "nomad02") ? {
    dc02 = {
      name = "DC02"
      host = var.nomad_node_ips["nomad02"]
      path = "/opt/samba-dc02/samba/sysvol"
    }
  } : {}
}

# --- Transport key ------------------------------------------------------------
#
# Deliberately NOT the operator labadmin key: that one lives only on the
# workstation, and putting it on a Nomad VM would widen its blast radius to
# every host it opens. This key is confined by a forced command (below) to
# reading one directory.
resource "tls_private_key" "sysvol_sync" {
  count     = length(local.sysvol_replicas) > 0 ? 1 : 0
  algorithm = "ED25519"
}

resource "vault_kv_secret_v2" "sysvol_sync" {
  count = length(local.sysvol_replicas) > 0 ? 1 : 0
  mount = vault_mount.secret.path
  name  = "sysvol-sync"
  data_json = jsonencode({
    private_key = tls_private_key.sysvol_sync[0].private_key_openssh
    public_key  = tls_private_key.sysvol_sync[0].public_key_openssh
    source_host = local.sysvol_source.host
    source_path = local.sysvol_source.path
  })
}

# --- Source side: a read-only, single-directory entry on the PDC emulator ------
#
# rrsync (shipped with rsync at /usr/bin/rrsync) confines the session to one
# directory and, with -ro, refuses writes. `restrict` turns off port and agent
# forwarding, X11 and the pty. `from=` limits it to the replica addresses. The
# key therefore cannot be used to get a shell, to read anything outside sysvol,
# or to write to sysvol.
#
# It is installed for root because sysvol is mode 0770 root:3000000, where
# 3000000 is a Samba idmap group that no host account belongs to. Granting
# labadmin a blanket `sudo rsync` instead would hand the key full root.
resource "null_resource" "sysvol_sync_source" {
  count      = length(local.sysvol_replicas) > 0 ? 1 : 0
  depends_on = [nomad_job.samba_ad]

  triggers = {
    public_key = tls_private_key.sysvol_sync[0].public_key_openssh
    from_hosts = join(",", [for r in local.sysvol_replicas : r.host])
    path       = local.sysvol_source.path
  }

  connection {
    type        = "ssh"
    host        = local.sysvol_source.host
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      set -e
      echo '[+] Authorising the sysvol-sync key on ${local.sysvol_source.name}'

      if [ ! -x /usr/bin/rrsync ]; then
        echo '[!] /usr/bin/rrsync is missing - cannot confine the key, refusing'
        exit 1
      fi

      sudo install -d -m 0700 /root/.ssh
      sudo touch /root/.ssh/authorized_keys
      sudo chmod 0600 /root/.ssh/authorized_keys

      # Replace our own line only, matched on the trailing comment, so an
      # operator's own root keys are left untouched.
      sudo sed -i '/ sysvol-sync$/d' /root/.ssh/authorized_keys
      printf '%s\n' 'command="/usr/bin/rrsync -ro ${local.sysvol_source.path}",restrict,from="${join(",", [for r in local.sysvol_replicas : r.host])}" ${trimspace(tls_private_key.sysvol_sync[0].public_key_openssh)} sysvol-sync' \
        | sudo tee -a /root/.ssh/authorized_keys > /dev/null

      echo '[+] Confined to ${local.sysvol_source.path}, read-only, from ${join(",", [for r in local.sysvol_replicas : r.host])}'
      EOT
    ]
  }
}

# --- Replica side: key, sync script, systemd timer -----------------------------
resource "null_resource" "sysvol_sync_replica" {
  for_each   = local.sysvol_replicas
  depends_on = [null_resource.sysvol_sync_source, null_resource.logon_script]

  triggers = {
    public_key  = tls_private_key.sysvol_sync[0].public_key_openssh
    source_host = local.sysvol_source.host
    source_path = local.sysvol_source.path
    dest_path   = each.value.path
    dc_name     = each.value.name
    script      = filemd5("${path.module}/files/sysvol-sync.sh")
  }

  connection {
    type        = "ssh"
    host        = each.value.host
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "file" {
    content     = tls_private_key.sysvol_sync[0].private_key_openssh
    destination = "/tmp/sysvol-sync.key"
  }

  provisioner "file" {
    content = templatefile("${path.module}/files/sysvol-sync.sh", {
      source_host = local.sysvol_source.host
      dest_path   = each.value.path
      dc_name     = each.value.name
    })
    destination = "/tmp/sysvol-sync.sh"
  }

  provisioner "file" {
    content     = <<-UNIT
      [Unit]
      Description=Replicate SYSVOL from the PDC emulator
      Documentation=https://wiki.samba.org/index.php/Rsync_based_SysVol_replication_workaround
      After=network-online.target docker.service
      Wants=network-online.target

      [Service]
      Type=oneshot
      ExecStart=/usr/local/bin/sysvol-sync
    UNIT
    destination = "/tmp/sysvol-sync.service"
  }

  provisioner "file" {
    content     = <<-UNIT
      [Unit]
      Description=Replicate SYSVOL from the PDC emulator every 5 minutes

      [Timer]
      OnBootSec=3min
      OnUnitActiveSec=5min
      AccuracySec=30s

      [Install]
      WantedBy=timers.target
    UNIT
    destination = "/tmp/sysvol-sync.timer"
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      set -e
      echo '[+] Installing sysvol sync on ${each.value.name}'

      sudo install -d -m 0700 /etc/sysvol-sync
      sudo install -m 0600 -o root -g root /tmp/sysvol-sync.key /etc/sysvol-sync/id_ed25519
      sudo install -m 0755 -o root -g root /tmp/sysvol-sync.sh  /usr/local/bin/sysvol-sync
      sudo install -m 0644 -o root -g root /tmp/sysvol-sync.service /etc/systemd/system/sysvol-sync.service
      sudo install -m 0644 -o root -g root /tmp/sysvol-sync.timer   /etc/systemd/system/sysvol-sync.timer
      rm -f /tmp/sysvol-sync.key /tmp/sysvol-sync.sh /tmp/sysvol-sync.service /tmp/sysvol-sync.timer

      # Pin the source host key now rather than trusting the first connection
      # from inside a timer, where nobody would see a mismatch.
      sudo ssh-keyscan -T 10 ${local.sysvol_source.host} 2>/dev/null \
        | sudo tee /etc/sysvol-sync/known_hosts > /dev/null
      sudo chmod 0644 /etc/sysvol-sync/known_hosts

      sudo systemctl daemon-reload
      sudo systemctl enable --now sysvol-sync.timer

      echo '[+] Running the first sync now'
      sudo systemctl start sysvol-sync.service
      sudo systemctl status sysvol-sync.service --no-pager -l | tail -25
      EOT
    ]
  }
}
