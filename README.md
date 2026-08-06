# Buzz Relay — Cloudron package

Packages a [Buzz](https://github.com/block/buzz) relay as a single Cloudron app:
relay + PostgreSQL 17 + MinIO under supervisord, with Redis from the Cloudron
addon. Cloudron provides TLS, DNS, backups, restore and monitoring.

## Before you install: set the app id

`CloudronManifest.json` ships a placeholder id:

```json
"id": "com.example.buzzrelay",
"author": "Buzz Cloudron Package"
```

Change both to your own reverse-DNS identifier before installing — e.g.
`com.yourdomain.buzzrelay`. Do it **first**: Cloudron keys an installed app to
its id, so changing it afterwards makes a later install a *different* app rather
than an update to the existing one.

## Install

```bash
cloudron install -l buzz --env RELAY_OWNER_PUBKEY=<your 64-char hex pubkey>
```

`RELAY_OWNER_PUBKEY` is your own Buzz pubkey in **hex, not npub**. The app
refuses to start without it — a closed relay with no owner admits nobody, and
failing loudly beats coming up in a state where every connection is rejected for
a non-obvious reason.

To set it later:

```bash
cloudron env set -a <app> RELAY_OWNER_PUBKEY=<hex>
cloudron restart -a <app>
```

Then point a Buzz client at `wss://<app-domain>`.

## One relay is one community

The community is keyed to the **exact hostname**, and the relay routes by the
`Host` header: a connection arriving with any other host gets a **404 on the
WebSocket upgrade**, which reads like "the relay is down" but isn't.

`BUZZ_DOMAIN` is derived automatically from `CLOUDRON_APP_DOMAIN`, so it is
always correct for wherever the app is installed. The consequence to plan for:
**moving the app to a different domain creates a fresh, empty community.**
Channel history, DMs, media and canvases do not follow. To preserve an existing
community you must keep the same hostname and carry the data across.

## Architecture

| Component | Where | Notes |
|---|---|---|
| `buzz-relay` | in-container, port 3000 | Lifted from `ghcr.io/block/buzz`, pinned by digest |
| PostgreSQL 17 | in-container, `/app/pgdata` | Cloudron's addon is 14.9; Buzz pins 17 |
| MinIO | in-container, `/app/data/minio` | Buzz has no filesystem storage backend — S3 is mandatory |
| Redis | Cloudron `redis` addon | Disposable pub/sub only |
| Git repos | `/app/data/git` | |
| Secrets | `/app/data/env`, mode 600 | Generated once, reused forever |

Relay binaries are copied from the official image rather than compiled: a source
build is ~9 minutes on 2 vCPU, and the published image is the same artifact the
project ships. The image is Debian bookworm (glibc 2.36), Cloudron's base is
Ubuntu 24.04 (glibc 2.39) — forward compatible, and `buzz-relay` links only
`libc`/`libm`/`libgcc_s`.

## Backup and restore

`/app/pgdata` is a `persistentDir`: persisted across updates but deliberately
**excluded** from the filesystem backup, because a tar of a live `PGDATA`
restores like a crash. Instead `backupCommand` runs `pg_dump` into `/app/data`
(which *is* backed up), and `start.sh` restores from that dump whenever it finds
an empty cluster — which is exactly the state a Cloudron restore produces.

MinIO data and git repos live in `/app/data` and are backed up as files. That is
safe for content-addressed immutable blobs in a way it is not for a database.

## Things that will bite you

Each of these was hit and fixed while building this package:

- **PostgreSQL cannot use its default socket directory.** It defaults to
  `/var/run/postgresql`, which the unprivileged `cloudron` user cannot write.
  The server starts, binds the port, then dies on *"could not create lock file
  … Permission denied"*. `unix_socket_directories` is set to `/run/buzz`, and
  re-asserted on every boot so a restored or older cluster gets it too.

- **Restore must run as the `buzz` role, not the bootstrap superuser.** The dump
  is taken with `--no-owner`, so objects end up owned by whoever replays it.
  Replaying as the superuser leaves the relay with *"permission denied for table
  `_sqlx_migrations`"* and a migration failure loop, on a database whose tables
  are all present — a confusing failure that looks like a broken dump.

- **PID 1 ignores `SIGTERM` without an explicit handler.** `start.sh` execs
  supervisord so it becomes PID 1 and handles signals properly. Postgres uses
  `stopsignal=INT` (fast shutdown), because supervisor's default `TERM` is
  Postgres' *smart* shutdown — it waits for every client to disconnect, which
  never happens while the relay holds a pool, so the stop hangs until Cloudron
  `SIGKILL`s a running database.

- **Supervisor's default 3 start retries is too few.** Three quick failures put
  the relay in `FATAL` permanently, even after its dependency recovers. Raised
  to 10.

## Verified

Built and exercised locally before deployment:

- Fresh install: migrations run, membership published, relay listens on 3000.
- `/_liveness` and `/_readiness` return 200 on the app port.
- WebSocket upgrade returns 101 with the correct `Host`, 404 with a wrong one.
- `backupCommand` produces a valid dump (54 tables).
- Restart reuses the existing cluster and secrets — no re-init, stable relay key.
- Restore from dump into an empty cluster: 54 tables, migrations complete,
  upgrade 101, and the relay private key preserved byte-for-byte.
- Clean shutdown in ~7s with a proper Postgres checkpoint, no `SIGKILL`.

## Not yet addressed

- Cloudron's default backup schedule vs. relay write volume has not been tuned.
- `memoryLimit` is 2 GB, chosen rather than measured under load.
- No `buzz-admin` wrapper is exposed for roster management; use `cloudron exec`
  and `/app/code/bin/buzz-admin` with the env from `/run/buzz/relay.env`.
