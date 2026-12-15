import Cocoa
import ApplicationServices
import Carbon.HIToolbox
import CoreAudio
import os

// MARK: - 1. 副屏窗口布局记忆与一键跨屏管理器

struct WindowPlacementSnapshot: Codable, Equatable {
    let bundleID: String
    let title: String
    let relX: Double
    let relY: Double
    let relW: Double
    let relH: Double
}

final class WindowWorkspaceManager {
    static let shared = WindowWorkspaceManager()

    private let snapshotQueue = DispatchQueue(label: "com.user.PadDisplayBar.windowSnapshot", qos: .utility)
    private var stateLock = os_unfair_lock()
    private var _lastSecondarySnapshot: [WindowPlacementSnapshot] = []
    private var lastWindowFingerprint: UInt64 = 0
    private var hasLastFingerprint: Bool = false
    private var pidBundleCache: [pid_t: String] = [:]
    private let snapshotDefaultsKey = "LastSecondaryWindowSnapshot"
    private let myPID: pid_t = getpid()

    var lastSecondarySnapshot: [WindowPlacementSnapshot] {
        os_unfair_lock_lock(&stateLock)
        let copy = _lastSecondarySnapshot
        os_unfair_lock_unlock(&stateLock)
        return copy
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: snapshotDefaultsKey),
           let decoded = try? JSONDecoder().decode([WindowPlacementSnapshot].self, from: data) {
            _lastSecondarySnapshot = decoded
        }
    }

    /// 纯几何函数：将源屏幕上的窗口矩形按比例适配到目标屏幕可见区域内（可单测）
    static func computeTargetFrame(windowFrame: CGRect, sourceBounds: CGRect, targetBounds: CGRect) -> CGRect {
        let safeTopMargin: CGFloat = 28.0
        let usableTarget = CGRect(
            x: targetBounds.origin.x,
            y: targetBounds.origin.y + safeTopMargin,
            width: max(200, targetBounds.size.width),
            height: max(160, targetBounds.size.height - safeTopMargin)
        )

        let newW = min(windowFrame.size.width, usableTarget.size.width)
        let newH = min(windowFrame.size.height, usableTarget.size.height)

        let relX: CGFloat
        let relY: CGFloat
        if sourceBounds.size.width > 1 && sourceBounds.size.height > 1 {
            relX = max(0.0, min(1.0, (windowFrame.origin.x - sourceBounds.origin.x) / sourceBounds.size.width))
            relY = max(0.0, min(1.0, (windowFrame.origin.y - sourceBounds.origin.y) / sourceBounds.size.height))
        } else {
            relX = 0.08
            relY = 0.08
        }

        let rawX = usableTarget.origin.x + relX * usableTarget.size.width
        let rawY = usableTarget.origin.y + relY * usableTarget.size.height
        let clampedX = max(usableTarget.minX, min(rawX, usableTarget.maxX - newW))
        let clampedY = max(usableTarget.minY, min(rawY, usableTarget.maxY - newH))

        return CGRect(x: clampedX.rounded(), y: clampedY.rounded(), width: newW.rounded(), height: newH.rounded())
    }

    /// 纯几何函数：将窗口绝对坐标归一化到副屏 [0, 1] 相对坐标
    static func normalizeRect(_ frame: CGRect, in displayBounds: CGRect) -> (Double, Double, Double, Double) {
        guard displayBounds.width > 1, displayBounds.height > 1 else {
            return (0.05, 0.05, 0.85, 0.85)
        }
        let rx = max(0.0, min(0.95, Double((frame.origin.x - displayBounds.origin.x) / displayBounds.width)))
        let ry = max(0.0, min(0.95, Double((frame.origin.y - displayBounds.origin.y) / displayBounds.height)))
        let rw = max(0.15, min(1.0, Double(frame.width / displayBounds.width)))
        let rh = max(0.15, min(1.0, Double(frame.height / displayBounds.height)))
        return (rx, ry, rw, rh)
    }

    /// 纯几何函数：将归一化快照还原到新的副屏坐标
    static func denormalizeSnapshot(_ snap: WindowPlacementSnapshot, in targetBounds: CGRect) -> CGRect {
        let safeTop: CGFloat = 28.0
        let w = min(targetBounds.width, max(240, CGFloat(snap.relW) * targetBounds.width))
        let h = min(max(180, targetBounds.height - safeTop), max(180, CGFloat(snap.relH) * targetBounds.height))
        let x = max(targetBounds.minX, min(targetBounds.minX + CGFloat(snap.relX) * targetBounds.width, targetBounds.maxX - w))
        let y = max(targetBounds.minY + safeTop, min(targetBounds.minY + CGFloat(snap.relY) * targetBounds.height, targetBounds.maxY - h))
        return CGRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
    }

    private func getAXWindowFrame(_ axWindow: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    @discardableResult
    private func setAXWindowFrame(_ axWindow: AXUIElement, frame: CGRect) -> Bool {
        var pt = frame.origin
        var sz = frame.size
        guard let posVal = AXValueCreate(.cgPoint, &pt),
              let sizeVal = AXValueCreate(.cgSize, &sz) else {
            return false
        }
        let e1 = AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, posVal)
        let e2 = AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal)
        // 部分窗口跨 DPI 屏幕后需二次校准坐标，避免 macOS 自动折返
        _ = AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, posVal)
        return e1 == .success || e2 == .success
    }

    /// 一键将当前聚焦窗口移动到目标屏幕
    @discardableResult
    func moveFocusedWindow(to targetBounds: CGRect, from sourceBounds: CGRect) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return false }
        let axApp = AXUIElementCreateApplication(frontApp.processIdentifier)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
              let axWin = focusedRef else {
            return false
        }
        let winEl = axWin as! AXUIElement
        guard let curFrame = getAXWindowFrame(winEl) else { return false }

        let targetFrame = Self.computeTargetFrame(windowFrame: curFrame, sourceBounds: sourceBounds, targetBounds: targetBounds)
        let ok = setAXWindowFrame(winEl, frame: targetFrame)
        if ok {
            PadDisplayLog("[WindowMgr] moved '\(frontApp.localizedName ?? "App")' to (\(Int(targetFrame.origin.x)),\(Int(targetFrame.origin.y))) \(Int(targetFrame.width))x\(Int(targetFrame.height))")
        }
        return ok
    }

    @inline(__always)
    private static func fnvMix(_ hash: inout UInt64, _ value: UInt64) {
        hash ^= value
        hash &*= 0x100000001b3
    }

    private func resolveBundleID(for pid: pid_t) -> String? {
        os_unfair_lock_lock(&stateLock)
        if let cached = pidBundleCache[pid] {
            os_unfair_lock_unlock(&stateLock)
            return cached.isEmpty ? nil : cached
        }
        os_unfair_lock_unlock(&stateLock)

        let app = NSRunningApplication(processIdentifier: pid)
        let bundleID: String
        if let app = app, app.activationPolicy == .regular, let bid = app.bundleIdentifier {
            bundleID = bid
        } else {
            bundleID = ""
        }

        os_unfair_lock_lock(&stateLock)
        if pidBundleCache.count > 128 {
            pidBundleCache.removeAll(keepingCapacity: true)
        }
        pidBundleCache[pid] = bundleID
        os_unfair_lock_unlock(&stateLock)
        return bundleID.isEmpty ? nil : bundleID
    }

    /// 异步后台快照：定时调用零主线程阻塞，指纹未变时 0 AX IPC / 0 JSON 编码 / 0 写盘 / 0 日志
    func snapshotWindowsAsync(in secondaryBounds: CGRect) {
        guard !secondaryBounds.isEmpty else { return }
        snapshotQueue.async { [weak self] in
            _ = self?.snapshotWindows(in: secondaryBounds)
        }
    }

    /// 快照当前位于副屏中的所有常规应用窗口（单次 CGWindowListCopyWindowInfo + 指纹去重，较全量 AX 遍历提速 >100x）
    @discardableResult
    func snapshotWindows(in secondaryBounds: CGRect) -> [WindowPlacementSnapshot] {
        guard !secondaryBounds.isEmpty else { return [] }
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return lastSecondarySnapshot
        }

        struct CandidateWin {
            let pid: pid_t
            let frame: CGRect
            let name: String
        }

        var candidates: [CandidateWin] = []
        candidates.reserveCapacity(8)

        var fingerprint: UInt64 = 0xcbf29ce484222325
        Self.fnvMix(&fingerprint, UInt64(bitPattern: Int64(secondaryBounds.origin.x.rounded())))
        Self.fnvMix(&fingerprint, UInt64(bitPattern: Int64(secondaryBounds.origin.y.rounded())))
        Self.fnvMix(&fingerprint, UInt64(bitPattern: Int64(secondaryBounds.width.rounded())))
        Self.fnvMix(&fingerprint, UInt64(bitPattern: Int64(secondaryBounds.height.rounded())))

        let minX = secondaryBounds.minX
        let maxX = secondaryBounds.maxX
        let minY = secondaryBounds.minY
        let maxY = secondaryBounds.maxY

        for dict in rawList {
            guard let layer = dict[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pidNum = dict[kCGWindowOwnerPID as String] as? Int32, pidNum != myPID else { continue }
            if let alpha = dict[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
            guard let boundsDict = dict[kCGWindowBounds as String] as? NSDictionary else { continue }

            var frame = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict, &frame),
                  frame.width >= 100, frame.height >= 80 else { continue }

            let midX = frame.origin.x + frame.size.width * 0.5
            let midY = frame.origin.y + frame.size.height * 0.5
            guard midX >= minX && midX < maxX && midY >= minY && midY < maxY else { continue }

            let winNum = (dict[kCGWindowNumber as String] as? Int64) ?? 0
            Self.fnvMix(&fingerprint, UInt64(bitPattern: Int64(pidNum)))
            Self.fnvMix(&fingerprint, UInt64(bitPattern: winNum))
            Self.fnvMix(&fingerprint, UInt64(bitPattern: Int64((frame.origin.x * 0.5).rounded())))
            Self.fnvMix(&fingerprint, UInt64(bitPattern: Int64((frame.origin.y * 0.5).rounded())))
            Self.fnvMix(&fingerprint, UInt64(bitPattern: Int64((frame.size.width * 0.5).rounded())))
            Self.fnvMix(&fingerprint, UInt64(bitPattern: Int64((frame.size.height * 0.5).rounded())))

            let winName = (dict[kCGWindowName as String] as? String) ?? ""
            candidates.append(CandidateWin(pid: pidNum, frame: frame, name: winName))
        }

        // 指纹完全未变：0 NSRunningApplication 查找、0 JSON 编码、0 UserDefaults 写盘、0 日志
        os_unfair_lock_lock(&stateLock)
        if hasLastFingerprint && lastWindowFingerprint == fingerprint {
            let cached = _lastSecondarySnapshot
            os_unfair_lock_unlock(&stateLock)
            return cached
        }
        os_unfair_lock_unlock(&stateLock)

        var captured: [WindowPlacementSnapshot] = []
        captured.reserveCapacity(candidates.count)
        for c in candidates {
            guard let bundleID = resolveBundleID(for: c.pid) else { continue }
            let (rx, ry, rw, rh) = Self.normalizeRect(c.frame, in: secondaryBounds)
            captured.append(WindowPlacementSnapshot(
                bundleID: bundleID,
                title: c.name,
                relX: rx, relY: ry, relW: rw, relH: rh
            ))
        }

        var didChange = false
        os_unfair_lock_lock(&stateLock)
        lastWindowFingerprint = fingerprint
        hasLastFingerprint = true
        if !captured.isEmpty && captured != _lastSecondarySnapshot {
            _lastSecondarySnapshot = captured
            didChange = true
        }
        os_unfair_lock_unlock(&stateLock)

        if didChange {
            if let data = try? JSONEncoder().encode(captured) {
                UserDefaults.standard.set(data, forKey: snapshotDefaultsKey)
            }
            PadDisplayLog("[WindowMgr] snapshot saved: \(captured.count) window(s) on secondary display")
        }
        return captured
    }

    /// 重连副屏后，将上次快照的窗口自动送回副屏原位置
    @discardableResult
    func restoreWindows(to secondaryBounds: CGRect) -> Int {
        let snapshotCopy = lastSecondarySnapshot
        guard AXIsProcessTrusted(), !secondaryBounds.isEmpty, !snapshotCopy.isEmpty else { return 0 }
        var restoredCount = 0
        var byBundle: [String: [WindowPlacementSnapshot]] = [:]
        for snap in snapshotCopy {
            byBundle[snap.bundleID, default: []].append(snap)
        }

        for app in NSWorkspace.shared.runningApplications {
            guard let bundleID = app.bundleIdentifier,
                  var snaps = byBundle[bundleID], !snaps.isEmpty else { continue }
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            var winsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
                  let wins = winsRef as? [AXUIElement], !wins.isEmpty else { continue }

            for win in wins {
                var titleRef: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef)
                let title = (titleRef as? String) ?? ""

                let matchIdx: Int?
                if let exact = snaps.firstIndex(where: { !$0.title.isEmpty && $0.title == title }) {
                    matchIdx = exact
                } else if snaps.count == 1 && wins.count == 1 {
                    matchIdx = 0
                } else {
                    matchIdx = nil
                }

                if let idx = matchIdx {
                    let snap = snaps.remove(at: idx)
                    let targetFrame = Self.denormalizeSnapshot(snap, in: secondaryBounds)
                    if setAXWindowFrame(win, frame: targetFrame) {
                        restoredCount += 1
                    }
                }
            }
        }

        if restoredCount > 0 {
            PadDisplayLog("[WindowMgr] restored \(restoredCount) window(s) to secondary display")
        }
        return restoredCount
    }

    /// 跨屏瞬移光标：当前在主屏则瞬移到副屏中央，在副屏则瞬移回主屏中央
    static func teleportCursorBetween(primaryBounds: CGRect, secondaryBounds: CGRect) {
        guard !primaryBounds.isEmpty, !secondaryBounds.isEmpty else { return }
        let curLoc = CGEvent(source: nil)?.location ?? .zero
        let target: CGPoint
        if primaryBounds.contains(curLoc) {
            target = CGPoint(x: secondaryBounds.midX, y: secondaryBounds.midY)
        } else {
            target = CGPoint(x: primaryBounds.midX, y: primaryBounds.midY)
        }
        MouseBarrierManager.shared.setTouchActive(false, gracePeriod: 0.45)
        CGWarpMouseCursorPosition(target)
    }
}

