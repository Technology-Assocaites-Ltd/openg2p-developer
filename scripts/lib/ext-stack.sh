#!/usr/bin/env bash
# One place that answers "where is extension X?" for the three independent
# stack pieces: registry (SR), PBMS, and the registry connector.
#
# Every ext-*.sh script sources this and then reads the EXT_* variables below.
# Nothing here starts, stops or installs anything — resolution only, so the
# scripts can be read and reasoned about without side effects.
#
# EXT may be either the product-repo / variant slug
# (village-social-security-registry) or the short token from the manifest
# (vsss). Both resolve to the same stack.
# shellcheck shell=bash

ext_stack_root() {
  echo "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
}

ext_stack_load_env() {
  local root
  root="$(ext_stack_root)"
  if [[ -f "${root}/.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source "${root}/.env"
    set +a
  fi
}

# Map a short token (vsss, nsr, farmer) onto the built-in variant slug.
ext_stack_canonical_variant() {
  case "${1:-}" in
    vsss|village-social-security-registry) echo "village-social-security-registry" ;;
    nsr|national-social-registry)          echo "national-social-registry" ;;
    farmer|farmer-registry)                echo "farmer-registry" ;;
    *)                                     echo "${1:-}" ;;
  esac
}

ext_stack_is_builtin() {
  case "$(ext_stack_canonical_variant "${1:-}")" in
    farmer-registry|national-social-registry|village-social-security-registry) return 0 ;;
    *) return 1 ;;
  esac
}

