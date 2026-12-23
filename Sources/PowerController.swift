import AppKit
import Foundation
import IOKit
import IOKit.pwr_mgt

/// Assertion IOKit « PreventUserIdleSystemSleep » : empêche la mise en veille par inactivité
/// (capot ouvert). L'écran peut toujours s'éteindre. Le noyau libère l'assertion
/// automatiquement si l'application plante.
final class PowerController {
    private var assertionID = IOPMAssertionID(0)
    private var currentReason = ""

    var isActive: Bool { assertionID != 0 }

    func preventIdleSleep(reason: String) {
        if isActive {
            if reason != currentReason {
                IOPMAssertionSetProperty(assertionID, kIOPMAssertionNameKey as CFString, reason as CFString)
                currentReason = reason
            }
            return
        }
        var id = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &id)
        if result == kIOReturnSuccess {
            assertionID = id
            currentReason = reason
        }
    }

    func allowSleep() {
        guard isActive else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        currentReason = ""
    }
}

/// Mode « capot fermé » : macOS ignore les assertions lorsque le capot est fermé sans écran externe.
/// Le seul moyen fiable est `pmset -a disablesleep 1`, qui nécessite root. Une règle sudoers
/// limitée à ces deux commandes exactes est installée une fois (mot de passe administrateur).
///
/// `disablesleep` est persistant : s'il restait actif après un crash, le Mac ne dormirait plus.
/// Trois protections :
///  1. un processus « chien de garde » détaché surveille l'app et rétablit la veille si elle meurt ;
///  2. un marqueur persistant permet de rétablir la veille au prochain lancement (ex. coupure brutale) ;
///  3. les signaux et exceptions non interceptées rétablissent la veille avant de quitter.
final class ClosedLidController {
    static let sudoersPath = "/private/etc/sudoers.d/claude-awake"
    private static let markerKey = "closedLidEngaged"

    private(set) var isAuthorized = false
    private(set) var isEngaged = false
    private var watchdog: Process?

    func refreshAuthorization() {
        isAuthorized = Shell.run("/usr/bin/sudo", ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "1"]).status == 0
    }

    /// À appeler au lancement : rétablit la veille si une session précédente s'est mal terminée.
    func recoverAfterCrash() {
        refreshAuthorization()
        if UserDefaults.standard.bool(forKey: Self.markerKey) {
            Self.setDisableSleep(false)
            UserDefaults.standard.set(false, forKey: Self.markerKey)
        }
    }

    func engage() {
        guard isAuthorized, !isEngaged else { return }
        UserDefaults.standard.set(true, forKey: Self.markerKey)
        if Self.setDisableSleep(true) {
            isEngaged = true
            startWatchdog()
        } else {
            UserDefaults.standard.set(false, forKey: Self.markerKey)
            refreshAuthorization()
        }
    }

    func disengage() {
        guard isEngaged else { return }
        Self.setDisableSleep(false)
        isEngaged = false
        UserDefaults.standard.set(false, forKey: Self.markerKey)
        stopWatchdog()
    }

    /// Utilisable depuis un gestionnaire d'exception (aucune capture d'état).
    static func emergencyReset() {
        if UserDefaults.standard.bool(forKey: markerKey) {
            setDisableSleep(false)
            UserDefaults.standard.set(false, forKey: markerKey)
        }
    }

    @discardableResult
    private static func setDisableSleep(_ disabled: Bool) -> Bool {
        Shell.run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", disabled ? "1" : "0"]).status == 0
    }

    private func startWatchdog() {
        stopWatchdog()
        let script = """
        while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 2; done
        /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "claude-awake-watchdog", String(getpid())]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            watchdog = process
        } catch {
            watchdog = nil
        }
    }

    private func stopWatchdog() {
        if let watchdog, watchdog.isRunning { watchdog.terminate() }
        watchdog = nil
    }

    // MARK: Autorisation administrateur

    enum AuthorizationResult {
        case success
        case cancelled
        case failure(String)
    }

    func authorize() -> AuthorizationResult {
        let user = NSUserName().filter { $0.isLetter || $0.isNumber || "._-".contains($0) }
        guard !user.isEmpty else { return .failure("Nom d'utilisateur invalide.") }
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        let command = """
        set -e; T=$(/usr/bin/mktemp /private/tmp/claude-awake.XXXXXX); \
        /bin/echo '\(rule)' > "$T"; /usr/sbin/visudo -cf "$T" >/dev/null; \
        /usr/sbin/chown root:wheel "$T"; /bin/chmod 0440 "$T"; \
        /bin/mkdir -p /private/etc/sudoers.d; /bin/mv -f "$T" \(Self.sudoersPath)
        """
        let result = runAsAdministrator(command,
            prompt: "Claude Awake souhaite pouvoir désactiver temporairement la veille capot fermé pendant que Claude, ChatGPT ou Codex travaille.")
        refreshAuthorization()
        if case .success = result, !isAuthorized {
            return .failure("La règle a été installée mais sudo ne la prend pas en compte (vérifiez que /etc/sudoers inclut /private/etc/sudoers.d).")
        }
        return result
    }

    func revokeAuthorization() -> AuthorizationResult {
        disengage()
        let result = runAsAdministrator("/bin/rm -f \(Self.sudoersPath)",
            prompt: "Claude Awake va retirer son autorisation de gérer la veille capot fermé.")
        refreshAuthorization()
        return result
    }

    private func runAsAdministrator(_ command: String, prompt: String) -> AuthorizationResult {
        let source = "do shell script \(appleScriptString(command)) with prompt \(appleScriptString(prompt)) with administrator privileges"
        guard let script = NSAppleScript(source: source) else { return .failure("Script invalide.") }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? Int) == -128 { return .cancelled }
            return .failure(error[NSAppleScript.errorMessage] as? String ?? "Erreur inconnue.")
        }
        return .success
    }

    private func appleScriptString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// État du capot et des écrans.
enum Clamshell {
    private static func rootDomainBool(_ key: String) -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() else { return nil }
        return value as? Bool
    }

    static var isClosed: Bool { rootDomainBool("AppleClamshellState") ?? false }

    static var hasExternalDisplay: Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return false }
        return displays.contains { CGDisplayIsBuiltin($0) == 0 }
    }

    /// Vrai si, en temps normal, le Mac devrait dormir dans son état actuel (capot fermé, pas d'écran externe).
    static var shouldBeAsleep: Bool {
        isClosed && ((rootDomainBool("AppleClamshellCausesSleep") ?? false) || !hasExternalDisplay)
    }

    static func sleepNow() {
        Shell.run("/usr/bin/pmset", ["sleepnow"])
    }
}
