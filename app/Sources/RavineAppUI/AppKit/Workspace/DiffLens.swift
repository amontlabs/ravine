import AppKit
import Observation
import RavineAppCore
import RavineClient

/// The files that changed between two checkpoints, as the engine compared them, with a row for each gap of
/// the record that may hide one. Live, what the record says changed since the last checkpoint stands over
/// them. While the engine cannot compare the two, the changes the record holds are listed instead: no
/// change is ever made up.
@MainActor @Observable
final class DiffLens: WorkspaceLens {
    struct DiffPair: Equatable, Sendable {
        let from: UInt64
        let to: UInt64
    }

    /// Observed properties read by `selected`, `subject`, and `notListed`.
    private(set) var files: [DiffRow] = []
    private(set) var pair: DiffPair?
    private(set) var hasDiff = false

    @ObservationIgnored private let over: DiffHead
    @ObservationIgnored private var facts = Facts()
    @ObservationIgnored private var kept = LastValueCache<FactsKey, Facts>()
    @ObservationIgnored private var pages = ListPages<PageKey>()
    @ObservationIgnored private var activeDiffAsk: PresenterAsk?

    /// What the record and the receipt say of the files of the span compared.
    private struct Facts {
        var span: WorkspaceSpan?
        var lines: [PresentedRecordLine] = []
        /// The changes of each file, the newest first.
        var byPath: [FilePath: [PresentedRecordLine]] = [:]
        var receipt: [PresentedFact] = []
        var receiptLeftOut: Int?
        var gaps: [DiffGapItem] = []
    }
    private struct FactsKey: Equatable {
        let span: WorkspaceSpanCache.Key, scope: ComputerScope, gaps: [ReceiptFact]?, omitted: UInt32, damage: RecordDamage
    }
    private struct PageKey: Equatable {
        let facts: FactsKey?, files: [DiffRow]?, search: String
    }
    private enum Fact: Hashable, Sendable { case gap(String), receipt(Int), line(RecordLineID) }

    init(
        _ bridge: PresenterBridge,
        _ windowState: WindowState,
        _ computer: UInt64,
        _ filter: LensFilter,
        host: HostID? = nil
    ) {
        let resolvedHost = host ?? windowState.host
        over = DiffHead(bridge, computer, host: resolvedHost)
        super.init(.diff, bridge, windowState, computer, filter, host: resolvedHost)
    }

    isolated deinit { clearDiffAsk() }

    /// A line of the record shown over the files was pressed.
    var onOpen: ((RowID) -> Void)? {
        get { over.onOpen }
        set { over.onOpen = newValue }
    }
    override var head: NSView? { over }

    /// The two checkpoints the engine compares for `scope`.
    private func key(_ scope: ComputerScope) -> DiffKey? {
        ReceiptWay(bridge: bridge, computer: computer, on: host).compared(scope)
            .map { DiffKey(computer: computer, from: $0.from, to: $0.to) }
    }

