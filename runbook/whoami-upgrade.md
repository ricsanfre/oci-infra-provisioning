# Runbook: whoami image upgrade

Use this procedure when Renovate opens a PR updating the `traefik/whoami`
image in `docker-swarm/whoami/compose.yaml`.

## Environment reminders

- Stack: `whoami` (`docker-swarm/whoami/compose.yaml`)
- Service: `whoami_whoami` — single replica, pinned to `oci-amd-2`
- No persistent volumes or database state; it is a stateless test service
- Exposed through Traefik on the external `frontend` network
- Swarm manager: run `docker service ...` commands there

Set values:

```shell
NEW_IMAGE='traefik/whoami:v1.12.0@sha256:...'  # from Renovate PR
WHOAMI_NODE=ubuntu@oci-amd-2.oci.ricsanfre.com
```

## 1. Review and record current image

```shell
docker service inspect whoami_whoami \
  --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'
```

Check the Renovate PR diff only changes the `whoami` image, then leave it
unmerged until validated.

## 2. Pre-pull and update the service

```shell
ssh "$WHOAMI_NODE" "docker pull '${NEW_IMAGE}'"

docker service update --image "${NEW_IMAGE}" whoami_whoami
docker service ps whoami_whoami
docker service logs -f whoami_whoami
```

This is a stateless service with a single replica, so expect at most a very
brief restart gap.

## 3. Validate

```shell
curl -sS https://whoami.test.ricsanfre.com | head -20
docker service ps whoami_whoami
docker service logs --tail 100 whoami_whoami
```

Confirm Traefik still routes to whoami without errors. Then merge the
Renovate PR so `compose.yaml` matches the deployed image.

## 4. Rollback

```shell
docker service update --image '<previous-image-or-digest>' whoami_whoami
```
