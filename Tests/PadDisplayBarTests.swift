import Cocoa
import Foundation

// MARK: - Minimal Test Runner

var totalTests = 0
var failedTests = 0

func assertTrue(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #file, line: Int = #line) {
    totalTests += 1
    if !condition() {
        failedTests += 1
        fputs("❌ FAIL [\(URL(fileURLWithPath: file).lastPathComponent):\(line)]: \(message)\n", stderr)
    }
}

func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, file: String = #file, line: Int = #line) {
    totalTests += 1
    if actual != expected {
        failedTests += 1
        fputs("❌ FAIL [\(URL(fileURLWithPath: file).lastPathComponent):\(line)]: \(message) — expected \(expected), got \(actual)\n", stderr)
    }
}

func runTest(_ name: String, _ block: () -> Void) {
    print("▶ \(name)")
    block()
}

// MARK: - Regression Tests

@main
struct TestRunner {
    static func main() {
        runTest("1. stayAwake should not double-toggle when updated") {
    var capturedArgs: [[String]] = []
    DisplayManager.shared.adbCommandExecutor = { _, _, args, completion in
        capturedArgs.append(args)
        completion(true, "ok")
    }

    let vm = AppViewModel(skipAutoSetup: true)
    vm.adbIP = "192.168.1.100"
    vm.stayAwake = false

    // Simulate SwiftUI Toggle setting stayAwake = true, then invoking setStayAwake(true)
    vm.stayAwake = true
    vm.setStayAwake(true)

    assertEqual(vm.stayAwake, true, "stayAwake must remain true after enabling")
    assertEqual(capturedArgs.last ?? [], ["shell", "svc", "power", "stayon", "true"], "ADB must receive stayon true")

    vm.stayAwake = false
    vm.setStayAwake(false)
    assertEqual(vm.stayAwake, false, "stayAwake must remain false after disabling")
    assertEqual(capturedArgs.last ?? [], ["shell", "svc", "power", "stayon", "false"], "ADB must receive stayon false")
}

runTest("2. Mac sleep/wake should send explicit SLEEP(223) and WAKEUP(224) keycodes") {
    var capturedArgs: [[String]] = []
    DisplayManager.shared.adbCommandExecutor = { _, _, args, completion in
        capturedArgs.append(args)
        completion(true, "ok")
    }

    let vm = AppViewModel(skipAutoSetup: true)
    vm.adbIP = "192.168.1.100"
    vm.autoSleepSync = true

    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    assertEqual(capturedArgs.last ?? [], ["shell", "input", "keyevent", "223"], "screensDidSleep must send KEYCODE_SLEEP (223)")

    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    assertEqual(capturedArgs.last ?? [], ["shell", "input", "keyevent", "224"], "screensDidWake must send KEYCODE_WAKEUP (224)")
}

runTest("3. VirtualDisplayBridge DCI-P3 primaries are populated") {
    let bridge = VirtualDisplayBridge.shared()
    let primaries = bridge.dciP3Primaries()
    // DCI-P3 D65 standard: R(0.680, 0.320), G(0.265, 0.690), B(0.150, 0.060), W(0.3127, 0.3290)
    assertTrue(abs(primaries.red.x - 0.680) < 0.001 && abs(primaries.red.y - 0.320) < 0.001, "Red primary must be DCI-P3 (0.680, 0.320)")
    assertTrue(abs(primaries.green.x - 0.265) < 0.001 && abs(primaries.green.y - 0.690) < 0.001, "Green primary must be DCI-P3 (0.265, 0.690)")
    assertTrue(abs(primaries.blue.x - 0.150) < 0.001 && abs(primaries.blue.y - 0.060) < 0.001, "Blue primary must be DCI-P3 (0.150, 0.060)")
    assertTrue(abs(primaries.white.x - 0.3127) < 0.001 && abs(primaries.white.y - 0.3290) < 0.001, "White point must be D65 (0.3127, 0.3290)")
}

runTest("4. VirtualDisplayBridge placement origin calculation") {
    let bridge = VirtualDisplayBridge.shared()
    let mainBounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let padSize = CGSize(width: 1704, height: 1136)

    let right = bridge.origin(for: .right, mainBounds: mainBounds, padSize: padSize)
    assertEqual(right, CGPoint(x: 1512, y: 0), "Right placement origin")

    let left = bridge.origin(for: .left, mainBounds: mainBounds, padSize: padSize)
    assertEqual(left, CGPoint(x: -1704, y: 0), "Left placement origin")

    let bottom = bridge.origin(for: .bottom, mainBounds: mainBounds, padSize: padSize)
    assertEqual(bottom, CGPoint(x: -96, y: 982), "Bottom placement origin")

    let top = bridge.origin(for: .top, mainBounds: mainBounds, padSize: padSize)
    assertEqual(top, CGPoint(x: -96, y: -1136), "Top placement origin")
}

runTest("5. Scale tier sizes work for all presets, not only 9 Pro Max") {
    let bridge = VirtualDisplayBridge.shared()

    let nineProMaxMore = bridge.logicalSize(for: .nineProMax, tier: 0, isPortrait: false, customWidth: 0, customHeight: 0)
    let nineProMaxStd = bridge.logicalSize(for: .nineProMax, tier: 1, isPortrait: false, customWidth: 0, customHeight: 0)
    assertEqual(nineProMaxMore, CGSize(width: 1920, height: 1280), "9 Pro Max tier 0")
    assertEqual(nineProMaxStd, CGSize(width: 1704, height: 1136), "9 Pro Max tier 1")

    let elevenMore = bridge.logicalSize(for: .elevenInch, tier: 0, isPortrait: false, customWidth: 0, customHeight: 0)
    let elevenStd = bridge.logicalSize(for: .elevenInch, tier: 1, isPortrait: false, customWidth: 0, customHeight: 0)
    assertTrue(elevenMore != elevenStd, "11-inch preset must have distinct sizes across tiers")

    let twelveMore = bridge.logicalSize(for: .twelveInch, tier: 0, isPortrait: false, customWidth: 0, customHeight: 0)
    let twelveStd = bridge.logicalSize(for: .twelveInch, tier: 1, isPortrait: false, customWidth: 0, customHeight: 0)
    assertTrue(twelveMore != twelveStd, "12.4-inch preset must have distinct sizes across tiers")

    let fourteenPortrait = bridge.logicalSize(for: .fourteenInch, tier: 1, isPortrait: true, customWidth: 0, customHeight: 0)
    assertTrue(fourteenPortrait.height > fourteenPortrait.width, "Portrait mode must swap width and height")
}

runTest("6. MouseBarrierManager clamps using primary display bounds, not NSScreen.main") {
    let primaryBounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let clamped = MouseBarrierManager.clampPoint(CGPoint(x: 1600, y: 500), toPrimaryFrame: primaryBounds, buffer: 3.0)
    assertEqual(clamped, CGPoint(x: 1509, y: 500), "Mouse beyond right edge should clamp to maxX - buffer")

    let inside = MouseBarrierManager.clampPoint(CGPoint(x: 800, y: 500), toPrimaryFrame: primaryBounds, buffer: 3.0)
    assertEqual(inside, CGPoint(x: 800, y: 500), "Mouse inside primary frame should not be clamped")
}

runTest("7. USB hotplug auto-connects new external display and respects manual disable") {
    let vm = AppViewModel(skipAutoSetup: true)
    var autoConnectCount = 0
    vm.onAutoConnectExternalDisplay = {
        autoConnectCount += 1
    }

    // 1. 初始无外接屏 -> 插入外接屏 (ID 100)：应自动触发开启
    vm.processExternalDisplayChanges(currentExternalIDs: [100])
    assertEqual(autoConnectCount, 1, "Plugging in a new USB external display should auto-connect")

    // 2. 同一块外接屏再次收到屏幕参数变更通知：不应重复触发
    vm.processExternalDisplayChanges(currentExternalIDs: [100])
    assertEqual(autoConnectCount, 1, "Same external display notification should not re-trigger")

    // 3. 用户手动关闭开关后，同一外接屏的参数变更不应自动重新打开
    vm.userManuallyDisabled = true
    vm.processExternalDisplayChanges(currentExternalIDs: [100])
    assertEqual(autoConnectCount, 1, "Manual disable must be respected while display remains connected")

    // 4. 拔掉外接屏再重新插上：应重置手动关闭标记并再次自动开启
    vm.processExternalDisplayChanges(currentExternalIDs: [])
    assertEqual(vm.userManuallyDisabled, false, "Unplugging external display should reset manual disable flag")
    vm.processExternalDisplayChanges(currentExternalIDs: [100])
    assertEqual(autoConnectCount, 2, "Re-plugging USB external display should auto-connect again")
}

runTest("8. TouchDeviceSpec parses getevent -lp output and ignores non-touch nodes") {
    let sample = """
    add device 1: /dev/input/event1
      name: "gpio-keys"
      events:
        KEY (0001): KEY_VOLUMEUP KEY_VOLUMEDOWN
    add device 2: /dev/input/event4
      name: "fts_ts"
      events:
        ABS (0003):
          ABS_MT_SLOT           : value 0, min 0, max 9, fuzz 0, flat 0, resolution 0
          ABS_MT_POSITION_X     : value 0, min 0, max 1799, fuzz 0, flat 0, resolution 0
          ABS_MT_POSITION_Y     : value 0, min 0, max 2879, fuzz 0, flat 0, resolution 0
          ABS_MT_TRACKING_ID    : value 0, min 0, max 65535, fuzz 0, flat 0, resolution 0
    """
    let spec = TouchDeviceSpec.parseGeteventDevices(sample)
    assertEqual(spec?.eventPath, "/dev/input/event4", "Should pick touchscreen node")
    assertEqual(spec?.minX, 0, "minX")
    assertEqual(spec?.maxX, 1799, "maxX")
    assertEqual(spec?.minY, 0, "minY")
    assertEqual(spec?.maxY, 2879, "maxY")
}

runTest("9. TouchCoordinateMapper maps raw coordinates and auto-rotates mismatched aspect ratios") {
    let portraitDigitizer = TouchDeviceSpec(eventPath: "/dev/input/event4", minX: 0, maxX: 1000, minY: 0, maxY: 2000)
    let landscapeSecondary = CGRect(x: 1512, y: 0, width: 1704, height: 1136)

    // 0°: top-left (0, 0) -> (1512, 0)
    let p0 = TouchCoordinateMapper.mapToDisplayPoint(
        rawX: 0, rawY: 0, spec: portraitDigitizer, targetBounds: landscapeSecondary, rotation: .deg0
    )
    assertEqual(p0, CGPoint(x: 1512, y: 0), "0 deg top-left")

    // auto: portrait digitizer + landscape display -> 90° rotation: (nx=0, ny=1) -> (u=1, v=1) -> bottom-right
    let pAuto = TouchCoordinateMapper.mapToDisplayPoint(
        rawX: 0, rawY: 2000, spec: portraitDigitizer, targetBounds: landscapeSecondary, rotation: .auto
    )
    assertEqual(pAuto, CGPoint(x: 1512 + 1704, y: 1136), "auto rotation bottom-right")
}

runTest("10. TouchEventProcessor handles single-finger tap/drag, 1->2 transition, and two-finger right-click") {
    let spec = TouchDeviceSpec(eventPath: "/dev/input/event4", minX: 0, maxX: 1000, minY: 0, maxY: 1000)
    let bounds = CGRect(x: 1000, y: 0, width: 1000, height: 1000)
    let proc = TouchEventProcessor()

    // Single finger down at (500, 500) -> (0x1f4, 0x1f4)
    _ = proc.processLine("EV_ABS ABS_MT_TRACKING_ID 00000001", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.0)
    _ = proc.processLine("EV_ABS ABS_MT_POSITION_X 000001f4", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.0)
    _ = proc.processLine("EV_ABS ABS_MT_POSITION_Y 000001f4", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.0)
    let downActions = proc.processLine("EV_SYN SYN_REPORT 00000000", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.0)
    assertEqual(downActions.count, 1, "Should emit 1 down action")
    if case .leftDown(let pt) = downActions[0] {
        assertTrue(abs(pt.x - 1500) < 1.0 && abs(pt.y - 500) < 1.0, "leftDown mapped to (1500, 500)")
    } else {
        assertTrue(false, "Expected leftDown")
    }

    // Second finger lands -> should safely release leftUp before 2-finger gesture
    _ = proc.processLine("EV_ABS ABS_MT_SLOT 00000001", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.05)
    _ = proc.processLine("EV_ABS ABS_MT_TRACKING_ID 00000002", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.05)
    _ = proc.processLine("EV_ABS ABS_MT_POSITION_X 00000258", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.05)
    _ = proc.processLine("EV_ABS ABS_MT_POSITION_Y 000001f4", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.05)
    let twoFingerActions = proc.processLine("EV_SYN SYN_REPORT 00000000", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.05)
    assertEqual(twoFingerActions.count, 1, "1->2 transition should emit leftUp")
    if case .leftUp = twoFingerActions[0] {
        assertTrue(true, "leftUp emitted")
    } else {
        assertTrue(false, "Expected leftUp on 1->2 transition")
    }

    // Both fingers lift quickly -> rightClick
    _ = proc.processLine("EV_ABS ABS_MT_TRACKING_ID ffffffff", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.15)
    _ = proc.processLine("EV_ABS ABS_MT_SLOT 00000000", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.15)
    _ = proc.processLine("EV_ABS ABS_MT_TRACKING_ID ffffffff", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.15)
    let upActions = proc.processLine("EV_SYN SYN_REPORT 00000000", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 1.15)
    assertEqual(upActions.count, 1, "Quick two-finger tap should emit rightClick")
    if case .rightClick = upActions[0] {
        assertTrue(true, "rightClick emitted")
    } else {
        assertTrue(false, "Expected rightClick")
    }
}

runTest("11. MouseBarrierManager suppresses clamping during active touch to avoid cursor conflicts") {
    let primary = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let onSecondary = CGPoint(x: 1800, y: 500)

    assertEqual(
        MouseBarrierManager.shouldClampCursor(mouseLoc: onSecondary, primaryFrame: primary, optionPressed: false, touchSuppressed: true),
        false,
        "MouseBarrier must NOT clamp cursor while touch control is active/suppressed"
    )
    assertEqual(
        MouseBarrierManager.shouldClampCursor(mouseLoc: onSecondary, primaryFrame: primary, optionPressed: false, touchSuppressed: false),
        true,
        "MouseBarrier should clamp physical mouse when touch is not active"
    )
}

runTest("12. WindowServer post-launch mirror drop triggers bounded auto-recovery unless manually disabled") {
    let vm = AppViewModel(skipAutoSetup: true)
    var connectCount = 0
    vm.onAutoConnectExternalDisplay = {
        connectCount += 1
    }

    // 1. 初始接入外接屏 100 -> 触发首次连接
    vm.processExternalDisplayChanges(currentExternalIDs: [100], isBridgeActiveAndUnmirrored: false)
    assertEqual(connectCount, 1, "Initial external display triggers connect")

    // 2. 2秒后 WindowServer 丢掉镜像 (isBridgeActiveAndUnmirrored = true)，未手动关闭 -> 应自动恢复
    vm.processExternalDisplayChanges(currentExternalIDs: [100], isBridgeActiveAndUnmirrored: true)
    assertEqual(connectCount, 2, "Dropped mirror should auto-recover")

    // 3. 若用户手动关闭 (userManuallyDisabled = true)，绝不自动恢复
    vm.userManuallyDisabled = true
    vm.processExternalDisplayChanges(currentExternalIDs: [100], isBridgeActiveAndUnmirrored: true)
    assertEqual(connectCount, 2, "Manual disable must prevent mirror auto-recovery")
}

runTest("13. Disconnecting external display triggers onDisconnectExternalDisplay to reclaim windows") {
    let vm = AppViewModel(skipAutoSetup: true)
    var disconnectCount = 0
    vm.onDisconnectExternalDisplay = {
        disconnectCount += 1
    }

    vm.processExternalDisplayChanges(currentExternalIDs: [100])
    assertEqual(disconnectCount, 0, "Connecting should not trigger disconnect")

    vm.processExternalDisplayChanges(currentExternalIDs: [])
    assertEqual(disconnectCount, 1, "Unplugging last external display should trigger disconnect cleanup")

    vm.processExternalDisplayChanges(currentExternalIDs: [])
    assertEqual(disconnectCount, 1, "Repeated empty notification should not re-trigger disconnect")
}

runTest("14. TouchCoordinateMapper.clampToDisplay keeps points strictly inside target display bounds") {
    let bounds = CGRect(x: 1512, y: 0, width: 1704, height: 1136)
    let clampedBottomRight = TouchCoordinateMapper.clampToDisplay(CGPoint(x: 1512 + 1704, y: 1136), targetBounds: bounds)
    assertEqual(clampedBottomRight, CGPoint(x: 1512 + 1704 - 0.5, y: 1136 - 0.5), "Bottom-right should clamp 0.5pt inside maxX/maxY")

    let clampedTopLeft = TouchCoordinateMapper.clampToDisplay(CGPoint(x: 1400, y: -20), targetBounds: bounds)
    assertEqual(clampedTopLeft, CGPoint(x: 1512, y: 0), "Out-of-bounds top-left should clamp to origin")
}

runTest("15. TouchClickTracker tracks 1->2->3 clickState and resets on distance/timeout") {
    let tracker = TouchClickTracker(maxInterval: 0.5, maxDistance: 6.0)
    let p = CGPoint(x: 1800, y: 400)

    assertEqual(tracker.registerDown(at: p, timestamp: 10.0), 1, "First tap -> clickState 1")
    assertEqual(tracker.registerDown(at: CGPoint(x: 1802, y: 401), timestamp: 10.2), 2, "Second tap within 0.5s & 6pt -> clickState 2")
    assertEqual(tracker.registerDown(at: CGPoint(x: 1801, y: 402), timestamp: 10.4), 3, "Third tap within 0.5s & 6pt -> clickState 3")
    assertEqual(tracker.registerDown(at: p, timestamp: 10.6), 1, "Fourth tap cycles back to 1")

    // Timeout reset
    assertEqual(tracker.registerDown(at: p, timestamp: 10.8), 2, "Double tap")
    assertEqual(tracker.registerDown(at: p, timestamp: 11.5), 1, "Tap after 0.7s resets to 1")

    // Distance reset
    assertEqual(tracker.registerDown(at: CGPoint(x: 1850, y: 400), timestamp: 11.6), 1, "Tap > 6pt away resets to 1")
}

runTest("16. TouchEventProcessor emits centroid-anchored scroll events for two-finger drag") {
    let spec = TouchDeviceSpec(eventPath: "/dev/input/event4", minX: 0, maxX: 1000, minY: 0, maxY: 1000)
    let bounds = CGRect(x: 1000, y: 0, width: 1000, height: 1000)
    let proc = TouchEventProcessor()

    // Two fingers land at (400, 400) and (600, 400) -> centroid (1500, 400)
    _ = proc.processLine("EV_ABS ABS_MT_SLOT 00000000", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.0)
    _ = proc.processLine("EV_ABS ABS_MT_TRACKING_ID 00000001", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.0)
    _ = proc.processLine("EV_ABS ABS_MT_POSITION_X 00000190", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.0)
    _ = proc.processLine("EV_ABS ABS_MT_POSITION_Y 00000190", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.0)
    _ = proc.processLine("EV_ABS ABS_MT_SLOT 00000001", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.0)
    _ = proc.processLine("EV_ABS ABS_MT_TRACKING_ID 00000002", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.0)
    _ = proc.processLine("EV_ABS ABS_MT_POSITION_X 00000258", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.0)
    _ = proc.processLine("EV_ABS ABS_MT_POSITION_Y 00000190", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.0)
    _ = proc.processLine("EV_SYN SYN_REPORT 00000000", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.0)

    // Both fingers move down by 50 raw units (50px): (400, 450) and (600, 450) -> centroid (1500, 450)
    _ = proc.processLine("EV_ABS ABS_MT_SLOT 00000000", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.05)
    _ = proc.processLine("EV_ABS ABS_MT_POSITION_Y 000001c2", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.05)
    _ = proc.processLine("EV_ABS ABS_MT_SLOT 00000001", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.05)
    _ = proc.processLine("EV_ABS ABS_MT_POSITION_Y 000001c2", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.05)
    let scrollActions = proc.processLine("EV_SYN SYN_REPORT 00000000", spec: spec, targetBounds: bounds, rotation: .deg0, timestamp: 2.05)

    assertEqual(scrollActions.count, 1, "Two-finger move should emit 1 scroll action")
    if case .scroll(let pt, let dx, let dy) = scrollActions[0] {
        assertTrue(abs(pt.x - 1500) < 1.0 && abs(pt.y - 450) < 1.0, "Scroll should be anchored at centroid (1500, 450)")
        assertEqual(dx, 0, "deltaX should be 0")
        assertEqual(dy, 50, "deltaY should be 50")
    } else {
        assertTrue(false, "Expected .scroll action")
    }
}

runTest("17. RemoCompWirelessManager builds remocomp-host launch args with --display-id") {
    let args = RemoCompWirelessManager.buildLaunchArguments(
        displayID: 4128833,
        width: 1704,
        height: 1136,
        fps: 120.0,
        autoApproveSAS: true
    )
    assertTrue(args.contains("--allow-lan"), "Should pass --allow-lan")
    assertTrue(args.contains("--short-code"), "Should pass --short-code")
    assertTrue(args.contains("--no-audio"), "Should pass --no-audio")
    assertTrue(args.contains("--auto-approve-sas"), "Should pass --auto-approve-sas")
    if let idx = args.firstIndex(of: "--display-id"), args.indices.contains(idx + 1) {
        assertEqual(args[idx + 1], "4128833", "Should pass virtual display ID")
    } else {
        assertTrue(false, "Missing --display-id argument")
    }
    if let idx = args.firstIndex(of: "--fps"), args.indices.contains(idx + 1) {
        assertEqual(args[idx + 1], "120", "Should clamp/pass fps")
    } else {
        assertTrue(false, "Missing --fps argument")
    }
}

runTest("18. RemoCompWirelessManager parses [PAIR], [READY], and [STATS] output lines") {
    let pairLine = "  [PAIR]  mode=ShortCode secret=ABCD-1234 (3-attempt global lockout -> 5min cooldown + 6-char SAS)"
    assertEqual(RemoCompOutputEvent.pairingCode("ABCD-1234"), RemoCompWirelessManager.parseOutputLine(pairLine), "Should parse pairing code")

    let readyLine = "  [READY] Listening fail-closed LAN signaling on 0.0.0.0:24500 (WebRTC UDP :24501, audio=false, dry_run_input=false)"
    assertEqual(RemoCompOutputEvent.listening(signalingAddr: "0.0.0.0:24500", udpPort: 24501), RemoCompWirelessManager.parseOutputLine(readyLine), "Should parse ready line")

    let statsLine = "  [STATS] active_sessions=1 video_frames=360 audio_frames=0 pairings=1 rejected=0"
    assertEqual(RemoCompOutputEvent.stats(activeSessions: 1, videoFrames: 360), RemoCompWirelessManager.parseOutputLine(statsLine), "Should parse stats line")
}

runTest("19. TouchEventProcessor.coalesceActions collapses consecutive drags and sums scrolls while preserving order") {
    let raw: [TouchAction] = [
        .leftDown(CGPoint(x: 100, y: 100)),
        .leftDrag(CGPoint(x: 110, y: 105)),
        .leftDrag(CGPoint(x: 120, y: 110)),
        .leftDrag(CGPoint(x: 130, y: 115)),
        .leftUp(CGPoint(x: 130, y: 115)),
        .scroll(at: CGPoint(x: 200, y: 200), deltaX: 2, deltaY: -5),
        .scroll(at: CGPoint(x: 204, y: 210), deltaX: 3, deltaY: -7)
    ]
    let coalesced = TouchEventProcessor.coalesceActions(raw)
    assertEqual(coalesced.count, 4, "3 consecutive drags -> 1 drag; 2 consecutive scrolls -> 1 scroll")
    assertEqual(coalesced[0], .leftDown(CGPoint(x: 100, y: 100)), "Preserve leftDown")
    assertEqual(coalesced[1], .leftDrag(CGPoint(x: 130, y: 115)), "Keep latest leftDrag")
    assertEqual(coalesced[2], .leftUp(CGPoint(x: 130, y: 115)), "Preserve leftUp")
    assertEqual(coalesced[3], .scroll(at: CGPoint(x: 204, y: 210), deltaX: 5, deltaY: -12), "Sum consecutive scroll deltas at latest centroid")
}

runTest("20. MouseBarrierManager cached primary frame and thread-safe touch suppression work consistently") {
    let mgr = MouseBarrierManager.shared
    mgr.refreshCachedPrimaryFrames()
    assertTrue(mgr.primaryFrameCached.width > 0 && mgr.primaryFrameCached.height > 0, "Cached primary frame must be populated")

    mgr.setTouchActive(true)
    assertEqual(mgr.isTouchSuppressed, true, "Active touch must suppress mouse barrier")
    mgr.setTouchActive(false, gracePeriod: 0.0)
    assertEqual(mgr.isTouchSuppressed, false, "Zero grace period clears suppression immediately")
}

runTest("21. TouchEventProcessor.processBinaryChunk parses 24B Linux input_event stream with inline coalescing") {
    let spec = TouchDeviceSpec(eventPath: "/dev/input/event4", minX: 0, maxX: 1000, minY: 0, maxY: 1000)
    let bounds = CGRect(x: 1000, y: 0, width: 1000, height: 1000)
    let tf = TouchAffineTransform(spec: spec, targetBounds: bounds, rotation: .deg0)
    let proc = TouchEventProcessor()

    func makeEvent(type: UInt16, code: UInt16, value: Int32) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 24)
        bytes[16] = UInt8(type & 0xFF); bytes[17] = UInt8((type >> 8) & 0xFF)
        bytes[18] = UInt8(code & 0xFF); bytes[19] = UInt8((code >> 8) & 0xFF)
        let u = UInt32(bitPattern: value)
        bytes[20] = UInt8(u & 0xFF)
        bytes[21] = UInt8((u >> 8) & 0xFF)
        bytes[22] = UInt8((u >> 16) & 0xFF)
        bytes[23] = UInt8((u >> 24) & 0xFF)
        return bytes
    }

