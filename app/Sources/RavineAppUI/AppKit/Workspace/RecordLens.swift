import AppKit
import Observation
import RavineAppCore
import RavineClient

/// The record of a computer, line by line, with runs of like lines folded and a heading where the day or the
/// computer changes. `RecorderModel` works its rows out off the main actor. Older lines and matches come
/// from the presenter as they are asked for.
@MainActor @Observable
final class RecordLens: WorkspaceLens {
    static let olderPageSize: UInt32 = 500

    private(set) var disk = PresenterRecordPage.Disk()
    private(set) var model = RecorderModel.empty
    /// The runs opened, by the name each had when it was.
    private var unfolded: Set<String> = []
    /// The line another part of the app asked for, until the rows that may hold it are here.
    private var asked: (seq: UInt64, computer: UInt64?)?

    @ObservationIgnored private var building: (key: RecorderKey, task: Task<Void, Never>)?
    @ObservationIgnored private var span: (window: WorkspaceWindow, history: String?)?
    @ObservationIgnored private var diskHeld = 0
    @ObservationIgnored private var autoLoadedReceipt: ReceiptAutoLoadKey?
    @ObservationIgnored private var merged = LastValueCache<MergeKey, Held>()
    @ObservationIgnored private var unreadable = ListPages<UnreadableKey>()
    @ObservationIgnored private var damages: (value: RecordDamage, generation: Int)?
    @ObservationIgnored private(set) var isCurrentKey = false

    /// The lines of the span and any older lines returned by the presenter beside them, oldest first.
    private struct Held {
        let lines: [RecordLine]
        let unreadable: [PresentedUnreadableLine]
    }
    private struct MergeKey: Equatable {
        let window: WorkspaceWindow
        let recordVersion: UInt64
        let spanCount: Int
        let spanUnreadable: Int
        let filter: PresenterRecordFilter
        let pageCount: Int
        let pageHeld: Int
    }
    private struct UnreadableKey: Equatable {
        let lines: [PresentedUnreadableLine], damage: RecordDamage
    }
    private struct ReceiptAutoLoadKey: Equatable {
        let scope: ComputerScope
        let history: String?
        let held: Int
    }

    init(
        _ bridge: PresenterBridge,
        _ windowState: WindowState,
        _ computer: UInt64,
        _ filter: LensFilter,
        host: HostID? = nil
    ) {
        super.init(.record, bridge, windowState, computer, filter, host: host)
    }

    isolated deinit { cancel() }

    /// Ends what is being worked out. What the next `read()` needs is asked for again.
    func cancel() {
        building?.task.cancel()
        building = nil
        autoLoadedReceipt = nil
    }

    override var nothingPicked: String { "No line selected" }
    override var isCurrent: Bool { isCurrentKey }
    /// Nothing is picked until the person picks it: the newest line would move under them.
    override var selected: RowID? { picked.flatMap { rows.index(of: $0) == nil ? nil : $0 } }

    private var kinds: Set<RecordKindFilter>? { filter.kinds == RecordKindFilter.allKinds ? nil : filter.kinds }
    private var showsUnreadable: Bool { filter.kinds == [.unreadable] }

    /// Shows line `seq` of `of`, or of this computer, opening the run it is in and showing what hides it.
    func ask(for seq: UInt64, of id: UInt64? = nil) { asked = (seq, id) }

    override func forget() {
        super.forget()
        asked = nil
        unfolded = []
        autoLoadedReceipt = nil
    }

    // MARK: Reading

