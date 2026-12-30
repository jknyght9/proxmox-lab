# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working
with code in this repository.

**This repository is site-agnostic — it deploys to any Proxmox environment.**
It must contain **NO site-specific values**: real domains, IP addresses,
hostnames, credentials, or credential paths. All local/site configuration
lives in a **separate overlay directory OUTSIDE this repo** — see
[`docs/getting-started/local-overlay.md`](../docs/getting-started/local-overlay.md)
for the required structure. Never commit site-specific values into tracked
files; they belong in the overlay, in gitignored config (`bootstrap.yml`,
`terraform.tfvars`, `crypto/`, `cluster-info.json`), or in Vault. Example
values in THIS file (`mylab.lan`, IPs like `10.1.50.x`) are placeholders.

**Operator-local context:** your overlay's location and site details live in
`CLAUDE.local.md` (gitignored, per-operator — copy it from
`CLAUDE.local.md.example`). Read that file, and the overlay's own `CLAUDE.md`,
before making any decision that depends on site-specific values.

**Where to SAVE site-specific information (write rule):** when you discover, are
given, or generate anything site-specific — real IPs, hostnames, domains,
credential paths, topology, or per-site decisions — **record it OUTSIDE this
repo**, never in a tracked file:
- a short pointer/summary in **`CLAUDE.local.md`** (gitignored), and
- the substance in the **overlay directory** — its `CLAUDE.md` (topology/context),
  `memory/` (cross-session facts), or `project-updates/` (dated work logs).
- real values for config go in the overlay's gitignored `bootstrap.yml` /
  `*.tfvars`, or in **Vault** — not in the repo.

If a tracked file must reference a site value, add a **variable or placeholder**
here and keep the real value in the overlay. Auto-memory for this repo also lives
in the overlay (path recorded in `CLAUDE.local.md`), not in the repo tree.

## Project Overview

Proxmox Lab is an Infrastructure-as-Code project for building a self-hosted home lab on Proxmox VE (>=7.x). It uses **Packer** for golden image creation and **Terraform** for infrastructure provisioning. The stack includes HashiCorp Nomad for container orchestration, Pi-hole for DNS, and Vault PKI for internal certificate authority.

## Common Commands

### Initial Setup
```bash
# 1. Copy and edit bootstrap.yml (Proxmox IP, password, network, DNS)
cp bootstrap.yml.example bootstrap.yml
$EDITOR bootstrap.yml

# 2. Run the interactive menu
./setup.sh

# 3. Select option 1 — reads bootstrap.yml, discovers the cluster,
#    creates API credentials, generates terraform.tfvars +
#    packer.auto.pkrvars.hcl, and deploys the full stack.
```

### Setup Menu Options
```
 1) Deploy all services           - Full deploy: Nomad, Vault, DNS, Traefik, Authentik
```

**HA is not a menu option.** Both keepalived VIPs are part of the normal deploy,
driven entirely by `bootstrap.yml`:

| bootstrap.yml block | What it brings up | Wired by |
|---|---|---|
| `ha_dns_*` | Pi-hole VIP | `terraform/main.tf:137` -> `lxc-pihole` |
| `ha_traefik_*` | Traefik VIP on the Nomad VMs | `terraform/main.tf:45` -> `vm-nomad` |

`lib/bootstrap.sh` emits the matching tfvars, so option 1 configures both. To
change HA after a deploy, edit `bootstrap.yml` and re-run option 1 (or take the
`*) Apply configuration changes` path the menu offers when it detects a diff).

The old `2) Enable HA` option was removed: it re-implemented the same tfvars
emission `lib/bootstrap.sh` already performs from the same keys — two copies of
one rule, free to drift.

### Optional Services
```
 3) Kasm Workspaces               - Remote desktop platform
 4) Active Directory              - Samba AD DCs + SAMADCON console + SSP password portal (all three)
 5) Uptime Kuma                   - Service health monitoring
 6) Netbox                        - Inventory management (DCIM/IPAM)
 8) Tailscale subnet routers      - Reach lab IPs from the tailnet
```

### Management
```
 9)  Rollback services (Layer 2)     - Destroy Nomad jobs, Vault config, secrets, DNS records
 10) Rollback infrastructure (L1+L2) - Destroy all VMs/LXCs (wipes GlusterFS data)
 11) Purge entire deployment         - Emergency reset via SSH (bypasses Terraform)
```

### Developer Menu (--dev flag)
```bash
./setup.sh --dev
```
```
 d1) Rebuild base Ubuntu template - 24.04 LTS cloud image (parent of all clones)
 d2) Rebuild service templates    - Docker + Nomad (clones from base)
 d3) Reset Proxmox user/token/role - Purge and recreate hashicorp@pam
 d4) Deploy infrastructure        - Full Layer 1 (Nomad, Vault, DNS)
 d5) Deploy services              - Full Layer 2 (Traefik, Authentik, secrets)
 d6) Deploy Nomad cluster only    - Targeted Layer 1
 d7) Deploy DNS only              - Targeted Layer 1
 d8) Deploy Vault only            - Targeted Layer 1 + init/unseal
 d9) Deploy Traefik only          - Targeted Layer 2
d10) Deploy Authentik only        - Targeted Layer 2 (two-phase)
d11) Rebuild DNS records          - Targeted Layer 2
d22) Rebuild ALL base templates   - 99xx, forced, at the PINNED versions
d23) Rebuild one base template    - prompts for ubuntu | debian | fedora
d24) Bootstrap only               - keys, API token, tfvars/pkrvars; no deploy
d25) Build ALL base templates at the LATEST published versions (asks upstream;
     builds into free slots below the pins — the pinned bases are untouched)
d26) Build one base template at its LATEST version
d27) Retire trial base templates  - destroys a 99xx TRIAL slot; refuses the pins
```

**Note:** To change network/HA/DNS settings, edit `bootstrap.yml` and re-run option 1
(no separate "configure networking" dev option — bootstrap.yml is the single source of truth).

### Docker Compose Services
```bash
# Serve documentation locally (port 8000)
docker compose up mkdocs

# Run Packer commands in container
docker compose run packer <command>

# Run Terraform commands in container
docker compose run terraform <command>
```

### Packer (from project root)
```bash
docker compose run packer init .
docker compose run packer validate .
docker compose run packer build -only='base-ubuntu.*' .   # Base Ubuntu cloud image (VMID 9999)
docker compose run packer build -only='ubuntu-docker.*' .  # Docker template (VMID 9801)
docker compose run packer build -only='ubuntu-nomad.*' .   # Nomad template (VMID 9802)
```

### Terraform (from project root)
```bash
docker compose run terraform init
docker compose run terraform plan
docker compose run terraform apply
docker compose run terraform destroy
```

### Nomad (from project root)
```bash
docker compose run --rm nomad job status              # List all jobs
docker compose run --rm nomad job run -                          # Deploy a rendered jobspec from stdin (templates live under terraform/services/templates/)
docker compose run --rm nomad job stop -purge vault   # Stop and purge job
docker compose run --rm nomad alloc logs -job vault   # View job logs
docker compose run --rm nomad service list            # List registered services
```

**Note:** Update `NOMAD_ADDR` in `compose.yml` if your nomad01 IP differs from `10.1.50.114`.

## Architecture

### Directory Structure
- `packer/` - VM template definitions (golden images)
- `terraform/` - Infrastructure modules
- `nomad/` - Nomad job definitions (Traefik, future services)
- `crypto/` - SSH keys and Vault credentials (git-ignored, generated by setup.sh)
  - `labenterpriseadmin` / `.pub` - Proxmox node administration only
  - `labadmin` / `.pub` - VM/container administration only
