locals {
  # Extract Proxmox API host from endpoint URL for SSH connections
  proxmox_api_host = regex("^https?://([^:/]+)", var.proxmox_endpoint)[0]

  # Build node IP map from variable
  node_ip_map = var.proxmox_node_ips

  # Effective DNS nodes: use configured list or fall back to empty
  deploy_dns               = var.dns_backend == "pihole"
  effective_dns_main_nodes = local.deploy_dns && length(var.dns_main_nodes) > 0 ? var.dns_main_nodes : []

  # Prefix length for guest addresses. Previously taken from
  # var.dns_main_nodes[0].ip, which made every VM depend on the DNS LXC list
  # existing — so "do not deploy Pi-hole" could not be expressed at all.
  # network_cidr carries it directly; the old path remains as a fallback for
  # a tfvars written before network_cidr existed.
  network_prefix_len = var.network_cidr != "" ? split("/", var.network_cidr)[1] : (
    length(var.dns_main_nodes) > 0 ? split("/", var.dns_main_nodes[0].ip)[1] : "24"
  )
}

# =============================================================================
# Nomad Cluster (3-node, cloned from Packer nomad-template)
# =============================================================================

module "nomad" {
  source = "./vm-nomad"

  dns_postfix      = var.dns_postfix
  dns_primary_ip   = var.dns_primary_ipv4
  dns_resolver_ip  = var.dns_resolver_ipv4
  proxmox_endpoint = var.proxmox_endpoint
  proxmox_bridge   = var.network_interface_bridge
  node_ip_map      = local.node_ip_map
  vm_storage       = var.vm_storage
  template_node    = var.proxmox_target_node
  network_gateway  = var.network_gateway_address
  network_cidr_bits = local.network_prefix_len
  vm_configs        = var.nomad_vm_configs

  ssh_enterprise_private_key_file = var.ssh_enterprise_private_key_file
  ssh_admin_public_key_file       = var.ssh_admin_public_key_file
  ssh_admin_private_key_file      = replace(var.ssh_admin_public_key_file, ".pub", "")

  # Traefik HA Configuration (keepalived VIP)
  traefik_ha_enabled        = var.nomad_traefik_ha_enabled
  traefik_ha_vip            = var.nomad_traefik_ha_vip
  traefik_ha_vrrp_router_id = var.nomad_traefik_ha_vrrp_router_id
  traefik_ha_vrrp_password  = var.nomad_traefik_ha_vrrp_password
}

# =============================================================================
# Vault Nomad Job (deployed after Nomad cluster is healthy)
# =============================================================================

# Vault storage directories. With 3-node Raft HA each Nomad node gets
# its own per-host subdir (raft requires unique storage per peer).
# Created on every Nomad VM so the docker bind-mount can succeed at any
# `node.unique.name`.
resource "null_resource" "vault_directories" {
  for_each   = local.nomad_configured ? module.nomad.vm_ips : {}
  depends_on = [module.nomad]

  triggers = {
    host = each.value
  }

  connection {
    type        = "ssh"
    host        = each.value
    user        = "labadmin"
    private_key = file(replace(var.ssh_admin_public_key_file, ".pub", ""))
  }

  provisioner "remote-exec" {
    inline = [
      "sudo mkdir -p /var/lib/vault-data /var/lib/vault-tls",
      "sudo chmod 777 /var/lib/vault-data /var/lib/vault-tls",
    ]
  }
}

resource "nomad_job" "vault" {
  count      = local.nomad_configured ? 1 : 0
  depends_on = [null_resource.vault_directories]

  jobspec = templatefile("${path.module}/templates/vault.nomad.hcl.tpl", {
    dns_postfix       = var.dns_postfix
    vault_tls_enabled = var.vault_tls_enabled
    vault_version     = var.vault_version
    # Raft retry_join targets — every Nomad VM gets a Vault. Each peer
    # tries to join all the others; whoever's leader (or whoever's first
    # to init) wins.
    nomad_node_ips = values(module.nomad.vm_ips)
    # IP to seed into the container's /etc/hosts for vault/auth/traefik
    # FQDNs so Vault can resolve them without depending on Pi-hole DNS
    # (Nomad VM resolv.conf points at the gateway during deploy, and
    # cloud-init manage_etc_hosts wipes any /etc/hosts patch on reboot).
    internal_vip_ip = var.nomad_traefik_ha_vip != "" ? split("/", var.nomad_traefik_ha_vip)[0] : values(module.nomad.vm_ips)[0]
  })

  # Vault starts sealed after every restart — it can't pass health checks
  # until manually unsealed. Use detach=true so terraform doesn't block.
  detach = true
}

# =============================================================================
# Main DNS Cluster (Pi-hole LXC, one per Proxmox node)
# =============================================================================

module "dns-main" {
  # Only with the pihole backend. With "unifi" the records live on the
  # controller and these containers would be deployed and never used.
  count = local.deploy_dns ? 1 : 0

  source = "./lxc-pihole"

  cluster_name     = "main"
  nodes            = local.effective_dns_main_nodes
  network_bridge   = var.network_interface_bridge
  storage          = var.lxc_storage
  ostemplate       = var.lxc_ostemplate
  admin_password   = local.vault_configured ? data.vault_kv_secret_v2.pihole[0].data["admin_password"] : "vault-not-configured"
  root_password    = local.vault_configured ? data.vault_kv_secret_v2.pihole[0].data["root_password"] : "vault-not-configured"
  vmid_start       = 910
  is_sdn_network   = false
  proxmox_ssh_host = local.proxmox_api_host
  node_ip_map      = local.node_ip_map
  dns_zone         = var.dns_postfix
  bootstrap_dns    = var.bootstrap_dns
  dns_use_dot      = var.dns_use_dot