    override func read() {
        guard let scene else { return }
        if span?.window != scene.span.window || span?.history != scene.history {
            span = (scene.span.window, scene.history)
            if !unfolded.isEmpty { unfolded = [] }
        }
        let scopeWire: PresenterView.Scope? = if case .receipt(let s) = scene.scope { PresenterView.Scope(s) } else { nil }
        let recordFilter = filter.presenterFilter
        let page = try? bridge.recordRows(
            PresenterRecordWindow(
                computer: computer,
                scope: scopeWire,
                filter: recordFilter,
                first: 0,
                count: WorkspaceMetrics.maxSpanRows),
            on: host)

        let nextDisk = page?.disk ?? scene.span.disk
        if disk != nextDisk { disk = nextDisk }
        diskHeld = page?.held ?? scene.span.heldCount

        // The older lines of a receipt come by themselves, also after the connection or the view was away.
        if scene.scope.isLive || !scene.span.isConnected {
            autoLoadedReceipt = nil
        } else if filter.search.isEmpty, scene.span.window.isResolved,
                  disk.hasOlder, !disk.isReading, !disk.reachedStart, !disk.isUnavailable
        {
            let autoKey = ReceiptAutoLoadKey(scope: scene.scope, history: scene.history, held: diskHeld)
            if autoLoadedReceipt != autoKey {
                autoLoadedReceipt = autoKey
                reachOlder()
            }
        }

        let held = held(scene, page: page, filter: recordFilter)
        let key = RecorderKey(
            count: held.lines.count,
            firstSeq: held.lines.first?.seq,
            lastSeq: held.lines.last?.seq,
            shown: held.lines.count,
            versions: WorkspaceScoping.recordVersions(bridge: bridge, computer: computer, window: scene.span.window, on: host),
            extraVersion: bridge.recordVersion,
            history: scene.history,
            window: scene.span.window,
            pill: .all,
            search: filter.search,
            allowedKinds: kinds,
            unfoldedKeys: unfolded,
            segments: segments(scene),
            host: scene.host)
        build(key, held.lines)
        isCurrentKey = model.key == key

        if damages?.value != scene.damage { damages = (scene.damage, (damages?.generation ?? 0) + 1) }
        rows = showsUnreadable && !held.unreadable.isEmpty
            ? unreadable.page(for: UnreadableKey(lines: held.unreadable, damage: scene.damage)) { Self.rows(held.unreadable, scene.damage) }
            : RecordPage(model, scene.damage, damages?.generation ?? 0)
        count = model.key == nil ? nil : model.rows.count + held.unreadable.count
        remarks = said(scene, held)
        blank = blank(scene)
        // What is changed while it is read is not noticed as a change: it is read again at once.
        if isCurrentKey, let asked, settle(asked, scene, held) { read() }
    }

    /// Works the rows out for `key`, once. A search waits for the typing to pause.
    private func build(_ key: RecorderKey, _ lines: [RecordLine]) {
        guard key != model.key else {
            building?.task.cancel()
            building = nil
            return
        }
        guard key != building?.key else { return }
        building?.task.cancel()
        let isTyped = key.search != model.key?.search && !key.search.isEmpty
        let records: [[RecordLine]] = if key.window.isLive {
            [lines]
        } else {
            ([computer] + key.window.ancestors.map(\.computer)).compactMap { cid in
                guard let whole = try? bridge.recordRows(
                    PresenterRecordWindow(computer: cid, first: 0, count: WorkspaceMetrics.maxSpanRows),
                    on: host)
                else { return nil }
                return WorkspaceScoping.decodeRows(whole.rows, defaultComputer: cid).lines
            }
        }
        building = (key, Task { [weak self] in
            if isTyped { try? await Task.sleep(for: .milliseconds(120)) }
            guard let before = self?.model, !Task.isCancelled,
                  let next = await RecorderModel.build(
                    lines: lines, key: key, version: before.version + 1, reusing: before, held: records),
                  !Task.isCancelled
            else { return }
            self?.building = nil
            self?.model = next
        })
    }

    private func held(_ scene: WorkspaceScene, page: PresenterRecordPage?, filter: PresenterRecordFilter) -> Held {
        let span = scene.span
        let usePage = page != nil && (scene.scope.isLive || page?.receiptStatus == .cut)
        let key = MergeKey(
            window: span.window,
            recordVersion: bridge.recordVersion,
            spanCount: span.receiptLines.count,
            spanUnreadable: span.unreadable.count,
            filter: filter,
            pageCount: usePage ? (page?.rows.count ?? 0) : 0,
            pageHeld: usePage ? (page?.held ?? 0) : 0)
        return merged.value(for: key) {
            guard usePage, let page, !page.rows.isEmpty else {
                return Held(lines: span.receiptLines, unreadable: span.unreadable)
            }
            let decoded = WorkspaceScoping.decodeRows(page.rows, defaultComputer: computer)
            return Held(
                lines: Self.mergeLines(base: span.receiptLines, extra: decoded.lines),
                unreadable: Self.mergeUnreadable(base: span.unreadable, extra: decoded.unreadable))
        }
    }

