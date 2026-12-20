job "netbox" {
  datacenters = ["dc1"]
  type        = "service"

  group "netbox" {
    count = 1

    constraint {
      attribute = "$${attr.unique.hostname}"
      value     = "nomad03"
    }

    # Allow extra time for first-run migrations
    update {
      min_healthy_time  = "30s"
      healthy_deadline  = "10m"
      progress_deadline = "15m"
    }

    vault {
      role        = "netbox"
      change_mode = "restart"
    }

    network {
      mode = "host"
      port "http"     { static = 8080 }
      port "postgres" { static = 5433 }
      port "redis"    { static = 6380 }
    }

    # State lives on the cluster_state NAS via CSI/NFS — three datasets:
    # postgres data (16K recordsize), Redis AOF, and the server/worker/
    # housekeeping shared media dir. Root CA cert for OIDC discovery is
    # fetched from Vault PKI by a template stanza in the server task
    # (the only one that needs it).
    volume "pg" {
      type            = "csi"
      source          = "netbox-pg-data"
      access_mode     = "multi-node-multi-writer"
      attachment_mode = "file-system"
    }
    volume "redis" {
      type            = "csi"
      source          = "netbox-redis-data"
      access_mode     = "multi-node-multi-writer"
      attachment_mode = "file-system"
    }
    volume "data" {
      type            = "csi"
      source          = "netbox-data-data"
      access_mode     = "multi-node-multi-writer"
      attachment_mode = "file-system"
    }

    # PostgreSQL — primary database
    task "postgres" {
      driver = "docker"
      user   = "root"

      # Give postgres a full minute to flush WAL on shutdown — same
      # reasoning as the authentik postgres task; default 5s is tight.
      kill_timeout = "60s"

      config {
        image        = "postgres:17"
        network_mode = "host"
      }

      volume_mount {
        volume      = "pg"
        destination = "/var/lib/postgresql/data"
        read_only   = false
      }

      template {
        data = <<EOH
POSTGRES_USER=netbox
POSTGRES_DB=netbox
{{ with secret "secret/data/netbox" }}
POSTGRES_PASSWORD={{ .Data.data.postgres_password }}
{{ end }}
PGDATA=/var/lib/postgresql/data
PGPORT=5433
POSTGRES_INITDB_ARGS=--encoding=UTF8
EOH
        destination = "secrets/postgres.env"
        env         = true
      }

      resources {
        cpu    = 200
        memory = 512
      }

      lifecycle {
        hook    = "prestart"
        sidecar = true
      }
    }

    # Redis — caching and task queue
    task "redis" {
      driver = "docker"

      config {
        image        = "redis:8-alpine"
        network_mode = "host"
        args         = ["--port", "6380", "--appendonly", "yes"]
      }

      volume_mount {
        volume      = "redis"
        destination = "/data"
        read_only   = false
      }

      resources {
        cpu    = 100
        memory = 128
      }

      lifecycle {
        hook    = "prestart"
        sidecar = true
      }
    }

    # Netbox Server — web UI and API
    # Port 8081 conflicts with Traefik dashboard — override NGINX Unit config
    # to use 8082 for static files instead
    task "server" {
      driver = "docker"

      config {
        image        = "netboxcommunity/netbox:v4.7.7"
        network_mode = "host"
        volumes = [
          "local/nginx-unit.json:/etc/unit/nginx-unit.json:ro",
          "local/extra.py:/etc/netbox/config/extra.py:ro",
        ]
      }

      volume_mount {
        volume      = "data"
        destination = "/opt/netbox/netbox/media"
        read_only   = false
      }

      # Root CA cert pulled from Vault at template-render time. Replaces
      # the gluster /srv/gluster/nomad-data/certs:/certs:ro bind-mount.
      # Used by REQUESTS_CA_BUNDLE / SSL_CERT_FILE for OIDC discovery
      # against login.<domain>.
      template {
        data        = <<EOH
{{ with secret "pki/cert/ca" }}{{ .Data.certificate }}{{ end }}
EOH
        destination = "local/certs/root_ca.crt"
        perms       = "0644"
        change_mode = "noop"
      }

      # Custom NGINX Unit config — changes status port from 8081 (Traefik conflict) to 8082
      template {
        data = <<UNITCFG
{"listeners":{"0.0.0.0:8080":{"pass":"routes/main","forwarded":{"client_ip":"X-Forwarded-For","protocol":"X-Forwarded-Proto","source":["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16"]}},"0.0.0.0:8082":{"pass":"routes/status","forwarded":{"client_ip":"X-Forwarded-For","protocol":"X-Forwarded-Proto","source":["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16"]}}},"routes":{"main":[{"match":{"uri":"/static/*"},"action":{"share":"/opt/netbox/netbox$${uri}"}},{"action":{"pass":"applications/netbox"}}],"status":[{"match":{"uri":"/status/*"},"action":{"proxy":"http://unix:/opt/unit/unit.sock"}}]},"applications":{"netbox":{"type":"python 3","path":"/opt/netbox/netbox/","module":"netbox.wsgi","home":"/opt/netbox/venv","processes":{"max":4,"spare":1,"idle_timeout":120}}},"access_log":"/dev/stdout"}
UNITCFG
        destination = "local/nginx-unit.json"
      }

      template {
        data = <<EOH
{{ with secret "secret/data/netbox" }}
DB_PASSWORD={{ .Data.data.postgres_password }}
SECRET_KEY={{ .Data.data.secret_key }}
SUPERUSER_PASSWORD={{ .Data.data.admin_password }}
SUPERUSER_EMAIL={{ .Data.data.admin_email }}
SUPERUSER_API_TOKEN={{ .Data.data.api_token }}
{{ end }}
DB_HOST=127.0.0.1
DB_PORT=5433
DB_USER=netbox
DB_NAME=netbox
REDIS_HOST=127.0.0.1
REDIS_PORT=6380
REDIS_CACHE_HOST=127.0.0.1
REDIS_CACHE_PORT=6380
ALLOWED_HOSTS=*
CSRF_TRUSTED_ORIGINS=https://netbox.${dns_postfix}
SUPERUSER_NAME=admin
REMOTE_AUTH_ENABLED=True
REMOTE_AUTH_BACKEND=social_core.backends.open_id_connect.OpenIdConnectAuth
# Trust internal CA for OIDC discovery
%{ if acme_enabled ~}
# No CA override under ACME. REQUESTS_CA_BUNDLE and SSL_CERT_FILE REPLACE the
# trust store rather than extending it, so pinning them at root_ca.crt leaves
# this container trusting one certificate and discarding its stock public roots.
# Harmless while Traefik used internal PKI (root_ca.crt was then the correct
# single anchor); fatal once Traefik serves ACME certs, as every outbound call
# to a lab endpoint fails with
#   certificate verify failed: unable to get local issuer certificate
# Seen as a 500 from unifi-dns /api/auth/login and as a rejected Vault OIDC
# config. Under ACME the lab's endpoints are publicly signed, so the image's own
# bundle is the correct one.
%{ else ~}
# Internal PKI mode: lab endpoints are signed by the lab root, which no stock
# bundle contains, so the override is required.
REQUESTS_CA_BUNDLE=/local/certs/root_ca.crt
SSL_CERT_FILE=/local/certs/root_ca.crt
%{ endif ~}
EOH
        destination = "secrets/netbox.env"
        env         = true
      }

      # OIDC SSO configuration — reads from separate Vault path (not managed by Terraform)
      template {
        data = <<SSOCFG
{{ with secret "secret/data/netbox" }}
# API token peppers required for Netbox v4.5+ v2 tokens
API_TOKEN_PEPPERS = {1: "{{ .Data.data.secret_key }}"}
{{ end }}

{{ with secret "secret/data/netbox-oidc" }}
SOCIAL_AUTH_OIDC_OIDC_ENDPOINT = "{{ .Data.data.oidc_endpoint }}"
SOCIAL_AUTH_OIDC_KEY = "{{ .Data.data.oidc_client_id }}"
SOCIAL_AUTH_OIDC_SECRET = "{{ .Data.data.oidc_client_secret }}"
{{ end }}

# Request the groups claim from Authentik (its default scopes omit it) and
# persist it onto the social-auth record so the login signal below can read it.
# The Authentik "groups" scope mapping (authentik-apps.tf) emits the user's AD
# group names under the "groups" claim.
SOCIAL_AUTH_OIDC_SCOPE = ["openid", "profile", "email", "groups"]
SOCIAL_AUTH_OIDC_USERNAME_KEY = "preferred_username"
SOCIAL_AUTH_OIDC_EXTRA_DATA = [("groups", "groups")]

# Auto-create SSO users
REMOTE_AUTH_AUTO_CREATE_USER = True
REMOTE_AUTH_DEFAULT_GROUPS = []
REMOTE_AUTH_DEFAULT_PERMISSIONS = {}
# Role separation is driven by the "groups" claim, NOT the blanket
# REMOTE_AUTH_STAFF_SUPERUSERS flag — for the social-auth OIDC backend that flag
# would make EVERY SSO user a superuser. Leave it off and assign roles in the
# login signal below: admins -> superuser, everyone else -> read-only.
REMOTE_AUTH_STAFF_SUPERUSERS = False

# AD groups that receive NetBox admin (staff+superuser). Rendered from
# var.sso_admin_groups. The Authentik application binding already restricts
# NetBox to the admin + user groups, so a non-admin here is a Lab-User.
NETBOX_SSO_ADMIN_GROUPS = ${sso_admin_groups_py}
NETBOX_SSO_READONLY_GROUP = "SSO Read-Only"

# NB: import Django MODELS lazily inside the functions below. Importing them at
# module (settings-load) time raises AppRegistryNotReady and crash-loops NetBox.
# Only the signal/dispatch imports are safe at this top level.
from django.contrib.auth.signals import user_logged_in
from django.dispatch import receiver

def _ensure_readonly_objperm(group):
    # NetBox gates object visibility through its own ObjectPermission model, not
    # Django's default perms — a user with no ObjectPermission sees nothing. Give
    # the read-only group a single "view" action across every content type.
    # Fully defensive: any failure here degrades a Lab-User to "no permissions"
    # (empty but functional NetBox) rather than 500-ing their login.
    try:
        from django.contrib.contenttypes.models import ContentType
        from users.models import ObjectPermission
        op, created = ObjectPermission.objects.get_or_create(
            name="SSO Read-Only (view all)",
            defaults={"actions": ["view"], "enabled": True},
        )
        if created or op.object_types.count() == 0:
            op.object_types.set(ContentType.objects.all())
        op.groups.add(group)
    except Exception:
        pass

@receiver(user_logged_in)
def _apply_sso_roles(sender, request, user, **kwargs):
    # Only act on OIDC logins (/oauth/...); never touch local accounts such as
    # the bootstrap "admin" superuser.
    if not request.path.startswith("/oauth/"):
        return
    try:
        groups = set(user.social_auth.get(provider="oidc").extra_data.get("groups") or [])
    except Exception:
        groups = set()
    if groups & set(NETBOX_SSO_ADMIN_GROUPS):
        # NetBox 4.5's custom User model derives is_staff from is_superuser /
        # group membership, so is_superuser alone grants full admin UI access.
        if not user.is_superuser:
            user.is_superuser = True
            user.save(update_fields=["is_superuser"])
    else:
        if user.is_superuser:
            user.is_superuser = False
            user.save(update_fields=["is_superuser"])
        # Best-effort read-only grant. Use NetBox's Group model via the relation
        # (NetBox 4.x moved User/Group out of django.contrib.auth; user.groups
        # expects THAT class — mixing them raises "'Group' instance expected").
        # Wrapped so a model-API change degrades a user to "no perms" (safe/empty)
        # rather than 500-ing the SSO login.
        try:
            Group = user.groups.model
            ro, _ = Group.objects.get_or_create(name=NETBOX_SSO_READONLY_GROUP)
            _ensure_readonly_objperm(ro)
            user.groups.add(ro)
        except Exception:
            pass

# Display on login page
SOCIAL_AUTH_BACKEND_ATTRS = {
    "oidc": ("Sign in with Authentik", "login"),
}
SSOCFG
        destination = "local/extra.py"
      }

      resources {
        cpu    = 500
        memory = 1024
      }

      service {
        name     = "netbox"
        port     = "http"
        provider = "nomad"

        tags = [
          "traefik.enable=true",
          "traefik.http.routers.netbox.rule=Host(`netbox.${dns_postfix}`) || Host(`netbox`)",
          "traefik.http.routers.netbox.entrypoints=websecure",
          "traefik.http.routers.netbox.tls=true",
          "traefik.http.services.netbox.loadbalancer.server.port=8080",
        ]

        check {
          type     = "http"
          path     = "/login/"
          port     = "http"
          interval = "30s"
          timeout  = "5s"
        }
      }
    }

    # Netbox Worker — background task processing
    # Waits for server health check before starting (migrations must complete first)
    task "worker" {
      driver = "docker"

      config {
        image        = "netboxcommunity/netbox:v4.7.7"
        network_mode = "host"
        entrypoint   = ["/usr/bin/bash", "-c"]
        args         = ["echo 'Waiting for Netbox server...'; while ! curl -sf http://127.0.0.1:8080/login/ >/dev/null 2>&1; do sleep 5; done; echo 'Server ready, starting worker'; /opt/netbox/venv/bin/python /opt/netbox/netbox/manage.py rqworker"]
      }

      volume_mount {
        volume      = "data"
        destination = "/opt/netbox/netbox/media"
        read_only   = false
      }

      template {
        data = <<EOH
{{ with secret "secret/data/netbox" }}
DB_PASSWORD={{ .Data.data.postgres_password }}
SECRET_KEY={{ .Data.data.secret_key }}
{{ end }}
DB_HOST=127.0.0.1
DB_PORT=5433
DB_USER=netbox
DB_NAME=netbox
REDIS_HOST=127.0.0.1
REDIS_PORT=6380
REDIS_CACHE_HOST=127.0.0.1
REDIS_CACHE_PORT=6380
EOH
        destination = "secrets/netbox.env"
        env         = true
      }

      resources {
        cpu    = 200
        memory = 512
      }
    }

    # Netbox Housekeeping — periodic cleanup (runs every hour in a loop)
    # Waits for server health check before starting (migrations must complete first)
    task "housekeeping" {
      driver = "docker"

      config {
        image        = "netboxcommunity/netbox:v4.7.7"
        network_mode = "host"
        entrypoint   = ["/usr/bin/bash", "-c"]
        args         = ["echo 'Waiting for Netbox server...'; while ! curl -sf http://127.0.0.1:8080/login/ >/dev/null 2>&1; do sleep 5; done; echo 'Server ready, starting housekeeping'; while true; do /opt/netbox/venv/bin/python /opt/netbox/netbox/manage.py housekeeping; sleep 3600; done"]
      }

      volume_mount {
        volume      = "data"
        destination = "/opt/netbox/netbox/media"
        read_only   = false
      }

      template {
        data = <<EOH
{{ with secret "secret/data/netbox" }}
DB_PASSWORD={{ .Data.data.postgres_password }}
SECRET_KEY={{ .Data.data.secret_key }}
{{ end }}
DB_HOST=127.0.0.1
DB_PORT=5433
DB_USER=netbox
DB_NAME=netbox
REDIS_HOST=127.0.0.1
REDIS_PORT=6380
REDIS_CACHE_HOST=127.0.0.1
REDIS_CACHE_PORT=6380
EOH
        destination = "secrets/netbox.env"
        env         = true
      }

      resources {
        cpu    = 100
        memory = 256
      }
    }
  }
}
