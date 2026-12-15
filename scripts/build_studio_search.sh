#!/bin/bash
set -euo pipefail
cd "${1:-${WIMM_RUST_ROOT:-$(dirname "$0")/../Rust}}"
export MACOSX_DEPLOYMENT_TARGET=14.0
export CARGO_TARGET_DIR="$PWD/target"
if ! command -v cargo >/dev/null; then export PATH="$HOME/.cargo/bin:$PATH"; fi
cargo rustc --locked --release -j 2 -p wimm-core --lib --crate-type cdylib >&2
echo "$CARGO_TARGET_DIR/release/libwimm_core.dylib"
