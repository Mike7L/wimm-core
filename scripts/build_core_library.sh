#!/bin/bash
# Builds the Rust core as a library and prints its path. Unsigned: `wimm-cli` and Studio load it
# in tests. In a worktree it runs only inside a build slot, called by the script that has the slot.
set -euo pipefail
source "$(dirname "$0")/build_budget.sh"
_wimm_build_here || { echo "build_core_library.sh: run it from a script in a build slot (scripts/slot_run.sh)" >&2; exit 3; }
cd "${1:-${WIMM_RUST_ROOT:-$(dirname "$0")/../Rust}}"
export MACOSX_DEPLOYMENT_TARGET=14.0
export CARGO_TARGET_DIR="$PWD/target"
if ! command -v cargo >/dev/null; then export PATH="$HOME/.cargo/bin:$PATH"; fi
# A slot builds debug only and has those dependencies already (scripts/slot_run.py).
profile=release; option=--release
if [[ -n "${WIMM_SLOT_CALLER:-}" ]]; then profile=debug; option=--profile=dev; fi
cargo rustc --locked "$option" -j 2 -p wimm-core --lib --crate-type cdylib >&2
echo "$CARGO_TARGET_DIR/$profile/libwimm_core.dylib"
