#!/bin/bash
set -euo pipefail
# Builds the Rust core for a physical iPhone, or for the simulator of an Apple
# silicon Mac (--simulator), and prints the library the iOS app links
# (project.yml). Xcode runs it before every build with --from-xcode.
# Needs its target once: rustup target add aarch64-apple-ios
# and for the simulator: rustup target add aarch64-apple-ios-sim
# Release, install and iOS builds stay in the main checkout (scripts/slot_run.py).
# From Xcode the place is already chosen (wimm_xcodebuild), a build slot included.
[[ "${1:-}" == --from-xcode ]] || "$(dirname "$0")/slot_run.sh" --require-main "$0" || exit
if [[ "${1:-}" == --simulator || ( "${1:-}" == --from-xcode && "${PLATFORM_NAME:-}" == iphonesimulator ) ]]; then
    triple=aarch64-apple-ios-sim platform=iphonesimulator version=ios-simulator clang_target=arm64-apple-ios17.0-simulator
else
    triple=aarch64-apple-ios platform=iphoneos version=ios clang_target=arm64-apple-ios17.0
fi
cd "$(dirname "$0")"
script="$PWD/$(basename "$0")"
cd ../Rust
target="$PWD/target"
if ! command -v cargo >/dev/null; then export PATH="$HOME/.cargo/bin:$PATH"; fi
if ! cargo=$(command -v cargo); then
    echo "error: the iPhone app needs Rust (cargo) for its core" >&2
    exit 1
fi
# Without it cargo only says that it cannot find the crate `core`.
if [[ $platform == iphonesimulator && ! -d "$("$(dirname "$cargo")/rustc" --print target-libdir --target "$triple")" ]]; then
    echo "error: the simulator build needs the Rust target once: rustup target add $triple" >&2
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
    --target "$triple" >&2
out="$target/$triple/release"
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
sdk=(env -u SDKROOT xcrun --sdk "$platform")
"${sdk[@]}" ld -r -arch arm64 -platform_version "$version" 17.0 "$("${sdk[@]}" --show-sdk-version)" \
    "${wanted[@]}" -exported_symbols_list "$tmp/exports" "$out/libwimm_core.a" -o "$tmp/wimm_core.o" >&2
"${sdk[@]}" libtool -static -o "$tmp/libwimm_core_ios.a" "$tmp/wimm_core.o" >&2

{
    for name in "${names[@]}"; do echo "extern void wimm_core_${name}_v1(void);"; done
    echo "void *volatile used[] = {"
    for name in "${names[@]}"; do echo "    (void *)wimm_core_${name}_v1,"; done
    echo "};"
    echo "int main(void) { return used[0] == 0; }"
} > "$tmp/probe.c"
"${sdk[@]}" clang -target "$clang_target" -Wl,-dead_strip \
    "$tmp/probe.c" "$tmp/libwimm_core_ios.a" -framework CoreFoundation -lcompression -lsqlite3 -o "$tmp/probe" >&2
mv "$tmp/libwimm_core_ios.a" "$lib"
echo "linked for $platform, $(stat -f %z "$tmp/probe") bytes with the library" >&2
echo "$lib"
