#!/usr/bin/env bash
# Many container scripts below are single-quoted on purpose (they expand inside the container), and
# ls output is only compared against fixed fixture names.
# shellcheck disable=SC2016,SC2012
# End-to-end test against throwaway containers: PostgreSQL 16 (source, and a fresh cluster with a
# different bootstrap role), MinIO (source buckets and backup target) and a small HTTP receiver
# standing in for Healthchecks.io and the alert webhook.
#
#   IMAGE=db-backup:test tests/integration.sh
#
# Covers: database names with spaces, quotes and "=", verified publication (markers, repair keys,
# unverified objects ignored), prune isolation between backup names, S3 source path collisions,
# restore through staging (bad archive and non-empty destination leave the destination alone),
# globals/roles/extension/RLS restore on a different bootstrap role, local targets, size and
# bucket guardrails, attempt timeout, tmpfs requirement, unreadable _FILE secrets, the scheduler's
# catch-up, healthcheck, lock and SIGTERM, failure pings and alerts, and that no credential
# reaches the logs.
set -Eeuo pipefail

IMAGE=${IMAGE:-db-backup:test}
PG_IMAGE=postgres:16-alpine@sha256:a0aa83bb6b608d6d3471e79745b6be0fd25f09d1ae6a2ad87bb4b0074816ffbf
MINIO_IMAGE=pgsty/minio:RELEASE.2026-08-04T00-00-00Z@sha256:b6bfe7239bfc83fb90d31612d9704d86039dd714f7904b3f1ad68f211e602372
REDIS_IMAGE=redis:7-alpine@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe
RECEIVER_IMAGE=python:3.13-alpine@sha256:758d04216452bb905dc25d2c34792b88c111eb4306b754a4cabb655293fca8a5

id=dbb-$$
net=$id-net
tmp=$(mktemp -d)
logs=$tmp/all.log
PG_PASSWORD=pg-secret-$RANDOM$RANDOM
MINIO_SECRET=minio-secret-$RANDOM$RANDOM
HC_TOKEN=hc-token-$RANDOM$RANDOM

cleanup() {
	docker rm -f "$id-pg" "$id-pg2" "$id-minio" "$id-hc" "$id-sched" "$id-sched2" "$id-sched3" "$id-sched4" "$id-redis" >/dev/null 2>&1 || true
	docker network rm "$net" >/dev/null 2>&1 || true
	rm -rf "$tmp" 2>/dev/null || { docker run --rm --user 0 -v "$tmp:/t" --entrypoint sh "$IMAGE" -c 'rm -rf /t/*' && rm -rf "$tmp"; } || true
}
# Keep the failing command's status: cleanup ends with || true.
on_exit() {
	local rc=$?
	cleanup
	exit "$rc"
}
trap on_exit EXIT

step() { printf '\n==> %s\n' "$*"; }
fail() {
	echo "FAIL: $*" >&2
	exit 1
}

s3env=(
	-e RCLONE_CONFIG_M_TYPE=s3
	-e RCLONE_CONFIG_M_PROVIDER=Minio
	-e RCLONE_CONFIG_M_ENDPOINT=http://minio:9000
	-e RCLONE_CONFIG_M_ACCESS_KEY_ID=itest
	-e "RCLONE_CONFIG_M_SECRET_ACCESS_KEY=$MINIO_SECRET"
)

# Runs the image on the test network with /tmp on a tmpfs, as required for staging; stdout and
# stderr also go to the log checked for secrets. dbb_disk runs without the tmpfs.
dbb() {
	docker run --rm --network "$net" --tmpfs /tmp:mode=1777 "${s3env[@]}" "$@" 2>&1 | tee -a "$logs"
	return "${PIPESTATUS[0]}"
}
dbb_disk() {
	docker run --rm --network "$net" "${s3env[@]}" "$@" 2>&1 | tee -a "$logs"
	return "${PIPESTATUS[0]}"
}

step "backup and restore regressions with fault injection"
tests_dir=$(cd "$(dirname "$0")" && pwd)
for regression in marker repair-budget marker-budget shared-budget latest spaces concurrent; do
	docker run --rm --tmpfs /tmp:mode=1777,exec -v "$tests_dir/regressions.sh:/regressions.sh:ro" \
		"$IMAGE" sh /regressions.sh "$regression"
done

step "start PostgreSQL 16 (two clusters), MinIO, Redis and the ping receiver"
for image in "$PG_IMAGE" "$MINIO_IMAGE" "$RECEIVER_IMAGE" "$REDIS_IMAGE"; do docker pull -q "$image" >/dev/null; done
docker network create "$net" >/dev/null
docker run -d --name "$id-pg" --network "$net" --network-alias pg \
	-e POSTGRES_USER=app -e "POSTGRES_PASSWORD=$PG_PASSWORD" -e POSTGRES_DB=app "$PG_IMAGE" >/dev/null
# The restore target has a different bootstrap role than the source.
docker run -d --name "$id-pg2" --network "$net" --network-alias pg2 \
	-e POSTGRES_USER=postgres -e "POSTGRES_PASSWORD=$PG_PASSWORD" "$PG_IMAGE" >/dev/null
docker run -d --name "$id-minio" --network "$net" --network-alias minio \
	-e MINIO_ROOT_USER=itest -e "MINIO_ROOT_PASSWORD=$MINIO_SECRET" "$MINIO_IMAGE" server /data >/dev/null
