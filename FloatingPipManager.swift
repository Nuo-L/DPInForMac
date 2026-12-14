import Cocoa
import SwiftUI
import CoreMedia
import CoreVideo
import IOSurface
import ScreenCaptureKit
import os

/// 独立的零拷贝画中画状态存储，彻底与 `AppViewModel` 解耦，避免主面板任何状态变化触发 PiP 视图树重绘
final class PipStreamState: ObservableObject {
    @Published var hasLiveFrame: Bool = false
    @Published var fallbackImage: NSImage? = nil
    @Published var isVirtualActive: Bool = false
    @Published var hasExternalDisplay: Bool = false
}

/// 零拷贝 GPU 帧渲染视图：将 `SCStream` 回调的 `IOSurface` 直接在采集队列写入 `CALayer.contents` 并 `CATransaction.flush()`，
/// 0 次 CPU 像素拷贝、0 次 CGImage/NSImage 分配、0 次主线程唤醒、0 次 SwiftUI 视图树 diff。
final class PipSurfaceNSView: NSView {
    private let renderLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = renderLayer
        renderLayer.contentsGravity = .resizeAspect
        renderLayer.backgroundColor = NSColor.clear.cgColor
        renderLayer.cornerRadius = 8
        renderLayer.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 可在任意队列安全调用：CoreAnimation CALayer.contents 直接接收 IOSurface 并立即提交合成事务
    @inline(__always)
    func updateSurfaceDirectly(_ surface: IOSurfaceRef) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderLayer.contents = surface
        CATransaction.commit()
        CATransaction.flush()
    }

    func clearSurface() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderLayer.contents = nil
        CATransaction.commit()
        CATransaction.flush()
    }
}

struct PipSurfaceRepresentable: NSViewRepresentable {
    let onBindView: (PipSurfaceNSView) -> Void

    func makeNSView(context: Context) -> PipSurfaceNSView {
        let view = PipSurfaceNSView()
        onBindView(view)
        return view
    }

    func updateNSView(_ nsView: PipSurfaceNSView, context: Context) {
        onBindView(nsView)
    }
}

/// macOS 12.3+ ScreenCaptureKit 60fps GPU 零拷贝实时流控制器（零主线程唤醒）
@available(macOS 12.3, *)
private final class PipSCStreamController: NSObject, SCStreamOutput, SCStreamDelegate {
    private let sampleQueue = DispatchQueue(label: "com.user.PadDisplayBar.pipStream", qos: .userInteractive)
    private var stream: SCStream?
    private var activeDisplayID: CGDirectDisplayID = 0
    private var isStarting: Bool = false
    private var generation: UInt64 = 0

    var onSurfaceFrame: ((IOSurfaceRef) -> Void)?
    var onStreamError: (() -> Void)?

    func startOrSwitch(displayID: CGDirectDisplayID, maxDimension: Int = 540) {
        guard displayID != 0, CGDisplayIsOnline(displayID) != 0 else {
            stop()
            return
        }
        if activeDisplayID == displayID && (stream != nil || isStarting) {
            return
        }

        stop()
        activeDisplayID = displayID
        isStarting = true
        generation &+= 1
        let myGen = generation

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            guard let self = self, self.generation == myGen else { return }
            guard error == nil, let content = content,
                  let target = content.displays.first(where: { $0.displayID == displayID }) else {
                self.isStarting = false
                self.onStreamError?()
                return
            }

            let filter = SCContentFilter(display: target, excludingWindows: [])
            let config = SCStreamConfiguration()
            let aspect = target.height > 0 ? Double(target.width) / Double(target.height) : 1.5
            if target.width >= target.height {
                let w = min(maxDimension, target.width)
                config.width = max(2, w & ~1)
                config.height = max(2, Int((Double(config.width) / aspect).rounded()) & ~1)
            } else {
                let h = min(maxDimension, target.height)
                config.height = max(2, h & ~1)
                config.width = max(2, Int((Double(config.height) * aspect).rounded()) & ~1)
            }
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60) // 60 FPS 零主线程唤醒 GPU 实时流
            config.queueDepth = 3
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = true
            config.scalesToFit = true

