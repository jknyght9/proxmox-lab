# =============================================================================
# TLS Certificates — issued from Vault PKI
# Replaces: bash cert issuance in deployVault.sh and deployTraefik.sh
# =============================================================================

# --- Vault Listener Certificate ---

resource "vault_pki_secret_backend_cert" "vault_listener" {
  depends_on = [vault_pki_secret_backend_role.acme_certs]

  backend     = vault_mount.pki_int.path
  name        = vault_pki_secret_backend_role.acme_certs.name
  common_name = "vault.${var.dns_postfix}"
  # SANs cover every Nomad node where Vault might run. Required for
  # Raft TLS — the leader presents this cert to peers and they verify
  # against their own configured server name.
  alt_names = concat(
    [for name, _ in var.nomad_node_ips : "${name}.${var.dns_postfix}"],
    ["localhost", "vault"],
    # Transition SANs for a dns_postfix cutover. The Vault job's
    # leader_tls_servername (L1) is "vault.<dns_postfix>", so when dns_postfix
    # flips, the raft peers must still validate each other THROUGH the rolling
    # redeploy — a node already redeployed presents/expects the new name while
    # its peers still use the old one. Carrying the old domain's names here
    # makes the listener cert match BOTH names until every node is redeployed.
    # Set back to [] and reissue to drop the old names once the cutover is done.
    flatten([
      for d in var.vault_cert_transition_domains : concat(
        ["vault.${d}"],
        [for name, _ in var.nomad_node_ips : "${name}.${d}"]
      )
    ])
  )
  ip_sans = concat(
    [for _, ip in var.nomad_node_ips : ip],
    ["127.0.0.1"]
  )
  ttl = "8760h" # 1 year
}

# Write cert + chain to a local temp file, then upload via file provisioner
resource "local_file" "vault_cert_pem" {
  filename = "${path.module}/rendered/vault-cert.pem"
  content  = "${vault_pki_secret_backend_cert.vault_listener.certificate}\n${vault_pki_secret_backend_cert.vault_listener.ca_chain}"
}

resource "local_file" "vault_key_pem" {
  filename        = "${path.module}/rendered/vault-key.pem"
  content         = vault_pki_secret_backend_cert.vault_listener.private_key
  file_permission = "0600"
}

resource "null_resource" "install_vault_cert" {
  # Push the listener cert to every Nomad VM. The cert dir is on
  # GlusterFS so technically a single push would replicate, but writing
  # from each node makes the dependency graph explicit and tolerates
  # any per-node read-after-write FS quirks.
  for_each = var.nomad_node_ips

  depends_on = [local_file.vault_cert_pem, local_file.vault_key_pem]

  triggers = {
    cert_serial = vault_pki_secret_backend_cert.vault_listener.serial_number
    host        = each.value
  }

  connection {
    type        = "ssh"
    host        = each.value
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "remote-exec" {
    inline = ["sudo mkdir -p /var/lib/vault-tls"]
  }

  provisioner "file" {
    source      = local_file.vault_cert_pem.filename
    destination = "/tmp/vault-cert.pem"
  }

  provisioner "file" {
    source      = local_file.vault_key_pem.filename
    destination = "/tmp/vault-key.pem"
  }

  provisioner "remote-exec" {
    inline = [
      "sudo cp /tmp/vault-cert.pem /var/lib/vault-tls/cert.pem",
      "sudo cp /tmp/vault-key.pem /var/lib/vault-tls/key.pem",
      "sudo chmod 644 /var/lib/vault-tls/cert.pem",
      "sudo chmod 644 /var/lib/vault-tls/key.pem",
      "rm -f /tmp/vault-cert.pem /tmp/vault-key.pem",
      "echo '[+] Vault listener cert installed on ${each.key} (full chain)'",
    ]
  }
}

# Push the root CA cert to each Nomad VM so the Vault container can read
# it via /certs/root_ca.crt at startup (used by retry_join for TLS verify
# of peer cluster). Previously came from /srv/gluster/nomad-data/certs;
# Vault is the one service that can't fetch from itself via a template
# stanza (chicken-egg on TLS bootstrap), so we ship it via SSH like the
# listener cert.
resource "null_resource" "install_vault_root_ca" {
  for_each   = var.nomad_node_ips
  depends_on = [vault_pki_secret_backend_root_cert.root]

  triggers = {
    cert = vault_pki_secret_backend_root_cert.root.certificate
    host = each.value
  }

  connection {
    type        = "ssh"
    host        = each.value
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "remote-exec" {
    inline = ["sudo mkdir -p /var/lib/vault-tls"]
  }

  provisioner "file" {
    content     = vault_pki_secret_backend_root_cert.root.certificate
    destination = "/tmp/root_ca.crt"
  }

  provisioner "remote-exec" {
    inline = [
      "sudo cp /tmp/root_ca.crt /var/lib/vault-tls/root_ca.crt",
      "sudo chmod 644 /var/lib/vault-tls/root_ca.crt",
      "rm -f /tmp/root_ca.crt",
    ]
  }
}

# --- Traefik Wildcard Certificate ---
#
# Traefik mints its own cert via a Nomad `template` block that POSTs to
# pki_int/issue/acme-certs at startup and renews automatically. The
# terraform-side `vault_pki_secret_backend_cert.traefik_wildcard`,
# `local_file.traefik_{cert,key}_pem`, `null_resource.install_traefik_cert`,
# and `null_resource.traefik_tls_config` resources were removed in commit
# X (CSI migration prep) — terraform no longer owns Traefik's TLS material.
# See terraform/services/templates/traefik.nomad.hcl.tpl for the runtime
# fetch + reload-on-renew wiring.