docker run -d --name "$id-redis" --network "$net" --network-alias redis "$REDIS_IMAGE" >/dev/null
# Records each request as "<method> <path> <body>" and answers 200.
docker run -d --name "$id-hc" --network "$net" --network-alias hc "$RECEIVER_IMAGE" python -c '
import http.server, time
class H(http.server.BaseHTTPRequestHandler):
    def record(self, method):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode() if n else ""
        with open("/tmp/requests", "a") as f:
            f.write(f"{method} {self.path} {body}\n")
        if self.path.startswith("/slow/"):
            time.sleep(3)
        if self.path.startswith("/redirect/"):
            self.send_response(302)
            self.send_header("Location", "/elsewhere")
            self.end_headers()
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"OK")
    def do_GET(self):
        self.record("GET")
    def do_POST(self):
        self.record("POST")
    def log_message(self, *args):
        pass
open("/tmp/requests", "a").close()
http.server.ThreadingHTTPServer(("", 8080), H).serve_forever()
' >/dev/null

for c in pg:app pg2:postgres; do
	for _ in $(seq 60); do
		docker exec "$id-${c%%:*}" pg_isready -U "${c#*:}" -h 127.0.0.1 >/dev/null 2>&1 && break
		sleep 1
	done
	docker exec "$id-${c%%:*}" pg_isready -U "${c#*:}" -h 127.0.0.1 >/dev/null || fail "$c did not start"
done

step "seed data: odd database names, roles, extension, row-level security"
docker exec -i "$id-pg" psql -v ON_ERROR_STOP=1 -q -U app -d app <<'SQL'
CREATE TABLE items (id serial PRIMARY KEY, name text NOT NULL);
INSERT INTO items (name) SELECT 'item ' || g FROM generate_series(1, 1234) g;
CREATE ROLE reviewer NOLOGIN;
CREATE ROLE bob LOGIN;
GRANT reviewer TO bob;
CREATE EXTENSION citext;
CREATE TABLE notes (id int, owner citext);
ALTER TABLE notes ENABLE ROW LEVEL SECURITY;
CREATE POLICY own ON notes FOR SELECT TO reviewer USING (owner = 'BOB');
GRANT SELECT ON notes TO reviewer;
INSERT INTO notes VALUES (1, 'bob'), (2, 'eve');
CREATE DATABASE second;
CREATE DATABASE "foo bar";
CREATE DATABASE "it's";
CREATE DATABASE "a=b";
SQL
docker exec "$id-pg" psql -q -U app -d second -c "CREATE TABLE t (v int); INSERT INTO t VALUES (42);"
docker exec "$id-pg" psql -q -U app -d "foo bar" -c "CREATE TABLE spaced (v int); INSERT INTO spaced VALUES (7);"

mkdir -p "$tmp/data/sub" "$tmp/local" "$tmp/restore" "$tmp/restore2" "$tmp/restore3" "$tmp/age"
echo "hello file" >"$tmp/data/sub/file.txt"
head -c 200000 /dev/urandom >"$tmp/data/blob.bin"
chmod -R a+rX "$tmp/data"
chmod 777 "$tmp/local" "$tmp/restore" "$tmp/restore2" "$tmp/restore3"
echo keep >"$tmp/restore3/existing.txt"

for _ in $(seq 60); do
	dbb "$IMAGE" rclone --log-level ERROR mkdir m:source >/dev/null 2>&1 && break
	sleep 1
done
dbb "$IMAGE" rclone --log-level ERROR mkdir m:backups
# Two source paths that a naive "replace / and : with _" would map to the same folder, and a source
# whose name looks like another source's metadata file.
dbb "$IMAGE" sh -c 'mkdir -p /tmp/o/img /tmp/o/a_b /tmp/o/a/b /tmp/o/foo /tmp/o/foo.lsjson &&
	head -c 50000 /dev/urandom >/tmp/o/img/a.png && echo note >/tmp/o/readme.txt &&
	echo one >/tmp/o/a_b/x.txt && echo two >/tmp/o/a/b/y.txt && echo three >/tmp/o/foo/z.txt &&
	echo four >/tmp/o/foo.lsjson/w.txt && rclone --log-level ERROR copy /tmp/o m:source'

step "generate age identities (test only; real identities stay offline)"
# A post-quantum hybrid identity (age1pq1... recipient, age >= 1.3.0) and a classic X25519 one;
# age refuses to mix the two kinds, so the local-directory backup below uses the X25519 one.
docker run --rm "$IMAGE" age-keygen -pq 2>/dev/null >"$tmp/age/identity"
docker run --rm "$IMAGE" age-keygen 2>/dev/null >"$tmp/age/identity-x25519"
chmod 644 "$tmp/age/identity" "$tmp/age/identity-x25519"
recipient=$(docker run --rm -i "$IMAGE" age-keygen -y <"$tmp/age/identity")
recipient2=$(docker run --rm -i "$IMAGE" age-keygen -y <"$tmp/age/identity-x25519")
[[ "$recipient" == age1pq1* ]] || fail "expected a post-quantum recipient"
[[ "$recipient2" == age1* && "$recipient2" != age1pq1* ]] || fail "expected an X25519 recipient"

common=(
	-e "AGE_RECIPIENTS=$recipient"
	-e PGHOST=pg -e PGUSER=app -e "PGPASSWORD=$PG_PASSWORD"
	-e BACKUP_PATHS=/data
	-e "BACKUP_S3_SOURCES=m:source m:source/a_b m:source/a/b m:source/foo m:source/foo.lsjson"
	-e BACKUP_ATTEMPTS=1
	-e "HC_PING_URL=http://hc:8080/hc/$HC_TOKEN"
	-e "ALERT_WEBHOOK_URL=http://hc:8080/alert/$HC_TOKEN"
	-v "$tmp/data:/data:ro"
)
s3target=(-e BACKUP_TARGET=m:backups -e BACKUP_PREFIX=itest)
requests() { docker exec "$id-hc" cat /tmp/requests; }
ls_tier() { dbb "$IMAGE" rclone --log-level ERROR lsf --files-only "m:backups/itest/$1/" || true; }
# Archives of one name in one tier (markers excluded).
period() { case "$1" in daily) echo '[0-9]{8}T[0-9]{6}Z' ;; weekly) echo '[0-9]{4}-W[0-9]{2}' ;; monthly) echo '[0-9]{4}-[0-9]{2}' ;; esac; }
archives() { ls_tier "$2" | { grep -E "^$1-$(period "$2")(\.r[0-9]+)?\.tar\.zst\.age$" || true; }; }
verified() { ls_tier "$2" | { grep -E "^$1-$(period "$2")(\.r[0-9]+)?\.tar\.zst\.age\.sha256$" || true; }; }
week=$(date -u +%G-W%V)

