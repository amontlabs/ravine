import AppKit
import RavineAppCore
import RavineClient
import SwiftUI
import UniformTypeIdentifiers

/// The 58pt Optical Spine spanning a computer's workspace (`design/workbench/index.html`):
/// 4 machined regions separated by vertical hairlines on `e2`:
/// 1. Left Cap (`158pt` / `142pt` narrow): hoverable `38×38pt` aperture button + LIVE/RECEIPT
///    status or clickable grouped Endpoints popover, swapping cleanly to the hover readout.
/// 2. Center Grain Bench (`OpticalSpineCanvasView`): 120fps dual-layer CoreGraphics + CALayer
///    bench with recessed ancestor segments, 5 lens-weighted strata, vertical checkpoint stems,
///    collision-thinned `#N` numbers, non-overlapping bottom scale strip, Clay calipers with
///    knurled grips, carmine verify-failed tack, Clay timing needle / folded-run bracket, and
///    full drag/click/sweep/trim/slide pointer interactions.
/// 3. `56pt` NOW Cell: `• NOW` with 600ms emerald arrival blink (amber when recorder behind) in
///    Live, or machined `Live ↩` (`R`) button in Receipt.
/// 4. Right Cap: Live lifecycle/checkpoint/pause/boundary/`···` controls, or Receipt
///    `Copy receipt | ⌄` split button, `Fork #N`, `Restore #N…`, and `···` menu.
struct CheckpointSpineView: View {
    let store: RavineStore
    let computer: ComputerRow
    let scope: ComputerScope
    /// The lens shown; the store's lens of the computer when nil.
    var activeLens: ComputerLens? = nil
    /// Time span of the currently selected row (single line or folded run) for the timing needle.
    var selectedLineSpan: SelectedRecordTimeSpan? = nil
    /// Whether the Boundary dock is currently open for this computer.
    var boundaryOpen: Bool = false
    /// Toggles the Boundary dock (`B`).
    var onToggleBoundary: (@MainActor () -> Void)? = nil
    /// Opens a line of the record, from the aperture chamber, a stratum click, or Verify Show.
    var onJumpToLine: (@MainActor (UInt64) -> Void)? = nil
    /// Narrows the record to a kind, from the aperture chamber.
    var onFilterKind: (@MainActor (ApertureParticleKind) -> Void)? = nil
    /// Takes a checkpoint immediately from the keyboard (`T`).
    var takeCheckpointTrigger: UUID? = nil
    /// Opens the More menu and verifies the record from the keyboard (`V`).
    var verifyTrigger: UUID? = nil
    /// Copies the active receipt as Markdown from the keyboard (`⌘⇧C`).
    var copyReceiptTrigger: UUID? = nil
    /// Opens the Copy/Export receipt menu from the keyboard (`⌘⇧E`).
    var exportReceiptTrigger: UUID? = nil

    @State private var readoutBox = SpineReadoutBox()
    @State private var isNarrow = false
    @State private var showsEndpoints = false
    @State private var showsCopyMenu = false
    @State private var showsMore = false
    @State private var morePage: SpineMorePage = .menu
    @State private var forkRequest: SpineForkRequest?
    @State private var receiptCopy = ReceiptCopy()
    @State private var copyTask: Task<Void, Never>?
    @State private var copyError: String?
    @State private var fileExport = ReceiptExport()
    @State private var recentlyForkedName: String?

    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var displayScale
    @Environment(\.shellState) private var shell

    static func ancestry(computer: ComputerRow, checkpoints: [CheckpointRow], rememberedHead: UInt64? = nil) -> SpineAncestry {
        SpineAncestry(
            checkpoints: checkpoints, head: computer.lastCheckpoint, base: computer.parentCheckpoint,
            rememberedHead: rememberedHead)
    }

    static func accessibilityValue(scope: ComputerScope, ancestry: SpineAncestry) -> String {
        switch scope {
        case .live:
            return ancestry.activeHead.map { "Live, since #\($0)" } ?? "Live"
        case .receipt(let span):
            let base = "Receipt \(span.spanText)"
            guard ancestry.hasOffBranch else { return base }
            if ancestry.isHead(span.to) { return "\(base), current" }
            if ancestry.isOffBranch(span.to) { return "\(base), earlier branch" }
            return base
        }
    }

    var body: some View {
        let checkpoints = WorkspaceScoping.sortedCheckpoints(store: store, computer: computer.id)
        let history = store.projection?.history
        let lens = activeLens ?? store.lens(of: computer.id)
        let narrow = isNarrow
        let spineModel = SpineModelBuilder.build(
            store: store, computer: computer, scope: scope, activeLens: lens,
            selectedLineSpan: selectedLineSpan)
        let effectiveFrom = resolvedEffectiveFrom(in: spineModel)

        HStack(spacing: 0) {
            SpineLeftCap(
                store: store, computer: computer, scope: scope,
                effectiveFrom: effectiveFrom, readoutBox: readoutBox,
                showsEndpoints: $showsEndpoints, spineModel: spineModel,
                onJumpToLine: onJumpToLine, onFilterKind: onFilterKind)
                .frame(width: narrow ? DesignTokens.Layout.spineLeftCapNarrowWidth : DesignTokens.Layout.spineLeftCapWidth)

            Hairline(vertical: true)

            OpticalSpineCanvasView(
                model: spineModel,
                onReadoutChange: { readoutBox.readout = $0 },
                onOpenReceipt: { span in
                    store.openReceipt(computer: computer.id, span: span)
                },
                onJumpToStratumTime: { stratum, timeNs in
                    jumpToNearestLine(stratum: stratum, timeNs: timeNs, model: spineModel)
                })
                .frame(minWidth: 80, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)

            Hairline(vertical: true)

            SpineNowCell(store: store, computer: computer, scope: scope)
                .frame(width: Metrics.spineNowWidth)

            Hairline(vertical: true)

            rightCap(checkpoints: checkpoints, history: history, narrow: narrow)
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(height: Metrics.spineHeight)
        .background(palette.e2, ignoresSafeAreaEdges: [])
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(palette.isDark ? 0.07 : 1.0))
                .frame(height: 1 / max(displayScale, 1))
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
        .clipped()
        .onGeometryChange(for: Bool.self) { $0.size.width > 0 && $0.size.width < Metrics.narrowBreakpoint } action: { next in
            if isNarrow != next { isNarrow = next }
        }
        .onChange(of: takeCheckpointTrigger) { _, trigger in
            guard trigger != nil else { return }
            takeCheckpointImmediately(history: history)
        }
        .onChange(of: verifyTrigger) { _, trigger in
            guard trigger != nil else { return }
            morePage = .menu
            showsMore = true
            runVerify()
        }
        .onChange(of: copyReceiptTrigger) { _, trigger in
            guard trigger != nil, case .receipt(let span) = scope else { return }
            copyReceiptMarkdown(span: span, history: history)
        }
        .onChange(of: exportReceiptTrigger) { _, trigger in
            guard trigger != nil, case .receipt = scope else { return }
            showsCopyMenu = true
        }
        .onChange(of: history) { _, _ in
            resetReceiptTransfer()
            recentlyForkedName = nil
        }
        .onChange(of: scope) { _, _ in
            forkRequest = nil
            showsCopyMenu = false
            showsEndpoints = false
            resetReceiptTransfer()
        }
        .onChange(of: computer.id) { _, _ in
            readoutBox.readout = nil
            showsEndpoints = false
            showsCopyMenu = false
            showsMore = false
            morePage = .menu
            forkRequest = nil
            recentlyForkedName = nil
            resetReceiptTransfer()
        }
        .onDisappear {
            copyTask?.cancel()
            copyTask = nil
            fileExport.reset()
        }
    }

    private func resolvedEffectiveFrom(in model: OpticalSpineModel) -> UInt64? {
        guard case .receipt(let span) = scope else { return nil }
        if let explicit = span.from { return explicit }
        let own = model.marks.filter(\.isOwn)
        if let idx = own.firstIndex(where: { $0.id == span.to }), idx > 0 {
            return own[idx - 1].id
        }
        if let mt = model.marks.first(where: { $0.id == span.to }),
           let prior = model.marks.last(where: { !$0.isOwn && ($0.createdAtNs, $0.id) < (mt.createdAtNs, mt.id) }) {
            return prior.id
        }
        return nil
    }

    // MARK: Actions

    private func takeCheckpointImmediately(history: String?) {
        let pinnedHistory = history
        guard store.connectionState.isLive,
              computer.state == .running || computer.state == .paused,
              !store.computerIsHeld(computer.id),
              store.underWay(.computer(computer.id), kind: .createCheckpoint) == nil
        else { return }
        _ = store.submit(.createCheckpoint(computer: computer.id, name: nil), history: pinnedHistory)
    }

    private func runVerify() {
        guard store.recordVerifyByComputer[computer.id]?.isLoading != true else { return }
        let id = computer.id
        Task {
            await store.verifyRecord(computer: id)
            await store.loadRecordHead(computer: id)
        }
    }

    private func resetReceiptTransfer() {
        copyTask?.cancel()
        copyTask = nil
        receiptCopy.reset()
        copyError = nil
        fileExport.reset()
    }

    private func copyReceiptMarkdown(span: ReceiptSpan, history: String?) {
        let pinnedHistory = history
        guard store.connectionState.isLive, store.projection?.history == pinnedHistory else { return }
        let key = WorkspaceScoping.receiptKey(computer: computer.id, span: span)
        guard let round = receiptCopy.begin(key, format: .markdown) else { return }
        copyError = nil
        let computerId = computer.id
        copyTask?.cancel()
        copyTask = Task { @MainActor in
            let result: Result<ExportOutput, ExportFailure>
            if let from = span.from {
                result = await store.exportReceiptBetween(
                    computer: computerId, from: from, to: span.to, format: .markdown,
                    includeRecord: true, includeDiffs: true, destPath: nil, history: pinnedHistory)
            } else {
                result = await store.exportReceipt(
                    span.to, format: .markdown, includeRecord: true, includeDiffs: true,
                    destPath: nil, history: pinnedHistory)
            }
            let cancelled = Task.isCancelled
            switch result {
            case .success(.inlineText(let text)):
                if receiptCopy.deliver(text, key: key, round: round, cancelled: cancelled, write: WorkspacePasteboard.copy) {
                    try? await Task.sleep(for: .seconds(1.5))
                    receiptCopy.settle(round: round)
                }
            case .success:
                _ = receiptCopy.deliver(nil, key: key, round: round, cancelled: cancelled) { _ in }
            case .failure(let failure):
                _ = receiptCopy.deliver(nil, key: key, round: round, cancelled: cancelled) { _ in }
                if !cancelled { copyError = failure.userMessage }
            }
        }
    }

