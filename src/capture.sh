#!/bin/sh
# shellcheck shell=busybox
# One backup attempt, started by backup.sh (which validates the configuration, holds the lock,
# bounds the runtime, retries and reports):
#
#   1. capture and encrypt into $OUTBOX, unless an earlier attempt of this run already did, so
#      retries upload the same ciphertext;
#   2. check the size and bucket budget;
#   3. publish to daily/, and to weekly/ and monthly/ unless a verified copy for the period exists;
#   4. optionally prune.
#
# An archive counts as published only after it was read back and matched, which is recorded in a
# "<archive>.sha256" marker next to it. Weekly/monthly skips, "restore latest" and prune only trust
# archives with a marker. On failure the stage category is left in $STATE_DIR/stage; on success a
# one-line summary is left in $STATE_DIR/summary.
set -eu -o pipefail
umask 077

# shellcheck source=src/common.sh
. "${LIB_DIR:-/usr/local/lib/db-backup}/common.sh"

# stage <category[:detail]>: the category alone goes to the state file (and to Healthchecks and
# the webhook); the detail, such as a database name, only to the local log.
stage() {
	printf '%s' "${1%%:*}" >"$STATE_DIR/stage"
	log "stage: $1"
}

check_lock() {
	if ! require_pg_lock; then
		stage lock
		die "the PostgreSQL backup lock was lost"
	fi
}

started=$(date -u +%s)
work=$(mktemp -d "$STAGING/run.XXXXXX")
# Plaintext never outlives the attempt; TERM from the watchdog also runs the cleanup.
trap 'rm -rf "$work"' EXIT
trap 'exit 143' TERM INT
rm -f "$STATE_DIR/summary"

# --- 1. Capture and encrypt ---------------------------------------------------------------------

