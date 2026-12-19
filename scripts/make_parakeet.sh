#!/usr/bin/env bash
# Build, sign and install the standalone WimmParakeet helper binary.
#
# Kept separate from WimmStudio and WimmCLI so rebuilding those apps never
# changes WimmParakeet's executable bytes or code signature, preserving macOS's
# per-executable Core ML / Neural Engine compiled cache (~0.5 s warm-up instead
# of 45–140 s cold compiles after every build).
set -euo pipefail
# Release, install and iOS builds stay in the main checkout (scripts/slot_run.py).
"$(dirname "$0")/slot_run.sh" --require-main "$0" || exit
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
source "$ROOT_DIR/scripts/build_budget.sh"

CONFIG=release
FORCE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -i|--incremental) ;;
    --debug) CONFIG=debug ;;
    --force) FORCE=1 ;;
    -h|--help)
      echo 'Usage: scripts/make_parakeet.sh [-i|--debug] [--force] (WIMM_SKIP_PARAKEET_WARM=1 to skip priming)'
      exit 0 ;;
    *) echo "Unknown Parakeet helper build option: $1" >&2; exit 2 ;;
  esac
  shift
done

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d /Applications/Xcode-beta.app ]]; then
    export DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer
  else
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
fi
export MACOSX_DEPLOYMENT_TARGET=14.0

INSTALL_DIR="${WIMM_PARAKEET_DIR:-$HOME/.local/share/wimm}"
TARGET="$INSTALL_DIR/WimmParakeet"
# Ask SwiftPM: since Xcode of 2026-12-07 its build system writes to .build/out/Products/<Config>.
BIN="$(swift build --show-bin-path -c "$CONFIG" --build-path "$ROOT_DIR/.build" --triple arm64-apple-macosx)/WimmParakeet"

WIMM_BUILD_SIGNING_IDENTITIES="$(security find-identity -p codesigning -v 2>/dev/null || true)"
export WIMM_BUILD_SIGNING_IDENTITIES
CODESIGN_ID="${CODESIGN_ID:-}"
if [[ -z "$CODESIGN_ID" ]]; then
  CODESIGN_ID=$( { printf '%s\n' "$WIMM_BUILD_SIGNING_IDENTITIES" | grep 'Developer ID Application'; \
                   printf '%s\n' "$WIMM_BUILD_SIGNING_IDENTITIES" | grep 'Apple Development'; } \
                 | head -n1 | sed -E 's/.*"(.*)"/\1/') || true
fi
if [[ -z "$CODESIGN_ID" ]] && printf '%s\n' "$WIMM_BUILD_SIGNING_IDENTITIES" | grep -q '"WimmDev"'; then
  CODESIGN_ID=WimmDev
fi
if [[ -z "$CODESIGN_ID" ]]; then
  CODESIGN_ID=-
fi
export CODESIGN_ID

update_receipt() {
  python3 "$ROOT_DIR/scripts/app_update_cache.py" "$1" \
    --kind parakeet --root "$ROOT_DIR" --app "$TARGET"
}

if [[ "$FORCE" == "0" ]] && update_receipt check; then
  echo '✓ WimmParakeet is unchanged; keeping installed binary and ANE cache.'
  exit 0
fi

STARTED=$SECONDS
echo "Building WimmParakeet ($CONFIG)..."
wimm_swift build --product WimmParakeet -c "$CONFIG" \
  --build-path "$ROOT_DIR/.build" --triple arm64-apple-macosx

mkdir -p "$INSTALL_DIR"
# Copy and sign a staged file before atomic rename so a running helper keeps its
# original inode/signature and is never SIGKILLed by an in-place overwrite.
staged="$INSTALL_DIR/WimmParakeet.installing.$$"
trap 'rm -f "$staged"' EXIT
cp "$BIN" "$staged"
chmod +x "$staged"
if [[ "$CODESIGN_ID" != "-" ]]; then
  codesign --force --options runtime -s "$CODESIGN_ID" "$staged"
else
  codesign --force -s - "$staged"
fi
mv -f "$staged" "$TARGET"
trap - EXIT

resource="$(dirname "$BIN")/FluidAudio_FluidAudio.bundle"
if [[ -d "$resource" ]]; then
  rsync -rlpc --delete "$resource/" "$INSTALL_DIR/FluidAudio_FluidAudio.bundle/"
fi

update_receipt record
echo "⏱ WimmParakeet installed in $((SECONDS - STARTED)) s: $TARGET"

# Prime the OS ANE cache once right after installing a new helper binary so even
# the first Studio launch hits the ~0.5 s warm cache.
if [[ "${WIMM_SKIP_PARAKEET_WARM:-0}" != "1" ]]; then
  "$TARGET" --warm ultra || echo "⚠️  WimmParakeet warm-up skipped or failed; Studio will warm on first use." >&2
fi
