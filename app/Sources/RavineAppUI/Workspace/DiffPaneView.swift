import RavineAppCore
import RavineClient
import SwiftUI

/// The files that changed between two checkpoints: the engine's diff, and beside it the
/// `file_change` facts the record and the receipt hold for the same span. When the engine cannot
/// diff yet, it says so, and only the recorded facts are shown: no change is ever made up. A gap
/// of the record in the span shows as a row at the top of the list, so the record's lines about
/// files are never read as whole.
struct DiffPaneView: View {
    let store: RavineStore
    let computerId: UInt64
    let scope: ComputerScope
    var focusFilterTrigger: UUID? = nil
    var externalFilter: String? = nil
    var showsInspector: Bool = true
    var selectedPathRequest: String? = nil
    var stepEvent: LensStepEvent? = nil
    var onCountChange: (@MainActor (Int) -> Void)? = nil
    var onSelectionSpanChange: (@MainActor (SelectedRecordTimeSpan?) -> Void)? = nil
    var onOpenInspector: (@MainActor () -> Void)? = nil
    var onCloseInspector: (@MainActor () -> Void)? = nil
    var onJumpToLine: (@MainActor (UInt64) -> Void)? = nil
    var onClearFilter: (@MainActor () -> Void)? = nil

    enum Selection: Equatable {
        case path(String)
        case gap(String)
    }

    /// The ends picked in Live. An end not picked follows the checkpoints: `to` the newest,
    /// `from` the one before `to`.
    @State private var livePick = LiveDiffPick()
    @State private var selection: Selection?
    @State private var query = ""
    @Environment(\.palette) private var palette
    @Environment(\.workspaceSuppressesInspector) private var suppressesInspector

    private var usesExternalControls: Bool { externalFilter != nil }
    private var effectiveQuery: String { externalFilter ?? query }

