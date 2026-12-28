# SSP — LTB Self Service Password (Active Directory, change-only)
#
# Part of the AD package (Samba AD DCs + SAMADCON + SSP). A self-service
# password-CHANGE portal for AD users: no forgot-password / token / SMS /
# security-question flows — a user must know their CURRENT password. That is
# deliberate. SSO-gating is intentionally NOT applied: the people most likely
# to need this tool are exactly those who cannot authenticate elsewhere, and
# the change already requires the current password, so a middleware would only
# lock them out (and Authentik's embedded outpost 404s a host with no proxy
# app registered).
#
# Image: ltbproject/self-service-password (Apache on :80, config via a mounted
# conf/config.inc.local.php). The change binds to the DC AS THE USER (old+new)
# and sets unicodePwd over LDAPS; a DEDICATED read-only service account
# (ssp-bind) is used only to locate the user entry. Pin the image — :latest
# silently moves (same rule the repo applies to uptime-kuma).
#
# Hardening baked in here (see the config template below):
#   - rate-limiting keyed on X-Forwarded-For (the change form is otherwise an
#     unthrottled online password-guessing oracle against AD, and trips AD
#     lockout). State persists on the CSI volume so it survives reschedules.
#   - InternalCaptcha on the change form.
#   - an audit log on the CSI volume (who changed what, when).
#   - HTTP security headers + inbound-header stripping at Traefik (the image
#     serves plain HTTP with no mod_headers, so headers belong at the edge).
#   - a dedicated least-privilege bind account, password from Vault.
#
# Upstream: https://github.com/ltb-project/self-service-password

