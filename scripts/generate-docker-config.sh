#!/usr/bin/env bash
# Generate Docker-network env files under generated/**/docker/.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# Ensure native IAM data (login_providers.json) exists for mounting into IAM.
bash "${ROOT_DIR}/scripts/generate-config.sh" >/dev/null

if [[ -f .env ]]; then
  # shellcheck disable=SC1091
  source .env
fi

GENERATED_DIR="${ROOT_DIR}/generated"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-postgres}"
MINIO_ROOT_USER="${MINIO_ROOT_USER:-admin}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-adminsecret}"
MINIO_API_PORT="${MINIO_API_PORT:-9000}"
MINIO_ENDPOINT="${MINIO_ENDPOINT:-localhost:${MINIO_API_PORT}}"
KEYCLOAK_PORT="${KEYCLOAK_PORT:-8080}"
KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:${KEYCLOAK_PORT}}"
KEYCLOAK_IAM_CLIENT_SECRET="${KEYCLOAK_IAM_CLIENT_SECRET:-dev-iam-staff-secret}"
KEYCLOAK_REALM="${KEYCLOAK_REALM:-staff}"
KEYCLOAK_AWE_RESOLVER_CLIENT_SECRET="${KEYCLOAK_AWE_RESOLVER_CLIENT_SECRET:-dev-awe-resolver-secret}"
AWE_REGISTRY_CALLBACK_SECRET_ID="${AWE_REGISTRY_CALLBACK_SECRET_ID:-00000000-0000-4000-8000-000000000001}"
AWE_REGISTRY_CALLBACK_HMAC_SECRET="${AWE_REGISTRY_CALLBACK_HMAC_SECRET:-dev-registry-awe-callback-secret}"
IAM_STAFF_PORT="${IAM_STAFF_PORT:-8020}"
FARMER_REGISTRY_STAFF_API_PORT="${FARMER_REGISTRY_STAFF_API_PORT:-8001}"
FARMER_REGISTRY_UI_PORT="${FARMER_REGISTRY_UI_PORT:-3001}"
NSR_REGISTRY_STAFF_API_PORT="${NSR_REGISTRY_STAFF_API_PORT:-8011}"
NSR_REGISTRY_UI_PORT="${NSR_REGISTRY_UI_PORT:-3002}"
VSSS_REGISTRY_STAFF_API_PORT="${VSSS_REGISTRY_STAFF_API_PORT:-8021}"
VSSS_REGISTRY_UI_PORT="${VSSS_REGISTRY_UI_PORT:-3020}"
STAFF_PORTAL_UI_PORT="${STAFF_PORTAL_UI_PORT:-3000}"
REGISTRY_AUTH_ENABLED="${REGISTRY_AUTH_ENABLED:-false}"

# Docker IAM networking vs browser URLs:
# - Fetch OIDC discovery via Compose DNS (keycloak), not 127.0.0.1.
# - KC_HOSTNAME makes discovery advertise localhost for browsers.
# - IAM must exchange codes / fetch JWKS on keycloak DNS — localhost:8080
#   inside the IAM container is not Keycloak (host-gateway does not win over
#   127.0.0.1 in /etc/hosts). Override back-channel endpoints on the provider.
LOGIN_PROVIDERS_JSON="${GENERATED_DIR}/iam/data/login_providers.json"
if [[ -f "${LOGIN_PROVIDERS_JSON}" ]]; then
  python3 - "${LOGIN_PROVIDERS_JSON}" "${KEYCLOAK_PORT}" <<'PY'
import json, sys
path, kc_port = sys.argv[1], sys.argv[2]
rows = json.load(open(path, encoding="utf-8"))
base_kc = f"http://keycloak:{kc_port}/realms/staff"
base_browser = f"http://localhost:{kc_port}/realms/staff"
desired = {
    "server_metadata_url": f"{base_kc}/.well-known/openid-configuration",
    "authorization_endpoint": f"{base_browser}/protocol/openid-connect/auth",
    "token_endpoint": f"{base_kc}/protocol/openid-connect/token",
    "userinfo_endpoint": f"{base_kc}/protocol/openid-connect/userinfo",
    "jwks_uri": f"{base_kc}/protocol/openid-connect/certs",
}
changed = False
for row in rows:
    for key, value in desired.items():
        if row.get(key) != value:
            row[key] = value
            changed = True
if changed:
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(rows, fh, indent=2)
        fh.write("\n")
    print(f"Rewrote Docker IAM IdP endpoints (browser auth=localhost, back-channel=keycloak:{kc_port})")
PY
fi

mkdir -p \
  "${GENERATED_DIR}/farmer-registry/docker" \
  "${GENERATED_DIR}/national-social-registry/docker" \
  "${GENERATED_DIR}/village-social-security-registry/docker" \
  "${GENERATED_DIR}/iam/docker" \
  "${GENERATED_DIR}/awe/docker/config" \
  "${GENERATED_DIR}/staff-portal/docker"

