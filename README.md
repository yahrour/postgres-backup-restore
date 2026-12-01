# postgres-backup-restore

[![CI](https://github.com/yahrour/postgres-backup-restore/actions/workflows/ci.yml/badge.svg)](https://github.com/yahrour/postgres-backup-restore/actions/workflows/ci.yml)

Scheduled PostgreSQL backups in Docker Compose, plus a restore script that never touches a live database until its replacement has been restored successfully.

![Demo: back up, delete the data, restore it](docs/demo.gif)

## Why

Restores are where backup setups usually fail: a script drops the live database, then finds the dump is truncated. This project is built around that failure, and the CI job proves it end to end, it seeds a database, backs it up, deletes the data, restores, and checks the rows are back.

## Core

- **Backup** (`postgres-backup` container, cron via `supercronic`): dumps roles, database-level settings and every database except `postgres`. Each dump is test-restored into a throwaway database before the backup is kept.
- **Atomic backups:** files are built in `backup_<timestamp>_pending/` and renamed only when everything succeeded.
- **Restore** (`scripts/restore.sh`, runs on the host): restores each dump into `<db>_tmp`, and only when all succeed renames the live database to `<db>_old` (rollback copy) and the restored one into place. A failure before the swap leaves live data untouched.

## Optional [[add-ons](docs/ENCRYPTION_AND_REPLICATION.md)]

Both are off by default and can be enabled independently.

- **Encryption:** [age](https://github.com/FiloSottile/age) public-key encryption. The container can encrypt but never decrypt, so the backup host cannot read its own backups.
- **S3 replication:** uploads every backup not yet in S3, with a `COMPLETE` marker written last. Failed uploads are retried on the next run. `scripts/fetch-backup.sh` downloads the newest complete backup so `restore.sh` works unchanged on a fresh machine.

## Quick start

Needs Docker and PostgreSQL 18 client tools (`psql`, `pg_restore`).

```bash
cp .env.example .env
docker compose up -d --build
docker compose exec -T postgres psql -U postgres -d postgres < examples/seed.sql

# after the first backup (about a minute): break something, then restore
docker compose exec postgres psql -U postgres -d app -c 'DELETE FROM app.orders;'
docker compose stop postgres-backup
export PGHOST=localhost PGPORT=5432 PGUSER=postgres PGPASSWORD=change-me
sudo -E bash scripts/restore.sh ./backups           # type "yes"
psql -d app -c 'SELECT count(*) FROM app.orders;'   # 16 again
```

The previous state stays in `app_old`; drop it with `DROP DATABASE app_old WITH (FORCE);` when satisfied.

## Run the tests

The end-to-end suite drives the real container: it seeds the demo database, runs a backup, deletes the rows, restores, and asserts the data is back — and that a corrupted dump leaves the live database untouched. It needs Docker and `bats`.

```bash
bats tests/e2e.bats
```

## Configuration

Copy `.env.example` to `.env`. Required: `POSTGRES_USER`, `POSTGRES_PASSWORD`, `BACKUP_SCHEDULE`, `RETENTION_DAYS`, `MIN_KEEP`. Optional: `COMPRESSION_LEVEL`, `VERIFY_BACKUPS`, `HEALTHCHECK_URL`, `ENCRYPTION_PUBLIC_KEY`, and `S3_BUCKET` / `S3_PREFIX` / `AWS_*` for uploads.

Full variable table, backup layout, encryption steps and IAM policies: [docs/ENCRYPTION_AND_REPLICATION.md](docs/ENCRYPTION_AND_REPLICATION.md).

Encrypted restores need `age` on the host and `AGE_IDENTITY_FILE` pointing to the private key. **Losing the key makes backups unrecoverable.** Use a no-delete IAM user for the container and a read-only one for restores.

## Documentation

- [Disaster recovery runbook](docs/DISASTER_RECOVERY_RUNBOOK.md): step-by-step restore, rollback, common errors.
- [Encryption and S3 replication](docs/ENCRYPTION_AND_REPLICATION.md): configuration, key handling, IAM policies.

## Known limitations

- Logical dumps only: no point-in-time recovery or incremental backups. For large production databases use pgBackRest or WAL-G.
- The swap is atomic per database, not across databases: if a later database fails mid-swap, earlier ones are already live under their new name (their `_old` copy still holds the previous contents).
- `globals.sql` runs before the swap and is not rolled back: a restore can change role passwords on the live cluster even if it later aborts.
- Verification proves a dump restores, not that its content is correct.
- Database owner, encoding, locale and ACLs are not preserved.
- No remote retention (use bucket lifecycle rules); local cleanup can outrun uploads during a long S3 outage.
- amd64 only.

## License

See [LICENSE](LICENSE).