// MARK: - 2. 全局快捷键管理器 (Carbon RegisterEventHotKey，0 CPU 占用)

enum PadGlobalHotkeyAction: UInt32 {
    case moveWindowToPad = 1   // ⌃⌥→
    case moveWindowToMac = 2   // ⌃⌥←
    case togglePip = 3         // ⌃⌥P
    case teleportCursor = 4    // ⌃⌥M
}

final class GlobalHotkeyManager {
    static let shared = GlobalHotkeyManager()

    var onAction: ((PadGlobalHotkeyAction) -> Void)?
    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private(set) var isRegistered: Bool = false

    private static let signature: OSType = 0x50444252 // 'PDBR'

    private init() {}

    func setEnabled(_ enabled: Bool) {
        if enabled {
            registerAll()
        } else {
            unregisterAll()
        }
    }

    private func registerAll() {
        guard !isRegistered else { return }
        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let eventRef = eventRef, let userData = userData else { return OSStatus(eventNotHandledErr) }
                var hkID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard err == noErr, hkID.signature == GlobalHotkeyManager.signature,
                      let action = PadGlobalHotkeyAction(rawValue: hkID.id) else {
                    return OSStatus(eventNotHandledErr)
                }
                let mgr = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    mgr.onAction?(action)
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )
        guard status == noErr else { return }

