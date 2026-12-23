import AppKit

// Le même exécutable sert à plusieurs choses :
//  - lancé avec `--claude-awake-hook`, il traite un événement de hook Claude Code puis quitte
//    immédiatement (aucune initialisation d'AppKit) ;
//  - lancé normalement, c'est l'application de barre des menus.
if CommandLine.arguments.contains(HookHandler.flag) {
    HookHandler.run()
    exit(0)
}

// Diagnostic : affiche les tâches détectées puis quitte.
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
