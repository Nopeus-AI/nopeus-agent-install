# Unified Nopeus installer and lifecycle

Status: pilot implementation slice for one Agent Core + Business v2 dashboard
deployment on one Linux x86-64 Docker host. It replaces the earlier split
installers for new customer deployments while keeping the standalone Agent
installer available for Agent-only installations.

Business v2 is the default dashboard: a React 19 SPA served by a Fastify/Node 22
control plane that stores identity, IAM, audit and app state in PostgreSQL. A
fresh install runs **zero Python containers**. The Python v1 dashboard is only
pulled for the opt-in `legacy-mail-gateway` profile used while old IMAP mailbox
gateways are retired.

The installer does **not** create a company, administrator, employee, agent,
DNS record or TLS certificate. It installs infrastructure and prints the
dashboard URL (plus the one-time setup code only when a legacy v1 volume needs
one).

## Install

From a checkout of this repository:

```sh
sudo bash unified/install.sh
```

From the published raw file:

```sh
curl -fsSL https://raw.githubusercontent.com/Nopeus-AI/nopeus-agent-install/main/unified/install.sh \
  | sudo bash -s -- --public-url https://dash.example.com
```

The default is a loopback-only dashboard:

```text
http://127.0.0.1:8080
```

If `8080` or the updater port is already in use, the installer automatically
selects the next free port and prints the actual dashboard URL. No manual port
choice is required.

After the stack is healthy, the installer opens a guided setup in the terminal.
It asks only for the dashboard domain. It shows the exact DNS record, waits for
the record to resolve, starts the bundled Caddy TLS proxy, verifies HTTPS, and
prints a one-time link to the web onboarding. The browser handles the company
and administrator setup.

Leave the domain blank to keep the dashboard on loopback and use an SSH tunnel.
If ports 80/443 already belong to another proxy, the wizard offers to use that
proxy instead of starting Caddy. Run `sudo nopeus setup` later to resume or
`sudo nopeus setup --reconfigure` to change the domain.

Dry run:

```sh
sudo bash unified/install.sh --dry-run --public-url https://dash.example.com
```

Requirements:

- Linux x86-64. The current slice is not validated on arm64.
- Docker Engine with Compose v2 and permission to use the Docker socket.
- Root for `/opt/nopeus`, `/usr/local/bin` and the systemd updater.
- At least roughly 4 GiB RAM and 10 GiB free disk for images, browser profiles
  and backups. These are warnings, not hard gates.

The first run generates:

- `NOPEUS_AGENT_TOKEN`
- `NOPEUS_VAULT_SECRET`
- PostgreSQL password
- Business v2 vault key (`BUSINESS_VAULT_SECRET`, 64 hex characters)
- dashboard one-time setup code
- updater bearer token
- Business channel authorization token

It also creates the PostgreSQL database `nopeus_business`, owned by
`POSTGRES_USER`, in the shared Agent cluster. Only the dashboard URL and (for
legacy v1 volume upgrades) the setup code are printed. All secrets are stored
under `<install-root>/secrets` with mode `0600` and are never written to this
repository. Re-running the installer reuses them; it does not rotate the vault
keys.

## Business v2 and v1 upgrades

Business v2 uses PostgreSQL database `nopeus_business` in the shared Agent
cluster. The installer creates it idempotently, writes
`DATABASE_URL=postgres://<POSTGRES_USER>:<POSTGRES_PASSWORD>@postgres:5432/nopeus_business`
and a 64-hex `BUSINESS_VAULT_SECRET` into `<install-root>/business/.env`, and
keeps `BUSINESS_TRUST_PROXY=1` for Caddy/Traefik. Existing vault keys are
preserved across re-runs and updates.

Upgrading an existing Python v1 installation is automatic and zero-data-loss:

1. `nopeus update` (or `nopeus upgrade`) takes a full backup first.
2. It refreshes the managed Compose templates, creates `nopeus_business` and
   writes the v2 environment without rotating secrets.
3. If the `nopeus-business_dashboard-data` volume contains `business.sqlite3`
   and PostgreSQL has no v2 users (or no migration marker), it runs a one-shot
   read-only import:

   ```sh
   docker run --rm --user 0 --network nopeus-agent-v1_internal \
     -v nopeus-business_dashboard-data:/data:ro \
     -e DATABASE_URL=... -e BUSINESS_VAULT_SECRET=... \
     <business-v2-image> \
     node dist/migrate-sqlite.js --sqlite /data/business.sqlite3
   ```

