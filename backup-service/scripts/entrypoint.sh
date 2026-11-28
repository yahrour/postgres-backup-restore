#!/bin/bash

set -e

log_error()   { echo "[ERROR] $1"; }
log_warn()    { echo "[WARNING] $1"; }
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

[[ -z "${ENCRYPTION_PUBLIC_KEY:-}" || "$ENCRYPTION_PUBLIC_KEY" =~ ^age1[a-z0-9]{58}$ ]] \
  || { log_error "ENCRYPTION_PUBLIC_KEY must be an age public key (age1...)"; exit 1; }

if [[ -n "${S3_BUCKET:-}" && -z "${ENCRYPTION_PUBLIC_KEY:-}" ]]; then
  log_warn "S3_BUCKET is set but ENCRYPTION_PUBLIC_KEY is empty: backups will be uploaded unencrypted"
fi

export VERIFY_BACKUPS="${VERIFY_BACKUPS:-true}"
[[ "$VERIFY_BACKUPS" == "true" || "$VERIFY_BACKUPS" == "false" ]] \
  || { log_error "VERIFY_BACKUPS must be true or false, got: $VERIFY_BACKUPS"; exit 1; }

if [[ -n "${S3_BUCKET:-}" ]]; then
  require_var AWS_ACCESS_KEY_ID
  require_var AWS_SECRET_ACCESS_KEY
  require_var AWS_DEFAULT_REGION
fi

echo "${BACKUP_SCHEDULE} /scripts/backup.sh && { /scripts/upload.sh; /scripts/cleanup.sh; }" > /tmp/crontab

# Verify the crontab syntax
supercronic -test /tmp/crontab

log_info "Backup service started (Schedule: ${BACKUP_SCHEDULE})"

exec supercronic /tmp/crontab
