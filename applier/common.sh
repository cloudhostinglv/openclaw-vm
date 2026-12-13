# common.sh: helpers shared by firstboot.sh, applier/apply.sh and applier/update.sh.
# Sourced, not executed. Callers set PROJECT_DIR (the /opt/openclaw-vm checkout) and
# COMPOSE_FILE (its docker-compose.yml) before sourcing, and define log().
#
# The compose-level .env (PROJECT_DIR/.env, gitignored) holds per-VM values only:
#   PANEL_PASSWORD, PANEL_DOMAIN       written by the installer / firstboot
#   OPENCLAW_VARIANT=base|browser      written by firstboot (RAM gate), never by hand
#   COMPOSE_FILE=<a>:<b>[:<c>]          managed here, so plain `docker compose ...` run in
#                                      PROJECT_DIR uses the same files as the scripts
# Image pins are NOT kept there: they live in the tracked compose files, so an update
# (git reset to the release) is what moves them.

COMPOSE_ENV="${PROJECT_DIR}/.env"

env_get() {   # env_get KEY -> value of the last KEY= line in the compose .env, or empty
  [ -f "${COMPOSE_ENV}" ] || return 0
  grep -E "^$1=" "${COMPOSE_ENV}" 2>/dev/null | tail -n 1 | cut -d= -f2- || true
}

env_set() {   # env_set KEY VALUE -> replace every KEY= line, or append one
  local k="$1" v="$2" tmp
  touch "${COMPOSE_ENV}"
  tmp="$(mktemp "${COMPOSE_ENV}.XXXXXX")"
  grep -vE "^${k}=" "${COMPOSE_ENV}" > "${tmp}" || true
  printf '%s=%s\n' "${k}" "${v}" >> "${tmp}"
  chmod 0600 "${tmp}"
  mv -f "${tmp}" "${COMPOSE_ENV}"
}

env_del() {   # env_del KEY -> drop every KEY= line
  local k="$1" tmp
  [ -f "${COMPOSE_ENV}" ] || return 0
  grep -qE "^${k}=" "${COMPOSE_ENV}" || return 0
  tmp="$(mktemp "${COMPOSE_ENV}.XXXXXX")"
  grep -vE "^${k}=" "${COMPOSE_ENV}" > "${tmp}" || true
  chmod 0600 "${tmp}"
  mv -f "${tmp}" "${COMPOSE_ENV}"
}

oc_variant() {   # base | browser
  case "$(env_get OPENCLAW_VARIANT)" in
    browser) echo browser ;;
    *)       echo base ;;
  esac
}

# Compose files for this VM, colon-separated, absolute paths:
#   docker-compose.yml                 always (tracked: base image pins, panel, caddy)
#   docker-compose.browser.yml         on browser VMs (tracked: -browser image pin)
#   docker-compose.override.yml        if present (untracked, local admin changes)
oc_compose_files() {
  local list="${COMPOSE_FILE}"
  if [ "$(oc_variant)" = browser ] && [ -f "${PROJECT_DIR}/docker-compose.browser.yml" ]; then
    list="${list}:${PROJECT_DIR}/docker-compose.browser.yml"
  fi
  if [ -f "${PROJECT_DIR}/docker-compose.override.yml" ]; then
    list="${list}:${PROJECT_DIR}/docker-compose.override.yml"
  fi
  printf '%s\n' "${list}"
}

oc_compose() {   # docker compose with this VM's file list
  local args=() f files
  IFS=: read -r -a files <<< "$(oc_compose_files)"
  for f in "${files[@]}"; do args+=(-f "${f}"); done
  docker compose --project-directory "${PROJECT_DIR}" "${args[@]}" "$@"
}

# One-time move from the pre-2026.12 layout, where firstboot wrote the browser image
# itself into .env (OPENCLAW_GATEWAY_IMAGE=...-browser@sha256:...) and an update never
# changed it. The variant flag replaces it; the pin then follows the repository.
oc_migrate_env() {
  local legacy
  legacy="$(env_get OPENCLAW_GATEWAY_IMAGE)"
  if [ -n "${legacy}" ]; then
    case "${legacy}" in
      *-browser*) [ -n "$(env_get OPENCLAW_VARIANT)" ] || env_set OPENCLAW_VARIANT browser ;;
    esac
    env_del OPENCLAW_GATEWAY_IMAGE
    log "Removed legacy OPENCLAW_GATEWAY_IMAGE from .env (variant: $(oc_variant)); the image pin now comes from the repository."
  fi
  [ -n "$(env_get OPENCLAW_VARIANT)" ] || env_set OPENCLAW_VARIANT base
  env_set COMPOSE_FILE "$(oc_compose_files)"
}

# Bring data/openclaw.json to the shape this release expects (see normalize-config.py).
# Non-fatal: without python3 or on a parse error the gateway still starts, it only
# misses the owner exemption / dreaming / browser keys until the next successful run.
oc_normalize_config() {
  local cfg="$1" script="${PROJECT_DIR}/applier/normalize-config.py"
  [ -f "${cfg}" ] || { log "No ${cfg} yet; nothing to normalize."; return 0; }
  if ! command -v python3 >/dev/null 2>&1; then
    log "WARN: python3 not found; ${cfg} left as the panel wrote it."
    return 0
  fi
  python3 -I "${script}" "${cfg}" --variant "$(oc_variant)" \
    || log "WARN: normalize-config.py failed; ${cfg} left unchanged."
}
