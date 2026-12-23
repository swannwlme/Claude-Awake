import Foundation

enum SessionSource: String, Codable {
    case claude
    case chatGPT
    case codex

    var label: String {
        switch self {
        case .claude: return "Claude"
        case .chatGPT: return "ChatGPT"
        case .codex: return "Codex"
        }
    }
}

struct SessionRecord: Codable, Equatable {
    var id: String
    var pid: Int32?
    var pidStartTime: Double?
    var cwd: String
    var startedAt: Date
    var updatedAt: Date
    var transcriptPath: String?
    /// Missing from files written by earlier versions (Claude only).
    var source: SessionSource?

    var projectName: String {
        let name = URL(fileURLWithPath: cwd).lastPathComponent
        return name.isEmpty ? "Session \(id.prefix(8))" : name
    }
}

/// Stores the Claude sessions currently working: one JSON file per session.
/// A file present = the session is working. Shared by the hook (writes) and the app (reads).
final class SessionStore {
    /// Past this delay without any signal (prompt or tool), a session is considered stuck.
    static let staleInterval: TimeInterval = 2 * 60 * 60

    private let directory: URL
    private let fm = FileManager.default

    init(directory: URL = Paths.sessionsDirectory) {
        self.directory = directory
    }

    private func url(for id: String) -> URL {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        var safe = String(id.unicodeScalars.filter { allowed.contains($0) }.map(Character.init))
        if safe.isEmpty { safe = "unknown" }
        return directory.appendingPathComponent(String(safe.prefix(120)) + ".json")
    }

    private func load(_ url: URL) -> SessionRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(SessionRecord.self, from: data)
    }

    private func save(_ record: SessionRecord) {
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(record) else { return }
        try? data.write(to: url(for: record.id), options: .atomic)
    }

    /// Marks the session as active. Returns `true` if it just started.
    @discardableResult
    func markWorking(id: String, cwd: String, transcriptPath: String? = nil) -> Bool {
        let now = Date()
        let owner = ProcessUtil.findHookOwner()
        let fileURL = url(for: id)
        if var record = load(fileURL) {
            record.updatedAt = now
            if let owner {
                record.pid = owner.pid
                record.pidStartTime = owner.startTime
            }
            if !cwd.isEmpty { record.cwd = cwd }
            if let transcriptPath { record.transcriptPath = transcriptPath }
            save(record)
            return false
        }
        save(SessionRecord(id: id, pid: owner?.pid, pidStartTime: owner?.startTime,
                           cwd: cwd, startedAt: now, updatedAt: now,
                           transcriptPath: transcriptPath, source: .claude))
        return true
    }

    /// Removes the session. Returns `true` if it existed.
    @discardableResult
    func remove(id: String) -> Bool {
        let fileURL = url(for: id)
        guard fm.fileExists(atPath: fileURL.path) else { return false }
        try? fm.removeItem(at: fileURL)
        return true
    }

    /// Sessions that are really working. Also cleans up those whose Claude process
    /// is gone (crash, closed terminal), that the user interrupted or that stopped reporting.
    func activeSessions(now: Date = Date()) -> [SessionRecord] {
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        var result: [SessionRecord] = []
        for file in files where file.pathExtension == "json" {
            guard let record = load(file) else {
                // Unreadable file: ignore it if recent (write in progress), otherwise delete it.
                if let attrs = try? fm.attributesOfItem(atPath: file.path),
                   let date = attrs[.modificationDate] as? Date,
                   now.timeIntervalSince(date) > 60 {
                    try? fm.removeItem(at: file)
                }
                continue
            }
            let processGone = record.pid.map { !ProcessUtil.isAlive(pid: $0, startTime: record.pidStartTime) } ?? false
            let stale = now.timeIntervalSince(record.updatedAt) > Self.staleInterval
            if processGone || stale || ClaudeActivity.hasStopped(record, now: now) {
                try? fm.removeItem(at: file)
                continue
            }
            result.append(record)
        }
        return result.sorted { $0.startedAt < $1.startedAt }
    }
}
