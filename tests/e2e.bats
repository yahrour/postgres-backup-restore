#!/usr/bin/env bats

# End-to-end tests for the backup -> corrupt -> restore -> rollback cycle.
#
# The point of this suite is to prove, automatically, the project's central
# claim: a restore never touches the live database until a working replacement
# has been restored, and a failed restore leaves live data intact.

load 'helpers'

setup_file() {
  start_stack
  seed_demo
}

teardown_file() {
  stop_stack
}

# Helper: count orders in the live `app` database.
orders_count() {
  psql_query app 'SELECT count(*) FROM app.orders;'
}

@test "seed data is present before any backup" {
  [ "$(orders_count)" -eq 16 ]
}

@test "backup.sh produces a completed, non-pending directory" {
  run_backup

  local latest
  latest="$(latest_backup)"
  [ -n "$latest" ]
  [ -d "$latest" ]

  # Atomic rename means no *_pending directory survives a successful run.
  [ -f "$latest/mapping.txt" ]
  [ -f "$latest/globals.sql" ]
  [ -f "$latest/db_settings.sql" ]

  run find "$latest" -name '*.dump' -print
  [ "$status" -eq 0 ]
  [ -n "$output" ]
}

@test "restore recovers rows deleted after the backup" {
  # Ensure we have a fresh backup of the healthy 16-row dataset.
  run_backup
  local latest
  latest="$(latest_backup)"

  # Break the live database.
  psql_query app 'DELETE FROM app.orders;'
  [ "$(orders_count)" -eq 0 ]

  # Stop writers, restore, and check the data is back.
  compose stop postgres-backup
  run_restore "$BACKUPS_DIR" "$latest"
  compose start postgres-backup

  [ "$(orders_count)" -eq 16 ]

  # The swap must have left a rollback copy holding the (empty) broken state.
  [ "$(psql_query postgres "SELECT 1 FROM pg_database WHERE datname='app_old';")" = "1" ]

  # Clean up the rollback copy so later tests can restore again.
  psql_query postgres 'DROP DATABASE app_old WITH (FORCE);'
}

@test "a failed restore leaves the live database untouched" {
  run_backup

  # Point restore at a directory with a corrupted dump. It should fail during
  # the restore-to-tmp phase, i.e. before any swap.
  local broken="${BACKUPS_DIR}/backup_broken"
  run cp -r "$(latest_backup)" "$broken"
  run find "$broken" -name '*.dump' -print -exec truncate -s 10 {} \;

  # Verify corrupting the dump must not have touched live data yet.
  [ "$(orders_count)" -eq 16 ]

  run bash -c "FORCE=1 bash '${PROJECT_ROOT}/scripts/restore.sh' '${BACKUPS_DIR}' '${broken}'" || true

  # Live data is unchanged and no rollback copy was created.
  [ "$(orders_count)" -eq 16 ]
  [ "$(psql_query postgres "SELECT 1 FROM pg_database WHERE datname='app_old';")" = "" ]

  rm -rf "$broken"
}
