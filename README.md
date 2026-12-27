# Manage Oracle Cloud Infrastructure (Free Tier resources)

Manage OCI infrastructure free tier resources using Terraform/Tofu for automatic provsioning and Ansible for automatic configuration

## OCI Infra Provisioning

Using Terraform/Tofu Networking stack and Compute resources can be created
This configuration creates the following resources

-  Compartment
-  VCN
-  Internet Gateway
-  Public Subnet
-  Routing Table
-  Security List (shared ingress rules for all instances)
-  Network Security Group — Pangolin (oci-arm-2 only)
-  Compute Resources (4 instances: 2 ARM + 2 AMD)
-  Reserved Public IP
-  OCI KMS default vault and software AES-256 key for the OpenBao Transit unsealer
-  Private OCI Object Storage bucket `ricsanfre-backups` (Standard tier)
-  Dedicated IAM user/group/customer secret key for restic S3-compatible backups

### Architecture Diagram

```mermaid
graph TB
    Internet(["🌐 Internet\n0.0.0.0/0"])

    subgraph Tenancy["OCI Tenancy"]
        subgraph Compartment["Compartment: terraform"]

            subgraph VCN["VCN — vcn (10.0.0.0/16)"]
                IGW["🔀 Internet Gateway\nigw"]

                subgraph PublicSubnet["Public Subnet — 10.0.0.0/24"]
                    RT["📋 Route Table\nrt-public-subnet\n0.0.0.0/0 → IGW"]
                    SL["🛡 Security List\nsecurity-list-public-subnet\n─────────────────\nIngress:\n  TCP 22  (SSH)\n  TCP 443 (HTTPS)\n  ICMP 3/4\n  ALL from 10.0.0.0/16\nEgress:\n  ALL → 0.0.0.0/0"]

                    subgraph Instances["Compute Instances (Ubuntu 24.04, 50 GB boot)"]
                        ARM1["🖥 oci-arm-1\nVM.Standard.A1.Flex\n2 oCPU / 12 GB"]
                        ARM2["🖥 oci-arm-2\nVM.Standard.A1.Flex\n2 oCPU / 12 GB\nPangolin + restic"]
                        AMD1["🖥 oci-amd-1\nVM.Standard.E2.1.Micro\n1 oCPU / 1 GB\nMatomo DB backup + restic"]
                        AMD2["🖥 oci-amd-2\nVM.Standard.E2.1.Micro\n1 oCPU / 1 GB\nOpenBao unsealer + raft snapshot + restic"]
                    end

                    NSG["🛡 NSG: oci-arm-2-pangolin\n─────────────────\nIngress:\n  TCP 80  (HTTP)\n  UDP 51820 (Pangolin)\n  UDP 21820 (Pangolin clients)"]
                end
            end

            PIP["📌 Reserved Public IP\ntf-rt-public-reserved-ip"]
            KMS["🔐 OCI KMS Vault (DEFAULT)\nopenbao-unseal-vault\nSoftware AES-256 key\nopenbao-unseal-key"]
            BackupBucket["🪣 OCI Object Storage\nBucket: ricsanfre-backups (private)\nRestic repository path: restic/"]
        end

        IAMBackup["👤 IAM: group/user restic-backup\nCustomer secret key\nBucket-scoped S3 access"]
    end

    Internet -->|"TCP 22 / TCP 443\nICMP"| SL
    Internet -->|"TCP 80 / UDP 51820\nUDP 21820"| NSG
    Internet <-->|"route via IGW"| IGW
    IGW --> RT
    RT --> PublicSubnet
    SL --> ARM1
    SL --> ARM2
    SL --> AMD1
    SL --> AMD2
    NSG --> ARM2
    PIP -.->|"manually assigned"| Compartment
    AMD2 -->|"Instance Principals\nocikms seal"| KMS
    AMD1 -->|"restic S3\nMatomo DB backups (05:00 UTC)"| BackupBucket
    AMD2 -->|"restic S3\nOpenBao raft snapshots (05:00 UTC)"| BackupBucket
    ARM2 -->|"restic S3\nPangolin config/DB backups (05:00 UTC)"| BackupBucket
    IAMBackup -.->|"S3 access policy"| BackupBucket
```

