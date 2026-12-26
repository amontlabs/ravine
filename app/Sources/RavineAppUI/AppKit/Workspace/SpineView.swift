import AppKit
import QuartzCore
import RavineAppCore
import RavineClient

/// The strip over a computer's lenses: its aperture and its state, the bench of its record with the
/// receipt's calipers, where now is, and what can be done with it. Everything it sends names the history it
/// was drawn in.
final class SpineView: Pane {
    /// The lines selected in the lens, for the needle of the bench.
    var picked: SelectedRecordTimeSpan? { didSet { if picked != oldValue { needsUpdateConstraints = true } } }
    /// Opens a line of the record, of the computer named when a click says which.
    var onJump: ((_ seq: UInt64, _ computer: UInt64?) -> Void)?
    /// Narrows the record to one kind.
    var onFilter: ((ApertureParticleKind) -> Void)?
    /// Asks the person where a file goes: nil when nowhere.
    var chooseFile: @MainActor (_ name: String, _ format: ExportFormat, NSWindow?, @escaping @MainActor (URL?) -> Void) -> Void = SpineView.askWhere

    /// Puts text on the pasteboard.
    var copyText: @MainActor (String) -> Void = Clipboard.copy

    let aperture = ApertureView(side: DesignGeometry.Aperture.spineCapSize, opensPreview: true)
    let canvas = SpineCanvas()
    let caption = OpticalLabel("", .ink3, size: Plex.Size.micro, weight: .medium)
    let word = OpticalLabel("", size: SpineCapText.size, weight: .medium)
    let ends = EndsButton()
    let now = NowMark()
    let live = OpticalButton("Live ↩", compact: true, id: "ravine.spine.live", label: "Back to Live", tip: "Back to Live (R)")

    let start = OpticalButton("Start", symbol: "play.fill", id: "ravine.spine.start", tip: "Start")
    let checkpoint = OpticalButton(
        "Checkpoint", symbol: "plus.circle", id: "ravine.spine.checkpoint", label: UserAction.Kind.createCheckpoint.title, tip: "Take checkpoint (T)")
    let pause = OpticalButton("Pause", symbol: "pause.fill", id: "ravine.spine.pause", tip: "Pause")
    let resume = OpticalButton("Resume", symbol: "play.fill", id: "ravine.spine.resume", tip: "Resume")
    let boundary = OpticalButton(" ", symbol: "rectangle.lefthalf.inset.filled", id: "ravine.spine.boundary", label: "Boundary", tip: "Boundary (B)")
    let copy = OpticalButton("Copy receipt", symbol: "doc.on.doc", id: "ravine.spine.copy", tip: "Copy receipt as Markdown (⌘⇧C)")
    let export = OpticalButton(symbol: "chevron.down", id: "ravine.spine.export", label: "Export", tip: "Export (⌘⇧E)")
    let fork = OpticalButton("Fork", symbol: "arrow.triangle.branch", id: "ravine.spine.fork")
    let restore = OpticalButton("Restore", symbol: "arrow.counterclockwise", id: "ravine.spine.restore")
    let forked = OpticalButton("Open", symbol: "arrow.triangle.branch", id: "ravine.spine.forked")
    let more = OpticalButton(symbol: "ellipsis", id: "ravine.spine.more", label: "More", tip: "More")
    let busy = OpticalLabel("", .ink2, size: Plex.Size.small, weight: .medium)

    let bridge: PresenterBridge
    let windowState: WindowState
    let shell: ShellState
    let id: UInt64
    let fleet: FleetStore?
    let host: HostID
    /// The menu or the card open under one of its controls.
    weak var openMenu: MenuSurface?
    weak var card: AnchoredCard?
    private(set) var model: OpticalSpineModel?
    /// The computer a fork made here has, once it is there.
    private var forkedName = HistoryPick<String>() { didSet { needsUpdateConstraints = true } }
    private(set) var receiptCopy = ReceiptCopy() { didSet { needsUpdateConstraints = true } }
    private(set) var fileExport = ReceiptExport() { didSet { needsUpdateConstraints = true } }
    private(set) var copyError: String?
    private var copying: Task<Void, Never>?
    private var readout: OpticalSpineReadout?
    private var last: Shown?
    private var models = LastValueCache<BenchKey, OpticalSpineModel>()
    private var apertures = LastValueCache<ApertureKey, ApertureModel>()

