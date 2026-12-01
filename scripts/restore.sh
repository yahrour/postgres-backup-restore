#!/bin/bash

set -euo pipefail

# Logging
if [[ -t 1 ]]; then
  RED='\033[0;31m'; BLUE='\033[0;34m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
else
  RED=''; BLUE=''; GREEN=''; YELLOW=''; NC=''
fi

log_info()    { echo -e "${BLUE}[INFO] $1${NC}"; }
log_success() { echo -e "${GREEN}[SUCCESS] $1${NC}"; }
log_warn()    { echo -e "${YELLOW}[WARNING] $1${NC}"; }
log_error()   { echo -e "${RED}[ERROR] $1${NC}"; }
die()         { log_error "$*"; exit 1; }

sql_str()  { local v="${1//\'/\'\'}"; printf "'%s'" "$v"; }
sql_name() { local v="${1//\"/\"\"}"; printf '"%s"' "$v"; }

sql() { psql -X -q -tA -v ON_ERROR_STOP=1 -d "postgres" -c "$1"; }

db_exists() {
  local found
  found=$(sql "SELECT 1 FROM pg_database WHERE datname = $(sql_str "$1");")
  [[ "$found" == "1" ]]
}

drop_db() {
  sql "DROP DATABASE IF EXISTS $(sql_name "$1") WITH (FORCE);"
}

require_var() {
  [[ -n "${!1:-}" ]] || die "Missing required environment variable: $1"
}


WORK_DIR=""
trap '[[ -z "$WORK_DIR" ]] || rm -rf -- "$WORK_DIR"' EXIT

decrypt_backup() {
  compgen -G "$BACKUP/*.age" > /dev/null || return 0

  command -v age > /dev/null || die "This backup is encrypted but age is not installed on this host"
  [[ -n "${AGE_IDENTITY_FILE:-}" && -r "$AGE_IDENTITY_FILE" ]] \
    || die "This backup is encrypted. Set AGE_IDENTITY_FILE to your readable private key file"

  WORK_DIR=$(mktemp -d)
  cp -- "$BACKUP/mapping.txt" "$WORK_DIR/"

  local f
  for f in "$BACKUP"/*.age; do
    log_info "Decrypting $(basename "$f")"
    age -d -i "$AGE_IDENTITY_FILE" -o "$WORK_DIR/$(basename "${f%.age}")" "$f" \
      || die "Could not decrypt $(basename "$f") (wrong key or corrupted file)"
  done

  BACKUP="$WORK_DIR"
}

verify_backup() {
  local backups_root="$1"
  local requested="${2:-}"
  local latest

  if [[ -n "$requested" ]]; then
    BACKUP="$requested"
  else
    # Names are timestamps, so the last one sorted is the newest
    latest=$(find "$backups_root" -mindepth 1 -maxdepth 1 -type d -name 'backup_*' ! -name '*pending' \
               2>/dev/null | sort | tail -n 1 || true)
    [[ -n "$latest" ]] || die "No backup_* directory found in $backups_root"
    BACKUP="$latest"
  fi

  [[ -d "$BACKUP" ]] || die "Backup directory not found: $BACKUP"
  [[ -r "$BACKUP" && -x "$BACKUP" ]] || die "Backup directory is not readable: $BACKUP"
  [[ -f "${BACKUP}/mapping.txt" ]] || die "Missing ${BACKUP}/mapping.txt"

  if ! compgen -G "$BACKUP/*.dump" > /dev/null && ! compgen -G "$BACKUP/*.dump.age" > /dev/null; then
    die "No *.dump files in $BACKUP"
  fi

  BACKUP_SRC="$BACKUP"
}

confirm_prompt() {
  local dump db_name answer

  log_warn "This will replace the following databases:"
  for dump in "$BACKUP"/*.dump; do
    db_name=$(db_name_for_dump "$dump") || die "No entry for ${dump##*/} in ${BACKUP}/mapping.txt"
    log_warn "  - $db_name"
  done

  log_info "Backup: $(basename "$BACKUP_SRC")"

  [[ "${FORCE:-0}" == "1" ]] && { log_warn "FORCE=1: skipping confirmation"; return 0; }

  # Without a terminal read fails at EOF, and set -e would abort
  if [[ ! -t 0 ]]; then
    die "No terminal to confirm on. Re-run with FORCE=1 to skip the prompt."
  fi

  read -r -p "Type 'yes' to continue: " answer || die "Aborted"
  [[ "$answer" == "yes" ]] || die "Aborted"
}

# backup.sh writes mapping.txt as `<dump filename>\t<database name>`, because the file name
# is a sanitised, hashed form of the database name (`app-7d104347.dump` -> `app`).
db_name_for_dump() {
  local dump_file="${1##*/}"
  local mapped_file db_name

  while IFS=$'\t' read -r mapped_file db_name; do
    if [[ "$mapped_file" == "$dump_file" ]]; then
      printf '%s\n' "$db_name"
      return 0
    fi
  done < "${BACKUP}/mapping.txt"

  return 1
}

