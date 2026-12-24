import RavineAppCore
import RavineClient
import SwiftUI

/// The files that changed between two checkpoints: the engine's diff, and beside it the
/// `file_change` facts the record and the receipt hold for the same span. When the engine cannot
/// diff yet, it says so, and only the recorded facts are shown: no change is ever made up. Live, what
/// the record says changed since the last checkpoint comes first (`DiffSinceSection`). A gap
/// of the record in the span shows as a row at the top of the list, so the record's lines about
/// files are never read as whole.
struct DiffPaneView: View {
    let store: RavineStore
    let computerId: UInt64
    let scope: ComputerScope
    var sharedSpan: WorkspaceSpan? = nil
    var externalFilter: String? = nil
    var showsInspector: Bool = true
    var selectedPathRequest: String? = nil
    var stepEvent: LensStepEvent? = nil
    /// How many files the list has, nil while the diff is not read.
    var onCountChange: (@MainActor (Int?) -> Void)? = nil
    var onSelectionSpanChange: (@MainActor (SelectedRecordTimeSpan?) -> Void)? = nil
    var onOpenInspector: (@MainActor () -> Void)? = nil
    var onCloseInspector: (@MainActor () -> Void)? = nil
    var onJumpToLine: (@MainActor (RecordLineID) -> Void)? = nil
    var onClearFilter: (@MainActor () -> Void)? = nil

    enum Selection: Hashable {
        case path(FilePath)
        case gap(String)
    }

    @State private var selection: Selection?
    @State private var reveal: RowReveal<Selection>?
    @State private var factsCache = LastValueCache<DiffFactsKey, RecordedFacts>()
    @Environment(\.palette) private var palette
    @Environment(\.workspaceSuppressesInspector) private var suppressesInspector

    private var effectiveQuery: String { externalFilter ?? "" }

