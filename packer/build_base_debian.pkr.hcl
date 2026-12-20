# =============================================================================
# Base Debian Template Builder
# =============================================================================
#
# Creates VM template 9997 (Debian 13 Trixie cloud image) on Proxmox via SSH.
# Trixie is required so clones get Proxmox Backup Server 4.x (the PBS repo is
# keyed to the guest codename; bookworm only carries PBS 3.x).
# Same pattern as build_base_ubuntu.pkr.hcl — see that file for details.
#
# Usage:
#   docker compose run packer build -only='base-debian.*' .
# =============================================================================

// Variables defined in variables.pkr.hcl

source "null" "debian-base" {
  communicator = "none"
}

build {
  name    = "base-debian"
  sources = ["source.null.debian-base"]

  # Download Debian cloud image locally with retries; re-download if a
  # previous attempt left a truncated file.
  provisioner "shell-local" {
    inline = [
      "echo '[+] Downloading Debian 13 cloud image...'",
      "IMG=/tmp/debian-13-cloud-amd64.qcow2",
      "if [ -f $IMG ] && [ \"$(stat -c%s $IMG 2>/dev/null || stat -f%z $IMG)\" -gt 100000000 ]; then",
      "  echo '    Image already downloaded, skipping'",
      "else",
      "  rm -f $IMG",
      "  curl -L --fail --retry 5 --retry-delay 5 --retry-connrefused --connect-timeout 30 --max-time 1200 -o $IMG '${var.debian_image_url}'",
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
      "scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i $SSH_KEY /tmp/debian-13-cloud-amd64.qcow2 root@$PROXMOX_HOST:/tmp/debian-13-cloud-amd64.qcow2"
    ]
  }

  # Create the template on Proxmox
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

      ssh $SSH_OPTS root@$PROXMOX_HOST bash -s -- \
        "${var.base_debian_vmid}" \
        "${var.template_storage}" \
        "${var.template_storage_type}" \
        "${var.network_bridge}" \
        "${var.ssh_username}" \
        "${var.ssh_password}" \
        "${var.snippet_storage}" \
        "${var.dns_server}" \
        "${var.dns_postfix}" \
        "${var.debian_image_url}" \
        "${var.debian_version}" \
        <<'REMOTE_SCRIPT'
      set -euo pipefail
      VMID="$1"; STORAGE="$2"; STORAGE_TYPE="$3"; BRIDGE="$4"
      SSH_USER="$5"; SSH_PASS="$6"; SNIPPET_STORE="$${7:-local}"
      DNS_SERVER="$${8:-}"; DNS_SEARCH="$${9:-}"
      IMAGE_URL="$${10:-}"
      DISTRO_VERSION="$${11:-}"
      IMAGE="/tmp/debian-12-cloud-amd64.qcow2"

      echo "[+] Checking for existing VM $VMID..."
      if qm status "$VMID" >/dev/null 2>&1; then
        echo "    Destroying existing VM $VMID..."
        qm stop "$VMID" --skiplock true 2>/dev/null || true
        qm destroy "$VMID" --purge true --destroy-unreferenced-disks true
      fi

      echo "[+] Creating VM $VMID..."
      qm create "$VMID" --name "debian-base-template" --cores 2 --memory 2048 \
        --agent enabled=1 --scsihw virtio-scsi-pci --net0 "virtio,bridge=$BRIDGE"

      echo "[+] Importing disk to storage $STORAGE..."
      qm importdisk "$VMID" "$IMAGE" "$STORAGE"

      case "$STORAGE_TYPE" in
        nfs|dir|cifs) DISK_REF="$STORAGE:$VMID/vm-$VMID-disk-0.raw" ;;
        *)            DISK_REF="$STORAGE:vm-$VMID-disk-0" ;;
      esac

      qm set "$VMID" --scsi0 "$DISK_REF"
      echo "[+] Resizing disk to 32G..."
      qm disk resize "$VMID" scsi0 32G
      qm set "$VMID" --boot order=scsi0
      qm set "$VMID" --ide2 "$STORAGE:cloudinit"
      qm set "$VMID" --ciuser "$SSH_USER" --cipassword "$SSH_PASS" \
        --ipconfig0 "ip=dhcp" --serial0 socket --vga serial0
      [ -n "$DNS_SERVER" ] && qm set "$VMID" --nameserver "$DNS_SERVER" || true
      [ -n "$DNS_SEARCH" ] && qm set "$VMID" --searchdomain "$DNS_SEARCH" || true

      echo "[+] Attaching cloud-init vendor data..."
      qm set "$VMID" --cicustom "vendor=$SNIPPET_STORE:snippets/cloud-init-agent.yaml"

      # Checksum while the image still exists: the stamping block below
      # records it, and sha256sum on an already-removed file exits 1, which
      # set -e turns into a failed build after all the real work succeeded.
      IMG_SHA=$(sha256sum "$IMAGE" 2>/dev/null | cut -d" " -f1 || true)
      rm -f "$IMAGE"

      echo "[+] Converting to template..."
      # Stamp provenance into the name and notes before converting, so the
      # template is self-describing - no cloning required to identify it.
      #
      # Provenance comes from the per-image JSON sidecar the publisher ships
      # next to the qcow2 (.items[].data.info.version). Last-Modified is NOT
      # used: cloud.debian.org's 'latest/' is fronted by mirrors that report
      # their own sync time, which stamped our build date as the release date.
      # The YYYYMMDD-N shape is unique to that field, so no jq is needed -
      # package versions in the same file never match it.
      echo "[+] Probing publisher provenance..."
      IMG_BUILD=$(curl -sf --max-time 20 "$${IMAGE_URL%.qcow2}.json" 2>/dev/null \
                  | grep -oE '"version": *"[0-9]{8}-[0-9]+"' | head -1 \
                  | grep -oE '[0-9]{8}-[0-9]+')
      case "$IMG_BUILD" in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]*)
          REL_ISO="$${IMG_BUILD:0:4}-$${IMG_BUILD:4:2}-$${IMG_BUILD:6:2}" ;;
        *) REL_ISO="unknown" ;;
      esac

      qm set "$VMID" --name "debian-$DISTRO_VERSION-base"
      qm set "$VMID" --description "$(printf '%s\n' \
        "# Debian $DISTRO_VERSION base template" \
        "" \
        "| | |" \
        "|---|---|" \
        "| Distro | Debian |" \
        "| Version | $DISTRO_VERSION |" \
        "| Image build | $${IMG_BUILD:-unknown} |" \
        "| Image released | $${REL_ISO:-unknown} |" \
        "| Built | $(date -u +%Y-%m-%dT%H:%M:%SZ) |" \
        "| Source | $IMAGE_URL |" \
        "| SHA256 | $${IMG_SHA:-unknown} |" \
        "" \
        "Built by packer/build_base_debian.pkr.hcl. Manual build only - not used by deployAll." \
        )"

      qm template "$VMID"
      echo "[+] Base Debian template $VMID created successfully"
      REMOTE_SCRIPT
      SCRIPT
    ]
  }

  # Inject SSH public key
  provisioner "shell-local" {
    environment_vars = [
      "PROXMOX_URL=${var.proxmox_url}",
      "VMID=${var.base_debian_vmid}",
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
      fi
      SCRIPT
    ]
  }
}
