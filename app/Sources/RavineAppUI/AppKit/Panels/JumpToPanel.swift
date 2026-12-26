import AppKit
import Observation
import RavineAppCore
import RavineClient

/// Jump to (`⌘K`): every place to go and every thing to do, found by typing. The keyboard stays in the
/// field: Up and Down move, Return opens, Escape closes. Places come first and actions last, so `⌘K`
/// then Return never changes anything by itself, and an action that ends or erases something asks first.
final class JumpToPanel: PanelPane {
    static let width: CGFloat = 560

    /// How the window shows it.
    static func panel(_ model: ShellModel) -> OverlayPanel {
        let view = JumpToPanel(model)
        return OverlayPanel(
            view: view, focus: view.field.input, title: "Jump to", id: RavineAccessibilityID.panelJumpTo, width: width, dims: true)
    }

    let field = OpticalField(
        "Computer, checkpoint or #12 #15", id: RavineAccessibilityID.panelJumpToField, label: "Jump to",
        symbol: "magnifyingglass", accessory: OpticalKeyCap("esc"))
    /// What is listed, as last written.
    private(set) var items: [JumpItem] = []
    /// What the person typed and chose.
    @MainActor @Observable final class Chosen {
        var query = "" { didSet { (cursor, confirming) = (nil, nil) } }
        /// The row the arrows or the pointer chose; nil while Return opens the best match.
        var cursor: String?
        /// The destructive action picked, which waits for a second Return.
        var confirming: DestructiveConfirmation?
    }

    private let chosen = Chosen()
    private var pointer = PointerRest()
    var cursor: String? { chosen.cursor }
    var confirming: DestructiveConfirmation? { chosen.confirming }

    private let rows = Stack.column(spacing: 0)
    private let scroll: OpticalScroll
    private let height: NSLayoutConstraint
    private let overflowBar = Pane()
    private let overflowLabel = OpticalLabel("", .ink3, size: Plex.Size.micro)

    init(_ model: ShellModel) {
        scroll = OpticalScroll(rows, fills: true)
        height = scroll.heightAnchor.constraint(equalToConstant: JumpToRow.height + 10)
        super.init(model)
        rows.edgeInsets = NSEdgeInsets(top: JumpToPalette.listPadding, left: 0, bottom: JumpToPalette.listPadding, right: 0)
        height.priority = .defaultHigh
        height.isActive = true
        let bar = Pane()
        bar.pin(field, x: 9, y: 9)
        let list = Pane()
        list.pin(scroll, x: 5)
        overflowLabel.alignment = .center
        let overflowBox = Pane()
        overflowBox.pin(overflowLabel, x: 10, y: 5)
        overflowBar.pin(Stack.column([OpticalDivider(), overflowBox], spacing: 0))
        overflowBar.isHidden = true
        pin(Stack.column([bar, OpticalDivider(), list, overflowBar], spacing: 0))
        field.onChange = { [chosen] in chosen.query = $0 }
        field.onArrow = { [weak self] in self?.move($0) }
        field.onSubmit = { [weak self] in self?.submit() }
    }

    isolated deinit {
        PresenterDockAsks.clear(owner: self, bridge: model.bridge, window: model.window, host: model.host)
    }

    private func syncCheckpoints() {
        let asks = model.bridge.fleetSummary.computers.map { PresenterAsk.checkpoints(computer: $0.id) }
        PresenterDockAsks.set(asks, owner: self, bridge: model.bridge, window: model.window, host: model.host)
    }

    override func mounted(_ isMounted: Bool) {
        let shell = model.shell
        guard isMounted else {
            shell.clearInlineOverlayEscape(for: .panel(.jumpTo))
            PresenterDockAsks.clear(owner: self, bridge: model.bridge, window: model.window, host: model.host)
            return
        }
        shell.registerInlineOverlayEscape(for: .panel(.jumpTo)) { [weak self] in self?.cancelConfirmation() ?? false }
        model.fleet.refreshLocalSshInclude()
        model.fleet.refreshCliLinkState()
        syncCheckpoints()
    }

    // MARK: What it shows

    /// The row Return opens.
    var picked: String? { JumpToPalette.picked(in: items, id: cursor, query: chosen.query) }

    /// The destructive action picked, while it still holds.
    var asking: DestructiveConfirmation? {
        guard let confirming = chosen.confirming, model.window.activeComputerId == confirming.computer,
              confirming.holds(in: model.bridge, on: model.host)
        else { return nil }
        return confirming
    }