    var stream: [UInt8] = []
    // Finger down at (200, 300)
    stream += makeEvent(type: TouchEventProcessor.evAbs, code: TouchEventProcessor.absMtTrackingId, value: 1)
    stream += makeEvent(type: TouchEventProcessor.evAbs, code: TouchEventProcessor.absMtPositionX, value: 200)
    stream += makeEvent(type: TouchEventProcessor.evAbs, code: TouchEventProcessor.absMtPositionY, value: 300)
    stream += makeEvent(type: TouchEventProcessor.evSyn, code: TouchEventProcessor.synReport, value: 0)
    // Two consecutive drags -> should coalesce inline into single drag at (400, 500)
    stream += makeEvent(type: TouchEventProcessor.evAbs, code: TouchEventProcessor.absMtPositionX, value: 300)
    stream += makeEvent(type: TouchEventProcessor.evAbs, code: TouchEventProcessor.absMtPositionY, value: 400)
    stream += makeEvent(type: TouchEventProcessor.evSyn, code: TouchEventProcessor.synReport, value: 0)
    stream += makeEvent(type: TouchEventProcessor.evAbs, code: TouchEventProcessor.absMtPositionX, value: 400)
    stream += makeEvent(type: TouchEventProcessor.evAbs, code: TouchEventProcessor.absMtPositionY, value: 500)
    stream += makeEvent(type: TouchEventProcessor.evSyn, code: TouchEventProcessor.synReport, value: 0)
    // Finger up
    stream += makeEvent(type: TouchEventProcessor.evAbs, code: TouchEventProcessor.absMtTrackingId, value: -1)
    stream += makeEvent(type: TouchEventProcessor.evSyn, code: TouchEventProcessor.synReport, value: 0)
    // Plus 7 trailing incomplete bytes
    stream += [1, 2, 3, 4, 5, 6, 7]