step "unverified objects already in the target"
# A corrupt weekly copy without a marker, and a newer-looking daily file without a marker.
printf 'garbage' | dbb -i "$IMAGE" rclone --log-level ERROR rcat "m:backups/itest/weekly/itest-$week.tar.zst.age"
printf 'garbage' | dbb -i "$IMAGE" rclone --log-level ERROR rcat "m:backups/itest/daily/itest-29991231T000000Z.tar.zst.age"

step "backup to S3 (MinIO)"
dbb -e BACKUP_NAME=itest "${common[@]}" "${s3target[@]}" "$IMAGE" backup
[ "$(verified itest daily | wc -l)" = 1 ] || fail "expected 1 verified daily archive"
ls_tier weekly | grep -Fx "itest-$week.r1.tar.zst.age.sha256" >/dev/null ||
	fail "the unverified weekly key must be left alone and a repair key used"
[ "$(verified itest monthly | wc -l)" = 1 ] || fail "expected 1 verified monthly archive"
requests | grep "^GET /hc/$HC_TOKEN/start?rid=" >/dev/null || fail "no start ping"
first_marker=$(verified itest daily)
first_sha=$(dbb "$IMAGE" rclone --log-level ERROR cat "m:backups/itest/daily/$first_marker" | awk '{print $1}')
requests | grep "^POST /hc/$HC_TOKEN?rid=[^ ]* ok name=itest .*sha256=$first_sha databases=6 " >/dev/null ||
	fail "the success ping did not contain the verified archive digest and database count"

step "second backup keeps the verified weekly and monthly copies"
sleep 1
dbb -e BACKUP_NAME=itest "${common[@]}" "${s3target[@]}" "$IMAGE" backup
[ "$(verified itest daily | wc -l)" = 2 ] || fail "expected 2 verified daily archives"
[ "$(verified itest weekly | wc -l)" = 1 ] || fail "weekly copy should be kept, not duplicated"
[ "$(verified itest monthly | wc -l)" = 1 ] || fail "monthly copy should be kept, not duplicated"

step "prune never touches another backup name or unverified files"
dbb -e BACKUP_NAME=itest-W "${common[@]}" "${s3target[@]}" -e PG_DATABASES=second -e BACKUP_PATHS= \
	-e BACKUP_S3_SOURCES= "$IMAGE" backup
sleep 1
dbb -e BACKUP_NAME=itest "${common[@]}" "${s3target[@]}" -e BACKUP_PRUNE=true -e KEEP_DAILY=1 "$IMAGE" backup
[ "$(verified itest daily | wc -l)" = 1 ] || fail "prune should leave 1 verified itest daily archive"
[ "$(archives itest-W daily | wc -l)" = 1 ] || fail "prune deleted another backup name"
ls_tier daily | grep -Fx itest-29991231T000000Z.tar.zst.age >/dev/null || fail "prune deleted an unverified file"

step "plaintext never reaches the target"
newest=$(verified itest daily | sort | tail -n 1)
newest=${newest%.sha256}
dbb "$IMAGE" rclone --log-level ERROR cat --head 64 "m:backups/itest/daily/$newest" |
	grep 'age-encryption.org/v1' >/dev/null || fail "archive is not an age file"

