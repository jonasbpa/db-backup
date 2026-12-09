#!/bin/sh
# shellcheck shell=busybox
# Runs inside the backup image. Each case gets a fresh local target and a known ciphertext.
set -eu -o pipefail
umask 077

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
export FIXTURE="$fixture"
export BACKUP_NAME=regress BACKUP_TARGET="$fixture/target" BACKUP_STAGING="$fixture/staging"
export AGE_IDENTITY_FILE="$fixture/identity"
export LIB_DIR=${LIB_DIR:-/usr/local/lib/db-backup}
# shellcheck source=src/common.sh
. "$LIB_DIR/common.sh"

mkdir -p "$fixture/bin" "$fixture/payload" "$STATE_DIR" "$OUTBOX" "$BACKUP_TARGET/daily" \
	"$BACKUP_TARGET/weekly" "$BACKUP_TARGET/monthly" "$fixture/restore"
REAL_RCLONE=$(command -v rclone)
REAL_MV=$(command -v mv)
export REAL_RCLONE REAL_MV
export PATH="$fixture/bin:$PATH"
cat >"$fixture/bin/rclone" <<'STUB'
#!/bin/sh
if [ "${BUDGET_RACE:-}" = yes ] && [ "$4" = size ]; then
	result=$("$REAL_RCLONE" "$@") || exit "$?"
	touch "$FIXTURE/measured-$BACKUP_PREFIX"
	for _ in $(seq 30); do
		[ -e "$FIXTURE/measured-first" ] && [ -e "$FIXTURE/measured-second" ] && break
		sleep 0.1
	done
	printf '%s\n' "$result"
	exit 0
fi
case "$4 ${5:-}" in
	"rcat $FIXTURE/target/daily/"*.sha256)
		if [ -n "${RETAINED_MARKER:-}" ] && [ "${5:-}" = "$RETAINED_MARKER" ]; then
			echo "fixture: retained marker cannot be overwritten" >&2
			exit 1
		fi
		;;
	"copyto $FIXTURE/target/daily/regress-29990101T000000Z.tar.zst.age")
		if [ -n "${DOWNLOAD_STATUS:-}" ]; then exit "$DOWNLOAD_STATUS"; fi
		;;
esac
exec "$REAL_RCLONE" "$@"
STUB
cat >"$fixture/bin/mv" <<'STUB'
#!/bin/sh
if [ -n "${RACE:-}" ]; then
	case "$*" in
		*"/restore/.restore."*)
			mkdir "$FIXTURE/at-rename.$$"
			# Bring both original, unguarded renames to the same point. A serialized second
			# publication never reaches mv, so release the first after a short deadline.
			for _ in $(seq 30); do
				[ "$(find "$FIXTURE" -name 'at-rename.*' | wc -l)" -eq 2 ] && break
				sleep 0.1
			done
			;;
	esac
fi
exec "$REAL_MV" "$@"
STUB
chmod +x "$fixture/bin/"*
age-keygen -o "$AGE_IDENTITY_FILE" 2>/dev/null
printf 'format: db-backup/1\n' >"$fixture/payload/MANIFEST"
(cd "$fixture/payload" && sha256sum ./MANIFEST >SHA256SUMS)
tar -C "$fixture/payload" -cf - . | zstd -q -c |
	age -r "$(age-keygen -y "$AGE_IDENTITY_FILE")" -o "$OUTBOX/archive"
sha=$(sha256sum "$OUTBOX/archive" | awk '{print $1}')
bytes=$(wc -c <"$OUTBOX/archive")
cat >"$OUTBOX/meta" <<META
stamp=20261208T000000Z
sha=$sha
bytes=$bytes
plain_bytes=1
db_count=0
file_count=0
object_count=0
META

daily=regress-20261208T000000Z.tar.zst.age
weekly=regress-2026-W50.tar.zst.age
monthly=regress-2026-12.tar.zst.age
capture() { sh "$LIB_DIR/capture.sh"; }
restore() { sh "$LIB_DIR/restore.sh" "$1" "$fixture/restore"; }
mark() { printf '%s  %s\n' "$sha" "${1##*/}" >"$BACKUP_TARGET/$1.sha256"; }
seed() { cp "$OUTBOX/archive" "$BACKUP_TARGET/$1"; }
used() { find "$BACKUP_TARGET" -type f -exec cat {} + | wc -c; }
fail() { echo "FAIL: $*" >&2; exit 1; }

