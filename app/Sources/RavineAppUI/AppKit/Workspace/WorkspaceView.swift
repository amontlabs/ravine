import AppKit
import RavineAppCore
import RavineClient

/// One computer: its spine across the whole width, and under it the bar, the rows of one lens and the
/// inspector of the row picked. The dock lies over the trailing edge, under the spine: what is beside it
/// keeps to the safe area.
final class WorkspaceView: FollowingPane {
    let spine: SpineView
    let bar: LensBar
    let lensView = LensView()
    let blank = BlankView()
    let filter = LensFilter()
    let record: RecordLens
    let diff: DiffLens
    let network: NetworkLens
    let traffic: TrafficLens
    /// Nil until the computer has an import to tell of.
    private(set) var importLine: ImportLineView?
    private(set) var remarks: [RemarkRow] = []

    private let store: RavineStore
    private let shell: ShellState
    private let computer: UInt64
    private let host: HostID
    private let over = Stack.column(spacing: 0)
    private let spans = WorkspaceSpanCache(), counts = WorkspaceLensCountCache()
    /// The lens on screen, and what it reads for as long as it is.
    private var shown: WorkspaceLens?
    private var follows: [Task<Void, Never>] = []
    private var head: NSView?
    /// The receipt shown last, which R opens again.
    private var lastReceipt = HistoryPick<ReceiptSpan>()
    /// The history everything shown is of.
    private var history: String?
    /// What the width was when everything was last read.
    private var isNarrow = false, isNarrowDock = false

    /// The inspector stands beside the bar and not under it.
    private var inspector: Inspector { lensView.inspector }
    var lenses: [WorkspaceLens] { [record, diff, network, traffic] }
    var lens: WorkspaceLens { lenses.first { $0.kind == store.lens(of: computer) } ?? record }

