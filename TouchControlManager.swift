import Cocoa
import CoreGraphics
import ApplicationServices
import IOKit.hid
import Darwin
import os

/// 触控坐标旋转模式
enum TouchRotation: Int, CaseIterable {
    case auto = -1
    case deg0 = 0
    case deg90 = 90
    case deg180 = 180
    case deg270 = 270
}

/// 预计算触控坐标仿射变换（单次构建，热路径 0 除法、0 旋转分支）
struct TouchAffineTransform: Equatable {
    let minX: Int
    let maxX: Int
    let minY: Int
    let maxY: Int
    let a: Double
    let b: Double
    let tx: Double
    let c: Double
    let d: Double
    let ty: Double

    @inline(__always)
    init(spec: TouchDeviceSpec, targetBounds: CGRect, rotation: TouchRotation) {
        self.minX = spec.minX
        self.maxX = spec.maxX
        self.minY = spec.minY
        self.maxY = spec.maxY

        let spanX = max(1, spec.maxX - spec.minX)
        let spanY = max(1, spec.maxY - spec.minY)
        let invX = 1.0 / Double(spanX)
        let invY = 1.0 / Double(spanY)

        let effectiveDeg: Int
        if rotation == .auto {
            let digitizerPortrait = spanX < spanY
            let displayPortrait = targetBounds.height > targetBounds.width
            effectiveDeg = (digitizerPortrait != displayPortrait) ? 90 : 0
        } else {
            effectiveDeg = rotation.rawValue
        }

        let ox = Double(targetBounds.origin.x)
        let oy = Double(targetBounds.origin.y)
        let w = Double(targetBounds.width)
        let h = Double(targetBounds.height)

        switch effectiveDeg {
        case 90:
            // u = ny, v = 1 - nx
            self.a = 0.0
            self.b = invY * w
            self.tx = ox
            self.c = -invX * h
            self.d = 0.0
            self.ty = oy + h
        case 180:
            // u = 1 - nx, v = 1 - ny
            self.a = -invX * w
            self.b = 0.0
            self.tx = ox + w
            self.c = 0.0
            self.d = -invY * h
            self.ty = oy + h
        case 270:
            // u = 1 - ny, v = nx
            self.a = 0.0
            self.b = -invY * w
            self.tx = ox + w
            self.c = invX * h
            self.d = 0.0
            self.ty = oy
        default:
            // u = nx, v = ny
            self.a = invX * w
            self.b = 0.0
            self.tx = ox
            self.c = 0.0
            self.d = invY * h
            self.ty = oy
        }
    }

    @inline(__always)
    var cAffine: PadTouchAffine {
        return PadTouchAffine(
            minX: Int32(minX),
            maxX: Int32(maxX),
            minY: Int32(minY),
            maxY: Int32(maxY),
            a: a,
            b: b,
            tx: tx,
            c: c,
            d: d,
            ty: ty
        )
    }

    @inline(__always)
    func map(rawX: Int, rawY: Int) -> CGPoint {
        let cx = Double(min(maxX, max(minX, rawX)) &- minX)
        let cy = Double(min(maxY, max(minY, rawY)) &- minY)
        return CGPoint(
            x: tx + a * cx + b * cy,
            y: ty + c * cx + d * cy
        )
    }
}

/// 从 `adb shell getevent -lp` 解析出的触控设备规格
struct TouchDeviceSpec: Equatable {
    let eventPath: String
    let minX: Int
    let maxX: Int
    let minY: Int
    let maxY: Int

    /// 零正则纯 C `-O3` 单遍 UTF-8 扫描器（返回评分最高的单个触控节点）
    static func parseGeteventDevices(_ output: String) -> TouchDeviceSpec? {
        var mutable = output
        return mutable.withUTF8 { buf in
            guard let base = buf.baseAddress, buf.count > 0 else { return nil }
            var span = PadTouchDeviceSpecSpan()
            guard PadTouchParseDeviceSpecUTF8(base, buf.count, &span) else { return nil }
            let path = String(
                decoding: UnsafeBufferPointer(start: base.advanced(by: Int(span.pathStart)), count: Int(span.pathLen)),
                as: UTF8.self
            )
            return TouchDeviceSpec(
                eventPath: path,
                minX: Int(span.minX),
                maxX: Int(span.maxX),
                minY: Int(span.minY),
                maxY: Int(span.maxY)
            )
        }
    }

    /// 提取所有具备 `INPUT_PROP_DIRECT` 且非鼠标/触控板的候选触控节点（按优先级排序）
    /// 纯 C `-O3` 单遍 UTF-8 扫描器，0 Swift split/trimming/lowercased 堆分配（较旧版提速 >60x）
    static func parseAllDirectTouchDevices(_ output: String) -> [TouchDeviceSpec] {
        var mutable = output
        return mutable.withUTF8 { buf in
            guard let base = buf.baseAddress, buf.count > 0 else { return [] }
            var spans = (PadTouchDeviceSpecSpan(), PadTouchDeviceSpecSpan(), PadTouchDeviceSpecSpan())
            let count = withUnsafeMutablePointer(to: &spans) { ptr in
                ptr.withMemoryRebound(to: PadTouchDeviceSpecSpan.self, capacity: 3) { arrPtr in
                    PadTouchParseAllDirectDeviceSpecsUTF8(base, buf.count, arrPtr, 3)
                }
            }
            guard count > 0 else { return [] }
            var out: [TouchDeviceSpec] = []
            out.reserveCapacity(count)
            withUnsafePointer(to: &spans) { ptr in
                ptr.withMemoryRebound(to: PadTouchDeviceSpecSpan.self, capacity: 3) { arrPtr in
                    for i in 0..<count {
                        let sp = arrPtr[i]
                        let path = String(
                            decoding: UnsafeBufferPointer(start: base.advanced(by: Int(sp.pathStart)), count: Int(sp.pathLen)),
                            as: UTF8.self
                        )
                        out.append(TouchDeviceSpec(
                            eventPath: path,
                            minX: Int(sp.minX),
                            maxX: Int(sp.maxX),
                            minY: Int(sp.minY),
                            maxY: Int(sp.maxY)
                        ))
                    }
                }
            }
            return out
        }
    }
}

