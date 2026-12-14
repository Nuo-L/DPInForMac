import Cocoa
import SwiftUI
import Combine

enum AppPage {
    case main
    case settings
}

class AppViewModel: ObservableObject {
    // MARK: - 持久化偏好 Key
    private enum PrefKey {
        static let selectedPreset = "PadPref.SelectedPreset"
        static let customWidth = "PadPref.CustomWidth"
        static let customHeight = "PadPref.CustomHeight"
        static let enableHiDPI = "PadPref.EnableHiDPI"
        static let isPortrait = "PadPref.IsPortrait"
        static let selectedRefreshRate = "PadPref.SelectedRefreshRate"
        static let selectedScaleTier = "PadPref.SelectedScaleTier"
        static let selectedPlacement = "PadPref.SelectedPlacement"
        static let enableMouseBarrier = "PadPref.EnableMouseBarrier"
        static let autoDestroyOnDisconnect = "PadPref.AutoDestroyOnDisconnect"
        static let onlyXiaomiPadDisplay = "PadPref.OnlyXiaomiPadDisplay"
        static let customDPInKeywords = "PadPref.CustomDPInKeywords"
        static let preventDpAudioHijack = "PadPref.PreventDpAudioHijack"
        static let enableGlobalHotkeys = "PadPref.EnableGlobalHotkeys"
        static let autoRestoreWindows = "PadPref.AutoRestoreWindows"
        static let useHardwareBrightness = "PadPref.UseHardwareBrightness"
        static let brightness = "PadPref.Brightness"
        static let colorTemperature = "PadPref.ColorTemperature"
        static let autoSleepSync = "PadPref.AutoSleepSync"
        static let stayAwake = "PadPref.StayAwake"
        static let adbIP = "PadPref.AdbIP"
        static let adbPort = "PadPref.AdbPort"
    }

    private var isLoadingPreferences: Bool = false
    private let shouldPersistPreferences: Bool
    var onStatusIconChanged: (() -> Void)?

    @Published var currentPage: AppPage = .main

    @Published var isVirtualActive: Bool = false
    @Published var virtualDisplayID: CGDirectDisplayID = 0
    @Published var virtualResolutionInfo: String = "未启动"
    @Published var physicalLinkSummary: String = ""
    @Published var isPhysicalLinkDegraded: Bool = false
    @Published var compactBatteryBadge: String = ""

    // 预设选择
    @Published var selectedPreset: Int = 3 { // 默认给用户选 9 Pro Max
        didSet {
            if !isLoadingPreferences {
                updateCustomDefaults()
                persist(selectedPreset, forKey: PrefKey.selectedPreset)
            }
        }
    }
    @Published var customWidth: String = "1704" {
        didSet { persist(customWidth, forKey: PrefKey.customWidth) }
    }
    @Published var customHeight: String = "1136" {
        didSet { persist(customHeight, forKey: PrefKey.customHeight) }
    }
    @Published var enableHiDPI: Bool = true {
        didSet { persist(enableHiDPI, forKey: PrefKey.enableHiDPI) }
    }

    // 🌟 能力 2: 竖屏模式
    @Published var isPortrait: Bool = false {
        didSet { persist(isPortrait, forKey: PrefKey.isPortrait) }
    }

    // 🌟 能力 3: 刷新率 (60 / 90 / 120 / 144)
    @Published var selectedRefreshRate: Double = 120.0 {
        didSet { persist(selectedRefreshRate, forKey: PrefKey.selectedRefreshRate) }
    }
    @Published var detectedMaxRefreshRate: Double = 60.0

    // 🌟 能力 4: 4 档动态缩放 (0:更多空间, 1:推荐标准, 2:大字舒适, 3:极大字)
    @Published var selectedScaleTier: Int = 1 {
        didSet { persist(selectedScaleTier, forKey: PrefKey.selectedScaleTier) }
    }

    // 🌟 能力 1: 摆放方位 (0:右侧, 1:左侧, 2:下方, 3:上方)
    @Published var selectedPlacement: Int = 0 {
        didSet { persist(selectedPlacement, forKey: PrefKey.selectedPlacement) }
    }

    // 🌟 能力 5: 亮度与独立护眼暖色温 (3000K ~ 6500K)
    @Published var displays: [DisplayInfo] = []
    @Published var selectedDisplayID: CGDirectDisplayID = CGMainDisplayID()
    @Published var brightness: Double = 1.0 {
        didSet { persistLightParamsDebounced() }
    }
    @Published var colorTemperature: Double = 6500.0 {
        didSet { persistLightParamsDebounced() }
    }
    @Published var useHardwareBrightness: Bool = false {
        didSet {
            persist(useHardwareBrightness, forKey: PrefKey.useHardwareBrightness)
            if !isLoadingPreferences {
                if useHardwareBrightness {
                    // 切到硬件背光时恢复软件亮度为 1.0（保留暖色温）
                    applySoftwareLightParams(brightnessOverride: 1.0)
                    scheduleHardwareBrightnessSend()
                } else {
                    onLightParamsChanged()
                }
            }
        }
    }

    // 🌟 能力 7: 鼠标边缘防误滑阻尼墙 (可选默认关闭)
    @Published var enableMouseBarrier: Bool = false {
        didSet {
            persist(enableMouseBarrier, forKey: PrefKey.enableMouseBarrier)
            if !isLoadingPreferences {
                syncMouseBarrierRuntimeState()
            }
        }
    }

    // 🌟 断联后自动释放虚拟屏，将副屏窗口自动收回到 Mac 主屏
    @Published var autoDestroyOnDisconnect: Bool = true {
        didSet { persist(autoDestroyOnDisconnect, forKey: PrefKey.autoDestroyOnDisconnect) }
    }

    // 🌟 多显示器安全：默认仅自动接管白名单 DP-IN 设备，防止误劫持普通 4K 显示器或投影仪
    @Published var onlyXiaomiPadDisplay: Bool = true {
        didSet {
            persist(onlyXiaomiPadDisplay, forKey: PrefKey.onlyXiaomiPadDisplay)
            if !isLoadingPreferences {
                syncPreferredExternalDisplayID()
            }
        }
    }
    @Published var customDPInKeywords: String = "" {
        didSet {
            persist(customDPInKeywords, forKey: PrefKey.customDPInKeywords)
            if !isLoadingPreferences {
                syncPreferredExternalDisplayID()
            }
        }
    }
    @Published var appLanguage: AppLanguage = AppLang.mode {
        didSet {
            AppLang.mode = appLanguage
            UserDefaults.standard.set(appLanguage.rawValue, forKey: AppLang.prefKey)
        }
    }

