# Pangolin — host installation on `oci-arm-2`

This directory tracks the **sanitized configuration** of the Pangolin deployment
running on `oci-arm-2`. It is a record of the Quick Install-generated stack, not a
replacement for the host-only secrets, database, certificates, or logs.

## Provenance

The stack was installed with the official Quick Install procedure:

1. Download installer: `curl -fsSL https://static.pangolin.net/get-installer.sh | bash`
2. Run: `sudo ./installer`
3. Installation path: `/opt/pangolin`

Observed running stack:

| Component | Image | Role |
|---|---|---|
| `pangolin` | `docker.io/fosrl/pangolin:ee-1.28.3` | Dashboard/API, organization/resource metadata, Traefik config generation |
| `gerbil` | `docker.io/fosrl/gerbil:1.6.1` | WireGuard interface (`wg0`), Newt/client tunnel endpoint, NAT/firewall inside its namespace |
| `traefik` | `docker.io/traefik:v3.8.3` | TLS termination, dashboard routers, dynamic resource routers, Badger/CrowdSec plugin host |
| `crowdsec` | `docker.io/crowdsecurity/crowdsec:v1.8.3` | Community security integration: log analysis, LAPI/AppSec, bouncer decisions |

The installer also enabled the CrowdSec integration, which is documented in the
Pangolin community guide (`https://docs.pangolin.net/self-host/community-guides/crowdsec`).
Pangolin's own Quick Install documentation is at
`https://docs.pangolin.net/self-host/quick-install`. The manual Docker Compose
guide describes the same core file names, but the Quick Installer output is the
source of truth for this installation.

## Host and network placement

- Host: `oci-arm-2` (`VM.Standard.A1.Flex`, 2 OCPU / 12 GB), inside the OCI public subnet.
- Current public IP: `152.70.45.186` (ephemeral — DNS depends on it; verify/reserve
  before relying on it for long-lived DNS records).
- Current private IP: `10.0.0.131` (VCN `10.0.0.0/16`).
- DNS: `vps.ricsanfre.com` (dashboard/API and Gerbil base endpoint) and the
  wildcard `*.vps.ricsanfre.com` (Pangolin resources, currently
  `media.vps.ricsanfre.com`) point to `oci-arm-2`.
- Domain configuration: `config/config.yml` sets `gerbil.base_endpoint`,
  `app.dashboard_url`, CORS origins, and `domains.domain1.base_domain` to
  `vps.ricsanfre.com` (`prefer_wildcard_cert: false`,
  `cert_resolver: letsencrypt`). `config/traefik/dynamic_config.yml` routes
  ``Host(`vps.ricsanfre.com`)``; Pangolin creates resource hostnames in its
  database under `*.vps.ricsanfre.com`.
- OCI NSG `oci-arm-2-pangolin` allows TCP 80, UDP 51820, UDP 21820.
- Shared OCI security list allows TCP 443 from the internet and all traffic from
  `10.0.0.0/16`; host iptables rules for 80/51820/21820 live in
  `ansible/host_vars/oci-arm-2.yaml`.

### OCI firewall configuration (Terraform and Ansible)

Ingress to `oci-arm-2` is allowed at two layers. Both must be updated together:
OCI security rules **and** host iptables rules.

#### Terraform (`terraform/network.tf` and `terraform/compute.tf`)

The shared security list `oci_core_security_list.tf-security-lists` in
`terraform/network.tf` provides the base rules for the public subnet:

- TCP 22 (SSH) from `0.0.0.0/0`
- ICMP type 3 code 4 from `0.0.0.0/0`
- all protocols from the VCN CIDR `10.0.0.0/16`
- TCP 443 (HTTPS) from `0.0.0.0/0`
- egress: all traffic to `0.0.0.0/0`

Pangolin-specific ports are handled by the NSG
`oci_core_network_security_group.pangolin` (display name
`oci-arm-2-pangolin`), attached to `oci-arm-2` through
`create_vnic_details.nsg_ids` in `terraform/compute.tf` (the `for_each` selects
`oci-arm-2`). Its ingress rules are:

| Terraform resource | Protocol / port | Source | Purpose |
|---|---|---|---|
| `oci_core_network_security_group_security_rule.pangolin_tcp_80` | TCP 80 | `0.0.0.0/0` | HTTP redirect / ACME HTTP-01 |
| `oci_core_network_security_group_security_rule.pangolin_udp_51820` | UDP 51820 | `0.0.0.0/0` | Gerbil WireGuard for Newt sites |
| `oci_core_network_security_group_security_rule.pangolin_udp_21820` | UDP 21820 | `0.0.0.0/0` | Gerbil WireGuard relay for clients |

Apply Terraform changes from the `terraform/` directory after sourcing its local
environment file (never commit `.env` or state):

```shell
cd terraform
source .env
tofu init
tofu plan
tofu apply
```

Review the plan before applying; the NSG rules and instance/NSG attachment are
managed in place. Do not run `destroy` or replace resources.

#### Ansible host iptables (`ansible/configure-iptables.yml`)

The OCI Ubuntu image starts with an INPUT `REJECT` rule at position 5, so host
rules are inserted before it at explicit sequence numbers. The playbook
`ansible/configure-iptables.yml` applies `input_rules` from
`ansible/group_vars/oci.yaml` (rules 5–10, including TCP 443 and Swarm traffic)
plus `additional_input_rules` from `ansible/host_vars/oci-arm-2.yaml`:

| Host rule | Port | Comment |
|---|---|---|
| `rule_num: 11` | TCP 80 | `Allow incoming HTTP traffic` |
| `rule_num: 12` | UDP 51820 | `Allow incoming Pangolin UDP traffic` |
| `rule_num: 13` | UDP 21820 | `Allow incoming Pangolin client UDP traffic` |

The playbook inserts the rules and saves the result to
`/etc/iptables/rules.v4`. Apply from `ansible/` with:

```shell
cd ansible
make configure-iptables
# or: uv run ansible-playbook configure-iptables.yml
```

You can verify the resulting rules on `oci-arm-2` with:

```shell
sudo iptables -S INPUT
sudo iptables -L INPUT --line-numbers
```

Keep the rule numbering sequential and before the default `REJECT` rule when
adding ports. When exposing a new Pangolin port, update the OCI side in
`terraform/network.tf` **and** the host rules in
`ansible/group_vars/oci.yaml` or `ansible/host_vars/oci-arm-2.yaml`, then run
`make configure-iptables`.

## Architecture

```mermaid
flowchart TB
    Internet(["Internet"])

    subgraph ARM2["oci-arm-2 — Docker Compose project: pangolin"]
        subgraph GERBIL["gerbil network namespace"]
            WG["wg0 100.89.128.1/24\nWireGuard + firewall\nUDP 51820 / 21820"]
            TRAEFIK["traefik\nTCP 80/443 + UDP 443\nHTTP provider + file provider\nBadger + CrowdSec plugins"]
        end

        PANGOLIN["pangolin:ee-1.28.3\n:3000 dashboard API / :3001 internal API\n:3002 Next.js UI\n/app/config"]
        CROWDSEC["crowdsec:v1.8.3\nLAPI :8080 / AppSec :7422\n/etc/crowdsec"]
        DB[("config/db/db.sqlite")]
        KEY["config/key\nWireGuard private key"]
        ACME["config/letsencrypt/acme.json"]
        LOGS["config/traefik/logs/access.log"]

        PANGOLIN --> DB
        GERBIL --> KEY
        CROWDSEC --> LOGS
        TRAEFIK --> LOGS
        TRAEFIK -->|"file + HTTP provider"| PANGOLIN
        GERBIL -->|"remote config / bandwidth"| PANGOLIN
        PANGOLIN -->|"dynamic routers/services"| TRAEFIK
    end

    NEWT["Newt site\n(site subnet 100.89.128.4/30)\nJellyfin target :64786"]
    SWARM["oci-amd-1 — Docker Swarm\nTraefik serves swarm stacks only"]

    Internet -->|"TCP 80/443"| TRAEFIK
    Internet -->|"UDP 51820 / 21820"| WG
    WG <-->|"WireGuard tunnel"| NEWT
    TRAEFIK -->|"WireGuard routing"| NEWT
    SWARM -.->|"separate ingress; not used by Pangolin"| Internet
```