step "a retry reuses an existing marker instead of writing it again"
# One container, two capture attempts with the same archive: the first publishes the daily copy and
# then fails on weekly (every weekly key is taken by an object that does not verify); the second
# runs after those objects are gone. The daily marker must not be written again: under bucket locks
# it cannot be.
retry_out=$(dbb -e BACKUP_NAME=itest "${common[@]}" -e BACKUP_TARGET=m:backups -e BACKUP_PREFIX=retry \
	-e PG_DATABASES=second -e BACKUP_PATHS= -e BACKUP_S3_SOURCES= "$IMAGE" sh -c '
	r() { rclone --log-level ERROR "$@"; }
	T=m:backups/retry
	W=$(date -u +%G-W%V)
	mkdir -p /tmp/db-backup/state
	for k in "" .r1 .r2 .r3 .r4 .r5; do printf x | r rcat "$T/weekly/itest-$W$k.tar.zst.age"; done
	if sh /usr/local/lib/db-backup/capture.sh 2>/dev/null; then echo "first=ok"; else echo "first=failed"; fi
	m=$(r lsf --files-only "$T/daily/" | grep "\.sha256$")
	t1=$(r lsjson "$T/daily/$m" | sed -n "s/.*\"ModTime\":\"\([^\"]*\)\".*/\1/p")
	r delete "$T/weekly/"
	sleep 2
	if sh /usr/local/lib/db-backup/capture.sh 2>/dev/null; then echo "second=ok"; else echo "second=failed"; fi
	t2=$(r lsjson "$T/daily/$m" | sed -n "s/.*\"ModTime\":\"\([^\"]*\)\".*/\1/p")
	if [ -n "$t1" ] && [ "$t1" = "$t2" ]; then echo "marker=kept"; else echo "marker=rewritten"; fi
	echo "daily=$(r lsf --files-only "$T/daily/" | grep -c "\.tar\.zst\.age$")"')
for want in first=failed second=ok marker=kept daily=1; do
	[[ "$retry_out" == *"$want"* ]] || fail "retry: expected $want in: $retry_out"
done

step "restore latest skips an archive whose marker does not match"
# A newer daily archive whose marker names another digest, and an older valid copy.
printf 'garbage' | dbb -i "$IMAGE" rclone --log-level ERROR rcat m:backups/itest/daily/itest-29990102T000000Z.tar.zst.age
printf '%064d  x\n' 0 |
	dbb -i "$IMAGE" rclone --log-level ERROR rcat m:backups/itest/daily/itest-29990102T000000Z.tar.zst.age.sha256
dbb "$IMAGE" rclone --log-level ERROR copyto "m:backups/itest/daily/$newest" \
	m:backups/itest/daily/itest-29990101T000000Z.tar.zst.age
dbb "$IMAGE" rclone --log-level ERROR copyto "m:backups/itest/daily/$newest.sha256" \
	m:backups/itest/daily/itest-29990101T000000Z.tar.zst.age.sha256
# As the host user, so the restored files (modes 600/700) are readable by this script.
me=(--user "$(id -u):$(id -g)")
dbb "${me[@]}" -e BACKUP_NAME=itest "${s3target[@]}" \
	-v "$tmp/age/identity:/run/secrets/age-identity:ro" -v "$tmp/restore:/restore" "$IMAGE" restore latest
[ "$(ls -A "$tmp/restore")" = itest-29990101T000000Z ] || fail "latest should fall back to the valid archive, got: $(ls -A "$tmp/restore")"
R=$tmp/restore/itest-29990101T000000Z
# "foo bar", "it's" and "a=b" are stored under their hex names.
for f in app.dump second.dump postgres.dump globals.sql DATABASES '%666f6f20626172.dump' '%69742773.dump' \
	'%613d62.dump'; do
	[ -f "$R/postgres/$f" ] || fail "postgres/$f missing"
done
[ "$(grep -c . "$R/postgres/DATABASES")" = 6 ] || fail "expected 6 databases in the inventory"
grep -q "pg_dump_version: 16" "$R/MANIFEST" || fail "pg_dump 16 should dump a 16 server"
cmp "$tmp/data/sub/file.txt" "$R/files/data/sub/file.txt" || fail "file differs"
cmp "$tmp/data/blob.bin" "$R/files/data/blob.bin" || fail "blob differs"
[ -f "$R/s3/m%3Asource/objects/img/a.png" ] || fail "object missing"
[ "$(cat "$R/s3/m%3Asource%2Fa_b/objects/x.txt")" = one ] || fail "a_b source missing"
[ "$(cat "$R/s3/m%3Asource%2Fa%2Fb/objects/y.txt")" = two ] || fail "a/b source missing"
[ ! -e "$R/s3/m%3Asource%2Fa_b/objects/y.txt" ] || fail "S3 sources were merged"
[ "$(cat "$R/s3/m%3Asource%2Ffoo/objects/z.txt")" = three ] || fail "foo source missing"
[ "$(cat "$R/s3/m%3Asource%2Ffoo.lsjson/objects/w.txt")" = four ] || fail "foo.lsjson source missing"
[ -s "$R/s3/m%3Asource%2Ffoo/metadata.lsjson" ] || fail "object listing missing"

step "failed or repeated restores leave the destination alone; publishing is one rename"
if dbb "${me[@]}" "${s3target[@]}" -v "$tmp/age/identity:/run/secrets/age-identity:ro" -v "$tmp/restore2:/restore" \
	"$IMAGE" restore daily/itest-29991231T000000Z.tar.zst.age; then
	fail "an archive that does not decrypt must fail"
fi
[ -z "$(ls -A "$tmp/restore2")" ] || fail "a failed restore wrote into the destination"
# restore3 already holds a file: the archive lands next to it, and restoring it again is refused.
dbb "${me[@]}" -e BACKUP_NAME=itest "${s3target[@]}" -v "$tmp/age/identity:/run/secrets/age-identity:ro" \
	-v "$tmp/restore3:/restore" "$IMAGE" restore latest
if dbb "${me[@]}" -e BACKUP_NAME=itest "${s3target[@]}" -v "$tmp/age/identity:/run/secrets/age-identity:ro" \
	-v "$tmp/restore3:/restore" "$IMAGE" restore latest; then
	fail "restoring over an existing restore must be refused"
fi
[ "$(ls -A "$tmp/restore3" | sort | tr '\n' ' ')" = "existing.txt itest-29990101T000000Z " ] &&
	[ "$(cat "$tmp/restore3/existing.txt")" = keep ] || fail "the destination was changed: $(ls -A "$tmp/restore3")"
# A destination too small for the tree: the copy fails and nothing is published, not even MANIFEST.
small=$(dbb "${me[@]}" -e BACKUP_NAME=itest "${s3target[@]}" -v "$tmp/age/identity:/run/secrets/age-identity:ro" \
	--tmpfs /restore:size=64k,mode=1777 "$IMAGE" sh -c \
	'if db-backup restore latest /restore >/dev/null 2>&1; then echo rc=0; else echo rc=failed; fi; echo "left=$(ls -A /restore | wc -l)"')
[[ "$small" == *"rc=failed"* && "$small" == *"left=0"* ]] || fail "a failed publish left files behind: $small"
if dbb "${me[@]}" -e BACKUP_NAME=itest "${s3target[@]}" -v "$tmp/restore2:/restore" "$IMAGE" restore latest; then
	fail "restore must require an identity"
fi

step "pg-restore-all into a fresh cluster with a different bootstrap role"
pg2=("${me[@]}" -e PGHOST=pg2 -e PGUSER=postgres -e "PGPASSWORD=$PG_PASSWORD" -v "$R:/restore:ro")
docker exec "$id-pg2" psql -U postgres -d postgres -c 'CREATE ROLE bob NOLOGIN CONNECTION LIMIT 3' >/dev/null
dbb "${pg2[@]}" "$IMAGE" pg-restore-all /restore
docker exec "$id-pg2" psql -U postgres -d postgres -Atc \
	"SELECT rolcanlogin::text || ':' || rolconnlimit FROM pg_roles WHERE rolname = 'bob'" |
	grep -qx 'false:3' || fail "globals changed an existing role's attributes"
q() { dbb "${pg2[@]}" "$IMAGE" pg psql -X -A -t -v ON_ERROR_STOP=1 -d "$1" -c "$2" | tr -d '[:space:]'; }
[ "$(q app 'SELECT count(*) FROM items')" = 1234 ] || fail "items rows"
[ "$(q second 'SELECT v FROM t')" = 42 ] || fail "second rows"
[ "$(q 'foo bar' 'SELECT v FROM spaced')" = 7 ] || fail "database with a space"
[ "$(q postgres "SELECT count(*) FROM pg_database WHERE datname IN ('it''s', 'a=b')")" = 2 ] || fail "odd names"
[ "$(q app "SELECT pg_has_role('bob', 'reviewer', 'MEMBER')")" = t ] || fail "role membership"
[ "$(q app "SELECT count(*) FROM pg_extension WHERE extname = 'citext'")" = 1 ] || fail "extension"
[ "$(q app "SELECT tableowner FROM pg_tables WHERE tablename = 'items'")" = app ] || fail "table owner"
# Read as bob (role set at connection start): the policy shows only bob's row.
rls=$(dbb "${pg2[@]}" -e PGOPTIONS=-crole=bob "$IMAGE" pg psql -X -A -t -d app -c 'SELECT count(*) FROM notes' | tr -d '[:space:]')
[ "$rls" = 1 ] || fail "row-level security: $rls"
if dbb "${pg2[@]}" "$IMAGE" pg-restore-all /restore; then
	fail "pg-restore-all must refuse a cluster that already has databases"
fi

step "backup to a new local directory (with the budget check) and restore it with the X25519 identity"
dbb -e BACKUP_NAME=itest "${common[@]}" -e "AGE_RECIPIENTS=$recipient2" -e BACKUP_TARGET=/backups/new \
	-e BACKUP_BUCKET_MAX_BYTES=100000000 -v "$tmp/local:/backups" "$IMAGE" backup
f=$(dbb -v "$tmp/local:/backups:ro" "$IMAGE" ls /backups/new/daily | grep -v sha256)
# The archive directory belongs to the image user, so this restore runs as that user too.
dbb -v "$tmp/local:/backups:ro" -v "$tmp/age/identity-x25519:/run/secrets/age-identity:ro" -v "$tmp/restore2:/restore" \
	"$IMAGE" restore "/backups/new/daily/$f"
dbb -v "$tmp/data:/data:ro" -v "$tmp/restore2:/restore:ro" "$IMAGE" sh -c 'cmp /data/blob.bin /restore/*/files/data/blob.bin' ||
	fail "local restore differs"

step "the bucket budget counts only the copies still missing"
used=$(dbb "$IMAGE" rclone --log-level ERROR size --json m:backups | sed -n 's/.*"bytes":\([0-9]*\).*/\1/p')
size=$(requests | grep -o 'archive_bytes=[0-9]*' | tail -n 1 | cut -d= -f2)
# This week's and month's copies exist, so only a daily copy is due: room for 1.5 archives suffices
# (counting three copies would refuse it).
dbb -e BACKUP_NAME=itest "${common[@]}" "${s3target[@]}" -e "BACKUP_BUCKET_MAX_BYTES=$((used + size * 3 / 2))" \
	"$IMAGE" backup

step "dump-only role, independent table inventory, and optional Redis snapshot"
docker exec "$id-pg" psql -U app -d app -v ON_ERROR_STOP=1 -c \
	"CREATE ROLE backup_reader LOGIN BYPASSRLS PASSWORD '$PG_PASSWORD'; GRANT pg_read_all_data TO backup_reader;"
for _ in $(seq 30); do
	docker exec "$id-redis" redis-cli ping 2>/dev/null | grep -qx PONG && break
	sleep 0.2
done
docker exec "$id-redis" redis-cli set backup-test captured >/dev/null
role_env=(-e BACKUP_NAME=limited "${common[@]}" -e PG_GLOBALS=false -e PG_DATABASES=app
	-e PGUSER=unused_fixture_role -e PGPASSWORD=
	-e BACKUP_PGUSER=backup_reader -e "BACKUP_PGPASSWORD=$PG_PASSWORD"
	-e BACKUP_TARGET=m:backups -e BACKUP_PREFIX=limited -e BACKUP_PATHS= -e BACKUP_S3_SOURCES=)
cat >"$tmp/missing-table" <<'STUB'
#!/bin/sh
set -eu -o pipefail
/usr/libexec/postgresql18/pg_restore "$@" | awk '!/ TABLE DATA public items /'
STUB
chmod +x "$tmp/missing-table"
if missing=$(dbb "${role_env[@]}" \
	-v "$tmp/missing-table:/usr/libexec/postgresql16/pg_restore:ro" "$IMAGE" backup); then
	fail "missing table data passed the independent catalog check"
fi
[[ "$missing" == *"dump is missing table data"* ]] || fail "expected the catalog check to reject missing table data"
dbb "${role_env[@]}" -e BACKUP_REDIS_RDB=true "$IMAGE" backup
mkdir "$tmp/limited"
chmod 777 "$tmp/limited"
limited_marker=$(dbb "$IMAGE" rclone --log-level ERROR lsf --files-only m:backups/limited/daily/ | grep '\.sha256$')
limited_sha=$(dbb "$IMAGE" rclone --log-level ERROR cat "m:backups/limited/daily/$limited_marker" | awk '{print $1}')
restore_limited=("${me[@]}" "${role_env[@]}" -v "$tmp/age/identity:/run/secrets/age-identity:ro" -v "$tmp/limited:/restore")
if dbb "${restore_limited[@]}" -e "RESTORE_EXPECTED_SHA256=$(printf '%064d' 0)" "$IMAGE" restore latest; then
	fail "restore accepted a digest other than the trusted checksum"
fi
dbb "${restore_limited[@]}" -e "RESTORE_EXPECTED_SHA256=$limited_sha" "$IMAGE" restore latest
limited=$(find "$tmp/limited" -mindepth 1 -maxdepth 1 -type d)
[ -s "$limited/redis/dump.rdb" ] && [ ! -e "$limited/postgres/globals.sql" ] || fail "wrong limited archive contents"
lim_target=("${me[@]}" -e PGHOST=pg2 -e PGUSER=postgres -e "PGPASSWORD=$PG_PASSWORD" -v "$limited:/restore:ro")
dbb "${lim_target[@]}" "$IMAGE" pg-restore-db /restore app limited_readback
dbb "${lim_target[@]}" "$IMAGE" pg psql -At -d limited_readback -c 'SELECT count(*) FROM notes' |
	grep -qx '2' || fail "dump-only role lost rows behind RLS"
docker run --rm -v "$limited/redis:/data:ro" "$REDIS_IMAGE" sh -c \
	'redis-server --save "" --appendonly no --dir /data --daemonize yes || exit
	for i in $(seq 30); do redis-cli ping 2>/dev/null | grep -qx PONG && break; sleep 0.2; done
	redis-cli get backup-test' |
	grep -qx captured || fail "the restored RDB does not contain the marker"

step "swap keeps the previous database and refuses an active target"
docker exec "$id-pg2" psql -U postgres -d limited_readback -c 'CREATE TABLE after_snapshot (id int)' >/dev/null
docker exec -d "$id-pg2" psql -U postgres -d limited_readback -c 'SELECT pg_sleep(60)'
for _ in $(seq 30); do
	[ "$(docker exec "$id-pg2" psql -U postgres -d postgres -Atc \
		"SELECT count(*) FROM pg_stat_activity WHERE datname = 'limited_readback'")" -gt 0 ] && break
	sleep 0.2
done
if dbb "${lim_target[@]}" "$IMAGE" pg-restore-db /restore app limited_readback --swap; then
	fail "swap accepted an active target"
fi
docker exec "$id-pg2" psql -U postgres -d limited_readback -Atc "SELECT to_regclass('after_snapshot')" |
	grep -qx after_snapshot || fail "a failed swap changed the target"
docker exec "$id-pg2" psql -U postgres -d postgres -Atc \
	"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'limited_readback'" >/dev/null
dbb "${lim_target[@]}" "$IMAGE" pg-restore-db /restore app limited_readback --swap
old_db=$(docker exec "$id-pg2" psql -U postgres -d postgres -Atc \
	"SELECT datname FROM pg_database WHERE datname LIKE 'db_backup_before_%'")
docker exec "$id-pg2" psql -U postgres -d "$old_db" -Atc "SELECT to_regclass('after_snapshot')" |
	grep -qx after_snapshot || fail "successful swap lost the old database"
[[ -z $(docker exec "$id-pg2" psql -U postgres -d limited_readback -Atc "SELECT to_regclass('after_snapshot')") ]] ||
	fail "successful swap retained data written after the snapshot"

step "advisory lock rejects a backup in another container"
docker exec -d "$id-pg" psql -U app -d postgres -c \
	"SELECT pg_advisory_lock(hashtext('db-backup:limited'), hashtext('limited')); SELECT pg_sleep(60);"
for _ in $(seq 30); do
	[ "$(docker exec "$id-pg" psql -U app -d postgres -Atc \
		"SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND granted")" -gt 0 ] && break
	sleep 0.2
done
rc=0
dbb "${role_env[@]}" "$IMAGE" backup || rc=$?
[ "$rc" = 3 ] || fail "the cross-container advisory lock should refuse the run (exit $rc)"
docker exec "$id-pg" psql -U app -d postgres -Atc \
	"SELECT pg_terminate_backend(pid) FROM pg_locks WHERE locktype = 'advisory'" >/dev/null

step "the capped bucket lock covers another prefix using the same PostgreSQL database"
docker exec -d "$id-pg" psql -U app -d postgres -c \
	"SELECT pg_advisory_lock(hashtextextended('db-backup:budget:m:backups', 0)); SELECT pg_sleep(60);"
for _ in $(seq 30); do
	[ "$(docker exec "$id-pg" psql -U app -d postgres -Atc \
		"SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND granted")" -gt 0 ] && break
	sleep 0.2
done
rc=0
dbb "${role_env[@]}" -e BACKUP_PREFIX=another-prefix -e BACKUP_BUCKET_MAX_BYTES=100000000 "$IMAGE" backup || rc=$?
[ "$rc" = 3 ] || fail "the bucket lock should refuse the other prefix (exit $rc)"
docker exec "$id-pg" psql -U app -d postgres -Atc \
	"SELECT pg_terminate_backend(pid) FROM pg_locks WHERE locktype = 'advisory'" >/dev/null

step "whole-run watchdog also stops a long retry delay"
start=$(date +%s)
if dbb "${role_env[@]}" -e PG_DATABASES=missing_fixture_db -e BACKUP_ATTEMPTS=2 \
	-e BACKUP_RETRY_DELAY=60 -e BACKUP_MAX_RUNTIME=5 "$IMAGE" backup; then
	fail "a run beyond BACKUP_MAX_RUNTIME must fail"
fi
[ $(($(date +%s) - start)) -lt 40 ] || fail "the runtime watchdog did not stop the retry wait"
requests | grep "^POST /hc/$HC_TOKEN/fail?rid=[^ ]* stage=timeout$" >/dev/null ||
	fail "the runtime watchdog did not send a failure ping"

step "connection timeout bounds a non-PostgreSQL endpoint"
if bad_connection=$(dbb "${role_env[@]}" -e PGHOST=hc -e PGPORT=8080 -e PGCONNECT_TIMEOUT=2 "$IMAGE" backup); then
	fail "a stalled PostgreSQL connection succeeded"
fi
[[ "$bad_connection" == *"timeout expired"* ]] || fail "PGCONNECT_TIMEOUT did not stop the connection"

step "failure: fixed stage categories in the fail ping and the alert"
if dbb -e BACKUP_NAME=itest "${common[@]}" -e BACKUP_TARGET=m:missing-bucket/itest "$IMAGE" backup; then
	fail "backup to a missing bucket must fail"
fi
requests | grep "^POST /hc/$HC_TOKEN/fail?rid=[^ ]* stage=upload attempts=1" >/dev/null || fail "no fail ping with the stage"
requests | grep "^POST /alert/$HC_TOKEN {\"event\":\"backup_failed\",\"name\":\"itest\",\"stage\":\"upload\"" >/dev/null ||
	fail "no alert JSON"

step "guardrails: archive size, bucket budget, warnings"
if dbb -e BACKUP_NAME=itest "${common[@]}" "${s3target[@]}" -e BACKUP_MAX_BYTES=1000 "$IMAGE" backup; then
	fail "an archive above BACKUP_MAX_BYTES must fail"
fi
requests | grep "^POST /hc/$HC_TOKEN/fail?rid=[^ ]* stage=size " >/dev/null || fail "no size fail ping"
if dbb -e BACKUP_NAME=itest "${common[@]}" "${s3target[@]}" -e BACKUP_BUCKET_MAX_BYTES=1000 "$IMAGE" backup; then
	fail "a bucket above BACKUP_BUCKET_MAX_BYTES must fail"
fi
requests | grep "^POST /hc/$HC_TOKEN/fail?rid=[^ ]* stage=budget " >/dev/null || fail "no budget fail ping"
dbb -e BACKUP_NAME=itest "${common[@]}" "${s3target[@]}" -e BACKUP_WARN_BYTES=1000 -e BACKUP_BUCKET_WARN_BYTES=1000 \
	"$IMAGE" backup
requests | grep "^POST /alert/$HC_TOKEN {\"event\":\"backup_warning\",\"name\":\"itest\",\"stage\":\"size\"" >/dev/null ||
	fail "no size warning"
requests | grep "^POST /alert/$HC_TOKEN {\"event\":\"backup_warning\",\"name\":\"itest\",\"stage\":\"budget\"" >/dev/null ||
	fail "no budget warning"

step "attempt timeout stops a hung run"
docker exec -d "$id-pg" psql -U app -d app -c "BEGIN; LOCK TABLE items IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(60);"
sleep 2
start=$(date +%s)
if dbb -e BACKUP_NAME=itest "${common[@]}" "${s3target[@]}" -e PG_LOCK_TIMEOUT=120s -e BACKUP_ATTEMPT_TIMEOUT=5 \
	"$IMAGE" backup; then
	fail "a hung attempt must fail"
fi
[ $(($(date +%s) - start)) -lt 40 ] || fail "the timeout did not stop the attempt"
requests | grep "^POST /hc/$HC_TOKEN/fail?rid=[^ ]* stage=timeout " >/dev/null || fail "no timeout fail ping"
docker exec "$id-pg" psql -q -U app -d app -c \
	"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE query LIKE '%pg_sleep(60)%' AND pid <> pg_backend_pid()" >/dev/null

step "configuration errors are reported"
if dbb -e BACKUP_NAME=itest -e "HC_PING_URL=http://hc:8080/hc/$HC_TOKEN" "$IMAGE" backup; then
	fail "missing BACKUP_TARGET must fail"
fi
requests | grep "^POST /hc/$HC_TOKEN/fail stage=config" >/dev/null || fail "no config fail ping"
before=$(requests | grep -c "/fail stage=config" || true)
if dbb -e BACKUP_NAME=itest "${common[@]}" "${s3target[@]}" -e PGPASSWORD= -e PGPASSWORD_FILE=/nonexistent "$IMAGE" backup; then
	fail "an unreadable PGPASSWORD_FILE must fail"
fi
[ "$(requests | grep -c "/fail stage=config")" -gt "$before" ] || fail "unreadable _FILE not reported"
# An unreadable optional webhook file must not silence Healthchecks.
before=$(requests | grep -c "/fail stage=config" || true)
if dbb -e BACKUP_NAME=itest "${common[@]}" "${s3target[@]}" -e ALERT_WEBHOOK_URL= -e ALERT_WEBHOOK_URL_FILE=/nonexistent \
	"$IMAGE" backup; then
	fail "an unreadable ALERT_WEBHOOK_URL_FILE must fail"
fi
[ "$(requests | grep -c "/fail stage=config")" -gt "$before" ] || fail "an unreadable webhook file silenced Healthchecks"
if out=$(dbb_disk -e BACKUP_NAME=itest "${common[@]}" "${s3target[@]}" "$IMAGE" backup); then
	fail "staging outside a tmpfs must be refused"
fi
printf '%s' "$out" | grep 'is not on a tmpfs' >/dev/null || fail "no tmpfs error"

step "scheduler: catch-up after the slot, healthy, lock, stops on SIGTERM"
sched=(-d --network "$net" --tmpfs /tmp:mode=1777 "${s3env[@]}" -e BACKUP_NAME=itest "${common[@]}"
	-e BACKUP_TARGET=m:backups -e BACKUP_PREFIX=sched -e 'BACKUP_SCHEDULE=00:00,23:59')
docker run --name "$id-sched" "${sched[@]}" "$IMAGE" >/dev/null
for _ in $(seq 90); do
	docker logs "$id-sched" 2>&1 | grep 'next backup at' >/dev/null && break
	sleep 1
done
docker logs "$id-sched" >>"$logs" 2>&1
docker logs "$id-sched" 2>&1 | grep 'running now' >/dev/null || fail "missed slot not caught up"
docker logs "$id-sched" 2>&1 | grep 'backup itest succeeded' >/dev/null || fail "catch-up backup did not succeed"
docker exec "$id-sched" db-backup healthcheck || fail "healthcheck should pass"
# A manual run in the same container while another holds the lock is refused.
docker exec -d "$id-sched" sh -c 'exec 9>/tmp/db-backup/state/lock; flock 9; sleep 20'
sleep 1
rc=0
docker exec "$id-sched" db-backup backup >>"$logs" 2>&1 || rc=$?
[ "$rc" = 3 ] || fail "a second backup must be refused while the lock is held (exit $rc)"
start=$(date +%s)
docker stop -t 20 "$id-sched" >/dev/null
[ $(($(date +%s) - start)) -lt 15 ] || fail "scheduler ignored SIGTERM"
# Restarted later the same day: today's verified archive exists, so nothing runs.
docker run --name "$id-sched2" "${sched[@]}" "$IMAGE" >/dev/null
for _ in $(seq 30); do
	docker logs "$id-sched2" 2>&1 | grep 'next backup at' >/dev/null && break
	sleep 1
done
docker logs "$id-sched2" >>"$logs" 2>&1
! docker logs "$id-sched2" 2>&1 | grep 'running now' >/dev/null || fail "catch-up ran although today's backup exists"
docker rm -f "$id-sched2" >/dev/null
# A marker whose archive is gone does not count as today's backup.
orphan=$(dbb "$IMAGE" rclone --log-level ERROR lsf --files-only m:backups/sched/daily/ | grep '\.tar\.zst\.age$')
dbb "$IMAGE" rclone --log-level ERROR deletefile "m:backups/sched/daily/$orphan"
docker run --name "$id-sched3" "${sched[@]}" "$IMAGE" >/dev/null
for _ in $(seq 90); do
	docker logs "$id-sched3" 2>&1 | grep 'next backup at' >/dev/null && break
	sleep 1
done
docker logs "$id-sched3" >>"$logs" 2>&1
docker logs "$id-sched3" 2>&1 | grep 'running now' >/dev/null || fail "an orphan marker suppressed the catch-up"
docker rm -f "$id-sched3" >/dev/null

# A daily backup alone is not enough when retention tiers were only partially published.
monthly=$(dbb "$IMAGE" rclone --log-level ERROR lsf --files-only m:backups/sched/monthly/ | grep '\.tar\.zst\.age$')
printf invalid | dbb -i "$IMAGE" rclone --log-level ERROR rcat "m:backups/sched/monthly/$monthly.sha256"
docker run --name "$id-sched4" "${sched[@]}" "$IMAGE" >/dev/null
for _ in $(seq 90); do
	docker logs "$id-sched4" 2>&1 | grep 'next backup at' >/dev/null && break
	sleep 1
done
docker logs "$id-sched4" 2>&1 | grep 'running now' >/dev/null || fail "a corrupt monthly marker suppressed catch-up"
dbb "$IMAGE" rclone --log-level ERROR lsf --files-only m:backups/sched/monthly/ |
	grep -q '\.r1\.tar\.zst\.age\.sha256$' || fail "catch-up did not repair the monthly tier"
docker rm -f "$id-sched4" >/dev/null

step "only a 2xx response counts as delivered"
redirect=$(dbb "$IMAGE" sh -c '. /usr/local/lib/db-backup/common.sh
	if http_send http://hc:8080/redirect/x; then echo delivered; else echo refused; fi')
[[ "$redirect" == *refused* ]] || fail "a redirect was treated as delivered"

step "ping and webhook URLs never appear in process arguments"
# The receiver holds /slow/ requests for 3 s; meanwhile every process's argv is snapshotted to a file
# (grepping live would put the token into grep's own argv) and searched afterwards.
# shellcheck disable=SC2016 # the script expands inside the container
argv_check=$(dbb -e "HC_PING_URL=http://hc:8080/slow/$HC_TOKEN" -e "ALERT_WEBHOOK_URL=http://hc:8080/slow/alert-$HC_TOKEN" \
	-e BACKUP_NAME=itest "$IMAGE" sh -c '
	. /usr/local/lib/db-backup/common.sh
	hc_ping "" "body" &
	alert_failure test detail &
	sleep 1
	for f in /proc/[0-9]*/cmdline; do tr "\0" " " <"$f" 2>/dev/null; echo; done >/tmp/argv
	wait
	printf "curl=%s token=%s\n" "$(grep -c "^curl --config -" /tmp/argv)" "$(grep -cF "${HC_PING_URL##*/}" /tmp/argv)"')
[[ "$argv_check" == *"curl=2 token=0"* ]] || fail "expected two curl processes without the URL in argv, got: ${argv_check//$HC_TOKEN/<token>}"
requests | grep "^POST /slow/$HC_TOKEN body" >/dev/null || fail "slow ping not delivered"
requests | grep "^POST /slow/alert-$HC_TOKEN {\"event\":\"backup_failed\"" >/dev/null || fail "slow alert not delivered"

step "no secret in any log"
for s in "$PG_PASSWORD" "$MINIO_SECRET" "$HC_TOKEN" \
	"$(grep -v '^#' "$tmp/age/identity")" "$(grep -v '^#' "$tmp/age/identity-x25519")"; do
	if grep -qF "$s" "$logs"; then fail "a secret reached the logs"; fi
done

printf '\nintegration test passed\n'