    var body: some View {
        let checkpoints = WorkspaceScoping.sortedCheckpoints(store: store, computer: computerId)
        let order = liveOrder(checkpoints)
        let pair = comparedPair(order)
        let key = pair.map { DiffKey(computer: computerId, from: $0.from, to: $0.to) }
        let facts = recordedFacts(pair: pair)
        let state = key.flatMap { store.diffCache[$0] }
        let rows = state?.value ?? []
        let shownRows = DiffRowText.filter(rows, query: effectiveQuery)
        let resolvedSelection = resolveSelection(rows: shownRows, gaps: facts.gaps)
        let selectedRow: DiffRow? = if case .path(let p)? = resolvedSelection {
            shownRows.first { $0.path == p }
        } else { nil }
        let selectedGap: DiffGapItem? = if case .gap(let id)? = resolvedSelection {
            facts.gaps.first { $0.id == id }
        } else { nil }
        let selectionSpan = computeSelectionSpan(selectedRow: selectedRow, selectedGap: selectedGap, facts: facts)

        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if usesExternalControls {
                    workbenchHeader(checkpoints: checkpoints)
                } else {
                    DiffHeader(
                        scope: scope, order: order, rows: fromRows(order, checkpoints: checkpoints), pair: pair,
                        diffRows: key.flatMap { store.diffCache[$0]?.value }, livePick: $livePick, query: $query,
                        focusFilterTrigger: focusFilterTrigger)
                }
                Hairline()
                content(
                    key: key, pair: pair, state: state, shownRows: shownRows, facts: facts,
                    resolvedSelection: resolvedSelection)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.top, usesExternalControls ? Metrics.lensbarHeight : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            SlidingSidePanel(
                isOpen: showsInspector && !suppressesInspector,
                width: Metrics.inspectorWidth,
                background: palette.e1,
                animation: Motion.select
            ) {
                DiffInspector(
                    store: store,
                    computerId: computerId,
                    row: selectedRow,
                    gap: selectedGap,
                    lines: facts.lines,
                    span: facts.span,
                    onClose: {
                        if let onCloseInspector {
                            onCloseInspector()
                        } else {
                            selection = nil
                        }
                    },
                    onJumpToLine: onJumpToLine)
            }
        }
        .background(palette.e1)
        .task(id: WorkspaceReload(id: key, store: store)) {
            guard let key, store.connectionState.isLive else { return }
            await store.loadDiff(key)
        }
        .onChange(of: key) { selection = nil }
        .onChange(of: order) { _, order in livePick = livePick.reconciled(with: order) }
        .onChange(of: rows.count, initial: true) { _, count in
            onCountChange?(count)
        }
        .onChange(of: selectedPathRequest, initial: true) { _, requested in
            if let requested { selection = .path(requested) }
        }
        .onChange(of: stepEvent) { _, event in
            guard let event else { return }
            let items: [Selection] = facts.gaps.map { .gap($0.id) } + shownRows.map { .path($0.path) }
            guard !items.isEmpty else { return }
            switch event.action {
            case .newest:
                selection = items.first
            case .step(let delta):
                let cur = resolvedSelection.flatMap { items.firstIndex(of: $0) } ?? 0
                let next = min(max(cur + delta, 0), items.count - 1)
                selection = items[next]
            }
        }
        .onChange(of: selectionSpan, initial: true) { _, span in
            onSelectionSpanChange?(span)
        }
    }

    private func workbenchHeader(checkpoints: [CheckpointRow]) -> some View {
        HStack(spacing: 10) {
            switch scope {
            case .receipt(let span):
                HStack(spacing: 4) {
                    Text("Disk at")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                    Text(verbatim: span.from.map { "#\($0)" } ?? "start")
                        .font(.ravineMono(.small, weight: .medium))
                        .foregroundStyle(palette.ink2)
                    Text("→")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                    Text(verbatim: "#\(span.to)")
                        .font(.ravineMono(.small, weight: .medium))
                        .foregroundStyle(palette.ink2)
                }
            case .live:
                let last = checkpoints.last?.id
                HStack(spacing: 4) {
                    Text("Disk now · since")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                    Text(verbatim: last.map { "#\($0)" } ?? "set-up")
                        .font(.ravineMono(.small, weight: .medium))
                        .foregroundStyle(palette.ink2)
                }
            }
            Spacer(minLength: 8)
            Text("Δ size")
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink3)
        }
        .padding(.leading, 14)
        .padding(.trailing, 24)
        .frame(height: Metrics.lensHeaderHeight)
        .background(palette.e1)
    }

    private func resolveSelection(rows: [DiffRow], gaps: [DiffGapItem]) -> Selection? {
        if let selection {
            switch selection {
            case .path(let p) where rows.contains(where: { $0.path == p }):
                return selection
            case .gap(let id) where gaps.contains(where: { $0.id == id }):
                return selection
            default:
                break
            }
        }
        if let firstGap = gaps.first { return .gap(firstGap.id) }
        if let firstRow = rows.first { return .path(firstRow.path) }
        return nil
    }

    private func computeSelectionSpan(
        selectedRow: DiffRow?, selectedGap: DiffGapItem?, facts: RecordedFacts
    ) -> SelectedRecordTimeSpan? {
        if let selectedGap, let seq = selectedGap.seq,
           let line = facts.span?.receiptLines.first(where: { $0.seq == seq }) {
            let cid: UInt64 = if case .computer(let c) = line.computer { c } else { computerId }
            return SelectedRecordTimeSpan(computerId: cid, startNs: line.timeNs, endNs: line.timeNs)
        }
        if let selectedRow,
           let first = facts.lines.first(where: { $0.line.fields["path"]?.stringValue == selectedRow.path }) {
            let cid: UInt64 = if case .computer(let c) = first.line.computer { c } else { computerId }
            return SelectedRecordTimeSpan(computerId: cid, startNs: first.line.timeNs, endNs: first.line.timeNs)
        }
        return nil
    }

    // MARK: Which checkpoints

    /// The checkpoints Live can compare, oldest first: the one this computer was forked from,
    /// then its own.
    private func liveOrder(_ checkpoints: [CheckpointRow]) -> LiveDiffPair.Order {
        LiveDiffPair.Order(
            base: store.projection?.computer(computerId)?.parentCheckpoint, checkpoints: checkpoints.map(\.id))
    }

    /// The rows the From picker lists: the checkpoint this computer was forked from, when it is
    /// read, then the computer's own.
    private func fromRows(_ order: LiveDiffPair.Order, checkpoints: [CheckpointRow]) -> [CheckpointRow] {
        guard let base = order.base, let row = WorkspaceScoping.checkpoint(base, store: store) else { return checkpoints }
        return [row] + checkpoints
    }

    /// The two checkpoints compared: the receipt's, or in Live the two picked, by default the
    /// last checkpoint and the one before it.
    private func comparedPair(_ order: LiveDiffPair.Order) -> (from: UInt64, to: UInt64)? {
        switch scope {
        case .receipt(let span):
            guard let from = span.from ?? WorkspaceScoping.previousCheckpoint(before: span.to, store: store, computer: computerId) else { return nil }
            return (from, span.to)
        case .live:
            guard let pair = livePick.resolved(in: order) else { return nil }
            return (pair.from, pair.to)
        }
    }

    // MARK: Recorded facts

    private struct RecordedFacts {
        var span: WorkspaceSpan?
        var lines: [PresentedRecordLine] = []
        var receipt: [PresentedFact] = []
        /// The gaps of the span, newest first: the record's gap lines, then the receipt's.
        var gaps: [DiffGapItem] = []
        /// The receipt read holds more facts than the engine sent: how many more.
        var receiptLeftOut: Int?
        var isEmpty: Bool { lines.isEmpty && receipt.isEmpty }
    }

    /// The `file_change` facts and the gaps of the span compared: the receipt's span, or in Live
    /// the span between the two checkpoints picked.
    private func recordedFacts(pair: (from: UInt64, to: UInt64)?) -> RecordedFacts {
        var facts = RecordedFacts()
        let factScope: ComputerScope
        var receiptGaps: [PresentedFact] = []
        switch scope {
        case .receipt(let span):
            factScope = scope
            let key = WorkspaceScoping.receiptKey(computer: computerId, span: span)
            if let presentation = store.receiptPresentation(key) {
                let all = WorkspaceReceiptFacts(presentation)
                facts.receipt = all.items.filter { $0.factKind == .fileChange }
                receiptGaps = all.items.filter { $0.kind == .gap }
                facts.receiptLeftOut = all.leftOut
            }
        case .live:
            guard let pair else { return facts }
            factScope = .receipt(ReceiptSpan(from: pair.from, to: pair.to))
        }
        let span = WorkspaceScoping.span(store: store, computer: computerId, scope: factScope, receiptShown: !scope.isLive)
        let pin = store.feed(computerId).verifyFailure
        facts.span = span
        facts.lines = span.receiptLines.filter { $0.kind == .fileChange }.map(PresentedRecordLine.init)
        facts.gaps = DiffGapItem.of(lines: span.receiptLines, receiptGaps: receiptGaps, computer: computerId, pin: pin)
        return facts
    }

    // MARK: Content

    @ViewBuilder
    private func content(
        key: DiffKey?,
        pair: (from: UInt64, to: UInt64)?,
        state: LoadState<[DiffRow]>?,
        shownRows: [DiffRow],
        facts: RecordedFacts,
        resolvedSelection: Selection?
    ) -> some View {
        if let key, let pair {
            if let rows = state?.value {
                if rows.isEmpty && facts.gaps.isEmpty {
                    VStack(spacing: 8) {
                        Text("No changes on disk")
                            .font(.ravine(.body, weight: .medium))
                            .foregroundStyle(palette.ink2)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    DiffFileList(
                        rows: shownRows,
                        gaps: facts.gaps,
                        selection: resolvedSelection,
                        query: effectiveQuery,
                        onSelect: { selection = $0 },
                        onDoubleClick: { next in
                            selection = next
                            onOpenInspector?()
                        },
                        onClearFilter: {
                            query = ""
                            onClearFilter?()
                        })
                }
            } else if state?.unsupportedReason != nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        DiffGapRows(gaps: facts.gaps, selection: resolvedSelection) { selection = .gap($0) }
                        DiffUnavailableCard(pair: pair, reason: state?.unsupportedReason)
                            .padding(.horizontal, WorkspaceMetrics.gutter)
                        factsList(facts)
                    }
                    .padding(.vertical, WorkspaceMetrics.gutter)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .workspaceHardScrollTop()
            } else if let error = state?.error {
                VStack(spacing: 8) {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                        .fixedSize()
                    ActionButton(title: "Try again", role: .secondary, size: .compact) {
                        Task { await store.loadDiff(key) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
                    .fixedSize()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                WorkspaceLoadingLine(text: "Reading the diff of #\(pair.from) → #\(pair.to)")
                    .fixedSize()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                noPairNotice()
                    .fixedSize()
                    .padding(WorkspaceMetrics.gutter)
                if facts.span != nil { factsList(facts) }
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private func noPairNotice() -> some View {
        let state = store.checkpointsByComputer[computerId]
        if state?.value == nil, let reason = state?.unsupportedReason {
            WorkspaceNotice(symbol: "info.circle", text: reason)
        } else if state?.value == nil, let error = state?.error {
            VStack(alignment: .leading, spacing: 8) {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                ActionButton(title: "Try again", role: .secondary, size: .compact) {
                    Task { await store.loadCheckpoints(computer: computerId) }
                }
            }
        } else if state?.value == nil, !store.connectionState.isLive {
            WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
        } else if state?.value == nil {
            WorkspaceLoadingLine(text: "Reading the checkpoints of this computer")
        } else if case .receipt(let span) = scope {
            WorkspaceNotice(symbol: "info.circle", text: "#\(span.to) is the first checkpoint of this computer, so there is none before it to compare.")
        } else {
            WorkspaceNotice(symbol: "info.circle", text: "Save two checkpoints to compare their files.")
        }
    }

    /// The recorded file changes of the span, newest first, said plainly: read, reading, failed,
    /// cut, with a gap, or none.
    @ViewBuilder
    private func factsList(_ facts: RecordedFacts) -> some View {
        let pin = store.feed(computerId).verifyFailure
        VStack(alignment: .leading, spacing: 4) {
            if let span = facts.span {
                WorkspaceSpanNotices(span: span, failure: pin, computerId: computerId)
                if WorkspaceRecordState.blocks(span) {
                    WorkspaceRecordState(store: store, computerId: computerId, span: span)
                        .padding(.horizontal, WorkspaceMetrics.gutter)
                } else if facts.isEmpty, !SpanWholeness(span).mayLackLines, facts.receiptLeftOut == nil {
                    WorkspaceNotice(symbol: "doc", text: "The record holds no file change for this span.")
                        .padding(.horizontal, WorkspaceMetrics.gutter)
                }
            }
            if !facts.receipt.isEmpty {
                SectionHeader("File changes in the receipt")
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .padding(.top, 4)
                ForEach(Array(facts.receipt.enumerated()), id: \.offset) { _, fact in
                    DiffFactRow(kind: fact.kind, alert: false, text: fact.text, trailing: nil)
                }
            }
            if let leftOut = facts.receiptLeftOut {
                WorkspaceNotice(
                    symbol: "square.and.arrow.up",
                    text: leftOut == 1
                        ? "The receipt holds 1 more fact than shown here. Export it to read all."
                        : "The receipt holds \(leftOut) more facts than shown here. Export it to read all.")
                    .padding(.horizontal, WorkspaceMetrics.gutter)
            }
            if !facts.lines.isEmpty {
                SectionHeader("File changes in the record")
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .padding(.top, 8)
                ForEach(facts.lines.reversed()) { row in
                    DiffFactRow(
                        kind: row.kind, alert: row.kind != .opinion && WorkspaceRecordText.isAlert(row.line),
                        text: WorkspaceRecordText.summary(row.line), trailing: WorkspaceFormat.clock(row.line.time),
                        tampered: LensVerifyMark.isTampered(row.line, computer: computerId, pin: pin))
                }
            }
        }
    }
}

// MARK: - Shared by the lenses

/// The inspector beside a lens list, and the narrowest lens that still has room for it: below
/// that, as when the right dock is open in a small window, the list takes the whole width.
enum LensLayout {
    static let inspectorWidth: CGFloat = Metrics.inspectorWidth
    static let inspectorMinLensWidth: CGFloat = 720

    static func showsInspector(width: CGFloat) -> Bool { width >= inspectorMinLensWidth }
}

/// A line of the computer shown at or after the line its failed verification names: from that
/// line on, nothing in its record can be relied on, and its rail is drawn in carmine.
enum LensVerifyMark {
    static func isTampered(_ line: RecordLine, computer: UInt64, pin: VerifyPin?) -> Bool {
        guard let seq = pin?.seq, case .computer(let id) = line.computer, id == computer else { return false }
        return line.seq >= seq
    }
}

// MARK: - What a DiffRow says

/// The text of a `DiffRow`, from its own fields only: its kind as a letter and its size. The
/// engine's diff holds no line counts and no contents, so none are shown.
enum DiffRowText {
    static func letter(_ kind: DiffKind) -> String {
        switch kind {
        case .added: "A"
        case .removed: "D"
        case .changed: "M"
        }
    }

    /// `+1.2 KB` for a file added, `−420 B` for one removed, the change in size for one changed,
    /// and `–` when the size it needs is not known.
    static func size(_ row: DiffRow) -> String {
        switch row.kind {
        case .added:
            return row.sizeAfter.map { "+" + ByteText.of($0) } ?? "–"
        case .removed:
            return row.sizeBefore.map { "−" + ByteText.of($0) } ?? "–"
        case .changed:
            guard let before = row.sizeBefore, let after = row.sizeAfter else { return "–" }
            return ByteText.delta(from: before, to: after)
        }
    }

    /// The rows whose path holds `query`, in any case.
    static func filter(_ rows: [DiffRow], query: String) -> [DiffRow] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return rows }
        return rows.filter { $0.path.localizedCaseInsensitiveContains(q) }
    }
}

/// A gap of the span, as a row of the file list: changes on the disk while Ravine missed lines
/// may have no line in the record.
struct DiffGapItem: Identifiable, Equatable {
    let id: String
    let text: String
    let time: String?
    let seq: UInt64?
    var count: UInt64? = nil
    var source: String? = nil
    var why: String? = nil
    var tampered = false

    /// The record's gap lines, newest first, then the gaps the receipt names.
    @MainActor
    static func of(lines: [RecordLine], receiptGaps: [PresentedFact], computer: UInt64, pin: VerifyPin?) -> [DiffGapItem] {
        let recorded = lines.filter { EpistemicClassifier.isGapKind($0.kind) }.reversed().map { line in
            DiffGapItem(
                id: "line:\(line.computer):\(line.seq)",
                text: WorkspaceRecordText.summary(line),
                time: WorkbenchFormat.clock(ns: line.timeNs),
                seq: line.seq,
                count: line.fields["count"]?.uint64Value,
                source: line.fields["source"]?.stringValue,
                why: line.fields["why"]?.stringValue,
                tampered: LensVerifyMark.isTampered(line, computer: computer, pin: pin))
        }
        let named = receiptGaps.enumerated().map { index, fact in
            DiffGapItem(id: "receipt:\(index)", text: fact.text, time: nil, seq: nil)
        }
        return Array(recorded) + named
    }
}

// MARK: - Standalone Header

private struct DiffHeader: View {
    let scope: ComputerScope
    let order: LiveDiffPair.Order
    /// The checkpoints the pickers list, oldest first, with the one forked from ahead of them.
    let rows: [CheckpointRow]
    let pair: (from: UInt64, to: UInt64)?
    let diffRows: [DiffRow]?
    @Binding var livePick: LiveDiffPick
    @Binding var query: String
    var focusFilterTrigger: UUID? = nil

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            switch scope {
            case .receipt:
                Text("Diff")
                    .font(.ravine(.small, weight: .semibold))
                    .foregroundStyle(palette.ink2)
                if let pair {
                    Text(verbatim: "#\(pair.from) → #\(pair.to)")
                        .font(.ravineMono(.small, weight: .semibold))
                        .foregroundStyle(palette.ink)
                }
            case .live:
                let shown = livePick.resolved(in: order)
                picker(
                    title: "From", value: shown?.from,
                    choices: rows.filter { (shown?.fromChoices(in: order) ?? []).contains($0.id) }
                ) { from in
                    livePick = livePick.picking(from: from, in: order)
                }
                Image(systemName: "arrow.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)
                picker(
                    title: "To", value: shown?.to,
                    choices: shown == nil ? [] : rows.filter { LiveDiffPick.toChoices(in: order).contains($0.id) }
                ) { to in
                    livePick = livePick.picking(to: to, in: order)
                }
            }
            if let diffRows, !diffRows.isEmpty {
                WorkspaceFilterField(placeholder: "Filter paths", text: $query, monospaced: true, focusTrigger: focusFilterTrigger)
                    .frame(maxWidth: 220)
            }
            Spacer(minLength: 8)
            if let diffRows, !diffRows.isEmpty {
                DiffCounts(rows: diffRows)
            }
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.subBarHeight)
    }

    /// One end of the Live pair: only the checkpoints that end can take are listed, newest first.
    private func picker(
        title: String, value: UInt64?, choices: [CheckpointRow], pick: @escaping (UInt64) -> Void
    ) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
            MachinedMenuPicker(
                selection: Binding(get: { value }, set: { if let id = $0 { pick(id) } }),
                items: choices.reversed().map { row in
                    .init(value: row.id, title: Self.title(row), detail: WorkspaceFormat.day(ns: row.createdAtNs))
                },
                placeholder: value.map { "#\($0)" } ?? "–", compact: true, maxWidth: 180,
                accessibilityTitle: "\(title) checkpoint")
                .disabled(choices.isEmpty)
        }
    }

    private static func title(_ row: CheckpointRow) -> String {
        if let name = row.label, !name.isEmpty { return "#\(row.id) · \(name)" }
        return "#\(row.id)"
    }
}

