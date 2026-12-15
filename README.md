<p align="center">
  <img src="Resources/Assets/AppIcon.png" width="128" height="128" alt="DPInForMac App Icon" />
</p>

<h1 align="center">DPInForMac</h1>

<p align="center">
  <strong>A 120Hz Retina DP-IN Secondary Display Hub for macOS &amp; Android Tablets (USB-C DP-IN + Optional Wireless)</strong>
</p>

<p align="center">
  <a href="README.md">English</a> | <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-11.0%2B-000000?logo=apple" alt="macOS 11.0+" />
  <img src="https://img.shields.io/badge/Swift%20%2B%20ObjC%2FC-O3%20%2B%20WMO-F05138?logo=swift" alt="Swift + ObjC/C" />
  <img src="https://img.shields.io/badge/Display-HiDPI%20120Hz%2F144Hz-0A84FF" alt="HiDPI 120Hz/144Hz" />
  <img src="https://img.shields.io/badge/Tests-127%2F127%20Passing-34C759" alt="Tests 127/127 Passing" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License: MIT" /></a>
</p>

---

## 📖 Overview

**DPInForMac** (formerly *PadDisplayBar*) is an ultra-lightweight (**~7.3 MB** idle physical memory, **0.0%** idle CPU) macOS menu bar utility built for turning **USB-C DP-IN tablets and portable monitors** — including Xiaomi Pad (Pad 9 Pro Max / Pad 6 / 7 / 6S Pro / 6 Max) and **any custom allowlisted DP-IN display** — into a sharp **2× HiDPI 120Hz/144Hz Retina secondary display** for your Mac.

Built directly on macOS `CoreGraphics`, `CGVirtualDisplay`, `ScreenCaptureKit`, `CoreAudio`, `IOKit (IOHIDManager)`, Carbon `RegisterEventHotKey`, BSD `sysctl`, and native ADB SmartSocket, it eliminates common macOS external-tablet pain points: **blurry LoDPI scaling, 60Hz link throttling, lost windows on unplug, DP audio hijacking, and sluggish menu bar UI**.

---

## ✨ Key Features

### 1. Retina HiDPI Virtual Display & 120Hz/144Hz Link Lock
- **Built-in & Generic Presets**: Includes presets for Xiaomi Pad 9 Pro Max (`3408×2272` 3:2), 11" (`2880×1800`), 12.4" (`3200×2136`), 14", plus **Generic DP-IN / Custom Resolution** for any third-party DP-IN tablet or portable monitor, with DCI-P3 D65 color primaries.
- **Auto DP-IN Alignment**: Automatically detects allowlisted DP-IN displays on plug-in, matches native `2× HiDPI @ 120Hz` modes, and mirrors the virtual Retina display. If macOS throttles the physical link to 60Hz, a live warning badge and one-click **Lock High Hz** button appear.
- **Extensible Multi-Monitor Allowlist**: Built-in safe matching for `MI DISPLAY` / `Xiaomi` / `Redmi` / `DP-IN`, plus **custom comma-separated device keywords** in **Settings → Display** so you can whitelist Lenovo, Huawei, ASUS, UPERFECT, or any future DP-IN display without hijacking your desk 4K monitor.
- **Zero-Blackout Hot Switching**: Instant switching across 4 Retina scaling tiers (*More Space / Default / Larger / Largest*), 4 relative placements (*Right / Left / Bottom / Top*), Portrait/Landscape rotation, and 60 / 90 / 120 / 144Hz refresh rates.

### 2. macOS Control-Center Popover & Dynamic Menu Bar Icon
- **Visual Dual-Screen Stage**: Interactive arrangement widget showing Mac + Pad relative positions — click any side slot to reposition immediately.
- **Bilingual UI (English / 简体中文)**: Automatically follows macOS system language, or switch manually in **Settings → System → Language**.
- **Adaptive Vector Status Icon**: Pure CoreGraphics template icon reflecting orientation, active state, 60Hz link-degradation dot, and wireless streaming waves; **right-click** for quick mirror, rotation, window move, PiP, and mouse barrier toggles.

### 3. Cross-Screen Window Actions, Auto-Restore & Global Shortcuts
- **Zero-CPU Carbon Global Shortcuts**:
  - `⌃⌥→` — Move focused window to secondary display
  - `⌃⌥←` — Return focused window to Mac
  - `⌃⌥M` — Warp cursor between Mac and secondary display centers
  - `⌃⌥P` — Toggle 60fps Floating PiP preview
- **Safe Reclaim & Auto-Restore**: Reclaims windows back to Mac on unplug and records layout via single-call `CGWindowListCopyWindowInfo` + 64-bit FNV-1a fingerprinting to restore windows upon reconnect.

### 4. Independent Brightness/Warmth, Audio Guard & 60fps Zero-Copy PiP
- **Hardware Backlight + Software Eye-Care**: Adjust tablet physical backlight over USB-ADB, or independently tune software brightness and warm color temperature (`3000K–6500K`) via `CGSetDisplayTransferByFormula` without tinting your Mac screen.
- **DP-IN Audio Hijack Guard**: Listens to `CoreAudio` default output device changes to prevent DP-IN displays from stealing Mac speaker/headphone audio on plug-in.
- **60 FPS Zero-Copy Floating PiP**: On macOS 12.3+, `ScreenCaptureKit` (`SCStream`) writes GPU `IOSurfaceRef` directly to `CALayer.contents` + `CATransaction.flush()` on the capture queue (**0 CPU pixel copies, 0 main-thread wakeups**).