> **NOTE:**
>
> Free Tier Always free resources includes the following free compute resources
> - 2 AMD instances: 1 CPU/1GB RAM
> - Up to 4 CPUs/24GB RAM used across ARM instances
>   - 2 ARM instances with 2 CPUs /12 GB can be created
>
> Backup storage uses the Always Free OCI Object Storage allowance: 20 GB combined
> Standard/Infrequent Access/Archive storage and 50,000 API requests per month in the
> tenancy home region. The OCI KMS key uses the free software-protected key in a
> `DEFAULT` vault.

### Procedure

-   Clone repository
    ```shell
    git clone ricsanfre/oci-infra-provisioning
    ```
-   Install Terraform/Tofu

-   Move to terraform directory
    ```shell
    cd terraform
    ```
-   Configure OCI provider
    ```shell
    cp .env.tpl .env
    ```
    Edit .env file to add OCI oids and credentials

    ```
    # Export all variables to environment, so Terraform can use them
    set -a
    TF_VAR_tenancy_ocid=<your_tenancy_ocid>
    TF_VAR_user_ocid=<your_user_ocid>
    TF_VAR_fingerprint=<your_fingerprint>
    TF_VAR_private_key_path=<path_to_your_private_key>
    ```

-   Configure terraform variables. Editing `terraform/terraform.tfvars` file


    Default configuration:
    -   Creates `terraform` compartment
    -   Creates `vcn` VCN  10.0.0.0/16
    -   Creates `public` subnet 10.0.0.0/24
    -   Creates 4 compute instances: 2 AMD and 2 ARM all of them running Ubuntu-24.04 linux distribution 

    ```hcl
    compartment_name = "terraform"

    vcn_name       = "vcn"
    vcn_cidr_block = "10.0.0.0/16"

    subnet_config = {
      public = {
        cidr_block    = "10.0.0.0/24"
        public_subnet = true
        additional_tags = {
          Public = "True"
        }
      }
    }

    instances = {
      oci-arm-1 = {
        name          = "oci-arm-1"
        shape         = "VM.Standard.A1.Flex"
        ocpus         = 2
        memory_in_gbs = 12
        subnet_type   = "public"
        ssh_key_path  = "~/.ssh/id_rsa.pub"
      }
      oci-arm-2 = {
        name          = "oci-arm-2"
        shape         = "VM.Standard.A1.Flex"
        ocpus         = 2
        memory_in_gbs = 12
        subnet_type   = "public"
        ssh_key_path  = "~/.ssh/id_rsa.pub"
      }
      oci-amd-1 = {
        name          = "oci-amd-1"
        shape         = "VM.Standard.E2.1.Micro"
        ocpus         = 1
        memory_in_gbs = 1
        subnet_type   = "public"
        ssh_key_path  = "~/.ssh/id_rsa.pub"
      }
      oci-amd-2 = {
        name          = "oci-amd-2"
        shape         = "VM.Standard.E2.1.Micro"
        ocpus         = 1
        memory_in_gbs = 1
        subnet_type   = "public"
        ssh_key_path  = "~/.ssh/id_rsa.pub"
      }
    }
    ```

    > Note: It is assumed that private and public key have default names (id_rsa) and are located in default linux path "~/.ssh"

-   Before running any Tofu/Terraform command, load environment variables:

    ```shell
    source .env
    ```
    
-   Install and configure Terraform/Tofu OCI provider
    ```shell
    tofu init
    ```
-   Execute Plan
    ```shell
    tofu plan
    ```
-   Apply provisioning plan
    ```shell
    tofu apply
    ```

## OCI Compute Instances Configuration

