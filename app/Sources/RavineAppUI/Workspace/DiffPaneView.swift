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

    /// The ends picked in Live. An end not picked follows the checkpoints: `to` the newest,
    /// `from` the one before `to`.
    @State private var livePick = LiveDiffPick()
    @State private var selectedPath: String?
    @State private var query = ""
    @State private var width: CGFloat = .infinity
    @Environment(\.palette) private var palette
    @Environment(\.workspaceSuppressesInspector) private var suppressesInspector

    var body: some View {
        let checkpoints = WorkspaceScoping.sortedCheckpoints(store: store, computer: computerId)
        let order = liveOrder(checkpoints)
        let pair = comparedPair(order)
        let key = pair.map { DiffKey(computer: computerId, from: $0.from, to: $0.to) }
        let facts = recordedFacts(pair: pair)
        VStack(spacing: 0) {
            DiffHeader(
                scope: scope, order: order, rows: fromRows(order, checkpoints: checkpoints), pair: pair,
                diffRows: key.flatMap { store.diffCache[$0]?.value }, livePick: $livePick, query: $query,
                focusFilterTrigger: focusFilterTrigger)
            Hairline()
            content(key: key, pair: pair, facts: facts)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(palette.e1)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .task(id: WorkspaceReload(id: key, store: store)) {
            guard let key, store.connectionState.isLive else { return }
            await store.loadDiff(key)
        }
        .onChange(of: key) { selectedPath = nil }
        .onChange(of: order) { _, order in livePick = livePick.reconciled(with: order) }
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
    private func content(key: DiffKey?, pair: (from: UInt64, to: UInt64)?, facts: RecordedFacts) -> some View {
        if let key, let pair {
            let state = store.diffCache[key]
            if let rows = state?.value {
                if rows.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            DiffGapRows(gaps: facts.gaps)
                            WorkspaceNotice(symbol: "equal.circle", text: "No files changed between #\(pair.from) and #\(pair.to).")
                                .padding(.horizontal, WorkspaceMetrics.gutter)
                                .padding(.top, 8)
                            factsList(facts)
                        }
                    }
                    .workspaceHardScrollTop()
                } else {
                    let shown = DiffRowText.filter(rows, query: query)
                    let selected = shown.first { $0.path == selectedPath } ?? shown.first
                    HStack(spacing: 0) {
                        DiffFileList(rows: shown, gaps: facts.gaps, selection: selected?.path, query: query) { selectedPath = $0 }
                            .frame(maxWidth: .infinity)
                        if !suppressesInspector, LensLayout.showsInspector(width: width), let selected {
                            Hairline(vertical: true)
                            DiffFileDetail(
                                store: store, computerId: computerId, row: selected, lines: facts.lines, span: facts.span)
                                .frame(width: LensLayout.inspectorWidth)
                        }
                    }
                }
            } else if state?.unsupportedReason != nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        DiffGapRows(gaps: facts.gaps)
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
    static let inspectorWidth: CGFloat = 320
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
    var tampered = false

    /// The record's gap lines, newest first, then the gaps the receipt names.
    @MainActor
    static func of(lines: [RecordLine], receiptGaps: [PresentedFact], computer: UInt64, pin: VerifyPin?) -> [DiffGapItem] {
        let recorded = lines.filter { $0.kind == .gap }.reversed().map { line in
            DiffGapItem(
                id: "line:\(line.computer):\(line.seq)", text: WorkspaceRecordText.summary(line),
                time: WorkspaceFormat.clock(line.time), seq: line.seq,
                tampered: LensVerifyMark.isTampered(line, computer: computer, pin: pin))
        }
        let named = receiptGaps.enumerated().map { index, fact in
            DiffGapItem(id: "receipt:\(index)", text: fact.text, time: nil, seq: nil)
        }
        return Array(recorded) + named
    }
}

// MARK: - Header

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
    let selection: String?
    let query: String
    let select: (String) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                DiffGapRows(gaps: gaps)
                ForEach(rows, id: \.path) { row in
                    let selected = selection == row.path
                    Button {
                        select(row.path)
                    } label: {
                        DiffFileRow(row: row)
                    }
                    .buttonStyle(DiffFileRowStyle(isSelected: selected))
                    .focusEffectDisabled()
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                if rows.isEmpty {
                    Text(verbatim: "No path holds \u{201C}\(query)\u{201D}")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .frame(maxWidth: .infinity, minHeight: Metrics.rowHeight)
                }
            }
            .padding(.vertical, 4)
        }
        .workspaceHardScrollTop()
    }
}

/// The gaps of the span, each a row ahead of the files: the file list may miss what changed then.
private struct DiffGapRows: View {
    let gaps: [DiffGapItem]

    @Environment(\.palette) private var palette

    var body: some View {
        ForEach(gaps) { gap in
            HStack(spacing: 8) {
                EpistemicRail(kind: .gap, tampered: gap.tampered)
                Text(verbatim: "?")
                    .font(.ravineMono(.small, weight: .bold))
                    .foregroundStyle(palette.amberText)
                    .frame(width: 18, height: 16)
                    .background(RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous).fill(palette.amberWash))
                    .accessibilityHidden(true)
                EpistemicBadge(kind: .gap)
                Text(gap.text)
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(gap.text)
                Spacer(minLength: 6)
                if let time = gap.time {
                    Text(time)
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink3)
                        .fixedSize()
                }
                if let seq = gap.seq {
                    Text(verbatim: "seq \(seq)")
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink3)
                        .fixedSize()
                }
            }
            .padding(.horizontal, WorkspaceMetrics.gutter)
            .frame(height: Metrics.rowHeight)
            .background(palette.amberWash.opacity(0.5))
            .help("Changes on the disk may be missing")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Record gap: changes on the disk may be missing. \(gap.text)")
        }
    }
}

