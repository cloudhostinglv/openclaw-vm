#!/usr/bin/env bash
# firstboot.sh: one-shot first-real-boot provisioning for the OpenClaw per-client VM.
#
# Runs ONCE via openclaw-firstboot.service (installed by the autoinstall snippet).
# Idempotent; disables itself at the end. Brings up the full stack:
#   openclaw-gateway (agent) + panel (CloudHosting setup UI) + caddy (TLS for the panel).
#
# Steps:
#   0. RAM gate: OPENCLAW_VARIANT=browser|base into .env (+ the managed COMPOSE_FILE line).
#   1. Ensure ./data (+ workspace, auth-profile-secrets) owned by the agent uid:gid, mode 0700.
#   2. Seed openclaw.json into ./data if absent (the gateway reads ~/.openclaw/openclaw.json),
#      then normalize it (applier/normalize-config.py, no-op on a fresh seed).
#   3. Generate OPENCLAW_GATEWAY_TOKEN into ./data/.env if absent (openclaw.json refs it).
#   4. Derive PANEL_DOMAIN from the primary IPv4 if blank.
#   5. docker compose pull && up -d (image pins: docker-compose.yml, plus
#      docker-compose.browser.yml on browser VMs).
#   6. Install + enable the host-side applier and updater (systemd path+service).
#   7. Record the installed release (data/.deploy-version.json), disable this oneshot.
#
# Absolute paths (/opt/openclaw-vm) so this works regardless of cwd.

set -euo pipefail

APP_DIR="/opt/openclaw-vm"
DATA_DIR="${APP_DIR}/data"
ENV_FILE="${APP_DIR}/.env"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
APPLIER_SRC="${APP_DIR}/applier"
APPLIER_LIB="/usr/local/lib/cloudhosting"
PANEL_ENV="/etc/cloudhosting-panel.env"

