#!/bin/bash
set -eu
# Cloudron `backupCommand`. /app/pgdata is a persistentDir — persisted across
# updates but deliberately excluded from the filesystem backup, because a tar
# of a live PGDATA restores like a crash. This dumps logical SQL into
# /app/data instead, which *is* backed up, and start.sh restores from it when
# it finds an empty cluster.
set -a; . /app/data/env; set +a
OUT=/app/data/postgres-dump.sql.gz
TMP="${OUT}.tmp"

echo "[backup] dumping buzz database"
PGPASSWORD="${POSTGRES_PASSWORD}" /usr/lib/postgresql/17/bin/pg_dump \
    -h 127.0.0.1 -p 5432 -U buzz -d buzz --no-owner --no-privileges \
    | gzip -c > "${TMP}"
mv -f "${TMP}" "${OUT}"
echo "[backup] wrote ${OUT} ($(du -h "${OUT}" | cut -f1))"