dump_database() {
	local dump=$1 catalog_pid snapshot
	mkfifo "$work/catalog-in"
	"$bin/psql" -XAtqw -v ON_ERROR_STOP=1 -d "$conninfo" \
		<"$work/catalog-in" >"$work/catalog-out" &
	catalog_pid=$!
	exec 7>"$work/catalog-in"
	cat >&7 <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT pg_export_snapshot();
SELECT c.oid FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind = 'r' AND c.relpersistence <> 't'
  AND n.nspname <> 'information_schema' AND left(n.nspname, 3) <> 'pg_'
  AND NOT EXISTS (SELECT 1 FROM pg_depend d
    WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e');
SELECT 'ready';
SQL
	while ! grep -qx ready "$work/catalog-out" && kill -0 "$catalog_pid" 2>/dev/null; do sleep 0.1; done
	grep -qx ready "$work/catalog-out" || die "cannot read the catalog for $(basename "$dump")"
	IFS= read -r snapshot <"$work/catalog-out"
	"$bin/pg_dump" -Fc --lock-wait-timeout="${PG_LOCK_TIMEOUT:-5s}" --no-password \
		--snapshot="$snapshot" -d "$conninfo" -f "$dump"
	exec 7>&-
	wait "$catalog_pid"
	sed '1d; $d' "$work/catalog-out" | LC_ALL=C sort -u >"$work/catalog"
	"$bin/pg_restore" --list "$dump" | awk '$4 == "TABLE" && $5 == "DATA" {print $3}' |
		LC_ALL=C sort -u >"$work/dumped"
	LC_ALL=C comm -23 "$work/catalog" "$work/dumped" >"$work/missing"
	[ ! -s "$work/missing" ] || die "dump is missing table data for $(wc -l <"$work/missing") catalog table(s)"
	rm -f "$work/catalog-in"
}

capture() {
	stamp=$(date -u +%Y%m%dT%H%M%SZ)
	payload="$work/payload"
	mkdir -p "$payload"
	db_count=0
	file_count=0
	object_count=0
	pg_server=none
	pg_client=none

	if [ -n "${PGHOST:-}" ] && [ "${PG_DATABASES:-auto}" != none ]; then
		stage postgres
		major=$(pg_server_major) || die "cannot read the PostgreSQL server version"
		bin=$(pg_bin_for "$major") || die "PostgreSQL $major is newer than every installed client"
		pg_server=$major
		pg_client=$("$bin/pg_dump" --version | awk '{print $NF}')
		log "PostgreSQL server $major, using pg_dump $pg_client"
		psql() { "$bin/psql" -X -A -t -q -w -v ON_ERROR_STOP=1 -d "${PGDATABASE:-postgres}" "$@"; }

		# Database names are handled as hex end to end, so names with spaces, quotes or new
		# lines are neither split nor dropped.
		if [ "${PG_DATABASES:-auto}" = auto ]; then
			psql -c "SELECT encode(convert_to(datname, 'UTF8'), 'hex') FROM pg_database
				WHERE datallowconn AND NOT datistemplate ORDER BY 1" >"$work/dbs"
		else
			# Explicit list: comma or new line separated; every name must exist.
			printf '%s\n' "$PG_DATABASES" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' |
				{ grep . || true; } >"$work/wanted"
			wanted=$(grep -c . "$work/wanted" || true)
			: >"$work/dbs"
			while IFS= read -r name; do
				# psql only expands :'n' (quoted) in commands read from stdin, not in -c.
				psql -v n="$name" >>"$work/dbs" <<'SQL'
SELECT encode(convert_to(datname, 'UTF8'), 'hex') FROM pg_database WHERE datname = :'n' AND datallowconn;
SQL
			done <"$work/wanted"
			found=$(grep -c . "$work/dbs" || true)
			[ "$found" = "$wanted" ] || die "PG_DATABASES names $wanted databases, $found exist and accept connections"
		fi
		inventory=$(grep -c . "$work/dbs" || true)
		[ "$inventory" -gt 0 ] || die "no database to dump"

		mkdir -p "$payload/postgres"
		: >"$payload/postgres/DATABASES"
		while read -r hex; do
			# Plain names keep their name; anything else is stored as "%<hex>.dump".
			file=$(psql -v h="$hex" <<'SQL'
SELECT CASE WHEN datname ~ '^[A-Za-z0-9_][A-Za-z0-9_.-]*$' THEN datname ELSE '%' || :'h' END || '.dump'
FROM pg_database WHERE encode(convert_to(datname, 'UTF8'), 'hex') = :'h';
SQL
			)
			# A conninfo with the quoted name: never parsed as options or split by the shell.
			conninfo=$(psql -v h="$hex" <<'SQL'
SELECT 'dbname=''' || replace(replace(datname, '\', '\\'), '''', '\''') || ''''
FROM pg_database WHERE encode(convert_to(datname, 'UTF8'), 'hex') = :'h';
SQL
			)
			[ -n "$file" ] || die "a database disappeared during the backup"
			stage "pg_dump:$file"
			dump_database "$payload/postgres/$file"
			printf '%s\t%s\n' "$file" "$hex" >>"$payload/postgres/DATABASES"
			db_count=$((db_count + 1))
		done <"$work/dbs"
		dumps=$(find "$payload/postgres" -name '*.dump' -type f | wc -l | tr -d ' ')
		[ "$dumps" = "$inventory" ] && [ "$db_count" = "$inventory" ] ||
			die "dumped $dumps of $inventory databases"

		if is_true "${PG_GLOBALS:-true}"; then
			stage pg_dumpall
			"$bin/pg_dumpall" --globals-only --no-role-passwords --no-password \
				-l "${PGDATABASE:-postgres}" -f "$payload/postgres/globals.sql"
		fi
	fi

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

	if [ -n "${BACKUP_S3_SOURCES:-}" ]; then
		mkdir -p "$payload/s3"
		: >"$payload/s3/SOURCES"
		for src in $BACKUP_S3_SOURCES; do
			case "$src" in
			*:*) ;;
			*) die "BACKUP_S3_SOURCES entries must be rclone remote:bucket paths: $src" ;;
			esac
			# Percent-encoding is injective: "m:b/a_b" and "m:b/a/b" get different folders.
			id=$(printf '%s' "$src" | sed 's/%/%25/g; s/:/%3A/g; s#/#%2F#g')
			[ ! -e "$payload/s3/$id" ] || die "BACKUP_S3_SOURCES lists $src twice"
			stage "s3:$id"
			# Objects and their metadata live in separate names inside the source's own folder, so
			# no source can collide with another source's metadata.
			mkdir -p "$payload/s3/$id/objects"
			# Object list with metadata (content type, user metadata), kept for the restore.
			rclone_q lsjson -R --files-only --metadata "$src" >"$payload/s3/$id/metadata.lsjson"
			rclone_q copy "$src" "$payload/s3/$id/objects"
			# Compares contents, also where the backend exposes no usable hash.
			rclone_q check --one-way --download "$src" "$payload/s3/$id/objects"
			count=$(find "$payload/s3/$id/objects" -type f | wc -l | tr -d ' ')
			object_count=$((object_count + count))
			printf '%s\t%s\n' "$id" "$src" >>"$payload/s3/SOURCES"
		done
	fi

	redis_included=false
	if is_true "${BACKUP_REDIS_RDB:-false}"; then
		stage redis
		mkdir -p "$payload/redis"
		redis-cli -h "${BACKUP_REDIS_HOST:-redis}" -p "${BACKUP_REDIS_PORT:-6379}" \
			--rdb "$payload/redis/dump.rdb" >/dev/null 2>&1 || die "could not fetch a Redis snapshot"
		redis-check-rdb "$payload/redis/dump.rdb" >/dev/null 2>&1 || die "the Redis snapshot does not validate"
		redis_included=true
	fi
	[ "$db_count" -gt 0 ] || [ -n "${BACKUP_PATHS:-}" ] || [ -n "${BACKUP_S3_SOURCES:-}" ] ||
		[ "$redis_included" = true ] || die "nothing to back up"

	stage manifest
	{
		echo "format: db-backup/1"
		echo "name: $BACKUP_NAME"
		echo "created: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
		echo "image_version: ${DB_BACKUP_VERSION:-dev}"
		echo "postgres_server_major: $pg_server"
		echo "pg_dump_version: $pg_client"
		echo "database_count: $db_count"
		echo "paths: ${BACKUP_PATHS:-}"
		echo "file_count: $file_count"
		echo "object_count: $object_count"
		echo "redis_rdb: $redis_included"
	} >"$payload/MANIFEST"
	(cd "$payload" && find . -type f ! -path ./SHA256SUMS -exec sha256sum {} + | sort -k 2 >SHA256SUMS)
	(cd "$payload" && sha256sum -c -s SHA256SUMS) || die "manifest checksums do not verify"
	plain_bytes=$(du -sk "$payload" | awk '{print $1 * 1024}')

	stage encrypt
	recipients="$work/recipients"
	if [ -n "${AGE_RECIPIENTS_FILE:-}" ]; then
		grep -v '^[[:space:]]*#' "$AGE_RECIPIENTS_FILE" | tr -s ' ,\t' '\n' | grep . >"$recipients"
	else
		printf '%s\n' "${AGE_RECIPIENTS:-}" | tr -s ' ,\t' '\n' | grep . >"$recipients"
	fi
	# One stream: no compressed plaintext file is ever written.
	mkdir -p "$OUTBOX"
	tar -C "$payload" -cf - . | zstd -q -T0 "-${ZSTD_LEVEL:-10}" -c |
		age -e -R "$recipients" -o "$OUTBOX/archive.part"
	rm -rf "$payload"
	mv "$OUTBOX/archive.part" "$OUTBOX/archive"
	{
		echo "stamp=$stamp"
		echo "sha=$(sha256sum "$OUTBOX/archive" | awk '{print $1}')"
		echo "bytes=$(wc -c <"$OUTBOX/archive" | tr -d ' ')"
		echo "plain_bytes=$plain_bytes"
		echo "db_count=$db_count"
		echo "file_count=$file_count"
		echo "object_count=$object_count"
	} >"$OUTBOX/meta"
}

if [ -s "$OUTBOX/archive" ] && [ -s "$OUTBOX/meta" ]; then
	log "reusing the archive captured by an earlier attempt"
else
	rm -rf "$OUTBOX"
	capture
fi
# stamp, sha, bytes, plain_bytes and the counts, written by capture() in this or an earlier attempt.
# shellcheck disable=SC1091
. "$OUTBOX/meta"
# shellcheck disable=SC2154
: "${stamp:?}" "${sha:?}" "${bytes:?}"
archive="$OUTBOX/archive"
week=$(date -u -d "$(echo "$stamp" | sed 's/^\(....\)\(..\)\(..\)T.*/\1-\2-\3/')" +%G-W%V)
month=$(echo "$stamp" | sed 's/^\(....\)\(..\).*/\1-\2/')

# --- 2. Archive size --------------------------------------------------------------------------

target=$(target_root)
max=${BACKUP_MAX_BYTES:-225000000}
warn=${BACKUP_WARN_BYTES:-100000000}
if [ "$max" -gt 0 ] && [ "$bytes" -gt "$max" ]; then
	stage size
	die "archive is $bytes bytes, above BACKUP_MAX_BYTES ($max); nothing uploaded"
fi
if [ "$warn" -gt 0 ] && [ "$bytes" -gt "$warn" ]; then
	log "warning: archive is $bytes bytes, above BACKUP_WARN_BYTES ($warn)"
	alert_event backup_warning size "archive is $bytes bytes, above $warn"
fi
# --- 3. Plan, budget and publish ----------------------------------------------------------------

listing() { # listing <tier>: file names in that tier (empty when it does not exist yet)
	local rc=0
	rclone_q lsf --files-only "$target/$1/" 2>"$work/listing-error" || rc=$?
	# rclone exit 3 means directory not found. Other failures make the plan unsafe.
	case "$rc" in
	0 | 3) return 0 ;;
	*) cat "$work/listing-error" >&2; return "$rc" ;;
	esac
}

