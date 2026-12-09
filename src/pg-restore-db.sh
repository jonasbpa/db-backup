#!/bin/sh
# shellcheck shell=busybox
# Load one verified dump into a fresh database, and publish it with a transactional rename.
set -eu -o pipefail
umask 077

# shellcheck source=src/common.sh
. "${LIB_DIR:-/usr/local/lib/db-backup}/common.sh"

dir=${1:?usage: pg-restore-db <dir> <source> <target> [--swap]}
source_db=${2:?source database is required}
target=${3:?target database is required}
swap=${4:-}
if [ $# -gt 4 ] || { [ -n "$swap" ] && [ "$swap" != --swap ]; }; then
	die "expected --swap or no fourth argument"
fi
[ -r "$dir/postgres/DATABASES" ] || die "$dir has no postgres/DATABASES; run restore first"
load_file_var PGPASSWORD || die "PGPASSWORD_FILE is not readable"
export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-30}"
maint=${PGDATABASE:-postgres}
[ "$target" != "$maint" ] || die "the target must differ from the maintenance database (PGDATABASE)"
[ "$(printf '%s' "$target" | wc -c)" -le 63 ] || die "the target database name exceeds 63 bytes"

hex=$(printf '%s' "$source_db" | od -An -v -tx1 | tr -d ' \n')
dump=$(awk -F '\t' -v hex="$hex" '"h" $2 == "h" hex {print $1}' "$dir/postgres/DATABASES")
case "$dump" in
'' | */* | *'
'*) die "the source database is missing or ambiguous in the archive" ;;
esac
[ -f "$dir/postgres/$dump" ] || die "the source dump is missing"

major=$(pg_server_major) || die "cannot read the PostgreSQL server version"
bin=$(pg_bin_for "$major") || die "no client for PostgreSQL $major"
psql() { "$bin/psql" -XAtqw -v ON_ERROR_STOP=1 -d "$maint" "$@"; }

exists=$(printf '%s\n' "SELECT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'target');" |
	psql -v target="$target")
if [ "$exists" = t ] && [ "$swap" != --swap ]; then
	die "the target database already exists; stop application clients and use --swap"
fi
if [ "$exists" != t ] && [ "$swap" = --swap ]; then
	die "--swap requires an existing target database"
fi

suffix=$(tr -d '-' </proc/sys/kernel/random/uuid)
staged="db_backup_restore_$suffix"
old="db_backup_before_$suffix"
printf '%s\n' 'CREATE DATABASE :"staged" TEMPLATE template0;' | psql -v staged="$staged"
if ! "$bin/pg_restore" --exit-on-error --single-transaction --no-tablespaces --no-password \
	-d "$staged" "$dir/postgres/$dump"; then
	printf '%s\n' 'DROP DATABASE :"staged";' | psql -v staged="$staged" ||
		log "warning: could not remove $staged"
	die "the restore failed before promoting the database"
fi

if ! {
	if [ "$exists" = t ]; then printf '%s\n' 'ALTER DATABASE :"target" RENAME TO :"old";'; fi
	printf '%s\n' 'ALTER DATABASE :"staged" RENAME TO :"target";'
} | psql --single-transaction -v target="$target" -v old="$old" -v staged="$staged"; then
	die "data restored into $staged, but the rename failed; the target was left intact"
fi

log "restored $source_db into $target"
if [ "$exists" = t ]; then log "the previous database is available as $old"; fi
