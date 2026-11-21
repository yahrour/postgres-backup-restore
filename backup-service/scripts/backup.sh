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
export PGPASSWORD="$POSTGRES_PASSWORD"

# Remove the pending directory on any exit. After a failure or a stop, it removes leftovers.
trap 'rm -rf -- "$PENDING_PATH"' EXIT

# Utils
ping_healthcheck() {
  local suffix="${1:-}"
  [[ -n "${HEALTHCHECK_URL:-}" ]] || return 0
  curl -fsS -m 10 --retry 3 -o /dev/null "${HEALTHCHECK_URL}${suffix}" || log_warn "Could not reach healthcheck service"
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
}


dump_pg_cluster() {
  mkdir -p "$PENDING_PATH"

  touch "${PENDING_PATH}/mapping.txt"

  # Dump Cluster-Wide Globals (Roles, etc...)
  if ! pg_dumpall -h "$POSTGRES_HOST" -U "$POSTGRES_USER" --globals-only > "$GLOBAL_SQL"; then
    log_error "Failed to dump cluster-wide globals"
    return 1;
  fi

  dump_db_settings || return 1

  local -a db_names
  mapfile -t db_names < <(
    psql -h "$POSTGRES_HOST" -U "$POSTGRES_USER" -d postgres -Atc \
      "SELECT datname FROM pg_database WHERE datistemplate=false"
  )

  if [ ${#db_names[@]} -eq 0 ]; then
      log_error "Postgresql cluster have no database to backup"
      return 1;
  fi

  for db_name in "${db_names[@]}"; do
    if [ "$db_name" != "postgres" ]; then
        local file="$(safe_name "$db_name").dump";
        add_key_value "$file" "$db_name"
        dump_db "$db_name" "$PENDING_PATH/$file.tmp" || return 1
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
