# Backup plan

Status: **proposed, not implemented.** Implementation waits on provisioning the
storage buckets and credentials listed below.

## Why

| Data | Today | Gap |
| --- | --- | --- |
| Shared PostgreSQL (`postgres` container, `~/data/postgres`) | Daily `pg_dumpall` piped through gzip and uploaded to S3 by `scripts/postgres_backup.rb` | Up to 24 hours of data loss; no automated restore test; host credentials can probably delete history |
| Same database files in Time Machine | Raw files written by the Docker VM through a shared folder | At best crash-consistent; writes still buffered in the VM may be missing. Not a reliable restore source |
| Named Docker volumes (3, inside `Docker.raw`) | `Docker.raw` is excluded from Time Machine | No backup at all |
| Bully Pulpit DuckDB analytics | Local snapshots under `~/data/bully-pulpit/analytics/backups/` | Same host only; lost with the Mac |
| Other `~/data` state (dashboard `auth.sqlite3`, Bully Pulpit runtime and records, scheduler ledger) | Time Machine only | Single local destination; no restore test |
| Host disk | Time Machine local snapshots pin blocks Docker has freed | Handled by `lib/disk_relief.rb`, but it is a workaround |

## Target setup

### 1. PostgreSQL: continuous WAL archiving

- Use **WAL-G** (lighter) or **pgBackRest** against the existing `postgres`
  container. Archive WAL continuously and take a weekly base backup to object
  storage. This gives point-in-time recovery with minutes of exposure instead of
  a day.
- Encrypt client-side (WAL-G libsodium key or pgBackRest cipher pass).
- Retain base backups and WAL for 30 days (tune after measuring size).
- Keep the existing daily `pg_dumpall` as an independent second copy. Consider
  switching to per-database `pg_dump -Fc` plus `pg_dumpall --globals-only` for
  easier single-app restores.
- Changing `archive_mode` requires a Postgres restart. Schedule it as an
  explicit production rollout, not a heartbeat side effect.

### 2. Files: restic

- Back up with **restic** (or Kopia) to object storage, encrypted and
  deduplicated, daily from the heartbeat with a bounded timeout and lock (same
  pattern as `postgres_backup.rb`).
- Include: `~/data` except live database files, the dashboard auth database (via
  `sqlite3 .backup` to a staging copy first), DuckDB snapshot directories, Bully
  Pulpit deployment records and secrets directories (already encrypted by restic).
- Exclude: `~/data/postgres` (covered by step 1), live DuckDB files and WAL,
  `Docker.raw`, build caches.
- Identify the three named Docker volumes. Either move them to bind mounts under
  `~/data` or export them with `docker run --rm -v <vol>:/v:ro ... tar` before
  each restic run.
- Retention: `restic forget --keep-daily 14 --keep-weekly 8 --keep-monthly 12 --prune`.
- Weekly `restic check --read-data-subset=5%`.

### 3. Protect the storage

- Separate bucket (or prefix) per backup kind.
- Enable versioning and Object Lock (or provider equivalent) with a retention
  period at least as long as the backup retention.
- Give the host **append-only** credentials: get, put, and list (restic must
  read its config, keys, and indexes to create snapshots; WAL-G reads to list
  backups), with delete allowed only on restic's `locks/` prefix. Versioning and
  Object Lock protect everything else. Test the exact policy against a scratch
  repository before relying on it.
- Run `restic forget --prune` and WAL-G retention (`delete retain`) from a
  separately credentialed job, since they must delete current objects.
- Never apply age-based expiry to **current** objects in the restic or WAL-G
  stores: deduplicated snapshots and base backups reference objects of any age.
  Restrict lifecycle rules to **noncurrent** versions older than the Object Lock
  period (the remnants of a reviewed prune), plus storage-class transitions.

### 4. Automated restore tests

- Weekly job: write a canary row (unique ID and timestamp) to a small
  Toolbox-owned table, force a WAL switch, and record the canary's commit time.
  Restore the latest base backup and WAL into a throwaway Postgres container on
  a temporary port and volume, recover to that recorded time, and verify the
  canary is present, a later canary is absent, `pg_amcheck` passes, and each
  application database opens and answers a read query. Do not compare against
  live row counts: production keeps changing after the recovery point.
- For the daily dump, record per-table row counts inside the same snapshot that
  produced it (for example a `REPEATABLE READ` transaction alongside the export),
  and compare a restored dump against those recorded counts.
- Weekly job: `restic restore` a sample of paths into a temporary directory and
  verify checksums and that SQLite and DuckDB snapshots open.
- Record outcomes in `.runtime/heartbeat-status.json` so the dashboard and MCP
  show last success for each backup and each restore test. Missing or stale
  evidence must read as unhealthy, consistent with existing dashboard rules.
- Optional: ping a dead-man's-switch monitor (Uptime Robot heartbeat or
  healthchecks.io) on each success.

### 5. Narrow Time Machine

- Keep Time Machine for the host: LaunchAgents, checkouts, `~/.cloudflared`,
  Homebrew state, and settings.
- Exclude `~/data/postgres`, live DuckDB files, and Docker data with
  `tmutil addexclusion -p`.
- Keep `lib/disk_relief.rb`; local snapshots still exist.

## Credentials to provision (the blocking step)

Store each in the Toolbox 1Password vault; Toolbox reads them at run time like
the other services. Never copy them into a development checkout.

1. **Object storage choice**: AWS S3 (already used for dumps), Cloudflare R2 (no
   egress fees, already on Cloudflare), or Backblaze B2. Decide before creating keys.
2. **Buckets**: WAL archive, restic repository; versioning and Object Lock enabled
   at creation (Object Lock usually cannot be added later).
3. **Append-only key** for the host (get, put, list; delete only for restic
   `locks/`) and a separate **admin key** for pruning and retention, kept off
   the host or used only by a reviewed job.
4. **WAL-G encryption key** (or pgBackRest cipher pass).
5. **restic repository password**.
6. Break-glass copy of items 4 and 5 outside the vault the Mac depends on. Losing
   them makes every backup unreadable.

## Implementation order

1. Provision storage and credentials (above).
2. restic for files plus Time Machine exclusions: no service restarts needed.
3. Restore-test jobs and dashboard reporting for the existing dump and restic.
4. WAL archiving: needs a planned Postgres restart under the production rollout
   skill; first restore test before relying on it.
5. Decide whether to keep or retire the daily `pg_dumpall` after 30 days of
   successful WAL restore tests.

Each step ships as its own PR with tests that use temporary directories and fake
commands, per `CLAUDE.md`.

## Related, separate work (not in this plan)

- Lower the Docker Desktop VM memory (about 17.5 GB allocated against about
  3.2 GB of container use), or evaluate OrbStack.
- Generate Compose projects for the remaining single-container apps to shrink
  `docker_service.rb`.
- Move static sites (`fonts`, `redirects`, possibly `wedding-next`) to static
  hosting.
- Add a healthcheck to `trivet` and look into its restarts.
