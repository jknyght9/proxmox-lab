#!/usr/bin/env bash

# =============================================================================
# constants.sh - Shared constants used across setup.sh library modules
# =============================================================================

# VM/LXC user accounts
VM_USER="labadmin"
LXC_USER="root"

# GlusterFS paths
GLUSTER_BRICK="/data/gluster"
GLUSTER_VOLUME="nomad-data"
NOMAD_DATA_DIR="/srv/gluster/nomad-data"

# Nomad job directories (on GlusterFS)
TRAEFIK_DIR="$NOMAD_DATA_DIR/traefik"
VAULT_DIR="$NOMAD_DATA_DIR/vault"
AUTHENTIK_DIR="$NOMAD_DATA_DIR/authentik"

# VM ID ranges - LXC containers
VMID_STEP_CA=902
VMID_NOMAD_START=905
VMID_NOMAD_END=907
VMID_DNS_START=910
VMID_DNS_END=912
VMID_LABNET_DNS_START=920
VMID_LABNET_DNS_END=922
VMID_KASM=930

# VM ID ranges - Packer templates
#
# 9xxx is templates. Within it:
#   99xx  base cloud images (parents of everything else)
#   98xx  server templates  (cloned from a base, service software baked in)
#   97xx  workstation templates
# 90xx is NOT ours — the operator's own images live there.
#
# Within 99xx, the three PINNED bases sit at the top and never move: the 98xx
# server templates clone from VMID_BASE_UBUNTU, so that slot has to be stable.
# Builds of the newest upstream release are allocated by counting DOWN from
# VMID_BASE_BAND_TOP into the free slots below the pins, so trying a new
# release never destroys the baseline a deploy depends on.
#
# The band is laid out in GENERATIONS of one slot per distro, each distro
# always in the same column, ordered so that ASCENDING VMID reads
# alphabetically (which is how the PVE list sorts by default):
#
#   gen 0   9999 ubuntu   9998 fedora   9997 debian   <- these three pins
#   gen 1   9996 ubuntu   9995 fedora   9994 debian
#   gen 2   9993 ubuntu   9992 fedora   9991 debian
#
# The pins below ARE generation 0 of that formula; _allocateLatestVmid in
# lib/proxmox/rebuildBaseTemplates.sh computes the rest and never hands out
# generation 0.
VMID_BASE_UBUNTU=9999
VMID_BASE_FEDORA=9998
VMID_BASE_DEBIAN=9997
VMID_BASE_BAND_TOP=9999
VMID_BASE_BAND_FLOOR=9900
VMID_DOCKER_TEMPLATE=9801
VMID_NOMAD_TEMPLATE=9802
VMID_WS_WIN10=9701

# Back-compat alias: older code says VMID_BASE_TEMPLATE for the Ubuntu base.
VMID_BASE_TEMPLATE=$VMID_BASE_UBUNTU

# LXC template for Pi-hole containers (Debian only)
# Format: "search_pattern|exact_filename"
LXC_TEMPLATES=(
  "debian-12-standard|debian-12-standard_12.12-1_amd64.tar.zst"
)
LXC_DEFAULT_TEMPLATE="debian-12-standard_12.12-1_amd64.tar.zst"

# Vault credentials file (gitignored - contains sensitive data)
VAULT_CREDENTIALS_FILE="$SCRIPT_DIR/crypto/vault-credentials.json"

# Samba AD Domain Controller configuration
# AD_REALM and AD_DOMAIN are derived dynamically from DNS_POSTFIX in deploySambaAD.sh
# Example: DNS_POSTFIX="mylab.lan" -> AD_REALM="AD.MYLAB.LAN", AD_DOMAIN="AD"
SAMBA_DC01_DIR="$NOMAD_DATA_DIR/samba-dc01"
SAMBA_DC02_DIR="$NOMAD_DATA_DIR/samba-dc02"