/// 将平板原始触控坐标映射为 macOS 目标副屏的 CoreGraphics 坐标
struct TouchCoordinateMapper {
    @inline(__always)
    static func mapToDisplayPoint(
        rawX: Int,
        rawY: Int,
        spec: TouchDeviceSpec,
        targetBounds: CGRect,
        rotation: TouchRotation
    ) -> CGPoint {
        let tf = TouchAffineTransform(spec: spec, targetBounds: targetBounds, rotation: rotation)
        return tf.map(rawX: rawX, rawY: rawY)
    }

    /// 借鉴 RemoComp `clamp_touch_to_display`：将注入点严格限制在目标屏幕边界内，
    /// 避免边界值 (maxX / maxY) 落入相邻屏幕。
    @inline(__always)
    static func clampToDisplay(_ point: CGPoint, targetBounds: CGRect) -> CGPoint {
        guard targetBounds.width > 1, targetBounds.height > 1 else {
            return targetBounds.origin
        }
        let maxX = targetBounds.maxX - 0.5
        let maxY = targetBounds.maxY - 0.5
        return CGPoint(
            x: min(max(point.x, targetBounds.minX), maxX),
            y: min(max(point.y, targetBounds.minY), maxY)
        )
    }
}

/// 借鉴 RemoComp `MacCgEventInjector` 连击状态追踪：为触控点击维护 `kCGMouseEventClickState` (1~3)，
/// 使平板双击/三击能够原生触发 macOS 选中单词、打开文件等行为。
final class TouchClickTracker {
    private let maxInterval: TimeInterval
    private let maxDistanceSq: CGFloat
    private var lastClickTime: TimeInterval = 0
    private var lastClickPoint: CGPoint = .zero
    private(set) var currentClickState: Int = 1

    init(maxInterval: TimeInterval = 0.5, maxDistance: CGFloat = 6.0) {
        self.maxInterval = maxInterval
        self.maxDistanceSq = maxDistance * maxDistance
    }

    @inline(__always)
    func registerDown(at point: CGPoint, timestamp: TimeInterval = CFAbsoluteTimeGetCurrent()) -> Int {
        let dx = point.x - lastClickPoint.x
        let dy = point.y - lastClickPoint.y
        if lastClickTime > 0,
           (timestamp - lastClickTime) <= maxInterval,
           (dx * dx + dy * dy) <= maxDistanceSq {
            currentClickState = (currentClickState % 3) + 1
        } else {
            currentClickState = 1
        }
        lastClickTime = timestamp
        lastClickPoint = point
        return currentClickState
    }

    func reset() {
        lastClickTime = 0
        lastClickPoint = .zero
        currentClickState = 1
    }
}

/// 触控状态机输出的高层鼠标/触控动作
enum TouchAction: Equatable {
    case leftDown(CGPoint)
    case leftDrag(CGPoint)
    case leftUp(CGPoint)
    case rightClick(CGPoint)
    case scroll(at: CGPoint, deltaX: Int32, deltaY: Int32)
}

/// 极速零分配 Linux evdev 多点触控协议 B 状态机 (纯 C `-O3` 内核，可单元测试)
/// - 原生 24B 二进制 `struct input_event` 零文本解析 + `getevent -l` UTF-8 单遍零分配批处理
/// - 0 Swift 边界检查、0 ARC/CoW 分配、预计算仿射变换、在线帧合并
final class TouchEventProcessor {
    // Linux evdev 标准常量 (linux/input-event-codes.h)
    static let evSyn: UInt16 = 0x0000
    static let evAbs: UInt16 = 0x0003
    static let synReport: UInt16 = 0x0000
    static let absMtSlot: UInt16 = 0x002F
    static let absMtPositionX: UInt16 = 0x0035
    static let absMtPositionY: UInt16 = 0x0036
    static let absMtTrackingId: UInt16 = 0x0039
    static let binaryEventSize: Int = 24 // 64-bit struct input_event: 8+8+2+2+4

    private var cState = PadTouchProcessorStateC()
    private var scratchCActions: [PadTouchActionC] = [PadTouchActionC](repeating: PadTouchActionC(), count: 64)

    init() {
        PadTouchProcessorResetC(&cState, nil, nil)
    }

    @inline(__always)
    private static func convertCAction(_ a: PadTouchActionC) -> TouchAction {
        let pt = CGPoint(x: a.x, y: a.y)
        switch a.kind {
        case .leftDown: return .leftDown(pt)
        case .leftDrag: return .leftDrag(pt)
        case .leftUp: return .leftUp(pt)
        case .rightClick: return .rightClick(pt)
        case .scroll: return .scroll(at: pt, deltaX: a.deltaX, deltaY: a.deltaY)
        @unknown default: return .leftDrag(pt)
        }
    }

    func reset() -> [TouchAction] {
        var resetAct = PadTouchActionC()
        var hasAct: ObjCBool = false
        PadTouchProcessorResetC(&cState, &resetAct, &hasAct)
        return hasAct.boolValue ? [Self.convertCAction(resetAct)] : []
    }

    /// 合并单批次中连续冗余的 `.leftDrag` 与连续 `.scroll` 动作，
    /// 消除高刷（120Hz/240Hz）触控流下的微帧堆积，同时严格保持点击与起落顺序。
    static func coalesceActions(_ actions: [TouchAction]) -> [TouchAction] {
        guard actions.count > 1 else { return actions }
        var out: [TouchAction] = []
        out.reserveCapacity(actions.count)
        for action in actions {
            switch action {
            case .leftDrag:
                if case .leftDrag = out.last {
                    out[out.count &- 1] = action
                } else {
                    out.append(action)
                }
            case .scroll(let pt, let dx, let dy):
                if case .scroll(_, let prevDx, let prevDy) = out.last {
                    out[out.count &- 1] = .scroll(at: pt, deltaX: prevDx &+ dx, deltaY: prevDy &+ dy)
                } else {
                    out.append(action)
                }
            default:
                out.append(action)
            }
        }
        return out
    }

