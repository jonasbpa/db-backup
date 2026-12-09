#!/bin/sh
# shellcheck shell=busybox
# Downloads one archive, decrypts it with an age identity mounted at run time and unpacks it into
# private staging. Only after the member names, links, the exact file inventory, every checksum
# and every dump verify is the tree published, with a single rename, as <dest>/<archive name>
# (for example /restore/app-20260101T053500Z). On any failure nothing appears under <dest>.
# Loading the data into a server is a separate step (pg-restore-all).
#
#   restore <archive> [dest]
#
# <archive> is "latest" (the newest daily archive whose marker matches its contents), a key
# relative to BACKUP_TARGET such as daily/app-20260101T053500Z.tar.zst.age (under BACKUP_PREFIX
# when set), an rclone remote:path or an absolute local path. [dest] defaults to /restore.
set -eu -o pipefail
umask 077

# shellcheck source=src/common.sh
. "${LIB_DIR:-/usr/local/lib/db-backup}/common.sh"

ref=${1:-}
dest=${2:-/restore}
identity=${AGE_IDENTITY_FILE:-/run/secrets/age-identity}
expected=${RESTORE_EXPECTED_SHA256:-}
if [ -n "$expected" ] && ! printf '%s\n' "$expected" | grep -Eq '^[a-f0-9]{64}$'; then
	die "RESTORE_EXPECTED_SHA256 must be a lowercase SHA-256 digest"
fi

[ -n "$ref" ] || die "usage: restore <latest|archive> [dest]"
[ -r "$identity" ] || die "age identity not readable at $identity (mount it read-only, or set AGE_IDENTITY_FILE)"
on_tmpfs /tmp || log "warning: /tmp is not a tmpfs; decrypted data passes through the container's writable layer"

# Candidates, best first: for "latest" every marked daily archive (newest period, then highest
# repair key), each checked against its marker in turn; otherwise just the given archive.
if [ "$ref" = latest ]; then
	[ -n "${BACKUP_TARGET:-}" ] || die "BACKUP_TARGET is required to find the latest archive"
	[ -n "${BACKUP_NAME:-}" ] || die "BACKUP_NAME is required to find the latest archive"
	candidates=$(rclone_q lsf --files-only "$(target_path daily)/" | verified_candidates "$BACKUP_NAME" daily |
		sed 's#^#daily/#')
	[ -n "$candidates" ] || die "no verified archive found under daily/"
	set --
	while IFS= read -r candidate; do
		set -- "$@" "$candidate"
	done <<EOF
$candidates
EOF
	require_marker=yes
else
	set -- "$ref"
	require_marker=no
fi

mkdir -p "$dest"
work=$(mktemp -d /tmp/db-restore.XXXXXX)
partial=
cleanup() {
	rm -rf "$work"
	[ -z "$partial" ] || rm -rf "$partial"
}
trap cleanup EXIT
trap 'exit 143' TERM INT