private struct DiffFileRow: View {
    let row: DiffRow

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            DiffKindLetter(kind: row.kind)
            Text(row.path)
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.path)
            Spacer(minLength: 6)
            Text(DiffRowText.size(row))
                .font(.ravineMono(.small))
                .foregroundStyle(row.kind == .removed ? palette.crimsonText : palette.ink2)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.kind.workspaceTitle): \(row.path), \(DiffRowText.size(row))")
    }
}

private struct DiffFileRowStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        DiffFileRowBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct DiffFileRowBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    var body: some View {
        configuration.label
            .padding(.horizontal, WorkspaceMetrics.gutter)
            .frame(height: DesignTokens.Layout.rowHeight)
            .background(isSelected || configuration.isPressed ? palette.activeFill : (hovering ? palette.hover : .clear))
            .overlay { FocusRing(visible: isFocused, radius: Metrics.Radius.control).padding(3) }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// `A`, `D` or `M` in a small mono pill: added is emerald, removed crimson, changed in ink.
private struct DiffKindLetter: View {
    let kind: DiffKind

    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        Text(DiffRowText.letter(kind))
            .font(.ravineMono(.small, weight: .bold))
            .foregroundStyle(foreground)
            .frame(width: 18, height: 16)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(foreground.opacity(0.35), lineWidth: 0.5))
            .help(kind.workspaceTitle)
            .accessibilityHidden(true)
    }

    private var foreground: Color {
        switch kind {
        case .added: palette.emeraldText
        case .removed: palette.crimsonText
        case .changed: palette.ink
        }
    }

    private var fill: Color {
        switch kind {
        case .added: palette.emeraldWash
        case .removed: palette.crimsonWash
        case .changed: palette.e3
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

// MARK: - Inspector

/// One file of the diff: what the engine's `DiffRow` says of it, and the record's lines about the
/// same path, newest first.
private struct DiffFileDetail: View {
    let store: RavineStore
    let computerId: UInt64
    let row: DiffRow
    let lines: [PresentedRecordLine]
    let span: WorkspaceSpan?

    @Environment(\.palette) private var palette

    var body: some View {
        let matching = lines.filter { $0.line.fields["path"]?.stringValue == row.path }.reversed()
        let pin = store.feed(computerId).verifyFailure
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    DiffKindLetter(kind: row.kind)
                    Text(row.path)
                        .font(.ravineMono(.body, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                WorkspaceFactGrid(rows: [
                    ("Change", row.kind.workspaceTitle),
                    ("Size before", row.sizeBefore.map(ByteText.of) ?? "–"),
                    ("Size after", row.sizeAfter.map(ByteText.of) ?? "–"),
                    ("Size", DiffRowText.size(row)),
                ])
                SectionHeader("In the record")
                if let span, let badge = SpanWholenessBadge.of(SpanWholeness(span)) {
                    HStack(spacing: 6) {
                        if badge == .gap {
                            EpistemicBadge(kind: .gap)
                        } else {
                            StatusBadge(text: badge.text, tone: .neutral, mono: false)
                        }
                        Text("Lines about this path may be missing")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink2)
                    }
                }
                if matching.isEmpty {
                    if let span, WorkspaceRecordState.blocks(span) {
                        WorkspaceRecordState(store: store, computerId: computerId, span: span)
                    } else if let span, !SpanWholeness(span).mayLackLines {
                        WorkspaceNotice(symbol: "doc", text: "The record holds no line about this path for this span.")
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(matching)) { line in
                            DiffRecordedLine(
                                row: line, from: WorkspaceScoping.otherComputer(line.line, shown: computerId, store: store),
                                tampered: LensVerifyMark.isTampered(line.line, computer: computerId, pin: pin))
                        }
                    }
                }
            }
            .padding(WorkspaceMetrics.gutter)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .workspaceHardScrollTop()
        .background(palette.e2)
    }
}

/// A `file_change` line of the record, with its fields as stored, and the computer whose record
/// holds it when that is another than the one open.
private struct DiffRecordedLine: View {
    let row: PresentedRecordLine
    /// The computer the line is of, when it is not the one open.
    let from: String?
    var tampered = false

    @Environment(\.palette) private var palette

    var body: some View {
        let spec = row.visual
        HStack(alignment: .top, spacing: 8) {
            EpistemicRail(
                kind: row.kind, alert: row.kind != .opinion && WorkspaceRecordText.isAlert(row.line), tampered: tampered)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(WorkspaceFormat.clock(row.line.time))
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink2)
                    Text(verbatim: "seq \(row.line.seq)")
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink3)
                    if let from {
                        Text(from)
                            .font(.ravine(.small, weight: .medium))
                            .foregroundStyle(palette.ink2)
                    }
                    WorkspaceKindBadge(spec: spec)
                }
                WorkspaceRecordedJSON(line: row.line, font: .ravineMono(.small, italic: spec.usesItalicText))
                    .textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spec.accessibilityText(WorkspaceRecordText.summary(row.line)))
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
