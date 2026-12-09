#!/usr/bin/env bash
# Create (or refresh) the sample ODK pipeline on the running connector and poll
# it once, so a developer can see a record travel ODK -> connector -> registry.
#
#   EXT=vsss bash scripts/ext-odk-pipeline.sh
#
# Needs the connector API (ext-connector-up.sh) and an ODK source. By default
# the source is the local mock on ODK_MOCK_PORT; point ODK_BASE_URL at a real
# ODK Central to use that instead, with ODK_EMAIL / ODK_PASSWORD.
#
# Env:
#   ODK_BASE_URL   ODK Central base URL (default the local mock)
#   ODK_PROJECT_ID ODK project id (default 1)
#   ODK_EMAIL / ODK_PASSWORD   ODK Central credentials
#   NO_POLL=1      create the pipeline but do not trigger a poll
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/ext-stack.sh"
ext_stack_resolve "${EXT:-${1:-}}"

CONNECTOR_URL="http://127.0.0.1:${EXT_CONNECTOR_PORT}"
ODK_BASE_URL="${ODK_BASE_URL:-http://127.0.0.1:${EXT_ODK_MOCK_PORT}}"
ODK_PROJECT_ID="${ODK_PROJECT_ID:-1}"
# Upper-case: the connector upper-cases the data_model query parameter and the
# registry matches data_models.data_model_mnemonic exactly.
DATA_MODEL="$(printf '%s' "${EXT_TOKEN}" | tr '[:lower:]-' '[:upper:]_')_ODK_V1"
SENDER_ID="${ODK_SENDER_ID:-$(printf '%s' "${EXT_TOKEN}" | tr '[:lower:]-' '[:upper:]_')_ODK}"
PIPELINE_NAME="${ODK_PIPELINE_NAME:-${EXT_LABEL} ODK sample}"
REGISTER="${ODK_REGISTER:-Individual}"

if ! ext_stack_http_ok "${CONNECTOR_URL}/health" 200; then
  echo "Connector API is not answering on :${EXT_CONNECTOR_PORT}." >&2
  echo "Start it first:  EXT=${EXT_TOKEN} make ext-connector-up" >&2
  exit 1
fi

if ! ext_stack_http_ok "${ODK_BASE_URL}/v1/projects/${ODK_PROJECT_ID}/forms/${EXT_ODK_FORM_ID}.svc/Submissions" 200; then
  echo "ODK source is not serving submissions at ${ODK_BASE_URL}." >&2
  echo "Start the local mock:  EXT=${EXT_TOKEN} make ext-odk-mock-up" >&2
  echo "Or set ODK_BASE_URL to a real ODK Central." >&2
  exit 1
fi

# The registry can only accept these records if the extension has seeded the
# inbound rules for this data model. Warn clearly rather than letting every run
# land in the dead-letter queue with DATA_MODEL_NOT_FOUND.
if command -v psql >/dev/null 2>&1; then
  found="$(ext_stack_psql -d "${EXT_REGISTRY_DB}" -tAc \
    "SELECT 1 FROM data_models WHERE data_model_mnemonic = '${DATA_MODEL}'" 2>/dev/null || true)"
  if [[ "$found" != "1" ]]; then
    echo
    echo "WARNING: ${EXT_REGISTRY_DB} has no data_models row with mnemonic '${DATA_MODEL}'." >&2
    echo "Every ingest will be rejected with DATA_MODEL_NOT_FOUND until the" >&2
    echo "extension seeds its inbound rules. See docs/extension-stack-setup.md," >&2
    echo "section 'The registry side of an inbound pipeline'." >&2
    echo
  fi
fi

poll_arg=()
[[ "${NO_POLL:-0}" != "1" ]] && poll_arg=(--poll-now)

echo "==> Registering the sample ODK pipeline on the connector ..."
python3 "${ROOT_DIR}/scripts/lib/seed_odk_pipeline.py" \
  --connector-url "${CONNECTOR_URL}" \
  --name "${PIPELINE_NAME}" \
  --odk-base-url "${ODK_BASE_URL}" \
  --project-id "${ODK_PROJECT_ID}" \
  --form-id "${EXT_ODK_FORM_ID}" \
  --sender-id "${SENDER_ID}" \
  --register "${REGISTER}" \
  --data-model "${DATA_MODEL}" \
  --odk-email "${ODK_EMAIL:-odk-mock@example.test}" \
  --odk-password "${ODK_PASSWORD:-odk-mock-password}" \
  "${poll_arg[@]}" >/dev/null

echo
echo "Sample ODK pipeline is registered."
echo "  Pipelines  ${CONNECTOR_URL}/connectors"
echo "  Runs       ${CONNECTOR_URL}/runs"
echo "  Dead queue ${CONNECTOR_URL}/dlq"
echo "Check what reached the registry:  EXT=${EXT_TOKEN} make ext-verify"
