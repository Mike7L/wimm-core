#!/bin/bash
# Explicitly run on the configured library. No XCTest, results or disk cache.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/build_budget.sh
[[ ${1:-} == --read-only && -z ${WIMM_TEST_MODE+x} ]] || { echo "Use --read-only outside tests"; exit 2; }
lib=$(scripts/build_studio_search.sh "${WIMM_RUST_ROOT:-$PWD/../wimm_rust}")
wimm_swift build -c release --product wimm-studio
tmp=$(mktemp -d)
trap 'rm -f "$tmp/measure"; rmdir "$tmp"' EXIT
bin="$PWD/.build/release"
swiftc -parse-as-library -O -num-threads "$WIMM_BUILD_JOBS" -target arm64-apple-macosx14.0 -I "$bin" \
    -I "$bin/include" -I .build/checkouts/FluidAudio/Sources/FastClusterWrapper/include \
    -I .build/checkouts/FluidAudio/Sources/MachTaskSelfWrapper/include \
    scripts/StudioSearchMeasure.swift Apps/WimmStudio/Sources/WimmStudio/Conversation/RustStudioSearch.swift \
    "$bin"/{WimmDomain,WimmInfrastructure,WimmSecretary,WimmTeraRuntime,WimmParakeetRuntime,FluidAudio,FastClusterWrapper,MachTaskSelfWrapper,LuxTtsG2pResources}.o \
    -L "$bin" -ltext_processing_rs -lc++ -lsqlite3 -Xlinker -dead_strip -o "$tmp/measure"
for mode in fresh shared swift flow swift-today rust-today; do
    "$tmp/measure" "$mode" "$lib"
done
