#!/bin/sh
# shellcheck shell=busybox
# Runs one backup with retries: validates the configuration, takes the lock, pings Healthchecks
# (start, then success or fail) and posts the failure alert. The work itself is in capture.sh.
set -eu -o pipefail
umask 077

# shellcheck source=src/common.sh
. "${LIB_DIR:-/usr/local/lib/db-backup}/common.sh"

load_file_var PGPASSWORD
load_file_var AGE_RECIPIENTS
load_file_var HC_PING_URL
load_file_var ALERT_WEBHOOK_URL

mkdir -p "$STATE_DIR"
chmod 700 "$STAGING" "$STATE_DIR"

config_error() {
	log "error: $1"
	hc_ping fail "stage=config"
	alert_failure config "$1"
	exit 2
}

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
for n in BACKUP_ATTEMPTS BACKUP_RETRY_DELAY KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY ZSTD_LEVEL; do
	eval "v=\${$n:-1}"
	is_uint "$v" || config_error "$n must be a whole number"
done
[ -z "${BACKUP_MAX_BYTES:-}" ] || is_uint "$BACKUP_MAX_BYTES" || config_error "BACKUP_MAX_BYTES must be a whole number"
for n in KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY; do
	eval "v=\${$n:-1}"
	[ "$v" -ge 1 ] || config_error "$n must be at least 1"
done

exec 9>"$STATE_DIR/lock"
flock -n 9 || {
	log "error: another backup is already running"
	exit 3
}

RUN_ID=$(cat /proc/sys/kernel/random/uuid)
export RUN_ID
attempts=${BACKUP_ATTEMPTS:-3}
delay=${BACKUP_RETRY_DELAY:-300}

log "backup ${BACKUP_NAME} started"
hc_ping start

n=1
while :; do
	printf 'start' >"$STATE_DIR/stage"
	set +e
	sh "$LIB_DIR/capture.sh"
	rc=$?
	set -e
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

log "backup ${BACKUP_NAME} failed at stage $failed_stage after $n attempt(s)"
hc_ping fail "stage=$failed_stage attempts=$n"
alert_failure "$failed_stage" "failed after $n attempt(s); see the container log"
exit 1
