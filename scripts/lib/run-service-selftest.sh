#!/usr/bin/env bash
# Portable checks for run_service path resolution. Safe to run from any cwd
# on any machine that has this repo checked out — no hard-coded home paths.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source "${ROOT}/scripts/lib/run-service.sh"

fail=0
assert_eq() {
  local label="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    echo "OK   ${label}"
  else
    echo "FAIL ${label}: got '${got}' want '${want}'" >&2
    fail=1
  fi
}

# Absolute path stays absolute (normalised).
got="$(run_service_abspath "${ROOT}/.env")"
assert_eq "absolute .env" "$got" "${ROOT}/.env"

# Relative path resolves against the caller's cwd, not against a service dir.
got="$(cd "${ROOT}" && run_service_abspath .env)"
assert_eq "relative .env from repo root" "$got" "${ROOT}/.env"

# From /tmp, relative .env resolves to /tmp/.env (caller's cwd), not the repo.
got="$(cd /tmp && run_service_abspath .env)"
assert_eq "relative .env from /tmp resolves to /tmp/.env" "$got" "/tmp/.env"

# Missing env must hard-fail run_service (not silently skip).
if run_service "selftest-missing-env" "${ROOT}" "${ROOT}/.env.does-not-exist" true 2>/dev/null; then
  echo "FAIL run_service should error on missing env" >&2
  fail=1
else
  echo "OK   run_service errors on missing env"
fi

# Relative .env while cwd is /tmp must also hard-fail (no silent pick of a
# service-dir .env).
if (cd /tmp && run_service "selftest-rel-env" "${ROOT}" .env true 2>/dev/null); then
  echo "FAIL run_service from /tmp with relative .env should error" >&2
  fail=1
else
  echo "OK   run_service from /tmp with relative .env errors when /tmp/.env missing"
fi

# Real env + real dir: launcher must source the absolute developer .env even
# though the service cwd is elsewhere.
tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/run-service-selftest.XXXXXX")"
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT
# Tiny stand-in "service" dir with a venv-less no-op — use RUN_SERVICE_NO_VENV.
mkdir -p "${tmpdir}/svc"
RUN_SERVICE_STATE_DIR="${tmpdir}/run"
RUN_SERVICE_NO_VENV=1
run_service "selftest-ok" "${tmpdir}/svc" "${ROOT}/.env" /bin/true
launcher="${RUN_SERVICE_STATE_DIR}/selftest-ok.sh"
if grep -q "source ${ROOT}/.env" "$launcher" || grep -q "source '${ROOT}/.env'" "$launcher" || grep -Fq "source ${ROOT}/.env" "$launcher"; then
  echo "OK   launcher sources absolute repo .env"
elif grep -F "source ${ROOT}/.env" "$launcher"; then
  echo "OK   launcher sources absolute repo .env"
else
  # printf %q may escape differently — accept any absolute form of ROOT/.env
  if grep -E "source .+\\.env" "$launcher" | grep -F ".env" | grep -qF "$(basename "${ROOT}")"; then
    echo "OK   launcher sources absolute repo .env (quoted)"
  elif grep -q "source .*${ROOT}/.env" "$launcher"; then
    echo "OK   launcher sources absolute repo .env"
  else
    echo "FAIL launcher does not source ${ROOT}/.env:" >&2
    cat "$launcher" >&2
    fail=1
  fi
fi
if grep -E "source ['\"]?\.env['\"]?$" "$launcher"; then
  echo "FAIL launcher still sources relative .env" >&2
  fail=1
else
  echo "OK   launcher does not source relative .env"
fi

# Relative command path args must be absolutized (launcher cds into $dir).
# Use the selftest script path itself as a stand-in binary arg.
rel_script="scripts/lib/run-service-selftest.sh"
(
  cd "${ROOT}"
  RUN_SERVICE_STATE_DIR="${tmpdir}/run2"
  RUN_SERVICE_NO_VENV=1
  mkdir -p "${tmpdir}/svc2" "${RUN_SERVICE_STATE_DIR}"
  run_service "selftest-cmdpath" "${tmpdir}/svc2" "${ROOT}/.env" /bin/echo "${rel_script}"
  launcher2="${RUN_SERVICE_STATE_DIR}/selftest-cmdpath.sh"
  if grep -Fq "${ROOT}/${rel_script}" "$launcher2"; then
    echo "OK   relative command path absolutized in launcher"
  else
    echo "FAIL relative command path not absolutized:" >&2
    cat "$launcher2" >&2
    exit 1
  fi
  if grep -E "echo ['\"]?${rel_script}" "$launcher2"; then
    echo "FAIL launcher still has relative command path" >&2
    exit 1
  fi
)

# pbms_odoo_load_env must work from a foreign cwd.
(
  cd /tmp
  # shellcheck disable=SC1091
  source "${ROOT}/scripts/lib/pbms-odoo.sh"
  pbms_odoo_load_env
  test -n "${PBMS_DEV_ROOT}"
  test "${PBMS_DEV_ROOT}" = "${ROOT}"
  test -d "${OPENG2P_WORKSPACE}"
  echo "OK   pbms_odoo_load_env from /tmp -> PBMS_DEV_ROOT=${PBMS_DEV_ROOT}"
)

if [[ "$fail" -ne 0 ]]; then
  echo "run-service selftest FAILED" >&2
  exit 1
fi
echo "run-service selftest passed"
