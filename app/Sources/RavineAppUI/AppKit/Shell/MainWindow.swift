import AppKit
import Carbon.HIToolbox
import RavineAppCore
import RavineClient

/// What the parts of the app put in the window's places.
struct ShellSlots {
    /// The stage reaches under the dock, which sits at its trailing edge: what must stay in view keeps
    /// to the stage's safe area.
    var overview: @MainActor () -> NSView
    var workspace: @MainActor (_ computer: UInt64) -> NSView
    /// Nil for a dock the stage shows itself.
    var dock: @MainActor (DockHost, DockContent) -> NSView?
    var panel: @MainActor (ShellPanel) -> OverlayPanel?
    /// Copies the receipt on screen, or writes it to a file. Whether there was one.
    var receipt: @MainActor (_ command: ReceiptCommand, _ computer: UInt64) -> Bool

    enum ReceiptCommand { case copy, export }
}

/// Everything in the window: the top bar, the strips, then the servers beside the stage with its dock,
/// and over them the notices and what floats.
final class AppKitRootView: ShellPane {
    /// What the stage shows, by what makes it another one.
    private enum Stage: Equatable { case waiting(HostID), overview(HostID), computer(HostID, UInt64) }
    private struct Dock: Equatable { let stage: Stage, host: DockHost, content: DockContent }

    let topBar: AppKitTopBar
    let overlay = OverlayHost()
    private(set) var stage: NSView?
    /// What the dock beside the stage shows; nil while it is closed, or shown by the stage itself.
    private(set) var dock: (host: DockHost, content: DockContent, view: NSView)?
    private let slots: ShellSlots
    private let health: HealthStrip
    private let confirm: ConfirmStrip
    private let waiting: WaitingStrip
    private let sidebar: HostSidebar
    private let place = StagePlace()
    private var shownStage: Stage?