            let newStream = SCStream(filter: filter, configuration: config, delegate: self)
            do {
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQueue)
            } catch {
                self.isStarting = false
                self.onStreamError?()
                return
            }

            self.stream = newStream
            newStream.startCapture { [weak self] startErr in
                guard let self = self, self.generation == myGen else { return }
                self.isStarting = false
                if startErr != nil {
                    self.stream = nil
                    self.activeDisplayID = 0
                    self.onStreamError?()
                }
            }
        }
    }

    func stop() {
        generation &+= 1
        isStarting = false
        activeDisplayID = 0
        if let existing = stream {
            stream = nil
            existing.stopCapture { _ in }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
            return
        }
        onSurfaceFrame?(surface)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if self.stream === stream {
            self.stream = nil
            self.activeDisplayID = 0
            onStreamError?()
        }
    }
}

class FloatingPipManager: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = FloatingPipManager()

    let streamState = PipStreamState()
    private var pipWindow: NSPanel?
    private weak var surfaceView: PipSurfaceNSView?
    private var stateLock = os_unfair_lock()
    private var isVisibleAtomic: Bool = false
    private var hasNotifiedLiveFrame: Bool = false
    private weak var viewModel: AppViewModel?
    private var scControllerStorage: AnyObject?
    private var currentStreamDisplayID: CGDirectDisplayID = 0

    static var supportsZeroCopyStream: Bool {
        if #available(macOS 12.3, *) {
            return true
        }
        return false
    }

    private override init() {
        super.init()
    }

    /// 仅在虚拟屏或外接屏连接态真正改变时更新 PiP 胶囊指示，避免 PiP 订阅整个 `AppViewModel`
    func syncStatus(isVirtualActive: Bool, hasExternalDisplay: Bool) {
        if streamState.isVirtualActive != isVirtualActive {
            streamState.isVirtualActive = isVirtualActive
        }
        if streamState.hasExternalDisplay != hasExternalDisplay {
            streamState.hasExternalDisplay = hasExternalDisplay
        }
    }

    func updateAspectRatio(isPortrait: Bool) {
        guard let panel = pipWindow else { return }
        let targetAspect = isPortrait ? NSSize(width: 2, height: 3) : NSSize(width: 3, height: 2)
        if panel.aspectRatio != targetAspect {
            panel.aspectRatio = targetAspect
            panel.minSize = isPortrait ? NSSize(width: 120, height: 180) : NSSize(width: 180, height: 120)
            panel.maxSize = isPortrait ? NSSize(width: 373, height: 560) : NSSize(width: 560, height: 373)
            var frame = panel.frame
            let longSide = max(frame.width, frame.height)
            let shortSide = (longSide * 2.0 / 3.0).rounded()
            frame.size = isPortrait ? NSSize(width: shortSide, height: longSide) : NSSize(width: longSide, height: shortSide)
            panel.setFrame(frame, display: true, animate: false)
        }
    }

    func show(viewModel: AppViewModel) {
        self.viewModel = viewModel
        syncStatus(isVirtualActive: viewModel.isVirtualActive, hasExternalDisplay: viewModel.hasExternalDisplay)
        if pipWindow == nil {
            createWindow(viewModel: viewModel)
        }

        guard let window = pipWindow else { return }
        updateAspectRatio(isPortrait: viewModel.isPortrait)

        // 默认停靠在主屏幕右下角 (Dock 栏上方 24pt, 屏幕右边缘 24pt)
        if window.frame.origin == .zero || !window.isVisible {
            if let screen = NSScreen.main {
                let screenFrame = screen.visibleFrame
                let w: CGFloat = viewModel.isPortrait ? 173 : 260
                let h: CGFloat = viewModel.isPortrait ? 260 : 173
                let x = screenFrame.maxX - w - 24
                let y = screenFrame.minY + 24
                window.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
            }
        }

        window.orderFrontRegardless()
        os_unfair_lock_lock(&stateLock)
        isVisibleAtomic = true
        hasNotifiedLiveFrame = false
        os_unfair_lock_unlock(&stateLock)
        updateStreamTarget(displayID: resolveTargetDisplayID(from: viewModel))
    }

    func hide() {
        stopLiveStream()
        pipWindow?.orderOut(nil)
        os_unfair_lock_lock(&stateLock)
        isVisibleAtomic = false
        hasNotifiedLiveFrame = false
        os_unfair_lock_unlock(&stateLock)
        streamState.hasLiveFrame = false
        streamState.fallbackImage = nil
        surfaceView?.clearSurface()
    }

    func toggle(viewModel: AppViewModel) {
        os_unfair_lock_lock(&stateLock)
        let vis = isVisibleAtomic
        os_unfair_lock_unlock(&stateLock)
        if vis {
            hide()
        } else {
            show(viewModel: viewModel)
        }
    }

    func resolveTargetDisplayID(from viewModel: AppViewModel) -> CGDirectDisplayID {
        let bridge = VirtualDisplayBridge.shared()
        if bridge.isActive && bridge.currentDisplayID != 0 {
            return bridge.currentDisplayID
        }
        if let pad = viewModel.displays.first(where: { !$0.isMain && !$0.isVirtual }) {
            return pad.id
        }
        if let nonMain = viewModel.displays.first(where: { !$0.isMain }) {
            return nonMain.id
        }
        return 0
    }

    func updateStreamTarget(displayID: CGDirectDisplayID) {
        os_unfair_lock_lock(&stateLock)
        let vis = isVisibleAtomic
        os_unfair_lock_unlock(&stateLock)
        guard vis else { return }

        if #available(macOS 12.3, *) {
            if displayID == 0 {
                stopLiveStream()
                os_unfair_lock_lock(&stateLock)
                hasNotifiedLiveFrame = false
                os_unfair_lock_unlock(&stateLock)
                streamState.hasLiveFrame = false
                surfaceView?.clearSurface()
                return
            }
            currentStreamDisplayID = displayID
            let controller: PipSCStreamController
            if let existing = scControllerStorage as? PipSCStreamController {
                controller = existing
            } else {
                controller = PipSCStreamController()
                controller.onSurfaceFrame = { [weak self] surface in
                    guard let self = self else { return }
                    os_unfair_lock_lock(&self.stateLock)
                    let visible = self.isVisibleAtomic
                    let needNotifyFirstFrame = !self.hasNotifiedLiveFrame
                    if visible && needNotifyFirstFrame {
                        self.hasNotifiedLiveFrame = true
                    }
                    os_unfair_lock_unlock(&self.stateLock)
                    guard visible else { return }

                    // 直接在采集队列更新 GPU CALayer.contents + flush，稳态 0 主线程唤醒
                    self.surfaceView?.updateSurfaceDirectly(surface)

                    if needNotifyFirstFrame {
                        DispatchQueue.main.async {
                            self.streamState.hasLiveFrame = true
                        }
                    }
                }
                controller.onStreamError = { [weak self] in
                    guard let self = self else { return }
                    os_unfair_lock_lock(&self.stateLock)
                    self.hasNotifiedLiveFrame = false
                    os_unfair_lock_unlock(&self.stateLock)
                    DispatchQueue.main.async {
                        self.streamState.hasLiveFrame = false
                    }
                }
                scControllerStorage = controller
            }
            controller.startOrSwitch(displayID: displayID, maxDimension: 540)
        }
    }

    func updateFallbackThumbnail(_ image: NSImage?) {
        streamState.fallbackImage = image
    }

    private func stopLiveStream() {
        currentStreamDisplayID = 0
        if #available(macOS 12.3, *), let controller = scControllerStorage as? PipSCStreamController {
            controller.stop()
        }
    }

    private func createWindow(viewModel: AppViewModel) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 173),
            styleMask: [.nonactivatingPanel, .titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        panel.isFloatingPanel = true
        panel.level = .floating // 置顶在所有应用窗口之上
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary] // 跨 Space 桌面随行
        panel.isMovableByWindowBackground = true // 支持拖动窗体任意位置平移
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.minSize = NSSize(width: 180, height: 120)
        panel.maxSize = NSSize(width: 560, height: 373)
        panel.aspectRatio = NSSize(width: 3, height: 2)

        panel.delegate = self

        let hostingView = NSHostingView(rootView: FloatingPipView(
            streamState: streamState,
            onBindSurfaceView: { [weak self] view in
                self?.surfaceView = view
            },
            onClose: { [weak viewModel] in
                viewModel?.isFloatingPipEnabled = false
            }
        ))
        panel.contentView = hostingView

        self.pipWindow = panel
    }

    func windowWillClose(_ notification: Notification) {
        stopLiveStream()
        os_unfair_lock_lock(&stateLock)
        isVisibleAtomic = false
        hasNotifiedLiveFrame = false
        os_unfair_lock_unlock(&stateLock)
        streamState.hasLiveFrame = false
        if let vm = viewModel, vm.isFloatingPipEnabled {
            DispatchQueue.main.async {
                vm.isFloatingPipEnabled = false
            }
        }
    }
}