    override func update() {
        let bridge = model.bridge, host = model.host, needle = JumpToPalette.needle(chosen.query)
        if window != nil { syncCheckpoints() }
        // An action names a computer of the history the list is written in.
        let history = bridge.projection?.history
        items = JumpToPalette.matching(
            needle, in: offered(searching: !needle.isEmpty, history: history), receipt: needle.isEmpty ? nil : receipt(needle))
        if let asking {
            rows.show(confirmation(asking))
            overflowBar.setShown(false)
            height.constant = rows.fittingSize.height
            return
        }
        let picked = picked
        let heads = items.indices.map { $0 == 0 || items[$0 - 1].section != items[$0].section }
        var blocks: [PanelBlock] = []
        for (item, head) in zip(items, heads) {
            if head { blocks.append(PanelBlock("section.\(item.section.rawValue)") { JumpToPanel.heading(item.section.rawValue) }) }
            blocks.append(PanelBlock("row.\(item.id)", make: { JumpToRow() }, update: { [weak self] row in
                row.show(item, isPicked: item.id == picked && !item.isDisabled, in: bridge, on: host)
                row.onPress = { self?.pick(item) }
                row.onHover = { [weak row] in
                    if let self, let place = row?.pointer, self.pointer.moved(to: place), !item.isDisabled { self.chosen.cursor = item.id }
                }
            }))
        }
        if items.isEmpty {
            let reads = JumpToPalette.checkpointReads(in: bridge, on: host)
            let said = JumpToPalette.nothingMatches(reading: reads.reading, failed: reads.failed)
            blocks = [.group("empty", [.text(said, .ink3, size: Plex.Size.body)], x: 9, y: 12)]
        }
        rows.show(blocks)
        if items.isEmpty {
            overflowBar.setShown(false)
            height.constant = rows.fittingSize.height
        } else {
            let snapped = JumpToPalette.snappedListHeight(sectionHeaders: heads, maxHeight: JumpToPalette.panelMaxListHeight)
            let hidden = JumpToPalette.hiddenRowCount(sectionHeaders: heads, maxHeight: JumpToPalette.panelMaxListHeight)
            height.constant = snapped
            overflowBar.setShown(hidden > 0)
            if hidden > 0 {
                overflowLabel.text = "\(hidden) more — scroll or type to filter"
                scroll.flashScrollers()
            }
        }
    }

    private static func heading(_ text: String) -> NSView {
        let box = Pane()
        box.pin(OpticalLabel.heading(text), x: 10, y: 5)
        return box
    }

    private func confirmation(_ asking: DestructiveConfirmation) -> [PanelBlock] {
        let name = model.bridge.computerName(asking.computer, on: model.host) ?? "computer #\(asking.computer)"
        return [.group("confirm", [
            .text("\(asking.kind.title) \(name)?", .ink, size: Plex.Size.body, weight: .semibold),
            asking.kind.consequence.map { .text($0) },
            .row("answers", [
                .gap, .button("Cancel") { [weak self] in self?.cancelConfirmation() },
                .button(asking.kind.title, .carmine) { [weak self] in self?.confirm(asking) },
            ]),
        ].compactMap { $0 }, spacing: 10, x: 9, y: 14)]
    }

    // MARK: What it offers: places to go first, actions that change something last

