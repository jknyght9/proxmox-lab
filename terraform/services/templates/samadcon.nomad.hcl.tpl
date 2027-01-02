# SAMADCON - Samba AD console with a group policy editor
#
# Replaces LDAP Account Manager. The difference that matters is the auth
# model: LAM bound as one shared service account whose password sat in
# Vault, so every change in AD was made by that one account and the audit
# trail could not tell two operators apart. SAMADCON takes the administrator's own
# credentials at sign-in, gets a Kerberos TGT, keeps it in tmpfs for that
# session only, and acts as that person. It also edits GPOs (ADMX ->
# Registry.pol, GptTmpl.inf, Preferences), which LAM cannot do at all.
#
# There is no service account and no secret for this job, so it needs no
# Vault role: everything below is rendered from Terraform variables.
#
# Upstream: https://github.com/onlinecrash24/SAMADCON (AGPL-3.0)

job "samadcon" {
  datacenters = ["dc1"]
  type        = "service"

  group "samadcon" {
    count = 1

    # The only job here that is not on host networking, and it has to be.
    # The image bakes three listeners it does not expose a setting for:
    # uvicorn on 127.0.0.1:8000 and nginx on 8080 and 8443. On host
    # networking those are the NODE's ports, and 8000 is already taken on
    # nomad01 (by another uvicorn) while 8080 is taken on nomad03 (by
    # Netbox). A first attempt at host mode failed exactly there:
    #   [Errno 98] error while attempting to bind on address
    #   ('127.0.0.1', 8000): address already in use
    # in a crash loop, with the task "running" but never healthy.
    #
    # Bridge mode gives the container its own network namespace, so all
    # three listeners are private and only the mapped 8443 is reachable.
    # It also means this job is placeable on any node, which is why there
    # is no constraint stanza.
    network {
      mode = "bridge"

      # Dynamic host port. Traefik reads the mapped port from the Nomad
      # service registration, so nothing here is pinned.
      port "https" {
        to = 8443
      }

      # Kerberos finds its KDC through _kerberos._tcp SRV records and the
      # console finds the other DCs the same way, so this container has to
      # resolve through DNS that serves the AD zone. The lab resolver does
      # not: it answers NXDOMAIN and sign-in ends in
      # NT_STATUS_NO_LOGON_SERVERS. Pointed at a DC by IP with no working
      # DNS it ends in dc_name_unknown instead.
      #
      # Listing both DCs is safe only because both serve the zone AND
      # forward everything else. Mixing a DC with a resolver that does not
      # serve the zone would not work: the DC answers NXDOMAIN for names
      # outside it rather than deferring to the next entry.
      dns {
        servers  = [${dns_servers}]
        searches = ["${ad_realm_lower}"]
      }
    }

    # tls   - the server certificate. Persisted so the self-signed pair the
    #         entrypoint generates on first start stays the same across
    #         restarts rather than changing under Traefik every deploy.
    # data  - application state, including the Samba private/state dir.
    # logs  - the write audit trail (audit.jsonl). This is the record of who
    #         changed what in AD, so it has to outlive the allocation.
    #
    # /var/cache/samadcon is deliberately NOT a volume: it is a cache, and
    # the image recreates it. /run/samadcon ships in the image owned by
    # uid 1000, so it needs no tmpfs mount either (Nomad's tmpfs_options
    # cannot set uid, which would leave it root-owned and unwritable).
    volume "tls" {
      type            = "csi"
      source          = "samadcon-tls-data"
      access_mode     = "multi-node-multi-writer"
      attachment_mode = "file-system"
    }
    volume "data" {
      type            = "csi"
      source          = "samadcon-data"
      access_mode     = "multi-node-multi-writer"
      attachment_mode = "file-system"
    }
    volume "logs" {
      type            = "csi"
      source          = "samadcon-logs"
      access_mode     = "multi-node-multi-writer"
      attachment_mode = "file-system"
    }

    # The container runs as uid 1000 and drops every capability, so it
    # cannot fix the ownership of its own mounts. CSI/NFS volumes arrive
    # root-owned, and the entrypoint's response to an unwritable tls
    # directory is to silently relocate the certificate into /var/lib,
    # where the mount below would not find it.
    #
    # Mounted at shadow paths so this task never has to care what the real
    # container paths are.
    task "chown-volumes" {
      driver = "docker"
      user   = "root"

      lifecycle {
        hook    = "prestart"
        sidecar = false
      }

      config {
        image      = "${samadcon_image}"
        entrypoint = ["/bin/sh", "-c"]
        args       = ["chown -R 1000:1000 /mnt/tls /mnt/data /mnt/logs && chmod 0750 /mnt/tls"]
      }

      volume_mount {
        volume      = "tls"
        destination = "/mnt/tls"
        read_only   = false
      }
      volume_mount {
        volume      = "data"
        destination = "/mnt/data"
        read_only   = false
      }
      volume_mount {
        volume      = "logs"
        destination = "/mnt/logs"
        read_only   = false
      }

      resources {
        cpu    = 50
        memory = 64
      }
    }

    task "samadcon" {
      driver = "docker"

      config {
        image = "${samadcon_image}"
        ports = ["https"]

        # nginx listens on 8443, which needs no capability, and the whole
        # container runs unprivileged. Upstream's recommended hardening.
        cap_drop     = ["ALL"]
        security_opt = ["no-new-privileges:true"]

        volumes = [
          # The lab root CA, so the LDAPS fallback validates instead of
          # asking the operator to tick "skip certificate check". The DCs
          # serve :636 with a Vault PKI cert signed by this CA rather than
          # Samba's own "temporary autogenerated" one - see
          # samba-ldaps-cert.tf. Present on every Nomad VM's trust store,
          # so this job stays placeable anywhere.
          "/usr/local/share/ca-certificates/proxmox-lab-root-ca.crt:/etc/samadcon/ca/root_ca.crt:ro",
        ]
      }

      volume_mount {
        volume      = "tls"
        destination = "/etc/samadcon/tls"
        read_only   = false
      }
      volume_mount {
        volume      = "data"
        destination = "/var/lib/samadcon"
        read_only   = false
      }
      volume_mount {
        volume      = "logs"
        destination = "/var/log/samadcon"
        read_only   = false
      }

      env {
        SAMADCON_REALM    = "${ad_realm_upper}"
        SAMADCON_DC_HOSTS = "${dc_hosts}"

        # Only used as the CN/SAN of the self-signed certificate and as the
        # redirect target on 8080. Traefik terminates the browser's TLS with
        # the wildcard cert, so this name never has to validate.
        SAMADCON_PUBLIC_HOST       = "samadcon.${dns_postfix}"
        SAMADCON_PUBLIC_HTTPS_PORT = "443"

        # Sign-in offers only the configured domain. With this at 1 the form
        # grows a free address field and anyone who reaches the console can
        # point it at a directory of their choosing.
        SAMADCON_ALLOW_CUSTOM_SERVERS = "0"

        # Who may be believed about the caller's address. Traefik is a system
        # job on every Nomad node, so the hop in front is whichever node
        # answered; when that is the node running this alloc the connection
        # arrives masqueraded from the CNI bridge gateway instead, which is
        # why the bridge subnet is listed too. Without this every audit line
        # records Traefik rather than the administrator who acted.
        SAMADCON_TRUSTED_PROXIES = "${trusted_proxies}"

        # Authentik's forward-auth middleware sets this header, and the
        # middleware is declared in the router tags below. Recorded as
        # idp_user alongside the AD account that made each change.
        SAMADCON_PROXY_USER_HEADER = "X-authentik-username"

        # Validates the DCs' LDAPS certificates. The primary transport is
        # LDAP with GSSAPI sign-and-seal, which needs no certificate at all;
        # this only affects the fallback used when 389 is closed. Without it
        # the sign-in form reports the certificate as untrusted.
        SAMADCON_LDAP_CA_FILE = "/etc/samadcon/ca/root_ca.crt"

        SAMADCON_LOG_LEVEL = "INFO"
      }

      resources {
        cpu    = 300
        memory = 512
      }

      service {
        name     = "samadcon"
        port     = "https"
        provider = "nomad"

        # Traefik re-encrypts to 8443 rather than talking to 8080: upstream
        # serves only a redirect and the health check there, and credentials
        # must never cross it in clear text. The backend certificate is the
        # container's own self-signed one, which is why Traefik is started
        # with --serversTransport.insecureSkipVerify.
        #
        # No loadbalancer.server.port tag: the mapped host port is dynamic
        # and Traefik takes it from this registration.
        tags = [
          "traefik.enable=true",
          "traefik.http.routers.samadcon.rule=Host(`samadcon.${dns_postfix}`)",
          "traefik.http.routers.samadcon.entrypoints=websecure",
          "traefik.http.routers.samadcon.tls=true",
          "traefik.http.routers.samadcon.middlewares=authentik@file",
          "traefik.http.services.samadcon.loadbalancer.server.scheme=https",
        ]

        check {
          type            = "http"
          protocol        = "https"
          tls_skip_verify = true
          path            = "/api/v1/health"
          port            = "https"
          interval        = "30s"
          timeout         = "5s"

          # SAMADCON 0.6.38 can deadlock its single uvicorn worker on a failed
          # LDAP/Kerberos auth call (upstream bug): the health endpoint then
          # times out too and the console hangs on "Loading…" for everyone
          # until a human restarts it. Until the upstream fix lands, let Nomad
          # self-heal: after 3 consecutive failed checks (~90s) it restarts the
          # task. grace covers the image's ~10s startup before checks count.
          check_restart {
            limit           = 3
            grace           = "90s"
            ignore_warnings = false
          }
        }
      }
    }
  }
}
