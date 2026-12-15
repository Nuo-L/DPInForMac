import SwiftUI

private extension View {
    @ViewBuilder
    func onChangeCompat<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(macOS 14.0, *) {
            self.onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            self.onChange(of: value, perform: action)
        }
    }
}

private enum SettingsTab: Int, CaseIterable {
    case display = 0
    case interaction = 1
    case ecosystem = 2

    var title: String {
        switch self {
        case .display: return L("显示", "Display")
        case .interaction: return L("交互", "Input")
        case .ecosystem: return L("联动", "System")
        }
    }

    var icon: String {
        switch self {
        case .display: return "display"
        case .interaction: return "hand.tap"
        case .ecosystem: return "bolt.horizontal"
        }
    }
}

// MARK: - 主视图容器
struct ContentView: View {
    @ObservedObject var viewModel: AppViewModel
    @State private var settingsTab: SettingsTab = .display

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.currentPage == .main {
                mainView
            } else {
                settingsView
            }
        }
        .frame(width: 336, height: 520)
        .background(Color(NSColor.windowBackgroundColor))
        .clipped()
    }

    // MARK: - 主控制中心面板
    private var mainView: some View {
        VStack(spacing: 0) {
            // 顶栏：App Logo + 品牌标题 + 实时链路胶囊 + 电量 + 设置
            headerBar

            Divider().opacity(0.6)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 10) {
                    // 1. 核心 Hero 卡片：设备状态 + 总开关 + 可视化双屏方位 + 视网膜缩放胶囊
                    heroDisplayCard

                    // 2. 控制中心 2×2 快捷瓷贴：旋转 / 画中画 / 无线触控 / 防误滑阻尼墙
                    quickTilesGrid

                    // 3. 窗口与光标跨屏速递条（激活时展示）
                    if viewModel.isVirtualActive {
                        workspaceActionsCard
                    }

                    // 4. 显示调节卡片（硬件背光 / 软件调光 + 护眼色温）
                    displayAdjustCard
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }

            Divider().opacity(0.6)

            // 极简底栏
            footerBar
        }
    }

    // MARK: - 顶栏
    private var headerBar: some View {
        HStack(spacing: 8) {
            AppLogoBadge(size: 24)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text("DPInForMac")
                        .font(.system(size: 12.5, weight: .semibold))
                    statusPill
                }
                Text(presetDisplayName(viewModel.selectedPreset))
                    .font(.system(size: 9.5))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if !viewModel.compactBatteryBadge.isEmpty {
                Button(action: { viewModel.fetchAdbBattery() }) {
                    Text(viewModel.compactBatteryBadge)
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06))
                        .clipShape(Capsule())
                }
                .buttonStyle(PlainButtonStyle())
                .help(L("点击刷新平板电量与温度 (USB-ADB)", "Click to refresh battery & temp (USB-ADB)"))
            }

            Button(action: {
                withAnimation(.easeInOut(duration: 0.16)) {
                    viewModel.currentPage = .settings
                }
            }) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())
            .help(L("偏好设置", "Settings"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var statusPill: some View {
        if viewModel.isWirelessMode {
            HStack(spacing: 3) {
                Circle().fill(Color.orange).frame(width: 5, height: 5)
                Text(L("无线", "Wireless"))
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.orange)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Color.orange.opacity(0.14))
            .clipShape(Capsule())
        } else if viewModel.isVirtualActive {
            let degraded = viewModel.isPhysicalLinkDegraded
            let badgeColor: Color = degraded ? .orange : .green
            HStack(spacing: 3) {
                Circle().fill(badgeColor).frame(width: 5, height: 5)
                Text(degraded ? L("降频", "60Hz") : "\(Int(viewModel.selectedRefreshRate))Hz")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundColor(badgeColor)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(badgeColor.opacity(0.14))
            .clipShape(Capsule())
        } else if viewModel.hasExternalDisplay {
            Text(L("已接入", "Ready"))
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.blue)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Color.blue.opacity(0.12))
                .clipShape(Capsule())
        }
    }

    // MARK: - 卡片 1: 视网膜副屏 Hero 卡片（含可视化双屏方位 + 缩放胶囊）
    private var heroDisplayCard: some View {
        ControlCard {
            VStack(alignment: .leading, spacing: 10) {
                // 顶部：副屏连接状态 + 主开关
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(viewModel.isVirtualActive
                             ? L("视网膜副屏已点亮", "Retina Display Active")
                             : (viewModel.hasExternalDisplay
                                ? L("检测到 DP-IN 外接屏", "DP-IN Display Detected")
                                : L("等待连接 DP-IN 外接设备", "Waiting for DP-IN Display")))
                            .font(.system(size: 12, weight: .semibold))
                        Text(heroSubtitle)
                            .font(.system(size: 9.5, design: viewModel.isVirtualActive ? .monospaced : .default))
                            .foregroundColor(viewModel.isVirtualActive && viewModel.isPhysicalLinkDegraded ? .orange : .secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Toggle("", isOn: Binding(
                        get: { viewModel.isVirtualActive },
                        set: { _ in viewModel.toggleVirtualDisplay() }
                    ))
                    .toggleStyle(SwitchToggleStyle(tint: Color(NSColor.systemBlue)))
                    .labelsHidden()
                }

                // 若物理 DP 链路未满速，展示一键锁定高刷提醒条
                if viewModel.isVirtualActive && viewModel.isPhysicalLinkDegraded {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundColor(.orange)
                        Text(L("物理 DP 链路未达 \(Int(viewModel.selectedRefreshRate))Hz", "Physical DP link below \(Int(viewModel.selectedRefreshRate))Hz"))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundColor(.orange)
                        Spacer()
                        Button(L("锁定高刷", "Lock High Hz")) {
                            viewModel.mirrorToExternalDisplay()
                        }
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.orange.opacity(0.18))
                        .foregroundColor(.orange)
                        .clipShape(Capsule())
                        .buttonStyle(PlainButtonStyle())
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.orange.opacity(0.09))
                    .cornerRadius(7)
                }

                if viewModel.isVirtualActive {
                    // 可视化双屏排布舞台（点击上下左右直接切换副屏位置）
                    DualScreenArrangementView(
                        placement: viewModel.selectedPlacement,
                        isPortrait: viewModel.isPortrait,
                        isActive: viewModel.isVirtualActive,
                        onSelectPlacement: { pos in
                            viewModel.selectedPlacement = pos
                            viewModel.changePlacement(pos)
                        }
                    )

                    // 视网膜缩放 4 档一键胶囊
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(L("视网膜缩放", "Retina Scaling"))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(scaleTierHint(viewModel.selectedScaleTier))
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundColor(.secondary)
                        }

                        SegmentedPillBar(
                            options: [
                                (0, L("更多空间", "More Space")),
                                (1, L("标准", "Default")),
                                (2, L("大字", "Larger")),
                                (3, L("超大", "Largest"))
                            ],
                            selection: Binding(
                                get: { viewModel.selectedScaleTier },
                                set: { tier in
                                    viewModel.selectedScaleTier = tier
                                    viewModel.changeScaleTier(tier)
                                }
                            )
                        )
                    }
                }
            }
        }
    }

    private var heroSubtitle: String {
        if viewModel.isVirtualActive {
            return viewModel.physicalLinkSummary.isEmpty
                ? "HiDPI Retina · \(Int(viewModel.selectedRefreshRate))Hz"
                : viewModel.physicalLinkSummary
        }
        return viewModel.hasExternalDisplay
            ? L("点击右侧开关开启 HiDPI 镜像", "Toggle switch to start HiDPI mirroring")
            : L("插入 USB-C DP 线将自动接管 · 右键图标可快捷操作", "Plug USB-C DP cable to auto-connect · Right-click icon")
    }

    private func scaleTierHint(_ tier: Int) -> String {
        switch tier {
        case 0: return L("高密度工作区", "Dense Workspace")
        case 1: return L("2× 推荐锐利", "2× Recommended")
        case 2: return L("舒适阅读", "Comfortable")
        case 3: return L("远距大字", "Large Text")
        default: return ""
        }
    }

    // MARK: - 卡片 2: 控制中心 2×2 快捷瓷贴
    private var quickTilesGrid: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                ControlTileButton(
                    icon: viewModel.isPortrait ? "ipad" : "ipad.landscape",
                    title: viewModel.isPortrait ? L("竖屏阅读", "Portrait") : L("横屏显示", "Landscape"),
                    subtitle: viewModel.isVirtualActive ? L("点击旋转方向", "Tap to rotate") : L("需先开启副屏", "Enable display first"),
                    isActive: viewModel.isVirtualActive && viewModel.isPortrait,
                    accentColor: Color(NSColor.systemBlue),
                    isEnabled: viewModel.isVirtualActive,
                    action: { viewModel.toggleOrientation() }
                )

                ControlTileButton(
                    icon: viewModel.isFloatingPipEnabled ? "pip.fill" : "pip.enter",
                    title: L("画中画浮窗", "Floating PiP"),
                    subtitle: viewModel.isFloatingPipEnabled ? L("60fps 悬浮中 · ⌃⌥P", "60fps Live · ⌃⌥P") : L("角落预览 · ⌃⌥P", "Preview · ⌃⌥P"),
                    isActive: viewModel.isFloatingPipEnabled,
                    accentColor: .purple,
                    isEnabled: true,
                    action: { viewModel.isFloatingPipEnabled.toggle() }
                )
            }

            HStack(spacing: 8) {
                ControlTileButton(
                    icon: "hand.point.up.left.fill",
                    title: L("无线触控", "Wireless Touch"),
                    subtitle: viewModel.isWirelessMode
                        ? (viewModel.wirelessPairingCode.isEmpty ? L("RemoComp 推流中", "Streaming") : L("配对码 \(viewModel.wirelessPairingCode)", "Code \(viewModel.wirelessPairingCode)"))
                        : (viewModel.isRemoCompInstalled ? L("手指触控模式", "Touch Mode") : L("需安装 RemoComp (可选)", "RemoComp Optional")),
                    isActive: viewModel.isWirelessMode,
                    accentColor: .orange,
                    isEnabled: viewModel.isRemoCompInstalled || viewModel.isWirelessMode,
                    action: { viewModel.toggleWirelessMode(!viewModel.isWirelessMode) }
                )
                .help(viewModel.isRemoCompInstalled
                      ? L("使用 RemoComp 无线推流并启用多点手指触控", "Stream wirelessly via RemoComp for multi-touch")
                      : L("可选扩展：安装 remocomp-host 后即可无线推流与手指触控（不影响有线 DP-IN）", "Optional: install remocomp-host for wireless touch (wired DP-IN works standalone)"))

                ControlTileButton(
                    icon: "rectangle.split.2x1",
                    title: L("鼠标阻尼墙", "Mouse Barrier"),
                    subtitle: viewModel.enableMouseBarrier ? L("按 Option 穿透", "Hold Option to pass") : L("已关闭防误滑", "Disabled"),
                    isActive: viewModel.enableMouseBarrier,
                    accentColor: Color(NSColor.systemTeal),
                    isEnabled: true,
                    action: { viewModel.enableMouseBarrier.toggle() }
                )
            }
        }
    }

    // MARK: - 卡片 3: 窗口与光标跨屏速递条
    private var workspaceActionsCard: some View {
        ControlCard(padding: 8) {
            HStack(spacing: 6) {
                QuickActionPill(
                    icon: "rectangle.portrait.and.arrow.right",
                    title: L("移至副屏", "To Display"),
                    shortcut: "⌃⌥→",
                    action: { viewModel.moveFocusedWindowToPad() }
                )
                QuickActionPill(
                    icon: "arrow.uturn.backward",
                    title: L("收回主屏", "To Mac"),
                    shortcut: "⌃⌥←",
                    action: { viewModel.moveFocusedWindowToMac() }
                )
                QuickActionPill(
                    icon: "cursorarrow.motionlines",
                    title: L("瞬移光标", "Warp Cursor"),
                    shortcut: "⌃⌥M",
                    action: { viewModel.teleportCursor() }
                )
            }
        }
    }

    // MARK: - 卡片 4: 显示调节（亮度 + 护眼色温）
    private var displayAdjustCard: some View {
        ControlCard {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Text(L("显示调节", "Display Adjust"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)

                    Button(action: { viewModel.useHardwareBrightness.toggle() }) {
                        HStack(spacing: 3) {
                            Image(systemName: viewModel.useHardwareBrightness ? "bolt.fill" : "slider.horizontal.3")
                                .font(.system(size: 8.5))
                            Text(viewModel.useHardwareBrightness ? L("硬件背光", "HW Backlight") : L("软件调光", "SW Gamma"))
                                .font(.system(size: 9, weight: .medium))
                        }
                        .foregroundColor(viewModel.useHardwareBrightness ? Color(NSColor.systemBlue) : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(viewModel.useHardwareBrightness ? Color(NSColor.systemBlue).opacity(0.14) : Color.primary.opacity(0.06))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(PlainButtonStyle())
                    .help(L("硬件背光通过 USB-ADB 直调平板屏幕背光，省电不发灰", "Hardware backlight adjusts panel brightness over USB-ADB"))

                    Spacer()

                    if viewModel.displays.count > 1 {
                        Picker("", selection: $viewModel.selectedDisplayID) {
                            ForEach(viewModel.displays) { display in
                                Text(display.name).tag(display.id)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .frame(maxWidth: 108)
                    }

                    Button(L("重置", "Reset")) {
                        viewModel.resetBrightnessAndTemp()
                    }
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .buttonStyle(PlainButtonStyle())
                }

                // 亮度滑块
                HStack(spacing: 8) {
                    Image(systemName: "sun.max.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .frame(width: 14)

                    Slider(value: $viewModel.brightness, in: 0.1...1.0)
                        .onChangeCompat(of: viewModel.brightness) { _ in
                            viewModel.onLightParamsChanged()
                        }

                    Text("\(Int(viewModel.brightness * 100))%")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundColor(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }

                // 色温 / 护眼暖色滑块
                HStack(spacing: 8) {
                    Image(systemName: "sun.horizon.fill")
                        .font(.system(size: 11))
                        .foregroundColor(viewModel.colorTemperature < 5200 ? .orange : .secondary)
                        .frame(width: 14)

                    Slider(value: $viewModel.colorTemperature, in: 3000.0...6500.0)
                        .onChangeCompat(of: viewModel.colorTemperature) { _ in
                            viewModel.onLightParamsChanged()
                        }

                    Text("\(Int(viewModel.colorTemperature))K")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundColor(viewModel.colorTemperature < 5200 ? .orange : .secondary)
                        .frame(width: 38, alignment: .trailing)
                }
            }
        }
    }

    // MARK: - 底栏
    private var footerBar: some View {
        HStack(spacing: 12) {
            Button(action: { viewModel.openSystemDisplaySettings() }) {
                HStack(spacing: 4) {
                    Image(systemName: "display")
                        .font(.system(size: 10))
                    Text(L("显示器设置", "Displays"))
                        .font(.system(size: 10.5))
                }
                .foregroundColor(.secondary)
            }
            .buttonStyle(PlainButtonStyle())

            if viewModel.isVirtualActive {
                Button(action: { viewModel.mirrorToExternalDisplay() }) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10))
                        Text(L("重新对齐", "Re-align"))
                            .font(.system(size: 10.5))
                    }
                    .foregroundColor(.secondary)
                }
                .buttonStyle(PlainButtonStyle())
                .help(L("重新对齐原生高刷与相对方位", "Re-align native refresh rate and placement"))
            }

            Spacer()

            Button(action: { NSApplication.shared.terminate(nil) }) {
                HStack(spacing: 3) {
                    Image(systemName: "power")
                        .font(.system(size: 9.5))
                    Text(L("退出", "Quit"))
                        .font(.system(size: 10.5))
                }
                .foregroundColor(.secondary)
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    // MARK: - 设置面板（3 分类分页，清爽直观）
    private var settingsView: some View {
        VStack(spacing: 0) {
            // 顶部导航栏
            HStack {
                Button(action: {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        viewModel.currentPage = .main
                    }
                }) {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text(L("返回", "Back"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundColor(Color(NSColor.systemBlue))
                }
                .buttonStyle(PlainButtonStyle())

                Spacer()

                Text(L("偏好设置", "Settings"))
                    .font(.system(size: 12.5, weight: .semibold))

                Spacer()

                // 对称占位
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                    Text(L("返回", "Back"))
                }
                .font(.system(size: 11.5))
                .opacity(0)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            // 3 分类胶囊切换栏
            HStack(spacing: 4) {
                ForEach(SettingsTab.allCases, id: \.self) { tab in
                    let selected = settingsTab == tab
                    Button(action: { settingsTab = tab }) {
                        HStack(spacing: 4) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 10))
                            Text(tab.title)
                                .font(.system(size: 11, weight: selected ? .semibold : .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(selected ? Color(NSColor.controlBackgroundColor) : Color.clear)
                        .foregroundColor(selected ? .primary : .secondary)
                        .cornerRadius(6)
                        .shadow(color: selected ? Color.black.opacity(0.08) : .clear, radius: 1.5, y: 0.5)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .padding(3)
            .background(Color.primary.opacity(0.06))
            .cornerRadius(8)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            Divider().opacity(0.6)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 10) {
                    switch settingsTab {
                    case .display:
                        settingsDisplayTab
                    case .interaction:
                        settingsInteractionTab
                    case .ecosystem:
                        settingsEcosystemTab
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - 设置 Tab 1: 显示
    private var settingsDisplayTab: some View {
        VStack(spacing: 10) {
            ControlCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("屏幕规格", "Display Profile"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)

                    HStack {
                        Text(L("设备预设", "Device Preset"))
                            .font(.system(size: 11))
                        Spacer()
                        Picker("", selection: $viewModel.selectedPreset) {
                            Text(L("Pad 9 Pro Max (13.3寸 3.4K)", "Pad 9 Pro Max (13.3\" 3.4K)")).tag(3)
                            Text(L("小米平板 6/7 (11寸 2.8K)", "Xiaomi Pad 6/7 (11\" 2.8K)")).tag(0)
                            Text(L("Pad 6S Pro/7 Max (12.4寸)", "Pad 6S Pro/7 Max (12.4\")")).tag(1)
                            Text(L("Pad 6 Max (14寸 2.8K)", "Pad 6 Max (14\" 2.8K)")).tag(2)
                            Text(L("通用 DP-IN / 自定义分辨率", "Generic DP-IN / Custom")).tag(4)
                        }
                        .pickerStyle(MenuPickerStyle())
                        .frame(maxWidth: 180)
                        .onChangeCompat(of: viewModel.selectedPreset) { _ in
                            viewModel.applyPresetOrRefreshRateChange()
                        }
                    }

                    if viewModel.selectedPreset == 4 {
                        HStack(spacing: 6) {
                            TextField(L("宽 (1704)", "W (1704)"), text: $viewModel.customWidth)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                            Text("×")
                                .foregroundColor(.secondary)
                            TextField(L("高 (1136)", "H (1136)"), text: $viewModel.customHeight)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                            Button(L("应用", "Apply")) {
                                viewModel.applyPresetOrRefreshRateChange()
                            }
                            .font(.system(size: 10.5, weight: .medium))
                        }
                        .font(.system(size: 10.5))
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text(L("目标刷新率", "Target Refresh Rate"))
                            .font(.system(size: 11))
                        SegmentedPillBar(
                            options: [
                                (60, "60Hz"),
                                (90, "90Hz"),
                                (120, "120Hz"),
                                (144, "144Hz")
                            ],
                            selection: Binding(
                                get: { Int(viewModel.selectedRefreshRate) },
                                set: { hz in
                                    viewModel.selectedRefreshRate = Double(hz)
                                    viewModel.applyPresetOrRefreshRateChange()
                                }
                            )
                        )
                    }
                }
            }

            ControlCard {
                VStack(alignment: .leading, spacing: 9) {
                    Text(L("连接保护与设备白名单", "Device Allowlist & Safety"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)

                    SettingsToggleRow(
                        title: L("仅自动接管白名单 DP-IN 设备", "Allowlisted DP-IN Devices Only"),
                        subtitle: L("默认匹配小米平板/DP-IN，避免误接办公室普通显示器", "Matches Xiaomi/DP-IN by default; protects desktop monitors"),
                        isOn: $viewModel.onlyXiaomiPadDisplay
                    )

                    if viewModel.onlyXiaomiPadDisplay {
                        VStack(alignment: .leading, spacing: 3) {
                            TextField(
                                L("自定义设备关键词 (逗号分隔，如: Lenovo, Portable, ASUS)", "Custom device keywords (comma-separated, e.g. Lenovo, Portable)"),
                                text: $viewModel.customDPInKeywords
                            )
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            .font(.system(size: 10))
                            Text(L("内置已支持 MI DISPLAY / Xiaomi / Redmi / DP-IN；可追加任意设备名", "Built-in: MI DISPLAY / Xiaomi / Redmi / DP-IN; add more anytime"))
                                .font(.system(size: 8.5))
                                .foregroundColor(.secondary)
                        }
                    }

                    Divider().opacity(0.5)

                    SettingsToggleRow(
                        title: L("断联后自动释放虚拟屏", "Destroy Virtual Display on Disconnect"),
                        subtitle: L("拔线立即把窗口收回 Mac 主屏，防止窗口丢失", "Immediately reclaims windows to Mac when unplugged"),
                        isOn: $viewModel.autoDestroyOnDisconnect
                    )

                    Divider().opacity(0.5)

                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 10))
                            .foregroundColor(.green)
                        Text(L("DCI-P3 广色域 · 2× HiDPI 点对点高刷锁已启用", "DCI-P3 Wide Gamut · 2× HiDPI Refresh Lock Enabled"))
                            .font(.system(size: 9.5))
                            .foregroundColor(.secondary)
                    }

                    if viewModel.isVirtualActive {
                        Button(action: { viewModel.mirrorToExternalDisplay() }) {
                            HStack {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text(L("重新对齐镜像与高刷物理链路", "Re-align Mirror & Physical Refresh Link"))
                            }
                            .font(.system(size: 10.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(Color(NSColor.systemBlue).opacity(0.12))
                            .foregroundColor(Color(NSColor.systemBlue))
                            .cornerRadius(7)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
            }
        }
    }

    // MARK: - 设置 Tab 2: 交互
    private var settingsInteractionTab: some View {
        VStack(spacing: 10) {
            ControlCard {
                VStack(alignment: .leading, spacing: 9) {
                    Text(L("窗口与音频体验", "Windows & Audio"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)

                    SettingsToggleRow(
                        title: L("断联记忆窗口，重连自动归位", "Restore Windows on Reconnect"),
                        subtitle: L("插回 USB-C 后自动还原副屏上的应用窗口", "Automatically moves remembered windows back to display"),
                        isOn: $viewModel.autoRestoreWindows
                    )

                    Divider().opacity(0.5)

                    SettingsToggleRow(
                        title: L("插线保持 Mac 音频输出", "Keep Mac Audio Output"),
                        subtitle: L("拦截 DP-IN 设备自动抢占系统扬声器", "Prevents DP-IN displays from hijacking Mac audio"),
                        isOn: $viewModel.preventDpAudioHijack
                    )

                    Divider().opacity(0.5)

                    SettingsToggleRow(
                        title: L("全局快捷键", "Global Shortcuts"),
                        subtitle: L("⌃⌥→ 移至副屏 · ⌃⌥← 收回 · ⌃⌥M 瞬移 · ⌃⌥P 画中画", "⌃⌥→ To Display · ⌃⌥← To Mac · ⌃⌥M Warp · ⌃⌥P PiP"),
                        isOn: $viewModel.enableGlobalHotkeys
                    )

                    Divider().opacity(0.5)

                    SettingsToggleRow(
                        title: L("鼠标边缘防误滑阻尼墙", "Mouse Edge Barrier"),
                        subtitle: L("防止光标无意滑出主屏，按住 Option 随时穿透", "Blocks accidental edge crossing; hold Option to pass"),
                        isOn: $viewModel.enableMouseBarrier
                    )
                }
            }

            ControlCard {
                VStack(alignment: .leading, spacing: 9) {
                    Text(L("触控与手写笔", "Touch & Stylus"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)

                    SettingsToggleRow(
                        title: L("有线手写笔 / HID 触控监听", "Wired Stylus / HID Touch"),
                        subtitle: L("小米 DP-IN 固件仅开放手写笔 HID；手指触控请切无线", "Xiaomi DP-IN exposes stylus HID; use wireless for finger touch"),
                        isOn: $viewModel.enableTouchControl
                    )

                    if viewModel.enableTouchControl || viewModel.touchStatusText != "未启用" {
                        HStack {
                            Text(L("触控方向校准", "Touch Rotation"))
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary)
                            Spacer()
                            Picker("", selection: $viewModel.touchRotation) {
                                Text(L("自动匹配", "Auto")).tag(TouchRotation.auto)
                                Text("0°").tag(TouchRotation.deg0)
                                Text("90°").tag(TouchRotation.deg90)
                                Text("180°").tag(TouchRotation.deg180)
                                Text("270°").tag(TouchRotation.deg270)
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(maxWidth: 110)
                        }

                        Text(viewModel.touchStatusText)
                            .font(.system(size: 9.5))
                            .foregroundColor(viewModel.enableTouchControl ? .green : .orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider().opacity(0.5)

                    HStack {
                        SettingsToggleRow(
                            title: L("无线副屏模式 (RemoComp 可选扩展)", "Wireless Display Mode (RemoComp Optional)"),
                            subtitle: viewModel.isRemoCompInstalled
                                ? L("退出 DP-IN 后使用，支持全功能手指触控", "Stream wirelessly with full multi-touch support")
                                : L("未检测到 remocomp-host（可选，不影响有线 DP-IN）", "remocomp-host not found (optional; wired DP-IN unaffected)"),
                            isOn: Binding(
                                get: { viewModel.isWirelessMode },
                                set: { viewModel.toggleWirelessMode($0) }
                            )
                        )
                        .disabled(!viewModel.isRemoCompInstalled && !viewModel.isWirelessMode)
                    }

                    HStack(spacing: 6) {
                        Circle()
                            .fill(viewModel.isRemoCompInstalled ? Color.green : Color.secondary.opacity(0.45))
                            .frame(width: 5, height: 5)
                        TextField(L("可选：自定义 remocomp-host 路径", "Optional: custom remocomp-host path"), text: $viewModel.customRemoCompPath)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            .font(.system(size: 10))
                    }

                    if viewModel.isWirelessMode || viewModel.wirelessStatusText != "无线副屏未启动" {
                        Text(viewModel.wirelessStatusText)
                            .font(.system(size: 9.5))
                            .foregroundColor(viewModel.isWirelessMode ? .green : .orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: - 设置 Tab 3: 联动与系统
    private var settingsEcosystemTab: some View {
        VStack(spacing: 10) {
            ControlCard {
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Text(L("平板生态联动 (USB 优先)", "Device Ecosystem (USB-ADB)"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.secondary)
                        Spacer()
                        HStack(spacing: 4) {
                            Circle()
                                .fill(viewModel.isAdbInstalled ? Color.green : Color.orange)
                                .frame(width: 5, height: 5)
                            Text(viewModel.isAdbInstalled ? L("ADB 就绪", "ADB Ready") : L("未发现 ADB", "No ADB"))
                                .font(.system(size: 9.5))
                                .foregroundColor(.secondary)
                        }
                    }

                    HStack(spacing: 6) {
                        TextField(L("无线备用 IP (有线 USB 可留空)", "Optional Wi-Fi IP (blank for USB)"), text: $viewModel.adbIP)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            .font(.system(size: 10.5))

                        Button(L("探测", "Scan")) { viewModel.autoDetectAdbDevice() }
                            .font(.system(size: 10.5))

                        Button(L("电量", "Battery")) { viewModel.fetchAdbBattery() }
                            .font(.system(size: 10.5))
                    }

                    if !viewModel.batteryInfoText.isEmpty {
                        Text(viewModel.batteryInfoText)
                            .font(.system(size: 9.5))
                            .foregroundColor(.secondary)
                    }

                    Divider().opacity(0.5)

                    SettingsToggleRow(
                        title: L("Mac 锁屏/休眠同步息屏", "Sync Mac Sleep/Wake to Pad"),
                        subtitle: L("离开电脑时自动关闭平板屏幕省电", "Sends SLEEP/WAKEUP keycodes on Mac lock/wake"),
                        isOn: $viewModel.autoSleepSync
                    )

                    Divider().opacity(0.5)

                    SettingsToggleRow(
                        title: L("保持平板常亮防休眠", "Keep Pad Screen Awake"),
                        subtitle: L("充电/有线连接时阻止平板自动息屏", "Prevents tablet auto-sleep while plugged in"),
                        isOn: Binding(
                            get: { viewModel.stayAwake },
                            set: { enabled in
                                viewModel.stayAwake = enabled
                                viewModel.setStayAwake(enabled)
                            }
                        )
                    )
                }
            }

            ControlCard {
                VStack(alignment: .leading, spacing: 9) {
                    Text(L("系统与语言", "System & Language"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)

                    HStack {
                        Text(L("界面语言 / Language", "Language / 语言"))
                            .font(.system(size: 11))
                        Spacer()
                        Picker("", selection: $viewModel.appLanguage) {
                            ForEach(AppLanguage.allCases, id: \.self) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .frame(maxWidth: 145)
                    }

                    Divider().opacity(0.5)

                    SettingsToggleRow(
                        title: L("开机自启并常驻菜单栏", "Launch at Login"),
                        subtitle: L("登录 macOS 自动运行，插线即刻生效", "Starts automatically in menu bar on login"),
                        isOn: Binding(
                            get: { viewModel.launchAtLogin },
                            set: { enabled in
                                viewModel.launchAtLogin = enabled
                                viewModel.setLaunchAtLogin(enabled)
                            }
                        )
                    )
                }
            }

            // 品牌关于卡
            ControlCard(padding: 10) {
                HStack(spacing: 10) {
                    AppLogoBadge(size: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("DPInForMac")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(L("macOS 视网膜副屏 & DP-IN 控制中心 · 120Hz HiDPI", "macOS Retina DP-IN Display Hub · 120Hz HiDPI"))
                            .font(.system(size: 9.5))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
            }
        }
    }

    private func presetDisplayName(_ preset: Int) -> String {
        switch preset {
        case 0: return L("小米平板 6/7 · 11寸 2.8K", "Xiaomi Pad 6/7 · 11\" 2.8K")
        case 1: return L("Pad 6S Pro / 7 Max · 12.4寸", "Pad 6S Pro / 7 Max · 12.4\"")
        case 2: return L("Pad 6 Max · 14寸 2.8K", "Pad 6 Max · 14\" 2.8K")
        case 3: return L("Pad 9 Pro Max · 13.3寸 3.4K", "Pad 9 Pro Max · 13.3\" 3.4K")
        default: return L("通用 DP-IN / 自定义视网膜副屏", "Generic DP-IN / Custom Retina")
        }
    }
}

// MARK: - 复用 UI 组件

private struct AppLogoBadge: View {
    let size: CGFloat

    /// 预降采样 96×96px 静态缓存（支持 2×/3× Retina 显示 24pt~36pt 图标），避免常驻整套 1024px .icns 贴图
    private static let cachedBadgeIcon: NSImage? = {
        guard let src = NSApplication.shared.applicationIconImage else { return nil }
        let target = NSSize(width: 96, height: 96)
        let img = NSImage(size: target)
        img.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        src.draw(in: NSRect(origin: .zero, size: target), from: .zero, operation: .copy, fraction: 1.0)
        img.unlockFocus()
        return img
    }()

    var body: some View {
        if let icon = Self.cachedBadgeIcon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(LinearGradient(
                        gradient: Gradient(colors: [Color(red: 0.14, green: 0.30, blue: 0.78), Color(red: 0.08, green: 0.12, blue: 0.26)]),
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .frame(width: size, height: size)
                Image(systemName: "ipad.and.iphone")
                    .font(.system(size: size * 0.48, weight: .semibold))
                    .foregroundColor(.white)
            }
        }
    }
}

private struct ControlCard<Content: View>: View {
    var padding: CGFloat = 11
    let content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .background(Color(NSColor.controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Color.primary.opacity(0.07), lineWidth: 0.6)
            )
    }
}

/// 可视化双屏相对方位选择器：直观展示 Mac 主屏与 Pad 副屏的位置关系，点击四周任意槽位即可切换
private struct DualScreenArrangementView: View {
    let placement: Int   // 0: 右, 1: 左, 2: 下, 3: 上
    let isPortrait: Bool
    let isActive: Bool
    let onSelectPlacement: (Int) -> Void

    var body: some View {
        VStack(spacing: 4) {
            // 上方槽位 (tag 3)
            padSlot(tag: 3, label: L("上", "Top"), width: isPortrait ? 24 : 38, height: isPortrait ? 20 : 18)

            HStack(spacing: 8) {
                // 左侧槽位 (tag 1)
                padSlot(tag: 1, label: L("左", "Left"), width: isPortrait ? 24 : 38, height: isPortrait ? 34 : 24)

                // 中央 Mac 主屏
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(0.10))
                        .frame(width: 62, height: 38)
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .stroke(Color.primary.opacity(0.22), lineWidth: 1)
                        )
                    VStack(spacing: 1) {
                        Image(systemName: "laptopcomputer")
                            .font(.system(size: 11))
                            .foregroundColor(.primary.opacity(0.75))
                        Text("Mac")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                }

                // 右侧槽位 (tag 0)
                padSlot(tag: 0, label: L("右", "Right"), width: isPortrait ? 24 : 38, height: isPortrait ? 34 : 24)
            }

            // 下方槽位 (tag 2)
            padSlot(tag: 2, label: L("下", "Bottom"), width: isPortrait ? 24 : 38, height: isPortrait ? 20 : 18)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.035))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    @ViewBuilder
    private func padSlot(tag: Int, label: String, width: CGFloat, height: CGFloat) -> some View {
        let selected = (placement == tag)
        Button(action: { onSelectPlacement(tag) }) {
            ZStack {
                if selected {
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .fill(LinearGradient(
                            gradient: Gradient(colors: [
                                Color(NSColor.systemBlue).opacity(isActive ? 0.90 : 0.45),
                                Color(NSColor.systemIndigo).opacity(isActive ? 0.85 : 0.40)
                            ]),
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                        .frame(width: width, height: height)
                        .shadow(color: Color(NSColor.systemBlue).opacity(0.32), radius: 4, y: 1)
                    Text("Pad")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(.white)
                } else {
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                        .foregroundColor(Color.primary.opacity(0.18))
                        .frame(width: width, height: height)
                    Text(label)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundColor(.secondary.opacity(0.75))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .help("将副屏摆放在 Mac \(label)侧")
    }
}

private struct SegmentedPillBar: View {
    let options: [(Int, String)]
    @Binding var selection: Int

    var body: some View {
        HStack(spacing: 3) {
            ForEach(options, id: \.0) { value, label in
                let selected = (selection == value)
                Button(action: { selection = value }) {
                    Text(label)
                        .font(.system(size: 10, weight: selected ? .semibold : .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(selected ? Color(NSColor.systemBlue) : Color.clear)
                        .foregroundColor(selected ? .white : .secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(PlainButtonStyle())
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct ControlTileButton: View {
    let icon: String
    let title: String
    let subtitle: String
    let isActive: Bool
    let accentColor: Color
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: {
            if isEnabled { action() }
        }) {
            HStack(spacing: 9) {
                ZStack {
                    Circle()
                        .fill(isActive ? accentColor : Color.primary.opacity(0.08))
                        .frame(width: 28, height: 28)
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(isActive ? .white : .secondary)
                }

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(isEnabled ? .primary : .secondary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 9))
                        .foregroundColor(isActive ? accentColor : .secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity)
            .background(isActive ? accentColor.opacity(0.10) : Color(NSColor.controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(isActive ? accentColor.opacity(0.32) : Color.primary.opacity(0.07), lineWidth: 0.7)
            )
            .opacity(isEnabled ? 1.0 : 0.55)
        }
        .buttonStyle(PlainButtonStyle())
    }
}

private struct QuickActionPill: View {
    let icon: String
    let title: String
    let shortcut: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                HStack(spacing: 3) {
                    Image(systemName: icon)
                        .font(.system(size: 10, weight: .medium))
                    Text(title)
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundColor(.primary)

                Text(shortcut)
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.055))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(PlainButtonStyle())
        .help("\(title) (\(shortcut))")
    }
}

private struct SettingsToggleRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Toggle("", isOn: $isOn)
                .toggleStyle(SwitchToggleStyle(tint: Color(NSColor.systemBlue)))
                .labelsHidden()
        }
    }
}
