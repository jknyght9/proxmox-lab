locals {
  proxmox_api_host = regex("^https?://([^:/]+)", var.proxmox_endpoint)[0]

  # iSCSI portal normalized to host:port for the by-path device name.
  iscsi_portal = length(regexall(":", var.iscsi_portal)) > 0 ? var.iscsi_portal : "${var.iscsi_portal}:3260"

  ha_nodes_csv = join(",", var.ha_group_nodes)

  # NIC list per VM: primary (VM network) first, optional storage NIC second.
  # Order matters — it maps to network_device + ip_config order (eth0, eth1).
  pbs_nics = {
    for k, v in var.vm_configs : k => concat(
      [{
        bridge  = var.proxmox_bridge
        vlan_id = 0
        address = "${v.ip}/${var.network_cidr_bits}"
        gateway = var.network_gateway
      }],
      (var.storage_bridge != "" && try(v.storage_ip, "") != "") ? [{
        bridge  = var.storage_bridge
        vlan_id = var.storage_vlan_id
        address = v.storage_ip
        gateway = "" # storage net has no default route; primary keeps the gateway
      }] : []
    )
  }
}

# Render cloud-init user data
resource "local_file" "pbs_user_data" {
  for_each = var.vm_configs
  filename = "${path.module}/rendered/${each.value.name}-user-data.yml"
  content = templatefile("${path.module}/cloudinit/pbs-user-data.tmpl", {
    hostname            = each.value.name
    ssh_authorized_keys = file(var.ssh_admin_public_key_file)
  })
}

# Upload the cloud-init snippet to the target node
resource "null_resource" "upload_snippet" {
  for_each   = var.vm_configs
  depends_on = [local_file.pbs_user_data]

  triggers = {
    sha = sha256(local_file.pbs_user_data[each.key].content)
  }

  connection {
    type        = "ssh"
    host        = lookup(var.node_ip_map, each.value.target_node, local.proxmox_api_host)
    user        = "root"
    private_key = file(var.ssh_enterprise_private_key_file)
  }

  provisioner "remote-exec" {
    inline = ["mkdir -p /var/lib/vz/snippets"]
  }
  provisioner "file" {
    source      = local_file.pbs_user_data[each.key].filename
    destination = "/var/lib/vz/snippets/${each.value.name}-user-data.yml"
  }
}

# PBS VM — cloned from the Debian base template. Root disk on cluster-shared
# (Ceph) storage so HA can relocate it; the backup datastore is a separate
# iSCSI LUN attached in-guest (null_resource.pbs_iscsi below).
resource "proxmox_virtual_environment_vm" "pbs" {
  for_each   = var.vm_configs
  depends_on = [null_resource.upload_snippet]

  vm_id     = each.value.vm_id
  name      = each.value.name
  node_name = each.value.target_node
  on_boot   = true
  tags      = ["terraform", "infra", "vm", "pbs"]

  clone {
    vm_id     = var.pbs_template_vm_id
    node_name = var.template_node
  }

  agent {
    enabled = true
  }

  cpu {
    sockets = each.value.sockets
    cores   = each.value.cores
    type    = each.value.cpu_type
  }

  memory {
    dedicated = each.value.memory
  }

  disk {
    interface    = "scsi0"
    size         = tonumber(replace(each.value.disk_size, "G", ""))
    datastore_id = each.value.target_storage
  }

  dynamic "network_device" {
    for_each = local.pbs_nics[each.key]
    content {
      bridge  = network_device.value.bridge
      model   = "virtio"
      vlan_id = network_device.value.vlan_id
    }
  }

  initialization {
    # Keep the cloud-init drive on the SAME cluster-shared storage as the
    # root disk. bpg otherwise defaults it to node-local (local-lvm), which
    # would strand the drive when ha-manager relocates the VM — the VM could
    # not start on the new node. Shared storage makes both disks follow.
    datastore_id = each.value.target_storage

    user_account {
      username = "labadmin"
      keys     = [trimspace(file(var.ssh_admin_public_key_file))]
    }
    # One ip_config per NIC, in the same order (eth0 = VM net, eth1 = storage).
    dynamic "ip_config" {
      for_each = local.pbs_nics[each.key]
      content {
        ipv4 {
          address = ip_config.value.address
          # Only the primary NIC carries a gateway; omit it on the storage NIC
          # (blank string would set an invalid default route).
          gateway = ip_config.value.gateway != "" ? ip_config.value.gateway : null
        }
      }
    }
    dns {
      # Gateway DNS for first boot (apt/repo); switched to internal DNS by
      # null_resource.pbs_dns_switch after the datastore is up.
      servers = [var.network_gateway]
      domain  = var.dns_postfix
    }
    user_data_file_id = "local:snippets/${each.value.name}-user-data.yml"
  }

  lifecycle {
    ignore_changes = [
      clone,        # cloned VMs can't be re-cloned
      disk[0].size, # don't resize the root disk on later applies
    ]
  }
}