    var actions: [TouchAction] = []
    let consumed = stream.withUnsafeBufferPointer { buf in
        proc.processBinaryChunk(buf.baseAddress!, count: buf.count, transform: tf, timestamp: 5.0, coalesceInline: true, into: &actions)
    }
    assertEqual(consumed, 12 * 24, "Must consume exact multiple of 24B events and leave trailing fragment")
    assertEqual(actions.count, 3, "Down + coalesced Drag + Up = 3 actions")
    assertEqual(actions[0], .leftDown(CGPoint(x: 1200, y: 300)), "Binary leftDown")
    assertEqual(actions[1], .leftDrag(CGPoint(x: 1400, y: 500)), "Binary inline-coalesced leftDrag")
    assertEqual(actions[2], .leftUp(CGPoint(x: 1400, y: 500)), "Binary leftUp")
}

runTest("22. TouchAffineTransform matches TouchCoordinateMapper across all rotations") {
    let spec = TouchDeviceSpec(eventPath: "/dev/input/event4", minX: 0, maxX: 1000, minY: 0, maxY: 2000)
    let bounds = CGRect(x: 1512, y: 0, width: 1704, height: 1136)
    for rot in TouchRotation.allCases {
        let tf = TouchAffineTransform(spec: spec, targetBounds: bounds, rotation: rot)
        let pA = tf.map(rawX: 250, rawY: 1500)
        let pB = TouchCoordinateMapper.mapToDisplayPoint(rawX: 250, rawY: 1500, spec: spec, targetBounds: bounds, rotation: rot)
        assertTrue(abs(pA.x - pB.x) < 1e-6 && abs(pA.y - pB.y) < 1e-6, "Affine transform must match for rotation \(rot)")
    }
}