chosen=
for candidate do
	case "$candidate" in
	/* | *:*) src=$candidate ;;
	*)
		[ -n "${BACKUP_TARGET:-}" ] || die "BACKUP_TARGET is required for a relative archive key"
		src=$(target_path "$candidate")
		;;
	esac
	name=$(basename "$candidate" "$ARCHIVE_SUFFIX")
	if [ -e "$dest/$name" ] || [ -L "$dest/$name" ]; then die "$dest/$name already exists"; fi
	log "downloading $candidate"
	rm -f "$work/archive" "$work/marker"
	rc=0
	rclone_q copyto "$src" "$work/archive" || rc=$?
	if [ "$rc" -ne 0 ]; then
		[ "$require_marker" = yes ] || exit "$rc"
		case "$rc" in
		3) rclone_q lsf --files-only "$(target_path daily)/" >/dev/null || exit "$rc" ;;
		4) ;;
		*) exit "$rc" ;;
		esac
		log "warning: $candidate disappeared after listing; trying the next archive"
		continue
	fi
	sha=$(sha256sum "$work/archive" | awk '{print $1}')
	log "archive sha256 $sha"
	if [ -n "$expected" ] && [ "$expected" != "$sha" ]; then
		[ "$require_marker" = yes ] || die "archive does not match RESTORE_EXPECTED_SHA256"
		log "warning: $candidate does not match RESTORE_EXPECTED_SHA256"
		continue
	fi
	# The marker written when the archive was published, when there is one.
	if rclone_q cat "$src.sha256" >"$work/marker" 2>/dev/null && [ -s "$work/marker" ]; then
		if [ "$(awk '{print $1}' "$work/marker")" = "$sha" ]; then
			log "matches its published checksum"
			chosen=$candidate
			break
		fi
		[ "$require_marker" = yes ] || die "archive does not match its published checksum"
		log "warning: $candidate does not match its published checksum; trying the next archive"
		continue
	fi
	[ "$require_marker" = no ] || continue
	log "warning: no published checksum marker for this archive"
	chosen=$candidate
	break
done
[ -n "$chosen" ] || die "no archive matched its published checksum${expected:+ and RESTORE_EXPECTED_SHA256}"

log "decrypting"
mkdir "$work/tree"
age -d -i "$identity" "$work/archive" | zstd -q -d -c >"$work/payload.tar"
rm -f "$work/archive"

# Member names: no absolute paths, no ".." components. tar prints one name per line, so a name with
# a new line yields an extra line, which is checked too.
tar -tf "$work/payload.tar" >"$work/names"
if grep -E '^/|(^|/)\.\.(/|$)' "$work/names" >/dev/null; then
	die "archive contains unsafe member names; nothing restored"
fi
# Links: no hard links at all, and symbolic links only to relative targets without "..".
tar -tvf "$work/payload.tar" >"$work/members"
while IFS= read -r line; do
	case "$line" in
	h*) die "archive contains hard links; nothing restored" ;;
	l*)
		target=${line##* -> }
		case "$target" in
		/* | .. | ../* | */.. | */../*) die "archive contains a link leaving the archive; nothing restored" ;;
		esac
		;;
	esac
done <"$work/members"

tar -xf "$work/payload.tar" -C "$work/tree"
rm -f "$work/payload.tar"

log "verifying"
[ -f "$work/tree/SHA256SUMS" ] && [ -f "$work/tree/MANIFEST" ] || die "archive has no manifest"
(cd "$work/tree" && sha256sum -c -s SHA256SUMS) || die "checksums do not match the manifest"
# Exactly the files the manifest lists: nothing missing, nothing added.
(cd "$work/tree" && find . -type f ! -path ./SHA256SUMS | sort) >"$work/have"
sed 's/^[0-9a-f]*  //' "$work/tree/SHA256SUMS" | sort >"$work/listed"
cmp -s "$work/have" "$work/listed" || die "files differ from the manifest inventory"
for dump in "$work/tree"/postgres/*.dump; do
	[ -e "$dump" ] || continue
	"$(newest_pg_bin)/pg_restore" --list "$dump" >/dev/null || die "$(basename "$dump") is not a readable dump"
done

if [ -f "$work/tree/redis/dump.rdb" ]; then
	redis-check-rdb "$work/tree/redis/dump.rdb" >/dev/null 2>&1 || die "the Redis snapshot does not validate"
fi

# Publish: copy into a hidden sibling on the destination's file system, then rename it into place
# in one step, so <dest>/<name> is either absent or complete.
partial=$(mktemp -d "$dest/.restore.XXXXXX")
cp -a "$work/tree/." "$partial/"
(
	# Lock the destination directory itself so there is no lock file to publish or clean up.
	flock -x 9
	if [ -e "$dest/$name" ] || [ -L "$dest/$name" ]; then die "$dest/$name appeared during the restore"; fi
	mv -T -- "$partial" "$dest/$name"
) 9<"$dest"
partial=

log "restored and verified $(grep -c . "$dest/$name/SHA256SUMS") files into $dest/$name"
cat "$dest/$name/MANIFEST"