4. Only then does it start the Business v2 dashboard and run health checks.

The importer is idempotent and never modifies the v1 volume. Keep the volume and
the pre-update backup until you have verified users, roles, app connections and
audit history in v2.

### Legacy IMAP mail gateway

Installations that have not yet retired old Python IMAP gateway mailboxes can
run the opt-in legacy dashboard alongside Business v2:

```sh
docker compose -p nopeus-business --env-file /opt/nopeus/business/.env \
  -f /opt/nopeus/business/compose.yaml --profile legacy-mail-gateway up -d mail-gateway
```

`mail-gateway` has no host ports, uses the legacy dashboard image, and mounts
`dashboard-data`. Fresh installs never enable it, so a normal deployment runs
zero Python containers.

### Public channel webhooks

The Business dashboard is the only public ingress. Channel platforms post to:

```text
https://<dashboard-host>/webhooks/channels/:platform/:workspace_slug
```

The dashboard validates and forwards those requests to the Agent channel
gateway over the shared internal network using
`BUSINESS_CHANNEL_GATEWAY_URL` (default `http://channel-gateway:4003`). No extra
host port is published, and the channel gateway is never reachable directly
from the internet.

### Transactional mail: Nightmail and SMTP

The dashboard sends transactional mail through Nightmail or plain SMTP. Set the
values in `<install-root>/business/.env` (mode `0600`) and re-run
`nopeus update` or `docker compose ... up -d --force-recreate dashboard`:

| Variable | Default | Purpose |
| --- | --- | --- |
| `NIGHTMAIL_API_KEY` | empty | Nightmail API key; empty disables Nightmail. |
| `NIGHTMAIL_API_KEY_FILE` | empty | Read the Nightmail key from a mounted file instead of the env value. |
| `NIGHTMAIL_FROM` | `Nopeus Business <no-reply@nopeus.xyz>` | From header for Nightmail messages. |
| `NIGHTMAIL_BASE_URL` | `https://nightmail.dev` | Nightmail API base URL. |
| `SMTP_HOST` | empty | SMTP relay host; empty disables SMTP. |
| `SMTP_PORT` | `587` | SMTP relay port. |
| `SMTP_USER` | empty | SMTP username. |
| `SMTP_PASS` | empty | SMTP password (prefer a secret file or a deployment secret store). |
| `SMTP_FROM` | empty | From header for SMTP messages. |

Secrets are never written into Compose, unit or cron files. Leave both
transports empty to keep mail disabled.

## Topology

```text
host
  nopeus-agent-v1 project                    nopeus-business project
  -----------------------------------        ------------------------------
  postgres      (internal only)              dashboard  (Business v2, only host port)
  sandbox       (internal + egress)              | 127.0.0.1:8080
  browser-pool  (internal + egress)              |
  channel-gw    (internal + egress)              +-- nopeus-business_egress
  media         (internal + egress)              |   (OAuth, Nightmail,
  apps-runtime  (internal + egress)              |    providers, updater)
  core          (internal + egress)              |
  desktop       (optional profile)               |
                                                  +-- caddy:80/443 (optional TLS)
                                                  |     -> dashboard:8080
                                             agent-internal (external)
                                                  |
                                                  +-- core:4000
                                                  +-- postgres:5432
                                                     (nopeus_agent,
                                                      nopeus_business)

  optional profile: mail-gateway (Python v1) -> dashboard-data volume
```

- Agent Core, PostgreSQL, sandbox, browser pool, channel gateway, media and
  apps-runtime have **no host ports**.
- The dashboard joins the Agent internal network to reach `http://core:4000`,
  `http://apps-runtime:4050` and PostgreSQL (`nopeus_business`), plus a separate
  outbound-capable network for OAuth, Nightmail and model provider traffic.
- The dashboard does **not** receive the Docker socket and has no data volume.
  Its state lives in PostgreSQL so it can be rebuilt without data loss.
- The host updater binds only to `127.0.0.1` and the detected Docker bridge
  gateway. The dashboard reaches it through `host.docker.internal`, mapped to
  that exact gateway in Compose.

