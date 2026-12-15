#!/usr/bin/env bash
set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
cd "$DIR"

CACHE_DIR="/tmp/clang_cache"
mkdir -p "$CACHE_DIR"
mkdir -p build

echo "==> [1/3] Compiling VirtualDisplayBridge.m..."
clang -c -fobjc-arc -fmodules -fmodules-cache-path="$CACHE_DIR" \
    Sources/Core/VirtualDisplayBridge.m -o build/VirtualDisplayBridge.o

echo "==> [2/3] Compiling regression tests..."
swiftc -Onone -module-cache-path "$CACHE_DIR" \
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
    Tests/PadDisplayBarTests.swift \
    -o build/PadDisplayBarTests

echo "==> [3/3] Running regression tests..."
./build/PadDisplayBarTests