runTest("23. Lock-free MouseBarrierManager.checkShouldClampFast respects frame, Option key, and touch suppression") {
    let mgr = MouseBarrierManager.shared
    let cgFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
    PadDisplayBarrierUpdatePrimaryFrames(cgFrame, cgFrame)
    mgr.setTouchActive(false, gracePeriod: 0.0)

    assertEqual(mgr.checkShouldClampFast(mouseLoc: CGPoint(x: 500, y: 500), useCGCoords: true, optionPressed: false), false, "Inside frame must not clamp")
    assertEqual(mgr.checkShouldClampFast(mouseLoc: CGPoint(x: 1700, y: 500), useCGCoords: true, optionPressed: false), true, "Outside frame must clamp")
    assertEqual(mgr.checkShouldClampFast(mouseLoc: CGPoint(x: 1700, y: 500), useCGCoords: true, optionPressed: true), false, "Option key must bypass barrier")
    mgr.setTouchActive(true)
    assertEqual(mgr.checkShouldClampFast(mouseLoc: CGPoint(x: 1700, y: 500), useCGCoords: true, optionPressed: false), false, "Active touch must bypass barrier")
    mgr.setTouchActive(false, gracePeriod: 0.0)
}

runTest("24. RemoCompWirelessManager.parseOutputUTF8Chunk parses multi-line chunks and keeps partial tail") {
    let chunk = "  [PAIR]  mode=ShortCode secret=XY99-1234\n  [INFO] ignore me\n  [READY] Listening on 0.0.0.0:24500 (WebRTC UDP :24501)\n  [STATS] active_sessions=2 video_frames=999\npartial_tail"
    var events: [RemoCompOutputEvent] = []
    let data = Array(chunk.utf8)
    let consumed = data.withUnsafeBufferPointer { buf in
        RemoCompWirelessManager.parseOutputUTF8Chunk(buf.baseAddress!, count: buf.count, into: &events)
    }
    assertEqual(consumed, data.count - "partial_tail".utf8.count, "Must leave partial line unconsumed")
    assertEqual(events.count, 3, "Should emit PAIR, READY, STATS and ignore INFO")
    assertEqual(events[0], .pairingCode("XY99-1234"), "Chunk PAIR")
    assertEqual(events[1], .listening(signalingAddr: "0.0.0.0:24500", udpPort: 24501), "Chunk READY")
    assertEqual(events[2], .stats(activeSessions: 2, videoFrames: 999), "Chunk STATS")
}