- `docs/` - MkDocs documentation
- `proxmox/` - Proxmox host setup helpers

### Terraform Modules (terraform/)
Modules called from `main.tf`:
- **vm-nomad/** - 3-node HashiCorp Nomad cluster with GlusterFS (nomad01-03)
- **vm-kasm/** - Kasm Workspaces remote desktop platform
- **lxc-pihole/** - Pi-hole v6 DNS + Unbound (DNS-over-TLS) with Gravity Sync
- **services/** - Layer 2 (Nomad jobs, Vault config, Authentik, Netbox, etc.)

### Packer Templates (packer/)
- **build_base_ubuntu.pkr.hcl** - Base Ubuntu 24.04 cloud image template (VMID 9999) — downloads cloud image, imports via qm, converts to template
- **build_docker.pkr.hcl** - Docker template: clones the Ubuntu base + Docker + GlusterFS + acme.sh (VMID 9801)
- **build_nomad.pkr.hcl** - Nomad template: clones the Ubuntu base + Nomad + Consul (VMID 9802)
- **sources_linux_docker.pkr.hcl** - Docker VM source configuration
- **sources_linux_nomad.pkr.hcl** - Nomad VM source configuration
- **dev/** - Development templates (Windows, Kasm)
- **archive/** - Archived/deprecated templates

### Nomad Job Templates (terraform/services/templates/)
Rendered by `nomad_job` resources in `terraform/services/nomad-jobs.tf`:

- **traefik.nomad.hcl.tpl** — Traefik reverse proxy/load balancer
- **authentik.nomad.hcl.tpl** — Authentik identity provider (SSO, OIDC, SAML, LDAP)
- **authentik-ldap-outpost.nomad.hcl.tpl** — Authentik LDAP outpost (Kasm credential passthrough)
- **samba-ad.nomad.hcl.tpl** — Samba AD Domain Controllers (DC01 on nomad01, DC02 on nomad02)
- **samadcon.nomad.hcl.tpl** — Samba AD console: users, groups, GPO editor. Replaced LAM
  2026-12-17. Per-admin Kerberos, no service account, so no Vault role. The only
  job here on Nomad bridge networking (the image hardcodes 8000/8080/8443).
- **ssp.nomad.hcl.tpl** — LTB Self-Service-Password (AD change-only portal). Vault
  role `ssp` reads a dedicated read-only bind account + keyphrase. Hardened
  (rate-limit on X-Forwarded-For, InternalCaptcha, persistent audit log, Traefik
  security headers). Intentionally NO authentik@file middleware — users reset
  passwords while logged out. Gated on `deploy_ssp`.
- **uptime-kuma.nomad.hcl.tpl** — Uptime Kuma service health monitoring (port 3001)
- **netbox.nomad.hcl.tpl** — Netbox DCIM/IPAM (postgres + redis + server + worker + housekeeping)
- **docs.nomad.hcl.tpl** — MkDocs documentation site
- **backup.nomad.hcl.tpl** — Periodic backup job for NFS/SMB storage (credentials from Vault)
- **tailscale.nomad.hcl.tpl** — Tailscale subnet router (system job, all Nomad nodes)

Layer 1 (`terraform/templates/`):
- **vault.nomad.hcl.tpl** — HashiCorp Vault (deployed before services so it can issue PKI certs)

### Network Architecture
Networks are user-configured during setup (stored in `cluster-info.json`):
- **vmbr0 (external)**: User-defined CIDR — Nomad VMs, DNS servers, Kasm

### DNS Architecture (Pi-hole v6 + Unbound)
DNS resolution chain: `Client → Pi-hole (ad blocking) → Unbound (DNS-over-TLS) → Cloudflare/Quad9`

**Pi-hole v6 Configuration:**
- Config file: `/etc/pihole/pihole.toml`
- Local DNS records: `dns.hosts` array in TOML config
- Uses FTL (Faster Than Light) DNS engine

Main DNS cluster (one node per Proxmox cluster node):
- Hostnames: dns-01, dns-02, dns-03, etc.
- Primary node runs Gravity Sync source
- Secondary nodes sync from primary

**High Availability with keepalived (Optional):**
- Uses VRRP to provide a Virtual IP (VIP) that fails over between Pi-hole nodes
- Clients configure only the VIP as their DNS server
- Automatic failover when primary node's Pi-hole fails health check
- Requires privileged LXC containers (for NET_ADMIN capability)

**HA IP Allocation Scheme** (when enabled):
```
.1  - Gateway (router)
.2  - Reserved
.3  - keepalived VIP (DNS failover endpoint)
.4  - dns-01
.5  - dns-02
.6  - dns-03
.7  - (available)
.8+ - Other services
```

**HA Configuration** (in `terraform.tfvars`):
```hcl
enable_dns_ha_vip      = true
dns_ha_vip_address     = "10.1.50.3/24"
dns_ha_vrrp_router_id  = 51
dns_ha_vrrp_password   = "secure-pass"
```

**Verification**:
```bash
# Check VIP is bound on master node
ip addr show eth0 | grep VIP_ADDRESS

# Test failover by stopping Pi-hole on master
systemctl stop pihole-FTL

# Verify DNS still responds
dig @VIP_ADDRESS google.com

# Check keepalived status
journalctl -u keepalived -f
```

### Nomad Cluster Architecture
3-node cluster where each node is both server and client:
- **GlusterFS**: Replicated volume at `/srv/gluster/nomad-data` for shared state
- **Server discovery**: DNS-based via `retry_join` with FQDNs
- **Datacenter**: `dc1`, Region: `global`

#### GlusterFS mount sequencing (fix/gluster-mount-race)
The gluster volume is mounted **before** `docker.service` and `nomad.service`
start on every boot, via:

- fstab options `_netdev,nofail,x-systemd.requires=glusterd.service,x-systemd.after=glusterd.service`
  turn the fstab line into a systemd mount unit ordered after `glusterd`.
- Systemd drop-ins at `/etc/systemd/system/docker.service.d/wait-gluster.conf`
  and `/etc/systemd/system/nomad.service.d/wait-gluster.conf` declare
  `RequiresMountsFor=/srv/gluster/nomad-data` — Docker and Nomad cannot
  enter `active` until the mount is up.
- Sentinel file `/srv/gluster/nomad-data/.mount-sentinel` (contents `v1`)
  is created once the volume is confirmed mounted by the Nomad VM
  cloud-init (`terraform/vm-nomad/cloudinit/nomad-user-data.tmpl`).

Every Nomad job that bind-mounts a path under `/srv/gluster/nomad-data`
includes a `wait-for-gluster` prestart task (`raw_exec`, `sidecar = false`)
that runs `mountpoint -q /srv/gluster/nomad-data && test -f
/srv/gluster/nomad-data/.mount-sentinel`. If the mount is missing or the
sentinel is absent, the alloc fails fast instead of binding to an empty
pre-mount local directory.

**When adding a new Nomad job that bind-mounts from the gluster volume**,
copy the `wait-for-gluster` task from an existing job template (e.g.
`terraform/services/templates/netbox.nomad.hcl.tpl`) into the same task group. The guard depends
on `plugin "raw_exec"` being enabled in `/etc/nomad.d/nomad.hcl`, which
the cloud-init template and `fixGlusterMountOrdering` already provide.

## Configuration Files

### Bootstrap Configuration (user-provided)
```bash
cp bootstrap.yml.example bootstrap.yml
# Edit: Proxmox IP, root password, network CIDR/gateway, DNS suffix
```
`bootstrap.yml` is the **single source of truth** for initial setup. Running option 1
auto-discovers the cluster and generates all downstream config.

### Auto-Generated (by bootstrap)
- `terraform/terraform.tfvars` - All Terraform variables (bpg/proxmox provider, network, storage, DNS)
- `packer/packer.auto.pkrvars.hcl` - All Packer variables (API creds, storage, network bridge)
- `cluster-info.json` - Cluster topology, network config, storage settings
- `crypto/proxmox-credentials.json` - Proxmox API token (hashicorp@pam)

### Runtime State (generated during deploy)
- `hosts.json` - Deployed host IPs for DNS record generation
- `crypto/vault-credentials.json` - Vault unseal key, root token, and Nomad integration token
- `crypto/service-passwords.json` - The two Packer build passwords only
  (`packer_root_password`, `template_password`), emitted into
  `packer.auto.pkrvars.hcl`. They live outside Vault because the templates
  are built before Vault exists. **Every other service credential is owned by
  `terraform/services/vault-secrets.tf` and lives in Vault KV** — do not add a
  second copy here, it diverges silently and hands the operator a dead password.

### SSH Keys (generated by option 1)
- `crypto/labenterpriseadmin` / `.pub` - Proxmox node administration only
- `crypto/labadmin` / `.pub` - VM/container administration (injected via cloud-init)

### Bootstrap DNS
The `bootstrap_dns` variable specifies which DNS server containers use during initial provisioning (package installation) before internal Pi-hole DNS is ready.

**Why it matters**: Some networks block external DNS servers (1.1.1.1, 8.8.8.8, 9.9.9.9) and only allow DNS queries through the gateway. Without proper bootstrap DNS, container provisioning fails during `apt-get update`.

**Configuration**:
- Auto-populated from the network gateway in `bootstrap.yml`
- Written to `terraform/terraform.tfvars` as `bootstrap_dns`
- After provisioning completes, containers switch to internal Pi-hole DNS

## Dependencies

- **Local**: Docker, Docker Compose, sshpass, jq, yq (mikefarah/yq — Go version)
- **Terraform Provider**: bpg/proxmox
- **Packer Plugin**: hashicorp/proxmox >=1.1.2
- **Base template**: Ubuntu Server 24.04 (VM ID 9999 in Proxmox)

## VMID Assignments

| Range | Purpose |
|-------|---------|
| 905-907 | Nomad cluster (nomad01-03) |
| 910-912 | Main DNS cluster (dns-01, dns-02, dns-03) |
| 930 | Kasm Workspaces |
| 935 | Build runner (Forgejo Actions, `deploy_builder`) |
| 9701 | Workstation templates (97xx band — win10gold) |
| 9801 | Docker server template (Packer, clones the Ubuntu base) |
| 9802 | Nomad server template (Packer, clones the Ubuntu base) |
| 9900-9996 | Trial builds of the newest upstream release, allocated downward from 9996 by `d25`/`d26` (9996 ubuntu, 9995 fedora, 9994 debian, then 9993/9992/9991, ...) |
| 9997 | `debian-<ver>-base` — PINNED (Packer, manual build only — not used by deployAll) |
| 9998 | `fedora-<ver>-base` — PINNED (Packer, manual build only — not used by deployAll) |
| 9999 | `ubuntu-<ver>-base` — PINNED (Packer, parent of the 98xx server templates) |

**Base template naming and notes.** A 99xx template is named
`<distro>-<version>-base` — no datestamp, so the name is stable across
rebuilds. Provenance goes in the VM's **notes** instead, written by the build
before `qm template`:

| field | source |
|---|---|
| Distro, Version | `var.<distro>_version` (cannot be read from the image without mounting it, which is not portable across storage backends) |
| Image build | the publisher's own build id: Ubuntu's `build-info.txt` serial, Debian's per-image `.json` sidecar (`info.version`), Fedora's compose id from the filename |
| Image released | derived from that build id (Ubuntu/Debian), or `Last-Modified` from `dl.fedoraproject.org` |
| Built | build timestamp |
| Source | the exact image URL used |
| SHA256 | `sha256sum` of the downloaded image |

**Do not read the release date from the image's `Last-Modified` header.** Only
`cloud-images.ubuntu.com` serves its image directly. `cloud.debian.org/...latest/`
and `download.fedoraproject.org` are mirrors and a redirector, and both report
their own sync time — that stamped our build date (2026-12-11) on a Debian image
published 2026-12-09 and a Fedora image published 2026-04-22. Each build now
probes the publisher's own metadata instead, and records `unknown` rather than a
plausible wrong date.

So `qm config <vmid>` identifies a template completely. Reading it needs no
clone — a clone boots to a serial-console login and tells you nothing, because
`vga: serial0` means there is no scrollback to replay.

To identify a template built before this stamping existed, map its base
snapshot read-only rather than cloning:

```bash
rbd map <pool>/base-<vmid>-disk-0@__base__ --read-only   # then mount ro and read /etc/os-release
```

Fedora Cloud puts its root on a **btrfs** subvolume (p1 BIOS boot, p2 ESP,
p3 ext4 /boot, p4 btrfs), so mounting p1 finds nothing.

**VMID bands.** `9xxx` is templates. Within it: `99xx` base cloud images (the
parents of everything else), `98xx` server templates, `97xx` workstation
templates.

Inside `99xx` the three PINNED bases sit at the top (9997-9999) and never move,
because the 98xx server templates clone from `VMID_BASE_UBUNTU`. A build of the
newest upstream release is allocated below them, so trying a new release never
destroys the baseline a deploy depends on — the two coexist and you can clone
either.

The band is laid out in **generations** of one slot per distro, each distro
always in the same column, ordered so **ascending VMID reads alphabetically**
(PVE's default sort):

```
gen 0   9999 ubuntu-<pin>    9998 fedora-<pin>    9997 debian-<pin>
gen 1   9996 ubuntu-<new>    9995 fedora-<new>    9994 debian-<new>
gen 2   9993 ubuntu-...      9992 fedora-...      9991 debian-...
```

Generation 0 IS `VMID_BASE_{UBUNTU,FEDORA,DEBIAN}`, so the pins are the same
formula; `_allocateLatestVmid` never hands out generation 0. Rank comes from
`BASE_BUILDS` sorted in reverse, so the column order follows that list rather
than a hardcoded table.

Repeating `d25` for the same distro REUSES that distro's column (it matches
`<distro>-*-base` there), rather than walking a VMID further down the band each
time.

**Retiring a trial** is `d27` / `retireBaseTrial [distro ...]`. It destroys only
generation 1+ slots, refuses the pinned VMIDs outright, and refuses any template
that is the parent of a linked clone. That dependant check reads the config tree
for `base-<vmid>-disk` references rather than `rbd children`, so it works on any
storage backend, not only Ceph. Do not free a trial slot with a hand-run
`qm destroy`: it skips both guards and leaves no record. It falls to the next generation only if its column is taken by something
that is not one of its own templates. Promotion is a two-step you do on
purpose: commit the new pin, then rebuild the pinned slot with `d22`/`d23`. `90xx` is NOT this project's — operator-owned images live there and
must be left alone. The bands are declared in `lib/constants.sh`; the Terraform
modules take theirs as `var.template_vmid` and Packer reads
`var.base_ubuntu_vmid`, so a band can move without editing clone blocks.

Note the purge removes only the `98xx` server templates. Base images in `99xx`
survive by design, which also means re-running option 1 never refreshes them —
`deployAll` builds a base only when its VMID is absent. **`--dev -> d22`** (all)
or **`d23`** (one) force a rebuild of a PINNED slot at the version in
`packer/variables.pkr.hcl`; **`d25`**/**`d26`** ask each publisher what is
current and build that into a slot below the pins, overriding the pinned
version/URL for one run and printing the pin lines to commit. Those four are
the only way a base moves forward. `d25` skips a distro whose latest already
equals its pin, so running it periodically is cheap and idempotent.

