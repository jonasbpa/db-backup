# shellcheck shell=busybox
# Helpers shared by entrypoint.sh, backup.sh, capture.sh, restore.sh and pg-restore-all.sh.
# Nothing here prints environment values: credentials stay out of the logs.

LIB_DIR=${LIB_DIR:-/usr/local/lib/db-backup}
STAGING=${BACKUP_STAGING:-/tmp/db-backup}
STATE_DIR="$STAGING/state"
# shellcheck disable=SC2034 # these are used by the scripts that source this file
OUTBOX="$STAGING/outbox"
# shellcheck disable=SC2034
LOCK_FILE=${BACKUP_LOCK_FILE:-$STATE_DIR/lock}
# shellcheck disable=SC2034
HEARTBEAT="$STATE_DIR/heartbeat"
# shellcheck disable=SC2034
ARCHIVE_SUFFIX=.tar.zst.age

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
die() {
	log "error: $*"
	exit 1
}

is_true() {
	case "${1:-}" in
	1 | true | TRUE | True | yes | on) return 0 ;;
	*) return 1 ;;
	esac
}

is_uint() {
	case "${1:-}" in
	'' | *[!0-9]*) return 1 ;;
	*) return 0 ;;
	esac
}

# Fills VAR from the file named by VAR_FILE when VAR itself is empty (Docker secrets convention).
# Returns 1, without printing anything, when the file cannot be read.
load_file_var() {
	_name=$1
	eval "_val=\${$_name:-} _file=\${${_name}_FILE:-}"
	if [ -z "$_val" ] && [ -n "$_file" ]; then
		[ -r "$_file" ] || return 1
		_val=$(cat "$_file") || return 1
		export "$_name=$_val"
	fi
	return 0
}

# True when <path> lives on a tmpfs: the longest mount point containing it must be a tmpfs.
on_tmpfs() {
	awk -v p="$1" '
		{ mp = $2; gsub(/\\040/, " ", mp) }
		mp == "/" || p == mp || index(p, mp "/") == 1 {
			if (length(mp) >= best) { best = length(mp); type = $3 }
		}
		END { exit type == "tmpfs" ? 0 : 1 }' /proc/mounts
}

# Common rclone flags: quiet, never create buckets.
rclone_q() {
	rclone --log-level ERROR --s3-no-check-bucket "$@"
}

# Absolute and plain relative paths use the local backend.
is_local_target() {
	case "$BACKUP_TARGET" in
	/*) return 0 ;;
	*:*) return 1 ;;
	*) return 0 ;;
	esac
}

# Where the daily/, weekly/ and monthly/ folders live: BACKUP_TARGET (an rclone remote:bucket or a
# local directory), plus BACKUP_PREFIX when several services share one bucket.
target_root() {
	printf '%s%s' "${BACKUP_TARGET%/}" "${BACKUP_PREFIX:+/${BACKUP_PREFIX%/}}"
}

# Resolves a user-given archive reference to an rclone path: absolute paths and remote:paths are
# kept, anything else is relative to the target root.
target_path() {
	case "$1" in
	/* | *:*) printf '%s' "$1" ;;
	*) printf '%s/%s' "$(target_root)" "$1" ;;
	esac
}

# Exact archive file name pattern (ERE) of one backup name and tier, optionally with a repair
# suffix (.r1, .r2, ...). Names are restricted to [A-Za-z0-9_-], so they need no escaping.
archive_regex() { # archive_regex <name> <daily|weekly|monthly>
	case "$2" in
	daily) _p='[0-9]{8}T[0-9]{6}Z' ;;
	weekly) _p='[0-9]{4}-W[0-9]{2}' ;;
	monthly) _p='[0-9]{4}-[0-9]{2}' ;;
	esac
	printf '^%s-%s(\\.r[0-9]+)?\\.tar\\.zst\\.age$' "$1" "$_p"
}

# Prints the archives of <name> in <tier> that have a marker, newest period first and, within a
# period, the highest repair key (.rN) first, given that tier's listing on stdin. Callers still
# check each candidate against its marker and move on to the next one on a mismatch.
verified_candidates() { # verified_candidates <name> <tier>
	_list=$(cat)
	printf '%s\n' "$_list" | { grep -E "$(archive_regex "$1" "$2")" || true; } | while read -r _f; do
		if printf '%s\n' "$_list" | grep -Fx "$_f.sha256" >/dev/null; then
			_rest=${_f#"$1"-}
			_period=${_rest%%.*}
			case "$_rest" in
			*.r[0-9]*.tar.zst.age) _n=${_rest#*.r} _n=${_n%%.*} ;;
			*) _n=0 ;;
			esac
			printf '%s %s %s\n' "$_period" "$_n" "$_f"
		fi
	done | sort -k1,1r -k2,2nr | awk '{print $3}'
}

# --- PostgreSQL clients -------------------------------------------------------------------------

# Installed client majors, ascending.
pg_client_majors() {
	for _d in /usr/libexec/postgresql[0-9]*; do
		[ -x "$_d/pg_dump" ] && printf '%s\n' "${_d##*/postgresql}"
	done | sort -n
}