struct FloatingPipView: View {
    @ObservedObject var streamState: PipStreamState
    let onBindSurfaceView: (PipSurfaceNSView) -> Void
    let onClose: () -> Void
    @State private var isHovering: Bool = false

    var body: some View {
        GeometryReader { _ in
            ZStack {
                // 深色磨砂背景底板
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.black.opacity(0.85))

                // 零拷贝 GPU IOSurface 图层（macOS 12.3+ 60fps 零主线程唤醒，0 SwiftUI 重绘开销）
                PipSurfaceRepresentable(onBindView: onBindSurfaceView)
                    .padding(2)
                    .opacity(streamState.hasLiveFrame ? 1.0 : 0.0)

                // 旧系统降级缩略图或加载占位
                if !streamState.hasLiveFrame {
                    if let img = streamState.fallbackImage {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .cornerRadius(8)
                            .padding(2)
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: "ipad.landscape")
                                .font(.system(size: 22))
                                .foregroundColor(Color.white.opacity(0.35))
                            if streamState.hasExternalDisplay || streamState.isVirtualActive {
                                Text("正在连接副屏画面...")
                                    .font(.system(size: 10))
                                    .foregroundColor(Color.white.opacity(0.5))
                            } else {
                                Text("未检测到副屏 (请连接平板)")
                                    .font(.system(size: 10))
                                    .foregroundColor(Color.white.opacity(0.5))
                            }
                        }
                    }
                }