    private func saveExport(_ format: ExportFormat, span: ReceiptSpan, history: String?) {
        let pinnedHistory = history
        let key = WorkspaceScoping.receiptKey(computer: computer.id, span: span)
        guard let round = fileExport.choose(key) else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = Self.exportFileName(span, format: format)
        switch format {
        case .markdown: panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        case .jsonl: panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .json]
        case .bundle: break
        }
        let computerId = computer.id
        let store = store
        let chosen: @MainActor (URL?) -> Void = { url in
            guard let url else {
                fileExport.dismiss(round: round)
                return
            }
            guard let pinnedHistory, store.projection?.history == pinnedHistory else {
                fileExport.dismiss(round: round)
                return
            }
            let tracks = fileExport.begin(key, round: round)
            Task {
                if let from = span.from {
                    _ = await store.exportReceiptBetween(
                        computer: computerId, from: from, to: span.to, format: format,
                        includeRecord: true, includeDiffs: true, destPath: url.path, history: pinnedHistory)
                } else {
                    _ = await store.exportReceipt(
                        span.to, format: format, includeRecord: true, includeDiffs: true,
                        destPath: url.path, history: pinnedHistory)
                }
                if tracks { fileExport.finish(key, round: round) }
            }
        }
        if let window = RavineMainWindow.current ?? NSApp.keyWindow {
            panel.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    chosen(response == .OK ? panel.url : nil)
                }
            }
        } else {
            chosen(panel.runModal() == .OK ? panel.url : nil)
        }
    }

    private static func exportFileName(_ span: ReceiptSpan, format: ExportFormat) -> String {
        let base = span.from.map { "receipt-\($0)-\(span.to)" } ?? "receipt-\(span.to)"
        switch format {
        case .markdown: return "\(base).md"
        case .jsonl: return "\(base).jsonl"
        case .bundle: return base
        }
    }

    /// Jumps to the Record line of `stratum` nearest to `timeNs`, matching `jumpToNearestLine`
    /// in `design/workbench/index.html`.
    private func jumpToNearestLine(stratum: Int, timeNs: Int64, model: OpticalSpineModel) {
        guard let onJumpToLine else { return }
        var best: (computerId: UInt64, line: RecordLine, dist: Double)?

        if !scope.isLive {
            let span = WorkspaceScoping.span(store: store, computer: computer.id, scope: scope)
            for line in span.receiptLines where SpineBench.stratum(of: line) == stratum {
                let d = abs(TimelineAxis.span(line.timeNs, timeNs))
                if best == nil || d < best!.dist {
                    let cid: UInt64 = if case .computer(let id) = line.computer { id } else { computer.id }
                    best = (cid, line, d)
                }
            }
        } else {
            for seg in model.lineage {
                let lines = store.feed(seg.computerId).log.lines
                for line in lines where SpineBench.stratum(of: line) == stratum {
                    if let endNs = seg.endNs, line.timeNs > endNs { continue }
                    let d = abs(TimelineAxis.span(line.timeNs, timeNs))
                    if best == nil || d < best!.dist {
                        best = (seg.computerId, line, d)
                    }
                }
            }
        }

        guard let found = best else { return }
        if scope.isLive && found.computerId != computer.id {
            let ownMarks = model.marks.filter(\.isOwn)
            guard let firstOwn = ownMarks.first else { return }
            let earlier = model.marks.filter { $0.createdAtNs < found.line.timeNs }
            let nextSpan = earlier.last.map { ReceiptSpan(from: $0.id, to: firstOwn.id) } ?? ReceiptSpan(endingAt: firstOwn.id)
            store.openReceipt(computer: computer.id, span: nextSpan)
        }
        onJumpToLine(found.line.seq)
    }

    // MARK: Right Cap

    @ViewBuilder
    private func rightCap(checkpoints: [CheckpointRow], history: String?, narrow: Bool) -> some View {
        let offline = !store.connectionState.isLive
        let held = store.computerIsHeld(computer.id)
        let isBusy = computer.state.isTransitional
        let activeFork = store.actions.underWay.first { action -> Bool in
            if case .forkComputer(let src, _, _) = action.intent { return src == computer.id }
            return false
        }
        let forkedRow: ComputerRow? = if activeFork == nil, let name = recentlyForkedName {
            store.projection?.computers.first { $0.name == name }
        } else {
            nil
        }

        HStack(spacing: 6) {
            switch scope {
            case .receipt(let span):
                receiptRightCap(
                    span: span, history: history,
                    narrow: narrow, offline: offline, held: held, isBusy: isBusy,
                    activeFork: activeFork, forkedRow: forkedRow)
            case .live:
                liveRightCap(
                    history: history,
                    narrow: narrow, offline: offline, held: held, isBusy: isBusy,
                    activeFork: activeFork, forkedRow: forkedRow)
            }
            moreButton(checkpoints: checkpoints, history: history)
        }
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private func forkStatusView(activeFork: ActionUnderWay?, forkedRow: ComputerRow?, narrow: Bool) -> some View {
        if let activeFork {
            let forkName: String = if case .forkComputer(_, _, let name) = activeFork.intent { name } else { "" }
            HStack(spacing: 6) {
                BusySpinner(size: 11, color: palette.ink2)
                Text(verbatim: "\(DesignCopy.Progress.fork)…")
                    .font(.ravine(.small, weight: .medium))
                    .foregroundStyle(palette.ink2)
            }
            .help(forkName)
        } else if let forkedRow {
            SpineMachinedButton(help: "Open \(forkedRow.name)") {
                recentlyForkedName = nil
                store.openComputer(forkedRow.id)
            } content: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11, weight: .medium))
                    Text(verbatim: narrow ? forkedRow.name : "Open \(forkedRow.name)")
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.ink3)
                }
            }
        }
    }

    @ViewBuilder
    private func liveRightCap(
        history: String?, narrow: Bool,
        offline: Bool, held: Bool, isBusy: Bool,
        activeFork: ActionUnderWay?, forkedRow: ComputerRow?
    ) -> some View {
        let pinnedHistory = history
        forkStatusView(activeFork: activeFork, forkedRow: forkedRow, narrow: narrow)

        if isBusy {
            SpineBusyStatusView(store: store, computer: computer)
        } else if computer.state == .stopped {
            SpineMachinedButton(disabled: offline || held, help: "Start") {
                _ = store.submit(.start(computer: computer.id), history: pinnedHistory)
            } content: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill").font(.system(size: 10, weight: .semibold))
                    Text("Start")
                }
            }
        } else {
            liveCheckpointButton(history: pinnedHistory, offline: offline, held: held)
            livePauseButton(history: pinnedHistory, narrow: narrow, offline: offline, held: held)
        }

        SpineMachinedButton(
            isPressed: boundaryOpen,
            minWidth: narrow ? 74 : 86,
            help: "Boundary (B)"
        ) {
            onToggleBoundary?()
        } content: {
            HStack(spacing: 6) {
                BoundaryGateIcon()
                    .frame(width: 13, height: 13)
                Text(computer.networkMode.rawValue)
            }
        }
        .accessibilityLabel("Boundary")
        .accessibilityValue(computer.networkMode.rawValue)
        .accessibilityAddTraits(boundaryOpen ? .isSelected : [])
    }

    @ViewBuilder
    private func liveCheckpointButton(history: String?, offline: Bool, held: Bool) -> some View {
        let cpAction = store.underWay(.computer(computer.id), kind: .createCheckpoint)
        if let cpAction, cpAction.isUnknown {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("?")
                        .font(RavineFonts.monoFont(size: 10, weight: .semibold))
                        .frame(width: 14, height: 14)
                        .overlay(Circle().strokeBorder(palette.ink, lineWidth: 1))
                    Text("Checkpoint")
                }
                .font(RavineFonts.font(size: 12.5, weight: .medium))
                .foregroundStyle(palette.ink)
                .padding(.horizontal, 9)
                .frame(minWidth: 116, minHeight: 26, maxHeight: 26)
                .machined(.button)
                .opacity(0.55)
                .accessibilityLabel("Checkpoint: outcome unknown")

                Text("Outcome unknown")
                    .font(RavineFonts.font(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.ink2)
            }
        } else if cpAction != nil {
            HStack(spacing: 6) {
                BusySpinner(size: 11, color: palette.ink2)
                Text("Taking…")
            }
            .font(RavineFonts.font(size: 12.5, weight: .medium))
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 9)
            .frame(minWidth: 116, minHeight: 26, maxHeight: 26)
            .machined(.button)
            .opacity(Metrics.disabledOpacity)
        } else {
            SpineMachinedButton(
                minWidth: 116,
                disabled: offline || held,
                help: "Take checkpoint (T)"
            ) {
                takeCheckpointImmediately(history: history)
            } content: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 12, weight: .regular))
                    Text("Checkpoint")
                }
            }
            .accessibilityLabel(UserAction.Kind.createCheckpoint.title)
        }
    }

    @ViewBuilder
    private func livePauseButton(history: String?, narrow: Bool, offline: Bool, held: Bool) -> some View {
        let pinnedHistory = history
        let pausePending = store.underWay(.computer(computer.id), kind: .pause) != nil
            || store.underWay(.computer(computer.id), kind: .resume) != nil
        let minW: CGFloat = narrow ? 28 : 82

        if pausePending {
            HStack(spacing: 0) {
                BusySpinner(size: 11, color: palette.ink2)
            }
            .frame(minWidth: minW, minHeight: 26, maxHeight: 26)
            .machined(.button)
            .opacity(Metrics.disabledOpacity)
        } else if computer.state == .paused {
            SpineMachinedButton(
                minWidth: minW,
                iconOnly: narrow,
                disabled: offline || held,
                help: "Resume"
            ) {
                _ = store.submit(.resume(computer: computer.id), history: pinnedHistory)
            } content: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill").font(.system(size: 10, weight: .semibold))
                    if !narrow { Text("Resume") }
                }
            }
            .accessibilityLabel("Resume")
        } else {
            SpineMachinedButton(
                minWidth: minW,
                iconOnly: narrow,
                disabled: offline || held,
                help: "Pause"
            ) {
                _ = store.submit(.pause(computer: computer.id), history: pinnedHistory)
            } content: {
                HStack(spacing: 6) {
                    Image(systemName: "pause.fill").font(.system(size: 10, weight: .semibold))
                    if !narrow { Text("Pause") }
                }
            }
            .accessibilityLabel("Pause")
        }
    }

    @ViewBuilder
    private func receiptRightCap(
        span: ReceiptSpan, history: String?,
        narrow: Bool, offline: Bool, held: Bool, isBusy: Bool,
        activeFork: ActionUnderWay?, forkedRow: ComputerRow?
    ) -> some View {
        let pinnedHistory = history
        let canExport = !offline && store.projection?.history == pinnedHistory

        MachinedSplitButton(
            copied: receiptCopy.showsCopied(.markdown),
            primaryHelp: "Copy receipt as Markdown (⌘⇧C)",
            menuHelp: "Export (⌘⇧E)",
            onPrimary: { copyReceiptMarkdown(span: span, history: pinnedHistory) },
            onMenu: { showsCopyMenu.toggle() }
        ) {
            HStack(spacing: 6) {
                if receiptCopy.isCopying(.markdown) {
                    BusySpinner(size: 10, color: palette.ink2)
                } else {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11, weight: .regular))
                }
                Text(narrow ? "Copy" : "Copy receipt")
            }
        }
        .popover(isPresented: $showsCopyMenu, arrowEdge: .bottom) {
            MachinedMenuSurface(minWidth: 250) {
                MachinedMenuRow(
                    title: "Copy as Markdown", symbol: "doc.on.doc", shortcut: "⌘⇧C",
                    isDisabled: !canExport || receiptCopy.isCopying
                ) {
                    showsCopyMenu = false
                    copyReceiptMarkdown(span: span, history: pinnedHistory)
                }
                MachinedMenuRow(
                    title: "Export JSONL…", symbol: "square.and.arrow.down",
                    isDisabled: !canExport || fileExport.isBusy
                ) {
                    showsCopyMenu = false
                    saveExport(.jsonl, span: span, history: pinnedHistory)
                }
                MachinedMenuRow(
                    title: "Export bundle…", symbol: "square.and.arrow.down",
                    isDisabled: !canExport || fileExport.isBusy
                ) {
                    showsCopyMenu = false
                    saveExport(.bundle, span: span, history: pinnedHistory)
                }
                if let copyError {
                    MachinedMenuSeparator()
                    Text(copyError)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.carmine)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                }
            }
            .presentationBackground(palette.e3)
        }

        if isBusy {
            HStack(spacing: 7) {
                BusySpinner(size: 11, color: palette.ink2)
                Text(computer.state.workbenchWord)
                    .font(.ravine(.small, weight: .medium))
                    .foregroundStyle(palette.ink2)
            }
            .padding(.horizontal, 2)
        } else {
            if activeFork != nil || forkedRow != nil {
                forkStatusView(activeFork: activeFork, forkedRow: forkedRow, narrow: narrow)
            } else {
                SpineMachinedButton(
                    isPressed: forkRequest != nil,
                    disabled: offline,
                    help: "Fork a new computer from #\(span.to)"
                ) {
                    forkRequest = forkRequest == nil ? SpineForkRequest(checkpoint: span.to, history: pinnedHistory) : nil
                } content: {
                    HStack(spacing: 5) {
                        if !narrow {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 11, weight: .regular))
                        }
                        Text(verbatim: "Fork #\(span.to)")
                    }
                }
                .popover(item: $forkRequest, arrowEdge: .bottom) { req in
                    SpineInlineForkPopover(
                        store: store, computer: computer, checkpoint: req.checkpoint, history: req.history,
                        onForked: { name in
                            recentlyForkedName = name
                            forkRequest = nil
                        },
                        onClose: { forkRequest = nil })
                        .presentationBackground(palette.e3)
                }
            }

            SpineMachinedButton(
                disabled: offline || held,
                help: "Restore \(computer.name) to #\(span.to)"
            ) {
                shell?.askConfirmation(DestructiveConfirmation(
                    kind: .restoreCheckpoint, computer: computer.id,
                    history: pinnedHistory, checkpoint: span.to))
            } content: {
                HStack(spacing: 5) {
                    if !narrow {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11, weight: .regular))
                    }
                    Text(verbatim: "Restore #\(span.to)…")
                }
            }
        }
    }

    private func moreButton(checkpoints: [CheckpointRow], history: String?) -> some View {
        let pinnedHistory = history
        return SpineMachinedButton(
            isPressed: showsMore,
            iconOnly: true,
            help: "More"
        ) {
            morePage = .menu
            showsMore.toggle()
        } content: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
        }
        .accessibilityLabel("More")
        .popover(isPresented: $showsMore, arrowEdge: .bottom) {
            SpineMorePopover(
                store: store, computer: computer, scope: scope,
                checkpoints: checkpoints, history: pinnedHistory,
                page: $morePage,
                onVerify: runVerify,
                onShowVerifyFailure: { seq in
                    showsMore = false
                    if !scope.isLive { store.returnToLive(computer: computer.id) }
                    onJumpToLine?(seq)
                },
                onToggleBoundary: {
                    showsMore = false
                    onToggleBoundary?()
                },
                onForked: { name in
                    recentlyForkedName = name
                    showsMore = false
                    morePage = .menu
                },
                onClose: {
                    showsMore = false
                    morePage = .menu
                })
                .presentationBackground(palette.e3)
        }
        .onChange(of: showsMore) { _, open in
            if !open { morePage = .menu }
        }
    }
}