    init(store: RavineStore, shell: ShellState, computer: UInt64, fleet: FleetStore? = nil, host: HostID = .local) {
        (self.store, self.shell, self.computer, self.host) = (store, shell, computer, host)
        spine = SpineView(store, shell, computer, fleet: fleet, host: host)
        bar = LensBar(filter)
        record = RecordLens(store, computer, filter)
        diff = DiffLens(store, computer, filter)
        network = NetworkLens(store, computer, filter)
        traffic = TrafficLens(store, computer, filter)
        super.init(background: .e1)
        frame.size = NSSize(width: 1260, height: 720)
        inspector.wantsLayer = true
        [lensView, blank, over, bar, spine].forEach(addSubview)
        setGroup("ravine.workspace")

        spine.onJump = { [weak self] in self?.showRecord($0, of: $1) }
        spine.onFilter = { [weak self] in self?.showRecord(only: $0) }
        bar.onLens = { store.selectLens($0, computer: computer) }
        bar.onInspector = { [weak self] in self?.toggleInspector() }
        bar.onPin = { [weak self] in self?.toggleReceipt() }
        bar.onNewest = { [weak self] in
            self?.lensView.table?.scrollToNewest(animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
        bar.onRows = { [weak self] in self?.enterRows() }
        diff.onOpen = { [weak self] in self?.open($0) }
        lensView.onSelect = { [weak self] in self?.pick($0) }
        lensView.onActivate = { [weak self] in
            self?.pick($0)
            self?.setInspector(true)
        }
        lensView.onOpen = { [weak self] in self?.open($0) }
        inspector.onClose = { [weak self] in self?.setInspector(false) }
    }

    isolated deinit { for task in follows { task.cancel() } }

    /// Reads everything shown again. With observation tracking on, a change of what `update()` read asks for
    /// this by itself.
    func reload() {
        needsUpdateConstraints = true
        spine.needsUpdateConstraints = true
    }

    // MARK: What it shows

    override func update() {
        guard let row = store.projection?.computer(computer) else { return showGone() }
        if history != store.projection?.history {
            // What was picked in the history before names other things in this one.
            if history != nil { for lens in lenses { lens.forget() } }
            history = store.projection?.history
        }
        (isNarrow, isNarrowDock) = (bounds.width < Metrics.narrowBreakpoint, shell.isNarrowDock)
        let scope = store.scope(of: computer), lens = lens
        if case .receipt(let span) = scope { lastReceipt.set(span, in: history) }
        let span = spans.resolve(store: store, computerId: computer, scope: scope)
        let scene = WorkspaceScene(
            computer: row, history: history, host: host, scope: scope, span: span,
            damage: RecordDamage(store, of: computer))
        lens.read(scene)
        showRows(lens)
        showBar(scene, lens)
        show(lens.remarks, lens.blank)

        let status = store.importsByComputer[computer]
        if let status {
            let line = importLine ?? ImportLineView { [store, computer] in store.dismissImport(computer: computer) }
            if importLine == nil { addSubview(line, positioned: .below, relativeTo: spine) }
            importLine = line
            line.show(status)
        }
        importLine?.setShown(status != nil)
        for view in [spine, bar, lensView, over] { view.setShown(true) }
        needsLayout = true
    }

    /// The state is not read yet, or the computer was dropped: nothing of it can be seen or have the keyboard.
    private func showGone() {
        while spine.closePopovers() {}
        for view in [spine, bar, lensView, over, importLine] as [NSView?] { view?.setShown(false) }
        // It comes back with the lens: `update()` puts in the one the lens has.
        head?.leaveShell()
        head = nil
        inspector.leaveShell()
        blank.show(store.projection == nil ? LensBlank("Reading Ravine's state.", isReading: true) : LensBlank("This computer no longer exists."))
        blank.setShown(true)
        needsLayout = true
    }

    /// Puts the rows of `lens` in its table, with the row it has selected, and what it knows of that row in
    /// the inspector.
    private func showRows(_ lens: WorkspaceLens) {
        if shown !== lens {
            shown = lens
            follow(lens)
        }
        let table = lensView.show(lens, label: lens.kind.title, identifier: "ravine.workspace.\(lens.kind.rawValue)")
        table.onNewAbove = { [weak bar] in bar?.arrived($0) }
        table.onNearOldest = { [weak record] in if lens === record { record?.reachOlder() } }
        // Rows that arrive while the window is resized wait for the end of it: a frame only moves what shows.
        if !inLiveResize { table.show(lens.rows) }
        bar.arrived(table.newAbove)
        let wanted = lens.selected
        // Rows held back while the person scrolls do not have the row yet: it is selected once they do.
        if wanted == nil || wanted.flatMap(table.page.index(of:)) != nil {
            let reveals = lens.reveals && lens.isCurrent && wanted != nil
            if table.selection != wanted || reveals { table.select(wanted, reveal: reveals) }
            if reveals { lens.reveals = false }
        }
        spine.picked = wanted.flatMap(lens.moment)

        if showsInspector {
            if inspector.superview !== self {
                addSubview(inspector, positioned: .below, relativeTo: spine)
                inspector.layer?.appear(
                    from: CATransform3DMakeTranslation(Inspector.width, 0, 0), seconds: DesignTokens.Motion.selectSeconds)
            }
            if !inLiveResize { inspector.show(lens.subject.map(lens.inspect) ?? [], empty: lens.nothingPicked) }
        } else if inspector.superview === self {
            // The keyboard goes back to the list, never to a view that is gone.
            let hadKeys = (window?.firstResponder as? NSView)?.isDescendant(of: inspector) == true
            inspector.removeFromSuperview()
            if hadKeys { window?.makeFirstResponder(table.table) }
        }
    }

    private func showBar(_ scene: WorkspaceScene, _ lens: WorkspaceLens) {
        var all = counts.counts(
            store: store, computerId: computer, scope: scene.scope, span: scene.span, includeReports: filter.kinds.contains(.report))
        // The lens on screen counts its own.
        switch lens.kind {
        case .record: all.record = lens.count ?? all.record
        case .diff: all.diff = lens.count ?? all.diff
        case .network: all.network = lens.count ?? all.network
        case .traffic: all.traffic = lens.count ?? all.traffic
        }
        let receipt: ReceiptSpan? = if case .receipt(let span) = scene.scope { span } else { nil }
        bar.show(LensBar.Shown(
            lens: lens.kind, counts: all, whole: scene.whole,
            isDamaged: store.feed(computer).verifyFailure?.couldNotCheck == false || store.damagedAncestor(of: computer) != nil,
            reports: RecordLens.reports(scene, store), pinned: receipt, canPin: nextReceipt != nil, hasInspector: showsInspector,
            isNarrow: isNarrow))
    }

    private func show(_ said: [LensRemark], _ nothing: LensBlank?) {
        over.sync(said, make: RemarkRow.init, update: { $0.show($1) })
        remarks = over.arrangedSubviews.compactMap { $0 as? RemarkRow }
        if let nothing { blank.show(nothing) }
        blank.setShown(nothing != nil)
        if head !== shown?.head {
            head?.leaveShell()
            head = shown?.head
            if let head { addSubview(head, positioned: .below, relativeTo: over) }
        }
    }

    // MARK: Places

    /// Only a width past which something is shown otherwise asks for more than new frames.
    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        if (size.width < Metrics.narrowBreakpoint) != isNarrow || shell.isNarrowDock != isNarrowDock { needsUpdateConstraints = true }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        needsUpdateConstraints = true
    }

    override func layout() {
        super.layout()
        let room = max(0, bounds.width - safeAreaInsets.right)
        var y = DesignTokens.Layout.spineHeight
        spine.frame = NSRect(x: 0, y: 0, width: bounds.width, height: y)
        if let importLine, !importLine.isHidden {
            importLine.frame = NSRect(x: 0, y: y, width: room, height: 32)
            y += 32
        }
        let list = max(0, room - (inspector.superview === self ? Inspector.width : 0))
        inspector.frame = NSRect(x: list, y: y, width: Inspector.width, height: max(0, bounds.height - y))
        bar.frame = NSRect(x: 0, y: y, width: list, height: Metrics.lensbarHeight)
        y = bar.frame.maxY
        for case let view? in [over, head] where !view.isHidden {
            view.setFrameSize(NSSize(width: list, height: view.frame.height))
            let height = view.fittingSize.height
            view.frame = NSRect(x: 0, y: y, width: list, height: height)
            y += height
        }
        lensView.frame = NSRect(x: 0, y: y, width: list, height: max(0, bounds.height - y))
        blank.frame = spine.isHidden ? bounds : lensView.frame
    }

    // MARK: The inspector

    /// In a narrow window an open dock takes the place of the inspector.
    private var isBehindDock: Bool { shell.dock(for: .computer(computer)) != nil && shell.isNarrowDock }
    var showsInspector: Bool { shell.isInspectorOpen(computer: computer, lens: store.lens(of: computer)) && !isBehindDock }

    private func setInspector(_ isOpen: Bool, on lens: ComputerLens? = nil) {
        shell.setInspectorOpen(isOpen, computer: computer, lens: lens ?? store.lens(of: computer), narrowDock: shell.isNarrowDock)
    }

    func toggleInspector() {
        shell.toggleInspector(computer: computer, lens: store.lens(of: computer), narrowDock: shell.isNarrowDock)
    }

    // MARK: From one lens to another

    private func pick(_ id: RowID?) {
        // A row that left the list is still the one picked: a filter may hide it for a while only.
        if id == nil, let picked = lens.picked, lens.rows.index(of: picked) == nil { return }
        lens.picked = id
        // A host picked here is lit in the boundary's list too.
        if lens === network, let host: String = id?.value(), shell.dock(for: .computer(computer)) == .boundary {
            shell.highlightBoundaryHost(host, for: computer)
        }
    }

    /// Goes where a link of the inspector, or a row over the files, leads. A line is asked for of the Record,
    /// which opens the run it is folded in.
    private func open(_ id: RowID) {
        if let line: RecordLineID = id.value() {
            let of: UInt64? = if case .computer(let id) = line.scope { id } else { nil }
            return showRecord(line.seq, of: of)
        }
        switch id.value(as: WorkspaceLink.self) {
        case .diff(let path)?: show(diff) { $0.picked = RowID(FilePath(path)) }
        case .network(let host)?: show(network) { $0.picked = RowID(host) }
        case .traffic(let line)?: show(traffic) { $0.ask(for: line) }
        case .boundary(let host)?: shell.openBoundary(for: computer, highlightingHost: host)
        case let link?: lens.open(link)
        case nil: break
        }
    }

    /// Shows `lens` with what `ask` asks it for, its filter cleared and its inspector open.
    private func show<Asked: WorkspaceLens>(_ lens: Asked, _ ask: (Asked) -> Void) {
        filter.text = ""
        ask(lens)
        lens.reveals = true
        setInspector(true, on: lens.kind)
        store.selectLens(lens.kind, computer: computer)
    }

    func showRecord(_ seq: UInt64, of id: UInt64? = nil) {
        record.ask(for: seq, of: id)
        store.selectLens(.record, computer: computer)
    }

    private func showRecord(only kind: ApertureParticleKind) {
        filter.kinds = [RecordKindFilter(particle: kind)]
        store.selectLens(.record, computer: computer)
    }

    /// Down or Return in the filter gives the keyboard to the rows, with one selected.
    private func enterRows() {
        guard let table = lensView.table else { return }
        window?.makeFirstResponder(table.table)
        if table.selection == nil { table.move(.newest) }
    }

    // MARK: The receipt

    /// What R opens: the receipt shown last, or the one that ends at the newest checkpoint.
    private var nextReceipt: ReceiptSpan? {
        lastReceipt.value(in: history)
            ?? WorkspaceScoping.sortedCheckpoints(store: store, computer: computer).last.map { ReceiptSpan(endingAt: $0.id) }
    }

    private func toggleReceipt() {
        if !store.scope(of: computer).isLive {
            store.returnToLive(computer: computer)
        } else if let nextReceipt {
            spine.openReceipt(nextReceipt, in: history)
        }
    }

    private func nudge(_ target: WorkspaceShortcut.NudgeTarget, by delta: Int) {
        guard let shown = spine.receipt else { return delta < 0 ? toggleReceipt() : () }
        if let next = ReceiptWay(store: store, computer: computer).nudged(shown, target, by: delta) {
            store.openReceipt(computer: computer, span: next)
        }
    }

    /// Copies the receipt shown, or opens what it can be exported as. Whether there is one.
    func receipt(_ command: ShellSlots.ReceiptCommand) -> Bool {
        guard let span = spine.receipt, store.projection?.history == spine.history else { return false }
        switch command {
        case .copy: spine.copyReceipt(span, spine.history)
        case .export: spine.openExport()
        }
        return true
    }

    // MARK: Keys

    /// Something lies over the workspace and has its keys: a panel, a question, or what opened from the spine.
    private var isCovered: Bool {
        shell.overlay != .none || shell.pendingConfirmation != nil || spine.hasPopover || window?.isCovered == true
    }

    override func keyDown(with event: NSEvent) {
        if !take(event) { super.keyDown(with: event) }
    }

    /// The window asks here for every Command key, and for a key that what has the keyboard left alone.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, !isCovered, !spine.isHidden else { return false }
        if event.held == .command, event.charactersIgnoringModifiers == "i" {
            if !event.isARepeat { toggleInspector() }
            return true
        }
        return super.performKeyEquivalent(with: event) || (KeyRepeat.focus(in: window) == .nothing && take(event))
    }