    init(_ model: ShellModel, slots: ShellSlots) {
        self.slots = slots
        topBar = AppKitTopBar(model)
        health = HealthStrip(model)
        confirm = ConfirmStrip(model)
        waiting = WaitingStrip(model)
        sidebar = HostSidebar(model)
        super.init(model, fill: .e1)
        let body = NSStackView(across: [sidebar, place], spacing: 0, align: .top)
        place.setContentHuggingPriority(.init(1), for: .horizontal)
        for view in [sidebar, place] { view.heightAnchor.constraint(equalTo: body.heightAnchor).isActive = true }
        body.setHuggingPriority(.init(1), for: .vertical)
        place.setContentHuggingPriority(.init(1), for: .vertical)
        let whole = NSStackView(down: [topBar, confirm, health, waiting, body], spacing: 0)
        // The body takes the height of the window: the window does not shrink to it.
        whole.setHuggingPriority(.init(1), for: .vertical)
        whole.pinShell(in: self)
        let toasts = Toasts(model)
        toasts.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toasts)
        toasts.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        toasts.bottomAnchor.constraint(equalTo: bottomAnchor).isActive = true
        overlay.pinShell(in: self)
        overlay.onBackdropClick = { [weak self] in
            AppKitTracer.shared.noteBackdropClick()
            self?.model.shell.close()
        }
    }

    override func refresh() { sidebar.isHidden = model.fleet.remoteHosts.isEmpty }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        waiting.windowHeight = size.height
        model.shell.isNarrowDock = size.width < DesignTokens.Layout.narrowDockBreakpoint
    }

    // MARK: What the places show

    override func startFollowing() -> [Task<Void, Never>] {
        [
            followShell { [weak self] in self?.wantedStage } _: { [weak self] _, _ in self?.showStage() },
            followShell { [weak self] in self?.wantedDock } _: { [weak self] _, _ in self?.showDock() },
            followShell { [model] in model.shell.overlay } _: { [weak self] _, _ in self?.showOverlay() },
        ] + followRecords { [model] in model.store } isShown: { FleetFollow.isVisible }
    }

    private var wantedStage: Stage {
        guard let state = model.store.projection else { return .waiting(model.host) }
        guard let id = model.store.activeComputerId, state.computer(id) != nil else { return .overview(model.host) }
        return .computer(model.host, id)
    }

    private var wantedDock: Dock? {
        guard let host = model.store.visibleDockHost, let content = model.shell.dock(for: host) else { return nil }
        return Dock(stage: wantedStage, host: host, content: content)
    }

    func showStage() {
        let wanted = wantedStage
        guard wanted != shownStage else { return }
        shownStage = wanted
        stage?.leaveShell()
        let view = switch wanted {
        case .waiting: EngineWaitPane(model)
        case .overview: slots.overview()
        case .computer(_, let id): slots.workspace(id)
        }
        place.stage = view
        stage = view
        // Over the new stage, or gone with the old one.
        dock?.view.leaveShell()
        place.dock = nil
        dock = nil
        showDock()
    }

    /// The dock sits under the spine of a computer, which keeps the whole width.
    func showDock() {
        let wanted = wantedDock
        // One dock that takes the place of another does not move.
        let slides = (dock == nil) != (wanted == nil)
        if let dock, wanted?.host != dock.host || wanted?.content != dock.content {
            if slides { place.layer?.fadeOut(pictureOf: dock.view, over: nil, seconds: DesignTokens.Motion.dockSeconds) }
            dock.view.leaveShell()
            place.dock = nil
            self.dock = nil
        }
        if dock == nil, let wanted, wanted.stage == shownStage, let view = slots.dock(wanted.host, wanted.content) {
            view.setAccessibilityElement(true)
            view.setAccessibilityRole(.group)
            view.setAccessibilityIdentifier(
                wanted.content.isSecrets ? RavineAccessibilityID.dockSecrets : RavineAccessibilityID.dockBoundary)
            place.dockTop = if case .computer = wanted.host { DesignTokens.Layout.spineHeight } else { 0 }
            place.dock = view
            if slides {
                view.layer?.appear(
                    from: CATransform3DMakeTranslation(DesignTokens.Layout.dockWidth, 0, 0), seconds: DesignTokens.Motion.dockSeconds)
            }
            dock = (wanted.host, wanted.content, view)
        }
        stage?.additionalSafeAreaInsets.right = dock == nil ? 0 : DesignTokens.Layout.dockWidth
        AppKitTracer.shared.noteDockChange()
    }

    func showOverlay() {
        let wanted = model.shell.overlay
        guard wanted != overlay.shown else { return }
        let panel: OverlayPanel? = switch wanted {
        case .none: nil
        case .switcher: Switcher.panel(model, at: topBar.convert(topBar.switcher.frame, to: overlay).minX)
        case .panel(let panel): slots.panel(panel)
        }
        AppKitTracer.shared.noteOverlayChange(from: overlay.shown, to: wanted)
        if let panel { overlay.show(wanted, panel) } else { overlay.hide() }
    }

    // MARK: Keys that work wherever the keyboard is

    /// The view that has the keyboard comes first: AppKit asks here once it left the key alone.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.type == .keyDown, !hasPresentation else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch Int(event.keyCode) {
        case kVK_Escape where modifiers.subtracting(.shift).isEmpty: return unwind()
        case kVK_Return where modifiers == .command: return model.shell.overlay == .none && ConfirmStrip.confirm(model)
        default: break
        }
        guard modifiers == [.command, .shift], model.shell.overlay == .none, KeyRepeat.focus(in: window) == .nothing,
              let id = model.store.activeComputerId else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": return slots.receipt(.copy, id)
        case "e": return slots.receipt(.export, id)
        default: return false
        }
    }

    /// A sheet or a popover takes the keys before the window does.
    private var hasPresentation: Bool {
        window?.attachedSheet != nil || window?.childWindows?.contains { child in
            child.isVisible && (child is NSPanel || NSStringFromClass(Swift.type(of: child)).contains("Popover"))
        } == true
    }

    /// Closes the topmost thing Escape closes. Whether there was one.
    func unwind() -> Bool {
        let shell = model.shell, store = model.store, host = shell.currentDockHost(for: store)
        let opened = store.activeComputerId.map { id in
            shell.isInspectorOpen(computer: id, lens: store.lens(of: id)) || !store.scope(of: id).isLive
        } ?? false
        guard shell.overlay != .none || shell.pendingConfirmation != nil || shell.dock(for: host) != nil || opened else { return false }
        let before = shell.overlay
        shell.unwindEscape(in: store)
        AppKitTracer.shared.noteEscape(before: before, after: shell.overlay)
        return true
    }
}

