#!/usr/bin/env bash
set -euo pipefail
# Release, install and iOS builds stay in the main checkout (scripts/slot_run.py).
"$(dirname "$0")/slot_run.sh" --require-main "$0" || exit
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
source "$ROOT_DIR/scripts/build_budget.sh"
CONFIG=release
case "${1:--i}" in
  -i|--incremental) ;;
  --debug) CONFIG=debug ;;
  -h|--help)
    echo 'Usage: scripts/make_cli.sh [-i|--debug]'
    exit 0 ;;
  *) echo "Unknown CLI build option: $1" >&2; exit 2 ;;
esac

CLI_NAME="WimmCLI"
CLI_APP_DIR="$ROOT_DIR/$CLI_NAME.app"
CLI_INFO_TEMPLATE="$ROOT_DIR/Sources/WimmCLI/Info.plist"
CLI_ENTITLEMENTS_FILE="$ROOT_DIR/Sources/WimmCLI/entitlements.plist"
# Ask SwiftPM: since Xcode of 2026-12-07 its build system writes to .build/out/Products/<Config>.
BIN="$(swift build --show-bin-path -c "$CONFIG" --build-path "$ROOT_DIR/.build" --triple arm64-apple-macosx)/$CLI_NAME"

echo "Building $CLI_NAME ($CONFIG)..."
wimm_swift build --product "$CLI_NAME" -c "$CONFIG" \
  --build-path "$ROOT_DIR/.build" --triple arm64-apple-macosx

# The Rust program that serves `wimm-cli mcp` (Sources/WimmCLI/Commands/MCPRustServer.swift).
RUST_TARGET="$ROOT_DIR/Rust/target"
(cd "$ROOT_DIR/Rust" && PATH="$PATH:$HOME/.cargo/bin" CARGO_TARGET_DIR="$RUST_TARGET" \
  cargo build --locked --release -j 2 -p wimm-cli)
# The Rust core that `wimm-cli` itself loads (Sources/WimmCLI/Commands/RustPart.swift).
RUST_LIBRARY="$("$ROOT_DIR/scripts/build_core_library.sh" "$ROOT_DIR/Rust")"

WIMM_BUILD_SIGNING_IDENTITIES="$(security find-identity -p codesigning -v 2>/dev/null || true)"
CODESIGN_ID="${CODESIGN_ID:-}"
if [[ -z "$CODESIGN_ID" ]]; then
  CODESIGN_ID=$( { printf '%s\n' "$WIMM_BUILD_SIGNING_IDENTITIES" | grep 'Developer ID Application'; \
                   printf '%s\n' "$WIMM_BUILD_SIGNING_IDENTITIES" | grep 'Apple Development'; } \
                 | head -n1 | sed -E 's/.*"(.*)"/\1/') || true
fi
if [[ -z "$CODESIGN_ID" ]] && printf '%s\n' "$WIMM_BUILD_SIGNING_IDENTITIES" | grep -q '"WimmDev"'; then
  CODESIGN_ID=WimmDev
fi

# A hardened program loads only a library of its own signing team, and WimmDev has none.
# Without a timestamp the script also signs offline; only notarization needs one.
SIGN_OPTIONS="--timestamp=none --options runtime"
if [[ "$CODESIGN_ID" == WimmDev ]]; then SIGN_OPTIONS="--timestamp=none"; fi

# The installed copy: MCP is registered with it and Studio runs it. Replace it
# by rename, since a copy over the file kills a process running it; its
# resource bundles go beside it, where a bare executable looks for them.
INSTALL_DIR="$HOME/.local/share/wimm"
mkdir -p "$INSTALL_DIR"
NEW_WIMM="$INSTALL_DIR/wimm.installing.$$"
NEW_CORE="$INSTALL_DIR/libwimm_core.dylib.installing.$$"
NEW_CLI="$INSTALL_DIR/$CLI_NAME.installing.$$"
trap 'rm -f "$NEW_WIMM" "$NEW_CORE" "$NEW_CLI"' EXIT
cp "$RUST_TARGET/release/wimm" "$NEW_WIMM"
cp "$RUST_LIBRARY" "$NEW_CORE"
cp "$BIN" "$NEW_CLI"
chmod +x "$NEW_CORE" "$NEW_CLI"
if [[ -n "$CODESIGN_ID" && "$CODESIGN_ID" != "-" ]]; then
  codesign --force $SIGN_OPTIONS -i libwimm_core -s "$CODESIGN_ID" "$NEW_CORE"
  codesign --force $SIGN_OPTIONS -i "$CLI_NAME" --entitlements "$CLI_ENTITLEMENTS_FILE" -s "$CODESIGN_ID" "$NEW_CLI"
fi
# Before anything is replaced: does this pair work together?
WIMM_CORE_LIBRARY="$NEW_CORE" "$NEW_CLI" secretary core-check
mv -f "$NEW_WIMM" "$INSTALL_DIR/wimm"
mv -f "$NEW_CORE" "$INSTALL_DIR/libwimm_core.dylib"
mv -f "$NEW_CLI" "$INSTALL_DIR/$CLI_NAME"

