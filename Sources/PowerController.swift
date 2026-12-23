import AppKit
import Foundation
import IOKit
import IOKit.pwr_mgt

/// IOKit "PreventUserIdleSystemSleep" assertion: prevents idle sleep
/// (lid open). The display can still turn off. The kernel releases the assertion
/// automatically if the app crashes.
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

/// "Closed lid" mode: macOS ignores assertions when the lid is closed without an external display.
/// The only reliable way is `pmset -a disablesleep 1`, which requires root. A sudoers rule
/// limited to those two exact commands is installed once (administrator password).
///
/// `disablesleep` is persistent: if it stayed on after a crash, the Mac would never sleep again.
/// Three safeguards:
///  1. a detached "watchdog" process monitors the app and restores sleep if it dies;
///  2. a persistent marker restores sleep on the next launch (e.g. after a power cut);
///  3. signals and uncaught exceptions restore sleep before quitting.
final class ClosedLidController {
    static let sudoersPath = "/private/etc/sudoers.d/claude-awake"
    private static let markerKey = "closedLidEngaged"

    private(set) var isAuthorized = false
    private(set) var isEngaged = false
    private var watchdog: Process?

    func refreshAuthorization() {
        isAuthorized = Shell.run("/usr/bin/sudo", ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "1"]).status == 0
    }

    /// Call at launch: restores sleep if a previous run ended badly.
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

    /// Safe to call from an exception handler (captures no state).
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

    // MARK: Administrator authorization

    enum AuthorizationResult {
        case success
        case cancelled
        case failure(String)
    }

    func authorize() -> AuthorizationResult {
        let user = NSUserName().filter { $0.isLetter || $0.isNumber || "._-".contains($0) }
        guard !user.isEmpty else { return .failure("Invalid user name.") }
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        let command = """
        set -e; T=$(/usr/bin/mktemp /private/tmp/claude-awake.XXXXXX); \
        /bin/echo '\(rule)' > "$T"; /usr/sbin/visudo -cf "$T" >/dev/null; \
        /usr/sbin/chown root:wheel "$T"; /bin/chmod 0440 "$T"; \
        /bin/mkdir -p /private/etc/sudoers.d; /bin/mv -f "$T" \(Self.sudoersPath)
        """
        let result = runAsAdministrator(command,
            prompt: "Claude Awake wants to be able to temporarily disable closed-lid sleep while Claude, ChatGPT or Codex is working.")
        refreshAuthorization()
        if case .success = result, !isAuthorized {
            return .failure("The rule was installed but sudo ignores it (check that /etc/sudoers includes /private/etc/sudoers.d).")
        }
        return result
    }

    func revokeAuthorization() -> AuthorizationResult {
        disengage()
        let result = runAsAdministrator("/bin/rm -f \(Self.sudoersPath)",
            prompt: "Claude Awake is about to remove its permission to manage closed-lid sleep.")
        refreshAuthorization()
        return result
    }

    private func runAsAdministrator(_ command: String, prompt: String) -> AuthorizationResult {
        let source = "do shell script \(appleScriptString(command)) with prompt \(appleScriptString(prompt)) with administrator privileges"
        guard let script = NSAppleScript(source: source) else { return .failure("Invalid script.") }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? Int) == -128 { return .cancelled }
            return .failure(error[NSAppleScript.errorMessage] as? String ?? "Unknown error.")
        }
        return .success
    }

    private func appleScriptString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// Lid and display state.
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

    /// True if the Mac would normally be asleep in its current state (lid closed, no external display).
    static var shouldBeAsleep: Bool {
        isClosed && ((rootDomainBool("AppleClamshellCausesSleep") ?? false) || !hasExternalDisplay)
    }

    static func sleepNow() {
        Shell.run("/usr/bin/pmset", ["sleepnow"])
    }
}