// MARK: - Spine Model Builder

@MainActor
private enum SpineModelBuilder {
    static func build(
        store: RavineStore,
        computer: ComputerRow,
        scope: ComputerScope,
        activeLens: ComputerLens,
        selectedLineSpan: SelectedRecordTimeSpan?,
        fallbackNowNs: Int64? = nil
    ) -> OpticalSpineModel {
        // Only fall back to wall-clock time when a brand-new computer has neither lines nor
        // checkpoints yet (bucketed to 10s so view re-evaluations never bust StrataKey).
        let emptyFallbackNowNs = fallbackNowNs ?? ((GrainBenchClock.nowNs() / 10_000_000_000) * 10_000_000_000)
        let ancestors = ReceiptCut.ancestors(of: computer.id, store: store)
        let chain = Array(ancestors.reversed()) + [computer.id]

        var forkCheckpointAfter: [UInt64: UInt64] = [:]
        for idx in 0..<(chain.count - 1) {
            let childId = chain[idx + 1]
            if let cp = store.projection?.computer(childId)?.parentCheckpoint {
                forkCheckpointAfter[chain[idx]] = cp
            }
        }

        var segments: [OpticalSpineSegment] = []
        var marks: [OpticalSpineMark] = []
        var seenMarkIds = Set<UInt64>()
        var sources: [GrainBenchSource] = []
        var gapTimes: [Int64] = []
        var version: UInt64 = 0
        var prevEndNs: Int64?

        for (idx, cid) in chain.enumerated() {
            let isOwn = cid == computer.id
            let feed = store.feed(cid)
            _ = feed.logVersion
            let cps = WorkspaceScoping.sortedCheckpoints(store: store, computer: cid)
            let forkCp = forkCheckpointAfter[cid]
            let forkCpRow = forkCp.flatMap { id in cps.first(where: { $0.id == id }) ?? WorkspaceScoping.checkpoint(id, store: store) }
            let endNs: Int64? = if !isOwn {
                forkCpRow?.createdAtNs ?? feed.log.lines.last?.timeNs ?? cps.last?.createdAtNs
            } else {
                nil
            }

            let earliestHere = [feed.log.lines.first?.timeNs, cps.first?.createdAtNs].compactMap { $0 }.min()
            let startNs: Int64
            if idx == 0 {
                startNs = earliestHere ?? endNs ?? (emptyFallbackNowNs &- 60_000_000_000)
            } else {
                let candidate = prevEndNs ?? earliestHere ?? (emptyFallbackNowNs &- 60_000_000_000)
                startNs = max(segments.last?.startNs ?? candidate, candidate)
            }

            let segName = store.computerName(cid) ?? "computer \(cid)"
            segments.append(OpticalSpineSegment(
                computerId: cid, name: segName, startNs: startNs, endNs: endNs, isOwn: isOwn))

            let keptCps: [CheckpointRow]
            if isOwn {
                keptCps = cps
            } else if let forkCp, let forkIdx = cps.firstIndex(where: { $0.id == forkCp }) {
                keptCps = Array(cps.prefix(through: forkIdx))
            } else if let endNs {
                keptCps = cps.filter { $0.createdAtNs <= endNs }
            } else {
                keptCps = cps
            }

            for cp in keptCps where seenMarkIds.insert(cp.id).inserted {
                marks.append(OpticalSpineMark(
                    id: cp.id, computerId: cid, createdAtNs: cp.createdAtNs,
                    trigger: cp.trigger, isOwn: isOwn, name: cp.label))
            }

            sources.append(GrainBenchSource(
                series: feed.grain, fromNs: startNs, throughNs: endNs, isAncestor: !isOwn))
            version = version &* 31 &+ feed.grainVersion

            for g in feed.grain.gapTimes {
                if g >= startNs && (endNs == nil || g <= endNs!) {
                    gapTimes.append(g)
                }
            }
            prevEndNs = endNs
        }

        marks.sort { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }

        let ownFeed = store.feed(computer.id)
        let ownStartNs = segments.last?.startNs ?? (emptyFallbackNowNs &- 60_000_000_000)
        let t0Ns = segments.first?.startNs ?? ownStartNs
        let isLive = computer.state != .stopped
        let lastObserved = [ownFeed.log.lines.last?.timeNs, marks.last?.createdAtNs, ownStartNs]
            .compactMap { $0 }.max() ?? t0Ns
        // Keep `t1Ns` purely data-derived so SwiftUI re-renders never churn `StrataKey`.
        // `OpticalSpineCanvasNSView.resolvedTimeBounds` advances the live right edge strictly
        // on its throttled `scheduleLiveRefresh` cadence (`0.5s..60s`).
        let t1Ns = max(lastObserved, t0Ns &+ 60_000_000_000)

        let verifyFailSeq = ownFeed.verifyFailure?.seq
        let verifyFailTimeNs = verifyFailSeq.flatMap { SpineBench.timeNs(forSeq: $0, in: ownFeed.log) }
        let behind = store.fleetSummary.recorderState == .behind && store.connectionState.isLive
        let behindFromNs: Int64? = if behind {
            ownFeed.log.lines.last?.timeNs ?? max(t0Ns, t1Ns &- 120_000_000_000)
        } else {
            nil
        }

        let activeSpan: ReceiptSpan? = if case .receipt(let span) = scope { span } else { nil }

        return OpticalSpineModel(
            computerId: computer.id,
            lineage: segments,
            marks: marks,
            ownStartNs: ownStartNs,
            t0Ns: t0Ns,
            t1Ns: t1Ns,
            isLive: isLive,
            sources: sources,
            grainVersion: version,
            gapTimesNs: gapTimes,
            activeLens: activeLens,
            activeSpan: activeSpan,
            selectedLineSpan: selectedLineSpan,
            verifyFailTimeNs: verifyFailTimeNs,
            verifyFailSeq: verifyFailSeq,
            recorderBehind: behind,
            recorderBehindFromNs: behindFromNs)
    }
}

// MARK: - Left Cap & Endpoints Popover

/// Isolated observable holder so Spine mouse hover updates ONLY the left-cap readout text
/// without re-evaluating `CheckpointSpineView.body` or rebuilding `OpticalSpineModel`.
@MainActor @Observable
private final class SpineReadoutBox {
    var readout: OpticalSpineReadout?
}

private struct SpineLeftCap: View {
    let store: RavineStore
    let computer: ComputerRow
    let scope: ComputerScope
    let effectiveFrom: UInt64?
    let readoutBox: SpineReadoutBox
    @Binding var showsEndpoints: Bool
    let spineModel: OpticalSpineModel
    let onJumpToLine: (@MainActor (UInt64) -> Void)?
    let onFilterKind: (@MainActor (ApertureParticleKind) -> Void)?

    @State private var hoveringAperture = false
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: Metrics.Radius.apertureButton, style: .continuous)
                    .fill(hoveringAperture ? palette.e3 : .clear)
                SpineApertureCapView(
                    store: store, computer: computer, scope: scope,
                    onJumpToLine: onJumpToLine, onFilterKind: onFilterKind)
            }
            .frame(width: 38, height: 38)
            .onHover { hoveringAperture = $0 }
            .ravineAnimation(Motion.hover, value: hoveringAperture)

            SpineLeftCapStatusText(
                store: store, computer: computer, scope: scope,
                effectiveFrom: effectiveFrom, readoutBox: readoutBox,
                showsEndpoints: $showsEndpoints, spineModel: spineModel)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(maxHeight: .infinity)
    }
}

private struct SpineLeftCapStatusText: View {
    let store: RavineStore
    let computer: ComputerRow
    let scope: ComputerScope
    let effectiveFrom: UInt64?
    let readoutBox: SpineReadoutBox
    @Binding var showsEndpoints: Bool
    let spineModel: OpticalSpineModel

    @State private var hoveringSpan = false
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let readout = readoutBox.readout {
                Text(readout.title)
                    .font(RavineFonts.font(size: 10.5, weight: .medium))
                    .textCase(.uppercase)
                    .tracking(0.9)
                    .foregroundStyle(readout.isClay ? palette.clay : palette.ink3)
                    .lineLimit(1)
                Text(verbatim: readout.value)
                    .font(RavineFonts.monoFont(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                switch scope {
                case .live:
                    Text("LIVE")
                        .font(RavineFonts.font(size: 10.5, weight: .medium))
                        .tracking(0.9)
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                    Text(computer.state.workbenchWord)
                        .font(RavineFonts.font(size: 13, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                case .receipt(let span):
                    Text("RECEIPT")
                        .font(RavineFonts.font(size: 10.5, weight: .medium))
                        .tracking(0.9)
                        .foregroundStyle(palette.clay)
                        .lineLimit(1)
                    let spanText = effectiveFrom.map { "#\($0) → #\(span.to)" } ?? "start → #\(span.to)"
                    Button {
                        showsEndpoints.toggle()
                    } label: {
                        Text(verbatim: spanText)
                            .font(RavineFonts.monoFont(size: 13, weight: .medium))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background {
                                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                                    .fill(hoveringSpan || showsEndpoints ? palette.e3 : .clear)
                            }
                            .padding(.horizontal, -4)
                            .padding(.vertical, -2)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .onHover { hoveringSpan = $0 }
                    .help("Change the receipt's ends")
                    .accessibilityLabel("Receipt \(spanText)")
                    .popover(isPresented: $showsEndpoints, arrowEdge: .bottom) {
                        SpineEndpointsPopover(
                            store: store, computer: computer, span: span,
                            effectiveFrom: effectiveFrom, model: spineModel
                        ) { showsEndpoints = false }
                            .presentationBackground(palette.e3)
                    }
                }
            }
        }
    }
}

/// Custom grouped Endpoints popover matching `case 'endpoints'` in `design/workbench/index.html`.
private struct SpineEndpointsPopover: View {
    let store: RavineStore
    let computer: ComputerRow
    let span: ReceiptSpan
    let effectiveFrom: UInt64?
    let model: OpticalSpineModel
    let dismiss: () -> Void

    @Environment(\.palette) private var palette

    private struct StartGroup: Identifiable {
        let id: UInt64
        let name: String
        let isAncestor: Bool
        let marks: [OpticalSpineMark]

        var rangeText: String {
            guard let newest = marks.first, let oldest = marks.last else { return "" }
            return marks.count > 1 ? "#\(oldest.id)–#\(newest.id)" : "#\(newest.id)"
        }
    }

    var body: some View {
        let toMark = model.marks.first { $0.id == span.to }
        let fromMark = effectiveFrom.flatMap { id in model.marks.first { $0.id == id } }
        let groups = startGroups(before: toMark)
        let endCandidates = model.marks.filter { mk in
            guard mk.isOwn else { return false }
            guard let fromMark else { return true }
            return (mk.createdAtNs, mk.id) > (fromMark.createdAtNs, fromMark.id)
        }

        MachinedMenuSurface(minWidth: 270) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    MachinedMenuSectionHeader(title: "Start · on the way to #\(span.to)")
                    ForEach(groups) { group in
                        Text("\(group.name) \(group.rangeText)\(group.isAncestor ? " · came from" : "")")
                            .font(RavineFonts.monoFont(size: 10, weight: .medium))
                            .foregroundStyle(palette.ink3)
                            .padding(.horizontal, 9)
                            .padding(.top, 5)
                            .padding(.bottom, 3)
                        ForEach(group.marks, id: \.id) { mk in
                            MachinedMenuRow(
                                title: "#\(mk.id)",
                                checked: mk.id == effectiveFrom,
                                detail: markDetail(mk),
                                isActive: mk.id == effectiveFrom
                            ) {
                                store.openReceipt(computer: computer.id, span: ReceiptSpan(from: mk.id, to: span.to))
                                dismiss()
                            }
                        }
                    }

                    MachinedMenuSeparator()

                    MachinedMenuSectionHeader(title: "End · \(computer.name)")
                    ForEach(endCandidates, id: \.id) { mk in
                        MachinedMenuRow(
                            title: "#\(mk.id)",
                            checked: mk.id == span.to,
                            detail: markDetail(mk),
                            isActive: mk.id == span.to
                        ) {
                            let next = effectiveFrom.map { ReceiptSpan(from: $0, to: mk.id) } ?? ReceiptSpan(endingAt: mk.id)
                            store.openReceipt(computer: computer.id, span: next)
                            dismiss()
                        }
                    }
                }
            }
            .frame(maxHeight: 420)
        }
    }