Discovery sources, one per distro, never a directory-listing guess at which
release is newest (`lib/proxmox/latestImages.sh`): Ubuntu's
`meta-release-lts` feed filtered to `Supported: 1`, Debian's
`dists/stable/Release`, and the highest numbered directory under Fedora's
`releases/` (Fedora has no LTS and no stable pointer).

Rebuilding a base is safe with guests running — they are full clones, not
linked. But it does not update them: a refreshed base only affects guests
created afterwards, and the Nomad VMs deliberately do not self-patch (see the
needrestart block in `vm-nomad/cloudinit`), so refresh-then-redeploy is their
patching path. After an Ubuntu rebuild, also rebuild the 98xx server templates
(`d2`) or they keep cloning the old base.

## Cloud-init Templates

Located in module directories (e.g., `terraform/vm-nomad/cloudinit/`). Templates use HCL variables for hostname, DNS, TLS SANs, and service-specific configuration.

## Nomad Jobs Architecture

### Job Constraints
Nomad service jobs (Vault, Authentik) are **pinned to nomad01** using constraints:
```hcl
constraint {
  attribute = "${attr.unique.hostname}"
  value     = "nomad01"
}
```
This ensures:
- Consistent DNS (service DNS points to nomad01 or VIP)
- TLS cert issuance is simple (wildcard cert at deploy time)
- No cross-node routing complexity for stateful services