    override func follow() -> [Task<Void, Never>] {
        [Task { @MainActor [weak self] in
            defer { self?.clearDiffAsk() }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
            }
        }]
    }

    private func syncDiffAsk(_ key: DiffKey?) {
        let wanted = key.map { PresenterAsk.diff(computer: $0.computer, from: $0.from, to: $0.to) }
        guard wanted != activeDiffAsk else { return }
        activeDiffAsk = wanted
        PresenterDockAsks.set(wanted.map { [$0] } ?? [], owner: self, bridge: bridge, window: windowState, host: host)
    }

    private func clearDiffAsk() {
        guard activeDiffAsk != nil else { return }
        activeDiffAsk = nil
        PresenterDockAsks.clear(owner: self, bridge: bridge, window: windowState, host: host)
    }

    // MARK: Reading

    override func read() {
        guard let scene else { return }
        let key = key(scene.scope)
        let nextPair = key.map { DiffPair(from: $0.from, to: $0.to) }
        // Clear any picked row whenever transitioning away from a non-nil pair (including `(1,2) -> nil -> (2,3)`),
        // while keeping an early pick made before any pair existed (`nil -> (1,2)`).
        if pair != nil, pair != nextPair {
            picked = nil
        }
        if pair != nextPair { pair = nextPair }
        syncDiffAsk(key)

        let state: LoadState<CheckpointDiff>? = key.flatMap { try? bridge.diff($0, on: host) }
        let diff = state?.value
        let nextHasDiff = diff != nil
        if hasDiff != nextHasDiff { hasDiff = nextHasDiff }

        let factsKey = readFacts(scene, diff)
        let nextFiles = diff?.rows ?? []
        if files != nextFiles { files = nextFiles }

        let shown = DiffRowText.filter(files, query: filter.search)
        rows = pages.page(for: PageKey(facts: factsKey, files: diff == nil ? nil : shown, search: filter.search)) {
            diff == nil ? factRows(scene.damage) : facts.gaps.map(Self.row) + shown.map(Self.row)
        }
        count = key == nil && scene.scope.isLive ? 0 : diff?.rows.count
        remarks = diff == nil ? said(scene, state) : []
        blank = blank(scene, state, isEmpty: diff.map { $0.rows.isEmpty && facts.gaps.isEmpty } ?? false)
        over.show(scene, pair: pair, search: filter.search)
    }

    /// The changes and the gaps of the span compared: the receipt's own, or live the one between the two
    /// checkpoints.
    private func readFacts(_ scene: WorkspaceScene, _ diff: CheckpointDiff?) -> FactsKey? {
        let scope: ComputerScope
        switch scene.scope {
        case .receipt: scope = scene.scope
        case .live:
            guard let pair else {
                facts = Facts()
                return nil
            }
            scope = .receipt(ReceiptSpan(from: pair.from, to: pair.to))
        }
        let key = FactsKey(
            span: WorkspaceSpanCache.makeKey(bridge: bridge, computerId: computer, scope: scope, on: host, receiptShown: !scene.scope.isLive),
            scope: scene.scope, gaps: diff?.gaps, omitted: diff?.omittedGaps ?? 0, damage: scene.damage)
        facts = kept.value(for: key) {
            let isLive = scene.scope.isLive
            var facts = Facts(), receiptGaps: [PresentedFact] = []
            if case .receipt(let receipt) = scene.scope,
               let detail = try? bridge.kept(.receipt(computer: computer, from: receipt.from, to: receipt.to), on: host).value
            {
                let all = WorkspaceReceiptFacts(ReceiptPresentation(detail: detail))
                facts.receipt = all.items.filter { $0.factKind == .fileChange }
                facts.receiptLeftOut = all.leftOut
                receiptGaps = all.items.filter { $0.kind == .gap }
            }
            let span = isLive
                ? WorkspaceScoping.span(bridge: bridge, computer: computer, scope: scope, on: host, receiptShown: false)
                : scene.span
            facts.span = span
            facts.lines = DiffLens.changesSeen(in: span.receiptLines)
            facts.byPath = DiffLens.byPath(facts.lines)
            // A restore makes several stretches of one computer.
            var computers: [UInt64] = []
            for id in span.window.ancestors.map(\.computer) where id != computer && computers.last != id { computers.append(id) }
            computers.append(computer)
            var sinceByComputer: [UInt64: PresenterSinceCheckpoint] = [:]
            for id in computers {
                if let since = try? bridge.sinceCheckpoint(computer: id, on: host) {
                    sinceByComputer[id] = since
                }
            }
            let ownCheckpoints = Set(((try? bridge.kept(.checkpoints(computer: computer), on: host).value) ?? []).map(\.id))
            facts.gaps = DiffGapItem.of(
                lines: span.receiptLines,
                receiptGaps: receiptGaps,
                diff: diff,
                fileGaps: computers.flatMap { sinceByComputer[$0]?.fileGapLines ?? [] },
                computer: computer,
                pin: nil,
                acrossAFork: DiffGapItem.crossesAFork(
                    window: span.window, from: pair?.from, computer: computer,
                    own: ownCheckpoints, forkedAt: scene.computer.parentCheckpoint),
                // Cut by line, the span holds the lines of the receipt and no other.
                receiptIsWhole: facts.receiptLeftOut == nil && span.window.bySeq,
                mayHideFiles: { fields, of in
                    DiffGapItem.mayHideFiles(fields, computer: of, among: computers, since: sinceByComputer)
                }
            ).map { gap in
                // A gap is damaged with the record it is a line of, which can be that of a computer above.
                var gap = gap
                gap.tampered = gap.line.map(scene.damage.covers) ?? false
                return gap
            }
            facts.span?.gapCount = facts.gaps.count
            return facts
        }
        return key
    }

    // MARK: Rows

    private static func row(_ gap: DiffGapItem) -> (id: RowID, row: RowContent) {
        let words = gap.count.map { "\(WorkbenchFormat.number($0)) lines missing from the record" } ?? gap.text
        // The words stand in line with the paths under them, whose letter is wider than a rail.
        return (RowID(Fact.gap(gap.id)), RowContent(
            kind: .gap, damaged: gap.tampered, cells: [.init(text: "", width: 13)],
            text: [.init(text: words)] + (gap.time.map { [.init(text: " · \($0)", tone: .ink3, mono: true)] } ?? []),
            metrics: [.init(text: "—")], spoken: "disk changes may be missing. \(gap.text)"))
    }

    private static func row(_ file: DiffRow) -> (id: RowID, row: RowContent) {
        let path = DiffRowText.path(file.path), size = DiffRowText.size(file)
        let tone: RowContent.Tone = switch file.kind {
        case .added: .emerald
        case .removed: .carmine
        case .changed: .ink2
        }
        return (RowID(file.file), RowContent(
            glyph: .init(letter: DiffRowText.letter(file.kind), tone: tone), text: [.init(text: path, mono: true)],
            metrics: [.init(text: size, tone: .ink)], spoken: "\(file.kind.workspaceTitle): \(path), \(size)", copyText: file.path))
    }

    /// The changes the record holds, in the place of a comparison there is none of.
    private func factRows(_ damage: RecordDamage) -> [(id: RowID, row: RowContent)] {
        var rows = facts.gaps.map(Self.row)
        if !facts.receipt.isEmpty {
            rows.append((RowID("receipt"), .section("File changes in the receipt")))
            rows += facts.receipt.enumerated().map { at, fact in
                (RowID(Fact.receipt(at)), RowContent(kind: fact.kind, text: [.init(text: fact.text, mono: true)], spoken: fact.text))
            }
        }
        if !facts.lines.isEmpty {
            rows.append((RowID("record"), .section("File changes in the record")))
            rows += facts.lines.reversed().map { line in
                let words = WorkspaceRecordText.summary(line.line)
                return (RowID(Fact.line(line.id)), RowContent(
                    kind: line.kind, damaged: damage.covers(line.id), breaksChain: damage.begins(at: line.id),
                    text: [.init(text: words, mono: true)], metrics: [.init(text: WorkbenchFormat.clockWithMillis(ns: line.line.timeNs), tone: .ink2)],
                    spoken: words))
            }
        }
        return rows
    }

    // MARK: Around the rows

    private func said(_ scene: WorkspaceScene, _ state: LoadState<CheckpointDiff>?) -> [LensRemark] {
        var remarks: [LensRemark] = []
        if let pair, let reason = state?.unsupportedReason {
            remarks.append(LensRemark(
                id: "diff", mark: .symbol("doc.on.doc", .ink3), lead: "#\(pair.from) → #\(pair.to)", text: Self.unavailable(reason)))
        } else if pair == nil, rows.count > 0, let blank = noPair(scene) {
            remarks.append(LensRemark(id: "diff", mark: .symbol("info.circle", .ink3), text: blank.text))
        }
        guard rows.count > 0 else { return remarks }
        if let span = facts.span { remarks += LensRemark.of(span, bridge, windowState, computer, on: host, isCut: span.isCut) }
        if let more = facts.receiptLeftOut {
            remarks.append(LensRemark(
                id: "receipt", mark: .symbol("square.and.arrow.up", .ink3), text: more == 1
                    ? "The receipt holds 1 more fact than shown here. Export it to read all."
                    : "The receipt holds \(more) more facts than shown here. Export it to read all."))
        }
        return remarks
    }

    private func blank(_ scene: WorkspaceScene, _ state: LoadState<CheckpointDiff>?, isEmpty: Bool) -> LensBlank? {
        guard rows.count == 0 else { return nil }
        guard let pair else { return noPair(scene) }
        if state?.value != nil {
            return isEmpty ? LensBlank(LensEmptyText.diff(filtered: false))
                : LensBlank(LensEmptyText.diff(filtered: true), acts: [LensAct("Clear filter") { [filter] in filter.text = "" }])
        }
        if state?.unsupportedReason != nil {
            guard let span = facts.span else { return nil }
            if let state = LensBlank.of(span, bridge, windowState, computer, on: host) { return state }
            return SpanWholeness(span).mayLackLines || facts.receiptLeftOut != nil
                ? nil : LensBlank("The record holds no file change for this span.")
        }
        if let error = state?.error {
            return LensBlank(bridge.readText(error, on: host), isAlert: true, acts: [LensAct("Try again") { [bridge, windowState, host] in
                windowState.tryAgain()
                try? bridge.readAgain(host)
            }])
        }
        guard bridge.connectionState(on: host).isLive else { return LensBlank(bridge.connectionState(on: host).userMessage) }
        return LensBlank("Reading the diff of #\(pair.from) → #\(pair.to)", isReading: true)
    }

    /// Why there are no two checkpoints to compare.
    private func noPair(_ scene: WorkspaceScene) -> LensBlank? {
        let state = try? bridge.kept(.checkpoints(computer: computer), on: host)
        guard state?.value != nil else {
            if let reason = state?.unsupportedReason { return LensBlank(reason) }
            if let error = state?.error {
                return LensBlank(bridge.readText(error, on: host), isAlert: true, acts: [LensAct("Try again") { [bridge, windowState, host] in
                    windowState.tryAgain()
                    try? bridge.readAgain(host)
                }])
            }
            guard bridge.connectionState(on: host).isLive else { return LensBlank(bridge.connectionState(on: host).userMessage) }
            return LensBlank("Reading the checkpoints of this computer", isReading: true)
        }
        if case .receipt(let span) = scene.scope {
            return LensBlank("#\(span.to) is the first checkpoint of this computer, so there is none before it to compare.")
        }
        if let at = ReceiptWay(bridge: bridge, computer: computer, on: host).nothingSince {
            return LensBlank("This computer went on from #\(at), and no checkpoint was saved since to compare with it.")
        }
        return LensBlank("Save two checkpoints to compare their files.")
    }

    // MARK: The row picked

    /// A file asked for that the loaded comparison does not list. No other is selected in its place.
    /// Gated on `hasDiff` so `"Not among the changes from #from to #to."` never flashes while loading.
    var notListed: FilePath? {
        guard hasDiff, pair != nil, let file: FilePath = picked?.value(), !files.contains(where: { $0.file == file }) else { return nil }
        return file
    }

    override var selected: RowID? { notListed == nil ? super.selected : nil }
    override var subject: RowID? { notListed.map { RowID($0) } ?? selected }

    override func moment(of id: RowID) -> SelectedRecordTimeSpan? {
        if let file: FilePath = id.value() { return facts.byPath[file]?.first.map { moment(of: $0.line) } }
        let line: RecordLineID? = switch id.value(as: Fact.self) {
        case .gap(let name)?: facts.gaps.first { $0.id == name }?.line
        case .line(let line)?: line
        default: nil
        }
        return line.flatMap { line in facts.span?.receiptLines.first { $0.lineID == line } }.map(moment(of:))
    }

    override func inspect(_ id: RowID) -> [InspectorBlock] {
        if let file: FilePath = id.value() { return inspect(file) }
        switch id.value(as: Fact.self) {
        case .gap(let name)?: return facts.gaps.first { $0.id == name }.map(inspect) ?? []
        case .receipt(let at)? where facts.receipt.indices.contains(at):
            return [.head("Receipt"), .fields([.init(name: "fact", value: facts.receipt[at].text)])]
        case .line(let line)?:
            guard let row = facts.lines.first(where: { $0.id == line }) else { return [] }
            return [
                .head(WorkbenchRecordFormatter.kindColumnTitle(row), detail: WorkbenchFormat.number(line.seq)),
                .fields(WorkbenchRecordFormatter.inspectorFields(row).map { .init(name: $0.key, value: $0.value) }),
                .rows("In the Record", oldestFirst: [link(row)]),
            ]
        default: return []
        }
    }

    private func inspect(_ file: FilePath) -> [InspectorBlock] {
        let name = DiffRowText.path(file.text.split(separator: "/").last.map(String.init) ?? file.text)
        var fields: [InspectorBlock.Field] = [.init(name: "path", value: DiffRowText.path(file.text))], note: InspectorBlock?
        if let row = files.first(where: { $0.file == file }) {
            func size(_ bytes: UInt64?) -> String { bytes.map { "\(WorkbenchFormat.number($0)) B" } ?? "—" }
            fields += [
                .init(name: "kind", value: row.kind.rawValue), .init(name: "before", value: size(row.sizeBefore)),
                .init(name: "after", value: size(row.sizeAfter)), .init(name: "change", value: DiffRowText.size(row)),
            ]
        } else if hasDiff, let pair {
            note = .fields([.init(name: "diff", value: DiffRowText.notListed(from: pair.from, to: pair.to), tone: .ink2, mono: false)])
        }
        return [.head(name), .fields(fields)] + [note].compactMap { $0 } + changes(of: file)
    }

    /// The lines of the record about `file`. That there is none is said only when none may be missing.
    private func changes(of file: FilePath) -> [InspectorBlock] {
        let lines = facts.byPath[file] ?? [], whole = facts.span.map(SpanWholeness.init) ?? SpanWholeness()
        var blocks = Self.lacking(whole, "Lines about this path may be missing")
        guard lines.isEmpty else { return blocks + [.rows("Recorded changes", oldestFirst: lines.reversed().map(link))] }
        let state = facts.span.flatMap { LensBlank.of($0, bridge, windowState, computer, on: host)?.text }
        if let said = state ?? (whole.mayLackLines ? nil : "The record holds no line about this path for this span.") {
            blocks += [.section("Recorded changes", detail: "0"), .fields([.init(name: "record", value: said, tone: .ink3, mono: false)])]
        }
        return blocks
    }

    private func inspect(_ gap: DiffGapItem) -> [InspectorBlock] {
        var fields: [InspectorBlock.Field] = []
        if let source = gap.source { fields.append(.init(name: "source", value: source)) }
        if let count = gap.count { fields.append(.init(name: "count", value: WorkbenchFormat.number(count))) }
        if let why = gap.why { fields.append(.init(name: "why", value: why, mono: false)) }
        if fields.isEmpty { fields.append(.init(name: "detail", value: gap.text, mono: false)) }
        var blocks: [InspectorBlock] = [
            .head("Gap", detail: gap.seq.map(WorkbenchFormat.number) ?? ""),
            .standing(.gap, damaged: gap.tampered, "Disk changes may be missing"), .fields(fields),
        ]
        if let line = gap.line, DiffGapItem.recordShows(
            line, live: scene?.scope.isLive == true, computer: computer, receiptLines: facts.span?.receiptLines ?? []) {
            blocks.append(.rows("In the Record", oldestFirst: [.init(
                id: RowID(line), lead: WorkbenchFormat.number(line.seq), text: "record gap · \(gap.source ?? "disk")", trail: gap.time ?? "")]))
        }
        return blocks
    }

    private func link(_ change: PresentedRecordLine) -> InspectorBlock.Link {
        let line = change.line, op = line.fields["op"]?.stringValue ?? "change"
        let size = line.removesFile ? "—" : line.fields["size"]?.uint64Value.map(WorkbenchFormat.bytes) ?? "—"
        return .init(
            id: RowID(change.id), lead: WorkbenchFormat.number(line.seq), text: "\(op) · \(size)", trail: WorkbenchFormat.clock(ns: line.timeNs))
    }
}

