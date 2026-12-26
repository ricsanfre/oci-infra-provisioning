# OpenBao Auto-Unseal on OCI

## Overview

This guide sets up a two-tier OpenBao auto-unseal architecture on OCI Always Free:

- A small OpenBao **Transit unsealer** runs on `oci-amd-2`, pinned to that node.
- The unsealer's own seal is OCI KMS (`ocikms`), using Instance Principals via the OCI
  metadata service, with no static OCI API keys.
- Local OpenBao instances auto-unseal through the unsealer's Transit API over HTTPS,
  using a per-site periodic token and key.
- Traefik on `oci-amd-1` terminates TLS and exposes only the Transit encrypt/decrypt
  paths and token renewal endpoint.

Cost is €0 using an Always Free `DEFAULT` OCI Vault and a software-protected AES-256
key. Virtual private vaults are billable and are not used.

> **Security note:** The unsealer API is reachable on HTTPS through Traefik on the
> allowed paths. This is not a private endpoint. Access control relies on TLS, a
> narrow Traefik route, a least-privilege periodic token, and OpenBao policies.
> Restrict by source IP/mTLS and keep admin/auth endpoints off Traefik where possible.

---

## Architecture

```mermaid
flowchart TB
    LocalBao["Local OpenBao (seal: transit)"] -->|"HTTPS 443 + per-site Transit token"| Traefik["Traefik (oci-amd-1 / frontend overlay)"]
    Traefik -->|"http://openbao:8200"| OCIBao["OpenBao unsealer on oci-amd-2"]
    OCIBao <-->|"Instance Principals via IMDS"| IMDS["OCI IMDS (169.254.169.254)"]
    OCIBao <-->|"ocikms plugin: Encrypt / Decrypt"| KMS["OCI Vault (DEFAULT) + AES-256 key"]
```

### Components

| Component | Location | Responsibility |
|---|---|---|
| Local OpenBao | Per site (`home`, `homelab`, ...) | Stores local secrets; `seal "transit"` wraps its root key using the OCI unsealer |
| Traefik | `oci-amd-1` (Swarm, port 443) | Terminates TLS with the IONOS DNS-01 certificate resolver and routes only allowed paths |
| OpenBao unsealer | `oci-amd-2` (Swarm, pinned) | Runs the Transit secret engine and per-site Transit keys; uses `seal "ocikms"` |
| `ocikms` plugin | OpenBao unsealer container | External KMS plugin pinned by digest; authenticates to OCI KMS via instance principals |
| OCI Vault + key | OCI compartment `terraform` | Wraps/unwraps the unsealer's own root key; software-protected, Always Free |
| OCI IMDS | `169.254.169.254` on `oci-amd-2` | Supplies instance-principal credentials to the `ocikms` plugin |
| Raft data volume | `openbao_data` on `oci-amd-2` | Persistent encrypted state for the unsealer and all Transit keys |
| Audit log volume | `openbao_logs` on `oci-amd-2` | Persistent file audit log |

### Key hierarchy and unseal flow

There are two independent seal layers:

1. **OCI unsealer → OCI KMS (`ocikms` seal)**
   - The `ocikms` plugin obtains instance-principal credentials from IMDS and calls
     OCI KMS to wrap/unwrap the OCI OpenBao root key.
   - The OCI unsealer auto-unseals on startup. Initialization returns Shamir recovery
     keys (5 shares, threshold 3) for recovery/root-token generation, not unseal keys.
   - OCI IAM restricts key usage to the dynamic group matching the exact `oci-amd-2`
     instance OCID and the single KMS key OCID.

2. **Local OpenBao → OCI unsealer (`transit` seal)**
   - Each local OpenBao has its own root key, encrypted by its own Transit key
     (`local-autounseal-<site>`) via `transit/encrypt` and recovered via
     `transit/decrypt`.
   - Each site gets an orphan periodic token with permission only for its own key's
     encrypt/decrypt paths (plus default token self-renewal).
   - Transit key material is stored inside the OCI unsealer's raft storage protected by
     the `ocikms` seal. OCI KMS never exposes key material.

### Network path

```text
Local OpenBao
  -> DNS bao-transit.ricsanfre.com
  -> HTTPS 443 to Traefik on oci-amd-1
  -> OCI security list + host firewall allow 443
  -> Traefik Host + path match:
       /v1/transit/encrypt/local-autounseal-<site>
       /v1/transit/decrypt/local-autounseal-<site>
       /v1/auth/token/renew-self
  -> Swarm frontend overlay (10.0.1.0/24)
  -> openbao:8200 on oci-amd-2
```

- Port `8200` is never published on the host or OCI.
- OpenBao's listener is HTTP inside the isolated overlay; TLS terminates at Traefik.
- The unsealer container needs outbound HTTPS to `ghcr.io` (plugin download) and OCI
  KMS endpoints, plus HTTP to OCI IMDS `169.254.169.254:80`.
- `openbao_data` and `openbao_logs` are local Docker volumes pinned to `oci-amd-2`.

### Authentication and token renewal

- **Node → OCI KMS:** dynamic group `openbao-unsealer-dg` matches only the
  `oci-amd-2` instance OCID; IAM policy `openbao-unsealer-policy` allows `use keys`
  only for `oci_kms_key.openbao.id`.
- **Site → unsealer:** orphan periodic token per site (`period=720h`) using a policy
  with only that site's encrypt/decrypt paths. The default policy permits
  `auth/token/renew-self`, which the Transit seal calls automatically.
- **Operators:** local-only `userpass` accounts `admin` (scoped management) and
  `breakglass` (root-token generation only). Neither auth path is exposed through
  Traefik.
- **Bootstrap:** the initial root token is used only for first-time setup and is
  revoked after admin/break-glass access and site tokens are verified.

### Failure modes and dependencies

| Failure | Effect | Mitigation |
|---|---|---|
| Unsealer container down / OCI KMS unavailable | Local OpenBao cannot auto-unseal after restart; token renewal fails | Restart task, restore KMS connectivity, check `ocikms` logs |
| Traefik/DNS/TLS down | Local OpenBao cannot reach Transit or renew token | Restore Traefik/DNS; IONOS DNS-01 can issue cert without A record, clients still need DNS |
| Transit token revoked/expired | That site cannot unseal or renew | Create a new token for that site and update its secret |
| Unsealer raft volume lost | Transit keys lost; local instances cannot unseal | Restore raft backup; otherwise recreate Transit keys and re-seal sites |
| OCI KMS key deleted/disabled | Unsealer cannot start | Never delete/disable key; `prevent_destroy` is set; protect tenancy access |
| `oci-amd-2` lost | Unsealer and volumes unavailable | Recreate node, restore raft snapshot and stack |
| Local OpenBao host lost | Local data/seal state lost | Restore local data and site token; unsealer must still hold the key |

### Security boundaries

- No static OCI API keys exist on local hosts or in the repo.
- OCI KMS access is scoped to one instance and one key.
- OCI unsealer runs as non-root `openbao` user; UI disabled; legacy unauthenticated
  operator endpoints disabled.
- The public Transit endpoint is still internet-reachable. Use a least-privilege
  token per site and consider source-IP restriction, mTLS, and rate limiting.
- Any container on `oci-amd-2` that can reach `169.254.169.254` can obtain
  instance-principal credentials for that node. Do not co-locate untrusted workloads.
