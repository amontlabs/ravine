import AppKit
import RavineAppCore
import RavineClient

/// What the app delegate asks of AppKit, and shows, while it quits. A test gives its own, so that
/// nothing ends and nothing shows.
@MainActor
struct QuitSurface {
    var terminate: () -> Void = { NSApp.terminate(nil) }
    var reply: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    /// Says why the computers could not be stopped; whether to quit and leave them running.
    var quitsWithComputersRunning: (_ reason: String) -> Bool = { reason in
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Couldn't stop all computers."
        alert.informativeText = reason
        alert.addButton(withTitle: "Stay Open")
        alert.addButton(withTitle: "Quit and Keep Running")
        return alert.runModal() == .alertSecondButtonReturn
    }
    var showsProgress = true
}

/// Owns the fleet for the life of the process: it connects once the app has launched (starting
/// the bundled `ravine-engine` alongside the app if none is running yet), handles quit choices
/// when computers are active, stops an idle app-launched engine cleanly, and closes its
/// presenter connections before the app exits (`quitting-the-mac-app`).
@MainActor
public final class RavineAppDelegate: NSObject, NSApplicationDelegate {
    private let engineLauncher: EngineLauncher
    /// This Mac and every remote host of `{data}/hosts.json` (`multi-host-fleet`).
    let fleet: FleetStore
    let shell = ShellState()
    private lazy var model = ShellModel(fleet: fleet, shell: shell)
    private lazy var mainWindow: MainWindowController = MainWindowController(model, slots: .app(model) { [weak self] in self?.mainWindow.root?.stage })
    private lazy var settings = SettingsWindow()
    private lazy var menu = MainMenu(model, app: MainMenu.App(
        showWindow: { [weak self] in self?.mainWindow.show() },
        quit: { [weak self] in self?.requestQuit(override: $0) },
        showSettings: { [weak self] in self?.settings.show() }))
    private var statusItem: StatusItem?
    private var engineStartTask: Task<Void, Never>?
    private var termination = TerminationPhase.running
    private var quitOverride: QuitBehavior?
    private var quitTask: Task<Void, Never>?
    private var quitTimeoutTask: Task<Void, Never>?
    private var quitProgressPanel: NSPanel?
    private let quitSurface: QuitSurface

    /// The longest a quit waits for the presenter to close its connections.
    private static let stopLimit: Duration = .seconds(2)
    /// The longest an idle engine stop waits for `ravine-engine` to release its directory lock.
    private static let engineExitLimit: Duration = .milliseconds(1500)
    /// The longest "Stop Computers and Quit" waits for computers to reach `.stopped`.
    private static let computerStopLimit: Duration = .seconds(20)

    override public init() {
        let launcher = EngineLauncher(config: .bundledApp())
        self.engineLauncher = launcher
        let data = launcher.config.dataDirectory
        do {
            self.fleet = try FleetStore(dataDirectory: data, defaults: .standard, tracer: AppTracer.shared)
        } catch {
            fatalError("Failed to open Ravine presenter: \(error)")
        }
        self.quitSurface = QuitSurface()
        super.init()
        self.fleet.onLocalLive = { launcher.noteEngineAnswered() }
    }

    init(launcher: EngineLauncher, fleet: FleetStore, quitSurface: QuitSurface) {
        self.engineLauncher = launcher
        self.fleet = fleet
        self.quitSurface = quitSurface
        super.init()
        self.fleet.onLocalLive = { launcher.noteEngineAnswered() }
    }

    /// Triggers termination with a one-off override (`nil` follows the saved `QuitBehavior`). AppKit
    /// may refuse it without asking the delegate, as while a Save panel is up: the override is of this
    /// quit alone, never of a later one.
    func requestQuit(override behavior: QuitBehavior? = nil) {
        quitOverride = behavior
        quitSurface.terminate()
        quitOverride = nil
    }