        let mods = UInt32(controlKey | optionKey)
        let bindings: [(UInt32, PadGlobalHotkeyAction)] = [
            (UInt32(kVK_RightArrow), .moveWindowToPad),
            (UInt32(kVK_LeftArrow), .moveWindowToMac),
            (UInt32(kVK_ANSI_P), .togglePip),
            (UInt32(kVK_ANSI_M), .teleportCursor)
        ]

        for (keyCode, action) in bindings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: Self.signature, id: action.rawValue)
            if RegisterEventHotKey(keyCode, mods, hkID, GetApplicationEventTarget(), 0, &ref) == noErr, let r = ref {
                hotKeyRefs.append(r)
            }
        }
        isRegistered = !hotKeyRefs.isEmpty
    }

    private func unregisterAll() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        isRegistered = false
    }

    deinit {
        unregisterAll()
    }
}

// MARK: - 3. DP-IN 音频防抢占守护 (CoreAudio)

final class AudioOutputGuard {
    static let shared = AudioOutputGuard()

    private let queue = DispatchQueue(label: "com.user.PadDisplayBar.audioGuard", qos: .utility)
    private var isEnabled: Bool = false
    private var listenerInstalled: Bool = false
    private var lastPreferredDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var listenerBlock: AudioObjectPropertyListenerBlock?