- `oci-amd-2` has 1 GB RAM; monitor memory usage.

---

## Implementation Plan

1. **Terraform** — add OCI KMS `DEFAULT` vault, software AES-256 key, exact-instance
   dynamic group, key-scoped IAM policy, and output; validate and apply.
2. **Ansible/host check** — validate connectivity to `oci-amd-2` and verify container
   IMDS reachability before changing any firewall.
3. **OpenBao stack** — create config (raft, `ocikms` plugin/seal, audit devices,
   secure listener defaults) and Swarm compose (pinned image, volumes, Traefik route).
4. **DNS/TLS + deploy** — point `bao-transit.ricsanfre.com` at Traefik, deploy the
   stack, verify plugin download and audit devices.
5. **Initialize and bootstrap (root still active)** — initialize with recovery output;
   enable Transit; create per-site keys, policies, and periodic tokens; create scoped
   admin/break-glass users; verify everything.
6. **Revoke root** — only after admin/break-glass and site access are verified; retain
   recovery shares offline.
7. **Local OpenBao** — configure each site's `seal "transit"` with its key name and
   token via environment; verify auto-unseal and renewal.
8. **Operations** — move secrets to secure storage, take/test raft snapshots, monitor
   audit/KMS/renewal health, and apply ongoing hardening.

---

## Prerequisites

- OCI credentials in `terraform/.env` with permission to manage compute, KMS, dynamic
  groups, and tenancy policies.
- Swarm cluster initialized (`oci-amd-1` manager) and external overlay network
  `frontend` created.
- SSH access to OCI nodes as `ubuntu` with `~/.ssh/id_rsa`.
- DNS control for `ricsanfre.com` (IONOS DNS-01 resolver is configured in Traefik).
- A secure local directory for bootstrap secrets:

```bash
export SECRETS_DIR="$HOME/.openbao-secrets"
mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"
umask 077
```

All secret files referenced below live in `$SECRETS_DIR`; move them to a password/secret
manager and remove the local copies after setup.

---

## Step 1 — Provision OCI KMS and IAM with Terraform

Add `terraform/kms.tf`:

```hcl
resource "oci_kms_vault" "openbao" {
  compartment_id = oci_identity_compartment.tf-compartment.id
  display_name   = "openbao-unseal-vault"
  vault_type     = "DEFAULT"
  freeform_tags  = merge(local.common_tags, var.additional_tags)

  lifecycle {
    prevent_destroy = true
  }
}

resource "oci_kms_key" "openbao" {
  compartment_id      = oci_identity_compartment.tf-compartment.id
  display_name        = "openbao-unseal-key"
  management_endpoint = oci_kms_vault.openbao.management_endpoint
  protection_mode     = "SOFTWARE"
  freeform_tags       = merge(local.common_tags, var.additional_tags)

  key_shape {
    algorithm = "AES"
    length    = 32
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "oci_identity_dynamic_group" "openbao_node" {
  compartment_id = var.tenancy_ocid
  name           = "openbao-unsealer-dg"
  description    = "Dynamic group for the OpenBao unsealer on oci-amd-2"
  matching_rule  = "instance.id = '${oci_core_instance.compute_instance["oci-amd-2"].id}'"
  freeform_tags  = merge(local.common_tags, var.additional_tags)
}

resource "oci_identity_policy" "openbao_kms" {
  compartment_id = var.tenancy_ocid
  name           = "openbao-unsealer-policy"
  description    = "Allow the OpenBao unsealer node to use the OpenBao KMS key"
  freeform_tags  = merge(local.common_tags, var.additional_tags)
  statements = [
    "Allow dynamic-group ${oci_identity_dynamic_group.openbao_node.name} to use keys in compartment id ${oci_identity_compartment.tf-compartment.id} where target.key.id = '${oci_kms_key.openbao.id}'"
  ]
}

output "openbao_kms_config" {
  description = "OCI KMS settings required by the OpenBao ocikms seal"
  value = {
    key_id              = oci_kms_key.openbao.id
    crypto_endpoint     = oci_kms_vault.openbao.crypto_endpoint
    management_endpoint = oci_kms_vault.openbao.management_endpoint
  }
}
```

Validate and apply:

```bash
cd terraform
source .env
tofu fmt -check
tofu validate
tofu plan
tofu apply
tofu output -json openbao_kms_config
```

The plan should only add the vault, key, dynamic group, and policy; it must not modify
or replace compute/network resources. Wait briefly for IAM propagation.

---

## Step 2 — Verify Ansible connectivity and OCI IMDS access

Validate Ansible connectivity:

```bash
cd ansible
uv run ansible -m ping oci-amd-2
uv run ansible-playbook --syntax-check configure-iptables.yml
```

Test IMDS from a temporary container on `oci-amd-2`:

```bash
ssh -i "$HOME/.ssh/id_rsa" ubuntu@oci-amd-2.oci.ricsanfre.com \
  'docker run --rm --network frontend alpine:3.20 sh -c \
   "wget -T 5 -O - --header \"Authorization: Bearer Oracle\" \
    http://169.254.169.254/opc/v2/instance/ | head -c 200"'
```

If this succeeds, **no firewall change is needed**. Do not add the original broad
`172.16.0.0/12` FORWARD rule; the Swarm overlay here uses `10.0.1.0/24`, and broad
metadata access exposes instance-principal credentials to other containers. If access
fails, extend `configure-iptables.yml` with a narrowly scoped rule only after
inspecting `iptables -S FORWARD`, `DOCKER-USER`, and the actual network interfaces.

---

## Step 3 — Create OpenBao config and Swarm stack

### `docker-swarm/openbao/config/openbao.hcl`

Use placeholders for OCI KMS values in the repository; fill them from
`tofu output -json openbao_kms_config` before deploying.

```hcl
ui = false

storage "raft" {
  path    = "/openbao/file"
  node_id = "openbao-unsealer-1"
}

listener "tcp" {
  address         = "0.0.0.0:8200"
  cluster_address = "0.0.0.0:8201"
  tls_disable     = true

  disable_unauthed_generate_root_endpoints = true
  disable_unauthed_rekey_endpoints         = true
}

api_addr     = "https://bao-transit.ricsanfre.com"
cluster_addr = "http://127.0.0.1:8201"

plugin_directory     = "/openbao/plugins"
plugin_auto_download = true

plugin "kms" "ocikms" {
  image = "ghcr.io/openbao/openbao-plugin-kms-oci:v0.1.1@sha256:dd666ab68d9ce404e0405a7c4456adb96599c7e53aeb653a089eff6fc535ce67"
}

seal "ocikms" {
  key_id              = "<key_id from tofu output>"
  crypto_endpoint     = "<crypto_endpoint from tofu output>"
  management_endpoint = "<management_endpoint from tofu output>"
  auth_type_api_key   = "false"
}

audit "file" "file" {
  options {
    file_path = "/openbao/logs/audit.log"
    mode      = "0600"
  }
}

audit "file" "stdout" {
  options {
    file_path = "stdout"
  }
}
```

Notes:

- OpenBao 2.7 removed `storage "file"`; integrated `raft` is used instead.
- `ocikms` is an external plugin in 2.7; pin it by version and digest.
- `/openbao/plugins` is created in the writable container layer at startup. Do not
  mount a root-owned volume there.
- Audit devices are declarative `audit` stanzas; two devices ensure requests can
  continue if one fails non-blockingly.