private struct DiffCounts: View {
    let rows: [DiffRow]

    @Environment(\.palette) private var palette

    var body: some View {
        let added = rows.filter { $0.kind == .added }.count
        let removed = rows.filter { $0.kind == .removed }.count
        let changed = rows.filter { $0.kind == .changed }.count
        HStack(spacing: 8) {
            if added > 0 { Text(verbatim: "\(added) added").foregroundStyle(palette.emeraldText) }
            if removed > 0 { Text(verbatim: "\(removed) removed").foregroundStyle(palette.crimsonText) }
            if changed > 0 { Text(verbatim: "\(changed) changed").foregroundStyle(palette.ink2) }
        }
        .font(.ravine(.small, weight: .medium))
        .monospacedDigit()
    }
}

// MARK: - File list

private struct DiffFileList: View {
    let rows: [DiffRow]
    let gaps: [DiffGapItem]
    let selection: DiffPaneView.Selection?
    let query: String
    let onSelect: (DiffPaneView.Selection) -> Void
    let onDoubleClick: (DiffPaneView.Selection) -> Void
    let onClearFilter: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        if rows.isEmpty && gaps.isEmpty {
            VStack(spacing: 8) {
                Text("No changes on disk")
                    .font(.ravine(.body, weight: .medium))
                    .foregroundStyle(palette.ink2)
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ActionButton(title: "Clear filter", role: .secondary, size: .compact, action: onClearFilter)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    DiffGapRows(gaps: gaps, selection: selection) { id in
                        onSelect(.gap(id))
                    } onDoubleClick: { id in
                        onDoubleClick(.gap(id))
                    }
                    ForEach(rows, id: \.path) { row in
                        let selected = selection == .path(row.path)
                        DiffFileRow(row: row, isSelected: selected) {
                            onSelect(.path(row.path))
                        } onDoubleClick: {
                            onDoubleClick(.path(row.path))
                        }
                    }
                    if rows.isEmpty, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        VStack(spacing: 8) {
                            Text(verbatim: "No changes on disk")
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink3)
                            ActionButton(title: "Clear filter", role: .secondary, size: .compact, action: onClearFilter)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    }
                }
            }
            .workspaceHardScrollTop()
        }
    }
}