# =============================================================================
# In-guest iSCSI attach — log into the TrueNAS target, format the LUN once,
# and mount it at the datastore path. The LUN is single-writer, so when HA
# relocates the VM the session re-establishes on the new node and the same
# block device follows the guest (no PVE-level multi-attach of the raw LUN).
# =============================================================================
resource "null_resource" "pbs_iscsi" {
  for_each   = length(var.iscsi_target_iqn) > 0 ? var.vm_configs : {}
  depends_on = [proxmox_virtual_environment_vm.pbs]

  triggers = {
    portal = local.iscsi_portal
    iqn    = var.iscsi_target_iqn
    lun    = var.iscsi_lun
    mount  = var.datastore_mount
    fs     = var.datastore_fs
  }

  lifecycle {
    precondition {
      condition     = var.iscsi_chap_user == ""
      error_message = "iSCSI CHAP is not yet wired in vm-pbs (needs a key-file path to keep the secret out of provisioner output). Leave iscsi_chap_user empty."
    }
  }

  connection {
    type        = "ssh"
    host        = each.value.ip
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      #!/bin/bash
      set -euo pipefail
      echo '[+] Waiting for cloud-init (open-iscsi install) to finish...'
      sudo cloud-init status --wait || true

      PORTAL='${local.iscsi_portal}'
      IQN='${var.iscsi_target_iqn}'
      LUN='${var.iscsi_lun}'
      MOUNT='${var.datastore_mount}'
      FS='${var.datastore_fs}'

      echo "[+] iSCSI discovery against $PORTAL"
      DISC=$(sudo iscsiadm -m discovery -t sendtargets -p "$PORTAL" 2>/dev/null | awk '{print $2}' | sort -u || true)
      echo "    discovered: $DISC"
      [ -n "$DISC" ] || { echo "[!] no targets from $PORTAL — the VM cannot reach the iSCSI portal (check the storage NIC/route)"; exit 1; }

      # Accept either the exact target IQN or the TrueNAS base name: resolve
      # the configured value against the discovered targets. Exact match wins;
      # otherwise a single prefix match (base name -> basename:target); bail
      # loudly if ambiguous so we never log into the wrong LUN.
      RESOLVED=""
      for t in $DISC; do [ "$t" = "$IQN" ] && RESOLVED="$t" && break; done
      if [ -z "$RESOLVED" ]; then
        MATCHES=$(for t in $DISC; do case "$t" in "$IQN"*) echo "$t";; esac; done)
        CNT=$(printf '%s\n' "$MATCHES" | grep -c . || true)
        if [ "$CNT" = "1" ]; then RESOLVED=$(printf '%s' "$MATCHES"); fi
      fi
      [ -n "$RESOLVED" ] || { echo "[!] could not resolve a single target for '$IQN' from: $DISC"; exit 1; }
      IQN="$RESOLVED"
      echo "[+] using target IQN: $IQN"

      # CHAP is not wired in this iteration (the target has no CHAP). Keeping
      # the sensitive password out of this inline also keeps the provisioner's
      # output visible for debugging — Terraform suppresses the whole script's
      # output if any sensitive value is interpolated into it. A precondition
      # below refuses a CHAP username until it's implemented via a key file.

      sudo iscsiadm -m node -T "$IQN" -p "$PORTAL" --op update -n node.startup -v automatic
      sudo iscsiadm -m node -T "$IQN" -p "$PORTAL" --login 2>/dev/null || sudo iscsiadm -m session | grep -q "$IQN"

      BP="/dev/disk/by-path/ip-$PORTAL-iscsi-$IQN-lun-$LUN"
      echo "[+] Waiting for block device $BP"
      for i in $(seq 1 30); do
        [ -e "$BP" ] && break
        sudo iscsiadm -m node -T "$IQN" -p "$PORTAL" --rescan >/dev/null 2>&1 || true
        sleep 2
      done
      [ -e "$BP" ] || { echo "[!] LUN device never appeared"; exit 1; }
      DEV=$(readlink -f "$BP")
      echo "[+] LUN device: $DEV"

      if ! sudo blkid "$DEV" >/dev/null 2>&1; then
        # Ensure the mkfs tool for $FS exists (not all are in the base
        # template). Probe via sudo: mkfs.* lives in /usr/sbin, which is not
        # in the unprivileged login PATH, but sudo's secure_path has it.
        if ! sudo sh -c "command -v mkfs.$FS" >/dev/null 2>&1; then
          case "$FS" in
            xfs)  PKG=xfsprogs ;;
            ext4|ext3|ext2) PKG=e2fsprogs ;;
            btrfs) PKG=btrfs-progs ;;
            *) PKG="" ;;
          esac
          if [ -n "$PKG" ]; then
            echo "[+] Installing $PKG (mkfs.$FS missing)"
            sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
            sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$PKG"
          fi
        fi
        sudo sh -c "command -v mkfs.$FS" >/dev/null 2>&1 || { echo "[!] mkfs.$FS still unavailable"; exit 1; }
        echo "[+] Formatting $DEV as $FS (first-time only)"
        sudo mkfs."$FS" -f "$DEV" 2>/dev/null || sudo mkfs."$FS" "$DEV"
      fi
      UUID=$(sudo blkid -s UUID -o value "$DEV")

      sudo mkdir -p "$MOUNT"
      # Idempotent fstab entry keyed by UUID, mounted after the network/iSCSI.
      sudo sed -i "\#[[:space:]]$MOUNT[[:space:]]#d" /etc/fstab
      echo "UUID=$UUID $MOUNT $FS _netdev,nofail,x-systemd.requires=iscsi.service 0 0" | sudo tee -a /etc/fstab >/dev/null
      sudo systemctl daemon-reload
      mountpoint -q "$MOUNT" || sudo mount "$MOUNT"
      echo "[+] Datastore LUN mounted at $MOUNT"
      df -h "$MOUNT"
      EOT
    ]
  }
}

