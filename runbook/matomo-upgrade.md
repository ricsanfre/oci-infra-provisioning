# Runbook: Matomo image upgrade

Use this procedure when Renovate opens a PR updating the `matomo` image in
`docker-swarm/matomo/compose.yaml`, or when performing a manual upgrade.

## Environment reminders

- Stack: `matomo` (`docker-swarm/matomo/compose.yaml`)
- Matomo service: `matomo_matomo` — pinned to `oci-arm-1`
- MariaDB service: `matomo_db` — pinned to `oci-arm-1`
- Matomo data volume: `matomo_matomo`, mounted at `/var/www/html`
- Swarm manager: run `docker service ...` commands there
- Application node: run `docker exec`, `docker run`, and volume commands on
  `oci-arm-1` (via SSH or a Docker context)

> **Important:** The official Matomo image only copies `/usr/src/matomo` into
> `/var/www/html` on first start when `matomo.php` is missing. Because
> `/var/www/html` is persisted in the `matomo_matomo` volume, changing the
> image tag alone does **not** update the Matomo application code. You must
> copy the code from the new image into the volume as part of the upgrade.

> **Do not run `docker stack deploy` for a Matomo-only update.** If
> `compose.yaml` also contains an unapplied image change (for example a
> MariaDB update), `docker stack deploy` would roll out both services at
> once. Use `docker service update` for Matomo, and update MariaDB separately.

Set these values for the upgrade:

```shell
NEW_VERSION=6.0.1          # from the Renovate PR / compose.yaml
OLD_VERSION=5.5.2          # currently running version
MATOMO_NODE=ubuntu@oci-arm-1.oci.ricsanfre.com
BACKUP_NODE=ubuntu@oci-amd-1.oci.ricsanfre.com
```

## 1. Review the Renovate PR

1. Check that the PR only changes the `matomo` image tag (or digest). If it
   also changes MariaDB, handle MariaDB as a separate change.
2. Read the Matomo release notes and upgrade notes for the target version,
   especially for major versions:
   - PHP/system requirements (the official image ships the matching PHP)
   - breaking changes and removed features
   - compatibility of installed Marketplace plugins
3. Record the currently running image and version for rollback:

   ```shell
   docker service inspect matomo_matomo \
     --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'
   docker service inspect matomo_db \
     --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'

   ssh "$MATOMO_NODE" \
     'docker exec $(docker ps -q --filter name=matomo_matomo) php -v'
   ```

4. Leave the Renovate PR unmerged until the upgrade is deployed and
   validated. Merge it afterwards so `compose.yaml` matches the running
   deployment.

## 2. Back up database and volume

### Database

The backup is scheduled by `matomo-mariadb-backup.timer` (installed by
`make configure-matomo-backup`) on `oci-amd-1` at 04:00 UTC with a random
delay. It runs `/usr/local/sbin/matomo-mariadb-backup.sh` as root with
`UMask=0077`, reading the database password from
`/etc/matomo-backup/db.secret` and writing archives to `/var/backups/matomo`.

Run a backup manually before an upgrade or restore test:

```shell
ssh "$BACKUP_NODE" \
  'sudo systemctl start matomo-mariadb-backup.service && \
   sudo ls -lh /var/backups/matomo && \
   sudo tail -20 /var/log/matomo-backup.log'
```

Verify the dump is complete and copy the archive off the node where it was
created:

```shell
ssh "$BACKUP_NODE" \
  'sudo tar xOzf "$(sudo ls -t /var/backups/matomo/matomo-mariadb-database-*.sql.tar.gz | head -1)" \
     matomo-db-dump.sql | tail -n 3'
```

Expected last line: `-- Dump completed on ...`.

### Matomo volume

The script only backs up the database. Back up `/var/www/html` too, because
it contains `config/config.ini.php`, plugins, and other state. Run on
`oci-arm-1` (the volume is local to that node):

```shell
ssh "$MATOMO_NODE" \
  'mkdir -p /tmp/matomo-backup && docker run --rm \
   -v matomo_matomo:/data:ro \
   -v /tmp/matomo-backup:/backup \
   alpine tar czf /backup/matomo-volume-$(date +%F).tgz -C /data .'

scp "$MATOMO_NODE":/tmp/matomo-backup/matomo-volume-*.tgz ./backup/
```

Verify both backups exist and are non-empty before continuing.

## 3. Pre-pull the new image on `oci-arm-1`

```shell
ssh "$MATOMO_NODE" "docker pull matomo:${NEW_VERSION}"
```

## 4. Stop Matomo and update the code in the volume

