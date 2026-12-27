# AGENTS.md

Repository for provisioning and configuring an Oracle Cloud Infrastructure (OCI) Always Free Tier environment, plus the Docker Swarm services deployed on it.

## Repository layout

- `terraform/` — OpenTofu/Terraform (OCI provider `oracle/oci` 7.25.0, region `eu-frankfurt-1`) that provisions the compartment, VCN (`10.0.0.0/16`), public subnet (`10.0.0.0/24`), internet gateway, route table, security list, NSG for `oci-arm-2` (Pangolin ports), reserved public IP, and 4 Ubuntu 24.04 instances:
  - `oci-arm-1`, `oci-arm-2`: `VM.Standard.A1.Flex`, 2 OCPU / 12 GB
  - `oci-amd-1`, `oci-amd-2`: `VM.Standard.E2.1.Micro`, 1 OCPU / 1 GB
- `ansible/` — Ansible configuration of those hosts (inventory group `oci`, `ubuntu` user, key `~/.ssh/id_rsa`). Playbooks:
  - `upgrade-os-packages.yml` — apt dist-upgrade + conditional reboot
  - `configure_docker.yml` — applies the `ricsanfre.docker` role (Docker Engine, data-root `/var/docker/lib`, json-file logging capped at 100 MB, systemd cgroup driver, adds `ubuntu` to docker group)
  - `configure-iptables.yml` — inserts INPUT ACCEPT rules before the default OCI REJECT rule and saves to `/etc/iptables/rules.v4`
  - `configure-matomo-backup.yml`, `configure-openbao-backup.yml`, `configure-pangolin-backup.yml` — install local scheduled backup scripts/timers
  - `configure-backup.yml` — applies the `ricsanfre.backup` role (v1.1.6, pinned in `requirements.yml`) to configure restic S3 backups on `oci-amd-1`, `oci-amd-2`, and `oci-arm-2`
  - `group_vars/oci.yaml` — shared Docker daemon options and iptables rules (443, 2376, 2377, 7946/tcp+udp, 4789/udp)
  - `host_vars/oci-arm-2.yaml` — extra rules for `oci-arm-2` only (80, 51820/udp, 21820/udp for Pangolin)
  - `roles/` — vendored Galaxy roles (gitignored); versions pinned in `requirements.yml`. Do not hand-edit these; bump versions in `requirements.yml` and reinstall.
- `docker-swarm/` — standalone Docker stack directories deployed on the Swarm cluster (`docker stack deploy -c compose.yaml <name>`):
  - `traefik/` — reverse proxy (pinned to `oci-amd-1`, host ports 80/443, IONOS DNS-01 ACME, file + Swarm providers, external `frontend` network)
  - `matomo/` — Matomo + MariaDB (pinned to `oci-arm-1`, external `frontend`/`backend` networks)
  - `whoami/` — test service (pinned to `oci-amd-2`, external `frontend` network)
- `pangolin/` — tracked sanitized copy of the Quick Install-generated Pangolin stack on `oci-arm-2` (host-level Docker Compose, **not** a Swarm stack): `docker-compose.yml`, `pangolin_config_backup.sh`, `backup/` systemd units, config templates (`config.example.yml`, `traefik/traefik_config.yml`, `traefik/dynamic_config.example.yml`), and a deep-dive `README.md`. Runtime secrets/state (`config.yml`, `key`, `db/`, `crowdsec/`, `acme.json`, logs) are host-only and ignored via `pangolin/.gitignore`.
- `runbook/` — operational procedures for handling Renovate image PRs: `matomo-upgrade.md` (including the Docker volume code-copy caveat), `traefik-upgrade.md`, and `whoami-upgrade.md`.
- `README.md` — authoritative architecture diagrams, provisioning procedure, and manual steps (Swarm init, overlay network creation, Traefik/Matomo operations).
- Root `Makefile` is stale (references a non-existent `update.yml`); use `ansible/Makefile` targets instead.

## Common commands