### `docker-swarm/openbao/compose.yaml`

```yaml
services:
  openbao:
    image: openbao/openbao:2.7.4
    command:
      - /bin/sh
      - -c
      - "mkdir -p /openbao/plugins && exec bao server -config=/openbao/config"
    cap_add:
      - IPC_LOCK
    environment:
      BAO_ADDR: "http://127.0.0.1:8200"
    configs:
      - source: openbao_hcl
        target: /openbao/config/openbao.hcl
    volumes:
      - openbao_data:/openbao/file
      - openbao_logs:/openbao/logs
    networks:
      - frontend
    deploy:
      mode: replicated
      replicas: 1
      placement:
        constraints:
          - node.hostname == oci-amd-2
      restart_policy:
        condition: on-failure
      labels:
        - "traefik.enable=true"
        - "traefik.swarm.network=frontend"
        - "traefik.http.routers.openbao.rule=Host(`bao-transit.ricsanfre.com`) && (PathPrefix(`/v1/transit/encrypt/local-autounseal-`) || PathPrefix(`/v1/transit/decrypt/local-autounseal-`) || Path(`/v1/auth/token/renew-self`))"
        - "traefik.http.routers.openbao.entrypoints=websecure"
        - "traefik.http.routers.openbao.tls=true"
        - "traefik.http.routers.openbao.tls.certresolver=ionos"
        - "traefik.http.services.openbao.loadbalancer.server.port=8200"

configs:
  openbao_hcl:
    file: ./config/openbao.hcl

volumes:
  openbao_data:
  openbao_logs:

networks:
  frontend:
    external: true
```

- Traefik certificate resolver is `ionos` (only resolver configured in this repo).
- The route allows per-site key names with prefix `local-autounseal-` plus token
  renewal. OpenBao policies still enforce which key each token can use.

---

## Step 4 — Configure DNS/TLS and deploy the stack

Create the DNS A record:

```text
bao-transit.ricsanfre.com  A  <oci-amd-1/Traefik public IP>
```

Verify DNS/TLS and deploy:

```bash
dig +short bao-transit.ricsanfre.com A
curl -sS -m 15 -D - https://bao-transit.ricsanfre.com/v1/auth/token/renew-self \
  -o /tmp/bao-route.txt
# Before initialization, expect 503 {"errors":["Vault is sealed"]}

echo | openssl s_client -connect bao-transit.ricsanfre.com:443 \
  -servername bao-transit.ricsanfre.com 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates

rsync -az -e "ssh -i $HOME/.ssh/id_rsa -o StrictHostKeyChecking=no" \
  docker-swarm/openbao/ ubuntu@oci-amd-1.oci.ricsanfre.com:/home/ubuntu/DOCKER/openbao/

cd ansible
uv run ansible oci-amd-1 -b -m shell -a \
  "cd /home/ubuntu/DOCKER/openbao && docker stack deploy -c compose.yaml openbao"
uv run ansible oci-amd-1 -b -m shell -a "docker stack ps openbao"
uv run ansible oci-amd-1 -b -m shell -a \
  "docker service logs --tail 80 openbao_openbao 2>&1"
```

Confirm logs show plugin download, `Auto Seal: ocikms ... principal_type: "instance"`,
`Storage: raft`, and both audit backends `file/` and `stdout/`.

---

## Step 5 — Initialize OpenBao (keep root token active for bootstrap)

Capture initialization output securely; do not print it:

```bash
ssh -i "$HOME/.ssh/id_rsa" -o StrictHostKeyChecking=no \
  ubuntu@oci-amd-2.oci.ricsanfre.com \
  'CID=$(docker ps -q -f name=openbao_openbao); test -n "$CID"; \
   docker exec "$CID" bao operator init -format=json' \
  > "$SECRETS_DIR/openbao-unsealer-init.json"

chmod 600 "$SECRETS_DIR/openbao-unsealer-init.json"
jq -e 'has("root_token") and (.recovery_keys_b64 | length > 0)' \
  "$SECRETS_DIR/openbao-unsealer-init.json" >/dev/null

ssh -i "$HOME/.ssh/id_rsa" ubuntu@oci-amd-2.oci.ricsanfre.com \
  'CID=$(docker ps -q -f name=openbao_openbao); docker exec "$CID" bao status'
```

Expected: `Seal Type: ocikms`, `Initialized: true`, `Sealed: false`,
`Storage Type: raft`, recovery shares 5 / threshold 3. Keep the root token available
locally only until Step 7 completes:

```bash
ROOT=$(jq -r '.root_token' "$SECRETS_DIR/openbao-unsealer-init.json")
```

Do not revoke the root token until admin/break-glass users and site tokens are
created and verified.

---

## Step 6 — Create per-site Transit keys, policies, and tokens

Choose site names (`home` and `homelab` are examples):

```bash
SITES="home homelab"

for site in $SITES; do
  cat > "$SECRETS_DIR/local-autounseal-$site.hcl" <<EOF
path "transit/encrypt/local-autounseal-$site" {
  capabilities = ["update"]
}
path "transit/decrypt/local-autounseal-$site" {
  capabilities = ["update"]
}
EOF
  chmod 600 "$SECRETS_DIR/local-autounseal-$site.hcl"
done
```

Enable Transit on the unsealer and create each site's key and policy using the active
root token over stdin:

```bash
printf '%s\n' "$ROOT" | \
ssh -i "$HOME/.ssh/id_rsa" -o StrictHostKeyChecking=no \
  ubuntu@oci-amd-2.oci.ricsanfre.com \
  "read -r BAO_ROOT; CID=\$(docker ps -q -f name=openbao_openbao); \
   docker exec -e BAO_TOKEN=\$BAO_ROOT \$CID bao secrets enable transit || true"

for site in $SITES; do
  POLICY_B64=$(base64 -w0 "$SECRETS_DIR/local-autounseal-$site.hcl")
  printf '%s\n' "$ROOT" | \
  ssh -i "$HOME/.ssh/id_rsa" -o StrictHostKeyChecking=no \
    ubuntu@oci-amd-2.oci.ricsanfre.com \
    "read -r BAO_ROOT; CID=\$(docker ps -q -f name=openbao_openbao); \
     echo $POLICY_B64 | base64 -d | \
       docker exec -i -e BAO_TOKEN=\$BAO_ROOT \$CID sh -c 'cat > /tmp/local-autounseal-$site.hcl'; \
     docker exec -e BAO_TOKEN=\$BAO_ROOT \$CID sh -c '\
       bao write -f transit/keys/local-autounseal-$site && \
       bao policy write local-autounseal-$site /tmp/local-autounseal-$site.hcl'"
done
```

Create one periodic orphan token per site:

```bash
for site in $SITES; do
  printf '%s\n' "$ROOT" | \
  ssh -i "$HOME/.ssh/id_rsa" -o StrictHostKeyChecking=no \
    ubuntu@oci-amd-2.oci.ricsanfre.com \
    "read -r BAO_ROOT; CID=\$(docker ps -q -f name=openbao_openbao); \
     docker exec -e BAO_TOKEN=\$BAO_ROOT \$CID \
       bao token create -format=json \
         -policy=local-autounseal-$site -period=720h -orphan \
         -display-name=local-openbao-$site" \
    > "$SECRETS_DIR/openbao-transit-token-$site.json"
  chmod 600 "$SECRETS_DIR/openbao-transit-token-$site.json"
  jq -e '.auth.client_token | length > 0' \
    "$SECRETS_DIR/openbao-transit-token-$site.json" >/dev/null
  jq -r '.auth.client_token' \
    "$SECRETS_DIR/openbao-transit-token-$site.json" \
    > "$SECRETS_DIR/openbao-transit-token-$site.txt"
  chmod 600 "$SECRETS_DIR/openbao-transit-token-$site.txt"
done
```

