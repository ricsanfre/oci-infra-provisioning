# Runbook: Traefik image upgrade

Use this procedure when Renovate opens a PR updating the Traefik image in
`docker-swarm/traefik/compose.yaml`. Traefik is the cluster ingress, so a
mistake affects every routed service.

## Environment reminders

- Stack: `traefik` (`docker-swarm/traefik/compose.yaml`)
- Service: `traefik_traefik` — single replica, pinned to `oci-amd-1`
- Host ports: 80/tcp and 443/tcp in `host` mode
- Persistent volume: `traefik_traefik_certs` mounted at `/var/traefik/certs`
- Swarm manager: run `docker service ...` commands there
- Application node: run `docker exec` / `docker cp` / `docker run` commands
  on `oci-amd-1`

> **Downtime:** Traefik has one replica and binds host ports 80/443 directly.
> Swarm must stop the old task before starting the new one (start-first
> cannot bind the same host ports twice), so all HTTP/HTTPS traffic has a
> short interruption. Perform the upgrade during a low-traffic window.

> **Do not run `docker stack deploy` for an image-only update** if
> `compose.yaml` contains other unapplied changes. Use
> `docker service update --image ...`.

> **ACME state caveat:** `traefik.yaml` currently uses
> `storage: acme.json` (relative to `/`), while the persistent volume is
> mounted at `/var/traefik/certs`. That means `/acme.json` is likely not
> persisted across container recreation. Check and back it up before
> upgrading; if it is outside the volume, either fix the storage path in a
> separate config change or accept that Traefik will re-issue certificates
> via the IONOS DNS-01 challenge after the container is recreated.

Set values for the upgrade:

```shell
NEW_IMAGE='docker.io/library/traefik:v3.8.3@sha256:...'  # from Renovate PR
TRAEFIK_NODE=ubuntu@oci-amd-1.oci.ricsanfre.com
```

## 1. Review the Renovate PR

1. Confirm the PR only changes the Traefik image tag/digest.
2. Read the Traefik release notes / migration guide for every version being
   crossed (for example 3.6 → 3.8). Check for changes affecting:
   - `entryPoints` / `forwardedHeaders` / `proxyProtocol`
   - the Swarm provider
   - `certificatesResolvers` and the `ionos` lego DNS provider
   - healthcheck / ping configuration
3. Record the current image for rollback:

   ```shell
   docker service inspect traefik_traefik \
     --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'
   ```

4. Leave the Renovate PR unmerged until the deployed service is validated.

## 2. Back up configuration and ACME state

The static config files are tracked in git, so ensure the current commit
is recorded. Back up the ACME state from `oci-amd-1`:

```shell
TRAEFIK=$(ssh "$TRAEFIK_NODE" 'docker ps -q --filter name=traefik_traefik')

# Check where acme.json actually lives
ssh "$TRAEFIK_NODE" "docker exec $TRAEFIK sh -c 'ls -la /acme.json /var/traefik/certs 2>&1'"

# If /acme.json exists, copy it off the node
ssh "$TRAEFIK_NODE" "docker cp $TRAEFIK:/acme.json /tmp/traefik-acme.json"
scp "$TRAEFIK_NODE":/tmp/traefik-acme.json ./traefik-acme-backup.json
```

If the volume contains important state, back up `traefik_traefik_certs`
from `oci-amd-1`:

```shell
ssh "$TRAEFIK_NODE" \
  'docker run --rm -v traefik_traefik_certs:/data:ro -v /tmp:/backup \
   alpine tar czf /backup/traefik-certs-$(date +%F).tgz -C /data .'
scp "$TRAEFIK_NODE":/tmp/traefik-certs-*.tgz ./backup/
```

## 3. Pre-pull the new image on `oci-amd-1`

```shell
ssh "$TRAEFIK_NODE" "docker pull '${NEW_IMAGE}'"
```

## 4. Update the Traefik service

On the Swarm manager:

```shell
docker service update --image "${NEW_IMAGE}" traefik_traefik

# Monitor the replacement
docker service ps traefik_traefik
docker service logs -f traefik_traefik
```

The old task is stopped and the new one starts; expect a brief interruption.
Watch for configuration parse errors, provider errors, or ACME errors in the
logs.

## 5. Validate

From the manager or a workstation:

```shell
# Basic HTTPS routing through Traefik
curl -I https://whoami.test.ricsanfre.com
curl -I https://web-analytics.ricsanfre.com

# Container health and version
ssh "$TRAEFIK_NODE" \
  "docker exec $(docker ps -q --filter name=traefik_traefik) traefik healthcheck --ping"
docker service logs --tail 200 traefik_traefik
```

Check:

- Traefik task is `Running` and healthy
- Access logs show requests for routed services
- Swarm provider discovered existing services/routes
- TLS certificates are valid and certificates are not re-issued in a loop
- Matomo and other routed services are reachable

If everything is healthy, merge the Renovate PR so `compose.yaml` matches
the deployed image.

## 6. Rollback

On the Swarm manager, set the previously recorded image back:

```shell
docker service update --image '<previous-image-or-digest>' traefik_traefik
docker service ps traefik_traefik
docker service logs -f traefik_traefik
```

Validate routes again. If ACME state was lost during the failed attempt,
watch the logs to confirm certificates are re-issued via DNS-01.
