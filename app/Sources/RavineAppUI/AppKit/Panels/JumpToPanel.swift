import AppKit
import RavineAppCore
import RavineClient

/// Jump to (`⌘K`): every place to go and every thing to do, found by typing. The keyboard stays in the
/// field: Up and Down move, Return opens, Escape closes. Places come first and actions last, so `⌘K`
/// then Return never changes anything by itself, and an action that ends or erases something asks first.
final class JumpToPanel: PanelPane {
    static let width: CGFloat = 560
    private static let rowHeight: CGFloat = 32

    /// How the window shows it.
    static func panel(_ model: ShellModel) -> OverlayPanel {
        let view = JumpToPanel(model)
        return OverlayPanel(
            view: view, focus: view.field.input, title: "Jump to", id: RavineAccessibilityID.panelJumpTo, width: width, dims: false)
    }

    let field = OpticalField(
        "Computer, checkpoint or #12 #15", id: RavineAccessibilityID.panelJumpToField, label: "Jump to",
        symbol: "magnifyingglass", accessory: OpticalKeyCap("esc"))
    /// What is listed, as last written.
    private(set) var items: [JumpItem] = []
    /// The row the arrows or the pointer chose; nil while Return opens the best match.
    private(set) var cursor: String? { didSet { if cursor != oldValue { needsUpdateConstraints = true } } }
    /// The destructive action picked, which waits for a second Return.
    private(set) var confirming: DestructiveConfirmation? { didSet { if confirming != oldValue { needsUpdateConstraints = true } } }
    private var query = "" {
        didSet {
            cursor = nil
            confirming = nil
            needsUpdateConstraints = true
        }
    }

    private let rows = Stack.column(spacing: 0)
    private let scroll: PanelScroll
    private let height: NSLayoutConstraint

    init(_ model: ShellModel) {
        scroll = PanelScroll(rows, fills: true)
        height = scroll.heightAnchor.constraint(equalToConstant: Self.rowHeight + 10)
        super.init(model)
        height.priority = .defaultHigh
        height.isActive = true
        let bar = Pane()
        bar.pin(field, x: 9, y: 9)
        let list = Pane()
        list.pin(scroll, x: 5)
        pin(Stack.column([bar, OpticalDivider(), list], spacing: 0))
        field.onChange = { [weak self] in self?.query = $0 }
        field.onArrow = { [weak self] in self?.move($0) }
        field.onSubmit = { [weak self] in self?.submit() }
        field.onEscape = { [weak self] in
            self?.escape()
            return true
        }
    }

    override func mounted(_ isMounted: Bool) {
        let shell = model.shell
        guard isMounted else { return shell.clearInlineOverlayEscape(for: .panel(.jumpTo)) }
        shell.registerInlineOverlayEscape(for: .panel(.jumpTo)) { [weak self] in self?.cancelConfirmation() ?? false }
        model.fleet.refreshLocalSshInclude()
        model.fleet.refreshCliLinkState()
        // Checkpoints not read yet, or not read the last time, are asked for as the list opens.
        let store = model.store
        guard store.connectionState.isLive else { return }
        for computer in store.fleetSummary.computers {
            let state = store.checkpointsByComputer[computer.id]
            guard state == nil || state?.error != nil, state?.isLoading != true else { continue }
            Task { await store.loadCheckpoints(computer: computer.id) }
        }
    }

    // MARK: What it shows

    /// The row Return opens.
    var picked: String? { JumpToPalette.picked(in: items, id: cursor, query: query) }

    /// The destructive action picked, while it still holds.
    var asking: DestructiveConfirmation? {
        guard let confirming, model.store.activeComputerId == confirming.computer, confirming.holds(in: model.store) else { return nil }
        return confirming
    }