/// The gaps of the span, each a selectable 28pt row ahead of the files: disk changes while
/// Ravine missed lines may have no line in the record.
private struct DiffGapRows: View {
    let gaps: [DiffGapItem]
    let selection: DiffPaneView.Selection?
    let onSelect: (String) -> Void
    var onDoubleClick: ((String) -> Void)? = nil

    var body: some View {
        ForEach(gaps) { gap in
            DiffGapRowView(
                gap: gap,
                isSelected: selection == .gap(gap.id),
                onSelect: { onSelect(gap.id) },
                onDoubleClick: { onDoubleClick?(gap.id) })
        }
    }
}

private struct DiffGapRowView: View {
    let gap: DiffGapItem
    let isSelected: Bool
    let onSelect: () -> Void
    let onDoubleClick: () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 12)
            Text(verbatim: "?")
                .font(.ravineMono(.small, weight: .semibold))
                .foregroundStyle(palette.amber)
                .frame(width: 14, alignment: .leading)
                .padding(.trailing, 12)
                .help("Disk changes may be missing")
                .accessibilityHidden(true)
            HStack(spacing: 8) {
                WorkbenchInlineTag(text: DesignCopy.EpistemicBadge.gap, style: .gap)
                Text(gapSummary)
                    .font(RavineFonts.font(size: 12.5))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let time = gap.time {
                    Text(verbatim: "· \(time)")
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Text("—")
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink3)
                .padding(.leading, 14)
        }
        .padding(.trailing, 14)
        .frame(height: DesignTokens.Layout.rowHeight)
        .background(isSelected ? palette.e3 : (hovering ? palette.e2 : .clear))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onDoubleClick() }
        .onTapGesture(count: 1) { onSelect() }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Record gap: disk changes may be missing. \(gap.text)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var gapSummary: String {
        if let count = gap.count {
            return "\(WorkbenchFormat.number(count)) disk lines missing"
        }
        return gap.text
    }
}

