#!/usr/bin/env bash
# Full pre-release check: every test, the release build,
# the iOS Release build and the web tests. Nothing is signed or installed.
set -euo pipefail
# Release, install and iOS builds stay in the main checkout (scripts/slot_run.py).
"$(dirname "$0")/slot_run.sh" --require-main "$0" || exit

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
source "$ROOT_DIR/scripts/build_budget.sh"

echo "[release-gate] 1/5 swift test"
# With the library, the tests of its binding run instead of being skipped.
WIMM_TEST_SEARCH_DYLIB=$(scripts/build_studio_search.sh)
export WIMM_TEST_SEARCH_DYLIB
WIMM_TEST_MODE=1 wimm_swift test

echo "[release-gate] 2/5 swift build -c release"
wimm_swift build -c release

echo "[release-gate] 3/5 xcodegen generate"
xcodegen generate --quiet

echo "[release-gate] 4/5 xcodebuild iOS Release (no signing)"
wimm_xcodebuild -project Wimm.xcodeproj -scheme WimmiOSApp -configuration Release \
  -destination "generic/platform=iOS" build CODE_SIGNING_ALLOWED=NO

echo "[release-gate] 5/5 web and script tests"
npm --prefix Apps/WimmStudioWeb test
python3 -m unittest discover -s scripts/tests -p 'test_*.py'

echo "[release-gate] PASS"