# =============================================================================
# Install Proxmox Backup Server from the no-subscription repo. The Debian base
# template ships without PBS, so we add the repo + release key and install
# proxmox-backup-server in-guest. Idempotent (skipped once installed), so it is
# also correct on an HA recreate.
# =============================================================================
resource "null_resource" "pbs_install" {
  for_each   = length(var.iscsi_target_iqn) > 0 ? var.vm_configs : {}
  depends_on = [proxmox_virtual_environment_vm.pbs]

  triggers = {
    vm_id = each.value.vm_id
  }

  connection {
    type        = "ssh"
    host        = each.value.ip
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      #!/bin/bash
      set -euo pipefail
      sudo cloud-init status --wait || true

      if sudo sh -c 'command -v proxmox-backup-manager' >/dev/null 2>&1; then
        echo '[+] PBS already installed'
      else
        echo '[+] Installing Proxmox Backup Server (no-subscription repo)'
        CODENAME=$(. /etc/os-release && echo "$VERSION_CODENAME")
        # Belt-and-suspenders: enterprise repos 401 without a subscription key.
        sudo rm -f /etc/apt/sources.list.d/pbs-enterprise.list /etc/apt/sources.list.d/pve-enterprise.list
        echo "deb http://download.proxmox.com/debian/pbs $CODENAME pbs-no-subscription" \
          | sudo tee /etc/apt/sources.list.d/pbs-no-subscription.list >/dev/null
        sudo curl -fsSL "https://enterprise.proxmox.com/debian/proxmox-release-$CODENAME.gpg" \
          -o "/etc/apt/trusted.gpg.d/proxmox-release-$CODENAME.gpg"
        sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq proxmox-backup-server
      fi

      sudo systemctl enable --now proxmox-backup proxmox-backup-proxy >/dev/null 2>&1 || true
      sudo sh -c 'command -v proxmox-backup-manager' >/dev/null 2>&1 \
        || { echo '[!] PBS install failed'; exit 1; }
      echo '[+] PBS installed'
      EOT
    ]
  }
}

