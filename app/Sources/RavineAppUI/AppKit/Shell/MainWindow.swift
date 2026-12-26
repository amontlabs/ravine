import AppKit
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
final class RootView: ModelPane {
    /// What the stage shows, by what makes it another one: what it shows reads the bridge it was made on.
    private struct Stage: Equatable {
        enum Shown: Equatable { case waiting(HostID), overview(HostID), computer(HostID, UInt64) }
        let bridge: ObjectIdentifier, shown: Shown
    }
    private struct Overlay: Equatable { let bridge: ObjectIdentifier, shown: ShellOverlay }
    private struct Dock: Equatable { let stage: Stage, host: DockHost, content: DockContent }

    let topBar: TopBar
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
    /// The bridge the overlay was made on.
    private var overlayBridge: ObjectIdentifier?
    private var keyLoopRefresh: Task<Void, Never>?

    init(_ model: ShellModel, slots: ShellSlots) {
        self.slots = slots
        topBar = TopBar(model)
        health = HealthStrip(model)
        confirm = ConfirmStrip(model)
        waiting = WaitingStrip(model)
        sidebar = HostSidebar(model)
        super.init(model, background: .e1)
        // The body takes the height of the window: the window does not shrink to it.
        let body = Stack.filled([sidebar, place], spacing: 0), whole = Stack.column([topBar, confirm, health, waiting, body], spacing: 0)
        for view in [sidebar, place] { view.heightAnchor.constraint(equalTo: body.heightAnchor).isActive = true }
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] { place.setContentHuggingPriority(.init(1), for: axis) }
        for stack in [body, whole] { stack.setHuggingPriority(.init(1), for: .vertical) }
        whole.distribution = .fill
        pin(whole)
        pin(overlay)
        let toasts = Toasts(model)
        toasts.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toasts)
        toasts.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        toasts.bottomAnchor.constraint(equalTo: bottomAnchor).isActive = true
        overlay.onBackdropClick = {
            AppKitTracer.shared.noteBackdropClick()
            model.shell.close()
        }
        for part in [topBar, health, confirm, waiting, sidebar] as [ModelPane] {
            part.onUpdate = { [weak self] in self?.refreshKeyLoopSoon() }
        }
    }

    isolated deinit { keyLoopRefresh?.cancel() }

    override func layout() {
        super.layout()
        refreshKeyLoopSoon()
    }

    /// Orders what Tab reaches once the layout under way is done, one time however many parts of the
    /// window changed in it. It only links views, so it brings no other layout.
    private func refreshKeyLoopSoon() {
        guard keyLoopRefresh == nil else { return }
        keyLoopRefresh = Task { [weak self] in
            guard let self else { return }
            keyLoopRefresh = nil
            KeyViewLoop.refresh(in: window)
        }
    }

    override func update() { sidebar.isHidden = model.fleet.remoteHosts.isEmpty }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        waiting.windowHeight = size.height
        model.shell.isNarrowDock = size.width < DesignTokens.Layout.narrowDockBreakpoint
    }

    // MARK: What the places show

    override func follow() -> [Task<Void, Never>] {
        [
            followValue { [weak self] in self?.wantedStage } _: { [weak self] _, _ in self?.showStage() },
            followValue { [weak self] in self?.wantedDock } _: { [weak self] _, _ in self?.showDock() },
            followValue { [weak self] in self?.wantedOverlay } _: { [weak self] _, _ in self?.showOverlay() },
        ] + followRecords(
            bridge: { [model] in model.bridge },
            host: { [model] in model.host },
            isShown: { FleetFollow.isVisible })
    }

    private var wantedStage: Stage {
        let bridge = model.bridge
        func stage(_ shown: Stage.Shown) -> Stage { Stage(bridge: ObjectIdentifier(bridge), shown: shown) }
        guard let state = bridge.projection, bridge.shownHost == model.host else { return stage(.waiting(model.host)) }
        guard let id = model.window.activeComputerId, state.computer(id) != nil else { return stage(.overview(model.host)) }
        return stage(.computer(model.host, id))
    }

    private var wantedOverlay: Overlay { Overlay(bridge: ObjectIdentifier(model.bridge), shown: model.shell.overlay) }

    private var wantedDock: Dock? {
        guard let host = model.window.dockHost(in: model.bridge.projection),
              let content = model.shell.dock(for: host)
        else { return nil }
        return Dock(stage: wantedStage, host: host, content: content)
    }

    func showStage() {
        let wanted = wantedStage
        guard wanted != shownStage else { return }
        shownStage = wanted
        stage?.leaveShell()
        let view = switch wanted.shown {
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
        KeyViewLoop.refresh(in: window)
    }

    /// The dock sits under the spine of a computer, which keeps the whole width.
    func showDock() {
        let wanted = wantedDock
        // One dock that takes the place of another does not move.
        let slides = (dock == nil) != (wanted == nil)
        if let dock, wanted?.host != dock.host || wanted?.content != dock.content {
            if slides { place.layer?.fadeOut(pictureOf: dock.view, onTop: true, seconds: DesignTokens.Motion.dockSeconds) }
            dock.view.leaveShell()
            place.dock = nil
            self.dock = nil
        }
        if dock == nil, let wanted, wanted.stage == shownStage, let view = slots.dock(wanted.host, wanted.content) {
            view.setGroup(wanted.content.isSecrets ? RavineAccessibilityID.dockSecrets : RavineAccessibilityID.dockBoundary)
            place.dockTop = if case .computer = wanted.host { DesignTokens.Layout.spineHeight } else { 0 }
            place.dock = view
            if slides {
                view.layer?.appear(
                    from: CATransform3DMakeTranslation(DesignTokens.Layout.dockWidth, 0, 0), seconds: DesignTokens.Motion.dockSeconds)
            }
            dock = (wanted.host, wanted.content, view)
        }
        stage?.additionalSafeAreaInsets.right = dock == nil ? 0 : DesignTokens.Layout.dockWidth
        stage?.needsLayout = true
        AppKitTracer.shared.noteDockChange()
        KeyViewLoop.refresh(in: window)
    }

    func showOverlay() {
        let next = wantedOverlay, wanted = next.shown
        guard wanted != overlay.shown || (wanted != .none && next.bridge != overlayBridge) else { return }
        overlayBridge = next.bridge
        let panel: OverlayPanel? = switch wanted {
        case .none: nil
        case .switcher: Switcher.panel(model, at: topBar.switcher.convert(topBar.switcher.bounds, to: overlay).minX)
        case .panel(let panel): slots.panel(panel)
        }
        AppKitTracer.shared.noteOverlayChange(from: overlay.shown, to: wanted)
        if let panel { overlay.show(wanted, panel) } else { overlay.hide() }
        KeyViewLoop.refresh(in: window)
    }

    // MARK: Keys that work wherever the keyboard is

    /// What lies over the window has its keys, and what is under it none.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let over = subviews.last(where: { $0 is AnchoredSurface }) { return over.performKeyEquivalent(with: event) }
        if overlay.shown != .none { return overlay.performKeyEquivalent(with: event) }
        if super.performKeyEquivalent(with: event) { return true }
        guard event.type == .keyDown, window?.isCovered != true, model.shell.overlay == .none else { return false }
        if event.held == .command, Key.returns.contains(event.keyCode) { return !event.isARepeat && ConfirmStrip.confirm(model) }
        guard event.held == [.command, .shift], model.shell.pendingConfirmation == nil, KeyRepeat.focus(in: window) == .nothing,
              let id = model.window.activeComputerId else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": return slots.receipt(.copy, id)
        case "e": return slots.receipt(.export, id)
        default: return false
        }
    }

    /// Escape comes here once what has the keyboard left it alone. What is open over the stage closes before
    /// the stage itself changes.
    override func takeEscape() -> Bool { (stage as? Pane)?.takeEscape() == true || model.unwind() }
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
final class MainWindowController: NSWindowController, NSWindowDelegate {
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