runTest("25. Kernel ARP scan executes cleanly without spawning subprocesses") {
    let ip = DisplayManager.shared.scanXiaomiDeviceIP()
    if let ip = ip {
        let parts = ip.split(separator: ".")
        assertEqual(parts.count, 4, "Matched Xiaomi IP from kernel ARP must be valid IPv4")
    } else {
        assertTrue(true, "No Xiaomi device in local ARP cache is valid")
    }
    PadDisplayLog("[Test] batched log smoke test")
    PadDisplayLogFlush()
}

runTest("26. TouchDeviceSpec prioritizes real physical touchscreen over dp_relay_touch and keyboard touchpad") {
    let realXiaomiPadSample = """
    add device 1: /dev/input/event16
      name:     "dp_relay_touch"
      events:
        KEY (0001): BTN_TOOL_FINGER       BTN_TOUCH
        ABS (0003): ABS_MT_SLOT           : value 0, min 0, max 9, fuzz 0, flat 0, resolution 0
                    ABS_MT_POSITION_X     : value 0, min 0, max 227199, fuzz 0, flat 0, resolution 0
                    ABS_MT_POSITION_Y     : value 0, min 0, max 340799, fuzz 0, flat 0, resolution 0
                    ABS_MT_TRACKING_ID    : value 0, min 0, max 65535, fuzz 0, flat 0, resolution 0
      input props:
        INPUT_PROP_DIRECT
    add device 5: /dev/input/event12
      name:     "Xiaomi Touch"
      events:
        KEY (0001): BTN_MOUSE             BTN_TOOL_FINGER       BTN_TOUCH
        ABS (0003): ABS_MT_POSITION_X     : value 0, min 0, max 3683, fuzz 0, flat 0, resolution 33
                    ABS_MT_POSITION_Y     : value 0, min 0, max 2175, fuzz 0, flat 0, resolution 37
    add device 11: /dev/input/event6
      name:     "Xiaomi_Touch_Input_0"
      events:
        KEY (0001): KEY_WAKEUP            BTN_TOOL_FINGER       BTN_TOUCH
        ABS (0003): ABS_MT_SLOT           : value 0, min 0, max 9, fuzz 0, flat 0, resolution 0
                    ABS_MT_POSITION_X     : value 0, min 0, max 227199, fuzz 0, flat 0, resolution 0
                    ABS_MT_POSITION_Y     : value 0, min 0, max 340799, fuzz 0, flat 0, resolution 0
                    ABS_MT_TRACKING_ID    : value 0, min 0, max 65535, fuzz 0, flat 0, resolution 0
      input props:
        INPUT_PROP_DIRECT
    """
    let spec = TouchDeviceSpec.parseGeteventDevices(realXiaomiPadSample)
    assertEqual(spec?.eventPath, "/dev/input/event6", "Must pick real physical touchscreen Xiaomi_Touch_Input_0 over dp_relay_touch and touchpad")
    assertEqual(spec?.maxX, 227199, "Physical touchscreen maxX")
    assertEqual(spec?.maxY, 340799, "Physical touchscreen maxY")

    let allDirect = TouchDeviceSpec.parseAllDirectTouchDevices(realXiaomiPadSample)
    assertEqual(allDirect.map { $0.eventPath }, ["/dev/input/event6", "/dev/input/event16"], "Must return non-empty ordered direct touch paths excluding touchpad")
}

