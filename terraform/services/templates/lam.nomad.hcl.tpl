# LDAP Account Manager (LAM) - Web-based LDAP/AD user management
#
# Provides a web UI for managing Samba AD users, groups, and attributes.
# Protected by Authentik forward auth - only authenticated admins can access.
# AD config read from Vault KV at secret/config/cluster and secret/config/nomad-nodes.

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

echo "[+] seed complete"
ls -1 /seed/etc /seed/profile
EOH
        destination = "local/seed.sh"
        perms       = "0755"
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

      # Bootstrap: patches LAM <=9.6.RC1 treeview bug + forces followReferrals=true.
      # See lib/treeview.inc::getNodeIcon — array_map() crashes when Samba AD
      # returns LDAP referrals (Configuration/DomainDnsZones/ForestDnsZones
      # partitions) as entries with no objectClass attribute. followReferrals=true
      # makes LAM chase the refs and get real entries with objectClass set; the
      # PHP patch keeps the page rendering even if a refless entry slips through.
      template {
        data = <<EOH
#!/bin/bash
set -e
sed -i "s|array_map(strtolower(...), \$attributes\['objectclass'\])|array_map(strtolower(...), \$attributes['objectclass'] ?? [])|" /usr/share/ldap-account-manager/lib/treeview.inc
sed -i 's|"followReferrals": "false"|"followReferrals": "true"|' /var/lib/ldap-account-manager/config/unix.sample.conf 2>/dev/null || true
[ -f /var/lib/ldap-account-manager/config/lam.conf ] && sed -i 's|"followReferrals": "false"|"followReferrals": "true"|' /var/lib/ldap-account-manager/config/lam.conf
exec /usr/local/bin/start.sh
EOH
        destination = "local/lam-bootstrap.sh"
        perms       = "0755"
      }

      # AD config injected from Vault KV via template
      template {
        data = <<EOH
{{ with secret "secret/data/config/cluster" }}
LDAP_DOMAIN={{ .Data.data.ad_realm_lower }}
LDAP_BASE_DN={{ .Data.data.base_dn }}
LDAP_USER=CN=Administrator,CN=Users,{{ .Data.data.base_dn }}
{{ end }}
{{ with secret "secret/data/config/nomad-nodes" }}
LDAP_SERVER=ldaps://{{ .Data.data.nomad01_ip }}
{{ end }}
{{ with secret "secret/data/config/cluster" }}
DNS_SERVER={{ .Data.data.dns_server }}
{{ end }}
LAM_LANG=en_US
LAM_PASSWORD=lam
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