Brief downtime starts here. On the Swarm manager:

```shell
docker service scale matomo_matomo=0
```

On `oci-arm-1`, overlay the new image code into the volume. The image does
not contain `config/config.ini.php`, so the existing configuration is
preserved:

```shell
ssh "$MATOMO_NODE" "docker run --rm \
  -v matomo_matomo:/var/www/html \
  --entrypoint sh \
  matomo:${NEW_VERSION} -c \
  'tar cf - -C /usr/src/matomo . | tar xf - -C /var/www/html && chown -R www-data:www-data /var/www/html'"

# Verify the volume now contains the target version
ssh "$MATOMO_NODE" "docker run --rm \
  -v matomo_matomo:/var/www/html \
  --entrypoint sh \
  matomo:${NEW_VERSION} -c \
  'grep \"const VERSION\" /var/www/html/core/Version.php'"
```

## 5. Start Matomo and run database migrations

On the Swarm manager:

```shell
docker service update --image "matomo:${NEW_VERSION}" matomo_matomo
docker service scale matomo_matomo=1
docker service ps matomo_matomo
docker service logs -f matomo_matomo
```

Once the task is running (may show an upgrade-needed page until the next
step), run the database migration on `oci-arm-1`:

```shell
ssh "$MATOMO_NODE" \
  'MATOMO=$(docker ps -q --filter name=matomo_matomo); \
   docker exec -u www-data "$MATOMO" php console core:update --yes'
```

If the target is a major version and plugins are present, review plugin
updates in the UI and disable any incompatible plugins before/after the
migration as recommended by Matomo.

## 6. Validate

Check:

```shell
ssh "$MATOMO_NODE" \
  'docker exec -u www-data $(docker ps -q --filter name=matomo_matomo) php -v'

docker service inspect matomo_matomo \
  --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'
docker service logs --tail 100 matomo_matomo
```

In the Matomo UI:

- Version matches `NEW_VERSION`
- PHP version is updated (no old PHP warning)
- Login and report/archiving functionality work
- **Administration → Diagnostic → System Check** is clean:
  - Update/disable incompatible Marketplace plugins
  - Review “File integrity” output for obsolete files left in the volume
    from the old version. Run the cleanup command it provides, but never
    delete `config/config.ini.php`, custom plugins, or other user data.
- If Matomo reports “Matomo has been configured to run at this address”
  behind Traefik, add the public hostname to the `[General]` section of
  `/var/www/html/config/config.ini.php` in the volume, then restart the
  Matomo service:

  ```ini
  trusted_hosts[] = "web-analytics.ricsanfre.com"
  ```

  Edit the file inside the container on `oci-arm-1` (for example with
  `docker exec -u www-data ... vi /var/www/html/config/config.ini.php`),
  then on the manager run `docker service update --force matomo_matomo`.

## 7. Complete the change

After validation, merge the Renovate PR. The updated `compose.yaml` now
matches the deployed image.

## MariaDB updates

MariaDB updates are tracked separately by Renovate; major upgrades are
disabled in `renovate.json` and must be handled as a separate operation.
For a MariaDB patch/minor update within the same LTS line:

1. Back up the database and Matomo volume as above.
2. Pull the new image on `oci-arm-1`.
3. Update the DB service on the manager during a low-traffic window:

   ```shell
   docker service update --image "mariadb:<new-version>" matomo_db
   ```

4. Verify Matomo and the database logs before merging the MariaDB PR.

Do not change both Matomo and MariaDB majors/patch versions in the same
deployment step unless intentionally planned and tested.

## Rollback

### Before database migrations have run

1. Scale Matomo to 0 (`docker service scale matomo_matomo=0`).
2. Restore the volume on `oci-arm-1`:

   ```shell
   ssh "$MATOMO_NODE" "docker run --rm \
     -v matomo_matomo:/data \
     -v /tmp/matomo-backup:/backup \
     alpine sh -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} + && tar xzf /backup/matomo-volume-<DATE>.tgz -C /data'"
   ```

   Adjust `/tmp/matomo-backup` to where the volume backup exists on the node.
3. Set the old image and scale back to 1:

   ```shell
   docker service update --image "matomo:${OLD_VERSION}" matomo_matomo
   docker service scale matomo_matomo=1
   ```

### After database migrations have run

You must also restore the database dump before starting the old Matomo
version, because the old code may not understand the new schema. Scale
Matomo to 0, restore the dump into a clean `matomo` database using the
MariaDB container and credentials, restore the volume, then start the old
image as above. Keep the service scaled to 0 until the restore is complete.
