import Foundation

/// Installe (de façon idempotente) les hooks de Claude Awake dans ~/.claude/settings.json,
/// en préservant tous les autres réglages et hooks de l'utilisateur.
enum HooksInstaller {
    private static let events: [(name: String, matcher: String?)] = [
        ("UserPromptSubmit", nil),
        ("PreToolUse", "*"),
        ("PostToolUse", "*"),
        ("Stop", nil),
        ("SessionEnd", nil),
    ]

    enum InstallError: LocalizedError {
        case unreadableSettings(String)
        var errorDescription: String? {
            switch self {
            case .unreadableSettings(let reason): return "settings.json illisible : \(reason)"
            }
        }
    }

    static var hookCommand: String {
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        return shellQuote(executable) + " " + HookHandler.flag
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func isOurs(_ hook: Any) -> Bool {
        guard let dict = hook as? [String: Any], let command = dict["command"] as? String else { return false }
        return command.contains(HookHandler.flag)
    }

    private static func readSettings() throws -> [String: Any] {
        let url = Paths.claudeSettings
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        if data.isEmpty { return [:] }
        do {
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw InstallError.unreadableSettings("la racine n'est pas un objet JSON")
            }
            return root
        } catch let error as InstallError {
            throw error
        } catch {
            throw InstallError.unreadableSettings(error.localizedDescription)
        }
    }

    /// Retire nos hooks de toutes les entrées, puis (si `add`) ajoute les entrées à jour.
    private static func rewrite(_ root: [String: Any], add: Bool) -> [String: Any] {
        var root = root
        var hooks = root["hooks"] as? [String: Any] ?? [:]

        for (event, value) in hooks {
            guard let groups = value as? [[String: Any]] else { continue }
            let cleaned: [[String: Any]] = groups.compactMap { group in
                guard let entries = group["hooks"] as? [Any], entries.contains(where: isOurs) else { return group }
                let remaining = entries.filter { !isOurs($0) }
                if remaining.isEmpty { return nil }
                var copy = group
                copy["hooks"] = remaining
                return copy
            }
            hooks[event] = cleaned.isEmpty ? nil : cleaned
        }

        if add {
            for (event, matcher) in events {
                var groups = hooks[event] as? [[String: Any]] ?? []
                var group: [String: Any] = [
                    "hooks": [["type": "command", "command": hookCommand, "timeout": 10] as [String: Any]],
                ]
                if let matcher { group["matcher"] = matcher }
                groups.append(group)
                hooks[event] = groups
            }
        }

        root["hooks"] = hooks.isEmpty ? nil : hooks
        return root
    }

    private static func serialize(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Renvoie `true` si le fichier a été modifié.
    @discardableResult
    static func install() throws -> Bool {
        try apply(add: true)
    }

    @discardableResult
    static func uninstall() throws -> Bool {
        try apply(add: false)
    }

    private static func apply(add: Bool) throws -> Bool {
        let fm = FileManager.default
        let url = Paths.claudeSettings
        let original = try readSettings()
        let updated = rewrite(original, add: add)

        if (try? serialize(original)) == (try? serialize(updated)), fm.fileExists(atPath: url.path) || !add {
            return false
        }

        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) {
            let backup = url.appendingPathExtension("claude-awake-backup")
            try? fm.removeItem(at: backup)
            try? fm.copyItem(at: url, to: backup)
        }
        var data = try serialize(updated)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
        return true
    }
}