    private func startGroups(before toMark: OpticalSpineMark?) -> [StartGroup] {
        guard let toMark else { return [] }
        var out: [StartGroup] = []
        for seg in model.lineage.reversed() {
            let ms = model.marks
                .filter { $0.computerId == seg.computerId && ($0.createdAtNs, $0.id) < (toMark.createdAtNs, toMark.id) }
                .reversed()
            let list = Array(ms)
            if !list.isEmpty {
                out.append(StartGroup(id: seg.computerId, name: seg.name, isAncestor: !seg.isOwn, marks: list))
            }
        }
        return out
    }

    private func markDetail(_ mk: OpticalSpineMark) -> String {
        let desc = (mk.name?.isEmpty == false ? mk.name! : mk.trigger.workspaceTitle.lowercased())
        return "\(desc) · \(WorkbenchFormat.hourMinute(ns: mk.createdAtNs))"
    }
}

// MARK: - 56pt NOW / Live Cell

private struct SpineNowCell: View {
    let store: RavineStore
    let computer: ComputerRow
    let scope: ComputerScope

    @State private var isBlinking = false
    @State private var blinkTask: Task<Void, Never>?
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let feed = store.feed(computer.id)
        let behind = store.fleetSummary.recorderState == .behind && store.connectionState.isLive

        Group {
            switch scope {
            case .live:
                HStack(spacing: 5) {
                    ZStack {
                        if isBlinking && !behind {
                            Circle()
                                .fill(palette.emerald.opacity(0.30))
                                .frame(width: 12, height: 12)
                                .transition(.opacity)
                        }
                        Circle()
                            .fill(behind ? palette.amber : (isBlinking ? palette.emerald : palette.ink2))
                            .frame(width: 6, height: 6)
                    }
                    .frame(width: 6, height: 6)
                    Text("NOW")
                        .font(RavineFonts.font(size: 10.5, weight: .medium))
                        .tracking(0.9)
                        .foregroundStyle(behind ? palette.amber : palette.ink2)
                }
                .help(behind ? "Recorder behind" : "Right edge is now")
                .accessibilityLabel(behind ? "Recorder behind" : "Live, right edge is now")
                .onChange(of: feed.pulseToken) { _, token in
                    guard token > 0, !reduceMotion else { return }
                    blinkTask?.cancel()
                    isBlinking = true
                    blinkTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(80))
                        guard !Task.isCancelled else { return }
                        withAnimation(Motion.ease(0.55)) { isBlinking = false }
                    }
                }
            case .receipt:
                SpineMachinedButton(compactHeight: 24, horizontalPadding: 7, help: "Back to Live (R)") {
                    store.returnToLive(computer: computer.id)
                } content: {
                    HStack(spacing: 3) {
                        Text("Live")
                            .font(.ravine(.small, weight: .medium))
                            .foregroundStyle(palette.ink)
                        Text("↩")
                            .font(.ravineMono(.small))
                            .foregroundStyle(palette.ink3)
                    }
                }
                .accessibilityLabel("Back to Live")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDisappear {
            blinkTask?.cancel()
            blinkTask = nil
        }
    }
}

// MARK: - More Menu, Inline SSH & Fork Popovers

private enum SpineMorePage: Equatable {
    case menu
    case ssh
    case fork(checkpoint: UInt64, history: String?)
    case importFiles(history: String?)
}

private struct SpineMorePopover: View {
    let store: RavineStore
    let computer: ComputerRow
    let scope: ComputerScope
    let checkpoints: [CheckpointRow]
    let history: String?
    @Binding var page: SpineMorePage
    let onVerify: @MainActor () -> Void
    let onShowVerifyFailure: @MainActor (UInt64) -> Void
    let onToggleBoundary: @MainActor () -> Void
    let onForked: @MainActor (String) -> Void
    let onClose: @MainActor () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.shellState) private var shell
    @Environment(\.fleet) private var fleet
    @Environment(\.fleetHost) private var fleetHost

    var body: some View {
        switch page {
        case .menu:
            menuBody
        case .ssh:
            SpineSshDetailsPopover(store: store, computer: computer)
        case .fork(let cp, let pinnedHistory):
            SpineInlineForkPopover(
                store: store, computer: computer, checkpoint: cp, history: pinnedHistory,
                onForked: onForked, onClose: onClose)
        case .importFiles(let pinnedHistory):
            ImportPanel(store: store, computer: computer, history: pinnedHistory, onClose: onClose)
        }
    }

    private var menuBody: some View {
        let offline = !store.connectionState.isLive
        let held = store.computerIsHeld(computer.id)
        let presentation = SpineSshPresentation.resolve(
            store: store, computer: computer, fleet: fleet, host: fleetHost.host)
        let sshCommand = presentation.copyCommand
        let canCopySsh = computer.state == .running && sshCommand != nil
        let pinnedHistory = history

        return MachinedMenuSurface(minWidth: 250) {
            MachinedMenuRow(
                title: "Copy SSH command", symbol: "terminal",
                isDisabled: !canCopySsh
            ) {
                if let sshCommand { WorkspacePasteboard.copy(sshCommand) }
                onClose()
            }
            MachinedMenuRow(title: "SSH details…", symbol: "doc.text") {
                page = .ssh
            }
            MachinedMenuRow(
                title: DesignCopy.Imports.open, symbol: "square.and.arrow.down",
                isDisabled: offline || computer.state != .running || held
            ) {
                page = .importFiles(history: pinnedHistory)
            }
            .help(computer.state == .running ? DesignCopy.Imports.openWhy : DesignCopy.Imports.openNotRunning)
            .accessibilityIdentifier(RavineAccessibilityID.panelImportOpen)
            verifyRow

            MachinedMenuSeparator()

            if !scope.isLive {
                MachinedMenuRow(title: "Boundary", symbol: "rectangle.lefthalf.inset.filled", shortcut: "B") {
                    onToggleBoundary()
                }
            } else if let last = checkpoints.last {
                MachinedMenuRow(
                    title: "Fork from #\(last.id)…", symbol: "arrow.triangle.branch",
                    isDisabled: offline
                ) {
                    page = .fork(checkpoint: last.id, history: pinnedHistory)
                }
            }

            if computer.state == .stopped {
                MachinedMenuRow(
                    title: "Start", symbol: "play.fill",
                    isDisabled: offline || held
                ) {
                    onClose()
                    _ = store.submit(.start(computer: computer.id), history: pinnedHistory)
                }
            } else {
                MachinedMenuRow(
                    title: "Stop…", symbol: "stop.fill",
                    isDisabled: offline || !computer.state.canStop || held
                ) {
                    onClose()
                    shell?.askConfirmation(DestructiveConfirmation(
                        kind: .stop, computer: computer.id, history: pinnedHistory))
                }
            }

            MachinedMenuSeparator()

            MachinedMenuRow(
                title: "Drop…", symbol: "trash", tone: .danger,
                isDisabled: offline || computer.state.isTransitional || held
            ) {
                onClose()
                shell?.askConfirmation(DestructiveConfirmation(
                    kind: .drop, computer: computer.id, history: pinnedHistory))
            }
        }
    }

    @ViewBuilder
    private var verifyRow: some View {
        let verify = store.recordVerifyByComputer[computer.id]
        let feed = store.feed(computer.id)
        let failure = feed.verifyFailure
        let head = store.recordHeadByComputer[computer.id]?.value

        if verify?.isLoading == true {
            HStack(spacing: 9) {
                BusySpinner(size: 11, color: palette.ink2)
                    .frame(width: 14)
                Text(verbatim: "Verifying \(WorkbenchFormat.number(feed.log.lines.count)) lines…")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 9)
            .frame(minHeight: DesignTokens.Layout.rowHeight)
        } else if let failure {
            let title = failure.seq.map { "Failed at line \(WorkbenchFormat.number($0))" } ?? failure.message
            MachinedMenuRow(
                title: title, symbol: "xmark",
                shortcut: failure.seq != nil ? "Show" : nil,
                tone: .bad
            ) {
                if let seq = failure.seq {
                    onShowVerifyFailure(seq)
                } else {
                    onVerify()
                }
            }
        } else if let result = verify?.value, result.ok {
            let headPrefix = head.map { "\($0.hash.prefix(8))…" }
            MachinedMenuRow(
                title: "Intact · \(WorkbenchFormat.number(result.checkedLines)) lines",
                symbol: "checkmark",
                shortcut: headPrefix,
                tone: .ok
            ) {
                onVerify()
            }
        } else {
            MachinedMenuRow(title: "Verify record", symbol: "checkmark.shield", shortcut: "V") {
                onVerify()
            }
        }
    }
}

/// What the More menu and SSH details popover show for a computer's SSH access.
struct SpineSshPresentation: Equatable {
    let alias: String
    let user: String
    let configText: String
    let command: String
    let copyCommand: String?

    @MainActor
    static func resolve(
        store: RavineStore,
        computer: ComputerRow,
        fleet: FleetStore?,
        host: HostID
    ) -> SpineSshPresentation {
        let info = store.sshInfoByComputer[computer.id]?.value
        let fallbackAlias = store.fleetSummary.computers.first(where: { $0.id == computer.id })?.sshAlias
        if let fleet {
            let ref = FleetComputerRef(host: host, computer: computer.id)
            let details = fleet.sshDetails(ref, computerName: fallbackAlias ?? computer.name, sshInfo: info)
            return SpineSshPresentation(
                alias: details.alias,
                user: details.user,
                configText: details.configText,
                command: details.command,
                copyCommand: details.command)
        }
        // Fallback when shown outside a FleetStore (e.g. standalone previews): still never
        // display or copy a command string generated by a remote engine.
        let bareAlias = info?.sshAlias ?? fallbackAlias ?? computer.name
        let qualified = host.qualifiedName(bareAlias)
        let user = info?.user ?? "agent"
        if host.isRemote {
            let cmd = "ssh \(qualified)"
            return SpineSshPresentation(
                alias: qualified, user: user, configText: "not installed", command: cmd, copyCommand: cmd)
        }
        let configText: String = if let info {
            info.configInstalled ? "installed in ~/.ssh/config" : "not installed"
        } else {
            "reading…"
        }
        let cmd = info?.sshCommand ?? "ssh \(qualified)"
        let copyCmd = info?.sshCommand ?? fallbackAlias.map { "ssh \($0)" }
        return SpineSshPresentation(
            alias: qualified, user: user, configText: configText, command: cmd, copyCommand: copyCmd)
    }
}

private struct SpineSshDetailsPopover: View {
    let store: RavineStore
    let computer: ComputerRow

    @Environment(\.palette) private var palette
    @Environment(\.fleet) private var fleet
    @Environment(\.fleetHost) private var fleetHost