## Layout

```text
/opt/nopeus/
  installation.json            # projects, images, networks, versions, paths
  release-manifest.json        # current release metadata
  install.sh
  nopeus                       # lifecycle CLI (also symlinked into /usr/local/bin)
  agent/
    compose.yaml
    .env                       # mode 0600
  business/
    compose.yaml
    .env                       # mode 0600
  secrets/                     # mode 0700, files mode 0600
  backups/                     # mode 0700
  updater/
    nopeus-updater.py
    updater.env
  updater-audit.log            # written by the host updater
```

`/usr/local/bin/nopeus` points at `<install-root>/nopeus`.
`/usr/local/bin/nopeus-agent` is a relative alias when that name is free. The
installer refuses to overwrite an unrelated `nopeus` launcher and leaves an
unrelated `nopeus-agent` command untouched.

## Images

Every product image is pinned by digest in `compose.agent.yaml`,
`compose.business.yaml` and `installation.json`.

| Component | Image |
| --- | --- |
| dashboard (Business v2) | `ghcr.io/nopeus-ai/nopeus-business-v2@sha256:90d17686...` |
| dashboard legacy (opt-in profile) | `ghcr.io/nopeus-ai/nopeus-business-dashboard@sha256:f51d1158...` |
| Agent Core | `ghcr.io/nopeus-ai/nopeus-agent-core@sha256:3de9a834...` (`02d8a674`) |
| sandbox | `ghcr.io/nopeus-ai/nopeus-agent-sandbox@sha256:4e3cd7b6...` |
| browser pool | `ghcr.io/nopeus-ai/nopeus-agent-browser-pool@sha256:af5f7da4...` |
| channel gateway | `ghcr.io/nopeus-ai/nopeus-agent-channel-gateway@sha256:b57cca23...` |
| media | `ghcr.io/nopeus-ai/nopeus-agent-media@sha256:9b18634f...` |
| apps-runtime | `ghcr.io/nopeus-ai/nopeus-agent-apps-runtime@sha256:041233be...` |
| desktop (profile) | `ghcr.io/nopeus-ai/nopeus-agent-desktop@sha256:3ffc1ac1...` |
| backup (profile) | `ghcr.io/nopeus-ai/nopeus-agent-backup@sha256:5a44edb6...` |
| Caddy (TLS profile) | `caddy:2-alpine@sha256:003a9780...` |

PostgreSQL and Caddy are also pinned by digest. The installer repairs an existing
installation; it deliberately does **not** upgrade images on re-run. Use
`nopeus update` for upgrades so a backup, compatibility check and health gate
run first. `nopeus update` also refreshes the managed Compose templates from the
release manifest location, which is what moves a v1 installation onto the
Business v2 container.

## Lifecycle commands

```sh
sudo nopeus setup
sudo nopeus setup --reconfigure
sudo nopeus status
sudo nopeus update --check
sudo nopeus update
sudo nopeus backup [path]
sudo nopeus backup-schedule enable [--time HH:MM] [--retention-days N]
sudo nopeus backup-schedule status
sudo nopeus backup-schedule disable
sudo nopeus uninstall
sudo nopeus uninstall --purge
sudo nopeus rollback --yes
```

`setup` is the guided first-run flow. It stores its progress in
`<install-root>/setup.json`; if DNS or HTTPS is not ready, run the same install
command or `sudo nopeus setup` again and it resumes at the domain step. The
browser onboarding link includes the one-time setup code, so keep it private.

`status` reports required service state/health, release, image digests, the
PostgreSQL health and the channel/media connector services. Per-employee app
connections are workspace data and are not host-checkable; the command says so.

`update --check` reads the release manifest and reports current, available and
compatibility without changing the deployment. It does not call Docker and does
not write installation metadata.

`update`:

1. reads and validates the pinned release manifest;
2. stops the stack and creates a consistent backup (PostgreSQL `pg_dump` plus
   every installation-owned volume, secrets, env and manifest);
3. refreshes managed Compose templates from the release manifest location;
4. creates PostgreSQL database `nopeus_business` if needed and writes the v2
   `DATABASE_URL` / `BUSINESS_VAULT_SECRET` without rotating existing secrets;
