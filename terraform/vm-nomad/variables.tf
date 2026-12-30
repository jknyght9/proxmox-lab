variable "dns_postfix" {
  type = string
}

variable "proxmox_endpoint" {
  type        = string
  description = "Proxmox API endpoint URL"
}

variable "template_node" {
  type        = string
  description = "Proxmox node where the nomad-template (9802) lives"
  default     = "pve01"
}

variable "proxmox_bridge" {
  type = string
}

# SSH key for Proxmox node administration (used by provisioners to upload snippets)
variable "ssh_enterprise_private_key_file" {
  type        = string
  description = "Path to enterprise private key for Proxmox node SSH"
}

# SSH key for VM administration (injected via cloud-init)
variable "ssh_admin_public_key_file" {
  type        = string
  description = "Path to admin public key for VM SSH"
}

variable "ssh_admin_private_key_file" {
  type        = string
  description = "Path to admin private key for VM SSH (used by remote-exec provisioners)"
  default     = "/crypto/labadmin"
}

variable "nomad_datacenter" {
  type    = string
  default = "dc1"
}

variable "nomad_region" {
  type    = string
  default = "global"
}

# Removed: var.gluster_mount_path and var.gluster_volume_name. The
# GlusterFS install was retired in Phase 3 of the storage migration;
# services moved to CSI/NFS on the cluster_state NAS or local disk.

variable "node_ip_map" {
  type        = map(string)
  default     = {}
  description = "Map of Proxmox node names to their IP addresses for snippet uploads"
}

variable "dns_primary_ip" {
  type        = string
  default     = ""
  description = "Primary DNS server IP (Pi-hole). If empty, uses DHCP-provided DNS."
}

variable "dns_resolver_ip" {
  type        = string
  default     = ""
  description = <<-EOT
    Resolver the VMs point at post-boot, following dns_backend (Pi-hole VIP, or
    network.dns/gateway for unifi). Empty falls back to dns_primary_ip so the
    behaviour is unchanged for callers that don't set it.
  EOT
}

variable "vm_storage" {
  type        = string
  description = "Storage for VM disks (should match template storage)"
  default     = "local-lvm"
}

variable "network_gateway" {
  type        = string
  description = "Gateway IP for Nomad VMs (from bootstrap network.gateway)"
}

variable "network_cidr_bits" {
  type        = string
  description = "CIDR prefix length (e.g., 24)"
  default     = "24"
}

variable "vm_configs" {
  type = map(object({
    vm_id          = number
    name           = string
    ip             = string
    cores          = number
    memory         = number
    disk_size      = string
    vm_state       = string
    target_node    = string
    target_storage = string
    # Optional so existing tfvars without these fields still validate.
    sockets  = optional(number, 1)
    cpu_type = optional(string, "qemu64")
  }))
  description = "Nomad VM configurations. Required — must be passed in by parent module from bootstrap-generated tfvars (no hardcoded defaults so we don't quietly use a previous lab's IPs)."
}

# Traefik HA Configuration (keepalived VIP)
variable "traefik_ha_enabled" {
  type        = bool
  description = "Enable Traefik HA with keepalived VIP"
  default     = false
}

variable "traefik_ha_vip" {
  type        = string
  description = "Virtual IP address for Traefik HA with CIDR"
  default     = ""
}

variable "traefik_ha_vrrp_router_id" {
  type        = number
  description = "VRRP router ID for Traefik HA"
  default     = 53
}

variable "traefik_ha_vrrp_password" {
  type        = string
  sensitive   = true
  description = "VRRP authentication password for Traefik HA"
  default     = "traefik"
}

# Template this module clones from. 98xx is the server-template band — see the
# VMID scheme in lib/constants.sh. Previously hardcoded in the clone block,
# which meant the band could not be changed without editing three modules.
variable "template_vmid" {
  type        = number
  description = "VMID of the nomad-template to clone"
  default     = 9802
}