    /// Does what the key does here. Escape is asked for apart (`takeEscape`).
    private func take(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !spine.isHidden else { return false }
        let responder = window?.firstResponder
        let shortcut = LensKeyMonitor.resolve(
            keyCode: event.keyCode, characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags,
            isTextFocused: KeyRepeat.focus(in: window) != .nothing, hasPresentation: isCovered, isButtonFocused: responder is Pressable,
            isTableFocused: responder is RowTableView)
        return shortcut.map(perform) ?? false
    }

    private func perform(_ shortcut: WorkspaceShortcut) -> Bool {
        switch shortcut {
        case .lens(let lens): store.selectLens(lens, computer: computer)
        case .boundary: shell.toggleBoundary(for: computer)
        case .receipt: toggleReceipt()
        case .takeCheckpoint: spine.takeCheckpoint(spine.history)
        case .focusFilter: bar.field.focus()
        case .newest:
            lensView.table?.scrollToNewest()
            lensView.table?.move(.newest)
        case .step(let delta): lensView.table?.move(delta > 0 ? .down : .up)
        case .peer(let delta):
            let peers = store.peerComputers
            guard peers.count > 1, let at = peers.firstIndex(where: { $0.id == computer }) else { return true }
            store.openComputer(peers[(at + delta + peers.count) % peers.count].id)
        case .nudge(let target, let delta): nudge(target, by: delta)
        case .toggleFold: return lens === record && record.toggleFold()
        case .openInspector: setInspector(true)
        case .copyReceipt: return receipt(.copy)
        case .exportReceipt: return receipt(.export)
        }
        return true
    }

