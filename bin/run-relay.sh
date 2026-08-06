#!/bin/bash
set -eu

echo "[relay] waiting for postgres"
for _ in $(seq 1 90); do
    pg_isready -h 127.0.0.1 -p 5432 -U buzz -d buzz -q && break
    sleep 1
done
pg_isready -h 127.0.0.1 -p 5432 -U buzz -d buzz -q || {
    echo "[relay] postgres not ready after 90s" >&2; exit 1; }

echo "[relay] waiting for media bucket"
for _ in $(seq 1 90); do
    [[ -f /run/buzz/bucket-ready ]] && break
    sleep 1
done
[[ -f /run/buzz/bucket-ready ]] || { echo "[relay] bucket not ready after 90s" >&2; exit 1; }

set -a; . /run/buzz/relay.env; set +a
echo "[relay] starting buzz-relay for ${BUZZ_DOMAIN}"
exec /app/code/bin/buzz-relay