### Traefik Configuration
- **Type**: `system` job (runs on all Nomad nodes for HA) or `service` (single instance if HA disabled)
- **Nomad Provider**: Discovers services via `http://127.0.0.1:4646`
- **TLS Certs**: Wildcard cert (`*.<domain>`) issued directly from Vault PKI at deploy time (no ACME — Vault 1.21.x has a nonce bug). Re-run option 4 to reissue (1-year TTL).
- **Cert Location**: `/srv/gluster/nomad-data/traefik/tls/cert.pem` + `key.pem`, configured as default cert via `tls.yml` in the file provider
- **No certResolver tags**: All Nomad jobs use `tls=true` only; the default wildcard cert handles everything
- **Host Matching**: Routers accept both FQDN and short name: `Host(\`vault.mylab.lan\`) || Host(\`vault\`)`

### Traefik High Availability (keepalived VIP)
Optional HA configuration for Traefik using keepalived VRRP:
```
┌──────────────────────────────────────────────────────────────┐
│  Clients → VIP (10.1.50.100) → Traefik (active) → Services  │
│                                                              │
│  ┌──────────┐    ┌──────────┐    ┌──────────┐               │
│  │ nomad01  │    │ nomad02  │    │ nomad03  │               │
│  │ Traefik  │    │ Traefik  │    │ Traefik  │               │
│  │ MASTER   │    │ BACKUP   │    │ BACKUP   │               │
│  │ VIP ●    │    │          │    │          │               │
│  │ pri=101  │    │ pri=100  │    │ pri=99   │               │
│  └──────────┘    └──────────┘    └──────────┘               │
│                                                              │
│  On failover: VIP moves to highest-priority healthy node    │
└──────────────────────────────────────────────────────────────┘
```

**How it works:**
- Keepalived runs on each Nomad VM
- Traefik runs as a system job on all nodes
- Health check script monitors Traefik's `/ping` endpoint
- VIP floats to the highest-priority node with healthy Traefik
- DNS points to VIP instead of individual nodes

**Configuration** (set via setup.sh networking, stored in `terraform.tfvars`):
```hcl
nomad_traefik_ha_enabled        = true
nomad_traefik_ha_vip            = "10.1.50.100/24"
nomad_traefik_ha_vrrp_router_id = 53
nomad_traefik_ha_vrrp_password  = "secure-pass"
```

**How it's deployed:**
1. **Packer** - Installs keepalived in nomad-template image
2. **Terraform/cloud-init** - Configures keepalived with VIP/VRRP settings
3. **Traefik deployment** (option 4) - Starts keepalived after Traefik is running

**Verification**:
```bash
# Check VIP is bound on master node
ssh labadmin@nomad01 "ip addr show eth0 | grep 10.1.50.100"

# Check keepalived status
ssh labadmin@nomad01 "systemctl status keepalived"

# Test failover by stopping Traefik on master
ssh labadmin@nomad01 "docker stop \$(docker ps -q --filter ancestor=traefik)"

# Verify VIP moved to backup
ssh labadmin@nomad02 "ip addr show eth0 | grep 10.1.50.100"

# Verify services still work via VIP
curl -v http://10.1.50.100/
```

### Vault Configuration
- **Privileged Mode**: Required for GlusterFS volume writes (`privileged = true`)
- **Storage**: Direct Docker bind mount `/srv/gluster/nomad-data/vault:/data/vault`
- **Disable mlock**: Set `disable_mlock = true` in config (IPC_LOCK capability not allowed in Nomad Docker driver)
- **TLS Listener**: Vault serves HTTPS using a cert issued by its own PKI. Two-phase bootstrap: first deploy uses `tls_disable=true`, then `initVault.sh` issues a listener cert via the Vault Terraform PKI resources and Vault redeploys with HCL2 variable `vault_tls_enabled=true`. Cert/key at `/srv/gluster/nomad-data/vault-tls/`.
- **Vault PKI**: Two-tier setup — `pki/` (root CA, 10-year TTL) and `pki_int/` (intermediate CA, 5-year TTL), managed declaratively by `terraform/services/vault-pki.tf`.
- **Health Check**: Use `?uninitcode=200&sealedcode=200` to accept uninitialized/sealed Vault as healthy
- **Credentials**: Saved to `crypto/vault-credentials.json` (gitignored) during initialization. `vault_address` is updated from http:// to https:// when TLS is enabled.
- **Nomad Integration**: Uses Workload Identity Federation (WIF) — no tokens stored on Nomad nodes. The root CA is pushed to all Nomad VMs' system trust stores during VM provisioning so Nomad workloads can validate Vault HTTPS.
- **curl -k required**: All deploy script curl calls to Vault use `-k` since the workstation may not trust the internal root CA

### Vault Credentials File (`crypto/vault-credentials.json`)
```json
{
  "unseal_key": "<key>",
  "root_token": "hvs.xxx",
  "vault_address": "http://10.1.50.114:8200",
  "initialized_at": "2026-02-22T12:00:00Z"
}
```

### Nomad-Vault Workload Identity Federation (WIF)
The integration uses JWT-based authentication instead of long-lived tokens:
1. **Vault JWT Auth**: Enabled at path `jwt-nomad`, trusts Nomad's JWKS endpoint
2. **Nomad Config**: Uses `default_identity` block with audience `vault.io`
3. **Per-Job Roles**: Each service (e.g., `authentik`) has a Vault role mapping JWT claims to policies
4. **No Secrets on Nodes**: Nomad signs JWTs for each workload; Vault validates them

### Vault Policies (`nomad/vault-policies/`)
- **authentik.hcl**: Policy for Authentik to read secrets from `secret/data/authentik`
- **samba-dc.hcl**: Policy for Samba AD DCs to read secrets from `secret/data/samba-ad`

### The AD package (Samba-AD + SAMADCON + SSP)

Active Directory ships as one logical package, three per-component deploy flags.
Menu option 4 ("Active Directory") enables all three together
(`enableService "samba_ad" && enableService "samadcon" && enableService "ssp"`
in `setup.sh`); the flags stay separate so a component can still be toggled
individually in tfvars:

| Component | Template | Flag | Vault role | Purpose |
|---|---|---|---|---|
| Samba-AD DCs | `samba-ad.nomad.hcl.tpl` | `deploy_samba_ad` | `samba-dc` | The domain controllers (DC01/DC02) |
| SAMADCON | `samadcon.nomad.hcl.tpl` | `deploy_samadcon` | — (per-admin Kerberos) | Web console: users, groups, GPOs |
| SSP | `ssp.nomad.hcl.tpl` | `deploy_ssp` | `ssp` | Self-service password **change** portal |

Shared wiring, so a new AD component touches the same files: `variables.tf`
(flag + image pin), `nomad-jobs.tf` (the job), `nas-shares.tf` +
`csi-volumes.tf` (per-service CSI state), `dns-records.tf` (its hostname),
`uptime-kuma-monitors.tf` (its monitor), and — for a component with a service
account — `vault-auth.tf` + `vault-policies.tf` + `nomad/vault-policies/<c>.hcl`
+ `samba-ad-accounts.tf` (its bind account). **Add every new `deploy_*` flag to
the `_preserve_bool` list in `lib/deploy/nomadJob/initVault.sh`** or a tfvars
regeneration drops it and a full apply tears down that component's CSI/secrets.

SAMADCON and SSP bind the realm SAMADCON manages (`local.*_effective`, i.e. the
go-forward realm during a parallel-run migration), **not** `var.ad_realm` — so
during the iotvf→cifr cutover they target the new DCs while the legacy
`samba_ad` module still names the old realm. SSP's `ssp-bind` account is created
on nomad01 by `null_resource.ssp_bind_account`, which **tolerates** no DC being
on nomad01 (exits 0) during that migration window; the account is then created
out-of-band on the live DCs with its password set to
`secret/data/ssp/service-account.ssp_bind_password`.

### Samba AD Configuration
- **Docker Image**: `ghcr.io/jknyght9/samba-ad-dc:latest` (supports both JOIN=false for provisioning and JOIN=true for replica)
- **Secrets**: Stored in Vault at `secret/data/samba-ad` (admin_password, authentik_sync credentials)
- **Storage**: Uses GlusterFS subdirectories (`/srv/gluster/nomad-data/samba-dc01`, `samba-dc02`)
- **Vault Integration**: Job uses `vault { role = "samba-dc" }` stanza
- **Realm**: Derived from DNS_POSTFIX (e.g., `MYLAB.LAN` for `mylab.lan`), configurable during deployment
- **NetBIOS Domain**: First part of DNS suffix (e.g., `MYLAB` for `mylab.lan`), max 15 characters
- **DNS**: Pi-hole configured to forward AD realm queries to Samba DCs (port 5353 for DC01, 5354 for DC02)
- **Single-node Support**: Automatically deploys only DC01 if nomad02 doesn't exist

### Authentik Configuration
- **Version**: 2026.2+ (Redis removed in 2025.10 - PostgreSQL handles all caching/sessions)
- **Secrets**: Stored in Vault at `secret/data/authentik`, fetched at runtime via WIF
- **Storage**: GlusterFS at `/srv/gluster/nomad-data/authentik/` with subdirectories:
  - `postgres/` - PostgreSQL data (handles all caching, sessions, tasks)
  - `data/` - Authentik data (media, templates, certs)
  - `branding/` - Custom branding files (logo, background)
- **Vault Integration**: Job uses `vault { role = "authentik" }` stanza; secrets injected via templates
- **CA Trust**: Mounts `/srv/gluster/nomad-data/certs/root_ca.crt` and sets `REQUESTS_CA_BUNDLE` for internal HTTPS

**Custom Branding Setup:**
1. Create branding directory and add files:
   ```bash
   mkdir -p /srv/gluster/nomad-data/authentik/branding
   cp your-background.png /srv/gluster/nomad-data/authentik/branding/background.png
   cp your-logo.svg /srv/gluster/nomad-data/authentik/branding/logo.svg
   ```
2. Redeploy Authentik - files are mounted into `/web/dist/assets/images/`
3. In Authentik Admin → System → Brands, set:
   - **Logo**: `/static/dist/assets/images/icon_left_brand.svg`
   - **Background**: `/static/dist/assets/images/flow_background.jpg`
   - **Favicon**: `/static/dist/assets/images/icon_left_brand.svg` (or upload separately)

### Tailscale Subnet Router (HA)
Enables remote access to the lab network via Tailscale VPN with high availability.

- **Docker Image**: `tailscale/tailscale:latest`
- **Job Type**: System (runs on ALL Nomad nodes for HA)
- **Storage**: `/srv/gluster/nomad-data/tailscale/${node.unique.name}` (per-node state)
- **Auth**: Reusable auth key stored in Vault at `secret/tailscale`
- **Network**: Host mode with privileged access

**Auth Key Requirements:**
- Generate at https://login.tailscale.com/admin/settings/keys
- Reusable: YES (multiple nodes use same key)
- Pre-authorized: YES (optional, skips manual approval)
- Expiry: 90 days (rotate before expiry)

**Deployment** (setup.sh --dev → d9):
1. Prompts for auth key if not in Vault
2. Stores key in Vault, creates policy/role
3. Configures all Nomad nodes (IP forwarding, iptables)
4. Deploys system job to all nodes
5. Nodes auto-register with Tailscale

**Post-deployment:**
1. Approve subnet routes: Tailscale Admin → Machines → Edit route settings
2. Configure split DNS: Tailscale Admin → DNS → Add nameserver (Pi-hole IP) → Restrict to `yourdomain.lab`
3. Remote clients: `tailscale up --accept-routes`

**Auth Key Rotation (every 90 days):**
```bash
vault kv put secret/tailscale auth_key=tskey-auth-xxxxx
nomad job restart tailscale
```

**Requirements for subnet routing:**
- IP forwarding enabled (`net.ipv4.ip_forward=1`)
- iptables FORWARD rules for tailscale0 interface
- Both iptables-nft and iptables-legacy may need rules

**Troubleshooting:**
- Can't ping internal IPs: Check `iptables -L FORWARD -n -v` and `iptables-legacy -L FORWARD -n -v`
- DNS not resolving: Ensure split DNS is configured in Tailscale admin and client has `--accept-routes`
- Auth issues: Check Vault `secret/tailscale` and container logs
- Node not registering: Verify auth key hasn't expired, check `docker logs`

### Uptime Kuma Configuration
- **Docker Image**: `louislam/uptime-kuma:2.5.13` (embedded MariaDB —
  `UPTIME_KUMA_ENABLE_EMBEDDED_MARIADB=1` is baked in; no external DB
  sidecar required). **Pin an exact 2.x version.** `:latest` still points at
  the 1.x line (last pushed 2026-09-16, where 2.5.13 shipped 2026-12-01), so
  it is a downgrade that cannot read this volume's MariaDB files, and `:2`
  floats so the version moves under a redeploy with no diff to review.
  2.x schema upgrades run forward on first start and are **not** reversible,
  so snapshot the NAS dataset before bumping:
  `POST /api/v2.0/pool/snapshot {"dataset":"<pool>/<root>/uptime-kuma","name":"..."}`
  (the endpoint is `pool/snapshot`; `zfs/snapshot` is a 404 on TrueNAS 25.x).
- **Port**: 3001 (HTTP)
- **Storage**: `/srv/gluster/nomad-data/uptime-kuma` (MariaDB data files
  in 2.x; not compatible with 1.x SQLite `kuma.db`)
- **DNS**: `status.<dns_postfix>` via Traefik
- **Auth**: local auth is turned OFF (Settings → Security → Disable Auth)
  because Authentik's `forward_single` proxy provider fronts it — see the
  `uptime-kuma` application in `terraform/services/authentik-apps.tf`.