    // MARK: - 原生 24 字节 Linux `struct input_event` 二进制流极速解析

    func processBinaryChunk(
        _ base: UnsafePointer<UInt8>,
        count: Int,
        transform: TouchAffineTransform,
        timestamp: TimeInterval,
        coalesceInline: Bool = true,
        into actions: inout [TouchAction]
    ) -> Int {
        var cAffine = transform.cAffine
        var emitted: Int = 0
        let consumed = scratchCActions.withUnsafeMutableBufferPointer { outBuf -> Int in
            Int(PadTouchProcessBinaryChunkC(
                &cState,
                base,
                count,
                &cAffine,
                timestamp,
                coalesceInline,
                outBuf.baseAddress!,
                outBuf.count,
                &emitted
            ))
        }
        for i in 0..<emitted {
            actions.append(Self.convertCAction(scratchCActions[i]))
        }
        return consumed
    }

    // MARK: - 极速 UTF-8 `getevent -l` 文本流批处理

    func processLine(
        _ rawLine: String,
        spec: TouchDeviceSpec,
        targetBounds: CGRect,
        rotation: TouchRotation,
        timestamp: TimeInterval = CFAbsoluteTimeGetCurrent()
    ) -> [TouchAction] {
        var actions: [TouchAction] = []
        var cAffine = TouchAffineTransform(spec: spec, targetBounds: targetBounds, rotation: rotation).cAffine
        var line = rawLine
        line.withUTF8 { buf in
            guard let base = buf.baseAddress else { return }
            var emitted: Int = 0
            scratchCActions.withUnsafeMutableBufferPointer { outBuf in
                PadTouchProcessUTF8LineC(
                    &cState,
                    base,
                    buf.count,
                    &cAffine,
                    timestamp,
                    false,
                    outBuf.baseAddress!,
                    outBuf.count,
                    &emitted
                )
            }
            for i in 0..<emitted {
                actions.append(Self.convertCAction(scratchCActions[i]))
            }
        }
        return actions
    }

    func processUTF8Line(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        spec: TouchDeviceSpec,
        targetBounds: CGRect,
        rotation: TouchRotation,
        timestamp: TimeInterval,
        into actions: inout [TouchAction]
    ) {
        guard let base = buf.baseAddress, end > start else { return }
        var cAffine = TouchAffineTransform(spec: spec, targetBounds: targetBounds, rotation: rotation).cAffine
        var emitted: Int = 0
        scratchCActions.withUnsafeMutableBufferPointer { outBuf in
            PadTouchProcessUTF8LineC(
                &cState,
                base.advanced(by: start),
                end &- start,
                &cAffine,
                timestamp,
                false,
                outBuf.baseAddress!,
                outBuf.count,
                &emitted
            )
        }
        for i in 0..<emitted {
            actions.append(Self.convertCAction(scratchCActions[i]))
        }
    }

    func processUTF8Chunk(
        _ base: UnsafePointer<UInt8>,
        count: Int,
        transform: TouchAffineTransform,
        timestamp: TimeInterval,
        coalesceInline: Bool = true,
        into actions: inout [TouchAction]
    ) -> Int {
        var cAffine = transform.cAffine
        var emitted: Int = 0
        let consumed = scratchCActions.withUnsafeMutableBufferPointer { outBuf -> Int in
            Int(PadTouchProcessUTF8ChunkC(
                &cState,
                base,
                count,
                &cAffine,
                timestamp,
                coalesceInline,
                outBuf.baseAddress!,
                outBuf.count,
                &emitted
            ))
        }
        for i in 0..<emitted {
            actions.append(Self.convertCAction(scratchCActions[i]))
        }
        return consumed
    }
}

/// 原生 USB HID Digitizer (UsagePage 0x0D, Report ID 3) 绝对坐标解析器（纯逻辑，可单元测试）
/// 适配小米平板 9 Pro Max DP-in 模式通过 `/dev/hidg1` 直通的 10 字节 HID 报告：
/// `[0]=reportID(3), [1]=flags(bit0=TipSwitch, bit1=BarrelSwitch, bit2=Eraser, bit3=InRange),
///  [2..3]=X(u16 LE, 0..32767), [4..5]=Y(u16 LE, 0..32767), [6..7]=Pressure(u16 LE), [8]=XTilt, [9]=YTilt`
final class USBHIDDigitizerProcessor {
    private var isTipDown: Bool = false
    private var lastPoint: CGPoint?
    private var isRightClickHeld: Bool = false

    func reset() -> [TouchAction] {
        var out: [TouchAction] = []
        if isTipDown, let pt = lastPoint {
            out.append(.leftUp(pt))
        }
        isTipDown = false
        isRightClickHeld = false
        lastPoint = nil
        return out
    }