    private static func mergeLines(base: [RecordLine], extra: [RecordLine]) -> [RecordLine] {
        guard !extra.isEmpty else { return base }
        guard !base.isEmpty else { return extra }
        var seen = Set(base.map(\.lineID))
        let additions = extra.filter { seen.insert($0.lineID).inserted }
        guard !additions.isEmpty else { return base }
        var scopes: [RecordScope: Int] = [:]
        for line in base where scopes[line.computer] == nil { scopes[line.computer] = scopes.count }
        for line in additions where scopes[line.computer] == nil { scopes[line.computer] = scopes.count }
        return (base + additions).sorted { (scopes[$0.computer]!, $0.seq) < (scopes[$1.computer]!, $1.seq) }
    }

    private static func mergeUnreadable(
        base: [PresentedUnreadableLine], extra: [PresentedUnreadableLine]
    ) -> [PresentedUnreadableLine] {
        guard !extra.isEmpty else { return base }
        guard !base.isEmpty else { return extra }
        var seen = Set(base.map(\.id))
        let additions = extra.filter { seen.insert($0.id).inserted }
        guard !additions.isEmpty else { return base }
        var scopes: [RecordScope: Int] = [:]
        for item in base where scopes[item.scope] == nil { scopes[item.scope] = scopes.count }
        for item in additions where scopes[item.scope] == nil { scopes[item.scope] = scopes.count }
        return (base + additions).sorted { (scopes[$0.scope]!, $0.line.position) < (scopes[$1.scope]!, $1.line.position) }
    }

    /// The headings of a receipt that starts on a computer this one was forked from.
    private func segments(_ scene: WorkspaceScene) -> [RecorderSegmentMeta] {
        let segs = scene.span.segments
        guard segs.count > 1 || !scene.span.window.ancestors.isEmpty, case .receipt(let receipt) = scene.scope else { return [] }
        let input = segs.isEmpty
            ? scene.span.window.ancestors + [PresenterReceiptSegment(
                computer: computer, name: bridge.recordName(.computer(computer), on: host),
                after: scene.span.window.afterSeq ?? 0, through: scene.span.window.throughSeq ?? 0, isCut: scene.span.isCut)]
            : segs
        let bridge = bridge, host = host
        return RecorderSegmentMeta.of(
            input,
            from: receipt.from,
            name: { bridge.recordName(.computer($0), on: host) },
            checkpoint: { id, seq in SpineBench.checkpoint(at: seq, computer: id, in: bridge, on: host) },
            forkedAt: { id in bridge.projection?.computer(id)?.parentCheckpoint })
    }

    /// The rows in view come near the oldest: more are asked from the presenter.
    func reachOlder() {
        guard bridge.connectionState(on: host).isLive, disk.hasOlder, !disk.isReading, !disk.isUnavailable else { return }
        try? bridge.readOlder(lines: Self.olderPageSize)
    }

    // MARK: Around the rows

    private func said(_ scene: WorkspaceScene, _ held: Held) -> [LensRemark] {
        let isCutAbove = scene.span.segments.contains { $0.computer != computer && $0.isCut }
        var span = scene.span
        span.unreadable = held.unreadable
        let toggle = LensAct(showsUnreadable ? "Show all" : "Show") { [filter, showsUnreadable] in
            filter.kinds = showsUnreadable ? RecordKindFilter.defaultKinds : [.unreadable]
        }
        return LensRemark.of(
            span, bridge, windowState, computer, on: host,
            isCut: (span.isCut && disk.isUnavailable) || isCutAbove,
            unreadable: toggle
        ) + [LensRemark.of(
            disk: disk, held: diskHeld, isSearch: !filter.search.isEmpty, isConnected: span.isConnected
        ) { [weak self] in self?.reachOlder() }].compactMap { $0 }
    }

