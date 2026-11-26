# postgres-backup-restore

Scheduled PostgreSQL backups in Docker Compose, plus a restore script that never touches a live database until its replacement has been restored successfully.

## Why

Restores are where backup setups usually fail: a script drops the live database, then finds the dump is truncated. This project is built around that failure.

## How it works

- **Backup** (`postgres-backup` container, cron via `supercronic`): dumps roles, database-level settings and every database except `postgres`. Each dump is test-restored into a throwaway database before the backup is kept.
- **Atomic backups:** files are built in `backup_<timestamp>_pending/` and renamed only when everything succeeded.
- **Optional encryption:** [age](https://github.com/FiloSottile/age) public-key encryption. The container can encrypt but never decrypt.
- **Optional S3 copies:** uploads every backup not yet in S3, with a `COMPLETE` marker written last. Failed uploads are retried on the next run.
- **Restore** (`scripts/restore.sh`, runs on the host): restores each dump into `<db>_tmp`, and only when all succeed renames the live database to `<db>_old` (rollback copy) and the restored one into place. A failure before the swap leaves live data untouched.
- **Fetch** (`scripts/fetch-backup.sh`): downloads the newest complete backup from S3 so `restore.sh` works unchanged on a fresh machine.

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

## Configuration

Copy `.env.example` to `.env`. Required: `POSTGRES_USER`, `POSTGRES_PASSWORD`, `BACKUP_SCHEDULE`, `RETENTION_DAYS`, `MIN_KEEP`. Optional: `COMPRESSION_LEVEL`, `VERIFY_BACKUPS`, `HEALTHCHECK_URL`, `ENCRYPTION_PUBLIC_KEY`, and `S3_BUCKET` / `S3_PREFIX` / `AWS_*` for uploads.

Full variable table, backup layout, encryption steps and IAM policies: [docs/ENCRYPTION_AND_REPLICATION.md](docs/ENCRYPTION_AND_REPLICATION.md).

Encrypted restores need `age` on the host and `AGE_IDENTITY_FILE` pointing to the private key. **Losing the key makes backups unrecoverable.** Use a no-delete IAM user for the container and a read-only one for restores.

## Documentation

- [Disaster recovery runbook](docs/DISASTER_RECOVERY_RUNBOOK.md): step-by-step restore, rollback, common errors.
- [Encryption and S3 replication](docs/ENCRYPTION_AND_REPLICATION.md): configuration, key handling, IAM policies.

## Known limitations

- Logical dumps only: no point-in-time recovery or incremental backups. For large production databases use pgBackRest or WAL-G.
- Multi-database swaps are not all-or-nothing, and roles are not rolled back.
- Verification proves a dump restores, not that its content is correct.
- Database owner, encoding, locale and ACLs are not preserved.
- No remote retention (use bucket lifecycle rules); local cleanup can outrun uploads during a long S3 outage.
- amd64 only.

## License

See [LICENSE](LICENSE).
