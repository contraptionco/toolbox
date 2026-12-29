# Working on Toolbox

Production is a Mac mini (local host name `Toolbox`). Toolbox runs the
applications, databases, Cloudflare Tunnel, backups, and other host services
there. A scheduled macOS LaunchAgent invokes the heartbeat from
`/Users/philip/code/toolbox` every minute. This repository is also checked out
on development Macs, so determine which host you are on before running anything
beyond reading files.

## Determine the host first

At the start of a session, before any command that touches Docker, launchctl,
`~/data`, or `/Users/philip/code/toolbox`, run:

```sh
scutil --get LocalHostName
test -f ~/Library/LaunchAgents/co.contraption.toolbox.heartbeat.plist && echo heartbeat-installed
```

Treat the host as **production** if the host name is `Toolbox` or the heartbeat
LaunchAgent is installed; if the signals disagree or cannot be read, assume
production. Only check that the plist exists; never print its contents.

- **On production**, every rule below applies to the live host. Local `docker`,
  `launchctl`, `tmutil`, and `~/data` commands act on real services and data.
  Keep commands read-only and narrowly scoped unless the user explicitly
  requests a production change, and say so before running one.
- **On a development Mac**, local Docker containers, `~/data`, and
  `/Users/philip/code/toolbox` belong to that Mac, not to production. Do not
  report them as production state. Read production through the Toolbox MCP
  connector (`toolbox_status`, `toolbox_containers`, `toolbox_logs`), which is
  read-only. Development-checkout and testing rules still apply.

Project skills in `.claude/skills/` hold the step-by-step procedures:
`validate` (local checks matching CI), `dashboard-demo` (UI work against
synthetic data), `cloudflare-change` (tunnel, DNS and Access edits), and
`production-rollout` (user-requested rollouts only). The rules in this file
apply whether or not a skill is loaded.

Postcard and its PostgreSQL database are the critical application services on this
Mac. Bully Pulpit is also critical. Check its runtime markers and current DNS
before assuming the prepared local deployment is serving production. Preserve
its development checkouts.
The production Bully Pulpit migration is configured in
`deployments/bully-pulpit/`. The normal heartbeat uses its dedicated deployment
checkout `/Users/philip/code/bully-pulpit-production`, runtime directory
`/Users/philip/data/bully-pulpit`, and `Bully Pulpit Production` vault item. It
uses app-owned databases inside the existing managed `postgres` container.
Merging configuration alone does not enable it: the final verified cloud-copy
record, explicit enable marker, and separate primary activation marker gate
rollout. The legacy pilot containers `bully-pulpit`, `bully-pulpit-postgres`, and
`bully-pulpit-proxy` are retired; do not recreate them. Preserve the old pilot's
runtime files, data, volumes, images, and development checkouts. The production
app/proxy/scheduler use distinct container names.
Keep the public normalized Workflow deny, private runtime secrets, exact release
image records, and durable cron attempt ledger. Heartbeat retention keeps the newest
three `bully-pulpit-production` images plus every image a container or a
deployment record (current, previous, pending) names; keep rollback images
protected when changing it. Follow the deployment README for
cutover and rollback; never restore an old database to undo an image deployment.

The `uniease-homekit` bridge is staged behind `~/data/uniease-homekit/enabled.json`.
Never create that marker while the standalone `nyc.ilic.uniease-bridge` LaunchAgent
is installed, and never restart the bridge to retry a rejected login.

The two font repositories have different hosting: `philipithomas/fonts` serves
`fonts.philipithomas.com` on Vercel; its old `philipithomas-fonts` Mac deployment
is retired. `contraptionco/fonts` still serves `fonts.contraption.co` from the
configured `fonts` container on port 3002. Trivet uses its Helvetica Now and
TX-02 files, which are absent from the personal Vercel font deployment. Keep
that service and checkout. QuesoGPT also remains Mac-hosted on port 3001 at
`quesogpt.contraption.co`; do not assume it has moved to Vercel.
The wedding site also remains Mac-hosted: `philipandemma.com` and
`www.philipandemma.com` route to `wedding-next` on port 3006. Preserve its service
and checkout until the user explicitly retires or migrates it.

Ghost, Booklet, Junk Drawer, Plausible (including its dedicated PostgreSQL and
ClickHouse databases), Netdata, and the Signal proxy are retired. Do not recreate
their services or data, Ghost backup automation, or Netdata startup/log-rotation
jobs during maintenance. Signal proxy refers to the `signal` Docker container
using `bbernhard/signal-cli-rest-api` and its dedicated `data/signal` directory;
preserve personal Signal application data. Existing Netdata files and history are
preserved. Existing domain redirects remain intentional. Preserve remote backup
history unless the user authorizes removal.

