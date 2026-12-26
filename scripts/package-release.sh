#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="1.4.1"
ARCH="arm64"
DMG_NAME="ShermanSt-v${VERSION}-${ARCH}.dmg"
DIST_DIR="$ROOT_DIR/dist"
DMG_PATH="$DIST_DIR/$DMG_NAME"
SHA_PATH="$DIST_DIR/${DMG_NAME}.sha256"
APP_BUNDLE="$ROOT_DIR/.build/Sherman St.app"

export SHERMANST_SCRATCH_PATH="${SHERMANST_SCRATCH_PATH:-/tmp/shermanst-build}"

echo "=== Building Sherman St v${VERSION} (${ARCH}, Release) ==="
echo "Using scratch path: $SHERMANST_SCRATCH_PATH"
zsh "$ROOT_DIR/scripts/build-app.sh" release

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "Error: Expected app bundle not found at $APP_BUNDLE" >&2
  exit 1
fi

mkdir -p "$DIST_DIR"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/shermanst-dmg-stage.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

cp -R "$APP_BUNDLE" "$STAGE_DIR/Sherman St.app"
ln -s /Applications "$STAGE_DIR/Applications"

cat > "$STAGE_DIR/First Open on macOS.txt" <<'EOF'
Sherman St — First Open on macOS
================================

1. INSTALL
   Drag "Sherman St.app" into the "Applications" folder in this window.

2. OPEN PAST macOS GATEKEEPER (UNSIGNED OPEN-SOURCE BUILD)
   Sherman St is an open-source, ad-hoc signed build. On first launch, macOS
   Gatekeeper may display a warning because it is not notarized with a paid
   Apple Developer ID.

   Option A (System Settings — no Terminal needed):
     1. Double-click "Sherman St.app" in /Applications and click "Done".
     2. Open System Settings -> Privacy & Security.
     3. Scroll to the Security section and click "Open Anyway" next to Sherman St.

   Option B (Terminal one-liner):
     xattr -dr com.apple.quarantine "/Applications/Sherman St.app"

3. FIRST-LAUNCH SETUP & PERMISSIONS
   When Sherman St opens, the 4-Step Quick Setup Guide walks you through:
     - Connecting Claude Desktop, Claude Code, Codex, Gemini CLI, Cursor,
       VS Code, Windsurf, or Local HTTP MCP in one click.
     - Granting Accessibility & Screen Recording permissions (only needed for
       supervised GUI control or Virtual Display).
     - Searching the built-in Documentation Hub from the Help menu or Command Search whenever you need a guide.
EOF

rm -f "$DMG_PATH" "$SHA_PATH"
echo "=== Creating $DMG_PATH ==="
hdiutil create \
  -volname "Sherman St v${VERSION}" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

(cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")
echo "=== Release packaging complete ==="
echo "DMG:    $DMG_PATH"
echo "SHA256: $SHA_PATH"
cat "$SHA_PATH"