Each token receives the `default` policy (including `auth/token/renew-self`) and the
site policy; it can encrypt/decrypt only its own Transit key.

### Token renewal and expiry

The site tokens are orphan periodic tokens with a 720h period and no explicit maximum
TTL. With `disable_renewal = "false"` in the local `seal "transit"` config, the Transit
seal automatically calls `auth/token/renew-self`; each successful renewal resets the
TTL to 720h. Therefore, **no monthly manual renewal is required while local OpenBao is
running and able to reach `bao-transit.ricsanfre.com`**.

A token expires if local OpenBao is stopped, or cannot reach/renew against the
unsealer, for longer than 720h; if the token is revoked; or if renewal permission is
removed. To replace an expired site token:

```bash
# On the workstation, using the secure admin credentials file:
ADMIN_PASS=$(sed -n 's/^password=//p' "$SECRETS_DIR/openbao-admin-credentials.txt")
SITE="home"   # change per site

printf '%s\n' "$ADMIN_PASS" | \
ssh -i "$HOME/.ssh/id_rsa" -o StrictHostKeyChecking=no \
  ubuntu@oci-amd-2.oci.ricsanfre.com \
  "read -r ADMIN_PASS; CID=\$(docker ps -q -f name=openbao_openbao); \
   docker exec -e ADMIN_PASS=\$ADMIN_PASS \$CID sh -c '\
     T=\$(bao login -no-store -token-only -method=userpass \
           username=admin password=\"\$ADMIN_PASS\") || exit 1; \
     BAO_TOKEN=\"\$T\" bao token create -format=json \
       -policy=local-autounseal-$SITE -period=720h -orphan \
       -display-name=local-openbao-$SITE'" \
  > "$SECRETS_DIR/openbao-transit-token-$SITE.json"

chmod 600 "$SECRETS_DIR/openbao-transit-token-$SITE.json"
jq -e '.auth.client_token | length > 0' \
  "$SECRETS_DIR/openbao-transit-token-$SITE.json" >/dev/null
jq -r '.auth.client_token' \
  "$SECRETS_DIR/openbao-transit-token-$SITE.json" \
  > "$SECRETS_DIR/openbao-transit-token-$SITE.txt"
chmod 600 "$SECRETS_DIR/openbao-transit-token-$SITE.txt"
```

Then update the local OpenBao environment variable with the new token and restart
local OpenBao. Verify it auto-unseals and that renewal succeeds. If the old token has
not yet expired, revoke it after switching by accessor:

```bash
# Using an admin session inside the unsealer container:
bao token revoke-accessor "<old-token-accessor>"
```

The accessor can be read from the old token metadata JSON (`.auth.accessor`).

---

## Step 7 — Create admin and break-glass access, verify, then revoke root

Create the admin policy (`$SECRETS_DIR/openbao-transit-admin.hcl`):

```hcl
# Day-to-day administration of the OpenBao Transit unsealer.
# No root, audit-device, generate-root, raw-storage, or raft access.

path "transit/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "sys/policies/acl" {
  capabilities = ["read", "list"]
}
path "sys/policies/acl/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "auth/token/create" {
  capabilities = ["update"]
}
path "auth/token/create-orphan" {
  capabilities = ["update"]
}
path "auth/token/lookup" {
  capabilities = ["update"]
}
path "auth/token/lookup-accessor" {
  capabilities = ["update"]
}
path "auth/token/revoke" {
  capabilities = ["update"]
}
path "auth/token/revoke-accessor" {
  capabilities = ["update"]
}
path "auth/token/accessors" {
  capabilities = ["read", "list"]
}
```

Create the break-glass policy (`$SECRETS_DIR/breakglass-initiator.hcl`):

```hcl
path "sys/generate-root-token/*" {
  capabilities = ["create", "read", "update", "delete"]
}
```

Generate random passwords, store local credential files, and create `userpass`
accounts while root is still active:

```bash
ADMIN_PASS=$(openssl rand -hex 24)
BG_PASS=$(openssl rand -hex 24)

cat > "$SECRETS_DIR/openbao-admin-credentials.txt" <<EOF
auth_method=userpass
username=admin
password=$ADMIN_PASS
address=http://127.0.0.1:8200 (inside the OpenBao container; not exposed through Traefik)
policy=openbao-transit-admin
token_ttl=1h
token_max_ttl=8h
EOF

cat > "$SECRETS_DIR/openbao-breakglass-credentials.txt" <<EOF
auth_method=userpass
username=breakglass
password=$BG_PASS
address=http://127.0.0.1:8200 (inside the OpenBao container; not exposed through Traefik)
policy=breakglass-initiator
token_ttl=30m
token_max_ttl=2h
EOF

chmod 600 "$SECRETS_DIR"/openbao-*-credentials.txt

ADMIN_POLICY_B64=$(base64 -w0 "$SECRETS_DIR/openbao-transit-admin.hcl")
BG_POLICY_B64=$(base64 -w0 "$SECRETS_DIR/breakglass-initiator.hcl")

printf '%s\n%s\n%s\n' "$ROOT" "$ADMIN_PASS" "$BG_PASS" | \
ssh -i "$HOME/.ssh/id_rsa" -o StrictHostKeyChecking=no \
  ubuntu@oci-amd-2.oci.ricsanfre.com \
  "read -r BAO_ROOT; read -r ADMIN_PASS; read -r BG_PASS; \
   CID=\$(docker ps -q -f name=openbao_openbao); \
   echo $ADMIN_POLICY_B64 | base64 -d | \
     docker exec -i -e BAO_TOKEN=\$BAO_ROOT \$CID sh -c 'cat > /tmp/openbao-transit-admin.hcl'; \
   echo $BG_POLICY_B64 | base64 -d | \
     docker exec -i -e BAO_TOKEN=\$BAO_ROOT \$CID sh -c 'cat > /tmp/breakglass-initiator.hcl'; \
   docker exec -e BAO_TOKEN=\$BAO_ROOT \$CID sh -c '\
     bao policy write openbao-transit-admin /tmp/openbao-transit-admin.hcl && \
     bao policy write breakglass-initiator /tmp/breakglass-initiator.hcl && \
     bao auth enable userpass'; \
   docker exec -i -e BAO_TOKEN=\$BAO_ROOT -e ADMIN_PASS=\$ADMIN_PASS -e BG_PASS=\$BG_PASS \$CID sh -c '\
     bao write auth/userpass/users/admin password=\"\$ADMIN_PASS\" \
       token_policies=\"openbao-transit-admin\" token_ttl=1h token_max_ttl=8h && \
     bao write auth/userpass/users/breakglass password=\"\$BG_PASS\" \
       token_policies=\"breakglass-initiator\" token_ttl=30m token_max_ttl=2h'"
```

### Create the raft snapshot backup policy and token

The scheduled backup script uses a dedicated periodic token that can only read raft
snapshots. It renews itself on each run. Create the policy and token while the root
token is still active:

```bash
cat > "$SECRETS_DIR/openbao-raft-snapshot.hcl" <<'EOF'
path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}
EOF
chmod 600 "$SECRETS_DIR/openbao-raft-snapshot.hcl"

SNAPSHOT_POLICY_B64=$(base64 -w0 "$SECRETS_DIR/openbao-raft-snapshot.hcl")
printf '%s\n' "$ROOT" | \
ssh -i "$HOME/.ssh/id_rsa" -o StrictHostKeyChecking=no \
  ubuntu@oci-amd-2.oci.ricsanfre.com \
  "read -r BAO_ROOT; CID=\$(docker ps -q -f name=openbao_openbao); \
   echo $SNAPSHOT_POLICY_B64 | base64 -d | \
     docker exec -i -e BAO_TOKEN=\$BAO_ROOT \$CID sh -c 'cat > /tmp/openbao-raft-snapshot.hcl'; \
   docker exec -e BAO_TOKEN=\$BAO_ROOT \$CID sh -c '\
     bao policy write openbao-raft-snapshot /tmp/openbao-raft-snapshot.hcl && \
     bao token create -format=json \
       -policy=openbao-raft-snapshot -period=720h -orphan \
       -display-name=openbao-raft-snapshot-backup'" \
  > "$SECRETS_DIR/openbao-raft-snapshot-token.json"
chmod 600 "$SECRETS_DIR/openbao-raft-snapshot-token.json"
jq -e '.auth.client_token | length > 0' \
  "$SECRETS_DIR/openbao-raft-snapshot-token.json" >/dev/null
jq -r '.auth.client_token' \
  "$SECRETS_DIR/openbao-raft-snapshot-token.json" \
  > "$SECRETS_DIR/openbao-raft-snapshot-token.txt"
chmod 600 "$SECRETS_DIR/openbao-raft-snapshot-token.txt"
```

### Verify audit, admin/break-glass separation, and public site access

Check audit devices and log file:

```bash
printf '%s\n' "$ROOT" | \
ssh -i "$HOME/.ssh/id_rsa" -o StrictHostKeyChecking=no \
  ubuntu@oci-amd-2.oci.ricsanfre.com \
  "read -r BAO_ROOT; CID=\$(docker ps -q -f name=openbao_openbao); \
   docker exec -e BAO_TOKEN=\$BAO_ROOT \$CID bao audit list; \
   docker exec \$CID sh -c 'wc -l /openbao/logs/audit.log'"
```

Expected: `file/` and `stdout/` listed and `/openbao/logs/audit.log` exists/grows.

Verify admin can manage Transit keys but cannot generate root, and break-glass can
query root-generation status but cannot access Transit:

```bash
printf '%s\n%s\n%s\n' "$ROOT" "$ADMIN_PASS" "$BG_PASS" | \
ssh -i "$HOME/.ssh/id_rsa" -o StrictHostKeyChecking=no \
  ubuntu@oci-amd-2.oci.ricsanfre.com \
  "read -r BAO_ROOT; read -r ADMIN_PASS; read -r BG_PASS; \
   CID=\$(docker ps -q -f name=openbao_openbao); \
   docker exec -e ADMIN_PASS=\$ADMIN_PASS \$CID sh -c '\
     T=\$(bao login -no-store -token-only -method=userpass \
           username=admin password=\"\$ADMIN_PASS\") || exit 1; \
     echo ADMIN_LOGIN_OK; \
     BAO_TOKEN=\"\$T\" bao list transit/keys; \
     if BAO_TOKEN=\"\$T\" bao operator generate-root -status >/dev/null 2>&1; then \
       echo ADMIN_ROOT_GEN_UNEXPECTEDLY_ALLOWED; exit 1; \
     else echo ADMIN_ROOT_GEN_DENIED; fi'; \
   docker exec -e BG_PASS=\$BG_PASS \$CID sh -c '\
     T=\$(bao login -no-store -token-only -method=userpass \
           username=breakglass password=\"\$BG_PASS\") || exit 1; \
     echo BREAKGLASS_LOGIN_OK; \
     BAO_TOKEN=\"\$T\" bao operator generate-root -status -format=json | \
       grep -E \"started|progress|required\"; \
     if BAO_TOKEN=\"\$T\" bao list transit/keys >/dev/null 2>&1; then \
       echo BREAKGLASS_TRANSIT_UNEXPECTEDLY_ALLOWED; exit 1; \
     else echo BREAKGLASS_TRANSIT_DENIED; fi'"
```

Verify each site token works through public HTTPS and cannot use another site's key:

```bash
for site in $SITES; do
  TOKEN=$(cat "$SECRETS_DIR/openbao-transit-token-$site.txt")
  KEY="local-autounseal-$site"
  CT=$(curl -fsS -m 10 -H "X-Vault-Token: $TOKEN" \
    -H 'Content-Type: application/json' -d '{"plaintext":"dGVzdA=="}' \
    "https://bao-transit.ricsanfre.com/v1/transit/encrypt/$KEY" | jq -r '.data.ciphertext')
  PT=$(curl -fsS -m 10 -H "X-Vault-Token: $TOKEN" \
    -H 'Content-Type: application/json' -d "{\"ciphertext\":\"$CT\"}" \
    "https://bao-transit.ricsanfre.com/v1/transit/decrypt/$KEY" | jq -r '.data.plaintext')
  test "$PT" = "dGVzdA==" && echo "PUBLIC_${site}_OK"
done
```

Cross-key access should return 403.

### Revoke the initial root token

Only after the checks above pass:

```bash
printf '%s\n' "$ROOT" | \
ssh -i "$HOME/.ssh/id_rsa" -o StrictHostKeyChecking=no \
  ubuntu@oci-amd-2.oci.ricsanfre.com \
  "read -r BAO_ROOT; CID=\$(docker ps -q -f name=openbao_openbao); \
   docker exec -e BAO_TOKEN=\$BAO_ROOT \$CID bao token revoke -self; \
   docker exec \$CID rm -f /tmp/local-autounseal-*.hcl \
     /tmp/openbao-raft-snapshot.hcl \
     /tmp/openbao-transit-admin.hcl /tmp/breakglass-initiator.hcl"

jq 'del(.root_token)' "$SECRETS_DIR/openbao-unsealer-init.json" \
  > "$SECRETS_DIR/openbao-unsealer-recovery.json"
chmod 600 "$SECRETS_DIR/openbao-unsealer-recovery.json"
rm -f "$SECRETS_DIR/openbao-unsealer-init.json"
unset ROOT
```

Verify final status and audit log persistence:

```bash
ssh -i "$HOME/.ssh/id_rsa" ubuntu@oci-amd-2.oci.ricsanfre.com \
  'CID=$(docker ps -q -f name=openbao_openbao); \
   docker exec "$CID" bao status | grep -E "Initialized|Sealed|Storage Type"; \
   docker exec "$CID" sh -c "wc -l /openbao/logs/audit.log"'
```

Expected: `Initialized: true`, `Sealed: false`, `Storage Type: raft`.

---

## Step 8 — Configure local OpenBao instances

For each site, configure local OpenBao (`config.hcl`):

```hcl
seal "transit" {
  address         = "https://bao-transit.ricsanfre.com"
  disable_renewal = "false"
  key_name        = "local-autounseal-home"   # or local-autounseal-homelab
  mount_path      = "transit/"
}
```