    /// Closes the topmost thing Escape closes here. What floats over the window, the dock and the receipt are
    /// the window's to close: they come after what is open over the spine, and the dock before a pick.
    override func takeEscape() -> Bool {
        guard !spine.isHidden, shell.overlay == .none, shell.pendingConfirmation == nil else { return false }
        if spine.closePopovers() { return true }
        guard lens === record else { return false }
        switch RecorderEscapeAction.resolve(
            overlay: nil, dockOpen: shell.dock(for: .computer(computer)) != nil, hasSelection: showsInspector || record.selected != nil,
            hasSearch: !filter.search.isEmpty) {
        case .shell: return false
        case .clearSelection: if showsInspector { setInspector(false) } else { record.picked = nil }
        case .clearSearch: filter.reset()
        }
        return true
    }

    // MARK: What it reads

    private func follow(_ lens: WorkspaceLens) {
        for task in follows { task.cancel() }
        follows = window == nil ? [] : lens.follow()
    }

    override func mounted(_ isMounted: Bool) {
        if let shown { follow(shown) }
        if !isMounted { record.cancel() }
    }

    override func follow() -> [Task<Void, Never>] {
        [readCheckpoints(), readReceipt(), readRecord(), countRecord(), followValue { [shell] in shell.pendingRecordNavigation?.id } _: {
            [weak self] _, _ in
            guard let self, let asked = shell.consumeRecordNavigation(for: computer) else { return }
            switch asked.action {
            case .jump(let seq): showRecord(seq)
            case .filter(let kind): showRecord(only: kind)
            }
        }]
    }