    // 🌟 DP-IN 音频防抢占：插线时保持 Mac 本机/耳机音频输出，防止自动切到平板喇叭
    @Published var preventDpAudioHijack: Bool = true {
        didSet {
            persist(preventDpAudioHijack, forKey: PrefKey.preventDpAudioHijack)
            if !isLoadingPreferences {
                AudioOutputGuard.shared.setEnabled(preventDpAudioHijack)
            }
        }
    }

    // 🌟 全局快捷键 (⌃⌥→/← 扔窗口 · ⌃⌥M 瞬移光标 · ⌃⌥P 画中画)
    @Published var enableGlobalHotkeys: Bool = true {
        didSet {
            persist(enableGlobalHotkeys, forKey: PrefKey.enableGlobalHotkeys)
            if !isLoadingPreferences {
                GlobalHotkeyManager.shared.setEnabled(enableGlobalHotkeys)
            }
        }
    }

    // 🌟 断联记忆副屏窗口布局，重连自动还原
    @Published var autoRestoreWindows: Bool = true {
        didSet { persist(autoRestoreWindows, forKey: PrefKey.autoRestoreWindows) }
    }

    // 🌟 开机自启 (LaunchAgent 常驻菜单栏监听 USB 副屏)
    @Published var launchAtLogin: Bool = false

    private var pipWasSuspendedByDisconnect: Bool = false
    private var hardwareBrightnessWorkItem: DispatchWorkItem?
    private var lightPersistWorkItem: DispatchWorkItem?
    private var windowSnapshotTimer: Timer?
    private var wakeRecoveryWorkItem: DispatchWorkItem?

    // 🌟 能力 9: 副屏触控控制 (通过 ADB 采集平板触控并安全映射至副屏，不与阻尼墙/物理鼠标冲突)
    private var suppressTouchControlDidSet: Bool = false
    @Published var enableTouchControl: Bool = false {
        didSet {
            if suppressTouchControlDidSet { return }
            UserDefaults.standard.set(enableTouchControl, forKey: "EnableTouchControl")
            if enableTouchControl {
                startTouchControl(promptAccessibility: true)
            } else {
                TouchControlManager.shared.stop()
                touchStatusText = "未启用"
            }
        }
    }
    @Published var touchRotation: TouchRotation = .auto
    @Published var touchStatusText: String = "未启用"
    @Published var hasAccessibilityPermission: Bool = true

    // 🌟 能力 10: 无线副屏模式 (可选扩展：运行时引用 RemoComp 的 remocomp-host，免线缆无线推流独立虚拟副屏)
    @Published var isRemoCompInstalled: Bool = false
    @Published var isWirelessMode: Bool = false
    @Published var wirelessStatusText: String = "无线副屏未启动"
    @Published var wirelessPairingCode: String = ""
    @Published var customRemoCompPath: String = UserDefaults.standard.string(forKey: "RemoCompHostPath") ?? "" {
        didSet {
            UserDefaults.standard.set(customRemoCompPath, forKey: "RemoCompHostPath")
            cachedRemoCompPathValid = false
            refreshRemoCompAvailability()
        }
    }
    private var cachedRemoCompPath: String?
    private var cachedRemoCompPathValid: Bool = false

    // 🌟 能力 8: 屏幕角落常驻画中画浮窗与实时动态帧 (macOS 12.3+ 走 SCStream 零拷贝 30fps，零主 UI 重绘)
    @Published var thumbnailImage: NSImage? = nil
    @Published var isFloatingPipEnabled: Bool = false {
        didSet {
            if isFloatingPipEnabled {
                checkScreenRecordingPermission()
                refreshDisplays()
                FloatingPipManager.shared.show(viewModel: self)
                if !FloatingPipManager.supportsZeroCopyStream {
                    updateThumbnail()
                    startPreviewTimer()
                }
            } else {
                FloatingPipManager.shared.hide()
                stopPreviewTimer()
                self.thumbnailImage = nil
            }
        }
    }
    private var previewTimer: Timer?
    private var isThumbnailCaptureInFlight: Bool = false
    private var screenChangeWorkItem: DispatchWorkItem?

    var targetExternalDisplay: DisplayInfo? {
        return DisplayManager.matchTargetExternalDisplay(
            from: displays,
            onlyXiaomiPad: onlyXiaomiPadDisplay,
            customKeywords: customDPInKeywords
        )
    }

    var hasExternalDisplay: Bool {
        return targetExternalDisplay != nil
    }

    // 🌟 屏幕录制权限 (macOS 10.15+ 安全机制：无此权限时系统仅允许截取壁纸，所有窗口透明不可见)
    @Published var hasScreenRecordingPermission: Bool = true

