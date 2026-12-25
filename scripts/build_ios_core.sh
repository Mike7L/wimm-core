#!/bin/bash
set -euo pipefail
# Builds the Rust note search for a physical iPhone and prints the library the
# iOS app links (project.yml). Xcode runs it before every device build with
# --from-xcode; a simulator build has no library and cannot read notes.
# Needs the target once: rustup target add aarch64-apple-ios
# Release, install and iOS builds stay in the main checkout (scripts/slot_run.py).
# From Xcode the place is already chosen (wimm_xcodebuild), a build slot included.
[[ "${1:-}" == --from-xcode ]] || "$(dirname "$0")/slot_run.sh" --require-main "$0" || exit
cd "$(dirname "$0")"
script="$PWD/$(basename "$0")"
cd ../Rust
target="$PWD/target"
if ! command -v cargo >/dev/null; then export PATH="$HOME/.cargo/bin:$PATH"; fi
if ! cargo=$(command -v cargo); then
    echo "error: the iPhone app needs Rust (cargo) for its note search" >&2
    exit 1
fi
# A clean environment: Xcode's own SDK and compiler settings would reach the
# build scripts that run on the Mac.
env -i HOME="$HOME" USER="${USER:-}" TMPDIR="${TMPDIR:-/tmp}" \
    PATH="$(dirname "$cargo"):/usr/bin:/bin:/usr/sbin:/sbin" \
    ${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} \
    ${CARGO_HOME:+CARGO_HOME="$CARGO_HOME"} ${RUSTUP_HOME:+RUSTUP_HOME="$RUSTUP_HOME"} \
    IPHONEOS_DEPLOYMENT_TARGET=17.0 CARGO_TARGET_DIR="$target" \
    cargo rustc --locked --release -j 2 -p wimm-core --lib --crate-type staticlib \
    --target aarch64-apple-ios >&2
out="$target/aarch64-apple-ios/release"
lib="$out/libwimm_core_ios.a"

# Unchanged: keep the file, so Xcode does not link the app again.
if [[ "$lib" -nt "$out/libwimm_core.a" && "$lib" -nt "$script" ]]; then
    echo "$lib"
    exit 0
fi

# One object that shows only the functions the app calls. FluidAudio brings
# another Rust library, and two copies of Rust's runtime must not meet.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
names=(open call free close)
wanted=()
for name in "${names[@]}"; do
    echo "_wimm_core_${name}_v1" >> "$tmp/exports"
    wanted+=(-u "_wimm_core_${name}_v1")
done
sdk=(env -u SDKROOT xcrun --sdk iphoneos)
"${sdk[@]}" ld -r -arch arm64 -platform_version ios 17.0 "$("${sdk[@]}" --show-sdk-version)" \
    "${wanted[@]}" -exported_symbols_list "$tmp/exports" "$out/libwimm_core.a" -o "$tmp/wimm_core.o" >&2
"${sdk[@]}" libtool -static -o "$tmp/libwimm_core_ios.a" "$tmp/wimm_core.o" >&2

{
    for name in "${names[@]}"; do echo "extern void wimm_core_${name}_v1(void);"; done
    echo "void *volatile used[] = {"
    for name in "${names[@]}"; do echo "    (void *)wimm_core_${name}_v1,"; done
    echo "};"
    echo "int main(void) { return used[0] == 0; }"
} > "$tmp/probe.c"
"${sdk[@]}" clang -target arm64-apple-ios17.0 -Wl,-dead_strip \
    "$tmp/probe.c" "$tmp/libwimm_core_ios.a" -framework CoreFoundation -lcompression -lsqlite3 -o "$tmp/probe" >&2
mv "$tmp/libwimm_core_ios.a" "$lib"
echo "linked for iPhone, $(stat -f %z "$tmp/probe") bytes with the library" >&2
echo "$lib"