# Populate EXT_* for the extension named in $1.
#
# Sets:
#   EXT_VARIANT            product/variant slug  (village-social-security-registry)
#   EXT_TOKEN              short token           (vsss)
#   EXT_LABEL              human label
#   EXT_IS_BUILTIN         true|false
#   EXT_PRODUCT_REPO_PATH  workspace path of the product repo
#   EXT_REGISTRY_DB        registry database name
#   EXT_MASTER_DATA_DB     master-data database name
#   EXT_STAFF_API_PORT     registry staff portal API port
#   EXT_PARTNER_API_PORT   registry partner API port (connector ingest target)
#   EXT_UI_PORT            registry staff UI port
#   EXT_MASTER_DATA_PORT   master-data API port
#   EXT_PBMS_REGISTER      pbms-connectors register key (household|farmer|...)
#   EXT_COUNTRY_PACK       master-data country pack (UGA, XKM, ...)
#   EXT_ODK_FORM_ID        sample ODK form id for the connector pipeline
#   EXT_CONNECTOR_PORT     connector API port
#   EXT_CONNECTOR_DB       connector database name
#   EXT_CONNECTOR_REDIS_DB connector Redis logical db
#   EXT_ODK_MOCK_PORT      local mock ODK Central port
ext_stack_resolve() {
  local requested="${1:-}"
  local root
  root="$(ext_stack_root)"
  ext_stack_load_env

  if [[ -z "$requested" ]]; then
    echo "Set EXT to an extension slug (e.g. EXT=vsss or EXT=village-social-security-registry)." >&2
    return 1
  fi

  EXT_VARIANT="$(ext_stack_canonical_variant "$requested")"

  # shellcheck disable=SC1091
  source "${root}/scripts/lib/workspace-path.sh"
  local workspace
  workspace="$(workspace_open)"

  # shellcheck disable=SC1091
  source "${root}/scripts/lib/extension-manifest.sh"

  local manifest=""
  if extension_manifest_exists "$EXT_VARIANT"; then
    manifest="$(extension_manifest_file_for_variant "$EXT_VARIANT")"
  fi

  if ext_stack_is_builtin "$EXT_VARIANT"; then
    EXT_IS_BUILTIN=true
  else
    EXT_IS_BUILTIN=false
    if [[ -z "$manifest" ]]; then
      echo "Unknown extension '${requested}'." >&2
      echo "Built-in: farmer-registry (farmer), national-social-registry (nsr), village-social-security-registry (vsss)" >&2
      echo "Custom:   bootstrap with  make extension-package NAME=${requested}" >&2
      return 1
    fi
  fi

  # Manifest values win where present; the built-in defaults below fill the rest.
  local m_token m_label m_repo m_regdb m_mddb m_api m_ui m_pack m_pbms_reg m_partner
  m_token="$([[ -n "$manifest" ]] && extension_manifest_get "$manifest" "variant_token" || true)"
  m_label="$([[ -n "$manifest" ]] && extension_manifest_get "$manifest" "label" || true)"
  m_repo="$([[ -n "$manifest" ]] && extension_manifest_get "$manifest" "product_repo" || true)"
  m_regdb="$([[ -n "$manifest" ]] && extension_manifest_get "$manifest" "registry_db" || true)"
  m_mddb="$([[ -n "$manifest" ]] && extension_manifest_get "$manifest" "master_data_db" || true)"
  m_api="$([[ -n "$manifest" ]] && extension_manifest_get "$manifest" "staff_api_port" || true)"
  m_ui="$([[ -n "$manifest" ]] && extension_manifest_get "$manifest" "ui_port" || true)"
  m_pack="$([[ -n "$manifest" ]] && extension_manifest_get "$manifest" "country_pack" || true)"
  m_pbms_reg="$([[ -n "$manifest" ]] && extension_manifest_get "$manifest" "pbms_register" || true)"
  m_partner="$([[ -n "$manifest" ]] && extension_manifest_get "$manifest" "partner_api_port" || true)"

  case "$EXT_VARIANT" in
    farmer-registry)
      EXT_TOKEN="${m_token:-farmer}"
      EXT_LABEL="${m_label:-Farmer Registry}"
      EXT_REGISTRY_DB="${m_regdb:-${FARMER_REGISTRY_DB:-farmer_registry_db}}"
      EXT_MASTER_DATA_DB="${m_mddb:-${FARMER_MASTER_DATA_DB:-farmer_master_data_db}}"
      EXT_STAFF_API_PORT="${m_api:-${FARMER_REGISTRY_STAFF_API_PORT:-8001}}"
      EXT_PARTNER_API_PORT="${m_partner:-${FARMER_REGISTRY_PARTNER_API_PORT:-8006}}"
      EXT_UI_PORT="${m_ui:-${FARMER_REGISTRY_UI_PORT:-3001}}"
      EXT_MASTER_DATA_PORT="${MASTER_DATA_API_PORT:-8042}"
      EXT_PBMS_REGISTER="${m_pbms_reg:-farmer}"
      EXT_DOCKER_PROFILE="farmer"
      ;;
    national-social-registry)
      EXT_TOKEN="${m_token:-nsr}"
      EXT_LABEL="${m_label:-National Social Registry}"
      EXT_REGISTRY_DB="${m_regdb:-${NSR_REGISTRY_DB:-nsr_registry_db}}"
      EXT_MASTER_DATA_DB="${m_mddb:-${NSR_MASTER_DATA_DB:-nsr_master_data_db}}"
      EXT_STAFF_API_PORT="${m_api:-${NSR_REGISTRY_STAFF_API_PORT:-8011}}"
      EXT_PARTNER_API_PORT="${m_partner:-${NSR_REGISTRY_PARTNER_API_PORT:-8012}}"
      EXT_UI_PORT="${m_ui:-${NSR_REGISTRY_UI_PORT:-3002}}"
      EXT_MASTER_DATA_PORT="${NSR_MASTER_DATA_API_PORT:-8043}"
      EXT_PBMS_REGISTER="${m_pbms_reg:-household}"
      EXT_DOCKER_PROFILE="nsr"
      ;;
    village-social-security-registry)
      EXT_TOKEN="${m_token:-vsss}"
      EXT_LABEL="${m_label:-Village Social Security System}"
      EXT_REGISTRY_DB="${m_regdb:-${VSSS_REGISTRY_DB:-vsss_registry_db}}"
      EXT_MASTER_DATA_DB="${m_mddb:-${VSSS_MASTER_DATA_DB:-vsss_master_data_db}}"
      EXT_STAFF_API_PORT="${m_api:-${VSSS_REGISTRY_STAFF_API_PORT:-8021}}"
      EXT_PARTNER_API_PORT="${m_partner:-${VSSS_REGISTRY_PARTNER_API_PORT:-8022}}"
      EXT_UI_PORT="${m_ui:-${VSSS_REGISTRY_UI_PORT:-3020}}"
      EXT_MASTER_DATA_PORT="${VSSS_MASTER_DATA_API_PORT:-8044}"
      EXT_PBMS_REGISTER="${m_pbms_reg:-household}"
      EXT_DOCKER_PROFILE="vsss"
      ;;
    *)
      EXT_TOKEN="${m_token:-$EXT_VARIANT}"
      EXT_LABEL="${m_label:-$EXT_VARIANT}"
      EXT_REGISTRY_DB="${m_regdb}"
      EXT_MASTER_DATA_DB="${m_mddb}"
      EXT_STAFF_API_PORT="${m_api}"
      # Custom extensions run natively and have no partner API of their own in
      # the generated config; derive one next to the staff API so the connector
      # has a target. Override with partner_api_port: in the manifest.
      EXT_PARTNER_API_PORT="${m_partner:-$(( ${m_api:-8041} + 5 ))}"
      EXT_UI_PORT="${m_ui}"
      EXT_MASTER_DATA_PORT="${EXTENSION_MASTER_DATA_API_PORT:-${MASTER_DATA_API_PORT:-8042}}"
      EXT_PBMS_REGISTER="${m_pbms_reg:-household}"
      EXT_DOCKER_PROFILE=""
      ;;
  esac

  EXT_PRODUCT_REPO_PATH="${workspace}/${m_repo:-$EXT_VARIANT}"
  if [[ ! -d "$EXT_PRODUCT_REPO_PATH" && -d "${workspace}/${EXT_VARIANT}" ]]; then
    # The manifest's product_repo is the GitHub repo name, which does not have
    # to match the directory it was cloned into.
    EXT_PRODUCT_REPO_PATH="${workspace}/${EXT_VARIANT}"
  fi

  EXT_COUNTRY_PACK="${m_pack:-${MASTER_DATA_COUNTRY_PACK:-XKM}}"
  EXT_ODK_FORM_ID="${EXT_ODK_FORM_ID:-${EXT_TOKEN}_registration_v1}"
  EXT_CONNECTOR_PORT="${CONNECTOR_APP_PORT:-8070}"
  EXT_CONNECTOR_DB="${CONNECTOR_DB_DBNAME:-connector}"
  EXT_CONNECTOR_REDIS_DB="${CONNECTOR_REDIS_DB:-4}"
  EXT_ODK_MOCK_PORT="${ODK_MOCK_PORT:-8071}"

  POSTGRES_HOST="${POSTGRES_HOST:-localhost}"
  POSTGRES_PORT="${POSTGRES_PORT:-5432}"
  POSTGRES_SUPERUSER="${POSTGRES_SUPERUSER:-postgres}"
  POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-postgres}"
  REDIS_HOST="${REDIS_HOST:-localhost}"
  REDIS_PORT="${REDIS_PORT:-6379}"

  export EXT_VARIANT EXT_TOKEN EXT_LABEL EXT_IS_BUILTIN EXT_PRODUCT_REPO_PATH \
    EXT_REGISTRY_DB EXT_MASTER_DATA_DB EXT_STAFF_API_PORT EXT_PARTNER_API_PORT \
    EXT_UI_PORT EXT_MASTER_DATA_PORT EXT_PBMS_REGISTER EXT_COUNTRY_PACK \
    EXT_ODK_FORM_ID EXT_CONNECTOR_PORT EXT_CONNECTOR_DB EXT_CONNECTOR_REDIS_DB \
    EXT_ODK_MOCK_PORT EXT_DOCKER_PROFILE
}

