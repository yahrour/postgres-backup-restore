#!/bin/bash

set -euo pipefail

# Set default permissions for new created backups .dump (only the owner have access)
umask 077

# Logging
log_info()    { echo "[INFO] $1"; }
log_success() { echo "[SUCCESS] $1"; }
log_error()   { echo "[ERROR] $1"; }
log_warn()    { echo "[WARNING] $1"; }

# Vars
TIMESTAMP=$(date +"%Y-%m-%d_%H-%M-%S")
BACKUP_PATH="$BACKUP_DIR/backup_${TIMESTAMP}"   # final directory name
PENDING_PATH="${BACKUP_PATH}_pending"           # where files are built until the backup is complete
GLOBAL_SQL="$PENDING_PATH/globals.sql.tmp"
VERIFY_DB="verify_tmp"
export PGPASSWORD="$POSTGRES_PASSWORD"
export PGOPTIONS="-c client_min_messages=warning" # hide NOTICE messages

drop_verify_db() {
  pg postgres -c "DROP DATABASE IF EXISTS \"$VERIFY_DB\" WITH (FORCE);" > /dev/null
}

# Remove the pending directory on any exit. After a failure or a stop, it removes leftovers.
trap 'rm -rf -- "$PENDING_PATH"; [[ "$VERIFY_BACKUPS" == "true" ]] && { drop_verify_db || true; }' EXIT

# Utils
ping_healthcheck() {
  local suffix="${1:-}"
  [[ -n "${HEALTHCHECK_URL:-}" ]] || return 0
  curl -fsS -m 10 --retry 3 -o /dev/null "${HEALTHCHECK_URL}${suffix}" || log_warn "Could not reach healthcheck service"
}

ENCRYPTION_PUBLIC_KEY="${ENCRYPTION_PUBLIC_KEY:-}"

# Encrypt "<name>.tmp" into "<name>.age.tmp" and delete the plaintext
protect() {
  local plain="$1"
  [[ -n "$ENCRYPTION_PUBLIC_KEY" ]] || return 0
  if ! age -r "$ENCRYPTION_PUBLIC_KEY" -o "${plain%.tmp}.age.tmp" "$plain"; then
    log_error "Failed to encrypt $(basename "$plain")"
    return 1
  fi
  rm -f -- "$plain"
}

pg() {
  local db="$1"; shift
  psql -h "$POSTGRES_HOST" -U "$POSTGRES_USER" -d "$db" -X -q -tA -v ON_ERROR_STOP=1 "$@"
}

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

safe_name() {
  local name="$1"
  local clean="${name//[^A-Za-z0-9_-]/_}"          # replace unsafe characters
  local hash
  hash=$(printf '%s' "$name" | sha1sum | cut -c1-8)
  echo "${clean:0:40}-${hash}"
}

dump_db() {
  if ! pg_dump -F c -Z "$COMPRESSION_LEVEL" -h "$POSTGRES_HOST" -U "$POSTGRES_USER" -d "$1" -f "$2"; then
    log_error "Failed to backup $1 database"
    return 1;
  fi
}

add_key_value() {
  local key=$1
  local value=$2
  local file="${PENDING_PATH}/mapping.txt"

  printf '%s\t%s\n' "$key" "$value" >> "$file"
}

dump_db_settings() {
  local work="$PENDING_PATH/schema_all.sql.work"
  local out="$PENDING_PATH/db_settings.sql.tmp"

  if ! pg_dumpall -h "$POSTGRES_HOST" -U "$POSTGRES_USER" --schema-only -f "$work"; then
    log_error "Failed to dump cluster schema for database settings"
    return 1
  fi

  # grep exits 1 when nothing matches, which is fine (no settings configured)
  grep -E '^ALTER (DATABASE .+ SET |ROLE .+ IN DATABASE .+ SET )' "$work" > "$out" || true
  rm -f -- "$work"
  protect "$out" || return 1
}


dump_pg_cluster() {
  mkdir -p "$PENDING_PATH"

  touch "${PENDING_PATH}/mapping.txt"

  # Dump Cluster-Wide Globals (Roles, etc...)
  if ! pg_dumpall -h "$POSTGRES_HOST" -U "$POSTGRES_USER" --globals-only > "$GLOBAL_SQL"; then
    log_error "Failed to dump cluster-wide globals"
    return 1;
  fi

  protect "$GLOBAL_SQL" || return 1

  dump_db_settings || return 1

  local -a db_names
  mapfile -t db_names < <(
    psql -h "$POSTGRES_HOST" -U "$POSTGRES_USER" -d postgres -Atc \
      "SELECT datname FROM pg_database WHERE datistemplate=false AND datname <> '$VERIFY_DB'"
  )

  if [ ${#db_names[@]} -eq 0 ]; then
      log_error "Postgresql cluster have no database to backup"
      return 1;
  fi

  for db_name in "${db_names[@]}"; do
    if [ "$db_name" != "postgres" ]; then
        local file
        file="$(safe_name "$db_name").dump"
        add_key_value "$file" "$db_name"
        dump_db "$db_name" "$PENDING_PATH/$file.tmp" || return 1
        if [[ "$VERIFY_BACKUPS" == "true" ]]; then
          verify_dump "$PENDING_PATH/$file.tmp" "$db_name" || return 1
        fi
        protect "$PENDING_PATH/$file.tmp" || return 1
    fi
  done
}

log_info "Starting database backup at $TIMESTAMP"

ping_healthcheck /start
if dump_pg_cluster; then

  # Strip .tmp from every file in the pending directory
  for file in "$PENDING_PATH"/*.tmp
  do
      mv -n -- "$file" "${file%.tmp}"
  done

  # rename the backup directory to mark it as completed
  mv -n -- "$PENDING_PATH" "$BACKUP_PATH"
  ping_healthcheck
  log_success "Backup successfully created: $BACKUP_PATH"
else
  ping_healthcheck /fail
  log_error "Backup failed"
  exit 1
fi