private struct DiffFileRow: View {
    let row: DiffRow
    let isSelected: Bool
    let onSelect: () -> Void
    let onDoubleClick: () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 12)
            DiffKindLetter(kind: row.kind)
                .padding(.trailing, 12)
            Text(row.path)
                .font(RavineFonts.monoFont(size: 12))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.path)
            Spacer(minLength: 8)
            Text(DiffRowText.size(row))
                .font(RavineFonts.monoFont(size: 12))
                .foregroundStyle(palette.ink)
                .padding(.leading, 14)
                .fixedSize()
        }
        .padding(.trailing, 14)
        .frame(height: DesignTokens.Layout.rowHeight)
        .background(isSelected ? palette.e3 : (hovering ? palette.e2 : .clear))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onDoubleClick() }
        .onTapGesture(count: 1) { onSelect() }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.kind.workspaceTitle): \(row.path), \(DiffRowText.size(row))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// `A`, `M` or `D` matching `.dl.A / .dl.M / .dl.D` (`emerald` / `ink2` / `carmine`).
private struct DiffKindLetter: View {
    let kind: DiffKind

    @Environment(\.palette) private var palette

    var body: some View {
        Text(DiffRowText.letter(kind))
            .font(RavineFonts.monoFont(size: 12, weight: .semibold))
            .foregroundStyle(foreground)
            .frame(width: 14, alignment: .leading)
            .help(kind.workspaceTitle)
            .accessibilityHidden(true)
    }

