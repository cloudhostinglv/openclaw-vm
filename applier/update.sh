#!/usr/bin/env bash
# update.sh: host-side SOFTWARE UPDATER for the OpenClaw VM (panel "Update software").
#
# The panel (UNPRIVILEGED) can only `touch <data>/.update-request`; the systemd path
# unit cloudhosting-updater.path then runs this script ON THE HOST. One run brings the
# VM to the release on <branch> of the VM repository (VERSIONS.json "current"):
#
#   1. git fetch + reset --hard origin/<branch>    compose files with the image pins,
#                                                  seeds, scripts. data/ and .env are
#                                                  gitignored and stay as they are.
#   2. if update.sh itself changed: exec the new copy, so new update logic applies now
#   3. reinstall the applier/updater scripts + systemd units
#   4. .env: legacy OPENCLAW_GATEWAY_IMAGE line -> OPENCLAW_VARIANT; refresh COMPOSE_FILE
#   5. docker compose pull                         on failure: back to the old commit,
#                                                  running containers untouched -> "failed"
#   6. stop the gateway, back up data/ (without workspace/) and .env to backups/
#   7. normalize data/openclaw.json for the new release (applier/normalize-config.py)
#   8. docker compose up -d                        recreates what changed
#   9. wait until gateway + panel are healthy      on failure: old commit, data/ and .env
#                                                  restored from step 6, previous images
#                                                  started again -> "rolled_back"
#  10. stamp data/.deploy-version.json, append data/.update-history.jsonl, status "ok",
#      remove data/.update-request
#
# Old images are NOT deleted: a rollback needs them and the client may need an older
# release. Clean up by hand with `docker image prune -a` if disk space runs short.
#
# Files the panel (uid 1000) can read, all in data/:
#   .deploy-version.json  {"release","openclaw","security","date","variant","vm_sha","vm_short",
#                          "branch","images":{"gateway","panel","caddy"},"at"}
#   .update-status.json   {"state":"running|ok|failed|rolled_back","from","to","at","message"}
#   .update-history.jsonl one JSON line per finished run (install dates of each release)
#
# Config: /etc/cloudhosting-panel.env (PRODUCT, COMPOSE_FILE, DATA_DIR, REPO_DIR,
# COMPOSE_PROJECT_DIR, UPDATE_BRANCH). Test runs outside a VM: also set APPLIER_LIB,
# SYSTEMD_DIR and UPDATE_LOCK_FILE so nothing is installed into the host.
#
# `update.sh --stamp-only` records the current version and changes nothing (firstboot).

set -Eeuo pipefail

ENV_FILE="${PANEL_APPLIER_ENV:-/etc/cloudhosting-panel.env}"
# shellcheck disable=SC1090
[ -f "${ENV_FILE}" ] && . "${ENV_FILE}"

PRODUCT="${PRODUCT:-openclaw}"
COMPOSE_FILE="${COMPOSE_FILE:-/opt/${PRODUCT}-vm/docker-compose.yml}"
REPO_DIR="${REPO_DIR:-$(dirname "${COMPOSE_FILE}")}"
DATA_DIR="${DATA_DIR:-${REPO_DIR}/data}"
PROJECT_DIR="${COMPOSE_PROJECT_DIR:-${REPO_DIR}}"
BRANCH="${UPDATE_BRANCH:-main}"
APPLIER_LIB="${APPLIER_LIB:-/usr/local/lib/cloudhosting}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
LOCK_FILE="${UPDATE_LOCK_FILE:-/run/lock/cloudhosting-update.lock}"
BACKUP_DIR="${UPDATE_BACKUP_DIR:-${REPO_DIR}/backups}"
HEALTH_TIMEOUT="${UPDATE_HEALTH_TIMEOUT:-300}"
KEEP_BACKUPS="${UPDATE_KEEP_BACKUPS:-3}"
STATUS_FILE="${DATA_DIR}/.update-status.json"
VERSION_FILE="${DATA_DIR}/.deploy-version.json"
HISTORY_FILE="${DATA_DIR}/.update-history.jsonl"
PANEL_UID=1000
PANEL_GID=1000
# updater bookkeeping in data/: never backed up, restored or moved by a rollback
KEEP_IN_DATA=(workspace .update-request .update-status.json .update-history.jsonl .deploy-version.json .apply-request)

