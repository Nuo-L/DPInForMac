import Cocoa

if let idx = CommandLine.arguments.firstIndex(of: "--watchdog-pid"),
   CommandLine.arguments.indices.contains(idx + 1),
   let parentPID = Int32(CommandLine.arguments[idx + 1]) {
    PadDisplayWatchdog.runWatchdogMode(parentPID: parentPID)
}

// 单实例互斥保护：避免重复双击或安装脚本拉起多个实例争抢虚拟显示器
if let bundleID = Bundle.main.bundleIdentifier {
    let myPID = ProcessInfo.processInfo.processIdentifier
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .filter { $0.processIdentifier != myPID && !$0.isTerminated }
    if let existing = others.first {
        existing.activate(options: [])
        exit(0)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
