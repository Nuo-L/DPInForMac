import Cocoa
import CoreGraphics
import ApplicationServices

/// 🌟 能力 7: 鼠标边缘防误滑阻尼墙 (C11 SeqLock 无锁主屏边界 + 原子触控抑制 + 纯 C CGEventTap 零桥接截停)
class MouseBarrierManager {
    static let shared = MouseBarrierManager()

    private var eventMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private(set) var isEnabled: Bool = false

    @inline(__always)
    func setTouchActive(_ active: Bool, gracePeriod: TimeInterval = 0.8) {
        PadDisplayBarrierSetTouchActive(active, gracePeriod)
    }

    /// 无锁原子读取触控抑制态：常态 0 锁、0 时钟系统调用
    @inline(__always)
    var isTouchSuppressed: Bool {
        return PadDisplayBarrierIsTouchSuppressed()
    }

    /// 无锁 C11 SeqLock 读取缓存的主屏 AppKit 边界（0 锁、0 NSScreen.screens 分配）
    @inline(__always)
    var primaryFrameCached: CGRect {
        return PadDisplayBarrierGetPrimaryAppKitFrame()
    }

    /// 合并型无锁快路径检查（1 次检查完成 option / 触控抑制 / SeqLock 坐标边界判定）
    @inline(__always)
    func checkShouldClampFast(mouseLoc: CGPoint, useCGCoords: Bool = false, optionPressed: Bool = false) -> Bool {
        return PadDisplayBarrierCheckShouldClamp(mouseLoc, useCGCoords, optionPressed, nil)
    }

    func refreshCachedPrimaryFrames() {
        let mainID = CGMainDisplayID()
        let cgBounds = CGDisplayBounds(mainID)
        let appKitFrame = NSScreen.screens.first?.frame ?? NSRect(origin: .zero, size: cgBounds.size)
        PadDisplayBarrierUpdatePrimaryFrames(cgBounds, appKitFrame)
    }

    @inline(__always)
    static func shouldClampCursor(
        mouseLoc: CGPoint,
        primaryFrame: CGRect,
        optionPressed: Bool,
        touchSuppressed: Bool
    ) -> Bool {
        if optionPressed || touchSuppressed {
            return false
        }
        return !primaryFrame.contains(mouseLoc)
    }

    func setEnabled(_ enable: Bool) {
        if enable == isEnabled { return }
        isEnabled = enable

        if enable {
            startMonitoring()
        } else {
            stopMonitoring()
        }
    }

    @inline(__always)
    static func clampPoint(_ point: CGPoint, toPrimaryFrame primaryFrame: CGRect, buffer: CGFloat = 3.0) -> CGPoint {
        if primaryFrame.contains(point) {
            return point
        }

        var clampedX = point.x
        var clampedY = point.y

        if point.x > primaryFrame.maxX {
            clampedX = primaryFrame.maxX - buffer
        } else if point.x < primaryFrame.minX {
            clampedX = primaryFrame.minX + buffer
        }

        if point.y > primaryFrame.maxY {
            clampedY = primaryFrame.maxY - buffer
        } else if point.y < primaryFrame.minY {
            clampedY = primaryFrame.minY + buffer
        }

        return CGPoint(x: clampedX, y: clampedY)
    }

    private func startMonitoring() {
        stopMonitoring()
        refreshCachedPrimaryFrames()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshCachedPrimaryFrames()
        }

        // 优先使用纯 C CGEventTap 在光标渲染前原地无锁截停（0 Swift 桥接、0 锁、常态 0 时钟系统调用）
        if AXIsProcessTrusted(), PadDisplayBarrierInstallEventTap(TouchControlManager.syntheticEventTag) {
            return
        }

        // 无辅助功能权限时降级到全局事件监听（仍走单次无锁 SeqLock 判定）
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { _ in
            let mouseLoc = NSEvent.mouseLocation
            var primaryFrame = CGRect.zero
            if PadDisplayBarrierCheckShouldClamp(
                mouseLoc,
                false,
                NSEvent.modifierFlags.contains(.option),
                &primaryFrame
            ) {
                let clamped = Self.clampPoint(mouseLoc, toPrimaryFrame: primaryFrame, buffer: 3.0)
                let cgY = primaryFrame.height - clamped.y
                CGWarpMouseCursorPosition(CGPoint(x: clamped.x, y: cgY))
            }
        }
    }

    private func stopMonitoring() {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        PadDisplayBarrierRemoveEventTap()
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    deinit {
        stopMonitoring()
    }
}
