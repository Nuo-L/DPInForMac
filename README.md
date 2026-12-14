<p align="center">
  <img src="Assets/AppIcon.png" width="128" height="128" alt="PadDisplayBar App Icon" />
</p>

<h1 align="center">PadDisplayBar</h1>

<p align="center">
  <strong>专为小米平板（USB-C DP-IN）与 macOS 打造的 120Hz 视网膜副屏控制中心</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-11.0%2B-000000?logo=apple" alt="macOS 11.0+" />
  <img src="https://img.shields.io/badge/Swift%20%2B%20ObjC%2FC-O3%20%2B%20WMO-F05138?logo=swift" alt="Swift + ObjC/C" />
  <img src="https://img.shields.io/badge/Display-HiDPI%20120Hz%2F144Hz-0A84FF" alt="HiDPI 120Hz/144Hz" />
  <img src="https://img.shields.io/badge/Tests-123%2F123%20Passing-34C759" alt="Tests 123/123 Passing" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License: MIT" /></a>
</p>

---

## 📖 项目简介

**PadDisplayBar** 是一款极致轻量（待机物理内存 **~7.3 MB**，CPU **0.0%**）的 macOS 菜单栏常驻应用，专为将 **小米平板（Pad 9 Pro Max / Pad 6 / 7 / 6S Pro / 6 Max）** 通过 **USB-C DP-IN 有线直连** 或 **RemoComp 无线推流** 变为 Mac 视网膜高刷副屏而设计。

它直接基于 macOS 底层 `CoreGraphics`、`CGVirtualDisplay`、`ScreenCaptureKit`、`CoreAudio`、`IOKit (IOHIDManager)`、Carbon `RegisterEventHotKey`、BSD 内核 `sysctl` 与原生 ADB SmartSocket 协议构建，彻底解决 macOS 外接安卓平板时常见的 **模糊 LoDPI、降频 60Hz、拔线窗口丢失、DP 音频被平板抢占、菜单栏卡顿** 等痛点。

---

## ✨ 核心功能

### 1. 视网膜 HiDPI 虚拟副屏与 120Hz/144Hz 物理链路锁定
- **精准预设与广色域**：内置小米平板 9 Pro Max (`3408×2272` 3:2)、11 寸 (`2880×1800`)、12.4 寸 (`3200×2136`)、14 寸及自定义分辨率预设，注入 DCI-P3 D65 广色域基色坐标。
- **物理 DP-IN 自动对齐**：插线自动识别 `MI DISPLAY`、匹配物理 `2× HiDPI @ 120Hz` 模式并建立虚拟屏镜像；若链路被系统降频至 60Hz，菜单栏图标与主面板会实时弹出降频告警并提供一键 **「锁定高刷」**。
- **多显示器安全保护**：默认仅自动接管小米平板（`MI DISPLAY`），绝不误劫持桌面 4K 显示器或投影仪。
- **零黑屏热切换**：支持 4 档视网膜缩放（更多空间 / 标准 / 大字 / 超大）、4 方位可视化摆放（右 / 左 / 下 / 上）、横竖屏切换与刷新率切换（60 / 90 / 120 / 144Hz）。

### 2. macOS 控制中心风格菜单与自定义矢量图标
- **可视化双屏排布舞台**：主面板直观呈现 Mac 与 Pad 的相对位置，点击四周槽位即可实时调整副屏方位。
- **动态矢量菜单栏图标**：纯 CoreGraphics 模板图标，自动适配浅色/深色菜单栏，实时反映横/竖屏、点亮/待机、60Hz 降频告警点与无线推流波纹；**右键菜单栏图标**可一键开关镜像、旋转、扔窗口、画中画与阻尼墙。

### 3. 窗口跨屏速递、断联记忆恢复与全局快捷键
- **Carbon 零 CPU 全局快捷键**：
  - `⌃⌥→`：将当前聚焦窗口一键移至平板副屏
  - `⌃⌥←`：将当前聚焦窗口一键收回 Mac 主屏
  - `⌃⌥M`：主副屏中央瞬移光标
  - `⌃⌥P`：开关 60fps 悬浮画中画（PiP）
- **断联无缝回收与重连自动还原**：拔线自动释放虚拟屏，将副屏窗口全部安全收回 Mac 主屏；后台基于单次 `CGWindowListCopyWindowInfo` + 64-bit 指纹去重记录副屏窗口布局，下次插线自动送回原位。

