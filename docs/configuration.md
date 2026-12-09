# Configuration

db-backup is configured through environment variables. Put the secret ones in an env file with mode 600, or mount them as files.

## Variables

These secrets also accept a `<NAME>_FILE` variant pointing to a mounted file: `PGPASSWORD_FILE`, `BACKUP_PGPASSWORD_FILE`, `REDISCLI_AUTH_FILE`, `AGE_RECIPIENTS_FILE`, `HC_PING_URL_FILE`, `ALERT_WEBHOOK_URL_FILE`.

| Variable | Default | Meaning |
| --- | --- | --- |
| `BACKUP_NAME` | required | Archive name prefix: letters, digits, `-`, `_` (no `-` before a digit). |
| `BACKUP_TARGET` | required | rclone destination: `remote:bucket` or a local directory such as `/backups`. With a shared bucket, point it at the bucket and use `BACKUP_PREFIX`, so the budget check sees the whole bucket. |
| `BACKUP_PREFIX` | empty | Folder inside the target, for several services sharing one bucket (`<prefix>/daily/...`). |
| `AGE_RECIPIENTS` | required | age public keys, separated by spaces, commas or new lines. age does not mix post-quantum and classic recipients in one file. |
| `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`, `PGDATABASE` | libpq | Server to dump. Without `PGHOST` the PostgreSQL step is skipped. `PGDATABASE` (default `postgres`) is used for the version check, database list and globals. The role must be able to read every row (superuser, or `BYPASSRLS` with row-level security). |
| `BACKUP_PGUSER`, `BACKUP_PGPASSWORD` | empty | Dedicated dump credentials used only during backup. The regular `PGUSER` and `PGPASSWORD` still apply to restore commands. |
| `PGCONNECT_TIMEOUT` | `30` | Seconds to wait for the server. |
| `PG_DATABASES` | `auto` | `auto` = every database that accepts connections and is not a template; or a comma-separated list (every name must exist); or `none`. Any database name is supported; names outside `[A-Za-z0-9_.-]` are stored as `%<hex>.dump`. |
| `PG_GLOBALS` | `true` | Include roles, grants and tablespaces (`pg_dumpall --globals-only --no-role-passwords`). |
| `PG_LOCK_TIMEOUT` | `5s` | `pg_dump --lock-wait-timeout`; a busy schema fails the attempt instead of blocking the app. |
| `BACKUP_REDIS_RDB` | `false` | Capture and validate a Redis RDB over the network. Configure the connection with the next two rows. |
| `BACKUP_REDIS_HOST`, `BACKUP_REDIS_PORT` | `redis`, `6379` | Redis endpoint for a fresh replication snapshot. |
| `REDISCLI_AUTH` | empty | Redis password, provided through the environment or a mounted secret file. |
| `BACKUP_PATHS` | empty | Absolute paths (files or directories, mounted read-only) to include. Space-separated; paths with spaces are not supported. Copy only quiescent or crash-safe data. |
| `BACKUP_S3_SOURCES` | empty | rclone `remote:bucket[/prefix]` sources to copy, e.g. `minio:app-uploads`. Each source gets its own percent-encoded folder (`s3/minio%3Aapp-uploads/`) holding `objects/` and `metadata.lsjson` (object list and metadata). Objects are copied while the application runs, so they are not captured at the same instant as the databases. |
| `RCLONE_CONFIG_<REMOTE>_*` | | rclone remotes defined through the [environment](https://rclone.org/docs/#config-file). Examples: [Cloudflare R2 target](../README.md#s3-compatible-target-cloudflare-r2), [MinIO sources](#s3-sources-minio). |
| `BACKUP_SCHEDULE` | `05:35` | One or more `HH:MM` UTC slots, comma separated, for the default `schedule` command. |
| `BACKUP_CATCH_UP` | `true` | On startup, run once if the last UTC slot lacks a verified daily backup or the current weekly or monthly retention copy is missing or corrupt. |
| `BACKUP_RUN_ON_START` | `false` | Always run once when the scheduler starts. |
| `BACKUP_ATTEMPTS` | `3` | Attempts per run; the delay doubles after each failure. A retry uploads the same ciphertext as the failed attempt when the capture had finished. |
| `BACKUP_RETRY_DELAY` | `300` | Seconds before the first retry. |
| `BACKUP_MAX_RUNTIME` | `3600` | Whole-run deadline in seconds, including retries and backoff. The watchdog allows time for process cleanup and failure reporting. |
| `BACKUP_ATTEMPT_TIMEOUT` | `3600` | Seconds one attempt may take; then its whole process group is stopped and the attempt fails with stage `timeout`. |
| `BACKUP_MAX_BYTES` | `225000000` | Refuse to upload a larger archive (stage `size`). `0` disables. |
| `BACKUP_WARN_BYTES` | `100000000` | Warn (log and webhook) above this archive size. `0` disables. |
| `BACKUP_BUCKET_MAX_BYTES` | empty | Refuse to upload when the bytes stored under `BACKUP_TARGET` plus the planned archive copies (including repairs) and any missing checksum markers would exceed this (stage `budget`). |
| `BACKUP_BUCKET_WARN_BYTES` | empty | Warn above this projected usage. |
| `BACKUP_PRUNE` | `false` | Delete this name's old verified archives after a successful run. Prefer bucket lifecycle rules; with bucket locks, early deletes are rejected and the run fails at stage `prune`. |
| `KEEP_DAILY`, `KEEP_WEEKLY`, `KEEP_MONTHLY` | `7`, `4`, `6` | Periods kept per tier when pruning. |
| `ZSTD_LEVEL` | `10` | zstd compression level. |
| `HC_PING_URL` | empty | Healthchecks.io ping URL (`https://hc-ping.com/<uuid>`). |
| `ALERT_WEBHOOK_URL` | empty (off) | Optional: receives a JSON `POST` when a run fails or crosses a warning threshold. |
| `BACKUP_STAGING` | `/tmp/db-backup` | Plaintext staging directory (mode 700). Must be on a tmpfs. |
| `BACKUP_ALLOW_DISK_STAGING` | `false` | Allow staging outside a tmpfs (plaintext then reaches the container's writable layer). |
| `BACKUP_LOCK_FILE` | `<staging>/state/lock` | Lock held for the whole run; put it on a shared volume to coordinate several containers. |

Capped backups to the same local directory share a lock across prefixes. Capped remote backups that use the same `BACKUP_TARGET` and PostgreSQL maintenance database share a PostgreSQL advisory lock, also across prefixes. For remote writers using different databases or no PostgreSQL, point every writer's `BACKUP_LOCK_FILE` to the same file on a shared filesystem that supports `flock`. Apply the same cap to every writer. Use a storage-side quota to include external writers or uploads that bypass these locks.

## Dump-only PostgreSQL credentials

Create a dedicated login with `BYPASSRLS` and grant it `pg_read_all_data`. Give it `CONNECT` on the maintenance database and each database named in `PG_DATABASES`. Set `BACKUP_PGUSER` and use `BACKUP_PGPASSWORD_FILE` for its password. Limit network access and keep the restore role's write and administrative privileges separate. Set `PG_GLOBALS=false` when cluster roles and grants are managed separately.

The catalog check covers ordinary user tables, including partition leaf tables. Extension-owned tables follow PostgreSQL's extension configuration dump rules.

## S3 sources (MinIO)

```sh
RCLONE_CONFIG_MINIO_TYPE=s3
RCLONE_CONFIG_MINIO_PROVIDER=Minio
RCLONE_CONFIG_MINIO_ENDPOINT=http://minio:9000
# a reader limited to list and get on these buckets
RCLONE_CONFIG_MINIO_ACCESS_KEY_ID=...
RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY=...
BACKUP_S3_SOURCES=minio:bucket-a minio:bucket-b
```

## Locks between containers

PostgreSQL backups take a session advisory lock in the maintenance database across containers. Reuse the same `PGDATABASE`, `BACKUP_NAME` and `BACKUP_PREFIX` for manual and scheduled runs. For backups without PostgreSQL, use `exec` in the scheduler container or share `BACKUP_LOCK_FILE` on a common volume.

## Monitoring

- **Healthchecks.io**: create a check with a daily period and about two hours of grace, then set `HC_PING_URL`. Each run pings `/start`, then the plain URL with a one-line summary on success (only a 2xx answer counts as delivered; redirects are not followed), or `/fail` with a fixed stage category (`config`, `postgres`, `pg_dump`, `pg_dumpall`, `paths`, `s3`, `redis`, `lock`, `manifest`, `encrypt`, `size`, `budget`, `upload`, `verify`, `prune`, `timeout`). A missed run (host down, container stopped) alerts through the grace period. Healthchecks can notify by email and through its native integrations.
- **Webhook** (optional, off by default): `ALERT_WEBHOOK_URL` gets `{"event":"backup_failed"|"backup_warning","name":...,"stage":...,"detail":...,"time":...,"text":...,"content":...}`. `text` and `content` make it post directly to Slack-compatible and Discord webhooks.
- The container is healthy while its scheduler runs (`db-backup healthcheck`). That shows the scheduler is alive, not that a backup succeeded; Healthchecks covers the latter.

**Security note:** a webhook target must only display or forward the message. Never point `ALERT_WEBHOOK_URL` at an LLM agent or anything else that acts on the payload: its fields are plain text that a misconfiguration or a compromised host could influence. The Healthchecks and webhook URLs are credentials; keep them in `backup.env` or a `_FILE` secret. The image hands them to curl through its config on stdin, so they never appear in process arguments or logs.