case "$1" in
	marker)
		seed "daily/$daily"
		export RETAINED_MARKER="$BACKUP_TARGET/daily/$daily.sha256"
		: >"$RETAINED_MARKER"
		capture || fail "a retained empty marker blocked the retry"
		[ ! -s "$RETAINED_MARKER" ] || fail "the retained marker was overwritten"
		[ -s "$BACKUP_TARGET/daily/${daily%.tar.zst.age}.r1.tar.zst.age.sha256" ] ||
			fail "the daily repair was not verified"
		;;
	repair-budget)
		printf corrupt >"$BACKUP_TARGET/weekly/$weekly"
		seed "monthly/$monthly"
		mark "monthly/$monthly"
		before=$(used)
		export BACKUP_BUCKET_MAX_BYTES=$((before + bytes + bytes / 2))
		if capture; then fail "a repair archive exceeded the bucket cap"; fi
		[ "$(cat "$STATE_DIR/stage")" = budget ] || fail "repair did not fail at the budget check"
		[ "$(used)" -eq "$before" ] || fail "the over-budget repair wrote to the bucket"
		;;
	marker-budget)
		seed "daily/$daily"
		seed "weekly/$weekly"
		before=$(used)
		for key in "$daily" "$weekly" "$monthly"; do
			before=$((before + $(printf '%s  %s\n' "$sha" "$key" | wc -c)))
		done
		export BACKUP_BUCKET_MAX_BYTES=$((before + bytes - 1))
		if capture; then fail "verification markers exceeded the bucket cap"; fi
		[ "$(cat "$STATE_DIR/stage")" = budget ] || fail "markers did not fail at the budget check"
		[ "$(used)" -eq "$((2 * bytes))" ] || fail "the over-budget retry wrote to the bucket"
		export BACKUP_BUCKET_MAX_BYTES=$((before + bytes))
		capture
		[ "$(used)" -eq "$BACKUP_BUCKET_MAX_BYTES" ] || fail "the exact-fit retry used an unexpected byte count"
		;;
	shared-budget)
		cap=$((3 * bytes))
		for key in "$daily" "$weekly" "$monthly"; do
			cap=$((cap + $(printf '%s  %s\n' "$sha" "$key" | wc -c)))
		done
		mkdir -p "$fixture/second/state"
		cp -a "$OUTBOX" "$fixture/second/"
		export BUDGET_RACE=yes BACKUP_BUCKET_MAX_BYTES="$cap"
		BACKUP_PREFIX=first capture >"$fixture/first.log" 2>&1 &
		a=$!
		BACKUP_STAGING="$fixture/second" BACKUP_PREFIX=second capture >"$fixture/second.log" 2>&1 &
		b=$!
		successes=0
		if wait "$a"; then successes=$((successes + 1)); fi
		if wait "$b"; then successes=$((successes + 1)); fi
		[ "$(used)" -le "$cap" ] || fail "two prefixes exceeded their shared cap"
		[ "$successes" -eq 1 ] || fail "expected one successful publisher, got $successes"
		grep -q 'above BACKUP_BUCKET_MAX_BYTES' "$fixture/first.log" "$fixture/second.log" ||
			fail "the second writer did not fail at the budget check"
		;;
	latest)
		newer=regress-29990101T000000Z.tar.zst.age
		seed "daily/$daily"
		mark "daily/$daily"
		seed "daily/$newer"
		mark "daily/$newer"
		if DOWNLOAD_STATUS=4 restore "daily/$newer"; then fail "explicit restore accepted a missing archive"; fi
		if DOWNLOAD_STATUS=7 restore latest; then fail "latest hid a backend-wide error"; fi
		[ -z "$(ls -A "$fixture/restore")" ] || fail "a failed download published a restore"
		DOWNLOAD_STATUS=3 restore latest || fail "latest stopped at a vanished candidate (directory not found)"
		rm -rf "$fixture/restore/${daily%.tar.zst.age}"
		DOWNLOAD_STATUS=4 restore latest || fail "latest stopped at a vanished candidate (file not found)"
		[ "$(ls -A "$fixture/restore")" = "${daily%.tar.zst.age}" ] || fail "latest did not restore the older candidate"
		;;
	spaces)
		cp "$OUTBOX/archive" "$fixture/archive with spaces.tar.zst.age"
		restore "$fixture/archive with spaces.tar.zst.age" || fail "restore split an explicit archive path"
		[ -s "$fixture/restore/archive with spaces/MANIFEST" ] || fail "the quoted archive path did not publish"
		;;
	concurrent)
		RACE=first restore "$OUTBOX/archive" >"$fixture/restore-a.log" 2>&1 &
		a=$!
		RACE=second restore "$OUTBOX/archive" >"$fixture/restore-b.log" 2>&1 &
		b=$!
		successes=0
		if wait "$a"; then successes=$((successes + 1)); fi
		if wait "$b"; then successes=$((successes + 1)); fi
		[ "$successes" -eq 1 ] || fail "expected one successful publisher, got $successes"
		[ -f "$fixture/restore/archive/MANIFEST" ] || fail "the winning restore did not publish"
		[ -z "$(find "$fixture/restore" -name '.restore.*')" ] || fail "restore left a partial tree"
		;;
	*) fail "unknown test case: $1" ;;
esac
echo "$1 regression passed"
