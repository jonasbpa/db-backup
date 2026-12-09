# db-backup

**Encrypted, verified PostgreSQL backups from one small container.** It can also back up Redis, files and S3 buckets, and stores the archives in Cloudflare R2, MinIO, AWS S3 or a local directory.

[![Latest release](https://img.shields.io/github/v/release/jonasbpa/db-backup)](https://github.com/jonasbpa/db-backup/releases/latest)
[![MIT license](https://img.shields.io/github/license/jonasbpa/db-backup)](LICENSE)
[![CI](https://github.com/jonasbpa/db-backup/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/jonasbpa/db-backup/actions/workflows/ci.yml?query=branch%3Amain)

[Quick start](#quick-start) · [Configuration](docs/configuration.md) · [Restore](docs/restore.md) · [Get help](https://github.com/jonasbpa/db-backup/discussions/categories/q-a) · [Contribute](CONTRIBUTING.md)

## Why db-backup

- **The backup host cannot read its backups.** Archives are encrypted with [age](https://age-encryption.org) to public keys. The private key is only needed to restore.
- **A backup counts only after it is read back.** Every uploaded copy is downloaded again and compared by SHA-256 before it is marked as verified. `restore latest` skips copies without that mark.
- **Plaintext stays in memory.** Dumps are staged on a tmpfs, and a run refuses to start without one unless you allow it.
- **Restore is part of the image.** It verifies an archive before publishing any file, then loads a whole cluster or one database beside the live one.

## Quick start

You need a Linux host (amd64 or arm64) and Docker with Compose v2. This example starts a throwaway PostgreSQL 18, backs it up to a local directory and restores the archive. It uses release 0.1.0, pinned by digest.

Create a key pair and the settings file. `backup-identity.txt` is the private key:

```sh
mkdir db-backup-demo && cd db-backup-demo
mkdir backups restore
IMAGE=ghcr.io/jonasbpa/db-backup:0.1.0@sha256:839516a5ff9fb2933d9f40d88c8adf53085785edc30f714b6330d6e3ba0890a0
umask 077
docker run --rm --network none "$IMAGE" age-keygen -pq > backup-identity.txt
RECIPIENT=$(docker run --rm -i --network none "$IMAGE" age-keygen -y < backup-identity.txt)
printf 'PGPASSWORD=demo-only\nAGE_RECIPIENTS=%s\n' "$RECIPIENT" > backup.env
```

Save this as `compose.yaml`:

```yaml
services:
  postgres:
    image: postgres:18-alpine
    environment:
      POSTGRES_PASSWORD: demo-only
    healthcheck:
      test: pg_isready -h 127.0.0.1 -U postgres
      interval: 2s
      retries: 30

  backup:
    image: ghcr.io/jonasbpa/db-backup:0.1.0@sha256:839516a5ff9fb2933d9f40d88c8adf53085785edc30f714b6330d6e3ba0890a0
    restart: unless-stopped
    init: true
    user: "1000:1000" # your `id -u` and `id -g`, so it can write to ./backups
    read_only: true
    tmpfs:
      - /tmp:size=512m,mode=1777 # required: plaintext staging stays in memory
    env_file: backup.env # secrets: mode 600, never committed
    environment:
      BACKUP_NAME: app
      BACKUP_TARGET: /backups
      PGHOST: postgres
      PGUSER: postgres
    volumes:
      - ./backups:/backups
    depends_on:
      postgres:
        condition: service_healthy
```

Start it. The scheduler finds no verified backup, so it makes the first one right away, then runs daily at 05:35 UTC:

```sh
docker compose up -d
docker compose logs backup                    # wait for "backup app succeeded"
docker compose exec backup db-backup backup   # one more run now
docker compose exec backup db-backup list daily
```

Restore the newest archive into `./restore`:

```sh
docker run --rm --user "$(id -u):$(id -g)" --tmpfs /tmp:mode=1777 \
  -e BACKUP_NAME=app -e BACKUP_TARGET=/backups \
  -v "$PWD/backup-identity.txt:/run/secrets/age-identity:ro" \
  -v "$PWD/backups:/backups:ro" \
  -v "$PWD/restore:/restore" \
  "$IMAGE" restore latest
```

`docker compose down -v` removes the demo containers and database.

### Use it with your own database

Add only the `backup` service to your Compose file and point `PGHOST`, `PGUSER` and `PGPASSWORD` at your server. Then:

- Generate the identity on another machine and [keep it off the backup host](#keys).
- Store archives away from the database host, for example in [Cloudflare R2](#s3-compatible-target-cloudflare-r2). Without a local target, drop `user` and `volumes`.
- Size the tmpfs for the largest uncompressed capture (dumps, files and objects). Keep host swap off or encrypted, since tmpfs pages can be swapped out.
- Set up [monitoring](#monitoring) and practice a [restore](#restore).

## How it works

Each run:

1. dumps every database with the `pg_dump` that matches the server (`-Fc`, PostgreSQL 16 and 18 clients included; a 17 server uses the 18 client), plus `pg_dumpall --globals-only --no-role-passwords`, checks database inventory and compares every ordinary user table's data entry against the PostgreSQL catalog from the same snapshot;
2. copies optional extra paths (`BACKUP_PATHS`) and optional S3 source buckets (`BACKUP_S3_SOURCES`, read-only credentials are enough), comparing every object's contents with its source, and optionally captures and validates a Redis RDB;
3. writes a `MANIFEST` and a `SHA256SUMS` over every file, and streams the tree through [Zstandard](https://facebook.github.io/zstd/) into age, encrypting to `AGE_RECIPIENTS` (public keys only; post-quantum `age1pq1...` recipients are supported);
4. checks the archive size and, optionally, the bucket budget;
5. uploads with [rclone](https://rclone.org/) to `daily/`, and to `weekly/` and `monthly/` unless a verified copy for the ISO week or calendar month already exists, reads every uploaded copy back and records a `<archive>.sha256` marker only when its SHA-256 matches;
6. optionally prunes old verified archives, and pings [Healthchecks.io](https://healthchecks.io) (start, success, fail).

Logs carry stage names, database and bucket names, counts, sizes and checksums, never credentials or data. [Archive layout](docs/restore.md#archive-layout)

## Image

`ghcr.io/jonasbpa/db-backup:<version>` is built for `linux/amd64` and `linux/arm64` on [Alpine Linux](https://alpinelinux.org/). Releases follow [semantic versioning](https://semver.org). Pin the version and digest, not `latest`. Print the digest of a release and check its build provenance with:

```sh
docker buildx imagetools inspect ghcr.io/jonasbpa/db-backup:0.1.0
gh attestation verify oci://ghcr.io/jonasbpa/db-backup:0.1.0 --repo jonasbpa/db-backup
```

The image runs as an unprivileged user (uid 10001). Mounted paths in `BACKUP_PATHS` must be readable by it, or run the container with `user: "0"`.

| Command | What it does |
| --- | --- |
| `schedule` (default) | Run a backup at every `BACKUP_SCHEDULE` slot. |
| `backup` | Run one backup now and exit. |
| `list [tier]` | List stored archives, for example `list daily`. |
| `restore <latest\|archive> [dir]` | Download, verify and unpack an archive. |
| `pg-restore-all [dir]` | Load a restored archive into a fresh cluster. |
| `pg-restore-db <dir> <source> <target> [--swap]` | Load one database beside the live one. |
| `pg <tool> ...` | Run `psql`, `pg_restore`, `pg_dump`, `pg_dumpall` or `pg_isready` from the client that matches the server. |
| `healthcheck` | Exit 0 while the scheduler is alive. |
| `version` | Print the image and tool versions. |

## Configuration

Every setting is an environment variable. `BACKUP_NAME`, `BACKUP_TARGET` and `AGE_RECIPIENTS` are required, and at least one source: PostgreSQL (`PGHOST`), `BACKUP_PATHS`, `BACKUP_S3_SOURCES` or Redis (`BACKUP_REDIS_RDB`). See [all variables and defaults](docs/configuration.md#variables), [dump-only PostgreSQL credentials](docs/configuration.md#dump-only-postgresql-credentials) and [S3 sources](docs/configuration.md#s3-sources-minio).

### S3-compatible target (Cloudflare R2)

```sh
RCLONE_CONFIG_R2_TYPE=s3
RCLONE_CONFIG_R2_PROVIDER=Cloudflare
RCLONE_CONFIG_R2_ENDPOINT=https://<account-id>.r2.cloudflarestorage.com
RCLONE_CONFIG_R2_ACCESS_KEY_ID=...
RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=...
BACKUP_TARGET=r2:<bucket>
# optional, one folder per service in a shared bucket
BACKUP_PREFIX=<service>
```

Use an **Object Read & Write** token limited to that bucket. Uploads use `--immutable` and never create buckets, so the token needs no admin rights. Pruning (off by default) also needs delete; with lifecycle rules it is not needed.

Suggested lifecycle rules (R2: bucket → Settings → Object lifecycle rules), one set per prefix. The `.sha256` markers live next to their archives and expire with them:

| Prefix | Delete after |
| --- | --- |
| `<prefix>/daily/` | 7 days |
| `<prefix>/weekly/` | 28 days |
| `<prefix>/monthly/` | 184 days |

Keep the default rule that aborts incomplete multipart uploads after 7 days. Bucket locks on the same prefixes (a day shorter than the expiry) protect earlier archives if the backup credentials leak.

Without lifecycle rules, for example on a local directory, set `BACKUP_PRUNE=true` to keep 7 daily, 4 weekly and 6 monthly archives.

## Keys

Generate the identity offline, keep two copies in separate places you control, and give the backup host only the public recipient. With a local age 1.3.0 or newer:

```sh
age-keygen -pq -o backup-identity.txt     # post-quantum hybrid
age-keygen -y backup-identity.txt         # prints the age1pq1... recipient
```

Losing the identity makes every archive unrecoverable.

## Monitoring

Set `HC_PING_URL` to a [Healthchecks.io](https://healthchecks.io) check to hear about failed and missed runs. `ALERT_WEBHOOK_URL` can also post failures and size warnings to Slack-compatible and Discord webhooks. A healthy container only means the scheduler is alive. [Monitoring setup](docs/configuration.md#monitoring)

## Restore

`restore` downloads an archive, verifies it and publishes its files. It never touches a database. Loading the data is a separate step:

- [Download and verify an archive](docs/restore.md#download-and-verify-an-archive)
- [Load into a fresh cluster](docs/restore.md#load-into-a-fresh-cluster)
- [Restore one database beside the live database](docs/restore.md#restore-one-database-beside-the-live-database)
- [Restore Redis](docs/restore.md#restore-redis)

## Community and contributing

- [Ask a question](https://github.com/jonasbpa/db-backup/discussions/categories/q-a) or [suggest an idea](https://github.com/jonasbpa/db-backup/discussions/categories/ideas).
- [Report a bug](https://github.com/jonasbpa/db-backup/issues/new/choose), or start with the [contributor guide](CONTRIBUTING.md) and [Code of Conduct](CODE_OF_CONDUCT.md).
- [Releases](https://github.com/jonasbpa/db-backup/releases) · [Changelog](CHANGELOG.md) · [Release process](docs/releasing.md)

[![db-backup contributors](https://contrib.rocks/image?repo=jonasbpa/db-backup)](https://github.com/jonasbpa/db-backup/graphs/contributors)

Report vulnerabilities through the [private reporting process](SECURITY.md). db-backup is licensed under [MIT](LICENSE).
