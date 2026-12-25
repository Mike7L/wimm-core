#!/bin/bash
set -euo pipefail
# From a worktree other than the main checkout this runs as a whole in a build slot (scripts/slot_run.py).
slot_run="$(dirname "$0")/../../scripts/slot_run.sh"
if [[ -x "$slot_run" && "${WIMM_SLOT:-}" != "$(cd "$(dirname "$0")/../.." && pwd -P)" ]]; then exec "$slot_run" "$0" "$@"; fi
cd "$(dirname "$0")/.."
export TZ=UTC
if ! command -v cargo >/dev/null; then
    export PATH="$HOME/.cargo/bin:$PATH"
fi
if [[ ${1:-} != --rust-only ]]; then
    swift_root="${WIMM_SWIFT_ROOT:-..}"
    source "$swift_root/scripts/build_budget.sh"
    # Swift and this program change one marks file at the same time.
    cargo build -j 2 --locked -p wimm-cli
    # From the root build, like scripts/test_wimm_fast.sh: no second graph in Packages/WimmCore/.build.
    WIMM_TEST_SCOPE=core WIMM_TEST_MODE=1 \
        WIMM_RUST_MCP="$(cd "${CARGO_TARGET_DIR:-target}" && pwd -P)/debug/wimm" wimm_swift test \
        --package-path "$swift_root" \
        --filter 'WimmCoreTests\.RustMarksWriteTests'
fi
cargo test -j 2 --locked -p wimm-core --test recall_parity
cargo test -j 2 --locked -p wimm-core --test document_parity
cargo test -j 2 --locked -p wimm-core --test evidence_parity
cargo test -j 2 --locked -p wimm-core --test marks_parity
cargo test -j 2 --locked -p wimm-core --test model_parity
cargo test -j 2 --locked -p wimm-core --test registry_parity
cargo test -j 2 --locked -p wimm-core --test waiting_parity
cargo test -j 2 --locked -p wimm-core --test hold_parity
cargo test -j 2 --locked -p wimm-core --test packet_parity
cargo test -j 2 --locked -p wimm-core --test read_parity
cargo test -j 2 --locked -p wimm-core --test reply_parity
cargo test -j 2 --locked -p wimm-core --test apply_parity
# Recorded there: the dates of the notes are in the texts.
TZ=Europe/Berlin cargo test -j 2 --locked -p wimm-core --test session_parity
TZ=Europe/Berlin cargo test -j 2 --locked -p wimm-core --test pass_parity
cargo test -j 2 --locked -p wimm-core --test comments_parity
cargo test -j 2 --locked -p wimm-core --test pass_checks
cargo test -j 2 --locked -p wimm-core --test reconcile_parity
cargo test -j 2 --locked -p wimm-core --lib
