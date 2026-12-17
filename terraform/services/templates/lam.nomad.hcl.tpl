# LDAP Account Manager (LAM) - Web-based LDAP/AD user management
#
# Provides a web UI for managing Samba AD users, groups, and attributes.
# Protected by Authentik forward auth - only authenticated admins can access.
# AD config read from Vault KV: secret/config/cluster, secret/config/nomad-nodes,
# secret/samba-ad/service-accounts (the lam-admin bind DN) and secret/lam (the
# master configuration password).

job "lam" {
  datacenters = ["dc1"]
  type        = "service"

  group "lam" {
    count = 1

    # Pin to nomad01 for consistent access
    constraint {
      attribute = "$${attr.unique.hostname}"
      value     = "nomad01"
    }

    # Vault integration — read AD config from KV
    vault {
      role        = "lam"
      change_mode = "restart"
    }

    network {
      port "http" {
        static = 8380
        to     = 80
      }
    }

    # LAM state lives on the cluster_state NAS via three separate CSI
    # volumes (Nomad CSI has no subpath semantics, so each container path
    # gets its own NFS share). See csi-volumes.tf for registrations.
    volume "config" {
      type            = "csi"
      source          = "lam-config-data"
      access_mode     = "multi-node-multi-writer"
      attachment_mode = "file-system"
    }
    volume "profile" {
      type            = "csi"
      source          = "lam-profile-data"
      access_mode     = "multi-node-multi-writer"
      attachment_mode = "file-system"
    }
    volume "session" {
      type            = "csi"
      source          = "lam-session-data"
      access_mode     = "multi-node-multi-writer"
      attachment_mode = "file-system"
    }

    # Seed the two config volumes from the image before LAM starts.
    #
    # Both CSI volumes mount OVER directories that ship populated in the
    # image: "config" over /etc/ldap-account-manager (apache.conf, nginx.conf
    # and the config.cfg that start.sh edits in place) and "profile" over
    # /var/lib/ldap-account-manager/config (unix.sample.conf and friends,
    # which start.sh copies to lam.conf on first run). Docker copies image
    # content into an empty NAMED volume, but never into a CSI or bind mount,
    # so on a first deploy both directories are empty and the entrypoint dies:
    #   ls: cannot access '/var/lib/ldap-account-manager/config/lam.conf'
    #   cp: cannot stat '/var/lib/ldap-account-manager/config/unix.sample.conf'
    # followed by exit 1, two restarts, and "Exceeded allowed attempts".
    #
    # This task mounts the SAME volumes at paths that shadow nothing, so the
    # image's own copies are readable, and seeds each one only if it is empty.
    # cp -n never overwrites, so an existing deployment's config survives and
    # re-running is harmless.
    task "seed-config" {
      driver = "docker"

      # Same as the lam task below: the image's default user cannot write to
      # these NFS-backed volumes, so the seed fails with "Permission denied"
      # on every file.
      user = "root"

      lifecycle {
        hook    = "prestart"
        sidecar = false
      }

      config {
        image   = "ghcr.io/ldapaccountmanager/lam:9.6.RC1"
        command = "/bin/bash"
        args    = ["/local/seed.sh"]
      }

      volume_mount {
        volume      = "config"
        destination = "/seed/etc"
        read_only   = false
      }
      volume_mount {
        volume      = "profile"
        destination = "/seed/profile"
        read_only   = false
      }
      # Mounted only so the chown below can reach it. LAM writes PHP session
      # files here as www-data; the volume arrives root:root, which fails with
      # "The directory /usr/share/ldap-account-manager/sess is not writable
      # for the web server."
      volume_mount {
        volume      = "session"
        destination = "/seed/sess"
        read_only   = false
      }

      # BASE_DN for the profile fixup below. Reusing the group's vault stanza.
      template {
        data = <<EOH
{{ with secret "secret/data/config/cluster" }}
BASE_DN={{ .Data.data.base_dn }}
{{ end }}
EOH
        destination = "secrets/seed.env"
        env         = true
      }

      template {
        data = <<EOH
#!/bin/bash
set -euo pipefail

seed() {
  src="$1"; dst="$2"
  if [ -z "$(ls -A "$dst" 2>/dev/null)" ]; then
    echo "[+] seeding $dst from $src"
    # -r not -a: -a implies -p, and preserving ownership/timestamps onto an
    # NFS export fails with "Operation not permitted" even as root. Only the
    # file contents matter here; LAM fixes up ownership itself at startup.
    cp -rn "$src"/. "$dst"/
  else
    echo "[=] $dst already populated - leaving it alone"
  fi
}

seed /etc/ldap-account-manager            /seed/etc
seed /var/lib/ldap-account-manager/config /seed/profile

# --- make the server profile Active Directory shaped --------------------
#
# The image's start.sh creates lam.conf by copying unix.sample.conf when the
# file is absent. That picks the OpenLDAP module set
# (inetOrgPerson,posixAccount,shadowAccount / posixGroup), which cannot write
# sAMAccountName, userPrincipalName, unicodePwd or userAccountControl — so an
# account created through the UI is not a usable AD account. LAM ships the
# correct profile for Samba 4 right next to it and never uses it.
#
# start.sh re-seds ServerURL, Admins, suffix_user, suffix_group, Passwd,
# defaultLanguage and treeViewSuffix into lam.conf on EVERY start from the
# LDAP_*/LAM_* env vars, so those keys stay current and are not set here.
# Everything below is a key start.sh does not touch.
PROFILE=/seed/profile/lam.conf
SAMPLE=/var/lib/ldap-account-manager/config/windows_samba4.sample.conf

if [ ! -f "$PROFILE" ] || ! grep -q '"modules_user": *"windowsUser"' "$PROFILE"; then
  if [ -f "$PROFILE" ]; then
    BACKUP="$PROFILE.pre-ad.$(date +%Y%m%d%H%M%S)"
    echo "[!] lam.conf is not AD shaped - keeping a copy at $BACKUP"
    cp "$PROFILE" "$BACKUP"
  fi
  echo "[+] installing the Samba 4 server profile"
  cp "$SAMPLE" "$PROFILE"
else
  echo "[=] lam.conf already uses the windowsUser module set"
fi

echo "[+] patching the keys start.sh does not write"
PROFILE="$PROFILE" php /local/profile-fixup.php

# --- ownership ----------------------------------------------------------
#
# This task runs as root so it can read the image's own copies, and apache2
# forks its workers as www-data (uid 33) regardless of the container user.
# Without this the profile directory is unwritable, lam.conf is unreadable
# (the samples ship mode 600) and sessions cannot be created.
echo "[+] handing the volumes to www-data"
chown -R 33:33 /seed/etc /seed/profile /seed/sess

echo "[+] seed complete"
ls -1 /seed/etc /seed/profile
EOH
        destination = "local/seed.sh"
        perms       = "0755"
      }

      # Patched with php rather than sed because lam.conf is JSON and the
      # values are DNs full of commas and equals signs. php is in the image;
      # jq is not.
      template {
        data = <<EOH
<?php
$file = getenv('PROFILE');
$base = getenv('BASE_DN');
if (!$file || !$base) {
    fwrite(STDERR, "PROFILE and BASE_DN must be set\n");
    exit(1);
}
$conf = json_decode(file_get_contents($file), true);
if (!is_array($conf)) {
    fwrite(STDERR, "cannot parse $file as JSON\n");
    exit(1);
}

// Samba AD answers the Configuration, DomainDnsZones and ForestDnsZones
// partitions with referrals. Chasing them returns real entries with an
// objectClass, which the tree view needs.
$conf['followReferrals'] = 'true';

// Login as a DN picked from the Admins list, authenticating against AD.
$conf['loginMethod']       = 'list';
$conf['loginSearchSuffix'] = $base;
$conf['loginSearchFilter'] = '(sAMAccountName=%USER%)';

$conf['timeZone']    = 'UTC';
$conf['activeTypes'] = 'user,group,host';

// Computer accounts live in CN=Computers; suffix_user and suffix_group are
// start.sh's job (LDAP_USERS_DN / LDAP_GROUPS_DN).
$conf['typeSettings']['suffix_host'] = 'CN=Computers,' . $base;

file_put_contents(
    $file,
    json_encode($conf, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE) . "\n"
);
echo "    loginSearchSuffix = $base\n";
EOH
        destination = "local/profile-fixup.php"
        perms       = "0644"
      }

      resources {
        cpu    = 100
        memory = 128
      }
    }

    task "lam" {
      driver = "docker"

      # Override 9.6.RC1's USER=www-data so the bootstrap script can sed
      # /usr/share/ldap-account-manager/lib/treeview.inc. apache2 drops
      # back to www-data via its own config after binding port 80.
      user = "root"

      config {
        image   = "ghcr.io/ldapaccountmanager/lam:9.6.RC1"
        ports   = ["http"]
        command = "/bin/bash"
        args    = ["/local/lam-bootstrap.sh"]
      }

      volume_mount {
        volume      = "config"
        destination = "/etc/ldap-account-manager"
        read_only   = false
      }
      volume_mount {
        volume      = "profile"
        destination = "/var/lib/ldap-account-manager/config"
        read_only   = false
      }
      volume_mount {
        volume      = "session"
        destination = "/var/lib/ldap-account-manager/sess"
        read_only   = false
      }

      # Bootstrap: patches the LAM <=9.6.RC1 treeview bug.
      # See lib/treeview.inc::getNodeIcon — array_map() crashes when Samba AD
      # returns LDAP referrals (Configuration/DomainDnsZones/ForestDnsZones
      # partitions) as entries with no objectClass attribute. The seeder's
      # profile fixup sets followReferrals=true so LAM chases the refs and gets
      # real entries; this patch keeps the page rendering if a refless entry
      # slips through anyway.
      template {
        data = <<EOH
#!/bin/bash
set -e
sed -i "s|array_map(strtolower(...), \$attributes\['objectclass'\])|array_map(strtolower(...), \$attributes['objectclass'] ?? [])|" /usr/share/ldap-account-manager/lib/treeview.inc
exec /usr/local/bin/start.sh
EOH
        destination = "local/lam-bootstrap.sh"
        perms       = "0755"
      }

      # AD config injected from Vault KV via template.
      #
      # start.sh consumes these on every start and writes them into lam.conf,
      # so they are the live source of truth for the profile's site values:
      #
      #   LDAP_SERVER    -> ServerURL
      #   LDAP_USER      -> Admins       (semicolon separated, LAM explodes it)
      #   LDAP_USERS_DN  -> suffix_user
      #   LDAP_GROUPS_DN -> suffix_group
      #   LAM_PASSWORD   -> the {SSHA} in config.cfg and lam.conf's Passwd
      #
      # Admins lists lam-admin first so it is the default pick at login. It is
      # in Account Operators (see samba-ad-accounts.tf), which can create and
      # modify users and groups but cannot touch Domain Admins. Administrator
      # is second as the break-glass account.
      #
      # LDAP_USERS_DN/LDAP_GROUPS_DN must be CN=Users, not the domain root:
      # LAM creates new accounts directly under the suffix, and the domain
      # root is not a valid parent for a user object in AD.
      template {
        data = <<EOH
{{ $cluster := secret "secret/data/config/cluster" }}
{{ $nodes := secret "secret/data/config/nomad-nodes" }}
{{ $accounts := secret "secret/data/samba-ad/service-accounts" }}
{{ $lam := secret "secret/data/lam" }}
LDAP_DOMAIN={{ $cluster.Data.data.ad_realm_lower }}
LDAP_BASE_DN={{ $cluster.Data.data.base_dn }}
LDAP_USERS_DN=CN=Users,{{ $cluster.Data.data.base_dn }}
LDAP_GROUPS_DN=CN=Users,{{ $cluster.Data.data.base_dn }}
LDAP_USER={{ $accounts.Data.data.lam_bind_dn }};CN=Administrator,CN=Users,{{ $cluster.Data.data.base_dn }}
LDAP_SERVER=ldaps://{{ $nodes.Data.data.nomad01_ip }}
DNS_SERVER={{ $cluster.Data.data.dns_server }}
LAM_PASSWORD={{ $lam.Data.data.master_password }}
LAM_LANG=en_US
LAM_CONFIGURATION_DATABASE=files
LDAPTLS_REQCERT=allow
EOH
        destination = "secrets/lam.env"
        env         = true
      }

      resources {
        cpu    = 200
        memory = 256
      }

      service {
        name     = "lam"
        port     = "http"
        provider = "nomad"

        tags = [
          "traefik.enable=true",
          "traefik.http.routers.lam-http.rule=Host(`lam.${dns_postfix}`)",
          "traefik.http.routers.lam-http.entrypoints=web",
          "traefik.http.routers.lam.rule=Host(`lam.${dns_postfix}`)",
          "traefik.http.routers.lam.entrypoints=websecure",
          "traefik.http.routers.lam.tls=true",
          "traefik.http.routers.lam.middlewares=authentik@file",
          "traefik.http.services.lam.loadbalancer.server.port=8380",
        ]

        check {
          type     = "http"
          path     = "/"
          port     = "http"
          interval = "30s"
          timeout  = "5s"
        }
      }
    }
  }
}
