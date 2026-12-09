#!/usr/bin/env bash
# Stop the native pieces this tooling starts: PBMS (Odoo, staff API, Celery),
# the connector (API, worker, beat) and the mock ODK Central.
#
#   bash scripts/ext-down.sh            # everything native
#   PIECES="connector odk" bash scripts/ext-down.sh
#
# The Docker registry stack is separate on purpose — stop it with
# `make docker-down`, so stopping PBMS never takes the SR with it.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/run-service.sh"

PIECES="${PIECES:-pbms connector odk}"

stop() {
  local name="$1"; shift
  if [[ -f "${ROOT_DIR}/generated/run/${name}.pid" ]] || pgrep -f "$1" >/dev/null 2>&1; then
    echo "Stopping ${name} ..."
    run_service_stop "$name" "$@" || true
  fi
}

for piece in $PIECES; do
  case "$piece" in
    pbms)
      stop "pbms-odoo"               "odoo-bin"
      stop "pbms-staff-api"          "openg2p_pbms_staff_portal_api.main"
      stop "pbms-celery-beat"        "openg2p_bg_task_celery_beat_producers.main.celery_app beat"
      stop "pbms-celery-beat-worker" "openg2p_bg_task_celery_beat_producers.main.celery_app worker -Q celery"
      stop "pbms-celery-worker"      "bg_task_worker_queue"
      ;;
    connector)
      stop "ext-connector-ui"     "registry-connector/ui" "vite"
      stop "ext-connector-api"    "openg2p_connector_service.main"
      stop "ext-connector-worker" "openg2p_connector_service.worker worker"
      stop "ext-connector-beat"   "openg2p_connector_service.worker beat"
      # Names used by the older vsss-only scripts.
      stop "vsss-connector-api"    "openg2p_connector_service.main"
      stop "vsss-connector-worker" "openg2p_connector_service.worker worker"
      stop "vsss-connector-beat"   "openg2p_connector_service.worker beat"
      ;;
    odk)
      stop "ext-odk-mock" "odk_mock_central.py"
      ;;
    *)
      echo "Unknown piece '${piece}'. Use: pbms connector odk" >&2
      ;;
  esac
done

echo "Done. The Docker registry stack is untouched (make docker-down to stop it)."