    private let copyPlace = NSView(), busyRow: Stack
    private lazy var copyWidth = copyPlace.widthAnchor.constraint(equalToConstant: 0)
    private lazy var leftWidth = left.widthAnchor.constraint(equalToConstant: DesignTokens.Layout.spineLeftCapWidth)
    private let left = NSView(), nowCell = NSView(), cap: Stack

    /// What a menu, a card or an export under way is about: it is let go of when this is another.
    private struct Shown: Equatable { let history: String?, scope: ComputerScope }
    /// What the bench is drawn from, but for the lens and the lines selected. `chain` is every computer in its
    /// past, those dropped since too.
    private struct BenchKey: Equatable {
        let computer: ComputerRow
        let scope: ComputerScope
        let chain: [UInt64]
        let names: [String]
        let recordVersion: UInt64
        let auxVersion: UInt64
        let damage: [VerifyPin?]
        let damagedAncestorComputer: UInt64?
        let damagedAncestorPin: VerifyPin?
        let isBehind: Bool
    }
    private struct ApertureKey: Equatable { let span: WorkspaceSpanCache.Key, computer: ComputerRow }

    init(
        _ bridge: PresenterBridge,
        _ windowState: WindowState,
        _ shell: ShellState,
        _ id: UInt64,
        fleet: FleetStore? = nil,
        host: HostID? = nil
    ) {
        let resolvedHost = host ?? windowState.host
        (self.bridge, self.windowState, self.shell, self.id, self.fleet, self.host) = (bridge, windowState, shell, id, fleet, resolvedHost)
        busyRow = .row([Spinner(size: 11), busy], spacing: 7)
        cap = .row([busyRow, forked, start, checkpoint, pause, resume, boundary, copyPlace, export, fork, restore, more], spacing: 6)
        super.init(background: .e2)

        copyPlace.center(copy)
        copyPlace.fix(height: Metrics.controlHeight(compact: false))
        copyWidth.isActive = true
        copyWidth.constant = copy.fittingSize.width
        let words = Stack.column([caption, word, ends], spacing: 3, fills: false)
        for view in [aperture, words] {
            view.translatesAutoresizingMaskIntoConstraints = false
            left.addSubview(view)
        }
        cap.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        cap.setHuggingPriority(.required, for: .horizontal)
        for view in cap.arrangedSubviews { view.setContentCompressionResistancePriority(.required, for: .horizontal) }
        nowCell.center(now)
        nowCell.center(live)
        nowCell.fix(width: Metrics.spineNowWidth)
        let rules = (0..<3).map { _ in OpticalDivider(vertical: true) }
        let row = Stack.filled([left, rules[0], canvas, rules[1], nowCell, rules[2], cap], spacing: 0)
        pin(row)
        for view in [left, canvas, nowCell] + rules { view.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true }
        canvas.setContentHuggingPriority(.init(1), for: .horizontal)
        NSLayoutConstraint.activate([
            leftWidth, canvas.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            aperture.centerXAnchor.constraint(equalTo: left.leadingAnchor, constant: SpineCapText.leading + SpineCapText.markSide / 2),
            aperture.centerYAnchor.constraint(equalTo: left.centerYAnchor), words.centerYAnchor.constraint(equalTo: left.centerYAnchor),
            words.leadingAnchor.constraint(
                equalTo: left.leadingAnchor, constant: SpineCapText.leading + SpineCapText.markSide + SpineCapText.gap),
            words.trailingAnchor.constraint(lessThanOrEqualTo: left.trailingAnchor, constant: -SpineCapText.trailing),
        ])
        edgeLine(.bottom)
        setGroup("ravine.spine", label: "Spine")

        aperture.onJumpToLine = { [weak self] in self?.onJump?($0, nil) }
        aperture.onFilterKind = { [weak self] in self?.onFilter?($0) }
        canvas.onReadout = { [weak self] in self?.read(out: $0) }
        canvas.onOpenReceipt = { [weak self] in self?.openReceipt($0, in: self?.history) }
        canvas.onJump = { [weak self] in self?.jump(to: $0, near: $1) }
        live.onPress = { [windowState, bridge, resolvedHost, id] in
            windowState.returnToLive(computer: id)
            if windowState.activeComputerId == id { try? windowState.syncView(to: bridge, host: resolvedHost) }
        }
        ends.onPress = { [weak self] in self?.openEnds() }
        boundary.onPress = { shell.toggleBoundary(for: id) }
        export.onPress = { [weak self] in self?.openExport() }
        more.onPress = { [weak self] in self?.openMore() }
    }