### Why Traefik shares Gerbil's network namespace

Gerbil creates `wg0` (`100.89.128.1/24`) **inside its own Docker network
namespace** and adds WireGuard peers, routes, firewall rules, and MSS clamping
inside that namespace. Pangolin resource targets are addressed by their Gerbil
site IPs (for example `https://100.89.128.4:64786`), so the process forwarding
traffic to them must be in that namespace or have a route into it.

The compose file therefore sets:

```yaml
traefik:
  network_mode: service:gerbil
```

Consequences:

- Traefik listens on ports 80/443 in Gerbil's namespace; the `ports:` declarations
  on the `gerbil` service publish them to the host. The `443/udp` mapping exists
  for Traefik HTTP/3 advertised on port 443.
- Traefik can resolve `pangolin` and `crowdsec` through the shared bridge network
  `pangolin` and can reach site targets through `wg0`.
- If Gerbil stops or its WireGuard setup fails, Traefik's networking is affected
  too; this is an intentional Pangolin design constraint.
- The compose project uses a custom bridge network named `pangolin` with IPv6
  enabled.

### Request and tunnel flows

1. **Dashboard / API**
   - Client connects to `https://vps.ricsanfre.com`.
   - Traefik matches the dashboard routers from
     `/etc/traefik/dynamic_config.yml`: `next-service` (`pangolin:3002`) and
     `api-service` (`pangolin:3000`).
   - The Badger plugin validates the user session against Pangolin's internal API.
   - CrowdSec's bouncer middleware on the `websecure` entrypoint checks/adds
     decisions via `crowdsec:8080` and AppSec via `crowdsec:7422`.

2. **Published resources (e.g. `media.vps.ricsanfre.com`)**
   - Pangolin exposes its current routing table at
     `http://pangolin:3001/api/v1/traefik-config`.
   - Traefik polls that endpoint every 5 seconds and creates resource routers,
     services, and Badger middleware dynamically.
   - For the current Jellyfin resource, the generated service target is
     `https://100.89.128.4:64786`, reached through `wg0`.

3. **Tunnels**
   - Newt sites connect outbound to `vps.ricsanfre.com:51820/udp`
     (Gerbil). Client relay traffic uses `21820/udp`.
   - Gerbil obtains its configuration from `http://pangolin:3001/api/v1/` and
     registers its reachable API at `http://gerbil:3004`.
   - `config/key` holds Gerbil's WireGuard private key. Preserve it; generating a
     new key requires re-enrolling existing sites/clients.

4. **TLS certificates**
   - Pangolin's Traefik uses Let's Encrypt HTTP-01 via the `web` entrypoint and
     stores certificates in `config/letsencrypt/acme.json`.
   - Certificates are independent from the Docker Swarm Traefik on `oci-amd-1`,
     which uses IONOS DNS-01 for the Swarm services.

## Ports

| Port | Protocol | Service / purpose |
|---|---|---|
| 80 | TCP | Traefik HTTP entrypoint (redirects, ACME HTTP-01) |
| 443 | TCP | Traefik HTTPS entrypoint (dashboard, resources) |
| 443 | UDP | Traefik HTTP/3 / QUIC |
| 51820 | UDP | Gerbil WireGuard for Newt sites |
| 21820 | UDP | Gerbil WireGuard relay for clients |
| 6060 | TCP | CrowdSec metrics, currently published by compose; verify upstream firewall/NSG exposure |

`6060` is published using Docker NAT (all host interfaces). It is not included in
the Pangolin NSG and is intended as an internal/metrics endpoint, but review OCI
security rules before exposing it more broadly.

## Storage layout and repository policy

Actual Quick Install layout on `oci-arm-2`:

```text
/opt/pangolin/
├── docker-compose.yml
├── docker-compose.yml.backup
├── config.tar.gz
├── GeoLite2-Country_20260410/
└── config/
    ├── config.yml
    ├── key
    ├── GeoLite2-Country.mmdb
    ├── db/
    ├── letsencrypt/
    ├── crowdsec/
    ├── logs/
    └── traefik/
        ├── traefik_config.yml
        ├── dynamic_config.yml
        └── logs/
```

