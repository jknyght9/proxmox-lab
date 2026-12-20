# =============================================================================
# Base Fedora Template Builder
# =============================================================================
#
# Creates VM template 9998 (Fedora Cloud, version from var.fedora_version)
# on Proxmox via SSH.
# Same pattern as build_base_ubuntu.pkr.hcl — see that file for details.
#
# Usage:
#   docker compose run packer build -only='base-fedora.*' .
# =============================================================================

// Variables defined in variables.pkr.hcl

source "null" "fedora-base" {
  communicator = "none"
}

build {
  name    = "base-fedora"
  sources = ["source.null.fedora-base"]

  # Download Fedora cloud image locally.
  # Fedora's mirror redirects can land on flaky mirrors, so we retry and
  # re-download if a previous attempt left an obviously-incomplete file
  # (truncated downloads pass curl but later break qm importdisk).
  provisioner "shell-local" {
    inline = [
      "echo '[+] Downloading Fedora Cloud image...'",
      "IMG=/tmp/fedora-cloud-base.qcow2",
      "if [ -f $IMG ] && [ \"$(stat -c%s $IMG 2>/dev/null || stat -f%z $IMG)\" -gt 100000000 ]; then",
      "  echo '    Image already downloaded, skipping'",
      "else",
      "  rm -f $IMG",
      "  curl -L --fail --retry 5 --retry-delay 5 --retry-connrefused --connect-timeout 30 --max-time 1200 -o $IMG '${var.fedora_image_url}'",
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
      "scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i $SSH_KEY /tmp/fedora-cloud-base.qcow2 root@$PROXMOX_HOST:/tmp/fedora-cloud-base.qcow2"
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
        "${var.base_fedora_vmid}" \
        "${var.template_storage}" \
        "${var.template_storage_type}" \
        "${var.network_bridge}" \
        "${var.ssh_username}" \
        "${var.ssh_password}" \
        "${var.snippet_storage}" \
        "${var.dns_server}" \
        "${var.dns_postfix}" \
        "${var.fedora_image_url}" \
        "${var.fedora_version}" \
        <<'REMOTE_SCRIPT'
      set -euo pipefail
      VMID="$1"; STORAGE="$2"; STORAGE_TYPE="$3"; BRIDGE="$4"
      SSH_USER="$5"; SSH_PASS="$6"; SNIPPET_STORE="$${7:-local}"
      DNS_SERVER="$${8:-}"; DNS_SEARCH="$${9:-}"
      IMAGE_URL="$${10:-}"
      DISTRO_VERSION="$${11:-}"
      IMAGE="/tmp/fedora-cloud-base.qcow2"

      echo "[+] Checking for existing VM $VMID..."
      if qm status "$VMID" >/dev/null 2>&1; then
        echo "    Destroying existing VM $VMID..."
        qm stop "$VMID" --skiplock true 2>/dev/null || true
        qm destroy "$VMID" --purge true --destroy-unreferenced-disks true
      fi

      echo "[+] Creating VM $VMID..."
      qm create "$VMID" --name "fedora-base-template" --cores 2 --memory 2048 \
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
      # The build id is the compose id in the publisher's own filename
      # (Fedora-Cloud-Base-Generic-44-1.7...). The date is read from
      # dl.fedoraproject.org, the canonical host: download.fedoraproject.org is
      # a mirror redirector and returns the MIRROR's sync time, which stamped
      # today's date on an image published in April.
      echo "[+] Probing publisher provenance..."
      IMG_BUILD=$(basename "$IMAGE_URL" \
                  | sed -n 's/^Fedora-Cloud-Base-Generic-\([0-9][0-9.-]*\)\.x86_64\.qcow2$/\1/p')
      CANON_URL=$(printf '%s' "$IMAGE_URL" \
                  | sed 's#//download\.fedoraproject\.org/#//dl.fedoraproject.org/#')
      REL_HDR=$(curl -sI --max-time 20 "$CANON_URL" 2>/dev/null \
                | awk 'tolower($1)=="last-modified:"{sub(/^[^:]*: */,""); print}' | tr -d '\r')
      REL_ISO=$(date -u -d "$REL_HDR" +%Y-%m-%d 2>/dev/null || echo "unknown")

      qm set "$VMID" --name "fedora-$DISTRO_VERSION-base"
      qm set "$VMID" --description "$(printf '%s\n' \
        "# Fedora $DISTRO_VERSION base template" \
        "" \
        "| | |" \
        "|---|---|" \
        "| Distro | Fedora |" \
        "| Version | $DISTRO_VERSION |" \
        "| Image build | $${IMG_BUILD:-unknown} |" \
        "| Image released | $${REL_ISO:-unknown} |" \
        "| Built | $(date -u +%Y-%m-%dT%H:%M:%SZ) |" \
        "| Source | $IMAGE_URL |" \
        "| SHA256 | $${IMG_SHA:-unknown} |" \
        "" \
        "Built by packer/build_base_fedora.pkr.hcl. Manual build only - not used by deployAll." \
        )"

      qm template "$VMID"
      echo "[+] Base Fedora template $VMID created successfully"
      REMOTE_SCRIPT
      SCRIPT
    ]
  }

  # Inject SSH public key
  provisioner "shell-local" {
    environment_vars = [
      "PROXMOX_URL=${var.proxmox_url}",
      "VMID=${var.base_fedora_vmid}",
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
