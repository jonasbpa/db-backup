#!/bin/sh
# shellcheck shell=busybox
# Loads a restored archive into a fresh PostgreSQL cluster (named by the PG* environment):
#
#   1. roles and memberships from postgres/globals.sql: roles that already exist (such as the new
#      cluster's bootstrap role) are not created again, and "GRANTED BY <role>" is dropped, so the
#      restoring role becomes the grantor (PostgreSQL 16+ only accepts grantors that hold ADMIN on
#      the role, which the source bootstrap role does not on a new cluster). Passwords are not in
#      the backup: set them afterwards from the vault;
#   2. postgres.dump into the existing maintenance database;
#   3. every other dump with --create.
#
# Every step stops at the first error. Extensions must be installable on the new server.
#
#   pg-restore-all [dir]      (default /restore)
set -eu -o pipefail
umask 077

# shellcheck source=src/common.sh
. "${LIB_DIR:-/usr/local/lib/db-backup}/common.sh"

dir=${1:-/restore}
[ -f "$dir/postgres/DATABASES" ] || die "$dir has no postgres/DATABASES; run restore first"
load_file_var PGPASSWORD || die "PGPASSWORD_FILE is not readable"
export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-30}"

major=$(pg_server_major) || die "cannot read the PostgreSQL server version"
bin=$(pg_bin_for "$major") || die "no client for PostgreSQL $major"
maint=${PGDATABASE:-postgres}
psql() { "$bin/psql" -X -A -t -q -w -v ON_ERROR_STOP=1 -d "$maint" "$@"; }

# A fresh cluster only: restoring over existing databases is never what this command is for.
existing=$(psql -c "SELECT count(*) FROM pg_database WHERE NOT datistemplate AND datname <> current_database()")
[ "$existing" = 0 ] || die "the server already has $existing other database(s); use a fresh cluster"

work=$(mktemp -d /tmp/db-pgrestore.XXXXXX)
trap 'rm -rf "$work"' EXIT

if [ -f "$dir/postgres/globals.sql" ]; then
	log "applying roles and memberships"
	psql -c "SELECT quote_ident(rolname) FROM pg_roles" >"$work/existing"
	awk '
		FNR == NR { existing[$0] = 1; next }
		/^CREATE ROLE / {
			name = substr($0, 13, length($0) - 13)
			if (name in existing) next
		}
		/^ALTER ROLE / {
			name = substr($0, 12)
			if (name ~ /^"/) {
				match(name, /^"([^"]|"")*"/)
				name = substr(name, 1, RLENGTH)
			} else sub(/ .*/, "", name)
			if (name in existing) next
		}
		/^(CREATE|ALTER|COMMENT ON) TABLESPACE / || /^(GRANT|REVOKE|SECURITY LABEL) .* ON TABLESPACE / {
			print "tablespace" > "/dev/stderr"
			next
		}
		/^GRANT / { sub(/ GRANTED BY ("([^"]|"")*"|[^ ;]+);$/, ";") }
		{ print }
	' "$work/existing" "$dir/postgres/globals.sql" >"$work/globals.sql" 2>"$work/globals-skipped"
	if [ -s "$work/globals-skipped" ]; then log "warning: tablespaces are left to the destination cluster"; fi
	psql --single-transaction -f "$work/globals.sql" >/dev/null
fi

while IFS="$(printf '\t')" read -r file _hex; do
	[ "$file" = postgres.dump ] || continue
	if [ "$maint" = postgres ]; then
		log "restoring the maintenance database"
		"$bin/pg_restore" --exit-on-error --no-tablespaces --no-password -d postgres "$dir/postgres/$file"
	fi
done <"$dir/postgres/DATABASES"

count=0
while IFS="$(printf '\t')" read -r file _hex; do
	[ "$file" != postgres.dump ] || continue
	log "restoring $file"
	"$bin/pg_restore" --create --exit-on-error --no-tablespaces --no-password -d "$maint" "$dir/postgres/$file"
	count=$((count + 1))
done <"$dir/postgres/DATABASES"

log "restored roles and $count database(s); set role passwords from the vault and check the application"