render() {
  local template="$1"
  local output="$2"
  shift 2
  local content
  content="$(cat "$template")"
  while [[ $# -gt 0 ]]; do
    local key="$1"
    local value="$2"
    content="${content//${key}/${value}}"
    shift 2
  done
  printf '%s\n' "$content" > "$output"
  echo "Generated ${output}"
}

render_registry_variant() {
  local variant_dir="$1"
  local db_name="$2"
  local master_db_name="$3"
  local staff_api_port="$4"
  local ui_port="$5"
  local worker_queue="$6"
  local keycloak_client_id="$7"
  local ui_app_mnemonic="$8"
  local staff_api_service="$9"
  local master_data_api_service="${10}"
  local auth_enabled="${11:-false}"

  local out="${GENERATED_DIR}/${variant_dir}/docker"
  mkdir -p "$out"

  # Each variant gets its OWN Redis logical database.
  #
  # Every variant's celery-beat container runs `worker --beat -Q celery`, so
  # with a shared broker db they all consume ONE `celery` queue: each beat
  # enqueues the same producer task names, and any variant's beat-worker can
  # pick up a task another variant's beat scheduled. The producers claim rows
  # (PENDING -> PROCESSING) but only commit after dispatching, so two
  # concurrent runs both see the same PENDING row and dispatch it twice. The
  # second worker run then hits
  #   duplicate key value violates unique constraint "incoming_classified_data_pkey"
  # and its error path resets classification_status to PENDING, so the row is
  # re-dispatched on every tick forever while the record itself is already
  # ingested.
  #
  # Separate logical dbs give each variant its own `celery` queue, which is
  # enough to stop the cross-variant half of this. Keep 0-9 for the other
  # services (see CONNECTOR_REDIS_DB in .env).
  local redis_db
  case "${variant_dir}" in
    farmer-registry)                  redis_db=10 ;;
    national-social-registry)         redis_db=11 ;;
    village-social-security-registry) redis_db=12 ;;
    *)                                redis_db=13 ;;
  esac

  local common=(
    "{{POSTGRES_PASSWORD}}" "${POSTGRES_PASSWORD}"
    "{{MINIO_ROOT_USER}}" "${MINIO_ROOT_USER}"
    "{{MINIO_ROOT_PASSWORD}}" "${MINIO_ROOT_PASSWORD}"
    "{{MINIO_ENDPOINT}}" "${MINIO_ENDPOINT}"
    "{{KEYCLOAK_URL}}" "${KEYCLOAK_URL}"
    "{{REGISTRY_DB_NAME}}" "${db_name}"
    "{{REGISTRY_MASTER_DATA_DB_NAME}}" "${master_db_name}"
    "{{REGISTRY_STAFF_API_PORT}}" "${staff_api_port}"
    "{{REGISTRY_UI_PORT}}" "${ui_port}"
    "{{REGISTRY_WORKER_QUEUE}}" "${worker_queue}"
    "{{REGISTRY_REDIS_DB}}" "${redis_db}"
    "{{REGISTRY_KEYCLOAK_CLIENT_ID}}" "${keycloak_client_id}"
    "{{REGISTRY_UI_APP_MNEMONIC}}" "${ui_app_mnemonic}"
    "{{REGISTRY_AUTH_ENABLED}}" "${auth_enabled}"
    "{{REGISTRY_STAFF_API_SERVICE}}" "${staff_api_service}"
    "{{REGISTRY_MASTER_DATA_API_SERVICE}}" "${master_data_api_service}"
    "{{IAM_STAFF_PORT}}" "${IAM_STAFF_PORT}"
    "{{AWE_REGISTRY_CALLBACK_SECRET_ID}}" "${AWE_REGISTRY_CALLBACK_SECRET_ID}"
    "{{AWE_REGISTRY_CALLBACK_HMAC_SECRET}}" "${AWE_REGISTRY_CALLBACK_HMAC_SECRET}"
  )

  render "${ROOT_DIR}/templates/docker/registry-staff-portal-api.env.tpl" \
    "${out}/staff-portal-api.env" "${common[@]}"
  render "${ROOT_DIR}/templates/docker/registry-celery-workers.env.tpl" \
    "${out}/celery-workers.env" "${common[@]}"
  render "${ROOT_DIR}/templates/docker/registry-celery-beat.env.tpl" \
    "${out}/celery-beat.env" "${common[@]}"
  render "${ROOT_DIR}/templates/docker/registry-partner-api.env.tpl" \
    "${out}/partner-api.env" "${common[@]}"
  render "${ROOT_DIR}/templates/docker/registry-staff-portal-ui.env.tpl" \
    "${out}/staff-portal-ui.env" "${common[@]}"
  render "${ROOT_DIR}/templates/docker/master-data-api.env.tpl" \
    "${out}/master-data-api.env" "${common[@]}"
}