Supply the corresponding periodic token through the environment, never in committed
configuration:

```bash
export VAULT_TRANSIT_SEAL_TOKEN="<contents of openbao-transit-token-home.txt>"
# homelab: VAULT_TRANSIT_SEAL_TOKEN="<contents of openbao-transit-token-homelab.txt>"
```

Start/restart local OpenBao and verify it auto-unseals and renews its token. If the
transit key name changes, update both local config and the Traefik path rule.

---

## Step 9 — Secure secrets, backups, and ongoing operations

Move these files from `$SECRETS_DIR` to a password/secret manager:

```text
openbao-unsealer-recovery.json        # 5 recovery shares, threshold 3
openbao-transit-token-<site>.txt/.json
openbao-raft-snapshot-token.txt/.json
openbao-admin-credentials.txt
openbao-breakglass-credentials.txt
```

Policy HCL files are not secrets and may stay with the repository/backup:

```text
local-autounseal-<site>.hcl
openbao-raft-snapshot.hcl
openbao-transit-admin.hcl
breakglass-initiator.hcl
```

### Automated raft snapshots

The repository includes `docker-swarm/openbao/openbao_raft_snapshot.sh`, systemd
service/timer files under `docker-swarm/openbao/backup/`, and the Ansible playbook
`ansible/configure-openbao-backup.yml`. The timer runs daily at 03:30 (with a random
delay and `Persistent=true`), renews its periodic token, writes snapshots to
`/var/backups/openbao`, and retains 30 days while always keeping at least 5 newest
snapshots.

Install the snapshot token on `oci-amd-2` (root-only file):

```bash
ssh -i "$HOME/.ssh/id_rsa" ubuntu@oci-amd-2.oci.ricsanfre.com \
  'sudo install -d -m 0700 -o root -g root /etc/openbao-backup && \
   sudo sh -c "umask 077; cat > /etc/openbao-backup/token"' \
  < "$SECRETS_DIR/openbao-raft-snapshot-token.txt"
```

Install the script, systemd timer, and enable it:

```bash
cd ansible
make configure-openbao-backup
uv run ansible oci-amd-2 -b -m shell -a \
  "systemctl list-timers openbao-raft-snapshot.timer --no-pager"
```

Run one snapshot immediately and verify:

```bash
uv run ansible oci-amd-2 -b -m shell -a \
  "systemctl start openbao-raft-snapshot.service && \
   ls -lh /var/backups/openbao && tail -20 /var/log/openbao-backup.log"
```

Optional settings can be placed in `/etc/openbao-backup/openbao-backup.env` (root-only
environment file read by the service), for example:

```bash
OPENBAO_BACKUP_DIR=/var/backups/openbao
OPENBAO_BACKUP_RETENTION_DAYS=30
OPENBAO_BACKUP_MIN_BACKUPS=5
# Optional off-host copy hook; SNAPSHOT_FILE is exported:
# OPENBAO_BACKUP_SYNC_CMD='scp "$SNAPSHOT_FILE" backup-host:/backups/openbao/'
```

Copy snapshots off-host and verify restore in a test environment. The unsealer raft
snapshot contains the Transit key hierarchy and requires the same OCI KMS key and
OpenBao version to restore. If the periodic snapshot token is not renewed for longer
than 720h (for example, the timer is disabled for a month), create a replacement token
using the admin/break-glass procedure and update `/etc/openbao-backup/token`.

Manual snapshot fallback (requires a suitable token or temporary root session):

```bash
ssh -i "$HOME/.ssh/id_rsa" ubuntu@oci-amd-2.oci.ricsanfre.com \
  'CID=$(docker ps -q -f name=openbao_openbao); \
   docker exec -e BAO_TOKEN "$CID" bao operator raft snapshot save \
     /openbao/logs/snapshot-$(date +%F).snap'
# docker cp the snapshot out and verify restore in a test environment.
```

Ongoing controls:

- Rotate Transit keys independently per site; keep old versions available for decrypt.
- Ship `/openbao/logs/audit.log` and stdout audit logs off-host; protect them from
  tampering and monitor failures.
- Rotate local `admin` and `breakglass` passwords; keep break-glass credentials
  offline and separate from recovery shares.
- Never delete/disable the OCI KMS key, old key versions, or old Transit key versions.
- Limit `bao-transit.ricsanfre.com` by source IP/mTLS and rate limiting where possible.
- Keep `oci-amd-2` free of untrusted containers (IMDS access grants instance principal).
- Monitor `oci-amd-2` memory (1 GB) and OpenBao seal/KMS/renewal logs.
- Monitor `tofu plan` drift; run OS and image updates deliberately.

---

## Adding a New Site Later

Using the `admin` account (local login from inside the container or SSH):

```bash
SITE="newsite"
CID=$(docker ps -q -f name=openbao_openbao)

# Local-only admin login; password from secure storage.
docker exec -it "$CID" bao login -method=userpass username=admin
```

Then, with `BAO_TOKEN` from that login:

```bash
bao write -f transit/keys/local-autounseal-$SITE
cat > /tmp/local-autounseal-$SITE.hcl <<EOF
path "transit/encrypt/local-autounseal-$SITE" {
  capabilities = ["update"]
}
path "transit/decrypt/local-autounseal-$SITE" {
  capabilities = ["update"]
}
EOF
docker exec -i "$CID" sh -c 'cat > /tmp/local-autounseal-$SITE.hcl' \
  < /tmp/local-autounseal-$SITE.hcl
docker exec -e BAO_TOKEN="$BAO_TOKEN" "$CID" \
  bao policy write local-autounseal-$SITE /tmp/local-autounseal-$SITE.hcl
docker exec -e BAO_TOKEN="$BAO_TOKEN" "$CID" \
  bao token create -format=json \
    -policy=local-autounseal-$SITE -period=720h -orphan \
    -display-name=local-openbao-$SITE \
  > "$SECRETS_DIR/openbao-transit-token-$SITE.json"
```

Save the token securely, configure local OpenBao with
`key_name = "local-autounseal-$SITE"`, and confirm the Traefik prefix rule still
allows the key name.

---

## Administrative Reference

### Recovery / break-glass procedure

Use the `breakglass` user and a quorum of recovery shares to mint a temporary root
token. The legacy unauthenticated generate-root endpoint remains disabled; OpenBao
uses the authenticated `/sys/generate-root-token/*` endpoints.

```bash
CID=$(docker ps -q -f name=openbao_openbao)

# Local-only interactive login; password from secure storage.
docker exec -it "$CID" bao login -method=userpass username=breakglass

# Inside the container session:
OTP=$(bao operator generate-root -generate-otp)
bao operator generate-root -init -otp="$OTP"
# Record the NONCE and submit 3 different recovery shares, e.g.:
#   jq -r '.recovery_keys_b64[0]' recovery.json | \
#     bao operator generate-root -nonce="$NONCE" -
# Repeat with shares 1 and 2 until Complete: true; capture ENCODED_TOKEN:
bao operator generate-root -decode="$ENCODED_TOKEN" -otp="$OTP"
```

Use the temporary root token only for the required task, then revoke it:

```bash
bao token revoke "$TEMP_ROOT_TOKEN"
```

