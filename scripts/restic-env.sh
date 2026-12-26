#!/usr/bin/env bash
# Load the restic repository credentials into the current shell.
#
# Usage:
#   source scripts/restic-env.sh
#   restic snapshots
#
# Optional:
#   RESTIC_SECRETS_FILE=/path/to/restic-ansible-vars.yml source scripts/restic-env.sh

if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then
  echo "ERROR: This script must be sourced, not executed." >&2
  echo "Run: source $0" >&2
  exit 1
fi

_restic_secrets_file="${RESTIC_SECRETS_FILE:-$HOME/.secrets/backups/restic-ansible-vars.yml}"

if [ ! -r "$_restic_secrets_file" ]; then
  echo "ERROR: Cannot read restic secrets file: $_restic_secrets_file" >&2
  echo "Set RESTIC_SECRETS_FILE or create the file with mode 0600." >&2
  unset _restic_secrets_file
  return 1
fi

_restic_mode="$(stat -c %a "$_restic_secrets_file" 2>/dev/null || true)"
if [ -n "$_restic_mode" ] && [ "$_restic_mode" != "600" ] && [ "$_restic_mode" != "400" ]; then
  echo "WARNING: $_restic_secrets_file has permissions $_restic_mode; recommended mode is 0600." >&2
fi

_restic_value() {
  awk -v key="$1" '
    $0 ~ "^" key ":" {
      sub("^" key ":[[:space:]]*", "")
      if (substr($0, 1, 1) == "\"" && substr($0, length($0), 1) == "\"") {
        $0 = substr($0, 2, length($0) - 2)
      }
      print
      exit
    }
  ' "$_restic_secrets_file"
}

_restic_endpoint="$(_restic_value restic_s3_endpoint)"
_restic_bucket="$(_restic_value restic_s3_bucket)"
_restic_region="$(_restic_value restic_s3_region)"
_restic_access_key="$(_restic_value restic_s3_access_key_id)"
_restic_secret_key="$(_restic_value restic_s3_secret_access_key)"
_restic_password="$(_restic_value restic_backup_password)"

for _restic_var in _restic_endpoint _restic_bucket _restic_region _restic_access_key _restic_secret_key _restic_password; do
  if [ -z "${!_restic_var}" ]; then
    echo "ERROR: Missing required value in $_restic_secrets_file: ${_restic_var#_restic_}" >&2
    unset _restic_secrets_file _restic_mode _restic_endpoint _restic_bucket _restic_region _restic_access_key _restic_secret_key _restic_password _restic_var
    return 1
  fi
done

export RESTIC_REPOSITORY="s3:${_restic_endpoint}/${_restic_bucket}/restic"
export AWS_ACCESS_KEY_ID="$_restic_access_key"
export AWS_SECRET_ACCESS_KEY="$_restic_secret_key"
export AWS_DEFAULT_REGION="$_restic_region"
export RESTIC_PASSWORD="$_restic_password"

if [ -z "${RESTIC_ENV_QUIET:-}" ]; then
  echo "Restic environment loaded for repository: $RESTIC_REPOSITORY"
fi

unset _restic_secrets_file _restic_mode _restic_endpoint _restic_bucket _restic_region \
      _restic_access_key _restic_secret_key _restic_password _restic_var
unset -f _restic_value