    override func update() {
        let store = model.store, needle = JumpToPalette.needle(query)
        // An action names a computer of the history the list is written in.
        let history = store.projection?.history
        items = JumpToPalette.matching(
            needle, in: offered(searching: !needle.isEmpty, history: history), receipt: needle.isEmpty ? nil : receipt(needle))
        if let asking {
            rows.show(confirmation(asking))
            height.constant = rows.fittingSize.height
            return
        }
        if confirming != nil { confirming = nil }
        let picked = picked
        let heads = items.indices.map { $0 == 0 || items[$0 - 1].section != items[$0].section }
        var blocks: [PanelBlock] = []
        for (item, head) in zip(items, heads) {
            if head { blocks.append(PanelBlock("section.\(item.section.rawValue)") { JumpToPanel.heading(item.section.rawValue) }) }
            blocks.append(PanelBlock("row.\(item.id)") { JumpToRow() })
        }
        if items.isEmpty {
            let reads = JumpToPalette.checkpointReads(in: store)
            blocks = [.group("empty", [.text(JumpToPalette.nothingMatches(reading: reads.reading, failed: reads.failed), .ink3, size: Plex.Size.body)], x: 9, y: 12)]
        }
        rows.show(blocks)
        let shown = rows.arrangedSubviews.compactMap { $0 as? JumpToRow }
        for (row, item) in zip(shown, items) {
            row.show(item, isPicked: item.id == picked && !item.isDisabled, in: store)
            row.onPress = { [weak self] in self?.pick(item) }
            row.onHover = { [weak self] in if !item.isDisabled { self?.cursor = item.id } }
        }
        height.constant = items.isEmpty ? rows.fittingSize.height : JumpToPalette.snappedListHeight(sectionHeaders: heads)
    }

    private static func heading(_ text: String) -> NSView {
        let box = Pane()
        box.pin(OpticalLabel.heading(text), x: 10, y: 5)
        return box
    }

    private func confirmation(_ asking: DestructiveConfirmation) -> [PanelBlock] {
        let name = model.store.computerName(asking.computer) ?? "computer #\(asking.computer)"
        let cancel = OpticalButton("Cancel", compact: true) { [weak self] in _ = self?.cancelConfirmation() }
        let confirm = OpticalButton(asking.kind.title, style: .carmine, compact: true) { [weak self] in self?.confirm(asking) }
        return [.group("confirm.\(asking.id)", [
            .text("\(asking.kind.title) \(name)?", .ink, size: Plex.Size.body, weight: .semibold),
            asking.kind.consequence.map { .text($0) },
            PanelBlock("buttons") { Stack.row([panelGap(), cancel, confirm]) },
        ].compactMap { $0 }, spacing: 10, x: 9, y: 14)]
    }

    // MARK: What it offers: places to go first, actions that change something last