    var body: some View {
        let presentation = SpineSshPresentation.resolve(
            store: store, computer: computer, fleet: fleet, host: fleetHost.host)
        let alias = presentation.alias
        let user = presentation.user
        let configText = presentation.configText
        let cmd = presentation.command

        VStack(alignment: .leading, spacing: 10) {
            Text("SSH · \(computer.name)")
                .font(RavineFonts.font(size: 10, weight: .medium))
                .textCase(.uppercase)
                .tracking(0.9)
                .foregroundStyle(palette.ink3)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                kvRow("alias", alias)
                kvRow("user", user)
                kvRow("config", configText)
                kvRow("command", cmd)
            }

            if let fleet, !fleet.localSshInclude.isEnabled {
                Hairline()
                SshEnableSection(fleet: fleet)
            }
        }
        .padding(12)
        .frame(minWidth: 320, maxWidth: 380, alignment: .leading)
        .background(palette.e3)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
        .task(id: computer.id) {
            fleet?.refreshLocalSshInclude()
            if store.sshInfoByComputer[computer.id]?.value == nil, store.connectionState.isLive {
                await store.loadSshInfo(computer: computer.id)
            }
        }
    }

    private func kvRow(_ key: String, _ value: String) -> some View {
        GridRow {
            Text(key)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink3)
            Text(verbatim: value)
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink)
                .textSelection(.enabled)
        }
    }
}

private struct SpineInlineForkPopover: View {
    let store: RavineStore
    let computer: ComputerRow
    let checkpoint: UInt64
    let history: String?
    let onForked: @MainActor (String) -> Void
    let onClose: @MainActor () -> Void

    @State private var name: String
    @State private var mine: Submission?
    @FocusState private var fieldFocused: Bool
    @Environment(\.palette) private var palette

    init(
        store: RavineStore, computer: ComputerRow, checkpoint: UInt64, history: String?,
        onForked: @escaping @MainActor (String) -> Void,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.store = store
        self.computer = computer
        self.checkpoint = checkpoint
        self.history = history
        self.onForked = onForked
        self.onClose = onClose
        _name = State(initialValue: "\(computer.name)-\(checkpoint)")
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var busy: Bool {
        store.sent(mine)?.isBusy == true || store.actions[.newComputer(name: trimmed)] != nil
    }

    var body: some View {
        let sent = store.sent(mine)
        let sameHistory = store.projection?.history == history

        VStack(alignment: .leading, spacing: 8) {
            Text("Fork \(computer.name) from #\(checkpoint)")
                .font(RavineFonts.font(size: 10, weight: .medium))
                .textCase(.uppercase)
                .tracking(0.9)
                .foregroundStyle(palette.ink3)

            HStack(spacing: 6) {
                TextField("New computer name", text: $name)
                    .textFieldStyle(.plain)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background {
                        MachinedBackground(fill: palette.e0, layers: palette.shadow(.recess), radius: Metrics.Radius.control)
                    }
                    .overlay {
                        if fieldFocused {
                            RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                                .strokeBorder(palette.clay, lineWidth: 1.5)
                        }
                    }
                    .focused($fieldFocused)
                    .disabled(busy)
                    .onSubmit(submitFork)

                Button(action: submitFork) {
                    HStack(spacing: 5) {
                        if busy {
                            BusySpinner(size: 10, color: palette.invInk)
                        } else {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 11, weight: .medium))
                        }
                        Text("Fork")
                    }
                    .font(RavineFonts.font(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.invInk)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .machined(.primary)
                    .opacity(trimmed.isEmpty || !sameHistory || !store.connectionState.isLive ? Metrics.disabledOpacity : 1)
                }
                .buttonStyle(.plain)
                .disabled(trimmed.isEmpty || !sameHistory || !store.connectionState.isLive || busy)
            }

            if let text = sent?.text {
                Text(text)
                    .font(.ravine(.caption))
                    .foregroundStyle(palette.carmine)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !sameHistory {
                Text(UserText.otherHistory)
                    .font(.ravine(.caption))
                    .foregroundStyle(palette.carmine)
            }
        }
        .padding(12)
        .frame(width: 280, alignment: .leading)
        .background(palette.e3)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
        .onAppear { fieldFocused = true }
        .onChange(of: sent?.isDone == true) { _, done in
            if done { onForked(trimmed) }
        }
        .onChange(of: name) {
            if store.sent(mine)?.isBusy != true { mine = nil }
        }
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
    }

    private func submitFork() {
        let pinnedHistory = history
        guard !busy, !trimmed.isEmpty, store.projection?.history == pinnedHistory, store.connectionState.isLive else { return }
        let targetName = trimmed
        mine.record(store.submit(
            .fork(computer: computer.id, checkpoint: checkpoint, name: targetName), history: pinnedHistory))
    }
}

private struct SpineForkRequest: Identifiable, Equatable {
    let id = UUID()
    let checkpoint: UInt64
    let history: String?
}

// MARK: - Machined Spine Button & Gate Icon

private struct SpineMachinedButton<Content: View>: View {
    var isPressed: Bool = false
    var minWidth: CGFloat? = nil
    var iconOnly: Bool = false
    var compactHeight: CGFloat = 26
    var horizontalPadding: CGFloat = 9
    var disabled: Bool = false
    var help: String = ""
    let action: @MainActor () -> Void
    @ViewBuilder var content: () -> Content

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            content()
                .font(RavineFonts.font(size: 12.5, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .padding(.horizontal, iconOnly ? 0 : horizontalPadding)
                .frame(width: iconOnly ? 28 : nil)
                .frame(minWidth: iconOnly ? 28 : minWidth, minHeight: compactHeight, maxHeight: compactHeight)
                .background {
                    if isPressed {
                        MachinedBackground(fill: palette.e4, layers: palette.shadow(.pressed), radius: Metrics.Radius.control)
                    } else {
                        MachinedBackground(
                            fill: hovering && !disabled ? palette.e4 : palette.e3,
                            layers: palette.shadow(.spec) + palette.shadow(.lip) + palette.shadow(.contact),
                            radius: Metrics.Radius.control)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
                .opacity(disabled ? Metrics.disabledOpacity : 1)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(disabled)
        .help(help)
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
    }
}

/// Crisp vector boundary enclosure with gate matching `ic('gate')` in `design/workbench/index.html`.
struct BoundaryGateIcon: View {
    var body: some View {
        Canvas { context, size in
            let sx = size.width / 16
            let sy = size.height / 16
            let r = 1.5 * min(sx, sy)
            var enclosure = Path()
            enclosure.move(to: CGPoint(x: 12.5 * sx, y: 5.4 * sy))
            enclosure.addArc(tangent1End: CGPoint(x: 12.5 * sx, y: 2.5 * sy), tangent2End: CGPoint(x: 3.5 * sx, y: 2.5 * sy), radius: r)
            enclosure.addArc(tangent1End: CGPoint(x: 3.5 * sx, y: 2.5 * sy), tangent2End: CGPoint(x: 3.5 * sx, y: 13.5 * sy), radius: r)
            enclosure.addArc(tangent1End: CGPoint(x: 3.5 * sx, y: 13.5 * sy), tangent2End: CGPoint(x: 12.5 * sx, y: 13.5 * sy), radius: r)
            enclosure.addArc(tangent1End: CGPoint(x: 12.5 * sx, y: 13.5 * sy), tangent2End: CGPoint(x: 12.5 * sx, y: 10.6 * sy), radius: r)
            enclosure.addLine(to: CGPoint(x: 12.5 * sx, y: 10.6 * sy))

            var gate = Path()
            gate.move(to: CGPoint(x: 10.4 * sx, y: 6.6 * sy))
            gate.addLine(to: CGPoint(x: 10.4 * sx, y: 9.4 * sy))

            let style = StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round)
            context.stroke(enclosure, with: .foreground, style: style)
            context.stroke(gate, with: .foreground, style: style)
        }
        .accessibilityHidden(true)
    }
}

/// Busy status shown in the right cap of the optical spine. Isolated so `CheckpointSpineView`
/// only observes `store.baseImageStatus` while a fresh computer is setting up.
private struct SpineBusyStatusView: View {
    let store: RavineStore
    let computer: ComputerRow

    @Environment(\.palette) private var palette

    private var title: String {
        if computer.state == .settingUp, computer.parentComputer == nil, let live = store.baseImageStatus?.compactSubtitle {
            return live
        }
        return computer.state.workbenchWord
    }

    var body: some View {
        HStack(spacing: 7) {
            BusySpinner(size: 11, color: palette.ink2)
            Text(title)
                .font(.ravine(.small, weight: .medium))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
        }
        .padding(.horizontal, 2)
    }
}

extension ComputerState {
    /// Exact workbench state wording (`DesignCopy.StateWord.*`).
    var workbenchWord: String {
        switch self {
        case .running: DesignCopy.StateWord.running
        case .paused: DesignCopy.StateWord.paused
        case .stopped: DesignCopy.StateWord.stopped
        case .settingUp: DesignCopy.StateWord.settingUp
        case .starting: DesignCopy.StateWord.starting
        case .restoring: DesignCopy.StateWord.restoring
        case .stopping: DesignCopy.StateWord.stopping
        case .dropping: DesignCopy.StateWord.dropping
        case .pausing: "Pausing…"
        case .resuming: "Resuming…"
        case .notObserved: DesignCopy.StateWord.notObserved
        }
    }
}

// MARK: - Aperture Cap Isolation

/// The left cap's aperture, isolated from hover readout updates and memoizing its Receipt model
/// synchronously so switching to Receipt never flashes an empty frame and 120Hz hover never
/// recomputes `ReceiptCut.of` or `ReceiptApertureSlots`.
private struct SpineApertureCapView: View {
    let store: RavineStore
    let computer: ComputerRow
    let scope: ComputerScope
    let onJumpToLine: (@MainActor (UInt64) -> Void)?
    let onFilterKind: (@MainActor (ApertureParticleKind) -> Void)?

    @State private var receiptCache = ReceiptApertureCache()

    private struct ReceiptApertureKey: Equatable {
        let computerId: UInt64
        let computerName: String
        let state: ComputerState
        let networkMode: NetworkMode
        let span: ReceiptSpan
        let epoch: UInt64
        let versions: [UInt64]
        let checkpointCounts: [Int]
        let receiptLoaded: Bool
    }

    @MainActor
    private final class ReceiptApertureCache {
        private var key: ReceiptApertureKey?
        private var model: ApertureModel?

        func model(for key: ReceiptApertureKey, build: () -> ApertureModel) -> ApertureModel {
            if key == self.key, let model { return model }
            let built = build()
            self.key = key
            self.model = built
            return built
        }

        func clear() {
            key = nil
            model = nil
        }
    }

    private struct ClockKey: Equatable {
        let computer: UInt64
        let nextChangeNs: Int64?
    }

    var body: some View {
        let feed = store.feed(computer.id)
        let key = receiptKey()
        let model = currentModel(feed: feed, receiptKey: key)
        ContainmentApertureView(
            model: model, size: DesignGeometry.Aperture.spineCapSize,
            pulseToken: feed.pulseToken,
            pulseStratum: scope.isLive ? feed.pulseStratum : nil,
            denialToken: feed.denialToken,
            opensPreview: true, isInteractive: false,
            onJumpToLine: onJumpToLine, onFilterKind: onFilterKind)
            .frame(width: DesignGeometry.Aperture.spineCapSize, height: DesignGeometry.Aperture.spineCapSize)
            .task(id: ClockKey(computer: computer.id, nextChangeNs: scope.isLive ? feed.aperture.nextChangeNs : nil)) {
                guard scope.isLive, let next = feed.aperture.nextChangeNs else { return }
                let delay = max(0, TimelineAxis.span(GrainBenchClock.nowNs(), next)) / 1_000_000_000
                do { try await Task.sleep(for: .seconds(delay + 0.01)) } catch { return }
                store.refreshApertureClock(computer: computer.id, nowNs: GrainBenchClock.nowNs())
            }
    }

    private func receiptKey() -> ReceiptApertureKey? {
        guard case .receipt(let span) = scope else { return nil }
        let chain = ReceiptCut.ancestors(of: computer.id, store: store) + [computer.id]
        let versions = chain.map { store.feed($0).logVersion }
        let checkpointCounts = chain.map { store.checkpointsByComputer[$0]?.value?.count ?? -1 }
        let receiptLoaded = store.receiptDetailCache[WorkspaceScoping.receiptKey(computer: computer.id, span: span)]?.value != nil
        return ReceiptApertureKey(
            computerId: computer.id, computerName: computer.name, state: computer.state,
            networkMode: computer.networkMode, span: span, epoch: store.epoch,
            versions: versions, checkpointCounts: checkpointCounts, receiptLoaded: receiptLoaded)
    }

    private func currentModel(feed: ComputerFeed, receiptKey: ReceiptApertureKey?) -> ApertureModel {
        switch scope {
        case .live:
            receiptCache.clear()
            let waiting = store.fleetSummary.computers.first { $0.id == computer.id }?.waitingLinkCount
                ?? (store.projection?.links.filter { $0.computer == computer.id }.count ?? 0)
            return ApertureModel(
                computer: computer, profile: feed.aperture, waitingLinkCount: waiting,
                isObserved: computer.state != .notObserved)
        case .receipt:
            guard let receiptKey else {
                return SpineAperture.model(store: store, computer: computer, scope: scope)
            }
            return receiptCache.model(for: receiptKey) {
                SpineAperture.model(store: store, computer: computer, scope: scope)
            }
        }
    }
}

/// The aperture the left cap shows: live from the computer's feed, or over the receipt's cut.
@MainActor
enum SpineAperture {
    static func model(store: RavineStore, computer: ComputerRow, scope: ComputerScope) -> ApertureModel {
        switch scope {
        case .live:
            let waiting = store.projection?.links.filter { $0.computer == computer.id }.count ?? 0
            return ApertureModel(computer: computer, profile: store.feed(computer.id).aperture, waitingLinkCount: waiting)
        case .receipt(let span):
            let segments: [ReceiptCut.Segment]
            if case .cut(let cut) = ReceiptCut.of(span: span, computer: computer.id, store: store) {
                segments = cut.segments
            } else {
                segments = []
            }
            let slots = ReceiptApertureSlots.compute(
                segments: segments, computerId: computer.id, toCheckpoint: span.to,
                log: { store.recordsByComputer[$0]?.value })
            return ApertureModel(computer: computer, receipt: slots, spanText: span.spanText)
        }
    }
}

/// The one alert the left cap summarises: a failed check first, then a refused host, then a gap.
struct SpineAlert: Equatable {
    let tone: AlertChip.Tone
    let text: String

    @MainActor
    init?(feed: ComputerFeed) {
        self.init(verifyFailed: feed.verifyFailure != nil, refused: feed.aperture.refusedCount, gap: feed.aperture.hasRecentGap)
    }

    init?(verifyFailed: Bool, refused: Int, gap: Bool) {
        if verifyFailed {
            (tone, text) = (.carmine, "verify")
        } else if refused > 0 {
            (tone, text) = (.carmine, "\(refused) refused")
        } else if gap {
            (tone, text) = (.amber, "gap")
        } else {
            return nil
        }
    }
}

// MARK: - Pure Bench, Scale & Geometry Models (preserved for structural invariants & tests)

/// What the spine's grain bench is drawn from: the computer's own grain and that of the
/// computers it was forked from, on an axis whose knots are the checkpoints where the rail
/// places them, so a mark and the checkpoint taken at its moment line up.
@MainActor
struct SpineBench {
    /// The checkpoint rail at the top of the bench, clear of the Model stratum at 17pt.
    static let railHeight: CGFloat = DesignGeometry.GrainBench.railBottom

    struct AxisMeta: Equatable, Sendable {
        let axis: GrainAxis
        let isLive: Bool
        let liveEndX: CGFloat

        func resolvedAxis(nowNs: Int64 = GrainBenchClock.nowNs()) -> GrainAxis {
            isLive ? axis.withLiveEnd(nowNs: nowNs, x: liveEndX) : axis
        }
    }

    let axis: GrainAxis
    let sources: [GrainBenchSource]
    let grainVersion: UInt64
    let isLive: Bool
    let liveEndX: CGFloat
    let verifyFailX: CGFloat?

    var axisMeta: AxisMeta {
        AxisMeta(axis: axis, isLive: isLive, liveEndX: liveEndX)
    }

    /// Resolves the bench axis at `nowNs`, including the live-end knot when live.
    func resolvedAxis(nowNs: Int64 = GrainBenchClock.nowNs()) -> GrainAxis {
        axisMeta.resolvedAxis(nowNs: nowNs)
    }

    init(store: RavineStore, computer: ComputerRow, line: SpineLine, width: CGFloat, nowNs: Int64 = GrainBenchClock.nowNs()) {
        let feed = store.feed(computer.id)
        let ancestors = ReceiptCut.ancestors(of: computer.id, store: store)
        let baseTime = computer.parentCheckpoint.flatMap { WorkspaceScoping.checkpoint($0, store: store)?.createdAtNs }
        var sources = [GrainBenchSource(series: feed.grain, fromNs: baseTime)]
        var version = feed.grainVersion
        var ancestorStart: Int64?
        for id in ancestors {
            let parentFeed = store.feed(id)
            sources.append(GrainBenchSource(series: parentFeed.grain, throughNs: baseTime, isAncestor: true))
            version = version &* 31 &+ parentFeed.grainVersion
            if let first = parentFeed.log.lines.first?.timeNs { ancestorStart = min(ancestorStart ?? first, first) }
        }
        self.sources = sources
        grainVersion = version
        liveEndX = max(SpineLayout.padding, width - DesignGeometry.GrainBench.padRight)
        isLive = computer.state == .running

        var knots: [GrainKnot] = []
        let ownStart = feed.log.lines.first?.timeNs
        let layout = line.layout
        let firstShownTime: Int64? = line.checkpoints.indices.contains(layout.firstShown)
            ? line.checkpoints[layout.firstShown].createdAtNs : nil
        let leftTime = [ancestorStart, ownStart, baseTime, firstShownTime].compactMap { $0 }.min()
        if layout.hiddenCount > 0 {
            let hiddenLast = line.checkpoints[layout.firstShown - 1].createdAtNs
            knots.append(GrainKnot(timeNs: hiddenLast, x: line.leftEdgeX))
        } else if let leftTime {
            knots.append(GrainKnot(timeNs: leftTime, x: DesignGeometry.GrainBench.padLeft))
        }
        if let originX = layout.originX, let baseTime { knots.append(GrainKnot(timeNs: baseTime, x: originX)) }
        for position in line.shown where position >= 0 {
            knots.append(GrainKnot(timeNs: line.checkpoints[position].createdAtNs, x: line.x(position)))
        }
        if !isLive {
            let lastTime = [feed.log.lines.last?.timeNs, line.checkpoints.last?.createdAtNs].compactMap { $0 }.max()
            if let lastTime { knots.append(GrainKnot(timeNs: lastTime, x: liveEndX)) }
        }
        let builtAxis = GrainAxis(knots: knots)
        axis = builtAxis
        if let failSeq = feed.verifyFailure?.seq {
            _ = feed.logVersion
            let resolved = isLive ? builtAxis.withLiveEnd(nowNs: nowNs, x: liveEndX) : builtAxis
            verifyFailX = Self.timeNs(forSeq: failSeq, in: feed.log).flatMap { resolved.x(for: $0) }
        } else {
            verifyFailX = nil
        }
    }

    /// Finds the timestamp of `seq` in `log` via binary search, anchoring to the nearest readable
    /// neighbor when `seq` itself is unreadable or evicted.
    nonisolated static func timeNs(forSeq seq: UInt64, in log: RecordLog) -> Int64? {
        let lines = log.lines
        guard !lines.isEmpty else { return nil }
        var low = 0
        var high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].seq < seq { low = mid + 1 } else { high = mid }
        }
        if low < lines.count, lines[low].seq == seq { return lines[low].timeNs }
        if low > 0 { return lines[low - 1].timeNs }
        return lines.first?.timeNs
    }

