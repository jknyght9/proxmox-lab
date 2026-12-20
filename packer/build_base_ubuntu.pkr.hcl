# =============================================================================
# Base Ubuntu Template Builder
# =============================================================================
#
# Creates VM template 9999 (Ubuntu 24.04 cloud image) on Proxmox via SSH.
# Uses a null source with shell-local provisioners since qm importdisk
# has no REST API equivalent.
#
# Cloud-init vendor data installs qemu-guest-agent on first boot so the
# Packer proxmox-clone builder can discover the VM's IP via the guest agent.
#
# Usage:
#   docker compose run packer build -only='base-ubuntu.*' .
#
# Prerequisites:
#   - SSH access to Proxmox node via /crypto/labenterpriseadmin key
#   - API token created (for future Packer builds that clone this template)
#   - Shared storage with 'snippets' content type (for cloud-init vendor data)
# =============================================================================

// Variables are defined in variables.pkr.hcl:
//   ssh_enterprise_key_file, snippet_storage,
//   base_ubuntu_vmid, ubuntu_image_url

source "null" "ubuntu-base" {
  communicator = "none"
}

build {
  name    = "base-ubuntu"
  sources = ["source.null.ubuntu-base"]

  # Upload cloud-init vendor snippet to shared storage.
  # This installs qemu-guest-agent on first boot of any clone.
  provisioner "shell-local" {
    environment_vars = [
      "PROXMOX_URL=${var.proxmox_url}",
      "SSH_KEY=${var.ssh_enterprise_key_file}",
      "SNIPPET_STORAGE=${var.snippet_storage}"
    ]
    inline = [
      <<-SCRIPT
      set -euo pipefail

      PROXMOX_HOST=$(echo "$PROXMOX_URL" | sed -E 's|^https?://||; s|[:/].*$||')
      SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=30 -i $SSH_KEY"

      echo "[+] Uploading cloud-init vendor snippet to $SNIPPET_STORAGE..."

      # Get the filesystem path for the snippet storage
      SNIPPET_PATH=$(ssh $SSH_OPTS root@$PROXMOX_HOST \
        "pvesm path $SNIPPET_STORAGE:snippets/cloud-init-agent.yaml 2>/dev/null | sed 's|/cloud-init-agent.yaml$||'" 2>/dev/null || echo "")

      if [ -z "$SNIPPET_PATH" ]; then
        # Fallback: common snippet paths
        SNIPPET_PATH=$(ssh $SSH_OPTS root@$PROXMOX_HOST \
          "cat /etc/pve/storage.cfg | awk '/^[a-z]+ *: *'$SNIPPET_STORAGE'/{found=1} found && /path/{print \$2; exit}'")
        SNIPPET_PATH="$SNIPPET_PATH/snippets"
      fi

      echo "    Snippet path: $SNIPPET_PATH"

      ssh $SSH_OPTS root@$PROXMOX_HOST "mkdir -p '$SNIPPET_PATH' && cat > '$SNIPPET_PATH/cloud-init-agent.yaml'" <<'CLOUD_INIT'
#cloud-config
# Enable password auth so Packer can SSH before pubkey is fully provisioned
# (guest agent starts before cloud-init finishes writing authorized_keys)
ssh_pwauth: true

# Force HTTPS on archive/security mirrors before any package install.
# Some lab networks block outbound HTTP/80 — apt would otherwise time
# out and the qemu-guest-agent install below fails.
apt:
  primary:
    - arches: [default]
      uri: https://archive.ubuntu.com/ubuntu
  security:
    - arches: [default]
      uri: https://security.ubuntu.com/ubuntu

packages:
  - qemu-guest-agent

# Grow the root partition + filesystem to fill the disk on every boot.
# Distro-agnostic (ext4/xfs/btrfs) and idempotent (no-ops when already at
# max), so a `qm disk resize` of ANY clone (nomad/docker/kasm/research)
# takes effect after a reboot — or on demand via `systemctl start
# grow-rootfs`. growpart + the fs-grow tools already ship in the Ubuntu /
# Debian / Fedora cloud images, so nothing is installed here (keeps this
# shared vendor snippet distro-neutral).
write_files:
  - path: /usr/local/sbin/grow-rootfs.sh
    permissions: "0755"
    content: |
      #!/usr/bin/env bash
      set -euo pipefail
      ROOT_SRC=$(findmnt -no SOURCE /)
      FSTYPE=$(findmnt -no FSTYPE /)
      DEV=$(basename "$ROOT_SRC")
      DISK=$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null || true)
      PARTNUM=$(cat "/sys/class/block/$DEV/partition" 2>/dev/null || true)
      # Grow the partition to fill the disk (nonzero when already full = fine).
      if command -v growpart >/dev/null && [ -n "$DISK" ] && [ -n "$PARTNUM" ]; then
        growpart "/dev/$DISK" "$PARTNUM" || true
      fi
      # Grow the filesystem to fill the partition (type-aware; all idempotent).
      case "$FSTYPE" in
        ext2|ext3|ext4) resize2fs "$ROOT_SRC" ;;
        xfs)            xfs_growfs / ;;
        btrfs)          btrfs filesystem resize max / ;;
        *) echo "grow-rootfs: unsupported fstype '$FSTYPE'" >&2 ;;
      esac
  - path: /etc/systemd/system/grow-rootfs.service
    permissions: "0644"
    content: |
      [Unit]
      Description=Grow root filesystem to fill the disk
      After=local-fs.target
      ConditionPathExists=/usr/local/sbin/grow-rootfs.sh
      [Service]
      Type=oneshot
      ExecStart=/usr/local/sbin/grow-rootfs.sh
      [Install]
      WantedBy=multi-user.target

