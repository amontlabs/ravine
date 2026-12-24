import AppKit
import Observation
import RavineAppCore
import RavineClient

/// The record of a computer, line by line, with runs of like lines folded and a heading where the day or the
/// computer changes. `RecorderModel` works its rows out off the main actor. Older lines and matches come
/// from disk as they are asked for.
@MainActor @Observable
final class RecordLens: WorkspaceLens {
    let disk = RecordDiskBrowser()
    private(set) var model = RecorderModel.empty
    /// The runs opened, by the name each had when it was.
    private var unfolded: Set<String> = []
    /// The line another part of the app asked for, until the rows that may hold it are here.
    private var asked: (seq: UInt64, computer: UInt64?)?

    @ObservationIgnored private var building: (key: RecorderKey, task: Task<Void, Never>)?
    @ObservationIgnored private var span: (window: WorkspaceWindow, history: String?)?
    @ObservationIgnored private var synced: DiskAsk?
    @ObservationIgnored private var merged = LastValueCache<MergeKey, Held>()
    @ObservationIgnored private var unreadable = ListPages<UnreadableKey>()
    @ObservationIgnored private var damages: (value: RecordDamage, generation: Int)?
    @ObservationIgnored private(set) var isCurrentKey = false

    /// The lines of the span and those read from disk beside them, oldest first.
    private struct Held {
        let lines: [RecordLine]
        let unreadable: [PresentedUnreadableLine]
    }
    private struct MergeKey: Equatable {
        let window: WorkspaceWindow, versions: [UInt64], count: Int, unreadable: Int, extra: UInt64
    }
    private struct UnreadableKey: Equatable {
        let lines: [PresentedUnreadableLine], damage: RecordDamage
    }
    private struct DiskAsk: Equatable {
        let context: RecordDiskBrowser.Context, isMissing: Bool, before: UInt64?, isLive: Bool
    }

    init(_ store: RavineStore, _ computer: UInt64, _ filter: LensFilter) { super.init(.record, store, computer, filter) }

    isolated deinit { cancel() }

    /// Ends what is being worked out or read. What the next `read()` needs is asked for again.
    func cancel() {
        building?.task.cancel()
        building = nil
        disk.cancel()
        synced = nil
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
    }

    // MARK: Reading