readback() { # readback <key>: SHA-256 of the stored object
	rclone_q cat "$target/$1" | sha256sum | awk '{print $1}'
}

marker() { # marker <file>: contents for a copy verified against the local archive
	printf '%s  %s\n' "$sha" "$1"
}

# Plan exactly the writes publication will make. An existing marker is immutable, even when
# empty or malformed. A verified weekly/monthly copy for the period needs no writes.
plan_tier() {
	local tier=$1 base=$2 reuse=$3 list n key want have upload mark
	stage "verify:$tier"
	list=$(listing "$tier")
	for n in '' .r1 .r2 .r3 .r4 .r5; do
		key="$base$n$ARCHIVE_SUFFIX"
		mark=yes
		want=
		if printf '%s\n' "$list" | grep -Fx "$key.sha256" >/dev/null; then
			mark=no
			want=$(rclone_q cat "$target/$tier/$key.sha256" | awk '{print $1}')
		fi
		upload=yes
		if printf '%s\n' "$list" | grep -Fx "$key" >/dev/null; then
			upload=no
			have=$(readback "$tier/$key")
			if [ "$have" != "$sha" ]; then
				if [ "$reuse" = yes ] && [ "$have" = "$want" ]; then
					log "$tier/$key is a verified copy for this period; kept"
					return 0
				fi
				log "warning: $tier/$key does not verify against this archive or its marker; trying the next key"
				continue
			fi
		fi
		if [ "$mark" = no ] && [ "$want" != "$sha" ]; then
			log "warning: $tier/$key has an incompatible marker; trying the next key"
			continue
		fi
		printf '%s %s %s\n' "$key" "$upload" "$mark" >"$work/$tier.plan"
		return 0
	done
	die "no usable key left for $tier/$base"
}

