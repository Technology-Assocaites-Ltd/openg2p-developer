#!/usr/bin/env bash
# Piece 2 of 3: bring up PBMS (Odoo + staff portal API + Celery beat/worker)
# pointed at one extension's registry, with the PBMS Odoo apps installed.
#
# Independent on purpose: it does not create, migrate or restart the SR. It
# only checks the SR is reachable, because PBMS reads the registry through the
# pbms-connectors registry adapters and has nothing to read otherwise.
#
#   EXT=vsss bash scripts/ext-pbms-up.sh
#
# Env:
#   SKIP_SR_CHECK=1   start PBMS even when the SR is down (adapters will error)
#   PBMS_REGISTRY_CONNECTOR=db|dci   how PBMS reads the registry (default db)
#   PBMS_ODOO_INIT_MODULES=...       Odoo apps to install (see default below)
#   PBMS_WITH_SPAR / PBMS_WITH_BRIDGE  left false here; disbursement is a later step
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/ext-stack.sh"
# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/run-service.sh"
# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/workspace-path.sh"

ext_stack_resolve "${EXT:-${1:-}}"
ext_stack_banner

OPENG2P_WORKSPACE="$(workspace_open)"
PBMS_HTTP_PORT="${PBMS_HTTP_PORT:-8069}"
PBMS_STAFF_API_PORT="${PBMS_STAFF_API_PORT:-8050}"
PARTNER_URL="http://127.0.0.1:${EXT_PARTNER_API_PORT}/ping"

# Write a key into .env. Needed rather than an exported variable because
# generate-config.sh, pbms-bg-tasks.sh and pbms-odoo.sh each `source .env`
# themselves, which would overwrite an inherited export.
set_env_key() {
  local key="$1" value="$2" file="${ROOT_DIR}/.env"
  if grep -q "^${key}=" "$file"; then
    sed -i.bak "s|^${key}=.*|${key}=${value}|" "$file"
    rm -f "${file}.bak"
  else
    printf '\n%s=%s\n' "$key" "$value" >>"$file"
  fi
  export "${key}=${value}"
}

# ---- 1. the SR has to be answering -----------------------------------------
if [[ "${SKIP_SR_CHECK:-0}" != "1" ]]; then
  echo "==> Checking the ${EXT_LABEL} registry is up ..."
  if ! ext_stack_http_ok "$PARTNER_URL" 200; then
    echo "Registry partner API on :${EXT_PARTNER_API_PORT} is not answering." >&2
    echo "Start it first:  EXT=${EXT_TOKEN} make ext-registry-up" >&2
    echo "Or pass SKIP_SR_CHECK=1 to start PBMS anyway." >&2
    exit 1
  fi
  echo "  ${PARTNER_URL} -> 200"
fi

# ---- 2. point PBMS at this extension ---------------------------------------
echo "==> Pointing PBMS at ${EXT_VARIANT} (register '${EXT_PBMS_REGISTER}') ..."
set_env_key PBMS_REGISTRY_VARIANT "${EXT_VARIANT}"
set_env_key PBMS_REGISTER "${EXT_PBMS_REGISTER}"
set_env_key PBMS_REGISTRY_CONNECTOR "${PBMS_REGISTRY_CONNECTOR:-db}"
# PBMS_WITH_REGISTRY=false means "do not also start a native registry here" —
# the SR is already running (Docker or native) and PBMS just reads it.
set_env_key PBMS_WITH_REGISTRY false
set_env_key PBMS_WITH_SPAR "${PBMS_WITH_SPAR:-false}"
set_env_key PBMS_WITH_BRIDGE "${PBMS_WITH_BRIDGE:-false}"

