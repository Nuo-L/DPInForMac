import Foundation
import CoreGraphics
import Darwin

/// 借鉴 RemoComp `display_watchdog.rs` 的跨进程崩溃恢复守护器：
/// 使用 macOS `kqueue` (`EVFILT_PROC` + `NOTE_EXIT`) 零 CPU 监听主进程退出；
/// 仅当主进程异常崩溃（哨兵文件未被正常清理）时，自动恢复鼠标隔离、屏幕色温并清理孤儿 `remocomp-host` 子进程。
final class PadDisplayWatchdog {
    static let shared = PadDisplayWatchdog()

    private struct SentinelPayload: Codable {
        let parentPID: Int32
        var remocompHostPID: Int32?
    }

    private var childProcess: Process?
    private var remocompHostPID: Int32?

    static var sentinelURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport
            .appendingPathComponent("PadDisplayBar", isDirectory: true)
            .appendingPathComponent("watchdog.active.json")
    }

    /// 主进程启动时调用：写入哨兵文件并拉起独立 `--watchdog-pid` 守护子进程
    func startWatchingParent() {
        stopWatchingCleanly()

        let parentPID = ProcessInfo.processInfo.processIdentifier
        writeSentinel(SentinelPayload(parentPID: parentPID, remocompHostPID: remocompHostPID))

        guard let execURL = Bundle.main.executableURL else { return }
        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = ["--watchdog-pid", "\(parentPID)"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            childProcess = proc
            PadDisplayLog("[Watchdog] kqueue 崩溃恢复守护已启动 (parent=\(parentPID), watchdog=\(proc.processIdentifier))")
        } catch {
            PadDisplayLog("[Watchdog] 启动守护进程失败: \(error.localizedDescription)")
        }
    }

    /// 记录当前托管的 `remocomp-host` 子进程 PID，以便主进程崩溃时连带清理
    func setTrackedRemoCompPID(_ pid: Int32?) {
        remocompHostPID = pid
        if FileManager.default.fileExists(atPath: Self.sentinelURL.path) {
            writeSentinel(SentinelPayload(parentPID: ProcessInfo.processInfo.processIdentifier, remocompHostPID: pid))
        }
    }

    /// 正常退出时调用：删除哨兵文件并终止守护子进程
    func stopWatchingCleanly() {
        try? FileManager.default.removeItem(at: Self.sentinelURL)
        if let proc = childProcess, proc.isRunning {
            proc.terminate()
        }
        childProcess = nil
    }

    private func writeSentinel(_ payload: SentinelPayload) {
        let url = Self.sentinelURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 守护子进程入口（在 `main.swift` 中于 `NSApplication` 启动前执行）
    static func runWatchdogMode(parentPID: Int32) -> Never {
        waitForParentExitViaKqueue(pid: parentPID)

        let url = sentinelURL
        if FileManager.default.fileExists(atPath: url.path) {
            // 哨兵仍存在，说明主进程异常崩溃而非正常退出
            if let data = try? Data(contentsOf: url),
               let payload = try? JSONDecoder().decode(SentinelPayload.self, from: data),
               let childPID = payload.remocompHostPID, childPID > 0 {
                kill(childPID, SIGTERM)
            }
            CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
            CGDisplayRestoreColorSyncSettings()
            try? FileManager.default.removeItem(at: url)
            PadDisplayLog("[Watchdog] 检测到主进程(\(parentPID))异常退出，已自动恢复鼠标隔离与显示色彩并清理残留子进程")
        }
        exit(0)
    }

    private static func waitForParentExitViaKqueue(pid: Int32) {
        let kq = kqueue()
        guard kq >= 0 else {
            while kill(pid, 0) == 0 {
                usleep(250_000)
            }
            return
        }
        defer { close(kq) }

        var kev = kevent(
            ident: UInt(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        let reg = kevent(kq, &kev, 1, nil, 0, nil)
        if reg < 0 {
            // 若父进程在注册前已退出 (ESRCH)，立即返回执行恢复
            return
        }

        var outEvent = kevent()
        _ = kevent(kq, nil, 0, &outEvent, 1, nil)
    }
}

/// 解析 `remocomp-host` 标准输出得到的状态事件（纯逻辑，可单元测试）
enum RemoCompOutputEvent: Equatable {
    case pairingCode(String)
    case listening(signalingAddr: String, udpPort: Int)
    case stats(activeSessions: Int, videoFrames: UInt64)
}

/// 无线副屏管理器：通过运行时引用 `RemoComp` 的 `remocomp-host` 可执行文件，
/// 将 `PadDisplayBar` 创建的独立 `CGVirtualDisplay` 直接通过 WebRTC/VideoToolbox 无线推流给平板端 `RemoComp` App。
final class RemoCompWirelessManager {
    static let shared = RemoCompWirelessManager()

    private let ioQueue = DispatchQueue(label: "com.user.PadDisplayBar.remocompHost", qos: .utility)
    private var hostProcess: Process?
    private var outputPipe: Pipe?
    private var rawBuffer: Data = Data()
    private var isStopping: Bool = false

    private(set) var isRunning: Bool = false
    private(set) var lastPairingCode: String = ""
    private(set) var lastSignalingAddr: String = ""

    var onStatusUpdate: ((_ running: Bool, _ pairingCode: String, _ statusText: String) -> Void)?

    /// 按优先级查找本机 `remocomp-host`（保证 `RemoComp` 编译更新后无需改动 `PadDisplayBar` 即可生效）
    static func findHostExecutable(
        customPath: String = "",
        extraSearchPaths: [String] = [],
        fileManager: FileManager = .default
    ) -> String? {
        let home = fileManager.homeDirectoryForCurrentUser.path
        var candidates: [String] = []
        let trimmedCustom = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCustom.isEmpty {
            candidates.append(trimmedCustom)
        }
        candidates.append(contentsOf: extraSearchPaths)
        candidates.append(contentsOf: [
            "/usr/local/bin/remocomp-host",
            "/opt/homebrew/bin/remocomp-host",
            "\(home)/Applications/remocomp-host",
            "\(home)/Workspace/RemoComp/target/release/remocomp-host",
            "\(home)/Workspace/RemoComp/target/debug/remocomp-host"
        ])

        for path in candidates where !path.isEmpty {
            if fileManager.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    static func buildLaunchArguments(
        displayID: CGDirectDisplayID,
        width: Int,
        height: Int,
        fps: Double,
        autoApproveSAS: Bool = true
    ) -> [String] {
        var args = [
            "--allow-lan",
            "--short-code",
            "--no-audio",
            "--name", "PadDisplayBar-Mac",
            "--display-id", "\(displayID)",
            "--width", "\(max(360, width))",
            "--height", "\(max(360, height))",
            "--fps", "\(max(15, min(120, Int(fps.rounded()))))"
        ]
        if autoApproveSAS {
            args.append("--auto-approve-sas")
        }
        return args
    }

    /// 零正则纯 C `-O3` 解析 `remocomp-host` 输出（零中间分配）
    static func parseOutputLine(_ rawLine: String) -> RemoCompOutputEvent? {
        var line = rawLine
        return line.withUTF8 { buf in
            guard let base = buf.baseAddress else { return nil }
            var span = PadRemoCompEventSpan()
            guard PadRemoCompParseLineUTF8C(base, buf.count, &span) else { return nil }
            return Self.materializeSpan(span, in: base)
        }
    }

    static func parseOutputUTF8Line(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> RemoCompOutputEvent? {
        guard let base = buf.baseAddress, end > start else { return nil }
        var span = PadRemoCompEventSpan()
        guard PadRemoCompParseLineUTF8C(base.advanced(by: start), end &- start, &span) else { return nil }
        return Self.materializeSpan(span, in: base.advanced(by: start))
    }

    /// 零拷贝纯 C 批处理接口（仅在需要展示给 UI 的事件上按需物化 String）
    static func parseOutputUTF8ChunkSpans(
        _ base: UnsafePointer<UInt8>,
        count: Int,
        into spans: UnsafeMutableBufferPointer<PadRemoCompEventSpan>
    ) -> (consumed: Int, eventCount: Int) {
        var outCount: Int = 0
        let consumed = Int(PadRemoCompParseChunkUTF8C(base, count, spans.baseAddress!, spans.count, &outCount))
        return (consumed, outCount)
    }

    static func parseOutputUTF8Chunk(
        _ base: UnsafePointer<UInt8>,
        count: Int,
        into events: inout [RemoCompOutputEvent]
    ) -> Int {
        return withUnsafeTemporaryAllocation(of: PadRemoCompEventSpan.self, capacity: 32) { buf in
            var outCount: Int = 0
            let consumed = Int(PadRemoCompParseChunkUTF8C(base, count, buf.baseAddress!, buf.count, &outCount))
            for i in 0..<outCount {
                if let ev = materializeSpan(buf[i], in: base) {
                    events.append(ev)
                }
            }
            return consumed
        }
    }

    @inline(__always)
    private static func materializeSpan(_ span: PadRemoCompEventSpan, in base: UnsafePointer<UInt8>) -> RemoCompOutputEvent? {
        switch span.kind {
        case .pair:
            let code = String(decoding: UnsafeBufferPointer(start: base.advanced(by: Int(span.strStart)), count: Int(span.strLen)), as: UTF8.self)
            return .pairingCode(code)
        case .ready:
            let addr = String(decoding: UnsafeBufferPointer(start: base.advanced(by: Int(span.strStart)), count: Int(span.strLen)), as: UTF8.self)
            return .listening(signalingAddr: addr, udpPort: Int(span.intVal))
        case .stats:
            return .stats(activeSessions: Int(span.intVal), videoFrames: span.uint64Val)
        default:
            return nil
        }
    }

    func start(
        displayID: CGDirectDisplayID,
        width: Int,
        height: Int,
        fps: Double,
        customExecutablePath: String = ""
    ) {
        stop()

        guard let execPath = Self.findHostExecutable(customPath: customExecutablePath) else {
            onStatusUpdate?(false, "", "未找到 remocomp-host（请先编译 RemoComp 或在设置中指定路径）")
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: execPath)
        proc.arguments = Self.buildLaunchArguments(displayID: displayID, width: width, height: height, fps: fps)

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        self.outputPipe = pipe
        self.hostProcess = proc
        self.rawBuffer.removeAll(keepingCapacity: true)
        self.isStopping = false
        self.lastPairingCode = ""
        self.lastSignalingAddr = ""
        self.isRunning = true

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.ioQueue.async {
                self?.handleOutputData(data)
            }
        }

        proc.terminationHandler = { [weak self] p in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let intentional = self.isStopping
                self.isRunning = false
                self.hostProcess = nil
                PadDisplayWatchdog.shared.setTrackedRemoCompPID(nil)
                if !intentional {
                    self.onStatusUpdate?(false, self.lastPairingCode, "RemoComp 无线推流已退出 (code \(p.terminationStatus))")
                }
            }
        }

        do {
            try proc.run()
            PadDisplayWatchdog.shared.setTrackedRemoCompPID(proc.processIdentifier)
            PadDisplayLog("[RemoComp] 启动无线推流进程 pid=\(proc.processIdentifier), displayID=\(displayID), exec=\(execPath)")
            onStatusUpdate?(true, "", "正在启动 RemoComp 无线推流 (displayID=\(displayID))...")
        } catch {
            self.isRunning = false
            self.hostProcess = nil
            onStatusUpdate?(false, "", "启动 remocomp-host 失败: \(error.localizedDescription)")
        }
    }

    func stop() {
        isStopping = true
        isRunning = false

        if let pipe = outputPipe {
            pipe.fileHandleForReading.readabilityHandler = nil
            outputPipe = nil
        }

        if let proc = hostProcess, proc.isRunning {
            proc.terminate()
        }
        hostProcess = nil
        PadDisplayWatchdog.shared.setTrackedRemoCompPID(nil)
        onStatusUpdate?(false, "", "无线副屏未启动")
    }

    private func handleOutputData(_ data: Data) {
        rawBuffer.append(data)
        var events: [RemoCompOutputEvent] = []
        var consumed = 0

        rawBuffer.withUnsafeBytes { rawPtr in
            let buf = rawPtr.bindMemory(to: UInt8.self)
            guard let base = buf.baseAddress else { return }
            consumed = Self.parseOutputUTF8Chunk(base, count: buf.count, into: &events)
        }

        if consumed > 0 {
            if consumed == rawBuffer.count {
                rawBuffer.removeAll(keepingCapacity: true)
            } else {
                rawBuffer.removeFirst(consumed)
            }
        }

        if !events.isEmpty {
            DispatchQueue.main.async {
                for ev in events {
                    self.applyParsedEvent(ev)
                }
            }
        }
    }

    private func applyParsedEvent(_ event: RemoCompOutputEvent) {
        guard isRunning else { return }
        switch event {
        case .pairingCode(let code):
            lastPairingCode = code
            onStatusUpdate?(true, code, "无线就绪 · 配对码: \(code)")
        case .listening(let addr, _):
            lastSignalingAddr = addr
            let codePart = lastPairingCode.isEmpty ? "" : " · 配对码: \(lastPairingCode)"
            onStatusUpdate?(true, lastPairingCode, "监听中 (\(addr))\(codePart)")
        case .stats(let activeSessions, let videoFrames):
            if activeSessions > 0 {
                onStatusUpdate?(true, lastPairingCode, "无线已连接 (\(activeSessions) 设备 · \(videoFrames) 帧)")
            }
        }
    }

    deinit {
        stop()
    }
}
