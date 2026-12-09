#!/usr/bin/env bash
# Check what is actually running and whether data really moves between the
# three pieces. Read-only: starts nothing, changes nothing.
#
#   EXT=vsss bash scripts/ext-verify.sh
#
# Exits non-zero if a piece that is up is also broken. A piece that was never
# started is reported as "not running" and does not fail the run, so this is
# safe to use after bringing up only the SR.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/ext-stack.sh"
ext_stack_resolve "${EXT:-${1:-}}"

PBMS_HTTP_PORT="${PBMS_HTTP_PORT:-8069}"
PBMS_STAFF_API_PORT="${PBMS_STAFF_API_PORT:-8050}"

fail=0
section() { echo; echo "── $* ──"; }
ok()   { printf 'OK    %s\n' "$*"; }
bad()  { printf 'FAIL  %s\n' "$*" >&2; fail=1; }
skip() { printf 'SKIP  %s\n' "$*"; }

q() { ext_stack_psql -d "$1" -tAc "$2" 2>/dev/null | tr -d '[:space:]'; }

ext_stack_banner

# ---------------------------------------------------------------- 1. registry
section "Registry (SR)"
if ext_stack_http_ok "http://127.0.0.1:${EXT_STAFF_API_PORT}/docs" 200; then
  ok "staff API      :${EXT_STAFF_API_PORT}"
else
  bad "staff API      :${EXT_STAFF_API_PORT} is not answering"
fi
if ext_stack_http_ok "http://127.0.0.1:${EXT_PARTNER_API_PORT}/ping" 200; then
  ok "partner API    :${EXT_PARTNER_API_PORT}"
else
  bad "partner API    :${EXT_PARTNER_API_PORT} is not answering"
fi
if ext_stack_http_ok "http://127.0.0.1:${EXT_UI_PORT}" "200 302 307"; then
  ok "staff UI       :${EXT_UI_PORT}"
else
  skip "staff UI       :${EXT_UI_PORT} is not answering"
fi

registers="$(q "${EXT_REGISTRY_DB}" "SELECT count(*) FROM g2p_register_definitions")"
if [[ "${registers:-0}" -gt 0 ]]; then
  ok "metadata       ${registers} register definitions in ${EXT_REGISTRY_DB}"
else
  bad "metadata       ${EXT_REGISTRY_DB} has no register definitions — the seed never ran"
fi

geo="$(q "${EXT_MASTER_DATA_DB}" "SELECT count(*) FROM g2p_geo_level_values")"
if [[ "${geo:-0}" -gt 0 ]]; then
  ok "geo            ${geo} geo values in ${EXT_MASTER_DATA_DB}"
else
  skip "geo            ${EXT_MASTER_DATA_DB} has no geo values (LOAD_GEO_DATA was false)"
fi

for table in g2p_register_households g2p_register_individuals; do
  rows="$(q "${EXT_REGISTRY_DB}" "SELECT count(*) FROM ${table}")"
  [[ -n "$rows" ]] && printf '      %-30s %s rows\n' "$table" "$rows"
done

# ------------------------------------------------------------- 2. SR <-> PBMS
section "PBMS and the SR <-> PBMS read path"
pbms_up=0
if ext_stack_http_ok "http://127.0.0.1:${PBMS_STAFF_API_PORT}/docs" 200; then
  ok "staff API      :${PBMS_STAFF_API_PORT}"
  pbms_up=1
else
  skip "staff API      :${PBMS_STAFF_API_PORT} is not running"
fi
if ext_stack_http_ok "http://127.0.0.1:${PBMS_HTTP_PORT}/web/login" 200; then
  ok "Odoo           :${PBMS_HTTP_PORT}"
  pbms_up=1
else
  skip "Odoo           :${PBMS_HTTP_PORT} is not running"
fi

