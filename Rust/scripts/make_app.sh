#!/bin/bash
# Build "Wimm HUD.app" around target/release/wimm-hud and install it in ~/Applications.
# The app opens Studio's library (~/Library/Application Support/Wimm), not the CLI's
# default WimmRust one; WIMM_APP_LIBRARY=DIR picks another.
# Usage: scripts/make_app.sh [--no-build] [DEST_DIR]
set -euo pipefail
# Release and install stay in the main checkout (scripts/slot_run.py).
slot_run="$(dirname "$0")/../../scripts/slot_run.sh"
if [[ -x "$slot_run" ]]; then "$slot_run" --require-main "$0" || exit; fi
cd "$(dirname "$0")/.."
build=1
[[ "${1:-}" == "--no-build" ]] && { build=0; shift; }
dest="${1:-$HOME/Applications}"
library="${WIMM_APP_LIBRARY:-$HOME/Library/Application Support/Wimm}"
export PATH="$HOME/.cargo/bin:$PATH"

[[ -f assets/Wimm.icns ]] || python3 -I scripts/make_icon.py
(( build )) && cargo build --release -p wimm-hud

version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
app="$dest/Wimm HUD.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp target/release/wimm-hud "$app/Contents/MacOS/wimm-hud"
cp assets/Wimm.icns "$app/Contents/Resources/Wimm.icns"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key><string>Wimm HUD</string>
	<key>CFBundleDisplayName</key><string>Wimm HUD</string>
	<key>CFBundleIdentifier</key><string>com.wimm.rust.hud</string>
	<key>CFBundleExecutable</key><string>wimm-hud</string>
	<key>CFBundleIconFile</key><string>Wimm.icns</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$version</string>
	<key>CFBundleVersion</key><string>$version</string>
	<key>LSMinimumSystemVersion</key><string>13.0</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>LSEnvironment</key><dict><key>WIMM_BASE_DIR</key><string>$library</string></dict>
	<key>NSMicrophoneUsageDescription</key><string>Wimm HUD records voice notes.</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$app" >/dev/null
touch "$app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
echo "$app → $library"