    private func offered(searching: Bool, history: String?) -> [JumpItem] {
        let bridge = model.bridge, win = model.window, host = model.host, shell = model.shell, fleet = model.fleet
        var out: [JumpItem] = []
        func add(
            _ id: String, _ title: String, _ section: JumpItem.Section = .goTo, computer: FleetComputerSummary? = nil,
            detail: String? = nil, shortcut: String? = nil, searchOnly: Bool = false, closes: Bool = true, _ run: @escaping @MainActor () -> Void
        ) {
            out.append(JumpItem(
                id: id, title: title, section: section, computer: computer, detail: detail, shortcut: shortcut, searchOnly: searchOnly
            ) {
                if closes { shell.close(.jumpTo) }
                run()
            })
        }

        let inWorkspace = win.activeComputerId != nil
        if let id = win.activeComputerId {
            typealias Keys = DesignCopy.Shortcut
            add("overview", "Overview") {
                win.showOverview()
                try? win.syncView(to: bridge, host: host)
            }
            let lenses: [(ComputerLens, String)] = [
                (.record, Keys.recordLens), (.diff, Keys.diffLens), (.network, Keys.networkLens), (.traffic, Keys.trafficLens),
            ]
            for (lens, key) in lenses {
                add("lens-\(lens.rawValue)", lens.title, detail: win.lens(of: id) == lens ? "shown" : nil, shortcut: key, searchOnly: true) {
                    win.selectLens(lens, computer: id)
                    try? win.syncView(to: bridge, host: host)
                }
            }
            if !win.scope(of: id).isLive {
                add("toggle-receipt", "Back to Live", shortcut: Keys.toggleReceipt) {
                    win.returnToLive(computer: id)
                    try? win.syncView(to: bridge, host: host)
                }
            } else if let head = ((try? bridge.kept(.checkpoints(computer: id), on: host).value) ?? [])
                .sorted(by: { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }).last?.id
            {
                add("toggle-receipt", "Receipt of the latest checkpoint", shortcut: Keys.toggleReceipt, searchOnly: true) {
                    if win.openReceipt(computer: id, span: ReceiptSpan(endingAt: head)) {
                        try? win.syncView(to: bridge, host: host)
                    }
                }
            }
            add("dock-boundary", "Boundary", shortcut: Keys.boundary) { shell.openBoundary(for: id) }
        }
        let dockHost = shell.currentDockHost(for: win)
        add("dock-secrets", "Secrets", shortcut: DesignCopy.Shortcut.secrets) { shell.showSecrets(for: dockHost) }
        add("panel-extensions", DesignCopy.Extensions.open, searchOnly: inWorkspace, closes: false) { shell.open(.extensions) }
        for spec in JumpToPalette.serverGoToSpecs(fleet: fleet) {
            add(spec.id, spec.title, detail: spec.detail, searchOnly: inWorkspace || spec.id != "servers-list", closes: false) {
                if spec.route == .add, case .live = fleet.addServerStage { fleet.resetAddServer() }
                shell.openServers(spec.route)
            }
        }

        let computers = bridge.fleetSummary.computers
        for computer in computers {
            add(
                "computer-\(computer.id)", computer.name, .computers, computer: computer,
                detail: "\(computer.stateWord) · \(computer.networkMode.rawValue)"
            ) {
                win.openComputer(computer.id)
                try? win.syncView(to: bridge, host: host)
            }
        }

        // The newest checkpoints of every computer: three at rest so all sections stay visible, all of them while searching.
        var checkpoints = computers.flatMap { computer in
            ((try? bridge.kept(.checkpoints(computer: computer.id), on: host).value) ?? []).map { (computer: computer, row: $0) }
        }
        checkpoints.sort { ($0.row.createdAtNs, $0.row.id) > ($1.row.createdAtNs, $1.row.id) }
        for (computer, row) in checkpoints.prefix(searching ? checkpoints.count : 3) {
            let named = row.label.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
            add(
                "checkpoint-\(computer.id)-\(row.id)", "#\(row.id)\(named)", .checkpoints,
                detail: JumpToPalette.checkpointDetail(row, of: computer.name)
            ) {
                if win.openReceipt(computer: computer.id, span: ReceiptSpan(endingAt: row.id)) {
                    try? win.syncView(to: bridge, host: host)
                }
            }
        }

        if let id = win.activeComputerId, let computer = bridge.projection?.computer(id) {
            out += actions(on: computer, history: history)
        }
        add("panel-new", "New computer", .actions, shortcut: "⌘N", closes: false) { shell.open(.newComputer) }
        if !bridge.connectionState(on: host).isLive {
            add("reconnect", "Reconnect now", .actions, shortcut: "⌘R") { fleet.reconnect(host) }
        }
        return out
    }

    private func actions(on computer: ComputerRow, history: String?) -> [JumpItem] {
        let bridge = model.bridge, win = model.window, host = model.host, shell = model.shell, id = computer.id
        let live = bridge.connectionState(on: host).isLive, held = bridge.computerIsHeld(id)
        func item(_ title: String, _ action: UserAction, shortcut: String? = nil, searchOnly: Bool = true, disabled: Bool = false) -> JumpItem {
            JumpItem(
                id: "action-\(action.kind.rawValue)-\(id)", title: title, section: .actions, detail: computer.name, shortcut: shortcut,
                isDisabled: disabled, searchOnly: searchOnly,
                confirm: action.kind.isDestructive ? DestructiveConfirmation(kind: action.kind, computer: id, history: history) : nil
            ) {
                shell.close(.jumpTo)
                bridge.send(action, on: host, window: win, history: history)
            }
        }
        var out = [item(
            "Take checkpoint", .createCheckpoint(computer: id), shortcut: DesignCopy.Shortcut.takeCheckpoint, searchOnly: false,
            disabled: !(computer.state.canCheckpoint && live && !held))]
        guard live, !held else { return out }
        switch computer.state {
        case .stopped: out.append(item("Start", .start(computer: id)))
        case .running: out.append(item("Pause", .pause(computer: id)))
        case .paused: out.append(item("Resume", .resume(computer: id)))
        case .notObserved, .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring: break
        }
        if computer.state.canStop { out.append(item("Stop", .stop(computer: id))) }
        return out
    }

