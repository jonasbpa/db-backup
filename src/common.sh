# shellcheck shell=busybox
# Helpers shared by entrypoint.sh, backup.sh, capture.sh and restore.sh.
# Nothing here prints environment values: credentials stay out of the logs.

LIB_DIR=${LIB_DIR:-/usr/local/lib/db-backup}
STAGING=${BACKUP_STAGING:-/tmp/db-backup}
STATE_DIR="$STAGING/state"
# shellcheck disable=SC2034 # used by the scripts that source this file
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
load_file_var() {
	_name=$1
	eval "_val=\${$_name:-} _file=\${${_name}_FILE:-}"
	if [ -z "$_val" ] && [ -n "$_file" ]; then
		[ -r "$_file" ] || die "${_name}_FILE points to an unreadable file"
		_val=$(cat "$_file")
		export "$_name=$_val"
	fi
}

# Common rclone flags: quiet, no bucket creation, no config file warning.
rclone_q() {
	rclone --log-level ERROR --s3-no-check-bucket "$@"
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

# --- Monitoring ---------------------------------------------------------------------------------

# hc_ping [start|fail|""] [body]. Never logs the URL: the ping UUID is a credential.
hc_ping() {
	[ -n "${HC_PING_URL:-}" ] || return 0
	_url=${HC_PING_URL%/}
	[ -n "${1:-}" ] && _url="$_url/$1"
	[ -n "${RUN_ID:-}" ] && _url="$_url?rid=$RUN_ID"
	_try=1
	while [ "$_try" -le 3 ]; do
		if [ -n "${2:-}" ]; then
			wget -q -O /dev/null -T 15 --post-data "$2" "$_url" 2>/dev/null && return 0
		else
			wget -q -O /dev/null -T 15 "$_url" 2>/dev/null && return 0
		fi
		_try=$((_try + 1))
		sleep 5
	done
	log "warning: Healthchecks ping (${1:-success}) failed"
	return 0
}

json_escape() {
	printf '%s' "$1" | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# alert_failure <stage> <detail>. Posts a small JSON document; "text" and "content" make it render
# directly in Slack-compatible and Discord webhooks.
alert_failure() {
	[ -n "${ALERT_WEBHOOK_URL:-}" ] || return 0
	_text=$(json_escape "db-backup ${BACKUP_NAME:-?} failed at stage $1: $2")
	_body=$(printf '{"event":"backup_failed","name":"%s","stage":"%s","detail":"%s","time":"%s","text":"%s","content":"%s"}' \
		"$(json_escape "${BACKUP_NAME:-}")" "$(json_escape "$1")" "$(json_escape "$2")" \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_text" "$_text")
	_try=1
	while [ "$_try" -le 3 ]; do
		wget -q -O /dev/null -T 15 --header 'Content-Type: application/json' --post-data "$_body" \
			"$ALERT_WEBHOOK_URL" 2>/dev/null && return 0
		_try=$((_try + 1))
		sleep 5
	done
	log "warning: failure alert webhook did not accept the alert"
	return 0
}