if [[ "$pbms_up" == "1" ]]; then
  register_upper="$(printf '%s' "${EXT_PBMS_REGISTER}" | tr '[:lower:]-' '[:upper:]_')"
  env_file="${ROOT_DIR}/generated/pbms/celery-workers.env"
  dsn="$(sed -n "s/^REGISTRY_ADAPTERS_${register_upper}_CONNECTION_STRING=\"\(.*\)\"$/\1/p" "$env_file" 2>/dev/null)"
  conn="$(sed -n "s/^REGISTRY_ADAPTERS_${register_upper}_CONNECTOR=\"\(.*\)\"$/\1/p" "$env_file" 2>/dev/null)"
  if [[ -z "$dsn" ]]; then
    bad "adapter        REGISTRY_ADAPTERS_${register_upper}_CONNECTION_STRING is missing from generated/pbms/celery-workers.env"
    echo "      Every PBMS task on register '${EXT_PBMS_REGISTER}' will raise RegistryConnectionError." >&2
    echo "      Fix: EXT=${EXT_TOKEN} make ext-pbms-up  (regenerates the env from templates/pbms-*.env.tpl)" >&2
  else
    ok "adapter        register '${EXT_PBMS_REGISTER}' via ${conn}"
    # Prove the DSN parses and that the register table PBMS reads is reachable
    # through it, rather than only that a string is present.
    adapters_src="$(ls -d "$(dirname "$(readlink -f "$ROOT_DIR" 2>/dev/null || echo "$ROOT_DIR")")"/openg2p-workspace/pbms-connectors/extensions/registry-adapters/src 2>/dev/null || true)"
    if [[ -n "$adapters_src" ]]; then
      if python3 -c "