    var body: some View {
        let pair = ReceiptWay(store: store, computer: computerId).compared(scope)
        let key = pair.map { DiffKey(computer: computerId, from: $0.from, to: $0.to) }
        let state = key.flatMap { store.diffCache[$0] }
        let facts = recordedFacts(pair: pair, diff: state?.value)
        let rows = state?.value?.rows ?? []
        let shownRows = DiffRowText.filter(rows, query: effectiveQuery)
        let resolvedSelection = Self.resolve(selection, shown: shownRows, all: rows, gaps: facts.gaps)
        // A file asked for that the diff read does not list.
        let notListed: FilePath? = if state?.value != nil, resolvedSelection == nil, case .path(let file)? = selection { file } else { nil }
        let selectedRow: DiffRow? = if case .path(let p)? = resolvedSelection {
            shownRows.first { $0.file == p }
        } else { nil }
        let selectedGap: DiffGapItem? = if case .gap(let id)? = resolvedSelection {
            facts.gaps.first { $0.id == id }
        } else { nil }
        let selectionSpan = computeSelectionSpan(selectedRow: selectedRow, selectedGap: selectedGap, facts: facts)

        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if scope.isLive {
                    DiffSinceSection(store: store, computerId: computerId, query: effectiveQuery, onJumpToLine: onJumpToLine)
                }
                workbenchHeader(pair: pair)
                Hairline()
                content(
                    key: key, pair: pair, state: state, shownRows: shownRows, facts: facts,
                    resolvedSelection: resolvedSelection)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.top, Metrics.lensbarHeight)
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
                    notListed: notListed,
                    pair: pair,
                    linesByPath: facts.linesByPath,
                    span: facts.span,
                    live: scope.isLive,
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
            await store.readDiffUntilWhole(key)
        }
        .onChange(of: key) { compared, _ in
            // The first two checkpoints read are those the file was asked for in.
            if compared != nil {
                selection = nil
                reveal = nil
            }
        }
        .onChange(of: key == nil && scope.isLive ? 0 : state?.value?.rows.count, initial: true) { _, count in
            onCountChange?(count)
        }
        .onChange(of: selectedPathRequest, initial: true) { _, requested in
            guard let requested else { return }
            selection = .path(FilePath(requested))
            reveal = RowReveal(.path(FilePath(requested)))
        }
        .onChange(of: stepEvent) { _, event in
            guard let event else { return }
            let items: [Selection] = facts.gaps.map { .gap($0.id) } + shownRows.map { .path($0.file) }
            guard !items.isEmpty else { return }
            switch event.action {
            case .newest:
                selection = items.first
            case .step(let delta):
                let cur = resolvedSelection.flatMap { items.firstIndex(of: $0) }
                selection = cur.map { items[min(max($0 + delta, 0), items.count - 1)] } ?? items.first
            }
            reveal = selection.map { RowReveal($0) }
        }
        .onChange(of: selectionSpan, initial: true) { _, span in
            onSelectionSpanChange?(span)
        }
    }

    /// What the list compares, live too: the engine reads no disk that is still being written.
    private func workbenchHeader(pair: (from: UInt64, to: UInt64)?) -> some View {
        let ends: (from: String, to: String)? = if let pair {
            ("#\(pair.from)", "#\(pair.to)")
        } else if case .receipt(let span) = scope {
            ("start", "#\(span.to)")
        } else {
            nil
        }
        return HStack(spacing: 10) {
            if let ends {
                HStack(spacing: 4) {
                    Text("Disk at")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                    Text(verbatim: ends.from)
                        .font(.ravineMono(.small, weight: .medium))
                        .foregroundStyle(palette.ink2)
                    Text("→")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                    Text(verbatim: ends.to)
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

    /// What the list shows as selected: what was chosen, else its first row, also when the filter hides
    /// what was chosen. A file that is not in the diff selects nothing: another is not shown in its place.
    static func resolve(_ selection: Selection?, shown: [DiffRow], all: [DiffRow], gaps: [DiffGapItem]) -> Selection? {
        switch selection {
        case .path(let file)?:
            if shown.contains(where: { $0.file == file }) { return selection }
            if !all.contains(where: { $0.file == file }) { return nil }
        case .gap(let id)?:
            if gaps.contains(where: { $0.id == id }) { return selection }
        case nil: break
        }
        return gaps.first.map { .gap($0.id) } ?? shown.first.map { .path($0.file) }
    }

    private func computeSelectionSpan(
        selectedRow: DiffRow?, selectedGap: DiffGapItem?, facts: RecordedFacts
    ) -> SelectedRecordTimeSpan? {
        if let selectedGap, let id = selectedGap.line,
           let line = facts.span?.receiptLines.first(where: { $0.lineID == id }) {
            let cid: UInt64 = if case .computer(let c) = line.computer { c } else { computerId }
            return SelectedRecordTimeSpan(computerId: cid, startNs: line.timeNs, endNs: line.timeNs)
        }
        if let selectedRow,
           let newest = facts.linesByPath[selectedRow.file]?.first {
            let cid: UInt64 = if case .computer(let c) = newest.line.computer { c } else { computerId }
            return SelectedRecordTimeSpan(computerId: cid, startNs: newest.line.timeNs, endNs: newest.line.timeNs)
        }
        return nil
    }

    // MARK: Recorded facts

    fileprivate struct RecordedFacts {
        var span: WorkspaceSpan?
        var lines: [PresentedRecordLine] = []
        /// Pre-indexed newest-first by `path` and `old_path` so file selection in `DiffInspector` is O(1).
        var linesByPath: [FilePath: [PresentedRecordLine]] = [:]
        var receipt: [PresentedFact] = []
        /// The gaps of the span: the record's gap lines, newest first, then those the receipt and the
        /// diff alone name.
        var gaps: [DiffGapItem] = []
        /// The receipt read holds more facts than the engine sent: how many more.
        var receiptLeftOut: Int?
        var isEmpty: Bool { lines.isEmpty && receipt.isEmpty }
    }

    /// The `file_change` facts and the gaps of the span compared: the receipt's span, or in Live
    /// the span between the two checkpoints picked. Cached off `(scope, pair, spanKey, verifyFailure)`.
    private func recordedFacts(pair: (from: UInt64, to: UInt64)?, diff: CheckpointDiff?) -> RecordedFacts {
        let factScope: ComputerScope
        switch scope {
        case .receipt:
            factScope = scope
        case .live:
            guard let pair else { return RecordedFacts() }
            factScope = .receipt(ReceiptSpan(from: pair.from, to: pair.to))
        }
        let pin = store.feed(computerId).verifyFailure
        let spanKey = WorkspaceSpanCache.makeKey(store: store, computerId: computerId, scope: factScope)
        let cacheKey = DiffFactsKey(
            spanKey: spanKey,
            outerScope: scope,
            from: pair?.from,
            to: pair?.to,
            gaps: diff?.gaps,
            omittedGaps: diff?.omittedGaps ?? 0,
            verifyFailure: pin)
        return factsCache.value(for: cacheKey) {
            var facts = RecordedFacts()
            var receiptGaps: [PresentedFact] = []
            if case .receipt(let receiptSpan) = scope {
                let rKey = WorkspaceScoping.receiptKey(computer: computerId, span: receiptSpan)
                if let presentation = store.receiptPresentation(rKey) {
                    let all = WorkspaceReceiptFacts(presentation)
                    facts.receipt = all.items.filter { $0.factKind == .fileChange }
                    receiptGaps = all.items.filter { $0.kind == .gap }
                    facts.receiptLeftOut = all.leftOut
                }
            }
            let span = (!scope.isLive ? sharedSpan : nil)
                ?? WorkspaceScoping.span(store: store, computer: computerId, scope: factScope, receiptShown: !scope.isLive)
            facts.span = span
            let lines = Self.changesSeen(in: span.receiptLines)
            facts.lines = lines
            facts.linesByPath = Self.byPath(lines)
            let own = Set((store.checkpointsByComputer[computerId]?.value ?? []).map(\.id))
            // A restore makes several stretches of one computer.
            let computers = span.window.ancestors.map(\.computer).filter { $0 != computerId }.reduce(into: [UInt64]()) {
                if $0.last != $1 { $0.append($1) }
            } + [computerId]
            facts.gaps = DiffGapItem.of(
                lines: span.receiptLines, receiptGaps: receiptGaps, diff: diff,
                fileGaps: computers.flatMap { store.recordsByComputer[$0]?.value?.fileGaps ?? [] },
                computer: computerId, pin: pin,
                acrossAFork: DiffGapItem.crossesAFork(
                    window: span.window, from: pair?.from, computer: computerId, own: own,
                    forkedAt: store.projection?.computer(computerId)?.parentCheckpoint),
                // Cut by line, the span holds the lines of the receipt and no other.
                receiptIsWhole: facts.receiptLeftOut == nil && span.window.bySeq,
                mayHideFiles: { fields, of in
                    // A receipt's gap does not say whose it is: it is left out when no record it may be of keeps it.
                    (of.map { [$0] } ?? computers).contains { store.recordsByComputer[$0]?.value?.mayHideFiles(fields) ?? true }
                })
            facts.span?.gapCount = facts.gaps.count
            return facts
        }
    }

    /// The changes of files Ravine saw. What a program inside reports of its own is in the Record lens,
    /// marked as a report.
    static func changesSeen(in lines: [RecordLine]) -> [PresentedRecordLine] {
        lines.filter { $0.kind == .fileChange && $0.is == .fact }.map(PresentedRecordLine.init)
    }

    /// The changes of each file, newest first: of a file renamed, under both its names. `lines` come
    /// oldest first.
    static func byPath(_ lines: [PresentedRecordLine]) -> [FilePath: [PresentedRecordLine]] {
        var byPath: [FilePath: [PresentedRecordLine]] = [:]
        for item in lines.reversed() {
            let files = [item.line.fields["path"], item.line.fields["old_path"]].compactMap { $0?.stringValue }.map(FilePath.init)
            for file in Set(files) { byPath[file, default: []].append(item) }
        }
        return byPath
    }

    // MARK: Content

    @ViewBuilder
    private func content(
        key: DiffKey?,
        pair: (from: UInt64, to: UInt64)?,
        state: LoadState<CheckpointDiff>?,
        shownRows: [DiffRow],
        facts: RecordedFacts,
        resolvedSelection: Selection?
    ) -> some View {
        if key != nil, let pair {
            if let diff = state?.value {
                if diff.rows.isEmpty && facts.gaps.isEmpty {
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
                        reveal: reveal,
                        query: effectiveQuery,
                        onSelect: { selection = $0 },
                        onDoubleClick: { next in
                            selection = next
                            onOpenInspector?()
                        },
                        onClearFilter: {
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
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: store.readText(error), tone: .alert)
                        .fixedSize()
                    ActionButton(title: "Try again", role: .secondary, size: .compact) {
                        store.tryAgain()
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
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: store.readText(error), tone: .alert)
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
        } else if let at = ReceiptWay(store: store, computer: computerId).nothingSince {
            WorkspaceNotice(symbol: "info.circle", text: "This computer went on from #\(at), and no checkpoint was saved since to compare with it.")
        } else {
            WorkspaceNotice(symbol: "info.circle", text: "Save two checkpoints to compare their files.")
        }
    }

    /// The recorded file changes of the span, newest first, said plainly: read, reading, failed,
    /// cut, with a gap, or none.
    @ViewBuilder
    private func factsList(_ facts: RecordedFacts) -> some View {
        let pin = store.feed(computerId).verifyFailure
        LazyVStack(alignment: .leading, spacing: 4) {
            if let span = facts.span {
                WorkspaceSpanNotices(store: store, span: span, failure: pin, computerId: computerId)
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
                        text: WorkspaceRecordText.summary(row.line), trailing: WorkbenchFormat.clockWithMillis(ns: row.line.timeNs),
                        tampered: LensVerifyMark.isTampered(row.line, computer: computerId, pin: pin))
                }
            }
        }
    }
}

private struct DiffFactsKey: Equatable {
    let spanKey: WorkspaceSpanCache.Key
    let outerScope: ComputerScope
    let from: UInt64?
    let to: UInt64?
    /// What the engine says the diff is missing.
    let gaps: [ReceiptFact]?
    let omittedGaps: UInt32
    let verifyFailure: VerifyPin?
}

// MARK: - Shared by the lenses

/// A line of the computer shown at or after the line its failed verification names: from that
/// line on, nothing in its record can be relied on, and its rail is drawn in carmine.
enum LensVerifyMark {
    static func isTampered(_ line: RecordLine, computer: UInt64, pin: VerifyPin?) -> Bool {
        line.computer == .computer(computer) && RecordIntegrity.isTampered(seq: line.seq, failedFrom: pin?.seq)
    }
}

/// The path of a file, told apart by its bytes: a disk can hold two files whose names differ only in
/// how an accent is written, which Swift's text calls equal.
struct FilePath: Hashable, Sendable {
    let text: String

    init(_ text: String) { self.text = text }

    static func == (a: FilePath, b: FilePath) -> Bool { RecordLog.sameBytes(a.text, b.text) }

    func hash(into hasher: inout Hasher) {
        var text = text
        text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}

extension DiffRow {
    var file: FilePath { FilePath(path) }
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

    /// What is said of a file the diff between two checkpoints does not list: one that changed after them,
    /// or was made and deleted between them.
    static func notListed(from: UInt64, to: UInt64) -> String { "Not among the changes from #\(from) to #\(to)." }

    /// The path as its row shows it.
    static func path(_ path: String) -> String { ShownText.inRow(path) }

    /// The rows whose path holds `query`, in any case.
    static func filter(_ rows: [DiffRow], query: String) -> [DiffRow] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return rows }
        return rows.filter { RecordPhrase.finds(q, inName: $0.path) }
    }
}

/// A gap of the span, as a row of the file list: changes on the disk while Ravine missed lines
/// may have no line in the record.
struct DiffGapItem: Identifiable, Equatable {
    let id: String
    let text: String
    let time: String?
    /// The record's gap line; nil for a gap only the receipt names.
    let line: RecordLineID?
    var seq: UInt64? { line?.seq }
    var count: UInt64? = nil
    var source: String? = nil
    var why: String? = nil
    var tampered = false

    /// The record's gap lines, newest first, then the gaps the receipt names, but for those whose own
    /// line is listed. The receipt sends its oldest facts and the app holds the newest lines, so
    /// neither list has every gap of the span: one that cannot be told apart is listed twice. A line
    /// accounts for one gap, the last that matches it. A fact does not say whose record it is of, and
    /// each computer numbers its counts from one: across a fork a line is known to be among the facts
    /// only when the receipt sent them all.
    ///
    /// What files a diff is missing is the engine's to say (`diff`): some of it no line of the record
    /// says, some lines are held by the engine alone, and a line that says it (`fileGaps`, all that are
    /// held) can stand in the span of another checkpoint than the one it is about. Such a line gives its
    /// gap a time and a place to jump to. A last row counts the gaps the engine left out.
    ///
    /// `mayHideFiles` says whether a gap with these fields, of this computer or of one not known, may hide a
    /// change of a file: the others are in the Record and the receipt, not here.
    @MainActor
    static func of(
        lines: [RecordLine], receiptGaps: [PresentedFact], diff: CheckpointDiff? = nil, fileGaps: [RecordLine] = [],
        computer: UInt64, pin: VerifyPin?, acrossAFork: Bool = false, receiptIsWhole: Bool = false,
        mayHideFiles: (_ fields: [String: JSONValue], _ computer: UInt64?) -> Bool = { _, _ in true }
    ) -> [DiffGapItem] {
        let told = Told(diff, held: fileGaps)
        let lines = told.placed(among: lines).filter { line in
            guard EpistemicClassifier.classify(recordLine: line) == .gap, case .computer(let id) = line.computer else { return true }
            return mayHideFiles(line.fields, id)
        }
        let recorded = lines.filter { EpistemicClassifier.classify(recordLine: $0) == .gap }.reversed().map { line in
            DiffGapItem(
                id: "line:\(line.computer):\(line.seq)",
                text: WorkspaceRecordText.summary(line),
                time: WorkbenchFormat.clock(ns: line.timeNs),
                line: line.lineID,
                count: line.fields["count"]?.uint64Value,
                source: line.fields["source"]?.stringValue,
                why: line.fields["why"]?.stringValue,
                tampered: LensVerifyMark.isTampered(line, computer: computer, pin: pin))
        }
        var held: [[String: JSONValue]: Int] = [:]
        if !acrossAFork || receiptIsWhole {
            for line in lines where EpistemicClassifier.classify(recordLine: line) == .gap && !told.lines.contains(line.lineID) {
                held[line.fields, default: 0] += 1
            }
        }
        // A gap both the receipt and the diff name is one.
        var inReceipt: [String: Int] = [:]
        for fact in receiptGaps { inReceipt[fact.text, default: 0] += 1 }
        var facts = receiptGaps.enumerated().map { (id: "receipt:\($0.offset)", text: $0.element.text) }.filter { fact in
            !told.texts.contains(fact.text) && fields(of: fact.text).map { mayHideFiles($0, nil) } ?? true
        }
        for (index, gap) in (diff?.gaps ?? []).enumerated() where !told.texts.contains(gap.text) {
            if let left = inReceipt[gap.text], left > 0 {
                inReceipt[gap.text] = left - 1
            } else {
                facts.append((id: "diff:\(index)", text: gap.text))
            }
        }
        var named: [DiffGapItem] = []
        for (id, text) in facts.reversed() {
            if let fields = fieldsNamingALine(text), let left = held[fields], left > 0 {
                held[fields] = left - 1
            } else {
                named.append(DiffGapItem(id: id, text: RecordLineWords.gap(named: text) ?? text, time: nil, line: nil))
            }
        }
        var out = Array(recorded) + named.reversed()
        if let more = diff?.omittedGaps, more > 0 {
            out.append(DiffGapItem(id: "more", text: more == 1 ? "1 more gap" : "\(more.formatted()) more gaps", time: nil, line: nil))
        }
        return out
    }

    /// The lines held that say what the engine says a diff is missing.
    private struct Told {
        /// They, and the engine's words for each.
        var lines: Set<RecordLineID> = []
        var texts: Set<String> = []
        /// Those held that the engine does not say of this diff.
        private var others: Set<RecordLineID> = []
        private let held: [RecordLine]

        init(_ diff: CheckpointDiff?, held: [RecordLine]) {
            self.held = held
            guard let diff, let gaps = diff.gaps else { return }
            var named: [[String: JSONValue]: [RecordLine]] = [:]
            for line in held { named[line.fields, default: []].append(line) }
            let times = Dictionary(gaps.map { ($0.text, 1) }, uniquingKeysWith: +)
            // Two computers can each have a line with these fields: neither is then known to be the one.
            for gap in gaps where times[gap.text] == 1 {
                guard let fields = fieldsNamingALine(gap.text), let same = named[fields], same.count == 1 else { continue }
                lines.insert(same[0].lineID)
                texts.insert(gap.text)
            }
            if diff.omittedGaps == 0 { others = Set(held.map(\.lineID)).subtracting(lines) }
        }

        /// `span`, the lines of the diff's span by their places, with the lines about its missing files
        /// in the place of those that stand there, oldest first.
        func placed(among span: [RecordLine]) -> [RecordLine] {
            guard !lines.isEmpty || !others.isEmpty else { return span }
            let own = span.filter { !others.contains($0.lineID) }
            let there = Set(own.map(\.lineID))
            let elsewhere = held.filter { lines.contains($0.lineID) && !there.contains($0.lineID) }
            guard !elsewhere.isEmpty else { return own }
            var computers: [RecordScope: Int] = [:]
            for line in own where computers[line.computer] == nil { computers[line.computer] = computers.count }
            for line in elsewhere where computers[line.computer] == nil { computers[line.computer] = computers.count }
            return (own + elsewhere).sorted { (computers[$0.computer]!, $0.seq) < (computers[$1.computer]!, $1.seq) }
        }
    }

    /// Whether the Record, opened from the list, shows `line`: live, every line of this computer; for a
    /// receipt, its own lines.
    static func recordShows(_ line: RecordLineID, live: Bool, computer: UInt64, receiptLines: [RecordLine]) -> Bool {
        live ? line.scope == .computer(computer) : receiptLines.contains { $0.lineID == line }
    }

    /// Whether the receipt that begins at `from` holds lines of a computer `computer` was forked from.
    /// `own` are its own checkpoints. One that begins at the checkpoint it was forked at holds none.
    static func crossesAFork(window: WorkspaceWindow, from: UInt64?, computer: UInt64, own: Set<UInt64>, forkedAt: UInt64?) -> Bool {
        guard let from, from != forkedAt else { return false }
        // Cut by line, the span names the computer of each piece: a restore makes several of one.
        return window.bySeq ? window.ancestors.contains { $0.computer != computer } : !own.contains(from)
    }

    private static func fields(of fact: String) -> [String: JSONValue]? {
        try? JSONDecoder().decode([String: JSONValue].self, from: Data(fact.utf8))
    }

    /// The fields of the line a fact was written from, when they name that line alone: the engine
    /// writes a fact as its line's own fields. A numbered line of a source holds its count and its
    /// number, and the recorder writes the lines missing at one place of a count once. Nil for a text
    /// cut to fit, for a line of no count, and for a silence, which a source can fall into twice at
    /// one place.
    private static func fieldsNamingALine(_ fact: String) -> [String: JSONValue]? {
        guard let fields = fields(of: fact),
              case .object(let count)? = fields["count"], count["n"] != nil || fields["missing"] != nil
        else { return nil }
        return fields
    }
}

// MARK: - File list

/// The rows of the list go by what selects them.
private extension DiffRow {
    var listID: DiffPaneView.Selection { .path(file) }
}

private extension DiffGapItem {
    var listID: DiffPaneView.Selection { .gap(id) }
}

private struct DiffFileList: View {
    let rows: [DiffRow]
    let gaps: [DiffGapItem]
    let selection: DiffPaneView.Selection?
    let reveal: RowReveal<DiffPaneView.Selection>?
    let query: String
    let onSelect: (DiffPaneView.Selection) -> Void
    let onDoubleClick: (DiffPaneView.Selection) -> Void
    let onClearFilter: @MainActor () -> Void

    @Environment(\.palette) private var palette

    private var isFiltered: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        if rows.isEmpty && gaps.isEmpty {
            VStack(spacing: 8) {
                Text(LensEmptyText.diff(filtered: isFiltered))
                    .font(.ravine(.body, weight: .medium))
                    .foregroundStyle(palette.ink2)
                if isFiltered {
                    ActionButton(title: "Clear filter", role: .secondary, size: .compact, action: onClearFilter)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            RevealingList(reveal: reveal) { ScrollView {
                LazyVStack(spacing: 0) {
                    DiffGapRows(gaps: gaps, selection: selection) { id in
                        onSelect(.gap(id))
                    } onDoubleClick: { id in
                        onDoubleClick(.gap(id))
                    }
                    ForEach(rows, id: \.listID) { row in
                        let selected = selection == .path(row.file)
                        DiffFileRow(row: row, isSelected: selected) {
                            onSelect(.path(row.file))
                        } onDoubleClick: {
                            onDoubleClick(.path(row.file))
                        }
                    }
                    if rows.isEmpty, isFiltered {
                        VStack(spacing: 8) {
                            Text(LensEmptyText.diff(filtered: true))
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink3)
                            ActionButton(title: "Clear filter", role: .secondary, size: .compact, action: onClearFilter)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    }
                }
            }
            .workspaceHardScrollTop() }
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
        ForEach(gaps, id: \.listID) { gap in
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
            return "\(WorkbenchFormat.number(count)) lines missing from the record"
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
            Text(verbatim: DiffRowText.path(row.path))
                .font(RavineFonts.monoFont(size: 12))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(DiffRowText.path(row.path))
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
        .accessibilityLabel("\(row.kind.workspaceTitle): \(DiffRowText.path(row.path)), \(DiffRowText.size(row))")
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
    let notListed: FilePath?
    let pair: (from: UInt64, to: UInt64)?
    let linesByPath: [FilePath: [PresentedRecordLine]]
    let span: WorkspaceSpan?
    let live: Bool
    let onClose: @MainActor () -> Void
    var onJumpToLine: (@MainActor (RecordLineID) -> Void)?

    @Environment(\.palette) private var palette

    var body: some View {
        WorkbenchInspectorShell(
            hasSelection: gap != nil || row != nil || notListed != nil,
            onClose: onClose
        ) {
            if let gap {
                WorkbenchInlineTag(text: DesignCopy.EpistemicBadge.gap, style: .gap)
                if let seq = gap.seq {
                    Text(WorkbenchFormat.number(seq))
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink3)
                }
            } else if let row {
                DiffKindLetter(kind: row.kind)
                fileName(row.path)
            } else if let notListed {
                fileName(notListed.text)
            } else {
                Text("Diff")
                    .font(.ravine(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
            }
        } content: {
            if let gap {
                gapBody(gap)
            } else if let row {
                fileBody(row)
            } else if let notListed {
                notListedBody(notListed)
            }
        }
    }

    private func fileName(_ path: String) -> some View {
        Text(verbatim: DiffRowText.path(path.split(separator: "/").last.map(String.init) ?? path))
            .font(RavineFonts.monoFont(size: 12.5, weight: .medium))
            .foregroundStyle(palette.ink)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    @ViewBuilder
    private func notListedBody(_ file: FilePath) -> some View {
        WorkbenchKeyValueGrid(items: [.init(key: "path", value: DiffRowText.path(file.text))])
        if let pair {
            Text(verbatim: DiffRowText.notListed(from: pair.from, to: pair.to))
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        recordedChanges(of: file)
    }

    @ViewBuilder
    private func gapBody(_ gap: DiffGapItem) -> some View {
        let items: [WorkbenchKeyValueGrid.Item] = {
            var out: [WorkbenchKeyValueGrid.Item] = []
            if let src = gap.source { out.append(.init(key: "source", value: src)) }
            if let count = gap.count { out.append(.init(key: "count", value: WorkbenchFormat.number(count))) }
            if let why = gap.why { out.append(.init(key: "why", value: why, isSans: true)) }
            if out.isEmpty { out.append(.init(key: "detail", value: gap.text, isSans: true)) }
            return out
        }()
        WorkbenchKeyValueGrid(items: items)
        if let line = gap.line,
           DiffGapItem.recordShows(line, live: live, computer: computerId, receiptLines: span?.receiptLines ?? []) {
            WorkbenchInspectorLinkRow(
                seq: line.seq,
                text: "record gap · \(gap.source ?? "disk")",
                trailing: gap.time ?? "",
                action: { onJumpToLine?(line) })
        }
    }

    @ViewBuilder
    private func fileBody(_ row: DiffRow) -> some View {
        WorkbenchKeyValueGrid(items: [
            .init(key: "path", value: DiffRowText.path(row.path)),
            .init(key: "kind", value: row.kind.rawValue),
            .init(key: "before", value: row.sizeBefore.map { "\(WorkbenchFormat.number($0)) B" } ?? "—"),
            .init(key: "after", value: row.sizeAfter.map { "\(WorkbenchFormat.number($0)) B" } ?? "—"),
            .init(key: "change", value: DiffRowText.size(row)),
        ])
        recordedChanges(of: row.file)
    }

    private func recordedChanges(of file: FilePath) -> some View {
        let matching = linesByPath[file] ?? []
        return VStack(alignment: .leading, spacing: 8) {
            WorkbenchSectionTitle(title: "RECORDED CHANGES", detail: WorkbenchFormat.number(matching.count))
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
                        let sizeText: String = presented.line.removesFile
                            ? "—"
                            : (presented.line.fields["size"]?.uint64Value.map(WorkbenchFormat.bytes) ?? "—")
                        WorkbenchInspectorLinkRow(
                            seq: presented.line.seq,
                            text: "\(op) · \(sizeText)",
                            trailing: WorkbenchFormat.clock(ns: presented.line.timeNs),
                            action: { onJumpToLine?(presented.line.lineID) })
                    }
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
