#!/usr/bin/env bash
set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
cd "$DIR"

echo "==> 正在编译 PadDisplayBar (Mac 菜单栏副屏助手)..."

CACHE_DIR="/tmp/clang_cache"
mkdir -p "$CACHE_DIR"
mkdir -p build

echo "  [1/4] 编译 Objective-C 虚拟显示器桥接模块 (-O3 -DNDEBUG -fno-math-errno)..."
clang -c -O3 -DNDEBUG -fno-math-errno -fomit-frame-pointer -fvisibility=hidden -fobjc-arc -fmodules -fmodules-cache-path="$CACHE_DIR" \
    VirtualDisplayBridge.m -o build/VirtualDisplayBridge.o

echo "  [2/4] 编译 Swift & SwiftUI 应用主体 (-O -whole-module-optimization -dead_strip)..."
swiftc -O -whole-module-optimization -Xlinker -dead_strip -module-cache-path "$CACHE_DIR" \
    -import-objc-header VirtualDisplayBridge.h \
    build/VirtualDisplayBridge.o \
    DisplayManager.swift \
    MouseBarrierManager.swift \
    TouchControlManager.swift \
    RemoCompWirelessManager.swift \
    PadWorkspaceHelper.swift \
    FloatingPipManager.swift \
    AppViewModel.swift \
    ContentView.swift \
    AppDelegate.swift \
    main.swift \
    -o build/PadDisplayBar

echo "  [3/4] 打包生成 PadDisplayBar.app..."
APP_DIR="PadDisplayBar.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp build/PadDisplayBar "$APP_DIR/Contents/MacOS/"
cp Info.plist "$APP_DIR/Contents/"
if [ -f "Assets/AppIcon.icns" ]; then
    cp "Assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

echo "  [4/4] 签名应用 (优先使用固定证书保持 TCC 权限持久化)..."
SIGN_ID="-"
if security find-identity -v -p codesigning 2>/dev/null | grep -q '"RemoCompDev"'; then
    SIGN_ID="RemoCompDev"
fi
codesign --force --deep -s "$SIGN_ID" --identifier "com.user.PadDisplayBar" "$APP_DIR" >/dev/null 2>&1 || true

echo "==> 编译完成！🎉"
echo "你可以通过以下命令在后台启动它："
echo "    open PadDisplayBar.app"
