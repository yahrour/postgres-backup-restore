#!/bin/bash

set -e

# Newest first, then skip the MIN_KEEP most recent: whatever is left is old
# enough to be a retention candidate, however old RETENTION_DAYS says that is.
while IFS= read -r dir; do
  if [[ -n "$(find "$dir" -maxdepth 0 -mtime +"$RETENTION_DAYS" -print)" ]]; then
    rm -rf -- "$dir"
  fi
done < <(
  find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name 'backup_*' ! -name '*_pending' \
    | sort -r | tail -n +$((MIN_KEEP + 1))
)

# Delete abandoned in-progress backups that last more than 24 hours (1440 min)
find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '*_pending' -mmin +1440 -exec rm -rf -- {} \;
