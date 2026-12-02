#!/bin/bash
set -euo pipefail

# No bucket configured means replication is off
[[ -n "${S3_BUCKET:-}" ]] || exit 0

log_info()  { echo "[INFO] $1"; }
log_error() { echo "[ERROR] $1"; }

ping_fail() {
  [[ -n "${HEALTHCHECK_URL:-}" ]] || return 0
  curl -fsS -m 10 --retry 3 -o /dev/null "${HEALTHCHECK_URL}/fail" || true
}

PREFIX="${S3_PREFIX:+${S3_PREFIX%/}/}"

# 0 = already uploaded, 1 = not uploaded yet, 2 = could not tell
remote_status() {
  local err
  if err=$(aws s3api head-object --bucket "$S3_BUCKET" \
             --key "${PREFIX}$1/COMPLETE" 2>&1 >/dev/null); then
    return 0
  fi
  if [[ "$err" == *"Not Found"* || "$err" == *"(404)"* ]]; then
    return 1
  fi
  log_error "Could not check the COMPLETE marker for $1: $err"
  return 2
}

upload_backup() {
  local backup="$1" name dest
  name=$(basename "$backup")
  dest="s3://${S3_BUCKET}/${PREFIX}${name}"

  log_info "Uploading $name to $dest"
  aws s3 cp --only-show-errors --recursive "$backup" "$dest/" || return 1

  # Marker last: only backups that have it are complete
  printf '' | aws s3 cp --only-show-errors - "$dest/COMPLETE" || return 1

  log_info "Upload complete: $name"
}

failed=0
# Oldest first, so a backlog clears in order.
while IFS= read -r backup; do
  name=$(basename "$backup")
  rc=0
  remote_status "$name" || rc=$?

  case "$rc" in
    0) continue ;;
    1) upload_backup "$backup" || { log_error "Upload failed: $name"; failed=$((failed + 1)); } ;;
    *) failed=$((failed + 1)) ;;
  esac
done < <(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name 'backup_*' ! -name '*_pending' | sort)

if (( failed > 0 )); then
  log_error "$failed backup(s) were not uploaded; they will be retried on the next run"
  ping_fail
  exit 1
fi