    /// Why no line shows. That there is none is said only when nothing is known to be missing.
    private func blank(_ scene: WorkspaceScene) -> LensBlank? {
        guard rows.count == 0 else { return nil }
        if let state = LensBlank.of(scene.span, bridge, windowState, computer, on: host) { return state }
        if disk.isReading {
            return LensBlank(filter.search.isEmpty ? "Loading older lines" : "Searching full record on disk", isReading: true)
        }
        guard isCurrentKey else { return LensBlank(filter.search.isEmpty ? "Reading the record" : "Searching", isReading: true) }
        guard model.totalInWindow > 0 else {
            let text = if scene.span.isCut {
                "The lines of this span are older than those held in memory."
            } else if scene.span.gapCount > 0 {
                "No line was recorded in this span, and Ravine missed part of it."
            } else {
                scene.scope.isLive ? "No lines in this computer's record yet." : "No lines in this span"
            }
            return LensBlank(text, acts: disk.hasOlder ? [LensAct("Load older lines") { [weak self] in self?.reachOlder() }] : [])
        }
        let reports = Self.reports(scene, bridge, on: host), isDefault = filter.kinds == RecordKindFilter.defaultKinds
        var acts: [LensAct] = []
        if !filter.kinds.contains(.report), reports.count > 0 {
            acts.append(LensAct("Show \(WorkbenchFormat.number(reports.count)) reports") { [filter] in filter.kinds.insert(.report) })
        }
        if !filter.search.isEmpty || !isDefault { acts.append(LensAct("Reset filters") { [filter] in filter.reset() }) }
        return LensBlank(filter.search.isEmpty && isDefault && reports.count > 0 ? "No outside facts yet" : "No lines match", acts: acts)
    }

    /// How many reports the span holds, exact unless some were let go of and the engine has not counted them.
    static func reports(_ scene: WorkspaceScene, _ bridge: PresenterBridge, on host: HostID = .local) -> (count: UInt64, isApproximate: Bool) {
        if scene.scope.isLive {
            if scene.span.totalReports > 0 {
                return (scene.span.totalReports, false)
            }
            let held = UInt64(scene.span.lines.count { EpistemicClassifier.classify(recordLine: $0) == .report })
            if !scene.span.isCut { return (held, false) }
            if let meta = try? bridge.feedMeta(computer: scene.computer.id, on: host) {
                return (UInt64(meta.reports), meta.mayLackLines)
            }
            return (held, true)
        }
        return (UInt64(scene.span.receiptLines.count { EpistemicClassifier.classify(recordLine: $0) == .report }), scene.span.isCut)
    }

    // MARK: Going to a line

    /// Picks the line asked for: itself, or the oldest one held after it. A filter that hides it is let go
    /// of, one step for each time the rows are worked out. Whether the rows are to be read again.
    private func settle(_ line: (seq: UInt64, computer: UInt64?), _ scene: WorkspaceScene, _ held: Held) -> Bool {
        let wanted = RecorderModel.wanted(line.seq, of: line.computer, own: computer, in: held.lines)
        // A line held that the span does not show was not let go of.
        var isHeld = false
        if case .computer(let id) = wanted.scope {
            isHeld = (try? bridge.recordLine(computer: id, seq: wanted.seq, on: host)) != nil
        }
        let near = RecorderModel.oldestHeld(wanted, in: held.lines, unreadable: held.unreadable, isCut: scene.span.isCut && !isHeld)
        if let found = [wanted, near].first(where: { model.entry(for: $0) != nil }), !showsUnreadable {
            asked = nil
            pick(RowID(found))
            guard case .folded(let run)? = model.entry(for: found) else { return false }
            unfolded.insert(run.foldKey)
        } else if !filter.kinds.contains(.report), held.lines.contains(where: {
            [wanted, near].contains($0.lineID) && EpistemicClassifier.classify(recordLine: $0) == .report
        }) {
            filter.kinds.insert(.report)
        } else if let unread = held.unreadable.first(where: {
            $0.line.seq == line.seq && (line.computer == nil || $0.scope == wanted.scope)
        }) {
            asked = nil
            filter.text = ""
            filter.kinds = [.unreadable]
            pick(RowID(unread.id))
        } else if !filter.search.isEmpty || ![RecordKindFilter.defaultKinds, RecordKindFilter.allKinds].contains(filter.kinds) {
            filter.reset()
        } else {
            if !scene.span.isBlocked { asked = nil }
            return false
        }
        return true
    }

    private func pick(_ id: RowID) {
        picked = id
        reveals = true
    }

