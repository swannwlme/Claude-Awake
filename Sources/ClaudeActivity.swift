import Foundation

/// Detects that a Claude Code task was interrupted by the user (Esc / Stop button).
/// Claude Code does NOT fire the `Stop` hook in that case: without this check the session
/// would stay "working". Two sources are checked:
///  1. `<config>/sessions/<pid>.json`, where Claude Code publishes its state (`busy`, `idle`…);
///  2. otherwise (older versions), the transcript, which ends with "[Request interrupted by user]".
enum ClaudeActivity {
    /// Time given to Claude Code to publish its state after a hook.
    private static let settleDelay: TimeInterval = 30

    static func hasStopped(_ record: SessionRecord, now: Date = Date()) -> Bool {
        if let stopped = stoppedAccordingToStatus(record, now: now) { return stopped }
        return interruptedInTranscript(record)
    }

    /// `nil` if the state isn't published for this session.
    private static func stoppedAccordingToStatus(_ record: SessionRecord, now: Date) -> Bool? {
        guard let pid = record.pid else { return nil }
        let url = configDirectory(for: record).appendingPathComponent("sessions/\(pid).json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["sessionId"] as? String == record.id,
              let status = object["status"] as? String else { return nil }
        guard status == "idle" else { return false }
        // An "idle" older than the last hook may predate the prompt that was just sent.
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
            // Only the last message matters: if it is an interruption, nothing has resumed since.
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
