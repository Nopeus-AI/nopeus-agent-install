# Nopeus Agent & Business Installers

**Updated:** `2026-12-06`

This repository packages the customer installation and host lifecycle tooling for Nopeus (`v1` modular architecture).

## Choose the Right Installer

| Installer | What It Installs | Documentation |
| --- | --- | --- |
| **Unified Business v2 + Agent Stack (Default)** | Full customer deployment: `nopeus-business-v2` dashboard (React 19 + Fastify/Node 22 + PostgreSQL) + `nopeus-agent-v1` stack (`postgres`, `core`, `sandbox`, `browser-pool`, `channel-gateway`, `media`, `apps-runtime`) + Caddy/Coolify TLS wizard + systemd `nopeus-updater` + `nopeus` CLI. Upgrades Python v1 SQLite installations in place. | [`unified/README.md`](unified/README.md) |
| **Standalone Agent `v1` (No Dashboard)** | Bare `nopeus-agent-v1` runtime + `nopeus-agent` CLI (for direct CLI/channel usage or custom `/v1` integrations) | [`v1/README.md`](v1/README.md) |

## Quick Commands

### Full Nopeus Business Deployment (Linux x86-64)
```sh
curl -fsSL https://raw.githubusercontent.com/Nopeus-AI/nopeus-agent-install/main/unified/install.sh | sudo bash
```
Public alias: `curl -fsSL https://nopeus.xyz/install | sudo bash`.

### Standalone Agent `v1` Only
```sh
curl -fsSL https://raw.githubusercontent.com/Nopeus-AI/nopeus-agent-install/main/v1/install.sh | bash
```

## Retired `0.2.x` Root Installer (Historical)

The root `install.sh` and `compose.yaml` files remain in git only for compatibility with earlier `0.2.x` single-owner alpha setups. Do not use them for new installations; use [`unified/README.md`](unified/README.md) or [`v1/README.md`](v1/README.md) instead.
