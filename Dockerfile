# Buzz relay packaged for Cloudron.
#
# The relay binaries are lifted from the official image rather than built from
# Rust source: a source build is ~9 minutes on a 2-vCPU box, and the published
# image is the same artifact the project ships. The official image is Debian
# bookworm (glibc 2.36) and Cloudron's base is Ubuntu 24.04 (glibc 2.39) —
# older-build-on-newer-host is forward compatible, and buzz-relay links only
# libc/libm/libgcc_s. Verified: both binaries start on cloudron/base.
#
# Pinned by digest, not :main, which moves daily.
FROM ghcr.io/block/buzz@sha256:142698498524e9baa212025d6be3610033100a3100af13f8dcaea100892644ee AS buzz

FROM cloudron/base:5.0.0@sha256:04fd70dbd8ad6149c19de39e35718e024417c3e01dc9c6637eaf4a41ec4e596c

# PostgreSQL 17 from PGDG. The base image ships the psql *client* only, and
# Cloudron's postgresql addon is 14.9 while Buzz targets and pins 17 everywhere.
RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates curl gnupg && \
    install -d /usr/share/postgresql-common/pgdg && \
    curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
        -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc && \
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] http://apt.postgresql.org/pub/repos/apt noble-pgdg main" \
        > /etc/apt/sources.list.d/pgdg.list && \
    apt-get update && \
    apt-get install -y --no-install-recommends postgresql-17 postgresql-client-17 && \
    rm -rf /var/lib/apt/lists/*

# MinIO server + client. Buzz has no filesystem storage backend — S3 is the only
# media/git-packfile store it supports, so MinIO is not optional.
ARG MINIO_RELEASE=RELEASE.2025-09-07T16-13-09Z
RUN curl -fsSL "https://dl.min.io/server/minio/release/linux-amd64/archive/minio.${MINIO_RELEASE}" \
        -o /usr/local/bin/minio && \
    curl -fsSL "https://dl.min.io/client/mc/release/linux-amd64/mc" \
        -o /usr/local/bin/mc && \
    chmod +x /usr/local/bin/minio /usr/local/bin/mc

RUN mkdir -p /app/code/bin

COPY --from=buzz /usr/local/bin/buzz-relay /app/code/bin/buzz-relay
COPY --from=buzz /usr/local/bin/buzz-admin /app/code/bin/buzz-admin

COPY bin/ /app/code/bin/
COPY supervisor.conf /app/code/supervisor.conf
COPY start.sh /app/code/start.sh

RUN chmod +x /app/code/start.sh /app/code/bin/*.sh /app/code/bin/buzz-relay /app/code/bin/buzz-admin

WORKDIR /app/code

CMD [ "/app/code/start.sh" ]