    override func read() {
        guard let scene else { return }
        if span?.window != scene.span.window || span?.history != scene.history {
            span = (scene.span.window, scene.history)
            if !unfolded.isEmpty { unfolded = [] }
        }
        let missing = missing(in: scene.span)
        readDisk(scene, missing)
        let held = held(scene), log = scene.span.state?.value
        let key = RecorderKey(
            count: log?.lines.count ?? 0, firstSeq: log?.lines.first?.seq, lastSeq: log?.lines.last?.seq, shown: held.lines.count,
            versions: WorkspaceScoping.recordVersions(store: store, computer: computer, window: scene.span.window),
            extraVersion: disk.extraVersion, history: scene.history, window: scene.span.window, pill: .all, search: filter.search,
            allowedKinds: kinds, unfoldedKeys: unfolded, segments: segments(scene), host: scene.host)
        build(key, held.lines)
        isCurrentKey = model.key == key

        if damages?.value != scene.damage { damages = (scene.damage, (damages?.generation ?? 0) + 1) }
        rows = showsUnreadable && !held.unreadable.isEmpty
            ? unreadable.page(for: UnreadableKey(lines: held.unreadable, damage: scene.damage)) { Self.rows(held.unreadable, scene.damage) }
            : RecordPage(model, scene.damage, damages?.generation ?? 0)
        count = model.key == nil ? nil : model.rows.count + held.unreadable.count
        remarks = said(scene, held, isMissing: missing.isMissing)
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
        let records = ([computer] + key.window.ancestors.map(\.computer)).compactMap { store.recordsByComputer[$0]?.value?.lines }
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

    private func held(_ scene: WorkspaceScene) -> Held {
        let span = scene.span
        let key = MergeKey(
            window: span.window, versions: WorkspaceScoping.recordVersions(store: store, computer: computer, window: span.window),
            count: span.receiptLines.count, unreadable: span.unreadable.count, extra: disk.extraVersion)
        return merged.value(for: key) {
            guard !disk.extraLines.isEmpty || !disk.extraUnreadable.isEmpty else {
                return Held(lines: span.receiptLines, unreadable: span.unreadable)
            }
            return Held(
                lines: RecordDiskBrowser.merge(base: span.receiptLines, extra: disk.extraLines),
                unreadable: RecordDiskBrowser.mergeUnreadable(base: span.unreadable, extra: disk.extraUnreadable, computerId: computer))
        }
    }

    /// The headings of a receipt that starts on a computer this one was forked from.
    private func segments(_ scene: WorkspaceScene) -> [RecorderSegmentMeta] {
        let window = scene.span.window
        guard !window.ancestors.isEmpty, case .receipt(let receipt) = scene.scope else { return [] }
        return RecorderSegmentMeta.of(
            window.ancestors + [ReceiptCut.Segment(computer: computer, afterSeq: window.afterSeq, throughSeq: window.throughSeq ?? 0)],
            from: receipt.from, name: { store.recordName(.computer($0)) },
            checkpoint: { id, seq in store.recordsByComputer[id]?.value.flatMap { SpineBench.checkpoint(at: seq, in: $0) } },
            forkedAt: { store.projection?.computer($0)?.parentCheckpoint })
    }

    // MARK: Disk

    /// Whether lines the filter shows were let go of, and the line after the newest of them.
    private func missing(in span: WorkspaceSpan) -> (isMissing: Bool, before: UInt64?) {
        guard let log = span.state?.value, span.window.isResolved else { return (false, nil) }
        func dropped(_ leftOut: RecordLog.LeftOut?, _ isShown: Bool) -> UInt64? {
            guard isShown, let leftOut, log.lines.isEmpty || span.window.reaches(leftOut) else { return nil }
            return leftOut.seqs.upperBound
        }
        let facts = dropped(log.factsLeftOut, kinds.map { !$0.subtracting([.report]).isEmpty } ?? true)
        guard let last = [facts, dropped(log.reportsLeftOut, kinds?.contains(.report) ?? true)].compactMap({ $0 }).max()
        else { return (false, nil) }
        func after(_ seq: UInt64) -> UInt64? { seq == .max ? nil : seq + 1 }
        return (true, [after(last), span.window.throughSeq.flatMap(after)].compactMap { $0 }.min())
    }

    private func readDisk(_ scene: WorkspaceScene, _ missing: (isMissing: Bool, before: UInt64?)) {
        let window = scene.span.window, wanted = RecordKindFilter.diskFilter(for: kinds)
        // A window by time is after its start and up to its end; the engine reads from a start up to before an end.
        func next(_ ns: Int64) -> Int64 { ns == .max ? .max : ns + 1 }
        let context = RecordDiskBrowser.Context(
            computerId: computer, history: scene.history, afterSeq: window.bySeq ? window.afterSeq : nil,
            throughSeq: window.bySeq ? window.throughSeq : nil, sinceNs: window.bySeq ? nil : window.fromNs.map(next),
            untilNs: window.bySeq ? nil : window.toNs.flatMap { $0 == .max ? nil : $0 + 1 }, filter: wanted.filter, kinds: wanted.kinds,
            search: filter.search)
        let ask = DiskAsk(context: context, isMissing: missing.isMissing, before: missing.before, isLive: scene.span.isConnected)
        guard ask != synced else { return }
        synced = ask
        // `sync` tells a new context by the one the browser has: it is let go of here only when nothing is read.
        guard ask.isLive, window.isResolved else { return disk.clearIfContextChanged(context) }
        disk.sync(context: context, hasMissing: ask.isMissing, initialBeforeSeq: ask.before, store: store)
        // The older lines of a receipt come by themselves, also after the connection or the view was away.
        if !scene.scope.isLive, filter.search.isEmpty, disk.extraLines.isEmpty, !disk.reachedStart { disk.loadOlder(using: store) }
    }

    /// The rows in view come near the oldest: more are read.
    func reachOlder() { disk.loadOlder(using: store) }

    // MARK: Around the rows

    private func said(_ scene: WorkspaceScene, _ held: Held, isMissing: Bool) -> [LensRemark] {
        let window = scene.span.window
        let isCutAbove = window.isResolved && window.ancestors.contains { segment in
            guard let log = store.recordsByComputer[segment.computer]?.value, let leftOut = log.leftOut else { return false }
            return log.lines.isEmpty || WorkspaceWindow.seq(after: segment.afterSeq, through: segment.throughSeq).reaches(leftOut)
        }
        var span = scene.span
        span.unreadable = held.unreadable
        let toggle = LensAct(showsUnreadable ? "Show all" : "Show") { [filter, showsUnreadable] in
            filter.kinds = showsUnreadable ? RecordKindFilter.defaultKinds : [.unreadable]
        }
        return LensRemark.of(span, store, computer, isCut: (isMissing && disk.diskUnavailable) || isCutAbove, unreadable: toggle)
            + [LensRemark.of(disk, store, isConnected: span.isConnected)].compactMap { $0 }
    }

    /// Why no line shows. That there is none is said only when nothing is known to be missing.
    private func blank(_ scene: WorkspaceScene) -> LensBlank? {
        guard rows.count == 0 else { return nil }
        if let state = LensBlank.of(scene.span, store, computer) { return state }
        if disk.isSearchingDisk { return LensBlank("Searching full record on disk", isReading: true) }
        if disk.isLoadingOlder { return LensBlank("Loading older lines", isReading: true) }
        guard isCurrentKey else { return LensBlank(filter.search.isEmpty ? "Reading the record" : "Searching", isReading: true) }
        guard model.totalInWindow > 0 else {
            let text = if scene.span.isCut {
                "The lines of this span are older than those held in memory."
            } else if scene.span.gapCount > 0 {
                "No line was recorded in this span, and Ravine missed part of it."
            } else {
                scene.scope.isLive ? "No lines in this computer's record yet." : "No lines in this span"
            }
            return LensBlank(text, acts: disk.canLoadMore ? [LensAct("Load older lines") { [weak self] in self?.reachOlder() }] : [])
        }
        let reports = Self.reports(scene, store), isDefault = filter.kinds == RecordKindFilter.defaultKinds
        var acts: [LensAct] = []
        if !filter.kinds.contains(.report), reports.count > 0 {
            acts.append(LensAct("Show \(WorkbenchFormat.number(reports.count)) reports") { [filter] in filter.kinds.insert(.report) })
        }
        if !filter.search.isEmpty || !isDefault { acts.append(LensAct("Reset filters") { [filter] in filter.reset() }) }
        return LensBlank(filter.search.isEmpty && isDefault && reports.count > 0 ? "No outside facts yet" : "No lines match", acts: acts)
    }

    /// How many reports the span holds, exact unless some were let go of and the engine has not counted them.
    static func reports(_ scene: WorkspaceScene, _ store: RavineStore) -> (count: UInt64, isApproximate: Bool) {
        if scene.scope.isLive, let log = scene.span.state?.value {
            guard log.reportsLeftOut != nil else { return (UInt64(log.visibleReportCount), false) }
            if let all = store.recordStatsByComputer[scene.computer.id] { return (all.reportCount, false) }
            return (UInt64(log.visibleReportCount), true)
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
        if case .computer(let id) = wanted.scope { isHeld = store.recordsByComputer[id]?.value?.holds(seq: wanted.seq) == true }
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
            if !WorkspaceRecordState.blocks(scene.span) { asked = nil }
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

    /// The matcher's opinions of the line in the inspector are read on as its record grows.
    override func follow() -> [Task<Void, Never>] {
        struct Asked: Equatable, Sendable { let computer: UInt64, version: UInt64, line: RecordLineID?, epoch: UInt64 }
        return [followTask { [store, computer, weak self] in
            let line = self?.shownLine
            let of: UInt64 = if case .computer(let id)? = line?.computer { id } else { computer }
            return Asked(computer: of, version: store.recordVersion(of: of), line: line?.lineID, epoch: store.epoch)
        } _: { [store, weak self] asked in
            if let line = self?.shownLine { await store.readOpinions(computer: asked.computer, about: line) }
        }]
    }

    private var shownLine: RecordLine? {
        guard case .line(let row, _, _, _)? = picked?.value(as: RecordLineID.self).flatMap(model.entry(for:)) else { return nil }
        return row.line
    }

    override func inspect(_ id: RowID) -> [InspectorBlock] {
        if let unread: UnreadableLineID = id.value() {
            guard let row = rows.index(of: id).map(rows.row) else { return [] }
            return [
                .head("Unreadable", detail: row.cells.first?.text ?? ""),
                .standing(.unreadable, damaged: row.damaged, "Bytes do not parse"),
                .fields([.init(name: "computer", value: store.recordName(unread.scope))]), .code(row.copied, language: .plain),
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
        let other: String? = if case .computer(computer) = line.computer { nil } else { store.recordName(line.computer) }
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
            .init(name: "time", value: RecorderModel.clock(ns: line.timeNs)), .init(name: "computer", value: store.recordName(line.computer)),
            .init(name: "is", value: line.is.rawValue),
        ]))
        func section(_ title: String, _ fields: [WorkbenchRecordFormatter.InspectorField]) {
            guard !fields.isEmpty else { return }
            blocks += [.section(title), .fields(fields.map {
                .init(name: $0.key, value: $0.value, tone: $0.isAlert ? .carmine : .ink, mono: !$0.isSans)
            })]
        }
        section("Fields", WorkbenchRecordFormatter.inspectorFields(row.row))
        section("Opinion · unverified", WorkbenchRecordFormatter.opinionFields(for: row.row, held: store.opinionsByComputer))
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
        content.text = text ?? Self.words(of: row)
        content.metrics = [folds.map { .init(text: $0, tone: .ink2) }, metric.isEmpty ? nil : .init(text: metric)].compactMap { $0 }
        return content
    }

    // MARK: Words

    // A font never changes once it is made.
    private nonisolated(unsafe) static let sans = RavineFonts.nsFont(size: 12.5), medium = RavineFonts.nsFont(size: 12.5, weight: .medium)
    private nonisolated(unsafe) static let slanted = RavineFonts.nsFont(size: 12.5, italic: true), mono = RavineFonts.monoNSFont(size: 12)
    private static let palette = Palette(scheme: .dark)
    private static let tones: [(CGColor, RowContent.Tone)] = [
        (palette.nsInk.cgColor, .ink), (palette.nsInk2.cgColor, .ink2), (palette.nsInk3.cgColor, .ink3), (palette.nsCarmine.cgColor, .carmine),
    ]

    /// The words of a line with what each stretch of them is, read off the text the formatter sets in type.
    private static func words(of row: RecorderModel.DisplayRow) -> [RowContent.Run] {
        let said = WorkbenchRecordFormatter.attributedSummary(
            row.row, on: row.host, port: row.port, takenBack: row.takenBack, sans: sans, sansMedium: medium, sansItalic: slanted,
            mono: mono, palette: palette)
        var runs: [RowContent.Run] = []
        said.enumerateAttributes(in: NSRange(location: 0, length: said.length)) { set, range, _ in
            let font = set[NSAttributedString.Key(kCTFontAttributeName as String)] as? NSFont
            let color = set[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] as CFTypeRef?
            runs.append(.init(
                text: said.attributedSubstring(from: range).string,
                tone: tones.first { tone in color.map { CFEqual($0, tone.0) } ?? false }?.1 ?? .ink, mono: font == mono, medium: font == medium))
        }
        return runs
    }
}

extension SpineBench {
    /// The checkpoint that line `seq` of `log` says was taken or restored; nil when it says none.
    nonisolated static func checkpoint(at seq: UInt64, in log: RecordLog) -> UInt64? {
        let lines = log.lines
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].seq < seq { low = middle + 1 } else { high = middle }
        }
        guard low < lines.count, lines[low].seq == seq, lines[low].is == .fact, lines[low].kind == .event(.computerCheckpoint) else { return nil }
        return lines[low].fields["checkpoint"]?.uint64Value
    }
}
