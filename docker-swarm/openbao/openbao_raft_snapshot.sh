#!/usr/bin/env bash
set -euo pipefail

# Take a raft snapshot from the OpenBao Transit unsealer container.
# Intended to run on the Swarm node hosting the unsealer (oci-amd-2) with
# Docker access. The snapshot token is read from a root-only file or BAO_TOKEN.

CONTAINER_NAME="${OPENBAO_CONTAINER_NAME:-openbao_openbao}"
BACKUP_DIR="${OPENBAO_BACKUP_DIR:-/var/backups/openbao}"
RETENTION_DAYS="${OPENBAO_BACKUP_RETENTION_DAYS:-30}"
MIN_BACKUPS="${OPENBAO_BACKUP_MIN_BACKUPS:-5}"
TOKEN_FILE="${OPENBAO_BACKUP_TOKEN_FILE:-/etc/openbao-backup/token}"
LOG_FILE="${OPENBAO_BACKUP_LOG:-/var/log/openbao-backup.log}"
LOCK_FILE="${OPENBAO_BACKUP_LOCK:-/run/lock/openbao-raft-snapshot.lock}"
SYNC_CMD="${OPENBAO_BACKUP_SYNC_CMD:-}"
SNAPSHOT_PREFIX="openbao-unsealer-raft"

timestamp() {
  date -u "+%Y-%m-%dT%H:%M:%SZ"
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
    log "ERROR: Another raft snapshot is already running"
    exit 1
  fi
fi

if [ -z "${BAO_TOKEN:-}" ]; then
  if [ -r "$TOKEN_FILE" ]; then
    BAO_TOKEN="$(tr -d '\r\n' < "$TOKEN_FILE")"
    export BAO_TOKEN
  else
    log "ERROR: BAO_TOKEN is not set and token file $TOKEN_FILE is not readable"
    exit 1
  fi
fi

CID="$(docker ps -q --filter "name=${CONTAINER_NAME}" --filter "status=running" | head -n 1)"
if [ -z "$CID" ]; then
  log "ERROR: No running OpenBao container matching name '${CONTAINER_NAME}'"
  exit 1
fi

TMP_DIR="$(mktemp -d "${BACKUP_DIR}/.snapshot.XXXXXX")"
TMP_CONTAINER="/tmp/${SNAPSHOT_PREFIX}-$$.snap"
TMP_HOST="${TMP_DIR}/snapshot.snap"
SNAPSHOT_FILE="${BACKUP_DIR}/${SNAPSHOT_PREFIX}-$(date -u +%Y%m%dT%H%M%SZ).snap"

cleanup() {
  docker exec "$CID" rm -f "$TMP_CONTAINER" >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

log "Starting OpenBao raft snapshot from container $CID"

# Renew the periodic backup token before taking the snapshot. The token's
# default policy allows auth/token/renew-self; failure to renew is logged but
# snapshot save will still fail if the token has already expired.
if ! docker exec -e BAO_TOKEN "$CID" bao token renew -self >/dev/null 2>&1; then
  log "WARN: Could not renew the OpenBao backup token; continuing with snapshot attempt"
fi

if ! docker exec -e BAO_TOKEN "$CID" \
  bao operator raft snapshot save "$TMP_CONTAINER" >>"$LOG_FILE" 2>&1; then
  log "ERROR: bao operator raft snapshot save failed"
  exit 1
fi

if ! docker cp "$CID:$TMP_CONTAINER" "$TMP_HOST" >/dev/null; then
  log "ERROR: docker cp of snapshot failed"
  exit 1
fi

if [ ! -s "$TMP_HOST" ]; then
  log "ERROR: Snapshot file is empty"
  exit 1
fi

if command -v gzip >/dev/null 2>&1; then
  if ! gzip -t "$TMP_HOST" >/dev/null 2>&1; then
    log "ERROR: Snapshot failed gzip integrity check"
    exit 1
  fi
fi

mv "$TMP_HOST" "$SNAPSHOT_FILE"
chmod 600 "$SNAPSHOT_FILE"
log "Snapshot written: $SNAPSHOT_FILE ($(stat -c %s "$SNAPSHOT_FILE") bytes)"

if [ -n "$SYNC_CMD" ]; then
  if ! SNAPSHOT_FILE="$SNAPSHOT_FILE" sh -c "$SYNC_CMD" >>"$LOG_FILE" 2>&1; then
    log "ERROR: Off-host sync command failed for $SNAPSHOT_FILE"
    exit 1
  fi
  log "Off-host sync command completed for $SNAPSHOT_FILE"
fi

# Retention: keep at least MIN_BACKUPS newest files; remove files older than
# RETENTION_DAYS beyond the minimum keep count.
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
    log "Removed old snapshot: $FILE"
  fi
done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name "${SNAPSHOT_PREFIX}-*.snap" -printf "%T@ %p\n" | sort -nr | cut -d' ' -f2-)

log "OpenBao raft snapshot backup completed"