    /// The checkpoints of the computer, and of those it was forked from with their records: the spine and a
    /// receipt go back through them.
    private func readCheckpoints() -> Task<Void, Never> {
        followTask { [store, computer] in WorkspaceReload(id: computer, store: store) } _: { [store, computer] asked in
            guard asked.isLive else { return }
            await store.loadCheckpoints(computer: computer)
            for above in ReceiptCut.ancestors(of: computer, store: store) {
                guard !Task.isCancelled, store.connectionState.isLive else { return }
                if store.projection?.computer(above) != nil, store.checkpointsByComputer[above]?.value == nil {
                    await store.loadCheckpoints(computer: above)
                }
                if store.recordsByComputer[above]?.value == nil { await store.loadRecords(computer: above) }
            }
        }
    }

    private func readReceipt() -> Task<Void, Never> {
        followTask { [store, computer] in
            let span: ReceiptSpan? = if case .receipt(let span) = store.scope(of: computer) { span } else { nil }
            return WorkspaceReload(id: span, store: store)
        } _: { [store, computer] asked in
            guard let span = asked.id, asked.isLive else { return }
            await WorkspaceScoping.readReceipt(
                WorkspaceScoping.receiptKey(computer: computer, span: span), store: store, computer: computer, span: span)
        }
    }

    /// Reads the record once, and on every few seconds while the computer runs, is shown live and is seen.
    private func readRecord() -> Task<Void, Never> {
        struct Reading: Equatable, Sendable { let isFollowed: Bool, isOnline: Bool, epoch: UInt64 }
        return followTask { [store, computer] in
            let isStopped = store.projection?.computer(computer)?.state == .stopped
            return Reading(
                isFollowed: store.scope(of: computer).isLive && !isStopped, isOnline: store.connectionState.isLive, epoch: store.epoch)
        } _: { [weak self, store, computer] reading in
            guard reading.isOnline else { return }
            await store.loadRecords(computer: computer)
            while reading.isFollowed, (try? await Task.sleep(for: WorkspaceMetrics.recordRefresh)) != nil {
                if self?.window?.occlusionState.contains(.visible) == true { await store.loadRecords(computer: computer) }
            }
        }
    }

    /// Asks the engine how many lines there are of each kind, once lines of the record were let go of.
    private func countRecord() -> Task<Void, Never> {
        struct Reading: Equatable, Sendable { let last: UInt64?, isOnline: Bool, epoch: UInt64 }
        return followTask { [store, computer] in
            let log = store.recordsByComputer[computer]?.value
            return Reading(last: log?.isTruncated == true ? log?.lastSeq : nil, isOnline: store.connectionState.isLive, epoch: store.epoch)
        } _: { [store, computer] reading in
            guard reading.isOnline, let last = reading.last, store.recordStatsByComputer[computer]?.totalLines != last else { return }
            await store.loadRecordStats(computer: computer)
        }
    }
}
