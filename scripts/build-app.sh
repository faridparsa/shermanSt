#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_CONFIG="${1:-debug}"
if [[ "$BUILD_CONFIG" != "debug" && "$BUILD_CONFIG" != "release" ]]; then
  printf 'Usage: %s [debug|release]\n' "$0" >&2
  exit 1
fi

APP_NAME="Sherman St"
EXECUTABLE="ShermanSt"
MCP_HELPER="ShermanStMCPServer"
GUEST_HELPER="ShermanStGuestAgent"
CLI_PRODUCT="shermanst-cli"
CLI_HELPER="shermanst"
BUNDLE_ID="local.shermanst.app"
APP_DIR="$ROOT_DIR/.build/$APP_NAME.app"
ENTITLEMENTS_PATH="$ROOT_DIR/ShermanSt.local.entitlements"
SWIFT_FLAGS=()
if [[ -n "${SHERMANST_SWIFTPM_CACHE_DIR:-}" ]]; then
  SWIFT_FLAGS=(
    --disable-sandbox
    --cache-path "$SHERMANST_SWIFTPM_CACHE_DIR/swiftpm-cache"
    --config-path "$SHERMANST_SWIFTPM_CACHE_DIR/swiftpm-config"
    --security-path "$SHERMANST_SWIFTPM_CACHE_DIR/swiftpm-security"
  )
fi
if [[ -n "${SHERMANST_SCRATCH_PATH:-}" ]]; then
  SWIFT_FLAGS+=(--scratch-path "$SHERMANST_SCRATCH_PATH")
fi
BIN_DIR="$(cd "$ROOT_DIR" && swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} -c "$BUILD_CONFIG" --show-bin-path)"
BIN_PATH="$BIN_DIR/$EXECUTABLE"
MCP_HELPER_PATH="$BIN_DIR/$MCP_HELPER"
GUEST_HELPER_PATH="$BIN_DIR/$GUEST_HELPER"
CLI_PRODUCT_PATH="$BIN_DIR/$CLI_PRODUCT"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Helpers" "$APP_DIR/Contents/Resources" "$APP_DIR/Contents/Resources/Docs"

cd "$ROOT_DIR"
rm -f "$BIN_PATH"
swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} -c "$BUILD_CONFIG" -Xswiftc -warnings-as-errors --product "$EXECUTABLE"
if [[ ! -x "$BIN_PATH" ]]; then
  printf 'Expected executable was not produced: %s\n' "$BIN_PATH" >&2
  exit 1
fi
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/$EXECUTABLE"

swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} -c "$BUILD_CONFIG" -Xswiftc -warnings-as-errors --product "$MCP_HELPER"
if [[ ! -x "$MCP_HELPER_PATH" ]]; then
  printf 'Expected MCP helper was not produced: %s\n' "$MCP_HELPER_PATH" >&2
  exit 1
fi
cp "$MCP_HELPER_PATH" "$APP_DIR/Contents/Helpers/$MCP_HELPER"

swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} -c "$BUILD_CONFIG" -Xswiftc -warnings-as-errors --product "$GUEST_HELPER"
if [[ ! -x "$GUEST_HELPER_PATH" ]]; then
  printf 'Expected Guest Agent helper was not produced: %s\n' "$GUEST_HELPER_PATH" >&2
  exit 1
fi
cp "$GUEST_HELPER_PATH" "$APP_DIR/Contents/Helpers/$GUEST_HELPER"

rm -f "$CLI_PRODUCT_PATH"
swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} -c "$BUILD_CONFIG" -Xswiftc -warnings-as-errors --product "$CLI_PRODUCT"
if [[ ! -x "$CLI_PRODUCT_PATH" ]]; then
  printf 'Expected Admin CLI helper was not produced: %s\n' "$CLI_PRODUCT_PATH" >&2
  exit 1
fi
cp "$CLI_PRODUCT_PATH" "$APP_DIR/Contents/Helpers/$CLI_HELPER"
chmod 0755 "$APP_DIR/Contents/Helpers/$MCP_HELPER" "$APP_DIR/Contents/Helpers/$GUEST_HELPER" "$APP_DIR/Contents/Helpers/$CLI_HELPER"
cp "$ROOT_DIR"/docs/user-guide/[0-9]*.md "$APP_DIR/Contents/Resources/Docs/"
if [[ -f "$ROOT_DIR/docs/user-guide/README.md" ]]; then
  cp "$ROOT_DIR/docs/user-guide/README.md" "$APP_DIR/Contents/Resources/Docs/README.md"
fi
cp "$ROOT_DIR/docs/LINUX_VM_SETUP.md" "$APP_DIR/Contents/Resources/Docs/LINUX_VM_SETUP.md"
if [[ -f "$ROOT_DIR/Assets/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/Assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
else
  printf 'Expected app icon was not found: %s/Assets/AppIcon.icns\n' "$ROOT_DIR" >&2
  exit 1
fi
if [[ ! -s "$APP_DIR/Contents/Resources/AppIcon.icns" ]]; then
  printf 'Bundled AppIcon.icns is empty: %s/Contents/Resources/AppIcon.icns\n' "$APP_DIR" >&2
  exit 1
fi

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>$EXECUTABLE</string>
  <key>CFBundleIconFile</key><string>AppIcon.icns</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.4.1</string>
  <key>CFBundleVersion</key><string>141</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Sherman St discovers SSH-enabled Macs, Linux, and Windows devices on your local network via Bonjour.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_ssh._tcp</string>
  </array>
</dict>
</plist>
PLIST

/usr/bin/plutil -lint "$APP_DIR/Contents/Info.plist"
/usr/bin/codesign --force --deep --entitlements "$ENTITLEMENTS_PATH" --sign - "$APP_DIR"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_DIR"
touch "$APP_DIR" "$APP_DIR/Contents/Info.plist" "$APP_DIR/Contents/Resources/AppIcon.icns"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$APP_DIR" >/dev/null 2>&1 || true
fi

printf 'Built local app bundle: %s\n' "$APP_DIR"
printf 'Embedded MCP helper: %s\n' "$APP_DIR/Contents/Helpers/$MCP_HELPER"
printf 'Embedded Guest Agent: %s\n' "$APP_DIR/Contents/Helpers/$GUEST_HELPER"
printf 'Embedded Admin CLI: %s\n' "$APP_DIR/Contents/Helpers/$CLI_HELPER"
printf 'Bundle identifier is provisional: %s\n' "$BUNDLE_ID"
printf 'Ad-hoc signing is for UI smoke testing only; Data Protection Keychain remains unvalidated.\n'
