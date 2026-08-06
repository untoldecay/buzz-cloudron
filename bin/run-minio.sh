#!/bin/bash
set -eu
set -a; . /app/data/env; set +a
export MINIO_ROOT_USER="${BUZZ_S3_ACCESS_KEY}"
export MINIO_ROOT_PASSWORD="${BUZZ_S3_SECRET_KEY}"
# Console disabled: nothing should reach MinIO except the relay over loopback,
# and Cloudron only proxies the single httpPort anyway.
exec /usr/local/bin/minio server /app/data/minio --address 127.0.0.1:9000