    public func applicationWillFinishLaunching(_ notification: Notification) {
        RavineFonts.registerIfNeeded()
        // Before the window is made, so the tracer sees it land. Adds nothing unless RAVINE_TRACE
        // turns tracing on.
        AppKitTracer.shared.install()
        // Before the app has launched, which is when AppKit adds what it adds to the menus.
        menu.install()
        // Ravine has one window: no tab bar, and no tab commands in the menus.
        NSWindow.allowsAutomaticWindowTabbing = false
        let saved = UserDefaults.standard.string(forKey: AppearanceChoice.storageKey)
        NSApp.appearance = (saved.flatMap(AppearanceChoice.init(rawValue:)) ?? .system).appearance
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Run outside an app bundle, the process starts unable to activate: no Dock icon, no
        // menus and no key window. Inside a bundle this changes nothing.
        NSApp.setActivationPolicy(.regular)
        NSApp.applicationIconImage = RavineIconRenderer.appIconImage()
        KeyboardFocusTracker.shared.install()
        mainWindow.show()
        statusItem = StatusItem(
            model, showWindow: { [weak self] in self?.mainWindow.show() }, quit: { [weak self] in self?.requestQuit() })
        // Never taken away: the delegate lives as long as the app.
        _ = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [fleet] _ in
            MainActor.assumeIsolated { fleet.macWillSleep() }
        }
        // `ravine server add` in a terminal changes the servers while the app is behind.
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [fleet] _ in
            MainActor.assumeIsolated { _ = fleet.rereadRegistry() }
        }
        fleet.start()
        let launcher = engineLauncher, fleet = fleet
        engineStartTask = Task { @MainActor in
            if (try? await launcher.ensureStartedAsync()) != nil, !fleet.bridge.isClosed {
                try? fleet.bridge.reconnect(.local)
            }
        }
    }

    /// The menu bar item keeps Ravine in reach after its window closes.
    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// A click on the Dock icon brings the window back when no window of the app is on screen.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !sender.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) else { return true }
        mainWindow.show()
        return false
    }

    /// Coordinates quitting (`quitting-the-mac-app`):
    /// - 0 active computers: stops an app-launched engine cleanly if still idle, then exits.
    /// - 1+ active computers: asks (or follows the saved setting / `⌥⌘Q` override) whether to
    ///   keep computers running in the background or stop them and quit.
    /// - A second Quit while stopping always exits immediately so the app can never hang.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let overrideChoice = quitOverride
        quitOverride = nil
        switch termination.askToQuit() {
        case .alreadyAsking:
            NSApp.activate()
            return .terminateLater
        case .quitNow:
            cleanupQuitWork()
            stopTracing()
            return .terminateNow
        case .beginQuit:
            break
        }

        let plan = QuitPlan.decide(
            isLive: fleet.bridge.connectionState(on: .local).isLive,
            projection: localProjection(),
            savedBehavior: QuitBehavior.load(),
            override: overrideChoice,
            making: fleet.recipeRuns.compactMap(\.making)
        )
        carryOut(plan)
        return .terminateLater
    }

    /// This Mac's projection for quit planning: directly from `bridge.projection` when This Mac is
    /// shown, or reconstructed from `bridge.host(.local)` while the window shows a remote server.
    private func localProjection() -> RavineProjection? {
        let bridge = fleet.bridge
        if bridge.shownHost == .local { return bridge.projection }
        guard let local = bridge.host(.local), let history = local.history, let computers = local.computers else { return nil }
        let json = JSONValue.members([
            "v": .int(10),
            "history": .string(history),
            "seq": .uint(0),
            "computers": .array(computers.map { c in
                .members([
                    "id": .uint(c.id), "name": .string(c.name), "state": .string(c.state.rawValue),
                    "network_mode": .string(c.networkMode.rawValue), "hosts": .array([]), "read_hosts": .array([]),
                    "ask_unlisted": .bool(false), "ask_revision": .uint(c.askRevision), "services": .array([]),
                    "pause_cause": c.pauseCause.map { .string($0.rawValue) },
                ])
            }),
            "secrets": .array([]), "attachments": .array([]), "links": .array([]), "ports": .array([]),
            "listeners": .array([]), "port_grants": .array([]), "operations": .array([]),
            "rules": .array([]), "ask_lines": .array([]), "extensions": .array([]),
        ])
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(RavineProjection.self, from: json.json())
    }

    private func carryOut(_ plan: QuitPlan) {
        switch plan {
        case .confirmStopping(let making, let next):
            _ = termination.enterAsking()
            quitTask = Task { @MainActor [weak self] in
                self?.confirmStopping(making, then: next)
            }
        case .quitUnconnected:
            finishQuittingApp(limit: Self.stopLimit + Self.engineExitLimit) { fleet, launcher in
                await QuitWork.stopUnconnectedEngine(
                    fleet: fleet, launcher: launcher, within: Self.stopLimit + Self.engineExitLimit)
            }
        case .keepRunningAndQuit:
            finishQuittingAppOnly()
        case .stopIdleEngineAndQuit:
            finishStoppingEngineAndQuit()
        case .prompt(let summary):
            _ = termination.enterAsking()
            quitTask = Task { @MainActor [weak self] in
                self?.runQuitPrompt(summary: summary)
            }
        case .stopComputersAndQuit:
            beginStoppingComputersAndQuit()
        }
    }

    /// Asks before a quit ends the making of computers from recipes. They end with the quit's own work
    /// (`QuitWork`), so a no to what is asked after this leaves them going.
    private func confirmStopping(_ making: [RecipeSetupRun.Making], then next: QuitPlan) {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = QuitMakingWords.headline(making)
        alert.informativeText = QuitMakingWords.detail(making)
        alert.addButton(withTitle: "Quit").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            cancelQuitOnce()
            return
        }
        guard termination.enterQuittingApp() else { return }
        carryOut(next)
    }

    private func runQuitPrompt(summary: ActiveComputersSummary) {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = summary.headline
        alert.informativeText = summary.detail + "\n\nYou can change this anytime in Settings (⌘,)."
        alert.addButton(withTitle: "Keep Running in Background")
        let stopButton = alert.addButton(withTitle: "Stop Computers and Quit")
        stopButton.hasDestructiveAction = true
        if summary.hasSetupBlocker && summary.stoppable.isEmpty && summary.transitioning.isEmpty {
            stopButton.isEnabled = false
        }
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again (make this the default)"

        let response = alert.runModal()
        let remember = alert.suppressionButton?.state == .on
        let choice: QuitPromptChoice = switch response {
        case .alertFirstButtonReturn: .keepRunning(remember: remember)
        case .alertSecondButtonReturn: .stopComputers(remember: remember)
        default: .cancel
        }

        let resolution = QuitPromptResolution.resolve(choice)
        if let saved = resolution.newSavedBehavior {
            saved.save()
        }
        switch resolution.action {
        case .cancel:
            cancelQuitOnce()
        case .keepRunningAndQuit:
            _ = termination.enterQuittingApp()
            finishQuittingAppOnly()
        case .stopComputersAndQuit:
            beginStoppingComputersAndQuit()
        }
    }

    private func beginStoppingComputersAndQuit() {
        guard termination.enterStoppingComputers() else { return }
        let model = QuitProgressModel(status: "Stopping computers…")
        if quitSurface.showsProgress { showQuitProgressPanel(model: model) }
        quitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await QuitWork.stopComputers(fleet: self.fleet, within: Self.computerStopLimit)
            self.dismissQuitProgressPanel()
            switch outcome {
            case .allStopped:
                self.finishAfterAllComputersStopped()
            case .cancelled:
                break
            case .failed(let reason):
                // AppKit waits for its answer until the person gave theirs. Asked to terminate anew from
                // this task it would turn the run loop inside it, and no other task of the main actor,
                // the one that answers AppKit among them, runs before this one returns.
                if self.quitSurface.quitsWithComputersRunning(reason) {
                    _ = self.termination.enterQuittingApp()
                    self.finishQuittingAppOnly()
                } else {
                    try? self.fleet.reopenBridge()
                    self.cancelQuitOnce()
                }
            }
        }
    }

    /// Finishes quitting after `QuitWork.stopComputers` already closed the presenter with `.stopAll`.
    private func finishAfterAllComputersStopped() {
        guard termination.enterStoppingEngine() else {
            finishQuittingAppOnly()
            return
        }
        let fleet = fleet
        let launcher = engineLauncher
        engineStartTask?.cancel()
        launcher.suppressAutoStart()
        quitTask = Task { @MainActor [weak self] in
            async let remoteHosts: Void = fleet.stopRemoteHosts()
            async let engineExit: Bool = launcher.waitForEngineExit(timeout: Self.engineExitLimit)
            await remoteHosts
            _ = await engineExit
            self?.replyOnce()
        }
        quitTimeoutTask?.cancel()
        quitTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.stopLimit + Self.engineExitLimit + .milliseconds(500))
            self?.replyOnce()
        }
    }

    private func finishStoppingEngineAndQuit() {
        guard termination.enterStoppingEngine() else {
            finishQuittingAppOnly()
            return
        }
        let fleet = fleet
        let launcher = engineLauncher
        engineStartTask?.cancel()
        // Prevent any reconnect loop from respawning `ravine-engine` once it exits.
        launcher.suppressAutoStart()
        quitTask = Task { @MainActor [weak self] in
            await QuitWork.stopEngine(fleet: fleet, within: Self.stopLimit) {
                _ = await launcher.waitForEngineExit(timeout: Self.engineExitLimit)
            }
            self?.replyOnce()
        }
        quitTimeoutTask?.cancel()
        quitTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.stopLimit + Self.engineExitLimit + .milliseconds(500))
            self?.replyOnce()
        }
    }

    private func finishQuittingAppOnly() {
        finishQuittingApp(limit: Self.stopLimit) { fleet, _ in
            await QuitWork.leaveEngine(fleet: fleet, within: Self.stopLimit)
        }
    }

    /// Runs `work`, then quits; quits once `limit` has passed whether it has ended or not.
    private func finishQuittingApp(
        limit: Duration, _ work: @escaping @MainActor (FleetStore, EngineLauncher) async -> Void
    ) {
        let fleet = fleet
        let launcher = engineLauncher
        engineStartTask?.cancel()
        launcher.suppressAutoStart()
        quitTask = Task { @MainActor [weak self] in
            await work(fleet, launcher)
            self?.replyOnce()
        }
        quitTimeoutTask?.cancel()
        quitTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            self?.replyOnce()
        }
    }

    private func showQuitProgressPanel(model: QuitProgressModel) {
        dismissQuitProgressPanel()
        let view = QuitStopPane(
            model,
            onCancel: { [weak self] in
                guard let self else { return }
                self.cleanupQuitWork()
                try? self.fleet.reopenBridge()
                self.cancelQuitOnce()
            },
            onKeepRunning: { [weak self] in
                guard let self else { return }
                self.cleanupQuitWork()
                _ = self.termination.enterQuittingApp()
                self.finishQuittingAppOnly()
            }
        )
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: view.fittingSize),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.contentView = view
        panel.center()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        quitProgressPanel = panel
    }

    private func dismissQuitProgressPanel() {
        quitProgressPanel?.orderOut(nil)
        quitProgressPanel?.close()
        quitProgressPanel = nil
    }

    private func cleanupQuitWork() {
        quitTask?.cancel()
        quitTask = nil
        quitTimeoutTask?.cancel()
        quitTimeoutTask = nil
        dismissQuitProgressPanel()
    }

    private func cancelQuitOnce() {
        guard termination.cancel() else { return }
        quitSurface.reply(false)
    }

    private func replyOnce() {
        guard termination.reply() else { return }
        cleanupQuitWork()
        stopTracing()
        quitSurface.reply(true)
    }

    /// Writes the trace to disk and stops observing AppKit, before the app quits. `SIGUSR1`
    /// stays ignored, so a late `kill -USR1` cannot end the app while it finishes quitting.
    private func stopTracing() {
        AppTracer.shared.flush()
        AppKitTracer.shared.uninstall(restoreSignal: false)
    }
}