# globals.sql is raw pg_dumpall output: no IF NOT EXISTS clauses, so a re-run fails on
# everything that already exists. Classify the errors instead of aborting on the first one.
restore_globals() {
  local sql_file="$1"
  local output tolerated fatal skipped

  output=$(psql -X -q -b -d postgres -v ON_ERROR_STOP=0 -f "$sql_file" 2>&1) || {
    log_error "Could not run $sql_file"
    printf '%s\n' "$output" >&2
    exit 1
  }

  tolerated='already exists|is already a member of role'
  fatal=$(printf '%s\n' "$output" | grep -E '(ERROR|FATAL):' | grep -Ev "$tolerated" || true)
  skipped=$(printf '%s\n' "$output" | grep -E '(ERROR|FATAL):' | grep -Ec "$tolerated" || true)

  if [[ -n "$fatal" ]]; then
    log_error "Cluster globals failed $sql_file"
    printf '%s\n' "$fatal" >&2
    exit 1
  fi

  if [[ "$skipped" -gt 0 ]]; then
    log_warn "Globals: $skipped statement(s) skipped (already applied)"
  fi
}

restore_db_settings() {
  local file="${BACKUP}/db_settings.sql"

  if [[ ! -f "$file" ]]; then
    log_warn "No db_settings.sql in this backup; database-level settings were not restored"
    return 0
  fi

  [[ -s "$file" ]] || return 0

  log_info "Applying database-level settings"
  psql -X -q -d postgres -v ON_ERROR_STOP=1 -f "$file" \
    || die "Database-level settings failed AFTER the swap; the restored databases are live. Fix the cause, then apply db_settings.sql from ${BACKUP_SRC} (decrypt it with age first if it ends in .age)"
}

restore_to_tmp() {
  local dump="$1"
  local dump_file db_name tmp_db toc list

  dump_file=$(basename "$dump")

  db_name=$(db_name_for_dump "$dump") || die "No entry for $dump_file in ${BACKUP}/mapping.txt"
  tmp_db="${db_name}_tmp"

  log_info "Restoring $dump_file -> $tmp_db"

  drop_db "$tmp_db"
  sql "CREATE DATABASE $(sql_name "$tmp_db") TEMPLATE template0;"

  toc=$(pg_restore --list "$dump") || die "Cannot read the archive in $dump_file"
  list=$(printf '%s\n' "$toc" | grep -v 'DATABASE PROPERTIES') || die "Empty TOC in $dump_file"

  if ! pg_restore --no-owner --exit-on-error --dbname "$tmp_db" \
       --use-list /dev/stdin "$dump" <<< "$list"; then
    log_error "pg_restore failed for $dump_file; left $tmp_db in place for inspection"
    return 1
  fi
}

loop_over_dbs_and_restore() {
  local dump

  # globals.sql holds cluster-wide objects (roles, etc...)
  if [[ -f "${BACKUP}/globals.sql" ]]; then
    log_info "Executing globals.sql"
    restore_globals "${BACKUP}/globals.sql"
  else
    log_warn "No globals.sql in this backup; roles must already exist"
  fi

  for dump in "$BACKUP"/*.dump; do
    restore_to_tmp "$dump"
  done
}

swap_databases() {
  local dump db_name tmp_db old_db

  for dump in "$BACKUP"/*.dump; do

    db_name=$(db_name_for_dump "$dump") || die "No entry for $(basename "$dump") in ${BACKUP}/mapping.txt"
    tmp_db="${db_name}_tmp"
    old_db="${db_name}_old"

    # Never touch the live database unless the restored copy is actually there
    db_exists "$tmp_db" || die "Restored database $tmp_db is missing; leaving $db_name untouched"

    if db_exists "$db_name"; then
      sql "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = $(sql_str "$db_name") AND pid <> pg_backend_pid();" > /dev/null
      sql "ALTER DATABASE $(sql_name "$db_name") RENAME TO $(sql_name "$old_db");"
    fi
    sql "ALTER DATABASE $(sql_name "$tmp_db") RENAME TO $(sql_name "$db_name");"
    log_info "$db_name swapped"
  done
}

check_leftovers_old_dbs() {
  local mapped_file db_name

  while IFS=$'\t' read -r mapped_file db_name; do
    if db_exists "${db_name}_old"; then
      die "${db_name}_old exists (rollback copy from the last restore). Drop it once you no longer need it, then re-run."
    fi
  done < "${BACKUP}/mapping.txt"
}

print_summary() {
  local dump db_name size

  log_success "Restore complete"
  log_info "Backup: $(basename "$BACKUP_SRC")"

  for dump in "$BACKUP"/*.dump; do
    db_name=$(db_name_for_dump "$dump") || die "No entry for ${dump##*/} in ${BACKUP}/mapping.txt"
    size=$(sql "SELECT pg_size_pretty(pg_database_size($(sql_str "$db_name")));") \
      || die "Database $db_name does not exist after the restore"
    log_info "Database: $db_name ($size)"
    if db_exists "${db_name}_old"; then
      log_info "Rollback copy: ${db_name}_old (drop it once you're happy with the restore)"
    fi
  done
}

# Main
[[ $# -ge 1 ]] || die "Usage: $0 <backups_dir> [backup_dir]"

require_var PGUSER
require_var PGHOST
require_var PGPORT

export PGOPTIONS="-c client_min_messages=warning" # hide NOTICE messages

verify_backup "$@"
check_leftovers_old_dbs
decrypt_backup
confirm_prompt
loop_over_dbs_and_restore
swap_databases
restore_db_settings
print_summary
