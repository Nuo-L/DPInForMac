#!/usr/bin/env bash
set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
TARGET_DIR="/Applications"

echo "==> Installing DPInForMac to $TARGET_DIR..."
killall PadDisplayBar 2>/dev/null || true
killall DPInForMac 2>/dev/null || true
rm -rf "$TARGET_DIR/PadDisplayBar.app"
rm -rf "$TARGET_DIR/DPInForMac.app"
ditto "$DIR/DPInForMac.app" "$TARGET_DIR/DPInForMac.app"

echo "✅ Installed! You can find DPInForMac in /Applications or Launchpad."
echo "Launching DPInForMac..."
open "$TARGET_DIR/DPInForMac.app"