runcmd:
  - systemctl enable qemu-guest-agent
  - systemctl start qemu-guest-agent
  - systemctl daemon-reload
  - systemctl enable --now grow-rootfs.service
CLOUD_INIT

      echo "[+] Cloud-init vendor snippet uploaded"
      SCRIPT
    ]
  }

  # Download Ubuntu 24.04 cloud image locally with retries; re-download
  # if a previous attempt left a truncated file.
  provisioner "shell-local" {
    inline = [
      "echo '[+] Downloading Ubuntu 24.04 cloud image...'",
      "IMG=/tmp/noble-server-cloudimg-amd64.img",
      "if [ -f $IMG ] && [ \"$(stat -c%s $IMG 2>/dev/null || stat -f%z $IMG)\" -gt 100000000 ]; then",
      "  echo '    Image already downloaded, skipping'",
      "else",
      "  rm -f $IMG",
      "  curl -L --fail --retry 5 --retry-delay 5 --retry-connrefused --connect-timeout 30 --max-time 1200 -o $IMG '${var.ubuntu_image_url}'",
      "fi",
      "ls -lh $IMG"
    ]
  }

  # Upload image to Proxmox node
  provisioner "shell-local" {
    environment_vars = [
      "PROXMOX_URL=${var.proxmox_url}",
      "SSH_KEY=${var.ssh_enterprise_key_file}"
    ]
    inline = [
      "echo '[+] Uploading cloud image to Proxmox node...'",
      "PROXMOX_HOST=$(echo \"$PROXMOX_URL\" | sed -E 's|^https?://||; s|[:/].*$||')",
      "scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i $SSH_KEY /tmp/noble-server-cloudimg-amd64.img root@$PROXMOX_HOST:/tmp/noble-server-cloudimg-amd64.img"
    ]
  }

  # Create the template on Proxmox via SSH + qm commands
  provisioner "shell-local" {
    environment_vars = [
      "PROXMOX_URL=${var.proxmox_url}",
      "SSH_KEY=${var.ssh_enterprise_key_file}"
    ]
    inline = [
      <<-SCRIPT
      set -euo pipefail

      PROXMOX_HOST=$(echo "$PROXMOX_URL" | sed -E 's|^https?://||; s|[:/].*$||')
      SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=30 -i $SSH_KEY"

      echo "[+] Creating base Ubuntu template on Proxmox..."
      ssh $SSH_OPTS root@$PROXMOX_HOST bash -s -- \
        "${var.base_ubuntu_vmid}" \
        "${var.template_storage}" \
        "${var.template_storage_type}" \
        "${var.network_bridge}" \
        "${var.ssh_username}" \
        "${var.ssh_password}" \
        "${var.snippet_storage}" \
        "${var.dns_server}" \
        "${var.dns_postfix}" \
        "${var.ubuntu_image_url}" \
        "${var.ubuntu_version}" \
        <<'REMOTE_SCRIPT'
      set -euo pipefail

      VMID="$1"
      STORAGE="$2"
      STORAGE_TYPE="$3"
      BRIDGE="$4"
      SSH_USER="$5"
      SSH_PASS="$6"
      SNIPPET_STORE="$${7:-local}"
      DNS_SERVER="$${8:-}"
      DNS_SEARCH="$${9:-}"
      IMAGE_URL="$${10:-}"
      DISTRO_VERSION="$${11:-}"
      IMAGE="/tmp/noble-server-cloudimg-amd64.img"

      echo "[+] Checking for existing VM $VMID..."
      if qm status "$VMID" >/dev/null 2>&1; then
        echo "    Destroying existing VM $VMID..."
        qm stop "$VMID" --skiplock true 2>/dev/null || true
        qm destroy "$VMID" --purge true --destroy-unreferenced-disks true
      fi

      echo "[+] Creating VM $VMID..."
      qm create "$VMID" \
        --name "ubuntu-base-template" \
        --cores 2 \
        --memory 2048 \
        --agent enabled=1 \
        --scsihw virtio-scsi-pci \
        --net0 "virtio,bridge=$BRIDGE"

      echo "[+] Importing disk to storage $STORAGE..."
      qm importdisk "$VMID" "$IMAGE" "$STORAGE"

      # Determine the disk path based on storage type
      case "$STORAGE_TYPE" in
        nfs|dir|cifs)
          DISK_REF="$STORAGE:$VMID/vm-$VMID-disk-0.raw"
          ;;
        *)
          DISK_REF="$STORAGE:vm-$VMID-disk-0"
          ;;
      esac

      echo "[+] Attaching disk as scsi0 ($DISK_REF)..."
      qm set "$VMID" --scsi0 "$DISK_REF"

      echo "[+] Resizing disk to 32G..."
      qm disk resize "$VMID" scsi0 32G

      echo "[+] Configuring boot order..."
      qm set "$VMID" --boot order=scsi0

      echo "[+] Adding cloud-init drive on ide2..."
      qm set "$VMID" --ide2 "$STORAGE:cloudinit"

      echo "[+] Configuring cloud-init defaults..."
      qm set "$VMID" \
        --ciuser "$SSH_USER" \
        --cipassword "$SSH_PASS" \
        --ipconfig0 "ip=dhcp" \
        --serial0 socket \
        --vga serial0
      # Bake DNS into the template so clones don't depend on whatever
      # the lab DHCP server hands out.
      [ -n "$DNS_SERVER" ] && qm set "$VMID" --nameserver "$DNS_SERVER" || true
      [ -n "$DNS_SEARCH" ] && qm set "$VMID" --searchdomain "$DNS_SEARCH" || true

      echo "[+] Attaching cloud-init vendor data (installs qemu-guest-agent on boot)..."
      qm set "$VMID" --cicustom "vendor=$SNIPPET_STORE:snippets/cloud-init-agent.yaml"

      echo "[+] Cleaning up image..."
      # Checksum while the image still exists: the stamping block below
      # records it, and sha256sum on an already-removed file exits 1, which
      # set -e turns into a failed build after all the real work succeeded.
      IMG_SHA=$(sha256sum "$IMAGE" 2>/dev/null | cut -d" " -f1 || true)
      rm -f "$IMAGE"

      # Stamp provenance into the name and notes BEFORE converting, so the
      # template is self-describing and nobody has to clone it to identify it.
      #
      # Provenance comes from the publisher's own build-info.txt, which sits
      # beside the image and carries the build serial. The image's
      # Last-Modified header is NOT used: cloud-images.ubuntu.com serves the
      # file directly today, but any mirror or redirect in front of it reports
      # its own sync time, which stamps a confidently wrong release date.
      echo "[+] Probing publisher provenance..."
      IMG_BUILD=$(curl -sf --max-time 20 "$${IMAGE_URL%/*}/unpacked/build-info.txt" 2>/dev/null \
                  | sed -n 's/^serial=//p' | head -1 | tr -d '\r')
      case "$IMG_BUILD" in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]*)
          REL_ISO="$${IMG_BUILD:0:4}-$${IMG_BUILD:4:2}-$${IMG_BUILD:6:2}" ;;
        *) REL_ISO="unknown" ;;
      esac

      qm set "$VMID" --name "ubuntu-$DISTRO_VERSION-base"
      qm set "$VMID" --description "$(printf '%s\n' \
        "# Ubuntu $DISTRO_VERSION base template" \
        "" \
        "| | |" \
        "|---|---|" \
        "| Distro | Ubuntu |" \
        "| Version | $DISTRO_VERSION |" \
        "| Image build | $${IMG_BUILD:-unknown} |" \
        "| Image released | $${REL_ISO:-unknown} |" \
        "| Built | $(date -u +%Y-%m-%dT%H:%M:%SZ) |" \
        "| Source | $IMAGE_URL |" \
        "| SHA256 | $${IMG_SHA:-unknown} |" \
        "" \
        "Built by packer/build_base_ubuntu.pkr.hcl. Parent of the 98xx server templates." \
        )"

      echo "[+] Converting to template..."
      qm template "$VMID"

      echo "[+] Base Ubuntu template $VMID created successfully"
      REMOTE_SCRIPT
      SCRIPT
    ]
  }

  # Inject SSH public key via cloud-init
  provisioner "shell-local" {
    environment_vars = [
      "PROXMOX_URL=${var.proxmox_url}",
      "VMID=${var.base_ubuntu_vmid}",
      "SSH_KEY=${var.ssh_enterprise_key_file}",
      "SSH_PUBKEY=${var.ssh_public_key_file}"
    ]
    inline = [
      <<-SCRIPT
      set -euo pipefail

      PROXMOX_HOST=$(echo "$PROXMOX_URL" | sed -E 's|^https?://||; s|[:/].*$||')
      SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=30 -i $SSH_KEY"

      if [ -f "$SSH_PUBKEY" ]; then
        echo "[+] Injecting SSH public key into cloud-init..."
        scp $SSH_OPTS "$SSH_PUBKEY" root@$PROXMOX_HOST:/tmp/template-sshkey.pub
        ssh $SSH_OPTS root@$PROXMOX_HOST "qm set $VMID --sshkeys /tmp/template-sshkey.pub && rm -f /tmp/template-sshkey.pub"
        echo "[+] SSH public key injected"
      else
        echo "[!] SSH public key not found at $SSH_PUBKEY - skipping cloud-init SSH key"
      fi
      SCRIPT
    ]
  }
}