    /// The stratum of a line, as the bench draws it: models, tools, files, hosts, reports.
    nonisolated static func stratum(of line: RecordLine) -> Int? {
        switch EpistemicClassifier.classify(recordLine: line) {
        case .report: return 4
        case .fact:
            switch line.kind {
            case .modelCall: return 0
            case .toolCall: return 1
            case .fileChange: return 2
            case .hostReached: return 3
            default: return nil
            }
        default: return nil
        }
    }
}

/// The scale under the strata: clamps edge timestamps inside the bench edges.
struct SpineScale: View {
    let bench: SpineBench
    let line: SpineLine

    @Environment(\.palette) private var palette

    static let edgePad: CGFloat = 44
    static let minLabelSpacing: CGFloat = 88

    static func clampedLabelX(_ x: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return x }
        let pad = min(edgePad, width / 2)
        return min(max(x, pad), width - pad)
    }

    var body: some View {
        let top = DesignGeometry.GrainBench.scaleTop
        let ink = palette.ink3
        let rawMarks: [(x: CGFloat, text: String)] = line.shown.compactMap { position in
            guard position >= 0 else { return nil }
            let x = line.x(position)
            return (x, WorkspaceFormat.clock(WorkspaceFormat.date(ns: line.checkpoints[position].createdAtNs)))
        }
        return Canvas { context, size in
            guard size.width >= 2 * Self.edgePad else { return }
            var lastTextX = -CGFloat.infinity
            for mark in rawMarks where mark.x >= 0 && mark.x <= size.width {
                let textX = Self.clampedLabelX(mark.x, width: size.width)
                guard textX - lastTextX >= Self.minLabelSpacing else { continue }
                context.fill(Path(CGRect(x: mark.x.rounded(), y: top, width: 1, height: 2)), with: .color(ink))
                context.draw(
                    Text(verbatim: mark.text).font(.ravineMono(.micro)).foregroundStyle(ink),
                    at: CGPoint(x: textX, y: top + 6), anchor: .center)
                lastTextX = textX
            }
        }
        .accessibilityHidden(true)
    }
}

struct SpineCapReadout: Equatable {
    let title: String
    let value: String
}

enum SpineTarget: Hashable, Sendable {
    case checkpoint(UInt64)
    case origin(UInt64)

    var checkpointId: UInt64 {
        switch self {
        case .checkpoint(let id), .origin(let id): id
        }
    }
}

enum SpineGrip: Equatable {
    case start, end, body
}

enum SpineCursor: Equatable {
    case resize, openHand, closedHand

    init(hovering grip: SpineGrip) {
        self = grip == .body ? .openHand : .resize
    }

    @MainActor var nsCursor: NSCursor {
        switch self {
        case .resize: .columnResize
        case .openHand: .openHand
        case .closedHand: .closedHand
        }
    }
}

@MainActor
final class SpineEscapeMonitor {
    nonisolated(unsafe) private var monitor: Any?

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    func start(_ onEscape: @escaping @MainActor () -> Bool) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard SpineDrag.cancels(keyCode: event.keyCode) else { return event }
            let used = MainActor.assumeIsolated { onEscape() }
            return used ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

struct SpineRegion: Equatable {
    var start: Int
    var end: Int
}

struct SpineDrag: Equatable {
    enum Kind: Equatable {
        case sweep(fixed: Int)
        case trim(fixed: Int, original: SpineRegion, held: SpineGrip)
        case slide(original: SpineRegion, from: Int)
    }

    let kind: Kind
    let takenOn: SpineLine.Signature
    var region: SpineRegion
    var grip: SpineGrip
    var preview: ReceiptSpan?
    var isOutside = false
    private(set) var isCancelled = false

    var isHeld: Bool { !isOutside && !isCancelled }

    static func cancels(keyCode: UInt16) -> Bool { keyCode == 53 }

    mutating func cancel() {
        isCancelled = true
        preview = nil
    }

    mutating func follow(_ line: SpineLine) {
        if line.signature != takenOn { cancel() }
    }

    func opening(on line: SpineLine, offBy: CGFloat, scope: ComputerScope) -> ReceiptSpan? {
        guard !isCancelled, line.signature == takenOn, abs(offBy) <= SpineLayout.dragBand,
              let span = preview, scope != .receipt(span)
        else { return nil }
        return span
    }

    var cursor: SpineCursor? {
        switch kind {
        case .sweep: nil
        case .trim: .resize
        case .slide: .closedHand
        }
    }

    static func shown(_ held: SpineDrag?, scope: ComputerScope) -> ComputerScope {
        held.flatMap { $0.preview.map(ComputerScope.receipt) } ?? scope
    }