log() { printf '[firstboot %s] %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { printf '[firstboot ERROR] %s\n' "$*" >&2; exit 1; }

cd "${APP_DIR}" || die "missing ${APP_DIR}"

# --- Load compose-level .env (PANEL_DOMAIN etc.); OPENCLAW_UID/GID overridable -----
# shellcheck disable=SC1090
[ -f "${ENV_FILE}" ] && set -a && . "${ENV_FILE}" && set +a || true

OPENCLAW_UID="${OPENCLAW_UID:-1000}"   # the image's node user
OPENCLAW_GID="${OPENCLAW_GID:-1000}"

# .env may carry the managed COMPOSE_FILE list from an earlier run; the helpers expect
# the base file here and add the others themselves.
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"

# Shared helpers (env_get/env_set, variant, compose file list, config normalizer).
PROJECT_DIR="${APP_DIR}"
# shellcheck source=applier/common.sh
. "${APPLIER_SRC}/common.sh"

# --- 0. RAM gate: enable the browser tool only on VMs with headroom for Chromium ----
# Big VM (>= BROWSER_MIN_MB total RAM) -> OPENCLAW_VARIANT=browser: the scripts add
# docker-compose.browser.yml (the '-browser' gateway image, 5g memory limit) and seed
# openclaw.browser.json (owner-only browser). Small VM -> base image, browser denied.
# Only the variant is stored in .env; the image pins stay in the tracked compose files,
# so an update moves browser VMs too.
BROWSER_MIN_MB="${BROWSER_MIN_MB:-6000}"
MEM_MB="$(awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
CONFIG_SRC="openclaw.json"
if [ -n "$(env_get OPENCLAW_VARIANT)" ]; then
  log "OPENCLAW_VARIANT already set: $(oc_variant)"
elif [ "${MEM_MB}" -ge "${BROWSER_MIN_MB}" ] && [ -f "${APP_DIR}/docker-compose.browser.yml" ]; then
  log "RAM ${MEM_MB} MB >= ${BROWSER_MIN_MB} MB: enabling owner-only browser tool"
  env_set OPENCLAW_VARIANT browser
else
  log "RAM ${MEM_MB} MB < ${BROWSER_MIN_MB} MB: base image, browser disabled"
  env_set OPENCLAW_VARIANT base
fi
[ "$(oc_variant)" = browser ] && [ -f "${APP_DIR}/openclaw.browser.json" ] && CONFIG_SRC="openclaw.browser.json"
# Also drops a legacy OPENCLAW_GATEWAY_IMAGE line and writes COMPOSE_FILE for manual use.
oc_migrate_env
chmod 0600 "${ENV_FILE}"

# --- 1. Shared data dir + subdirs: owner = agent uid:gid (panel runs as it too) -----
log "Ensuring ${DATA_DIR} (owner ${OPENCLAW_UID}:${OPENCLAW_GID})"
mkdir -p "${DATA_DIR}/workspace" "${DATA_DIR}/auth-profile-secrets"
chown -R "${OPENCLAW_UID}:${OPENCLAW_GID}" "${DATA_DIR}"
# 0700: only uid 1000 (gateway + panel) and root; `openclaw security audit` flags wider modes.
chmod 0700 "${DATA_DIR}"

# --- 2. Seed openclaw.json the gateway reads (don't clobber an existing one) ---------
if [ -f "${APP_DIR}/${CONFIG_SRC}" ] && [ ! -f "${DATA_DIR}/openclaw.json" ]; then
  log "Seeding ${CONFIG_SRC} into data dir as openclaw.json"
  cp "${APP_DIR}/${CONFIG_SRC}" "${DATA_DIR}/openclaw.json"
  chown "${OPENCLAW_UID}:${OPENCLAW_GID}" "${DATA_DIR}/openclaw.json"
  chmod 0600 "${DATA_DIR}/openclaw.json"
fi
oc_normalize_config "${DATA_DIR}/openclaw.json"

# --- 3. Generate the gateway token into ./data/.env if absent -----------------------
# openclaw.json references ${OPENCLAW_GATEWAY_TOKEN}; OpenClaw resolves it from
# ~/.openclaw/.env. The panel preserves this key on every rewrite.
touch "${DATA_DIR}/.env"
if ! grep -q '^OPENCLAW_GATEWAY_TOKEN=' "${DATA_DIR}/.env" 2>/dev/null; then
  TOKEN="$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 40)"
  printf 'OPENCLAW_GATEWAY_TOKEN=%s\n' "${TOKEN}" >> "${DATA_DIR}/.env"
  log "Generated OPENCLAW_GATEWAY_TOKEN"
fi
chown "${OPENCLAW_UID}:${OPENCLAW_GID}" "${DATA_DIR}/.env"
chmod 0600 "${DATA_DIR}/.env"

# --- 4. Derive PANEL_DOMAIN from the primary IPv4 if blank --------------------------
if [ -z "${PANEL_DOMAIN:-}" ]; then
  IP="$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oE 'src [0-9.]+' | awk '{print $2}' | head -n1)"
  [ -n "${IP}" ] || IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
  [ -n "${IP}" ] || die "could not determine primary IPv4 to derive PANEL_DOMAIN"
  O3="$(printf '%s' "${IP}" | cut -d. -f3)"
  O4="$(printf '%s' "${IP}" | cut -d. -f4)"
  PANEL_DOMAIN="vps-${O3}-${O4}.cloudhosting.lv"
  log "Derived PANEL_DOMAIN=${PANEL_DOMAIN} from IP ${IP}"
  if grep -q '^PANEL_DOMAIN=' "${ENV_FILE}" 2>/dev/null; then
    sed -i "s|^PANEL_DOMAIN=.*|PANEL_DOMAIN=${PANEL_DOMAIN}|" "${ENV_FILE}"
  else
    printf 'PANEL_DOMAIN=%s\n' "${PANEL_DOMAIN}" >> "${ENV_FILE}"
  fi
  export PANEL_DOMAIN
else
  log "PANEL_DOMAIN already set: ${PANEL_DOMAIN}"
fi

# --- 5. Pull + start the stack ------------------------------------------------------
log "docker compose pull ($(oc_compose_files))"
oc_compose pull
log "docker compose up -d"
oc_compose up -d

# --- 6. Install the host-side applier + software updater -----------------------------
log "Installing applier + updater units"
install -d -m 0755 "${APPLIER_LIB}"
install -m 0755 "${APPLIER_SRC}/apply.sh"  "${APPLIER_LIB}/apply.sh"
install -m 0755 "${APPLIER_SRC}/update.sh" "${APPLIER_LIB}/update.sh"
cp "${APPLIER_SRC}/cloudhosting-applier.path"    /etc/systemd/system/
cp "${APPLIER_SRC}/cloudhosting-applier.service" /etc/systemd/system/
cp "${APPLIER_SRC}/cloudhosting-updater.path"    /etc/systemd/system/
cp "${APPLIER_SRC}/cloudhosting-updater.service" /etc/systemd/system/
cat > "${PANEL_ENV}" <<EOF
PRODUCT=openclaw
COMPOSE_FILE=${COMPOSE_FILE}
COMPOSE_PROJECT_DIR=${APP_DIR}
REPO_DIR=${APP_DIR}
DATA_DIR=${DATA_DIR}
UPDATE_BRANCH=main
EOF
chmod 0644 "${PANEL_ENV}"
systemctl daemon-reload
systemctl enable --now cloudhosting-applier.path
systemctl enable --now cloudhosting-updater.path
log "Applier watching ${DATA_DIR}/.apply-request; updater watching ${DATA_DIR}/.update-request"
# Record the installed release (VERSIONS.json "current" + running image refs) so the
# panel shows it right away.
"${APPLIER_LIB}/update.sh" --stamp-only || log "WARN: initial version stamp failed"

# --- 7. Disable this oneshot --------------------------------------------------------
log "Disabling openclaw-firstboot.service (provisioning complete)"
systemctl disable openclaw-firstboot.service 2>/dev/null || true

log "First boot complete. Panel: https://${PANEL_DOMAIN}:8443"