runTest("27. USBHIDDigitizerProcessor parses Xiaomi Pad Report ID 3 (Tip Down/Drag/Up & Barrel Right-Click)") {
    let bounds = CGRect(x: 1680, y: 0, width: 1704, height: 1136)
    let proc = USBHIDDigitizerProcessor()

    func makeReport(flags: UInt8, x: UInt16, y: UInt16) -> [UInt8] {
        return [
            3, flags,
            UInt8(x & 0xFF), UInt8((x >> 8) & 0xFF),
            UInt8(y & 0xFF), UInt8((y >> 8) & 0xFF),
            0x00, 0x10, 0x00, 0x00
        ]
    }

    // Center press: (16384, 16384) -> roughly (1680 + 852, 568)
    let rDown = makeReport(flags: 0x09, x: 16384, y: 16384) // TipSwitch(0x01) | InRange(0x08)
    let aDown = rDown.withUnsafeBufferPointer { proc.processReport($0.baseAddress!, length: $0.count, reportID: 3, targetBounds: bounds, rotation: .auto) }
    assertEqual(aDown.count, 1, "HID TipSwitch down should emit leftDown")
    if case .leftDown(let pt) = aDown[0] {
        assertTrue(abs(pt.x - (1680 + 852)) < 2.0 && abs(pt.y - 568) < 2.0, "HID center mapped accurately")
    } else {
        assertTrue(false, "Expected leftDown")
    }

    // Drag to bottom-right
    let rDrag = makeReport(flags: 0x09, x: 32767, y: 32767)
    let aDrag = rDrag.withUnsafeBufferPointer { proc.processReport($0.baseAddress!, length: $0.count, reportID: 3, targetBounds: bounds, rotation: .auto) }
    assertEqual(aDrag.count, 1, "HID TipSwitch drag should emit leftDrag")
    if case .leftDrag(let pt) = aDrag[0] {
        assertTrue(abs(pt.x - (1680 + 1704)) < 1.0 && abs(pt.y - 1136) < 1.0, "HID bottom-right mapped accurately")
    } else {
        assertTrue(false, "Expected leftDrag")
    }

    // Release
    let rUp = makeReport(flags: 0x08, x: 32767, y: 32767) // InRange only
    let aUp = rUp.withUnsafeBufferPointer { proc.processReport($0.baseAddress!, length: $0.count, reportID: 3, targetBounds: bounds, rotation: .auto) }
    assertEqual(aUp.count, 1, "HID TipSwitch release should emit leftUp")
    if case .leftUp = aUp[0] {
        assertTrue(true, "leftUp emitted")
    } else {
        assertTrue(false, "Expected leftUp")
    }

    // Barrel + Tip -> rightClick
    let rRight = makeReport(flags: 0x0B, x: 0, y: 0) // Tip(0x01) | Barrel(0x02) | InRange(0x08)
    let aRight = rRight.withUnsafeBufferPointer { proc.processReport($0.baseAddress!, length: $0.count, reportID: 3, targetBounds: bounds, rotation: .auto) }
    assertEqual(aRight.count, 1, "HID Barrel+Tip should emit rightClick")
    if case .rightClick(let pt) = aRight[0] {
        assertEqual(pt, CGPoint(x: 1680, y: 0), "HID top-left rightClick")
    } else {
        assertTrue(false, "Expected rightClick")
    }
}

