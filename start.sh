#!/bin/bash
set -eu

# Cloudron entrypoint. Does all one-time and per-boot setup, then hands the
# container to supervisord, which owns postgres, minio and the relay.
#
# Runs as root; every long-lived process drops to `cloudron` via supervisor's
# `user=` directive.

log() { echo "[buzz-cloudron] $*"; }
die() { echo "[buzz-cloudron] FATAL: $*" >&2; exit 1; }

PGDATA=/app/pgdata
PGBIN=/usr/lib/postgresql/17/bin
DATA=/app/data
SECRETS="${DATA}/env"
DUMP="${DATA}/postgres-dump.sql.gz"

mkdir -p "${DATA}/minio" "${DATA}/git" "${PGDATA}" /run/buzz
rm -f /run/buzz/bucket-ready
# Chowned here, not later: postgres opens its unix socket in /run/buzz during
# the bootstrap below, long before the end-of-script ownership pass.
chown cloudron:cloudron /run/buzz

# ---------------------------------------------------------------- domain ----
# One relay is one community, and the community is keyed to this hostname.
# Getting it wrong doesn't error — it silently creates a different community.
APP_DOMAIN="${CLOUDRON_APP_DOMAIN:-}"
if [[ -z "${APP_DOMAIN}" && -n "${CLOUDRON_APP_ORIGIN:-}" ]]; then
    APP_DOMAIN="${CLOUDRON_APP_ORIGIN#*://}"
fi
[[ -n "${APP_DOMAIN}" ]] || die "neither CLOUDRON_APP_DOMAIN nor CLOUDRON_APP_ORIGIN is set; cannot determine the relay domain"
log "relay domain: ${APP_DOMAIN}"

# ----------------------------------------------------------------- owner ----
# A closed relay with no owner admits nobody, so refuse to start rather than
# come up in a state where every connection is rejected for a non-obvious reason.
if [[ -z "${RELAY_OWNER_PUBKEY:-}" ]]; then
    die "RELAY_OWNER_PUBKEY is not set.
  Set it and restart:
    cloudron env set -a <app> RELAY_OWNER_PUBKEY=<64-char hex pubkey>
  It is your own Buzz pubkey in hex (not npub), from your client's profile."
fi
if ! [[ "${RELAY_OWNER_PUBKEY}" =~ ^[0-9a-fA-F]{64}$ ]]; then
    die "RELAY_OWNER_PUBKEY must be 64 hex characters (got ${#RELAY_OWNER_PUBKEY}). An npub must be converted to hex first."
fi

# --------------------------------------------------------------- secrets ----
# Generated once and kept in /app/data so they survive restart, update and
# restore. BUZZ_RELAY_PRIVATE_KEY in particular is the relay's permanent
# identity — regenerating it would orphan the community.
if [[ ! -f "${SECRETS}" ]]; then
    log "first run: generating relay secrets into ${SECRETS}"
    umask 077
    cat > "${SECRETS}" <<EOF
BUZZ_RELAY_PRIVATE_KEY=$(openssl rand -hex 32)
BUZZ_GIT_HOOK_HMAC_SECRET=$(openssl rand -hex 32)
POSTGRES_PASSWORD=$(openssl rand -hex 24)
BUZZ_S3_ACCESS_KEY=buzz$(openssl rand -hex 8)
BUZZ_S3_SECRET_KEY=$(openssl rand -hex 24)
EOF
    umask 022
fi
chmod 600 "${SECRETS}"
# shellcheck disable=SC1090
set -a; . "${SECRETS}"; set +a

# -------------------------------------------------------------- postgres ----
chown -R cloudron:cloudron "${PGDATA}" "${DATA}"
chmod 700 "${PGDATA}"

# Re-asserted on every boot rather than only at initdb: a restored or
# older-package cluster must still get these, and `unix_socket_directories` in
# particular is not optional. Postgres defaults it to /var/run/postgresql,
# which the unprivileged `cloudron` user cannot write — the server starts,
# binds the TCP port, then dies on "could not create lock file ... Permission
# denied". /run is tmpfs, recreated each boot, and chowned above.
pg_conf_set() {
    local key="$1" val="$2"
    [[ -f "${PGDATA}/postgresql.conf" ]] || return 0
    sed -i "/^${key} = /d" "${PGDATA}/postgresql.conf"
    echo "${key} = ${val}" >> "${PGDATA}/postgresql.conf"
}

if [[ ! -s "${PGDATA}/PG_VERSION" ]]; then
    log "initialising PostgreSQL 17 cluster at ${PGDATA}"
    gosu cloudron:cloudron "${PGBIN}/initdb" -D "${PGDATA}" -E UTF8 --locale=C.UTF-8 >/dev/null

    grep -q '^host all all 127.0.0.1/32 scram-sha-256' "${PGDATA}/pg_hba.conf" || \
        echo "host all all 127.0.0.1/32 scram-sha-256" >> "${PGDATA}/pg_hba.conf"
    pg_conf_set listen_addresses "'127.0.0.1'"
    pg_conf_set port "5432"
    pg_conf_set unix_socket_directories "'/run/buzz'"

    log "starting postgres temporarily for bootstrap"
    gosu cloudron:cloudron "${PGBIN}/pg_ctl" -D "${PGDATA}" -w -t 60 start >/dev/null

    gosu cloudron:cloudron "${PGBIN}/psql" -h 127.0.0.1 -d postgres -v ON_ERROR_STOP=1 <<SQL >/dev/null
