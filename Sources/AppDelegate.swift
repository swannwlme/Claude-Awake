import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Phase: Equatable {
        case working
        case idle
        case paused
        case safety(String)
    }

    /// Délai avant de rétablir la veille quand la dernière session se termine (évite les va-et-vient).
    private static let releaseGrace: TimeInterval = 10
    private static let closedLidKey = "closedLidEnabled"
    private static let onboardedKey = "didOnboard"

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let store = SessionStore()
    private let codex = CodexMonitor()
    private var watcher: FileWatcher?
    private let power = PowerController()
    private let lid = ClosedLidController()
    private var safety: SafetyMonitor!

    private var sessions: [SessionRecord] = []
    private var pausedUntil: Date?
    private var releaseWork: DispatchWorkItem?
    private var timer: Timer?
    private var hooksError: String?
    private var signalSources: [DispatchSourceSignal] = []
    private var phase: Phase = .idle

    private let defaults = UserDefaults.standard

    private var engaged: Bool { power.isActive || lid.isEngaged }

    // MARK: Cycle de vie

    func applicationDidFinishLaunching(_ notification: Notification) {
        if isAnotherInstanceRunning() {
            NSApp.terminate(nil)
            return
        }
        defaults.register(defaults: [Self.closedLidKey: true])

        lid.recoverAfterCrash()
        safety = SafetyMonitor()
        setupStatusItem()
        installHooks()
        setupObservers()
        setupCrashProtection()
        evaluate()
        firstLaunchIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        shutdown()
    }

    private func shutdown() {
        releaseWork?.cancel()
        power.allowSleep()
        lid.disengage()
    }

    private func isAnotherInstanceRunning() -> Bool {
        let id = Bundle.main.bundleIdentifier ?? Paths.bundleIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .contains { $0.processIdentifier != getpid() }
    }

    private func installHooks() {
        do {
            try HooksInstaller.install()
            hooksError = nil
        } catch {
            hooksError = error.localizedDescription
        }
    }

    private func setupObservers() {
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(evaluate), name: Paths.sessionsChanged, object: nil,
            suspensionBehavior: .deliverImmediately)

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(evaluate),
                           name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(evaluate), name: .powerSourceChanged, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(evaluate), name: NSWorkspace.didWakeNotification, object: nil)

        // Réaction rapide aux arrêts et aux tâches ChatGPT / Codex ; le minuteur reste le filet de sécurité.
        watcher = FileWatcher(directories: [Paths.claudeStatus, Paths.codexSessions]) { [weak self] in
            self?.evaluate()
        }

        let timer = Timer(timeInterval: 15, target: self, selector: #selector(evaluate), userInfo: nil, repeats: true)
        timer.tolerance = 3
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Garantit que la veille est rétablie si l'app est tuée ou plante.
    private func setupCrashProtection() {
        for sig in [SIGTERM, SIGINT, SIGHUP, SIGQUIT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.shutdown()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
        NSSetUncaughtExceptionHandler { _ in
            ClosedLidController.emergencyReset()
        }
    }

    private func firstLaunchIfNeeded() {
        guard !defaults.bool(forKey: Self.onboardedKey) else { return }
        defaults.set(true, forKey: Self.onboardedKey)
        LoginItem.setEnabled(true)
        if !lid.isAuthorized {
            DispatchQueue.main.async { self.promptClosedLidSetup() }
        }
    }

    // MARK: Logique principale

    @objc private func evaluate() {
        sessions = currentSessions()
        safety.refresh()
        if let until = pausedUntil, until <= Date() { pausedUntil = nil }

        phase = computePhase()
        switch phase {
        case .working:
            releaseWork?.cancel()
            releaseWork = nil
            engage()
        case .idle:
            if engaged && releaseWork == nil { scheduleRelease() }
        case .paused, .safety:
            releaseWork?.cancel()
            releaseWork = nil
            release()
        }
        updateStatusIcon()
    }

    /// Toutes les tâches en cours : Claude Code (hooks) et ChatGPT / Codex (journaux).
    private func currentSessions() -> [SessionRecord] {
        (store.activeSessions() + codex.activeSessions()).sorted { $0.startedAt < $1.startedAt }
    }

    /// « Claude », « ChatGPT et Claude »… selon les outils réellement au travail.
    private var workingNames: String {
        ListFormatter.localizedString(byJoining: Set(sessions.map { ($0.source ?? .claude).label }).sorted())
    }

    private var workingText: String {
        let names = workingNames
        return Set(sessions.map { $0.source ?? .claude }).count > 1 ? "\(names) travaillent" : "\(names) travaille"
    }

    private func computePhase() -> Phase {
        if pausedUntil != nil { return .paused }
        if sessions.isEmpty { return .idle }
        if let reason = safety.blockingReason { return .safety(reason) }
        return .working
    }

    private func engage() {
        let count = sessions.count
        power.preventIdleSleep(reason: "\(workingText) (\(count) session\(count > 1 ? "s" : ""))")
        if defaults.bool(forKey: Self.closedLidKey) && lid.isAuthorized {
            lid.engage()
        } else {
            lid.disengage()
        }
    }

    private func scheduleRelease() {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.releaseWork = nil
            self.sessions = self.currentSessions()
            if self.computePhase() == .idle { self.release() }
            self.updateStatusIcon()
        }
        releaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseGrace, execute: work)
    }

    private func release() {
        guard engaged else { return }
        let lidWasEngaged = lid.isEngaged
        power.allowSleep()
        lid.disengage()
        // Si le capot est fermé, le Mac aurait dû dormir : on rétablit ce comportement.
        if lidWasEngaged {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, !self.engaged, Clamshell.shouldBeAsleep else { return }
                Clamshell.sleepNow()
            }
        }
    }

    // MARK: Barre des menus

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let symbol: String
        let tooltip: String
        switch phase {
        case .working:
            symbol = "cup.and.heat.waves.fill"
            tooltip = "\(workingText) — Mac maintenu éveillé"
        case .idle:
            symbol = engaged ? "cup.and.heat.waves" : "moon.zzz"
            tooltip = "Aucune tâche en cours — veille normale"
        case .paused:
            symbol = "pause.circle"
            tooltip = "Protection en pause"
        case .safety(let reason):
            symbol = "exclamationmark.triangle"
            tooltip = "\(reason) — veille rétablie"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
            ?? NSImage(systemSymbolName: "moon.zzz", accessibilityDescription: tooltip)
        image?.isTemplate = true
        button.image = image
        button.toolTip = "Claude Awake — \(tooltip)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        sessions = currentSessions()
        safety.refresh()
        menu.removeAllItems()

        menu.addItem(disabledItem("Claude Awake", bold: true))
        menu.addItem(disabledItem(statusDescription()))

        if lid.isEngaged {
            menu.addItem(disabledItem("Veille capot fermé désactivée"))
        }

        if !sessions.isEmpty {
            menu.addItem(.separator())
            menu.addItem(disabledItem("Sessions actives (\(sessions.count))"))
            for session in sessions {
                let item = disabledItem("   \((session.source ?? .claude).label) · \(session.projectName) — depuis \(duration(since: session.startedAt))")
                item.toolTip = session.cwd
                menu.addItem(item)
            }
        }

        if let hooksError {
            menu.addItem(.separator())
            menu.addItem(disabledItem("⚠︎ Hooks non installés : \(hooksError)"))
        }

        menu.addItem(.separator())
        if let until = pausedUntil {
            let text = until == .distantFuture
                ? "En pause jusqu'à réactivation"
                : "En pause jusqu'à \(until.formatted(date: .omitted, time: .shortened))"
            menu.addItem(disabledItem(text))
            menu.addItem(actionItem("Reprendre la protection", #selector(resume), key: "p"))
        } else {
            let pauseItem = NSMenuItem(title: "Mettre en pause", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.addItem(actionItem("15 minutes", #selector(pause(_:)), tag: 15))
            sub.addItem(actionItem("1 heure", #selector(pause(_:)), tag: 60))
            sub.addItem(actionItem("4 heures", #selector(pause(_:)), tag: 240))
            sub.addItem(actionItem("Jusqu'à réactivation", #selector(pause(_:)), tag: 0))
            pauseItem.submenu = sub
            menu.addItem(pauseItem)
        }

        let lidItem = actionItem(lid.isAuthorized ? "Rester éveillé capot fermé" : "Rester éveillé capot fermé…",
                                 #selector(toggleClosedLid))
        lidItem.state = (lid.isAuthorized && defaults.bool(forKey: Self.closedLidKey)) ? .on : .off
        menu.addItem(lidItem)

        let loginItem = actionItem("Lancer au démarrage", #selector(toggleLoginItem))
        loginItem.state = LoginItem.isEnabled ? .on : (LoginItem.requiresApproval ? .mixed : .off)
        menu.addItem(loginItem)

        let advanced = NSMenuItem(title: "Avancé", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.addItem(actionItem("Réinstaller les hooks Claude Code", #selector(reinstallHooks)))
        sub.addItem(actionItem("Retirer les hooks Claude Code", #selector(removeHooks)))
        if lid.isAuthorized {
            sub.addItem(actionItem("Retirer l'autorisation capot fermé…", #selector(revokeClosedLid)))
        }
        sub.addItem(.separator())
        sub.addItem(actionItem("Ouvrir le dossier des sessions", #selector(openSessionsFolder)))
        advanced.submenu = sub
        menu.addItem(advanced)

        menu.addItem(.separator())
        menu.addItem(actionItem("Quitter Claude Awake", #selector(quit), key: "q"))
    }

    private func statusDescription() -> String {
        switch phase {
        case .working:
            return "● \(workingText) — Mac maintenu éveillé"
        case .idle:
            return engaged ? "○ Tâches terminées — retour à la veille…" : "○ Aucune tâche en cours — veille normale"
        case .paused:
            return sessions.isEmpty ? "⏸ Protection en pause" : "⏸ En pause — \(workingText), veille normale"
        case .safety(let reason):
            return "⚠︎ \(reason) — veille rétablie"
        }
    }

    private func duration(since date: Date) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.zeroFormattingBehavior = .dropLeading
        let interval = max(60, Date().timeIntervalSince(date))
        return formatter.string(from: interval) ?? "—"
    }

    private func disabledItem(_ title: String, bold: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        if bold {
            item.attributedTitle = NSAttributedString(
                string: title, attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)])
        }
        return item
    }

    private func actionItem(_ title: String, _ action: Selector, key: String = "", tag: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.tag = tag
        item.isEnabled = true
        return item
    }

    // MARK: Actions

    @objc private func pause(_ sender: NSMenuItem) {
        pausedUntil = sender.tag == 0 ? .distantFuture : Date().addingTimeInterval(TimeInterval(sender.tag * 60))
        evaluate()
    }

    @objc private func resume() {
        pausedUntil = nil
        evaluate()
    }

    @objc private func toggleClosedLid() {
        if !lid.isAuthorized {
            promptClosedLidSetup()
            return
        }
        defaults.set(!defaults.bool(forKey: Self.closedLidKey), forKey: Self.closedLidKey)
        evaluate()
    }

    private func promptClosedLidSetup() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Garder le Mac éveillé capot fermé ?"
        alert.informativeText = """
        macOS met le Mac en veille dès que le capot est fermé, même si une application le demande. \
        Pour l'éviter pendant que Claude, ChatGPT ou Codex travaille, Claude Awake doit être autorisé une seule fois \
        (mot de passe administrateur) à exécuter « pmset disablesleep 0/1 », et rien d'autre.

        La veille est rétablie dès que la tâche se termine, en cas de batterie faible, de surchauffe ou de crash.
        """
        alert.addButton(withTitle: "Autoriser…")
        alert.addButton(withTitle: "Plus tard")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        switch lid.authorize() {
        case .success:
            defaults.set(true, forKey: Self.closedLidKey)
        case .cancelled:
            break
        case .failure(let message):
            showError("Impossible d'activer le mode capot fermé", message)
        }
        evaluate()
    }

    @objc private func revokeClosedLid() {
        NSApp.activate(ignoringOtherApps: true)
        if case .failure(let message) = lid.revokeAuthorization() {
            showError("Impossible de retirer l'autorisation", message)
        }
        evaluate()
    }

    @objc private func toggleLoginItem() {
        if let error = LoginItem.setEnabled(!LoginItem.isEnabled) {
            showError("Impossible de modifier le démarrage automatique", error.localizedDescription)
        }
    }

    @objc private func reinstallHooks() {
        installHooks()
        if let hooksError {
            showError("Impossible d'installer les hooks", hooksError)
        }
    }

    @objc private func removeHooks() {
        do {
            try HooksInstaller.uninstall()
            hooksError = "retirés manuellement (relancez l'app ou réinstallez-les)"
        } catch {
            showError("Impossible de retirer les hooks", error.localizedDescription)
        }
    }

    @objc private func openSessionsFolder() {
        try? FileManager.default.createDirectory(at: Paths.sessionsDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Paths.sessionsDirectory)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func showError(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