job "ssp" {
  datacenters = ["dc1"]
  type        = "service"

  group "ssp" {
    count = 1

    network {
      mode = "bridge"
      port "http" {
        to = 80
      }
      # Resolve the AD zone (dc01.<realm> -> the DC IP) via the DCs, which
      # serve the zone and forward everything else. The lab resolver answers
      # NXDOMAIN for the AD zone, which would break the LDAPS connect.
      dns {
        servers  = [${dns_servers}]
        searches = ["${ad_realm_lower}"]
      }
    }

    # Persistent state: the rate-limit database and the audit log. Both MUST
    # outlive the allocation — a reschedule that reset the rate-limit counters
    # would reopen the guessing window, and the audit trail is the record of
    # who changed what. One volume, two subpaths.
    volume "state" {
      type            = "csi"
      source          = "ssp-state"
      access_mode     = "multi-node-multi-writer"
      attachment_mode = "file-system"
    }

    # The CSI/NFS volume arrives root-owned. Apache workers run as www-data
    # (uid 33) and must write the rate-limit db and audit log, so pre-create
    # the subdirs and hand them to 33. Mounted at a shadow path so this task
    # never has to care about the real container layout.
    task "chown-state" {
      driver = "docker"
      user   = "root"

      lifecycle {
        hook    = "prestart"
        sidecar = false
      }

      config {
        image      = "${ssp_image}"
        entrypoint = ["/bin/sh", "-c"]
        args       = ["mkdir -p /mnt/state/ratelimit && chown -R 33:33 /mnt/state && chmod 0750 /mnt/state /mnt/state/ratelimit"]
      }

      volume_mount {
        volume      = "state"
        destination = "/mnt/state"
        read_only   = false
      }

      resources {
        cpu    = 50
        memory = 64
      }
    }

    task "ssp" {
      driver = "docker"

      vault {
        role = "ssp"
      }

      config {
        image = "${ssp_image}"
        ports = ["http"]

        # no-new-privileges hardening. We do NOT cap_drop ALL: the image's
        # Apache master starts as root to bind :80 (a privileged port) then
        # drops to www-data, which needs the default caps.
        security_opt = ["no-new-privileges:true"]

        volumes = [
          # Rendered PHP overrides (holds the Vault-sourced bind password).
          "local/config.inc.local.php:/var/www/conf/config.inc.local.php",
          # Lab Root CA — the DCs serve :636 with a Vault PKI cert signed by
          # this CA (samba-ldaps-cert.tf), NOT Samba's self-signed one, and
          # that stays true under Traefik ACME (only the browser edge is
          # publicly signed). Present on every Nomad VM's trust store.
          "/usr/local/share/ca-certificates/proxmox-lab-root-ca.crt:/etc/ssl/ssp-ca/root_ca.crt:ro",
        ]
      }

      volume_mount {
        volume      = "state"
        destination = "/var/lib/ssp"
        read_only   = false
      }

      env {
        # libldap (OpenLDAP client) honours this to validate the LDAPS chain.
        LDAPTLS_CACERT = "/etc/ssl/ssp-ca/root_ca.crt"
      }

      # config.inc.local.php — included by the image's config.inc.php. The bind
      # password and token keyphrase come from Vault and are embedded with a
      # nowdoc so no character in them can break the PHP string.
      template {
        destination = "local/config.inc.local.php"
        change_mode = "restart"
        # 0644: Apache workers (www-data) must read it. Bind-mounted only into
        # this container's namespace, so the embedded bind password is not
        # exposed outside the SSP app that already uses it.
        perms       = "0644"
        data        = <<EOTPL
<?php
# ---- Active Directory over LDAPS, change-only ----
$ldap_type            = "activedirectory";
# Failover list: SSP tries each in turn. Both DCs serve LDAPS with a Vault PKI
# cert whose SANs are dc01/dc02.<realm>, so the hostnames validate.
$ldap_url             = "${ldap_url}";
$ldap_starttls        = false;
$ldap_binddn          = "${bind_dn}";
$ldap_bindpw          = <<<'SSPPW'
{{ with secret "secret/data/ssp/service-account" }}{{ .Data.data.ssp_bind_password }}{{ end }}
SSPPW;
$ldap_base            = "${ldap_base}";
$ldap_login_attribute = "samaccountname";
$ldap_fullname_attribute = "cn";
$ldap_filter          = "(&(objectClass=person)(samaccountname={login}))";
$ldap_scope           = "sub";
# Block LDAP-filter injection in the {login} substitution (stock default,
# pinned here so a future image default change can't silently drop it).
$login_forbidden_chars = "*()&|";
# The change binds AS THE USER with old+new; the bind account only searches.
$who_change_password  = "user";

$ldap_options = array();
$ldap_options['force_unlock']            = false;
$ldap_options['force_pwd_change']        = false;
# let an expired-password user still self-serve a change
$ldap_options['change_expired_password'] = true;

# ---- change-only: every reset mechanism disabled ----
$use_change         = true;
$use_questions      = false;
$use_tokens         = false;
$use_sms            = false;
$notify_on_change   = false;
$use_pwnedpasswords = false;

# index.php raises "nokeyphrase" when $crypt_answers / $crypt_tokens / $use_sms
# is on with a default keyphrase. $crypt_answers defaults to true INDEPENDENT
# of $use_questions, so disable both and set a real keyphrase from Vault.
$crypt_answers = false;
$crypt_tokens  = false;
$keyphrase     = <<<'SSPKP'
{{ with secret "secret/data/ssp/service-account" }}{{ .Data.data.keyphrase }}{{ end }}
SSPKP;

# AD enforces complexity/length/history/min-age server-side; don't duplicate
# client-side policy. Surface AD's real rejection reason so a change-only user
# isn't left guessing why a new password was refused.
$pwd_show_policy     = "never";
$show_extended_error = true;

# ---- hardening: rate-limit the current-password field ----
# Without this the change form is an online guessing oracle against AD (and
# drives badPwdCount/lockout). State is JSON under $ratelimit_dbdir, which
# MUST be persistent — it lives on the CSI 'state' volume here.
$use_ratelimit              = true;
# CRITICAL behind Traefik: default REMOTE_ADDR is always Traefik's single IP,
# so per-IP limiting would lock out the whole lab at once. Only Traefik can
# reach this container, so X-Forwarded-For is trustworthy.
$client_ip_header           = "HTTP_X_FORWARDED_FOR";
$max_attempts_per_user      = 3;
$max_attempts_per_ip        = 3;
$max_attempts_block_seconds = "300";
$ratelimit_dbdir            = "/var/lib/ssp/ratelimit";

# ---- hardening: captcha on the change form ----
$use_captcha   = true;
$captcha_class = "InternalCaptcha";

# ---- hardening: audit log (who changed what, when) ----
# JSON lines. NB: auditlog() records REMOTE_ADDR (Traefik's IP), not the
# X-Forwarded-For client — correlate with Traefik access logs by timestamp.
$audit_log_file = "/var/lib/ssp/audit.log";

# ---- keep debug off ----
$debug        = false;
$smarty_debug = false;

# ---- presentation: force the background image to COVER the viewport. The
# upstream JS (js/self-service-password.js) applies the image to <html> and
# sets only background-size:cover with no background-repeat, so it can tile.
# This is a data:-URI stylesheet (loaded via {$custom_css}) that pins
# no-repeat + center + fixed cover. Pure layout, site-agnostic; a branded
# background image stays an overlay concern, not baked into this repo.
$custom_css = "data:text/css;base64,aHRtbHtiYWNrZ3JvdW5kLXNpemU6Y292ZXIhaW1wb3J0YW50O2JhY2tncm91bmQtcmVwZWF0Om5vLXJlcGVhdCFpbXBvcnRhbnQ7YmFja2dyb3VuZC1wb3NpdGlvbjpjZW50ZXIgY2VudGVyIWltcG9ydGFudDtiYWNrZ3JvdW5kLWF0dGFjaG1lbnQ6Zml4ZWQhaW1wb3J0YW50fWJvZHl7YmFja2dyb3VuZDp0cmFuc3BhcmVudCFpbXBvcnRhbnR9";
EOTPL
      }

      resources {
        cpu    = 150
        memory = 192
      }

      service {
        name     = "ssp"
        port     = "http"
        provider = "nomad"

        # The image serves plain HTTP with mod_headers not even enabled, so
        # every security header is added here at the edge, plus a strip of the
        # include-injection headers ($header_name_extra_config / preset_login
        # are unset, but defend in depth). CSP allows inline style+script
        # because InternalCaptcha injects an inline <style> and <script>.
        #
        # NO authentik@file middleware: see the file header.
        tags = [
          "traefik.enable=true",
          "traefik.http.routers.ssp.rule=Host(`passwd.${dns_postfix}`)",
          "traefik.http.routers.ssp.entrypoints=websecure",
          "traefik.http.routers.ssp.tls=true",
          # Bare name (no @provider): Traefik resolves a middleware defined in
          # the SAME provider by its short name, so this works whatever the
          # Nomad provider instance is called (here it is "nomad-default", so an
          # explicit "ssp-sec@nomad" would not resolve and the router 404s).
          "traefik.http.routers.ssp.middlewares=ssp-sec",
          "traefik.http.middlewares.ssp-sec.headers.stsSeconds=31536000",
          "traefik.http.middlewares.ssp-sec.headers.stsIncludeSubdomains=true",
          "traefik.http.middlewares.ssp-sec.headers.frameDeny=true",
          "traefik.http.middlewares.ssp-sec.headers.contentTypeNosniff=true",
          "traefik.http.middlewares.ssp-sec.headers.referrerPolicy=no-referrer",
          "traefik.http.middlewares.ssp-sec.headers.customResponseHeaders.Content-Security-Policy=default-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'none'; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'",
          "traefik.http.middlewares.ssp-sec.headers.customRequestHeaders.SSP-Extra-Config=",
          "traefik.http.middlewares.ssp-sec.headers.customRequestHeaders.Auth-User=",
        ]

        check {
          type     = "http"
          path     = "/"
          interval = "30s"
          timeout  = "5s"
        }
      }
    }
  }
}