Tracked repository layout:

```text
pangolin/
├── docker-compose.yml
├── pangolin_config_backup.sh
├── .gitignore
├── backup/
│   ├── pangolin-config-backup.service
│   └── pangolin-config-backup.timer
├── config/
│   ├── config.example.yml
│   └── traefik/
│       ├── traefik_config.yml
│       └── dynamic_config.example.yml
└── README.md
```

| Path | Tracked? | Why |
|---|---|---|
| `docker-compose.yml` | Yes | Reproducible Quick Install service definition; no secrets; images pinned |
| `pangolin_config_backup.sh` | Yes | Scheduled local backup script; SQLite snapshot + config/secrets archive |
| `backup/pangolin-config-backup.service` | Yes | systemd oneshot service for the local Pangolin backup |
| `backup/pangolin-config-backup.timer` | Yes | Daily local backup timer (04:00 UTC) |
| `config/config.example.yml` | Yes | Sanitized application config; `server.secret` replaced by placeholder |
| `config/traefik/traefik_config.yml` | Yes | Static Traefik config, plugins, entrypoints, providers; no secrets |
| `config/traefik/dynamic_config.example.yml` | Yes | Sanitized routers/middlewares; `crowdsecLapiKey` replaced by placeholder |
| `config/config.yml` | No | Contains real `server.secret` used for encrypted DB fields |
| `config/key` | No | Gerbil WireGuard private key |
| `config/db/` | No | SQLite database, users, sites, resources, backups |
| `config/letsencrypt/acme.json` | No | ACME account and certificate private keys |
| `config/crowdsec/` | No | LAPI/online credentials, CrowdSec DB, hub cache, generated config |
| `config/GeoLite2-Country.mmdb` | No | Binary MaxMind data; instance-local |
| `config/traefik/dynamic_config.yml` | No | Contains generated CrowdSec LAPI key |
| `config/traefik/logs/`, `config/logs/` | No | Runtime logs; access log grows over time |
| `config.tar.gz` | No | Installer-generated archive; treat as secret |
| `docker-compose.yml.backup` | No | Historical installer copy; keep host-only if needed |

`pangolin/.gitignore` prevents runtime files from being staged accidentally. If
you add custom CrowdSec acquisition files or custom ban/captcha pages later,
add sanitized templates deliberately rather than tracking the whole CrowdSec
state directory.

## Why this stack is not converted to Docker Swarm

The separate Swarm Traefik on `oci-amd-1` continues to serve only Swarm stacks.
Pangolin is intentionally kept as a host-level Compose stack because:

- Pangolin requires its own Traefik for dynamic routing and Badger authentication;
  substituting the existing Swarm Traefik is not supported by Pangolin.
- Traefik must share Gerbil's network namespace (`network_mode: service:gerbil`)
  to reach `wg0` site targets.
- Docker Swarm stack services do not support `network_mode: service:gerbil` or
  host networking for services deployed with `docker stack deploy`.

See the official FAQ at `https://docs.pangolin.net/self-host/dns-and-networking`.

## Restore / rebuild procedure

Do not clone this repository directly into `/opt/pangolin`; keep the repo checkout
and the host installation separate so ignores and hidden host-only files stay
clear.

1. Restore the install directory and empty runtime directories:
   ```bash
   sudo mkdir -p /opt/pangolin/config/{db,letsencrypt,traefik/logs,crowdsec,logs}
   ```
2. Copy tracked files:
   ```bash
   sudo install -m 644 pangolin/docker-compose.yml /opt/pangolin/docker-compose.yml
   sudo install -m 644 pangolin/config/traefik/traefik_config.yml /opt/pangolin/config/traefik/traefik_config.yml
   ```
