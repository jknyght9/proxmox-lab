# =============================================================================
# vm-pbs module variables
#
# Proxmox Backup Server as a full VM (not an LXC), cloned from the Debian 12
# base template. HA-capable because its root disk lives on cluster-shared
# storage (Ceph); the backup datastore is a TrueNAS iSCSI LUN attached
# in-guest via open-iscsi, so the single-writer block device follows the VM
# when HA relocates it (no PVE-level multi-attach of the raw LUN — see the
# SAN LVM-thin multi-attach corruption note).
#
# Site-specific values (Ceph storage id, iSCSI portal/target IQN, network,
# node names) are passed in from bootstrap-generated / overlay tfvars. No
# site values are hardcoded here.
# =============================================================================

variable "dns_postfix" {
  type        = string
  description = "Domain suffix for the PBS host FQDN"
}

variable "proxmox_endpoint" {
  type        = string
  description = "Proxmox API endpoint URL (host is also used for ha-manager SSH)"
}

variable "proxmox_bridge" {
  type        = string
  description = "Proxmox network bridge for the PBS VM"
}

variable "template_node" {
  type        = string
  description = "Proxmox node where the PBS source template lives"
  default     = "pve01"
}

variable "pbs_template_vm_id" {
  type        = number
  description = "VMID of the Debian base template to clone for PBS (PBS is Debian-based)"
  default     = 9997
}

variable "node_ip_map" {
  type        = map(string)
  default     = {}
  description = "Map of Proxmox node names to IPs for snippet uploads"
}

variable "network_gateway" {
  type        = string
  description = "Gateway IP for the PBS VM"
}

variable "network_cidr_bits" {
  type        = string
  description = "CIDR prefix length (e.g. 24)"
  default     = "24"
}

variable "dns_primary_ip" {
  type        = string
  default     = ""
  description = "Primary internal DNS (Pi-hole/UniFi). Empty = keep gateway DNS."
}

# --- SSH keys ---------------------------------------------------------------

variable "ssh_enterprise_private_key_file" {
  type        = string
  description = "Private key for Proxmox node SSH (snippet upload + ha-manager)"
}

variable "ssh_admin_public_key_file" {
  type        = string
  description = "Admin public key injected into the PBS VM via cloud-init"
}

variable "ssh_admin_private_key_file" {
  type        = string
  description = "Admin private key for in-guest remote-exec provisioners"
  default     = "/crypto/labadmin"
}

# --- VM config --------------------------------------------------------------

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
    target_storage = string # root-disk datastore: MUST be cluster-shared (Ceph) for HA
    sockets        = optional(number, 1)
    cpu_type       = optional(string, "host")
    # Optional second NIC on the storage network (e.g. VLAN 122) so the
    # in-guest iSCSI initiator can reach the datastore LUN. CIDR form, e.g.
    # "192.168.122.40/24". Requires storage_bridge to be set.
    storage_ip = optional(string, "")
  }))
  description = "PBS VM configuration keyed by hostname (normally a single entry)"
  default     = {}
}

variable "storage_bridge" {
  type        = string
  description = "PVE bridge carrying the storage network (e.g. vmbr122) for the PBS VM's second NIC. Empty = no storage NIC."
  default     = ""
}

variable "storage_vlan_id" {
  type        = number
  description = "VLAN tag for the storage NIC. 0 = untagged (use when storage_bridge is already a native-VLAN bridge)."
  default     = 0
}

# --- iSCSI datastore backing (TrueNAS LUN, attached in-guest) ---------------

variable "iscsi_portal" {
  type        = string
  description = "iSCSI target portal, host or host:port (e.g. 10.1.50.120 or 10.1.50.120:3260)"
  default     = ""
}

variable "iscsi_target_iqn" {
  type        = string
  description = "Exact iSCSI target IQN for the PBS LUN (from TrueNAS). Pinned so we only log into this target."
  default     = ""
}

variable "iscsi_lun" {
  type        = number
  description = "LUN number of the datastore extent on the target"
  default     = 0
}

variable "iscsi_chap_user" {
  type        = string
  description = "CHAP username (empty = no CHAP)"
  default     = ""
}

variable "iscsi_chap_password" {
  type        = string
  sensitive   = true
  description = "CHAP password (empty = no CHAP)"
  default     = ""
}

variable "datastore_name" {
  type        = string
  description = "PBS datastore name"
  default     = "main"
}

variable "datastore_mount" {
  type        = string
  description = "In-guest mount point for the iSCSI LUN that holds the datastore"
  default     = "/mnt/datastore/pbs"
}

variable "datastore_fs" {
  type        = string
  description = "Filesystem to create on the LUN if it is unformatted"
  default     = "xfs"
}

variable "datastore_gc_schedule" {
  type        = string
  description = "PBS garbage-collection schedule (systemd calendar event)"
  default     = "daily"
}

variable "prune_keep" {
  type = object({
    last    = optional(number, 3)
    daily   = optional(number, 14)
    weekly  = optional(number, 6)
    monthly = optional(number, 6)
  })
  description = "PBS prune-job retention for the datastore"
  default     = {}
}

variable "prune_schedule" {
  type        = string
  # systemd calendar event. "daily 01:00" is INVALID (the keyword "daily"
  # must stand alone); use a bare "HH:MM" for a daily run, or "sat 02:00".
  description = "PBS prune-job schedule (systemd calendar event)"
  default     = "01:00"
}

# --- HA ---------------------------------------------------------------------

variable "ha_enabled" {
  type        = bool
  description = "Register the PBS VM with Proxmox HA (ha-manager) so it relocates on node failure"
  default     = true
}

variable "ha_group" {
  type        = string
  description = "HA group name for the PBS VM"
  default     = "pbs-ha"
}

variable "ha_group_nodes" {
  type        = list(string)
  description = "PVE node names the HA group may run on. Optionally 'node:priority' (higher = preferred). Required when ha_enabled."
  default     = []
}

variable "ha_max_relocate" {
  type        = number
  description = "ha-manager max_relocate for the PBS VM"
  default     = 1
}

variable "ha_max_restart" {
  type        = number
  description = "ha-manager max_restart for the PBS VM"
  default     = 1
}