    /// The receipt two checkpoints typed as `#12 #15` name, or why there is none.
    private func receipt(_ needle: String) -> JumpItem? {
        let bridge = model.bridge, win = model.window, host = model.host, shell = model.shell
        switch JumpToPalette.namedReceipt(needle, in: bridge, window: win, on: host) {
        case nil: return nil
        case .unmade(let span, let why)?:
            return JumpItem(id: "receipt-span-none", title: span.spanText, section: .receipt, detail: why, isDisabled: true) {}
        case .receipt(let owner, let span)?:
            return JumpItem(id: "receipt-span-\(owner.id)-\(span.spanText)", title: span.spanText, section: .receipt, detail: owner.name) {
                shell.close(.jumpTo)
                if win.openReceipt(computer: owner.id, span: span) {
                    try? win.syncView(to: bridge, host: host)
                }
            }
        }
    }

    // MARK: Keys and picks

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case Key.down: move(1)
        case Key.up: move(-1)
        case _ where Key.returns.contains(event.keyCode) && event.held.isEmpty: if !event.isARepeat { submit() }
        default: super.keyDown(with: event)
        }
    }

    /// Moves along the rows that can be picked, and stops at the ends.
    func move(_ step: Int) {
        guard asking == nil else { return }
        let enabled = items.filter { !$0.isDisabled }
        guard !enabled.isEmpty else { return }
        let index = enabled.firstIndex { $0.id == picked } ?? (step > 0 ? -1 : enabled.count)
        chosen.cursor = enabled[min(max(index + step, 0), enabled.count - 1)].id
        // Only the keyboard scrolls the list: one that moved with the pointer would take the row from under it.
        layoutSubtreeIfNeeded()
        let row = rows.arrangedSubviews.first { ($0 as? JumpToRow)?.item?.id == chosen.cursor }
        row?.scrollToVisible(row?.bounds ?? .zero)
    }

    /// Return: confirms what was asked, else opens the row picked.
    func submit() {
        if let asking { return confirm(asking) }
        if let item = items.first(where: { $0.id == picked }) { pick(item) }
    }

    private func pick(_ item: JumpItem) {
        guard !item.isDisabled else { return }
        if let confirm = item.confirm { chosen.confirming = confirm } else { item.run() }
    }

    private func confirm(_ asking: DestructiveConfirmation) {
        chosen.confirming = nil
        guard asking.holds(in: model.bridge, on: model.host) else { return }
        model.shell.close(.jumpTo)
        asking.send(in: model.bridge, on: model.host, window: model.window)
    }

    /// Whether a confirmation was open: it closes first, and the keyboard goes back to the field.
    @discardableResult func cancelConfirmation() -> Bool {
        guard asking != nil else { return false }
        chosen.confirming = nil
        field.focus()
        return true
    }

    /// A question whose computer can no longer take the answer is not asked again once it can.
    override func follow() -> [Task<Void, Never>] {
        [followValue { [weak self] in self.map { $0.chosen.confirming != nil && $0.asking == nil } ?? false } _: { [chosen] _, isGone in
            if isGone { chosen.confirming = nil }
        }]
    }
}

/// One row of Jump to: a place or an action, the computer it is about, and its shortcut.
final class JumpToRow: RowButton {
    static let height: CGFloat = 32

    private(set) var item: JumpItem?
    private let aperture = ApertureView(side: DesignGeometry.Aperture.titlebarSize), title = OpticalLabel().holding(.defaultHigh)
    private let marks = PeerMarks(), detail = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small)
    private let keys = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.micro, weight: .medium)

    init() { super.init([aperture, title, Stack.gap(), marks, detail, keys], height: Self.height, x: 10, spacing: 10) }

    /// The field holds the keyboard, and moves the cursor along the rows.
    override var acceptsFirstResponder: Bool { false }

    func show(_ item: JumpItem, isPicked: Bool, in bridge: PresenterBridge, on host: HostID? = nil) {
        self.item = item
        title.text = item.title
        detail.say(item.detail)
        keys.say(item.shortcut)
        marks.show(item.computer, in: bridge, on: host)
        aperture.isHidden = item.computer == nil
        if let computer = item.computer { aperture.apply(ShellAperture.model(computer, waiting: nil, in: bridge, on: host)) }
        isEnabled = !item.isDisabled
        isOn = isPicked
        setAccessibilityLabel([item.title, item.detail].compactMap { $0 }.joined(separator: ", "))
    }

    /// Only the row picked is lit, which the pointer moves too.
    override func updateLayer() {
        super.updateLayer()
        plate.style = isOn ? .flat(.e4) : nil
    }
}
