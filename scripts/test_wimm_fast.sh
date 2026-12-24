#!/usr/bin/env bash
set -euo pipefail
# From a worktree other than the main checkout this runs as a whole in a build slot (scripts/slot_run.py).
[[ "${WIMM_SLOT:-}" == "$(cd "$(dirname "$0")/.." && pwd -P)" ]] || exec "$(dirname "$0")/slot_run.sh" "$0" "$@"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT_DIR/scripts/build_budget.sh"
export WIMM_BUILD_JOBS
export WIMM_TEST_SCOPE=core
export WIMM_TEST_MODE=1
# Tests must never resolve the user's real library.
TEST_LIBRARY="$(mktemp -d "${TMPDIR:-/tmp}/wimm-fast-tests.XXXXXX")"
trap 'rm -rf "$TEST_LIBRARY"' EXIT
export WIMM_BASE_DIR="$TEST_LIBRARY"

# With the library, the tests of the Rust core's binding run instead of being skipped.
if [[ -z "${WIMM_TEST_SEARCH_DYLIB:-}" ]]; then
  WIMM_TEST_SEARCH_DYLIB="$("$ROOT_DIR/scripts/build_core_library.sh" "$ROOT_DIR/Rust")"
fi
export WIMM_TEST_SEARCH_DYLIB

echo "Running WIMM package tests from the root build..."
(
  # The root package declares WimmCoreTests too, so the tests reuse the WimmCore modules the
  # app build already compiled instead of a second ~1.6 GB build in Packages/WimmCore/.build.
  cd "$ROOT_DIR"
  wimm_swift test --filter WimmCoreTests
)

echo "WIMM fast checks passed."
