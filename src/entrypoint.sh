#!/bin/sh
# shellcheck shell=busybox
# Container entrypoint.
#
#   schedule         (default) run a backup every day at BACKUP_SCHEDULE (HH:MM, UTC)
#   backup           run one backup now and exit
#   restore ...      download, decrypt, verify and unpack an archive (restore.sh)
#   pg-restore-all [dir]  load a restored archive into a fresh cluster (pg-restore-all.sh)
#   list [tier]      list archives under BACKUP_TARGET (and BACKUP_PREFIX)
#   pg <tool> ...    run psql, pg_restore, ... matching the server named by the PG* environment
#   healthcheck      exit 0 while the scheduler is alive
#   version          print the image and tool versions
set -eu -o pipefail

# shellcheck source=src/common.sh
. "${LIB_DIR:-/usr/local/lib/db-backup}/common.sh"

heartbeat() { touch "$HEARTBEAT"; }

schedule() {
	when=${BACKUP_SCHEDULE:-05:35}
	case "$when" in
	[0-2][0-9]:[0-5][0-9]) ;;
	*) die "BACKUP_SCHEDULE must be HH:MM (UTC), got: $when" ;;
	esac
	[ "${when%%:*}" -le 23 ] || die "BACKUP_SCHEDULE hour must be 00-23"

	mkdir -p "$STATE_DIR"
	chmod 700 "$STAGING" "$STATE_DIR"
	child=
	trap 'log "stopping"; [ -n "$child" ] && kill "$child" 2>/dev/null; exit 143' TERM INT

	# True when today's slot has passed and the target holds no verified daily archive of today
	# (a restart after the scheduled time, for example). An unreachable target counts as missed.
	missed_today() {
		today=$(date -u +%Y%m%d)
		slot=$(date -u -D '%Y-%m-%d %H:%M' -d "$(date -u +%Y-%m-%d) $when" +%s)
		[ "$(date -u +%s)" -ge "$slot" ] || return 1
		[ -n "${BACKUP_TARGET:-}" ] && [ -n "${BACKUP_NAME:-}" ] || return 0
		list=$(rclone_q lsf --files-only "$(target_path daily)/" 2>/dev/null) || return 0
		# Today counts as done only when an archive and its marker are both there.
		for marker in $(printf '%s\n' "$list" |
			{ grep -E "^${BACKUP_NAME}-${today}T[0-9]{6}Z(\.r[0-9]+)?\.tar\.zst\.age\.sha256\$" || true; }); do
			if printf '%s\n' "$list" | grep -Fx "${marker%.sha256}" >/dev/null; then
				return 1
			fi
		done
		return 0
	}

	run() {
		sh "$LIB_DIR/backup.sh" &
		child=$!
		# Keep the heartbeat fresh while a long backup runs.
		while kill -0 "$child" 2>/dev/null; do
			heartbeat
			sleep 30 &
			wait $! || true
		done
		wait "$child" || true
		child=
	}

	heartbeat
	log "scheduler started; daily backup at $when UTC"
	if is_true "${BACKUP_RUN_ON_START:-false}"; then
		run
	elif is_true "${BACKUP_CATCH_UP:-true}" && missed_today; then
		log "today's backup time has passed without a verified daily archive; running now"
		run
	fi
	while :; do
		now=$(date -u +%s)
		next=$(date -u -D '%Y-%m-%d %H:%M' -d "$(date -u +%Y-%m-%d) $when" +%s)
		[ "$next" -gt "$now" ] || next=$((next + 86400))
		log "next backup at $(date -u -d "@$next" +%Y-%m-%dT%H:%M:%SZ)"
		while [ "$now" -lt "$next" ]; do
			heartbeat
			left=$((next - now))
			[ "$left" -le 60 ] || left=60
			sleep "$left" &
			wait $! || true
			now=$(date -u +%s)
		done
		run
	done
}

cmd=${1:-schedule}
[ $# -eq 0 ] || shift
case "$cmd" in
schedule) schedule ;;
backup) exec sh "$LIB_DIR/backup.sh" ;;
restore) exec sh "$LIB_DIR/restore.sh" "$@" ;;
pg-restore-all) exec sh "$LIB_DIR/pg-restore-all.sh" "$@" ;;
list)
	[ -n "${BACKUP_TARGET:-}" ] || die "BACKUP_TARGET is required"
	exec rclone --log-level ERROR lsl "$(target_path "${1:-}")"
	;;
pg)
	tool=${1:-}
	case "$tool" in
	psql | pg_restore | pg_dump | pg_dumpall | pg_isready) ;;
	*) die "usage: pg <psql|pg_restore|pg_dump|pg_dumpall|pg_isready> [args]" ;;
	esac
	shift
	load_file_var PGPASSWORD || die "PGPASSWORD_FILE is not readable"
	export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-30}"
	major=$(pg_server_major) || die "cannot read the PostgreSQL server version"
	bin=$(pg_bin_for "$major") || die "no client for PostgreSQL $major"
	exec "$bin/$tool" "$@"
	;;
healthcheck)
	# Healthy while the scheduler refreshed its heartbeat in the last five minutes.
	[ -n "$(find "$HEARTBEAT" -mmin -5 2>/dev/null)" ]
	;;
version)
	echo "db-backup ${DB_BACKUP_VERSION:-dev}"
	for m in $(pg_client_majors); do "/usr/libexec/postgresql$m/pg_dump" --version; done
	rclone version | head -n 1
	echo "age $(age --version)"
	zstd --version
	;;
*) exec "$cmd" "$@" ;;
esac