    static func begin(at x: CGFloat, on line: SpineLine, open: SpineRegion?, scope: ComputerScope) -> SpineDrag? {
        if let open, let grip = line.grip(at: x, in: open) {
            switch grip {
            case .start:
                return SpineDrag(
                    kind: .trim(fixed: open.end, original: open, held: .start), takenOn: line.signature,
                    region: open, grip: .start, preview: line.span(of: open, scope: scope))
            case .end:
                let fixed = open.start == SpineLine.elsewhere ? open.start : max(open.start, line.lowest)
                return SpineDrag(
                    kind: .trim(fixed: fixed, original: open, held: .end), takenOn: line.signature,
                    region: open, grip: .end, preview: line.span(of: open, scope: scope))
            case .body:
                guard let from = line.nearest(x) else { return nil }
                return SpineDrag(
                    kind: .slide(original: open, from: from), takenOn: line.signature, region: open, grip: .body,
                    preview: line.span(of: open, scope: scope))
            }
        }
        guard !line.checkpoints.isEmpty, let from = line.nearest(x) else { return nil }
        let region = SpineRegion(start: from, end: from)
        return SpineDrag(
            kind: .sweep(fixed: from), takenOn: line.signature, region: region, grip: .end,
            preview: line.span(of: region, scope: scope))
    }

    mutating func move(to position: Int, on line: SpineLine, scope: ComputerScope) {
        follow(line)
        guard !isCancelled else { return }
        switch kind {
        case .sweep(let fixed):
            region = SpineRegion(start: min(fixed, position), end: max(fixed, position))
            grip = position < fixed ? .start : .end
        case .trim(let fixed, let original, let held):
            guard let moved = Self.trimmed(
                fixed: fixed, original: original, held: held, position: position, movingStart: grip == .start, on: line)
            else { return }
            region = moved.region
            grip = moved.grip
        case .slide(let original, let from):
            guard let a = line.slot(of: from), let b = line.slot(of: position) else { return }
            let width = original.end - original.start
            let lowest = min(line.lowest, original.start)
            let start = max(lowest, min(original.start + b - a, line.last - width))
            region = SpineRegion(start: start, end: start + width)
        }
        preview = line.span(of: region, scope: scope)
    }

    static func trimmed(
        fixed: Int, original: SpineRegion, held: SpineGrip, position: Int, movingStart: Bool, on line: SpineLine
    ) -> (region: SpineRegion, grip: SpineGrip)? {
        var position = position
        if position == fixed, (held == .start ? original.start : original.end) == fixed {
            return (original, held)
        }
        if position == fixed {
            let before = fixed - 1 >= line.lowest ? fixed - 1 : nil
            let after = fixed + 1 <= line.last ? fixed + 1 : nil
            guard let next = movingStart ? (before ?? after) : (after ?? before) else { return nil }
            position = next
        }
        return (SpineRegion(start: min(fixed, position), end: max(fixed, position)), position < fixed ? .start : .end)
    }
}

struct SpineLayout {
    static let padding: CGFloat = 8
    static let maxSpacing: CGFloat = 32
    static let minSpacing: CGFloat = 14
    static let originSpacing: CGFloat = 24
    static let leadingRoom: CGFloat = 22
    static let tail: CGFloat = 18
    static let dragBand: CGFloat = 56
    static let bandInset: CGFloat = 6
    static let bandHalfHeight: CGFloat = 9
    static let edgeReach: CGFloat = 6

    let width: CGFloat
    let count: Int
    let firstShown: Int
    let spacing: CGFloat
    let startX: CGFloat
    let originX: CGFloat?
    let origin: UInt64?
    let overflowWidth: CGFloat

    var hiddenCount: Int { firstShown }

    static func idealWidth(count: Int, origin: UInt64?) -> CGFloat {
        let leading = origin != nil ? originSpacing : (count > 0 ? leadingRoom : 0)
        return 2 * padding + tail + leading + CGFloat(max(count - 1, 0)) * maxSpacing
    }

    init(width: CGFloat, count: Int, origin: UInt64?) {
        self.width = width
        self.count = count
        overflowWidth = 22 + 7.5 * CGFloat(String(count).count)
        let usable = max(0, width - 2 * Self.padding - Self.tail)
        let minNeeded = CGFloat(max(count - 1, 0)) * Self.minSpacing
        let leading: CGFloat = if origin != nil {
            Self.originSpacing
        } else if count > 0 {
            min(Self.leadingRoom, max(0, usable - minNeeded))
        } else {
            0
        }
        let fullSpacing = count > 1 ? (usable - leading) / CGFloat(count - 1) : Self.maxSpacing
        if count <= 1 || fullSpacing >= Self.minSpacing {
            firstShown = 0
            spacing = min(Self.maxSpacing, max(fullSpacing, 0))
            self.origin = origin
            originX = origin == nil ? nil : Self.padding + 4
            startX = Self.padding + leading
        } else {
            let room = max(0, usable - overflowWidth)
            let fit = max(1, Int(room / Self.minSpacing) + 1)
            firstShown = max(0, count - fit)
            spacing = Self.minSpacing
            self.origin = nil
            originX = nil
            startX = overflowWidth + Self.padding
        }
    }

    func x(_ index: Int) -> CGFloat {
        startX + CGFloat(index - firstShown) * spacing
    }

    var lastX: CGFloat? { count > firstShown ? x(count - 1) : nil }

    func target(at pointX: CGFloat, checkpoints: [CheckpointRow]) -> SpineTarget? {
        let reach = min(10, max(spacing / 2, 6))
        if let originX, let origin, abs(pointX - originX) <= reach { return .origin(origin) }
        guard count > firstShown, pointX >= startX - reach else { return nil }
        let raw = ((pointX - startX) / max(spacing, 1)).rounded() + CGFloat(firstShown)
        let index = min(max(Int(raw), firstShown), count - 1)
        guard abs(pointX - x(index)) <= reach, checkpoints.indices.contains(index) else { return nil }
        return .checkpoint(checkpoints[index].id)
    }
}

struct SpineAncestry: Equatable {
    let activeHead: UInt64?
    let headPosition: Int?
    let trackHeadPosition: Int?
    let onActiveLine: Set<UInt64>
    let hasOffBranch: Bool
    let headPending: Bool

    init(checkpoints: [CheckpointRow], head: UInt64?, base: UInt64?, rememberedHead: UInt64? = nil) {
        var indexById: [UInt64: Int] = [:]
        var parents: [UInt64: UInt64] = [:]
        indexById.reserveCapacity(checkpoints.count)
        parents.reserveCapacity(checkpoints.count)
        for (index, row) in checkpoints.enumerated() where indexById[row.id] == nil {
            indexById[row.id] = index
            if let parent = row.parent { parents[row.id] = parent }
        }

        let resolvedHead: UInt64?
        let position: Int?
        let trackPosition: Int?
        let walkStart: UInt64?
        let pending: Bool

        if let head, let index = indexById[head] {
            resolvedHead = head
            position = index
            trackPosition = index
            walkStart = head
            pending = false
        } else if let head, let base, head == base {
            resolvedHead = head
            position = -1
            trackPosition = -1
            walkStart = nil
            pending = false
        } else if let head {
            resolvedHead = head
            position = nil
            pending = true
            if let rememberedHead, let rememberedIndex = indexById[rememberedHead] {
                trackPosition = rememberedIndex
                walkStart = rememberedHead
            } else if let rememberedHead, let base, rememberedHead == base {
                trackPosition = -1
                walkStart = nil
            } else if let newest = checkpoints.last {
                trackPosition = checkpoints.count - 1
                walkStart = newest.id
            } else {
                trackPosition = nil
                walkStart = nil
            }
        } else if let newest = checkpoints.last {
            resolvedHead = newest.id
            position = checkpoints.count - 1
            trackPosition = checkpoints.count - 1
            walkStart = newest.id
            pending = false
        } else {
            resolvedHead = nil
            position = nil
            trackPosition = nil
            walkStart = nil
            pending = false
        }

        var onLine = Set<UInt64>()
        var walk = walkStart
        while let id = walk, indexById[id] != nil, onLine.insert(id).inserted {
            walk = parents[id]
        }

        self.activeHead = resolvedHead
        self.headPosition = position
        self.trackHeadPosition = trackPosition
        self.onActiveLine = onLine
        self.hasOffBranch = checkpoints.contains { !onLine.contains($0.id) }
        self.headPending = pending
    }

    func isOnActiveLine(_ id: UInt64) -> Bool { onActiveLine.contains(id) }
    func isOffBranch(_ id: UInt64) -> Bool { !onActiveLine.contains(id) }
    func isHead(_ id: UInt64) -> Bool { activeHead == id }
}

struct SpineOffBranchConnector: Equatable {
    enum Source: Equatable {
        case checkpoint(Int, onActiveLine: Bool)
        case origin
        case leftEdge
    }

    let target: Int
    let source: Source
    let blockedRange: ClosedRange<Int>?

    var hopsOverOffBranch: Bool { blockedRange != nil }
}

enum SpineConnectorSegment: Equatable {
    case line(from: CGPoint, to: CGPoint)
    case cubic(from: CGPoint, control1: CGPoint, control2: CGPoint, to: CGPoint)

    func add(to path: inout Path) {
        switch self {
        case .line(let from, let to):
            path.move(to: from)
            path.addLine(to: to)
        case .cubic(let from, let c1, let c2, let to):
            path.move(to: from)
            path.addCurve(to: to, control1: c1, control2: c2)
        }
    }
}

struct SpineLine {
    let layout: SpineLayout
    let checkpoints: [CheckpointRow]
    let base: UInt64?
    let ancestry: SpineAncestry

    init(layout: SpineLayout, checkpoints: [CheckpointRow], base: UInt64?, ancestry: SpineAncestry? = nil) {
        self.layout = layout
        self.checkpoints = checkpoints
        self.base = base
        self.ancestry = ancestry ?? SpineAncestry(checkpoints: checkpoints, head: nil, base: base)
    }

    static let elsewhere = -2
    static let offBranchBandTop: CGFloat = 4
    static let abandonedRise: CGFloat = 7
    static let hopClearance: CGFloat = 6
    static let hopNodeMargin: CGFloat = 4

    struct Signature: Equatable {
        let checkpoints: [UInt64]
        let base: UInt64?
        let firstShown: Int
        let showsOrigin: Bool
    }

    var signature: Signature {
        Signature(
            checkpoints: checkpoints.map(\.id), base: base,
            firstShown: layout.firstShown, showsOrigin: layout.originX != nil)
    }

    var lowest: Int { base == nil ? 0 : -1 }
    var last: Int { checkpoints.count - 1 }

    var shown: [Int] {
        (layout.originX == nil ? [] : [-1]) + Array(min(layout.firstShown, checkpoints.count)..<checkpoints.count)
    }

    func isShown(_ position: Int) -> Bool {
        position == -1 ? layout.originX != nil : position >= layout.firstShown && position <= last
    }

    var leftEdgeX: CGFloat { layout.hiddenCount > 0 ? layout.startX - 2 : SpineLayout.padding }

    func x(_ position: Int) -> CGFloat {
        if position == -1, let originX = layout.originX { return originX }
        return isShown(position) ? layout.x(position) : leftEdgeX
    }

    func id(_ position: Int) -> UInt64? {
        if position == -1 { return base }
        return checkpoints.indices.contains(position) ? checkpoints[position].id : nil
    }

    func position(of id: UInt64) -> Int? {
        if let index = checkpoints.firstIndex(where: { $0.id == id }) { return index }
        return id == base ? -1 : nil
    }

    func nearest(_ x: CGFloat) -> Int? {
        shown.min { abs(self.x($0) - x) < abs(self.x($1) - x) }
    }

    func slot(of position: Int) -> Int? {
        shown.firstIndex(of: position)
    }

    func region(of scope: ComputerScope) -> SpineRegion? {
        guard case .receipt(let span) = scope, let end = position(of: span.to), end >= 0 else { return nil }
        guard let from = span.from else { return SpineRegion(start: max(end - 1, -1), end: end) }
        return SpineRegion(start: position(of: from) ?? Self.elsewhere, end: end)
    }

    func span(of region: SpineRegion, scope: ComputerScope) -> ReceiptSpan? {
        if case .receipt(let open) = scope, self.region(of: scope) == region { return open }
        guard region.end >= 0, let to = id(region.end) else { return nil }
        if region.start >= region.end { return ReceiptSpan(endingAt: to) }
        if region.start == Self.elsewhere {
            guard case .receipt(let open) = scope, let from = open.from else { return nil }
            return ReceiptSpan(from: from, to: to)
        }
        guard let from = id(region.start) else { return nil }
        return ReceiptSpan(from: from, to: to)
    }

    func regionIncludesOffBranch(_ region: SpineRegion) -> Bool {
        guard ancestry.hasOffBranch else { return false }
        let low = max(region.start, layout.firstShown)
        let high = min(region.end, checkpoints.count - 1)
        guard low <= high else { return false }
        for index in low...high where ancestry.isOffBranch(checkpoints[index].id) {
            return true
        }
        return false
    }

