#!/usr/bin/env bash

# Shared helpers for the bats end-to-end suite.

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PROJECT_ROOT

# Load test credentials so host-side psql/restore match the container
set -a
source "${PROJECT_ROOT}/tests/test.env"
set +a

# psql and restore.sh read the PG* names, but test.env uses POSTGRES_*
export PGHOST="${PGHOST:-127.0.0.1}"
export PGPORT="${PGPORT:-5432}"
export PGUSER="${PGUSER:-$POSTGRES_USER}"
export PGPASSWORD="${PGPASSWORD:-$POSTGRES_PASSWORD}"

# The default ./backups is root-owned (mode 700) because the backup files are
# created with umask 077. Tests run as an unprivileged user, so mount a
# test-owned directory over /backups instead. It is created in teardown.
export TEST_BACKUPS_DIR="${TEST_BACKUPS_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/pg-backup-test.XXXXXX")}"
# Run the backup container as the current user so files it writes are readable
# by the host-side restore script without sudo.
export TEST_UID
export TEST_GID
TEST_UID="$(id -u)"
TEST_GID="$(id -g)"

# restore.sh reads the backups from the host, so it must see the same directory
# the container writes to.
export BACKUPS_DIR="$TEST_BACKUPS_DIR"

compose() {
  docker compose --project-directory "$PROJECT_ROOT" \
    --env-file "${PROJECT_ROOT}/tests/test.env" \
    -f "${PROJECT_ROOT}/docker-compose.yml" \
    -f "${PROJECT_ROOT}/docker-compose.test.yml" \
    --project-name postgres-backup-restore-test "$@"
}

psql_query() {
  local db="$1" sql="$2"
  psql -X -q -tA -v ON_ERROR_STOP=1 -d "$db" -c "$sql"
}

# Start the stack and wait until postgres answers.
start_stack() {
  compose up -d --build
  local _
  for _ in $(seq 1 60); do
    if psql_query postgres 'SELECT 1;' >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  echo "postgres did not become ready in time" >&2
  return 1
}

stop_stack() {
  compose down -v --remove-orphans || true
  [[ -n "${TEST_BACKUPS_DIR:-}" && -d "$TEST_BACKUPS_DIR" ]] && rm -rf -- "$TEST_BACKUPS_DIR"
}

# Seed the demo database exactly like the README's quick start.
seed_demo() {
  compose exec -T postgres psql -U "${PGUSER}" -d postgres < "${PROJECT_ROOT}/examples/seed.sql"
}

# Note: cron is bypassed so tests don't wait for the schedule
run_backup() {
  compose exec -T postgres-backup /scripts/backup.sh
}

latest_backup() {
  find "$BACKUPS_DIR" -mindepth 1 -maxdepth 1 -type d \
    -name 'backup_*' ! -name '*_pending' 2>/dev/null \
    | sort | tail -n 1
}

# Note: restore.sh refuses to run while a `<db>_old` rollback copy exists
# Note: restore.sh needs a terminal to confirm, FORCE=1 skips the prompt
run_restore() {
  FORCE=1 bash "${PROJECT_ROOT}/scripts/restore.sh" "$@"
}
