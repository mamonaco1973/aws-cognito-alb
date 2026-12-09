#!/bin/bash
# ================================================================================
# File: build_layer.sh
# ================================================================================
#
# Purpose:
#   Builds the Lambda layer with PyJWT and cryptography into
#   01-core/build/layer/python, using Linux x86_64 wheels for Python 3.14 so
#   the result runs on Lambda whatever machine builds it.
#
#   apply.sh always runs it. destroy.sh runs it only when the directory is
#   missing (Terraform reads the layer's archive_file even on destroy).
# ================================================================================

set -euo pipefail

cd "$(dirname "$0")/01-core"

LAYER_DIR="build/layer/python"

echo "NOTE: Building PyJWT layer in 01-core/${LAYER_DIR}..."

rm -rf build/layer
mkdir -p "${LAYER_DIR}"

python3 -m pip install \
  --quiet \
  --disable-pip-version-check \
  --target "${LAYER_DIR}" \
  --platform manylinux2014_x86_64 \
  --implementation cp \
  --python-version 3.14 \
  --only-binary=:all: \
  "pyjwt[crypto]>=2.10,<3"

# Not needed at runtime; keeps the zip hash stable between builds.
rm -rf "${LAYER_DIR}/bin"
find "${LAYER_DIR}" -name "__pycache__" -type d -prune -exec rm -rf {} +

echo "NOTE: Layer built."