log() { printf '[updater %s] %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { printf '[updater ERROR] %s\n' "$*" >&2; exit 1; }
now() { date -u +%FT%TZ; }
git_() { git -c safe.directory="${REPO_DIR}" -C "${REPO_DIR}" "$@"; }
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  s="${s//$'\n'/ }"; s="${s//$'\r'/ }"; s="${s//$'\t'/ }"
  printf '%s' "${s}"
}
give_to_panel() {   # the panel runs as uid 1000 and reads these files
  chown "${PANEL_UID}:${PANEL_GID}" "$1" 2>/dev/null || true
  chmod 0644 "$1" 2>/dev/null || true
}

load_common() {
  [ -f "${REPO_DIR}/applier/common.sh" ] || return 1
  # shellcheck source=common.sh
  . "${REPO_DIR}/applier/common.sh"
}

# "release|openclaw|security|date" of VERSIONS.json "current" in the checkout
release_info() {
  local f="${REPO_DIR}/VERSIONS.json" cur
  if [ ! -f "${f}" ]; then printf 'unknown|unknown|false|\n'; return 0; fi
  if command -v python3 >/dev/null 2>&1 && python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
cur = d.get("current") or "unknown"
r = next((x for x in d.get("releases", []) if x.get("release") == cur), {})
print("%s|%s|%s|%s" % (cur, r.get("openclaw", "unknown"), "true" if r.get("security") else "false", r.get("date", "")))
' "${f}" 2>/dev/null; then
    return 0
  fi
  cur="$(grep -m1 -oE '"current"[[:space:]]*:[[:space:]]*"[^"]*"' "${f}" | sed -E 's/.*"([^"]*)"$/\1/' || true)"
  printf '%s|unknown|false|\n' "${cur:-unknown}"
}
release_id() { local r; r="$(release_info)"; printf '%s\n' "${r%%|*}"; }

running_image() {   # configured image reference of the running container of service $1
  local cid
  cid="$(oc_compose ps -q "$1" 2>/dev/null | head -n 1 || true)"
  [ -n "${cid}" ] && docker inspect -f '{{.Config.Image}}' "${cid}" 2>/dev/null || true
}

stamp_version() {
  local sha short rel ocv sec rdate tmp
  sha="$(git_ rev-parse HEAD 2>/dev/null || echo unknown)"
  short="$(git_ rev-parse --short HEAD 2>/dev/null || echo unknown)"
  IFS='|' read -r rel ocv sec rdate <<< "$(release_info)"
  mkdir -p "${DATA_DIR}"
  tmp="$(mktemp "${VERSION_FILE}.XXXXXX")"
  printf '{"release":"%s","openclaw":"%s","security":%s,"date":"%s","variant":"%s","vm_sha":"%s","vm_short":"%s","branch":"%s","images":{"gateway":"%s","panel":"%s","caddy":"%s"},"at":"%s"}\n' \
    "$(json_escape "${rel}")" "$(json_escape "${ocv}")" "${sec}" "$(json_escape "${rdate}")" \
    "$(oc_variant)" "${sha}" "${short}" "$(json_escape "${BRANCH}")" \
    "$(json_escape "$(running_image openclaw-gateway)")" "$(json_escape "$(running_image panel)")" \
    "$(json_escape "$(running_image caddy)")" "$(now)" > "${tmp}"
  mv -f "${tmp}" "${VERSION_FILE}"
  give_to_panel "${VERSION_FILE}"
}