5. validates that every new image is digest-pinned;
6. pulls the pinned images;
7. imports v1 `business.sqlite3` into PostgreSQL when the legacy volume exists
   and the v2 database has not been populated yet;
8. updates the dashboard, waits for health and verifies dashboard-to-Core
   connectivity;
9. updates Agent services, waits for health and checks the full required set;
10. records the new release and backup.

On a failure before any container is recreated, the previous env files are
restored. Once a container has used a new image, the command stops and reports
the failed step; run `nopeus rollback` to restore the previous image set. A
database migration is **not** rolled back by image rollback. Restoring the
matching backup is required for a schema downgrade.

`backup` stops both projects so PostgreSQL and workspace volumes are quiescent,
runs a transactionally consistent PostgreSQL dump, archives every labelled
volume, copies secrets/env/manifest and writes `backup.json` with SHA-256 hashes.
It restarts the stack if it was running. Local backups are **not encrypted**;
encrypt or restrict them before moving them off-host. Automated restore is not
implemented in this slice.

`backup-schedule` installs a daily scheduled job that calls
`nopeus backup --scheduled` and can apply the Core retention policy after a
successful backup:

```sh
sudo nopeus backup-schedule enable --time 03:30 --retention-days 30
sudo nopeus backup-schedule status
sudo nopeus backup-schedule disable
```

`enable` writes `nopeus-backup.service` and `nopeus-backup.timer` under
`/etc/systemd/system` when systemd is present. On a host without systemd it
writes `/etc/cron.d/nopeus-backup` instead. The unit/cron files contain no
secrets: they only execute the installed lifecycle CLI, which reads secrets
from `<install-root>/secrets` at run time. When `--retention-days` is set, the
same run calls Core `POST /v1/retention/purge` (falling back to the documented
`/v1/compliance/purge` route) with `older_than_days`, so audit history is never
deleted. `status` reports whether the schedule is enabled, the configured daily
time and next run, the retention window, and the latest backup timestamp.
`disable` stops and removes the managed timer, service or cron entry without
touching unrelated units.

For hermetic automation tests or alternate roots, `enable`, `status` and
`disable` accept `--systemd-dir <dir>` or `--cron-file <path>`; they never touch
the host `/etc` when either override is used. Scheduled backups still have the
same encryption caveat: the backup directory contains secrets and must be
encrypted at rest or replicated to encrypted off-host storage.

`uninstall` (normal) removes containers, installation-owned networks, the host
updater, its firewall rule and the launcher. It keeps data volumes, secrets,
the install root, local backups and images. Reinstall with the same root to
reuse them.

`uninstall --purge` additionally removes data volumes, secrets, local backups,
the install root and the pinned image references. It requires the exact phrase
`DELETE NOPEUS` (interactive or `--confirm "DELETE NOPEUS"`).

Neither mode removes:

- external DNS records;
- a shared Coolify/Traefik/Caddy configuration;
- backups copied off the host;
- provider-side logs, model account data or Nightmail records;
- remote Agent nodes.

Both commands are idempotent and only touch resources labelled with the two
recorded Compose projects. Volumes outside the manifest/project prefix and
unrelated launchers/units are left alone.

## Release manifest

Schema: `unified/release-manifest.example.json` (also the current
`unified/release-manifest.json`).

```json
{
  "schema": "nopeus.release-manifest/v1",
  "schema_version": 1,
  "release": "2026.12.34-v2",
  "compatibility": {
    "min_installer": "1.0.0",
    "agent_api": "v1",
    "notes": []
  },
  "sequence": ["dashboard", "agent"],
  "images": {
    "dashboard": "ghcr.io/.../nopeus-business-v2@sha256:...",
    "dashboard_legacy": "ghcr.io/.../nopeus-business-dashboard@sha256:...",
    "agent_core": "ghcr.io/...@sha256:..."
  }
}
```

The CLI rejects tags instead of digests, unknown image keys and unknown schema
versions. `dashboard_legacy` is optional: it is only needed for the opt-in
legacy mail gateway and is never required to install Business v2. Updates are
compatible only when `min_installer` is satisfied and `agent_api` matches the
recorded installation API.

Resolution order for `nopeus update --check` / `nopeus update`:

