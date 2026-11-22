# postgres-backup-restore

Scheduled PostgreSQL backups run by Docker Compose, plus a safe, one-command restore script you run on the host.

## Overview

- **`postgres`**: PostgreSQL 18, bound to `127.0.0.1:5432`, with a healthcheck.
- **`postgres-backup`**: a small Alpine image running `supercronic`. On a cron schedule it dumps the cluster globals (roles), database-level settings, and every non-template database except `postgres`, verifies the backup by restoring each dump into a throwaway database, prunes old backups, and pings [healthchecks.io](https://healthchecks.io).
- **`scripts/restore.sh`**: runs on the host and never touches a live database until its replacement has been restored successfully.

```
backup-service/        backup container image: Dockerfile + scripts/
scripts/restore.sh     the restore, run on the host against the published port
docs/                  disaster-recovery runbook
examples/seed.sql      demo data for trying the cycle out
backups/               created at runtime, gitignored
```

## Features

- **Fails safe.** Each dump is restored into a shadow database `<DB>_tmp` first. If any `pg_restore` fails, the script stops before the swap and live databases are untouched.
- **Swap by rename.** The live database becomes `<DB>_old` (kept for rollback) and the restored copy takes its name. Remaining sessions are terminated right before the rename. The next restore refuses to start while an `_old` exists.
- **No half-written backups.** Backups are built in `backup_<timestamp>_pending/` and renamed only when every dump succeeds.
- **Roles and settings travel with the data.** `globals.sql` (roles) and `db_settings.sql` (`ALTER DATABASE ... SET`, `ALTER ROLE ... IN DATABASE ... SET`) are replayed on restore.
- **Compact.** Custom-format dumps with configurable compression (`COMPRESSION_LEVEL`, default 6); restored with `--no-owner`.
- **Safe retention.** `RETENTION_DAYS` plus a guaranteed `MIN_KEEP` newest backups. Abandoned `_pending` directories older than a day are removed.
- **Loud failures.** Optional healthchecks.io pings on start, success and failure. The crontab is validated at startup.
- **Verified backups.** After each backup, `verify.sh` restores every dump into a throwaway database (`verify_tmp`) and fails loudly (healthchecks.io `/fail` ping) if one can't be restored. Toggle with `VERIFY_BACKUPS`.

## Try it

Needs Docker and PostgreSQL 18 client tools (`psql`, `pg_restore`) on the host.

```bash
cp .env.example .env              # keeps the every-minute test schedule
docker compose up -d --build

# Load a small shop dataset into a new "app" database
docker compose exec -T postgres psql -U postgres -d postgres < examples/seed.sql

# Wait a minute for the first backup, then check it
sudo ls -l backups/

# Break something, then restore the newest backup
docker compose exec postgres psql -U postgres -d app -c 'DELETE FROM app.orders;'
docker compose stop postgres-backup
export PGHOST=localhost PGPORT=5432 PGUSER=postgres PGPASSWORD=change-me
sudo -E bash scripts/restore.sh ./backups      # type "yes" at the prompt
psql -d app -c 'SELECT count(*) FROM app.orders;'   # 16 again

# The pre-restore state is kept as app_old. Drop it once you're happy:
psql -d postgres -c 'DROP DATABASE app_old WITH (FORCE);'
```

## Usage

### Configure

```bash
cp .env.example .env
```

All variables except `HEALTHCHECK_URL`, `COMPRESSION_LEVEL` and `VERIFY_BACKUPS` are required.

| Variable            | Example       | Meaning                                                                                    |
| ------------------- | ------------- | ------------------------------------------------------------------------------------------ |
| `POSTGRES_USER`     | `postgres`    | Database superuser                                                                         |
| `POSTGRES_PASSWORD` | `change-me`   | Database password. Change this.                                                            |
| `BACKUP_SCHEDULE`   | `*/1 * * * *` | Cron expression (supercronic). Every minute is for testing.                                |
| `COMPRESSION_LEVEL` | `6`           | pg_dump compression level, 0-9 (0 = none)                                                  |
| `RETENTION_DAYS`    | `7`           | Delete backups older than this                                                             |
| `MIN_KEEP`          | `3`           | Always keep at least this many, regardless of age                                          |
| `HEALTHCHECK_URL`   | _(empty)_     | Optional healthchecks.io ping URL. Empty disables pinging.                                 |
| `VERIFY_BACKUPS`    | `true`        | Restore each new backup into a throwaway database to prove it is usable. `false` disables. |

Verification restores every database on each run, so for large databases it roughly doubles the backup time. Set `VERIFY_BACKUPS=false` to skip it.

### Start

```bash
docker compose up
```

Each backup is a directory in `./backups`, created with mode `700` (files `600`), so reading from the host usually needs `sudo`:

```
backups/backup_YYYY-MM-DD_HH-MM-SS/
├── globals.sql          # roles and other cluster-wide objects
├── db_settings.sql      # database-level settings
├── mapping.txt          # <dump file>\t<database name>
└── <name>-<hash>.dump   # one per database, custom format
```

A fresh cluster only has the `postgres` database, which is not backed up. Until your app creates its own database, backups contain no `.dump` files and `restore.sh` refuses them with `No *.dump files`.

### Restore

See **[docs/DISASTER_RECOVERY.md](docs/DISASTER_RECOVERY.md)** for prerequisites, rollback and common errors.

## Known gaps

- **Backups live on the same host as the database.** No off-host copy or replication.
- **Backups are unencrypted.**
- **Verification checks restorability, not content.** It proves each dump restores without errors; it does not compare data. An empty database only produces a warning.
- **Multi-database swaps are not all-or-nothing.** A failure partway leaves some databases restored and some not.
- **Roles are not rolled back.** `globals.sql` changes live roles before any database is restored, and the `_old` rollback covers databases only.
- **Database owner, encoding, locale, ACLs and comments are not preserved.** Restored databases are created from `template0` with cluster defaults.
- **amd64 only.** The Dockerfile downloads the `linux-amd64` supercronic binary.

## Upcoming

- Encrypted backups.
- Off-host replication (S3-compatible storage).
- Dump parallelism (`-j`), which requires switching to the directory format.

## License

See [LICENSE](LICENSE).
