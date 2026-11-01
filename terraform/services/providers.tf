terraform {
  required_providers {
    vault = {
      source  = "hashicorp/vault"
      version = "~> 4.0"
    }
    nomad = {
      source  = "hashicorp/nomad"
      version = "~> 2.6.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    uptimekuma = {
      source  = "breml/uptimekuma"
      version = "~> 0.5"
    }
    # NOTE: e-breuninger/netbox provider is added dynamically when
    # configure_netbox=true (see netbox-inventory.tf). The provider validates
    # its connection on init, so it can't be declared here before Netbox is running.
    #
    # NOTE: goauthentik/authentik provider has bugs with invalidation_flow
    # on OAuth2, LDAP, and intermittently on proxy providers.
    # All Authentik config managed via API (null_resource + curl) instead.
    #
    # NOTE: ryanwholey/pihole provider is incompatible with Pi-hole v6.6+
    # (uses legacy PHP API, not the new /api/ REST endpoint)
    # DNS records managed via null_resource + pihole-FTL CLI instead
  }
}

provider "vault" {
  address          = var.vault_address
  token            = var.vault_token
  skip_tls_verify  = true
  skip_child_token = true
}

provider "nomad" {
  address = var.nomad_address
}

# Uptime Kuma speaks Socket.IO, not REST, so the endpoint is the container
# port on nomad01 (the job is pinned there) rather than the Traefik vhost —
# https://status.<dns_postfix>/ sits behind Authentik's forward_single proxy
# provider, which would intercept the handshake.
#
# NO CREDENTIALS ON PURPOSE. Uptime Kuma's local auth is turned off
# (Settings -> Security -> Disable Auth) because Authentik fronts it; see the
# uptime-kuma application in authentik-apps.tf. breml/uptimekuma treats
# username/password as optional and skips the login step when both are absent,
# which is exactly this shape — so there is no credential variable and no
# Vault secret to keep in sync. Supplying only one of the pair is a hard error
# in the provider, so both stay unset.
#
# CAVEAT: this provider dials Uptime Kuma while Terraform *configures* it, and
# Terraform configures a provider whenever a resource of its type exists in the
# configuration — even when every one of them is gated to zero instances. The
# count/for_each gates in uptime-kuma-monitors.tf therefore keep the monitors
# out of the plan but do NOT keep this block from connecting. Layer 2 needs
# Uptime Kuma reachable at this address to plan at all.
provider "uptimekuma" {
  endpoint = "http://${local.nomad01_ip}:3001"
}


