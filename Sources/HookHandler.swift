import Foundation

/// Entry point run by the Claude Code hooks (`<app> --claude-awake-hook`).
/// Reads the event JSON from standard input, updates the session state, then exits.
/// Never writes to standard output (it would be injected into Claude's context)
/// and always exits with code 0 so it never blocks Claude.
enum HookHandler {
    static let flag = "--claude-awake-hook"

    static func run() {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let event = object["hook_event_name"] as? String,
            let sessionID = object["session_id"] as? String,
            !sessionID.isEmpty
        else { return }

        let cwd = object["cwd"] as? String ?? ""
        let store = SessionStore()
        let changed: Bool

        switch event {
        case "UserPromptSubmit", "PreToolUse", "PostToolUse":
            changed = store.markWorking(id: sessionID, cwd: cwd,
                                        transcriptPath: object["transcript_path"] as? String)
        case "Stop", "SessionEnd":
            changed = store.remove(id: sessionID)
        default:
            return
        }

        if changed {
            DistributedNotificationCenter.default().postNotificationName(
                Paths.sessionsChanged, object: nil, userInfo: nil, deliverImmediately: true)
        }
    }
}