render_registry_variant \
  "farmer-registry" \
  "farmer_registry_db" \
  "farmer_master_data_db" \
  "${FARMER_REGISTRY_STAFF_API_PORT}" \
  "${FARMER_REGISTRY_UI_PORT}" \
  "farmer_registry_worker_queue" \
  "farmer-registry-staff-portal" \
  "farmer-registry-staff-portal" \
  "farmer-registry-staff-api" \
  "farmer-master-data-api" \
  "${REGISTRY_AUTH_ENABLED}"

render_registry_variant \
  "national-social-registry" \
  "nsr_registry_db" \
  "nsr_master_data_db" \
  "${NSR_REGISTRY_STAFF_API_PORT}" \
  "${NSR_REGISTRY_UI_PORT}" \
  "nsr_registry_worker_queue" \
  "nsr-registry-staff-portal" \
  "nsr-registry-staff-portal" \
  "nsr-registry-staff-api" \
  "nsr-master-data-api" \
  "${REGISTRY_AUTH_ENABLED}"

render_registry_variant \
  "village-social-security-registry" \
  "vsss_registry_db" \
  "vsss_master_data_db" \
  "${VSSS_REGISTRY_STAFF_API_PORT}" \
  "${VSSS_REGISTRY_UI_PORT}" \
  "vsss_registry_worker_queue" \
  "vsss-registry-staff-portal" \
  "vsss-registry-staff-portal" \
  "vsss-registry-staff-api" \
  "vsss-master-data-api" \
  "${REGISTRY_AUTH_ENABLED}"

render "${ROOT_DIR}/templates/docker/iam-staff-portal-api.env.tpl" \
  "${GENERATED_DIR}/iam/docker/staff-portal-api.env" \
  "{{POSTGRES_PASSWORD}}" "${POSTGRES_PASSWORD}" \
  "{{KEYCLOAK_IAM_CLIENT_SECRET}}" "${KEYCLOAK_IAM_CLIENT_SECRET}" \
  "{{KEYCLOAK_URL}}" "${KEYCLOAK_URL}" \
  "{{MINIO_ENDPOINT}}" "${MINIO_ENDPOINT}" \
  "{{NSR_REGISTRY_STAFF_API_PORT}}" "${NSR_REGISTRY_STAFF_API_PORT}"

# AWE: issuer stays browser-facing (localhost); JWKS/admin use Compose DNS.
KEYCLOAK_INTERNAL_URL="http://keycloak:${KEYCLOAK_PORT}"

render "${ROOT_DIR}/templates/awe-config.yaml.tpl" \
  "${GENERATED_DIR}/awe/docker/config/default.yaml" \
  "{{KEYCLOAK_URL}}" "${KEYCLOAK_URL}" \
  "{{KEYCLOAK_INTERNAL_URL}}" "${KEYCLOAK_INTERNAL_URL}" \
  "{{KEYCLOAK_REALM}}" "${KEYCLOAK_REALM}" \
  "{{KEYCLOAK_AWE_RESOLVER_CLIENT_SECRET}}" "${KEYCLOAK_AWE_RESOLVER_CLIENT_SECRET}"

render "${ROOT_DIR}/templates/docker/awe-api.env.tpl" \
  "${GENERATED_DIR}/awe/docker/awe-api.env" \
  "{{POSTGRES_PASSWORD}}" "${POSTGRES_PASSWORD}" \
  "{{KEYCLOAK_URL}}" "${KEYCLOAK_URL}" \
  "{{KEYCLOAK_INTERNAL_URL}}" "${KEYCLOAK_INTERNAL_URL}" \
  "{{KEYCLOAK_REALM}}" "${KEYCLOAK_REALM}" \
  "{{KEYCLOAK_AWE_RESOLVER_CLIENT_SECRET}}" "${KEYCLOAK_AWE_RESOLVER_CLIENT_SECRET}"

render "${ROOT_DIR}/templates/awe-admin-ui.config.json.tpl" \
  "${GENERATED_DIR}/awe/docker/admin-ui.config.json" \
  "{{KEYCLOAK_URL}}" "${KEYCLOAK_URL}" \
  "{{KEYCLOAK_REALM}}" "${KEYCLOAK_REALM}"

render "${ROOT_DIR}/templates/docker/staff-portal-ui.env.tpl" \
  "${GENERATED_DIR}/staff-portal/docker/staff-portal-ui.env" \
  "{{IAM_STAFF_PORT}}" "${IAM_STAFF_PORT}"

echo
echo "Docker configs are in ${GENERATED_DIR}/**/docker/"
