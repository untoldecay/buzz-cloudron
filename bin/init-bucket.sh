#!/bin/bash
set -eu
set -a; . /app/data/env; set +a
BUCKET="${BUZZ_S3_BUCKET:-buzz-media}"
export MC_CONFIG_DIR=/run/buzz/mc

echo "[init-bucket] waiting for MinIO"
for _ in $(seq 1 60); do
    curl -fsS http://127.0.0.1:9000/minio/health/live >/dev/null 2>&1 && break
    sleep 1
done
curl -fsS http://127.0.0.1:9000/minio/health/live >/dev/null 2>&1 || {
    echo "[init-bucket] MinIO did not become live in 60s" >&2; exit 1; }

mc alias set local http://127.0.0.1:9000 "${BUZZ_S3_ACCESS_KEY}" "${BUZZ_S3_SECRET_KEY}" >/dev/null
mc mb --ignore-existing "local/${BUCKET}" >/dev/null
# Media is served through the relay, which signs its own URLs; the bucket must
# never be anonymously readable.
mc anonymous set none "local/${BUCKET}" >/dev/null

touch /run/buzz/bucket-ready
echo "[init-bucket] bucket '${BUCKET}' ready"
