#!/bin/bash
set -euo pipefail

# Logging
if [[ -t 2 ]]; then
  RED='\033[0;31m'; BLUE='\033[0;34m'; GREEN='\033[0;32m'; NC='\033[0m'
else
  RED=''; BLUE=''; GREEN=''; NC=''
fi

log_info() { printf '%b[INFO] %s%b\n'  "$BLUE" "$*" "$NC" >&2; }
log_success()  { printf '%b[SUCCESS] %s%b\n'    "$GREEN" "$*" "$NC" >&2; }
die() { printf '%b[ERROR] %s%b\n' "$RED"   "$*" "$NC" >&2; exit 1; }

require_var() {
  if [[ -z "${!1:-}" ]]; then
    die "Missing required environment variable: $1"
  fi
}

aws_or_die() {
  local what="$1"; shift
  "$@" || die "$what failed"
}

[[ $# -ge 1 ]] || die "Usage: $0 <backups_dir> [backup_name]"
command -v aws >/dev/null || die "aws CLI not installed"

require_var S3_BUCKET
aws sts get-caller-identity >/dev/null 2>&1 || die "No usable AWS credentials"

BACKUPS_DIR="$1"
REQUESTED="${2:-}"
PREFIX="${S3_PREFIX:+${S3_PREFIX%/}/}"

has_marker() {
  local err
  if err=$(aws s3api head-object --bucket "$S3_BUCKET" \
             --key "${PREFIX}$1/COMPLETE" 2>&1 >/dev/null); then
    return 0
  fi
  [[ "$err" == *"Not Found"* || "$err" == *"(404)"* ]] && return 1
  die "Could not check the COMPLETE marker for $1: $err"
}

pick_backup() {
  local names name

  if [[ -n "$REQUESTED" ]]; then
    [[ "$REQUESTED" =~ ^backup_[0-9_-]+$ ]] || die "Invalid backup name: $REQUESTED"
    has_marker "$REQUESTED" \
      || die "$REQUESTED has no COMPLETE marker (missing or partial upload)"
    printf '%s\n' "$REQUESTED"
    return
  fi


  names=$(aws_or_die "list s3://$S3_BUCKET/$PREFIX" \
            aws s3api list-objects-v2 \
              --bucket "$S3_BUCKET" --prefix "$PREFIX" --delimiter / \
              --query 'CommonPrefixes[].Prefix' --output text)
  names=$(printf '%s\n' "$names" | tr '\t' '\n')

  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    name="${name#"$PREFIX"}"; name="${name%/}"
    [[ "$name" =~ ^backup_[0-9_-]+$ ]] || continue
    if has_marker "$name"; then printf '%s\n' "$name"; return; fi
    log_info "Skipping $name (no COMPLETE marker)"
  done < <(printf '%s\n' "$names" | sort -r)

  die "No complete backup found in s3://$S3_BUCKET/$PREFIX"
}


# Main

umask 077
mkdir -p -- "$BACKUPS_DIR"

NAME=$(pick_backup)
FINAL="$BACKUPS_DIR/$NAME"
PENDING="${FINAL}_pending"

[[ ! -e "$FINAL" ]] || die "$FINAL already exists; remove it first"

trap 'rm -rf -- "$PENDING"' EXIT
rm -rf -- "$PENDING"
mkdir -p -- "$PENDING"

log_info "Downloading $NAME from s3://$S3_BUCKET/$PREFIX"
aws_or_die "download $NAME" \
  aws s3 sync --only-show-errors --exclude COMPLETE \
    "s3://$S3_BUCKET/${PREFIX}${NAME}/" "$PENDING/"

# Integrity check
[[ -f "$PENDING/mapping.txt" ]] || die "mapping.txt missing from download"

count=0
while IFS=$'\t' read -r file _; do
  [[ -n "$file" ]] || continue

  # Guard against path traversal
  [[ "$file" != */* && "$file" != *..* ]] || die "Unsafe filename: $file"

  [[ -f "$PENDING/$file" || -f "$PENDING/$file.age" ]] \
    || die "Download incomplete: $file is missing"
  count=$((count + 1))
done < "$PENDING/mapping.txt"
(( count > 0 )) || die "Backup contains no databases"

for f in "globals.sql.age" "db_settings.sql"; do
  if [[ ! -f "$PENDING/$f" && ! -f "$PENDING/$f.age" ]]; then
    die "Download incomplete: $f is missing"
  fi
done

mv -- "$PENDING" "$FINAL"
trap - EXIT
log_success "Fetched $NAME ($count dump(s)) into $BACKUPS_DIR"
