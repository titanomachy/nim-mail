#!/usr/bin/env bash
set -euo pipefail

mkdir -p build
cache=$(mktemp -d build/coverage.XXXXXXXX)
trap 'rm -rf "$cache"' EXIT

NIM_MAIL_COVERAGE_DIR="$cache" nimble test -y

# Nim can map several generated C functions to the same Nim source line.
lcov --capture --quiet --no-function-coverage --directory "$cache" \
  --include "$PWD/src/*.nim" \
  --ignore-errors inconsistent,inconsistent,mismatch,mismatch --output-file build/coverage.info
lcov --no-function-coverage --summary build/coverage.info
bash scripts/coverage_badge.sh build/coverage.info build/pages/coverage.svg