    /// 解析单帧 10 字节 Report ID 3（也兼容不含 reportID 前缀的 9 字节帧）
    func processReport(
        _ bytes: UnsafePointer<UInt8>,
        length: Int,
        reportID: UInt32,
        targetBounds: CGRect,
        rotation: TouchRotation
    ) -> [TouchAction] {
        let baseOffset: Int
        if length >= 6 && bytes[0] == 3 && (reportID == 3 || reportID == 0) {
            baseOffset = 1
        } else if length >= 5 && reportID == 3 {
            baseOffset = 0
        } else {
            return []
        }

        let flags = bytes[baseOffset]
        let tipDown = (flags & 0x01) != 0
        let barrelDown = (flags & 0x02) != 0
        let rawX = Int(UInt16(bytes[baseOffset + 1]) | (UInt16(bytes[baseOffset + 2]) << 8))
        let rawY = Int(UInt16(bytes[baseOffset + 3]) | (UInt16(bytes[baseOffset + 4]) << 8))

        let nx = min(1.0, max(0.0, Double(rawX) / 32767.0))
        let ny = min(1.0, max(0.0, Double(rawY) / 32767.0))

        // USB HID Digitizer 报告的坐标在平板 DP-in 模式下已按横屏对齐（auto -> 0°）
        let effectiveDeg: Int = (rotation == .auto) ? 0 : rotation.rawValue
        let u: Double
        let v: Double
        switch effectiveDeg {
        case 90:
            u = ny; v = 1.0 - nx
        case 180:
            u = 1.0 - nx; v = 1.0 - ny
        case 270:
            u = 1.0 - ny; v = nx
        default:
            u = nx; v = ny
        }

        let pt = CGPoint(
            x: targetBounds.origin.x + CGFloat(u) * targetBounds.width,
            y: targetBounds.origin.y + CGFloat(v) * targetBounds.height
        )

        var actions: [TouchAction] = []
        if tipDown {
            if !isTipDown {
                isTipDown = true
                lastPoint = pt
                if barrelDown {
                    isRightClickHeld = true
                    actions.append(.rightClick(pt))
                } else {
                    isRightClickHeld = false
                    actions.append(.leftDown(pt))
                }
            } else if !isRightClickHeld {
                if let prev = lastPoint {
                    let dx = pt.x - prev.x
                    let dy = pt.y - prev.y
                    if (dx * dx + dy * dy) >= 0.25 {
                        lastPoint = pt
                        actions.append(.leftDrag(pt))
                    }
                }
            }
        } else {
            if isTipDown {
                if !isRightClickHeld {
                    actions.append(.leftUp(lastPoint ?? pt))
                }
                isTipDown = false
                isRightClickHeld = false
                lastPoint = nil
            }
        }
        return actions
    }
}

/// 副屏触控控制管理器：
/// 1. 优先通过 macOS 原生 `IOHIDManager` 接管小米平板 DP-in 模式直通的 USB HID Digitizer (UsagePage 0x0D)（零 ADB、零子进程、亚毫秒级硬件中断直通）
/// 2. 无 USB HID 触控设备时自动回退至 ADB SmartSocket 24B 二进制 evdev / getevent 流
class TouchControlManager {
    static let shared = TouchControlManager()
    static let syntheticEventTag: Int64 = 0x50414454 // 'PADT'

    private enum StreamMode {
        case binaryEvdev
        case textGetevent
    }

    private final class StreamChannel {
        let spec: TouchDeviceSpec
        let fd: Int32
        let ownsFD: Bool
        var mode: StreamMode
        var binaryValidated: Bool
        var loggedFirstBytes: Bool = false
        var readSource: DispatchSourceRead?
        var process: Process?
        var pipe: Pipe?
        var rawBuffer: [UInt8] = []

        init(spec: TouchDeviceSpec, fd: Int32, ownsFD: Bool, mode: StreamMode) {
            self.spec = spec
            self.fd = fd
            self.ownsFD = ownsFD
            self.mode = mode
            self.binaryValidated = (mode == .textGetevent)
            self.rawBuffer.reserveCapacity(4096)
        }
    }

    private let streamQueue = DispatchQueue(label: "com.user.PadDisplayBar.touchStream", qos: .userInteractive)
    private let processor = TouchEventProcessor()
    private let hidProcessor = USBHIDDigitizerProcessor()
    private let clickTracker = TouchClickTracker()
    private lazy var hidEventSource: CGEventSource? = CGEventSource(stateID: .hidSystemState)
    private var hidManager: IOHIDManager?
    private var hidReportBuffers: [UnsafeMutablePointer<UInt8>] = []
    private var attachedHIDDeviceName: String?
    private var loggedFirstHIDReport: Bool = false
    private var channels: [StreamChannel] = []
    private var lockedChannelPath: String?
    private var loggedFirstAction: Bool = false
    private var activeTarget: String = ""
    private var activeAdbPath: String = ""

    // 预分配复用缓冲区（稳态 0 堆分配）
    private var readScratch: [UInt8] = [UInt8](repeating: 0, count: 8192)
    private var batchActions: [TouchAction] = []

    private(set) var isRunning: Bool = false
    private var isVirtualButtonDown: Bool = false
    private var lastDispatchedPoint: CGPoint = .zero
    private var lastTargetBounds: CGRect?
    private var cachedTransform: TouchAffineTransform?
    private var cachedTransformPath: String = ""
    private var cachedTransformRotation: TouchRotation = .auto

    // 副屏边界缓存（每 250ms 或屏幕拓扑变化时刷新一次，避免热路径逐行 IPC）
    private var cachedBounds: CGRect?
    private var cachedBoundsTimestamp: CFAbsoluteTime = 0
    private var screenObserver: NSObjectProtocol?
    private var stateLock = os_unfair_lock()

    private var rotationProvider: () -> TouchRotation = { .auto }
    private var targetBoundsProvider: () -> CGRect? = { nil }
    private var statusCallback: ((Bool, String) -> Void)?

    private init() {
        batchActions.reserveCapacity(16)
    }

    func hasAccessibilityPermission(prompt: Bool = false) -> Bool {
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    func invalidateCachedTargetBounds() {
        os_unfair_lock_lock(&stateLock)
        cachedBoundsTimestamp = 0
        os_unfair_lock_unlock(&stateLock)
    }

    private func currentTargetBounds(now: CFAbsoluteTime) -> CGRect? {
        os_unfair_lock_lock(&stateLock)
        let fresh = (now - cachedBoundsTimestamp) < 0.25
        let existing = cachedBounds
        os_unfair_lock_unlock(&stateLock)
        if fresh, let existing = existing {
            return existing
        }
        let queried = targetBoundsProvider()
        os_unfair_lock_lock(&stateLock)
        cachedBounds = queried
        cachedBoundsTimestamp = now
        os_unfair_lock_unlock(&stateLock)
        return queried
    }

    func start(
        adbIP: String,
        adbPort: String,
        promptAccessibility: Bool = true,
        rotationProvider: @escaping () -> TouchRotation,
        targetBoundsProvider: @escaping () -> CGRect?,
        statusCallback: @escaping (Bool, String) -> Void
    ) {
        stop()

        let axTrusted = hasAccessibilityPermission(prompt: promptAccessibility)
        PadDisplayLog("[Touch] start: axTrusted=\(axTrusted) prompt=\(promptAccessibility)")
        guard axTrusted else {
            statusCallback(false, "请在 系统设置 -> 隐私与安全性 -> 辅助功能 中授权 PadDisplayBar")
            return
        }

        self.rotationProvider = rotationProvider
        self.targetBoundsProvider = targetBoundsProvider
        self.statusCallback = statusCallback
        self.lastTargetBounds = nil
        self.cachedTransform = nil
        self.loggedFirstAction = false
        self.loggedFirstHIDReport = false
        self.attachedHIDDeviceName = nil
        self.invalidateCachedTargetBounds()
        self.isRunning = true

        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.invalidateCachedTargetBounds()
            }
        }