# ---- 3. repos ---------------------------------------------------------------
echo "==> Checking Odoo + PBMS repos ..."
keys=()
[[ -f "${OPENG2P_WORKSPACE}/odoo17/odoo-bin" ]] || keys+=(odoo)
[[ -d "${OPENG2P_WORKSPACE}/openg2p-odoo-commons/.git" ]] || keys+=(odoo_commons)
[[ -f "${OPENG2P_WORKSPACE}/pbms/odoo/g2p_pbms/__manifest__.py" ]] || keys+=(pbms)
[[ -d "${OPENG2P_WORKSPACE}/pbms-connectors/extensions/registry-adapters" ]] || keys+=(pbms_connectors)
if [[ ${#keys[@]} -gt 0 ]]; then
  echo "  cloning: ${keys[*]}"
  CLONE_REPO_KEYS="${keys[*]}" bash "${ROOT_DIR}/scripts/clone-repos.sh"
else
  echo "  all present."
fi

# ---- 4. generate config and prove the adapter wiring landed -----------------
echo "==> Generating PBMS env ..."
bash "${ROOT_DIR}/scripts/generate-config.sh" >/dev/null

register_upper="$(printf '%s' "${EXT_PBMS_REGISTER}" | tr '[:lower:]-' '[:upper:]_')"
adapter_key="REGISTRY_ADAPTERS_${register_upper}_CONNECTION_STRING"
for env_file in celery-workers.env celery-beat.env staff-portal-api.env; do
  path="${ROOT_DIR}/generated/pbms/${env_file}"
  if ! grep -q "^${adapter_key}=\"[^\"]\+\"" "$path"; then
    echo "generated/pbms/${env_file} has no ${adapter_key}." >&2
    echo "Without it every PBMS task on register '${EXT_PBMS_REGISTER}' fails with" >&2
    echo "RegistryConnectionError. Check templates/pbms-*.env.tpl." >&2
    exit 1
  fi
done
if ! grep -q "${EXT_REGISTRY_DB}" "${ROOT_DIR}/generated/pbms/celery-workers.env"; then
  echo "generated/pbms/celery-workers.env is not pointed at ${EXT_REGISTRY_DB}." >&2
  exit 1
fi
echo "  ${adapter_key} -> ${EXT_REGISTRY_DB}"

# ---- 5. dependencies and databases -----------------------------------------
echo "==> Installing PBMS Python dependencies ..."
make install-odoo
make install-pbms-bg-tasks

echo "==> Bootstrapping the Odoo database with the PBMS apps ..."
# Gen2 PBMS stack (not OpenSPP spp_*):
#   g2p_pbms            — programs, enrollment/disbursement cycles, cash + in-kind
#                         benefit types (CASH_DIGITAL / CASH_PHYSICAL / COMMODITY / …)
#   g2p_registry_addon  — SR register models PBMS staff see
#   g2p_pbms_program_access — program-scoped access rules
#   pbms_theme_extension — PBMS Theme (login + backend chrome)
# Do NOT pull spp_programs / spp_entitlement_* — those need OpenSPP
# g2p_registry_base / g2p_programs, which are not in this workspace.
export PBMS_ODOO_INIT_MODULES="${PBMS_ODOO_INIT_MODULES:-base,queue_job,website,auth_signup,g2p_documents,g2p_registry_type_addon,g2p_pbms,g2p_registry_addon,g2p_pbms_program_access,pbms_theme_extension}"
make pbms-init

# make pbms-init returns as soon as ir_module_module exists, which happens long
# before g2p_pbms itself finishes installing. Check the module state and finish
# the install if it stalled, so "PBMS with modules installed" is actually true
# and nobody has to click through the Apps menu.
# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/pbms-odoo.sh"
pbms_odoo_load_env
need_install=()
for module in ${PBMS_ODOO_INIT_MODULES//,/ }; do
  state="$(PGPASSWORD="${PBMS_DB_PASSWORD}" psql -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT}" \
    -U "${PBMS_DB_USER}" -d "${PBMS_DB_NAME}" \
    -tAc "SELECT state FROM ir_module_module WHERE name = '${module}'" 2>/dev/null || true)"
  if [[ "${state}" != "installed" ]]; then
    echo "  ${module} is '${state:-missing}'"
    need_install+=("${module}")
  else
    echo "  ${module}: installed"
  fi
done
if [[ ${#need_install[@]} -gt 0 ]]; then
  install_csv="$(IFS=,; echo "${need_install[*]}")"
  echo "  installing: ${install_csv} ..."
  "$(pbms_odoo_python_bin)" "${ODOO_PATH}/odoo-bin" -c "${PBMS_ODOO_CONF}" \
    -d "${PBMS_DB_NAME}" -i "${install_csv}" \
    --stop-after-init --without-demo=all
fi

make init-pbms-bg-tasks

# ---- 6. start ---------------------------------------------------------------
echo "==> Starting PBMS staff API + Celery beat/worker ..."
bash "${ROOT_DIR}/scripts/start-pbms-bg-tasks.sh"

echo "==> Starting PBMS Odoo ..."
run_service_stop "pbms-odoo" "odoo-bin" "${PBMS_ODOO_CONF}"
run_service "pbms-odoo" "${ODOO_PATH}" "${ROOT_DIR}/.env" \
  python "${ODOO_PATH}/odoo-bin" -c "${PBMS_ODOO_CONF}"

# ---- 7. checks --------------------------------------------------------------
echo "==> PBMS checks ..."
fail=0
check() {
  local name="$1" url="$2" expect="${3:-200}" code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 "$url" || true)"
  if [[ "$code" == "$expect" ]]; then
    echo "OK   ${name} ${url} -> ${code}"
  else
    echo "FAIL ${name} ${url} -> ${code} (wanted ${expect})" >&2
    fail=1
  fi
}
ext_stack_wait_http "http://127.0.0.1:${PBMS_HTTP_PORT}/web/login" 200 45 >/dev/null || true
check "PBMS staff API" "http://127.0.0.1:${PBMS_STAFF_API_PORT}/docs" 200
check "PBMS Odoo"      "http://127.0.0.1:${PBMS_HTTP_PORT}/web/login" 200

if pgrep -f "openg2p_bg_task_celery_beat_producers.main.celery_app beat" >/dev/null; then
  echo "OK   PBMS celery beat is running"
else
  echo "FAIL PBMS celery beat is not running" >&2
  fail=1
fi
if pgrep -f "bg_task_worker_queue" >/dev/null; then
  echo "OK   PBMS celery worker is running"
else
  echo "FAIL PBMS celery worker is not running" >&2
  fail=1
fi

if [[ "$fail" -ne 0 ]]; then
  echo "PBMS checks failed. Logs: ${ROOT_DIR}/generated/run/pbms-*.log" >&2
  exit 1
fi

echo
echo "PBMS is up against ${EXT_LABEL}."
echo "  Odoo       http://127.0.0.1:${PBMS_HTTP_PORT}   (admin / admin)"
echo "  Staff API  http://127.0.0.1:${PBMS_STAFF_API_PORT}/docs"
echo "  Register   ${EXT_PBMS_REGISTER} -> ${EXT_REGISTRY_DB} (connector=${PBMS_REGISTRY_CONNECTOR:-db})"
echo "Verify the SR <-> PBMS read path:  EXT=${EXT_TOKEN} make ext-verify"