FROM_REL="${UPDATE_FROM_REL:-unknown}"
TO_REL="${UPDATE_TO_REL:-}"
write_status() {   # write_status STATE MESSAGE
  local tmp
  mkdir -p "${DATA_DIR}"
  tmp="$(mktemp "${STATUS_FILE}.XXXXXX")"
  printf '{"state":"%s","from":"%s","to":"%s","at":"%s","message":"%s"}\n' \
    "$1" "$(json_escape "${FROM_REL}")" "$(json_escape "${TO_REL}")" "$(now)" "$(json_escape "$2")" > "${tmp}"
  mv -f "${tmp}" "${STATUS_FILE}"
  give_to_panel "${STATUS_FILE}"
}
finish() {   # finish STATE MESSAGE: final status + one history line
  write_status "$1" "$2"
  printf '{"at":"%s","result":"%s","from":"%s","to":"%s","from_sha":"%s","to_sha":"%s","message":"%s"}\n' \
    "$(now)" "$1" "$(json_escape "${FROM_REL}")" "$(json_escape "${TO_REL}")" "${OLD_SHA:-}" \
    "$(git_ rev-parse HEAD 2>/dev/null || true)" "$(json_escape "$2")" >> "${HISTORY_FILE}"
  give_to_panel "${HISTORY_FILE}"
  rm -f "${DATA_DIR}/.update-request" 2>/dev/null || true
  log "Result: $1. $2"
}

install_scripts() {
  [ -d "${REPO_DIR}/applier" ] || return 0
  install -d -m 0755 "${APPLIER_LIB}"
  local s
  for s in update.sh apply.sh; do
    [ -f "${REPO_DIR}/applier/${s}" ] && install -m 0755 "${REPO_DIR}/applier/${s}" "${APPLIER_LIB}/${s}"
  done
  install -d -m 0755 "${SYSTEMD_DIR}"
  cp "${REPO_DIR}/applier/"cloudhosting-*.path "${REPO_DIR}/applier/"cloudhosting-*.service "${SYSTEMD_DIR}/" 2>/dev/null || true
  if [ "${SYSTEMD_DIR}" = /etc/systemd/system ]; then systemctl daemon-reload 2>/dev/null || true; fi
}

# Health of the long-running services. Gateway + panel have a healthcheck and must be
# "healthy"; caddy has none and must be running. A container that restarted 3 times
# (crash loop, e.g. a config the new gateway rejects with exit 78) fails at once.
LAST_HEALTH=""
wait_healthy() {
  local deadline svc cid st rc ok
  deadline=$(( $(date +%s) + HEALTH_TIMEOUT ))
  while :; do
    ok=1; LAST_HEALTH=""
    for svc in openclaw-gateway panel caddy; do
      cid="$(oc_compose ps -q "${svc}" 2>/dev/null | head -n 1 || true)"
      if [ -z "${cid}" ]; then
        st=missing; rc=0
      else
        st="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else if .State.Running}}running{{else}}{{.State.Status}}{{end}}' "${cid}" 2>/dev/null || echo missing)"
        rc="$(docker inspect -f '{{.RestartCount}}' "${cid}" 2>/dev/null || echo 0)"
      fi
      LAST_HEALTH="${LAST_HEALTH} ${svc}=${st}(restarts ${rc})"
      case "${st}" in healthy|running) ;; *) ok=0 ;; esac
      if [ "${rc:-0}" -ge 3 ]; then return 1; fi
    done
    [ "${ok}" = 1 ] && return 0
    [ "$(date +%s)" -ge "${deadline}" ] && return 1
    sleep 5
  done
}