newest_pg_bin() {
	_m=$(pg_client_majors | tail -n 1)
	[ -n "$_m" ] || die "no PostgreSQL client installed"
	printf '/usr/libexec/postgresql%s' "$_m"
}

# Client directory for a server major: the same major, else the oldest newer one (pg_dump and
# pg_restore support older servers, never newer ones).
pg_bin_for() {
	for _m in $(pg_client_majors); do
		if [ "$_m" -ge "$1" ]; then
			printf '/usr/libexec/postgresql%s' "$_m"
			return 0
		fi
	done
	return 1
}

# Server major version of the server named by the libpq environment (PGHOST, PGPORT, PGUSER, ...).
pg_server_major() {
	_num=$("$(newest_pg_bin)/psql" -X -A -t -q -w -d "${PGDATABASE:-postgres}" -c 'SHOW server_version_num') || return 1
	_num=$(printf '%s' "$_num" | tr -d '[:space:]')
	is_uint "$_num" || return 1
	printf '%s' $((_num / 10000))
}

# A second connection checks that the original lock holder still owns its session lock.
require_pg_lock() {
	[ -n "${PG_LOCK_BACKEND:-}" ] || return 0
	local holder
	holder=$("$(newest_pg_bin)/psql" -XAtqw -v ON_ERROR_STOP=1 -d "${PGDATABASE:-postgres}" \
		-v lock_pid="$PG_LOCK_BACKEND" -v run_id="$RUN_ID" <<'SQL'
SELECT EXISTS (SELECT 1 FROM pg_locks l JOIN pg_stat_activity a USING (pid)
WHERE l.locktype = 'advisory' AND l.granted AND l.pid = :'lock_pid'::integer
AND a.application_name = 'db-backup:' || :'run_id');
SQL
	) || return 1
	[ "$holder" = t ]
}

# --- Monitoring ---------------------------------------------------------------------------------

# Quotes a value for a curl config file (backslash and double quote escaped, control characters
# dropped).
curl_quote() {
	printf '"%s"' "$(printf '%s' "$1" | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g')"
}

# http_send <url> [body] [content-type]. The URL and body reach curl through its config on stdin,
# never through process arguments, because Healthchecks and webhook URLs are credentials. curl's
# own errors are discarded so it cannot echo the URL.
http_send() {
	_code=$({
		echo 'silent'
		echo 'fail'
		echo 'max-time = 15'
		echo 'output = "/dev/null"'
		echo "url = $(curl_quote "$1")"
		if [ -n "${2:-}" ]; then
			echo "header = $(curl_quote "Content-Type: ${3:-text/plain}")"
			echo "data-raw = $(curl_quote "$2")"
		fi
		echo 'write-out = "%{http_code}"'
	} | curl --config - 2>/dev/null) || return 1
	# Only a 2xx counts as delivered: redirects are not followed, so a 3xx means nothing arrived.
	case "$_code" in
	2??) return 0 ;;
	*) return 1 ;;
	esac
}

# hc_ping [start|fail|""] [body]. Never logs the URL: the ping UUID is a credential.
hc_ping() {
	[ -n "${HC_PING_URL:-}" ] || return 0
	_url=${HC_PING_URL%/}
	[ -n "${1:-}" ] && _url="$_url/$1"
	[ -n "${RUN_ID:-}" ] && _url="$_url?rid=$RUN_ID"
	_try=1
	while [ "$_try" -le 3 ]; do
		http_send "$_url" "${2:-}" && return 0
		_try=$((_try + 1))
		sleep 5
	done
	log "warning: Healthchecks ping (${1:-success}) failed"
	return 0
}

json_escape() {
	printf '%s' "$1" | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# alert_event <event> <stage> <detail>. Posts a small JSON document; "text" and "content" make it
# render directly in Slack-compatible and Discord webhooks. Callers pass fixed stage categories and
# details without data or credentials.
alert_event() {
	[ -n "${ALERT_WEBHOOK_URL:-}" ] || return 0
	_text=$(json_escape "db-backup ${BACKUP_NAME:-?} $1 at stage $2: $3")
	_body=$(printf '{"event":"%s","name":"%s","stage":"%s","detail":"%s","time":"%s","text":"%s","content":"%s"}' \
		"$(json_escape "$1")" "$(json_escape "${BACKUP_NAME:-}")" "$(json_escape "$2")" "$(json_escape "$3")" \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_text" "$_text")
	_try=1
	while [ "$_try" -le 3 ]; do
		http_send "$ALERT_WEBHOOK_URL" "$_body" application/json && return 0
		_try=$((_try + 1))
		sleep 5
	done
	log "warning: alert webhook did not accept the $1 alert"
	return 0
}

alert_failure() { alert_event backup_failed "$1" "$2"; }
