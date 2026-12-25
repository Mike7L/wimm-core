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
    tmp=$(mktemp -d)
    trap 'rm -f "$tmp/live.json" "$tmp/document.json" "$tmp/evidence.json" "$tmp/marks.json"; rmdir "$tmp"' EXIT
    # Swift and this program change one marks file at the same time.
    cargo build -j 2 --locked -p wimm-cli
    # From the root build, like scripts/test_wimm_fast.sh: no second graph in Packages/WimmCore/.build.
    WIMM_TEST_SCOPE=core WIMM_TEST_MODE=1 WIMM_PARITY_OUTPUT="$tmp/live.json" \
        WIMM_DOCUMENT_PARITY_OUTPUT="$tmp/document.json" \
        WIMM_EVIDENCE_PARITY_OUTPUT="$tmp/evidence.json" \
        WIMM_MARKS_PARITY_OUTPUT="$tmp/marks.json" \
        WIMM_RUST_MCP="$(cd "${CARGO_TARGET_DIR:-target}" && pwd -P)/debug/wimm" wimm_swift test \
        --package-path "$swift_root" \
        --filter 'WimmCoreTests\.Rust((Recall|Document|Evidence|Marks)Parity|MarksWrite)Tests'
    python3 - crates/wimm-core/tests/swift.json "$tmp/live.json" \
        crates/wimm-core/tests/swift_document.json "$tmp/document.json" \
        crates/wimm-core/tests/swift_evidence.json "$tmp/evidence.json" \
        crates/wimm-core/tests/swift_marks.json "$tmp/marks.json" <<'PY'
import json, sys
def compare(path, a, b):
    if isinstance(a, dict) and isinstance(b, dict) and a.keys() == b.keys():
        for key in a:
            compare(f"{path}.{key}", a[key], b[key])
    elif a != b:
        sys.exit(f"{path}: expected {a!r}, Swift returned {b!r}")
def load(path):
    with open(path) as f:
        data = json.load(f)
    if "search" in data:
        data["search"] = {item["case"]["name"]: item for item in data["search"]}
    return data
compare("reference", *map(load, sys.argv[1:3]))
compare("document", *map(load, sys.argv[3:5]))
compare("evidence", *map(load, sys.argv[5:7]))
compare("marks", *map(load, sys.argv[7:9]))
PY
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