1. `--manifest URL_OR_LOCAL_FILE`
2. `NOPEUS_RELEASE_MANIFEST_FILE`
3. `NOPEUS_RELEASE_MANIFEST_URL`
4. `release_manifest_url` recorded in `installation.json`
5. `https://raw.githubusercontent.com/Nopeus-AI/nopeus-agent-install/main/unified/release-manifest.json`

The installer records the URL supplied with `--release-manifest-url` or
`NOPEUS_RELEASE_MANIFEST_URL`.

## Host updater

The dashboard never receives the Docker socket. `nopeus-updater.service` is a
systemd service running as root with `NoNewPrivileges`, a read-only system,
an empty capability bounding set and write access only to the install root.

- URL: `http://host.docker.internal:18775`
- Auth: `Authorization: Bearer <secrets/updater-token>`
- Bind: loopback plus the detected Docker bridge gateway, never `0.0.0.0`
- Firewall: when UFW is active, the installer adds one rule allowing only the
  dashboard bridge subnet to reach the bridge gateway on the updater port. The
  rule is recorded in `installation.json` and removed by `nopeus uninstall`.
  Hosts using another firewall must allow that same narrow path or the
  dashboard will report updates as unavailable.
- Audit: `<install-root>/updater-audit.log`, one JSON line per request/result,
  no token
- Endpoints: `GET /v1/status`, `POST /v1/check`, `POST /v1/update`,
  `GET /v1/jobs/{job_id}`, `POST /v1/jobs/{job_id}/rollback`
- The update endpoint accepts only `{}` or `{"confirm": true}`; no shell,
  Compose file, service name, URL, image or path is accepted from the caller.
- One update/rollback at a time; a second request returns `409`.
- Jobs are persisted as JSON so a restart can mark incomplete jobs failed.
- The service refuses to start if the token is missing, not mode `0600`, or if
  a non-loopback bind is not a local Docker bridge address.

The current pilot release restores missing completed chat replies from saved Agent Core history. It also adds Dismiss all, paginated dismissed history in Needs you, and direct reconnect controls for WhatsApp and email. WhatsApp details show the linked number and last captured message time. The release includes Dismiss buttons to Home action cards, Needs you rows, and work-item threads. It also adds chat steering during active runs, keeps the selected Activity panel state as steps arrive, and adds Settings → Permissions with optional automatic approvals. Chat runs continue on the server after the browser tab closes. Home opens directly with the greeting and composer. OpenCode defaults to DeepSeek Flash and ChatGPT defaults to Luna.