Recovery shares are stored in `openbao-unsealer-recovery.json`; keep them offline and
split custody according to your recovery policy. The `breakglass` user cannot manage
Transit keys, and the `admin` user cannot generate root.

### Audit logging

- `file/` writes JSON audit records to `/openbao/logs/audit.log` on the persistent
  `openbao_logs` volume.
- `stdout/` writes audit records to the Swarm service log.
- Audit failures can block requests; monitor both outputs and rotate/ship the file
  log to storage administrators cannot tamper with.

### Useful policy definitions

See Step 7 for `openbao-transit-admin.hcl` and `breakglass-initiator.hcl`, and Step 6
for per-site `local-autounseal-<site>.hcl`.

---

## Unsealer Outage and Recovery Runbooks

The local OpenBao instances cannot decrypt their root keys without the OCI unsealer's
Transit keys. Local recovery keys authorize root-token/rekey operations once a server
is unsealed; they are **not** a fallback unseal mechanism. Keep the unsealer healthy,
back up its raft data, and protect the OCI KMS key.

### Runbook 1 — Unsealer service/container down or unhealthy

1. **Do not restart or stop any currently running, unsealed local OpenBao.** It
   continues serving existing requests while the unsealer is unavailable; token
   renewal may fail, but it should be left running until the unsealer is restored.

2. Check the unsealer from the Swarm manager:

   ```bash
   cd ansible
   uv run ansible oci-amd-1 -b -m shell -a \
     "docker stack ps openbao; docker service logs --tail 100 openbao_openbao 2>&1"
   ```

3. Check the unsealer container and seal status on `oci-amd-2`:

   ```bash
   ssh -i "$HOME/.ssh/id_rsa" ubuntu@oci-amd-2.oci.ricsanfre.com \
     'CID=$(docker ps -q -f name=openbao_openbao); \
      test -n "$CID" && docker exec "$CID" bao status'
   ```

   Look for `ocikms` plugin errors, Kubernetes/OCI KMS authorization errors, or
   container restart loops. Verify the OCI KMS key is enabled, the dynamic group still
   matches `oci-amd-2`'s instance OCID, and the IAM policy still targets that key.
   `cd terraform && tofu plan` can show drift, but do not recreate the vault/key.

4. Restart the service if the task is unhealthy:

   ```bash
   uv run ansible oci-amd-1 -b -m shell -a \
     "docker service update --force openbao_openbao"
   ```

5. Once the unsealer is running and unsealed, verify a site token can encrypt/decrypt
   through `https://bao-transit.ricsanfre.com`. Restart any local OpenBao that is
   sealed or was restarted during the outage; it should auto-unseal. If a local token
   expired while the unsealer was unavailable, replace it as described in Step 6
   ("Token renewal and expiry") before restarting local OpenBao.

### Runbook 2 — OCI KMS or IAM failure

Symptoms include unsealer logs with `NotAuthorizedOrNotFound` or plugin startup
failure. Check:

- OCI Vault/key state: the key must remain enabled and not deleted; `prevent_destroy`
  is set in Terraform.
- Dynamic group `openbao-unsealer-dg` matches the exact current `oci-amd-2` instance
  OCID (important after instance replacement).
- Policy `openbao-unsealer-policy` still grants `use keys` in the compartment with
  `where target.key.id = '<key OCID>'`.
- IAM changes can take a short time to propagate.

Restore the IAM permission/key state, then restart the unsealer and confirm it
auto-unseals via `ocikms`. If the OCI KMS key has been permanently deleted/purged, the
unsealer's raft data and all Transit keys are unrecoverable; restore from a raft
snapshot if the KMS key is still usable, otherwise see Runbook 6.

### Runbook 3 — DNS, Traefik, or network outage only

Test the public path from the local network:

```bash
dig +short bao-transit.ricsanfre.com A
curl -sS -m 10 -D - https://bao-transit.ricsanfre.com/v1/auth/token/renew-self \
  -o /tmp/bao-route.txt
echo | openssl s_client -connect bao-transit.ricsanfre.com:443 \
  -servername bao-transit.ricsanfre.com 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
```

Check Traefik on `oci-amd-1`:

```bash
uv run ansible oci-amd-1 -b -m shell -a \
  "docker stack ps traefik; docker service logs --tail 80 traefik_traefik 2>&1"
```

Restore DNS/Traefik/TLS. Local OpenBao that remained running does not need a restart;
verify its token renewal resumes. Restart only local instances that are sealed and
waiting for the unsealer.

### Runbook 4 — Transit token expired or revoked

Use the `admin` local login to create a replacement token for the affected site (see
"Token renewal and expiry" in Step 6), update `VAULT_TRANSIT_SEAL_TOKEN` on the local
host, and restart local OpenBao. If the old token is still active, revoke its accessor
after switching. The existing Transit key on the unsealer does not need to be changed.

### Runbook 5 — Unsealer raft volume lost or node replacement

A raft snapshot contains the unsealer's encrypted data, including all Transit keys,
but it can only be decrypted with the **same OCI KMS key** (same `key_id` and seal
configuration) and requires a compatible OpenBao version.

1. Prepare the replacement node/volume (or fresh volume on `oci-amd-2`) with the same
   `openbao.hcl` seal configuration, plugin image/digest, and stack placement. If the
   instance OCID changed, update the Terraform dynamic group matching rule and apply
   IAM changes; wait for propagation.
2. Start the OpenBao stack with an **empty** raft data volume. It comes up
   uninitialized; initialize this temporary target using auto-unseal and keep its
   temporary root token available for the restore operation. Do not overwrite your
   original recovery-key backup.
3. Copy the raft snapshot securely to the container host and into the container, then
   restore it against the active node using its temporary root/admin token:

   ```bash
   docker cp /path/to/openbao-unsealer.snap "$CID":/openbao/logs/restore.snap
   docker exec -e BAO_TOKEN="$TEMP_TARGET_ROOT_TOKEN" "$CID" \
     sh -c 'BAO_MAX_RETRIES=0 BAO_DISABLE_REDIRECTS=true \
            bao operator raft snapshot restore -force /openbao/logs/restore.snap'
   ```

   `-force` is for restoring a snapshot into an independently initialized target;
   confirm the target uses the same OCI KMS key and seal config as the snapshot.

4. After restore, verify the unsealer is unsealed and the old Transit keys are present.
   Use the original site tokens to test encrypt/decrypt through the public HTTPS route.
   Only after verification, restart/reconfigure local OpenBao instances as needed; they
   should auto-unseal using the restored Transit keys.

5. Store the restored recovery shares and original recovery-key backup safely. Test
   the restore procedure in a non-production environment before relying on it.

### Runbook 6 — Unrecoverable unsealer/Transit key loss

If the raft data and all snapshots are lost, or the OCI KMS key used to wrap the
unsealer is permanently deleted, the Transit keys cannot be recovered. The local
OpenBao recovery shares do not contain the Transit key and cannot decrypt the local
data. In that case:

- Local OpenBao data is cryptographically unrecoverable; recreate the local instance.
- Restore secrets from a separate application-level backup if available.
- Provision a new Transit key/policy/token on the recreated unsealer and re-enroll the
  local instance.

Prevent this by taking regular raft snapshots, copying them off-host, protecting the
OCI KMS key and IAM access, and periodically testing snapshot restore.

---

## Optional: Self-Initialization Alternative

