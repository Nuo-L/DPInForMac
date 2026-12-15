#!/usr/bin/env bash
set -euo pipefail

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
cd "$DIR"

VERSION="${1:-v1.0.0}"
DIST_DIR="$DIR/dist"
ZIP_NAME="DPInForMac-${VERSION}-macOS.zip"
DMG_NAME="DPInForMac-${VERSION}-macOS.dmg"
DMG_STAGE="$DIR/build/dmg_stage"

echo "==> [1/4] Running full test suite..."
./test.sh

echo "==> [2/4] Building Release bundle..."
./build.sh

echo "==> [3/4] Packaging Release artifacts in dist/..."
rm -rf "$DIST_DIR" "$DMG_STAGE"
mkdir -p "$DIST_DIR" "$DMG_STAGE"

# Preserve macOS resource forks & code signature with ditto
ditto -c -k --sequesterRsrc --keepParent "DPInForMac.app" "$DIST_DIR/$ZIP_NAME"

# Build drag-and-drop DMG with Applications symlink
cp -R "DPInForMac.app" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create -volname "DPInForMac ${VERSION}" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DIST_DIR/$DMG_NAME" >/dev/null
rm -rf "$DMG_STAGE"

echo "==> [4/4] Generating SHA-256 checksums..."
(cd "$DIST_DIR" && shasum -a 256 "$ZIP_NAME" "$DMG_NAME" > SHA256SUMS.txt)

echo "✅ Release ${VERSION} artifacts ready:"
ls -lh "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS.txt"
