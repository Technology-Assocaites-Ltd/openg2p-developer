#!/usr/bin/env bash
# Everything for one extension, in order: registry, then PBMS, then the
# connector with its sample ODK pipeline, then a verification pass.
#
#   EXT=vsss bash scripts/ext-up.sh
#
# Each step is also a standalone script, so a failure here can be retried on
# its own without redoing the rest:
#   EXT=vsss make ext-registry-up
#   EXT=vsss make ext-pbms-up
#   EXT=vsss make ext-connector-up
#
# Env:
#   WITH_PBMS=0       skip PBMS
#   WITH_CONNECTOR=0  skip the connector and the ODK sample
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/ext-stack.sh"
ext_stack_resolve "${EXT:-${1:-}}"
export EXT="${EXT_TOKEN}"

echo "###############################################################"
echo "# 1/3  Registry (SR)"
echo "###############################################################"
bash "${ROOT_DIR}/scripts/ext-registry-up.sh"

if [[ "${WITH_PBMS:-1}" == "1" ]]; then
  echo
  echo "###############################################################"
  echo "# 2/3  PBMS"
  echo "###############################################################"
  bash "${ROOT_DIR}/scripts/ext-pbms-up.sh"
else
  echo "Skipping PBMS (WITH_PBMS=0)."
fi

if [[ "${WITH_CONNECTOR:-1}" == "1" ]]; then
  echo
  echo "###############################################################"
  echo "# 3/3  Connector + sample ODK pipeline"
  echo "###############################################################"
  bash "${ROOT_DIR}/scripts/ext-connector-up.sh"
else
  echo "Skipping the connector (WITH_CONNECTOR=0)."
fi

echo
echo "###############################################################"
echo "# Verification"
echo "###############################################################"
bash "${ROOT_DIR}/scripts/ext-verify.sh"
