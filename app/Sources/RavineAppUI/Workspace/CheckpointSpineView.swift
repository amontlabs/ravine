import AppKit
import RavineAppCore
import RavineClient
import SwiftUI
import UniformTypeIdentifiers

/// The 58pt Optical Spine spanning a computer's workspace (`design/workbench/index.html`): 4 machined regions separated by vertical hairlines on `e2`: 1.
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
    /// Opens a line of the record by its number, and of the computer named when the click says which:
    /// from the aperture chamber, a stratum click, or Verify Show.
    var onJumpToLine: (@MainActor (UInt64, UInt64?) -> Void)? = nil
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
    @State private var modelCache = LastValueCache<SpineModelKey, OpticalSpineModel>()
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

    var body: some View {
        let checkpoints = WorkspaceScoping.sortedCheckpoints(store: store, computer: computer.id)
        let history = store.projection?.history
        let lens = activeLens ?? store.lens(of: computer.id)
        let narrow = isNarrow
        let spineModel = {
            var model = modelCache.value(for: SpineModelKey(store: store, computer: computer, scope: scope)) {
                SpineModelBuilder.build(
                    store: store, computer: computer, scope: scope, activeLens: lens, selectedLineSpan: selectedLineSpan)
            }
            model.activeLens = lens
            model.selectedLineSpan = selectedLineSpan
            return model
        }()
        let effectiveFrom = spineModel.activeSpan?.from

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
                onOpenReceipt: { store.openReceipt(computer: computer.id, span: $0) },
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

    // MARK: Actions

    private func takeCheckpointImmediately(history: String?) {
        let pinnedHistory = history
        guard SpineLiveOffer(state: computer.state, isLive: store.connectionState.isLive, held: store.computerIsHeld(computer.id)).checkpoint,
              store.underWay(.computer(computer.id), kind: .createCheckpoint) == nil
        else { return }
        _ = store.submit(.createCheckpoint(computer: computer.id, name: nil), history: pinnedHistory)
    }

    private func runVerify() {
        guard store.recordVerifyByComputer[computer.id]?.isLoading != true else { return }
        let id = computer.id
        Task { await store.checkRecord(computer: id) }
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
                    includeRecord: false, includeDiffs: false, destPath: nil, history: pinnedHistory)
            } else {
                result = await store.exportReceipt(
                    span.to, format: .markdown, includeRecord: false, includeDiffs: false,
                    destPath: nil, history: pinnedHistory)
            }
            let cancelled = Task.isCancelled
            switch result {
            case .success(.inlineText(let text)):
                if receiptCopy.deliver(text, key: key, round: round, cancelled: cancelled, write: Clipboard.copy) {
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

    /// Jumps to the Record line of `stratum` nearest to `timeNs`, matching `jumpToNearestLine` in `design/workbench/index.html`.
    private func jumpToNearestLine(stratum: Int, timeNs: Int64, model: OpticalSpineModel) {
        guard let onJumpToLine else { return }
        var best: (computerId: UInt64, line: RecordLine, dist: Double)?

        if !scope.isLive {
            let span = WorkspaceScoping.span(store: store, computer: computer.id, scope: scope)
            if let oldest = SpineBench.oldestHeld(after: timeNs, in: span.receiptLines, isCut: span.isCut) {
                if case .computer(let id) = oldest.computer { onJumpToLine(oldest.seq, id) }
                return
            }
            for line in span.receiptLines where SpineBench.stratum(of: line) == stratum {
                let d = abs(TimelineAxis.span(line.timeNs, timeNs))
                if best == nil || d < best!.dist {
                    let cid: UInt64 = if case .computer(let id) = line.computer { id } else { computer.id }
                    best = (cid, line, d)
                }
            }
        } else {
            for seg in model.lineage where timeNs >= seg.startNs && seg.endNs.map({ timeNs <= $0 }) ?? true {
                let log = store.feed(seg.computerId).log
                guard let oldest = SpineBench.oldestHeld(after: timeNs, in: log.lines, isCut: log.isTruncated) else { continue }
                best = (seg.computerId, oldest, 0)
            }
            for seg in model.lineage where best == nil || best!.dist > 0 {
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
            // A receipt across the fork holds the line when a checkpoint on the way was taken before
            // it; the computer it is of shows it otherwise.
            let times = Dictionary(model.marks.map { ($0.id, $0.createdAtNs) }, uniquingKeysWith: { a, _ in a })
            guard let firstOwn = model.marks.first(where: \.isOwn),
                  let start = model.way.way(to: firstOwn.id).first(where: { times[$0].map { $0 < found.line.timeNs } ?? false })
            else {
                shell?.requestRecordNavigation(computer: found.computerId, action: .jump(found.line.seq))
                store.openComputer(found.computerId)
                return
            }
            store.openReceipt(computer: computer.id, span: ReceiptSpan(from: start, to: firstOwn.id))
        }
        onJumpToLine(found.line.seq, found.computerId)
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

        let modeChanges = store.projection?.operations.contains { $0.computer == computer.id && $0.kind == .setMode } ?? false
        SpineMachinedButton(
            isPressed: boundaryOpen,
            minWidth: narrow ? 74 : 86,
            help: "Boundary (B)"
        ) {
            onToggleBoundary?()
        } content: {
            HStack(spacing: 6) {
                // The engine says a narrower mode before it is in force.
                if modeChanges {
                    BusySpinner(size: 13, color: palette.ink2)
                } else {
                    BoundaryGateIcon()
                        .frame(width: 13, height: 13)
                }
                Text(computer.networkMode.rawValue)
            }
        }
        .accessibilityLabel("Boundary")
        .accessibilityValue(modeChanges ? "\(computer.networkMode.rawValue), \(DesignCopy.Progress.mode)" : computer.networkMode.rawValue)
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
                disabled: !SpineLiveOffer(state: computer.state, isLive: !offline, held: held).checkpoint,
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
                disabled: !SpineLiveOffer(state: computer.state, isLive: !offline, held: held).pause,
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
        let toFiles = RavineStore.exportsToFiles(on: store.host)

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
                MachinedMenuSeparator()
                MachinedMenuRow(
                    title: "Export Markdown…", symbol: "square.and.arrow.down",
                    isDisabled: !canExport || !toFiles || fileExport.isBusy
                ) {
                    showsCopyMenu = false
                    saveExport(.markdown, span: span, history: pinnedHistory)
                }
                .help(toFiles ? "" : UserText.exportOnServer)
                MachinedMenuRow(
                    title: "Export JSONL…", symbol: "square.and.arrow.down",
                    isDisabled: !canExport || !toFiles || fileExport.isBusy
                ) {
                    showsCopyMenu = false
                    saveExport(.jsonl, span: span, history: pinnedHistory)
                }
                .help(toFiles ? "" : UserText.exportOnServer)
                MachinedMenuRow(
                    title: "Export bundle…", symbol: "square.and.arrow.down",
                    isDisabled: !canExport || !toFiles || fileExport.isBusy
                ) {
                    showsCopyMenu = false
                    saveExport(.bundle, span: span, history: pinnedHistory)
                }
                .help(toFiles ? "" : UserText.exportOnServer)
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
                Text(computer.stateWord)
                    .font(.ravine(.small, weight: .medium))
                    .foregroundStyle(palette.ink2)
            }
            .padding(.horizontal, 2)
        } else {
            // The form hangs on a view that stays while the fork is under way: it is the form that says how it ended.
            HStack(spacing: 0) {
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
                    onJumpToLine?(seq, computer.id)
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

// MARK: - Spine Model Cache & Builder

/// What the spine's model is built from, but for the lens and the lines selected, which change nothing else in it.
private struct SpineModelKey: Equatable {
    let computerId: UInt64
    let state: ComputerState
    let parentComputer: UInt64?
    let parentCheckpoint: UInt64?
    let scope: ComputerScope
    let chainIds: [UInt64]
    let chainNames: [String]
    let logVersions: [UInt64]
    let grainVersions: [UInt64]
    let checkpoints: [[CheckpointRow]]
    let verifyFailure: VerifyPin?
    let recorderBehind: Bool

    @MainActor
    init(store: RavineStore, computer: ComputerRow, scope: ComputerScope) {
        let chain = Array(ReceiptCut.ancestors(of: computer.id, store: store).reversed()) + [computer.id]
        computerId = computer.id
        state = computer.state
        parentComputer = computer.parentComputer
        parentCheckpoint = computer.parentCheckpoint
        self.scope = scope
        chainIds = chain
        chainNames = chain.map { store.computerName($0) ?? "" }
        logVersions = chain.map { store.feed($0).logVersion }
        grainVersions = chain.map { store.feed($0).grainVersion }
        checkpoints = chain.map { store.checkpointsByComputer[$0]?.value ?? [] }
        verifyFailure = store.feed(computer.id).verifyFailure
        recorderBehind = store.fleetSummary.recorderState == .behind && store.connectionState.isLive
    }
}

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
        // checkpoints yet, in steps of 10s: the spine starts there, and draws every image again
        // when its start moves.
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

            let earliestHere = [feed.grain.firstNs, feed.log.lines.first?.timeNs, cps.first?.createdAtNs].compactMap { $0 }.min()
            let startNs: Int64
            if idx == 0 {
                startNs = earliestHere ?? endNs ?? (emptyFallbackNowNs &- 60_000_000_000)
            } else {
                let candidate = prevEndNs ?? earliestHere ?? (emptyFallbackNowNs &- 60_000_000_000)
                startNs = max(segments.last?.startNs ?? candidate, candidate)
            }

            let segName = store.computerName(cid) ?? "computer #\(cid)"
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
        // The newest moment the data holds. `OpticalSpineCanvasNSView` moves the live end past it
        // to its own clock's now, each time it is handed a model and on its own refresh.
        let t1Ns = max(lastObserved, t0Ns &+ 60_000_000_000)

        let verifyFailSeq = ownFeed.verifyFailure?.seq
        let verifyFailTimeNs = verifyFailSeq.flatMap { SpineBench.timeNs(forSeq: $0, in: ownFeed.log) }
        let behind = store.fleetSummary.recorderState == .behind && store.connectionState.isLive
        let behindFromNs: Int64? = if behind {
            ownFeed.log.lines.last?.timeNs ?? max(t0Ns, t1Ns &- 120_000_000_000)
        } else {
            nil
        }

        // With its start named, the spine draws the receipt from where the engine begins it.
        let way = ReceiptWay(store: store, computer: computer.id)
        let activeSpan: ReceiptSpan? = if case .receipt(let span) = scope {
            span.from == nil
                ? way.start(of: span.to).map { ReceiptSpan(from: $0, to: span.to) } ?? span
                : span
        } else {
            nil
        }

        return OpticalSpineModel(
            computerId: computer.id,
            lineage: segments,
            marks: marks,
            way: way,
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

/// Isolated observable holder so Spine mouse hover updates ONLY the left-cap readout text without re-evaluating `CheckpointSpineView.body` or rebuilding `OpticalSpineModel`.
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
    let onJumpToLine: (@MainActor (UInt64, UInt64?) -> Void)?
    let onFilterKind: (@MainActor (ApertureParticleKind) -> Void)?

    @State private var hoveringAperture = false
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: SpineCapText.gap) {
            ZStack {
                RoundedRectangle(cornerRadius: Metrics.Radius.apertureButton, style: .continuous)
                    .fill(hoveringAperture ? palette.e3 : .clear)
                SpineApertureCapView(
                    store: store, computer: computer, scope: scope,
                    onJumpToLine: onJumpToLine.map { jump in { @MainActor in jump($0, nil) } }, onFilterKind: onFilterKind)
            }
            .frame(width: SpineCapText.markSide, height: SpineCapText.markSide)
            .onHover { hoveringAperture = $0 }
            .ravineAnimation(Motion.hover, value: hoveringAperture)

            SpineLeftCapStatusText(
                store: store, computer: computer, scope: scope,
                effectiveFrom: effectiveFrom, readoutBox: readoutBox,
                showsEndpoints: $showsEndpoints, spineModel: spineModel)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, SpineCapText.leading)
        .padding(.trailing, SpineCapText.trailing)
        .frame(maxHeight: .infinity)
    }
}

/// The state's words in the left cap, and the room they have beside the mark.
enum SpineCapText {
    static let size: CGFloat = 13
    static let font = RavineFonts.font(size: size, weight: .medium)
    static let markSide: CGFloat = 38
    static let gap: CGFloat = 9
    static let leading: CGFloat = 10
    static let trailing: CGFloat = 8

    static func room(narrow: Bool) -> CGFloat {
        let cap = narrow ? DesignTokens.Layout.spineLeftCapNarrowWidth : DesignTokens.Layout.spineLeftCapWidth
        return cap - leading - markSide - gap - trailing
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
                    Text(computer.stateWordBesideMark)
                        .font(SpineCapText.font)
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(computer.stateWord)
                        .accessibilityLabel(computer.stateWord)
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
        let groups = startGroups(on: Set(model.way.way(to: span.to)))
        let ends = Set(model.way.ends(from: effectiveFrom))
        let endCandidates = model.marks.filter { $0.isOwn && ends.contains($0.id) }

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

    private func startGroups(on way: Set<UInt64>) -> [StartGroup] {
        var out: [StartGroup] = []
        for seg in model.lineage.reversed() {
            let ms = model.marks
                .filter { $0.computerId == seg.computerId && way.contains($0.id) }
                .reversed()
            let list = Array(ms)
            if !list.isEmpty {
                out.append(StartGroup(id: seg.computerId, name: seg.name, isAncestor: !seg.isOwn, marks: list))
            }
        }
        return out
    }

    private func markDetail(_ mk: OpticalSpineMark) -> String {
        let desc = (mk.name?.isEmpty == false ? mk.name! : mk.trigger.title.lowercased())
        return "\(desc) · \(WorkbenchFormat.moment(ns: mk.createdAtNs, seconds: false))"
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

enum SpineMorePage: Equatable {
    case menu
    case ssh
    case fork(checkpoint: UInt64, history: String?)
    case importFiles(history: String?)
}

struct SpineMorePopover: View {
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
                if let sshCommand { Clipboard.copy(sshCommand) }
                onClose()
            }
            .help(sshCommand == nil ? presentation.command : "")
            MachinedMenuRow(title: "SSH details…", symbol: "doc.text") {
                page = .ssh
            }
            MachinedMenuRow(
                title: DesignCopy.Imports.open, symbol: "square.and.arrow.down",
                isDisabled: !SpineImportOffer.isOpen(for: computer, in: store)
            ) {
                page = .importFiles(history: pinnedHistory)
            }
            .help(
                !NewComputerPanel.takesCopyIn(on: store.host) ? "Only for computers on this Mac"
                    : computer.state == .running ? DesignCopy.Imports.openWhy : DesignCopy.Imports.openNotRunning)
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

    /// The check reads the whole record, not the lines held: a record numbers its lines from one.
    static func verifying(_ log: RecordLog) -> String {
        log.lastSeq.map { "Verifying \(WorkbenchFormat.number($0)) \($0 == 1 ? "line" : "lines")…" } ?? "Verifying…"
    }

    @ViewBuilder
    private var verifyRow: some View {
        let verify = store.recordVerifyByComputer[computer.id]
        let feed = store.feed(computer.id)
        let status = RecordVerifyStatus.of(
            verify, head: store.recordHeadByComputer[computer.id]?.value, pin: feed.verifyFailure)

        if verify?.isLoading == true {
            HStack(spacing: 9) {
                BusySpinner(size: 11, color: palette.ink2)
                    .frame(width: 14)
                Text(verbatim: Self.verifying(feed.log))
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 9)
            .frame(minHeight: DesignTokens.Layout.rowHeight)
        } else if case .failed(let text, let seq)? = status {
            MachinedMenuRow(title: text, symbol: "xmark", shortcut: seq != nil ? "Show" : nil, tone: .bad) {
                if let seq {
                    onShowVerifyFailure(seq)
                } else {
                    onVerify()
                }
            }
        } else if status == .notChecked {
            MachinedMenuRow(title: "Could not check the record. Try again", symbol: "exclamationmark.triangle", tone: .attention) {
                onVerify()
            }
        } else if case .intact(let text, let head)? = status {
            MachinedMenuRow(title: text, symbol: "checkmark", shortcut: head, tone: .ok) {
                onVerify()
            }
        } else {
            MachinedMenuRow(title: "Verify record", symbol: "checkmark.shield", shortcut: "V") {
                onVerify()
            }
        }
    }
}

/// What the right cap offers of a computer shown live: nothing the engine would refuse in its state.
struct SpineLiveOffer {
    let checkpoint: Bool
    let pause: Bool

    init(state: ComputerState, isLive: Bool, held: Bool) {
        let free = isLive && !held
        checkpoint = free && state.canCheckpoint
        pause = free && state == .running
    }
}

/// When files of this Mac can be imported into a computer, for the More menu and the import panel:
/// never into one of a server, whose engine would read the path on its own disk.
enum SpineImportOffer {
    @MainActor
    static func isOpen(for computer: ComputerRow, in store: RavineStore) -> Bool {
        NewComputerPanel.takesCopyIn(on: store.host) && store.connectionState.isLive && computer.state == .running
            && !store.computerIsHeld(computer.id)
    }
}

/// What the More menu and SSH details popover show for a computer's SSH access.
struct SpineSshPresentation: Equatable {
    let alias: String
    let user: String
    let configText: String
    let command: String
    let copyCommand: String?
    /// Why the command is a longer one than `ssh <name>`.
    var note: String?

    @MainActor
    static func resolve(
        store: RavineStore,
        computer: ComputerRow,
        fleet: FleetStore?,
        host: HostID
    ) -> SpineSshPresentation {
        let read = store.sshInfoByComputer[computer.id]
        let info = read?.value
        // Said where a command would stand while the engine has not answered: never one made of the name.
        let noCommand = !SshInfo.validAlias(info?.sshAlias ?? computer.name) ? FleetSshDetails.nameRefused
            : read?.unsupportedReason ?? read?.error.map(store.readText) ?? "reading…"
        if let fleet {
            let ref = FleetComputerRef(host: host, computer: computer.id)
            let details = fleet.sshDetails(ref, computerName: computer.name, sshInfo: info)
            return SpineSshPresentation(
                alias: details.alias,
                user: details.user,
                configText: details.configText,
                command: details.command ?? noCommand,
                copyCommand: details.command, note: details.nameTaken)
        }
        // Fallback when shown outside a FleetStore (e.g. standalone previews): still never
        // display or copy a command string generated by a remote engine.
        let bareAlias = info?.sshAlias ?? computer.name
        let qualified = host.qualifiedName(bareAlias)
        let user = info?.user ?? "agent"
        guard SshInfo.validAlias(bareAlias) else {
            return SpineSshPresentation(
                alias: qualified, user: user, configText: "not installed",
                command: FleetSshDetails.nameRefused, copyCommand: nil)
        }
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
        return SpineSshPresentation(
            alias: qualified, user: user, configText: configText, command: info?.sshCommand ?? noCommand,
            copyCommand: info?.sshCommand)
    }
}

private struct SpineSshDetailsPopover: View {
    let store: RavineStore
    let computer: ComputerRow

    @Environment(\.palette) private var palette
    @Environment(\.fleet) private var fleet
    @Environment(\.fleetHost) private var fleetHost

    var body: some View {
        let p = SpineSshPresentation.resolve(
            store: store, computer: computer, fleet: fleet, host: fleetHost.host)

        VStack(alignment: .leading, spacing: 10) {
            WorkbenchSectionTitle(title: "SSH · \(computer.name)")
            WorkbenchKeyValueGrid(items: [
                .init(key: "alias", value: p.alias),
                .init(key: "user", value: p.user),
                .init(key: "config", value: p.configText),
                .init(key: "command", value: p.command),
            ])
            if let note = p.note {
                Text(verbatim: note)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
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
}

/// What the network of a fork starts with, given the mode of the computer it is made from. The
/// engine copies nothing of that computer's network: a fork of a closed computer is closed, and any
/// other is limited, never open. Worded from `design/copy.json` (`DesignCopy.Fork`).
func forkStartingNetworkNote(for mode: NetworkMode) -> String {
    switch mode {
    case .open, .limited: DesignCopy.Fork.limited
    case .closed: DesignCopy.Fork.closed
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
            WorkbenchSectionTitle(title: "Fork \(computer.name) from #\(checkpoint)")

            HStack(spacing: 6) {
                RavineTextField(
                    placeholder: "New computer name",
                    text: $name,
                    height: 26,
                    fontSize: DesignTokens.FontSize.small,
                    externalFocus: $fieldFocused,
                    onSubmit: submitFork
                )
                .disabled(busy)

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

            Text(forkStartingNetworkNote(for: computer.networkMode))
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
                .fixedSize(horizontal: false, vertical: true)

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

/// Busy status shown in the right cap of the optical spine.
private struct SpineBusyStatusView: View {
    let store: RavineStore
    let computer: ComputerRow

    @Environment(\.palette) private var palette

    private var title: String {
        if computer.state == .settingUp, computer.parentComputer == nil, let live = store.baseImageStatus?.compactSubtitle {
            return live
        }
        return computer.stateWord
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
    /// Exact workbench state wording (`DesignCopy.StateWord.*`). `cause` is why it is paused, when
    /// nobody asked for it.
    func workbenchWord(_ cause: PauseCause?) -> String {
        switch self {
        case .running: DesignCopy.StateWord.running
        case .paused: DesignCopy.StateWord.paused(cause)
        case .stopped: DesignCopy.StateWord.stopped
        case .settingUp: DesignCopy.StateWord.settingUp
        case .starting: DesignCopy.StateWord.starting
        case .restoring: DesignCopy.StateWord.restoring
        case .stopping: DesignCopy.StateWord.stopping
        case .dropping: DesignCopy.StateWord.dropping
        case .pausing: DesignCopy.Progress.pause + "…"
        case .resuming: DesignCopy.Progress.resume + "…"
        case .notObserved: DesignCopy.StateWord.notObserved
        }
    }
}

// MARK: - Aperture Cap Isolation

/// The left cap's aperture, isolated from hover readout updates and memoizing its Receipt model synchronously so switching to Receipt never flashes an empty frame and 120Hz hover never recomputes `ReceiptCut.of` or `ReceiptApertureSlots`.
private struct SpineApertureCapView: View {
    let store: RavineStore
    let computer: ComputerRow
    let scope: ComputerScope
    let onJumpToLine: (@MainActor (UInt64) -> Void)?
    let onFilterKind: (@MainActor (ApertureParticleKind) -> Void)?

    @State private var receiptCache = LastValueCache<ReceiptApertureKey, ApertureModel>()

    private struct ReceiptApertureKey: Equatable {
        let computerId: UInt64
        let computerName: String
        let state: ComputerState
        let networkMode: NetworkMode
        let span: ReceiptSpan
        let epoch: UInt64
        let versions: [UInt64]
        let checkpoints: [[CheckpointRow]]
        let receipt: ReceiptDetail?
        let isRead: Bool
    }

    private struct ClockKey: Equatable {
        let computer: UInt64
        let nextChangeNs: Int64?
    }

    var body: some View {
        let feed = store.feed(computer.id)
        let key = receiptKey()
        let model = currentModel(receiptKey: key)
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
        let checkpoints = chain.map { store.checkpointsByComputer[$0]?.value ?? [] }
        let receipt = store.receiptDetailCache[WorkspaceScoping.receiptKey(computer: computer.id, span: span)]?.value
        return ReceiptApertureKey(
            computerId: computer.id, computerName: computer.name, state: computer.state,
            networkMode: computer.networkMode, span: span, epoch: store.epoch,
            versions: versions, checkpoints: checkpoints, receipt: receipt,
            isRead: store.recordsByComputer[computer.id]?.value != nil)
    }

    private func currentModel(receiptKey: ReceiptApertureKey?) -> ApertureModel {
        switch scope {
        case .live:
            return SpineAperture.model(store: store, computer: computer, scope: scope)
        case .receipt:
            guard let receiptKey else {
                return SpineAperture.model(store: store, computer: computer, scope: scope)
            }
            return receiptCache.value(for: receiptKey) {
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
            return ApertureModel(
                computer: computer, profile: store.feed(computer.id).aperture,
                waiting: store.waitingByComputer[computer.id, default: 0], connected: store.connectionState.isConnected)
        case .receipt(let span):
            let shown = WorkspaceScoping.span(store: store, computer: computer.id, scope: scope)
            let slots: ReceiptApertureSlots
            if case .cut(let cut) = ReceiptCut.of(span: span, computer: computer.id, store: store) {
                slots = ReceiptApertureSlots.compute(
                    segments: cut.segments, computerId: computer.id, toCheckpoint: span.to,
                    log: { store.recordsByComputer[$0]?.value })
            } else {
                // Not cut by line, the receipt is the lines the lenses take by their time.
                let log = RecordLog(entries: shown.receiptLines.map(RecordEntry.line) + shown.unreadable.map { .unreadable($0.line) })
                slots = ReceiptApertureSlots.compute(
                    segments: [(ReceiptCut.Segment(computer: computer.id, afterSeq: nil, throughSeq: .max), log)],
                    computerId: computer.id, toCheckpoint: span.to)
            }
            return ApertureModel(computer: computer, receipt: slots, spanText: span.spanText + wholenessText(of: shown))
        }
    }
}

extension SpineAperture {
    /// ` · partial` or ` · gap` after the ends of a receipt whose counts may be short: a count of none is
    /// then no word that nothing happened.
    static func wholenessText(of span: WorkspaceSpan) -> String {
        guard span.isRead, span.window.isResolved else { return " · \(SpanWholenessBadge.partial.text)" }
        return SpanWholenessBadge.of(SpanWholeness(span)).map { " · \($0.text)" } ?? ""
    }
}

/// Where a line of the record falls on the spine: its moment, and the stratum it is drawn in.
enum SpineBench {
    /// Finds the timestamp of `seq` in `log` via binary search, anchoring to the nearest readable neighbor when `seq` itself is unreadable or evicted.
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

    /// The oldest of `lines` when they are what is left of a longer record and `timeNs` is before them all:
    /// the spine draws what every line read counted, and a click there is on lines that were let go.
    nonisolated static func oldestHeld(after timeNs: Int64, in lines: [RecordLine], isCut: Bool) -> RecordLine? {
        guard isCut, let first = lines.first, timeNs < first.timeNs else { return nil }
        return first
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
