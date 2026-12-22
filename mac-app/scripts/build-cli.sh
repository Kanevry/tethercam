#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# build-cli.sh: Build TetherCam.app + TetherCamCamera.systemextension from the
# command line using SwiftPM, swiftc, actool, and codesign — no Xcode.app needed.
#
# Output: mac-app/build/Build/Products/Release/TetherCam.app
set -euo pipefail

MAC_APP="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_DIR="$MAC_APP/Core"
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos14.0"
SDK="$(xcrun --show-sdk-path)"

OUT_ROOT="$MAC_APP/build/Build/Products/Release"
APP_BUNDLE="$OUT_ROOT/TetherCam.app"
APP_CONTENTS="$APP_BUNDLE/Contents"
EXT_ID="at.gotzendorfer.tethercam.mac.camera"
APP_ID="at.gotzendorfer.tethercam.mac"
EXT_BUNDLE="$APP_CONTENTS/Library/SystemExtensions/${EXT_ID}.systemextension"
EXT_CONTENTS="$EXT_BUNDLE/Contents"

VERSION="0.4.0"
BUILD_NUM="10"

say() { printf 'build-cli: %s\n' "$*"; }

# Pick signing identity: explicit CODESIGN_IDENT > first Apple Development/Developer ID > ad-hoc '-'
if [[ -z "${CODESIGN_IDENT:-}" ]]; then
  CODESIGN_IDENT="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(.*\)"/\1/p' | head -n 1 || true)"
  if [[ -z "$CODESIGN_IDENT" ]]; then
    CODESIGN_IDENT="-"
  fi
fi

TEAM_ID=""
if [[ "$CODESIGN_IDENT" =~ \(([A-Z0-9]{10})\)$ ]]; then
  TEAM_ID="${BASH_REMATCH[1]}."
fi
say "sdk=$SDK target=$TARGET sign='$CODESIGN_IDENT' teamPrefix='${TEAM_ID:-<none>}'"

# 1. Build TetherCamCore + TetherCamContract via SwiftPM
say "building TetherCamCore (release)..."
swift build --package-path "$CORE_DIR" -c release
BIN_PATH="$(swift build --package-path "$CORE_DIR" -c release --show-bin-path)"
BUILD_TRIPLE_DIR="$(dirname "$BIN_PATH")"
if [[ -d "$BIN_PATH/Modules" ]]; then
  MODULES_DIR="$BIN_PATH/Modules"
else
  MODULES_DIR="$BIN_PATH"
fi

# Collect compiled object files for each SwiftPM target (supports both Swift Build
# `.o` in $BIN_PATH and classic SwiftPM `<Target>.build/*.o`).
collect_objs() {
  local name="$1"
  if [[ -f "$BIN_PATH/$name.o" ]]; then
    echo "$BIN_PATH/$name.o"
  elif [[ -d "$BUILD_TRIPLE_DIR/$name.build" ]]; then
    find "$BUILD_TRIPLE_DIR/$name.build" -name '*.o' | sort
  fi
}

CONTRACT_OBJS=($(collect_objs "TetherCamContract"))
CORE_OBJS=($(collect_objs "TetherCamCore"))
IUCM_OBJS=($(collect_objs "IucmProtocol"))
USBMUX_OBJS=($(collect_objs "CUsbmux"))