CREATE ROLE buzz LOGIN PASSWORD '${POSTGRES_PASSWORD}';
CREATE DATABASE buzz OWNER buzz;
SQL

    # A restore hands back /app/data (with the dump) but an empty persistentDir,
    # so this is the path a Cloudron restore actually takes.
    if [[ -f "${DUMP}" ]]; then
        log "restoring from backup dump ${DUMP}"
        # Restore AS the `buzz` role, not as the bootstrap superuser. The dump is
        # taken with --no-owner, so every object ends up owned by whoever replays
        # it; replaying as the superuser leaves the relay (which connects as
        # `buzz`) with "permission denied for table _sqlx_migrations" and a
        # migration failure loop on a database whose tables are all present.
        gunzip -c "${DUMP}" | PGPASSWORD="${POSTGRES_PASSWORD}" gosu cloudron:cloudron \
            "${PGBIN}/psql" -h 127.0.0.1 -U buzz -d buzz -v ON_ERROR_STOP=1 >/dev/null
        log "restore complete"
    fi

    gosu cloudron:cloudron "${PGBIN}/pg_ctl" -D "${PGDATA}" -w -t 60 -m fast stop >/dev/null
    log "postgres bootstrap done"
else
    log "existing PostgreSQL cluster found"
    pg_conf_set listen_addresses "'127.0.0.1'"
    pg_conf_set port "5432"
    pg_conf_set unix_socket_directories "'/run/buzz'"
    # The password lives in /app/data and the cluster in a persistentDir; a
    # restore can pair a new secrets file with an old cluster, so re-assert it.
    gosu cloudron:cloudron "${PGBIN}/pg_ctl" -D "${PGDATA}" -w -t 60 start >/dev/null 2>&1 || true
    gosu cloudron:cloudron "${PGBIN}/psql" -h 127.0.0.1 -d postgres -v ON_ERROR_STOP=1 \
        -c "ALTER ROLE buzz PASSWORD '${POSTGRES_PASSWORD}';" >/dev/null 2>&1 || \
        log "warning: could not re-assert the buzz role password"
    gosu cloudron:cloudron "${PGBIN}/pg_ctl" -D "${PGDATA}" -w -t 60 -m fast stop >/dev/null 2>&1 || true
fi

# ----------------------------------------------------------- relay config ----
# Written to /run (tmpfs, not backed up) because it is derived on every boot.
{
    echo "BUZZ_BIND_ADDR=0.0.0.0:3000"
    echo "BUZZ_HEALTH_PORT=8080"
    echo "BUZZ_METRICS_PORT=9102"
    echo "DATABASE_URL=postgres://buzz:${POSTGRES_PASSWORD}@127.0.0.1:5432/buzz"
    echo "REDIS_URL=${CLOUDRON_REDIS_URL:-}"
    echo "BUZZ_S3_ENDPOINT=http://127.0.0.1:9000"
    echo "BUZZ_S3_ACCESS_KEY=${BUZZ_S3_ACCESS_KEY}"
    echo "BUZZ_S3_SECRET_KEY=${BUZZ_S3_SECRET_KEY}"
    echo "BUZZ_S3_BUCKET=${BUZZ_S3_BUCKET:-buzz-media}"
    echo "BUZZ_GIT_REPO_PATH=${DATA}/git"
    echo "BUZZ_AUTO_MIGRATE=true"
    echo "BUZZ_DOMAIN=${APP_DOMAIN}"
    echo "RELAY_URL=wss://${APP_DOMAIN}"
    echo "BUZZ_MEDIA_BASE_URL=https://${APP_DOMAIN}/media"
    echo "BUZZ_MEDIA_SERVER_DOMAIN=${APP_DOMAIN}"
    echo "BUZZ_CORS_ORIGINS=https://${APP_DOMAIN}"
    echo "BUZZ_REQUIRE_AUTH_TOKEN=true"
    echo "BUZZ_REQUIRE_RELAY_MEMBERSHIP=true"
    echo "BUZZ_ALLOW_NIP_OA_AUTH=true"
    echo "RELAY_OWNER_PUBKEY=${RELAY_OWNER_PUBKEY}"
    echo "BUZZ_RELAY_PRIVATE_KEY=${BUZZ_RELAY_PRIVATE_KEY}"
    echo "BUZZ_GIT_HOOK_HMAC_SECRET=${BUZZ_GIT_HOOK_HMAC_SECRET}"
    echo "RUST_LOG=${RUST_LOG:-buzz_relay=info,buzz_db=info,buzz_auth=info,buzz_pubsub=info}"
} > /run/buzz/relay.env
chmod 600 /run/buzz/relay.env
chown cloudron:cloudron /run/buzz/relay.env

[[ -n "${CLOUDRON_REDIS_URL:-}" ]] || log "warning: CLOUDRON_REDIS_URL is empty — is the redis addon declared?"

chown -R cloudron:cloudron "${DATA}" /run/buzz

log "handing off to supervisord"
# exec so supervisord is PID 1 and receives SIGTERM directly. It forwards
# stop signals to children per-program (see stopsignal in supervisor.conf).
exec /usr/bin/supervisord --configuration /app/code/supervisor.conf --nodaemon