Terraform (from `terraform/`):
```shell
source .env          # provides TF_VAR_tenancy_ocid, TF_VAR_user_ocid, TF_VAR_fingerprint, TF_VAR_private_key_path
tofu init
tofu plan
tofu apply
```
`terraform/auto.sh` retries `tofu apply -auto-approve` in a loop (needed when OCI capacity for A1.Flex is unavailable).

Ansible (from `ansible/`, uses `uv`):
```shell
make init               # uv sync + ansible-galaxy install -r requirements.yml -p roles/
make os-upgrade
make configure-docker
make configure-iptables
# or: uv run ansible-playbook <playbook>
```

Docker Swarm (on a manager node, stack directory):
```shell
docker stack deploy -c compose.yaml <stack>
docker stack ps <stack>
```
Overlay networks `frontend` and `backend` are external and must be created once (`docker network create -d overlay --attachable frontend` / `backend`).

## Conventions and constraints

- Keep the Always Free limits intact: only `VM.Standard.A1.Flex` and `VM.Standard.E2.1.Micro` (validated in `variables.tf`); 2 ARM instances at 2 OCPU/12 GB and 2 AMD micro instances. Do not add NAT gateways (not available in Always Free).
- Terraform tags: use `merge(local.common_tags, var.additional_tags)` (plus subnet/instance tags where applicable). Keep resources in the `terraform` compartment.
- Instances ignore changes to `source_details[0].source_id` so new Ubuntu images don't force replacement; preserve that lifecycle rule.
- iptables rule order matters: rules are inserted at explicit `rule_num` positions before position 5's REJECT rule. When adding rules, keep numbering sequential and update both `group_vars/oci.yaml` (`input_rules`) and `host_vars/oci-arm-2.yaml` (`additional_input_rules`) as appropriate, then run `make configure-iptables`.
- When exposing a new port on an instance, update the OCI side (security list in `network.tf` or the Pangolin NSG) **and** the host iptables rules; both layers must allow it.
- Swarm stacks use `deploy.placement.constraints` on `node.hostname`; match the existing hostnames (`oci-arm-1`, `oci-arm-2`, `oci-amd-1`, `oci-amd-2`) and external networks. Traefik route labels use `ionos` certresolver and entrypoints `web`/`websecure`.
- Compartment destruction requires `enable_delete = true` on `oci_identity_compartment.tf-compartment`; don't add it unless the user asks to allow destroy.

## Gotchas

- `terraform/.env`, `terraform/terraform.tfstate*`, `.terraform/`, and `ansible/roles/` are untracked/gitignored (though state and `.env` exist locally). Never print or commit `.env` or state files. The repo tracks no actual secrets: the secret-named files in `docker-swarm/` (`matomo/*.secret`, `traefik/ionos-api-key`) are only placeholders; real values are supplied locally/out-of-band and must never be committed. Do not echo real secret values.
- Terraform state and the OCI provider are local; avoid running `destroy`/replacement operations without explicit confirmation.
- `ansible/inventory` has a typo on the `oci-amd-2` line: `ansbile_host=` instead of `ansible_host=`. Fix it if touching the inventory; flag it rather than relying on it.
- Root `Makefile` is obsolete; prefer `ansible/Makefile`.
- There are no automated tests or CI in this repo. Validate changes with `tofu fmt -check` / `tofu validate` (after `source .env` and `tofu init`) and `ansible-playbook --syntax-check` (or `uv run ansible-lint` if available) before proposing deployment commands.
- Secrets in Docker Swarm stacks use Docker secrets backed by local files (`./.mariadb-root-password.secret`, `./.matomo-mariadb-password.secret`, `./.db.secret`, `./ionos-api-key`); keep that pattern, and never inline plaintext secrets into compose files.
- Pangolin is a standalone host Compose stack on `oci-arm-2` (not Swarm) because Traefik must use `network_mode: service:gerbil`, which Swarm stacks do not support. Never commit its runtime `config.yml`, `config/key`, `config/db/`, CrowdSec state, ACME data, logs, or `config.tar.gz`; track only the sanitized templates in `pangolin/`.
