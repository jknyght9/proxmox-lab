# =============================================================================
# Samba AD Service Accounts — managed via samba-tool CLI
#
# NOTE: The hashicorp/ad provider uses WinRM which Samba doesn't support.
# We use null_resource + docker exec samba-tool instead.
# =============================================================================

# --- Service Account Passwords ---

# prevent_destroy: these passwords are baked into the AD directory at
# samba-tool user creation time. Regenerating them via Terraform without
# also resetting the AD account leaves orphaned credentials. See the
# vault-secrets.tf incident note (2026-05-01).

resource "random_password" "domain_join" {
  count            = var.deploy_samba_ad ? 1 : 0
  length           = 24
  special          = true
  override_special = "!@#%^&*"
  keepers          = { service = "domain-join" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "authentik_sync" {
  count            = var.deploy_samba_ad ? 1 : 0
  length           = 24
  special          = true
  override_special = "!@#%^&*"
  keepers          = { service = "authentik-sync" }
  lifecycle { prevent_destroy = true }
}

resource "random_password" "kasm_bind" {
  count            = var.deploy_samba_ad ? 1 : 0
  length           = 24
  special          = true
  override_special = "!@#%^&*"
  keepers          = { service = "kasm-bind" }
  lifecycle { prevent_destroy = true }
}

# --- Store service account credentials in Vault ---

resource "vault_kv_secret_v2" "samba_ad_accounts" {
  count = var.deploy_samba_ad ? 1 : 0
  mount = vault_mount.secret.path
  name  = "samba-ad/service-accounts"
  data_json = jsonencode({
    domain_join_password    = random_password.domain_join[0].result
    domain_join_dn          = "CN=domain-join-svc,CN=Users,${local.ad_base_dn}"
    authentik_sync_password = random_password.authentik_sync[0].result
    authentik_sync_dn       = "CN=authentik-sync,CN=Users,${local.ad_base_dn}"
    kasm_bind_password      = random_password.kasm_bind[0].result
    kasm_bind_dn            = "CN=kasm-bind,CN=Users,${local.ad_base_dn}"
  })
  lifecycle { prevent_destroy = true }
}

# --- Create OUs and Service Accounts via samba-tool ---

resource "null_resource" "ad_service_accounts" {
  count      = var.deploy_samba_ad ? 1 : 0
  depends_on = [nomad_job.samba_ad, vault_kv_secret_v2.samba_ad_accounts]

  triggers = {
    ad_realm          = var.ad_realm
    domain_join_pw    = random_password.domain_join[0].result
    authentik_sync_pw = random_password.authentik_sync[0].result
    kasm_bind_pw      = random_password.kasm_bind[0].result
  }

  connection {
    type        = "ssh"
    host        = local.nomad01_ip
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      set -e
      echo '[+] Waiting for Samba AD to be ready...'
      # Find container by name prefix (Nomad labels may not be present with host networking)
      CONTAINER=""
      for i in $(seq 1 30); do
        CONTAINER=$(docker ps --format '{{.ID}} {{.Names}}' | grep 'samba-ad' | head -1 | awk '{print $1}')
        if [ -n "$CONTAINER" ] && docker exec "$CONTAINER" samba-tool domain level show >/dev/null 2>&1; then
          echo '[+] Samba AD is ready'
          break
        fi
        echo "    Waiting... ($i/30)"
        CONTAINER=""
        sleep 10
      done

      if [ -z "$CONTAINER" ]; then
        echo '[!] Samba AD container not found'
        exit 1
      fi

      BASE_DN="${local.ad_base_dn}"

      # `samba-tool ou show` doesn't exist in this Samba version — use
      # `ou list` for the existence check (matches on bare "OU=Name" line).
      OUS=$(docker exec $CONTAINER samba-tool ou list 2>/dev/null)

      # Create OU=Workstations if not exists
      echo '[+] Creating OU=Workstations...'
      echo "$OUS" | grep -qx "OU=Workstations" || \
        docker exec $CONTAINER samba-tool ou create "OU=Workstations,$BASE_DN" --description="Domain-joined workstations"

      # Create OU=Service Accounts if not exists
      echo '[+] Creating OU=Service Accounts...'
      echo "$OUS" | grep -qx "OU=Service Accounts" || \
        docker exec $CONTAINER samba-tool ou create "OU=Service Accounts,$BASE_DN" --description="Automated service accounts"

      # Create domain-join-svc account
      echo '[+] Creating domain-join-svc account...'
      if ! docker exec $CONTAINER samba-tool user show domain-join-svc 2>/dev/null; then
        docker exec $CONTAINER samba-tool user create domain-join-svc '${random_password.domain_join[0].result}' \
          --given-name="Domain Join" --surname="Service" \
          --description="Least-privilege account for domain joins" \
          --use-username-as-cn
        docker exec $CONTAINER samba-tool user setexpiry domain-join-svc --noexpiry
      else
        echo '    Account already exists, updating password...'
        docker exec $CONTAINER samba-tool user setpassword domain-join-svc --newpassword='${random_password.domain_join[0].result}'
      fi

      # Create authentik-sync account
      echo '[+] Creating authentik-sync account...'
      if ! docker exec $CONTAINER samba-tool user show authentik-sync 2>/dev/null; then
        docker exec $CONTAINER samba-tool user create authentik-sync '${random_password.authentik_sync[0].result}' \
          --given-name="Authentik" --surname="Sync" \
          --description="Read-only LDAP bind for Authentik user sync" \
          --use-username-as-cn
        docker exec $CONTAINER samba-tool user setexpiry authentik-sync --noexpiry
      else
        echo '    Account already exists, updating password...'
        docker exec $CONTAINER samba-tool user setpassword authentik-sync --newpassword='${random_password.authentik_sync[0].result}'
      fi

      # Create kasm-bind account
      echo '[+] Creating kasm-bind account...'
      if ! docker exec $CONTAINER samba-tool user show kasm-bind 2>/dev/null; then
        docker exec $CONTAINER samba-tool user create kasm-bind '${random_password.kasm_bind[0].result}' \
          --given-name="Kasm" --surname="Bind" \
          --description="Read-only LDAP bind for Kasm Workspaces" \
          --use-username-as-cn
        docker exec $CONTAINER samba-tool user setexpiry kasm-bind --noexpiry
      else
        echo '    Account already exists, updating password...'
        docker exec $CONTAINER samba-tool user setpassword kasm-bind --newpassword='${random_password.kasm_bind[0].result}'
      fi

      # Grant domain-join-svc permission to create computer objects in OU=Workstations
      echo '[+] Delegating permissions for domain-join-svc...'
      docker exec $CONTAINER samba-tool dsacl set \
        --objectdn="OU=Workstations,$BASE_DN" \
        --sddl="(A;CI;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;$(docker exec $CONTAINER samba-tool user show domain-join-svc --attributes=objectSid 2>/dev/null | grep objectSid | awk '{print $2}'))" \
        2>/dev/null || echo '    Permission delegation may need manual setup'

      echo '[+] Service accounts configured successfully'
      echo '    - domain-join-svc: domain join operations'
      echo '    - authentik-sync: LDAP read for Authentik'
      echo '    - kasm-bind: LDAP read for Kasm Workspaces'
      EOT
    ]
  }
}

# =============================================================================
# SSP (LTB Self-Service-Password) — dedicated read-only bind account + keyphrase
# =============================================================================
# The SSP portal binds to the DC AS THE USER to change the password; this
# account is used ONLY to locate the user's DN before that bind (so it needs no
# write delegation — unlike domain-join-svc there is no dsacl grant here).
#
# prevent_destroy on both randoms: the bind password is baked into the AD
# account at creation time, and the keyphrase encrypts nothing persistent but
# must stay stable so a redeploy doesn't invalidate in-flight state. Same
# rationale as the service-account passwords above.

resource "random_password" "ssp_bind" {
  count            = var.deploy_ssp ? 1 : 0
  length           = 24
  special          = true
  override_special = "!@#%^&*"
  keepers          = { service = "ssp-bind" }
  lifecycle { prevent_destroy = true }
}

# Token keyphrase for SSP ($keyphrase). Alnum only: it is embedded in PHP and
# must never collide with the nowdoc terminator. index.php raises "nokeyphrase"
# if this is empty/"secret" while any crypt flag is on.
resource "random_password" "ssp_keyphrase" {
  count   = var.deploy_ssp ? 1 : 0
  length  = 32
  special = false
  keepers = { service = "ssp-keyphrase" }
  lifecycle { prevent_destroy = true }
}

# The job reads this at secret/data/ssp/service-account via the "ssp" policy.
# ssp_bind_dn is the EFFECTIVE-realm DN (cifr during the parallel run), so the
# secret matches whatever realm the portal actually binds.
resource "vault_kv_secret_v2" "ssp_service_account" {
  count = var.deploy_ssp ? 1 : 0
  mount = vault_mount.secret.path
  name  = "ssp/service-account"
  data_json = jsonencode({
    ssp_bind_password = random_password.ssp_bind[0].result
    ssp_bind_dn       = local.ssp_bind_dn
    keyphrase         = random_password.ssp_keyphrase[0].result
  })
  lifecycle { prevent_destroy = true }
}

# Create the read-only ssp-bind account via samba-tool.
#
# TOLERANT by design: it looks for a Samba DC container ON nomad01. In a clean
# single-realm deploy the DC runs there and the account is created. During the
# iotvf->cifr parallel run the live DCs run elsewhere (samba-cifr on
# nomad02/03) and nomad01 has no samba container — so this exits 0 with an
# operator note rather than failing the apply, and the account is created
# out-of-band on the live DCs (where the Vault bind password is then set to
# match). This mirrors the existing ad_service_accounts shape but must not hard-
# fail here, because that resource only stays green by never re-running.
resource "null_resource" "ssp_bind_account" {
  count      = var.deploy_samba_ad && var.deploy_ssp ? 1 : 0
  depends_on = [vault_kv_secret_v2.ssp_service_account]

  triggers = {
    ssp_bind_pw = random_password.ssp_bind[0].result
    base_dn     = local.ssp_base_dn
  }

  connection {
    type        = "ssh"
    host        = local.nomad01_ip
    user        = "labadmin"
    private_key = file(var.ssh_admin_private_key_file)
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      set -e
      CONTAINER=""
      for i in $(seq 1 6); do
        CONTAINER=$(docker ps --format '{{.ID}} {{.Names}}' | grep -E 'samba' | head -1 | awk '{print $1}')
        if [ -n "$CONTAINER" ] && docker exec "$CONTAINER" samba-tool domain level show >/dev/null 2>&1; then
          break
        fi
        CONTAINER=""
        sleep 5
      done

      if [ -z "$CONTAINER" ]; then
        echo '[!] No Samba DC container on nomad01 (expected during the parallel-run'
        echo '    migration — live DCs are elsewhere). Skipping codified creation.'
        echo '    ACTION: create ssp-bind on the live DCs and set its password to'
        echo '    secret/data/ssp/service-account.ssp_bind_password.'
        exit 0
      fi

      echo '[+] Creating read-only ssp-bind account...'
      if ! docker exec $CONTAINER samba-tool user show ssp-bind >/dev/null 2>&1; then
        docker exec $CONTAINER samba-tool user create ssp-bind '${random_password.ssp_bind[0].result}' \
          --given-name="SSP" --surname="Bind" \
          --description="Read-only LDAP bind for the self-service-password portal" \
          --use-username-as-cn
        docker exec $CONTAINER samba-tool user setexpiry ssp-bind --noexpiry
      else
        echo '    Account already exists, updating password...'
        docker exec $CONTAINER samba-tool user setpassword ssp-bind --newpassword='${random_password.ssp_bind[0].result}'
        docker exec $CONTAINER samba-tool user setexpiry ssp-bind --noexpiry
      fi
      echo '[+] ssp-bind configured (read-only; no dsacl delegation needed)'
      EOT
    ]
  }
}
