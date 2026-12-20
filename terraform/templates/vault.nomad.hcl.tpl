job "vault" {
  datacenters = ["dc1"]
  # system job — one alloc per Nomad node, automatic placement.
  # Each instance is a Raft peer. No hostname constraint, no count.
  type = "system"

  # Pace the rolling restart so only ONE raft peer is ever replaced at a time.
  # A redeployed Vault starts SEALED (no auto-unseal), and the health check
  # below treats sealed as healthy, so without this stanza Nomad would replace
  # all peers at once and seal the whole cluster. max_parallel=1 plus a
  # min_healthy_time dwell keeps >=2 peers serving while each restarted node is
  # unsealed before the next is touched. Critical during a dns_postfix cutover
  # (leader_tls_servername changes), but correct for every Vault redeploy.
  update {
    max_parallel     = 1
    min_healthy_time  = "25s"
    healthy_deadline  = "3m"
    auto_revert      = false
  }

  group "vault" {
    network {
      mode = "host"
      port "api"     { static = 8200 }
      port "cluster" { static = 8201 }
    }

    # Per-peer Vault data lives on each Nomad VM's local disk at
    # /var/lib/vault-data. Raft replicates between peers; storage layer
    # isn't shared. Prestart ensures the directory exists with permissive
    # mode so the Docker bind-mount writes succeed even if cloud-init
    # didn't run.
    task "ensure-data-dir" {
      driver = "raw_exec"
      lifecycle {
        hook    = "prestart"
        sidecar = false
      }
      config {
        command = "/bin/bash"
        args = [
          "-c",
          "sudo mkdir -p /var/lib/vault-data && sudo chmod 777 /var/lib/vault-data && sudo mkdir -p /var/lib/vault-tls && sudo sh -c \"cat /etc/ssl/certs/ca-certificates.crt > /var/lib/vault-tls/ca-bundle.crt; [ -s /var/lib/vault-tls/root_ca.crt ] && cat /var/lib/vault-tls/root_ca.crt >> /var/lib/vault-tls/ca-bundle.crt; chmod 644 /var/lib/vault-tls/ca-bundle.crt\""
        ]
      }
      resources {
        cpu    = 10
        memory = 16
      }
    }

    task "vault" {
      driver = "docker"

      # Expose the Nomad node's hostname to the task as an env var so
      # consul-template can stamp it into vault.hcl as the raft node_id.
      # Runtime interpolation works in `meta` but NOT in `template.data`,
      # so this is the bridge.
      meta {
        hostname = "$${node.unique.name}"
      }

      env {
        SKIP_CHOWN    = "true"
        VAULT_ADDR    = ${vault_tls_enabled} ? "https://127.0.0.1:8200" : "http://127.0.0.1:8200"
        # SSL_CERT_FILE REPLACES the trust store, it does not extend it. Pointing
        # it at root_ca.crt alone left Vault trusting exactly one certificate and
        # discarding all ~148 public roots baked into the image, so every outbound
        # HTTPS call to a publicly-signed host failed with
        #   tls_post_process_server_certificate:certificate verify failed
        # That broke OIDC login: Vault could not fetch Authentik's discovery
        # document once Traefik started serving Let's Encrypt certs. It was only
        # invisible while Traefik used the internal PKI, where root_ca.crt
        # happened to be the right single anchor.
        #
        # ca-bundle.crt is the host's public roots with the lab root CA appended,
        # built by the ensure-data-dir prestart, so both work.
        SSL_CERT_FILE = "/certs/ca-bundle.crt"
      }

      config {
        image        = "hashicorp/vault:${vault_version}"
        network_mode = "host"
        privileged   = true
        args         = ["server", "-config=/local/vault.hcl"]
        # Bake internal FQDNs into the container's /etc/hosts so OIDC
        # discovery (https://login.<domain>/...) and self-referential
        # callbacks work even when host DNS hasn't switched to the lab resolver.
        extra_hosts = [
          "vault.${dns_postfix}:${internal_vip_ip}",
          "login.${dns_postfix}:${internal_vip_ip}",
          "traefik.${dns_postfix}:${internal_vip_ip}",
        ]
        volumes = [
          # Per-peer Raft data on local disk. Each Nomad VM's path is
          # independent — Raft replicates between peers, no shared
          # storage. Listener cert + root CA both live in
          # /var/lib/vault-tls (pushed by null_resource.install_vault_cert
          # and null_resource.install_vault_root_ca in tls-certificates.tf).
          # Two bind-mounts of the same source preserve the existing /tls
          # and /certs paths in the rendered vault.hcl.
          "/var/lib/vault-data:/data/vault",
          "/var/lib/vault-tls:/certs:ro",
          "/var/lib/vault-tls:/tls:ro",
        ]
      }

      template {
        data = <<EOH
ui = true
disable_mlock = true

storage "raft" {
  path    = "/data/vault"
  node_id = "{{ env "NOMAD_META_hostname" }}"

%{ for ip in nomad_node_ips ~}
  retry_join {
    leader_api_addr = "${vault_tls_enabled ? "https" : "http"}://${ip}:8200"
%{ if vault_tls_enabled ~}
    leader_ca_cert_file       = "/certs/root_ca.crt"
    leader_tls_servername     = "vault.${dns_postfix}"
%{ endif ~}
  }
%{ endfor ~}
}

cluster_name = "proxmox-lab-vault"

listener "tcp" {
  address         = "0.0.0.0:8200"
  cluster_address = "{{ sockaddr "GetPrivateIP" }}:8201"
${vault_tls_enabled ? <<-TLS
  tls_cert_file   = "/tls/cert.pem"
  tls_key_file    = "/tls/key.pem"
  tls_min_version = "tls12"
TLS
: "  tls_disable = true"}
}

${vault_tls_enabled ? <<-TLS
api_addr     = "https://{{ sockaddr "GetPrivateIP" }}:8200"
cluster_addr = "https://{{ sockaddr "GetPrivateIP" }}:8201"
TLS
: <<-NOTLS
api_addr     = "http://{{ sockaddr "GetPrivateIP" }}:8200"
cluster_addr = "http://{{ sockaddr "GetPrivateIP" }}:8201"
NOTLS
}
EOH
        destination = "local/vault.hcl"
      }

      resources {
        cpu    = 200
        memory = 256
      }

      service {
        name     = "vault"
        port     = "api"
        provider = "nomad"

        tags = [
          "traefik.enable=true",
          "traefik.http.routers.vault-http.rule=Host(`vault.${dns_postfix}`) || Host(`vault`) || Host(`ca.${dns_postfix}`) || Host(`ca`)",
          "traefik.http.routers.vault-http.entrypoints=web",
          "traefik.http.routers.vault.rule=Host(`vault.${dns_postfix}`) || Host(`vault`) || Host(`ca.${dns_postfix}`) || Host(`ca`)",
          "traefik.http.routers.vault.entrypoints=websecure",
          "traefik.http.routers.vault.tls=true",
          "traefik.http.services.vault.loadbalancer.server.port=8200",
          "traefik.http.services.vault.loadbalancer.server.scheme=https",
        ]

        # standbyok=true → standby Vaults still report 200, so Traefik
        # keeps them in the pool. Reads are forwarded to the leader by
        # any standby; writes are HTTP-redirected.
        check {
          type            = "http"
          protocol        = ${vault_tls_enabled} ? "https" : "http"
          tls_skip_verify = ${vault_tls_enabled}
          path            = "/v1/sys/health?standbyok=true&perfstandbyok=true&uninitcode=200&sealedcode=200"
          port            = "api"
          interval        = "10s"
          timeout         = "3s"
        }
      }
    }
  }
}