# =============================================================================
# PBS datastore on the mounted LUN + GC/prune schedule.
# =============================================================================
resource "null_resource" "pbs_datastore" {
  for_each   = length(var.iscsi_target_iqn) > 0 ? var.vm_configs : {}
  depends_on = [null_resource.pbs_iscsi, null_resource.pbs_install]

  triggers = {
    name  = var.datastore_name
    mount = var.datastore_mount
    gc    = var.datastore_gc_schedule
    prune = var.prune_schedule
    keep  = jsonencode(var.prune_keep)
  }

  connection {
    type        = "ssh"
    host        = each.value.ip
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      #!/bin/bash
      set -euo pipefail
      sudo cloud-init status --wait || true
      echo '[+] Waiting for proxmox-backup-manager...'
      # PBS binaries live in /usr/sbin, absent from the unprivileged login
      # PATH, so probe through sudo (its secure_path has /usr/sbin).
      for i in $(seq 1 60); do sudo sh -c 'command -v proxmox-backup-manager' >/dev/null 2>&1 && break; sleep 5; done
      sudo sh -c 'command -v proxmox-backup-manager' >/dev/null 2>&1 || { echo "[!] PBS not installed"; exit 1; }

      NAME='${var.datastore_name}'
      MOUNT='${var.datastore_mount}'
      mountpoint -q "$MOUNT" || { echo "[!] $MOUNT not mounted"; exit 1; }

      if ! sudo proxmox-backup-manager datastore list --output-format json 2>/dev/null \
            | jq -e --arg n "$NAME" '.[]|select(.name==$n)' >/dev/null 2>&1; then
        # On a recreated VM the LUN still carries the previous datastore
        # (.chunks/.gc-status survive on the external iSCSI target), so a
        # plain `create` fails EEXIST. Adopt the existing on-disk datastore
        # with --reuse-datastore; fall back to a fresh create on a first-ever
        # empty LUN.
        if sudo test -d "$MOUNT/.chunks"; then
          echo "[+] Reusing existing datastore dir at $MOUNT"
          sudo proxmox-backup-manager datastore create "$NAME" "$MOUNT" --reuse-datastore true
        else
          echo "[+] Creating PBS datastore $NAME at $MOUNT"
          sudo proxmox-backup-manager datastore create "$NAME" "$MOUNT"
        fi
      else
        echo "[+] PBS datastore $NAME already exists"
      fi

      sudo proxmox-backup-manager datastore update "$NAME" --gc-schedule '${var.datastore_gc_schedule}' || true

      # Prune job (CLI shape varies across PBS releases; best-effort).
      if ! sudo proxmox-backup-manager prune-job list --output-format json 2>/dev/null \
            | jq -e --arg d "$NAME" '.[]|select(.store==$d)' >/dev/null 2>&1; then
        sudo proxmox-backup-manager prune-job create "pbs-$NAME-prune" \
          --store "$NAME" --schedule '${var.prune_schedule}' \
          --keep-last ${coalesce(var.prune_keep.last, 3)} \
          --keep-daily ${coalesce(var.prune_keep.daily, 14)} \
          --keep-weekly ${coalesce(var.prune_keep.weekly, 6)} \
          --keep-monthly ${coalesce(var.prune_keep.monthly, 6)} \
          || echo "[!] prune-job create skipped — set it in the PBS UI if your version differs"
      fi
      echo "[+] PBS datastore ready: $NAME"
      EOT
    ]
  }
}

