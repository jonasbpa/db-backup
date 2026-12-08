#!/usr/bin/env bash
# End-to-end test against throwaway containers: PostgreSQL 16, MinIO (source bucket and backup
# target) and a small HTTP receiver standing in for Healthchecks.io and the alert webhook.
#
#   IMAGE=db-backup:test tests/integration.sh
#
# Covers: backup to S3 and to a local directory, weekly/monthly period copies, prune, restore with a
# run-time identity, pg_restore into a fresh server, file and object round trips, the scheduler and
# its healthcheck, failure pings and alerts, and that no credential reaches the logs.
set -Eeuo pipefail

IMAGE=${IMAGE:-db-backup:test}
PG_IMAGE=postgres:16-alpine@sha256:a0aa83bb6b608d6d3471e79745b6be0fd25f09d1ae6a2ad87bb4b0074816ffbf
MINIO_IMAGE=pgsty/minio:RELEASE.2026-08-04T00-00-00Z@sha256:b6bfe7239bfc83fb90d31612d9704d86039dd714f7904b3f1ad68f211e602372
RECEIVER_IMAGE=python:3.13-alpine@sha256:758d04216452bb905dc25d2c34792b88c111eb4306b754a4cabb655293fca8a5

id=dbb-$$
net=$id-net
tmp=$(mktemp -d)
logs=$tmp/all.log
PG_PASSWORD=pg-secret-$RANDOM$RANDOM
MINIO_SECRET=minio-secret-$RANDOM$RANDOM
HC_TOKEN=hc-token-$RANDOM$RANDOM

cleanup() {
	docker rm -f "$id-pg" "$id-pg2" "$id-minio" "$id-hc" "$id-sched" >/dev/null 2>&1 || true
	docker network rm "$net" >/dev/null 2>&1 || true
	rm -rf "$tmp" 2>/dev/null || { docker run --rm --user 0 -v "$tmp:/t" --entrypoint sh "$IMAGE" -c 'rm -rf /t/*' && rm -rf "$tmp"; } || true
}
trap cleanup EXIT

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

# Runs the image on the test network; stdout and stderr also go to the log checked for secrets.
dbb() {
	docker run --rm --network "$net" "${s3env[@]}" "$@" 2>&1 | tee -a "$logs"
	return "${PIPESTATUS[0]}"
}

step "start PostgreSQL 16, MinIO and the ping receiver"
for image in "$PG_IMAGE" "$MINIO_IMAGE" "$RECEIVER_IMAGE"; do docker pull -q "$image" >/dev/null; done
docker network create "$net" >/dev/null
docker run -d --name "$id-pg" --network "$net" --network-alias pg \
	-e POSTGRES_USER=app -e "POSTGRES_PASSWORD=$PG_PASSWORD" -e POSTGRES_DB=app "$PG_IMAGE" >/dev/null
docker run -d --name "$id-pg2" --network "$net" --network-alias pg2 \
	-e POSTGRES_USER=app -e "POSTGRES_PASSWORD=$PG_PASSWORD" -e POSTGRES_DB=postgres "$PG_IMAGE" >/dev/null
docker run -d --name "$id-minio" --network "$net" --network-alias minio \
	-e MINIO_ROOT_USER=itest -e "MINIO_ROOT_PASSWORD=$MINIO_SECRET" "$MINIO_IMAGE" server /data >/dev/null
# Records each request as "<method> <path> <body>" and answers 200.
docker run -d --name "$id-hc" --network "$net" --network-alias hc "$RECEIVER_IMAGE" python -c '
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def record(self, method):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode() if n else ""
        with open("/tmp/requests", "a") as f:
            f.write(f"{method} {self.path} {body}\n")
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

for c in pg pg2; do
	for _ in $(seq 60); do
		docker exec "$id-$c" pg_isready -U app -h 127.0.0.1 >/dev/null 2>&1 && break
		sleep 1
	done
done
docker exec "$id-pg" pg_isready -U app -h 127.0.0.1 >/dev/null || fail "postgres did not start"
docker exec "$id-pg2" pg_isready -U app -h 127.0.0.1 >/dev/null || fail "postgres 2 did not start"

step "seed data"
docker exec -i "$id-pg" psql -v ON_ERROR_STOP=1 -q -U app -d app <<'SQL'
CREATE TABLE items (id serial PRIMARY KEY, name text NOT NULL);
INSERT INTO items (name) SELECT 'item ' || g FROM generate_series(1, 1234) g;
CREATE DATABASE second;
SQL
docker exec "$id-pg" psql -q -U app -d second -c "CREATE TABLE t (v int); INSERT INTO t VALUES (42);"

