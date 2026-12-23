import Foundation

enum Paths {
    static let bundleIdentifier = "com.swannwilliame.ClaudeAwake"

    /// Distributed notification sent by the hook when a session starts or ends.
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

    /// Folder where Claude Code publishes the state (`busy`/`idle`) of each of its processes.
    static var claudeStatus: URL {
        claudeDirectory.appendingPathComponent("sessions", isDirectory: true)
    }

    /// Conversation logs of the ChatGPT app and Codex.
    static var codexSessions: URL {
        home.appendingPathComponent(".codex/sessions", isDirectory: true)
    }
}