**Monitors are declarative.** `terraform/services/uptime-kuma-monitors.tf`
defines them in a `locals` map and reconciles them with a `null_resource`
gated on `var.deploy_uptime_kuma`, which SSHes to nomad01 and runs
`templates/uptime-kuma-monitors.sh.tpl` — the same shape as
`pulse-config.tf` and `netbox-inventory.tf`. Every URL is derived from
`var.vault_address`, `var.nomad_address`, `var.dns_postfix` and the
`local.traefik_ip` / `local.dns_target_ip` / `local.nomad01_ip` helpers, so
nothing site-specific lives in the repo.

**Why a script and not a Terraform provider.** Two independent reasons:

1. **Uptime Kuma has no write API over HTTP.** At 2.2.1 the whole of
   `server/routers/api-router.js` is `/api/entry-page` plus six read-only
   `/api/badge/*` routes. `add`, `editMonitor`, `getMonitorList` and
   `deleteMonitor` are all **Socket.io** events in `server/server.js`. There
   is no REST endpoint to curl.
2. **The community provider cannot be gated.** `breml/uptimekuma` dials
   Uptime Kuma while Terraform *configures* it, and Terraform configures a
   provider whenever a resource of its type appears in the configuration even
   when every instance is gated to zero. Declaring it would make Layer 2
   unplannable whenever Uptime Kuma is absent, which is the default. This is
   the same failure mode `providers.tf` already records for
   `e-breuninger/netbox`.

The script therefore talks Socket.io, using the `socket.io-client` that ships
in the image's own production `node_modules` (it is a `dependencies` entry, so
`npm ci --omit=dev` keeps it). The release image has `WORKDIR /app` and no
`USER`, so it runs as root; `NODE_PATH=/app/node_modules` points `require()`
at it while the script itself sits in `/tmp`. **No credentials anywhere:**
with Disable Auth set, `server.js` auto-logs-in on connect and emits
`autoLogin`, so there is no credential variable and no Vault secret to rotate.

| Monitor | Type | Target | Created when |
|---|---|---|---|
| Vault | http | `<vault_address>/v1/sys/health?uninitcode=200&sealedcode=200&standbyok=true` | always |
| Nomad | http | `<nomad_address>/v1/status/leader` | always |
| Nomad `<node>` | http | `http://<node ip>:4646/v1/agent/health` | always, one per `nomad_node_ips` |
| Docs | http | `https://docs.<dns_postfix>/` | always (`nomad_job.docs` has no count) |
| Traefik | http | `http://<traefik VIP or nomad01>:8081/ping` | `deploy_traefik` |
| Traefik `<node>` | http | `http://<node ip>:8081/ping` | `deploy_traefik`, one per node |
| Vault via Traefik | http | `https://vault.<dns_postfix>/v1/sys/health?uninitcode=200&sealedcode=200&standbyok=true` | `deploy_traefik` |
| Authentik | http | `http://<nomad01>:9000/-/health/live/` | `deploy_authentik` |
| Forgejo | http | `https://git.<dns_postfix>/` | `deploy_forgejo` |
| Netbox | http | `https://netbox.<dns_postfix>/login/` | `deploy_netbox` |
| Pulse | http | `https://pulse.<dns_postfix>/` | `deploy_pulse` |
| SAMADCON | http | `https://samadcon.<dns_postfix>/` (302 is healthy) | `deploy_samadcon` |
| SSP | http | `https://passwd.<dns_postfix>/` (200 — no SSO gate) | `deploy_ssp` |
| Kasm | http | `https://kasm.<dns_postfix>/api/__healthcheck` | `kasm_ip != ""` |
| Samba DC0N LDAPS | port | `<dc ip>:636` | `deploy_samba_ad`, one per DC |
| Samba DC0N DNS | dns | `dc0N.<ad_realm>` resolved against `<dc ip>` | `deploy_samba_ad`, one per DC |
| Forgejo runner | json-query | `<nomad_address>/v1/job/forgejo-runner/summary`, `$sum(Summary.*.Running) >= 1` | `deploy_forgejo_runner` |
| Pi-hole | http | `http://<DNS VIP or dns-01>/admin/` | `dns_backends` contains `pihole` |

**Four monitor types, not one.** The script sends `type` from the entry and
defaults it to `http`. `port` is a bare TCP connect (`hostname` + `port`, url
ignored), `dns` resolves `hostname` against `dns_resolve_server`, and
`json-query` fetches a URL and asserts on the body. The AD DCs need the first
two because they serve no HTTP at all; the runner needs the third.

`json-query` takes `json_path`, `json_path_operator` and `expected_value`.
**`jsonPath` is a JSONATA expression, not JSONPath**, despite the field name,
and it must reduce to a single primitive: a query returning a sequence is
rejected server-side, so aggregate with `$sum()` or `$count()`. The operators
`server/util-server.js` accepts are `>` `>=` `<` `<=` `!=` `==` `contains`.

**The Forgejo runner is monitored through Nomad, not Forgejo.** act_runner
publishes no HTTP at all (`forgejo-runner generate-config` on 13.1.0 exposes
only cache ports) and the job carries no `service{}` stanza on purpose. The
authoritative "can it take jobs" answer is Forgejo's
`GET /api/v1/admin/actions/runners`, whose `status` field reports online, but
that endpoint is admin-authenticated (401 otherwise) and using it would put
the first credential into Uptime Kuma's database, to be stored and rotated
there. The Nomad job summary needs none and catches what actually breaks: the
allocation dying, dind failing to start, and a missing or expired
registration token (`run.sh` exits 1, the task fails, `Running` drops to 0).
It does not catch a runner that is up while Forgejo considers it offline. The
query is `$sum(Summary.*.Running)` rather than `Summary.runner.Running` so
renaming the task group cannot silently break it.

**Per-node monitors are not redundant with the cluster-level ones.** They
answer a different question, and each catches a failure the other cannot see:

- `Nomad` checks `var.nomad_address` (one fixed node) for an elected leader,
  so it says whether the cluster has quorum. `Nomad <node>` checks each
  agent. Without the per-node set, nomad01 dying reads as DOWN even though
  the cluster re-elects and carries on, and nomad02 or nomad03 dying reads as
  nothing at all.
- `Traefik` follows the keepalived VIP, so it only ever checks whichever node
  holds it. A Traefik that has died on a backup node does not move the VIP
  (it is already elsewhere) and stays invisible until the VIP fails over onto
  it and everything breaks at once. `Traefik <node>` is what sees that.

**The application tier is checked through Traefik by hostname**, not at
`node:port`. These are `service` jobs Nomad may reschedule, so a hardcoded
node address would report DOWN on every allocation move; the hostname follows
the service and also exercises the router, the wildcard cert and DNS. The
tradeoff is that a failure does not say which layer broke, which is exactly
what the per-node Traefik monitors disambiguate.

Endpoint choices that are not the obvious one, and why: Netbox uses `/login/`
because `/` redirects and `/api/status/` answers 403 without a token; Kasm
uses its own `/api/__healthcheck`; SAMADCON accepts `300-399` because the
`authentik@file` middleware answers an unauthenticated GET with a 302 to
Authentik (still discriminating, since a dead allocation is deregistered from
Traefik entirely, but it does not prove SAMADCON can reach the DCs, which is
what the LDAPS monitors cover).

`uninitcode=200&sealedcode=200&standbyok=true` is load-bearing on both Vault
monitors. Vault answers 501/503 while uninitialized or sealed, which it
legitimately is during the two-phase TLS bootstrap and after every restart
pending unseal, and **429 on any Raft standby**. Vault runs HA Raft and
`vault_address` names one fixed node, so leadership moving off that node is
normal: without `standbyok` the monitor reads DOWN on a healthy cluster.
Confirmed 2026-12-18, when `vault_address` answered 429 with
`"standby":true` and the leader sat on another Nomad node. The Pi-hole monitor also
accepts `300-399`, because v6 bounces `/admin/` to the login page.