mkdir -p "$tmp/data/sub" "$tmp/local" "$tmp/restore" "$tmp/restore2" "$tmp/age"
echo "hello file" >"$tmp/data/sub/file.txt"
head -c 200000 /dev/urandom >"$tmp/data/blob.bin"
chmod -R a+rX "$tmp/data"
chmod 777 "$tmp/local" "$tmp/restore" "$tmp/restore2"

for _ in $(seq 60); do
	dbb "$IMAGE" rclone --log-level ERROR mkdir m:source >/dev/null 2>&1 && break
	sleep 1
done
dbb "$IMAGE" rclone --log-level ERROR mkdir m:backups
dbb "$IMAGE" sh -c 'mkdir -p /tmp/o/img && head -c 50000 /dev/urandom >/tmp/o/img/a.png && echo note >/tmp/o/readme.txt &&
	rclone --log-level ERROR copy /tmp/o m:source'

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
	-e BACKUP_NAME=itest
	-e "AGE_RECIPIENTS=$recipient"
	-e PGHOST=pg -e PGUSER=app -e "PGPASSWORD=$PG_PASSWORD"
	-e BACKUP_PATHS=/data
	-e BACKUP_S3_SOURCES=m:source
	-e BACKUP_ATTEMPTS=1
	-e "HC_PING_URL=http://hc:8080/hc/$HC_TOKEN"
	-e "ALERT_WEBHOOK_URL=http://hc:8080/alert/$HC_TOKEN"
	-v "$tmp/data:/data:ro"
)
requests() { docker exec "$id-hc" cat /tmp/requests; }
count() { dbb "$IMAGE" rclone --log-level ERROR lsf --files-only "$1" | grep -c . || true; }

step "backup to S3 (MinIO)"
dbb "${common[@]}" -e BACKUP_TARGET=m:backups -e BACKUP_PREFIX=itest "$IMAGE" backup
[ "$(count m:backups/itest/daily/)" = 1 ] || fail "expected 1 daily archive"
[ "$(count m:backups/itest/weekly/)" = 1 ] || fail "expected 1 weekly archive"
[ "$(count m:backups/itest/monthly/)" = 1 ] || fail "expected 1 monthly archive"
requests | grep -q "^GET /hc/$HC_TOKEN/start?rid=" || fail "no start ping"
requests | grep -q "^POST /hc/$HC_TOKEN?rid=[^ ]* ok name=itest" || fail "no success ping"

step "second backup: new daily, weekly and monthly kept, then prune to one daily"
sleep 1
dbb "${common[@]}" -e BACKUP_TARGET=m:backups -e BACKUP_PREFIX=itest "$IMAGE" backup
[ "$(count m:backups/itest/daily/)" = 2 ] || fail "expected 2 daily archives"
[ "$(count m:backups/itest/weekly/)" = 1 ] || fail "weekly copy should be kept, not duplicated"
sleep 1
dbb "${common[@]}" -e BACKUP_TARGET=m:backups -e BACKUP_PREFIX=itest -e BACKUP_PRUNE=true -e KEEP_DAILY=1 "$IMAGE" backup
[ "$(count m:backups/itest/daily/)" = 1 ] || fail "prune should leave 1 daily archive"

step "plaintext never reaches the target"
dbb "$IMAGE" rclone --log-level ERROR cat --head 64 m:backups/itest/daily/ | grep 'age-encryption.org/v1' >/dev/null ||
	fail "archive is not an age file"

step "restore latest from S3 with the post-quantum identity"
# As the host user, so the restored files (modes 600/700) are readable by this script.
me=(--user "$(id -u):$(id -g)")
dbb "${me[@]}" -e BACKUP_NAME=itest -e BACKUP_TARGET=m:backups -e BACKUP_PREFIX=itest \
	-v "$tmp/age/identity:/run/secrets/age-identity:ro" -v "$tmp/restore:/restore" "$IMAGE" restore latest
[ -f "$tmp/restore/postgres/app.dump" ] || fail "app dump missing"
[ -f "$tmp/restore/postgres/second.dump" ] || fail "second dump missing"
[ -f "$tmp/restore/postgres/globals.sql" ] || fail "globals missing"
grep -q "postgres_server_major: 16" "$tmp/restore/MANIFEST" || fail "manifest lacks the server version"
grep -q "pg_dump_version: 16" "$tmp/restore/MANIFEST" || fail "pg_dump 16 should dump a 16 server"
cmp "$tmp/data/sub/file.txt" "$tmp/restore/files/data/sub/file.txt" || fail "file differs"
cmp "$tmp/data/blob.bin" "$tmp/restore/files/data/blob.bin" || fail "blob differs"
[ -f "$tmp/restore/s3/m_source/img/a.png" ] || fail "object missing"
[ -s "$tmp/restore/s3/m_source.lsjson" ] || fail "object listing missing"