    private var foreground: Color {
        switch kind {
        case .added: palette.emerald
        case .removed: palette.carmine
        case .changed: palette.ink2
        }
    }
}

extension DiffKind {
    var workspaceTitle: String {
        switch self {
        case .added: "Added"
        case .removed: "Removed"
        case .changed: "Changed"
        }
    }
}

// MARK: - Sliding 340pt Inspector

private struct DiffInspector: View {
    let store: RavineStore
    let computerId: UInt64
    let row: DiffRow?
    let gap: DiffGapItem?
    let lines: [PresentedRecordLine]
    let span: WorkspaceSpan?
    let onClose: @MainActor () -> Void
    var onJumpToLine: (@MainActor (UInt64) -> Void)?

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            header
                .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let gap {
                        gapBody(gap)
                    } else if let row {
                        fileBody(row)
                    } else {
                        Text("Nothing selected")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink3)
                    }
                }
                .padding(.top, 12)
                .padding(.horizontal, 14)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .workspaceHardScrollTop()
        }
        .background(palette.e1, ignoresSafeAreaEdges: [])
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let gap {
                WorkbenchInlineTag(text: DesignCopy.EpistemicBadge.gap, style: .gap)
                if let seq = gap.seq {
                    Text(WorkbenchFormat.number(seq))
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink3)
                }
            } else if let row {
                DiffKindLetter(kind: row.kind)
                Text(row.path.split(separator: "/").last.map(String.init) ?? row.path)
                    .font(RavineFonts.monoFont(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text("Inspector")
                    .font(.ravine(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
            }
            Spacer(minLength: 8)
            IconButton(symbol: "xmark", title: "Close inspector (⌘I)", compact: true, action: onClose)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 36)
    }

    @ViewBuilder
    private func gapBody(_ gap: DiffGapItem) -> some View {
        let rows: [(String, String, Bool)] = {
            var out: [(String, String, Bool)] = []
            if let src = gap.source { out.append(("source", src, false)) }
            if let count = gap.count { out.append(("count", WorkbenchFormat.number(count), false)) }
            if let why = gap.why { out.append(("why", why, true)) }
            if out.isEmpty { out.append(("detail", gap.text, true)) }
            return out
        }()
        kvRows(rows)
        if let seq = gap.seq {
            WorkbenchInspectorLinkRow(
                seq: seq,
                text: "record gap · \(gap.source ?? "disk")",
                trailing: gap.time ?? "",
                action: { onJumpToLine?(seq) })
        }
    }

    @ViewBuilder
    private func fileBody(_ row: DiffRow) -> some View {
        let matching = Array(lines.filter {
            $0.line.fields["path"]?.stringValue == row.path || $0.line.fields["old_path"]?.stringValue == row.path
        }.reversed())
        kvRows([
            ("path", row.path, false),
            ("kind", row.kind.rawValue, false),
            ("before", row.sizeBefore.map { "\(WorkbenchFormat.number($0)) B" } ?? "—", false),
            ("after", row.sizeAfter.map { "\(WorkbenchFormat.number($0)) B" } ?? "—", false),
            ("change", DiffRowText.size(row), false),
        ])
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("RECORDED CHANGES")
                    .font(RavineFonts.font(size: 10.5, weight: .medium))
                    .tracking(0.95)
                    .foregroundStyle(palette.ink3)
                Text(WorkbenchFormat.number(matching.count))
                    .font(.ravineMono(.caption))
                    .foregroundStyle(palette.ink3)
            }
            if let span, let badge = SpanWholenessBadge.of(SpanWholeness(span)) {
                HStack(spacing: 6) {
                    WorkbenchInlineTag(text: badge.text, style: .miniGap)
                    Text("Lines about this path may be missing")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                }
            }
            if matching.isEmpty {
                if let span, WorkspaceRecordState.blocks(span) {
                    WorkspaceRecordState(store: store, computerId: computerId, span: span)
                } else if let span, !SpanWholeness(span).mayLackLines {
                    Text("The record holds no line about this path for this span.")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                }
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(matching) { presented in
                        let op = presented.line.fields["op"]?.stringValue ?? "change"
                        let sizeText: String = op == "delete"
                            ? "—"
                            : (presented.line.fields["size"]?.uint64Value.map(WorkbenchFormat.bytes) ?? "—")
                        WorkbenchInspectorLinkRow(
                            seq: presented.line.seq,
                            text: "\(op) · \(sizeText)",
                            trailing: WorkbenchFormat.clock(ns: presented.line.timeNs),
                            action: { onJumpToLine?(presented.line.seq) })
                    }
                }
            }
        }
    }

    private func kvRows(_ pairs: [(String, String, Bool)]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(pairs.enumerated()), id: \.offset) { _, pair in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(pair.0)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .frame(width: 86, alignment: .leading)
                        .lineLimit(1)
                    Text(pair.1)
                        .font(pair.2 ? .ravine(.small) : .ravineMono(.small))
                        .foregroundStyle(palette.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

/// One fact or line in a list, with its rail.
private struct DiffFactRow: View {
    let kind: EpistemicKind
    let alert: Bool
    let text: String
    let trailing: String?
    var tampered = false

    @Environment(\.palette) private var palette

    var body: some View {
        let spec = EpistemicVisualSpec.of(kind)
        HStack(spacing: 8) {
            EpistemicRail(kind: kind, alert: alert, tampered: tampered)
            Text(text)
                .font(.ravineMono(.small, italic: spec.usesItalicText))
                .foregroundStyle(kind == .report ? palette.ink2 : palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(text)
            Spacer(minLength: 8)
            WorkspaceKindBadge(spec: spec)
            if let trailing {
                Text(trailing)
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink2)
            }
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: DesignTokens.Layout.rowHeight)
        .background(kind == .gap ? palette.amberWash : .clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spec.accessibilityText(text))
    }
}

/// Says plainly, once, that this engine build cannot diff checkpoints yet, in the engine's own
/// words when it gives them.
struct DiffUnavailableCard: View {
    let pair: (from: UInt64, to: UInt64)
    let reason: String?

    @Environment(\.palette) private var palette

    var body: some View {
        Surface(level: .plane, radius: Metrics.Radius.inset) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 18, weight: .light))
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.text(reason))
                        .font(.ravine(.body, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: "#\(pair.from) → #\(pair.to)")
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink2)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
        }
    }

    nonisolated static func text(_ reason: String?) -> String {
        let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return reason.isEmpty ? "File diffs between checkpoints are not supported by this engine build yet." : reason
    }
}

