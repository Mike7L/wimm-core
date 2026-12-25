#!/bin/bash
set -euo pipefail
# From a worktree other than the main checkout this runs as a whole in a build slot (scripts/slot_run.py).
[[ "${WIMM_SLOT:-}" == "$(cd "$(dirname "$0")/.." && pwd -P)" ]] || exec "$(dirname "$0")/slot_run.sh" "$0" "$@"
cd "$(dirname "$0")/.."
source scripts/build_budget.sh
RUST_ROOT="$(cd "${WIMM_RUST_ROOT:-Rust}" && pwd)"
node --test Services/WimmExecution/test.mjs Services/WimmExecution/host.test.mjs
export WIMM_TEST_MODE=1
unset WIMM_BASE_DIR
(
  cd "$RUST_ROOT"
  export PATH="$PATH:$HOME/.cargo/bin"
  export CARGO_TARGET_DIR="$PWD/target"
  cargo test --locked -p wimm-worker -j 2
  cargo build --locked -p wimm-worker -j 2
)
export WIMM_SIMULATE="$PWD/Services/WimmExecution/simulate.mjs"
export WIMM_TEST_WORKER="$RUST_ROOT/target/debug/wimm-worker"
export WIMM_FAKE_HC="$RUST_ROOT/crates/wimm-worker/tests/fake_hc.sh"
# With the library, the tests of its binding run instead of being skipped.
WIMM_TEST_SEARCH_DYLIB=$(scripts/build_core_library.sh "$RUST_ROOT")
export WIMM_TEST_SEARCH_DYLIB
wimm_swift test --filter 'ExecutionTests|HerdrDeliveryTests|VikTasksTests|VikAssistantTests.test(Antigravity|PhoneDraft|ArrivedPhoneDraft)'
