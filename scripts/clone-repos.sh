#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/workspace-path.sh"
# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/clone-profiles.sh"

PROFILE="${1:-${PROFILE:-${SETUP_PROFILE:-registry}}}"
PROFILE="$(clone_profile_normalize "$PROFILE")"

OPENG2P_WORKSPACE="$(workspace_open)"
mkdir -p "$OPENG2P_WORKSPACE"

ODOO_REF="${ODOO_REF:-17.0}"
PBMS_REF="${PBMS_REF:-develop}"
REGISTRY_REF="${REGISTRY_REF:-1.2}"
IAM_REF="${IAM_REF:-develop}"
MASTER_DATA_REF="${MASTER_DATA_REF:-develop}"
FARMER_REGISTRY_REF="${FARMER_REGISTRY_REF:-1.3}"
NSR_REF="${NSR_REF:-1.1}"
# Default must match .env.example: develop is still the old fat build model
# (RP_VERSION 1.2.2-rc.509, extension 1.0.0, no amd64 FROM pin), which does not
# work against the rc.557 platform pin this repo ships.
VSSS_REF="${VSSS_REF:-feat/vsss-1.2-inverted-build}"
G2P_BRIDGE_REF="${G2P_BRIDGE_REF:-develop}"
SPAR_REF="${SPAR_REF:-develop}"
AWE_REF="${AWE_REF:-develop}"
REGISTRY_CONNECTOR_REF="${REGISTRY_CONNECTOR_REF:-develop}"

clone_repo() {
  local name="$1"
  local url="$2"
  local ref="$3"
  local path="$4"
  local depth="${5:-}"

  local target="${OPENG2P_WORKSPACE}/${path}"
  if [[ -d "${target}/.git" ]]; then
    echo "==> Updating ${name} (${target})"
    # Clones below are --single-branch, so the remote only tracks the ref it was
    # first cloned at and `git fetch origin` never sees any other branch. When
    # the pinned ref later changes, the checkout below then fails with
    # "pathspec ... did not match any file(s) known to git" on a repo that looks
    # perfectly healthy. Widen the refspec before fetching so a repin works.
    git -C "$target" remote set-branches origin '*' 2>/dev/null || true
    if [[ -n "$depth" ]]; then
      git -C "$target" fetch --depth "$depth" origin "$ref" 2>/dev/null \
        || git -C "$target" fetch --tags --prune origin
    else
      git -C "$target" fetch --tags --prune origin
    fi
    git -C "$target" checkout "$ref" 2>/dev/null || git -C "$target" checkout -B "$ref" "origin/${ref}"
    git -C "$target" pull --ff-only origin "$ref" 2>/dev/null || true
  else
    echo "==> Cloning ${name} -> ${target}"
    mkdir -p "$(dirname "$target")"
    if [[ -n "$depth" ]]; then
      if git clone --depth "$depth" --single-branch --branch "$ref" "$url" "$target"; then
        return 0
      fi
      echo "    Shallow clone failed; retrying full single-branch clone ..." >&2
    fi
    git clone --branch "$ref" --single-branch "$url" "$target" 2>/dev/null || {
      git clone "$url" "$target"
      git -C "$target" checkout "$ref"
    }
  fi
}

clone_repo_key() {
  local key="$1"
  case "$key" in
    odoo)
      clone_repo "Odoo 17" "https://github.com/odoo/odoo.git" "$ODOO_REF" "odoo17" "1"
      ;;
    pbms)
      clone_repo "OpenG2P PBMS" "https://github.com/OpenG2P/pbms.git" "$PBMS_REF" "pbms"
      ;;
    pbms_connectors)
      clone_repo "OpenG2P PBMS Connectors" "https://github.com/OpenG2P/pbms-connectors.git" "$PBMS_REF" "pbms-connectors"
      ;;
    registry_connector)
      clone_repo "OpenG2P Registry Connector" "https://github.com/OpenG2P/registry-connector.git" "$REGISTRY_CONNECTOR_REF" "registry-connector"
      ;;
    odoo_commons)
      clone_repo "OpenG2P Odoo Commons" "https://github.com/OpenG2P/openg2p-odoo-commons.git" "$PBMS_REF" "openg2p-odoo-commons"
      ;;
    registry_platform)
      clone_repo "Registry Platform" "https://gitlab.com/openg2p/registry/registry-platform.git" "$REGISTRY_REF" "registry-platform"
      ;;
    iam_service)
      clone_repo "IAM Service" "https://github.com/OpenG2P/iam-service.git" "$IAM_REF" "iam-service"
      ;;
    master_data_service)
      clone_repo "Master Data Service" "https://gitlab.com/openg2p/master-data-service.git" "$MASTER_DATA_REF" "master-data-service"
      ;;
    openg2p_data)
      clone_repo "OpenG2P Sample Data" "https://github.com/OpenG2P/openg2p-data.git" "develop" "openg2p-data"
      ;;
    farmer_registry)
      clone_repo "Farmer Registry" "https://gitlab.com/openg2p/registry/farmer-registry.git" "$FARMER_REGISTRY_REF" "farmer-registry"
      ;;
    national_social_registry)
      clone_repo "National Social Registry" "https://gitlab.com/openg2p/registry/national-social-registry.git" "$NSR_REF" "national-social-registry"
      ;;
    village_social_security_registry)
      clone_repo "Village Social Security System" "https://github.com/Technology-Assocaites-Ltd/openg2p-registry-refugee-extensions.git" "$VSSS_REF" "village-social-security-registry"
      ;;
    g2p_bridge)
      clone_repo "G2P Bridge" "https://github.com/OpenG2P/g2p-bridge.git" "$G2P_BRIDGE_REF" "g2p-bridge"
      ;;
    spar)
      clone_repo "SPAR" "https://github.com/OpenG2P/spar.git" "$SPAR_REF" "spar"
      ;;
    awe)
      clone_repo "Approval Workflow Engine (AWE)" "https://gitlab.com/openg2p/awe.git" "$AWE_REF" "awe"
      ;;
    *)
      echo "Unknown repository key: ${key}" >&2
      return 1
      ;;
  esac
}

# CLONE_REPO_KEYS lets a caller ask for exactly the repositories it needs instead
# of a whole profile. The Docker paths use it: docker-vsss-up only needs the VSSS
# product repo, because IAM, AWE, Master Data and the registry platform all run
# as published images there and their source is never read.
if [[ -n "${CLONE_REPO_KEYS:-}" ]]; then
  REPO_KEYS="$CLONE_REPO_KEYS"
  PROFILE="${PROFILE} (explicit keys: ${CLONE_REPO_KEYS})"
else
  REPO_KEYS="$(clone_profile_repo_keys "$PROFILE" || exit 1)"
fi

echo "============================================="
echo " Clone profile: ${PROFILE}"
echo " Workspace    : ${OPENG2P_WORKSPACE}"
echo "============================================="

if [[ -z "$REPO_KEYS" ]]; then
  echo "No product repositories required for profile '${PROFILE}'."
else
  for key in $REPO_KEYS; do
    clone_repo_key "$key"
  done
fi

echo
echo "Repositories for profile '${PROFILE}' are under: ${OPENG2P_WORKSPACE}"
echo "Other profiles: make clone-profiles"
echo "Next: make generate && make infra-up"
