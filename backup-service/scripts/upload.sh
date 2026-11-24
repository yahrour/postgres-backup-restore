#!/bin/bash

set -euo pipefail

# empty = replication disabled
[[ -n "${S3_BUCKET:-}" ]] || exit 0

log_info()  { echo "[INFO] $1"; }
log_error() { echo "[ERROR] $1"; }


ping_fail() {
  [[ -n "${HEALTHCHECK_URL:-}" ]] || return 0
  curl -fsS -m 10 --retry 3 -o /dev/null "${HEALTHCHECK_URL}/fail" || true
}

trap 'ping_fail' ERR

# Newest completed backup
BACKUP=$(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name 'backup_*' ! -name '*_pending' | sort | tail -n 1)
[[ -n "$BACKUP" ]] || { log_error "Upload: no completed backup found"; ping_fail; exit 1; }

NAME=$(basename "$BACKUP")
DEST="s3://${S3_BUCKET}/${S3_PREFIX:-}${NAME}"
DEST="s3://${S3_BUCKET}/${S3_PREFIX:+${S3_PREFIX%/}/}${NAME}"

log_info "Uploading $NAME to $DEST"
aws s3 cp --only-show-errors --recursive "$BACKUP" "$DEST/"

# Marker last: only backups that have it are complete
printf '' | aws s3 cp --only-show-errors - "$DEST/COMPLETE"

log_info "Upload complete: $NAME"
