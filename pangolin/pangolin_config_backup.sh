#!/usr/bin/env bash
set -euo pipefail
umask 077

# Pangolin configuration/database/secrets backup script.
# Runs on oci-arm-2 where /opt/pangolin/config lives. Creates a consistent
# SQLite snapshot, then archives the Pangolin config tree for restic.

CONFIG_DIR="${PANGOLIN_CONFIG_DIR:-/opt/pangolin/config}"
BACKUP_DIR="${PANGOLIN_BACKUP_DIR:-/var/backups/pangolin}"
LOG_FILE="${PANGOLIN_BACKUP_LOG:-/var/log/pangolin-backup.log}"
RETENTION_DAYS="${PANGOLIN_BACKUP_RETENTION_DAYS:-10}"
MIN_BACKUPS="${PANGOLIN_BACKUP_MIN_BACKUPS:-5}"
LOCK_FILE="${PANGOLIN_BACKUP_LOCK:-/run/lock/pangolin-config-backup.lock}"
SYNC_CMD="${PANGOLIN_BACKUP_SYNC_CMD:-}"
SNAPSHOT_PREFIX="pangolin-config"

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
    log "Pangolin-config-backup FAILED (another backup is already running)"
    exit 1
  fi
fi

if [ ! -d "$CONFIG_DIR" ]; then
  log "Pangolin-config-backup FAILED (config directory $CONFIG_DIR is missing)"
  exit 1
fi

for REQUIRED_FILE in config.yml key db/db.sqlite; do
  if [ ! -f "${CONFIG_DIR}/${REQUIRED_FILE}" ]; then
    log "Pangolin-config-backup FAILED (required file ${CONFIG_DIR}/${REQUIRED_FILE} is missing)"
    exit 1
  fi
done

if ! command -v python3 >/dev/null 2>&1; then
  log "Pangolin-config-backup FAILED (python3 is required for SQLite snapshot)"
  exit 1
fi

TMP_DIR="$(mktemp -d "${BACKUP_DIR}/.${SNAPSHOT_PREFIX}.XXXXXX")"
TMP_DB_DIR="${TMP_DIR}/db"
TMP_SNAPSHOT_DB="${TMP_DB_DIR}/db.sqlite"
TMP_TAR="${TMP_DIR}/config.tar"
TMP_ARCHIVE="$(mktemp "${BACKUP_DIR}/.${SNAPSHOT_PREFIX}.XXXXXX.tar.gz")"
FINAL_ARCHIVE="${BACKUP_DIR}/${SNAPSHOT_PREFIX}-$(date +%Y-%m-%d-%H.%M.%S).tar.gz"

cleanup() {
  rm -rf "$TMP_DIR"
  rm -f "$TMP_ARCHIVE"
}
trap cleanup EXIT

log "Pangolin-config-backup started"
log "-------------------------------------------------------------------------------"

mkdir -p "$TMP_DB_DIR"
if ! python3 - "$CONFIG_DIR/db/db.sqlite" "$TMP_SNAPSHOT_DB" >>"$LOG_FILE" 2>&1 <<'PY'
import sqlite3
import sys

src_path, dst_path = sys.argv[1], sys.argv[2]
src = sqlite3.connect(src_path, timeout=30)
dst = sqlite3.connect(dst_path)
try:
    src.backup(dst)
finally:
    dst.close()
    src.close()

check = sqlite3.connect(dst_path)
try:
    result = check.execute("PRAGMA integrity_check").fetchone()
finally:
    check.close()
if not result or result[0] != "ok":
    raise SystemExit(f"SQLite integrity check failed: {result!r}")
print("SQLite snapshot and integrity_check OK")
PY
then
  log "Pangolin-config-backup FAILED (SQLite snapshot command returned an error)"
  exit 1
fi

# Include the full config tree (config.yml, key, GeoLite, letsencrypt/acme.json,
# traefik config, CrowdSec config/secrets/DB). Exclude logs, old automatic DB
# backups, and the live SQLite file so the consistent snapshot can replace it.
if ! tar cf "$TMP_TAR" \
  -C "$CONFIG_DIR" \
  --exclude='./traefik/logs' \
  --exclude='./logs' \
  --exclude='./db/backups' \
  --exclude='./db/db.sqlite' \
  . >>"$LOG_FILE" 2>&1; then
  log "Pangolin-config-backup FAILED (tar creation returned an error)"
  exit 1
fi

if ! tar rf "$TMP_TAR" -C "$TMP_DIR" ./db/db.sqlite >>"$LOG_FILE" 2>&1; then
  log "Pangolin-config-backup FAILED (adding SQLite snapshot to archive failed)"
  exit 1
fi

if ! gzip -c "$TMP_TAR" > "$TMP_ARCHIVE"; then
  log "Pangolin-config-backup FAILED (compression failed)"
  exit 1
fi

if ! tar tzf "$TMP_ARCHIVE" >/dev/null 2>>"$LOG_FILE"; then
  log "Pangolin-config-backup FAILED (archive integrity check failed)"
  exit 1
fi

for CHECK_MEMBER in ./config.yml ./key ./db/db.sqlite; do
  if ! tar tzf "$TMP_ARCHIVE" "$CHECK_MEMBER" >/dev/null 2>&1; then
    log "Pangolin-config-backup FAILED (archive is missing $CHECK_MEMBER)"
    exit 1
  fi
done

mv "$TMP_ARCHIVE" "$FINAL_ARCHIVE"
chmod 600 "$FINAL_ARCHIVE"
log "Pangolin-config-backup written: $FINAL_ARCHIVE ($(stat -c %s "$FINAL_ARCHIVE") bytes)"

if [ -n "$SYNC_CMD" ]; then
  if ! ARCHIVE_FILE="$FINAL_ARCHIVE" sh -c "$SYNC_CMD" >>"$LOG_FILE" 2>&1; then
    log "Pangolin-config-backup FAILED (off-host sync command failed for $FINAL_ARCHIVE)"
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
done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name "${SNAPSHOT_PREFIX}-*.tar.gz" -printf "%T@ %p\n" | sort -nr | cut -d' ' -f2-)

log "-------------------------------------------------------------------------------"
log "Pangolin-config-backup finished"