### 4. 独立显示调节、音频防抢占与 60fps 零拷贝画中画
- **硬件背光 + 软件护眼双模式**：支持通过 USB-ADB 直接调节平板物理背光，或使用 `CGSetDisplayTransferByFormula` 对副屏独立调节软件亮度与护眼暖色温（3000K–6500K），不误伤 Mac 主屏。
- **DP-IN 音频防抢占守护**：基于 `CoreAudio` 监听默认音频输出设备变化，插线时自动保持 Mac 本机扬声器/耳机输出，防止声音被切到平板喇叭。
- **60 FPS 零拷贝悬浮画中画（PiP）**：macOS 12.3+ 使用 `ScreenCaptureKit` (`SCStream`) 在采集队列直接将 GPU `IOSurfaceRef` 写入 `CALayer.contents` 并 `CATransaction.flush()`，**0 CPU 像素拷贝、稳态 0 主线程唤醒**。

### 5. 无锁鼠标阻尼墙、触控与无线副屏（RemoComp）
- **C11 SeqLock 无锁鼠标边缘阻尼墙**：防止光标误滑入副屏，按住 `Option` 键即可平滑穿透；纯 C `CGEventTap` 内联判定，单次耗时 **4.97 ns**。
- **无线副屏模式（引用 `RemoComp`）**：运行时自动发现本机 `remocomp-host`，以 `--allow-lan --short-code --width --height --fps`（并附带 `--display-id` 参数）启动无线推流至平板端 `RemoComp` App，获得完整的手指多点触控体验。
- **USB-ADB 生态联动**：优先走 `127.0.0.1:5037` SmartSocket 零子进程通信，免填 IP 即可查询电量/温度、Mac 锁屏/唤醒联动平板息屏/亮屏（显式发送 `KEYCODE_SLEEP 223` / `KEYCODE_WAKEUP 224`）及屏幕常亮。
- **`kqueue` 零 CPU 崩溃自愈守护**：监听主进程 `EVFILT_PROC | NOTE_EXIT`，异常退出时自动清理残留状态与子进程。

---

## ⚠️ 小米平板有线 DP-IN 触控硬件边界说明

在 **小米平板 9 Pro Max（HyperOS）+ macOS 15** 实机全链路验证后确认：
- **有线 DP-IN 模式**：平板系统服务 `vendor.xiaomi.usb.dp-service` 会独占触摸屏硬件，仅向 Mac 暴露手写笔 HID 描述符（`hidg1`, Report ID 3），手指触摸不会向 Mac 发送 HID 报告。因此有线模式定位为 **零延迟 120Hz 高刷显示副屏**（支持小米手写笔与 Mac 键鼠）。
- **需要手指触控**：点击主面板 **2×2 快捷瓷贴左下角「无线触控」**（或在 **设置 → 交互** 开启并查看完整配对状态），切换至 **RemoComp 无线副屏模式** 即可使用完整的多点手指触控，主面板瓷贴会直接显示配对码。

---

## ⚡️ 性能优化成果（Release `-O3` + `-whole-module-optimization`）

经过三轮底层系统级优化（纯 C `-O3` 零分配解析器、定点倒数无除法日志引擎、C11 SeqLock 内联边界判定、单次 `CGWindowList` 指纹去重、BSD `sysctl` 内核 ARP、ADB SmartSocket 零子进程通信、60fps GPU 零拷贝 PiP、16 槽位图标缓存与 Popover 空闲内存回收）：

| 核心路径 | 早期基线 | 最新实测 | 累计提速 |
| :--- | ---: | ---: | ---: |
| 局域网小米设备 IP 探测 (`scanXiaomiDeviceIP`) | `10,064 ms` (`arp -a`) | **`0.045 ms`** (BSD `sysctl`) | **~222,600×** |
| 显示器列表热路径 (`getActiveDisplays`) | `1.42 ms` | **`57 ns`** (原子拓扑版本号) | **~24,900×** |
| 多触控节点扫描 (`parseAllDirectTouchDevices`) | `262.7 µs` (Swift) | **`1.19 µs`** (C `-O3` + `memmem`) | **~221×** |
| 后台窗口快照 (`snapshotWindows`) | `86.17 ms` (主线程全量 AX) | **`2.86 ms`** (后台 `CGWindowList` 指纹去重) | **~30× (主线程 0ms)** |
| 二进制触控流解析 (`PadTouchProcessBinaryChunkC`) | `86.07 ns/帧` | **`13.62 ns/帧`** (slot-0 内联快路径) | **6.32×** |
| 鼠标阻尼墙边界判定 (`PadDisplayBarrierCheckShouldClamp`) | `29.74 ns` | **`4.97 ns`** (SeqLock + 内联比较) | **5.98×** |
| 双缓冲日志引擎 (`PadDisplayLogUTF8`) | `126.7 ns` | **`77.6 ns`** (定点倒数 0 除法 + 查表) | **1.63×** |
| 悬浮画中画 (PiP) | ~2.8 FPS (主线程阻塞) | **60 FPS** (`IOSurface`, 0 主线程唤醒) | **21×** |
| 待机物理内存占用 | `~49–70 MB` | **`~7.3 MB`** (Popover 空闲回收 + 图标降采样) | **内存 -85%** |

