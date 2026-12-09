#!/bin/sh
# shellcheck shell=busybox
# Container entrypoint.
#
#   schedule         (default) run a backup every day at BACKUP_SCHEDULE (HH:MM, UTC)
#   backup           run one backup now and exit
#   restore ...      download, decrypt, verify and unpack an archive (restore.sh)
#   pg-restore-all [dir]  load a restored archive into a fresh cluster (pg-restore-all.sh)
#   pg-restore-db ...     restore a database beside the existing one (pg-restore-db.sh)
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
	,* | *, | *,,* | *[!0-9:,]*) die "BACKUP_SCHEDULE requires comma-separated HH:MM slots (UTC)" ;;
	esac
	slots=
	for slot in $(printf '%s' "$when" | tr ',' ' '); do
		case "$slot" in
		[0-2][0-9]:[0-5][0-9]) ;;
		*) die "BACKUP_SCHEDULE requires comma-separated HH:MM slots (UTC)" ;;
		esac
		hour=${slot%:*}
		minute=${slot#*:}
		[ "$hour" -le 23 ] || die "BACKUP_SCHEDULE hour must be 00-23"
		slots="$slots $((${hour#0} * 3600 + ${minute#0} * 60))"
	done
	[ -n "$slots" ] || die "BACKUP_SCHEDULE is empty"

	find_slots() {
		local now=$1 midnight slot at before after
		midnight=$((now - now % 86400))
		previous=0
		next=$((now + 86401))
		for slot in $slots; do
			at=$((midnight + slot))
			before=$at
			after=$at
			[ "$before" -le "$now" ] || before=$((before - 86400))
			[ "$after" -gt "$now" ] || after=$((after + 86400))
			[ "$before" -le "$previous" ] || previous=$before
			[ "$after" -ge "$next" ] || next=$after
		done
	}

	mkdir -p "$STATE_DIR"
	chmod 700 "$STAGING" "$STATE_DIR"
	child=
	trap 'log "stopping"; if [ -n "$child" ]; then kill "$child" 2>/dev/null || true; wait "$child" || true; fi; exit 143' TERM INT

	verified_tier() {
		local tier=$1 first=$2 last=$3 root candidates file period want have
		root=$(target_path "$tier")
		candidates=$(rclone_q lsf --files-only "$root/" 2>/dev/null |
			verified_candidates "$BACKUP_NAME" "$tier") || return 1
		for file in $candidates; do
			period=${file#"$BACKUP_NAME"-}
			period=${period%%.*}
			[ "$period" = "$first" ] || [ "$period" \> "$first" ] || continue
			[ "$period" = "$last" ] || [ "$period" \< "$last" ] || continue
			want=$(rclone_q cat "$root/$file.sha256" 2>/dev/null | awk '{print $1}') || continue
			printf '%s\n' "$want" | grep -Eq '^[a-f0-9]{64}$' || continue
			have=$(rclone_q cat "$root/$file" 2>/dev/null | sha256sum | awk '{print $1}') || continue
			[ "$have" != "$want" ] || return 0
		done
		return 1
	}

	caught_up() {
		[ -n "${BACKUP_TARGET:-}" ] && [ -n "${BACKUP_NAME:-}" ] || return 1
		local now=$1 begin end week month
		find_slots "$now"
		begin=$(date -u -d "@$previous" +%Y%m%dT%H%M%SZ)
		end=$(date -u -d "@$now" +%Y%m%dT%H%M%SZ)
		# A catch-up run writes retention copies for the date on which it runs.
		week=$(date -u -d "@$now" +%G-W%V)
		month=$(date -u -d "@$now" +%Y-%m)
		verified_tier daily "$begin" "$end" &&
			verified_tier weekly "$week" "$week" &&
			verified_tier monthly "$month" "$month"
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
	log "scheduler started; backup slots at $when UTC"
	if is_true "${BACKUP_RUN_ON_START:-false}"; then
		run
	elif is_true "${BACKUP_CATCH_UP:-true}" && ! caught_up "$(date -u +%s)"; then
		log "a scheduled backup slot or retention tier is missing a verified archive; running now"
		run
	fi
	while :; do
		now=$(date -u +%s)
		find_slots "$now"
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
pg-restore-db) exec sh "$LIB_DIR/pg-restore-db.sh" "$@" ;;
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