Netdata's user LaunchAgent and log-rotation job are disabled. A stale root-owned
`homebrew.mxcl.netdata` launch registration remains with a nonexistent executable
containing `@@HOMEBREW_PREFIX@@`; disabling/unloading that registration needs
administrator access. Do not repair its executable or restart it.

Cloudflare manages this tunnel's active ingress remotely. The remote configuration
overrides `config.yml` and includes additional routes. For an authorized route
change, fetch the current remote configuration, preserve unrelated settings,
apply only the reviewed change, and verify the public response. Keep the local
reference consistent, but never replace the remote configuration wholesale with
the local file. Never print tunnel credentials, environment values, or the full
LaunchAgent state, which can contain secrets.

## Cloudflare

- The project `.mcp.json` declares Cloudflare's official MCP server as
  `cloudflare` (`https://mcp.cloudflare.com/mcp`, OAuth). Prefer it for
  Cloudflare account, Access, DNS and tunnel operations. Use the existing
  authorization; never print or copy its stored tokens or silently switch to
  other credentials. Authentication grants tool access, not blanket permission
  to change production.
- Follow the `cloudflare-change` skill for any tunnel, DNS or Access change.
- `toolbox.contraption.co` uses first-party owner authentication after the verified
  auth cutover. Preserve the shared “Philip secure” Access policy and all unrelated
  Access applications. Do not add bypass or service-token rules for testing.

## Read-only dashboard

- `web/server.rb` is a small native Ruby/WEBrick service on **127.0.0.1:4178**,
  managed by `co.contraption.toolbox.dashboard`. It runs on macOS so host memory,
  disk and uptime describe the Mac, rather than Docker's Linux VM.
- The heartbeat installs its locked gems into `.runtime/dashboard/gems`, keeps
  its LaunchAgent running, and restarts only this service when the revision
  changes. Dashboard failures are reported without skipping other app checks.
  Its LaunchAgent receives an explicit environment without deployment secrets.
  Only its private mail configuration is read from disk by the web process.
- Passkeys allow only `philip@ilic.nyc`. Email sign-in is disabled by default;
  only `TOOLBOX_EMAIL_SIGN_IN_ENABLED=true` enables recovery. The heartbeat
  propagates this boolean to the dashboard LaunchAgent and reconciles changes
  even at the same revision. Preserve and test a working passkey before disabling
  recovery; the final key cannot be deleted while email sign-in is disabled.
  The dashboard reads its
  private config from `.runtime/dashboard/auth-config.json`, provisioned from the
  `Toolbox Dashboard` 1Password item. Persistent auth state lives in
  `~/data/toolbox-dashboard/auth.sqlite3`; preserve it through releases/rollbacks.
  Never give the web service the vault token or other applications' credentials.
  `/healthz` exposes only readiness and revision. All host data requires a session
  or a scoped, owner-approved OAuth bearer token; Cloudflare headers are ignored.
- Keep host-data HTTP APIs GET/HEAD-only. Authentication, OAuth and read-only MCP
  use bounded POST routes. Never add shell commands, Docker mutations,
  arbitrary paths, environment dumps, full container inspect output, or credential
  helpers to the web app. Collectors use fixed, bounded read-only commands.
- Logs are bounded and redacted, but redaction is best effort. Require authenticated
  browser access or explicit `toolbox:logs` OAuth consent for them. Never cache metrics, logs or auth responses offline, or write
  raw request headers/tokens into web logs. Transient credential-helper containers
  must not expose their logs or appear as unconfigured application alerts.
- Show immediately free and reclaimable disk space separately. Docker.raw's
  allocated bytes are physical storage; its virtual capacity is not disk usage.
  Docker CPU can exceed 100%; network and block I/O values are lifetime counters.
- Deployment status comes from `.runtime/heartbeat-status.json`, written
  atomically by the heartbeat. Missing/stale evidence must not appear healthy.
- The first release has live readings only. DuckDB is a candidate if historical
  metrics are added later; do not add raw-log retention by default.
- For UI work, use the `dashboard-demo` skill (synthetic demo server on
  **127.0.0.1:4179**). There is no auth-bypass mode that reads the production host.

## Retired Manual location bridge

- Find My integration is retired. Do not recreate its native reader, service,
  configuration, or location collection.
- The normal heartbeat removes only the
  `co.contraption.toolbox.manual-location` LaunchAgent and its private
  `.runtime/manual-location` directory after a successful unload. Preserve all
  other LaunchAgents, the Ruby interpreter, and macOS Accessibility settings.
- Keep retirement guarded to the verified production checkout, bounded,
  idempotent, and isolated from unrelated application checks. Test it with
  temporary directories and mocked launchctl, never real services.

## Use a separate checkout