// MARK: - Live pair

/// The two checkpoints the Live diff compares. `from` comes strictly before `to` in the order
/// they were saved, so a reversed or empty pair cannot be built.
struct LiveDiffPair: Equatable {
    let from: UInt64
    let to: UInt64

    /// The checkpoints a pair can name, oldest first: the one the computer was forked from, which
    /// can only be `from`, then the computer's own.
    struct Order: Equatable {
        let base: UInt64?
        let checkpoints: [UInt64]

        init(base: UInt64?, checkpoints: [UInt64]) {
            self.checkpoints = checkpoints
            self.base = base.flatMap { checkpoints.contains($0) ? nil : $0 }
        }

        var ids: [UInt64] { (base.map { [$0] } ?? []) + checkpoints }

        func index(of id: UInt64) -> Int? { ids.firstIndex(of: id) }
    }

    /// `nil` unless both are in `order` and `from` comes before `to`.
    init?(from: UInt64, to: UInt64, in order: Order) {
        guard let fromIndex = order.index(of: from), let toIndex = order.index(of: to), fromIndex < toIndex else { return nil }
        self.from = from
        self.to = to
    }

    /// The last checkpoint and the one before it, the pair Live shows until an end is picked.
    static func latest(in order: Order) -> LiveDiffPair? {
        LiveDiffPick().resolved(in: order)
    }

