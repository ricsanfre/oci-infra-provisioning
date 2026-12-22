#!/bin/bash
set -euo pipefail

# Matomo mariadb backup script

#Define a timestamp function
timestamp() {
date "+%b %d %Y %T %Z"
}

#Define load environment variables file function
envup() {
  local file=$1

  if [ -f "$file" ]; then
    set -a
    source "$file"
    set +a
  else
    echo "No $file file found" 1>&2
    return 1
  fi
}

MARIA_DB_SERVICE=db
MARIADB_IMAGE="${MARIADB_IMAGE:-mariadb:11.8.10}"
BACKUP_DIR=./backup
LOG=./backup.log
# Load matomo db environme variables file
envup ./.db.secret

DB_PASSWORD="${MATOMO_DB_PASS:-}"
if [ -z "${DB_PASSWORD}" ]; then
  echo "MATOMO_DB_PASS is not set in .db.secret" >&2
  exit 1
fi

mkdir -p "${BACKUP_DIR}"
TMP_DUMP="${BACKUP_DIR}/matomo-db-dump.sql"
trap 'rm -f "${TMP_DUMP}"' EXIT

# Add timestamp
echo "$(timestamp): Matmo-DB-backup started" | tee -a "$LOG"
echo "-------------------------------------------------------------------------------" | tee -a "$LOG"

# Execute Mariadb dump command through a one-off container attached to the backend overlay network
# Disable TLS because the local MariaDB server uses a self-signed certificate
if ! docker run --network backend --rm "${MARIADB_IMAGE}" \
  mariadb-dump --ssl=0 --single-transaction --routines --triggers --events \
  -h "${MARIA_DB_SERVICE}" --user=matomo --password="${DB_PASSWORD}" matomo \
  > "${TMP_DUMP}" 2>> "$LOG"; then
  echo "$(timestamp): Matmo-DB-backup FAILED (dump command returned an error)" | tee -a "$LOG" >&2
  exit 1
fi

if ! tail -n 5 "${TMP_DUMP}" | grep -q "Dump completed"; then
  echo "$(timestamp): Matmo-DB-backup FAILED (incomplete dump)" | tee -a "$LOG" >&2
  exit 1
fi

# Compress dump file
tar zcf "${BACKUP_DIR}/matomo-mariadb-database-$(date +%Y-%m-%d-%H.%M.%S).sql.tar.gz" "${TMP_DUMP}"

# Delete old backup files
find "${BACKUP_DIR}" -mtime +10 -exec rm {} +

# Add timestamp
echo "-------------------------------------------------------------------------------" | tee -a "$LOG"
echo "$(timestamp): Matomo DB backup finished" | tee -a "$LOG"
printf "\n" | tee -a "$LOG"