    private func offered(searching: Bool, history: String?) -> [JumpItem] {
        let store = model.store, shell = model.shell, fleet = model.fleet
        var out: [JumpItem] = []
        func add(
            _ id: String, _ title: String, _ section: JumpItem.Section = .goTo, computer: FleetComputerSummary? = nil,
            detail: String? = nil, shortcut: String? = nil, closes: Bool = true, _ run: @escaping @MainActor () -> Void
        ) {
            out.append(JumpItem(id: id, title: title, section: section, computer: computer, detail: detail, shortcut: shortcut) {
                if closes { shell.close(.jumpTo) }
                run()
            })
        }

        if let id = store.activeComputerId {
            typealias Keys = DesignCopy.Shortcut
            add("overview", "Overview") { store.showOverview() }
            let lenses: [(ComputerLens, String)] = [
                (.record, Keys.recordLens), (.diff, Keys.diffLens), (.network, Keys.networkLens), (.traffic, Keys.trafficLens),
            ]
            for (lens, key) in lenses {
                add("lens-\(lens.rawValue)", lens.title, detail: store.lens(of: id) == lens ? "shown" : nil, shortcut: key) {
                    store.selectLens(lens, computer: id)
                }
            }
            if !store.scope(of: id).isLive {
                add("toggle-receipt", "Back to Live", shortcut: Keys.toggleReceipt) { store.returnToLive(computer: id) }
            } else if let head = WorkspaceScoping.sortedCheckpoints(store: store, computer: id).last?.id {
                add("toggle-receipt", "Receipt of the latest checkpoint", shortcut: Keys.toggleReceipt) {
                    _ = store.openReceipt(computer: id, span: ReceiptSpan(endingAt: head))
                }
            }
            add("dock-boundary", "Boundary", shortcut: Keys.boundary) { shell.openBoundary(for: id) }
        }
        let host = shell.currentDockHost(for: store)
        add("dock-secrets", "Secrets", shortcut: DesignCopy.Shortcut.secrets) { shell.showSecrets(for: host) }
        add("panel-extensions", DesignCopy.Extensions.open, closes: false) { shell.open(.extensions) }
        for spec in JumpToPalette.serverGoToSpecs(fleet: fleet) {
            add(spec.id, spec.title, detail: spec.detail, closes: false) {
                if spec.route == .add, case .live = fleet.addServerStage { fleet.resetAddServer() }
                shell.openServers(spec.route)
            }
        }

        let computers = store.fleetSummary.computers
        for computer in computers {
            add(
                "computer-\(computer.id)", computer.name, .computers, computer: computer,
                detail: "\(computer.stateWord) · \(computer.networkMode.rawValue)"
            ) { store.openComputer(computer.id) }
        }

        // The newest checkpoints of every computer: six at rest, all of them while searching.
        var checkpoints = computers.flatMap { computer in
            (store.checkpointsByComputer[computer.id]?.value ?? []).map { (computer: computer, row: $0) }
        }
        checkpoints.sort { ($0.row.createdAtNs, $0.row.id) > ($1.row.createdAtNs, $1.row.id) }
        for (computer, row) in checkpoints.prefix(searching ? checkpoints.count : 6) {
            let named = row.label.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
            add(
                "checkpoint-\(computer.id)-\(row.id)", "#\(row.id)\(named)", .checkpoints,
                detail: JumpToPalette.checkpointDetail(row, of: computer.name)
            ) { _ = store.openReceipt(computer: computer.id, span: ReceiptSpan(endingAt: row.id)) }
        }

        if let id = store.activeComputerId, let computer = store.projection?.computer(id) {
            out += actions(on: computer, history: history)
        }
        add("panel-new", "New computer", .actions, shortcut: "⌘N", closes: false) { shell.open(.newComputer) }
        if !store.connectionState.isLive {
            add("reconnect", "Reconnect now", .actions, shortcut: "⌘R") { store.reconnectNow() }
        }
        return out
    }

    private func actions(on computer: ComputerRow, history: String?) -> [JumpItem] {
        let store = model.store, shell = model.shell, id = computer.id
        let live = store.connectionState.isLive, held = store.computerIsHeld(id)
        func item(_ title: String, _ action: UserAction, shortcut: String? = nil, searchOnly: Bool = true, disabled: Bool = false) -> JumpItem {
            JumpItem(
                id: "action-\(action.kind.rawValue)-\(id)", title: title, section: .actions, detail: computer.name, shortcut: shortcut,
                isDisabled: disabled, searchOnly: searchOnly,
                confirm: action.kind.isDestructive ? DestructiveConfirmation(kind: action.kind, computer: id, history: history) : nil
            ) {
                shell.close(.jumpTo)
                store.submit(action, history: history)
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
        let store = model.store, shell = model.shell
        switch JumpToPalette.namedReceipt(needle, in: store) {
        case nil: return nil
        case .unmade(let span, let why)?:
            return JumpItem(id: "receipt-span-none", title: span.spanText, section: .receipt, detail: why, isDisabled: true) {}
        case .receipt(let owner, let span)?:
            return JumpItem(id: "receipt-span-\(owner.id)-\(span.spanText)", title: span.spanText, section: .receipt, detail: owner.name) {
                shell.close(.jumpTo)
                _ = store.openReceipt(computer: owner.id, span: span)
            }
        }
    }

    // MARK: Keys and picks

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case Key.down: move(1)
        case Key.up: move(-1)
        case Key.escape: escape()
        case 36 where !event.isARepeat, 76 where !event.isARepeat: submit()
        default: super.keyDown(with: event)
        }
    }