Ansible is used to configure all servers running in OCI

### Configuration Diagram

```mermaid
graph TB
    subgraph Inventory["Ansible Inventory — group: oci"]
        ARM1["oci-arm-1\noci-arm-1.oci.ricsanfre.com"]
        ARM2["oci-arm-2\noci-arm-2.oci.ricsanfre.com"]
        AMD1["oci-amd-1\noci-amd-1.oci.ricsanfre.com"]
        AMD2["oci-amd-2\noci-amd-2.oci.ricsanfre.com"]
    end

    subgraph Playbooks["Playbooks (make <target>)"]
        PB1["📦 upgrade-os-packages.yml\nmake os-upgrade\n────────────────\napt update + dist-upgrade\nreboot if kernel updated"]

        PB2["🐳 configure_docker.yml\nmake configure-docker\n────────────────\nrole: ricsanfre.docker\n  • Install Docker Engine\n  • cgroupdriver=systemd\n  • log-driver: json-file (max 100 MB)\n  • data-root: /var/docker/lib\n  • Add ubuntu user to docker group"]

        subgraph PB3["🔥 configure-iptables.yml\nmake configure-iptables"]
            SharedRules["group_vars/oci.yaml — all hosts\n────────────────\n#5  TCP 443  (HTTPS, NEW)\n#6  TCP 2376  (Docker CLI)\n#7  TCP 2377  (Docker Swarm)\n#8  TCP 7946  (Swarm discovery TCP)\n#9  UDP 7946  (Swarm discovery UDP)\n#10 UDP 4789  (Swarm overlay)\n────────────────\nSave → /etc/iptables/rules.v4"]
            ExtraRules["host_vars/oci-arm-2.yaml — oci-arm-2 only\n────────────────\n#11 TCP 80    (HTTP)\n#12 UDP 51820 (Pangolin server)\n#13 UDP 21820 (Pangolin clients)"]
        end
    end

    Inventory -->|"all hosts"| PB1
    Inventory -->|"all hosts"| PB2
    Inventory -->|"all hosts\ninput_rules"| SharedRules
    ARM2 -->|"additional_input_rules"| ExtraRules

    subgraph BaseIPTables["Pre-existing iptables INPUT chain (OCI default)"]
        R1["#1 ACCEPT — RELATED,ESTABLISHED"]
        R2["#2 ACCEPT — ICMP"]
        R3["#3 ACCEPT — lo (loopback)"]
        R4["#4 ACCEPT — TCP 22 (SSH, NEW)"]
        R5["#5 REJECT — all (icmp-host-prohibited)"]
    end

    SharedRules -->|"inserts rules\nbefore REJECT"| BaseIPTables
    ExtraRules  -->|"inserts rules\nbefore REJECT"| BaseIPTables
```

### Procedure

-  Move to ansible directory
   ```
   cd ansible
   ```

-  Initialize ansible python virtual environment

   ```shell
   make init
   ```


## Configure Docker Swarm

### Enable Ingress traffic

By default all Linux OCI instances configures Iptables to allow only ssh Ingress traffic.

#### Default IPTable (fresh OCI instance)


```shell
ubuntu@oci-arm-1:~$ sudo iptables -L INPUT --line-numbers
Chain INPUT (policy ACCEPT)
num  target     prot opt source               destination         
1    ACCEPT     all  --  anywhere             anywhere             state RELATED,ESTABLISHED
2    ACCEPT     icmp --  anywhere             anywhere            
3    ACCEPT     all  --  anywhere             anywhere            
4    ACCEPT     tcp  --  anywhere             anywhere             state NEW tcp dpt:ssh
5    REJECT     all  --  anywhere             anywhere             reject-with icmp-host-prohibited
```

-   Only ingress traffic allowed is SSH.
-   New INPUT rules need to be placed before first REJECT rule (number 5)


#### Enable Docker Swarm traffic

##### Manual instructions