    /// Folds the run of the line picked, or opens it.
    func toggleFold() -> Bool {
        switch picked.flatMap({ $0.value(as: RecordLineID.self) }).flatMap(model.entry(for:)) {
        case .folded(let run)?: open(.fold(key: run.foldKey, line: run.newest.id))
        case .line(let row, _, let key?, _)?: open(.fold(key: key, line: model.newestLineID(inFoldKey: key) ?? row.id))
        default: return false
        }
        return true
    }

    override func open(_ link: WorkspaceLink) {
        switch link {
        case .fold(let key, let line):
            unfolded.formSymmetricDifference([key])
            pick(RowID(line))
        case .member(let line, let key):
            unfolded.insert(key)
            pick(RowID(line))
        default: super.open(link)
        }
    }

    // MARK: The line picked

    override func moment(of id: RowID) -> SelectedRecordTimeSpan? {
        id.value(as: RecordLineID.self).flatMap { model.selectionSpan(for: $0, fallbackComputer: computer) }
    }

    override func inspect(_ id: RowID) -> [InspectorBlock] {
        if let unread: UnreadableLineID = id.value() {
            guard let row = rows.index(of: id).map(rows.row) else { return [] }
            return [
                .head("Unreadable", detail: row.cells.first?.text ?? ""),
                .standing(.unreadable, damaged: row.damaged, "Bytes do not parse"),
                .fields([.init(name: "computer", value: bridge.recordName(unread.scope, on: host))]), .code(row.copied, language: .plain),
            ]
        }
        switch id.value(as: RecordLineID.self).flatMap(model.entry(for:)) {
        case .folded(let run)?: return inspect(run)
        case .line(let row, _, let key, let folded)?: return inspect(row, foldKey: key, folded: folded)
        default: return []
        }
    }

    private func inspect(_ run: RecorderModel.FoldedRun) -> [InspectorBlock] {
        let members = run.rows.map { member in
            InspectorBlock.Link(
                id: RowID(WorkspaceLink.member(member.id, ofFold: run.foldKey)), lead: WorkbenchFormat.number(member.id.seq),
                text: member.plainText, trail: Self.trail(member.line))
        }
        return [
            .head(WorkbenchRecordFormatter.kindColumnTitle(run.newest.row), detail: "×\(run.count) folded"),
            .fields([
                .init(name: "lines", value: "\(WorkbenchFormat.number(run.oldest.id.seq)) – \(WorkbenchFormat.number(run.newest.id.seq))"),
                .init(name: "from", value: RecorderModel.clock(ns: run.oldest.line.timeNs)),
                .init(name: "to", value: RecorderModel.clock(ns: run.newest.line.timeNs)),
                .init(name: run.isUniform ? "same" : "group", value: run.summaryText),
            ]),
            .rows("Actions", oldestFirst: [Self.act("Unfold", .fold(key: run.foldKey, line: run.newest.id), key: "Space")]),
            .rows("Lines", oldestFirst: members),
        ]
    }

    private func inspect(_ row: RecorderModel.DisplayRow, foldKey: String?, folded: Int?) -> [InspectorBlock] {
        let line = row.line, damage = scene?.damage
        let isDamaged = damage?.covers(row.id) == true, isBreak = damage?.begins(at: row.id) == true
        let other: String? = if case .computer(computer) = line.computer { nil } else { bridge.recordName(line.computer, on: host) }
        var blocks: [InspectorBlock] = [.head(
            WorkbenchRecordFormatter.kindColumnTitle(row.row),
            detail: [WorkbenchFormat.number(line.seq), other].compactMap { $0 }.joined(separator: " · "))]
        let standing: String? = switch row.kind {
        case .report: "Said by a program, not seen"
        case .gap: "Lines missing; no total is whole"
        case .unreadable: "Bytes do not parse"
        case .fact, .opinion: nil
        }
        let broken = isBreak ? "Hash chain breaks here" : isDamaged ? "After the break; not verified" : nil
        if standing != nil || broken != nil {
            blocks.append(.standing(row.kind, damaged: isDamaged, [standing, broken].compactMap { $0 }.joined(separator: ". ")))
        }
        blocks.append(.fields([
            .init(name: "time", value: RecorderModel.clock(ns: line.timeNs)),
            .init(name: "computer", value: bridge.recordName(line.computer, on: host)),
            .init(name: "is", value: line.is.rawValue),
        ]))
        func section(_ title: String, _ fields: [WorkbenchRecordFormatter.InspectorField]) {
            guard !fields.isEmpty else { return }
            blocks += [.section(title), .fields(fields.map {
                .init(name: $0.key, value: $0.value, tone: $0.isAlert ? .carmine : .ink, mono: !$0.isSans)
            })]
        }
        section("Fields", WorkbenchRecordFormatter.inspectorFields(row.row))
        let ownerId: UInt64 = if case .computer(let id) = line.computer { id } else { 0 }
        let inspected = try? bridge.recordLine(computer: ownerId, seq: line.seq, sub: 0, on: host)
        section("Opinion · unverified", WorkbenchRecordFormatter.opinionFields(for: row.row, inspected: inspected))
        let same = sameRequest(row)
        if !same.isEmpty { blocks.append(.rows("Same request", oldestFirst: same)) }
        if !line.prev.isEmpty { blocks += [.section("Chain"), .fields([.init(name: "prev", value: line.prev, tone: .ink2)])] }
        return blocks + stored(line, acts: acts(line, foldKey, folded))
    }