    isolated deinit { copying?.cancel() }

    var row: ComputerRow? { bridge.projection?.computer(id) }
    /// The engine's history the spine shows now. What a key or a menu does is sent in this one, and never in
    /// one that took its place since.
    var history: String? { last?.history }
    var receipt: ReceiptSpan? { if case .receipt(let span) = windowState.scope(of: id) { span } else { nil } }

    /// What a wide window has room for is cut short in a narrow one.
    private var isNarrow = false { didSet { if isNarrow != oldValue { needsUpdateConstraints = true } } }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        isNarrow = size.width > 0 && size.width < Metrics.narrowBreakpoint
    }

    /// A card and a menu lie over the whole window: they go with the spine.
    override func viewWillMove(toWindow next: NSWindow?) {
        super.viewWillMove(toWindow: next)
        if next == nil { while closePopovers() {} }
    }

    // MARK: What it shows

    override func update() {
        guard let row else { return }
        let scope = windowState.scope(of: id), history = bridge.projection?.history
        let shown = Shown(history: history, scope: scope)
        if shown != last {
            if last != nil { leave() }
            last = shown
        }
        var bench = models.value(for: benchKey(row, scope)) { OpticalSpineModel(bridge, row, scope, on: host) }
        bench.activeLens = windowState.lens(of: id)
        bench.selectedLineSpan = picked
        model = bench
        canvas.apply(bench)
        showAperture(row, scope)
        showCaps(row, scope, history)
        read(out: readout)
    }

    private func benchKey(_ row: ComputerRow, _ scope: ComputerScope) -> BenchKey {
        let chain = bridge.forkAncestors(of: id, on: host) + [id]
        let ancestorDamage = bridge.damagedAncestor(of: id, on: host)
        return BenchKey(
            computer: row,
            scope: scope,
            chain: chain,
            names: chain.map { bridge.computerName($0, on: host) ?? "" },
            recordVersion: bridge.recordVersion,
            auxVersion: bridge.auxVersion,
            damage: chain.map { bridge.verifyFailure(of: $0, on: host) },
            damagedAncestorComputer: ancestorDamage?.computer,
            damagedAncestorPin: ancestorDamage?.pin,
            isBehind: bridge.fleetSummary.recorderState == .behind && bridge.connectionState(on: host).isLive)
    }

    private func showAperture(_ row: ComputerRow, _ scope: ComputerScope) {
        let meta = try? bridge.feedMeta(computer: id, on: host)
        // A receipt is cut again only when what it is cut from changed.
        let shown = scope.isLive
            ? SpineAperture.model(bridge: bridge, computer: row, scope: scope, host: host)
            : apertures.value(for: ApertureKey(
                span: WorkspaceSpanCache.makeKey(bridge: bridge, computerId: id, scope: scope, on: host), computer: row
            )) {
                let span = WorkspaceScoping.span(bridge: bridge, computer: id, scope: scope, on: host)
                return SpineAperture.model(
                    bridge: bridge, computer: row, scope: scope, host: host,
                    wholenessText: SpineAperture.wholenessText(of: span))
            }
        aperture.apply(
            shown,
            pulseToken: Int(meta?.pulses ?? 0),
            pulseStratum: scope.isLive ? meta?.pulseStratum : nil,
            denialToken: Int(meta?.denials ?? 0))
        now.show(
            isBehind: bridge.fleetSummary.recorderState == .behind && bridge.connectionState(on: host).isLive,
            pulse: Int(meta?.pulses ?? 0))
    }

    /// The moment under the pointer, or the state of the computer or the receipt shown.
    private func read(out next: OpticalSpineReadout?) {
        readout = next
        guard let row else { return }
        ends.isHidden = next != nil || receipt == nil
        word.isHidden = !ends.isHidden
        word.font = next == nil ? Plex.sans(SpineCapText.size, .medium) : Plex.mono(12.5, .medium)
        word.toolTip = next == nil ? row.stateWord : nil
        if let next {
            (caption.text, caption.paint) = (next.title.uppercased(), next.isClay ? .clay : .ink3)
            word.text = next.value
        } else if let receipt {
            (caption.text, caption.paint) = ("RECEIPT", .clay)
            ends.text = "\(model?.activeSpan?.from.map { "#\($0)" } ?? "start") → #\(receipt.to)"
        } else {
            (caption.text, caption.paint) = ("LIVE", .ink3)
            word.text = row.stateWordBesideMark
            word.setAccessibilityLabel(row.stateWord)
        }
    }

    private func showCaps(_ row: ComputerRow, _ scope: ComputerScope, _ history: String?) {
        let isLive = scope.isLive, isOnline = bridge.connectionState(on: host).isLive, isFree = isOnline && !bridge.computerIsHeld(id)
        let offer = SpineLiveOffer(state: row.state, isLive: isOnline, held: bridge.computerIsHeld(id))
        let isBusy = row.state.isTransitional
        leftWidth.constant = isNarrow ? DesignTokens.Layout.spineLeftCapNarrowWidth : DesignTokens.Layout.spineLeftCapWidth
        now.isHidden = !isLive
        live.isHidden = isLive

        let forking = bridge.actions.underWay.contains { if case .forkComputer(id, _, _) = $0.intent { true } else { false } }
        let made = forking ? nil : forkedName.value(in: history).flatMap { name in bridge.projection?.computers.first { $0.name == name } }
        forked.isHidden = made == nil
        forked.title = isNarrow ? made?.name ?? "" : "Open \(made?.name ?? "")"
        forked.setAccessibilityLabel("Open \(made?.name ?? "")")
        forked.onPress = { [weak self, bridge, windowState, host] in
            guard let made, bridge.projection?.history == history else { return }
            self?.forkedName.set(nil, in: nil)
            windowState.openComputer(made.id)
            try? windowState.syncView(to: bridge, host: host)
        }

        // A card goes with its button, and says how the fork it sent stands: neither leaves before it does.
        let isNaming = card?.isOpen == true && card?.anchor === fork
        busyRow.isHidden = !isBusy && (!forking || isNaming)
        busy.text = forking && !isBusy ? "\(DesignCopy.Progress.fork)…" : (row.state == .settingUp && row.parentComputer == nil ? bridge.fleet.baseImageStatus?.compactSubtitle : nil) ?? row.stateWord
        start.isHidden = !isLive || isBusy || row.state != .stopped
        start.isEnabled = isFree
        start.onPress = { [weak self, id] in self?.submit(.start(computer: id), history: history) }

        let isUp = isLive && !isBusy && row.state != .stopped, taking = bridge.underWay(.computer(id), kind: .createCheckpoint)
        checkpoint.isHidden = !isUp
        checkpoint.isBusy = taking != nil && taking?.isUnknown != true
        checkpoint.style = taking?.isUnknown == true ? .ghost : .raised
        checkpoint.title = taking?.isUnknown == true ? "Outcome unknown" : "Checkpoint"
        checkpoint.setAccessibilityLabel(taking?.isUnknown == true ? "Checkpoint: outcome unknown" : UserAction.Kind.createCheckpoint.title)
        checkpoint.isEnabled = taking == nil && offer.checkpoint || checkpoint.isBusy
        checkpoint.onPress = { [weak self] in self?.takeCheckpoint(history) }
        let isTurning = bridge.underWay(.computer(id), kind: .pause) != nil || bridge.underWay(.computer(id), kind: .resume) != nil
        pause.isHidden = !isUp || row.state == .paused
        resume.isHidden = !isUp || row.state != .paused
        for button in [pause, resume] { button.isBusy = isTurning }
        pause.isEnabled = offer.pause || isTurning
        resume.isEnabled = isFree || isTurning
        pause.onPress = { [weak self, id] in self?.submit(.pause(computer: id), history: history) }
        resume.onPress = { [weak self, id] in self?.submit(.resume(computer: id), history: history) }

        // The engine says a narrower mode before it is in force.
        let isChanging = bridge.projection?.operations.contains { $0.computer == id && $0.kind == .setMode } ?? false
        boundary.isHidden = !isLive
        boundary.title = row.networkMode.rawValue
        boundary.isOn = shell.dock(for: .computer(id)) == .boundary
        boundary.style = isChanging ? .ghost : .raised
        boundary.setAccessibilityValue(isChanging ? "\(row.networkMode.rawValue), \(DesignCopy.Progress.mode)" : row.networkMode.rawValue)
        showReceipt(row, history, isOnline: isOnline, isFree: isFree, canFork: isNaming || !isBusy && !forking && made == nil, isBusy: isBusy)
    }

    private func showReceipt(_ row: ComputerRow, _ history: String?, isOnline: Bool, isFree: Bool, canFork: Bool, isBusy: Bool) {
        for view in [copyPlace, export] { view.isHidden = receipt == nil }
        fork.isHidden = receipt == nil || !canFork
        restore.isHidden = receipt == nil || isBusy
        guard let receipt else { return }
        let isCopied = receiptCopy.showsCopied(.markdown)
        copy.isBusy = receiptCopy.isCopying(.markdown)
        copy.isEnabled = isOnline || copy.isBusy
        copy.title = isCopied ? "Copied" : isNarrow ? "Copy" : "Copy receipt"
        // "Copied" takes the place of the words, and moves nothing beside it.
        if !isCopied { copyWidth.constant = copy.fittingSize.width }
        copy.onPress = { [weak self] in self?.copyReceipt(receipt, history) }
        fork.title = "Fork #\(receipt.to)"
        fork.setAccessibilityLabel("Fork a new computer from #\(receipt.to)")
        fork.isEnabled = isOnline
        fork.onPress = { [weak self] in
            guard let self else { return }
            openFork(row, at: receipt.to, history, under: fork)
        }
        restore.title = "Restore #\(receipt.to)…"
        restore.setAccessibilityLabel("Restore \(row.name) to #\(receipt.to)")
        restore.isEnabled = isFree
        restore.onPress = { [shell, id] in
            shell.askConfirmation(DestructiveConfirmation(kind: .restoreCheckpoint, computer: id, history: history, checkpoint: receipt.to))
        }
    }

    /// A menu, a card or an export is of the history and the span it was opened in.
    private func leave() {
        if last?.history != bridge.projection?.history { forkedName.set(nil, in: nil) }
        while closePopovers() {}
        copying?.cancel()
        copying = nil
        copyError = nil
        receiptCopy.reset()
        fileExport.reset()
    }

    func note(forked name: String, in history: String?) { forkedName.set(name, in: history) }

    /// Closes what is open over the spine, the topmost first: a menu, a card, the aperture's preview. Whether
    /// there was one.
    @discardableResult
    func closePopovers() -> Bool {
        if let openMenu, openMenu.isOpen {
            openMenu.close()
            return true
        }
        if let card, card.isOpen {
            card.close()
            return true
        }
        return aperture.closePreview()
    }

    var hasPopover: Bool { openMenu?.isOpen == true || card?.isOpen == true || aperture.hasPreview }

    // MARK: Doing

    /// Sends `action` in `history`: in another history nothing is sent and a notice says so.
    @discardableResult
    func submit(_ action: UserAction, history: String?) -> Submission {
        bridge.send(action, on: host, window: windowState, history: history)
    }

    /// Shows a receipt that was offered in `history`: in another its checkpoints are others.
    func openReceipt(_ span: ReceiptSpan, in history: String?) {
        guard bridge.projection?.history == history else { return }
        windowState.openReceipt(computer: id, span: span)
        if windowState.activeComputerId == id { try? windowState.syncView(to: bridge, host: host) }
    }

    /// Takes a checkpoint, unless the computer cannot be saved now or one is being taken.
    @discardableResult
    func takeCheckpoint(_ history: String?) -> Bool {
        guard let row,
              SpineLiveOffer(state: row.state, isLive: bridge.connectionState(on: host).isLive, held: bridge.computerIsHeld(id)).checkpoint,
              bridge.underWay(.computer(id), kind: .createCheckpoint) == nil
        else { return false }
        submit(.createCheckpoint(computer: id, name: nil), history: history)
        return true
    }

    /// Copies the receipt shown as Markdown, as the engine writes it.
    func copyReceipt(_ span: ReceiptSpan, _ history: String?) {
        guard bridge.connectionState(on: host).isLive, bridge.projection?.history == history else { return }
        let key = WorkspaceScoping.receiptKey(computer: id, span: span)
        guard let round = receiptCopy.begin(key, format: .markdown) else { return }
        copyError = nil
        copying?.cancel()
        copying = Task { [weak self, bridge, host, id] in
            let result = await Self.write(bridge, host, id, span, .markdown, to: nil, history)
            guard let self else { return }
            let isCancelled = Task.isCancelled
            var text: String?
            switch result {
            case .success(.inlineText(let said)): text = said
            case .success: break
            case .failure(let failure): if !isCancelled { copyError = failure.userMessage }
            }
            guard receiptCopy.deliver(text, key: key, round: round, cancelled: isCancelled, write: copyText) else { return }
            try? await Task.sleep(for: .seconds(1.5))
            receiptCopy.settle(round: round)
        }
    }

    /// Writes the receipt to a file the person chooses, in the history it was shown in or not at all.
    func saveExport(_ format: ExportFormat, _ span: ReceiptSpan, _ history: String?) {
        let key = WorkspaceScoping.receiptKey(computer: id, span: span)
        guard bridge.connectionState(on: host).isLive, bridge.projection?.history == history, let round = fileExport.choose(key) else { return }
        let base = span.from.map { "receipt-\($0)-\(span.to)" } ?? "receipt-\(span.to)"
        let name = switch format {
        case .markdown: "\(base).md"
        case .jsonl: "\(base).jsonl"
        case .bundle: base
        }
        chooseFile(name, format, window) { [weak self, bridge, host, id] url in
            guard let self else { return }
            // While the person chose, the spine may have gone to another receipt or another history.
            guard let url, let history, bridge.projection?.history == history, fileExport.begin(key, round: round) else {
                return fileExport.dismiss(round: round)
            }
            Task { [weak self] in
                _ = await Self.write(bridge, host, id, span, format, to: url.path, history)
                self?.fileExport.finish(key, round: round)
            }
        }
    }

    /// A file holds the record and the diffs of the receipt too.
    private static func write(
        _ bridge: PresenterBridge, _ host: HostID, _ id: UInt64, _ span: ReceiptSpan, _ format: ExportFormat, to path: String?, _ history: String?
    ) async -> Result<ExportOutput, ExportFailure> {
        if path != nil && host.isRemote { return .failure(.onServer) }
        guard bridge.connectionState(on: host).isLive else { return .failure(.notConnected) }
        let current = (host == bridge.shownHost ? bridge.projection?.history : nil) ?? bridge.host(host)?.history
        guard history == nil || current == history else { return .failure(.otherHistory) }
        let isWhole = path != nil
        let key = WorkspaceScoping.receiptKey(computer: id, span: span)
        do throws(RavineError) {
            return .success(try await bridge.exportReceipt(
                key, format: format, includeRecord: isWhole, includeDiffs: isWhole, destPath: path, on: host))
        } catch {
            switch error.code {
            case .historyChanged: return .failure(.otherHistory)
            case .engineUnreachable, .handleClosed: return .failure(.notConnected)
            default: return .failure(.engine(error))
            }
        }
    }

    /// Opens the line of `stratum` nearest to a moment of the bench. One that was let go of leads to the
    /// oldest line held after it.
    private func jump(to stratum: Int, near ns: Int64) {
        guard let model, bridge.projection?.history == history else { return }
        func distance(_ line: RecordLine) -> Double { abs(TimelineAxis.span(line.timeNs, ns)) }
        func owner(_ line: RecordLine) -> UInt64 { if case .computer(let id) = line.computer { id } else { id } }
        guard windowState.scope(of: id).isLive else {
            let span = WorkspaceScoping.span(bridge: bridge, computer: id, scope: windowState.scope(of: id), on: host)
            let near = SpineBench.oldestHeld(after: ns, in: span.receiptLines, isCut: span.isCut)
                ?? span.receiptLines.filter { SpineBench.stratum(of: $0) == stratum }.min { distance($0) < distance($1) }
            if let near { onJump?(near.seq, owner(near)) }
            return
        }
        let here = model.lineage.last { ns >= $0.startNs && $0.endNs.map { ns <= $0 } ?? true }
        let letGo: RecordLine? = here.flatMap { stretch in
            let span = WorkspaceScoping.span(bridge: bridge, computer: stretch.computerId, scope: .live, on: host)
            return SpineBench.oldestHeld(after: ns, in: span.lines, isCut: span.isCut)
        }
        let near = letGo ?? model.lineage.compactMap { stretch in
            WorkspaceScoping.span(bridge: bridge, computer: stretch.computerId, scope: .live, on: host).lines
                .filter { line in SpineBench.stratum(of: line) == stratum && stretch.endNs.map { line.timeNs <= $0 } ?? true }
                .min { distance($0) < distance($1) }
        }.min { distance($0) < distance($1) }
        guard let near else { return }
        let of = owner(near)
        if of != id {
            // A receipt across the fork holds the line when a checkpoint on the way was taken before it; the
            // computer it is of shows it otherwise.
            let times = Dictionary(model.marks.map { ($0.id, $0.createdAtNs) }, uniquingKeysWith: { first, _ in first })
            guard let own = model.marks.first(where: \.isOwn),
                  let from = model.way.way(to: own.id).first(where: { times[$0].map { $0 < near.timeNs } ?? false })
            else {
                guard bridge.projection?.computer(of) != nil else { return }
                shell.requestRecordNavigation(computer: of, action: .jump(near.seq))
                windowState.openComputer(of)
                try? windowState.syncView(to: bridge, host: host)
                return
            }
            windowState.openReceipt(computer: id, span: ReceiptSpan(from: from, to: own.id))
            try? windowState.syncView(to: bridge, host: host)
        }
        onJump?(near.seq, of)
    }
}

