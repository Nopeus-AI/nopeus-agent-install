# Nopeus Agent v1 installer

Installs the standalone Nopeus Agent v1 runtime from published container images. This is separate
from the legacy `0.2.x` installer in the repository root and uses its own Compose project,
`nopeus-agent-v1`.

```bash
curl -fsSL https://raw.githubusercontent.com/Nopeus-AI/nopeus-agent-install/main/v1/install.sh | bash
```

After installation:

```bash
nopeus-agent login     # ChatGPT Plus/Pro device-code sign-in; no API key
nopeus-agent chat      # interactive conversation
nopeus-agent status    # health, database mode, providers, services
nopeus-agent logs
nopeus-agent backup /path/to/agent.nopeus
nopeus-agent restore /path/to/agent.nopeus
nopeus-agent update
nopeus-agent uninstall [--purge]
```

## What it starts

- `core` — HTTP/SSE/WS API, agent runtime, scheduler, subscription auth
- `sandbox` — path-jailed workspace files and scrubbed command execution
- `browser-pool` — isolated headless Chromium sessions with SSRF protection
- `channel-gateway` — Slack, Teams, Telegram, WhatsApp, email
- `postgres` — durable store

Named volumes: `pg-data`, `core-data` (ChatGPT OAuth tokens live here), `workspaces-data`,
`browser-profiles`, and `channel-data`.

## Requirements

- Linux x86-64 or arm64
- Docker Engine with Compose v2
- The four `ghcr.io/nopeus-ai/nopeus-agent-*` packages readable anonymously, or a prior
  `docker login ghcr.io` with a token that has `read:packages`

For a source build instead, use `compose.v1.yaml` in the
[Nopeus Agent repository](https://github.com/Nopeus-AI/nopeus-agent).

## Options

| Environment | Default | Purpose |
|---|---|---|
| `NOPEUS_PORT` | `4000` | Core HTTP/SSE port |
| `NOPEUS_CHANNEL_PORT` | `4003` | Channel gateway port |
| `NOPEUS_IMAGE_TAG` | `latest` | Published image tag |
| `NOPEUS_V1_INSTALL_DIR` | `~/.local/share/nopeus-agent-v1` | Stack files and `.env` |
| `NOPEUS_V1_PROJECT_NAME` | `nopeus-agent-v1` | Compose project |
| `NOPEUS_BIN_DIR` | `/usr/local/bin` or `~/.local/bin` | Launcher directory |

If the legacy `0.2.x` launcher already owns `nopeus-agent`, pass `--force` to replace it. The old
stack and its volumes are not touched.


## Optional desktop

To enable the desktop, add `COMPOSE_PROFILES=desktop`, `DESKTOP_URL=http://desktop:4005`,
`DESKTOP_WORKSPACE` with the workspace slug, and a separate random `DESKTOP_TOKEN` of at least
24 characters to the install's private `.env` file. Run `nopeus-agent update` to pull the desktop
image and start the profile. The Core tool `computer_use` is available in the selected workspace.

## Backup and restore

Run `nopeus-agent backup ARCHIVE` to capture a verified PostgreSQL dump and every persistent
v1 data volume in an encrypted archive. The command briefly stops the stack and captures the
private Compose environment, which contains the keys needed for recovery.

Run `nopeus-agent restore ARCHIVE` to replace the data and environment for the same Compose
project. Use the original PostgreSQL major version, and retain the passphrase separately.
For unattended runs, provide a private `--passphrase-file` and pass `--yes` for restore.