The `2026.12.27-pilot` images refresh live OpenCode Go, OpenCode Zen, OpenRouter, and connected provider model catalogs without the 30-model cap (filtering out deprecated/unincluded models like `hungerg-free` and `hy4-flash-free` while exposing `step-5`, `glm-5.4`, `minimax-m4`, and `subq-savant-1.4-free` with exact API adapters), add synced Home Hero + composer model switching with persistence/session hydration/metadata badges, allow Auto fallback on deprecated models, surface explicit `model_unavailable` errors, fix `"Still checking whether the assistant finished"` appearing on running turns, group activity/reply turns with collapsible `Activity`/`Reasoning` cards, style clarification option pills, and include everything from `2026.12.26-pilot` (list only connected providers in the chat model picker) and `2026.12.25-pilot`: introduce unified 4-way `SignalEngine` triage (`ignored`, `agent_task`, `response` with editable `reply_draft` + inline `Approve & send` / `Copy reply`, and `reminder` with `due_at`), divided Home `Action items` & `Needs you` tabs (`All`, `Responses`, `Agent tasks`, `Reminders`, `Approvals`, `Urgent`), a persistent WhatsApp chat & group ignore registry (`Apps -> WhatsApp -> Settings`), `conversation_key` thread continuity (`019_ingestion_categories_and_continuity.sql`, clubbing follow-ups onto open work items and recording `fromMe` notes on the thread), remove Spaces across the Business dashboard UI, and include everything from `2026.12.24-pilot` (per-conversation model picker in Business dashboard chat, Auto by default or pick provider/model) and `2026.12.23-pilot`: refine the collapsed sidebar search icon, remove the bottom notification bell next to the theme switcher, show Name and Role without company name in the bottom profile entry, restore Nopeus Business branding, and include everything from `2026.12.22-pilot`: dedicated `Needs you` work-item view with direct thread claiming and context seeding (fixing `"Conversation access denied"` and hydrating chronological signal turns), enable workspace-wide durable brain memory extraction from incoming emails and WhatsApp messages, filter out trivial WhatsApp noise and casual chatter/banter (`"Bathroom mae ho"`, `"No action requested"`), add QuickBooks Online + `apps_catalog_status` + conversational `workflow_save` discovery, clean up the collapsed sidebar & Hero layout, keep proactive `SignalEngine` tasks (`create_task` and `emit_card`) workspace-visible (`target_actor_id: null`) instead of hiding them under `signal-watcher`, build on approval-gated WhatsApp QR auto-reconnect across gateway restarts (`qr` routes reconnect even when `read_only` is `false`, archive/ingest trusted inbound Baileys messages into `SignalEngine` without HTTP 403 rejections under Business `authorizeActor`, use bounded reconnect backoff on transient disconnects, and allow explicit approved `whatsapp_send` deliveries through `channel-gateway`), and keep the crisp Home workspace, hiding unconfigured OAuth sample app cards on Apps unless configured or connected; Agent Core and dashboard together resolve the
live WhatsApp Web version before QR pairing (preventing `405 Connection Failure` hangs
on "Starting WhatsApp..."), skip OAuth `SignalPoller` checks for IMAP/SMTP mailbox triggers and channel routes,
recursively decode nested multipart MIME email bodies and titles cleanly, and include
`mini_model` alias), workspace model account credential resolution in `createMiniClassifier`,
and unrouted IMAP UID cursor protection on top of the simplified Connect Email auto-discovery wizard (STARTTLS port 587 defaults, inline
errors above collapsed Advanced settings, `@nopeus/app-sdk` + Company Apps,
company Google Drive folder and read-only boundaries, proactive work items and signal
ingestion across Gmail, Drive, Calendar, IMAP mail, and WhatsApp in read-only capture
or approval-gated reply mode), unified `/api/agent/apps/health` visibility, plus the
existing onboarding, People navigation, and server-side updater client. The
installer passes the URL and token as `BUSINESS_UPDATER_URL` / `BUSINESS_UPDATER_TOKEN`;
the browser never receives the token.

## Tests

The unified tests use fake Docker commands and do not start containers. The
Compose template test renders files with Compose but does not use the daemon.

```sh
bash test/run-unified-tests.sh
```

Individual:

```sh
bash test/unified-manifest.test.sh
bash test/unified-install.test.sh
bash test/unified-business-v2.test.sh
bash test/unified-uninstall.test.sh
bash test/unified-updater.test.sh
```

Coverage:

- manifest parsing, release comparison, compatibility rejection, digest
  validation, unknown image rejection, optional `dashboard_legacy`;
- guided setup is terminal-only, validates domains, writes the managed
  Caddyfile, and does not write state when it cannot prompt;
- `update --check` makes no Docker calls and writes nothing;
- installer dry-run, help, managed-vs-unrelated launcher refusal;
- rendered Business v2 Compose has the v2 image, no Python entrypoint, the
  exact database/vault/agent/apps environment, loopback-only port,
  `no-new-privileges`, dropped capabilities, pid/memory limits and a `wget`
  health check; the legacy mail gateway is profile-only with no host ports;
- v1 -> v2 upgrade writes `DATABASE_URL`, preserves `BUSINESS_VAULT_SECRET`,
  bootstraps `nopeus_business`, runs `dist/migrate-sqlite.js` against the
  read-only v1 volume and records the v2 images;
- uninstall plan, confirmation refusal, keep-data behavior, exact purge phrase,
  idempotency, and non-removal of unrelated volumes;
- updater auth, body allowlist, arbitrary-path rejection, 409 busy behavior,
  job steps, audit without token, and refusal of `0.0.0.0`.

## Production-ready in this slice

- Two-project install with digest-pinned Business v2/Agent images and one
  loopback dashboard port.
- PostgreSQL-backed Business v2 on `nopeus_business`, generated/reused
  `BUSINESS_VAULT_SECRET`, and no Python containers on a fresh install.
- Idempotent v1 SQLite -> v2 PostgreSQL import from a read-only volume, before
  the v2 dashboard is started.