ext_stack_banner() {
  echo "=============================================================="
  printf '  %-22s %s\n' "Extension"   "${EXT_LABEL} (${EXT_VARIANT})"
  printf '  %-22s %s\n' "Registry DB" "${EXT_REGISTRY_DB}"
  printf '  %-22s %s\n' "Staff API"   "http://127.0.0.1:${EXT_STAFF_API_PORT}"
  printf '  %-22s %s\n' "Partner API" "http://127.0.0.1:${EXT_PARTNER_API_PORT}"
  printf '  %-22s %s\n' "Staff UI"    "http://127.0.0.1:${EXT_UI_PORT}"
  printf '  %-22s %s\n' "PBMS register" "${EXT_PBMS_REGISTER}"
  echo "=============================================================="
}

# HTTP probe. Returns 0 when the URL answers with one of the accepted codes.
ext_stack_http_ok() {
  local url="$1" expect="${2:-200}" code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null || true)"
  [[ " ${expect} " == *" ${code} "* ]]
}

# Poll a URL until it answers, failing early when a tracked pid dies.
ext_stack_wait_http() {
  local url="$1" expect="${2:-200}" tries="${3:-30}" pidfile="${4:-}"
  local i pid
  for i in $(seq 1 "$tries"); do
    if ext_stack_http_ok "$url" "$expect"; then
      return 0
    fi
    if [[ -n "$pidfile" && -f "$pidfile" ]]; then
      pid="$(tr -d '[:space:]' <"$pidfile")"
      if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
        echo "Process in ${pidfile} exited while waiting for ${url}" >&2
        return 1
      fi
    fi
    sleep 2
  done
  return 1
}

ext_stack_psql() {
  PGPASSWORD="${POSTGRES_PASSWORD}" psql \
    -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT}" -U "${POSTGRES_SUPERUSER}" "$@"
}

ext_stack_ensure_database() {
  local name="$1"
  if ext_stack_psql -d postgres -tAc \
      "SELECT 1 FROM pg_database WHERE datname = '${name}'" | grep -q 1; then
    return 0
  fi
  echo "==> Creating database ${name} ..."
  ext_stack_psql -d postgres -c "CREATE DATABASE \"${name}\";"
}

# Percent-encoded libpq URL, safe for passwords containing @ / : or /.
ext_stack_dsn() {
  local dbname="$1"
  python3 -c 'import sys,urllib.parse as u; print("postgresql://%s:%s@%s:%s/%s" % (u.quote(sys.argv[1],safe=""),u.quote(sys.argv[2],safe=""),sys.argv[3],sys.argv[4],sys.argv[5]))' \
    "${POSTGRES_SUPERUSER}" "${POSTGRES_PASSWORD}" "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${dbname}"
}
