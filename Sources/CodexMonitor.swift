import Foundation

/// Detects running tasks in the ChatGPT app (which includes Codex), Codex CLI and the IDE extension.
///
/// All of them write one log per conversation to `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`:
/// `task_started` when a task begins, then `task_complete` or `turn_aborted` (interruption).
/// Reading is passive: no Codex setting is modified.
final class CodexMonitor {
    private struct Tracker {
        var inode: UInt64
        /// Position right after the last complete line already read.
        var offset: UInt64
        var turnID: String?
        var startedAt: Date?
        var id: String
        var cwd: String
        var source: SessionSource
        /// Internal automatic review of a task that is already counted.
        var isGuardian: Bool
    }

    private enum Event {
        case started(turnID: String, date: Date?)
        case ended(turnID: String?)
    }

    /// How long a recent log is trusted even if no process holds it open.
    private static let unheldGrace: TimeInterval = 10 * 60

    private let root: URL
    private let fm = FileManager.default
    private var trackers: [String: Tracker] = [:]

    init(root: URL = Paths.codexSessions) {
        self.root = root
    }

    func activeSessions(now: Date = Date()) -> [SessionRecord] {
        var seen: Set<String> = []
        var running: [(path: String, tracker: Tracker, modified: Date)] = []

        // A resumed conversation keeps writing to its original folder: scan everything.
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let files = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "jsonl",
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) < SessionStore.staleInterval else { continue }
            seen.insert(url.path)
            refresh(url)
            if let tracker = trackers[url.path], tracker.turnID != nil, !tracker.isGuardian {
                running.append((url.path, tracker, modified))
            }
        }
        trackers = trackers.filter { seen.contains($0.key) }
        guard !running.isEmpty else { return [] }

        // Discard tasks left open in the log after a crash or a forced quit.
        let processes = ProcessUtil.processes(named: "codex")
        guard !processes.isEmpty else { return [] }
        let openFiles = processes.reduce(into: Set<String>()) { $0.formUnion(ProcessUtil.openFiles(of: $1.pid)) }

        return running.compactMap { path, tracker, modified in
            let started = tracker.startedAt ?? modified
            let held = openFiles.contains(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
            let plausible = now.timeIntervalSince(modified) < Self.unheldGrace
                && processes.contains { $0.startTime <= started.timeIntervalSince1970 + 1 }
            guard held || plausible else { return nil }
            return SessionRecord(id: tracker.id, cwd: tracker.cwd, startedAt: started,
                                 updatedAt: modified, source: tracker.source)
        }
    }

    // MARK: Reading logs

    private func refresh(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return }
        let size = UInt64(max(0, info.st_size))

        if var tracker = trackers[url.path], tracker.inode == info.st_ino, tracker.offset <= size {
            guard tracker.offset < size, (try? handle.seek(toOffset: tracker.offset)) != nil,
                  let data = try? handle.readToEnd(), let end = data.lastIndex(of: 0x0A) else { return }
            let complete = data[data.startIndex...end]
            for line in complete.split(separator: 0x0A) {
                switch Self.event(in: line) {
                case .started(let turnID, let date):
                    tracker.turnID = turnID
                    tracker.startedAt = date
                case .ended(let turnID):
                    if turnID == nil || turnID == tracker.turnID { tracker.turnID = nil }
                case nil:
                    break
                }
            }
            tracker.offset += UInt64(complete.count)
            trackers[url.path] = tracker
            return
        }
        trackers[url.path] = firstRead(url, inode: info.st_ino)
    }

    /// First read: walk back from the end to the last task start,
    /// since a log can weigh tens of megabytes.
    private func firstRead(_ url: URL, inode: UInt64) -> Tracker? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped),
              let firstEnd = data.firstIndex(of: 0x0A), let lastEnd = data.lastIndex(of: 0x0A),
              let object = try? JSONSerialization.jsonObject(with: data[..<firstEnd]) as? [String: Any],
              object["type"] as? String == "session_meta",
              let meta = object["payload"] as? [String: Any] else { return nil }

        let subagent = (meta["source"] as? [String: Any])?["subagent"] as? [String: Any]
        let originator = meta["originator"] as? String ?? ""
        var tracker = Tracker(
            inode: inode, offset: UInt64(lastEnd + 1), turnID: nil, startedAt: nil,
            id: meta["id"] as? String ?? url.deletingPathExtension().lastPathComponent,
            cwd: meta["cwd"] as? String ?? "",
            source: originator == "Codex Desktop" ? .chatGPT : .codex,
            isGuardian: subagent?["other"] as? String == "guardian")

        var ended: Set<String> = []
        var end = lastEnd
        while end > 0 {
            let start = data[..<end].lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
            switch Self.event(in: data[start..<end]) {
            case .started(let turnID, let date):
                if !ended.contains(turnID) {
                    tracker.turnID = turnID
                    tracker.startedAt = date
                }
                return tracker
            case .ended(let turnID):
                guard let turnID else { return tracker }
                ended.insert(turnID)
            case nil:
                break
            }
            end = start - 1
        }
        return tracker
    }

    private static let markers = ["\"task_started\"", "\"task_complete\"", "\"turn_aborted\""].map { Data($0.utf8) }

    private static func event(in line: Data) -> Event? {
        // The type is always near the start of the line: avoids decoding long content lines.
        let head = line.prefix(300)
        guard markers.contains(where: { head.range(of: $0) != nil }),
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              object["type"] as? String == "event_msg",
              let payload = object["payload"] as? [String: Any] else { return nil }
        let turnID = payload["turn_id"] as? String
        switch payload["type"] as? String {
        case "task_started": return .started(turnID: turnID ?? "", date: Timestamp.parse(object["timestamp"]))
        case "task_complete", "turn_aborted": return .ended(turnID: turnID)
        default: return nil
        }
    }
}