import sys
sys.path.insert(0, '${adapters_src}')
from openg2p_bg_task_registry_adapters.connection import RegistryConnection
RegistryConnection.parse('${EXT_PBMS_REGISTER}', '${conn}', '${dsn}')
" 2>/dev/null; then
        ok "adapter        connection string parses"
      else
        bad "adapter        connection string is not valid for connector '${conn}'"
      fi
    fi
    if [[ "$conn" == "db" ]]; then
      reachable="$(PGPASSWORD="${POSTGRES_PASSWORD}" psql "$dsn" -tAc \
        "SELECT count(*) FROM g2p_register_households" 2>/dev/null | tr -d '[:space:]')"
      if [[ -n "$reachable" ]]; then
        ok "SR <-> PBMS    PBMS can read g2p_register_households (${reachable} rows)"
      else
        bad "SR <-> PBMS    the adapter DSN cannot read g2p_register_households"
      fi
    fi
  fi

  bgtask_rows="$(q "${PBMS_BGTASK_DB_NAME:-bgtaskdb}" "SELECT count(*) FROM beneficiary_list_details")"
  if [[ -n "$bgtask_rows" ]]; then
    ok "bgtask schema  beneficiary_list_details present (${bgtask_rows} rows)"
  else
    bad "bgtask schema  beneficiary_list_details is missing from ${PBMS_BGTASK_DB_NAME:-bgtaskdb}"
  fi

  # Gen2 PBMS required apps (cash/in-kind live inside g2p_pbms benefit types).
  required_modules=(
    g2p_pbms
    g2p_registry_addon
    g2p_pbms_program_access
    pbms_theme_extension
  )
  modules="$(PGPASSWORD="${PBMS_DB_PASSWORD:-pbmspass}" psql \
    -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT}" -U "${PBMS_DB_USER:-pbmsuser}" \
    -d "${PBMS_DB_NAME:-pbmsdb}" -tAc \
    "SELECT string_agg(name || '=' || state, ' ' ORDER BY name) FROM ir_module_module
      WHERE name IN ('base','queue_job','g2p_pbms','g2p_registry_addon','g2p_pbms_program_access','pbms_theme_extension','g2p_registry_type_addon')" 2>/dev/null)"
  if [[ -n "$modules" ]]; then
    missing=()
    for m in "${required_modules[@]}"; do
      [[ "$modules" == *"${m}=installed"* ]] || missing+=("$m")
    done
    if [[ ${#missing[@]} -eq 0 ]]; then
      ok "Odoo modules   ${modules}"
    else
      bad "Odoo modules   not installed: ${missing[*]} (${modules})"
    fi
  else
    skip "Odoo modules   could not read ir_module_module"
  fi

  pgrep -f "openg2p_bg_task_celery_beat_producers.main.celery_app beat" >/dev/null \
    && ok "celery beat    running" || bad "celery beat    not running"
  pgrep -f "bg_task_worker_queue" >/dev/null \
    && ok "celery worker  running" || bad "celery worker  not running"
fi

# ----------------------------------------------------------- 3. the connector
section "Connector and the ODK pipeline"
if ext_stack_http_ok "http://127.0.0.1:${EXT_CONNECTOR_PORT}/health" 200; then
  ok "connector API  :${EXT_CONNECTOR_PORT}"

  CONNECTOR_UI_PORT="${CONNECTOR_UI_PORT:-5173}"
  if ext_stack_http_ok "http://127.0.0.1:${CONNECTOR_UI_PORT}/" 200; then
    ok "connector UI   :${CONNECTOR_UI_PORT} (Vite admin SPA)"
  else
    bad "connector UI   :${CONNECTOR_UI_PORT} not answering — EXT=${EXT_TOKEN} make ext-connector-up (API / is not the SPA)"
  fi

  pgrep -f "openg2p_connector_service.worker worker" >/dev/null \
    && ok "celery worker  running" || bad "celery worker  not running"
  pgrep -f "openg2p_connector_service.worker beat" >/dev/null \
    && ok "celery beat    running" || skip "celery beat    not running (scheduled polls are off)"

  if ext_stack_http_ok "http://127.0.0.1:${EXT_ODK_MOCK_PORT}/health" 200; then
    subs="$(curl -sS "http://127.0.0.1:${EXT_ODK_MOCK_PORT}/health" \
      | python3 -c 'import json,sys; print(json.load(sys.stdin).get("submissions","?"))' 2>/dev/null)"
    ok "ODK source     mock on :${EXT_ODK_MOCK_PORT} (${subs} submissions)"
  else
    skip "ODK source     mock on :${EXT_ODK_MOCK_PORT} is not running"
  fi

  summary="$(curl -sS "http://127.0.0.1:${EXT_CONNECTOR_PORT}/connectors" 2>/dev/null | python3 -c '
import json, sys
try:
    rows = json.load(sys.stdin)
except Exception:
    print("PARSE_ERROR"); raise SystemExit
if not rows:
    print("NONE"); raise SystemExit
for r in rows:
    print("|".join([
        r.get("name", "?"), r.get("transport_type", "?"),
        str(r.get("enabled")), str(r.get("last_poll_status")),
        str(r.get("last_poll_fetched")), str(r.get("last_poll_error") or "")[:120],
    ]))
' 2>/dev/null)"
  if [[ "$summary" == "NONE" || -z "$summary" ]]; then
    skip "pipelines      none defined (EXT=${EXT_TOKEN} make ext-odk-pipeline)"
  elif [[ "$summary" == "PARSE_ERROR" ]]; then
    bad "pipelines      /connectors did not return JSON"
  else
    while IFS='|' read -r name transport enabled status fetched error; do
      [[ -z "$name" ]] && continue
      printf '      %-34s %-12s enabled=%-5s last_poll=%s fetched=%s\n' \
        "$name" "$transport" "$enabled" "$status" "$fetched"
      [[ -n "$error" && "$error" != "None" ]] && printf '        last error: %s\n' "$error"
    done <<< "$summary"
  fi

  # limit is capped at 100 by the API; asking for more returns a FastAPI
  # validation error body, not a list.
  runs="$(curl -sS "http://127.0.0.1:${EXT_CONNECTOR_PORT}/runs?limit=100" 2>/dev/null | python3 -c '
import json, sys
from collections import Counter
try:
    body = json.load(sys.stdin)
except Exception:
    raise SystemExit
if isinstance(body, dict):
    if "detail" in body:          # error body, not a page of runs
        raise SystemExit
    items = body.get("items") or []
else:
    items = body or []
counts = Counter((i.get("status") or "?") for i in items if isinstance(i, dict))
print(" ".join(f"{k}={v}" for k, v in sorted(counts.items())))
' 2>/dev/null)"
  if [[ -n "$runs" && "$runs" != "none" ]]; then
    ok "ingestion runs ${runs}"
    if [[ "$runs" == *"FAILED"* || "$runs" == *"failed"* ]]; then
      echo "      Inspect a failure: curl -s http://127.0.0.1:${EXT_CONNECTOR_PORT}/dlq | python3 -m json.tool" >&2
    fi
  else
    skip "ingestion runs none yet"
  fi

  # The real proof of ODK -> SR is an intake form submission. The ingestion
  # pipeline ends there: g2p_register_change_requests only gains a row later,
  # when a submission is approved into the register, so it stays 0 on a stack
  # where nobody has approved anything yet.
  subs="$(q "${EXT_REGISTRY_DB}" "SELECT count(*) FROM g2p_intake_form_submissions")"
  inds="$(q "${EXT_REGISTRY_DB}" "SELECT count(*) FROM g2p_intake_form_individuals")"
  hhs="$(q "${EXT_REGISTRY_DB}" "SELECT count(*) FROM g2p_intake_form_households")"
  crs="$(q "${EXT_REGISTRY_DB}" "SELECT count(*) FROM g2p_register_change_requests")"
  if [[ "${subs:-0}" -gt 0 ]]; then
    ok "ODK -> SR      ${subs} intake submission(s): ${inds:-0} individual, ${hhs:-0} household; ${crs:-0} approved into the register"
  else
    skip "ODK -> SR      no intake submissions in ${EXT_REGISTRY_DB} yet"
  fi

  # A record that stalls mid-pipeline is worse than one that fails loudly: the
  # connector reports SUCCESS because the partner API accepted it.
  stuck="$(q "${EXT_REGISTRY_DB}" "SELECT count(*) FROM incoming_classified_data WHERE transformation_status <> 'PROCESSED' OR ingestion_status NOT IN ('PROCESSED','NOT_APPLICABLE')")"
  if [[ "${stuck:-0}" -gt 0 ]]; then
    bad "pipeline       ${stuck} record(s) stuck before ingestion"
    echo "      psql \"\$(dsn)\" -c \"SELECT ingest_id, transformation_status, ingestion_status, transformation_latest_error_code, ingestion_latest_error_code FROM incoming_classified_data WHERE transformation_status <> 'PROCESSED' OR ingestion_status NOT IN ('PROCESSED','NOT_APPLICABLE')\"" >&2
  elif [[ "${subs:-0}" -gt 0 ]]; then
    ok "pipeline       every ingested record reached an intake submission"
  fi

  model="$(printf '%s' "${EXT_TOKEN}" | tr '[:lower:]-' '[:upper:]_')_ODK_V1"
  dm="$(q "${EXT_REGISTRY_DB}" "SELECT count(*) FROM data_models WHERE data_model_mnemonic='${model}'")"
  kp="$(q "${EXT_REGISTRY_DB}" "SELECT count(*) FROM incoming_model_key_paths k JOIN data_models d ON d.data_model_id=k.data_model_id WHERE d.data_model_mnemonic='${model}'")"
  sp="$(q "${EXT_REGISTRY_DB}" "SELECT count(*) FROM incoming_model_semantic_patterns p JOIN data_models d ON d.data_model_id=p.data_model_id WHERE d.data_model_mnemonic='${model}'")"
  tp="$(q "${EXT_REGISTRY_DB}" "SELECT count(*) FROM incoming_templates t JOIN data_models d ON d.data_model_id=t.data_model_id WHERE d.data_model_mnemonic='${model}'")"
  if [[ "${dm:-0}" -gt 0 && "${kp:-0}" -gt 0 && "${sp:-0}" -gt 0 && "${tp:-0}" -gt 0 ]]; then
    ok "inbound rules  ${model}: key_paths=${kp} semantic_patterns=${sp} templates=${tp}"
  else
    bad "inbound rules  ${model} incomplete (data_model=${dm:-0} key_paths=${kp:-0} semantic_patterns=${sp:-0} templates=${tp:-0})"
    echo "      The registry cannot accept this pipeline's records until all four exist." >&2
    echo "      See docs/extension-stack-setup.md, 'The registry side of an inbound pipeline'." >&2
  fi
else
  skip "connector API  :${EXT_CONNECTOR_PORT} is not running"
fi

echo
if [[ "$fail" -eq 0 ]]; then
  echo "All started pieces are healthy."
else
  echo "Some checks failed — see FAIL lines above." >&2
fi
exit "$fail"
