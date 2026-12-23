import Foundation

/// Point d'entrée exécuté par les hooks Claude Code (`<app> --claude-awake-hook`).
/// Lit le JSON de l'événement sur l'entrée standard, met à jour l'état de la session puis quitte.
/// N'écrit jamais sur la sortie standard (elle serait injectée dans le contexte de Claude)
/// et sort toujours avec le code 0 pour ne jamais bloquer Claude.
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
