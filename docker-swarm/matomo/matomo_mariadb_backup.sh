#!/usr/bin/env bash
set -euo pipefail
umask 077

# Matomo MariaDB backup script.
# Runs on a Swarm node with access to the backend overlay network.

MARIA_DB_SERVICE="${MATOMO_DB_SERVICE:-db}"
MARIADB_IMAGE="${MARIADB_IMAGE:-mariadb:11.8.10}"
DB_SECRET_FILE="${MATOMO_DB_SECRET_FILE:-/etc/matomo-backup/db.secret}"
BACKUP_DIR="${MATOMO_BACKUP_DIR:-/var/backups/matomo}"
LOG_FILE="${MATOMO_BACKUP_LOG:-/var/log/matomo-backup.log}"
RETENTION_DAYS="${MATOMO_BACKUP_RETENTION_DAYS:-10}"
MIN_BACKUPS="${MATOMO_BACKUP_MIN_BACKUPS:-5}"
LOCK_FILE="${MATOMO_BACKUP_LOCK:-/run/lock/matomo-mariadb-backup.lock}"
SYNC_CMD="${MATOMO_BACKUP_SYNC_CMD:-}"
SNAPSHOT_PREFIX="matomo-mariadb-database"

timestamp() {
  date "+%b %d %Y %T %Z"
}

log() {
  printf "%s %s\n" "$(timestamp)" "$*" | tee -a "$LOG_FILE"
}

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"
chmod 600 "$LOG_FILE"

exec 9>"$LOCK_FILE"
if command -v flock >/dev/null 2>&1; then
  if ! flock -n 9; then
    log "Matomo-DB-backup FAILED (another backup is already running)"
    exit 1
  fi
fi

if [ -z "${MATOMO_DB_PASS:-}" ]; then
  if [ -r "$DB_SECRET_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$DB_SECRET_FILE"
    set +a
  else
    log "Matomo-DB-backup FAILED (database secret file $DB_SECRET_FILE is not readable)"
    exit 1
  fi
fi

DB_PASSWORD="${MATOMO_DB_PASS:-}"
if [ -z "$DB_PASSWORD" ]; then
  log "Matomo-DB-backup FAILED (MATOMO_DB_PASS is not set in $DB_SECRET_FILE)"
  exit 1
fi

TMP_DUMP="${BACKUP_DIR}/.matomo-db-dump.$$.sql"
TMP_ARCHIVE="$(mktemp "${BACKUP_DIR}/.${SNAPSHOT_PREFIX}.XXXXXX")"
FINAL_ARCHIVE="${BACKUP_DIR}/${SNAPSHOT_PREFIX}-$(date +%Y-%m-%d-%H.%M.%S).sql.tar.gz"

cleanup() {
  rm -f "$TMP_DUMP" "$TMP_ARCHIVE"
}
trap cleanup EXIT

log "Matomo-DB-backup started"
log "-------------------------------------------------------------------------------"

if ! docker run --network backend --rm "$MARIADB_IMAGE" \
  mariadb-dump --ssl=0 --single-transaction --routines --triggers --events \
  -h "$MARIA_DB_SERVICE" --user=matomo --password="$DB_PASSWORD" matomo \
  > "$TMP_DUMP" 2>>"$LOG_FILE"; then
  log "Matomo-DB-backup FAILED (dump command returned an error)"
  exit 1
fi

if ! tail -n 5 "$TMP_DUMP" | grep -q "Dump completed"; then
  log "Matomo-DB-backup FAILED (incomplete dump)"
  exit 1
fi

if ! tar zcf "$TMP_ARCHIVE" -C "$(dirname "$TMP_DUMP")" "$(basename "$TMP_DUMP")"; then
  log "Matomo-DB-backup FAILED (compression failed)"
  exit 1
fi

mv "$TMP_ARCHIVE" "$FINAL_ARCHIVE"
chmod 600 "$FINAL_ARCHIVE"
log "Matomo-DB-backup written: $FINAL_ARCHIVE ($(stat -c %s "$FINAL_ARCHIVE") bytes)"

if [ -n "$SYNC_CMD" ]; then
  if ! ARCHIVE_FILE="$FINAL_ARCHIVE" sh -c "$SYNC_CMD" >>"$LOG_FILE" 2>&1; then
    log "Matomo-DB-backup FAILED (off-host sync command failed for $FINAL_ARCHIVE)"
    exit 1
  fi
  log "Off-host sync command completed for $FINAL_ARCHIVE"
fi

NOW="$(date +%s)"
CUTOFF="$((NOW - RETENTION_DAYS * 86400))"
COUNT=0
while IFS= read -r FILE; do
  [ -z "$FILE" ] && continue
  COUNT=$((COUNT + 1))
  if [ "$COUNT" -le "$MIN_BACKUPS" ]; then
    continue
  fi
  MTIME="$(stat -c %Y "$FILE")"
  if [ "$MTIME" -lt "$CUTOFF" ]; then
    rm -f "$FILE"
    log "Removed old backup: $FILE"
  fi
done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name "${SNAPSHOT_PREFIX}-*.sql.tar.gz" -printf "%T@ %p\n" | sort -nr | cut -d' ' -f2-)

log "-------------------------------------------------------------------------------"
log "Matomo-DB-backup finished"