publish_tier() {
	local tier=$1 key upload mark
	[ -f "$work/$tier.plan" ] || return 0
	read -r key upload mark <"$work/$tier.plan"
	if [ "$upload" = yes ]; then
		stage "upload:$tier"
		check_lock
		rclone_q copyto --immutable "$archive" "$target/$tier/$key"
		stage "verify:$tier"
		[ "$(readback "$tier/$key")" = "$sha" ] || die "uploaded $tier/$key does not match the local archive"
	elif [ "$mark" = yes ]; then
		stage "verify:$tier"
	fi
	if [ "$mark" = yes ]; then
		check_lock
		marker "$key" | rclone_q rcat "$target/$tier/$key.sha256"
	fi
	log "verified $tier/$key"
	uploaded="$uploaded $tier/$key"
}

plan() {
	case "$1" in
	daily) plan_tier daily "$BACKUP_NAME-$stamp" no ;;
	weekly) plan_tier weekly "$BACKUP_NAME-$week" yes ;;
	monthly) plan_tier monthly "$BACKUP_NAME-$month" yes ;;
	esac
}

budgeted=${BACKUP_BUCKET_MAX_BYTES:-}${BACKUP_BUCKET_WARN_BYTES:-}
if [ -n "$budgeted" ] && is_local_target; then
	stage budget
	mkdir -p -- "$BACKUP_TARGET"
	# Lock the target directory itself, across prefixes and staging directories.
	# Keep the descriptor open through publication without adding a file to the measured usage.
	if [ -n "${BACKUP_BUCKET_MAX_BYTES:-}" ]; then
		exec 7<"$BACKUP_TARGET"
		flock -x 7
	fi
