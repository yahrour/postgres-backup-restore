#!/bin/bash

set -euo pipefail

log_info()    { echo "[INFO] $1"; }
log_success() { echo "[SUCCESS] $1"; }
log_error()   { echo "[ERROR] $1"; }
log_warn()    { echo "[WARNING] $1"; }

require_var() {
  if [[ -z "${!1:-}" ]]; then
    log_error "Missing required environment variable: $1"
    exit 1
  fi
}


VERIFY_BACKUPS="${VERIFY_BACKUPS:-true}"
if [[ "$VERIFY_BACKUPS" != "true" ]]; then
  log_info "Backup verification disabled (VERIFY_BACKUPS=$VERIFY_BACKUPS)"
  exit 0
fi

require_var BACKUP_DIR
require_var POSTGRES_HOST
require_var POSTGRES_USER
export PGPASSWORD="$POSTGRES_PASSWORD"
export PGOPTIONS="-c client_min_messages=warning" # hide NOTICE messages


VERIFY_DB="verify_tmp"

ping_healthcheck() {
  local suffix="${1:-}"
  [[ -n "${HEALTHCHECK_URL:-}" ]] || return 0
  curl -fsS -m 10 --retry 3 -o /dev/null "${HEALTHCHECK_URL}${suffix}" || log_warn "Could not reach healthcheck service"
}

pg() {
  local db="$1"; shift
  psql -h "$POSTGRES_HOST" -U "$POSTGRES_USER" -d "$db" -X -q -tA -v ON_ERROR_STOP=1 "$@"
}

drop_verify_db() {
  pg postgres -c "DROP DATABASE IF EXISTS \"$VERIFY_DB\" WITH (FORCE);" > /dev/null
}

trap 'drop_verify_db || true' EXIT

verify_dump() {
  local dump="$1" db_name="$2"
  local list tables

  drop_verify_db
  pg postgres -c "CREATE DATABASE \"$VERIFY_DB\" TEMPLATE template0;" > /dev/null

  # Same filter as restore.sh: skip the entry that targets the original database name
  list=$(pg_restore --list "$dump" | grep -v 'DATABASE PROPERTIES') || return 1

  pg_restore -h "$POSTGRES_HOST" -U "$POSTGRES_USER" --no-owner --exit-on-error \
    --dbname "$VERIFY_DB" --use-list /dev/stdin "$dump" <<< "$list" || return 1

  tables=$(pg "$VERIFY_DB" -c "SELECT count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema');") || return 1
  if [[ "$tables" -lt 1 ]]; then
    log_warn "$db_name: restored OK but contains no tables"
  else
    log_info "$db_name: OK ($tables tables)"
  fi
}

# Newest completed backup
BACKUP=$(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name 'backup_*' ! -name '*_pending' | sort | tail -n 1)
if [[ -z "$BACKUP" ]]; then
  log_error "Verification: no completed backup found in $BACKUP_DIR"
  ping_healthcheck /fail
  exit 1
fi

log_info "Verifying $(basename "$BACKUP")"

failed=0
while IFS=$'\t' read -r file db_name; do
  [[ -n "$file" ]] || continue
  if ! verify_dump "$BACKUP/$file" "$db_name"; then
    log_error "$db_name: verification FAILED ($file)"
    failed=$((failed + 1))
  fi
done < "$BACKUP/mapping.txt"

if (( failed > 0 )); then
  log_error "Backup verification failed for $failed database(s)"
  ping_healthcheck /fail
  exit 1
fi

log_success "Backup verified: $(basename "$BACKUP")"
