# =============================================================================
# Service Directories — created before Nomad jobs deploy
# Replaces: mkdir calls scattered across deploy scripts
#
# Post-gluster-decommission this only handles:
#   - Samba DCs (local-disk per Nomad VM, not migrated to CSI/NFS)
#   - LAM config bootstrap (NFS share is pre-created in Phase 0, but
#     we still need to seed it from the container image's defaults)
#
# All other services either get their state from the cluster_state NAS
# (Phase 0 created the datasets + shares) or from Vault PKI / Nomad
# template stanzas at runtime. The old gluster mkdir was a no-op for
# everything except Samba and LAM-bootstrap after Phase 2 landed; this
# file now reflects that.
# =============================================================================

# LAM config bootstrap — extract defaults from container image once.
# The lam-config CSI volume's NFS share (Phase 0) starts empty; LAM's
# entrypoint will regenerate lam.conf, but image-shipped helpers like
# apache.conf live in /etc/ldap-account-manager and need to be seeded.
# We mount the NFS share temporarily on nomad01, dump the container's
# defaults into it, unmount.
resource "null_resource" "lam_bootstrap" {
  count = var.deploy_lam ? 1 : 0

  triggers = {
    deploy_lam = var.deploy_lam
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
      MNT=/tmp/nfs-lam-bootstrap
      sudo mkdir -p $MNT
      sudo mount -t nfs -o nfsvers=4.1 ${local.cluster_state_nas.address}:/mnt/${local.cluster_state_dataset_root}/lam-config $MNT
      if [ -f $MNT/config.cfg ]; then
        echo '[+] LAM config already seeded, skipping bootstrap'
        sudo umount $MNT && sudo rmdir $MNT
        exit 0
      fi
      echo '[+] Bootstrapping LAM default config from container into NFS share...'
      sudo docker rm -f lam-bootstrap 2>/dev/null || true
      sudo docker pull ghcr.io/ldapaccountmanager/lam:9.6.RC1
      sudo docker create --name lam-bootstrap ghcr.io/ldapaccountmanager/lam:9.6.RC1
      sudo docker cp lam-bootstrap:/etc/ldap-account-manager/. $MNT/
      sudo docker rm lam-bootstrap
      sudo chmod -R 777 $MNT
      sudo umount $MNT && sudo rmdir $MNT
      echo '[+] LAM config bootstrapped'
      EOT
    ]
  }
}

# Samba DC uses local storage on each node — never on shared storage
# (POSIX-ACL semantics, AD replication handles redundancy). One mkdir
# per DC's host VM.
#
# Each DC also gets its own resolv.conf, bind-mounted over /etc/resolv.conf by
# the job. A domain controller MUST resolve through DNS that serves its own
# zone: DRS identifies a replication partner by <objectGUID>._msdcs.<forest>,
# and those CNAMEs exist only in Samba's internal DNS. Without this the
# container inherits the host's stub resolver, which on a `dns_backend: unifi`
# lab forwards to the gateway and knows nothing of _msdcs or the SRV records.
# drepl then fails every sync with NT_STATUS_OBJECT_NAME_NOT_FOUND, surfaced by
# samba-tool as WERR_FILE_NOT_FOUND. Diagnosed 2026-12-16 after 1638 consecutive
# failures: `drs replicate --local <dest> <source>` succeeded (it takes a
# hostname) while DsReplicaSync failed (it takes the GUID CNAME).
#
# A replica lists the first DC ahead of itself, because at join time its own
# DNS does not hold the zone yet. Docker ignores --dns under
# network_mode = host, so this has to be a mount rather than a dns_servers
# setting.
resource "null_resource" "samba_directories" {
  for_each = var.deploy_samba_ad ? {
    dc01 = { node = "nomad01", ip = var.nomad_node_ips["nomad01"], dir = "/opt/samba-dc01", resolvers = [var.nomad_node_ips["nomad01"]] }
    dc02 = length(var.nomad_node_ips) > 1 ? { node = "nomad02", ip = var.nomad_node_ips["nomad02"], dir = "/opt/samba-dc02", resolvers = [var.nomad_node_ips["nomad01"], var.nomad_node_ips["nomad02"]] } : null
  } : {}

  # Without triggers a null_resource runs once and never again, so a change to
  # the resolver list would never reach an existing deployment.
  triggers = {
    resolvers = join(",", each.value.resolvers)
    realm     = var.ad_realm
  }

  connection {
    type        = "ssh"
    host        = each.value.ip
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "remote-exec" {
    inline = [
      "sudo mkdir -p ${each.value.dir}/samba/private ${each.value.dir}/krb5",
      "[ -f ${each.value.dir}/smb.conf ] || sudo touch ${each.value.dir}/smb.conf",
      "printf '%s\\n' '# Managed by terraform/services/service-directories.tf' ${join(" ", [for r in each.value.resolvers : "'nameserver ${r}'"])} 'search ${lower(var.ad_realm)}' 'options timeout:1 attempts:2 edns0' | sudo tee ${each.value.dir}/resolv.conf > /dev/null",
      "sudo chmod 0644 ${each.value.dir}/resolv.conf",
      "echo '[+] Samba DC directory prepared at ${each.value.dir} on ${each.value.node}'",
    ]
  }
}

# --- SAMADCON -----------------------------------------------------------------
locals {
  # The domain controllers SAMADCON talks to, which are also the resolvers it
  # uses: Kerberos and DC discovery both go through SRV records that exist
  # only in the AD zone. Mirrors the dc01/dc02 placement hardcoded in
  # templates/samba-ad.nomad.hcl.tpl; a single-node lab gets DC01 only.
  #
  # There is no resolv.conf null_resource for this job, unlike the DC
  # containers: SAMADCON runs on Nomad bridge networking, where the network
  # stanza's dns block is the supported mechanism and a bind mount over
  # /etc/resolv.conf would race Nomad's own.
  samadcon_dc_hosts = compact([
    var.nomad_node_ips["nomad01"],
    length(var.nomad_node_ips) > 1 ? var.nomad_node_ips["nomad02"] : "",
  ])
}