                // 苹果质感高光超细外边框
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)

                // 鼠标悬停控制浮层
                if isHovering {
                    VStack {
                        HStack {
                            Button(action: {
                                withAnimation {
                                    onClose()
                                }
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundColor(Color.white.opacity(0.85))
                            }
                            .buttonStyle(PlainButtonStyle())
                            .padding(.leading, 8)
                            .padding(.top, 8)

                            Spacer()

                            HStack(spacing: 4) {
                                Circle()
                                    .fill(streamState.isVirtualActive ? Color.green : (streamState.hasExternalDisplay ? Color.blue : Color.gray))
                                    .frame(width: 5, height: 5)
                                Text(streamState.isVirtualActive ? "Xiaomi Pad · 视网膜" : (streamState.hasExternalDisplay ? "Xiaomi Pad · 扩展屏" : "未连接"))
                                    .font(.system(size: 9, weight: .medium))
                                    .foregroundColor(Color.white.opacity(0.9))
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.45))
                            .cornerRadius(4)
                            .padding(.trailing, 8)
                            .padding(.top, 8)
                        }

                        Spacer()

                        HStack {
                            Text("按住拖动 · 边缘可缩放")
                                .font(.system(size: 8))
                                .foregroundColor(Color.white.opacity(0.55))
                                .padding(.leading, 8)
                                .padding(.bottom, 6)
                            Spacer()
                        }
                    }
                    .transition(.opacity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovering = hovering
                }
            }
        }
    }
}
