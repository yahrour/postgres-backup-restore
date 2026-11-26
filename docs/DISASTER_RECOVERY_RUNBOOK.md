# Disaster Recovery Runbook

Restore PostgreSQL databases from a backup.

`restore.sh` restores each dump into `<db>_tmp`, then swaps it in only when all
succeed. The live database becomes `<db>_old` (rollback copy). Failure before
the swap leaves live databases untouched.

> **Roles are the exception.** `globals.sql` changes role passwords on the live
> cluster first, and rollback does not undo that.

## Before you start

- `psql` and `pg_restore` on the host, version >= the server (`postgres:18`).
- Compose stack running, `postgres` on `localhost:5432`.
- Required extensions installed (`pgcrypto`, `postgis`, ...). Dumps don't create them.
- `sudo` (backups are root-owned).
- **Encrypted backups:** `age` installed and your private key at hand. **Lost key = unrecoverable backups.**
- **Local backups gone:** the AWS CLI and **read-only** S3 keys.

```bash
export PGHOST=localhost PGPORT=5432 PGUSER=<user> PGPASSWORD=<password>
export AGE_IDENTITY_FILE=/path/to/backup-key.txt   # encrypted backups only
```

All commands use `sudo -E` so these variables survive `sudo`.

## Step 1: Get a backup

```bash
cd /path/to/postgres-backup-restore
sudo ls -lt ./backups
```

Use a `backup_YYYY-MM-DD_HH-MM-SS` directory. Ignore `*_pending` (incomplete).

**None on disk? Fetch from S3:**

```bash
export S3_BUCKET=<bucket> S3_PREFIX=<prefix>       # prefix optional
export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... AWS_DEFAULT_REGION=...

sudo -E bash ./scripts/fetch-backup.sh ./backups                              # newest complete
sudo -E bash ./scripts/fetch-backup.sh ./backups backup_2026-11-12_01-43-00   # or a specific one
```

Uploads without a `COMPLETE` marker are skipped, so the result may be older
than the newest object in the bucket.

## Step 2: Stop writers

```bash
docker compose stop postgres-backup
```

Also stop **every application** that connects to the database, otherwise the
swap can fail.

## Step 3: Restore

```bash
sudo -E bash ./scripts/restore.sh ./backups                                        # newest
sudo -E bash ./scripts/restore.sh ./backups ./backups/backup_2026-11-12_01-43-00   # specific
```

It decrypts if needed, lists the databases it will replace, and asks you to
type `yes`.

A `Globals: N statement(s) skipped` warning is normal. If it stops before any
`swapped` line, live databases were not touched.

## Step 4: Verify

```bash
psql -d <db> -c '\dt'
psql -d <db> -c 'SELECT count(*) FROM <main_table>;'
```

An empty table after a "successful" restore is a failed restore. Confirm your
app's role can read its tables.

## Step 5: Restart

Only once the data looks right: start your applications, then the backup
service.

```bash
docker compose start postgres-backup
```

On a new host, the backup service will upload every local backup missing from
S3 on its next run. That is expected.

## Rollback

Databases only, not roles. Apps stay stopped.

**Go back to the previous contents:**

```sql
-- psql -d postgres
DROP DATABASE IF EXISTS "app" WITH (FORCE);
ALTER DATABASE "app_old" RENAME TO "app";
```

**Keep the restored contents:** drop the rollback copy. The next restore
refuses to run until you do.

```sql
DROP DATABASE "app_old" WITH (FORCE);
```

## If the restore stopped partway

1. List leftovers:
   ```bash
   psql -d postgres -c "SELECT datname FROM pg_database WHERE datname LIKE '%\_old' OR datname LIKE '%\_tmp';"
   ```
2. For each `<db>_old`, roll back or keep (above).
3. Re-run the restore. It needs **all** `_old` copies gone and re-restores **every** dump.

`<db>_tmp` left by a failed `pg_restore` is harmless; the next run drops it.

**`Database-level settings failed AFTER the swap`:** databases are live, one
setting didn't apply. Fix the cause, then re-run (safe to repeat):

```bash
# unencrypted
sudo -E psql -d postgres -v ON_ERROR_STOP=1 -f ./backups/backup_<timestamp>/db_settings.sql
# encrypted
sudo -E age -d -i "$AGE_IDENTITY_FILE" ./backups/backup_<timestamp>/db_settings.sql.age | psql -d postgres -v ON_ERROR_STOP=1
```

## Common errors

| Message                                                          | Action                                                                                    |
| ---------------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| `database "..." is being accessed by other users`                | An app reconnected. Stop it, then roll back any swapped database.                         |
| `password authentication failed` mid-run                         | `globals.sql` changed your role's password. Use the backup's password, re-run.            |
| `Cluster globals failed`                                         | `globals.sql` hit a real error. No database was touched, but roles may be partly changed. |
| `unsupported version in file header`                             | Host `pg_restore` is older than the server.                                               |
| `role "..." does not exist` / `extension "..." is not available` | Missing role or extension. See Before you start.                                          |
| `This backup is encrypted. Set AGE_IDENTITY_FILE ...`            | Variable unset, or root can't read the key. Use `sudo -E`.                                |
| `age is not installed on this host`                              | Install `age`.                                                                            |
| `Could not decrypt ...`                                          | Wrong key or damaged file. Try the right key or an older backup.                          |
| `No space left on device` while decrypting                       | Set `TMPDIR` to a location with room for the full backup.                                 |
| `No usable AWS credentials` / `list s3://... failed`             | Wrong or expired keys, region, or network.                                                |
| `Could not check the COMPLETE marker`                            | Permissions or network. Restore keys need `s3:ListBucket` and `s3:GetObject`.             |
| `No complete backup found` / `has no COMPLETE marker`            | No finished upload. Check `S3_BUCKET`/`S3_PREFIX`, or name an older backup.               |
| `Download incomplete: <file> is missing`                         | Fetch a different backup.                                                                 |
| `<dir> already exists; remove it first`                          | Already on disk. Restore from it, or remove it and re-fetch.                              |
| `<db>_old exists`                                                | Rollback copy from a previous restore. Roll back or drop it, then re-run.                 |
