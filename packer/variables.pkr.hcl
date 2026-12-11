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
  type    = string
  # Fedora 42 was rotated out of the main releases tree to the archive mirror
  # (current stable is now F44). Pinned at 42 intentionally; repointed to the
  # archive host so the URL resolves. Bumping the release is a separate decision.
  default = "https://archives.fedoraproject.org/pub/archive/fedora/linux/releases/42/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-42-1.1.x86_64.qcow2"
}
variable "base_debian_vmid" {
  type    = number
  default = 9997
}
variable "debian_image_url" {
  type    = string
  default = "https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2"
}

# Distro versions stamped into the template name and notes. The release DATE is
# read from the image's Last-Modified header at build time, so it is never a
# guess; the version itself cannot be read without mounting the image, which is
# not portable across storage backends, so it lives here.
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
  default = "42"
}