3. Restore the **real** host-only files from the backup/restic snapshot:
   - `/opt/pangolin/config/config.yml`
   - `/opt/pangolin/config/key`
   - `/opt/pangolin/config/db/db.sqlite` (and any needed backup)
   - `/opt/pangolin/config/traefik/dynamic_config.yml`
   - `/opt/pangolin/config/crowdsec/`
   - `/opt/pangolin/config/letsencrypt/acme.json`
   - `/opt/pangolin/config/GeoLite2-Country.mmdb`

   When restoring from the restic backup configured on `oci-arm-2`:

   ```bash
   source scripts/restic-env.sh
   restic restore latest --host oci-arm-2 --target /tmp/restore-pangolin
   sudo tar xzf /tmp/restore-pangolin/var/backups/pangolin/pangolin-config-<timestamp>.tar.gz \
     -C /opt/pangolin/config
   ```

   The archive includes `config.yml`, `key`, a consistent SQLite snapshot at
   `db/db.sqlite`, `GeoLite2-Country.mmdb`, `letsencrypt/acme.json`, Traefik
   config, and CrowdSec state/secrets. It excludes `traefik/logs`, `logs`, and
   `db/backups`.
4. If rebuilding a fresh installation instead of restoring an existing database,
   generate the template files:
   ```bash
   sudo install -m 600 pangolin/config/config.example.yml /opt/pangolin/config/config.yml
   sudo install -m 600 pangolin/config/traefik/dynamic_config.example.yml /opt/pangolin/config/traefik/dynamic_config.yml
   # Edit config.yml and set server.secret to: openssl rand -hex 32
   # Edit dynamic_config.yml and replace the CrowdSec LAPI key placeholder.
   ```
   For an existing DB, preserve the original `server.secret`; changing it without
   `pangctl rotate-server-secret` makes encrypted data unreadable.
5. Fix ownership/permissions as required (the original runtime files are largely
   root-owned, secrets `600`), then start from the install directory:
   ```bash
   cd /opt/pangolin
   sudo docker compose up -d
   sudo docker compose ps
   sudo docker compose logs -f pangolin gerbil traefik crowdsec
   ```
6. Verify:
   - `https://vps.ricsanfre.com` loads with a valid certificate.
   - Dashboard login works.
   - The Newt site shows online and `media.vps.ricsanfre.com` reaches Jellyfin.
   - `sudo docker exec crowdsec cscli lapi status` succeeds.
   - Traefik logs show no provider/plugin errors.

## Operational notes

- **Backups:** Local backup job installed by `cd ansible && make configure-pangolin-backup`:
  - `pangolin-config-backup.timer` runs daily at 04:00 UTC on `oci-arm-2`.
  - `/usr/local/sbin/pangolin-config-backup.sh` runs via
    `pangolin-config-backup.service`, creates a consistent SQLite snapshot using
    host `python3` (`sqlite3.backup` + `PRAGMA integrity_check`), and writes
    `/var/backups/pangolin/pangolin-config-<timestamp>.tar.gz`.
  - Included: `config.yml`, `key`, `db/db.sqlite`, `GeoLite2-Country.mmdb`,
    `letsencrypt/acme.json`, Traefik configs, and CrowdSec config/state/secrets.
  - Excluded: `traefik/logs`, `logs`, `db/backups`.
  - Local retention: 10 days, minimum 5 newest archives; log
    `/var/log/pangolin-backup.log`.
- **Restic off-host backup:** `cd ansible && make configure-backup` installs
  restic on `oci-arm-2` and enables `restic-backup.timer` daily at 05:00 UTC to
  back `/var/backups/pangolin` to the shared OCI S3 repository (log
  `/var/log/restic-pangolin.log`). `restic-clean.timer` remains on `oci-amd-1`
  only. See [Backups and Restore](../README.md#backups-and-restore).
- **Log growth:** CrowdSec relies on Traefik access logging; the observed access
  log had grown to hundreds of MB. Configure rotation per
  `https://docs.pangolin.net/self-host/advanced/traefik-log-rotation` or monitor
  disk usage.
- **Image updates:** Because `docker-compose.yml` is now tracked and image tags
  are pinned, Renovate's `docker-compose` manager may open image update PRs.
  Review them and back up `/opt/pangolin/config` before redeploying.
- **CrowdSec:** It is a community integration; check the guide before changing
  collections, AppSec/bot detection, custom ban pages, or firewall bouncer
  settings.
- **Do not commit secrets:** Keep real `config.yml`, `key`, DB, `acme.json`,
  CrowdSec state, and `config.tar.gz` out of Git.