fi
if [ -n "$budgeted" ]; then
	for tier in daily weekly monthly; do
		plan "$tier"
	done
	stage budget
	used=$(rclone_q size --json "${BACKUP_TARGET%/}" | sed -n 's/.*"bytes":\([0-9]*\).*/\1/p')
	is_uint "$used" || die "cannot measure the bucket usage"
	projected=$used
	for tier in daily weekly monthly; do
		[ -f "$work/$tier.plan" ] || continue
		read -r key upload mark <"$work/$tier.plan"
		[ "$upload" = no ] || projected=$((projected + bytes))
		[ "$mark" = no ] || projected=$((projected + $(marker "$key" | wc -c)))
	done
	if [ -n "${BACKUP_BUCKET_MAX_BYTES:-}" ] && [ "$projected" -gt "$BACKUP_BUCKET_MAX_BYTES" ]; then
		die "bucket holds $used bytes; with this archive it could reach $projected, above BACKUP_BUCKET_MAX_BYTES; nothing uploaded"
	fi
	if [ -n "${BACKUP_BUCKET_WARN_BYTES:-}" ] && [ "$projected" -gt "$BACKUP_BUCKET_WARN_BYTES" ]; then
		log "warning: bucket could reach $projected bytes, above BACKUP_BUCKET_WARN_BYTES"
		alert_event backup_warning budget "bucket could reach $projected bytes"
	fi
fi

uploaded=
for tier in daily weekly monthly; do
	[ -n "$budgeted" ] || plan "$tier"
	publish_tier "$tier"
done

# Release the local budget lock after the last archive and marker are published.
exec 7>&-

# --- 4. Prune -----------------------------------------------------------------------------------

if is_true "${BACKUP_PRUNE:-false}"; then
	for tier in daily weekly monthly; do
		case "$tier" in
		daily) keep=${KEEP_DAILY:-7} ;;
		weekly) keep=${KEEP_WEEKLY:-4} ;;
		monthly) keep=${KEEP_MONTHLY:-6} ;;
		esac
		stage "prune:$tier"
		list=$(listing "$tier")
		re=$(archive_regex "$BACKUP_NAME" "$tier")
		# Periods with a verified copy, newest first; only this name's exact archive format.
		printf '%s\n' "$list" | { grep -E "$re" || true; } | while read -r f; do
			if printf '%s\n' "$list" | grep -Fx "$f.sha256" >/dev/null; then
				printf '%s\n' "${f%%.*}"
			fi
		done | sort -u -r >"$work/periods"
		tail -n +$((keep + 1)) "$work/periods" | while read -r period; do
			printf '%s\n' "$list" | { grep -E "$re" || true; } | while read -r f; do
				[ "${f%%.*}" = "$period" ] || continue
				check_lock
				rclone_q deletefile "$target/$tier/$f"
				if printf '%s\n' "$list" | grep -Fx "$f.sha256" >/dev/null; then
					check_lock
					rclone_q deletefile "$target/$tier/$f.sha256"
				fi
				log "pruned $tier/$f"
			done
		done
	done
fi

rm -rf "$OUTBOX"
elapsed=$(($(date -u +%s) - started))
printf 'ok name=%s archive_bytes=%s payload_bytes=%s sha256=%s databases=%s files=%s objects=%s copies=%s seconds=%s\n' \
	"$BACKUP_NAME" "$bytes" "$plain_bytes" "$sha" "$db_count" "$file_count" "$object_count" \
	"$(printf '%s' "$uploaded" | sed 's/^ //; s/ /,/g')" "$elapsed" >"$STATE_DIR/summary"
check_lock
stage finished
