import Foundation

enum Paths {
    static let bundleIdentifier = "com.swannwilliame.ClaudeAwake"

    /// Notification distribuée envoyée par le hook quand une session commence ou termine.
    static let sessionsChanged = Notification.Name("com.swannwilliame.ClaudeAwake.sessionsChanged")

    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    static var supportDirectory: URL {
        home.appendingPathComponent("Library/Application Support/Claude Awake", isDirectory: true)
    }

    static var sessionsDirectory: URL {
        supportDirectory.appendingPathComponent("sessions", isDirectory: true)
    }

    static var claudeDirectory: URL {
        home.appendingPathComponent(".claude", isDirectory: true)
    }

    static var claudeSettings: URL {
        claudeDirectory.appendingPathComponent("settings.json")
    }

    /// Dossier où Claude Code publie l'état (`busy`/`idle`) de chacun de ses processus.
    static var claudeStatus: URL {
        claudeDirectory.appendingPathComponent("sessions", isDirectory: true)
    }

    /// Journaux des conversations de l'app ChatGPT et de Codex.
    static var codexSessions: URL {
        home.appendingPathComponent(".codex/sessions", isDirectory: true)
    }
}
