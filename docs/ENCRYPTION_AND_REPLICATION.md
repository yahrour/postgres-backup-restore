# Configuration, Encryption and S3 Replication

Details that the README leaves out.

## Configuration

Copy `.env.example` to `.env`. Required: `POSTGRES_USER`, `POSTGRES_PASSWORD`, `BACKUP_SCHEDULE`, `RETENTION_DAYS`, `MIN_KEEP`. If `S3_BUCKET` is set, the three `AWS_*` variables are required too.

| Variable                | Example       | Meaning                                                    |
| ----------------------- | ------------- | ---------------------------------------------------------- |
| `POSTGRES_USER`         | `postgres`    | Database superuser                                         |
| `POSTGRES_PASSWORD`     | `change-me`   | Database password. Change this.                            |
| `BACKUP_SCHEDULE`       | `*/1 * * * *` | Cron expression (supercronic). Every minute is for testing |
| `COMPRESSION_LEVEL`     | `6`           | pg_dump compression, 0-9 (0 = none)                        |
| `RETENTION_DAYS`        | `7`           | Delete local backups older than this                       |
| `MIN_KEEP`              | `3`           | Always keep at least this many local backups               |
| `HEALTHCHECK_URL`       | _(empty)_     | Optional healthchecks.io URL. Empty disables               |
| `VERIFY_BACKUPS`        | `true`        | Test-restore each dump. `false` disables                   |
| `ENCRYPTION_PUBLIC_KEY` | `age1...`     | Optional age public key. Empty disables encryption         |
| `S3_BUCKET`             | `my-bucket`   | Bucket name (no `s3://`). Empty disables uploads           |
| `S3_PREFIX`             | `pg-backups`  | Optional folder inside the bucket                          |
| `AWS_ACCESS_KEY_ID`     |               | Required with `S3_BUCKET`                                  |
| `AWS_SECRET_ACCESS_KEY` |               | Required with `S3_BUCKET`                                  |
| `AWS_DEFAULT_REGION`    | `eu-north-1`  | Required with `S3_BUCKET`                                  |

Verification roughly doubles backup time for large databases. `verify_tmp` is reserved and dropped on every run, so don't name a real database that.

## Backup layout

Each backup is a directory in `./backups` (mode `700`, files `600`, so reading usually needs `sudo`):

```
backups/backup_YYYY-MM-DD_HH-MM-SS/
├── globals.sql          # roles and cluster-wide objects
├── db_settings.sql      # database-level settings
├── mapping.txt          # <dump file>\t<database name> (never encrypted)
└── <name>-<hash>.dump   # one per database
```

With encryption on, everything except `mapping.txt` gets an extra `.age` suffix.

## Encryption

Uses an [age](https://github.com/FiloSottile/age) public key, so the backup host can write backups but never read them.

```bash
# On your own machine, NOT on the backup host
age-keygen -o backup-key.txt     # put the printed public key in .env as ENCRYPTION_PUBLIC_KEY
```

Keep `backup-key.txt` somewhere safe and off the backup host, such as a password manager. **If you lose it, encrypted backups cannot be recovered.** Test a full decrypt and restore before relying on it.

To restore, install `age` on the restoring host and point the script at the key:

```bash
export AGE_IDENTITY_FILE=/path/to/backup-key.txt
sudo -E bash scripts/restore.sh ./backups
```

`root` must be able to read the key file. The backup is decrypted into a private temporary directory (mode `700`) that is removed on exit, so it needs room for the full decrypted size. Set `TMPDIR` if `/tmp` is small or RAM-backed.

Verification runs on the plaintext dump before encryption, so it does not test your key. A restore drill with the private key is the real proof.

## S3 replication

`upload.sh` runs after every backup and uploads each completed local backup that has no `COMPLETE` marker in S3, oldest first, to `s3://<bucket>/<prefix>/backup_<timestamp>/`.

- **Partial uploads are never used.** Files go first and an empty `COMPLETE` object last. Only backups with that marker count as uploaded or are fetched.
- **Failed uploads are retried** on every later run. A failure pings `/fail` but does not block local cleanup.
- **The first run after enabling S3** uploads every local backup, which can be a lot of data with a long `RETENTION_DAYS`.
- **Only a clean "not found" triggers an upload.** Any other marker-check error (permissions, network) is reported and the backup is skipped until the next run.
- **Local cleanup can outrun uploads,** so keep `RETENTION_DAYS` longer than the S3 outage you want to survive.

### IAM policies

Use separate credentials for each side. Neither can delete anything.

**Backup container** (upload and marker check). `GetObject` is limited to markers, so a compromised host can't download dumps. Without a prefix, use `arn:aws:s3:::<bucket>/*/COMPLETE`. Without `ListBucket`, a missing marker returns 403 instead of 404 and nothing uploads.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::<bucket>"
    },
    {
      "Effect": "Allow",
      "Action": "s3:PutObject",
      "Resource": "arn:aws:s3:::<bucket>/*"
    },
    {
      "Effect": "Allow",
      "Action": "s3:GetObject",
      "Resource": "arn:aws:s3:::<bucket>/<prefix>/*/COMPLETE"
    }
  ]
}
```

**Restore host** (read-only): `s3:ListBucket` on the bucket and `s3:GetObject` on `<bucket>/*`.

Enable bucket versioning and a lifecycle rule for remote retention, since the tool never deletes from S3. Replicate with encryption on: `mapping.txt` is always plaintext, and unencrypted dumps contain your data and role hashes.

### Restoring on a fresh machine

Needs the AWS CLI.

```bash
export S3_BUCKET=my-bucket S3_PREFIX=pg-backups
export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... AWS_DEFAULT_REGION=...   # read-only keys

sudo -E bash scripts/fetch-backup.sh ./backups                              # newest complete
sudo -E bash scripts/fetch-backup.sh ./backups backup_2026-11-12_01-43-00   # or a specific one
sudo -E bash scripts/restore.sh ./backups
```

`fetch-backup.sh` skips uploads without a marker, downloads into a `_pending` directory that is renamed only when complete, and checks that every dump, `globals.sql` and `db_settings.sql` is present.
