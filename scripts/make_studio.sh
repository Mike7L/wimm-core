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
    echo 'Usage: scripts/make_studio.sh [-i|--debug] (WIMM_NO_OPEN=1 to skip opening)'
    exit 0 ;;
  *) echo "Unknown Studio build option: $1" >&2; exit 2 ;;
esac
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d /Applications/Xcode-beta.app ]]; then
    export DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer
  else
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
fi
export MACOSX_DEPLOYMENT_TARGET=14.0
STARTED=$SECONDS
mkdir -p "$ROOT_DIR/logs"
exec > >(tee "$ROOT_DIR/logs/studio_build_log.txt") 2>&1
# Install location: WIMM_STUDIO_APP from the environment, else the same key in
# the untracked .env (read as a single line, never sourced), else the checkout.
if [[ -z "${WIMM_STUDIO_APP:-}" && -f "$ROOT_DIR/.env" ]]; then
  WIMM_STUDIO_APP=$(sed -nE 's/^WIMM_STUDIO_APP=["'\'']?([^"'\'']*)["'\'']?[[:space:]]*$/\1/p' "$ROOT_DIR/.env" | tail -n1)
fi
APP_DIR="${WIMM_STUDIO_APP:-$ROOT_DIR/Wimm Studio.app}"
APP_DIR="${APP_DIR/#\~/$HOME}"
[[ "$APP_DIR" == *.app ]] || { echo "WIMM_STUDIO_APP must end in .app: $APP_DIR" >&2; exit 2; }
echo "📦 Studio install target: $APP_DIR"
# Ask SwiftPM: since Xcode of 2026-12-07 its build system writes to .build/out/Products/<Config>,
# and the old .build/arm64-apple-macosx/<config> copy stays behind, stale.
BIN="$(swift build --show-bin-path -c "$CONFIG" --build-path "$ROOT_DIR/.build" --triple arm64-apple-macosx)/wimm-studio"
# Resolve signing before the cache check: a newly available certificate must
# invalidate a previously ad-hoc package, even when its executable is unchanged.
WIMM_BUILD_SIGNING_IDENTITIES="$(security find-identity -p codesigning -v 2>/dev/null || true)"
export WIMM_BUILD_SIGNING_IDENTITIES
CODESIGN_ID="${CODESIGN_ID:-}"
if [[ -z "$CODESIGN_ID" ]]; then
  # Developer ID first: only it gets production push, which CloudKit needs
  # before it lets Studio subscribe to instant changes from the iPhone.
  CODESIGN_ID=$( { printf '%s\n' "$WIMM_BUILD_SIGNING_IDENTITIES" | grep 'Developer ID Application'; \
                   printf '%s\n' "$WIMM_BUILD_SIGNING_IDENTITIES" | grep 'Apple Development'; } \
                 | head -n1 | sed -E 's/.*"(.*)"/\1/') || true
fi
if [[ -z "$CODESIGN_ID" ]] && printf '%s\n' "$WIMM_BUILD_SIGNING_IDENTITIES" | grep -q '"WimmDev"'; then
  CODESIGN_ID=WimmDev
fi
if [[ -z "$CODESIGN_ID" || "$CODESIGN_ID" == "-" ]]; then
  if [[ "${ALLOW_ADHOC:-0}" != "1" ]]; then
    echo 'Studio needs a signing identity to retain screen-recording permission. Set CODESIGN_ID or create WimmDev with scripts/create_dev_identity.sh. ALLOW_ADHOC=1 explicitly permits a temporary ad-hoc build.' >&2
    exit 1
  fi
  CODESIGN_ID=-
  echo 'Warning: ad-hoc Studio builds may require screen-recording permission again after each update.' >&2
fi
export CODESIGN_ID
# Build Rust before touching the running Studio. Alyona reads notes only through
# it, so there is no package without the library.
if [[ "${WIMM_STUDIO_RUST_SEARCH:-1}" != 1 ]]; then
  echo 'WIMM_STUDIO_RUST_SEARCH is gone: Studio cannot read notes without the Rust library. Unset it.' >&2
  exit 2
fi
RUST_ROOT="${WIMM_RUST_ROOT:-$ROOT_DIR/Rust}"
export WIMM_STUDIO_DYLIB=""
export WIMM_STUDIO_WORKER=""
if [[ "${WIMM_STUDIO_RUST_WORKER:-1}" == 1 ]]; then
  (cd "$RUST_ROOT" && PATH="$PATH:$HOME/.cargo/bin" CARGO_TARGET_DIR="$PWD/target" cargo build --locked --release -j 2 -p wimm-worker)
  WIMM_STUDIO_WORKER="$RUST_ROOT/target/release/wimm-worker"
fi
WIMM_STUDIO_DYLIB="$("$ROOT_DIR/scripts/build_studio_search.sh" "$RUST_ROOT")"
exported=$(nm -gU "$WIMM_STUDIO_DYLIB")
for name in open call free close; do
  if [[ "$exported" != *" _wimm_core_${name}_v1"* ]]; then
    echo "The Rust library lacks wimm_core_${name}_v1. Update cancelled." >&2
    exit 1
  fi
done
wimm_swift build --product wimm-studio -c "$CONFIG" \
  --build-path "$ROOT_DIR/.build" --triple arm64-apple-macosx
BUILD_DONE=$SECONDS
echo "⏱ Studio build: $((BUILD_DONE - STARTED)) s"
update_receipt() {
  python3 "$ROOT_DIR/scripts/app_update_cache.py" "$1" \
    --kind studio --root "$ROOT_DIR" --binary "$BIN" --app "$APP_DIR"
}
if update_receipt check; then
  echo '✓ Studio is unchanged; keeping the running app.'
else
  process_pattern=$(python3 -c 'import re, sys; print("^" + re.escape(sys.argv[1]) + "$")' "$APP_DIR/Contents/MacOS/wimm-studio")
  studio_pids() {
    local status=0
    pgrep -f "$process_pattern" || status=$?
    if ((status > 1)); then
      echo 'Cannot check running Studio processes. Update cancelled.' >&2
      return 1
    fi
  }
  running=$(studio_pids)
  for pid in $running; do
    /usr/bin/osascript -l JavaScript "$ROOT_DIR/scripts/studio_update.js" "$pid"
  done
  # Consent alone is insufficient. Also catch a new process launched during shutdown.
  for ((attempt = 0; attempt < 50; attempt++)); do
    running=$(studio_pids)
    if [[ -z "$running" ]]; then break; fi
    sleep 0.1
  done
  if [[ -n "$running" ]]; then
    echo 'Studio is still running. Update cancelled.' >&2
    exit 1
  fi
  mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
  cp "$ROOT_DIR/Apps/WimmStudio/Info.plist" "$APP_DIR/Contents/Info.plist"
  staged="$APP_DIR/Contents/MacOS/wimm-studio.installing.$$"
  cp "$BIN" "$staged"
  chmod +x "$staged"
  mv -f "$staged" "$APP_DIR/Contents/MacOS/wimm-studio"
  worker="$APP_DIR/Contents/Helpers/wimm-worker"
  if [[ -n "$WIMM_STUDIO_WORKER" ]]; then
    mkdir -p "$APP_DIR/Contents/Helpers"
    install -m 755 "$WIMM_STUDIO_WORKER" "$worker"
    codesign --force --options runtime -s "$CODESIGN_ID" "$worker"
  else
    rm -f "$worker"
  fi
  framework="$APP_DIR/Contents/Frameworks/libwimm_core.dylib"
  mkdir -p "$APP_DIR/Contents/Frameworks"
  cp "$WIMM_STUDIO_DYLIB" "$framework"
  codesign --force --options runtime -s "$CODESIGN_ID" "$framework"
  chmod -R u+w "$APP_DIR/Contents/Resources"
  for resource in "$(dirname "$BIN")/"*.bundle; do
    [[ -d "$resource" ]] || continue
    rsync -rlpc --delete "$resource/" "$APP_DIR/Contents/Resources/$(basename "$resource")/"
  done
  printf 'APPL????' > "$APP_DIR/Contents/PkgInfo"
  # CloudKit sync with the iPhone needs the same identity as Wimm: Studio's
  # bundle id is com.micha.wimm.macos, so the Wimm Mac profile fits.
  # Restricted iCloud entitlements without the profile get the app SIGKILLed at
  # launch, so they are used only together; otherwise sync stays off.
  ENTITLEMENTS="$ROOT_DIR/WimmLocal.entitlements"
  # A Developer ID identity needs the Developer ID profile (ProvisionsAllDevices,
  # production push) and WimmProdCloud.entitlements; a development identity the
  # development profile. Mixing them gets the app killed at launch.
  if [[ "$CODESIGN_ID" == *"Developer ID Application"* ]]; then
    CLOUD_ENTITLEMENTS="$ROOT_DIR/WimmProdCloud.entitlements"; WANT_DIRECT_PROFILE=1
  else
    CLOUD_ENTITLEMENTS="$ROOT_DIR/WimmDevCloud.entitlements"; WANT_DIRECT_PROFILE=0
  fi
  CLOUD_PROFILE="${WIMM_MAC_PROFILE:-}"
  if [[ -z "$CLOUD_PROFILE" && ( "$CODESIGN_ID" == *"Apple Development"* || "$CODESIGN_ID" == *"Developer ID Application"* ) ]]; then
    for profile in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/*.provisionprofile \
                   "$HOME/Library/MobileDevice/Provisioning Profiles"/*.provisionprofile; do
      [[ -f "$profile" ]] || continue
      decoded=$(security cms -D -i "$profile" 2>/dev/null) || continue
      if grep -q "32KX9D23R9.com.micha.wimm.macos" <<<"$decoded" \
         && grep -q "iCloud.com.micha.wimm" <<<"$decoded"; then
        IS_DIRECT=0
        grep -q "ProvisionsAllDevices" <<<"$decoded" && IS_DIRECT=1
        [[ "$IS_DIRECT" == "$WANT_DIRECT_PROFILE" ]] || continue
        CLOUD_PROFILE="$profile"
        break
      fi
    done
  fi
  if [[ -n "$CLOUD_PROFILE" && -f "$CLOUD_PROFILE" ]]; then
    echo "☁️  Studio CloudKit signing: embedding profile $(basename "$CLOUD_PROFILE")"
    cp "$CLOUD_PROFILE" "$APP_DIR/Contents/embedded.provisionprofile"
    ENTITLEMENTS="$CLOUD_ENTITLEMENTS"
  else
    rm -f "$APP_DIR/Contents/embedded.provisionprofile"
    echo '⚠️  No Apple Development/Developer ID identity or no matching profile with iCloud.com.micha.wimm: Studio sync stays off.' >&2
  fi
  echo "🔏 Studio entitlements: $(basename "$ENTITLEMENTS")"
  # The worker and dylib were signed separately above. Deep signing gives
  # the worker Studio's restricted CloudKit entitlements without its profile.
  codesign --force --options runtime --entitlements "$ENTITLEMENTS" -s "$CODESIGN_ID" "$APP_DIR"
  if [[ -n "$WIMM_STUDIO_WORKER" ]]; then
    python3 - "$worker" <<'PY'
import json, os, subprocess, sys, tempfile
with tempfile.TemporaryDirectory() as folder:
    probe = subprocess.run(
        [sys.argv[1], os.path.join(folder, "history.sqlite3"), "--synthetic", "/usr/bin/false"],
        input=b"", stdout=subprocess.PIPE, timeout=10, check=True,
        env=dict(os.environ, WIMM_TEST_MODE="1"))
    if json.loads(probe.stdout) != {"event": "ready", "version": 1}:
        raise SystemExit("Packaged worker failed startup check")
PY
  fi
  # Failure to verify must never produce a successful update or cache receipt.
  update_receipt record
fi
# Ensure the standalone Parakeet and Tera helpers are installed (no-op in < 0.3 s when
# unchanged, preserving their ANE compiled caches across Studio rebuilds).
"$ROOT_DIR/scripts/make_parakeet.sh"
"$ROOT_DIR/scripts/make_tera.sh"
if [[ "${WIMM_NO_OPEN:-0}" != "1" ]]; then open -a "$APP_DIR"; fi
echo "⏱ Studio update and launch: $((SECONDS - BUILD_DONE)) s"
echo "⏱ Studio total: $((SECONDS - STARTED)) s"
