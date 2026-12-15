import Cocoa
import SwiftUI

class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    var statusItem: NSStatusItem?
    var popover: NSPopover?
    var viewModel: AppViewModel!
    private var menuBarIconCache: [UInt8: NSImage] = [:]
    private var lastIconKey: UInt8 = 0xFF
    private var lastAppearsDisabled: Bool?
    private var lastTooltip: String = ""
    private var popoverIdleReleaseWorkItem: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        PadDisplayWatchdog.shared.startWatchingParent()
        // 设置为后台辅助型应用 (不在 Dock 栏显示图标，纯常驻菜单栏)
        NSApplication.shared.setActivationPolicy(.accessory)

        // 优先创建菜单栏图标，再异步初始化 ViewModel，保证冷启动图标秒出、零阻塞
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem?.button {
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        viewModel = AppViewModel()
        viewModel.onStatusIconChanged = { [weak self] in
            self?.updateStatusBarAppearance()
        }
        updateStatusBarAppearance()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    private static let popoverSize = NSSize(width: 336, height: 520)

    /// 定制矢量菜单栏图标：与 App Logo 呼应的「Mac 主屏 + 平板副屏」双屏极简剪影，自动适配浅色/深色菜单栏
    private func makeMenuBarIcon(active: Bool, portrait: Bool, degraded: Bool, wireless: Bool) -> NSImage {
        let size = NSSize(width: 24, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.labelColor.setStroke()
            NSColor.labelColor.setFill()

            // 左侧 Mac 显示器轮廓
            let macRect = NSRect(x: 1.5, y: 4.5, width: 10.5, height: 8.5)
            let macPath = NSBezierPath(roundedRect: macRect, xRadius: 1.6, yRadius: 1.6)
            macPath.lineWidth = 1.35
            macPath.stroke()

            // Mac 底座
            let standNeck = NSBezierPath()
            standNeck.move(to: NSPoint(x: 6.75, y: 4.5))
            standNeck.line(to: NSPoint(x: 6.75, y: 2.5))
            standNeck.lineWidth = 1.3
            standNeck.stroke()

            let standBase = NSBezierPath()
            standBase.move(to: NSPoint(x: 4.4, y: 2.5))
            standBase.line(to: NSPoint(x: 9.1, y: 2.5))
            standBase.lineWidth = 1.3
            standBase.lineCapStyle = .round
            standBase.stroke()

            // 右侧平板轮廓（横屏或竖屏形态）
            let padRect: NSRect = portrait
                ? NSRect(x: 15.2, y: 3.0, width: 6.8, height: 11.0)
                : NSRect(x: 14.3, y: 4.8, width: 8.2, height: 7.4)
            let padPath = NSBezierPath(roundedRect: padRect, xRadius: 1.5, yRadius: 1.5)
            padPath.lineWidth = 1.35

            if active || wireless {
                // 激活态：平板屏幕实心高对比，直观区分「已点亮」
                padPath.fill()
                // 内部微镂空光点或连接指示
                NSGraphicsContext.current?.compositingOperation = .clear
                let innerW = padRect.width - 3.0
                let innerH = padRect.height - 3.0
                let innerRect = NSRect(
                    x: padRect.minX + 1.5,
                    y: padRect.minY + 1.5,
                    width: max(1.5, innerW),
                    height: max(1.5, innerH)
                )
                let innerPath = NSBezierPath(roundedRect: innerRect, xRadius: 0.6, yRadius: 0.6)
                innerPath.fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver

                // 在平板内绘制实心小核心，保留 Retina 亮屏质感
                let coreRect = innerRect.insetBy(dx: 0.9, dy: 0.9)
                if coreRect.width > 0.8 && coreRect.height > 0.8 {
                    NSBezierPath(roundedRect: coreRect, xRadius: 0.4, yRadius: 0.4).fill()
                }
            } else {
                padPath.stroke()
            }

            // 中间连接桥微光点 / 无线波纹 / 降频告警点
            if degraded {
                // 顶部感叹圆点提示未满 120Hz
                let warnDot = NSBezierPath(ovalIn: NSRect(x: 11.6, y: 13.0, width: 3.0, height: 3.0))
                warnDot.fill()
            } else if wireless {
                let wave = NSBezierPath()
                wave.appendArc(withCenter: NSPoint(x: 13.1, y: 8.6), radius: 2.0, startAngle: 35, endAngle: 145)
                wave.lineWidth = 1.15
                wave.lineCapStyle = .round
                wave.stroke()
            } else if active {
                // 有线 DP-IN 桥接短线
                let bridge = NSBezierPath()
                bridge.move(to: NSPoint(x: 12.2, y: 8.6))
                bridge.line(to: NSPoint(x: 13.9, y: 8.6))
                bridge.lineWidth = 1.5
                bridge.lineCapStyle = .round
                bridge.stroke()
            }

            return true
        }
        image.isTemplate = true
        return image
    }

    /// 16 槽位菜单栏矢量图标缓存：相同状态 0 次 CoreGraphics 分配与绘制
    private func cachedMenuBarIcon(active: Bool, portrait: Bool, degraded: Bool, wireless: Bool) -> (UInt8, NSImage) {
        let key: UInt8 = (active ? 1 : 0)
            | (portrait ? 2 : 0)
            | (degraded ? 4 : 0)
            | (wireless ? 8 : 0)
        if let cached = menuBarIconCache[key] {
            return (key, cached)
        }
        let created = makeMenuBarIcon(active: active, portrait: portrait, degraded: degraded, wireless: wireless)
        menuBarIconCache[key] = created
        return (key, created)
    }

    private func updateStatusBarAppearance() {
        guard let button = statusItem?.button, let vm = viewModel else { return }
        let tooltip: String
        if vm.isWirelessMode {
            tooltip = L("DPInForMac · 无线副屏推流中", "DPInForMac · Wireless Streaming")
        } else if vm.isVirtualActive && vm.isPhysicalLinkDegraded {
            tooltip = L("DPInForMac · 物理链路未满速 (\(vm.physicalLinkSummary))", "DPInForMac · Link Degraded (\(vm.physicalLinkSummary))")
        } else if vm.isVirtualActive {
            tooltip = "DPInForMac · \(vm.physicalLinkSummary.isEmpty ? L("视网膜副屏已连接", "Retina Display Active") : vm.physicalLinkSummary)"
        } else if vm.hasExternalDisplay {
            tooltip = L("DPInForMac · 已检测到副屏（未开启镜像）", "DPInForMac · DP-IN Display Detected (Idle)")
        } else {
            tooltip = L("DPInForMac · 等待连接 DP-IN 外接设备", "DPInForMac · Waiting for DP-IN Display")
        }

        let degraded = vm.isVirtualActive && vm.isPhysicalLinkDegraded
        let appearsDisabled = (!vm.isVirtualActive && !vm.hasExternalDisplay && !vm.isWirelessMode)
        let (iconKey, icon) = cachedMenuBarIcon(
            active: vm.isVirtualActive,
            portrait: vm.isPortrait,
            degraded: degraded,
            wireless: vm.isWirelessMode
        )

        if lastIconKey != iconKey {
            lastIconKey = iconKey
            button.image = icon
            if !button.title.isEmpty { button.title = "" }
        }
        if lastAppearsDisabled != appearsDisabled {
            lastAppearsDisabled = appearsDisabled
            button.appearsDisabled = appearsDisabled
        }
        if lastTooltip != tooltip {
            lastTooltip = tooltip
            button.toolTip = tooltip
        }
    }

    private func ensurePopover() -> NSPopover {
        popoverIdleReleaseWorkItem?.cancel()
        popoverIdleReleaseWorkItem = nil
        if let existing = popover {
            return existing
        }
        let created = NSPopover()
        created.contentSize = Self.popoverSize
        created.behavior = .transient
        created.animates = false
        created.delegate = self
        created.contentViewController = NSHostingController(rootView: ContentView(viewModel: viewModel))
        self.popover = created
        return created
    }

    /// Popover 关闭后若 45 秒未再次打开，自动释放 SwiftUI HostingController 回收 AttributeGraph / CoreUI 常驻内存
    func popoverDidClose(_ notification: Notification) {
        popoverIdleReleaseWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, let pop = self.popover, !pop.isShown else { return }
            pop.contentViewController = nil
            self.popover = nil
        }
        popoverIdleReleaseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 45.0, execute: work)
    }

    @objc func handleScreenChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let popover = self.popover, popover.isShown else { return }
            popover.contentSize = Self.popoverSize
        }
    }

    @objc func handleStatusBarClick(_ sender: AnyObject?) {
        guard let event = NSApp.currentEvent else {
            togglePopover(sender)
            return
        }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showQuickContextMenu()
        } else {
            togglePopover(sender)
        }
    }

    private func makeMenuItem(_ title: String, action: Selector?, symbol: String, keyEquivalent: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        if action != nil && action != #selector(NSApplication.terminate(_:)) {
            item.target = self
        }
        if #available(macOS 11.0, *),
           let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            img.isTemplate = true
            item.image = img
        }
        return item
    }

    private func showQuickContextMenu() {
        guard let button = statusItem?.button, let vm = viewModel else { return }
        if popover?.isShown == true {
            popover?.performClose(nil)
        }
        let menu = NSMenu()
        let statusTitle = vm.isVirtualActive
            ? (vm.physicalLinkSummary.isEmpty ? L("视网膜副屏已激活", "Retina Display Active") : vm.physicalLinkSummary)
            : (vm.hasExternalDisplay ? L("副屏已接入（未开启映射）", "Display Detected (Idle)") : L("未连接副屏", "No DP-IN Display"))
        let header = makeMenuItem(statusTitle, action: nil, symbol: vm.isVirtualActive ? "checkmark.circle.fill" : "display")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(NSMenuItem.separator())

        menu.addItem(makeMenuItem(
            vm.isVirtualActive ? L("关闭视网膜镜像", "Disable Retina Mirror") : L("开启视网膜镜像", "Enable Retina Mirror"),
            action: #selector(quickToggleMirror),
            symbol: vm.isVirtualActive ? "stop.circle" : "play.circle"
        ))

        if vm.isVirtualActive {
            menu.addItem(makeMenuItem(
                vm.isPortrait ? L("切换为横屏", "Switch to Landscape") : L("切换为竖屏", "Switch to Portrait"),
                action: #selector(quickTogglePortrait),
                symbol: "rotate.right"
            ))
            menu.addItem(makeMenuItem(
                L("当前窗口移至副屏 (⌃⌥→)", "Move Window to Display (⌃⌥→)"),
                action: #selector(quickMoveWindowToPad),
                symbol: "rectangle.portrait.and.arrow.right"
            ))
            menu.addItem(makeMenuItem(
                L("重新锁定原生高刷与方位", "Re-lock Native Refresh & Layout"),
                action: #selector(quickRealignMirror),
                symbol: "arrow.triangle.2.circlepath"
            ))
        }

        menu.addItem(NSMenuItem.separator())
        menu.addItem(makeMenuItem(
            vm.isFloatingPipEnabled ? L("关闭画中画浮窗 (⌃⌥P)", "Hide Floating PiP (⌃⌥P)") : L("开启画中画浮窗 (⌃⌥P)", "Show Floating PiP (⌃⌥P)"),
            action: #selector(quickTogglePip),
            symbol: vm.isFloatingPipEnabled ? "pip.exit" : "pip.enter"
        ))
        menu.addItem(makeMenuItem(
            vm.enableMouseBarrier ? L("关闭鼠标阻尼墙", "Disable Mouse Barrier") : L("开启鼠标阻尼墙", "Enable Mouse Barrier"),
            action: #selector(quickToggleBarrier),
            symbol: "rectangle.split.2x1"
        ))

        menu.addItem(NSMenuItem.separator())
        menu.addItem(makeMenuItem(L("退出 DPInForMac", "Quit DPInForMac"), action: #selector(NSApplication.terminate(_:)), symbol: "power", keyEquivalent: "q"))

        statusItem?.menu = menu
        button.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func quickToggleMirror() { viewModel.toggleVirtualDisplay() }
    @objc private func quickTogglePortrait() { viewModel.toggleOrientation() }
    @objc private func quickMoveWindowToPad() { viewModel.moveFocusedWindowToPad() }
    @objc private func quickRealignMirror() { viewModel.mirrorToExternalDisplay() }
    @objc private func quickTogglePip() { viewModel.isFloatingPipEnabled.toggle() }
    @objc private func quickToggleBarrier() { viewModel.enableMouseBarrier.toggle() }

    @objc func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem?.button else { return }
        let popover = ensurePopover()
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.contentSize = Self.popoverSize
            viewModel.refreshDisplays()
            viewModel.checkVirtualDisplayStatus()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if let window = popover.contentViewController?.view.window {
                window.makeKey()
            }
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 应用退出时自动释放快捷键、音频守护、触控监听、无线推流与虚拟显示器，并刷盘聚合日志
        GlobalHotkeyManager.shared.setEnabled(false)
        AudioOutputGuard.shared.setEnabled(false)
        MouseBarrierManager.shared.setEnabled(false)
        TouchControlManager.shared.stop()
        RemoCompWirelessManager.shared.stop()
        VirtualDisplayBridge.shared().destroyCurrentDisplay()
        PadDisplayWatchdog.shared.stopWatchingCleanly()
        PadDisplayLogFlush()
    }
}
