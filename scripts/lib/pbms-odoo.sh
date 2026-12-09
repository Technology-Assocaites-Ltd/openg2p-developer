#!/usr/bin/env bash
# Shared helpers for native PBMS Odoo (init + run).
# Paths are always rooted at this repo (PBMS_DEV_ROOT), never at the caller's
# cwd, so the same script works from any machine and any working directory.

pbms_odoo_load_env() {
  PBMS_DEV_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

  if [[ -f "${PBMS_DEV_ROOT}/.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source "${PBMS_DEV_ROOT}/.env"
    set +a
  fi

  # Relative workspace paths are relative to the developer repo, not cwd.
  OPENG2P_WORKSPACE="${OPENG2P_WORKSPACE:-../openg2p-workspace}"
  if [[ "$OPENG2P_WORKSPACE" != /* ]]; then
    OPENG2P_WORKSPACE="$(cd "${PBMS_DEV_ROOT}/${OPENG2P_WORKSPACE}" && pwd)"
  else
    OPENG2P_WORKSPACE="$(cd "$OPENG2P_WORKSPACE" && pwd)"
  fi

  ODOO_PATH="${ODOO_PATH:-${OPENG2P_WORKSPACE}/odoo17}"
  if [[ "$ODOO_PATH" != /* ]]; then
    ODOO_PATH="$(cd "${PBMS_DEV_ROOT}/${ODOO_PATH}" && pwd)"
  else
    ODOO_PATH="$(cd "$ODOO_PATH" && pwd)"
  fi

  PBMS_PATH="${PBMS_PATH:-${OPENG2P_WORKSPACE}/pbms}"
  if [[ "$PBMS_PATH" != /* ]]; then
    PBMS_PATH="$(cd "${PBMS_DEV_ROOT}/${PBMS_PATH}" && pwd)"
  else
    PBMS_PATH="$(cd "$PBMS_PATH" && pwd)"
  fi

  PBMS_ODOO_CONF="${PBMS_DEV_ROOT}/generated/odoo/pbms-odoo.conf"
  PBMS_DB_NAME="${PBMS_DB_NAME:-pbmsdb}"
  PBMS_DB_USER="${PBMS_DB_USER:-pbmsuser}"
  PBMS_DB_PASSWORD="${PBMS_DB_PASSWORD:-pbmspass}"
  POSTGRES_HOST="${POSTGRES_HOST:-localhost}"
  POSTGRES_PORT="${POSTGRES_PORT:-5432}"
}

pbms_odoo_python_bin() {
  if [[ -x "${ODOO_PATH}/venv/bin/python" ]]; then
    echo "${ODOO_PATH}/venv/bin/python"
  else
    echo "python3"
  fi
}

pbms_odoo_require_paths() {
  if [[ ! -f "${ODOO_PATH}/odoo-bin" ]]; then
    echo "Odoo not found at ${ODOO_PATH}. Run: make clone PROFILE=pbms" >&2
    return 1
  fi
  if [[ ! -d "${PBMS_PATH}/odoo/g2p_pbms" ]]; then
    echo "PBMS Odoo modules not found at ${PBMS_PATH}/odoo. Run: make clone PROFILE=pbms" >&2
    return 1
  fi
  if [[ ! -f "$PBMS_ODOO_CONF" ]]; then
    echo "Missing ${PBMS_ODOO_CONF}. Run: make generate" >&2
    return 1
  fi
}

pbms_odoo_db_initialized() {
  PGPASSWORD="${PBMS_DB_PASSWORD}" psql \
    -h "${POSTGRES_HOST}" \
    -p "${POSTGRES_PORT}" \
    -U "${PBMS_DB_USER}" \
    -d "${PBMS_DB_NAME}" \
    -tc "SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'ir_module_module'" \
    | grep -q 1
}

pbms_odoo_ensure_venv() {
  local python_bin="${OPENG2P_PYTHON:-python3}"
  if [[ ! -d "${ODOO_PATH}/venv" ]]; then
    echo "Creating Odoo virtualenv at ${ODOO_PATH}/venv"
    "${python_bin}" -m venv "${ODOO_PATH}/venv"
  fi
}

pbms_odoo_reconcile_python_deps() {
  # PBMS community-addons pin boto3<=1.15.18, which pulls urllib3<1.26 and breaks
  # Odoo 17 on Python 3.11+ (expects urllib3 1.26.5 or 2.0.7). Re-apply Odoo pins,
  # then install a modern boto3 for local dev (S3 storage addons).
  echo "Reconciling Odoo core pins with PBMS addon dependencies ..."
  pip install 'boto3>=1.34'
  pip install -r "${ODOO_PATH}/requirements.txt"
  # community-addons pin pydantic>=2.0.0 and extendable-pydantic<=1.3.0.
  # 1.3.0 patches pydantic._internal._generate_schema.get_type_ref, which
  # pydantic 2.11 removed. Leave the venv on the last series that still has it,
  # and drop the broken 1.3.0 .pth so every later pip/python invoke stays clean.
  local site
  site="$(python -c 'import site; print(site.getsitepackages()[0])')"
  rm -f "${site}/extendable_pydantic_patcher.pth"
  pip install 'pydantic>=2.10.6,<2.11' 'extendable-pydantic>=1.3.2'
  # g2p_pbms imports openg2p_g2p_bridge_models, which pulls SQLAlchemy.
  # 2.0.20 crashes on Python 3.13 (TypingOnly). Prefer a 3.13-safe release;
  # keep the old pin only on <3.13 so existing envs stay unchanged.
  if python -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 13) else 1)'; then
    pip install 'SQLAlchemy>=2.0.41,<2.1'
  else
    pip install 'sqlalchemy==2.0.20'
  fi
}

pbms_odoo_install_python_deps() {
  pbms_odoo_ensure_venv
  # shellcheck disable=SC1091
  source "${ODOO_PATH}/venv/bin/activate"

  echo "Installing Odoo core Python dependencies ..."
  pip install --upgrade pip wheel
  pip install -r "${ODOO_PATH}/requirements.txt"

  # Match PBMS Docker image behaviour: pip install every requirements.txt under
  # each custom addons directory on addons_path (see pbms-odoo.conf.tpl).
  local -a addon_roots=(
    "${PBMS_PATH}/odoo/community-addons"
    "${PBMS_PATH}/odoo"
    "${PBMS_PATH}/odoo/extensions"
    "${OPENG2P_WORKSPACE}/openg2p-odoo-commons"
    "${OPENG2P_WORKSPACE}/pbms-connectors/odoo"
  )

  local root req
  for root in "${addon_roots[@]}"; do
    [[ -d "$root" ]] || continue
    while IFS= read -r req; do
      echo "Installing addon Python dependencies from ${req} ..."
      pip install -r "$req"
    done < <(find "$root" -name requirements.txt -type f | sort -u)
  done

  pbms_odoo_reconcile_python_deps
}

pbms_odoo_run() {
  local python_bin
  python_bin="$(pbms_odoo_python_bin)"
  exec "${python_bin}" "${ODOO_PATH}/odoo-bin" -c "$PBMS_ODOO_CONF" "$@"
}

pbms_odoo_set_staff_portal_api_url() {
  local url="$1"

  if ! pbms_odoo_db_initialized; then
    return 1
  fi

  PGPASSWORD="${PBMS_DB_PASSWORD}" psql \
    -h "${POSTGRES_HOST}" \
    -p "${POSTGRES_PORT}" \
    -U "${PBMS_DB_USER}" \
    -d "${PBMS_DB_NAME}" \
    -v ON_ERROR_STOP=1 \
    -c "DELETE FROM ir_config_parameter WHERE key = 'g2p_pbms.staff_portal_api_url';" \
    -c "INSERT INTO ir_config_parameter (key, value, create_uid, write_uid, create_date, write_date)
        VALUES ('g2p_pbms.staff_portal_api_url', '${url}', 1, 1, NOW() AT TIME ZONE 'UTC', NOW() AT TIME ZONE 'UTC');"
}

pbms_odoo_set_g2p_bridge_api_url() {
  local url="$1"

  if ! pbms_odoo_db_initialized; then
    return 1
  fi

  PGPASSWORD="${PBMS_DB_PASSWORD}" psql \
    -h "${POSTGRES_HOST}" \
    -p "${POSTGRES_PORT}" \
    -U "${PBMS_DB_USER}" \
    -d "${PBMS_DB_NAME}" \
    -v ON_ERROR_STOP=1 \
    -c "DELETE FROM ir_config_parameter WHERE key = 'g2p_pbms.g2p_bridge_api_url';" \
    -c "INSERT INTO ir_config_parameter (key, value, create_uid, write_uid, create_date, write_date)
        VALUES ('g2p_pbms.g2p_bridge_api_url', '${url}', 1, 1, NOW() AT TIME ZONE 'UTC', NOW() AT TIME ZONE 'UTC');"
}