---

## 🗂 代码结构

```text
PadDisplayBar/
├── Assets/
│   ├── AppIcon.png               # 1024×1024 macOS 原生圆角矩形 App Logo
│   └── AppIcon.icns              # 全分辨率 macOS 图标包 (16px–1024px)
├── VirtualDisplayBridge.h/.m     # ObjC/C 底层引擎 (CGVirtualDisplay、双缓冲日志、sysctl ARP、SeqLock 阻尼墙、C 触控解析)
├── DisplayManager.swift          # 原子拓扑缓存、软件调光/色温、原生 ADB SmartSocket 客户端
├── PadWorkspaceHelper.swift      # 窗口跨屏/指纹去重快照、Carbon 全局快捷键、CoreAudio 音频防抢占守护
├── TouchControlManager.swift     # 原生 IOHIDManager USB HID 驱动与 ADB 24B evdev 触控注入
├── MouseBarrierManager.swift     # 无锁鼠标阻尼墙与触控互斥控制
├── FloatingPipManager.swift      # 60 FPS ScreenCaptureKit 零拷贝 IOSurface 画中画
├── RemoCompWirelessManager.swift # kqueue 崩溃自愈 Watchdog 与 RemoComp 无线推流管理
├── AppViewModel.swift            # 应用状态编排、热插拔/休眠自愈、防抖偏好持久化
├── ContentView.swift             # macOS 控制中心风格主面板与 3 标签页设置视图
├── AppDelegate.swift             # 动态矢量菜单栏图标（16 槽位缓存）、右键菜单、Popover 生命周期管理
├── main.swift                    # 应用入口与 Watchdog 子进程模式分发
├── Tests/PadDisplayBarTests.swift# 33 组 / 123 项自动化回归测试
├── build.sh / test.sh / install.sh
└── Info.plist
```

---

## 🛠 编译、测试与安装

```bash
# 1. 运行全部回归测试（123/123 断言）
./test.sh

# 2. 编译打包 Release 版本（自动优先使用本机 RemoCompDev 证书签名，保持 TCC 权限持久化）
./build.sh

# 3. 安装到 /Applications 并启动
killall PadDisplayBar 2>/dev/null || true
rm -rf /Applications/PadDisplayBar.app && ditto PadDisplayBar.app /Applications/PadDisplayBar.app
open /Applications/PadDisplayBar.app
```

---

## 🔐 权限说明与日志排障

- **辅助功能**（`系统设置 → 隐私与安全性 → 辅助功能`）：用于窗口跨屏移动、副屏触控事件注入与 `CGEventTap` 零闪烁阻尼墙。
- **输入监控**（`系统设置 → 隐私与安全性 → 输入监控`）：用于 `IOHIDManager` 接收外接 USB HID Digitizer 原始报告。
- **屏幕录制**（`系统设置 → 隐私与安全性 → 屏幕录制`）：用于 60 FPS 悬浮画中画（PiP）。
- **运行时日志**：`~/Library/Logs/PadDisplayBar.log`（64KB 双缓冲聚合写入，512KB 自动轮转，退出时自动刷盘）。

---

## 📋 系统要求与前置依赖

- **必需**：macOS 11.0+、Xcode Command Line Tools（提供 `clang` 与 `swiftc`）。
- **可选（USB-ADB 生态与硬件背光）**：本机安装 Android `adb`（如 `brew install android-platform-tools`），用于电量查询、硬件背光直调与锁屏/唤醒联动。
- **可选（无线触控副屏）**：本机编译或放置 `RemoComp` 的 `remocomp-host` 可执行文件（支持 `/usr/local/bin`、`/opt/homebrew/bin`、`~/Applications` 或 `~/Workspace/RemoComp/target/{release,debug}/`）。

---

## 🤝 贡献指南 (Contributing)

欢迎提交 Issue 与 Pull Request！开发与提交流程建议：

1. Fork 本仓库并创建功能分支：`git checkout -b feat/your-feature`
2. 完成修改后，务必运行全部回归测试确保 `123/123` 通过：`./test.sh`
3. 验证 Release 打包无编译警告：`./build.sh`
4. 提交清晰的 Commit Message 并发起 Pull Request。

---

## 📄 开源协议 (License)

本项目基于 [MIT License](LICENSE) 开源。