        // 1. 优先尝试 macOS 原生 IOHIDManager 接管小米平板 DP-in 直通的 USB HID Digitizer (UsagePage 0x0D)
        let hidResult = startUSBHIDDigitizerMonitoring(promptInputMonitoring: promptAccessibility)
        switch hidResult {
        case .attached(let hidName):
            PadDisplayLog("[Touch][HID] active USB HID Digitizer attached: \(hidName)")
            statusCallback(true, "USB 硬件触控已就绪 (\(hidName))")
            return
        case .needsInputMonitoring(let hidName):
            PadDisplayLog("[Touch][HID] device '\(hidName)' found but Input Monitoring permission denied")
            self.isRunning = false
            statusCallback(false, "请在 系统设置 -> 隐私与安全性 -> 输入监控 中授权 PadDisplayBar")
            return
        case .notFound:
            break
        }

        // 2. 若未检测到外接 USB HID Digitizer，回退至 ADB SmartSocket / getevent 通道
        let adb = DisplayManager.shared.findAdbExecutable() ?? ""
        guard !adb.isEmpty || DisplayManager.shared.isAdbAvailable() else {
            PadDisplayLog("[Touch] start aborted: no USB HID Digitizer and adb unavailable")
            self.isRunning = false
            statusCallback(false, "未检测到 USB 触控设备或 adb 工具")
            return
        }

        statusCallback(true, "正在探测平板触控设备...")

