#!/usr/bin/env bash
# Start the local stand-in for ODK Central that the sample pipeline polls.
#
#   EXT=vsss bash scripts/ext-odk-mock-up.sh
#
# A real ODK Central needs its own Postgres, Enketo, nginx and a verified
# account before one submission exists. This serves the two OData endpoints the
# connector's ODK transport calls, from an editable JSON fixture, so a developer
# can watch records move today and swap base_url for a real server later.
#
# Env:
#   ODK_MOCK_PORT        listen port (default 8071)
#   ODK_SAMPLES_FILE     fixture path (default generated/odk/<form_id>.json)
#   REGENERATE_SAMPLES=1 overwrite an existing fixture
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/ext-stack.sh"
# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/run-service.sh"
# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/ensure-psycopg2-python.sh"

ext_stack_resolve "${EXT:-${1:-}}"

MOCK_URL="http://127.0.0.1:${EXT_ODK_MOCK_PORT}/health"
SAMPLES_FILE="${ODK_SAMPLES_FILE:-${ROOT_DIR}/generated/odk/${EXT_ODK_FORM_ID}.json}"

# An extension may ship its own fixture; prefer it over the generated one.
REPO_FIXTURE="${EXT_PRODUCT_REPO_PATH}/docker/odk-samples/${EXT_ODK_FORM_ID}.json"
if [[ -z "${ODK_SAMPLES_FILE:-}" && -f "$REPO_FIXTURE" ]]; then
  SAMPLES_FILE="$REPO_FIXTURE"
  echo "==> Using the fixture shipped with ${EXT_VARIANT}: ${SAMPLES_FILE}"
fi

if [[ "$SAMPLES_FILE" != "$REPO_FIXTURE" ]]; then
  echo "==> Preparing the ODK submission fixture ..."
  python_bin="$(ensure_psycopg2_python "$ROOT_DIR")"
  force_arg=()
  [[ "${REGENERATE_SAMPLES:-0}" == "1" ]] && force_arg=(--force)
  "$python_bin" "${ROOT_DIR}/scripts/lib/make_odk_samples.py" \
    --out "$SAMPLES_FILE" \
    --form-id "${EXT_ODK_FORM_ID}" \
    --md-dsn "$(ext_stack_dsn "${EXT_MASTER_DATA_DB}")" \
    "${force_arg[@]}"
fi

echo "==> Starting the mock ODK Central on :${EXT_ODK_MOCK_PORT} ..."
run_service_stop "ext-odk-mock" "odk_mock_central.py"
# The mock is stdlib-only, so it does not need (and this repo does not have)
# a venv at ROOT_DIR.
RUN_SERVICE_NO_VENV=1 \
run_service "ext-odk-mock" "${ROOT_DIR}" "${ROOT_DIR}/.env" \
  python3 "${ROOT_DIR}/scripts/lib/odk_mock_central.py" \
  --host 127.0.0.1 --port "${EXT_ODK_MOCK_PORT}" --submissions "$SAMPLES_FILE"

if ! ext_stack_wait_http "$MOCK_URL" 200 15 "${ROOT_DIR}/generated/run/ext-odk-mock.pid"; then
  echo "FAIL mock ODK Central did not start on :${EXT_ODK_MOCK_PORT}" >&2
  tail -n 30 "${ROOT_DIR}/generated/run/ext-odk-mock.log" 2>/dev/null >&2 || true
  exit 1
fi

count="$(curl -sS "$MOCK_URL" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("submissions", "?"))')"
echo "OK   mock ODK Central ${MOCK_URL} -> 200 (${count} submissions)"
echo "     OData: http://127.0.0.1:${EXT_ODK_MOCK_PORT}/v1/projects/1/forms/${EXT_ODK_FORM_ID}.svc/Submissions"
echo "     Fixture: ${SAMPLES_FILE}"