- Secret generation/reuse, mode `0600`, legacy setup-code seeding only when a
  v1 volume exists, and no secret printing except the legacy setup code.
- Private Agent network and dashboard Core access plus outbound egress.
- `nopeus` launcher/alias safety and systemd host updater with narrow API.
- Lifecycle `status`, `update --check`, `update`, `backup`, `uninstall`,
  `uninstall --purge`, secret/backup preservation semantics, idempotency.
- Daily `backup-schedule` systemd timer/cron fallback with optional Core
  retention purge and no secrets in unit/cron files.
- Release manifest validation and image rollback for a failed update.
- Shell tests above, run successfully in this workspace.

## Known gaps / not production-complete

- **DNS/TLS:** the guided setup creates the Caddy TLS proxy when ports 80/443
  are free and the domain resolves to the host. It does not create the DNS
  record at your provider; it shows the record and waits for it. If another
  proxy already owns 80/443, the wizard offers to use it. Without a domain the
  dashboard stays on loopback for an SSH tunnel.
- **Restore:** not automated. Backups are local and unencrypted. Restore must
  be tested on an isolated deployment; vault secret, Agent token, database and
  volumes must be restored together.
- **Database downgrade:** `nopeus rollback` restores images only. A schema
  downgrade requires restoring the matching backup.
- **Split deployment:** dashboard-only against an existing Agent is not part of
  this installer (the Compose template is the base for it, but no CLI path).
- **Arm64:** first slice is x86-64 only.
- **Release manifest publishing:** `nopeus update --check` defaults to
  `https://raw.githubusercontent.com/Nopeus-AI/nopeus-agent-install/main/unified/release-manifest.json`.
  That URL only works after `unified/release-manifest.json` is published on
  `main`. Until then use `--manifest <local-file>` or
  `NOPEUS_RELEASE_MANIFEST_FILE`.
- **Remote assets:** the installer and Compose templates downloaded by
  `curl | bash` come from the repository's `main` branch. Product images are
  digest-pinned, but installer asset bytes are not independently checksummed.
  Run from a reviewed checkout for the strongest supply-chain posture.
- **Desktop profile:** optional and not automatically included in `update` when
  the profile was not already running.
- **Updater step detail:** job steps are coarse; backup/pull/dashboard/agent/
  health progress is reported, but sub-step progress and a tested end-to-end
  fleet rollout are not implemented.
- **Multi-node:** no fleet placement or node orchestration. One host owns one
  dashboard and one Agent project group.
- **Channel ingress:** the channel gateway itself has no public webhook port.
  Public Slack/Teams/WhatsApp webhooks enter through the dashboard at
  `/webhooks/channels/:platform/:workspace_slug` and are forwarded internally to
  `BUSINESS_CHANNEL_GATEWAY_URL`. Outbound polling can also work.
- **Backup scope:** volumes are archived while the stack is stopped. The
  PostgreSQL dump is the authoritative database artifact; the `pg-data` volume
  is also archived for operational completeness. `backup-schedule` automates
  daily local backups and optional Core retention purges, but there is no
  built-in incremental, encrypted or off-host backup store.
- **Systemd:** the updater requires root and systemd. Non-root installs disable
  it; the dashboard then shows updates as unavailable.

## Related Documentation

- [`nopeus-business/docs/PROACTIVE_ASSISTANT_PLAN.md`](https://github.com/Nopeus-AI/nopeus-business/blob/main/docs/PROACTIVE_ASSISTANT_PLAN.md) — product model and pilot roadmap.
- [`nopeus-business/docs/INSTALLATION_FLOW.md`](https://github.com/Nopeus-AI/nopeus-business/blob/main/docs/INSTALLATION_FLOW.md) · [`UPDATES_AND_LIFECYCLE.md`](https://github.com/Nopeus-AI/nopeus-business/blob/main/docs/UPDATES_AND_LIFECYCLE.md) · [`UPDATER_API.md`](https://github.com/Nopeus-AI/nopeus-business/blob/main/docs/UPDATER_API.md).
- [`nopeus-agent/docs/V1_OPERATIONS.md`](https://github.com/Nopeus-AI/nopeus-agent/blob/main/docs/V1_OPERATIONS.md) — runtime stack details and open sandbox isolation gate.