    func offBranchConnectors() -> [SpineOffBranchConnector] {
        guard ancestry.hasOffBranch else { return [] }
        func blocked(in range: Range<Int>) -> ClosedRange<Int>? {
            var first: Int?
            var last: Int?
            for i in range where ancestry.isOffBranch(checkpoints[i].id) {
                if first == nil { first = i }
                last = i
            }
            guard let first, let last else { return nil }
            return first...last
        }

        var result: [SpineOffBranchConnector] = []
        for index in shown where index >= 0 {
            let row = checkpoints[index]
            guard ancestry.isOffBranch(row.id) else { continue }

            if let parent = row.parent, let parentPos = position(of: parent), parentPos >= 0, parentPos < index {
                if isShown(parentPos) {
                    result.append(SpineOffBranchConnector(
                        target: index,
                        source: .checkpoint(parentPos, onActiveLine: ancestry.isOnActiveLine(checkpoints[parentPos].id)),
                        blockedRange: blocked(in: (parentPos + 1)..<index)))
                } else {
                    result.append(SpineOffBranchConnector(
                        target: index,
                        source: .leftEdge,
                        blockedRange: blocked(in: layout.firstShown..<index)))
                }
            } else if let parent = row.parent, parent == base {
                result.append(SpineOffBranchConnector(
                    target: index,
                    source: layout.originX != nil ? .origin : .leftEdge,
                    blockedRange: blocked(in: layout.firstShown..<index)))
            }
        }
        return result
    }

    func connectorSegments(for connector: SpineOffBranchConnector, centerY: CGFloat) -> [SpineConnectorSegment] {
        let offBranchY = centerY - Self.abandonedRise
        let archY = offBranchY - Self.hopClearance
        let firstX = layout.originX.map { $0 + 10 } ?? (checkpoints.isEmpty ? layout.startX : layout.x(layout.firstShown))
        let to = CGPoint(x: layout.x(connector.target), y: offBranchY)

        switch connector.source {
        case .checkpoint(let parentPos, let onActiveLine):
            let fromX = layout.x(parentPos)
            let fromY = onActiveLine ? centerY : offBranchY
            if let blocked = connector.blockedRange {
                let riseRun = min(max(0, layout.x(blocked.lowerBound) - fromX - Self.hopNodeMargin), min(layout.spacing, 14))
                let dropRun = min(max(0, to.x - layout.x(blocked.upperBound) - Self.hopNodeMargin), min(layout.spacing, 14))
                return Self.hopSegments(
                    from: CGPoint(x: fromX, y: fromY), to: to, archY: archY,
                    riseRun: riseRun, dropRun: dropRun)
            } else if onActiveLine {
                let run = min(to.x - fromX, min(layout.spacing, 18))
                return Self.riseSegments(from: CGPoint(x: fromX, y: centerY), to: to, run: run)
            } else {
                return [.line(from: CGPoint(x: fromX, y: offBranchY), to: to)]
            }
        case .origin:
            let startX = min(firstX, to.x)
            if let blocked = connector.blockedRange {
                let riseRun = min(max(0, layout.x(blocked.lowerBound) - startX - Self.hopNodeMargin), min(layout.spacing, 14))
                let dropRun = min(max(0, to.x - layout.x(blocked.upperBound) - Self.hopNodeMargin), min(layout.spacing, 14))
                return Self.hopSegments(
                    from: CGPoint(x: startX, y: centerY), to: to, archY: archY,
                    riseRun: riseRun, dropRun: dropRun)
            } else {
                let run = min(to.x - startX, min(layout.spacing, 18))
                return Self.riseSegments(from: CGPoint(x: startX, y: centerY), to: to, run: run)
            }
        case .leftEdge:
            if let blocked = connector.blockedRange {
                let dropRun = min(max(0, to.x - layout.x(blocked.upperBound) - Self.hopNodeMargin), min(layout.spacing, 14))
                return Self.descendSegments(fromX: leftEdgeX, archY: archY, to: to, dropRun: dropRun)
            } else {
                return [.line(from: CGPoint(x: leftEdgeX, y: offBranchY), to: to)]
            }
        }
    }

    private static func riseSegments(from: CGPoint, to: CGPoint, run: CGFloat) -> [SpineConnectorSegment] {
        guard run > 0 else { return [.line(from: from, to: to)] }
        let bendEnd = CGPoint(x: from.x + run, y: to.y)
        var segments: [SpineConnectorSegment] = [
            .cubic(
                from: from,
                control1: CGPoint(x: from.x + run / 2, y: from.y),
                control2: CGPoint(x: from.x + run / 2, y: to.y),
                to: bendEnd),
        ]
        if bendEnd.x < to.x { segments.append(.line(from: bendEnd, to: to)) }
        return segments
    }

    private static func hopSegments(
        from: CGPoint, to: CGPoint, archY: CGFloat, riseRun: CGFloat, dropRun: CGFloat
    ) -> [SpineConnectorSegment] {
        let span = max(0, to.x - from.x)
        var rRun = min(max(0, riseRun), span)
        var dRun = min(max(0, dropRun), span)
        if rRun + dRun > span {
            let scale = span / (rRun + dRun)
            rRun *= scale
            dRun *= scale
        }
        var segments: [SpineConnectorSegment] = []
        let riseEnd = CGPoint(x: from.x + rRun, y: archY)
        if rRun > 0 {
            segments.append(.cubic(
                from: from,
                control1: CGPoint(x: from.x + rRun / 2, y: from.y),
                control2: CGPoint(x: from.x + rRun / 2, y: archY),
                to: riseEnd))
        } else {
            segments.append(.line(from: from, to: riseEnd))
        }
        let dropStart = CGPoint(x: to.x - dRun, y: archY)
        if riseEnd.x < dropStart.x {
            segments.append(.line(from: riseEnd, to: dropStart))
        }
        if dRun > 0 {
            segments.append(.cubic(
                from: dropStart,
                control1: CGPoint(x: dropStart.x + dRun / 2, y: archY),
                control2: CGPoint(x: dropStart.x + dRun / 2, y: to.y),
                to: to))
        } else {
            segments.append(.line(from: dropStart, to: to))
        }
        return segments
    }

    private static func descendSegments(fromX: CGFloat, archY: CGFloat, to: CGPoint, dropRun: CGFloat) -> [SpineConnectorSegment] {
        let dRun = min(max(0, dropRun), max(0, to.x - fromX))
        let start = CGPoint(x: fromX, y: archY)
        let dropStart = CGPoint(x: to.x - dRun, y: archY)
        var segments: [SpineConnectorSegment] = []
        if start.x < dropStart.x {
            segments.append(.line(from: start, to: dropStart))
        }
        if dRun > 0 {
            segments.append(.cubic(
                from: dropStart,
                control1: CGPoint(x: dropStart.x + dRun / 2, y: archY),
                control2: CGPoint(x: dropStart.x + dRun / 2, y: to.y),
                to: to))
        } else {
            segments.append(.line(from: dropStart, to: to))
        }
        return segments
    }

    func band(_ region: SpineRegion, centerY: CGFloat) -> CGRect {
        let left = x(region.start) - SpineLayout.bandInset
        let right = x(region.end) + SpineLayout.bandInset
        let extraTop: CGFloat = regionIncludesOffBranch(region) ? Self.offBranchBandTop : 0
        return CGRect(
            x: left,
            y: centerY - SpineLayout.bandHalfHeight - extraTop,
            width: max(0, right - left),
            height: 2 * SpineLayout.bandHalfHeight + extraTop)
    }

    func grip(at x: CGFloat, in region: SpineRegion?) -> SpineGrip? {
        guard let region, isShown(region.end) else { return nil }
        let caliper = GrainCaliper(a: self.x(region.start), b: self.x(region.end))
        guard region.start != Self.elsewhere else {
            return abs(x - caliper.b) <= GrainCaliperHit.tolerance ? .end : nil
        }
        switch GrainCaliperHit.hit(x: x, caliper: caliper) {
        case .a: return caliper.a <= caliper.b ? .start : .end
        case .b: return caliper.a <= caliper.b ? .end : .start
        case .slide: return .body
        case .sweep: return nil
        }
    }
}

struct SpineRegionColors {
    let fills: [Swatch]
    let edge: Swatch
    let edgeWidth: CGFloat

    init(palette: Palette, body: Bool, isHeld: Bool) {
        let amber = palette.swatch(.amber)
        var fills = [palette.swatch(.amberWash)]
        if palette.highContrast { fills.append(amber.opacity(0.14)) }
        if body { fills.append(amber.opacity(isHeld ? 0.16 : 0.09)) }
        self.fills = fills
        edge = palette.highContrast ? palette.swatch(.amberText) : amber.opacity(0.5)
        edgeWidth = palette.highContrast ? 1.5 : 1
    }
}

struct SpineReadout: View {
    let hovered: SpineTarget?
    let preview: ReceiptSpan?
    let scope: ComputerScope
    let ancestry: SpineAncestry
    let computer: ComputerRow
    let store: RavineStore

    @Environment(\.palette) private var palette

    static func liveSince(scope: ComputerScope, ancestry: SpineAncestry) -> UInt64? {
        scope.isLive ? ancestry.activeHead : nil
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line(detail: true).fixedSize()
            line(detail: false).fixedSize()
            line(detail: false)
        }
        .font(.ravine(.small))
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private func line(detail: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if let preview {
                Text(verbatim: preview.spanText)
                    .font(.ravineMono(.small, weight: .medium))
                    .foregroundStyle(palette.amberText)
                    .fixedSize()
                if let row = WorkspaceScoping.checkpoint(preview.to, store: store), let name = row.label, !name.isEmpty {
                    Text(name).foregroundStyle(palette.ink).truncationMode(.tail)
                }
            } else {
                hoveredLine(detail: detail)
            }
        }
    }

    @ViewBuilder private func hoveredLine(detail: Bool) -> some View {
        switch hovered {
        case .origin(let id):
            Text("Fork from").foregroundStyle(palette.ink2).fixedSize()
            if let parent = parentName {
                Text(parent).foregroundStyle(palette.ink).truncationMode(.tail)
            }
            Text(verbatim: "#\(id)")
                .font(.ravineMono(.small, weight: .medium))
                .foregroundStyle(palette.ink)
                .fixedSize()
            if ancestry.hasOffBranch, ancestry.headPosition == -1 {
                Text("Current")
                    .foregroundStyle(computer.state == .running ? palette.emeraldText : palette.ink2)
                    .fixedSize()
            }
            if detail, let row = WorkspaceScoping.checkpoint(id, store: store) {
                Text(WorkspaceFormat.day(ns: row.createdAtNs))
                    .monospacedDigit()
                    .foregroundStyle(palette.ink2)
            }
        case .checkpoint(let id):
            Text(verbatim: "#\(id)")
                .font(.ravineMono(.small, weight: .medium))
                .foregroundStyle(palette.ink)
                .fixedSize()
            if let row = WorkspaceScoping.checkpoint(id, store: store) {
                if let name = row.label, !name.isEmpty {
                    Text(name).foregroundStyle(palette.ink).truncationMode(.tail)
                }
                if ancestry.hasOffBranch, ancestry.isHead(id) {
                    Text("Current")
                        .foregroundStyle(computer.state == .running ? palette.emeraldText : palette.ink2)
                        .fixedSize()
                } else if ancestry.isOffBranch(id), !detail || row.trigger != .beforeRestore {
                    Text(row.trigger == .beforeRestore ? row.trigger.workspaceTitle : "Earlier branch")
                        .foregroundStyle(palette.ink2)
                        .fixedSize()
                }
                if detail {
                    Text(row.trigger.workspaceTitle).foregroundStyle(palette.ink2)
                    Text(WorkspaceFormat.day(ns: row.createdAtNs))
                        .monospacedDigit()
                        .foregroundStyle(palette.ink2)
                }
            }
        case nil:
            if let activeHead = Self.liveSince(scope: scope, ancestry: ancestry) {
                Text("Since").foregroundStyle(palette.ink2)
                Text(verbatim: "#\(activeHead)")
                    .font(.ravineMono(.small, weight: .medium))
                    .foregroundStyle(palette.ink2)
            }
        }
    }

    private var parentName: String? {
        computer.parentComputer.flatMap { store.observedComputerNames[$0] }
    }
}
