#!/bin/bash
set -euo pipefail
# Release, install and iOS builds stay in the main checkout (scripts/slot_run.py).
"$(dirname "$0")/slot_run.sh" --require-main "$0" || exit
cd "$(dirname "$0")/.."
source scripts/build_budget.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export WIMM_TEST_MODE=1 WIMM_BASE_DIR="$tmp/library" WIMM_PARAKEET_HELPER="$HOME/.local/share/wimm/WimmParakeet"
[[ -x "$WIMM_PARAKEET_HELPER" ]]
bin="$PWD/.build/release"
lib="${WIMM_RUST_ROOT:-$PWD/Rust}/target/release/libwimm_core.dylib"
[[ -f "$lib" && -f "$bin/WimmSecretary.o" ]]
say -v Milena --data-format=LEF32@48000 -o "$tmp/speech.wav" 'Сегодня утром в городе открылась новая библиотека. В читальном зале можно выбрать книгу и послушать музыку.'
swiftc -swift-version 5 -enable-upcoming-feature IsolatedDefaultValues -parse-as-library -O -whole-module-optimization -num-threads "$WIMM_BUILD_JOBS" -target arm64-apple-macosx14.0 -I "$bin" \
    -I "$bin/include" -I .build/checkouts/FluidAudio/Sources/FastClusterWrapper/include \
    -I .build/checkouts/FluidAudio/Sources/MachTaskSelfWrapper/include \
    scripts/StudioCaptureLoad.swift Sources/WimmDocumentUI/*.swift Apps/WimmStudio/Sources/WimmStudio/Conversation/RustStudioSearch.swift \
    "$bin"/{WimmDomain,WimmInfrastructure,WimmSecretary,WimmTeraRuntime,WimmParakeetRuntime,FluidAudio,FastClusterWrapper,MachTaskSelfWrapper,LuxTtsG2pResources}.o \
    -L "$bin" -ltext_processing_rs -lc++ -lsqlite3 -Xlinker -dead_strip -o "$tmp/load"
python3 - <<'PY'
from pathlib import Path
import os
folder = Path(os.environ["WIMM_BASE_DIR"]) / "corpus" / "Recordings"
folder.mkdir(parents=True)
for i in range(14000):
    word = "маяк" if i % 2 else "парус"
    (folder / f"Wimm_2026-01-01_00-00-00_{i:08X}.md").write_text("Открылась городская библиотека. " * 160 + word)
PY
"$tmp/load" "$lib" "$tmp/speech.wav"
