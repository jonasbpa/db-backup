# db-backup

A small container for encrypted PostgreSQL, Redis, file and S3 backups. Store archives in Cloudflare R2, MinIO, AWS S3 or a local directory.

## Built with

- [PostgreSQL](https://www.postgresql.org/) clients and [Redis](https://redis.io/) tools for database and queue snapshots.
- [age](https://age-encryption.org) and [Zstandard](https://facebook.github.io/zstd/) for compressing and encrypting archives.
- [rclone](https://rclone.org/) for verified storage transfers and [Alpine Linux](https://alpinelinux.org/) for the digest-pinned container base.

## Features

Each run:

1. dumps every database with the `pg_dump` that matches the server (`-Fc`, PostgreSQL 16 and 18 clients included; a 17 server uses the 18 client), plus `pg_dumpall --globals-only --no-role-passwords`, checks database inventory and compares every ordinary user table's data entry against the PostgreSQL catalog from the same snapshot;
2. copies optional extra paths (`BACKUP_PATHS`) and optional S3 source buckets (`BACKUP_S3_SOURCES`, read-only credentials are enough), comparing every object's contents with its source, and optionally captures and validates a Redis RDB;
3. writes a `MANIFEST` and a `SHA256SUMS` over every file, and streams the tree through zstd into [age](https://age-encryption.org), encrypting to `AGE_RECIPIENTS` (public keys only; post-quantum `age1pq1...` recipients are supported);
4. checks the archive size and, optionally, the bucket budget;
5. uploads with rclone to `daily/`, and to `weekly/` and `monthly/` unless a verified copy for the ISO week or calendar month already exists, reads every uploaded copy back and records a `<archive>.sha256` marker only when its SHA-256 matches;
6. optionally prunes old verified archives, and pings [Healthchecks.io](https://healthchecks.io) (start, success, fail).

Plaintext only exists in the staging directory, which must be a tmpfs, during a run. Logs carry stage names, counts, sizes and checksums, never credentials or data.

Restoring needs the age **identity** (private key), which is only given to the container at restore time. A host that makes backups cannot read them.

## Image

`ghcr.io/jonasbpa/db-backup:<version>` for `linux/amd64` and `linux/arm64`. Releases follow [semantic versioning](https://semver.org). Pin the release's image digest (`ghcr.io/jonasbpa/db-backup:0.1.0@sha256:...`), not `latest`.

The image runs as an unprivileged user (uid 10001). Mounted paths in `BACKUP_PATHS` must be readable by it, or run the container with `user: "0"`.

## Quick start (Compose)

```yaml
services:
    backup:
        image: ghcr.io/jonasbpa/db-backup:0.1.0@sha256:<digest>
        restart: unless-stopped
        init: true
        env_file: backup.env # secrets: mode 600, never committed
        environment:
            BACKUP_NAME: app
            PGHOST: postgres
            PGUSER: app
        read_only: true
        tmpfs:
            - /tmp:size=512m,mode=1777 # required: plaintext staging stays in memory
        depends_on:
            postgres:
                condition: service_healthy
```

```sh
docker compose exec backup db-backup backup   # one run now, in the scheduler's container (shares its lock)
docker compose exec backup db-backup list daily
docker compose logs backup                    # scheduler log
```

PostgreSQL backups take a session advisory lock in the maintenance database across containers. Reuse the same `PGDATABASE`, `BACKUP_NAME` and `BACKUP_PREFIX` for manual and scheduled runs. For backups without PostgreSQL, use `exec` in the scheduler container or share `BACKUP_LOCK_FILE` on a common volume.

Size the tmpfs for the largest uncompressed capture (dumps, files and objects) and keep host swap off or encrypted, since tmpfs pages can be swapped out.

## Configuration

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
| `RCLONE_CONFIG_<REMOTE>_*` | | rclone remotes defined through the [environment](https://rclone.org/docs/#config-file), see below. |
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

### Dump-only PostgreSQL credentials

Create a dedicated login with `BYPASSRLS` and grant it `pg_read_all_data`. Give it `CONNECT` on the maintenance database and each database named in `PG_DATABASES`. Set `BACKUP_PGUSER` and use `BACKUP_PGPASSWORD_FILE` for its password. Limit network access and keep the restore role's write and administrative privileges separate. Set `PG_GLOBALS=false` when cluster roles and grants are managed separately.

The catalog check covers ordinary user tables, including partition leaf tables. Extension-owned tables follow PostgreSQL's extension configuration dump rules.

### S3-compatible target (Cloudflare R2)

```sh
RCLONE_CONFIG_R2_TYPE=s3
RCLONE_CONFIG_R2_PROVIDER=Cloudflare
RCLONE_CONFIG_R2_ENDPOINT=https://<account-id>.r2.cloudflarestorage.com
RCLONE_CONFIG_R2_ACCESS_KEY_ID=...
RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=...
BACKUP_TARGET=r2:<bucket>
BACKUP_PREFIX=<service>       # optional, one folder per service in a shared bucket
```

Use an **Object Read & Write** token limited to that bucket. Uploads use `--immutable` and never create buckets, so the token needs no admin rights. Pruning (off by default) also needs delete; with lifecycle rules it is not needed.

Suggested lifecycle rules (R2: bucket → Settings → Object lifecycle rules), one set per prefix. The `.sha256` markers live next to their archives and expire with them:

| Prefix | Delete after |
| --- | --- |
| `<prefix>/daily/` | 7 days |
| `<prefix>/weekly/` | 28 days |
| `<prefix>/monthly/` | 184 days |

Keep the default rule that aborts incomplete multipart uploads after 7 days. Bucket locks on the same prefixes (a day shorter than the expiry) protect earlier archives if the backup credentials leak.

### S3 sources (MinIO)

```sh
RCLONE_CONFIG_MINIO_TYPE=s3
RCLONE_CONFIG_MINIO_PROVIDER=Minio
RCLONE_CONFIG_MINIO_ENDPOINT=http://minio:9000
RCLONE_CONFIG_MINIO_ACCESS_KEY_ID=...        # a reader limited to list and get on these buckets
RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY=...
BACKUP_S3_SOURCES="minio:bucket-a minio:bucket-b"
```

## Keys

Generate the identity offline, keep two copies in separate places you control, and give the backup host only the public recipient:

```sh
age-keygen -pq -o backup-identity.txt     # post-quantum hybrid (age >= 1.3.0)
age-keygen -y backup-identity.txt         # prints the age1pq1... recipient
```

Losing the identity makes every archive unrecoverable.

## Archive layout

`<target>[/<prefix>]/daily/<name>-<YYYYMMDDTHHMMSSZ>.tar.zst.age`, `weekly/<name>-<YYYY-Www>.tar.zst.age`, `monthly/<name>-<YYYY-MM>.tar.zst.age`, each with a `<archive>.sha256` marker written after a verified readback. Archives without a marker (an upload whose readback failed, or anything else) are never trusted: `restore latest`, period checks and pruning skip them. Neither archives nor markers are ever overwritten (keys are immutable and may be locked): a retry reuses a marker that names the same archive, and when a key holds an object that does not verify, or an empty, invalid or mismatched marker, the copy goes to `<name>-<period>.r1.tar.zst.age`, then `.r2`, and so on. On startup, catch-up checks the daily archive timestamp and verifies the archive against its marker for each required tier.

Inside an archive (after decryption):

```
MANIFEST                 format, name, time, versions and counts
SHA256SUMS               every other file
postgres/DATABASES       dump file and hex-encoded database name, one per line
postgres/<db>.dump       pg_dump -Fc (or %<hex>.dump for other names)
postgres/globals.sql     roles and grants, without passwords
files/<absolute path>    BACKUP_PATHS
s3/SOURCES                         folder and source, one per line
s3/<encoded source>/objects/       the objects
s3/<encoded source>/metadata.lsjson their list and metadata
```

## Monitoring

- **Healthchecks.io**: create a check with a daily period and about two hours of grace, then set `HC_PING_URL`. Each run pings `/start`, then the plain URL with a one-line summary on success (only a 2xx answer counts as delivered; redirects are not followed), or `/fail` with a fixed stage category (`config`, `postgres`, `pg_dump`, `pg_dumpall`, `paths`, `s3`, `redis`, `lock`, `manifest`, `encrypt`, `size`, `budget`, `upload`, `verify`, `prune`, `timeout`). A missed run (host down, container stopped) alerts through the grace period. Healthchecks can notify by email and through its native integrations.
- **Webhook** (optional, off by default): `ALERT_WEBHOOK_URL` gets `{"event":"backup_failed"|"backup_warning","name":...,"stage":...,"detail":...,"time":...,"text":...,"content":...}`. `text` and `content` make it post directly to Slack-compatible and Discord webhooks.
- The container is healthy while its scheduler runs (`db-backup healthcheck`). That shows the scheduler is alive, not that a backup succeeded; Healthchecks covers the latter.

**Security note:** a webhook target must only display or forward the message. Never point `ALERT_WEBHOOK_URL` at an LLM agent or anything else that acts on the payload: its fields are plain text that a misconfiguration or a compromised host could influence. The Healthchecks and webhook URLs are credentials; keep them in `backup.env` or a `_FILE` secret. The image hands them to curl through its config on stdin, so they never appear in process arguments or logs.

## Restore

On a clean machine, with a read-only credential for the bucket:

```sh
# restore.env: RCLONE_CONFIG_R2_* (read-only token), BACKUP_TARGET, BACKUP_PREFIX, BACKUP_NAME
mkdir restore
docker run --rm --user "$(id -u):$(id -g)" --tmpfs /tmp:mode=1777 \
  --env-file restore.env \
  -v "$PWD/backup-identity.txt:/run/secrets/age-identity:ro" \
  -v "$PWD/restore:/restore" \
  ghcr.io/jonasbpa/db-backup:0.1.0@sha256:<digest> restore latest
```

`latest` takes the newest daily archive whose marker matches its contents: it tries archives with a marker newest first (and, within a period, the highest repair key first) and moves on when a listed archive disappears or its checksum does not match. Instead of `latest`, name an archive (`daily/<name>-<time>.tar.zst.age`, `monthly/<name>-<YYYY-MM>.tar.zst.age`) or a mounted local file (`/backups/...`). `list` shows what is stored.

`restore` downloads the archive, checks it against its published marker, decrypts it into private staging, refuses absolute paths, `..` components, hard links and links leaving the archive, and verifies the exact file inventory, every checksum and every dump. Only then does it publish the tree with a single rename as `/restore/<archive name>` (for example `/restore/app-20260101T053500Z`), so that folder is either absent or complete; other entries in `/restore` are left alone, and an existing folder of the same name is refused. It never touches a database.

### Load into a fresh cluster

`pg-restore-all` loads a restored tree into a new, empty PostgreSQL cluster of the same or a newer major version (it refuses a cluster that already has databases):

```sh
docker run --rm --network <net> -e PGHOST=<host> -e PGUSER=postgres -e PGPASSWORD=... \
  -v "$PWD/restore:/restore:ro" ghcr.io/jonasbpa/db-backup:0.1.0@sha256:<digest> pg-restore-all /restore/<archive name>
```

1. **Roles** from `globals.sql`, applied with `ON_ERROR_STOP`. Existing roles keep their attributes. Role definitions and memberships are applied in one transaction, and `GRANTED BY` is dropped, so the restoring role is recorded as grantor: PostgreSQL 16+ only accepts a grantor with ADMIN on the role, which the old bootstrap role lacks on a new cluster. The command leaves tablespaces to the destination cluster and restores database contents into its defaults. Review `globals.sql` first. Role passwords are not in the backup: set them afterwards from your vault.
2. **Maintenance database**: `postgres.dump` into the existing `postgres` database.
3. **Every other database** with `pg_restore --create --exit-on-error`. Extensions used by the dumps must be installable on the new server.

Then check row counts, owners, grants, extensions and row-level security as the application roles before switching anything over. Use `pg <psql|pg_restore|...>` for single steps; it picks the client matching the server. Practice the restore before relying on the backups, and again after major version or tool changes.

### Restore one database beside the live database

Download and verify the snapshot first. Set `RESTORE_EXPECTED_SHA256` to the digest from the successful Healthchecks ping, kept separately from the bucket. Mount the published directory read-only and run `pg-restore-db <dir> <source-name> <target-name> [--swap]` with the destination's usual `PG*` settings. The restoring role needs permission to create databases and restore ownership and grants. Set up archived roles and required extensions on the destination before loading a dump.

```sh
docker run --rm --env-file restore-postgres.env \
  -v "$PWD/restore/app-<timestamp>:/restore:ro" \
  ghcr.io/jonasbpa/db-backup:0.1.0@sha256:<digest> pg-restore-db /restore app app --swap
```

For an existing target, stop all clients first and pass `--swap`. The command loads a new database in one transaction, then renames both databases atomically. It reports the previous database name for rollback, or the staging name if a connection blocked the rename. The side database uses the target cluster's default tablespace and restores object-level ownership and grants. The full-cluster restore uses the archive's database definitions and settings.

### Restore Redis

A backup with `BACKUP_REDIS_RDB=true` publishes a verified `redis/dump.rdb`. To load it, stop the application and Redis, put the file in a fresh Redis volume with the Redis service owner, and start Redis with append-only persistence off for its initial load. Restore RDB snapshots only when pending work is needed. Queue jobs and scheduled actions from the snapshot can run again.

## Development

```sh
docker build -t db-backup:test .
IMAGE=db-backup:test bash tests/integration.sh   # PostgreSQL 16, Redis and MinIO
```

CI runs shellcheck, hadolint, actionlint and the integration test on native amd64 and arm64 runners.

## Releasing

[Release Please](https://github.com/googleapis/release-please) (`.github/workflows/release.yml`) keeps a release pull request open from the conventional commits on `main`. Merging it tags `vX.Y.Z`, publishes the GitHub Release and builds the multi-arch image (`.github/workflows/images.yml`).

Release Please acts through a GitHub App, because events made with `GITHUB_TOKEN` start no workflows (no CI on the release pull request, no image build on release). Create an app with **Contents**, **Pull requests** and **Issues** read and write, install it on this repository only, and add the repository variable `RELEASE_APP_ID` and the secret `RELEASE_APP_PRIVATE_KEY`. Without them the workflow falls back to `GITHUB_TOKEN` and calls the image build directly.

### Public package and provenance

The first release publishes to GHCR. Set the package visibility to **Public** in its GitHub package settings to allow anonymous image pulls. Enable private vulnerability reporting in the repository's security settings. Public releases attach provenance to the published multi-architecture index. Verify the digest with `gh attestation verify oci://ghcr.io/jonasbpa/db-backup@sha256:<digest> --repo jonasbpa/db-backup`.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) and the [Code of Conduct](CODE_OF_CONDUCT.md).

[![db-backup contributors](https://contrib.rocks/image?repo=jonasbpa/db-backup)](https://github.com/jonasbpa/db-backup/graphs/contributors)

## Security

Report security issues privately through GitHub. See the [security policy](SECURITY.md).

## Sponsors

Support maintenance through [GitHub Sponsors](https://github.com/sponsors/jonasbpa).

## License

[MIT](LICENSE)
