#!/bin/sh
# shellcheck shell=busybox
# Downloads one archive, decrypts it with an age identity mounted at run time, checks the archive
# layout and every checksum in its manifest, and unpacks it into an empty directory. Loading the
# data into a server is a separate, explicit step (see README.md, "Restore").
#
#   restore <archive> [dest]
#
# <archive> is "latest" (newest daily archive), a key relative to BACKUP_TARGET such as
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

if [ "$ref" = latest ]; then
	[ -n "${BACKUP_TARGET:-}" ] || die "BACKUP_TARGET is required to find the latest archive"
	pattern="\\.tar\\.zst\\.age\$"
	[ -n "${BACKUP_NAME:-}" ] && pattern="^${BACKUP_NAME}-[0-9TZ]+$pattern"
	newest=$(rclone_q lsf --files-only "$(target_path daily)/" | { grep -E "$pattern" || true; } | sort | tail -n 1)
	[ -n "$newest" ] || die "no archive found under daily/"
	ref="daily/$newest"
fi
case "$ref" in
/* | *:*) src=$ref ;;
*)
	[ -n "${BACKUP_TARGET:-}" ] || die "BACKUP_TARGET is required for a relative archive key"
	src=$(target_path "$ref")
	;;
esac

if [ -e "$dest" ] && [ -n "$(ls -A "$dest")" ]; then
	die "destination $dest is not empty"
fi
mkdir -p "$dest"
# /tmp rather than the backup staging directory, so the restore also runs as another user
# (docker run --user) and the restored files belong to that user.
work=$(mktemp -d /tmp/db-restore.XXXXXX)
trap 'rm -rf "$work"' EXIT

log "downloading $ref"
rclone_q copyto "$src" "$work/archive"
log "archive sha256 $(sha256sum "$work/archive" | awk '{print $1}')"

log "decrypting"
age -d -i "$identity" -o "$work/payload.tar.zst" "$work/archive"
rm -f "$work/archive"
zstd -q -t "$work/payload.tar.zst"

# Refuse absolute paths, parent references and links that leave the archive before extracting.
zstd -q -d -c "$work/payload.tar.zst" | tar -tvf - >"$work/listing"
if awk '{ for (i = 6; i <= NF; i++) print $i }' "$work/listing" | grep -E '^/|(^|/)\.\.(/|$)' >/dev/null; then
	die "archive contains unsafe paths; nothing extracted"
fi

log "extracting into $dest"
zstd -q -d -c "$work/payload.tar.zst" | tar -xf - -C "$dest"
rm -f "$work/payload.tar.zst"

log "verifying checksums"
(cd "$dest" && sha256sum -c -s SHA256SUMS) || die "checksums do not match the manifest"
for dump in "$dest"/postgres/*.dump; do
	[ -e "$dump" ] || continue
	"$(newest_pg_bin)/pg_restore" --list "$dump" >/dev/null || die "$(basename "$dump") is not a readable dump"
done

log "restored and verified $(grep -c . "$dest/SHA256SUMS") files into $dest"
cat "$dest/MANIFEST"
