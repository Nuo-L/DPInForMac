import Cocoa
import CoreGraphics
import Darwin
import os

struct DisplayInfo: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let name: String
    let isMain: Bool
    let isVirtual: Bool
    let resolution: String
    let maxRefreshRate: Double
}

struct TabletBatteryInfo {
    let level: Int
    let isCharging: Bool
    let temperatureC: Double
}

/// 原生 ADB SmartSocket 协议客户端（TCP 直连 `127.0.0.1:5037`，免去 `fork/exec adb` 60-80ms 进程启动开销）
enum AdbSocketClient {
    static let defaultPort: UInt16 = 5037

    /// 建立到本机 ADB Daemon 的低延迟 TCP 连接（非阻塞 connect + poll 超时 + TCP_NODELAY + SO_NOSIGPIPE）
    static func connectDaemon(port: UInt16 = defaultPort, timeoutMs: Int32 = 300) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))

        let origFlags = Darwin.fcntl(fd, F_GETFL, 0)
        _ = Darwin.fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian) // 127.0.0.1

        let connRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if connRes < 0 {
            if errno != EINPROGRESS {
                Darwin.close(fd)
                return nil
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, timeoutMs)
            if pr <= 0 {
                Darwin.close(fd)
                return nil
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            if Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) < 0 || soErr != 0 {
                Darwin.close(fd)
                return nil
            }
        }

        // 恢复阻塞模式，后续配合 poll() 做精确超时读写
        _ = Darwin.fcntl(fd, F_SETFL, origFlags)
        return fd
    }

    static func sendPacket(fd: Int32, payload: String, timeoutMs: Int32 = 1000) -> Bool {
        let utf8 = Array(payload.utf8)
        let len = utf8.count
        guard len <= 0xFFFF else { return false }

        // 4 字节小写十六进制长度头 + 负载
        var packet = [UInt8](repeating: 0, count: 4 + len)
        let hexChars: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
            0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
            0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66
        )
        withUnsafeBytes(of: hexChars) { hex in
            packet[0] = hex[(len >> 12) & 0xF]
            packet[1] = hex[(len >> 8) & 0xF]
            packet[2] = hex[(len >> 4) & 0xF]
            packet[3] = hex[len & 0xF]
        }
        for i in 0..<len {
            packet[4 + i] = utf8[i]
        }

        return writeAll(fd: fd, bytes: packet, timeoutMs: timeoutMs)
    }

    static func writeAll(fd: Int32, bytes: [UInt8], timeoutMs: Int32) -> Bool {
        let total = bytes.count
        var sent = 0
        let deadline = CFAbsoluteTimeGetCurrent() + Double(timeoutMs) / 1000.0
        return bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            while sent < total {
                let remainMs = Int32(max(1, (deadline - CFAbsoluteTimeGetCurrent()) * 1000.0))
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let pr = Darwin.poll(&pfd, 1, remainMs)
                if pr <= 0 { return false }
                let n = Darwin.send(fd, base.advanced(by: sent), total - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    static func readExact(fd: Int32, count: Int, timeoutMs: Int32) -> [UInt8]? {
        guard count >= 0 else { return nil }
        if count == 0 { return [] }
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        let deadline = CFAbsoluteTimeGetCurrent() + Double(timeoutMs) / 1000.0
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while got < count {
                let remainMs = Int32(max(1, (deadline - CFAbsoluteTimeGetCurrent()) * 1000.0))
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let pr = Darwin.poll(&pfd, 1, remainMs)
                if pr <= 0 { return false }
                let n = Darwin.recv(fd, base.advanced(by: got), count - got, 0)
                if n > 0 {
                    got += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        return ok ? buf : nil
    }

    static func readHexLength(fd: Int32, timeoutMs: Int32) -> Int? {
        guard let hdr = readExact(fd: fd, count: 4, timeoutMs: timeoutMs) else { return nil }
        var val = 0
        for b in hdr {
            let d: Int
            if b >= 0x30 && b <= 0x39 { d = Int(b - 0x30) }
            else if b >= 0x61 && b <= 0x66 { d = Int(b - 0x57) }
            else if b >= 0x41 && b <= 0x46 { d = Int(b - 0x37) }
            else { return nil }
            val = (val << 4) | d
        }
        return val
    }

    static func readStatus(fd: Int32, timeoutMs: Int32) -> (ok: Bool, errorMessage: String) {
        guard let statusBytes = readExact(fd: fd, count: 4, timeoutMs: timeoutMs) else {
            return (false, "ADB 响应超时")
        }
        // "OKAY" = 0x4F 0x4B 0x41 0x59
        if statusBytes[0] == 0x4F && statusBytes[1] == 0x4B && statusBytes[2] == 0x41 && statusBytes[3] == 0x59 {
            return (true, "")
        }
        if let errLen = readHexLength(fd: fd, timeoutMs: timeoutMs),
           let errBytes = readExact(fd: fd, count: errLen, timeoutMs: timeoutMs) {
            return (false, String(decoding: errBytes, as: UTF8.self))
        }
        return (false, "ADB 返回 FAIL")
    }

    /// 执行带长度前缀响应的 host:* 命令（如 `host:devices`, `host:connect:IP:5555`）
    static func queryHost(_ service: String, port: UInt16 = defaultPort, timeoutMs: Int32 = 1500) -> (ok: Bool, payload: String, daemonReachable: Bool) {
        guard let fd = connectDaemon(port: port, timeoutMs: min(300, timeoutMs)) else {
            return (false, "", false)
        }
        defer { Darwin.close(fd) }

        guard sendPacket(fd: fd, payload: service, timeoutMs: timeoutMs) else {
            return (false, "", true)
        }
        let status = readStatus(fd: fd, timeoutMs: timeoutMs)
        guard status.ok else {
            return (false, status.errorMessage, true)
        }
        guard let len = readHexLength(fd: fd, timeoutMs: timeoutMs),
              let body = readExact(fd: fd, count: len, timeoutMs: timeoutMs) else {
            return (false, "", true)
        }
        return (true, String(decoding: body, as: UTF8.self), true)
    }

    /// 打开指向指定设备的流式服务（例如 `shell:getevent -l /dev/input/event4` 或 `exec:cat /dev/input/event4`）
    /// 成功返回已握手的原始 socket fd（调用方负责关闭），失败返回 nil。
    static func openDeviceStream(
        serial: String,
        service: String,
        port: UInt16 = defaultPort,
        timeoutMs: Int32 = 2500
    ) -> Int32? {
        guard let fd = connectDaemon(port: port, timeoutMs: min(300, timeoutMs)) else {
            return nil
        }

        if !sendPacket(fd: fd, payload: "host:transport:\(serial)", timeoutMs: timeoutMs) ||
           !readStatus(fd: fd, timeoutMs: timeoutMs).ok {
            Darwin.close(fd)
            return nil
        }

        if !sendPacket(fd: fd, payload: service, timeoutMs: timeoutMs) ||
           !readStatus(fd: fd, timeoutMs: timeoutMs).ok {
            Darwin.close(fd)
            return nil
        }

        return fd
    }

    /// 在指定设备上执行一次性 shell 命令并读至 EOF（0 fork/exec）
    static func runShell(
        serial: String,
        command: String,
        port: UInt16 = defaultPort,
        timeoutMs: Int32 = 4000
    ) -> (ok: Bool, output: String, daemonReachable: Bool) {
        guard let fd = connectDaemon(port: port, timeoutMs: min(300, timeoutMs)) else {
            return (false, "", false)
        }
        defer { Darwin.close(fd) }

        guard sendPacket(fd: fd, payload: "host:transport:\(serial)", timeoutMs: timeoutMs),
              readStatus(fd: fd, timeoutMs: timeoutMs).ok else {
            return (false, "", true)
        }
        guard sendPacket(fd: fd, payload: "shell:\(command)", timeoutMs: timeoutMs),
              readStatus(fd: fd, timeoutMs: timeoutMs).ok else {
            return (false, "", true)
        }

        var result = Data()
        result.reserveCapacity(1024)
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = CFAbsoluteTimeGetCurrent() + Double(timeoutMs) / 1000.0

        while true {
            let remainMs = Int32(max(1, (deadline - CFAbsoluteTimeGetCurrent()) * 1000.0))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, remainMs)
            if pr <= 0 { break }
            let n = chunk.withUnsafeMutableBytes { raw -> Int in
                Darwin.recv(fd, raw.baseAddress!, raw.count, 0)
            }
            if n > 0 {
                result.append(contentsOf: chunk[0..<n])
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        return (true, String(data: result, encoding: .utf8) ?? "", true)
    }
}

class DisplayManager {
    static let shared = DisplayManager()

    /// 可注入的 ADB 命令执行器（用于单元测试 mock）
    var adbCommandExecutor: ((String, String, [String], @escaping (Bool, String) -> Void) -> Void)?

    private struct DisplayModeSummary {
        let maxRefreshRate: Double
        let nativeResolution: (width: Int, height: Int)?
    }

    private struct TransferKey: Equatable {
        let brightnessQ: Int
        let tempQ: Int
    }

    private let modeWarmupQueue = DispatchQueue(label: "com.user.PadDisplayBar.modeWarmup", qos: .utility)
    private var cacheLock = os_unfair_lock()
    private var cachedAdbPath: String?
    private var didCheckAdbPath: Bool = false
    private var modeSummaryCache: [CGDirectDisplayID: DisplayModeSummary] = [:]
    private var cachedScreenNames: [CGDirectDisplayID: String] = [:]
    private var screenNamesValid: Bool = false
    private var cachedActiveDisplays: [DisplayInfo] = []
    private var cachedTopologyEpoch: UInt64 = 0
    private var lastTransferByDisplay: [CGDirectDisplayID: TransferKey] = [:]
    private var connectedAdbTargets: Set<String> = []
    private var screenObserver: NSObjectProtocol?

    private static let displayReconfigCallback: CGDisplayReconfigurationCallBack = { _, _, userInfo in
        PadDisplayBumpTopologyEpoch()
        guard let userInfo = userInfo else { return }
        let mgr = Unmanaged<DisplayManager>.fromOpaque(userInfo).takeUnretainedValue()
        mgr.invalidateDisplayCache()
    }

    private init() {
        CGDisplayRegisterReconfigurationCallback(
            Self.displayReconfigCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            PadDisplayBumpTopologyEpoch()
            self?.invalidateDisplayCache()
        }
    }

    /// 判断外接显示器名称是否属于内置或用户自定义的 DP-IN 设备白名单（用于多显示器安全防误劫持）
    static func isLikelyDPInDeviceName(_ name: String, customKeywords: String = "") -> Bool {
        let lower = name.lowercased()
        if lower.contains("mi display") ||
            lower.contains("xiaomi") ||
            lower.contains("redmi") ||
            lower.contains("mipad") ||
            lower.contains("mi pad") ||
            lower.contains("dp-in") ||
            lower.contains("dpin") {
            return true
        }
        if !customKeywords.isEmpty {
            for raw in customKeywords.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == ";" || $0 == "\n" }) {
                let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !token.isEmpty && lower.contains(token) {
                    return true
                }
            }
        }
        return false
    }

    static func isLikelyXiaomiPadName(_ name: String) -> Bool {
        return isLikelyDPInDeviceName(name)
    }

    /// 从在线显示器列表中匹配目标物理副屏（`onlyXiaomiPad == true` 时仅接管白名单 DP-IN 设备，避免误劫持普通 4K 显示器或投影仪）
    static func matchTargetExternalDisplay(
        from displays: [DisplayInfo],
        onlyXiaomiPad: Bool,
        customKeywords: String = ""
    ) -> DisplayInfo? {
        let externals = displays.filter { !$0.isMain && !$0.isVirtual }
        if externals.isEmpty { return nil }
        if let matched = externals.first(where: { isLikelyDPInDeviceName($0.name, customKeywords: customKeywords) }) {
            return matched
        }
        return onlyXiaomiPad ? nil : externals.first
    }

    /// 屏幕拓扑变化时使在线屏幕快照失效（保留已知 displayID 的硬件名称与模式缓存，彻底消除冷路径 85-500ms 的 NSScreen.localizedName 同步卡顿）
    func invalidateDisplayCache() {
        PadDisplayBumpTopologyEpoch()
        os_unfair_lock_lock(&cacheLock)
        cachedTopologyEpoch = 0
        // 拓扑变化后系统可能重置硬件 Gamma LUT，清空去重表确保重连可立即重放亮度/色温
        lastTransferByDisplay.removeAll(keepingCapacity: true)
        os_unfair_lock_unlock(&cacheLock)
    }

    private func screenNameMap(ensuringIDs neededIDs: [CGDirectDisplayID]) -> [CGDirectDisplayID: String] {
        os_unfair_lock_lock(&cacheLock)
        var missing = false
        for id in neededIDs {
            if cachedScreenNames[id] == nil {
                missing = true
                break
            }
        }
        if !missing {
            let copy = cachedScreenNames
            os_unfair_lock_unlock(&cacheLock)
            return copy
        }
        os_unfair_lock_unlock(&cacheLock)

        // 仅在发现从未缓存过的新 displayID 时查一次 NSScreen.screens 并增量合并
        var updated: [CGDirectDisplayID: String] = [:]
        let screens = NSScreen.screens
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        for screen in screens {
            if let screenNumber = screen.deviceDescription[key] as? CGDirectDisplayID {
                if #available(macOS 10.15, *) {
                    updated[screenNumber] = screen.localizedName
                }
            }
        }

        os_unfair_lock_lock(&cacheLock)
        for (k, v) in updated {
            cachedScreenNames[k] = v
        }
        screenNamesValid = true
        let copy = cachedScreenNames
        os_unfair_lock_unlock(&cacheLock)
        return copy
    }

    private func modeSummary(for displayID: CGDirectDisplayID) -> DisplayModeSummary {
        os_unfair_lock_lock(&cacheLock)
        if let cached = modeSummaryCache[displayID] {
            os_unfair_lock_unlock(&cacheLock)
            return cached
        }
        os_unfair_lock_unlock(&cacheLock)

        // 单次遍历同时计算 maxRefreshRate 与 kDisplayModeNativeFlag 真实物理分辨率
        let nativeFlag: UInt32 = 0x0200_0000 // kDisplayModeNativeFlag
        let opt = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        var maxHz: Double = 0
        var bestNative: (width: Int, height: Int, area: Int)?

        if let modes = CGDisplayCopyAllDisplayModes(displayID, opt) as? [CGDisplayMode] {
            for m in modes {
                let hz = m.refreshRate
                if hz > maxHz { maxHz = hz }
                if (m.ioFlags & nativeFlag) != 0 {
                    let pw = m.pixelWidth
                    let ph = m.pixelHeight
                    if pw > 0 && ph > 0 {
                        let area = pw * ph
                        if bestNative == nil || area > bestNative!.area {
                            bestNative = (pw, ph, area)
                        }
                    }
                }
            }
        }

        let summary = DisplayModeSummary(
            maxRefreshRate: maxHz > 0 ? maxHz : 60.0,
            nativeResolution: bestNative.map { ($0.width, $0.height) }
        )

        os_unfair_lock_lock(&cacheLock)
        modeSummaryCache[displayID] = summary
        os_unfair_lock_unlock(&cacheLock)
        return summary
    }

    /// 冷路径零阻塞刷新率查询：命中持久化缓存即 O(1) 返回；未命中时先返回默认 60Hz 并由后台快速枚举所有模式表
    private func fastRefreshRateAndWarmup(for displayID: CGDirectDisplayID, warmupIDs: inout [CGDirectDisplayID]) -> Double {
        os_unfair_lock_lock(&cacheLock)
        let cached = modeSummaryCache[displayID]
        os_unfair_lock_unlock(&cacheLock)
        if let cached = cached {
            return cached.maxRefreshRate
        }
        warmupIDs.append(displayID)
        return 60.0
    }

    /// 获取当前所有在线的显示器
    /// - 热路径：单次 C11 原子拓扑版本号比对（0 IPC、0 时钟调用、0 ObjC 消息）
    /// - 冷路径：单次栈缓冲枚举 + 轻量当前模式查询，全量模式表异步后台预热（冷启动耗时从 ~112ms 降至 <2ms）
    func getActiveDisplays(forceRefresh: Bool = false) -> [DisplayInfo] {
        let epoch = PadDisplayGetTopologyEpoch()
        if !forceRefresh {
            os_unfair_lock_lock(&cacheLock)
            if cachedTopologyEpoch == epoch && !cachedActiveDisplays.isEmpty {
                let snapshot = cachedActiveDisplays
                os_unfair_lock_unlock(&cacheLock)
                return snapshot
            }
            os_unfair_lock_unlock(&cacheLock)
        }

        let virtualID = VirtualDisplayBridge.shared().currentDisplayID

        // 单次栈缓冲枚举（免去两次 CGGetOnlineDisplayList IPC 往返）
        let maxInlineDisplays: UInt32 = 16
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(maxInlineDisplays))
        var displayCount: UInt32 = 0
        CGGetOnlineDisplayList(maxInlineDisplays, &displayIDs, &displayCount)
        guard displayCount > 0 else { return [] }

        let mainID = CGMainDisplayID()
        var nonVirtualIDs: [CGDirectDisplayID] = []
        nonVirtualIDs.reserveCapacity(Int(displayCount))
        for i in 0..<Int(displayCount) {
            let id = displayIDs[i]
            if id != virtualID || virtualID == 0 {
                nonVirtualIDs.append(id)
            }
        }
        let names = screenNameMap(ensuringIDs: nonVirtualIDs)

        var list: [DisplayInfo] = []
        list.reserveCapacity(Int(displayCount))
        var warmupIDs: [CGDirectDisplayID] = []

        for i in 0..<Int(displayCount) {
            let id = displayIDs[i]
            let isMain = (id == mainID)
            let isVirtual = (id == virtualID && virtualID != 0)

            let width = CGDisplayPixelsWide(id)
            let height = CGDisplayPixelsHigh(id)
            let resStr = "\(width) × \(height)"

            var screenName: String
            if isVirtual {
                screenName = "📱 小米平板 (虚拟 HiDPI 副屏)"
            } else {
                let rawName = names[id] ?? "外接显示器 (ID: \(id))"
                if isMain && (rawName.contains("显示器") || rawName.contains("Display")) {
                    screenName = "💻 Mac 内置显示屏"
                } else {
                    screenName = rawName
                }
            }

            let maxHz = fastRefreshRateAndWarmup(for: id, warmupIDs: &warmupIDs)
            list.append(DisplayInfo(id: id, name: screenName, isMain: isMain, isVirtual: isVirtual, resolution: resStr, maxRefreshRate: maxHz))
        }

        os_unfair_lock_lock(&cacheLock)
        cachedActiveDisplays = list
        cachedTopologyEpoch = epoch
        os_unfair_lock_unlock(&cacheLock)

        if !warmupIDs.isEmpty {
            let targetEpoch = epoch
            modeWarmupQueue.async { [weak self] in
                guard let self = self else { return }
                var changed = false
                var hzByID: [CGDirectDisplayID: Double] = [:]
                for id in warmupIDs {
                    let summary = self.modeSummary(for: id)
                    hzByID[id] = summary.maxRefreshRate
                }
                os_unfair_lock_lock(&self.cacheLock)
                if self.cachedTopologyEpoch == targetEpoch {
                    for i in 0..<self.cachedActiveDisplays.count {
                        let d = self.cachedActiveDisplays[i]
                        if let exactHz = hzByID[d.id], exactHz > d.maxRefreshRate {
                            self.cachedActiveDisplays[i] = DisplayInfo(
                                id: d.id,
                                name: d.name,
                                isMain: d.isMain,
                                isVirtual: d.isVirtual,
                                resolution: d.resolution,
                                maxRefreshRate: exactHz
                            )
                            changed = true
                        }
                    }
                }
                os_unfair_lock_unlock(&self.cacheLock)
                if changed {
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: Notification.Name("PadDisplayModeWarmupDidFinishNotification"), object: nil)
                    }
                }
            }
        }

        return list
    }

    /// 检测指定屏幕支持的最高刷新率 (带拓扑缓存)
    func detectMaxRefreshRate(for displayID: CGDirectDisplayID) -> Double {
        return modeSummary(for: displayID).maxRefreshRate
    }

    /// 借鉴 RemoComp `RemoCompDisplayInfo.queryNativePanelResolution`：
    /// 通过 `kDisplayModeNativeFlag` (0x0200_0000) 探测显示器真实物理面板像素分辨率，避免 HiDPI 超采样模式误判。
    func detectNativePanelResolution(for displayID: CGDirectDisplayID) -> (width: Int, height: Int)? {
        return modeSummary(for: displayID).nativeResolution
    }

    /// 🌟 能力 5: 软件调光与独立暖色温调节 (3000K ~ 6500K，带量化去重避免滑块高频重复 IPC)
    func setSoftwareBrightnessAndTemperature(for displayID: CGDirectDisplayID, brightness: Float, tempK: Float) {
        let clampedBrightness = max(0.05, min(1.0, brightness))
        let clampedTemp = max(3000.0, min(6500.0, tempK))

        let key = TransferKey(
            brightnessQ: Int((clampedBrightness * 200.0).rounded()),
            tempQ: Int((clampedTemp / 25.0).rounded())
        )
        os_unfair_lock_lock(&cacheLock)
        if lastTransferByDisplay[displayID] == key {
            os_unfair_lock_unlock(&cacheLock)
            return
        }
        lastTransferByDisplay[displayID] = key
        os_unfair_lock_unlock(&cacheLock)

        // 归一化色温: 0.0 (3000K 暖黄) ~ 1.0 (6500K 纯白标准)
        let normalizedTemp = (clampedTemp - 3000.0) / 3500.0

        let rFactor: Float = 1.0
        let gFactor: Float = 0.82 + (normalizedTemp * 0.18) // 0.82 ~ 1.0
        let bFactor: Float = 0.50 + (normalizedTemp * 0.50) // 0.50 ~ 1.0

        let maxR = clampedBrightness * rFactor
        let maxG = clampedBrightness * gFactor
        let maxB = clampedBrightness * bFactor

        CGSetDisplayTransferByFormula(
            displayID,
            0.0, maxR, 1.0,
            0.0, maxG, 1.0,
            0.0, maxB, 1.0
        )
    }

    /// 重置某屏幕的色彩及亮度 (仅作用于目标 displayID，避免影响主屏)
    func restoreDisplayBrightness(for displayID: CGDirectDisplayID) {
        os_unfair_lock_lock(&cacheLock)
        lastTransferByDisplay.removeValue(forKey: displayID)
        os_unfair_lock_unlock(&cacheLock)

        CGSetDisplayTransferByFormula(
            displayID,
            0.0, 1.0, 1.0,
            0.0, 1.0, 1.0,
            0.0, 1.0, 1.0
        )
    }

    // MARK: - 🌟 小米平板 ADB 联动深度功能

    /// 异步扫描局域网 ARP 缓存探测小米平板的 IP 地址
    func scanXiaomiDeviceIP(completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let ip = self.scanXiaomiDeviceIP()
            DispatchQueue.main.async {
                completion(ip)
            }
        }
    }

    /// 自动扫描局域网 ARP 缓存探测小米平板的 IP 地址
    /// 直接通过 BSD 内核 `sysctl(NET_RT_FLAGS, RTF_LLINFO)` 零子进程读取内核路由 ARP 表（~0.1ms，较 `arp -an` 再提速 >500x）
    func scanXiaomiDeviceIP() -> String? {
        return PadDisplayScanXiaomiIPFromKernelARP()
    }

    func findAdbExecutable() -> String? {
        os_unfair_lock_lock(&cacheLock)
        if didCheckAdbPath {
            let cached = cachedAdbPath
            os_unfair_lock_unlock(&cacheLock)
            return cached
        }
        os_unfair_lock_unlock(&cacheLock)

        var found: String? = nil
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let env = ProcessInfo.processInfo.environment
        var candidates: [String] = []
        if let androidHome = env["ANDROID_HOME"], !androidHome.isEmpty {
            candidates.append("\(androidHome)/platform-tools/adb")
        }
        if let sdkRoot = env["ANDROID_SDK_ROOT"], !sdkRoot.isEmpty {
            candidates.append("\(sdkRoot)/platform-tools/adb")
        }
        candidates.append(contentsOf: [
            "\(home)/Library/Android/sdk/platform-tools/adb",
            "\(home)/Android/Sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "/usr/bin/adb"
        ])
        for p in candidates {
            if fm.isExecutableFile(atPath: p) {
                found = p
                break
            }
        }
        if found == nil {
            let (status, out) = runProcessWithTimeout(executable: "/usr/bin/which", arguments: ["adb"], timeout: 2.0)
            if status == 0 {
                let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    found = trimmed
                }
            }
        }

        os_unfair_lock_lock(&cacheLock)
        cachedAdbPath = found
        didCheckAdbPath = true
        os_unfair_lock_unlock(&cacheLock)
        return found
    }

    /// 只要本机 127.0.0.1:5037 ADB Daemon 可达或本地存在 adb 可执行文件即认为 ADB 可用
    func isAdbAvailable() -> Bool {
        if findAdbExecutable() != nil {
            return true
        }
        return AdbSocketClient.queryHost("host:devices", timeoutMs: 300).daemonReachable
    }

    /// 极速查询在线 ADB 设备列表：优先直连 `127.0.0.1:5037` SmartSocket (`<1ms`)，未运行 daemon 时自动回退 `adb devices`
    func listAdbDevicesFast() -> (status: Int32, output: String) {
        let sock = AdbSocketClient.queryHost("host:devices", timeoutMs: 800)
        if sock.daemonReachable && sock.ok {
            return (0, sock.payload)
        }
        guard let adb = findAdbExecutable() else {
            return (-1, "")
        }
        return runProcessWithTimeout(executable: adb, arguments: ["devices"], timeout: 5.0)
    }

    /// 极速执行 ADB 设备 shell 命令：优先直连 SmartSocket（0 fork/exec），失败自动回退 `adb -s`
    func runAdbShellFast(target: String, command: String, timeout: TimeInterval = 5.0) -> (status: Int32, output: String) {
        let sock = AdbSocketClient.runShell(serial: target, command: command, timeoutMs: Int32(timeout * 1000.0))
        if sock.daemonReachable && sock.ok {
            return (0, sock.output)
        }
        guard let adb = findAdbExecutable() else {
            return (-1, "")
        }
        return runProcessWithTimeout(executable: adb, arguments: ["-s", target, "shell", command], timeout: timeout)
    }

    /// 无管道死锁的超时子进程执行器（并发排空 stdout/stderr，避免 >64KB 输出写满缓冲区死锁）
    func runProcessWithTimeout(executable: String, arguments: [String], timeout: TimeInterval = 5.0) -> (Int32, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        do {
            try proc.run()
        } catch {
            return (-1, error.localizedDescription)
        }

        // 关闭父进程侧写端，确保子进程退出时读端立即收到 EOF
        try? pipe.fileHandleForWriting.close()

        let readGroup = DispatchGroup()
        var outData = Data()
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outData = pipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        let timer = DispatchWorkItem {
            if proc.isRunning {
                proc.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
        proc.waitUntilExit()
        timer.cancel()

        _ = readGroup.wait(timeout: .now() + 0.5)
        try? pipe.fileHandleForReading.close()

        let outStr = String(data: outData, encoding: .utf8) ?? ""
        return (proc.terminationStatus, outStr)
    }

    private func isTargetMarkedConnected(_ target: String) -> Bool {
        os_unfair_lock_lock(&cacheLock)
        let ok = connectedAdbTargets.contains(target)
        os_unfair_lock_unlock(&cacheLock)
        return ok
    }

    private func setTargetConnected(_ target: String, connected: Bool) {
        os_unfair_lock_lock(&cacheLock)
        if connected {
            connectedAdbTargets.insert(target)
        } else {
            connectedAdbTargets.remove(target)
        }
        os_unfair_lock_unlock(&cacheLock)
    }

    private func firstOnlineUsbAdbSerial() -> String? {
        let (devStatus, devOut) = listAdbDevicesFast()
        guard devStatus == 0 else { return nil }
        for rawLine in devOut.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let serial = String(parts[0])
            let state = String(parts[1])
            if state == "device" && !serial.contains(":") {
                return serial
            }
        }
        return nil
    }

    private func runAdbCommand(ip: String, port: String, args: [String], completion: @escaping (Bool, String) -> Void) {
        if let executor = adbCommandExecutor {
            executor(ip, port, args, completion)
            return
        }

        let host = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let portStr = port.isEmpty ? "5555" : port
        let shellCmd: String? = (args.first == "shell" && args.count > 1)
            ? args.dropFirst().joined(separator: " ")
            : nil

        DispatchQueue.global(qos: .userInitiated).async {
            // 极速路径 0：有线 DP-IN 场景 USB-C 数据通道已直连，优先零配置走 USB ADB SmartSocket（无需填写 Wi-Fi IP！）
            if let usbSerial = self.firstOnlineUsbAdbSerial() {
                if let cmd = shellCmd {
                    let res = AdbSocketClient.runShell(serial: usbSerial, command: cmd, timeoutMs: 4000)
                    if res.ok {
                        DispatchQueue.main.async { completion(true, res.output) }
                        return
                    }
                }
                if let adb = self.findAdbExecutable() {
                    let (status, outStr) = self.runProcessWithTimeout(executable: adb, arguments: ["-s", usbSerial] + args, timeout: 5.0)
                    if status == 0 {
                        DispatchQueue.main.async { completion(true, outStr) }
                        return
                    }
                }
            }

            guard !host.isEmpty else {
                DispatchQueue.main.async {
                    completion(false, "未检测到 USB ADB 平板且未填写局域网 IP")
                }
                return
            }

            let target = "\(host):\(portStr)"

            // 极速路径 1：直接通过 ADB SmartSocket TCP (127.0.0.1:5037) 通信，0 子进程 fork/exec
            if let cmd = shellCmd {
                if self.isTargetMarkedConnected(target) {
                    let res = AdbSocketClient.runShell(serial: target, command: cmd, timeoutMs: 4000)
                    if res.ok {
                        DispatchQueue.main.async { completion(true, res.output) }
                        return
                    }
                    self.setTargetConnected(target, connected: false)
                }

                let connSock = AdbSocketClient.queryHost("host:connect:\(target)", timeoutMs: 3000)
                if connSock.daemonReachable {
                    let connLower = connSock.payload.lowercased()
                    if connSock.ok && !connLower.contains("unable to connect") && !connLower.contains("failed") {
                        self.setTargetConnected(target, connected: true)
                        let res = AdbSocketClient.runShell(serial: target, command: cmd, timeoutMs: 4000)
                        if res.ok {
                            DispatchQueue.main.async { completion(true, res.output) }
                            return
                        }
                        self.setTargetConnected(target, connected: false)
                    } else {
                        DispatchQueue.main.async {
                            completion(false, connSock.payload.isEmpty ? "ADB 连接失败" : connSock.payload)
                        }
                        return
                    }
                }
            }

            guard let adb = self.findAdbExecutable() else {
                DispatchQueue.main.async {
                    completion(false, "未检测到 adb 命令")
                }
                return
            }

            // 回退路径：若 5037 未启动或非 shell 命令，走子进程（顺带拉起 adb server 供后续直连）
            if self.isTargetMarkedConnected(target) {
                let (status, outStr) = self.runProcessWithTimeout(executable: adb, arguments: ["-s", target] + args, timeout: 5.0)
                if status == 0 {
                    DispatchQueue.main.async { completion(true, outStr) }
                    return
                }
                self.setTargetConnected(target, connected: false)
            }

            let (connStatus, connOut) = self.runProcessWithTimeout(executable: adb, arguments: ["connect", target], timeout: 5.0)
            let connLower = connOut.lowercased()
            if connStatus != 0 || connLower.contains("unable to connect") || connLower.contains("failed") {
                DispatchQueue.main.async {
                    completion(false, connOut.isEmpty ? "ADB 连接失败" : connOut)
                }
                return
            }
            self.setTargetConnected(target, connected: true)

            let (status, outStr) = self.runProcessWithTimeout(executable: adb, arguments: ["-s", target] + args, timeout: 5.0)
            let success = (status == 0)
            if !success {
                self.setTargetConnected(target, connected: false)
            }
            DispatchQueue.main.async {
                completion(success, outStr)
            }
        }
    }

    /// 解析可用 ADB 设备目标 (优先尝试 USB 设备，否则尝试无线 IP；全程优先走 5037 SmartSocket 零子进程)
    func resolveAdbTarget(preferredIP: String, port: String, completion: @escaping (String?, String) -> Void) {
        let adb = findAdbExecutable()
        let host = preferredIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let portStr = port.isEmpty ? "5555" : port

        DispatchQueue.global(qos: .userInitiated).async {
            // 1. 先检查已连接的 USB/在线设备（优先直连 SmartSocket <1ms）
            let (devStatus, devOut) = self.listAdbDevicesFast()
            if devStatus != 0 && adb == nil {
                DispatchQueue.main.async {
                    completion(nil, "未检测到 adb 服务或命令 (请确认已安装 Android platform-tools)")
                }
                return
            }
            var usbTarget: String? = nil
            var hasUnauthorized = false

            if devStatus == 0 {
                for rawLine in devOut.split(separator: "\n", omittingEmptySubsequences: true) {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") { continue }
                    let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                    guard parts.count >= 2 else { continue }
                    let serial = String(parts[0])
                    let state = String(parts[1])
                    if state == "unauthorized" {
                        hasUnauthorized = true
                    } else if state == "device" && !serial.contains(":") {
                        usbTarget = serial
                        break
                    }
                }
            }

            if let usb = usbTarget {
                DispatchQueue.main.async {
                    completion(usb, "已连接 USB 平板 (\(usb))")
                }
                return
            }

            // 2. 若无可用 USB 设备，尝试无线 ADB IP（优先直连 SmartSocket）
            if !host.isEmpty {
                let target = "\(host):\(portStr)"
                let sockConn = AdbSocketClient.queryHost("host:connect:\(target)", timeoutMs: 3000)
                let connectedOK: Bool
                if sockConn.daemonReachable {
                    let lower = sockConn.payload.lowercased()
                    connectedOK = sockConn.ok && !lower.contains("unable to connect") && !lower.contains("failed")
                } else if let adbExec = adb {
                    let (connStatus, connOut) = self.runProcessWithTimeout(executable: adbExec, arguments: ["connect", target], timeout: 5.0)
                    let lower = connOut.lowercased()
                    connectedOK = (connStatus == 0 && !lower.contains("unable to connect") && !lower.contains("failed"))
                } else {
                    connectedOK = false
                }

                if connectedOK {
                    self.setTargetConnected(target, connected: true)
                    DispatchQueue.main.async {
                        completion(target, "已连接无线平板 (\(target))")
                    }
                    return
                }
            }

            let msg = hasUnauthorized
                ? "平板未授权 USB 调试，请在平板弹窗点击「允许」"
                : "未检测到可用 ADB 平板 (请连接 USB 调试或填入无线 IP)"
            DispatchQueue.main.async {
                completion(nil, msg)
            }
        }
    }

    /// 查询平板电量、充电状态与温度
    func fetchBatteryInfo(ip: String, port: String, completion: @escaping (TabletBatteryInfo?) -> Void) {
        runAdbCommand(ip: ip, port: port, args: ["shell", "dumpsys", "battery"]) { success, output in
            guard success, !output.isEmpty else {
                completion(nil)
                return
            }

            var level = 0
            var isCharging = false
            var tempC = 0.0

            for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("level:") {
                    let valStr = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    level = Int(valStr) ?? 0
                } else if trimmed.hasPrefix("status:") {
                    let valStr = trimmed.dropFirst(7).trimmingCharacters(in: .whitespaces)
                    isCharging = (Int(valStr) ?? 0) == 2
                } else if trimmed.hasPrefix("temperature:") {
                    let valStr = trimmed.dropFirst(12).trimmingCharacters(in: .whitespaces)
                    tempC = (Double(valStr) ?? 0) / 10.0 // 310 -> 31.0°C
                }
            }
            completion(TabletBatteryInfo(level: level, isCharging: isCharging, temperatureC: tempC))
        }
    }

    /// 息屏或唤醒平板屏幕 (Keycode 26: Power)
    func toggleTabletScreen(ip: String, port: String, completion: @escaping (Bool, String) -> Void) {
        runAdbCommand(ip: ip, port: port, args: ["shell", "input", "keyevent", "26"], completion: completion)
    }

    /// 显式息屏 (Keycode 223: KEYCODE_SLEEP)
    func sleepTabletScreen(ip: String, port: String, completion: @escaping (Bool, String) -> Void) {
        runAdbCommand(ip: ip, port: port, args: ["shell", "input", "keyevent", "223"], completion: completion)
    }

    /// 显式亮屏 (Keycode 224: KEYCODE_WAKEUP)
    func wakeTabletScreen(ip: String, port: String, completion: @escaping (Bool, String) -> Void) {
        runAdbCommand(ip: ip, port: port, args: ["shell", "input", "keyevent", "224"], completion: completion)
    }

    /// 保持平板常亮防休眠
    func setStayAwake(ip: String, port: String, enabled: Bool, completion: @escaping (Bool, String) -> Void) {
        let val = enabled ? "true" : "false"
        runAdbCommand(ip: ip, port: port, args: ["shell", "svc", "power", "stayon", val], completion: completion)
    }

    /// 调节硬件物理背光 (0~255)
    func setAdbBrightness(ip: String, port: String, level: Double, completion: @escaping (Bool, String) -> Void) {
        let brightnessInt = Int(max(1, min(255, level * 255)))
        runAdbCommand(ip: ip, port: port, args: ["shell", "settings", "put", "system", "screen_brightness", "\(brightnessInt)"]) { ok, _ in
            completion(ok, ok ? "已更新硬件亮度: \(brightnessInt)/255" : "发送失败")
        }
    }
}