    /// Where the line leads. The other lenses list what Ravine saw, never a report, and a path cut to fit
    /// names no file.
    private func acts(_ line: RecordLine, _ foldKey: String?, _ folded: Int?) -> [InspectorBlock.Link] {
        var acts: [InspectorBlock.Link] = []
        if line.is == .fact {
            switch line.kind {
            case .fileChange:
                if line.fields["path_cut"]?.boolValue != true, let path = line.fields["path"]?.stringValue {
                    acts.append(Self.act("Show in Diff", .diff(path: path)))
                }
            case .hostReached:
                if let host = line.reachedHost {
                    acts += [Self.act("Show in Network", .network(host: host)), Self.act("Boundary", .boundary(host: host))]
                }
            case .modelCall, .toolCall: acts.append(Self.act("Show in Traffic", .traffic(line.lineID)))
            default: break
            }
        }
        if let foldKey, let folded {
            let newest = model.newestLineID(inFoldKey: foldKey) ?? line.lineID
            acts.append(Self.act("Fold ×\(folded)", .fold(key: foldKey, line: newest), key: "Space"))
        }
        return acts
    }

    /// The other lines of the call `row` is of, among those near it.
    private func sameRequest(_ row: RecorderModel.DisplayRow) -> [InspectorBlock.Link] {
        guard row.line.kind == .modelCall || row.line.kind == .toolCall, let call = TrafficCallKey(row.line, in: model.helperRuns),
              let shown = model.displayRow(row.id)
        else { return [] }
        let at = LatestFirstIndex.storageIndex(forDisplayRow: shown, count: model.rows.count, base: 0)
        return model.rows[max(0, at - 300)..<min(model.rows.count, at + 300)].filter {
            $0.id.scope == row.id.scope && ($0.line.kind == .modelCall || $0.line.kind == .toolCall)
                && TrafficCallKey($0.line, in: model.helperRuns) == call
        }.map { same in
            let tool = same.line.kind == .toolCall ? TrafficFactParser.tool(in: same.line.fields) : nil
            let words = [WorkbenchRecordFormatter.kindColumnTitle(same.row), same.line.fields["side"]?.stringValue, tool]
            return .init(
                id: RowID(same.id), lead: WorkbenchFormat.number(same.id.seq),
                text: words.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "), trail: Self.trail(same.line),
                isCurrent: same.id == row.id)
        }
    }

    private static func trail(_ line: RecordLine) -> String {
        let metric = WorkbenchFormat.recordMetric(for: line)
        return metric.isEmpty ? WorkbenchFormat.clock(ns: line.timeNs) : metric
    }

    /// The lines the app cannot read, the newest first, each as its bytes.
    private static func rows(_ lines: [PresentedUnreadableLine], _ damage: RecordDamage) -> [(id: RowID, row: RowContent)] {
        lines.reversed().map { line in
            let isDamaged = line.line.seq.map { damage.covers(RecordLineID(scope: line.scope, seq: $0)) } ?? false
            return (RowID(line.id), RowContent(
                kind: .unreadable, damaged: isDamaged, cells: [.init(text: line.place, width: 178, tone: .ink2, mono: false)],
                text: [.init(text: line.text, mono: true)], spoken: "\(line.place), \(line.spokenText)"))
        }
    }
}

