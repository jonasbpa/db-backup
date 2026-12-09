#!/bin/sh
# shellcheck shell=busybox
# Runs one backup with retries: validates the configuration, takes the lock, bounds each attempt's
# runtime, pings Healthchecks (start, then success or fail) and posts the failure alert. The work
# itself is in capture.sh.
set -eu -o pipefail
umask 077

# shellcheck source=src/common.sh
. "${LIB_DIR:-/usr/local/lib/db-backup}/common.sh"

config_error() {
	log "error: $1"
	hc_ping fail "stage=config"
	alert_failure config "$1"
	exit 2
}

# Monitoring first, so later configuration errors can still be reported. Each channel is loaded on
# its own, so one unreadable file never silences the other; the error then goes out through
# whichever channel works.
monitoring_error=
if ! load_file_var HC_PING_URL; then
	HC_PING_URL=
	monitoring_error="HC_PING_URL_FILE is not readable"
fi
if ! load_file_var ALERT_WEBHOOK_URL; then
	ALERT_WEBHOOK_URL=
	monitoring_error="${monitoring_error:+$monitoring_error; }ALERT_WEBHOOK_URL_FILE is not readable"
fi
[ -z "$monitoring_error" ] || config_error "$monitoring_error"
if [ -n "${BACKUP_PGUSER:-}" ]; then
	load_file_var BACKUP_PGPASSWORD || config_error "BACKUP_PGPASSWORD_FILE is not readable"
	export PGUSER="$BACKUP_PGUSER" PGPASSWORD="${BACKUP_PGPASSWORD:-}"
else
	load_file_var PGPASSWORD || config_error "PGPASSWORD_FILE is not readable"
fi
if is_true "${BACKUP_REDIS_RDB:-false}"; then
	load_file_var REDISCLI_AUTH || config_error "REDISCLI_AUTH_FILE is not readable"
fi
load_file_var AGE_RECIPIENTS || config_error "AGE_RECIPIENTS_FILE is not readable"

# Plaintext dumps must stay in memory: a writable container layer keeps them on disk.
mkdir -p "$STATE_DIR" || config_error "cannot create the staging directory"
chmod 700 "$STAGING" "$STATE_DIR"
if ! is_true "${BACKUP_ALLOW_DISK_STAGING:-false}" && ! on_tmpfs "$STAGING"; then
	config_error "BACKUP_STAGING ($STAGING) is not on a tmpfs; mount one (for example tmpfs /tmp) or set BACKUP_ALLOW_DISK_STAGING=true"
fi

