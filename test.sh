#!/usr/bin/env bash
set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
cd "$DIR"

CACHE_DIR="/tmp/clang_cache"
mkdir -p "$CACHE_DIR"
mkdir -p build

echo "==> [1/3] 编译 VirtualDisplayBridge.m..."
clang -c -fobjc-arc -fmodules -fmodules-cache-path="$CACHE_DIR" \
    VirtualDisplayBridge.m -o build/VirtualDisplayBridge.o

echo "==> [2/3] 编译回归测试..."
swiftc -Onone -module-cache-path "$CACHE_DIR" \
    -import-objc-header VirtualDisplayBridge.h \
    build/VirtualDisplayBridge.o \
    AppLocalization.swift \
    DisplayManager.swift \
    MouseBarrierManager.swift \
    TouchControlManager.swift \
    RemoCompWirelessManager.swift \
    PadWorkspaceHelper.swift \
    FloatingPipManager.swift \
    AppViewModel.swift \
    ContentView.swift \
    Tests/PadDisplayBarTests.swift \
    -o build/PadDisplayBarTests

echo "==> [3/3] 运行回归测试..."
./build/PadDisplayBarTests