    func checkScreenRecordingPermission() {
        if #available(macOS 10.15, *) {
            self.hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        }
    }

    func requestScreenRecordingPermission() {
        if #available(macOS 10.15, *) {
            _ = CGRequestScreenCaptureAccess()
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // 🌟 深度 ADB 联动能力
    @Published var isAdbInstalled: Bool = false
    @Published var adbIP: String = "" {
        didSet { persist(adbIP, forKey: PrefKey.adbIP) }
    }
    @Published var adbPort: String = "5555" {
        didSet { persist(adbPort, forKey: PrefKey.adbPort) }
    }
    @Published var adbBrightness: Double = 0.7
    @Published var adbStatusText: String = ""
    @Published var batteryInfoText: String = "点击查询"
    @Published var autoSleepSync: Bool = false {
        didSet { persist(autoSleepSync, forKey: PrefKey.autoSleepSync) }
    }
    @Published var stayAwake: Bool = false {
        didSet { persist(stayAwake, forKey: PrefKey.stayAwake) }
    }

    private var workspaceObservers: [NSObjectProtocol] = []
    private var lastExternalDisplayIDs: Set<CGDirectDisplayID> = []
    private var mirrorRecoveryAttempts: Int = 0
    var userManuallyDisabled: Bool = false
    var onAutoConnectExternalDisplay: (() -> Void)?
    var onDisconnectExternalDisplay: (() -> Void)?

    private func persist(_ value: Any, forKey key: String) {
        guard shouldPersistPreferences && !isLoadingPreferences else { return }
        UserDefaults.standard.set(value, forKey: key)
    }

    /// 滑块高频调节防抖持久化：拖动期间 0 次 cfprefsd XPC，松手 250ms 后单次落盘
    private func persistLightParamsDebounced() {
        guard shouldPersistPreferences && !isLoadingPreferences else { return }
        lightPersistWorkItem?.cancel()
        let b = brightness
        let t = colorTemperature
        let work = DispatchWorkItem {
            let ud = UserDefaults.standard
            ud.set(b, forKey: PrefKey.brightness)
            ud.set(t, forKey: PrefKey.colorTemperature)
        }
        lightPersistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func loadPreferences() {
        let ud = UserDefaults.standard
        isLoadingPreferences = true
        defer { isLoadingPreferences = false }

        if ud.object(forKey: PrefKey.selectedPreset) != nil {
            selectedPreset = ud.integer(forKey: PrefKey.selectedPreset)
        }
        if let w = ud.string(forKey: PrefKey.customWidth), !w.isEmpty { customWidth = w }
        if let h = ud.string(forKey: PrefKey.customHeight), !h.isEmpty { customHeight = h }
        if ud.object(forKey: PrefKey.enableHiDPI) != nil { enableHiDPI = ud.bool(forKey: PrefKey.enableHiDPI) }
        if ud.object(forKey: PrefKey.isPortrait) != nil { isPortrait = ud.bool(forKey: PrefKey.isPortrait) }
        if ud.object(forKey: PrefKey.selectedRefreshRate) != nil {
            let hz = ud.double(forKey: PrefKey.selectedRefreshRate)
            if hz >= 60.0 { selectedRefreshRate = hz }
        }
        if ud.object(forKey: PrefKey.selectedScaleTier) != nil { selectedScaleTier = ud.integer(forKey: PrefKey.selectedScaleTier) }
        if ud.object(forKey: PrefKey.selectedPlacement) != nil { selectedPlacement = ud.integer(forKey: PrefKey.selectedPlacement) }
        if ud.object(forKey: PrefKey.enableMouseBarrier) != nil { enableMouseBarrier = ud.bool(forKey: PrefKey.enableMouseBarrier) }
        if ud.object(forKey: PrefKey.autoDestroyOnDisconnect) != nil { autoDestroyOnDisconnect = ud.bool(forKey: PrefKey.autoDestroyOnDisconnect) }
        if ud.object(forKey: PrefKey.onlyXiaomiPadDisplay) != nil { onlyXiaomiPadDisplay = ud.bool(forKey: PrefKey.onlyXiaomiPadDisplay) }
        if let kw = ud.string(forKey: PrefKey.customDPInKeywords) { customDPInKeywords = kw }
        if ud.object(forKey: PrefKey.preventDpAudioHijack) != nil { preventDpAudioHijack = ud.bool(forKey: PrefKey.preventDpAudioHijack) }
        if ud.object(forKey: PrefKey.enableGlobalHotkeys) != nil { enableGlobalHotkeys = ud.bool(forKey: PrefKey.enableGlobalHotkeys) }
        if ud.object(forKey: PrefKey.autoRestoreWindows) != nil { autoRestoreWindows = ud.bool(forKey: PrefKey.autoRestoreWindows) }
        if ud.object(forKey: PrefKey.useHardwareBrightness) != nil { useHardwareBrightness = ud.bool(forKey: PrefKey.useHardwareBrightness) }
        if ud.object(forKey: PrefKey.brightness) != nil {
            brightness = max(0.1, min(1.0, ud.double(forKey: PrefKey.brightness)))
        }
        if ud.object(forKey: PrefKey.colorTemperature) != nil {
            colorTemperature = max(3000.0, min(6500.0, ud.double(forKey: PrefKey.colorTemperature)))
        }
        if ud.object(forKey: PrefKey.autoSleepSync) != nil { autoSleepSync = ud.bool(forKey: PrefKey.autoSleepSync) }
        if ud.object(forKey: PrefKey.stayAwake) != nil { stayAwake = ud.bool(forKey: PrefKey.stayAwake) }
        if let ip = ud.string(forKey: PrefKey.adbIP) { adbIP = ip }
        if let port = ud.string(forKey: PrefKey.adbPort), !port.isEmpty { adbPort = port }
    }

    init(skipAutoSetup: Bool = false) {
        self.shouldPersistPreferences = !skipAutoSetup
        setupSleepObservers()

        if skipAutoSetup {
            return
        }

        loadPreferences()

        onAutoConnectExternalDisplay = { [weak self] in
            self?.activateAndMirrorExternalDisplay()
        }
        onDisconnectExternalDisplay = { [weak self] in
            self?.handleExternalDisplayDisconnected()
        }
        refreshLaunchAtLoginStatus()
        refreshAdbAvailability()
        refreshRemoCompAvailability()

        GlobalHotkeyManager.shared.onAction = { [weak self] action in
            self?.handleGlobalHotkey(action)
        }
        GlobalHotkeyManager.shared.setEnabled(enableGlobalHotkeys)
        AudioOutputGuard.shared.setEnabled(preventDpAudioHijack)

        // 仅在尚未记录无线 ADB IP 时异步扫描局域网中的小米平板 IP，避免无谓的启动后台工作
        if adbIP.isEmpty {
            DisplayManager.shared.scanXiaomiDeviceIP { [weak self] autoIP in
                if let autoIP = autoIP, self?.adbIP.isEmpty == true {
                    self?.adbIP = autoIP
                }
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParamsChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleBridgeSettled),
            name: Notification.Name("PadDisplayBridgeDidSettleNotification"),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleModeWarmupFinished),
            name: Notification.Name("PadDisplayModeWarmupDidFinishNotification"),
            object: nil
        )

        // 延迟到首帧 RunLoop 启动后再枚举显示器并建立虚拟副屏，确保菜单栏图标瞬时出现不阻塞
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.refreshDisplays()
            self.lastExternalDisplayIDs = self.currentExternalDisplayIDs()
            self.syncMouseBarrierRuntimeState()
            PadDisplayLog("[Probe] init async: displays=\(self.displays.map { "\($0.id)(\($0.name),main=\($0.isMain),virt=\($0.isVirtual))" }) hasExt=\(self.hasExternalDisplay) isMirroring=\(VirtualDisplayBridge.shared().isMirroring) manualOff=\(self.userManuallyDisabled)")
            if self.hasExternalDisplay && !VirtualDisplayBridge.shared().isMirroring && !self.userManuallyDisabled {
                self.activateAndMirrorExternalDisplay()
            } else {
                self.checkVirtualDisplayStatus()
            }
            if self.hasExternalDisplay {
                self.fetchAdbBattery(silent: true)
            }
            // 若外接平板已连接且用户未显式关闭触控，静默尝试自动启用副屏触控（缺权限时不弹窗打扰，仅在面板提示）
            let savedTouchPref = UserDefaults.standard.object(forKey: "EnableTouchControl") as? Bool ?? false
            if savedTouchPref && self.hasExternalDisplay {
                self.autoStartTouchControlIfPossible()
            }
        }
    }

    deinit {
        windowSnapshotTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
        for token in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }

    private func syncPreferredExternalDisplayID() {
        let targetID = targetExternalDisplay?.id ?? 0
        VirtualDisplayBridge.shared().preferredExternalDisplayID = targetID
    }

    private func syncMouseBarrierRuntimeState() {
        // 单屏（无副屏且非无线模式）时自动暂停 CGEventTap，零鼠标移动开销；接上副屏自动恢复
        let shouldRun = enableMouseBarrier && (hasExternalDisplay || isVirtualActive || isWirelessMode)
        MouseBarrierManager.shared.setEnabled(shouldRun)
    }

    private func currentExternalDisplayIDs() -> Set<CGDirectDisplayID> {
        if let target = targetExternalDisplay {
            return [target.id]
        }
        return []
    }

    @objc private func handleModeWarmupFinished() {
        refreshDisplays()
    }

    @objc private func handleBridgeSettled() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.refreshDisplays()
            self.checkVirtualDisplayStatus()
            self.reapplySavedLightIfNeeded()
        }
    }

    @objc private func handleScreenParamsChanged() {
        let bridge = VirtualDisplayBridge.shared()
        PadDisplayLog("[Probe] handleScreenParamsChanged: isConfiguring=\(bridge.isConfiguring) isActive=\(bridge.isActive) isMirroring=\(bridge.isMirroring) virtID=\(bridge.currentDisplayID)")
        screenChangeWorkItem?.cancel()
        let delay: TimeInterval = bridge.isConfiguring ? 0.55 : 0.05
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let b = VirtualDisplayBridge.shared()
            if b.isConfiguring {
                PadDisplayLog("[Probe] handleScreenParamsChanged deferred: still configuring")
                return
            }
            DisplayManager.shared.invalidateDisplayCache()
            self.refreshDisplays()
            self.processExternalDisplayChanges(
                currentExternalIDs: self.currentExternalDisplayIDs(),
                isBridgeActiveAndUnmirrored: b.isActive && !b.isMirroring
            )
            self.checkVirtualDisplayStatus()
        }
        screenChangeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func processExternalDisplayChanges(currentExternalIDs: Set<CGDirectDisplayID>, isBridgeActiveAndUnmirrored: Bool = false) {
        let newlyAdded = currentExternalIDs.subtracting(lastExternalDisplayIDs)
        let wasConnected = !lastExternalDisplayIDs.isEmpty
        PadDisplayLog("[Probe] processExternalDisplayChanges: old=\(lastExternalDisplayIDs) current=\(currentExternalIDs) newlyAdded=\(newlyAdded) manualOff=\(userManuallyDisabled) bridgeBroken=\(isBridgeActiveAndUnmirrored) recoveryAttempts=\(mirrorRecoveryAttempts)")
        if currentExternalIDs.isEmpty {
            userManuallyDisabled = false
            mirrorRecoveryAttempts = 0
        } else if !newlyAdded.isEmpty {
            userManuallyDisabled = false
            mirrorRecoveryAttempts = 0
        }
        lastExternalDisplayIDs = currentExternalIDs

        if wasConnected && currentExternalIDs.isEmpty {
            onDisconnectExternalDisplay?()
        } else if !newlyAdded.isEmpty && !userManuallyDisabled {
            onAutoConnectExternalDisplay?()
        } else if isBridgeActiveAndUnmirrored && !currentExternalIDs.isEmpty && !userManuallyDisabled && mirrorRecoveryAttempts < 3 {
            mirrorRecoveryAttempts += 1
            PadDisplayLog("[Probe] Recovering dropped mirror (attempt \(mirrorRecoveryAttempts)/3)")
            onAutoConnectExternalDisplay?()
        }
    }

    func handleExternalDisplayDisconnected() {
        let bridge = VirtualDisplayBridge.shared()
        PadDisplayLog("[Probe] handleExternalDisplayDisconnected: autoDestroy=\(autoDestroyOnDisconnect) isActive=\(bridge.isActive) wireless=\(isWirelessMode)")

        // 1. 拔线时自动停止副屏触控监听与周期窗口快照，并暂挂画中画/阻尼墙（保留用户开关，重连自动恢复）
        stopWindowSnapshotTimer()
        if TouchControlManager.shared.isRunning {
            TouchControlManager.shared.stop()
            touchStatusText = "副屏已断开，已暂停"
        }
        if isFloatingPipEnabled {
            pipWasSuspendedByDisconnect = true
            FloatingPipManager.shared.hide()
        }
        if !isWirelessMode {
            MouseBarrierManager.shared.setEnabled(false)
        }
        compactBatteryBadge = ""

        if autoDestroyOnDisconnect && bridge.isActive && !isWirelessMode {
            bridge.destroyCurrentDisplay()
            self.isVirtualActive = false
            checkVirtualDisplayStatus()
            refreshDisplays()
        }
        onStatusIconChanged?()
    }

    var detectedRemoCompPath: String? {
        if cachedRemoCompPathValid {
            return cachedRemoCompPath
        }
        let found = RemoCompWirelessManager.findHostExecutable(customPath: customRemoCompPath)
        cachedRemoCompPath = found
        cachedRemoCompPathValid = true
        return found
    }

    func toggleWirelessMode(_ enabled: Bool) {
        if !enabled {
            isWirelessMode = false
            RemoCompWirelessManager.shared.stop()
            wirelessPairingCode = ""
            wirelessStatusText = "无线副屏未启动"
            return
        }

        let bridge = VirtualDisplayBridge.shared()
        var targetDisplayID = bridge.currentDisplayID
        if !bridge.isActive || targetDisplayID == 0 {
            let w = UInt32(customWidth) ?? 1704
            let h = UInt32(customHeight) ?? 1136
            let preset = MiPadPreset(rawValue: selectedPreset) ?? .nineProMax
            var newID: CGDirectDisplayID = 0
            let ok = bridge.createDisplay(
                with: preset,
                customLogicalWidth: w,
                customLogicalHeight: h,
                hiDPI: enableHiDPI,
                refreshRate: selectedRefreshRate,
                isPortrait: isPortrait,
                placement: DisplayPlacement(rawValue: selectedPlacement) ?? .right,
                outDisplayID: &newID
            )
            guard ok, newID != 0 else {
                isWirelessMode = false
                wirelessStatusText = "创建无线虚拟副屏失败"
                return
            }
            targetDisplayID = newID
            self.isVirtualActive = true
            checkVirtualDisplayStatus()
            refreshDisplays()
        }

        isWirelessMode = true
        RemoCompWirelessManager.shared.onStatusUpdate = { [weak self] running, code, status in
            guard let self = self else { return }
            self.isWirelessMode = running
            self.wirelessPairingCode = code
            self.wirelessStatusText = status
        }
        let logical = bridge.logicalSize
        RemoCompWirelessManager.shared.start(
            displayID: targetDisplayID,
            width: Int(max(1280, logical.width)),
            height: Int(max(800, logical.height)),
            fps: selectedRefreshRate,
            customExecutablePath: customRemoCompPath
        )
    }

    func activateAndMirrorExternalDisplay() {
        let bridge = VirtualDisplayBridge.shared()
        syncPreferredExternalDisplayID()
        PadDisplayLog("[Probe] activateAndMirrorExternalDisplay: hasExt=\(hasExternalDisplay) isActive=\(bridge.isActive) isMirroring=\(bridge.isMirroring) preferredExt=\(bridge.preferredExternalDisplayID)")
        guard hasExternalDisplay, !bridge.isMirroring else { return }
        if bridge.isActive {
            self.isVirtualActive = bridge.mirrorToExternalDisplay()
        } else {
            self.isVirtualActive = true
            let w = UInt32(customWidth) ?? 1704
            let h = UInt32(customHeight) ?? 1136
            let preset = MiPadPreset(rawValue: selectedPreset) ?? .nineProMax
            var newID: CGDirectDisplayID = 0
            let success = bridge.createDisplay(
                with: preset,
                customLogicalWidth: w,
                customLogicalHeight: h,
                hiDPI: enableHiDPI,
                refreshRate: selectedRefreshRate,
                isPortrait: isPortrait,
                placement: DisplayPlacement(rawValue: selectedPlacement) ?? .right,
                outDisplayID: &newID
            )
            if success {
                self.selectedDisplayID = newID
                if selectedScaleTier != 1 {
                    _ = bridge.switchScaleTier(selectedScaleTier)
                }
            } else {
                self.isVirtualActive = false
            }
        }
        checkVirtualDisplayStatus()
        refreshDisplays()
        syncMouseBarrierRuntimeState()

        if pipWasSuspendedByDisconnect && isFloatingPipEnabled {
            pipWasSuspendedByDisconnect = false
            FloatingPipManager.shared.show(viewModel: self)
        }
        reapplySavedLightIfNeeded()
        fetchAdbBattery(silent: true)
        startWindowSnapshotTimer()

        if autoRestoreWindows && !WindowWorkspaceManager.shared.lastSecondarySnapshot.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self = self, self.isVirtualActive, let bounds = self.secondaryDisplayBounds() else { return }
                _ = WindowWorkspaceManager.shared.restoreWindows(to: bounds)
            }
        }

        let savedTouchPref = UserDefaults.standard.object(forKey: "EnableTouchControl") as? Bool ?? false
        if savedTouchPref && !enableTouchControl {
            autoStartTouchControlIfPossible()
        }
    }

    func refreshDisplays() {
        let active = DisplayManager.shared.getActiveDisplays()
        if self.displays != active {
            self.displays = active
        }
        
        let bridge = VirtualDisplayBridge.shared()
        let virtualID = bridge.currentDisplayID
        syncPreferredExternalDisplayID()

        // 🌟 修复核心痛点: 默认永远锁定外接小米平板，绝不默认作用于 Mac 主屏！
        var newSelectedID = self.selectedDisplayID
        if let externalPad = targetExternalDisplay {
            newSelectedID = externalPad.id
        } else if virtualID != 0 {
            newSelectedID = virtualID
        } else if let nonMain = active.first(where: { !$0.isMain }) {
            newSelectedID = nonMain.id
        } else if let first = active.first {
            newSelectedID = first.id
        }
        if self.selectedDisplayID != newSelectedID {
            self.selectedDisplayID = newSelectedID
        }

        // 检测外接副屏支持的最大刷新率
        if let pad = targetExternalDisplay {
            if self.detectedMaxRefreshRate != pad.maxRefreshRate {
                self.detectedMaxRefreshRate = pad.maxRefreshRate
            }
        }

        if isFloatingPipEnabled && FloatingPipManager.supportsZeroCopyStream {
            FloatingPipManager.shared.updateStreamTarget(
                displayID: FloatingPipManager.shared.resolveTargetDisplayID(from: self)
            )
        }
    }

    func checkVirtualDisplayStatus() {
        let bridge = VirtualDisplayBridge.shared()
        // 🌟 开关状态唯一判定：副屏是否正在镜像虚拟屏 (坚决杜绝反复横跳)
        let mirroring = bridge.isMirroring
        if self.isVirtualActive != mirroring {
            self.isVirtualActive = mirroring
        }
        let virtID = bridge.currentDisplayID
        if self.virtualDisplayID != virtID {
            self.virtualDisplayID = virtID
        }
        let portrait = bridge.isPortrait
        if self.isPortrait != portrait {
            self.isPortrait = portrait
        }
        if mirroring {
            mirrorRecoveryAttempts = 0
        }

        let newInfo: String
        if bridge.isActive {
            let logSize = bridge.logicalSize
            let mirrorInfo = mirroring ? "🎉 已自动镜像到副屏" : (hasExternalDisplay ? "未开启映射" : "无外接副屏")
            let hzStr = "\(Int(bridge.currentRefreshRate.rounded()))Hz"
            let orientStr = portrait ? "竖屏" : "横屏"
            newInfo = "\(Int(logSize.width)) × \(Int(logSize.height)) [\(orientStr) · \(hzStr) · \(mirrorInfo)]"
        } else {
            newInfo = "未启动"
        }
        if self.virtualResolutionInfo != newInfo {
            self.virtualResolutionInfo = newInfo
        }

        // 实时探测物理 DP-IN 真实像素与真实刷新率，杜绝「UI 写 120Hz 实际物理 60Hz 拉伸」的虚标
        if mirroring {
            let physPx = bridge.physicalLinkPixelSize
            let physHz = bridge.physicalLinkRefreshRate
            let summary: String
            if physPx.width > 0 && physPx.height > 0 && physHz > 0 {
                summary = "物理 DP \(Int(physPx.width))×\(Int(physPx.height)) @ \(Int(physHz.rounded()))Hz"
            } else {
                summary = "物理 DP 镜像中"
            }
            if self.physicalLinkSummary != summary {
                self.physicalLinkSummary = summary
            }
            let degraded = (selectedRefreshRate >= 90.0 && physHz > 0 && physHz < selectedRefreshRate - 5.0)
            if self.isPhysicalLinkDegraded != degraded {
                self.isPhysicalLinkDegraded = degraded
            }
        } else {
            if !self.physicalLinkSummary.isEmpty { self.physicalLinkSummary = "" }
            if self.isPhysicalLinkDegraded { self.isPhysicalLinkDegraded = false }
        }

        if isFloatingPipEnabled && !pipWasSuspendedByDisconnect {
            FloatingPipManager.shared.syncStatus(isVirtualActive: self.isVirtualActive, hasExternalDisplay: self.hasExternalDisplay)
            FloatingPipManager.shared.updateAspectRatio(isPortrait: self.isPortrait)
            if FloatingPipManager.supportsZeroCopyStream {
                FloatingPipManager.shared.updateStreamTarget(
                    displayID: FloatingPipManager.shared.resolveTargetDisplayID(from: self)
                )
            } else {
                startPreviewTimer()
            }
        } else if !isFloatingPipEnabled {
            stopPreviewTimer()
            if self.thumbnailImage != nil {
                self.thumbnailImage = nil
            }
        }
        syncMouseBarrierRuntimeState()
        onStatusIconChanged?()
    }

    private func updateCustomDefaults() {
        switch selectedPreset {
        case 0:
            customWidth = "1440"
            customHeight = "900"
        case 1:
            customWidth = "1600"
            customHeight = "1068"
        case 2:
            customWidth = "1680"
            customHeight = "1050"
        case 3: // 9 Pro Max
            customWidth = "1704"
            customHeight = "1136"
        default:
            break
        }
    }

    func toggleVirtualDisplay() {
        let bridge = VirtualDisplayBridge.shared()
        PadDisplayLog("[Probe] toggleVirtualDisplay: isActive=\(bridge.isActive) isMirroring=\(bridge.isMirroring) hasExt=\(hasExternalDisplay)")
        if bridge.isMirroring {
            // 当前处于镜像映射状态，点击关闭：仅解除副屏镜像，保留底层虚拟屏
            // 绝不触发 AMD GPU 显卡显示链路重训，Mac 内置屏幕 0 次黑屏！
            self.userManuallyDisabled = true
            self.isVirtualActive = false
            _ = bridge.unmirrorExternalDisplay()
            checkVirtualDisplayStatus()
            refreshDisplays()
        } else if bridge.isActive {
            // 虚拟屏已就绪，点击开启：单步恢复外部平板镜像，0 销毁 0 黑屏！
            self.userManuallyDisabled = false
            self.isVirtualActive = true
            _ = bridge.mirrorToExternalDisplay()
            checkVirtualDisplayStatus()
            refreshDisplays()
        } else {
            // 首次启动：一次性单次原子创建
            self.userManuallyDisabled = false
            self.isVirtualActive = true
            let w = UInt32(customWidth) ?? 1704
            let h = UInt32(customHeight) ?? 1136
            let preset = MiPadPreset(rawValue: selectedPreset) ?? .nineProMax

            var newID: CGDirectDisplayID = 0
            let success = bridge.createDisplay(
                with: preset,
                customLogicalWidth: w,
                customLogicalHeight: h,
                hiDPI: enableHiDPI,
                refreshRate: selectedRefreshRate,
                isPortrait: isPortrait,
                placement: DisplayPlacement(rawValue: selectedPlacement) ?? .right,
                outDisplayID: &newID
            )

            if success {
                self.selectedDisplayID = newID
                checkVirtualDisplayStatus()
                refreshDisplays()
            } else {
                self.isVirtualActive = false
            }
        }
    }

    // 🌟 能力 4: 切换缩放档位
    func changeScaleTier(_ tier: Int) {
        selectedScaleTier = tier
        let bridge = VirtualDisplayBridge.shared()
        if bridge.isActive {
            _ = bridge.switchScaleTier(tier)
            checkVirtualDisplayStatus()
        }
    }

    // 🌟 能力 2: 切换横竖屏
    func toggleOrientation() {
        isPortrait.toggle()
        let bridge = VirtualDisplayBridge.shared()
        if bridge.isActive {
            _ = bridge.setOrientationPortrait(isPortrait)
            checkVirtualDisplayStatus()
            refreshDisplays()
        }
    }

    // 🌟 能力 1: 调整方位摆放
    func changePlacement(_ placement: Int) {
        selectedPlacement = placement
        let bridge = VirtualDisplayBridge.shared()
        if bridge.isActive {
            let pos = DisplayPlacement(rawValue: placement) ?? .right
            _ = bridge.arrange(pos)
        }
    }

    /// 当用户在设置页切换平板型号或目标刷新率时，若虚拟屏已激活则热更新配置
    func applyPresetOrRefreshRateChange() {
        let bridge = VirtualDisplayBridge.shared()
        guard bridge.isActive else { return }
        let w = UInt32(customWidth) ?? 1704
        let h = UInt32(customHeight) ?? 1136
        let preset = MiPadPreset(rawValue: selectedPreset) ?? .nineProMax
        let placement = DisplayPlacement(rawValue: selectedPlacement) ?? .right
        _ = bridge.createDisplay(
            with: preset,
            customLogicalWidth: w,
            customLogicalHeight: h,
            hiDPI: enableHiDPI,
            refreshRate: selectedRefreshRate,
            isPortrait: isPortrait,
            placement: placement,
            outDisplayID: nil
        )
        if selectedScaleTier != 1 {
            _ = bridge.switchScaleTier(selectedScaleTier)
        }
        checkVirtualDisplayStatus()
        refreshDisplays()
        let savedTouchPref = UserDefaults.standard.object(forKey: "EnableTouchControl") as? Bool ?? true
        if savedTouchPref && !enableTouchControl {
            autoStartTouchControlIfPossible()
        }
    }

    // 🌟 能力 5: 调节亮度与护眼色温
    func onLightParamsChanged() {
        if useHardwareBrightness {
            // 硬件背光模式：亮度走 USB-ADB 物理背光，软件 Gamma 仅保留护眼暖色温
            applySoftwareLightParams(brightnessOverride: 1.0)
            scheduleHardwareBrightnessSend()
        } else {
            applySoftwareLightParams(brightnessOverride: nil)
        }
    }

    private func applySoftwareLightParams(brightnessOverride: Double?) {
        let effectiveBrightness = Float(brightnessOverride ?? brightness)
        let bridge = VirtualDisplayBridge.shared()
        let virtualID = bridge.currentDisplayID
        let mirroredID = bridge.mirroredTargetDisplayID

        // 作用于当前选定的目标屏幕
        DisplayManager.shared.setSoftwareBrightnessAndTemperature(
            for: selectedDisplayID,
            brightness: effectiveBrightness,
            tempK: Float(colorTemperature)
        )

        // 🌟 核心同步: 如果处于镜像状态，双向联动作用于物理副屏，确保小米平板必定变暗/变暖
        if selectedDisplayID == virtualID && mirroredID != 0 {
            DisplayManager.shared.setSoftwareBrightnessAndTemperature(
                for: mirroredID,
                brightness: effectiveBrightness,
                tempK: Float(colorTemperature)
            )
        } else if selectedDisplayID == mirroredID && virtualID != 0 {
            DisplayManager.shared.setSoftwareBrightnessAndTemperature(
                for: virtualID,
                brightness: effectiveBrightness,
                tempK: Float(colorTemperature)
            )
        }
    }

    private func reapplySavedLightIfNeeded() {
        if colorTemperature < 6450.0 || (!useHardwareBrightness && brightness < 0.99) {
            onLightParamsChanged()
        }
    }

    private func scheduleHardwareBrightnessSend() {
        hardwareBrightnessWorkItem?.cancel()
        let level = brightness
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            DisplayManager.shared.setAdbBrightness(ip: self.adbIP, port: self.adbPort, level: level) { [weak self] ok, msg in
                if !ok {
                    self?.adbStatusText = msg
                }
            }
        }
        hardwareBrightnessWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    func resetBrightnessAndTemp() {
        brightness = 1.0
        colorTemperature = 6500.0
        let bridge = VirtualDisplayBridge.shared()
        DisplayManager.shared.restoreDisplayBrightness(for: selectedDisplayID)
        if bridge.mirroredTargetDisplayID != 0 {
            DisplayManager.shared.restoreDisplayBrightness(for: bridge.mirroredTargetDisplayID)
        }
        if useHardwareBrightness {
            scheduleHardwareBrightnessSend()
        }
    }

    // 🌟 自动扫描探测局域网内的小米平板设备
    func autoDetectAdbDevice() {
        adbStatusText = "正在扫描局域网中的小米设备..."
        DisplayManager.shared.scanXiaomiDeviceIP { [weak self] detectedIP in
            guard let self = self else { return }
            if let detectedIP = detectedIP {
                self.adbIP = detectedIP
                self.adbStatusText = "已自动匹配到小米平板 IP: \(detectedIP)"
                self.fetchAdbBattery()
            } else {
                self.adbStatusText = "未在本地网络发现小米设备，请检查是否处于同一局域网"
            }
        }
    }

    // 🌟 能力 8: 画中画实时缩略图定时器 (仅旧系统 macOS < 12.3 降级使用，带在途去重防并发堆积)
    func startPreviewTimer() {
        guard !FloatingPipManager.supportsZeroCopyStream else { return }
        stopPreviewTimer()
        updateThumbnail()
        let interval: TimeInterval = isFloatingPipEnabled ? 0.35 : 1.2
        previewTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.updateThumbnail()
        }
    }

    func stopPreviewTimer() {
        previewTimer?.invalidate()
        previewTimer = nil
    }

    func updateThumbnail() {
        guard isFloatingPipEnabled, !isThumbnailCaptureInFlight else { return }
        let bridge = VirtualDisplayBridge.shared()
        let targetID = FloatingPipManager.shared.resolveTargetDisplayID(from: self)
        guard targetID != 0 else { return }

        isThumbnailCaptureInFlight = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var img = bridge.captureThumbnail(forDisplay: targetID, maxDimension: 450)

            // 如果主控虚拟屏尚未就绪，尝试从目标物理屏抓取
            if img == nil && bridge.mirroredTargetDisplayID != 0 {
                img = bridge.captureThumbnail(forDisplay: bridge.mirroredTargetDisplayID, maxDimension: 450)
            }

            DispatchQueue.main.async {
                self.isThumbnailCaptureInFlight = false
                if let validImg = img {
                    FloatingPipManager.shared.updateFallbackThumbnail(validImg)
                }
            }
        }
    }

    func mirrorToExternalDisplay() {
        let bridge = VirtualDisplayBridge.shared()
        _ = bridge.mirrorToExternalDisplay()
        checkVirtualDisplayStatus()
    }

    func refreshRemoCompAvailability() {
        let custom = customRemoCompPath
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = RemoCompWirelessManager.findHostExecutable(customPath: custom)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.cachedRemoCompPath = found
                self.cachedRemoCompPathValid = true
                self.isRemoCompInstalled = (found != nil)
            }
        }
    }

    func refreshAdbAvailability() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let installed = DisplayManager.shared.isAdbAvailable()
            DispatchQueue.main.async {
                self?.isAdbInstalled = installed
            }
        }
    }

    // 🌟 深度 ADB 联动逻辑（有线插线时自动优先走 USB-C ADB SmartSocket，免填 Wi-Fi IP！）
    func fetchAdbBattery(silent: Bool = false) {
        if !silent {
            batteryInfoText = "正在查询平板电量..."
        }
        DisplayManager.shared.fetchBatteryInfo(ip: adbIP, port: adbPort) { [weak self] info in
            guard let self = self else { return }
            if let info = info {
                let icon = info.isCharging ? "⚡️" : "🔋"
                let statusStr = info.isCharging ? "⚡️ 充电中" : "🔋 电池供电"
                self.batteryInfoText = "\(statusStr) \(info.level)%  ·  \(String(format: "%.1f", info.temperatureC))°C"
                self.compactBatteryBadge = "\(icon) \(info.level)% · \(Int(info.temperatureC.rounded()))°C"
                self.isAdbInstalled = true
            } else if !silent {
                self.batteryInfoText = self.isAdbInstalled
                    ? "未检测到平板 ADB（插 USB 开启调试或填写无线 IP）"
                    : "未安装 adb 工具 (需 brew install android-platform-tools)"
            }
        }
    }

    func toggleTabletScreenPower() {
        DisplayManager.shared.toggleTabletScreen(ip: adbIP, port: adbPort) { [weak self] ok, msg in
            self?.adbStatusText = ok ? "已发送锁屏/亮屏指令" : msg
        }
    }

    func setStayAwake(_ enabled: Bool) {
        DisplayManager.shared.setStayAwake(ip: adbIP, port: adbPort, enabled: enabled) { [weak self] ok, msg in
            if ok {
                self?.adbStatusText = enabled ? "已开启平板屏幕常亮" : "已恢复默认超时锁屏"
            } else {
                self?.adbStatusText = msg
            }
        }
    }

    func sendAdbBrightness() {
        adbStatusText = "正在发送物理亮度..."
        DisplayManager.shared.setAdbBrightness(ip: adbIP, port: adbPort, level: adbBrightness) { [weak self] success, message in
            self?.adbStatusText = message
        }
    }

    private func setupSleepObservers() {
        // Mac 锁屏息屏联动 (显式发送 SLEEP/WAKEUP；有线模式直接走 USB-ADB，无需填写 IP)
        let sleepToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.autoSleepSync else { return }
            DisplayManager.shared.sleepTabletScreen(ip: self.adbIP, port: self.adbPort) { _, _ in }
        }

        let wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            if self.autoSleepSync {
                DisplayManager.shared.wakeTabletScreen(ip: self.adbIP, port: self.adbPort) { _, _ in }
            }
            self.schedulePostWakeRecovery()
        }

        let sysWakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.schedulePostWakeRecovery()
        }

        workspaceObservers = [sleepToken, wakeToken, sysWakeToken]
    }

    private func schedulePostWakeRecovery() {
        guard shouldPersistPreferences else { return }
        wakeRecoveryWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            DisplayManager.shared.invalidateDisplayCache()
            self.refreshDisplays()
            let bridge = VirtualDisplayBridge.shared()
            if self.hasExternalDisplay && !self.userManuallyDisabled {
                if !bridge.isMirroring || self.isPhysicalLinkDegraded {
                    PadDisplayLog("[Probe] Post-wake recovery triggered: mirroring=\(bridge.isMirroring) degraded=\(self.isPhysicalLinkDegraded)")
                    self.activateAndMirrorExternalDisplay()
                } else {
                    self.reapplySavedLightIfNeeded()
                }
                self.fetchAdbBattery(silent: true)
            }
            self.checkVirtualDisplayStatus()
        }
        wakeRecoveryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    // MARK: - 🌟 窗口跨屏、光标瞬移与全局快捷键

    func moveFocusedWindowToPad() {
        guard let secBounds = secondaryDisplayBounds() else { return }
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        _ = WindowWorkspaceManager.shared.moveFocusedWindow(to: secBounds, from: mainBounds)
    }

    func moveFocusedWindowToMac() {
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let secBounds = secondaryDisplayBounds() ?? mainBounds
        _ = WindowWorkspaceManager.shared.moveFocusedWindow(to: mainBounds, from: secBounds)
    }

    func teleportCursor() {
        guard let secBounds = secondaryDisplayBounds() else { return }
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        WindowWorkspaceManager.teleportCursorBetween(primaryBounds: mainBounds, secondaryBounds: secBounds)
    }

    private func handleGlobalHotkey(_ action: PadGlobalHotkeyAction) {
        switch action {
        case .moveWindowToPad:
            moveFocusedWindowToPad()
        case .moveWindowToMac:
            moveFocusedWindowToMac()
        case .togglePip:
            isFloatingPipEnabled.toggle()
        case .teleportCursor:
            teleportCursor()
        }
    }

    private func startWindowSnapshotTimer() {
        stopWindowSnapshotTimer()
        guard autoRestoreWindows else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            guard let self = self, self.autoRestoreWindows, self.isVirtualActive,
                  let bounds = self.secondaryDisplayBounds() else { return }
            WindowWorkspaceManager.shared.snapshotWindowsAsync(in: bounds)
        }
        timer.tolerance = 6.0 // 开启 macOS Timer Coalescing，大幅降低 CPU idle wakeups
        windowSnapshotTimer = timer
    }

    private func stopWindowSnapshotTimer() {
        windowSnapshotTimer?.invalidate()
        windowSnapshotTimer = nil
    }

    func openSystemDisplaySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.displays") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 🌟 开机自启 (LaunchAgent)

    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.user.PadDisplayBar.plist")
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLogin = FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let fm = FileManager.default
        let uid = getuid()
        let plistPath = launchAgentURL.path
        if enabled {
            let dir = launchAgentURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let appExec = Bundle.main.executablePath ?? "/Applications/PadDisplayBar.app/Contents/MacOS/PadDisplayBar"
            let plist: [String: Any] = [
                "Label": "com.user.PadDisplayBar",
                "ProgramArguments": [appExec],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: launchAgentURL)
            }
            DispatchQueue.global(qos: .utility).async {
                _ = DisplayManager.shared.runProcessWithTimeout(
                    executable: "/bin/launchctl",
                    arguments: ["bootstrap", "gui/\(uid)", plistPath],
                    timeout: 2.0
                )
            }
            launchAtLogin = fm.fileExists(atPath: plistPath)
        } else {
            DispatchQueue.global(qos: .utility).async {
                _ = DisplayManager.shared.runProcessWithTimeout(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", "gui/\(uid)", plistPath],
                    timeout: 2.0
                )
            }
            try? fm.removeItem(at: launchAgentURL)
            launchAtLogin = false
        }
    }

    // MARK: - 🌟 副屏触控控制

    func secondaryDisplayBounds() -> CGRect? {
        let bridge = VirtualDisplayBridge.shared()
        if bridge.isActive && bridge.currentDisplayID != 0 {
            let bounds = CGDisplayBounds(bridge.currentDisplayID)
            if !bounds.isEmpty {
                return bounds
            }
        }
        let mainID = CGMainDisplayID()
        if let ext = displays.first(where: { $0.id != mainID }) {
            let bounds = CGDisplayBounds(ext.id)
            if !bounds.isEmpty {
                return bounds
            }
        }
        return nil
    }

    func openAccessibilitySettings() {
        _ = TouchControlManager.shared.hasAccessibilityPermission(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func setEnableTouchControlSilently(_ value: Bool) {
        suppressTouchControlDidSet = true
        enableTouchControl = value
        suppressTouchControlDidSet = false
    }

    func autoStartTouchControlIfPossible() {
        if TouchControlManager.shared.isRunning {
            return
        }
        let trusted = TouchControlManager.shared.hasAccessibilityPermission(prompt: false)
        self.hasAccessibilityPermission = trusted
        if !trusted {
            setEnableTouchControlSilently(false)
            touchStatusText = "需在「系统设置 -> 辅助功能」授权后启用触控"
            PadDisplayLog("[Touch] autoStart skipped: Accessibility permission not granted")
            return
        }
        setEnableTouchControlSilently(true)
        startTouchControl(promptAccessibility: false)
    }

    func startTouchControl(promptAccessibility: Bool = true) {
        self.hasAccessibilityPermission = TouchControlManager.shared.hasAccessibilityPermission(prompt: false)
        TouchControlManager.shared.start(
            adbIP: adbIP,
            adbPort: adbPort,
            promptAccessibility: promptAccessibility,
            rotationProvider: { [weak self] in
                self?.touchRotation ?? .auto
            },
            targetBoundsProvider: { [weak self] in
                self?.secondaryDisplayBounds()
            },
            statusCallback: { [weak self] stillRunning, message in
                guard let self = self else { return }
                self.hasAccessibilityPermission = TouchControlManager.shared.hasAccessibilityPermission(prompt: false)
                self.touchStatusText = message
                if !stillRunning && self.enableTouchControl {
                    self.setEnableTouchControlSilently(false)
                    self.touchStatusText = message
                }
            }
        )
    }
}