/// The two ends of the receipt shown, which a press changes.
final class EndsButton: Pressable {
    private let word = OpticalLabel("", face: .mono, size: 13, weight: .medium)
    var text: String { get { word.text } set { word.text = newValue; setAccessibilityLabel("Receipt \(newValue)") } }

    init() {
        super.init(label: "", id: "ravine.spine.ends", tip: "Change the receipt's ends", radius: DesignTokens.Radius.badge)
        pin(word)
    }

    override func updateLayer() {
        super.updateLayer()
        plate.style = phase == .rest ? nil : .flat(.e3)
    }
}

/// Where the live end of the bench is: a dot that lights up when a line arrives, and amber while the
/// recorder is behind.
final class NowMark: Pane {
    private let word = OpticalLabel("NOW", .ink2, size: Plex.Size.micro, weight: .medium)
    private let dot = Pane(background: .ink2), flash = Pane(background: .emerald)
    private var pulse: Int?

    init() {
        super.init()
        let place = NSView()
        for (view, side) in [(flash, 12.0), (dot, 6.0)] {
            place.center(view)
            view.fix(width: side, height: side)
            view.layer?.cornerRadius = side / 2
        }
        place.fix(width: 6, height: 6)
        flash.alphaValue = 0
        pin(Stack.row([place, word], spacing: 5).hug())
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    func show(isBehind: Bool, pulse next: Int) {
        word.paint = isBehind ? .amber : .ink2
        dot.background = isBehind ? .amber : .ink2
        toolTip = isBehind ? "Recorder behind" : "Right edge is now"
        setAccessibilityLabel(isBehind ? "Recorder behind" : "Live, right edge is now")
        // What arrived before the computer was shown here does not light it.
        if let pulse, pulse != next, !isBehind {
            let fade = CABasicAnimation(keyPath: "opacity")
            (fade.fromValue, fade.toValue) = (0.6, 0)
            flash.layer?.play(fade, seconds: 0.63)
        }
        pulse = next
    }
}

// MARK: - The bench

extension OpticalSpineModel {
    /// The bench of `computer`: the computers it was forked from, the oldest first, each for the stretch it
    /// adds, and then its own record up to now.
    @MainActor
    init(_ bridge: PresenterBridge, _ computer: ComputerRow, _ scope: ComputerScope, on host: HostID? = nil) {
        // A new computer has no line and no checkpoint: its bench starts at the clock, in steps of 10 seconds,
        // since every image is drawn again when the start moves.
        let clock = GrainBenchClock.nowNs() / 10_000_000_000 * 10_000_000_000 &- 60_000_000_000
        let projection: RavineProjection? = (host == nil || host == bridge.shownHost) ? bridge.projection : nil
        let chain = bridge.forkAncestors(of: computer.id, on: host).reversed() + [computer.id]
        var lineage: [OpticalSpineSegment] = [], marks: [OpticalSpineMark] = [], sources: [GrainBenchSource] = []
        var gaps: [Int64] = [], version: UInt64 = 0
        var ownLastNs: Int64?

        for (at, id) in chain.enumerated() {
            let meta = try? bridge.feedMeta(computer: id, on: host)
            let isOwn = id == computer.id
            let checkpoints = WorkspaceScoping.sortedCheckpoints(bridge: bridge, computer: id, on: host)
            let forkedAt = isOwn ? nil : projection?.computer(chain[at + 1])?.parentCheckpoint
            let fork = forkedAt.flatMap { cpId in
                checkpoints.first { $0.id == cpId } ?? WorkspaceScoping.checkpoint(cpId, bridge: bridge, computers: chain, on: host)
            }
            let times = Self.boundaryTimes(bridge: bridge, computer: id, meta: meta, on: host)
            if isOwn { ownLastNs = times.lastNs }
            let end = isOwn ? nil : fork?.createdAtNs ?? times.lastNs ?? checkpoints.last?.createdAtNs
            let earliest = [times.firstNs, checkpoints.first?.createdAtNs].compactMap { $0 }.min()
            let before = lineage.last
            let start = before.map { max($0.startNs, $0.endNs ?? earliest ?? clock) } ?? earliest ?? end ?? clock
            lineage.append(OpticalSpineSegment(
                computerId: id, name: bridge.computerName(id, on: host) ?? "computer #\(id)", startNs: start, endNs: end, isOwn: isOwn))

            // Of a computer it was forked from, the checkpoints up to the fork.
            let kept: ArraySlice<CheckpointRow> = if let last = checkpoints.firstIndex(where: { $0.id == forkedAt }) {
                checkpoints[...last]
            } else {
                checkpoints.filter { row in end.map { row.createdAtNs <= $0 } ?? true }[...]
            }
            for row in kept where !marks.contains(where: { $0.id == row.id }) {
                marks.append(OpticalSpineMark(
                    id: row.id, computerId: id, createdAtNs: row.createdAtNs, trigger: row.trigger, isOwn: isOwn, name: row.label))
            }
            sources.append(GrainBenchSource.presenter(bridge, computer: id, host: host, fromNs: start, throughNs: end, isAncestor: !isOwn))
            let computerGaps = (try? bridge.grainGaps(computer: id, on: host).gapTimes) ?? []
            gaps += computerGaps.filter { gap in gap >= start && end.map { gap <= $0 } ?? true }
            version = version &* 31 &+ (meta?.grainVersion ?? bridge.recordVersion)
        }
        marks.sort { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }

        let ownStart = lineage.last?.startNs ?? clock, first = lineage.first?.startNs ?? ownStart
        let newest = max([ownLastNs, marks.last?.createdAtNs, ownStart].compactMap { $0 }.max() ?? first, first &+ 60_000_000_000)
        let isBehind = bridge.fleetSummary.recorderState == .behind && bridge.connectionState(on: host).isLive
        let way = ReceiptWay(bridge: bridge, computer: computer.id, on: host)
        // With its start named, a receipt is drawn from where the engine begins it.
        let receipt: ReceiptSpan? = if case .receipt(let span) = scope {
            span.from == nil ? way.start(of: span.to).map { ReceiptSpan(from: $0, to: span.to) } ?? span : span
        } else {
            nil
        }
        let damage = Self.damage(bridge, computer.id, lineage: lineage, on: host)
        self.init(
            computerId: computer.id, lineage: lineage, marks: marks, way: way, ownStartNs: ownStart, t0Ns: first, t1Ns: newest,
            isLive: computer.state != .stopped, sources: sources, grainVersion: version, gapTimesNs: gaps, activeLens: .record,
            activeSpan: receipt, selectedLineSpan: nil, verifyFailTimeNs: damage?.timeNs, verifyFailSeq: damage?.seq,
            recorderBehind: isBehind, recorderBehindFromNs: isBehind ? ownLastNs ?? max(first, newest &- 120_000_000_000) : nil)
    }

    @MainActor
    private static func boundaryTimes(
        bridge: PresenterBridge,
        computer: UInt64,
        meta: PresenterFeedMeta?,
        on host: HostID?
    ) -> (firstNs: Int64?, lastNs: Int64?) {
        let lastNs = meta?.lastSeq.flatMap { SpineBench.timeNs(forSeq: $0, computer: computer, in: bridge, on: host) }
        if let firstNs = meta?.firstNs {
            return (firstNs, lastNs)
        }
        guard let lines = meta?.lines, lines > 0 else { return (nil, lastNs) }
        if let page = try? bridge.recordRows(
            PresenterRecordWindow(computer: computer, first: 0, count: UInt32(min(lines, 10_000))),
            on: host)
        {
            let firstNs = page.rows.reversed().lazy.compactMap { row -> Int64? in
                if case .line(let line) = row.entry { return line.timeNs }
                return nil
            }.first
            return (firstNs, lastNs)
        }
        return (nil, lastNs)
    }
}
