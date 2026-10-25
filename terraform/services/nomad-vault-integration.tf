# =============================================================================
# Nomad-Vault Integration — update vault.hcl on nodes with real address
# Replaces: configureNomadVaultIntegration.sh
# =============================================================================

locals {
  # Vault address for Nomad's WIF integration. Each node talks to its OWN
  # Vault over loopback.
  #
  # NOT `https://vault.<dns_postfix>`: that name resolves to Traefik, and
  # Traefik's own jobspec carries a `vault {}` stanza, so Nomad adds the
  # implicit constraint `${attr.vault.version} semver >= 0.6.1`. No node can
  # fingerprint Vault through an address only Traefik can serve, so Traefik
  # never places and the deploy deadlocks — observed as `traefik 0 placed`
  # with zero `vault.version` node attributes.
  #
  # Loopback breaks the cycle with no loss of correctness: Vault is a system
  # job, so every node has a local peer, and the listener cert carries both
  # `localhost` (alt_names) and `127.0.0.1` (ip_sans) — see
  # tls-certificates.tf. Standby peers forward writes to the Raft leader, so
  # write HA is unaffected. The tradeoff versus the Traefik-fronted name is
  # that a node whose own Vault alloc is down cannot issue tokens to its own
  # workloads, instead of transparently borrowing a surviving peer.
  # Scheme follows what Vault is actually serving, not what it will serve later.
  #
  # Vault bootstraps in two phases: the first deploy runs tls_disable=true and
  # answers plain HTTP, and only a later Layer 1 apply flips it to HTTPS. But
  # that flip happens AFTER Layer 2 — and Traefik is deployed IN Layer 2 with a
  # vault{} stanza, so Nomad needs a working Vault fingerprint before the flip
  # has happened. Hardcoding https:// made that unsatisfiable: Traefik's
  # evaluation sat in monitoring_evaluation until the provider timed out at 5m,
  # which failed Layer 2, which meant the TLS flip never ran — a deadlock.
  #
  # var.vault_address comes from vault.auto.tfvars, written by initVault.sh with
  # the scheme Vault is currently on, so this tracks reality on both passes: http
  # on the first, https once the flip has happened and Layer 2 re-applies.
  vault_scheme         = startswith(var.vault_address, "https://") ? "https" : "http"
  vault_addr_for_nomad = "${local.vault_scheme}://localhost:8200"
}

resource "null_resource" "nomad_vault_config" {
  for_each   = var.nomad_node_ips
  depends_on = [vault_jwt_auth_backend.nomad]

  triggers = {
    vault_address = local.vault_addr_for_nomad
    root_ca       = vault_pki_secret_backend_root_cert.root.issuing_ca
  }

  connection {
    type        = "ssh"
    host        = each.value
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      echo '[+] Updating Vault configuration on ${each.key}...'
      sudo tee /etc/nomad.d/vault.hcl > /dev/null <<'VAULTCONF'
vault {
  enabled = true
  address = "${local.vault_addr_for_nomad}"

  default_identity {
    aud  = ["vault.io"]
    env  = false
    file = true
    ttl  = "1h"
  }
}
VAULTCONF
      sudo systemctl restart nomad

      # Wait for the agent to serve its API again before returning. Without
      # this, Terraform proceeds to the next nomad_job while the agent is
      # still starting and the apply dies with
      #   dial tcp <node>:4646: connect: connection refused
      # (seen on nomad_job.csi_controller, which is scheduled right after).
      # Resource completion is not the same as the service being ready.
      for i in $(seq 1 90); do
        if curl -sf --max-time 2 http://127.0.0.1:4646/v1/status/leader >/dev/null 2>&1; then
          echo "[+] Nomad API back after $${i}s"
          break
        fi
        sleep 1
        if [ "$${i}" -eq 90 ]; then
          echo '[!] Nomad API did not come back within 90s' >&2
          exit 1
        fi
      done
      echo '[+] Nomad restarted with Vault address: ${local.vault_addr_for_nomad}'
      EOT
    ]
  }
}
