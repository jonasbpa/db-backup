#!/bin/sh
# shellcheck shell=busybox
# One backup attempt: capture, bundle, encrypt, upload, verify, prune. Started by backup.sh, which
# validates the configuration, holds the lock, retries and reports. On failure the stage that
# failed is left in $STATE_DIR/stage; on success a one-line summary is left in $STATE_DIR/summary.
set -eu -o pipefail
umask 077

# shellcheck source=src/common.sh
. "${LIB_DIR:-/usr/local/lib/db-backup}/common.sh"

stage() {
	printf '%s' "$1" >"$STATE_DIR/stage"
	log "stage: $1"
}

started=$(date -u +%s)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
week=$(date -u +%G-W%V)
month=$(date -u +%Y-%m)

work=$(mktemp -d "$STAGING/run.XXXXXX")
# Plaintext never outlives the attempt.
trap 'rm -rf "$work"' EXIT
payload="$work/payload"
mkdir -p "$payload"
rm -f "$STATE_DIR/summary"

db_count=0
file_count=0
object_count=0
pg_server=none
pg_client=none
db_list=
s3_list=

# --- PostgreSQL ---------------------------------------------------------------------------------

if [ -n "${PGHOST:-}" ] && [ "${PG_DATABASES:-auto}" != none ]; then
	stage postgres-connect
	major=$(pg_server_major) || die "cannot read the PostgreSQL server version"
	bin=$(pg_bin_for "$major") || die "PostgreSQL $major is newer than every installed client ($(pg_client_majors | tr '\n' ' '))"
	pg_server=$major
	pg_client=$("$bin/pg_dump" --version | awk '{print $NF}')
	log "PostgreSQL server $major, using pg_dump $pg_client"

	if [ "${PG_DATABASES:-auto}" = auto ]; then
		dbs=$("$bin/psql" -X -A -t -q -w -d "${PGDATABASE:-postgres}" \
			-c 'SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY 1')
	else
		dbs=$(printf '%s' "$PG_DATABASES" | tr ',' ' ')
	fi

	mkdir -p "$payload/postgres"
	for db in $dbs; do
		# Names become file names, so only plain identifiers are accepted.
		case "$db" in
		*[!A-Za-z0-9_.-]* | .*) die "database name not supported by the archive layout: $db" ;;
		esac
		stage "pg_dump:$db"
		"$bin/pg_dump" -Fc --lock-wait-timeout="${PG_LOCK_TIMEOUT:-5s}" --no-password \
			-d "$db" -f "$payload/postgres/$db.dump"
		"$bin/pg_restore" --list "$payload/postgres/$db.dump" >/dev/null
		db_count=$((db_count + 1))
		db_list="$db_list $db"
	done
	[ "$db_count" -gt 0 ] || die "no database to dump"

	if is_true "${PG_GLOBALS:-true}"; then
		stage pg_dumpall-globals
		"$bin/pg_dumpall" --globals-only --no-role-passwords --no-password \
			-l "${PGDATABASE:-postgres}" -f "$payload/postgres/globals.sql"
	fi
fi

# --- Files and directories ----------------------------------------------------------------------

