import Foundation

/// Détecte l'arrêt d'une tâche Claude Code interrompue par l'utilisateur (Échap / bouton Stop).
/// Dans ce cas Claude Code ne déclenche PAS le hook `Stop` : sans cette vérification, la session
/// resterait « au travail ». Deux sources sont consultées :
///  1. `<config>/sessions/<pid>.json`, où Claude Code publie son état (`busy`, `idle`…) ;
///  2. à défaut (anciennes versions), la transcription, qui se termine par « [Request interrupted by user] ».
enum ClaudeActivity {
    /// Délai laissé à Claude Code pour publier son état après un hook.
    private static let settleDelay: TimeInterval = 30

    static func hasStopped(_ record: SessionRecord, now: Date = Date()) -> Bool {
        if let stopped = stoppedAccordingToStatus(record, now: now) { return stopped }
        return interruptedInTranscript(record)
    }

    /// `nil` si l'état n'est pas publié pour cette session.
    private static func stoppedAccordingToStatus(_ record: SessionRecord, now: Date) -> Bool? {
        guard let pid = record.pid else { return nil }
        let url = configDirectory(for: record).appendingPathComponent("sessions/\(pid).json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["sessionId"] as? String == record.id,
              let status = object["status"] as? String else { return nil }
        guard status == "idle" else { return false }
        // Un « idle » antérieur au dernier hook peut dater d'avant le prompt qui vient d'être envoyé.
        if let ms = (object["statusUpdatedAt"] as? NSNumber)?.doubleValue,
           ms / 1000 >= record.updatedAt.timeIntervalSince1970 { return true }
        return now.timeIntervalSince(record.updatedAt) > settleDelay
    }

    private static func configDirectory(for record: SessionRecord) -> URL {
        if let path = record.transcriptPath, let range = path.range(of: "/projects/", options: .backwards) {
            return URL(fileURLWithPath: String(path[..<range.lowerBound]), isDirectory: true)
        }
        return Paths.claudeDirectory
    }

    private static func interruptedInTranscript(_ record: SessionRecord) -> Bool {
        guard let path = record.transcriptPath,
              let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return false }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
        guard let tail = try? handle.readToEnd() else { return false }

        for line in tail.split(separator: 0x0A).reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = object["type"] as? String, type == "user" || type == "assistant",
                  object["isSidechain"] as? Bool != true else { continue }
            // Seul le dernier message compte : s'il s'agit d'une interruption, rien n'a repris depuis.
            guard type == "user",
                  text(of: object["message"]).hasPrefix("[Request interrupted by user"),
                  let date = Timestamp.parse(object["timestamp"]) else { return false }
            return date.timeIntervalSince(record.updatedAt) > -1
        }
        return false
    }

    private static func text(of message: Any?) -> String {
        guard let content = (message as? [String: Any])?["content"] else { return "" }
        if let string = content as? String { return string }
        let blocks = content as? [[String: Any]] ?? []
        return blocks.compactMap { $0["text"] as? String }.joined()
    }
}

enum Timestamp {
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func parse(_ value: Any?) -> Date? {
        (value as? String).flatMap(formatter.date(from:))
    }
}