[ -n "${BACKUP_NAME:-}" ] || config_error "BACKUP_NAME is required"
# Archive names are "<name>-<date>", so a '-' followed by a digit would make names ambiguous.
case "$BACKUP_NAME" in
[A-Za-z0-9]*) ;;
*) config_error "BACKUP_NAME must start with a letter or digit" ;;
esac
case "$BACKUP_NAME" in
*[!A-Za-z0-9_-]* | *-[0-9]* | *-) config_error "BACKUP_NAME may only contain letters, digits, '-' and '_', with no '-' before a digit" ;;
esac
[ -n "${BACKUP_TARGET:-}" ] || config_error "BACKUP_TARGET is required"
case "${BACKUP_PREFIX:-}" in
/* | *..* | *[!A-Za-z0-9_./-]*) config_error "BACKUP_PREFIX may only contain letters, digits, '_', '-', '.' and '/', not start with '/' or contain '..'" ;;
esac
if [ -n "${AGE_RECIPIENTS_FILE:-}" ]; then
	[ -r "$AGE_RECIPIENTS_FILE" ] || config_error "AGE_RECIPIENTS_FILE is not readable"
elif [ -z "${AGE_RECIPIENTS:-}" ]; then
	config_error "AGE_RECIPIENTS or AGE_RECIPIENTS_FILE is required"
fi
v=
for n in BACKUP_ATTEMPTS BACKUP_RETRY_DELAY BACKUP_ATTEMPT_TIMEOUT BACKUP_MAX_RUNTIME KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY \
	ZSTD_LEVEL BACKUP_MAX_BYTES BACKUP_WARN_BYTES PGCONNECT_TIMEOUT; do
	eval "v=\${$n:-1}"
	is_uint "$v" || config_error "$n must be a whole number"
done
for n in BACKUP_BUCKET_MAX_BYTES BACKUP_BUCKET_WARN_BYTES; do
	eval "v=\${$n:-}"
	[ -z "$v" ] || is_uint "$v" || config_error "$n must be a whole number"
done
for n in BACKUP_ATTEMPTS BACKUP_ATTEMPT_TIMEOUT BACKUP_MAX_RUNTIME KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY; do
	eval "v=\${$n:-1}"
	[ "$v" -ge 1 ] || config_error "$n must be at least 1"
done
# Remote targets use a PostgreSQL lock shared across prefixes in the same maintenance database.
# Without PostgreSQL, writers must share the existing run lock on a common filesystem.
budget_target=
if [ -n "${BACKUP_BUCKET_MAX_BYTES:-}" ] && ! is_local_target; then
	if [ -n "${PGHOST:-}" ] && [ "${PG_DATABASES:-auto}" != none ]; then
		budget_target=${BACKUP_TARGET%/}
	elif [ -z "${BACKUP_LOCK_FILE:-}" ]; then
		config_error "a capped remote target without PostgreSQL requires a shared BACKUP_LOCK_FILE"
	fi
fi

# A server that never answers must not hang the run.
export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-30}"
[ "$PGCONNECT_TIMEOUT" -ge 1 ] || config_error "PGCONNECT_TIMEOUT must be at least 1"
if [ "${1:-}" != --bounded ]; then
	exec timeout -s TERM -k 40 "${BACKUP_MAX_RUNTIME:-3600}" sh "$LIB_DIR/backup.sh" --bounded
fi

# Local lock protects staging. The PostgreSQL session lock below also covers other containers.
exec 9>"$LOCK_FILE" || config_error "cannot open the lock file"
flock -n 9 || {
	log "error: another backup is already running"
	exit 3
}

# Leftovers of a killed run: plaintext work directories and an unpublished archive.
rm -rf "$STAGING"/run.* "$OUTBOX"

RUN_ID=$(cat /proc/sys/kernel/random/uuid)
export RUN_ID
attempts=${BACKUP_ATTEMPTS:-3}
delay=${BACKUP_RETRY_DELAY:-300}
limit=${BACKUP_ATTEMPT_TIMEOUT:-3600}
pid=
lock_pid=
lock_dir=
retry_pid=
unset PG_LOCK_BACKEND
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup() {
	if [ -n "$retry_pid" ]; then
		kill "$retry_pid" 2>/dev/null || true
		wait "$retry_pid" 2>/dev/null || true
	fi
	if [ -n "$lock_pid" ]; then
		kill "$lock_pid" 2>/dev/null || true
		wait "$lock_pid" 2>/dev/null || true
	fi
	[ -z "$lock_dir" ] || rm -rf "$lock_dir"
}
trap cleanup EXIT

stop_attempt() {
	[ -n "$pid" ] || return 0
	kill -TERM -- "-$pid" 2>/dev/null || true
	for _ in 1 2 3 4 5; do
		kill -0 -- "-$pid" 2>/dev/null || break
		sleep 1
	done
	kill -KILL -- "-$pid" 2>/dev/null || true
	wait "$pid" 2>/dev/null || true
	rm -rf "$STAGING"/run.*
	pid=
}

# shellcheck disable=SC2329 # invoked by the TERM and INT traps
abort_run() {
	trap '' TERM INT
	stop_attempt
	rm -rf "$OUTBOX"
	log "error: backup stopped (BACKUP_MAX_RUNTIME or shutdown)"
	hc_ping fail "stage=timeout"
	alert_failure timeout "backup stopped before completion"
	exit 1
}
trap abort_run TERM INT

if [ -n "${PGHOST:-}" ] && [ "${PG_DATABASES:-auto}" != none ]; then
	lock_dir=$(mktemp -d "$STAGING/pg-lock.XXXXXX")
	mkfifo "$lock_dir/input"
	PGAPPNAME="db-backup:$RUN_ID" "$(newest_pg_bin)/psql" -XAtqw -v ON_ERROR_STOP=1 \
		-d "${PGDATABASE:-postgres}" -v lock_name="$BACKUP_NAME" -v lock_prefix="${BACKUP_PREFIX:-}" \
		-v budget_target="$budget_target" <"$lock_dir/input" >"$lock_dir/result" &
	lock_pid=$!
	exec 8>"$lock_dir/input"
	cat >&8 <<'SQL'
SELECT CASE
  WHEN NOT pg_try_advisory_lock(hashtext('db-backup:' || :'lock_name'), hashtext(rtrim(:'lock_prefix', '/'))) THEN false
  WHEN :'budget_target' = '' THEN true
  ELSE pg_try_advisory_lock(hashtextextended('db-backup:budget:' || rtrim(:'budget_target', '/'), 0))
END, pg_backend_pid();
SQL
	while [ ! -s "$lock_dir/result" ] && kill -0 "$lock_pid" 2>/dev/null; do
		sleep 0.1 &
		wait $!
	done
	if ! IFS='|' read -r held PG_LOCK_BACKEND <"$lock_dir/result"; then
		log "error: cannot acquire the PostgreSQL backup lock"
		hc_ping fail "stage=lock"
		alert_failure lock "cannot acquire the PostgreSQL backup lock"
		exit 1
	fi
	[ "$held" = t ] || { log "error: another backup holds the PostgreSQL advisory lock"; exit 3; }
	export PG_LOCK_BACKEND
fi

log "backup ${BACKUP_NAME} started"
hc_ping start

# attempt: runs capture.sh in its own process group and kills the whole group at the deadline.
attempt() {
	printf 'start' >"$STATE_DIR/stage"
	setsid sh "$LIB_DIR/capture.sh" 8>&- &
	pid=$!
	deadline=$(($(date -u +%s) + limit))
	while kill -0 "$pid" 2>/dev/null; do
		if [ "$(date -u +%s)" -ge "$deadline" ]; then
			log "error: attempt exceeded BACKUP_ATTEMPT_TIMEOUT (${limit}s); stopping it"
			stop_attempt
			printf 'timeout' >"$STATE_DIR/stage"
			return 1
		fi
		if [ -n "$lock_pid" ] && ! kill -0 "$lock_pid" 2>/dev/null; then
			stop_attempt
			printf 'lock' >"$STATE_DIR/stage"
			return 1
		fi
		sleep 1 &
		wait $! || true
	done
	local rc=0
	wait "$pid" || rc=$?
	pid=
	return "$rc"
}

n=1
while :; do
	rc=0
	attempt || rc=$?
	if [ "$rc" -eq 0 ]; then
		summary=$(cat "$STATE_DIR/summary")
		log "backup ${BACKUP_NAME} succeeded: $summary"
		date -u +%Y-%m-%dT%H:%M:%SZ >"$STATE_DIR/last-success"
		hc_ping "" "$summary"
		exit 0
	fi
	failed_stage=$(cat "$STATE_DIR/stage")
	if [ "$n" -ge "$attempts" ] || [ "$failed_stage" = lock ]; then
		break
	fi
	log "attempt $n failed at stage $failed_stage; retrying in ${delay}s"
	sleep "$delay" 8>&- 9>&- &
	retry_pid=$!
	wait "$retry_pid"
	retry_pid=
	delay=$((delay * 2))
	n=$((n + 1))
done

rm -rf "$OUTBOX"
log "backup ${BACKUP_NAME} failed at stage $failed_stage after $n attempt(s)"
hc_ping fail "stage=$failed_stage attempts=$n"
alert_failure "$failed_stage" "failed after $n attempt(s); see the container log"
exit 1