### 5. Lock-Free Mouse Barrier, Stylus HID & Optional Wireless Mode (`RemoComp`)
- **C11 SeqLock Mouse Edge Barrier**: Prevents accidental cursor drift onto the secondary screen; hold `Option` to pass through seamlessly (`4.97 ns` per check in pure C `CGEventTap`).
- **Optional Wireless Touch Mode (`RemoComp`)**: Zero compile-time dependency. If `remocomp-host` is present on your Mac (or configured in **Settings → Input**), DPInForMac lets you stream wirelessly for full multi-finger touch support. If not installed, wired DP-IN works standalone and the wireless tile cleanly indicates it is optional.
- **USB-ADB Companion**: Uses `127.0.0.1:5037` SmartSocket (no subprocess spawn) for battery/temperature readout, Mac sleep/wake sync (`KEYCODE_SLEEP 223` / `KEYCODE_WAKEUP 224`), and keep-awake.
- **`kqueue` Crash Watchdog**: Monitors main process `EVFILT_PROC | NOTE_EXIT` with zero CPU overhead to restore mouse isolation, gamma, and clean up child processes on abnormal exit.

---

## ⚠️ Hardware Note on Xiaomi Pad Wired DP-IN Touch

Verified on **Xiaomi Pad 9 Pro Max (HyperOS) + macOS 15**:
- **Wired DP-IN Mode**: HyperOS `vendor.xiaomi.usb.dp-service` claims the touchscreen hardware and only exposes a **stylus HID** descriptor (`hidg1`, Report ID 3) to macOS — finger touches do not emit USB HID reports. Wired mode is therefore positioned as a **zero-latency 120Hz HiDPI display + stylus** experience.
- **Need Multi-Finger Touch?**: Install the optional `RemoComp` (`remocomp-host`) companion and click **Wireless Touch** on the main panel (or **Settings → Input**) to see the pairing code directly on the tile.

---

## ⚡️ Performance Benchmarks (Release `-O3` + `-whole-module-optimization`)

| Hot Path | Baseline | Optimized | Speedup |
| :--- | ---: | ---: | ---: |
| LAN Device IP Probe (`scanXiaomiDeviceIP`) | `10,064 ms` (`arp -a`) | **`0.045 ms`** (BSD `sysctl`) | **~222,600×** |
| Display List Hot Path (`getActiveDisplays`) | `1.42 ms` | **`57 ns`** (atomic topology epoch) | **~24,900×** |
| Multi-Touch Node Scan (`parseAllDirectTouchDevices`) | `262.7 µs` (Swift) | **`1.19 µs`** (C `-O3` + `memmem`) | **~221×** |
| Background Window Snapshot (`snapshotWindows`) | `86.17 ms` (main AX) | **`2.86 ms`** (bg `CGWindowList` hash) | **~30× (0ms main)** |
| Binary Touch Stream (`PadTouchProcessBinaryChunkC`) | `86.07 ns/frame` | **`13.62 ns/frame`** (slot-0 inline) | **6.32×** |
| Mouse Barrier Check (`PadDisplayBarrierCheckShouldClamp`) | `29.74 ns` | **`4.97 ns`** (SeqLock + inline) | **5.98×** |
| Double-Buffered Logger (`PadDisplayLogUTF8`) | `126.7 ns` | **`77.6 ns`** (reciprocal LUT) | **1.63×** |
| Floating PiP Preview | ~2.8 FPS | **60 FPS** (`IOSurface`, 0 main wakeups) | **21×** |
| Idle Physical Memory Footprint | `~49–70 MB` | **`~7.3 MB`** (Popover idle release) | **-85% RAM** |

---

## 🛠 Build, Test & Install

```bash
# 1. Run all regression tests (127/127 assertions)
./test.sh

# 2. Build & sign Release app (auto-uses RemoCompDev cert if present to preserve TCC)
./build.sh

# 3. Install to /Applications and launch
./install.sh

# 4. Package Release archives (.zip, .dmg, SHA256SUMS.txt)
./release.sh v1.0.0
```

---

## 📋 Requirements & Optional Dependencies

- **Required**: macOS 11.0+, Xcode Command Line Tools (`clang` & `swiftc`).
- **Optional (USB-ADB & Hardware Backlight)**: Android `adb` (`brew install android-platform-tools`).
- **Optional (Wireless Touch Mode)**: `RemoComp` `remocomp-host` binary in `/usr/local/bin`, `/opt/homebrew/bin`, `~/Applications`, `~/Workspace/RemoComp/target/{release,debug}/`, or a custom path in **Settings → Input**.

---

## 🔐 Permissions & Logs

- **Accessibility**: Window movement, touch injection, and `CGEventTap` mouse barrier.
- **Input Monitoring**: `IOHIDManager` USB HID Digitizer stylus input.
- **Screen Recording**: 60 FPS Floating PiP preview.
- **Runtime Log**: `~/Library/Logs/PadDisplayBar.log` (64KB double-buffered, 512KB rotation).

---

## 🤝 Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for project structure and PR guidelines, and [CHANGELOG.md](CHANGELOG.md) for release history.

---

## 📄 License

Licensed under the [MIT License](LICENSE).
