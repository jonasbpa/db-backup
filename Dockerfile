# syntax=docker/dockerfile:1
# age >= 1.3.0 is needed for post-quantum (age1pq1...) recipients; Alpine 3.23 ships 1.2.1, so the
# official static release is used, verified against pinned checksums. Both stages share the same
# base; Dependabot updates the two FROM lines together.
FROM alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc AS age
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]
ARG TARGETARCH
ARG AGE_VERSION=v1.3.2
ARG AGE_SHA256_AMD64=cbe24006683f8eb669266162894b9a522a1af52f2665fbc63a4bb032ed26ac10
ARG AGE_SHA256_ARM64=6b8dc4333c53a5a57c9e5834e3a48f92605d7154014cd07269ff3327db5d37f4
WORKDIR /tmp/age
RUN case "$TARGETARCH" in \
		amd64) sum=$AGE_SHA256_AMD64 ;; \
		arm64) sum=$AGE_SHA256_ARM64 ;; \
		*) echo "unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
	esac \
	&& file="age-$AGE_VERSION-linux-$TARGETARCH.tar.gz" \
	&& wget -q -O "$file" "https://github.com/FiloSottile/age/releases/download/$AGE_VERSION/$file" \
	&& echo "$sum  $file" | sha256sum -c - \
	&& tar -xzf "$file" \
	&& install -m 755 age/age age/age-keygen /usr/local/bin/

FROM alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc

ARG VERSION=dev

# PostgreSQL clients for both supported server majors live side by side under
# /usr/libexec/postgresql<major>; the scripts pick the one that matches the server.
# curl sends the Healthchecks and webhook requests with the URL on stdin, never in argv.
# BusyBox provides sh, tar, setsid and flock.
RUN apk add --no-cache \
		curl \
		postgresql16-client \
		postgresql18-client \
		rclone \
		redis \
		zstd \
	&& addgroup -S -g 10001 backup \
	&& adduser -S -D -H -u 10001 -G backup -h /nonexistent backup \
	&& install -d -o backup -g backup -m 700 /tmp/db-backup /restore

COPY --from=age /usr/local/bin/age /usr/local/bin/age-keygen /usr/local/bin/
COPY --chmod=755 src/ /usr/local/lib/db-backup/
RUN ln -s /usr/local/lib/db-backup/entrypoint.sh /usr/local/bin/db-backup \
	&& age --version

ENV DB_BACKUP_VERSION=$VERSION \
	BACKUP_STAGING=/tmp/db-backup \
	RCLONE_CONFIG=/nonexistent/rclone.conf

USER backup
WORKDIR /tmp
HEALTHCHECK --interval=1m --timeout=10s --start-period=1m --retries=3 CMD ["db-backup", "healthcheck"]
ENTRYPOINT ["db-backup"]
CMD ["schedule"]