For a fresh rebuild, OpenBao 2.7 supports declarative first-start initialization using
`initialize` stanzas. This requires auto-unseal (present with `ocikms`) and runs only
once against empty storage on a single node.

Important differences:

- The root token is internal, not returned, and revoked after use.
- **No recovery shares are generated**; create them post-init with authenticated
  `sys/rotate/recovery/*`.
- Request responses are not exposed, so per-site periodic tokens must be created
  post-init using the `admin` login.
- Audit devices stay in `audit` stanzas, not `initialize` requests.
- Secrets must come from files/Docker secrets with no trailing newline; do not inline
  secrets in HCL or commit them.

Policy files are mounted as Swarm configs under `/openbao/init/`; passwords are
Docker secrets under `/run/secrets/`. For this variant, extend the break-glass policy:

```hcl
path "sys/generate-root-token/*" {
  capabilities = ["create", "read", "update", "delete"]
}

path "sys/rotate/recovery/*" {
  capabilities = ["create", "read", "update", "delete", "sudo"]
}
```

Put the four policy files under `docker-swarm/openbao/config/init/` and add them as
Swarm configs plus the password files as Docker secrets:

```yaml
services:
  openbao:
    configs:
      - source: openbao_hcl
        target: /openbao/config/openbao.hcl
      - source: openbao_transit_admin_hcl
        target: /openbao/init/openbao-transit-admin.hcl
      - source: openbao_breakglass_hcl
        target: /openbao/init/breakglass-initiator.hcl
      - source: openbao_site_home_hcl
        target: /openbao/init/local-autounseal-home.hcl
      - source: openbao_site_homelab_hcl
        target: /openbao/init/local-autounseal-homelab.hcl
    secrets:
      - openbao_admin_password
      - openbao_breakglass_password

configs:
  openbao_hcl:
    file: ./config/openbao.hcl
  openbao_transit_admin_hcl:
    file: ./config/init/openbao-transit-admin.hcl
  openbao_breakglass_hcl:
    file: ./config/init/breakglass-initiator.hcl
  openbao_site_home_hcl:
    file: ./config/init/local-autounseal-home.hcl
  openbao_site_homelab_hcl:
    file: ./config/init/local-autounseal-homelab.hcl

secrets:
  openbao_admin_password:
    file: ./.openbao-admin-password.secret
  openbao_breakglass_password:
    file: ./.openbao-breakglass-password.secret
```

Create the secret files with no trailing newline (never commit them):

```bash
printf '%s' "$ADMIN_PASS" > docker-swarm/openbao/.openbao-admin-password.secret
printf '%s' "$BG_PASS" > docker-swarm/openbao/.openbao-breakglass-password.secret
chmod 600 docker-swarm/openbao/.openbao-*-password.secret
```

Example `initialize` blocks (append after the normal config/seal/audit sections):

```hcl
initialize "mounts" {
  request "transit" {
    operation = "update"
    path      = "sys/mounts/transit"
    data      = { type = "transit" }
  }
}

initialize "policies" {
  request "transit-admin" {
    operation = "update"
    path      = "sys/policies/acl/openbao-transit-admin"
    data = {
      policy = {
        eval_type   = "string"
        eval_source = "file"
        path        = "/openbao/init/openbao-transit-admin.hcl"
      }
    }
  }

  request "breakglass" {
    operation = "update"
    path      = "sys/policies/acl/breakglass-initiator"
    data = {
      policy = {
        eval_type   = "string"
        eval_source = "file"
        path        = "/openbao/init/breakglass-initiator.hcl"
      }
    }
  }

  request "site-home" {
    operation = "update"
    path      = "sys/policies/acl/local-autounseal-home"
    data = {
      policy = {
        eval_type   = "string"
        eval_source = "file"
        path        = "/openbao/init/local-autounseal-home.hcl"
      }
    }
  }

  request "site-homelab" {
    operation = "update"
    path      = "sys/policies/acl/local-autounseal-homelab"
    data = {
      policy = {
        eval_type   = "string"
        eval_source = "file"
        path        = "/openbao/init/local-autounseal-homelab.hcl"
      }
    }
  }
}

initialize "transit-keys" {
  request "home" {
    operation = "update"
    path      = "transit/keys/local-autounseal-home"
  }

  request "homelab" {
    operation = "update"
    path      = "transit/keys/local-autounseal-homelab"
  }
}

initialize "auth" {
  request "enable-userpass" {
    operation = "update"
    path      = "sys/auth/userpass"
    data      = { type = "userpass" }
  }
}

initialize "users" {
  request "admin" {
    operation = "update"
    path      = "auth/userpass/users/admin"
    data = {
      password = {
        eval_type   = "string"
        eval_source = "file"
        path        = "/run/secrets/openbao_admin_password"
      }
      token_policies = ["openbao-transit-admin"]
      token_ttl      = "1h"
      token_max_ttl  = "8h"
    }
  }

  request "breakglass" {
    operation = "update"
    path      = "auth/userpass/users/breakglass"
    data = {
      password = {
        eval_type   = "string"
        eval_source = "file"
        path        = "/run/secrets/openbao_breakglass_password"
      }
      token_policies = ["breakglass-initiator"]
      token_ttl      = "30m"
      token_max_ttl  = "2h"
    }
  }
}
```

Add the policy configs and password secrets to `compose.yaml`, deploy, and confirm
self-init/unseal/audit. Then:

1. Generate recovery shares immediately with the breakglass login:
   ```bash
   # Local-only interactive login as breakglass, then:
   bao operator rotate-keys -target=recovery -init \
     -key-shares=5 -key-threshold=3 -format=json
   ```
   Store the returned shares offline. (With no existing shares, the authenticated
   init returns new shares immediately; later rotations require existing shares.)
2. Create per-site periodic tokens with the `admin` login (same token creation command
   as Step 6; no initial root token exists to revoke). Also create the
   `openbao-raft-snapshot` policy/token from Step 7 for scheduled backups.
3. Verify audit/admin/break-glass/site access and configure local OpenBao instances as
   in Steps 7–8.

Self-init cautions:

- Runs once on empty-storage first start; changing config later does not re-run it.
- Failure logs partial progress; do not leave `TRACE` logging enabled because it
  includes sensitive request/response data.
- No recovery shares exist until the post-init step succeeds; keep break-glass
  credentials and host access secure until then.

---

## Validation Checklist

- `tofu fmt -check`, `tofu validate`, and `tofu plan` show only intended KMS/IAM
  additions; no compute/network changes.
- Ansible ping to `oci-amd-2` succeeds; container IMDS test succeeds; no broad FORWARD
  rule added.
- OpenBao logs show pinned plugin download, `ocikms` instance-principal seal, raft
  storage, and both `file/` and `stdout/` audit devices.
- `bao status` reports `Seal Type: ocikms`, `Storage Type: raft`, `Initialized: true`,
  `Sealed: false`.
- Per-site Transit tokens encrypt/decrypt their own key and are denied other keys.
- `admin` login can list/manage Transit keys and policies, but cannot run
  `operator generate-root`; `breakglass` login can query generate-root status but
  cannot access Transit keys.
- Initial root token is revoked; recovery shares, admin/breakglass credentials, and
  site tokens are stored securely offline.
- Local OpenBao starts with `seal "transit"` and auto-unseals after restart.
- Raft snapshot is taken, copied off-host, and restore is tested.
- Audit log volume persists and logs are shipped/monitored.