# Switch the PBS VM to internal DNS once it is up (optional).
resource "null_resource" "pbs_dns_switch" {
  for_each   = var.dns_primary_ip != "" ? var.vm_configs : {}
  depends_on = [null_resource.pbs_datastore]

  triggers = {
    dns = var.dns_primary_ip
  }

  connection {
    type        = "ssh"
    host        = each.value.ip
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "file" {
    content     = <<-NETPLAN
      network:
        version: 2
        ethernets:
          eth0:
            nameservers:
              addresses: [${var.dns_primary_ip}, ${var.network_gateway}]
              search: [${var.dns_postfix}]
    NETPLAN
    destination = "/tmp/99-internal-dns.yaml"
  }

  provisioner "remote-exec" {
    inline = [
      "if [ -d /etc/netplan ]; then sudo install -m 600 -o root -g root /tmp/99-internal-dns.yaml /etc/netplan/99-internal-dns.yaml && sudo netplan apply; else echo 'nameserver ${var.dns_primary_ip}' | sudo tee /etc/resolv.conf >/dev/null; fi",
      "rm -f /tmp/99-internal-dns.yaml",
      "echo '[+] DNS switched to ${var.dns_primary_ip} on ${each.value.name}'",
    ]
  }
}

# =============================================================================
# HA — register the PBS VM with ha-manager so it fences + restarts on another
# node when its current node fails. Root disk on Ceph makes relocation valid;
# the iSCSI session re-establishes on the new node at boot (node.startup=auto).
# =============================================================================
resource "null_resource" "pbs_ha" {
  for_each   = var.ha_enabled ? var.vm_configs : {}
  depends_on = [null_resource.pbs_datastore]

  triggers = {
    vmid     = each.value.vm_id
    group    = var.ha_group
    nodes    = local.ha_nodes_csv
    state    = each.value.vm_state == "running" ? "started" : "stopped"
    max_rel  = var.ha_max_relocate
    max_res  = var.ha_max_restart
    api_host = local.proxmox_api_host
    key_file = var.ssh_enterprise_private_key_file
  }

  # Per-provisioner connections: a resource with a destroy-time provisioner
  # may not carry a resource-level connection that references vars/locals.
  provisioner "remote-exec" {
    connection {
      type        = "ssh"
      host        = local.proxmox_api_host
      user        = "root"
      private_key = file(var.ssh_enterprise_private_key_file)
    }

    inline = [
      <<-EOT
      #!/bin/bash
      set -e
      GROUP='${var.ha_group}'
      NODES='${local.ha_nodes_csv}'
      VMID='${each.value.vm_id}'
      STATE='${each.value.vm_state == "running" ? "started" : "stopped"}'
      MAXREL='${var.ha_max_relocate}'
      MAXRES='${var.ha_max_restart}'

      if [ -z "$NODES" ]; then echo "[!] ha_group_nodes is empty — set the PVE node names"; exit 1; fi

      # PVE 9 migrated HA groups to node-affinity rules (the old groupadd
      # aborts with "ha groups have been migrated to rules"). Detect which API
      # this cluster exposes and register accordingly, so the module works on
      # both PVE 8 (groups) and PVE 9+ (rules).
      if pvesh get /cluster/ha/rules >/dev/null 2>&1; then
        echo "[+] HA rules API present (PVE 9+): node-affinity rule"
        # Resource first — the node-affinity rule references it.
        if ha-manager config | grep -qE "^vm:[[:space:]]*$VMID\b"; then
          ha-manager set vm:$VMID --state $STATE --max_relocate $MAXREL --max_restart $MAXRES
        else
          ha-manager add vm:$VMID --state $STATE --max_relocate $MAXREL --max_restart $MAXRES
        fi
        # Non-strict node affinity (preferred, mirrors an unrestricted group).
        # Rule id reuses the group name. --nodes accepts node[:priority].
        if pvesh get /cluster/ha/rules/$GROUP >/dev/null 2>&1; then
          ha-manager rules set node-affinity $GROUP --resources "vm:$VMID" --nodes "$NODES" --strict 0
        else
          ha-manager rules add node-affinity $GROUP --resources "vm:$VMID" --nodes "$NODES" --strict 0
        fi
      else
        echo "[+] HA groups API (PVE 8): HA group"
        if pvesh get /cluster/ha/groups/$GROUP >/dev/null 2>&1; then
          ha-manager groupset $GROUP -nodes "$NODES"
        else
          ha-manager groupadd $GROUP -nodes "$NODES"
        fi
        if ha-manager config | grep -qE "^vm:[[:space:]]*$VMID\b"; then
          ha-manager set vm:$VMID --group $GROUP --state $STATE --max_relocate $MAXREL --max_restart $MAXRES
        else
          ha-manager add vm:$VMID --group $GROUP --state $STATE --max_relocate $MAXREL --max_restart $MAXRES
        fi
      fi
      echo "[+] PBS VM $VMID registered for HA (group/rule: $GROUP, nodes: $NODES, state: $STATE)"
      EOT
    ]
  }

  # Remove the HA resource before the VM is destroyed so HA doesn't try to
  # fence/restart a VMID that no longer exists.
  provisioner "remote-exec" {
    when = destroy

    connection {
      type        = "ssh"
      host        = self.triggers.api_host
      user        = "root"
      private_key = file(self.triggers.key_file)
    }

    inline = [
      "ha-manager remove vm:${self.triggers.vmid} 2>/dev/null || true",
      # Drop the placement constraint too (rule on PVE 9, group on PVE 8).
      "ha-manager rules remove ${self.triggers.group} 2>/dev/null || true",
      "ha-manager groupremove ${self.triggers.group} 2>/dev/null || true",
      "echo '[+] PBS VM ${self.triggers.vmid} removed from HA'",
    ]
  }
}