step "restore without an identity fails"
if dbb "${me[@]}" -e BACKUP_TARGET=m:backups -e BACKUP_PREFIX=itest -v "$tmp/restore2:/restore" "$IMAGE" restore latest; then
	fail "restore must require an identity"
fi

step "load the dumps into a fresh PostgreSQL 16"
pg2=("${me[@]}" -e PGHOST=pg2 -e PGUSER=app -e "PGPASSWORD=$PG_PASSWORD" -e PGDATABASE=postgres -v "$tmp/restore:/restore:ro")
dbb "${pg2[@]}" "$IMAGE" pg pg_restore --create --exit-on-error -d postgres /restore/postgres/app.dump
dbb "${pg2[@]}" "$IMAGE" pg pg_restore --create --exit-on-error -d postgres /restore/postgres/second.dump
n=$(dbb "${pg2[@]}" "$IMAGE" pg psql -X -A -t -d app -c 'SELECT count(*) FROM items' | tr -d '[:space:]')
[ "$n" = 1234 ] || fail "expected 1234 rows, got $n"
v=$(dbb "${pg2[@]}" "$IMAGE" pg psql -X -A -t -d second -c 'SELECT v FROM t' | tr -d '[:space:]')
[ "$v" = 42 ] || fail "expected 42, got $v"

step "backup to a local directory and restore from it with the X25519 identity"
dbb "${common[@]}" -e "AGE_RECIPIENTS=$recipient2" -e BACKUP_TARGET=/backups -v "$tmp/local:/backups" "$IMAGE" backup
f=$(dbb -v "$tmp/local:/backups:ro" "$IMAGE" ls /backups/daily)
# The archive directory belongs to the image user, so this restore runs as that user too.
dbb -v "$tmp/local:/backups:ro" -v "$tmp/age/identity-x25519:/run/secrets/age-identity:ro" -v "$tmp/restore2:/restore" \
	"$IMAGE" restore "/backups/daily/$f"
dbb -v "$tmp/data:/data:ro" -v "$tmp/restore2:/restore:ro" "$IMAGE" cmp /data/blob.bin /restore/files/data/blob.bin ||
	fail "local restore differs"

step "failure: pings fail and posts the alert"
if dbb "${common[@]}" -e BACKUP_TARGET=m:missing-bucket/itest "$IMAGE" backup; then
	fail "backup to a missing bucket must fail"
fi
requests | grep -q "^GET /hc/$HC_TOKEN/start?rid=" || fail "no start ping"
requests | grep -q "^POST /hc/$HC_TOKEN/fail?rid=[^ ]* stage=upload:daily attempts=1" || fail "no fail ping with the stage"
requests | grep -q "^POST /alert/$HC_TOKEN {\"event\":\"backup_failed\",\"name\":\"itest\",\"stage\":\"upload:daily\"" ||
	fail "no alert JSON"

step "invalid configuration is reported"
if dbb -e BACKUP_NAME=itest -e "HC_PING_URL=http://hc:8080/hc/$HC_TOKEN" "$IMAGE" backup; then
	fail "missing BACKUP_TARGET must fail"
fi
requests | grep -q "^POST /hc/$HC_TOKEN/fail stage=config" || fail "no config fail ping"

step "scheduler: run on start, healthy, stops on SIGTERM"
docker run -d --name "$id-sched" --network "$net" "${s3env[@]}" "${common[@]}" \
	-e BACKUP_TARGET=m:backups/sched -e BACKUP_RUN_ON_START=true -e BACKUP_SCHEDULE=23:59 "$IMAGE" >/dev/null
for _ in $(seq 90); do
	docker logs "$id-sched" 2>&1 | grep -q 'next backup at' && break
	sleep 1
done
docker logs "$id-sched" >>"$logs" 2>&1
docker logs "$id-sched" 2>&1 | grep -q 'backup itest succeeded' || fail "scheduled backup did not succeed"
docker exec "$id-sched" db-backup healthcheck || fail "healthcheck should pass"
start=$(date +%s)
docker stop -t 20 "$id-sched" >/dev/null
[ $(($(date +%s) - start)) -lt 15 ] || fail "scheduler ignored SIGTERM"

step "no secret in any log"
for s in "$PG_PASSWORD" "$MINIO_SECRET" "$HC_TOKEN" \
	"$(grep -v '^#' "$tmp/age/identity")" "$(grep -v '^#' "$tmp/age/identity-x25519")"; do
	if grep -qF "$s" "$logs"; then fail "a secret reached the logs"; fi
done

printf '\nintegration test passed\n'