-  Edit file `/etc/iptables/rules.v4`

   Add following lines between line 4 (enabling ssh traffic) and 5 (rejecting icmp traffic)

   ```
   -A INPUT -p tcp -m tcp --dport 2376 -j ACCEPT
   -A INPUT -p tcp -m tcp --dport 2377 -j ACCEPT
   -A INPUT -p tcp -m tcp --dport 7946 -j ACCEPT
   -A INPUT -p udp -m udp --dport 7946 -j ACCEPT
   -A INPUT -p udp -m udp --dport 4789 -j ACCEPT
   ```

-  Apply the file

   ```shell
   sudo iptables-restore < /etc/iptables/rules.v4
   ```
##### Ansible automation

```shell
cd ansible
make configure-iptables
```


### Initialize Docker Swarm

-   Install Docker Engine in all servers

    ```shell
    cd ansible
    make configure-docker
    ```

-   Initialize Swarm cluster
   
    Connect to one of the servers:

    ```shell
    docker swarm init --advertise-addr <MANAGER-IP>
    ```

-   Join workers
    Connect to the other servers

    ```shell
    docker swarm join --token <token> <MANAGER-IP>:2377
    ```

### Create overlays networks

```shell
docker network create -d overlay --attachable frontend
docker network create -d overlay --attachable backend
```


## Docker Services

### Traefik

#### Deploy Traefik swarm

-   Connect to docker swarm manager node

-   Clone repository
    ```shell
    git clone ricsanfre/oci-infra-provisioning
    ```

-   Go to traefik stack directory

    ```shell
    cd docker-swarm/traefik
    ```

-   Deploy traefik stack service

    ```shell
    docker stack deploy -c compose.yaml traefik
    ```

-   Check docker stack services
    ```shell
    docker stack ps traefik
    ```

#### Real Client IP are not visible if using Swarm ingress network

Traefik need to listen on host ports without using Swarm ingress network
If not configured this way, real client IPs will not be visible to Traefik

See details in: https://community.traefik.io/t/how-to-obtain-the-real-ip-in-docker-swarm/27443

### Pangolin

Pangolin (dashboard, Gerbil WireGuard tunnels, Traefik, and CrowdSec) runs as a
host-level Docker Compose stack on `oci-arm-2`, installed with the official Quick
Install procedure. It is **not** part of the Docker Swarm and does not reuse the
Swarm Traefik, because Pangolin requires its own Traefik sharing Gerbil's network
namespace (`network_mode: service:gerbil`).

The repo tracks sanitized copies of the Quick Install-generated compose/config
files under [`pangolin/`](pangolin/), along with a deep-dive architecture, layout,
and restore guide: [`pangolin/README.md`](pangolin/README.md).

Runtime secrets and state (`config.yml`, `key`, SQLite DB, ACME data, CrowdSec
state, logs, and `config.tar.gz`) are host-only and excluded via
[`pangolin/.gitignore`](pangolin/.gitignore).

### MariaDB

#### Remote connection

Using another mariadb container

```shell
docker run -it --network backend --rm mariadb mariadb -h db --user=matomo --password=<password> matomo
```

#### MariaDB backup/restore