    /// Moves along the rows that can be picked, and stops at the ends.
    func move(_ step: Int) {
        guard confirming == nil else { return }
        let enabled = items.filter { !$0.isDisabled }
        guard !enabled.isEmpty else { return }
        let index = enabled.firstIndex { $0.id == picked } ?? (step > 0 ? -1 : enabled.count)
        cursor = enabled[min(max(index + step, 0), enabled.count - 1)].id
        // Only the keyboard scrolls the list: one that moved with the pointer would take the row from under it.
        layoutSubtreeIfNeeded()
        let row = rows.arrangedSubviews.first { ($0 as? JumpToRow)?.item?.id == cursor }
        row?.scrollToVisible(row?.bounds ?? .zero)
    }

    /// Return: confirms what was asked, else opens the row picked.
    func submit() {
        if let asking { return confirm(asking) }
        if let item = items.first(where: { $0.id == picked }) { pick(item) }
    }

    private func pick(_ item: JumpItem) {
        guard !item.isDisabled else { return }
        if let confirm = item.confirm { confirming = confirm } else { item.run() }
    }

    private func confirm(_ asking: DestructiveConfirmation) {
        confirming = nil
        guard asking.holds(in: model.store) else { return }
        model.shell.close(.jumpTo)
        asking.send(in: model.store)
    }

    /// Whether a confirmation was open: it closes first, and the keyboard goes back to the field.
    @discardableResult func cancelConfirmation() -> Bool {
        guard confirming != nil else { return false }
        confirming = nil
        field.focus()
        return true
    }

    private func escape() { if !cancelConfirmation() { model.shell.close(.jumpTo) } }
}

/// One row of Jump to: a place or an action, the computer it is about, and its shortcut.
final class JumpToRow: Pressable {
    private(set) var item: JumpItem?
    var onHover: (@MainActor () -> Void)?

    private var aperture: ApertureView?
    private let content: Stack
    private let title = OpticalLabel()
    private let waiting = OpticalBadge("", .attention), gap = OpticalBadge("gap", .attention), damaged = OpticalBadge("!", .alert)
    private let detail = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small)
    private let keys = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.micro, weight: .medium)

    init() {
        content = Stack.row([title, panelGap(), waiting, gap, damaged, detail, keys], spacing: 10)
        super.init(label: "", id: nil)
        title.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        pin(content, x: 10)
        fix(height: 32)
    }

    /// The field holds the keyboard, and moves the cursor along the rows.
    override var acceptsFirstResponder: Bool { false }

    func show(_ item: JumpItem, isPicked: Bool, in store: RavineStore) {
        self.item = item
        title.text = item.title
        detail.text = item.detail ?? ""
        detail.isHidden = item.detail == nil
        keys.text = item.shortcut ?? ""
        keys.isHidden = item.shortcut == nil
        let held = item.computer.map { store.heldRequests[$0.id, default: 0] + $0.waitingLinkCount } ?? 0
        waiting.text = "\(held)"
        waiting.isHidden = held == 0
        gap.isHidden = item.computer?.hasRecentGap != true
        damaged.isHidden = item.computer?.hasVerifyFailure != true
        if let computer = item.computer {
            let mark = aperture ?? ApertureView(side: DesignGeometry.Aperture.titlebarSize)
            if aperture == nil { content.insertArrangedSubview(mark, at: 0) }
            aperture = mark
            mark.apply(ShellAperture.model(computer, waiting: nil, in: store))
        }
        isEnabled = !item.isDisabled
        plate.style = isPicked ? .flat(.e4) : nil
        setAccessibilityLabel([item.title, item.detail].compactMap { $0 }.joined(separator: ", "))
        setAccessibilitySelected(isPicked)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isHovering { onHover?() }
    }
}