    var root: RootView? { window?.contentView as? RootView }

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
        let content = RootView(model, slots: slots)
        window.contentView = content
        RavineMainWindow.current = window
        model.shell.window = window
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
        model.shell.window = nil
    }

    /// Full screen has no traffic lights, and a toolbar would lay its own band over the top bar.
    func windowWillEnterFullScreen(_ notification: Notification) { window?.toolbar?.isVisible = false }

    func windowDidExitFullScreen(_ notification: Notification) {
        window?.toolbar?.isVisible = true
        root?.topBar.needsLayout = true
    }

    /// A key nothing in the window took. A digit alone goes to a lens of the computer on screen.
    override func keyDown(with event: NSEvent) {
        if Key.isEscape(event), root?.takeEscape() == true { return }
        guard let id = model.window.activeComputerId, model.shell.overlay == .none,
              let lens = KeyboardFocusTracker.lens(for: KeyRepeat.Press(event))
        else { return super.keyDown(with: event) }
        model.window.selectLens(lens, computer: id, in: model.bridge.projection)
        try? model.window.syncView(to: model.bridge, host: model.host)
    }

    /// Docks and questions name computers by number, which another server or another history gives to
    /// others: they go with the computers they were about, also while the window is closed.
    private func followComputers() -> [Task<Void, Never>] {
        struct Place: Equatable { let host: HostID, history: String? }
        return [
            followValue { [model] in Place(host: model.host, history: model.bridge.projection?.history) } _: { [model] before, _ in
                guard before != nil else { return }
                model.shell.retainComputerDocks(in: [])
                model.shell.cancelConfirmation()
            },
            followValue { [model] in model.bridge.projection == nil ? nil : model.window.peerTabOrder } _: { [model] _, order in
                guard let order else { return }
                model.shell.retainComputerDocks(in: Set(order))
                if let id = model.window.activeComputerId, !order.contains(id) {
                    model.window.showOverview()
                    try? model.window.syncView(to: model.bridge, host: model.host)
                }
            },
        ]
    }
}

/// The stage before the engine's first state arrives.
private final class EngineWaitPane: ModelPane {
    private let title = OpticalLabel("", size: Plex.Size.title, weight: .semibold, lines: 0), detail = OpticalLabel("", .ink2, lines: 0)
    private let spinner = Spinner(), retry = OpticalButton("Reconnect now", symbol: "arrow.clockwise")

    init(_ model: ShellModel) {
        super.init(model)
        retry.onPress = { model.fleet.reconnect(model.host) }
        for label in [title, detail] { label.alignment = .center }
        let column = Stack.column([BrandMarkView(side: 44), spinner, title, detail, retry], spacing: 12, fills: false)
        column.alignment = .centerX
        center(column)
        column.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
    }

    override func update() {
        let state = model.bridge.connectionState(on: model.host)
        spinner.isHidden = !state.isConnected
        retry.setShown(!state.isConnected)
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