mkdir -p "$CLI_APP_DIR/Contents/MacOS" "$CLI_APP_DIR/Contents/Resources"
if [[ -f "$CLI_INFO_TEMPLATE" ]]; then
  cp "$CLI_INFO_TEMPLATE" "$CLI_APP_DIR/Contents/Info.plist"
else
  cp "$ROOT_DIR/AppBundle/Info.plist" "$CLI_APP_DIR/Contents/Info.plist"
fi
CLI_PLIST_PATH="$CLI_APP_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $CLI_NAME" "$CLI_PLIST_PATH" >/dev/null 2>&1 || \
  /usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string $CLI_NAME" "$CLI_PLIST_PATH" >/dev/null
CLI_BUNDLE_ID="${WIMM_CLI_BUNDLE_ID:-com.micha.wimm.cli}"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $CLI_BUNDLE_ID" "$CLI_PLIST_PATH" >/dev/null 2>&1 || \
  /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $CLI_BUNDLE_ID" "$CLI_PLIST_PATH" >/dev/null
/usr/libexec/PlistBuddy -c "Set :CFBundleName $CLI_NAME" "$CLI_PLIST_PATH" >/dev/null 2>&1 || \
  /usr/libexec/PlistBuddy -c "Add :CFBundleName string $CLI_NAME" "$CLI_PLIST_PATH" >/dev/null
/usr/libexec/PlistBuddy -c "Set :CFBundlePackageType APPL" "$CLI_PLIST_PATH" >/dev/null 2>&1 || \
  /usr/libexec/PlistBuddy -c "Add :CFBundlePackageType string APPL" "$CLI_PLIST_PATH" >/dev/null

cp "$BIN" "$CLI_APP_DIR/Contents/MacOS/$CLI_NAME"
chmod +x "$CLI_APP_DIR/Contents/MacOS/$CLI_NAME"

if [[ -f "$ROOT_DIR/Assets/Wimm.icns" ]]; then
  cp "$ROOT_DIR/Assets/Wimm.icns" "$CLI_APP_DIR/Contents/Resources/Wimm.icns"
fi
printf "APPL????" > "$CLI_APP_DIR/Contents/PkgInfo"

for resource in "$(dirname "$BIN")/"*.bundle; do
  [[ -d "$resource" ]] || continue
  rsync -rlpc --delete "$resource/" "$CLI_APP_DIR/Contents/Resources/$(basename "$resource")/"
done

if [[ -d "$ROOT_DIR/Wimm.app/Contents/MacOS" ]]; then
  cp "$BIN" "$ROOT_DIR/Wimm.app/Contents/MacOS/$CLI_NAME"
  chmod +x "$ROOT_DIR/Wimm.app/Contents/MacOS/$CLI_NAME"
fi

for resource in "$(dirname "$BIN")/"*.bundle; do
  [[ -d "$resource" ]] || continue
  rsync -rlpc --delete "$resource/" "$INSTALL_DIR/$(basename "$resource")/"
done
# `wimm-cli` and `wimm` on PATH, where the user keeps such links.
if [[ -d "$HOME/.local/bin" ]]; then
  ln -sfn "$INSTALL_DIR/$CLI_NAME" "$HOME/.local/bin/wimm-cli"
  ln -sfn "$INSTALL_DIR/wimm" "$HOME/.local/bin/wimm"
fi

if [[ -n "$CODESIGN_ID" && "$CODESIGN_ID" != "-" ]]; then
  codesign --force $SIGN_OPTIONS --entitlements "$CLI_ENTITLEMENTS_FILE" -s "$CODESIGN_ID" "$CLI_APP_DIR/Contents/MacOS/$CLI_NAME" || true
  codesign --force --deep $SIGN_OPTIONS --entitlements "$CLI_ENTITLEMENTS_FILE" -s "$CODESIGN_ID" "$CLI_APP_DIR" || true
  if [[ -f "$ROOT_DIR/Wimm.app/Contents/MacOS/$CLI_NAME" ]]; then
    codesign --force $SIGN_OPTIONS --entitlements "$ROOT_DIR/WimmProdCloud.entitlements" -s "$CODESIGN_ID" "$ROOT_DIR/Wimm.app/Contents/MacOS/$CLI_NAME" || true
  fi
else
  codesign --force --deep -s - "$CLI_APP_DIR" || true
fi

echo "Built and signed $CLI_NAME at $CLI_APP_DIR, $HOME/.local/share/wimm/$CLI_NAME"
# Ensure the standalone Parakeet and Tera helpers are installed (no-op when unchanged,
# preserving their ANE compiled caches across CLI rebuilds).
"$ROOT_DIR/scripts/make_parakeet.sh"
"$ROOT_DIR/scripts/make_tera.sh"
