# Restore

Restore on a machine that holds the age identity, not on the backup host. Practice before you rely on the backups, and again after major version or tool changes.

The examples use this release. Use the same or a newer version than the one that made the archive:

```sh
IMAGE=ghcr.io/jonasbpa/db-backup:0.1.0@sha256:839516a5ff9fb2933d9f40d88c8adf53085785edc30f714b6330d6e3ba0890a0
```

## Download and verify an archive

On a clean machine, with a read-only credential for the bucket:

```sh
# restore.env: RCLONE_CONFIG_R2_* (read-only token), BACKUP_TARGET, BACKUP_PREFIX, BACKUP_NAME
mkdir restore
docker run --rm --user "$(id -u):$(id -g)" --tmpfs /tmp:mode=1777 \
  --env-file restore.env \
  -v "$PWD/backup-identity.txt:/run/secrets/age-identity:ro" \
  -v "$PWD/restore:/restore" \
  "$IMAGE" restore latest
```

`latest` takes the newest daily archive whose marker matches its contents: it tries archives with a marker newest first (and, within a period, the highest repair key first) and moves on when a listed archive disappears or its checksum does not match. Instead of `latest`, name an archive (`daily/<name>-<time>.tar.zst.age`, `monthly/<name>-<YYYY-MM>.tar.zst.age`) or a mounted local file (`/backups/...`). `list` shows what is stored.

`restore` downloads the archive, checks it against its published marker, decrypts it into private staging, refuses absolute paths, `..` components, hard links and links leaving the archive, and verifies the exact file inventory, every checksum and every dump. Only then does it publish the tree with a single rename as `/restore/<archive name>` (for example `/restore/app-20260101T053500Z`), so that folder is either absent or complete; other entries in `/restore` are left alone, and an existing folder of the same name is refused. It never touches a database.

Restored files are readable only by the user that ran `restore`, so the commands below run as the same user.

Two optional variables apply to `restore`:

| Variable | Default | Meaning |
| --- | --- | --- |
| `AGE_IDENTITY_FILE` | `/run/secrets/age-identity` | Path of the mounted age identity inside the container. |
| `RESTORE_EXPECTED_SHA256` | empty | Only accept an archive with this SHA-256, for example the one in the success ping to Healthchecks.io. |

## Load into a fresh cluster

`pg-restore-all` loads a restored tree into a new, empty PostgreSQL cluster of the same or a newer major version (it refuses a cluster that already has databases):

```sh
docker run --rm --user "$(id -u):$(id -g)" --network <net> \
  -e PGHOST=<host> -e PGUSER=postgres -e PGPASSWORD=... \
  -v "$PWD/restore:/restore:ro" "$IMAGE" pg-restore-all /restore/<archive name>
```

1. **Roles** from `globals.sql`, applied with `ON_ERROR_STOP`. Existing roles keep their attributes. Role definitions and memberships are applied in one transaction, and `GRANTED BY` is dropped, so the restoring role is recorded as grantor: PostgreSQL 16+ only accepts a grantor with ADMIN on the role, which the old bootstrap role lacks on a new cluster. The command leaves tablespaces to the destination cluster and restores database contents into its defaults. Review `globals.sql` first. Role passwords are not in the backup: set them afterwards from your vault.
2. **Maintenance database**: `postgres.dump` into the existing `postgres` database.
3. **Every other database** with `pg_restore --create --exit-on-error`. Extensions used by the dumps must be installable on the new server.

Then check row counts, owners, grants, extensions and row-level security as the application roles before switching anything over. Use `pg <psql|pg_restore|...>` for single steps; it picks the client matching the server.

## Restore one database beside the live database

Download and verify the snapshot first. Set `RESTORE_EXPECTED_SHA256` to the digest from the successful Healthchecks ping, kept separately from the bucket. Mount the published directory read-only and run `pg-restore-db <dir> <source-name> <target-name> [--swap]` with the destination's usual `PG*` settings. The restoring role needs permission to create databases and restore ownership and grants. Set up archived roles and required extensions on the destination before loading a dump.

```sh
docker run --rm --user "$(id -u):$(id -g)" --env-file restore-postgres.env \
  -v "$PWD/restore/app-<timestamp>:/restore:ro" \
  "$IMAGE" pg-restore-db /restore app app --swap
```

For an existing target, stop all clients first and pass `--swap`. The command loads a new database in one transaction, then renames both databases atomically. It reports the previous database name for rollback, or the staging name if a connection blocked the rename. The side database uses the target cluster's default tablespace and restores object-level ownership and grants. The full-cluster restore uses the archive's database definitions and settings.

## Restore Redis

A backup with `BACKUP_REDIS_RDB=true` publishes a verified `redis/dump.rdb`. To load it, stop the application and Redis, put the file in a fresh Redis volume with the Redis service owner, and start Redis with append-only persistence off for its initial load. Restore RDB snapshots only when pending work is needed. Queue jobs and scheduled actions from the snapshot can run again.

## Archive layout

`<target>[/<prefix>]/daily/<name>-<YYYYMMDDTHHMMSSZ>.tar.zst.age`, `weekly/<name>-<YYYY-Www>.tar.zst.age`, `monthly/<name>-<YYYY-MM>.tar.zst.age`, each with a `<archive>.sha256` marker written after a verified readback. Archives without a marker (an upload whose readback failed, or anything else) are never trusted: `restore latest`, period checks and pruning skip them. Neither archives nor markers are ever overwritten (keys are immutable and may be locked): a retry reuses a marker that names the same archive, and when a key holds an object that does not verify, or an empty, invalid or mismatched marker, the copy goes to `<name>-<period>.r1.tar.zst.age`, then `.r2`, and so on. On startup, catch-up checks the daily archive timestamp and verifies the archive against its marker for each required tier.

Inside an archive (after decryption):

```
MANIFEST                 format, name, time, versions and counts
SHA256SUMS               every other file
postgres/DATABASES       dump file and hex-encoded database name, one per line
postgres/<db>.dump       pg_dump -Fc (or %<hex>.dump for other names)
postgres/globals.sql     roles and grants, without passwords
redis/dump.rdb           Redis snapshot (BACKUP_REDIS_RDB)
files/<absolute path>    BACKUP_PATHS
s3/SOURCES                         folder and source, one per line
s3/<encoded source>/objects/       the objects
s3/<encoded source>/metadata.lsjson their list and metadata
```
