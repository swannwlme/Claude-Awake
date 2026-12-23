import Foundation

/// Détecte les tâches en cours dans l'app ChatGPT (qui intègre Codex), Codex CLI et l'extension IDE.
///
/// Tous écrivent un journal par conversation dans `~/.codex/sessions/AAAA/MM/JJ/rollout-*.jsonl` :
/// `task_started` au début d'une tâche, puis `task_complete` ou `turn_aborted` (interruption).
/// La lecture est passive : aucun réglage de Codex n'est modifié.
final class CodexMonitor {
    private struct Tracker {
        var inode: UInt64
        /// Position juste après la dernière ligne complète déjà lue.
        var offset: UInt64
        var turnID: String?
        var startedAt: Date?
        var id: String
        var cwd: String
        var source: SessionSource
        /// Relecture automatique interne à une tâche déjà comptée.
        var isGuardian: Bool
    }

    private enum Event {
        case started(turnID: String, date: Date?)
        case ended(turnID: String?)
    }

    /// Durée pendant laquelle un journal récent est cru même si aucun processus ne le tient ouvert.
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

        // Une conversation reprise continue d'écrire dans son dossier d'origine : on parcourt tout.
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

        // Écarte les tâches restées ouvertes dans le journal après un crash ou une fermeture forcée.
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

    // MARK: Lecture des journaux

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

    /// Première lecture : on remonte depuis la fin jusqu'au dernier début de tâche,
    /// car un journal peut peser plusieurs dizaines de Mo.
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
        // Le type figure toujours en tête de ligne : évite de décoder les longues lignes de contenu.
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
