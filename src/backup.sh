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
load_file_var PGPASSWORD || config_error "PGPASSWORD_FILE is not readable"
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
for n in BACKUP_ATTEMPTS BACKUP_RETRY_DELAY BACKUP_ATTEMPT_TIMEOUT KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY \
	ZSTD_LEVEL BACKUP_MAX_BYTES BACKUP_WARN_BYTES PGCONNECT_TIMEOUT; do
	eval "v=\${$n:-1}"
	is_uint "$v" || config_error "$n must be a whole number"
done
for n in BACKUP_BUCKET_MAX_BYTES BACKUP_BUCKET_WARN_BYTES; do
	eval "v=\${$n:-}"
	[ -z "$v" ] || is_uint "$v" || config_error "$n must be a whole number"
done
for n in BACKUP_ATTEMPTS BACKUP_ATTEMPT_TIMEOUT KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY; do
	eval "v=\${$n:-1}"
	[ "$v" -ge 1 ] || config_error "$n must be at least 1"
done
# A server that never answers must not hang the run.
export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-30}"

# Held for the whole run (capture, upload, verification and prune). The default lock lives in this
# container's staging directory; containers that must not overlap share BACKUP_LOCK_FILE on a
# common volume, or run the manual backup with "docker exec" in the scheduler's container.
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

log "backup ${BACKUP_NAME} started"
hc_ping start

# attempt: runs capture.sh in its own process group and kills the whole group at the deadline.
attempt() {
	printf 'start' >"$STATE_DIR/stage"
	setsid sh "$LIB_DIR/capture.sh" &
	pid=$!
	deadline=$(($(date -u +%s) + limit))
	while kill -0 "$pid" 2>/dev/null; do
		if [ "$(date -u +%s)" -ge "$deadline" ]; then
			log "error: attempt exceeded BACKUP_ATTEMPT_TIMEOUT (${limit}s); stopping it"
			kill -TERM -- "-$pid" 2>/dev/null || true
			sleep 10
			kill -KILL -- "-$pid" 2>/dev/null || true
			wait "$pid" 2>/dev/null || true
			rm -rf "$STAGING"/run.*
			printf 'timeout' >"$STATE_DIR/stage"
			return 1
		fi
		sleep 2 &
		wait $! || true
	done
	wait "$pid"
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
	if [ "$n" -ge "$attempts" ]; then
		break
	fi
	log "attempt $n failed at stage $failed_stage; retrying in ${delay}s"
	sleep "$delay"
	delay=$((delay * 2))
	n=$((n + 1))
done

rm -rf "$OUTBOX"
log "backup ${BACKUP_NAME} failed at stage $failed_stage after $n attempt(s)"
hc_ping fail "stage=$failed_stage attempts=$n"
alert_failure "$failed_stage" "failed after $n attempt(s); see the container log"
exit 1