The Matomo database is backed up automatically every day at 04:00 UTC by the
`matomo-mariadb-backup.timer` systemd timer on `oci-amd-1`; backups are stored in
`/var/backups/matomo`. See [Backups and Restore](#backups-and-restore).

Manual dump/restore commands remain available for one-off work:

To backup
```shell
docker run -i --network backend --rm mariadb mariadb-dump -h db --user=matomo --password=<password> matomo > matomo-db-dump.sql
```

To restore

```shell
docker run -i --network backend --rm mariadb mariadb -h db --user=matomo --password=<password> matomo < matomo-db-dump.sql
```

---

## Backups and Restore

Backups are generated locally on the OCI hosts and copied off-host to OCI Object
Storage using restic (S3-compatible API). Always Free Object Storage includes **20 GB**
combined Standard/Infrequent Access/Archive storage and **50,000 API requests per
month**; the destination bucket must remain in the tenancy home region
(`eu-frankfurt-1`).

### Backup inventory and schedule

| Data | Host | Local staging path | Local schedule | Restic schedule |
|---|---|---|---|---|
| Matomo MariaDB | `oci-amd-1` | `/var/backups/matomo` | Daily 04:00 UTC (`matomo-mariadb-backup.timer`) | Daily 05:00 UTC |
| OpenBao unsealer raft snapshot | `oci-amd-2` | `/var/backups/openbao` | Daily 03:30 UTC (`openbao-raft-snapshot.timer`) | Daily 05:00 UTC |
| Pangolin config, DB, secrets | `oci-arm-2` | `/var/backups/pangolin` | Daily 04:00 UTC (`pangolin-config-backup.timer`) | Daily 05:00 UTC |

Local retention:

- Matomo: keeps 10 days, minimum 5 newest archives
- OpenBao: keeps 30 days, minimum 5 newest snapshots
- Pangolin: keeps 10 days, minimum 5 newest archives

Restic uses one shared repository and one shared repository password across all
hosts (`oci-amd-1`, `oci-amd-2`, `oci-arm-2`):

```text
s3:https://<namespace>.compat.objectstorage.eu-frankfurt-1.oraclecloud.com/ricsanfre-backups/restic
```

Restic keeps snapshots for 30 days (`restic_forget_keep_within: 30d`); the
`restic-clean.timer` (check/forget/prune) runs weekly on Sundays at 06:00 UTC on
`oci-amd-1` only to avoid concurrent prune/lock conflicts.

Logs:

- Matomo local backup: `/var/log/matomo-backup.log`
- OpenBao local snapshot: `/var/log/openbao-backup.log`
- Pangolin local backup: `/var/log/pangolin-backup.log`
- Restic Matomo: `/var/log/restic-matomo.log`
- Restic OpenBao: `/var/log/restic-openbao.log`
- Restic Pangolin: `/var/log/restic-pangolin.log`

### Prerequisites and Terraform

Terraform creates the backup bucket, IAM identity, and customer secret key via
`terraform/object_storage.tf`. After `tofu apply`, retrieve the sensitive output and
store it securely (never in Git):

```bash
cd terraform
source .env
tofu output -json restic_s3_config > ~/.secrets/backups/oci-s3.json
chmod 600 ~/.secrets/backups/oci-s3.json
```

The object contains `endpoint`, `bucket_name`, `namespace`, `region`,
`access_key_id`, and `secret_access_key`.

### Configure local backup jobs

From the repository:

```bash
cd ansible
make configure-matomo-backup     # installs matomo-mariadb-backup timer on oci-amd-1
make configure-openbao-backup    # installs openbao-raft-snapshot timer on oci-amd-2
make configure-pangolin-backup   # installs pangolin-config-backup timer on oci-arm-2
```

Prerequisites on the hosts:

- Matomo: `/etc/matomo-backup/db.secret` (`root:root`, `0600`) containing
  `MATOMO_DB_PASS=...`
- OpenBao: `/etc/openbao-backup/token` (`root:root`, `0600`) containing the
  `openbao-raft-snapshot` periodic token; policy and token creation are documented in
  `docker-swarm/openbao/openbao-seal-oci.md`
- Pangolin: `/opt/pangolin/config` on `oci-arm-2` with `config.yml`, `key`, and
  `db/db.sqlite`; the backup script creates a consistent SQLite snapshot using
  host `python3` and archives the config tree (including secrets, ACME data, and
  CrowdSec state) while excluding logs and old automatic DB backups.

### Configure restic off-host backups

Create a local root-only variables file (never commit it) with the OCI S3 values and a
single restic repository password:

```yaml
# ~/.secrets/backups/restic-ansible-vars.yml (mode 0600)
restic_s3_endpoint: "https://<namespace>.compat.objectstorage.eu-frankfurt-1.oraclecloud.com"
restic_s3_bucket: "ricsanfre-backups"
restic_s3_region: "eu-frankfurt-1"
restic_s3_access_key_id: "<access-key>"
restic_s3_secret_access_key: "<secret-key>"
restic_backup_password: "<strong-random-restic-password>"
```

Apply the `ricsanfre.backup` role configuration:

```bash
cd ansible
make configure-backup
```

This installs restic 0.20.0, configures `/etc/restic/restic.conf` (mode `0600`), initializes
the shared repository, and enables:

- `restic-backup.timer` on `oci-amd-1`, `oci-amd-2`, and `oci-arm-2` (daily 05:00 UTC)
- `restic-clean.timer` on `oci-amd-1` only (weekly Sunday 06:00 UTC)

Verify timers and run a manual backup:

```bash
cd ansible
uv run ansible oci-amd-1 -b -m shell -a \
  "systemctl list-timers 'restic-*' matomo-mariadb-backup.timer --no-pager; \
   systemctl start restic-backup.service; \
   tail -20 /var/log/restic-matomo.log"
uv run ansible oci-amd-2 -b -m shell -a \
  "systemctl list-timers 'restic-*' openbao-raft-snapshot.timer --no-pager; \
   systemctl start restic-backup.service; \
   tail -20 /var/log/restic-openbao.log"
uv run ansible oci-arm-2 -b -m shell -a \
  "systemctl list-timers 'restic-*' pangolin-config-backup.timer --no-pager; \
   systemctl start pangolin-config-backup.service; \
   systemctl start restic-backup.service; \
   tail -20 /var/log/pangolin-backup.log; \
   tail -20 /var/log/restic-pangolin.log"
```

### Restore from a laptop

The repository pins restic through mise (`mise.toml`):

```bash
mise install
mise exec -- restic version
```

Load the repository credentials from your secure copy of the backup variables using
the helper script (it exports `RESTIC_REPOSITORY`, `AWS_ACCESS_KEY_ID`,
`AWS_SECRET_ACCESS_KEY`, `AWS_DEFAULT_REGION`, and `RESTIC_PASSWORD`):

```bash
source scripts/restic-env.sh

# Optional: override the default secret file location
# RESTIC_SECRETS_FILE=/path/to/restic-ansible-vars.yml source scripts/restic-env.sh

restic snapshots
restic snapshots --host oci-amd-1
restic snapshots --host oci-amd-2
restic snapshots --host oci-arm-2
```

The script reads `~/.secrets/backups/restic-ansible-vars.yml` by default. Never commit
that file or the credentials it contains.

Restore to a temporary directory:

```bash
# Matomo backup archives
restic restore latest --host oci-amd-1 --target /tmp/restore-matomo

# OpenBao raft snapshot
restic restore latest --host oci-amd-2 --target /tmp/restore-openbao

# Pangolin config/DB archive (extract the .tar.gz under /var/backups/pangolin)
restic restore latest --host oci-arm-2 --target /tmp/restore-pangolin
```

The restic password alone is not sufficient: you also need the OCI S3 access key and
secret. Keep the restic password, S3 credentials, OpenBao recovery shares, and
break-glass credentials in a password/secret manager. Losing the restic password makes
the repository unrecoverable.

### OpenBao and OCI KMS considerations

- The OpenBao raft snapshot contains the Transit key hierarchy and can only be restored
  with the **same OCI KMS key** and a compatible OpenBao version; snapshots alone do not
  bypass OCI KMS unavailability.
- The OCI KMS key is software-protected in a `DEFAULT` vault: OCI does not allow
  backing up software master keys, and automatic key rotation is not available in
  default vaults. Protect against deletion (Terraform `prevent_destroy`, restricted
  IAM), take pre-rotation snapshots if rotating manually, and retain old key versions.
- Test restores periodically into a non-production environment.