/// What stands over the files: live, those the record says changed since the last checkpoint, and then the
/// two checkpoints the files under it are compared between.
private final class DiffHead: Pane {
    /// The rows shown before that list scrolls, so that the files compared stay in view under it.
    private static let shown = 8

    var onOpen: ((RowID) -> Void)?
    private let bridge: PresenterBridge
    private let computer: UInt64
    private let host: HostID
    private let recent = ListHead([("", nil)]), table = RowTable(label: "Files changed since the last checkpoint", identifier: "ravine.workspace.diff.since")
    private let none = OpticalLabel("", .ink3, size: Plex.Size.small)
    private let noneRow = Pane(background: .e1)
    private let ends = ListHead([("Δ size", nil)])
    private lazy var height = table.heightAnchor.constraint(equalToConstant: 0)
    private var kept = LastValueCache<SinceKey, DiffSince?>()
    private var pages = ListPages<RowsKey>()

    private struct SinceKey: Equatable { let recordContentVersion: UInt64, logVersion: UInt64, history: String?, isStale: Bool }
    private struct RowsKey: Equatable { let since: SinceKey, search: String, damage: RecordDamage }

    init(_ bridge: PresenterBridge, _ computer: UInt64, host: HostID) {
        self.bridge = bridge
        self.computer = computer
        self.host = host
        super.init(background: .e1)
        noneRow.pin(none, x: 16)
        noneRow.fix(height: DesignTokens.Layout.rowHeight)
        noneRow.edgeLine(.bottom)
        height.isActive = true
        pin(Stack.column([recent, table, noneRow, ends], spacing: 0))
        recent.title.paint = .ink2
        // A press opens the line in the Record, and the list keeps nothing selected.
        table.onSelect = { [weak self] id in
            guard let self, let id else { return }
            table.select(nil, reveal: false)
            onOpen?(id)
        }
    }

