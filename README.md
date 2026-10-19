# openclaw-vm

Setup files for the OpenClaw AI assistant VM from [CloudHosting.lv](https://www.cloudhosting.lv).
Each customer gets their own VM. During installation the VM clones this repository to
`/opt/openclaw-vm`, and on first boot it starts the stack described below.

[OpenClaw](https://github.com/openclaw/openclaw) is an open-source personal AI agent that you
talk to through a messaging bot, for example on Telegram. For its owner it can also run
commands and edit files. Upstream documentation: <https://docs.openclaw.ai>.

## What runs on the VM

All services are defined in `docker-compose.yml`.

| Service | Image | Role |
|---|---|---|
| `openclaw-gateway` | `ghcr.io/openclaw/openclaw`, pinned by digest | The agent. Connects out to the AI provider and the messaging platform. |
| `panel` | `ghcr.io/cloudhostinglv/ai-panel:latest` | Setup panel. Writes the agent config. Runs as uid 1000 with no Docker access. |
| `caddy` | `caddy:2.8-alpine` | HTTPS for the panel, with a Let's Encrypt certificate. |
| `openclaw` | same image as the gateway | Command-line tool. Not running; started only on demand. |

On VMs with at least 6000 MB of RAM, first boot switches the gateway to the `-browser` variant
of the OpenClaw image (Chromium included), raises its memory limit to 5 GB and seeds
`openclaw.browser.json`, which adds a browser tool that only the owner can use. Note that the
current panel rewrites `openclaw.json` each time it saves settings, and the config it writes
turns the browser tool off.

The seed config uses [avots.ai](https://avots.ai) (an OpenAI-compatible API) with the model
`anthropic/claude-opus-4.8`. You can choose another provider in the panel.

## Ports

| Port | Listens on | Used for |
|---|---|---|
| 8443 | all interfaces | The setup panel over HTTPS (Caddy). |
| 80 | all interfaces | Let's Encrypt HTTP-01 validation for the panel certificate. |
| 18789 | 127.0.0.1 only | OpenClaw gateway API. Not reachable from outside the VM. |

The messaging bot uses outbound connections (long polling) and needs no inbound port. To use
the gateway API from your own computer, open an SSH tunnel:
`ssh -L 18789:127.0.0.1:18789 <user>@<your-vm>`. The API requires the gateway token from
`data/.env`.

## The panel

Open `https://vps-<third octet>-<fourth octet>.cloudhosting.lv:8443`. For example, a VM whose
IPv4 address ends in `.12.34` uses `https://vps-12-34.cloudhosting.lv:8443`. Log in as `admin`
with the panel password set when the VM was installed.

In the panel you choose the AI provider and paste its API key, add the messaging bot token, and
enter the user ids the agent should answer. The panel saves this to `data/openclaw.json` and
`data/.env`, then a host service restarts the gateway so the change takes effect.

## First boot

`openclaw-firstboot.service` runs `firstboot.sh` once. It:

1. picks the gateway image and seed config by RAM (see above);
2. creates `data/` owned by uid 1000 and copies the seed config to `data/openclaw.json` if that
   file does not exist yet;
3. generates a random `OPENCLAW_GATEWAY_TOKEN` into `data/.env`;
4. sets `PANEL_DOMAIN` from the VM's IPv4 address if it is empty;
5. pulls the images and starts the stack;
6. installs the applier and updater (`/usr/local/lib/cloudhosting/` and the `cloudhosting-*`
   systemd units);
7. records the deployed version and disables itself.

## Updates

The stack is updated only when you ask for it. When a newer version is available, the panel
shows an **Update software** button. Pressing it runs `applier/update.sh` on the host, which:

1. resets `/opt/openclaw-vm` to the latest `main` of this repository;
2. reinstalls the applier and updater scripts and systemd units;
3. pulls the images (`docker compose pull`) and recreates the containers (`docker compose up -d`);
4. writes the deployed version to `data/.deploy-version.json`.

Your settings and secrets in `data/` and `.env` are not tracked by git, so an update leaves
them as they are. The OpenClaw version changes only when the pinned digest in this repository
changes. On browser-enabled VMs the gateway image is written once to `/opt/openclaw-vm/.env` at
first boot and an update does not rewrite it, so those VMs keep the browser image they were
installed with until that line is changed. The seed config is copied on first boot only, so
later changes to `openclaw.json` here do not replace the config on an existing VM.

## Security model

- The agent answers only the user ids listed in the channel's `allowFrom`.
- For other senders, `tools.toolsBySender["*"]` denies `exec`, `process`, `code_execution`,
  `write`, `edit` and `apply_patch`. `canvas` and `browser` are denied for everyone; the only
  exception is the browser seed config, where the owner may use `browser`. Elevated exec is off.
- OpenClaw's own tool sandbox is off (`agents.defaults.sandbox.mode: "off"`). It would need
  Docker inside the gateway container, and no container gets the Docker socket. Commands the
  owner asks for run inside the `openclaw-gateway` container.
- All containers run with `no-new-privileges` and drop all Linux capabilities (Caddy keeps only
  `NET_BIND_SERVICE`). The gateway has CPU, memory and process limits.
- The panel has no Docker access. Only the host-side applier and updater run `docker compose`.
- The gateway API listens on loopback only and requires the gateway token.

## Configuration files

- `/opt/openclaw-vm/.env`: compose-level settings. The installer writes `PANEL_PASSWORD`
  and an empty `PANEL_DOMAIN`; first boot fills in `PANEL_DOMAIN` and, on larger VMs, adds
  `OPENCLAW_GATEWAY_IMAGE` and `OPENCLAW_GATEWAY_MEM`. See `.env.example`.
- `/opt/openclaw-vm/data/.env`: the agent's secrets (provider API keys, bot tokens,
  `OPENCLAW_GATEWAY_TOKEN`), mode 0600.
- `/opt/openclaw-vm/data/openclaw.json`: the agent config the gateway reads. Secrets are
  referenced as `${VAR}` and resolved from `data/.env`.

## Useful commands

Run as root in `/opt/openclaw-vm`:

```bash
docker compose ps                              # container status
docker compose logs -f openclaw-gateway        # agent logs
docker compose run --rm openclaw doctor        # OpenClaw self-check
docker compose run --rm openclaw models list   # models the agent can use
```

## Files

| File | Purpose |
|---|---|
| `docker-compose.yml` | The stack: gateway, panel, Caddy and the CLI sidecar. |
| `Caddyfile` | HTTPS on port 8443 for the panel, reverse proxy to `panel:8080`. |
| `firstboot.sh` | One-time setup on first boot. |
| `openclaw-firstboot.service` | systemd oneshot that runs `firstboot.sh`. |
| `openclaw.json` | Seed agent config. |
| `openclaw.browser.json` | Seed agent config for browser-enabled VMs. |
| `.env.example` | Notes and template for the compose-level `.env`. |
| `autoinstall-snippet.yaml` | Ubuntu autoinstall example: clone this repository, write `.env`, enable the first-boot unit. |
| `applier/apply.sh` | Restarts the gateway after the panel saves a change. |
| `applier/cloudhosting-applier.path`, `applier/cloudhosting-applier.service` | Run `apply.sh` when `data/.apply-request` changes. |
| `applier/update.sh` | The software updater. |
| `applier/cloudhosting-updater.path`, `applier/cloudhosting-updater.service` | Run `update.sh` when `data/.update-request` changes. |
| `00-avots-smoke.sh` | Optional check that an avots.ai API key supports tool calling. Each run uses a small amount of avots balance. |
| `.gitignore` | Keeps `data/`, `.env` and other local files out of git. |

## License

OpenClaw is released under the MIT license; see the upstream repository. This repository does
not contain a license file of its own.
