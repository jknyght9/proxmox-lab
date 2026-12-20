variable "dns_postfix" { type = string }
variable "docker_name" {
  type = string 
  default = "docker-template"
}
variable "docker_vmid" {
  type = number
  default = 9801
}
variable "nomad_name" {
  type    = string
  default = "nomad-template"
}
variable "nomad_vmid" {
  type    = number
  default = 9802
}
variable "template_storage" {
  type        = string
  default     = "local"
  description = "Storage for Packer templates. Use shared storage (e.g., ceph-pool-01) for multi-node clusters."
}
variable "template_storage_type" {
  type        = string
  default     = "lvm"
  description = "Storage type: nfs, rbd, lvm, cephfs, dir, etc."
}
variable "proxmox_node" { type = string }
variable "proxmox_token_id" { type = string }
variable "proxmox_token_secret" { type = string }
variable "proxmox_url" { type = string }
variable root_password {
  type = string 
  default = "changeme123"
}
variable ssh_username {
  type = string 
  default = "labadmin"
} 
variable ssh_password {
  type = string
  default = "changeme123"
}
# SSH key for VM administration (templates use admin key, not enterprise key)
variable "ssh_private_key_file" {
  type = string
  description = "Path to admin private key for VM SSH"
  default = "/crypto/labadmin"
}
variable "ssh_public_key_file" {
  type = string
  description = "Path to admin public key for VM SSH"
  default = "/crypto/labadmin.pub"
}
variable "network_bridge" {
  type        = string
  description = "Proxmox network bridge for Packer VMs (must be reachable from Docker)"
  default     = "vmbr0"
}
variable "vault_addr" {
  type        = string
  description = "Vault address for fetching PKI root CA (e.g., https://10.1.50.114:8200). The VM fetches the cert directly during build."
}

# SSH key for Proxmox node administration (used by base template builders)
variable "ssh_enterprise_key_file" {
  type        = string
  description = "Path to enterprise private key for Proxmox node SSH"
  default     = "/crypto/labenterpriseadmin"
}

# Cloud-init snippet storage (shared storage with 'snippets' content type)
# Used by base template builders to upload the qemu-guest-agent snippet
variable "snippet_storage" {
  type        = string
  description = "Proxmox storage ID with 'snippets' content type (e.g., nfs-syno-templates)"
  default     = "local"
}

# DNS server cloud-init should hand to every clone of these base templates.
# Set on the base template via `qm set --nameserver` so clones don't depend
# on whatever the lab DHCP server happens to advertise (often nothing
# useful, or an internal Pi-hole that doesn't exist yet during a fresh
# bootstrap). Sourced from network.dns in bootstrap.yml.
variable "dns_server" {
  type        = string
  description = "DNS server for cloud-init network config on cloned VMs"
  default     = ""
}

# Base template VMIDs and image URLs
variable "base_ubuntu_vmid" {
  type    = number
  default = 9999
}
variable "ubuntu_image_url" {
  type    = string
  default = "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
}
variable "base_fedora_vmid" {
  type    = number
  default = 9998
}
variable "fedora_image_url" {
  type = string
  # Fedora 44, the current stable at the time of writing (45 is also out).
  # Fedora has no LTS, so this pin needs a conscious bump roughly twice a year;
  # an EOL release gets moved to archives.fedoraproject.org and the old URL 404s.
  default = "https://download.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-44-1.7.x86_64.qcow2"
}
variable "base_debian_vmid" {
  type    = number
  default = 9997
}
# Debian 13 "Trixie" genericcloud image. The `latest/` path tracks the current
# point release, so a template rebuild always pulls the newest Trixie build.
# Trixie (not Bookworm) is required for Proxmox Backup Server 4.x — the PBS
# no-subscription repo is keyed to the guest's Debian codename, and only the
# trixie repo carries the 4.x line (bookworm tops out at PBS 3.x). See
# terraform/vm-pbs/main.tf (null_resource.pbs_install).
variable "debian_image_url" {
  type    = string
  default = "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2"
}

# Distro versions stamped into the template name and notes. These are PINS: the
# known-good version a normal rebuild (--dev -> d22/d23) uses. --dev -> d25/d26
# ask each publisher what is current and override them for one run, so bumping
# the project's baseline stays a deliberate commit here.
#
# The version cannot be read from the image without mounting it, which is not
# portable across storage backends, so it lives here. The publisher's build id
# and release date ARE probed at build time - see each build's provenance block.
variable "ubuntu_version" {
  type    = string
  default = "24.04"
}
variable "debian_version" {
  type    = string
  default = "12"
}
variable "fedora_version" {
  type    = string
  default = "44"
}