runTest("28. Physical DP-IN mode scoring prefers HiDPI 120Hz over 1x LoDPI and 60Hz") {
    let scoreHiDPI120 = VirtualDisplayBridge.scorePhysicalModeWidth(
        1920, height: 1200, pixelWidth: 3840, pixelHeight: 2400, refreshRate: 120.0,
        targetPixelWidth: 3408, targetPixelHeight: 2272, targetRefreshRate: 120.0
    )
    let scoreHiDPI60 = VirtualDisplayBridge.scorePhysicalModeWidth(
        1920, height: 1200, pixelWidth: 3840, pixelHeight: 2400, refreshRate: 60.0,
        targetPixelWidth: 3408, targetPixelHeight: 2272, targetRefreshRate: 120.0
    )
    let scoreLoDPI120 = VirtualDisplayBridge.scorePhysicalModeWidth(
        3408, height: 2272, pixelWidth: 3408, pixelHeight: 2272, refreshRate: 120.0,
        targetPixelWidth: 3408, targetPixelHeight: 2272, targetRefreshRate: 120.0
    )
    let scoreLoDPI60 = VirtualDisplayBridge.scorePhysicalModeWidth(
        3408, height: 2272, pixelWidth: 3408, pixelHeight: 2272, refreshRate: 60.0,
        targetPixelWidth: 3408, targetPixelHeight: 2272, targetRefreshRate: 120.0
    )
    assertTrue(scoreHiDPI120 > scoreHiDPI60, "HiDPI 120Hz must decisively beat HiDPI 60Hz")
    assertTrue(scoreHiDPI120 > scoreLoDPI120, "HiDPI 120Hz must beat 1x LoDPI 120Hz so virtual master keeps 2x Retina")
    assertTrue(scoreLoDPI120 > scoreLoDPI60, "120Hz must always beat 60Hz")
}