**Idempotency is create-if-absent, matched on monitor name** — the same
`create_or_get` shape as `authentik-apps.tf`. Re-running never duplicates, and
a monitor an operator has since tuned in the UI is left alone. The flip side:
changing a URL in the `locals` map does **not** rewrite an existing monitor.
Delete it in the UI (or rename it in the map) to have it recreated.

**Bootstrap sequencing.** Nothing here can create the first admin account, and
an unconfigured Uptime Kuma accepts no commands, so the order is:

1. set `deploy_uptime_kuma = true` and apply Layer 2 — brings up the Nomad job
2. browse `https://status.<dns_postfix>/` and **pick the database** in the
   setup wizard. 2.x lands on `/setup-database` and sits there logging
   "Waiting for user action...", and **socket.io does not start until this is
   answered**, so the reconciler cannot even reach a `setup` state: it reports
   the socket as unreachable. `UPTIME_KUMA_ENABLE_EMBEDDED_MARIADB=1` is baked
   into the image and makes embedded MariaDB available, but does NOT answer the
   wizard. Found 2026-12-18 on an instance that had been running, and
   monitoring nothing, since 2026-12-11.
3. create the first admin (manual: Uptime Kuma exposes no provisioning API)
4. Settings → Security → Disable Auth (manual, same reason)
5. apply Layer 2 again — the monitors are created on this pass

A fresh deploy reaches step 1 with nothing to talk to, and the gating copes at
two levels. `count = var.deploy_uptime_kuma ? 1 : 0` keeps the whole
`null_resource` — SSH connection, rendered script and all — out of the plan
until the operator opts in, so Layer 2 plans exactly as it does without this
file. Once enabled, the script itself exits **0 with a message** on every
state that is not ready rather than failing the apply: container not running,
socket unreachable (which is also what the setup-database wizard looks like),
`setup` (no admin yet), or `loginRequired` (auth still on). A real failure still fails loudly — a rejected `add` exits 1 and `set -e`
in the `remote-exec` propagates it. The per-service gates (`deploy_traefik`,
`deploy_authentik`, `dns_backends`) keep monitors from being created for
services this site does not run.

**Version sensitivity:** the Socket.io event names and the `add` payload were
read from the source (`server/server.js`, `src/pages/EditMonitor.vue`'s
`monitorDefaults`) and are not a stable public API. `server.js`
`JSON.stringify`s `accepted_statuscodes`, `conditions`,
`kafkaProducerBrokers`, `kafkaProducerSaslOptions` and `rabbitmqNodes`
unconditionally, so the script sends the full default payload — omitting one
stores the string `"undefined"`. Re-check against the source when bumping the
image, with:

```bash
CID=$(docker ps -q --filter name=uptime-kuma | head -1)
docker exec $CID sh -c 'grep -oE "JSON.stringify\(monitor\.[a-zA-Z]+" /app/server/server.js | sort -u'
docker exec $CID sh -c 'grep -cE "emit\(\"autoLogin\"" /app/server/server.js'
```

Re-verified on 2.5.13 (2026-12-18): the same five stringified fields, and
`autoLogin` plus the `add` / `deleteMonitor` / `getMonitorList` events all
unchanged, so the contract held across 2.2.1 -> 2.5.13.

### Backups

Two distinct mechanisms, often confused:

**VM/LXC images → Proxmox Backup Server.** `pve_backup` creates cluster backup
jobs that snapshot guest images to a backup storage. What to back up is given
two ways, checked in this order by `configureBackupJob()`:

- **`pve_backup.pools`** — a list of Proxmox resource pools. A PVE backup job
  targets a SINGLE pool, so each entry becomes its own managed job, and pool
  membership is dynamic (whatever is in the pool at run time). Add/remove a pool
  here to create or tear down its job on the next deploy. This is the usual
  choice: back up operator-defined pools (`critical-infrastructure`, a course
  pool, `project-arachne`, …) that the operator curates in the PVE UI.
- **`resource_pool`** — if `pools` is omitted, the single `resource_pool` is
  used instead (the project's own deploy pool). `ensurePoolMembership()` then
  adds this project's own guests (the VMID ranges in `lib/constants.sh`) to it,
  NOT by the provider's per-guest `pool_id` — on a cloned guest the provider
  sets the pool during the clone and then PUTs it again, which Proxmox rejects
  with "VM <id> is already a pool member" (HTTP 500), leaving the guest created,
  in the pool, and missing from Terraform state (verified on bpg 0.106 with VMs
  905-907). The bash path adds only VMIDs that are not already members and
  passes no `--allow-move`, so a guest in another pool is reported and left
  alone. Operator-curated `pve_backup.pools` are NOT auto-populated — the
  operator owns their membership.

```yaml
pve_backup:
  enabled: true
  storage: "pbs-main"      # PVE storage id to register for the PBS datastore
  schedule: "03:00"        # systemd calendar event, NOT "daily 03:00"
  mode: "snapshot"
  encryption: true         # PBS client-side encryption (key escrowed to Vault)
  pools:                   # one managed job per pool
    - critical-infrastructure
    - is4523-2026F
    - project-arachne
  # retention: omit to inherit the storage's own prune policy (correct for PBS)
```

**The PBS datastore is registered as PVE storage by `lib/proxmox/pbsStorage.sh`,
not Terraform** — a PVE `pbs` storage needs the PBS API token secret AND the
server's TLS fingerprint, neither of which exists until the PBS VM has booted,
and the bpg provider has no resource for it. The connection + credentials live
in **Vault `secret/pbs`** (written when the token is minted), never in the repo
or `bootstrap.yml`:

| field | use |
|---|---|
| `server`, `port`, `datastore` | PBS endpoint + datastore name (`main`) |
| `token_id`, `token_secret` | the `root@pam!pve-backup` API token (DatastoreBackup + DatastoreReader on `/datastore/main`) PVE storage auths with |
| `fingerprint` | PBS TLS cert sha256, pinned in the storage def |
| `encryption_key` | escrowed copy of the PVE client-side key at `/etc/pve/priv/storage/<id>.enc` — **if lost, backups are unrecoverable**; never regenerated once present |
| `root_user`, `root_password` | root@pam PBS **web-UI** login, set on the guest by `ensurePbsWebLogin()` (PBS auths root@pam against PAM; the cloud image leaves it unset) |

`deployAll` runs `registerPbsStorage → ensurePbsWebLogin → configureBackupJob`
(storage must exist before the job, which refuses a missing storage). All three
are gated on `pve_backup.enabled` + `pve_backup.storage`, so a site with no PBS
plans exactly as before. Jobs are idempotent via the `managed-by:proxmox-lab`
marker and matched back to their pool by the job's own `pool` field (so dropping
a pool removes just its job); `enabled: false` removes EVERY managed job; purge
runs `removeBackupJob → removePbsStorage → removeResourcePool`, and
`removePbsStorage` drops only the PVE storage definition (datastore, backups and
the escrowed key are left intact so it can be re-registered later).

**Nomad service data → ZFS snapshots on the NAS**, via `storage.snapshots`.
This covers Vault, Authentik and Netbox volumes living on the cluster_state
NAS over NFS/CSI. It is not a PVE backup job and does not appear in the PVE UI.

The old explicit backup Nomad job (nightly tar + pg_dump to NFS/SMB) was
retired in Phase 2/3 of the storage migration. Its `backup:` block in
`bootstrap.yml` is ignored, and the former menu option for it is gone.

### DNS backends

