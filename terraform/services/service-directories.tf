# ======================================================================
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

  # Parallel-run migration override: when var.samadcon_realm/_dc_hosts are set,
  # the console targets that realm and those DCs instead of the legacy ones.
  # Empty overrides fall back to var.ad_realm and the samba-ad DC placement.
  samadcon_realm_effective    = var.samadcon_realm != "" ? var.samadcon_realm : var.ad_realm
  samadcon_dc_hosts_effective = length(var.samadcon_dc_hosts) > 0 ? var.samadcon_dc_hosts : local.samadcon_dc_hosts
}

# --- SSP (LTB Self-Service-Password) ------------------------------------------
# SSP is part of the AD package and must bind the SAME realm/DCs the console
# manages — during a parallel-run migration that is the go-forward realm, not
# the legacy var.ad_realm. So it reuses SAMADCON's effective-realm resolution
# rather than deriving its own, keeping one source of truth for "which AD is
# live". The base DN and the dedicated bind account's DN are derived from that
# effective realm with the same split("."->DC=) formula as local.ad_base_dn.
locals {
  ssp_realm_effective    = local.samadcon_realm_effective
  ssp_dc_hosts_effective = local.samadcon_dc_hosts_effective
  ssp_base_dn = local.ssp_realm_effective != "" ? join(",", [
    for part in split(".", lower(local.ssp_realm_effective)) : "DC=${part}"
  ]) : ""
  ssp_bind_dn = "CN=ssp-bind,CN=Users,${local.ssp_base_dn}"
  # LDAPS failover list, one URI per effective DC. dcNN.<realm-domain> matches
  # the SANs on the DCs' Vault-PKI LDAPS certs; the job resolves these names
  # through the DCs themselves (network.dns = the DC IPs). realm-domain ==
  # dns_postfix here, but derive from the effective realm to stay correct if
  # they ever diverge.
  ssp_ldap_url = join(" ", [
    for i, _ in local.ssp_dc_hosts_effective :
    "ldaps://dc${format("%02d", i + 1)}.${lower(local.ssp_realm_effective)}"
  ])
}
