# openclaw-vm

Setup files for the OpenClaw AI assistant VM from [CloudHosting.lv](https://www.cloudhosting.lv).
Each customer gets their own VM. During installation the VM clones this repository to
`/opt/openclaw-vm`, and on first boot it starts the stack described below.

[OpenClaw](https://github.com/openclaw/openclaw) is an open-source personal AI agent that you
talk to through a messaging bot, for example on Telegram. For its owner it can also run
commands and edit files. Upstream documentation: <https://docs.openclaw.ai>.

## Current release

Release **2026.12.1**, marked as a security update. Full record: `VERSIONS.json`.

| Component | Version | Image (tag and digest) |
|---|---|---|
| OpenClaw gateway | 2026.12.10 | `ghcr.io/openclaw/openclaw:2026.12.10@sha256:83932ec7d86b351263a7670bc2bb15614afbbefcfde7d77dc8189e481ab73e22` |
| OpenClaw gateway, browser VMs | 2026.12.10 | `ghcr.io/openclaw/openclaw:2026.12.10-browser@sha256:ef5b9c7f7fd52d93f7f72718cde5e51fb20b4c13cf8f2430380c6e367b30183d` |
| Setup panel | ai-panel `fb7395b` | `ghcr.io/cloudhostinglv/ai-panel:sha-fb7395b@sha256:9df94c72c519b28de47fef96a00703aca6fa9daa53f508469e3385812c659d08` |
| Caddy | 2.11.9 | `caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0` |

The OpenClaw digests are multi-arch index digests. OpenClaw 2026.12.10 is the upstream stable
release of 2026-12-12; none of the 723 advisories published for OpenClaw up to 2026-12-13
applies to it. The previous pin, 2026.6.1, was affected by 90 of them (49 high, 36 medium,
5 low; the list is in `VERSIONS.json`). Advisories for the OpenClaw iOS app are not counted,
because the VM does not run it.

## What runs on the VM

All services are defined in `docker-compose.yml`; browser VMs add `docker-compose.browser.yml`.

| Service | Image | Role |
|---|---|---|
| `openclaw-gateway` | `ghcr.io/openclaw/openclaw`, pinned | The agent. Connects out to the AI provider and the messaging platform. |
| `panel` | `ghcr.io/cloudhostinglv/ai-panel`, pinned | Setup panel. Writes the agent config. Runs as uid 1000 with no Docker access. |
| `caddy` | `caddy`, pinned | HTTPS for the panel, with a Let's Encrypt certificate. |
| `openclaw` | same image as the gateway | Command-line tool. Not running; started only on demand. Shares the gateway's network and PID namespaces. |

On VMs with at least 6000 MB of RAM, first boot sets `OPENCLAW_VARIANT=browser` in `.env`.
The scripts then add `docker-compose.browser.yml`, which switches the gateway to the `-browser`
image of the same OpenClaw version (Chromium included) and raises its memory limit to 5 GB, and
first boot seeds `openclaw.browser.json`: a browser tool that only the owner can use.

Memory in the 2026-12-13 test (2026.12.10): the base gateway reported about 1.3 GiB RSS
during its start-up maintenance; the browser gateway used about 1.6 GiB with Chromium running
and one page open. The base plan (2 GB RAM) is tight next to the panel, Caddy and the OS.

The seed config does not choose a provider. The client picks one in the panel;
[avots.ai](https://avots.ai) with `anthropic/claude-opus-4.8` is the panel's default.

## Ports

| Port | Listens on | Used for |
|---|---|---|
| 8443 | all interfaces | The setup panel over HTTPS (Caddy). |
| 80 | all interfaces | Let's Encrypt HTTP-01 validation for the panel certificate. |
| 18789 | 127.0.0.1 only | Published for the gateway API, see the note below. |

The messaging bot uses outbound connections (long polling) and needs no inbound port.

Note: the gateway runs with `--bind loopback`, so inside its container it listens on the
container's own loopback. The host port `127.0.0.1:18789` therefore does not reach it
(tested on 2026-12-13: connection reset). Use the CLI sidecar instead
(`docker compose run --rm openclaw ...`, see below). Making the API reachable through an SSH
tunnel would need `--bind lan` inside the container; that has not been decided.

## The panel

Open `https://vps-<third octet>-<fourth octet>.cloudhosting.lv:8443`. For example, a VM whose
IPv4 address ends in `.12.34` uses `https://vps-12-34.cloudhosting.lv:8443`. Log in as `admin`
with the panel password set when the VM was installed.

In the panel you choose the AI provider and paste its API key, add the messaging bot token, and
enter the user ids the agent should answer. The panel saves this to `data/openclaw.json` and
`data/.env` and touches `data/.apply-request`. The host applier (`applier/apply.sh`) then
normalizes `data/openclaw.json` (see "Agent config" below) and restarts the gateway.

## First boot

`openclaw-firstboot.service` runs `firstboot.sh` once. It:

1. picks the variant by RAM and writes `OPENCLAW_VARIANT` and `COMPOSE_FILE` to `.env`;
2. creates `data/` owned by uid 1000 with mode 0700, copies the seed config to
   `data/openclaw.json` if that file does not exist yet, and normalizes it;
3. generates a random 40-character `OPENCLAW_GATEWAY_TOKEN` into `data/.env`;
4. sets `PANEL_DOMAIN` from the VM's IPv4 address if it is empty;
5. pulls the images and starts the stack;
6. installs the applier and updater (`/usr/local/lib/cloudhosting/` and the `cloudhosting-*`
   systemd units);
7. records the installed release in `data/.deploy-version.json` and the first line of
   `data/.update-history.jsonl`, then disables itself.

New VMs clone `main`, so whatever release is on `main` is what new installations get.

## Updates

The client installs updates himself with the **Update software** button in the panel (terms
4.11). The panel touches `data/.update-request`; `cloudhosting-updater.path` then runs
`applier/update.sh` on the host as root:

1. `git fetch` and `git reset --hard origin/main` in `/opt/openclaw-vm`. This brings the compose
   files with the image pins, the seeds and the scripts. `data/`, `.env`, `backups/` and
   `docker-compose.override.yml` are not tracked and stay as they are.
2. If `update.sh` itself changed, the new copy continues the run, so new update logic applies
   in the same run.
3. Reinstalls the applier and updater scripts and units.
4. `.env`: a legacy `OPENCLAW_GATEWAY_IMAGE=...-browser...` line (written by first boot before
   2026.12.1) becomes `OPENCLAW_VARIANT=browser` and is removed; `COMPOSE_FILE` is refreshed.
5. `docker compose pull`. If an image cannot be downloaded, the checkout goes back to the
   previous commit and the running containers are not touched (status `failed`).
6. Stops the gateway and backs up `data/` (without `workspace/`) and `.env` to
   `/opt/openclaw-vm/backups/` (the newest 3 are kept, mode 0600).
7. Normalizes `data/openclaw.json` for the new release.
8. `docker compose up -d --remove-orphans`.
9. Waits up to 5 minutes until the gateway and the panel report healthy. If they do not (or a
   container restarts 3 times), it goes back to the previous commit, moves the failed state
   to `backups/failed-<release>-<time>/`, restores `data/` and `.env` from step 6 and starts the
   previous images again (status `rolled_back`).
10. Writes `data/.deploy-version.json`, appends to `data/.update-history.jsonl`, sets status
    `ok` and removes `data/.update-request`.

A VM installed before 2026.12.1 runs its old `update.sh` on the first press. That copy installs
the new scripts and recreates the containers, but it neither normalizes `data/openclaw.json` nor
converts the legacy browser line, so a configured gateway can fail to start on 2026.12.10 (the
2026.6 shape of `tools.loopDetection` is rejected). A second press runs the new `update.sh` and
finishes the move; so does running `/usr/local/lib/cloudhosting/update.sh` by hand.

Old images are not deleted, so a rollback does not need a download and an older release stays
available. To free disk space, run `docker image prune -a` by hand.

Files the panel can read (owner uid 1000, mode 0644):

| File | Content |
|---|---|
| `data/.deploy-version.json` | `release`, `openclaw`, `security`, `date`, `variant`, `vm_sha`, `vm_short`, `branch`, `images` (the image references of the running containers), `at` |
| `data/.update-status.json` | `state` (`running`, `ok`, `failed`, `rolled_back`), `from`, `to`, `at`, `message` |
| `data/.update-history.jsonl` | one line per first boot and per finished update run: `at`, `result`, `from`, `to`, `from_sha`, `to_sha`, `message` |

The history file shows when each release was installed on the VM, which matters for the
installation deadlines below.

Tested on 2026-12-13 on a test host in throwaway containers: a run without a new release
(13 s), a new release that changed the panel pin and `update.sh` (21 s, the gateway container
was kept, data unchanged), an image that cannot be pulled (status `failed`, containers
untouched), a gateway that does not start (rolled back in 24 s, data restored), a backup that
cannot be written (status `failed`, gateway started again), a second run while one is active
(refused), and a legacy browser `.env` (migrated, gateway on the `-browser` image, browser
tool working).

## Releases and version history

`VERSIONS.json` is the release record. Rules:

- One entry per release, newest first; `current` names the release on this branch. Old entries
  are never edited or removed. Git history, `VERSIONS.json` and the release tags are kept for at
  least 10 years (LV 2026/218.2); keep an offline copy as well (`git bundle create`).
- Release ids are `YYYY.MM.N` with a two-digit month (`2026.12.1`). OpenClaw versions use a
  one-digit month (`2026.6.1`), so the two are easy to tell apart.
- `date` is the day the release reaches `main`, the day it becomes available to clients. Set it
  when merging.
- `security: true` marks a security update. Under terms 4.11 the client installs a security
  update within 7 days and any other release within 14 days of `date` (`installWithinDays`).
- After merging, tag the commit: `git tag release-<id>` and push the tag.

Security-release rule: when a published advisory (OpenClaw GHSA, Caddy, Node.js in the images,
the panel) affects a pinned component, publish a release with `security: true` and list the
advisory ids. Check the OpenClaw advisories at least monthly
(`https://github.com/openclaw/openclaw/security/advisories`). Never pin an OpenClaw version
below 2026.11.4 (or below 2026.10.33 on the 2026.10 line): GHSA-pw3x-g8v8-fvj2 affects
2026.9.2 to 2026.10.32 and 2026.11.1 to 2026.11.3. Upstream also publishes an
`extended-stable` channel (2026.10.x now); once it moves to 2026.12.x it is the better line to
follow, because it gets security backports without feature changes.

### Making a release

1. Resolve the digests of the new tags (anonymous registry API, nothing to log in to):
   ```bash
   tok=$(curl -s 'https://ghcr.io/token?scope=repository:openclaw/openclaw:pull' | jq -r .token)
   curl -sI -H "Authorization: Bearer $tok" \
     -H 'Accept: application/vnd.oci.image.index.v1+json' \
     https://ghcr.io/v2/openclaw/openclaw/manifests/<version> | grep -i docker-content-digest
   ```
   Do the same for `<version>-browser`, `cloudhostinglv/ai-panel:sha-<short>` and Docker Hub
   `library/caddy`. Pin index digests, not per-platform ones.
2. Change the pins in `docker-compose.yml` (gateway and `openclaw` services) and
   `docker-compose.browser.yml` (both services).
3. Add the release to `VERSIONS.json` and set `current`.
4. Test on throwaway containers: `config validate`, `doctor --lint` (0 findings),
   `models list`, `automations list --all` (no automations), `browser start` / `open` /
   `snapshot` on the browser image, a panel save followed by `applier/apply.sh`, and an
   `applier/update.sh` run from the previous release. If upstream changed the config schema,
   update the seeds, `applier/normalize-config.py` and the panel.
5. Merge to `main`, set `date`, tag.

## Agent config

The gateway reads `data/openclaw.json`. Three things write it:

- the seed (`openclaw.json` or `openclaw.browser.json`), copied once on first boot. It is valid
  before onboarding: no provider, no channel and no `${VAR}` other than the gateway token, so
  the gateway starts healthy on a new VM;
- the panel, which rewrites the whole file from its own state on every save. ai-panel
  `fb7395b` still writes the 2026.6 shape;
- `applier/normalize-config.py`, run by first boot, by the applier after each panel save and
  by the updater. It changes only these keys and leaves the rest:

| Key | Value | When |
|---|---|---|
| `$comment` keys | removed (OpenClaw rejects unknown keys) | always |
| `channels.discord.botToken` | renamed to `channels.discord.token`; OpenClaw has no `botToken` key for Discord, so the panel's Discord config would make the whole file invalid | always |
| `tools.loopDetection` | only `enabled` kept; the other keys are invalid since 2026.10 | always |
| `tools.toolsBySender` | array values become `{"deny": [...]}`; untyped keys become `id:<key>`; `"*"` denies `group:runtime`, `write`, `edit`, `apply_patch`, `group:automation`, `group:nodes`, `browser`; each `allowFrom` id gets `"channel:<channel>:<id>": {}` | always |
| `commands.ownerAllowFrom` | every `allowFrom` id as `<channel>:<id>` | always |
| `tools.deny`, `tools.alsoAllow`, `browser.*` | base VM: `browser` denied, `browser.enabled: false`; browser VM: `alsoAllow: ["browser"]`, `enabled`, `headless`, `noSandbox: true` | always |
| `browser.extensionRelay.allowLegacyAuth` | `false` | always |
| `agents.defaults.modelPolicy.allow` | includes every key of `agents.defaults.models` | always |
| `update.checkOnStart` | `false` (the image is updated with the panel button, not from inside) | if missing |
| `telemetry.enabled` | `false` | if missing |
| `plugins.entries.memory-core.config.dreaming.enabled` | `false` | if missing |
| `tools.elevated.enabled`, `agents.defaults.sandbox.workspaceAccess` | `false`, `"none"` | if missing |

It needs `python3` on the host (part of Ubuntu Server). Without it, the applier logs a warning
and the gateway still starts, but without the keys above.

### Heartbeat and background runs

OpenClaw 2026.12.x has no `agents.defaults.heartbeat` setting any more (it was moved to
automations in 2026.11.5, and setting the old key makes the config invalid). A gateway started
with our config creates no heartbeat job; `health` shows "Heartbeat interval: disabled". The
other background run that used the client's API key is the memory "dreaming" job (daily
03:00); it is off by default (table above). With both, `automations list --all` shows "No
automations" until the client creates one himself.

### Changes needed in ai-panel

The panel is a separate repository and image. Until it writes the keys above itself, the
normalizer covers them. What the panel should change:

1. `writeConfig()` in `adapters/openclaw.js`: write the canonical 2026.12 shape:
   `tools.loopDetection: {enabled: true}` only; `tools.toolsBySender` with
   `"channel:<type>:<id>": {}` for every id of `channels.<type>.allowFrom` and
   `"*": {deny: ["group:runtime", "write", "edit", "apply_patch", "group:automation", "group:nodes", "browser"]}`;
   `commands.ownerAllowFrom: ["<type>:<id>", ...]`;
   `agents.defaults.modelPolicy.allow` next to `agents.defaults.models`;
   `agents.defaults.sandbox: {mode: "off", workspaceAccess: "none"}`;
   `update: {checkOnStart: false}`, `telemetry: {enabled: false}`,
   `plugins.entries["memory-core"].config.dreaming.enabled: false`;
   and the browser block from the new `OPENCLAW_VARIANT` environment variable (compose passes
   `base` or `browser`): for `browser`, `tools.deny: ["canvas"]`, `tools.alsoAllow: ["browser"]`,
   `browser: {enabled: true, headless: true, noSandbox: true, extensionRelay: {allowLegacyAuth: false}}`;
   otherwise `browser` stays in `tools.deny` and `browser.enabled: false`.
   For Discord write `channels.discord.token`, not `botToken` (Telegram keeps `botToken`);
   `botToken` under `channels.discord` fails validation on 2026.6.1 and 2026.12.10 alike.
   Without the `channel:` entries the owner gets the `"*"` restrictions like a stranger and
   cannot run commands or write files (verified on 2026.6.1 and 2026.12.10).
2. Access requests: OpenClaw 2026.10 and later store pairing requests in SQLite
   (`data/state/openclaw.sqlite`), not in `data/credentials/<channel>-pairing.json`, so
   `listPairing()` always returns an empty list. Read them from the database or hide the card.
3. `/api/version`: compare releases, not commit SHAs. Read `release` from
   `data/.deploy-version.json` and `current` (with `date`, `security`, `installWithinDays`,
   `notes`) from `https://raw.githubusercontent.com/cloudhostinglv/openclaw-vm/main/VERSIONS.json`.
   Show the release, the OpenClaw version, whether it is a security update and the date by which
   it should be installed. Today any commit to `main` (a README change too) shows "update
   available".
4. Stop comparing `PANEL_VERSION` with the latest ai-panel commit: the panel image is pinned by
   the VM release, so a newer ai-panel commit cannot be installed until a VM release pins it.
5. After the button is pressed, poll `data/.update-status.json` and show `message`; the panel
   container itself is recreated when its pin changes, so expect a short disconnect.
6. CI: keep every `sha-<short>` image tag in the registry; releases and rollbacks refer to them.

## Security model

- The agent answers only the user ids listed in the channel's `allowFrom`. Those ids get no
  per-sender tool restriction and are the owners (`commands.ownerAllowFrom`).
- Any other sender, and runs without a sender (cron, CLI), fall under `tools.toolsBySender["*"]`:
  no `exec`, `process`, `code_execution`, `secrets`, `write`, `edit`, `apply_patch`, automations,
  gateway or plugin changes, nodes or browser. OpenClaw also never gives cron and gateway tools
  to non-owners.
- `canvas` is denied for everyone. `browser` is denied for everyone on base VMs and owner-only on
  browser VMs. Elevated exec is off.
- OpenClaw's own tool sandbox is off (`agents.defaults.sandbox.mode: "off"`). Every backend
  (docker, podman, ssh, openshell, crabbox) needs a runtime outside the gateway, and no container
  gets the Docker socket. Commands the owner asks for run inside the `openclaw-gateway` container.
- All containers run with `no-new-privileges` and drop all Linux capabilities (Caddy keeps only
  `NET_BIND_SERVICE`). The gateway has CPU, memory and process limits. Chromium runs with
  `noSandbox` because its own sandbox needs capabilities the container does not have.
- The panel has no Docker access. Only the host-side applier and updater run `docker compose`.
- The gateway API listens on the container's loopback only and requires the gateway token.
- Telemetry is off (`telemetry.enabled: false` and `DO_NOT_TRACK=1`).
- `openclaw security audit` on this config reports one warning, `gateway.trusted_proxies_missing`,
  which only matters if the Control UI is put behind a reverse proxy; we do not do that.

## Configuration files

- `/opt/openclaw-vm/.env`: compose-level settings. The installer writes `PANEL_PASSWORD` and
  an empty `PANEL_DOMAIN`; first boot fills in `PANEL_DOMAIN`, `OPENCLAW_VARIANT` and
  `COMPOSE_FILE`. Image pins are never set here. See `.env.example`.
- `/opt/openclaw-vm/data/.env`: the agent's secrets (provider API keys, bot tokens,
  `OPENCLAW_GATEWAY_TOKEN`), mode 0600.
- `/opt/openclaw-vm/data/openclaw.json`: the agent config the gateway reads. Secrets are
  referenced as `${VAR}` and resolved from `data/.env`.
- `/opt/openclaw-vm/docker-compose.override.yml` (optional, not in git): local compose changes
  that survive updates. The scripts and `COMPOSE_FILE` include it when it exists.

## Useful commands

Run as root in `/opt/openclaw-vm`. `COMPOSE_FILE` in `.env` makes plain `docker compose` use the
same files as the scripts.

```bash
docker compose ps                                   # container status
docker compose logs -f openclaw-gateway             # agent logs
docker compose run --rm openclaw doctor --lint      # OpenClaw self-check
docker compose run --rm openclaw models list        # models the agent can use
docker compose run --rm openclaw automations list --all
docker compose run --rm openclaw health
cat data/.deploy-version.json data/.update-status.json
/usr/local/lib/cloudhosting/update.sh               # the same as the panel button
```

## Files

| File | Purpose |
|---|---|
| `VERSIONS.json` | Release record: current release, pins, security flag, notes, fixed advisories. |
| `docker-compose.yml` | The stack: gateway, panel, Caddy and the CLI sidecar, with the image pins. |
| `docker-compose.browser.yml` | Browser VMs: the `-browser` gateway image and its memory limit. |
| `Caddyfile` | HTTPS on port 8443 for the panel, reverse proxy to `panel:8080`. |
| `firstboot.sh` | One-time setup on first boot. |
| `openclaw-firstboot.service` | systemd oneshot that runs `firstboot.sh`. |
| `openclaw.json` | Seed agent config. |
| `openclaw.browser.json` | Seed agent config for browser VMs. |
| `.env.example` | Notes and template for the compose-level `.env`. |
| `autoinstall-snippet.yaml` | Ubuntu autoinstall example: clone this repository, write `.env`, enable the first-boot unit. |
| `applier/common.sh` | Helpers shared by the scripts: `.env` lines, variant, compose file list, normalizer call. |
| `applier/normalize-config.py` | Brings `data/openclaw.json` to the shape this release expects. |
| `applier/apply.sh` | After a panel save: normalizes the config and restarts the gateway. |
| `applier/cloudhosting-applier.path`, `applier/cloudhosting-applier.service` | Run `apply.sh` when `data/.apply-request` changes. |
| `applier/update.sh` | The software updater. |
| `applier/cloudhosting-updater.path`, `applier/cloudhosting-updater.service` | Run `update.sh` when `data/.update-request` changes. |
| `00-avots-smoke.sh` | Optional check that an avots.ai API key supports tool calling. Each run uses a small amount of avots balance. |
| `.gitignore` | Keeps `data/`, `.env`, `backups/` and other local files out of git. |

## License

OpenClaw is released under the MIT license; see the upstream repository. This repository does
not contain a license file of its own.
