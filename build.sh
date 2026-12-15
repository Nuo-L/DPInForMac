#!/usr/bin/env bash
set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
cd "$DIR"

echo "==> Building DPInForMac (macOS Menu Bar DP-IN Display Hub)..."

CACHE_DIR="/tmp/clang_cache"
mkdir -p "$CACHE_DIR"
mkdir -p build

echo "  [1/4] Compiling Objective-C VirtualDisplayBridge (-O3 -DNDEBUG -fno-math-errno)..."
clang -c -O3 -DNDEBUG -fno-math-errno -fomit-frame-pointer -fvisibility=hidden -fobjc-arc -fmodules -fmodules-cache-path="$CACHE_DIR" \
    Sources/Core/VirtualDisplayBridge.m -o build/VirtualDisplayBridge.o

echo "  [2/4] Compiling Swift & SwiftUI app (-O -whole-module-optimization -dead_strip)..."
swiftc -O -whole-module-optimization -Xlinker -dead_strip -module-cache-path "$CACHE_DIR" \
    -import-objc-header Sources/Core/VirtualDisplayBridge.h \
    build/VirtualDisplayBridge.o \
    Sources/Core/AppLocalization.swift \
    Sources/Core/DisplayManager.swift \
    Sources/Core/MouseBarrierManager.swift \
    Sources/Core/TouchControlManager.swift \
    Sources/Core/RemoCompWirelessManager.swift \
    Sources/Core/PadWorkspaceHelper.swift \
    Sources/Core/FloatingPipManager.swift \
    Sources/App/AppViewModel.swift \
    Sources/App/ContentView.swift \
    Sources/App/AppDelegate.swift \
    Sources/App/main.swift \
    -o build/DPInForMac

echo "  [3/4] Packaging DPInForMac.app..."
APP_DIR="DPInForMac.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp build/DPInForMac "$APP_DIR/Contents/MacOS/"
cp Resources/Info.plist "$APP_DIR/Contents/"
if [ -f "Resources/Assets/AppIcon.icns" ]; then
    cp "Resources/Assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

echo "  [4/4] Code signing (preferring RemoCompDev to preserve TCC permissions)..."
SIGN_ID="-"
if security find-identity -v -p codesigning 2>/dev/null | grep -q '"RemoCompDev"'; then
    SIGN_ID="RemoCompDev"
fi
codesign --force --deep -s "$SIGN_ID" --identifier "com.user.DPInForMac" "$APP_DIR" >/dev/null 2>&1 || true

echo "==> Build complete! 🎉"
echo "Launch with:"
echo "    open DPInForMac.app"
