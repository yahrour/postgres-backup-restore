# Disaster Recovery Runbook

How to restore the PostgreSQL databases from a backup.

**What the restore does:** `scripts/restore.sh` (if the backup is encrypted, first decrypts it into a private temporary directory) applies `globals.sql` (roles), restores every `*.dump` into a shadow database `<db>_tmp`, and only when all succeed swaps them in: the live database is renamed to `<db>_old` and the shadow becomes `<db>`. Then it applies `db_settings.sql`. The `_old` copies stay until you drop them by hand.

A failure before the swap leaves the live databases untouched. A failure during or after it leaves the previous contents in `<db>_old`; see [Rollback](#rollback).

> **Roles are the exception.** `globals.sql` runs first and changes role passwords and attributes on the live cluster. A failed run does not undo that, and rollback restores databases only.

## Prerequisites

Run everything from the repo root.

- **`psql` and `pg_restore` on the host**, version >= the server (`postgres:18`). An older client fails with `unsupported version in file header`. Check now: `pg_restore --version`
- **Compose stack running**, with `postgres` published on `localhost:5432`.
- **Required extensions installed** (`pgcrypto`, `uuid-ossp`, `postgis`, ...). Dumps do not create them, and `pg_restore` stops on `CREATE EXTENSION` otherwise.
- **Roles** come from `globals.sql`. Objects are restored with `--no-owner`, so after the restore check that the role your app uses can read its tables.
- **`sudo`** to read the backups (mode `600`, directories `700`, owned by root).
- **Empty cluster (full disaster):** works as is. Install the extensions first; nothing else needs creating or dropping.
- **If backups are encrypted** (`ENCRYPTION_PUBLIC_KEY` was set): `age` installed on the host, and your **private key file** available. See [Encrypted backups](#encrypted-backups).

### Connection variables

The script does not read `.env`. Export libpq variables once per shell:

```bash
export PGHOST=localhost PGPORT=5432 PGUSER=<user> PGPASSWORD=<password>
```

(Or use `~/.pgpass` with `chmod 600`.) All commands below use `sudo -E` to keep them.

### Encrypted backups

Encrypted backups hold `*.dump.age`, `globals.sql.age` and `db_settings.sql.age`. Only `mapping.txt` stays in plaintext.

- **The private key is not on the backup host, by design.** Keep a copy somewhere safe (password manager, another machine) and fetch it before you start. **If it is lost, the backups cannot be recovered.**
- **Install `age`** on the host that runs the restore (for example `apt install age`, `brew install age`).
- **Point the script at the key:**

  ```bash
  export AGE_IDENTITY_FILE=/path/to/backup-key.txt
  ```

  `root` must be able to read that file, because the restore runs under `sudo -E`.

- **Disk space.** The decrypted backup is written to a temporary directory (mode `700`) for the whole restore and removed on exit, including after a failure or Ctrl-C. It needs room for the full decrypted size. If `/tmp` is small or RAM-backed, choose another location: `export TMPDIR=/path/with/space`.
- **Never leave the key on the backup host,** or encryption no longer protects you.

## Step 1: Confirm you have a backup

Backups are in `./backups/backup_YYYY-MM-DD_HH-MM-SS`, each holding a `.dump` per database, `globals.sql`, `db_settings.sql` and `mapping.txt`. In an encrypted backup the first three have an extra `.age` suffix.

```bash
sudo ls -lt ./backups
```

- Ignore `backup_*_pending` directories: they are incomplete. Never restore one.
- If there is no `backup_*` directory, there is nothing to restore. Check the service: `docker compose logs --tail=50 postgres-backup`

## Step 2: Stop the backup service and all applications

```bash
docker compose stop postgres-backup
```

Also stop **every application that connects to the database**. The script terminates remaining sessions before renaming, but an app that auto-reconnects can still win that race and make the swap fail.

## Step 3: Run the restore

```
Usage: scripts/restore.sh <backups_dir> [backup_dir]
```

Newest completed backup:

```bash
sudo -E bash ./scripts/restore.sh ./backups
```

A specific backup:

```bash
sudo -E bash ./scripts/restore.sh ./backups ./backups/backup_2026-11-12_01-43-00
```

For an encrypted backup, export `AGE_IDENTITY_FILE` first (see [Encrypted backups](#encrypted-backups)). The script uses the same command.

If any `<db>_old` exists from a previous restore, the script stops before changing anything; see [Rollback](#rollback). Encrypted backups are then decrypted, so a missing or wrong key also fails before anything is touched. Finally it lists the databases it will replace and asks you to type `yes`. `FORCE=1` skips the prompt (automation only).

**Expected output** (the `Decrypting` lines appear only for encrypted backups):

```console
[INFO] Decrypting app-7d104347.dump.age
[INFO] Decrypting globals.sql.age
[INFO] Decrypting db_settings.sql.age
[WARNING] This will replace the following databases:
[WARNING]   - app
[INFO] Backup: backup_2026-11-12_01-43-00
Type 'yes' to continue: yes
[INFO] Executing globals.sql
[WARNING] Globals: 12 statement(s) skipped (already applied)
[INFO] Restoring app-7d104347.dump -> app_tmp
[INFO] app swapped
[INFO] Applying database-level settings
[SUCCESS] Restore complete
[INFO] Backup: backup_2026-11-12_01-43-00
[INFO] Database: app (9022 kB)
[INFO] Rollback copy: app_old (drop it once you're happy with the restore)
```

## Step 4: Verify

The script does not check contents; a valid dump of an empty database is swapped in like any other.

```bash
psql -d <db> -c '\dt'
psql -d <db> -c 'SELECT count(*) FROM <main_table>;'
```

Confirm your app's role can read its tables.

## Step 5: Restart services

Start your applications, then the backup service:

```bash
docker compose start postgres-backup
```

## Rollback

Rollback covers **databases only**, not roles.

**Go back to the previous contents** (the old database brings its own settings back):

```sql
-- psql -d postgres
DROP DATABASE IF EXISTS "app" WITH (FORCE);   -- the restored copy
ALTER DATABASE "app_old" RENAME TO "app";
```

**Keep the restored contents:** after checking the data, drop the rollback copy. The next restore refuses to run until you do.

```sql
DROP DATABASE "app_old" WITH (FORCE);
```

### If the restore stopped during or after the swap

Some databases may already be swapped. List the leftovers:

```bash
psql -d postgres -c "SELECT datname FROM pg_database WHERE datname LIKE '%\_old' OR datname LIKE '%\_tmp';"
```

For each `<db>_old`, either roll back or keep, as above, with the apps stopped. Then re-run the restore. It requires **all** `_old` copies to be gone, and it restores and swaps **every** dump again (it does not skip databases already swapped).

If `pg_restore` itself failed, `<db>_tmp` is left behind for inspection; the next run drops it.

If the error was `Database-level settings failed AFTER the swap`, the databases are live but a setting did not apply. Fix the cause, then apply the settings (safe to repeat).

Unencrypted backup:

```bash
sudo -E psql -d postgres -v ON_ERROR_STOP=1 -f ./backups/backup_<timestamp>/db_settings.sql
```

Encrypted backup (the temporary decrypted copy is already gone, so decrypt it again):

```bash
sudo -E age -d -i "$AGE_IDENTITY_FILE" ./backups/backup_<timestamp>/db_settings.sql.age \
  | psql -d postgres -v ON_ERROR_STOP=1
```

## Common errors

| Message                                                          | Cause / action                                                                                                             |
| ---------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------- |
| `database "..." is being accessed by other users`                | Something reconnected. Stop the app (Step 2), then roll back any swapped database                                          |
| `password authentication failed` mid-run                         | `globals.sql` changed the password of the role you connect as. Use the backup's password, re-run                           |
| `unsupported version in file header`                             | Host `pg_restore` is older than the server                                                                                 |
| `role "..." does not exist` / `extension "..." is not available` | Missing role or extension. See Prerequisites                                                                               |
| `This backup is encrypted. Set AGE_IDENTITY_FILE ...`            | The variable is unset, or `root` cannot read the key file. Export it and use `sudo -E`                                     |
| `This backup is encrypted but age is not installed on this host` | Install `age` on the host that runs the restore                                                                            |
| `Could not decrypt ... (wrong key or corrupted file)`            | The key does not match the one the backup was encrypted with, or the file is damaged. Try the right key or an older backup |
| `No space left on device` while decrypting                       | The temporary directory is too small. Set `TMPDIR` to a location with room for the full decrypted backup                   |