    func show(_ scene: WorkspaceScene, pair: DiffLens.DiffPair?, search: String) {
        let named: (String, String)? = if let pair {
            ("#\(pair.from)", "#\(pair.to)")
        } else if case .receipt(let span) = scene.scope {
            ("start", "#\(span.to)")
        } else {
            nil
        }
        ends.title.text = named == nil ? "" : "Disk at"
        ends.detail.text = named.map { "\($0) → \($1)" } ?? ""
        ends.detail.isHidden = named == nil

        let logVersion = (try? bridge.feedMeta(computer: computer, on: host).logVersion) ?? 0
        let key = SinceKey(
            recordContentVersion: bridge.recordContentVersion,
            logVersion: logVersion,
            history: scene.history,
            isStale: scene.span.staleError != nil)
        let since: DiffSince? = scene.scope.isLive ? kept.value(for: key) {
            DiffSince(bridge: bridge, computer: computer, on: host, isStale: key.isStale)
        } : nil
        guard let since else { return [recent, table, noneRow].forEach { $0.setShown(false) } }
        let count = since.files.count
        recent.isHidden = false
        recent.title.text = "Since #\(since.checkpoint), from the record"
        recent.figures[0].text = since.whole.prefix(count == 0) + (count == 1 ? "1 file" : "\(WorkbenchFormat.number(count)) files")
        recent.show(since.whole)
        let page = pages.page(for: RowsKey(since: key, search: search, damage: scene.damage)) {
            since.shown(search).map { line in
                let words = WorkspaceRecordText.summary(line)
                return (RowID(line.lineID), RowContent(
                    kind: .fact, damaged: scene.damage.covers(line.lineID), breaksChain: scene.damage.begins(at: line.lineID),
                    text: [.init(text: words, mono: true)], metrics: [.init(text: WorkbenchFormat.moment(ns: line.timeNs))], spoken: words))
            }
        }
        none.text = since.emptyText(filtered: !search.isEmpty)
        noneRow.isHidden = page.count > 0
        table.setShown(page.count > 0)
        height.constant = CGFloat(min(page.count, Self.shown)) * DesignTokens.Layout.rowHeight
        table.show(page)
    }
}

// MARK: - Its words

extension DiffLens {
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

    /// Why there is no diff between two checkpoints: the reason the engine gives, or that it has none.
    nonisolated static func unavailable(_ reason: String?) -> String {
        let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return reason.isEmpty ? "File diffs between checkpoints are not supported by this engine build yet." : reason
    }
}
