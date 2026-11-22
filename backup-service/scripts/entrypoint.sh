#!/bin/bash

set -e

log_error()   { echo "[ERROR] $1"; }
log_info()    { echo "[INFO] $1"; }

require_var() {
  if [[ -z "${!1:-}" ]]; then
    log_error "Missing required environment variable: $1"
    exit 1
  fi
}

require_var POSTGRES_HOST
require_var POSTGRES_USER
require_var POSTGRES_PASSWORD
require_var BACKUP_SCHEDULE
require_var BACKUP_DIR
require_var RETENTION_DAYS
require_var MIN_KEEP

export COMPRESSION_LEVEL="${COMPRESSION_LEVEL:-6}"
[[ "$COMPRESSION_LEVEL" =~ ^[0-9]$ ]] || { log_error "COMPRESSION_LEVEL must be 0-9, got: $COMPRESSION_LEVEL"; exit 1; }

echo "${BACKUP_SCHEDULE} /scripts/backup.sh && { /scripts/verify.sh; /scripts/cleanup.sh; }" > /tmp/crontab

# Verify the crontab syntax
supercronic -test /tmp/crontab

log_info "Backup service started (Schedule: ${BACKUP_SCHEDULE})"

exec supercronic /tmp/crontab