    /// What `from` can move to: every checkpoint before `to`.
    func fromChoices(in order: Order) -> [UInt64] {
        guard let toIndex = order.index(of: to) else { return [] }
        return Array(order.ids[..<toIndex])
    }
}

/// The ends of the Live diff the person picked. An end left `nil` follows the checkpoints: `to`
/// is the newest, so a new checkpoint moves it, and `from` is the one just before `to`.
struct LiveDiffPick: Equatable {
    var from: UInt64?
    var to: UInt64?

    /// The pair these picks show in `order`, always with `from` before `to`; `nil` only when
    /// `order` holds fewer than two checkpoints. A picked `to` that is gone follows the newest
    /// again, and a picked `from` that is gone or not before `to` becomes the one just before it.
    func resolved(in order: Order) -> LiveDiffPair? {
        let ids = order.ids
        guard ids.count >= 2 else { return nil }
        let toIndex = to.flatMap { order.index(of: $0) }.flatMap { $0 > 0 ? $0 : nil } ?? ids.count - 1
        let fromIndex = from.flatMap { order.index(of: $0) }.flatMap { $0 < toIndex ? $0 : nil } ?? toIndex - 1
        return LiveDiffPair(from: ids[fromIndex], to: ids[toIndex], in: order)
    }

    typealias Order = LiveDiffPair.Order

    /// What `to` can be: every checkpoint with one before it.
    static func toChoices(in order: Order) -> [UInt64] {
        Array(order.ids.dropFirst())
    }

    /// `from` set to `id`. Picking the end already shown, or one not before `to`, changes nothing.
    func picking(from id: UInt64, in order: Order) -> LiveDiffPick {
        guard let shown = resolved(in: order), id != shown.from, shown.fromChoices(in: order).contains(id) else { return self }
        return LiveDiffPick(from: id, to: to)
    }

    /// `to` set to `id`. When `from` would no longer come before it, `from` goes back to
    /// following `to`. Picking the newest checkpoint returns `to` to following the newest, and
    /// picking the end already shown changes nothing.
    func picking(to id: UInt64, in order: Order) -> LiveDiffPick {
        guard let shown = resolved(in: order), id != shown.to, Self.toChoices(in: order).contains(id) else { return self }
        let keepsFrom = LiveDiffPair(from: shown.from, to: id, in: order) != nil
        let nextTo: UInt64? = id == order.ids.last ? nil : id
        return LiveDiffPick(from: keepsFrom ? from : nil, to: nextTo)
    }

    /// These picks with every end no longer valid in `order` dropped (missing, `to` with none
    /// before it, or `from` no longer before `to`), so it follows the checkpoints again.
    func reconciled(with order: Order) -> LiveDiffPick {
        let nextTo = to.flatMap { id in order.index(of: id).flatMap { $0 > 0 ? id : nil } }
        let toIndex = nextTo.flatMap { order.index(of: $0) } ?? (order.ids.count >= 2 ? order.ids.count - 1 : nil)
        let nextFrom = from.flatMap { id -> UInt64? in
            guard let fromIndex = order.index(of: id), let toIndex, fromIndex < toIndex else { return nil }
            return id
        }
        return LiveDiffPick(from: nextFrom, to: nextTo)
    }
}