if [[ ${#CONTRACT_OBJS[@]} -eq 0 || ${#CORE_OBJS[@]} -eq 0 ]]; then
  say "ERROR: missing SwiftPM object files in $BUILD_TRIPLE_DIR"
  exit 1
fi

# 2. Prepare bundle directories
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_CONTENTS/MacOS" "$APP_CONTENTS/Resources" \
         "$EXT_CONTENTS/MacOS"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# 3. Build TetherCamCamera.systemextension
say "compiling ${EXT_ID}.systemextension..."
swiftc \
  -sdk "$SDK" \
  -target "$TARGET" \
  -O \
  -I "$MODULES_DIR" \
  -framework CoreMediaIO \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework Foundation \
  "$MAC_APP"/Extension/*.swift \
  "${CONTRACT_OBJS[@]}" \
  -o "$EXT_CONTENTS/MacOS/$EXT_ID"

sed \
  -e "s|\$(DEVELOPMENT_LANGUAGE)|en|g" \
  -e "s|\$(EXECUTABLE_NAME)|$EXT_ID|g" \
  -e "s|\$(PRODUCT_BUNDLE_IDENTIFIER)|$EXT_ID|g" \
  -e "s|\$(PRODUCT_NAME)|$EXT_ID|g" \
  -e "s|\$(TeamIdentifierPrefix)|$TEAM_ID|g" \
  "$MAC_APP/Extension/Info.plist" > "$EXT_CONTENTS/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$EXT_CONTENTS/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUM" "$EXT_CONTENTS/Info.plist"

sed -e "s|\$(TeamIdentifierPrefix)|$TEAM_ID|g" \
  "$MAC_APP/Extension/TetherCamCamera.entitlements" > "$TMP_DIR/ext.entitlements"

if [[ -n "${APP_PROVISION_PROFILE:-}" && -f "${APP_PROVISION_PROFILE:-}" ]]; then
  cp "$APP_PROVISION_PROFILE" "$APP_CONTENTS/embedded.provisionprofile"
  sed -e "s|\$(TeamIdentifierPrefix)|$TEAM_ID|g" \
    "$MAC_APP/App/TetherCam.entitlements" > "$TMP_DIR/app.entitlements"
else
  # Restricted entitlements (com.apple.developer.system-extension.install) cause
  # amfid to SIGKILL at launch without an embedded provisioning profile.
  cat > "$TMP_DIR/app.entitlements" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.application-groups</key>
	<array>
		<string>${TEAM_ID}at.gotzendorfer.tethercam</string>
	</array>
</dict>
</plist>
EOF
fi

# 4. Compile Assets.xcassets if actool succeeds; otherwise build AppIcon.icns via iconutil
if xcrun actool "$MAC_APP/App/Assets.xcassets" \
    --compile "$APP_CONTENTS/Resources" \
    --platform macosx \
    --minimum-deployment-target 14.0 \
    --app-icon AppIcon \
    --output-partial-info-plist "$TMP_DIR/assets-info.plist" >/dev/null 2>&1; then
  say "compiled Assets.xcassets"
elif command -v iconutil >/dev/null 2>&1 && [[ -d "$MAC_APP/App/Assets.xcassets/AppIcon.appiconset" ]]; then
  mkdir -p "$TMP_DIR/AppIcon.iconset"
  cp "$MAC_APP/App/Assets.xcassets/AppIcon.appiconset"/*.png "$TMP_DIR/AppIcon.iconset/"
  iconutil -c icns "$TMP_DIR/AppIcon.iconset" -o "$APP_CONTENTS/Resources/AppIcon.icns"
  say "built AppIcon.icns via iconutil"
else
  say "note: actool/iconutil unavailable; skipping app icon"
fi

# 5. Build TetherCam.app
say "compiling TetherCam.app..."
cat > "$TMP_DIR/CUsbmux.modulemap" <<EOF
module CUsbmux {
    header "$MAC_APP/../tools/Sources/CUsbmux/include/CUsbmux.h"
    export *
}
EOF
swiftc \
  -sdk "$SDK" \
  -target "$TARGET" \
  -O \
  -parse-as-library \
  -I "$MODULES_DIR" \
  -I "$MAC_APP/../tools/Sources/CUsbmux/include" \
  -Xcc -fmodule-map-file="$TMP_DIR/CUsbmux.modulemap" \
  -framework SwiftUI \
  -framework AppKit \
  -framework Combine \
  -framework OSLog \
  -framework ServiceManagement \
  -framework SystemExtensions \
  -framework CoreMediaIO \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework VideoToolbox \
  -framework CoreImage \
  -framework CoreGraphics \
  -framework Foundation \
  "$MAC_APP"/App/*.swift \
  "${CORE_OBJS[@]}" \
  "${CONTRACT_OBJS[@]}" \
  "${IUCM_OBJS[@]}" \
  "${USBMUX_OBJS[@]}" \
  -o "$APP_CONTENTS/MacOS/TetherCam"

cat > "$APP_CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>TetherCam</string>
	<key>CFBundleExecutable</key>
	<string>TetherCam</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIconName</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>${APP_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>TetherCam</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${BUILD_NUM}</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.video</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHumanReadableCopyright</key>
	<string>Copyright (c) 2026 Bernhard Goetzendorfer. MIT License.</string>
	<key>NSLocalNetworkUsageDescription</key>
	<string>TetherCam discovers and connects to your iPhone over Wi-Fi.</string>
	<key>NSSystemExtensionUsageDescription</key>
	<string>TetherCam installs a Camera Extension so your iPhone appears as a camera in every Mac app.</string>
</dict>
</plist>
EOF

# 6. Codesign extension then host app
say "signing bundles..."
if [[ "$CODESIGN_IDENT" == "-" ]]; then
  codesign --force --sign - "$EXT_BUNDLE"
  codesign --force --sign - "$APP_BUNDLE"
else
  codesign --force --sign "$CODESIGN_IDENT" --options runtime \
    --entitlements "$TMP_DIR/ext.entitlements" "$EXT_BUNDLE"
  codesign --force --sign "$CODESIGN_IDENT" --options runtime \
    --entitlements "$TMP_DIR/app.entitlements" "$APP_BUNDLE"
fi

codesign --verify --deep --strict "$APP_BUNDLE"
say "built $APP_BUNDLE"