`dns_backend` in `bootstrap.yml` selects where the lab's records are written —
`pihole` (default) or `unifi` — and, since 2026-10-21, what the hosts use as
their resolver at the end of a deploy:

| `dns_backend` | Records written to | PVE hosts + Nomad VMs point at |
|---|---|---|
| `pihole` (default) | the lab Pi-hole LXCs | the Pi-hole VIP (`dns_primary_ipv4`) |
| `unifi` | the UniFi controller | `network.dns`, else `network.gateway` |

`_labResolverTarget()` in `setup.sh` makes that choice; `setProxmoxDNSToLab`
and `setNomadVMDNSToLab` (the last steps of `deployAll`, also menu d12) consume
it. Before that, both pointed unconditionally at Pi-hole, which sent every
query to a server holding none of the records whenever the UniFi backend was in
use.

With `unifi` the Pi-hole LXCs are NOT deployed: `local.deploy_dns` in
`terraform/main.tf` gates `module "dns-main"` to `count = 0`, and every
reference to `var.dns_main_nodes[0]` is guarded by a length check so an empty
list still plans. Switching an existing `pihole` deployment to `unifi` therefore
DESTROYS dns-01..03 on the next apply.

The two writers differ in an important way: the Pi-hole writer sets
`dns.hosts` wholesale (each apply REPLACES the array, so manual entries are
lost), while the UniFi writer is scoped — it tracks what it created in
`managed.json` on nomad01 and prunes only that, leaving manual controller
records alone.

### DNS for Nomad Services
`terraform/services/dns-records.tf` writes service DNS entries to Pi-hole:
- `vault.<dns_postfix>` → Traefik VIP (if HA enabled) or nomad01 IP
- `auth.<dns_postfix>` → Traefik VIP (if HA enabled) or nomad01 IP
- `traefik.<dns_postfix>` → Traefik VIP (if HA enabled) or nomad01 IP
- `status.<dns_postfix>` → Traefik VIP (if HA enabled) or nomad01 IP
- `samba-dc01.<ad_realm>` → nomad01 IP
- `samba-dc02.<ad_realm>` → nomad02 IP

When Traefik HA is enabled, DNS points to the VIP instead of nomad01, providing automatic failover.

## Bash Helper Functions (lib/util.sh)

```bash
# Simple SSH command
sshRun "$user" "$host" "command"

# SSH with heredoc/multiline script
sshScript "$user" "$host" <<'SCRIPT'
  # multiline commands here
SCRIPT

# SCP file transfer
scpTo "/local/path" "$user" "$host" "/remote/path"
```

## Troubleshooting

### Vault Issues
- **Permission denied on storage**: Ensure `privileged = true` in Docker config and clean up stale data: `sudo rm -rf /srv/gluster/nomad-data/vault/*`
- **Port already in use**: Stop/purge old allocations: `nomad job stop -purge vault`
- **Vault not responding**: Check all Nomad node IPs, Vault may be scheduled on different node than expected

#### Vault Data Loss
- **Critical**: Vault data at `/srv/gluster/nomad-data/vault` must be preserved across redeployments - never delete unless intentionally resetting
- Terraform's vault Nomad job uses bind-mount semantics that preserve existing data; only manual `rm -rf` of the GlusterFS path destroys it
- **If Vault is accidentally reinitialized, all secrets are lost** and dependent services (Authentik, Samba AD, backups) will fail to start
- **Recovery steps** (Authentik example):
  1. Generate new `AUTHENTIK_SECRET_KEY` and `POSTGRES_PASSWORD`
  2. Connect to Authentik's PostgreSQL container: `docker exec -it <container> psql -U authentik`
  3. Update password: `ALTER USER authentik WITH PASSWORD 'new_password';`
  4. Store new secrets in Vault: `vault kv put secret/authentik AUTHENTIK_SECRET_KEY=... POSTGRES_PASSWORD=...`
  5. Redeploy Authentik job with new secrets

### Traefik Issues
- **404 errors**: Check Traefik API for routers: `curl http://nomad01:8081/api/http/routers | jq .`
- **TLS cert missing/expired**: Re-run option 4 to reissue wildcard cert from Vault PKI. Cert lives at `/srv/gluster/nomad-data/traefik/tls/`
- **Service not discovered**: Verify service registered in Nomad: `nomad service list`

### Traefik HA Issues
- **VIP not on any node**: Check keepalived status: `systemctl status keepalived` on all Nomad nodes
- **VIP on wrong node**: Check priorities - nomad01 should have priority 101, nomad02=100, nomad03=99
- **Failover not working**: Verify health check script: `/usr/local/bin/check-traefik-health.sh` should return 0 when Traefik healthy
- **VRRP authentication failing**: Check password matches across all nodes (8 char max)
- **Multiple masters (split-brain)**: Check network connectivity between nodes, verify VRRP router ID is unique
- **Check keepalived logs**: `journalctl -u keepalived -f`

### DNS Issues
- **FQDN not resolving but short name works**: Add hosts file entry or configure router to accept both names
- **Service DNS missing**: Run setup.sh --dev and select d1 to rebuild DNS records
- **Container provisioning fails during apt-get**: Network may block external DNS. Set `bootstrap_dns` to your gateway IP in terraform.tfvars

### Purge/Rollback
The complete purge (setup.sh option 10) removes all project resources:
1. VMs, LXC containers, Packer templates
2. Cloud-init snippets
3. Vault PKI root CA from Proxmox and Nomad VM trust stores
4. Traefik TLS certificates
5. DNS configuration (reset to network gateway)
6. Hashicorp API user AND HashicorpBuild role
8. Local config (terraform.tfvars auto-generated sections, cluster-info.json network config)
9. Tailscale DNS override (re-enables MagicDNS)
10. SSH keys from nodes (last step)

### Samba AD Issues
- **DC won't start**: Check GlusterFS mount, ports 88/389/445 availability, and container logs
- **Replication failing**: Run `samba-tool drs showrepl` inside container to diagnose
- **Domain join fails**: Verify DNS forwards `ad.<domain>` to Samba DCs, check Pi-hole `/etc/dnsmasq.d/10-ad-forward.conf`
- **LDAP connection fails**: Test with `ldapsearch -H ldaps://nomad01:636 -b "dc=ad,dc=mylab,dc=lan"` (add `-Z` for StartTLS on port 389 if LDAPS unavailable)

### Uptime Kuma Issues
- **Not accessible via Traefik**: Check Traefik routers: `curl http://nomad01:8081/api/http/routers | jq . | grep uptime`
- **Direct access works but HTTPS fails**: Verify ACME certificate issued: check `/srv/gluster/nomad-data/traefik/acme.json`
- **Container not starting**: Check logs: `nomad alloc logs -job uptime-kuma`
- **Lost admin access**: Reset by deleting data: `rm -rf /srv/gluster/nomad-data/uptime-kuma/*` and redeploy

### Backup Issues
- **PBS job not running**: check the job exists and is enabled — `pvesh get /cluster/backup`; the managed one carries `managed-by:proxmox-lab` in its comment
- **Job targets nothing**: confirm the pool has members — `pvesh get /pools/<resource_pool>`; `ensurePoolMembership()` only walks the VMID ranges in `lib/constants.sh`, so a guest outside those ranges (a NAS VM, say) needs adding by hand: `pvesh set /pools/<resource_pool> --vms <vmid> --allow-move 1`
- **Invalid schedule**: PBS and PVE take systemd calendar events. `01:00` and `sat 02:00` are valid; `daily 01:00` is rejected
- **Storage missing**: `pvesm status --storage <id>` must list it with `content=backup`
- **ZFS snapshots (service data)**: verify on the NAS, not in PVE — `storage.snapshots` drives these
