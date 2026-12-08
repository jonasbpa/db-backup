#!/bin/sh
# shellcheck shell=busybox
# Downloads one archive, decrypts it with an age identity mounted at run time and unpacks it into
# private staging. Only after the member names, links, the exact file inventory, every checksum
# and every dump verify is the tree moved into the empty destination; on any failure the
# destination is left as it was. Loading the data into a server is a separate step (pg-restore-all).
#
#   restore <archive> [dest]
#
# <archive> is "latest" (newest verified daily archive), a key relative to BACKUP_TARGET such as
# daily/app-20260101T053500Z.tar.zst.age (under BACKUP_PREFIX when set), an rclone remote:path or
# an absolute local path.
set -eu -o pipefail
umask 077

# shellcheck source=src/common.sh
. "${LIB_DIR:-/usr/local/lib/db-backup}/common.sh"

ref=${1:-}
dest=${2:-/restore}
identity=${AGE_IDENTITY_FILE:-/run/secrets/age-identity}

[ -n "$ref" ] || die "usage: restore <latest|archive> [dest]"
[ -r "$identity" ] || die "age identity not readable at $identity (mount it read-only, or set AGE_IDENTITY_FILE)"
if [ -e "$dest" ] && [ -n "$(ls -A "$dest")" ]; then
	die "destination $dest is not empty"
fi
on_tmpfs /tmp || log "warning: /tmp is not a tmpfs; decrypted data passes through the container's writable layer"

if [ "$ref" = latest ]; then
	[ -n "${BACKUP_TARGET:-}" ] || die "BACKUP_TARGET is required to find the latest archive"
	[ -n "${BACKUP_NAME:-}" ] || die "BACKUP_NAME is required to find the latest archive"
	newest=$(rclone_q lsf --files-only "$(target_path daily)/" | newest_verified "$BACKUP_NAME" daily)
	[ -n "$newest" ] || die "no verified archive found under daily/"
	ref="daily/$newest"
fi
case "$ref" in
/* | *:*) src=$ref ;;
*)
	[ -n "${BACKUP_TARGET:-}" ] || die "BACKUP_TARGET is required for a relative archive key"
	src=$(target_path "$ref")
	;;
esac

work=$(mktemp -d /tmp/db-restore.XXXXXX)
partial=
cleanup() {
	rm -rf "$work"
	[ -z "$partial" ] || rm -rf "$partial"
}
trap cleanup EXIT
trap 'exit 143' TERM INT

log "downloading $ref"
rclone_q copyto "$src" "$work/archive"
sha=$(sha256sum "$work/archive" | awk '{print $1}')
log "archive sha256 $sha"
# The marker written when the archive was published, when there is one.
if rclone_q cat "$src.sha256" >"$work/marker" 2>/dev/null && [ -s "$work/marker" ]; then
	[ "$(awk '{print $1}' "$work/marker")" = "$sha" ] || die "archive does not match its published checksum"
	log "matches its published checksum"
else
	log "warning: no published checksum marker for this archive"
fi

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

# Publish: claim the destination with an atomic mkdir, recheck it is otherwise empty, copy into
# the claim (same file system as the destination), then move the entries into place.
mkdir -p "$dest"
partial="$dest/.db-backup-restore.partial"
mkdir "$partial" 2>/dev/null || {
	partial=
	die "another restore is writing to $dest"
}
[ "$(ls -A "$dest")" = .db-backup-restore.partial ] || die "destination $dest is not empty"
cp -a "$work/tree/." "$partial/"
for entry in "$partial"/* "$partial"/.[!.]*; do
	[ -e "$entry" ] || continue
	mv "$entry" "$dest/"
done
rmdir "$partial"
partial=

log "restored and verified $(grep -c . "$dest/SHA256SUMS") files into $dest"
cat "$dest/MANIFEST"
