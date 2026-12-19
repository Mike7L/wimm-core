#!/bin/bash
set -euo pipefail
# Release, install and iOS builds stay in the main checkout (scripts/slot_run.py).
"$(dirname "$0")/slot_run.sh" --require-main "$0" || exit
cd "${1:-${WIMM_RUST_ROOT:-$(dirname "$0")/../Rust}}"
export MACOSX_DEPLOYMENT_TARGET=14.0
export CARGO_TARGET_DIR="$PWD/target"
if ! command -v cargo >/dev/null; then export PATH="$HOME/.cargo/bin:$PATH"; fi
cargo rustc --locked --release -j 2 -p wimm-core --lib --crate-type cdylib >&2
echo "$CARGO_TARGET_DIR/release/libwimm_core.dylib"