// MARK: - Rows

/// The rows of the record as `RecorderModel` has them, each written when the table draws it.
struct RecordPage: RowPage {
    let revision: RowRevision
    private let model: RecorderModel
    private let damage: RecordDamage

    /// `damages` counts the times `damage` was another.
    init(_ model: RecorderModel, _ damage: RecordDamage, _ damages: Int) {
        self.model = model
        self.damage = damage
        revision = RowRevision(generation: [model.entriesRevision.generation, damages].hashValue, end: model.entriesRevision.end)
    }

    var count: Int { model.entries.count }

    func id(at index: Int) -> RowID {
        switch model.entries[index] {
        case .segment(let id, _, _), .day(let id, _): RowID(id)
        case .folded(let run): RowID(run.id)
        case .line(let row, _, _, _): RowID(row.id)
        }
    }

    /// A line inside a folded run is at its run.
    func index(of id: RowID) -> Int? {
        if let line: RecordLineID = id.value() { return model.entryIndex(for: line) }
        return id.value(as: String.self).flatMap { name in
            model.entries.firstIndex {
                switch $0 {
                case .segment(let id, _, _), .day(let id, _): id == name
                default: false
                }
            }
        }
    }

    func row(at index: Int) -> RowContent {
        switch model.entries[index] {
        case .segment(_, let name, let detail): return .section("Computer", detail: "\(name) · \(detail)")
        case .day(_, let ns): return .section(WorkbenchFormat.day(ns: ns))
        case .folded(let run):
            let isPlain = run.isUniform
            return line(
                run.newest, isBreak: run.rows.contains { damage.begins(at: $0.id) }, metric: run.aggregatedMetric, folds: "×\(run.count)",
                text: isPlain ? nil : [.init(text: run.summaryText, mono: run.newest.kind != .report)],
                spoken: "\(run.summaryText), folded \(run.count) lines")
        case .line(let row, let bracket, _, let folded):
            let mark: String? = switch bracket {
            case .top: "┌"
            case .mid: "│"
            case .bot: "└"
            case nil: nil
            }
            return line(
                row, isBreak: damage.begins(at: row.id), metric: WorkbenchFormat.recordMetric(for: row.line), bracket: mark,
                folds: bracket == .top ? folded.map { "×\($0) ⌄" } : nil, spoken: row.plainText)
        }
    }

    private func line(
        _ row: RecorderModel.DisplayRow, isBreak: Bool, metric: String, bracket: String? = nil, folds: String? = nil,
        text: [RowContent.Run]? = nil, spoken: String
    ) -> RowContent {
        let title = WorkbenchRecordFormatter.kindColumnTitle(row.row), clock = RecorderModel.clock(ns: row.line.timeNs)
        var content = RowContent(kind: row.kind, damaged: damage.covers(row.id), breaksChain: isBreak, spoken: "\(title), \(spoken)")
        // A run that is open is held together by a bracket in the room before the time.
        let time: [RowContent.Cell] = bracket.map { [.init(text: $0, width: 16, lead: 4), .init(text: clock, width: 104)] } ?? [.time(clock)]
        content.cells = [.seq(WorkbenchFormat.number(row.id.seq))] + time + [.kind(title)]
        content.text = text ?? WorkbenchRecordFormatter.runs(of: row.row, on: row.host, port: row.port, takenBack: row.takenBack)
        content.metrics = [folds.map { .init(text: $0, tone: .ink2) }, metric.isEmpty ? nil : .init(text: metric)].compactMap { $0 }
        return content
    }
}

extension SpineBench {
    /// The checkpoint that line `seq` of `computer` says was taken or restored; nil when it says none.
    @MainActor
    static func checkpoint(at seq: UInt64, computer: UInt64, in bridge: PresenterBridge, on host: HostID? = nil) -> UInt64? {
        guard let inspected = try? bridge.recordLine(computer: computer, seq: seq, on: host),
              case .line(let line) = inspected.row.entry,
              line.is == .fact,
              line.kind == .event(.computerCheckpoint)
        else { return nil }
        return line.fields["checkpoint"]?.uint64Value
    }
}