/// Where the stage and its dock are. It gives each its frame, so nothing they hold can make the window
/// larger or smaller.
private final class StagePlace: NSView {
    var stage: NSView? { didSet { take(stage, over: nil) } }
    var dock: NSView? { didSet { take(dock, over: stage) } }
    var dockTop: CGFloat = 0

    override var isFlipped: Bool { true }

    private func take(_ view: NSView?, over other: NSView?) {
        guard let view else { return }
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = []
        addSubview(view, positioned: other == nil ? .below : .above, relativeTo: other)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        stage?.frame = bounds
        let width = DesignTokens.Layout.dockWidth
        dock?.frame = NSRect(x: bounds.width - width, y: dockTop, width: width, height: max(bounds.height - dockTop, 0))
    }
}

/// The window. What it holds is made each time it opens and let go when it closes; what floats and which
/// docks are open live in `ShellState`, so a window opened again shows them as they were.
@MainActor
final class AppKitMainWindowController: NSWindowController, NSWindowDelegate {
    private let model: ShellModel
    private let slots: ShellSlots
    private var follows: [Task<Void, Never>] = []

    init(
        _ model: ShellModel, slots: ShellSlots, window: NSWindow = NSWindow(), autosaveName: String? = "RavineMainWindow"
    ) {
        self.model = model
        self.slots = slots
        super.init(window: window)
        Self.dress(window)
        window.delegate = self
        if let autosaveName, !window.setFrameUsingName(autosaveName) { window.center() }
        if let autosaveName { windowFrameAutosaveName = autosaveName }
        follows = followComputers()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    isolated deinit { for task in follows { task.cancel() } }

    var root: AppKitRootView? { window?.contentView as? AppKitRootView }

    /// The bar and the stage are one content view. An empty compact toolbar makes the title bar as high
    /// as the top bar, which centers the traffic lights on it.
    private static func dress(_ window: NSWindow) {
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.setContentSize(NSSize(width: 1260, height: 760))
        window.title = "Ravine"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentMinSize = NSSize(width: DesignTokens.Layout.minWindowWidth, height: 620)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        let toolbar = NSToolbar(identifier: "ravine.chrome")
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
    }

    /// Brings the window forward, with new content when it was closed.
    func show() {
        guard let window else { return }
        let isNew = root == nil
        fill(window)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        // AppKit gives the keyboard of a window it shows to the first field in it: the keys of the lenses
        // want none to have it.
        if isNew, root?.overlay.plate == nil { window.takeKeyboardBack() }
        NSApp.activate()
    }

    /// Puts what the window shows in it, unless it is there.
    func fill(_ window: NSWindow) {
        guard root == nil else { return }
        let content = AppKitRootView(model, slots: slots)
        window.contentView = content
        RavineMainWindow.current = window
        AppKitTracer.shared.attach(window: window, root: content, model: model)
        content.showStage()
        content.showOverlay()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window else { return }
        AppKitTracer.shared.detach()
        window.takeKeyboardBack()
        window.contentView = nil
        if RavineMainWindow.current === window { RavineMainWindow.current = nil }
    }

    /// Full screen has no traffic lights, and a toolbar would lay its own band over the top bar.
    func windowWillEnterFullScreen(_ notification: Notification) { window?.toolbar?.isVisible = false }

    func windowDidExitFullScreen(_ notification: Notification) {
        window?.toolbar?.isVisible = true
        root?.topBar.needsLayout = true
    }

    /// A key nothing in the window took. A digit alone goes to a lens of the computer on screen.
    override func keyDown(with event: NSEvent) {
        guard let id = model.store.activeComputerId, model.shell.overlay == .none,
              let lens = AppKitKeyboardFocusTracker.lens(for: KeyRepeat.Press(event))
        else { return super.keyDown(with: event) }
        model.store.selectLens(lens, computer: id)
    }

    /// Docks and questions name computers by number, which another server or another history gives to
    /// others: they go with the computers they were about, also while the window is closed.
    private func followComputers() -> [Task<Void, Never>] {
        struct Place: Equatable { let host: HostID, history: String? }
        return [
            followShell { [model] in Place(host: model.host, history: model.store.projection?.history) } _: { [model] before, _ in
                guard before != nil else { return }
                model.shell.retainComputerDocks(in: [])
                model.shell.cancelConfirmation()
            },
            followShell { [model] in model.store.projection == nil ? nil : model.store.peerTabOrder } _: { [model] _, order in
                guard let order else { return }
                model.shell.retainComputerDocks(in: Set(order))
                if let id = model.store.activeComputerId, !order.contains(id) { model.store.showOverview() }
            },
        ]
    }
}

/// Reads what is new in the records of the computers of `store` while `isShown`, and lets their apertures
/// age.
@MainActor
func followRecords(
    _ store: @escaping @MainActor () -> RavineStore, isShown: @escaping @MainActor () -> Bool
) -> [Task<Void, Never>] {
    struct Read: Equatable { let store: ObjectIdentifier, epoch: UInt64, isLive: Bool }
    let reads = CancellableTask(), ages = CancellableTask()
    return [
        followShell { Read(store: ObjectIdentifier(store()), epoch: store().epoch, isLive: store().connectionState.isLive) } _: { _, _ in
            reads.task = Task { [store = store()] in await FleetFollow.follow(store: store, while: isShown) }
        },
        followShell { FleetFollow.apertureClockKey(store: store()) } _: { _, _ in
            ages.task = Task { [store = store()] in
                guard let next = FleetFollow.nextApertureChange(store: store) else { return }
                let wait = max(0, TimelineAxis.span(GrainBenchClock.nowNs(), next)) / 1_000_000_000
                do { try await Task.sleep(for: .seconds(wait + 0.01)) } catch { return }
                let now = GrainBenchClock.nowNs()
                for computer in store.fleetSummary.computers where store.feed(computer.id).aperture.nextChangeNs.map({ $0 <= now }) == true {
                    store.refreshApertureClock(computer: computer.id, nowNs: now)
                }
            }
        },
    ]
}

/// A task that ends when another takes its place, or with what holds it.
@MainActor
private final class CancellableTask {
    var task: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    isolated deinit { task?.cancel() }
}

/// The stage before the engine's first state arrives.
private final class EngineWaitPane: ShellPane {
    private let title = NSTextField.shell(.ravine(.title, weight: .semibold), lines: 0)
    private let detail = NSTextField.shell(.ravine(.body), .ink2, lines: 0)
    private let spinner = ShellSpinner()
    private let retry = ShellButton(.raised)

    init(_ model: ShellModel) {
        super.init(model)
        retry.say("Reconnect now", symbol: "arrow.clockwise")
        retry.onPress = { model.store.reconnectNow() }
        let mark = ShellTag([.mark(44)])
        mark.heightAnchor.constraint(equalToConstant: 44).isActive = true
        let stack = NSStackView(views: [mark, spinner, title, detail, retry])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
        ])
    }

    override func refresh() {
        let state = model.store.connectionState
        spinner.isHidden = !state.isConnected
        retry.isHidden = state.isConnected
        guard case .disconnected(let error) = state else {
            title.say(nil)
            return detail.say(state.userMessage)
        }
        let (head, rest): (String, String?) = switch EngineWait.of(error, on: model.host) {
        case .starting:
            ("Ravine's engine is starting.", "The first start after an update can take longer. The app connects once it answers.")
        case .notRunning: ("Ravine is waiting for the engine.", "Start ravine-engine to connect automatically.")
        case .outOfReach(let server): ("\(server) is out of reach.", "Ravine tries again on its own.")
        case .failed(let why): (why, nil)
        }
        title.say(head)
        detail.say(rest)
    }
}