- Treat `/Users/philip/code/toolbox` and application repositories referenced by
  production `config.rb` as deployment checkouts. Read-only inspection is fine.
  Do not edit files, switch branches, pull, stash, reset, clean, or run tests there
  as part of development.
- Develop in a Claude Code worktree (`.claude/worktrees/<name>`, ignored by git)
  or in a separate clone under `/Users/philip/development/`. A worktree shares
  the production checkout's object store and refs, so never check out, reset or
  push `main` from it, and never run `git stash` (the stash stack is shared).
- Start new work from the latest remote `main`: `git fetch origin` and branch
  from `origin/main` in the worktree or clone, never by pulling in the production
  checkout. If a session opens in the production checkout itself, create or
  select a worktree or development clone before making any change.
- A separate development environment is not required. Do not reconfigure
  Docker, create a VM, or move production services merely to develop Toolbox.
- Keep production configuration, runtime state, secrets, and persistent data in
  their existing locations unless the user explicitly requests a rollout that
  changes them. Never copy production secrets into the development checkout.

## Production boundaries

- Editing a separate clone is safe; executing its orchestration code against the
  host is a production operation. The default configuration still refers to the
  host's production repositories, data, Docker names, ports, and credentials.
- Do not run `toolbox.rb`, `heartbeat.sh`, the installation scripts, or backup
  scripts against real services to test a development change. Do not bypass
  production path/intent guards to target the real checkout during testing.
  Temporary fixture checkouts may explicitly configure their own test paths.
- Do not build images with production tags (for example `postcard`), restart or
  remove production containers, prune Docker resources, or alter production
  databases, volumes, tunnels, LaunchAgents, or secrets during development.
- Runtime integration checks must use temporary fixtures and mocked external
  commands. An actual production rollout requires an explicit user request.
- Production app builds must use a verified remote commit, not an editable
  development directory. Reject unexpected branches and local source changes;
  do not automatically discard them or switch a developer's branch.
- A refusal or failed deployment is not permission to relax a guard. Report the
  cause, preserve the running services, and prepare the necessary repair safely.
- A separate checkout prevents accidental file overlap; it does not revoke this
  account's access to production. Keep commands narrowly scoped to the task.

## Validation

Run the `validate` skill from the development checkout before every commit. It
mirrors CI: Ruby unit tests, browser script checks, dashboard browser tests,
heartbeat syntax, Bully Pulpit guard tests, and `git diff --check`.

Tests must use temporary repositories/directories and fake service commands, and
must not require production Docker, 1Password, network services, or credentials.
Keep new tests focused on the changed behavior and meaningful failure cases.

For an explicitly requested production rollout, follow the `production-rollout`
skill. Do not print secret values while collecting evidence.

## Pull requests

1. Open a full, non-draft PR for changes.
2. Watch CI until it passes and address failures before completing the task
   (in the Claude desktop app, use its PR monitoring/Auto-fix; elsewhere, poll
   with `gh pr checks`).
3. After CI passes, keep watching the PR for an additional 10 minutes and
   address review comments. Reply in each addressed thread and resolve it when
   applicable. Stop early if the PR is merged or closed.
4. Keep a safety-hardening PR unmerged unless the user requests the merge or
   rollout. The production heartbeat follows `main`, so merging can change the
   live server automatically, including restarting the tunnel.
5. Report local validation, remote CI, and production verification separately.
   Do not describe an unmerged change as protection already installed on prod.

## Bully Pulpit analytics companion

The versioned app capability manifest gates the optional private DuckDB service.
Keep its token separate from app/vault credentials, its network internal, and its
persistent directory under the existing Bully Pulpit runtime. The release wrapper
owns the expected service list so older images and rollbacks remain valid. Never
open the live DuckDB file from a second writer, copy it while the service writes,
or infer off-host backup coverage from the existing PostgreSQL backup. The app
service creates checkpointed local snapshots; those same-host copies do not
protect against host loss. Development tests use temporary paths and synthetic
secrets only. No services or production runtime files are changed by tests.

The analytics email is a separate daily report from the personal morning report.
Its scheduler route is `/api/cron/analytics-report`, polled every 15 minutes at
11:00 and 12:00 UTC; the app gates 7am New York and summarizes the previous local
calendar day. Deploy its app route before the scheduler entry, or coordinate the
reviewed app and Toolbox merges under the heartbeat maintenance lock. Preserve
the existing attempt ledger and all other schedules; rollback the matching frozen
scheduler configuration when rolling back to an app without this route.
The post performance email polls `/api/cron/post-report` hourly at 20 minutes past
each UTC hour; the app decides which posts are due (about 24 hours after their
first newsletter delivery) and owns catch-up and deduplication. The same app-first
ordering and matching-rollback rule apply.