BACKUP_FILE=""
backup_data() {
  local stamp ex=() k
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  install -d -m 0700 "${BACKUP_DIR}"
  BACKUP_FILE="${BACKUP_DIR}/data-${FROM_REL}-${stamp}.tgz"
  for k in "${KEEP_IN_DATA[@]}"; do ex+=("--exclude=./${k}"); done
  # tar exit 1 = "some files changed while reading": acceptable, the gateway is stopped
  tar -czf "${BACKUP_FILE}" -C "${DATA_DIR}" "${ex[@]}" . || [ $? -eq 1 ] || return 1
  chmod 0600 "${BACKUP_FILE}"
  if [ -f "${PROJECT_DIR}/.env" ]; then
    install -m 0600 "${PROJECT_DIR}/.env" "${BACKUP_FILE%.tgz}.env"
  fi
  # keep the newest KEEP_BACKUPS pre-update snapshots
  ls -1t "${BACKUP_DIR}"/data-*.tgz 2>/dev/null | tail -n +"$((KEEP_BACKUPS + 1))" | while read -r old; do
    rm -f "${old}" "${old%.tgz}.env"
  done
  log "Backed up data/ (without workspace/) and .env to ${BACKUP_FILE}"
}

restore_data() {
  local failed name skip k
  [ -n "${BACKUP_FILE}" ] && [ -f "${BACKUP_FILE}" ] || { log "WARN: no backup to restore"; return 1; }
  failed="${BACKUP_DIR}/failed-${TO_REL:-unknown}-$(date -u +%Y%m%dT%H%M%SZ)"
  install -d -m 0700 "${failed}"
  # move (never delete) what the failed release left, so support can look at it
  for name in "${DATA_DIR}"/* "${DATA_DIR}"/.[!.]* "${DATA_DIR}"/..?*; do
    [ -e "${name}" ] || [ -L "${name}" ] || continue
    skip=0
    for k in "${KEEP_IN_DATA[@]}"; do [ "$(basename "${name}")" = "${k}" ] && skip=1; done
    [ "${skip}" = 1 ] || mv "${name}" "${failed}/"
  done
  tar -xzf "${BACKUP_FILE}" -C "${DATA_DIR}"
  if [ -f "${BACKUP_FILE%.tgz}.env" ]; then
    install -m 0600 "${BACKUP_FILE%.tgz}.env" "${PROJECT_DIR}/.env"
  fi
  log "Restored data/ and .env from ${BACKUP_FILE}; the failed state is in ${failed}"
}

rollback() {   # rollback REASON
  local reason="$1"
  trap - ERR
  set +e
  log "Rolling back to ${OLD_SHA:0:7} (release ${FROM_REL}): ${reason}"
  write_status running "Release ${TO_REL} did not start (${reason}). Restoring release ${FROM_REL}."
  oc_compose stop openclaw-gateway panel
  git_ reset --hard --quiet "${OLD_SHA}"
  load_common
  install_scripts
  restore_data
  oc_compose up -d --remove-orphans
  if wait_healthy; then
    stamp_version
    finish rolled_back "Release ${TO_REL} did not start (${reason}); release ${FROM_REL} was restored with its data."
  else
    finish failed "Release ${TO_REL} did not start (${reason}) and release ${FROM_REL} did not start again either:${LAST_HEALTH}. Contact support."
  fi
  exit 1
}

STAGE=init
on_err() {
  local line="$1"
  trap - ERR
  set +e
  case "${STAGE}" in
    init)
      finish failed "Update stopped at line ${line} before anything was changed." ;;
    fetched|installed|pulled)
      git_ reset --hard --quiet "${OLD_SHA}"
      load_common; install_scripts; oc_migrate_env
      finish failed "Update stopped at line ${line}; the previous release ${FROM_REL} is still running." ;;
    *)
      rollback "updater error at line ${line}" ;;
  esac
  exit 1
}

# ---------------------------------------------------------------------------------
command -v git >/dev/null 2>&1 || die "git not found on host."
[ -d "${REPO_DIR}/.git" ] || die "no git checkout at ${REPO_DIR}."
load_common || die "missing ${REPO_DIR}/applier/common.sh"

if [ "${1:-}" = "--stamp-only" ]; then
  stamp_version
  if [ ! -s "${HISTORY_FILE}" ]; then   # first boot: the install date of the first release
    printf '{"at":"%s","result":"installed","from":"","to":"%s","from_sha":"","to_sha":"%s","message":"First boot."}\n' \
      "$(now)" "$(json_escape "$(release_id)")" "$(git_ rev-parse HEAD 2>/dev/null || true)" >> "${HISTORY_FILE}"
    give_to_panel "${HISTORY_FILE}"
  fi
  log "Stamped deploy version $(release_id) ($(git_ rev-parse --short HEAD)) from ${REPO_DIR}."
  exit 0
fi

command -v docker >/dev/null 2>&1 || die "docker not found on host."
docker compose version >/dev/null 2>&1 || die "docker compose v2 required."
[ -f "${COMPOSE_FILE}" ] || die "COMPOSE_FILE not found: ${COMPOSE_FILE}."

if [ -z "${UPDATE_REEXEC:-}" ]; then
  exec 9>"${LOCK_FILE}"
  flock -n 9 || die "another update is already running."
  OLD_SHA="$(git_ rev-parse HEAD)"
  FROM_REL="$(release_id)"
fi
OLD_SHA="${OLD_SHA:-${UPDATE_OLD_SHA:-}}"
trap 'on_err ${LINENO}' ERR

if [ -z "${UPDATE_REEXEC:-}" ]; then
  log "PRODUCT=${PRODUCT} repo=${REPO_DIR} branch=${BRANCH} current=${FROM_REL} (${OLD_SHA:0:7})"
  write_status running "Downloading the release information."
  if ! git_ fetch --quiet origin "+refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}"; then
    finish failed "Could not reach the update repository; nothing was changed."
    exit 1
  fi
  git_ reset --hard --quiet "origin/${BRANCH}"
  STAGE=fetched
  if ! cmp -s "${BASH_SOURCE[0]}" "${REPO_DIR}/applier/update.sh"; then
    log "update.sh changed in this release; continuing with the new copy."
    export UPDATE_REEXEC=1 UPDATE_OLD_SHA="${OLD_SHA}" UPDATE_FROM_REL="${FROM_REL}"
    exec bash "${REPO_DIR}/applier/update.sh" "$@"
  fi
fi
STAGE=fetched

load_common
TO_REL="$(release_id)"
NEW_SHA="$(git_ rev-parse HEAD)"
log "Target release ${TO_REL} ($(git_ rev-parse --short HEAD)), previous ${FROM_REL} (${OLD_SHA:0:7})"
write_status running "Installing release ${TO_REL}."

install_scripts
oc_migrate_env
STAGE=installed
log "Variant $(oc_variant); compose files $(oc_compose_files)"

log "Pulling images..."
if ! oc_compose pull --quiet; then
  trap - ERR
  set +e
  git_ reset --hard --quiet "${OLD_SHA}"
  load_common; install_scripts; oc_migrate_env
  finish failed "Could not download the images of release ${TO_REL}; release ${FROM_REL} is still running and nothing was changed."
  exit 1
fi
STAGE=pulled

oc_compose stop openclaw-gateway
STAGE=stopped
if ! backup_data; then
  trap - ERR
  set +e
  rm -f "${BACKUP_FILE}" "${BACKUP_FILE%.tgz}.env"
  git_ reset --hard --quiet "${OLD_SHA}"
  load_common; install_scripts; oc_migrate_env
  oc_compose start openclaw-gateway
  finish failed "Could not back up data/ before the update (is the disk full?); release ${FROM_REL} was started again and nothing was changed."
  exit 1
fi

oc_normalize_config "${DATA_DIR}/openclaw.json"

log "Recreating containers..."
oc_compose up -d --remove-orphans
STAGE=started

log "Waiting for the services to become healthy (up to ${HEALTH_TIMEOUT}s)..."
if ! wait_healthy; then
  log "Not healthy:${LAST_HEALTH}"
  rollback "not healthy:${LAST_HEALTH}"
fi
trap - ERR

stamp_version
if [ "${NEW_SHA}" = "${OLD_SHA}" ]; then
  finish ok "Release ${TO_REL} is installed; it was already the current release, the containers were checked and restarted."
else
  finish ok "Release ${TO_REL} installed (previous ${FROM_REL})."
fi