        DisplayManager.shared.resolveAdbTarget(preferredIP: adbIP, port: adbPort) { [weak self] target, message in
            guard let self = self, self.isRunning else { return }
            guard let target = target else {
                PadDisplayLog("[Touch] resolveAdbTarget failed: \(message)")
                self.isRunning = false
                statusCallback(false, message)
                return
            }

            self.streamQueue.async {
                guard self.isRunning else { return }
                let (shellStatus, devicesOut) = DisplayManager.shared.runAdbShellFast(
                    target: target,
                    command: "getevent -lp",
                    timeout: 5.0
                )

                let specs = TouchDeviceSpec.parseAllDirectTouchDevices(devicesOut)
                guard !specs.isEmpty else {
                    PadDisplayLog("[Touch] parseGeteventDevices failed: target=\(target) status=\(shellStatus) bytes=\(devicesOut.utf8.count)")
                    DispatchQueue.main.async {
                        self.isRunning = false
                        statusCallback(false, "未识别到平板触控屏节点 (\(target))")
                    }
                    return
                }

                let nodeList = specs.map { "\($0.eventPath)(x=[\($0.minX),\($0.maxX)],y=[\($0.minY),\($0.maxY)])" }.joined(separator: ", ")
                PadDisplayLog("[Touch] candidate nodes=[\(nodeList)] target=\(target)")
                self.activeTarget = target
                self.activeAdbPath = adb
                self.lockedChannelPath = nil

                let displayNodes = specs.map { $0.eventPath.replacingOccurrences(of: "/dev/input/", with: "") }.joined(separator: "+")
                DispatchQueue.main.async {
                    guard self.isRunning else { return }
                    statusCallback(true, "触控已就绪 (\(target) · \(displayNodes))")
                }

                self.launchEventStreams(adbPath: adb, target: target, specs: specs)
            }
        }
    }

    func stop() {
        isRunning = false

        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        stopUSBHIDDigitizerMonitoring()

        streamQueue.async { [weak self] in
            guard let self = self else { return }
            self.teardownAllChannelsLocked()
            _ = self.processor.reset()
            _ = self.hidProcessor.reset()
            self.lastTargetBounds = nil
            self.cachedTransform = nil
            self.cachedTransformPath = ""
            self.lockedChannelPath = nil
            self.clickTracker.reset()
            if self.isVirtualButtonDown {
                self.postMouseEvent(type: .leftMouseUp, button: .left, at: self.lastDispatchedPoint, clickState: self.clickTracker.currentClickState)
                self.isVirtualButtonDown = false
            }
            MouseBarrierManager.shared.setTouchActive(false, gracePeriod: 0.2)
        }
    }

    // MARK: - 原生 IOHIDManager USB HID Digitizer 硬件触控通道

    private enum HIDStartResult {
        case attached(String)
        case needsInputMonitoring(String)
        case notFound
    }

    private func startUSBHIDDigitizerMonitoring(promptInputMonitoring: Bool) -> HIDStartResult {
        stopUSBHIDDigitizerMonitoring()

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [kIOHIDDeviceUsagePageKey: kHIDPage_Digitizer]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)

        let openRes = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openRes == kIOReturnSuccess else {
            PadDisplayLog("[Touch][HID] IOHIDManagerOpen failed: \(openRes)")
            return .notFound
        }

        guard let devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice> else {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            return .notFound
        }

        // 过滤掉 Apple 内置设备 (VID 0x05AC，如 Touch Bar / 内置触控板)，精准锁定外接平板 Digitizer
        var matchedDevices: [(device: IOHIDDevice, name: String)] = []
        for dev in devices {
            let vid = (IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? Int) ?? 0
            if vid == 0x05AC { continue } // Apple Inc.
            let name = (IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String) ?? String(format: "HID-0x%04X", vid)
            matchedDevices.append((dev, name))
        }

        guard !matchedDevices.isEmpty else {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            return .notFound
        }

        // 检查 macOS「输入监控 (Input Monitoring)」权限：无此权限时 IOHIDDeviceOpen 返回 0 但系统会静默吞掉全部输入报告回调
        let listenAccess = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        PadDisplayLog("[Touch][HID] inputMonitoringAccess=\(listenAccess.rawValue) (0=granted,1=denied,2=unknown) prompt=\(promptInputMonitoring)")
        if listenAccess != kIOHIDAccessTypeGranted {
            if promptInputMonitoring {
                _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            }
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            return .needsInputMonitoring(matchedDevices[0].name)
        }

        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for (dev, name) in matchedDevices {
            let devOpen = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            PadDisplayLog("[Touch][HID] open device '\(name)' result=\(devOpen)")
            let reportBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
            reportBuf.initialize(repeating: 0, count: 64)
            hidReportBuffers.append(reportBuf)
            IOHIDDeviceRegisterInputReportCallback(
                dev,
                reportBuf,
                64,
                { ctx, _, _, _, reportID, report, reportLength in
                    guard let ctx = ctx else { return }
                    let mgrSelf = Unmanaged<TouchControlManager>.fromOpaque(ctx).takeUnretainedValue()
                    mgrSelf.handleHIDInputReport(report: report, length: reportLength, reportID: reportID)
                },
                context
            )
            IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        }

        self.hidManager = mgr
        self.attachedHIDDeviceName = matchedDevices[0].name
        return .attached(matchedDevices[0].name)
    }

    private func stopUSBHIDDigitizerMonitoring() {
        if let mgr = hidManager {
            if let devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice> {
                for dev in devices {
                    let vid = (IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? Int) ?? 0
                    if vid == 0x05AC { continue }
                    IOHIDDeviceUnscheduleFromRunLoop(dev, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
                    IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
                }
            }
            IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            hidManager = nil
            attachedHIDDeviceName = nil
        }
        for buf in hidReportBuffers {
            buf.deallocate()
        }
        hidReportBuffers.removeAll()
    }

    private func handleHIDInputReport(report: UnsafeMutablePointer<UInt8>, length: CFIndex, reportID: UInt32) {
        guard isRunning, length >= 5 else { return }

        let now = CFAbsoluteTimeGetCurrent()
        guard let targetBounds = currentTargetBounds(now: now) else { return }

        if !loggedFirstHIDReport {
            loggedFirstHIDReport = true
            let hex = (0..<min(Int(length), 12)).map { String(format: "%02x", report[$0]) }.joined(separator: " ")
            PadDisplayLog("[Touch][HID] first report: id=\(reportID) len=\(length) bytes=[\(hex)] bounds=\(targetBounds)")
        }

        if let prevBounds = lastTargetBounds, prevBounds != targetBounds {
            let resetActions = hidProcessor.reset()
            clickTracker.reset()
            if !resetActions.isEmpty {
                dispatchActions(resetActions, targetBounds: prevBounds, timestamp: now)
            }
        }
        lastTargetBounds = targetBounds

        let actions = hidProcessor.processReport(
            UnsafePointer(report),
            length: Int(length),
            reportID: reportID,
            targetBounds: targetBounds,
            rotation: rotationProvider()
        )
        if !actions.isEmpty {
            dispatchActions(actions, targetBounds: targetBounds, timestamp: now)
        }
    }

    private func teardownChannelLocked(_ ch: StreamChannel) {
        if let src = ch.readSource {
            ch.readSource = nil
            src.cancel()
        } else if ch.fd >= 0 && ch.ownsFD {
            Darwin.close(ch.fd)
        }
        if let pipe = ch.pipe {
            pipe.fileHandleForReading.readabilityHandler = nil
            ch.pipe = nil
        }
        if let proc = ch.process {
            if proc.isRunning {
                proc.terminate()
            }
            ch.process = nil
        }
        ch.rawBuffer.removeAll(keepingCapacity: false)
    }

    private func teardownAllChannelsLocked() {
        for ch in channels {
            teardownChannelLocked(ch)
        }
        channels.removeAll()
    }

    private func launchEventStreams(adbPath: String, target: String, specs: [TouchDeviceSpec]) {
        teardownAllChannelsLocked()
        for spec in specs {
            if let ch = openChannel(adbPath: adbPath, target: target, spec: spec, allowBinary: true) {
                channels.append(ch)
            }
        }
        if channels.isEmpty {
            PadDisplayLog("[Touch] stream launch failed: no channel could be opened")
            DispatchQueue.main.async {
                self.isRunning = false
                self.statusCallback?(false, "启动触控监听失败: ADB 连接不可用")
            }
        }
    }

    private func openChannel(adbPath: String, target: String, spec: TouchDeviceSpec, allowBinary: Bool) -> StreamChannel? {
        // 1. 极速路径：原生 ADB SmartSocket 直连 24B 二进制 evdev 流（0 adb 子进程、0 文本格式化）
        if allowBinary, let binFD = AdbSocketClient.openDeviceStream(serial: target, service: "exec:cat \(spec.eventPath)") {
            let ch = StreamChannel(spec: spec, fd: binFD, ownsFD: true, mode: .binaryEvdev)
            PadDisplayLog("[Touch] stream attached: mode=binaryEvdev fd=\(binFD) node=\(spec.eventPath)")
            attachReadSource(to: ch)
            return ch
        }

        // 2. 次选极速路径：原生 ADB SmartSocket 直连 getevent -l 文本流（0 adb 子进程）
        if let txtFD = AdbSocketClient.openDeviceStream(serial: target, service: "shell:getevent -l \(spec.eventPath)") {
            let ch = StreamChannel(spec: spec, fd: txtFD, ownsFD: true, mode: .textGetevent)
            PadDisplayLog("[Touch] stream attached: mode=textGetevent(socket) fd=\(txtFD) node=\(spec.eventPath)")
            attachReadSource(to: ch)
            return ch
        }

        // 3. 兜底路径：子进程 + DispatchSourceRead
        guard !adbPath.isEmpty else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: adbPath)
        proc.arguments = ["-s", target, "shell", "getevent", "-l", spec.eventPath]

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
            let readFD = pipe.fileHandleForReading.fileDescriptor
            let ch = StreamChannel(spec: spec, fd: readFD, ownsFD: false, mode: .textGetevent)
            ch.process = proc
            ch.pipe = pipe
            PadDisplayLog("[Touch] stream attached: mode=textGetevent(cli) fd=\(readFD) node=\(spec.eventPath)")
            attachReadSource(to: ch)
            return ch
        } catch {
            return nil
        }
    }

    private func attachReadSource(to ch: StreamChannel) {
        let fd = ch.fd
        let ownsFD = ch.ownsFD
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: streamQueue)
        src.setEventHandler { [weak self, weak ch] in
            guard let self = self, let ch = ch else { return }
            self.drainAvailableBytes(from: ch)
        }
        src.setCancelHandler {
            if ownsFD {
                Darwin.close(fd)
            }
        }
        ch.readSource = src
        src.resume()
    }

    private func drainAvailableBytes(from ch: StreamChannel) {
        guard isRunning else { return }
        if let locked = lockedChannelPath, locked != ch.spec.eventPath {
            return
        }

        var gotAny = false
        var hitEOF = false

        while true {
            let n = readScratch.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(ch.fd, raw.baseAddress!, raw.count)
            }
            if n > 0 {
                gotAny = true
                readScratch.withUnsafeBufferPointer { ptr in
                    ch.rawBuffer.append(contentsOf: ptr[0..<n])
                }
                if n < readScratch.count {
                    break
                }
            } else if n == 0 {
                hitEOF = true
                break
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { break }
                hitEOF = true
                break
            }
        }

        if gotAny {
            if !ch.loggedFirstBytes {
                ch.loggedFirstBytes = true
                if ch.mode == .binaryEvdev && ch.rawBuffer.count >= 24 {
                    let evType = UInt16(ch.rawBuffer[16]) | (UInt16(ch.rawBuffer[17]) << 8)
                    let evCode = UInt16(ch.rawBuffer[18]) | (UInt16(ch.rawBuffer[19]) << 8)
                    let evVal = Int32(bitPattern: UInt32(ch.rawBuffer[20]) | (UInt32(ch.rawBuffer[21]) << 8) | (UInt32(ch.rawBuffer[22]) << 16) | (UInt32(ch.rawBuffer[23]) << 24))
                    PadDisplayLog("[Touch] raw bytes arrived on \(ch.spec.eventPath): len=\(ch.rawBuffer.count) firstEv=(type=\(evType),code=\(evCode),val=\(evVal))")
                } else {
                    let preview = String(decoding: ch.rawBuffer.prefix(64), as: UTF8.self).replacingOccurrences(of: "\n", with: "\\n")
                    PadDisplayLog("[Touch] raw bytes arrived on \(ch.spec.eventPath): len=\(ch.rawBuffer.count) mode=\(ch.mode) preview=\(preview)")
                }
            }

            // 若二进制 `cat /dev/input/eventX` 首包返回文本错误（如 Permission denied），立即无感切换至 getevent -l
            if ch.mode == .binaryEvdev && !ch.binaryValidated {
                if ch.rawBuffer.count >= 8 {
                    let looksLikeAsciiError =
                        ch.rawBuffer[4] >= 0x20 && ch.rawBuffer[5] >= 0x20 &&
                        ch.rawBuffer[6] >= 0x20 && ch.rawBuffer[7] >= 0x20
                    if looksLikeAsciiError {
                        PadDisplayLog("[Touch] binary fallback to text on \(ch.spec.eventPath)")
                        replaceChannelWithTextFallback(ch)
                        return
                    }
                    if ch.rawBuffer.count >= TouchEventProcessor.binaryEventSize {
                        ch.binaryValidated = true
                    }
                }
            }
            processBufferedBytes(from: ch)
        }

        if hitEOF {
            if ch.mode == .binaryEvdev && !ch.binaryValidated {
                replaceChannelWithTextFallback(ch)
                return
            }
            teardownChannelLocked(ch)
            channels.removeAll(where: { $0 === ch })
            if channels.isEmpty {
                if isVirtualButtonDown {
                    postMouseEvent(type: .leftMouseUp, button: .left, at: lastDispatchedPoint)
                    isVirtualButtonDown = false
                }
                MouseBarrierManager.shared.setTouchActive(false, gracePeriod: 0.2)
                DispatchQueue.main.async {
                    let wasRunning = self.isRunning
                    self.isRunning = false
                    if wasRunning {
                        self.statusCallback?(false, "触控连接已断开")
                    }
                }
            }
        }
    }

    private func replaceChannelWithTextFallback(_ oldCh: StreamChannel) {
        let spec = oldCh.spec
        teardownChannelLocked(oldCh)
        channels.removeAll(where: { $0 === oldCh })
        if let replacement = openChannel(adbPath: activeAdbPath, target: activeTarget, spec: spec, allowBinary: false) {
            channels.append(replacement)
        }
    }

    private func processBufferedBytes(from ch: StreamChannel) {
        guard isRunning, !ch.rawBuffer.isEmpty else { return }

        let now = CFAbsoluteTimeGetCurrent()
        guard let targetBounds = currentTargetBounds(now: now) else {
            ch.rawBuffer.removeAll(keepingCapacity: true)
            return
        }

        let rotation = rotationProvider()
        if let prevBounds = lastTargetBounds, prevBounds != targetBounds {
            let resetActions = processor.reset()
            clickTracker.reset()
            cachedTransform = nil
            if !resetActions.isEmpty {
                dispatchActions(resetActions, targetBounds: prevBounds, timestamp: now)
            }
        }
        lastTargetBounds = targetBounds

        let transform: TouchAffineTransform
        if let existing = cachedTransform, cachedTransformRotation == rotation, cachedTransformPath == ch.spec.eventPath {
            transform = existing
        } else {
            let built = TouchAffineTransform(spec: ch.spec, targetBounds: targetBounds, rotation: rotation)
            cachedTransform = built
            cachedTransformRotation = rotation
            cachedTransformPath = ch.spec.eventPath
            transform = built
        }

        batchActions.removeAll(keepingCapacity: true)
        var consumedCount = 0

        ch.rawBuffer.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            switch ch.mode {
            case .binaryEvdev:
                consumedCount = processor.processBinaryChunk(
                    base,
                    count: buf.count,
                    transform: transform,
                    timestamp: now,
                    coalesceInline: true,
                    into: &batchActions
                )
            case .textGetevent:
                consumedCount = processor.processUTF8Chunk(
                    base,
                    count: buf.count,
                    transform: transform,
                    timestamp: now,
                    coalesceInline: true,
                    into: &batchActions
                )
            }
        }

        if consumedCount > 0 {
            if consumedCount == ch.rawBuffer.count {
                ch.rawBuffer.removeAll(keepingCapacity: true)
            } else {
                ch.rawBuffer.removeFirst(consumedCount)
            }
        }

        if !batchActions.isEmpty {
            if lockedChannelPath == nil {
                lockedChannelPath = ch.spec.eventPath
                let idleChannels = channels.filter { $0 !== ch }
                for idle in idleChannels {
                    teardownChannelLocked(idle)
                }
                channels = [ch]
                PadDisplayLog("[Touch] locked active node=\(ch.spec.eventPath) mode=\(ch.mode)")
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.isRunning else { return }
                    self.statusCallback?(true, "触控已激活 (\(ch.spec.eventPath.replacingOccurrences(of: "/dev/input/", with: "")))")
                }
            }
            if !loggedFirstAction {
                loggedFirstAction = true
                PadDisplayLog("[Touch] first input batch received: count=\(batchActions.count) bounds=\(targetBounds) node=\(ch.spec.eventPath) mode=\(ch.mode)")
            }
            dispatchActions(batchActions, targetBounds: targetBounds, timestamp: now)
        }
    }

    @inline(__always)
    private func isPhysicalMouseButtonPressed() -> Bool {
        return CGEventSource.buttonState(.combinedSessionState, button: .left) ||
               CGEventSource.buttonState(.combinedSessionState, button: .right) ||
               CGEventSource.buttonState(.combinedSessionState, button: .center)
    }

    private func dispatchActions(_ actions: [TouchAction], targetBounds: CGRect, timestamp: CFAbsoluteTime) {
        guard isRunning else { return }

        for action in actions {
            switch action {
            case .leftDown(let rawPt):
                // 若物理鼠标/触控板正在按下拖拽，不抢占输入避免冲突
                if !isVirtualButtonDown && isPhysicalMouseButtonPressed() {
                    continue
                }
                let pt = TouchCoordinateMapper.clampToDisplay(rawPt, targetBounds: targetBounds)
                let clickState = clickTracker.registerDown(at: pt, timestamp: timestamp)
                MouseBarrierManager.shared.setTouchActive(true)
                lastDispatchedPoint = pt
                isVirtualButtonDown = true
                postMouseEvent(type: .leftMouseDown, button: .left, at: pt, clickState: clickState)

            case .leftDrag(let rawPt):
                guard isVirtualButtonDown else { continue }
                let pt = TouchCoordinateMapper.clampToDisplay(rawPt, targetBounds: targetBounds)
                MouseBarrierManager.shared.setTouchActive(true)
                lastDispatchedPoint = pt
                postMouseEvent(type: .leftMouseDragged, button: .left, at: pt, clickState: clickTracker.currentClickState)

            case .leftUp(let rawPt):
                guard isVirtualButtonDown else { continue }
                let pt = TouchCoordinateMapper.clampToDisplay(rawPt, targetBounds: targetBounds)
                lastDispatchedPoint = pt
                isVirtualButtonDown = false
                postMouseEvent(type: .leftMouseUp, button: .left, at: pt, clickState: clickTracker.currentClickState)
                MouseBarrierManager.shared.setTouchActive(false, gracePeriod: 0.8)

            case .rightClick(let rawPt):
                if !isVirtualButtonDown && isPhysicalMouseButtonPressed() {
                    continue
                }
                let pt = TouchCoordinateMapper.clampToDisplay(rawPt, targetBounds: targetBounds)
                MouseBarrierManager.shared.setTouchActive(true)
                lastDispatchedPoint = pt
                postMouseEvent(type: .rightMouseDown, button: .right, at: pt, clickState: 1)
                postMouseEvent(type: .rightMouseUp, button: .right, at: pt, clickState: 1)
                MouseBarrierManager.shared.setTouchActive(false, gracePeriod: 0.8)

            case .scroll(let rawPt, let dx, let dy):
                let pt = TouchCoordinateMapper.clampToDisplay(rawPt, targetBounds: targetBounds)
                MouseBarrierManager.shared.setTouchActive(true)
                lastDispatchedPoint = pt
                postScrollEvent(at: pt, deltaX: dx, deltaY: dy)
                MouseBarrierManager.shared.setTouchActive(false, gracePeriod: 0.8)
            }
        }
    }

    @inline(__always)
    private func postMouseEvent(type: CGEventType, button: CGMouseButton, at point: CGPoint, clickState: Int = 1) {
        guard let event = CGEvent(
            mouseEventSource: hidEventSource,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        event.post(tap: .cghidEventTap)
    }

    @inline(__always)
    private func postScrollEvent(at point: CGPoint, deltaX: Int32, deltaY: Int32) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: hidEventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ) else { return }
        // 借鉴 RemoComp `mouse_wheel_at_monitor_abs`：将滚轮事件显式锚定在双指质心位置
        event.location = point
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        event.post(tap: .cghidEventTap)
    }

    deinit {
        stop()
    }
}
