# db-backup

A small container that makes encrypted, independently restorable backups of PostgreSQL databases, plain files and S3 buckets, and stores them in S3-compatible storage (Cloudflare R2, MinIO, AWS S3, ...) or a local directory.

Each run:

1. dumps every database with the `pg_dump` that matches the server (`-Fc`, PostgreSQL 16 and 18 clients included; a 17 server uses the 18 client), plus `pg_dumpall --globals-only --no-role-passwords`, and checks each dump with `pg_restore --list`;
2. copies optional extra paths (`BACKUP_PATHS`) and optional S3 source buckets (`BACKUP_S3_SOURCES`, read-only credentials are enough), checking every object against its source;
3. writes a `MANIFEST` and a `SHA256SUMS` over every file, compresses with zstd and encrypts with [age](https://age-encryption.org) to `AGE_RECIPIENTS` (public keys only; post-quantum `age1pq1...` recipients are supported);
4. uploads with rclone to `daily/`, and to `weekly/` and `monthly/` once per ISO week and calendar month, then reads every uploaded copy back and compares its SHA-256;
5. optionally prunes old archives, and pings [Healthchecks.io](https://healthchecks.io) (start, success, fail), posting a JSON alert to `ALERT_WEBHOOK_URL` on failure.

Plaintext only exists in the container's staging directory during a run and is deleted when the run ends. Logs carry stage names, counts, sizes and checksums, never credentials or data.

Restoring needs the age **identity** (private key), which is only given to the container at restore time. A host that makes backups cannot read them.

## Image

`ghcr.io/jonasbpa/db-backup:<version>` for `linux/amd64` and `linux/arm64`. Releases follow [semantic versioning](https://semver.org); pin a version (`0.1.0`), not `latest`.

The image runs as an unprivileged user (uid 10001). Mounted paths in `BACKUP_PATHS` must be readable by it, or run the container with `user: "0"`.

## Quick start (Compose)

```yaml
services:
  backup:
    image: ghcr.io/jonasbpa/db-backup:0.1.0
    restart: unless-stopped
    init: true
    env_file: backup.env          # secrets: mode 600, never committed
    environment:
      BACKUP_NAME: app
      PGHOST: postgres
      PGUSER: app
    tmpfs:
      - /tmp:size=1g,mode=1777    # plaintext staging stays in memory
    depends_on:
      postgres:
        condition: service_healthy
```

```sh
docker compose run --rm backup backup      # one run now
docker compose run --rm backup list daily  # what is stored
docker compose logs backup                 # scheduler log
```

## Configuration

Every secret also accepts a `<NAME>_FILE` variant pointing to a mounted file (`PGPASSWORD_FILE`, `AGE_RECIPIENTS_FILE`, `HC_PING_URL_FILE`, `ALERT_WEBHOOK_URL_FILE`).

| Variable | Default | Meaning |
| --- | --- | --- |
| `BACKUP_NAME` | required | Archive name prefix: letters, digits, `-`, `_` (no `-` before a digit). |
| `BACKUP_TARGET` | required | rclone destination: `remote:bucket` or a local directory such as `/backups`. |
| `BACKUP_PREFIX` | empty | Folder inside the target, for several services sharing one bucket (`<prefix>/daily/...`). |
| `AGE_RECIPIENTS` | required | age public keys, separated by spaces, commas or new lines. age does not mix post-quantum and classic recipients in one file. |
| `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`, `PGDATABASE` | libpq | Server to dump. Without `PGHOST` the PostgreSQL step is skipped. `PGDATABASE` (default `postgres`) is used for the version check, database list and globals. The role must be able to read every row (superuser, or `BYPASSRLS` with row-level security). |
| `PG_DATABASES` | `auto` | `auto` = every database that accepts connections and is not a template; or a list; or `none`. |
| `PG_GLOBALS` | `true` | Include roles, grants and tablespaces (`pg_dumpall --globals-only --no-role-passwords`). |
| `PG_LOCK_TIMEOUT` | `5s` | `pg_dump --lock-wait-timeout`; a busy schema fails the attempt instead of blocking the app. |
| `BACKUP_PATHS` | empty | Absolute paths (files or directories, mounted read-only) to include. Space-separated; paths with spaces are not supported. Copy only quiescent or crash-safe data. |
| `BACKUP_S3_SOURCES` | empty | rclone `remote:bucket[/prefix]` sources to copy, e.g. `minio:app-uploads`. The object list with metadata is kept next to the copy (`s3/<source>.lsjson`). |
| `RCLONE_CONFIG_<REMOTE>_*` | | rclone remotes defined through the [environment](https://rclone.org/docs/#config-file), see below. |
| `BACKUP_SCHEDULE` | `05:35` | Daily run time, `HH:MM` UTC, for the default `schedule` command. |
| `BACKUP_RUN_ON_START` | `false` | Also run once when the scheduler starts. |
| `BACKUP_ATTEMPTS` | `3` | Attempts per run; the delay doubles after each failure. |
| `BACKUP_RETRY_DELAY` | `300` | Seconds before the first retry. |
| `BACKUP_MAX_BYTES` | empty | Refuse to upload an archive larger than this. |
| `BACKUP_PRUNE` | `false` | Delete old archives after a successful run. Prefer bucket lifecycle rules where available. |
| `KEEP_DAILY`, `KEEP_WEEKLY`, `KEEP_MONTHLY` | `7`, `4`, `6` | Archives kept per tier when pruning. |
| `ZSTD_LEVEL` | `10` | zstd compression level. |
| `HC_PING_URL` | empty | Healthchecks.io ping URL (`https://hc-ping.com/<uuid>`). |
| `ALERT_WEBHOOK_URL` | empty | Receives a JSON `POST` when a run fails. |
| `BACKUP_STAGING` | `/tmp/db-backup` | Plaintext staging directory (mode 700). |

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

Suggested lifecycle rules (R2: bucket → Settings → Object lifecycle rules), one set per prefix:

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

`<target>[/<prefix>]/daily/<name>-<YYYYMMDDTHHMMSSZ>.tar.zst.age`, `weekly/<name>-<YYYY-Www>.tar.zst.age`, `monthly/<name>-<YYYY-MM>.tar.zst.age`. Inside (after decryption):

```
MANIFEST              format, name, time, versions, databases, sources
SHA256SUMS            every other file
postgres/<db>.dump    pg_dump -Fc
postgres/globals.sql  roles and grants, without passwords
files/<absolute path> BACKUP_PATHS
s3/<remote_bucket>/   objects, and s3/<remote_bucket>.lsjson with their metadata
```

## Monitoring

- **Healthchecks.io**: create a check with a daily period and about two hours of grace, then set `HC_PING_URL`. Each run pings `/start`, then the plain URL with a one-line summary on success or `/fail` with the failed stage. A missed run (host down, container stopped) alerts through the grace period.
- **Webhook**: `ALERT_WEBHOOK_URL` gets `{"event":"backup_failed","name":...,"stage":...,"detail":...,"time":...,"text":...,"content":...}`. `text` and `content` make it post directly to Slack-compatible and Discord webhooks.
- The container is healthy while its scheduler runs (`db-backup healthcheck`).

## Restore

On a clean machine, with a read-only credential for the bucket:

```sh
# restore.env: RCLONE_CONFIG_R2_* (read-only token), BACKUP_TARGET, BACKUP_PREFIX, BACKUP_NAME
mkdir restore
docker run --rm --user "$(id -u):$(id -g)" \
  --env-file restore.env \
  -v "$PWD/backup-identity.txt:/run/secrets/age-identity:ro" \
  -v "$PWD/restore:/restore" \
  ghcr.io/jonasbpa/db-backup:0.1.0 restore latest
```

Instead of `latest`, name an archive (`daily/<name>-<time>.tar.zst.age`, `monthly/<name>-<YYYY-MM>.tar.zst.age`) or a mounted local file (`/backups/...`). `list` shows what is stored.

`restore` downloads the archive, decrypts it, refuses unsafe paths, unpacks it into the empty `/restore` and verifies every checksum and dump. It never touches a database.

Load a dump into a fresh server (the `pg` command picks the client matching that server):

```sh
docker run --rm --network <net> -e PGHOST=<host> -e PGUSER=postgres -e PGPASSWORD=... \
  -v "$PWD/restore:/restore:ro" ghcr.io/jonasbpa/db-backup:0.1.0 \
  pg pg_restore --create --exit-on-error -d postgres /restore/postgres/<db>.dump
```

Apply `postgres/globals.sql` first with `pg psql -f` when roles must be recreated (review it: role passwords are not included). Then check row counts, grants and extensions before switching anything over. Practice the restore before relying on the backups, and again after major version or tool changes.

## Development

```sh
docker build -t db-backup:test .
IMAGE=db-backup:test tests/integration.sh   # PostgreSQL 16 + MinIO, needs Docker
```

CI runs shellcheck, hadolint, actionlint and the integration test on native amd64 and arm64 runners.

## Releasing

[Release Please](https://github.com/googleapis/release-please) (`.github/workflows/release.yml`) keeps a release pull request open from the conventional commits on `main`. Merging it tags `vX.Y.Z`, publishes the GitHub Release and builds the multi-arch image (`.github/workflows/images.yml`).

Release Please acts through a GitHub App, because events made with `GITHUB_TOKEN` start no workflows (no CI on the release pull request, no image build on release). Create an app with **Contents**, **Pull requests** and **Issues** read and write, install it on this repository only, and add the repository variable `RELEASE_APP_ID` and the secret `RELEASE_APP_PRIVATE_KEY`. Without them the workflow falls back to `GITHUB_TOKEN` and calls the image build directly.

### Pulling a private image from another repository's workflow

While the package is private, give the consuming repository read access (package settings → Manage Actions access → Add repository → Read). Its workflow can then log in to `ghcr.io` with its own `GITHUB_TOKEN` (`permissions: packages: read`) and pull the pinned version.

## License

[MIT](LICENSE)
