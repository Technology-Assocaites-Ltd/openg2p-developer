#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/registry-variant.sh"

VARIANT="${VARIANT:-${1:-farmer-registry}}"
registry_variant_validate "$VARIANT"
registry_variant_paths "$VARIANT"

REGISTRY_ROOT="${OPENG2P_WORKSPACE}/registry-platform"
CORE_DIR="${REGISTRY_ROOT}/core/openg2p-registry-core"
IAM_CORE_DIR="${OPENG2P_WORKSPACE}/iam-service/iam-core"
API_DIR="${REGISTRY_ROOT}/apis/openg2p-registry-staff-api"
CELERY_DIR="${REGISTRY_ROOT}/celery/openg2p-registry-celery-worker"
CELERY_BEAT_DIR="${REGISTRY_ROOT}/celery/openg2p-registry-celery-beat"

for project_dir in "$API_DIR" "$CELERY_DIR" "$CELERY_BEAT_DIR"; do
  if [[ ! -d "$project_dir" ]]; then
    echo "Missing ${project_dir}. Run: make clone" >&2
    exit 1
  fi
  bash "${ROOT_DIR}/scripts/install-python-project.sh" "$project_dir"
done

for dep_dir in "$CORE_DIR" "$IAM_CORE_DIR" "$EXTENSION_DIR"; do
  if [[ ! -d "$dep_dir" ]]; then
    echo "Missing ${dep_dir}. Run: make clone or make extension-package NAME=${VARIANT}" >&2
    exit 1
  fi
done

# CryptoFactory lives at openg2p_fastapi_common.crypto on develop; PyPI tags
# (e.g. 1.1.6) still only have utils.crypto. Registry core imports the new path.
FASTAPI_COMMON='git+https://github.com/openg2p/openg2p-fastapi-common@develop#subdirectory=openg2p-fastapi-common'

install_into_venv() {
  local project_dir="$1"
  (
    cd "$project_dir"
    # shellcheck disable=SC1091
    source venv/bin/activate
    pip install "$FASTAPI_COMMON" "$CORE_DIR" "$IAM_CORE_DIR" "$EXTENSION_DIR" greenlet openg2p-fastapi-auth
    # fastapi-common's develop pin can pull SQLAlchemy 2.0.20, which crashes on Python 3.13.
    pip install 'SQLAlchemy>=2.0.41,<2.1'
  )
}

install_into_venv "$API_DIR"
install_into_venv "$CELERY_DIR"

(
  cd "$CELERY_BEAT_DIR"
  # shellcheck disable=SC1091
  source venv/bin/activate
  pip install "$FASTAPI_COMMON" "$CORE_DIR" "$IAM_CORE_DIR" "$EXTENSION_DIR" greenlet openg2p-fastapi-auth
  pip install 'SQLAlchemy>=2.0.41,<2.1'
)

echo "Installed registry core, IAM core, and ${VARIANT} extension into API, Celery worker, and Celery beat venvs."