extension ShellSlots {
    /// The parts of the app in the places of the window. `stage` is what the window shows now.
    static func app(_ model: ShellModel, stage: @escaping @MainActor () -> NSView?) -> ShellSlots {
        ShellSlots(
            overview: { OverviewView(bridge: model.bridge, window: model.window, shell: model.shell, host: model.host) },
            workspace: {
                WorkspaceView(
                    bridge: model.bridge, window: model.window, shell: model.shell,
                    computer: $0, fleet: model.fleet, host: model.host)
            },
            dock: { host, content in
                switch (host, content) {
                case (.computer(let id), .boundary):
                    BoundaryDock(bridge: model.bridge, window: model.window, shell: model.shell, computer: id, host: model.host)
                case (.overview, .boundary): nil
                case (_, .secrets(let returns)):
                    SecretsDock(
                        bridge: model.bridge, window: model.window, shell: model.shell, host: host,
                        server: model.host, returnsToBoundary: returns
                    ) {
                        model.fleet.secretsReadableByHostRoot(model.host)
                    }
                }
            },
            panel: { panel in
                switch panel {
                case .newComputer: NewComputerPanel.panel(model)
                case .jumpTo: JumpToPanel.panel(model)
                case .extensions: ExtensionsPanel.panel(model)
                case .hosts: ServersPanel.panel(model)
                }
            },
            receipt: { command, _ in (stage() as? WorkspaceView)?.receipt(command) ?? false })
    }
}