runTest("29. Multi-monitor safety matcher selects MI DISPLAY and protects non-Xiaomi displays") {
    let main = DisplayInfo(id: 1, name: "💻 Mac 内置显示屏", isMain: true, isVirtual: false, resolution: "1680 × 1050", maxRefreshRate: 60)
    let dell = DisplayInfo(id: 2, name: "DELL U2723QE", isMain: false, isVirtual: false, resolution: "3840 × 2160", maxRefreshRate: 60)
    let pad = DisplayInfo(id: 3, name: "MI DISPLAY", isMain: false, isVirtual: false, resolution: "3408 × 2272", maxRefreshRate: 120)

    let onlyDellBlocked = DisplayManager.matchTargetExternalDisplay(from: [main, dell], onlyXiaomiPad: true)
    assertTrue(onlyDellBlocked == nil, "Must NOT hijack Dell 4K monitor when onlyXiaomiPad is true")

    let onlyDellAllowed = DisplayManager.matchTargetExternalDisplay(from: [main, dell], onlyXiaomiPad: false)
    assertEqual(onlyDellAllowed?.id ?? 0, 2, "Should match Dell when onlyXiaomiPad is false")

    let mixed = DisplayManager.matchTargetExternalDisplay(from: [main, dell, pad], onlyXiaomiPad: true)
    assertEqual(mixed?.id ?? 0, 3, "Must pick MI DISPLAY over Dell 4K when both are connected")
}

runTest("30. 11-inch scale tiers are strictly monotonic from More Space to Largest Text") {
    let bridge = VirtualDisplayBridge.shared()
    let t0 = bridge.logicalSize(for: .elevenInch, tier: 0, isPortrait: false, customWidth: 0, customHeight: 0)
    let t1 = bridge.logicalSize(for: .elevenInch, tier: 1, isPortrait: false, customWidth: 0, customHeight: 0)
    let t2 = bridge.logicalSize(for: .elevenInch, tier: 2, isPortrait: false, customWidth: 0, customHeight: 0)
    let t3 = bridge.logicalSize(for: .elevenInch, tier: 3, isPortrait: false, customWidth: 0, customHeight: 0)
    assertTrue(t0.width > t1.width && t1.width > t2.width && t2.width > t3.width, "11-inch scale tiers must decrease monotonically: \(t0.width) > \(t1.width) > \(t2.width) > \(t3.width)")
}

runTest("31. WindowWorkspaceManager cross-screen geometry and snapshot roundtrip") {
    let mainBounds = CGRect(x: 0, y: 0, width: 1680, height: 1050)
    let padBounds = CGRect(x: 1680, y: 0, width: 1704, height: 1136)
    let winFrame = CGRect(x: 100, y: 120, width: 1200, height: 800)

    let moved = WindowWorkspaceManager.computeTargetFrame(windowFrame: winFrame, sourceBounds: mainBounds, targetBounds: padBounds)
    assertTrue(padBounds.contains(CGPoint(x: moved.midX, y: moved.midY)), "Moved window center must lie inside padBounds")
    assertTrue(moved.minY >= padBounds.minY + 28, "Moved window must respect top menu bar margin")

    let (rx, ry, rw, rh) = WindowWorkspaceManager.normalizeRect(moved, in: padBounds)
    let snap = WindowPlacementSnapshot(bundleID: "com.test.app", title: "Doc", relX: rx, relY: ry, relW: rw, relH: rh)
    let restored = WindowWorkspaceManager.denormalizeSnapshot(snap, in: padBounds)
    assertTrue(abs(restored.origin.x - moved.origin.x) <= 2.0 && abs(restored.width - moved.width) <= 2.0, "Snapshot roundtrip must preserve position and size")
}

runTest("32. AudioOutputGuard identifies MI DISPLAY DP-IN audio and preserves built-in/AirPods") {
    assertTrue(AudioOutputGuard.isDpInTabletAudioDevice(name: "MI DISPLAY", transportType: 0), "MI DISPLAY must be detected as DP-IN tablet audio")
    assertTrue(!AudioOutputGuard.isDpInTabletAudioDevice(name: "MacBook Pro Speakers", transportType: 0), "Built-in speakers must not be flagged")
    assertTrue(!AudioOutputGuard.isDpInTabletAudioDevice(name: "AirPods Pro", transportType: 0), "AirPods must not be flagged")
}

runTest("33. USB-ADB sleep/wake sync works even when adbIP is empty") {
    var capturedArgs: [[String]] = []
    DisplayManager.shared.adbCommandExecutor = { _, _, args, completion in
        capturedArgs.append(args)
        completion(true, "ok")
    }
    let vm = AppViewModel(skipAutoSetup: true)
    vm.adbIP = ""
    vm.autoSleepSync = true

    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    assertEqual(capturedArgs.last ?? [], ["shell", "input", "keyevent", "223"], "screensDidSleep must fire over USB-ADB even with empty adbIP")
}

runTest("34. Extensible DP-IN custom keywords allowlist and AppLang EN/ZH switching") {
    let customOnly = [
        DisplayInfo(id: 1, name: "Built-in Retina Display", isMain: true, isVirtual: false, resolution: "", maxRefreshRate: 60),
        DisplayInfo(id: 40, name: "Lenovo Yoga Tab Plus", isMain: false, isVirtual: false, resolution: "", maxRefreshRate: 120)
    ]
    assertTrue(DisplayManager.matchTargetExternalDisplay(from: customOnly, onlyXiaomiPad: true, customKeywords: "") == nil, "Non-Xiaomi display blocked without custom keyword")
    let matched = DisplayManager.matchTargetExternalDisplay(from: customOnly, onlyXiaomiPad: true, customKeywords: "Portable, Lenovo")
    assertEqual(matched?.id ?? 0, 40, "Custom DP-IN keyword must allowlisted external display")

    let savedMode = AppLang.mode
    AppLang.mode = .en
    assertEqual(L("中文", "English"), "English", "English mode returns English text")
    AppLang.mode = .zh
    assertEqual(L("中文", "English"), "中文", "Chinese mode returns Chinese text")
    AppLang.mode = savedMode
}

        // MARK: - Summary

        print("\nTests finished: \(totalTests - failedTests)/\(totalTests) passed.")
        if failedTests > 0 {
            exit(1)
        }
    }
}