  ssh_enterprise_private_key_file = var.ssh_enterprise_private_key_file
  ssh_admin_public_key_file       = var.ssh_admin_public_key_file
  ssh_admin_private_key_file      = replace(var.ssh_admin_public_key_file, ".pub", "")

  # HA Configuration (keepalived VIP)
  enable_ha_vip     = var.enable_dns_ha_vip
  ha_vip_address    = var.dns_ha_vip_address
  ha_vrrp_router_id = var.dns_ha_vrrp_router_id
  ha_vrrp_password  = var.dns_ha_vrrp_password
}

# =============================================================================
# Kasm Workspaces (cloned from Docker template)
# =============================================================================

module "kasm" {
  count  = var.deploy_kasm ? 1 : 0
  source = "./vm-kasm"

  dns_postfix        = var.dns_postfix
  dns_primary_ip     = var.dns_primary_ipv4
  proxmox_endpoint   = var.proxmox_endpoint
  proxmox_bridge     = var.network_interface_bridge
  node_ip_map        = local.node_ip_map
  vm_storage         = var.vm_storage
  template_node      = var.proxmox_target_node
  network_gateway    = var.network_gateway_address
  network_cidr_bits  = local.network_prefix_len
  vm_configs         = var.kasm_vm_configs
  kasm_admin_password = local.vault_configured ? data.vault_kv_secret_v2.kasm[0].data["admin_password"] : "vault-not-configured"

  ssh_enterprise_private_key_file = var.ssh_enterprise_private_key_file
  ssh_admin_public_key_file       = var.ssh_admin_public_key_file
  ssh_admin_private_key_file      = replace(var.ssh_admin_public_key_file, ".pub", "")
}

# =============================================================================
# Build runner (Forgejo Actions, heavy image builds; cloned from Docker template)
# =============================================================================

module "builder" {
  count  = var.deploy_builder ? 1 : 0
  source = "./vm-builder"

  dns_postfix       = var.dns_postfix
  proxmox_endpoint  = var.proxmox_endpoint
  proxmox_bridge    = var.network_interface_bridge
  node_ip_map       = local.node_ip_map
  vm_storage        = var.vm_storage
  template_node     = var.proxmox_target_node
  network_gateway   = var.network_gateway_address
  network_cidr_bits = local.network_prefix_len
  vm_configs        = var.builder_vm_configs
  runner_labels     = var.builder_runner_labels

  # Both empty until Vault + the services-layer forgejo-runner exist; the
  # module's runner provisioner refuses to register without them.
  runner_registration_token = try(data.vault_kv_secret_v2.forgejo_runner[0].data["registration_token"], "")
  root_ca_pem               = try(data.vault_generic_secret.pki_root_ca[0].data["certificate"], "")

  ssh_enterprise_private_key_file = var.ssh_enterprise_private_key_file
  ssh_admin_public_key_file       = var.ssh_admin_public_key_file
  ssh_admin_private_key_file      = replace(var.ssh_admin_public_key_file, ".pub", "")
}

# =============================================================================
# Proxmox Backup Server (full VM, HA; cloned from the Debian base template)
#
# Root disk on cluster-shared storage (Ceph) so HA can relocate it; the
# backup datastore is a TrueNAS iSCSI LUN attached in-guest via open-iscsi.
# Register the resulting PBS datastore as a PVE storage (content=backup) named
# by pve_backup.storage so lib/proxmox/backupJob.sh can target it — see the
# module README / operator steps.
# =============================================================================

module "pbs" {
  count  = var.deploy_pbs ? 1 : 0
  source = "./vm-pbs"

  dns_postfix       = var.dns_postfix
  dns_primary_ip    = var.dns_primary_ipv4
  proxmox_endpoint  = var.proxmox_endpoint
  proxmox_bridge    = var.network_interface_bridge
  node_ip_map       = local.node_ip_map
  template_node     = var.pbs_template_node != "" ? var.pbs_template_node : var.proxmox_target_node
  network_gateway   = var.network_gateway_address
  network_cidr_bits = local.network_prefix_len
  vm_configs        = var.pbs_vm_configs

  iscsi_portal        = var.pbs_iscsi_portal
  iscsi_target_iqn    = var.pbs_iscsi_target_iqn
  iscsi_lun           = var.pbs_iscsi_lun
  iscsi_chap_user     = var.pbs_iscsi_chap_user
  iscsi_chap_password = var.pbs_iscsi_chap_password
  datastore_name      = var.pbs_datastore_name

  storage_bridge  = var.pbs_storage_bridge
  storage_vlan_id = var.pbs_storage_vlan_id

  ha_enabled     = var.pbs_ha_enabled
  ha_group_nodes = var.pbs_ha_group_nodes

  ssh_enterprise_private_key_file = var.ssh_enterprise_private_key_file
  ssh_admin_public_key_file       = var.ssh_admin_public_key_file
  ssh_admin_private_key_file      = replace(var.ssh_admin_public_key_file, ".pub", "")
}

# NOTE: Labnet SDN DNS cluster has been moved to feature/labnet-sdn branch.
# It will be re-integrated once the SDN implementation is stabilized.

# NOTE: step-ca module has been replaced by Vault PKI secrets engine.
# Certificate Authority is now provided by Vault at:
#   - Root CA: https://vault.<domain>/v1/pki/ca/pem
#   - Intermediate: pki_int/issue/acme-certs
