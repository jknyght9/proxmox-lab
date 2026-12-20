job "traefik" {
  datacenters = ["dc1"]
  type        = "system"

  group "traefik" {
    network {
      mode = "host"
      port "http" { static = 80 }
      port "https" { static = 443 }
      port "dashboard" { static = 8081 }
%{ if forgejo_enabled ~}
      # Raw-TCP entrypoint for Forgejo git-over-SSH. Students connect to
      # git.${dns_postfix}:2222; Traefik forwards to Forgejo's internal SSH
      # listener (2224 on nomad03) via the forgejo-ssh TCP router, so the
      # advertised port works from whichever node holds the Traefik VIP —
      # Forgejo's host-port 2222 only ever bound on its pinned node (nomad03).
      port "gitssh" { static = 2222 }
%{ endif ~}
    }

    # Vault integration — each Traefik alloc mints its own wildcard cert
    # from Vault PKI via the templates below. No shared filesystem for
    # cert files. change_signal=USR1 makes Traefik reload in-place when
    # the cert is renewed (Nomad re-renders the templates near lease
    # expiry, signals USR1, Traefik picks up the new cert without
    # restarting the container).
    vault {
      role          = "traefik"
      change_mode   = "signal"
      change_signal = "SIGUSR1"
    }

    task "traefik" {
      driver = "docker"

      config {
        image        = "traefik:v3.8.3"
        network_mode = "host"
        dns_servers  = ["${dns_server}"]
%{ if acme_enabled ~}
        # acme.json lives on the host, not in the alloc dir, so a restart or
        # reschedule reuses the existing cert instead of re-issuing. This is a
        # system job, so each node keeps its own account and cert — see the
        # rate-limit note in bootstrap.yml.example before lowering renewal
        # intervals or redeploying in a loop.
        volumes = ["/var/lib/traefik-acme:/acme"]
%{ endif ~}
        args = [
          "--log.level=DEBUG",
          "--api=true",
          "--api.dashboard=true",
          "--api.insecure=true",
          "--ping=true",
          "--ping.entryPoint=traefik",
          "--entrypoints.web.address=:80",
          "--entrypoints.web.http.redirections.entryPoint.to=websecure",
          "--entrypoints.web.http.redirections.entryPoint.scheme=https",
          "--entrypoints.web.http.redirections.entryPoint.permanent=true",
          "--entrypoints.websecure.address=:443",
          # Since Traefik v3.0, respondingTimeouts.readTimeout defaults to 60s
          # and bounds the time to read a WHOLE request including its body, so
          # any upload over ~60s is killed (observed: `docker push` of large
          # container-registry layers to git.${dns_postfix} fails with 499 ~1
          # min in). Raise to 2h to allow multi-GB image layer pushes while
          # keeping some slowloris protection (0 would be unlimited).
          "--entrypoints.websecure.transport.respondingTimeouts.readTimeout=2h",
          "--entrypoints.traefik.address=:8081",
%{ if forgejo_enabled ~}
          # Forgejo git-SSH: raw TCP, no TLS (the forgejo-ssh router uses
          # HostSNI(`*`)). Backend is Forgejo's internal 2224 on nomad03.
          "--entrypoints.gitssh.address=:2222",
%{ endif ~}
          "--providers.nomad=true",
          "--providers.nomad.endpoint.address=http://127.0.0.1:4646",
          "--providers.nomad.exposedByDefault=false",
          "--providers.nomad.namespaces=default",
          "--providers.nomad.allowEmptyServices=true",
          "--providers.file.directory=/local/config",
          "--providers.file.watch=true",
          "--serversTransport.insecureSkipVerify=true",
%{ if acme_enabled ~}
          # Public ACME wildcard over DNS-01. Applied as the websecure
          # entrypoint's default, so every router inherits it and jobs keep
          # tagging only `tls=true` — no per-service certresolver tags, and no
          # per-service names in Certificate Transparency logs.
          "--certificatesresolvers.acme.acme.email=${acme_email}",
          "--certificatesresolvers.acme.acme.storage=/acme/acme.json",
          "--certificatesresolvers.acme.acme.caserver=${acme_ca_server}",
          "--certificatesresolvers.acme.acme.dnschallenge=true",
          "--certificatesresolvers.acme.acme.dnschallenge.provider=${acme_provider}",
          "--certificatesresolvers.acme.acme.dnschallenge.resolvers=${acme_dns_resolvers}",
          # DNS-01 for a lab domain that is ALSO an internal (AD/split-horizon)
          # zone, on a network that transparently redirects outbound :53 to the
          # internal resolver: NO in-cluster lookup (authoritative OR recursive,
          # even @1.1.1.1) can see the _acme-challenge TXT lego writes at the
          # PUBLIC provider — every query resolves <domain>'s NS to the internal
          # DCs, which lack the record. So disable lego's propagation checks and
          # instead wait a fixed delay for the public provider to propagate, then
          # let the ACME CA validate from the public internet (the only vantage
          # point that sees the record). The delay is load-bearing: without it
          # lego notifies the CA immediately (wait=0) and the wildcard authz hits
          # NXDOMAIN before the TXT has propagated (the apex may pass by luck).
          "--certificatesresolvers.acme.acme.dnschallenge.propagation.disablechecks=true",
          "--certificatesresolvers.acme.acme.dnschallenge.propagation.delaybeforechecks=120s",
          "--entrypoints.websecure.http.tls=true",
          # The wildcard is requested through tls.stores.default.
          # defaultGeneratedCert in the file provider below, NOT through
          # entrypoint-level http.tls.certresolver/domains. Those apply only to
          # routers that do not carry their own tls block, and every Nomad job
          # tags `tls=true`, which makes the provider emit
          # tls={options: default}. The entrypoint defaults were therefore
          # skipped for every router, no router ever named the resolver, and
          # Traefik had no domain to obtain a certificate for: acme.json stayed
          # 0 bytes and it served CN=TRAEFIK DEFAULT CERT. Verified on v3.6.14.
%{ endif ~}
        ]
      }

%{ if acme_enabled ~}
      # DNS-01 provider credentials, read from Vault at runtime via this
      # job's WIF role and exported as the env vars Traefik's provider code
      # expects (CF_DNS_API_TOKEN, AWS_*, AZURE_*, ...). Nothing secret is
      # rendered into the jobspec.
      template {
        data = <<EOH
{{ with secret "secret/data/traefik-acme" }}
{{ range $k, $v := .Data.data }}{{ $k }}={{ $v }}
{{ end }}{{ end }}
EOH
        destination = "secrets/acme.env"
        env         = true
        perms       = "0600"
        change_mode = "restart"
      }

      # ACME's answer to the PKI branch's defaultCertificate. defaultGeneratedCert
      # asks the resolver for ONE wildcard and installs it as the default cert for
      # the store, so every router keeps tagging only `tls=true` and still gets a
      # publicly-trusted cert — and only `<domain>` plus one wildcard appear in
      # Certificate Transparency, never per-service names.
      template {
        data = <<EOH
tls:
  stores:
    default:
      defaultGeneratedCert:
        resolver: acme
        domain:
          main: "${dns_postfix}"
          sans:
            - "*.${dns_postfix}"
EOH
        destination = "local/config/tls.yml"
        perms       = "0644"
        change_mode = "noop"
      }
%{ else ~}
      # Wildcard cert (leaf + issuing CA). Lease tied to ttl below; Nomad
      # re-fetches when ~1/3 lease remains and RESTARTS the task to reload.
      # (SIGUSR1 did NOT reload Traefik's default cert — it served the stale
      # cert to expiry; change_mode=restart guarantees the renewed cert loads.)
      template {
        data = <<EOH
{{ with secret "pki_int/issue/acme-certs" "common_name=*.${dns_postfix}" "alt_names=${dns_postfix}" "ttl=2160h" }}
{{ .Data.certificate }}
{{ .Data.issuing_ca }}
{{ end }}
EOH
        destination   = "local/tls/cert.pem"
        perms         = "0644"
        change_mode   = "restart"
      }

      template {
        data = <<EOH
{{ with secret "pki_int/issue/acme-certs" "common_name=*.${dns_postfix}" "alt_names=${dns_postfix}" "ttl=2160h" }}
{{ .Data.private_key }}
{{ end }}
EOH
        destination   = "local/tls/key.pem"
        perms         = "0600"
        change_mode   = "restart"
      }

      # File-provider config — points Traefik at the templated cert files.
      # Static content, doesn't change at runtime; no signal on change.
      template {
        data = <<EOH
tls:
  stores:
    default:
      defaultCertificate:
        certFile: /local/tls/cert.pem
        keyFile: /local/tls/key.pem
EOH
        destination = "local/config/tls.yml"
        perms       = "0644"
        change_mode = "noop"
      }
%{ endif ~}

      # Authentik forward-auth middleware + routers for Nomad UI, Pi-hole UI,
      # and the Traefik dashboard. Previously written to gluster by
      # null_resource.traefik_config (vm-nomad/main.tf); now rendered into
      # the alloc-local file-provider dir so Traefik picks it up the same
      # way it picks up tls.yml. Content mirrors vm-nomad/templates/
      # traefik-authentik.yml.tpl — keep them in sync until Phase 3 deletes
      # the vm-nomad copy.
      template {
        data = <<EOH
http:
  middlewares:
    authentik:
      forwardAuth:
        address: http://${nomad01_ip}:9000/outpost.goauthentik.io/auth/traefik
        trustForwardHeader: true
        authResponseHeaders:
          - X-authentik-username
          - X-authentik-groups
          - X-authentik-email
          - X-authentik-name
          - X-authentik-uid
          - X-authentik-jwt
          - X-authentik-meta-app
          - X-authentik-meta-provider

  routers:
    nomad:
      rule: "Host(`nomad.${dns_postfix}`)"
      entryPoints:
        - websecure
      service: nomad
      middlewares:
        - authentik
      tls: {}

    pihole:
      rule: "Host(`pihole.${dns_postfix}`)"
      entryPoints:
        - websecure
      service: pihole
      middlewares:
        - authentik
      tls: {}

    traefik-dashboard:
      rule: "Host(`traefik.${dns_postfix}`)"
      entryPoints:
        - websecure
      service: traefik-dashboard
      middlewares:
        - authentik
      tls: {}

    # Interim vault.${dns_postfix} / ca.${dns_postfix} UI route. The Vault
    # Layer-1 job still tags itself on the OLD domain, and moving it requires a
    # phased raft migration (leader_tls_servername flips with dns_postfix, but
    # the listener cert's SAN must carry both the old and new names through the
    # transition or inter-node raft TLS breaks and the cluster loses quorum) —
    # a maintenance-window change, not a live redeploy. Until then, front the
    # Vault backends from the file provider so the UI is reachable on the new
    # domain with NO Vault restart. No authentik middleware: Vault owns its own
    # auth. Remove this once the Vault job is redeployed with ${dns_postfix} tags.
    vault-cifr:
      rule: "Host(`vault.${dns_postfix}`) || Host(`ca.${dns_postfix}`)"
      entryPoints:
        - websecure
      service: vault-cifr
      tls: {}

  services:
    nomad:
      loadBalancer:
        servers:
%{ for ip in nomad_ips ~}
          - url: "http://${ip}:4646"
%{ endfor ~}

    pihole:
      loadBalancer:
        servers:
          - url: "http://${dns01_ip}:80"

    traefik-dashboard:
      loadBalancer:
        servers:
          - url: "http://${nomad01_ip}:8081"

    vault-cifr:
      loadBalancer:
        servers:
%{ for ip in nomad_ips ~}
          - url: "https://${ip}:8200"
%{ endfor ~}
EOH
        destination = "local/config/authentik.yml"
        perms       = "0644"
        change_mode = "noop"
      }

      resources {
        cpu    = 200
        memory = 256
      }

      service {
        name     = "traefik"
        port     = "dashboard"
        provider = "nomad"

        check {
          type     = "http"
          path     = "/ping"
          port     = "dashboard"
          interval = "10s"
          timeout  = "2s"
        }
      }
    }
  }
}