    private init() {}

    /// 纯判断逻辑：判断音频输出设备是否为小米平板 DP-IN 通道（可单测）
    static func isDpInTabletAudioDevice(name: String, transportType: UInt32) -> Bool {
        let lower = name.lowercased()
        if lower.contains("mi display") || lower.contains("xiaomi") || lower.contains("mipad") {
            return true
        }
        if transportType == kAudioDeviceTransportTypeDisplayPort && lower.contains("mi ") {
            return true
        }
        return false
    }

    func setEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isEnabled = enabled
            if enabled {
                self.captureCurrentPreferredIfSafe()
                self.installListenerIfNeeded()
                self.enforcePreferredDeviceIfHijacked()
            } else {
                self.removeListenerIfNeeded()
            }
        }
    }

    private func getDefaultOutputDeviceID() -> AudioDeviceID {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: AudioObjectPropertyElement(0)
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        return status == noErr ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    private func setDefaultOutputDeviceID(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }
        var id = deviceID
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: AudioObjectPropertyElement(0)
        )
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, size, &id) == noErr
    }

    private func getDeviceName(_ deviceID: AudioDeviceID) -> String {
        var nameRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: AudioObjectPropertyElement(0)
        )
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &nameRef)
        if status == noErr, let cf = nameRef?.takeRetainedValue() {
            return cf as String
        }
        return ""
    }

    private func getDeviceTransportType(_ deviceID: AudioDeviceID) -> UInt32 {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: AudioObjectPropertyElement(0)
        )
        _ = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport)
        return transport
    }

    private func findBuiltInSpeakerDeviceID() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: AudioObjectPropertyElement(0)
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return AudioDeviceID(kAudioObjectUnknown) }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr else {
            return AudioDeviceID(kAudioObjectUnknown)
        }
        for dev in devices {
            if getDeviceTransportType(dev) == kAudioDeviceTransportTypeBuiltIn {
                // 确认该内置设备具备输出声道
                var outAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyStreams,
                    mScope: kAudioDevicePropertyScopeOutput,
                    mElement: AudioObjectPropertyElement(0)
                )
                var streamSize: UInt32 = 0
                if AudioObjectGetPropertyDataSize(dev, &outAddr, 0, nil, &streamSize) == noErr, streamSize > 0 {
                    return dev
                }
            }
        }
        return AudioDeviceID(kAudioObjectUnknown)
    }

    private func captureCurrentPreferredIfSafe() {
        let cur = getDefaultOutputDeviceID()
        guard cur != kAudioObjectUnknown else { return }
        let name = getDeviceName(cur)
        let transport = getDeviceTransportType(cur)
        if !Self.isDpInTabletAudioDevice(name: name, transportType: transport) {
            lastPreferredDeviceID = cur
        } else if lastPreferredDeviceID == kAudioObjectUnknown {
            lastPreferredDeviceID = findBuiltInSpeakerDeviceID()
        }
    }

    private func enforcePreferredDeviceIfHijacked() {
        guard isEnabled else { return }
        let cur = getDefaultOutputDeviceID()
        guard cur != kAudioObjectUnknown else { return }
        let name = getDeviceName(cur)
        let transport = getDeviceTransportType(cur)
        if Self.isDpInTabletAudioDevice(name: name, transportType: transport) {
            let restoreTarget = lastPreferredDeviceID != kAudioObjectUnknown ? lastPreferredDeviceID : findBuiltInSpeakerDeviceID()
            if restoreTarget != kAudioObjectUnknown && restoreTarget != cur {
                if setDefaultOutputDeviceID(restoreTarget) {
                    PadDisplayLog("[AudioGuard] prevented DP-IN audio hijack from '\(name)', restored '\(getDeviceName(restoreTarget))'")
                }
            }
        } else {
            lastPreferredDeviceID = cur
        }
    }

    private func installListenerIfNeeded() {
        guard !listenerInstalled else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: AudioObjectPropertyElement(0)
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.enforcePreferredDeviceIfHijacked()
        }
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block)
        if status == noErr {
            listenerBlock = block
            listenerInstalled = true
        }
    }

    private func removeListenerIfNeeded() {
        guard listenerInstalled, let block = listenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: AudioObjectPropertyElement(0)
        )
        _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block)
        listenerBlock = nil
        listenerInstalled = false
    }
}