if [ -n "${BACKUP_PATHS:-}" ]; then
	stage paths
	mkdir -p "$payload/files"
	for p in $BACKUP_PATHS; do
		case "$p" in
		/*) ;;
		*) die "BACKUP_PATHS entries must be absolute: $p" ;;
		esac
		[ -e "$p" ] || die "path not found: $p"
		parent=$(dirname "$p")
		[ "$parent" != / ] || parent=
		mkdir -p "$payload/files$parent"
		# tar keeps modes, times and symlinks; ownership is not needed for a restore.
		tar -C "${parent:-/}" -cf - "$(basename "$p")" | tar -C "$payload/files$parent" -xf -
	done
	file_count=$(find "$payload/files" -type f | wc -l | tr -d ' ')
fi

# --- S3 sources ---------------------------------------------------------------------------------

if [ -n "${BACKUP_S3_SOURCES:-}" ]; then
	mkdir -p "$payload/s3"
	for src in $BACKUP_S3_SOURCES; do
		case "$src" in
		*:*) ;;
		*) die "BACKUP_S3_SOURCES entries must be rclone remote:bucket paths: $src" ;;
		esac
		name=$(printf '%s' "$src" | tr ':/' '__')
		stage "s3:$name"
		# Object list with metadata (content type, user metadata), kept for the restore.
		rclone_q lsjson -R --files-only --metadata "$src" >"$payload/s3/$name.lsjson"
		rclone_q copy "$src" "$payload/s3/$name"
		# Every source object must be in the copy with the same size and hash.
		rclone_q check --one-way "$src" "$payload/s3/$name"
		count=$(find "$payload/s3/$name" -type f | wc -l | tr -d ' ')
		object_count=$((object_count + count))
		s3_list="$s3_list $name"
	done
fi

[ "$db_count" -gt 0 ] || [ -n "${BACKUP_PATHS:-}" ] || [ -n "${BACKUP_S3_SOURCES:-}" ] ||
	die "nothing to back up"

# --- Manifest -----------------------------------------------------------------------------------

stage manifest
{
	echo "format: db-backup/1"
	echo "name: $BACKUP_NAME"
	echo "created: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo "image_version: ${DB_BACKUP_VERSION:-dev}"
	echo "postgres_server_major: $pg_server"
	echo "pg_dump_version: $pg_client"
	echo "databases:$db_list"
	echo "paths: ${BACKUP_PATHS:-}"
	echo "s3_sources:$s3_list"
	echo "file_count: $file_count"
	echo "object_count: $object_count"
} >"$payload/MANIFEST"
(cd "$payload" && find . -type f ! -path ./SHA256SUMS -exec sha256sum {} + | sort -k 2 >SHA256SUMS)
(cd "$payload" && sha256sum -c -s SHA256SUMS) || die "manifest checksums do not verify"

# --- Bundle and encrypt -------------------------------------------------------------------------

stage compress
tar -C "$payload" -cf - . | zstd -q -T0 "-${ZSTD_LEVEL:-10}" -o "$work/payload.tar.zst"
zstd -q -t "$work/payload.tar.zst"
plain_bytes=$(du -sk "$payload" | awk '{print $1 * 1024}')
rm -rf "$payload"

stage encrypt
recipients="$work/recipients"
if [ -n "${AGE_RECIPIENTS_FILE:-}" ]; then
	grep -v '^[[:space:]]*#' "$AGE_RECIPIENTS_FILE" | tr -s ' ,\t' '\n' | grep . >"$recipients"
else
	printf '%s\n' "${AGE_RECIPIENTS:-}" | tr -s ' ,\t' '\n' | grep . >"$recipients"
fi
archive="$work/archive"
age -e -R "$recipients" -o "$archive" "$work/payload.tar.zst"
rm -f "$work/payload.tar.zst"

bytes=$(wc -c <"$archive" | tr -d ' ')
sha=$(sha256sum "$archive" | awk '{print $1}')
if [ -n "${BACKUP_MAX_BYTES:-}" ] && [ "$bytes" -gt "$BACKUP_MAX_BYTES" ]; then
	stage size-guard
	die "archive is $bytes bytes, above BACKUP_MAX_BYTES ($BACKUP_MAX_BYTES); nothing uploaded"
fi

# --- Upload and verify --------------------------------------------------------------------------

target=$(target_root)
prefix=${BACKUP_NAME}-

exists() { # exists <tier> <file name>
	# grep reads the whole list (no -q), so rclone never sees SIGPIPE under pipefail.
	rclone_q lsf --files-only "$target/$1/" 2>/dev/null | grep -Fx "$2" >/dev/null
}

upload() { # upload <tier> <file name>
	stage "upload:$1"
	rclone_q copyto --immutable "$archive" "$target/$1/$2"
	stage "verify:$1"
	remote_sha=$(rclone_q cat "$target/$1/$2" | sha256sum | awk '{print $1}')
	[ "$remote_sha" = "$sha" ] || die "uploaded $1 copy does not match the local archive"
	log "uploaded and verified $1/$2"
	uploaded="$uploaded $1/$2"
}

uploaded=
upload daily "$prefix$stamp$ARCHIVE_SUFFIX"
# One weekly and one monthly copy per period: the first successful run of the ISO week or UTC
# month fills it, so a failed run is retried by the next one in the same period.
for tier in weekly monthly; do
	if [ "$tier" = weekly ]; then period=$week; else period=$month; fi
	name="$prefix$period$ARCHIVE_SUFFIX"
	if exists "$tier" "$name"; then
		log "$tier/$name already present, kept"
	else
		upload "$tier" "$name"
	fi
done

# --- Prune --------------------------------------------------------------------------------------

if is_true "${BACKUP_PRUNE:-false}"; then
	for tier in daily weekly monthly; do
		case "$tier" in
		daily) keep=${KEEP_DAILY:-7} ;;
		weekly) keep=${KEEP_WEEKLY:-4} ;;
		monthly) keep=${KEEP_MONTHLY:-6} ;;
		esac
		stage "prune:$tier"
		# Names sort chronologically; everything but the newest $keep goes.
		rclone_q lsf --files-only "$target/$tier/" |
			{ grep -E "^${prefix}[0-9TWZ-]+\\.tar\\.zst\\.age\$" || true; } |
			sort -r | tail -n +$((keep + 1)) |
			while read -r old; do
				rclone_q deletefile "$target/$tier/$old"
				log "pruned $tier/$old"
			done
	done
fi

elapsed=$(($(date -u +%s) - started))
printf 'ok name=%s archive_bytes=%s payload_bytes=%s sha256=%s databases=%s files=%s objects=%s copies=%s seconds=%s\n' \
	"$BACKUP_NAME" "$bytes" "$plain_bytes" "$sha" "$db_count" "$file_count" "$object_count" \
	"$(printf '%s' "$uploaded" | sed 's/^ //; s/ /,/g')" "$elapsed" >"$STATE_DIR/summary"
stage finished
