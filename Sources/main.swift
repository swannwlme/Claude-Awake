import AppKit

// The same executable serves several purposes:
//  - launched with `--claude-awake-hook`, it handles a Claude Code hook event then exits
//    immediately (AppKit is never initialized);
//  - launched normally, it is the menu bar app.
if CommandLine.arguments.contains(HookHandler.flag) {
    HookHandler.run()
    exit(0)
}

// Diagnostics: print the detected tasks then exit.
if CommandLine.arguments.contains("--claude-awake-status") {
    for session in SessionStore().activeSessions() + CodexMonitor().activeSessions() {
        print("\((session.source ?? .claude).label)\t\(session.id)\t\(session.cwd)")
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
