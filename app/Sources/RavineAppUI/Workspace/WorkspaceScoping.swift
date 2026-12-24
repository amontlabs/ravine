import Foundation
import RavineAppCore
import RavineClient

enum WorkspaceMetrics {
    static let recordRefresh: Duration = .seconds(2)
}

/// Memoizes one shared `WorkspaceSpan` per `(computerId, scope, logVersions, checkpoints, receipt)` so `ComputerWorkspaceView`, `WorkspaceLensCountCache`, and the active lens share a single slice.
@MainActor
final class WorkspaceSpanCache {
    struct StateStamp: Equatable {
        let isLoading: Bool
        let hasValue: Bool
        let errorMessage: String?
        let unsupportedReason: String?
    }

    struct Key: Equatable {
        let computerId: UInt64
        let scope: ComputerScope
        let epoch: UInt64
        let isConnected: Bool
        let chainIds: [UInt64]
        let recordVersions: [UInt64]
        let grainVersion: UInt64
        let unreadableCounts: [Int]
        let checkpoints: [[CheckpointRow]]
        let recordStamps: [StateStamp]
        let checkpointStamps: [StateStamp]
        let receiptStamp: StateStamp?
        let receipt: ReceiptDetail?
    }

    private let cache = LastValueCache<Key, WorkspaceSpan>()

    static func stamp<T>(_ state: LoadState<T>?) -> StateStamp {
        StateStamp(
            isLoading: state?.isLoading == true,
            hasValue: state?.value != nil,
            errorMessage: state?.error?.readMessage,
            unsupportedReason: state?.unsupportedReason)
    }

    static func makeKey(store: RavineStore, computerId: UInt64, scope: ComputerScope) -> Key {
        let chain = scope.isLive
            ? [computerId]
            : (ReceiptCut.ancestors(of: computerId, store: store) + [computerId])
        let rKey: ReceiptKey? = if case .receipt(let s) = scope {
            WorkspaceScoping.receiptKey(computer: computerId, span: s)
        } else {
            nil
        }
        return Key(
            computerId: computerId,
            scope: scope,
            epoch: store.epoch,
            isConnected: store.connectionState.isLive,
            chainIds: chain,
            recordVersions: chain.map { store.recordVersion(of: $0) },
            grainVersion: store.feed(computerId).grainVersion,
            unreadableCounts: chain.map { store.recordsByComputer[$0]?.value?.unreadable.count ?? 0 },
            checkpoints: chain.map { store.checkpointsByComputer[$0]?.value ?? [] },
            recordStamps: chain.map { stamp(store.recordsByComputer[$0]) },
            checkpointStamps: chain.map { stamp(store.checkpointsByComputer[$0]) },
            receiptStamp: rKey.map { stamp(store.receiptDetailCache[$0]) },
            receipt: rKey.flatMap { store.receiptDetailCache[$0]?.value })
    }

    func resolve(store: RavineStore, computerId: UInt64, scope: ComputerScope, receiptShown: Bool = true) -> WorkspaceSpan {
        cache.value(for: Self.makeKey(store: store, computerId: computerId, scope: scope)) {
            WorkspaceScoping.span(store: store, computer: computerId, scope: scope, receiptShown: receiptShown)
        }
    }
}

/// The counts of the lenses not on screen, read from the lines of the span in one pass and kept until those lines, or the diff counted, may have changed. Reading a record again without finding a new line, as the live poll does every two seconds, keeps them.
@MainActor
final class WorkspaceLensCountCache {
    private struct Key: Equatable {
        let window: WorkspaceWindow
        let recordVersions: [UInt64]
        let unreadableCount: Int
        let includeReports: Bool
        let diffRowCount: Int?
        /// The checkpoints Diff compares live, and the versions of the records their span is read from,
        /// while their diff is not read.
        let compared: ReceiptSpan?
        let comparedVersions: [UInt64]
    }

    private var cachedKey: Key?
    private var cachedCounts = LensCounts()

    func counts(store: RavineStore, computerId: UInt64, scope: ComputerScope, span: WorkspaceSpan, includeReports: Bool = false) -> LensCounts {
        let pair = ReceiptWay(store: store, computer: computerId).compared(scope)
        // Live with no two checkpoints to compare, the Diff lens lists nothing.
        let diffRowCount = pair == nil && scope.isLive
            ? 0 : pair.flatMap { store.diffCache[DiffKey(computer: computerId, from: $0.from, to: $0.to)]?.value?.rows.count }
        let compared = scope.isLive && diffRowCount == nil ? pair.map { ReceiptSpan(from: $0.from, to: $0.to) } : nil
        let key = Key(
            window: span.window,
            recordVersions: WorkspaceScoping.recordVersions(store: store, computer: computerId, window: span.window),
            unreadableCount: span.unreadable.count,
            includeReports: includeReports,
            diffRowCount: diffRowCount,
            compared: compared,
            comparedVersions: compared == nil ? [] : (ReceiptCut.ancestors(of: computerId, store: store) + [computerId]).map(store.recordVersion))
        if cachedKey == key { return cachedCounts }

        let lines = span.receiptLines
        var hosts = Set<String>()
        var visibleRecordCount = 0
        for line in lines {
            if includeReports || line.is != .report { visibleRecordCount += 1 }
            guard line.is == .fact else { continue }
            switch line.kind {
            case .hostReached:
                if let host = line.reachedHost {
                    hosts.insert(host)
                }
            default:
                break
            }
        }
        let next = LensCounts(
            record: visibleRecordCount + span.unreadable.count,
            diff: diffRowCount ?? Self.filesChanged(in: compared.map {
                WorkspaceScoping.span(store: store, computer: computerId, scope: .receipt($0), receiptShown: false)
            } ?? span),
            network: hosts.count,
            traffic: TrafficConversation.callCount(lines))
        cachedKey = key
        cachedCounts = next
        return next
    }

    /// How many files the record says changed in `span`, for a diff that is not read; nil when lines of
    /// the span are not held.
    private static func filesChanged(in span: WorkspaceSpan) -> Int? {
        guard span.isRead, span.window.isResolved, !span.isCut else { return nil }
        let paths = span.receiptLines.lazy.filter { $0.is == .fact && $0.kind == .fileChange }
            .compactMap { $0.fields["path"]?.stringValue }.filter { !$0.isEmpty }
        return Set(paths.map(FilePath.init)).count
    }
}

/// What a one-shot read is keyed on: the thing read, the connection it is read on, and the person's
/// asking to try again.
struct WorkspaceReload<ID: Hashable>: Hashable {
    let id: ID
    let epoch: UInt64
    let isLive: Bool
    let triesAgain: UInt64

    @MainActor
    init(id: ID, store: RavineStore) {
        self.id = id
        triesAgain = store.triesAgain
        epoch = store.epoch
        isLive = store.connectionState.isLive
    }
}

/// The lines a lens shows: all of them live, or those of a receipt.
struct WorkspaceWindow: Hashable, Sendable {
    /// Exact bounds by line number, when the lines of both checkpoints are held.
    let afterSeq: UInt64?
    let throughSeq: UInt64?
    let bySeq: Bool
    /// Bounds by time otherwise: after `fromNs`, up to and with `toNs`.
    let fromNs: Int64?
    let toNs: Int64?
    /// False while the bounds of the receipt are not read yet: nothing is shown as in the receipt until they are.
    let isResolved: Bool
    /// For a receipt that starts on a computer this one was forked from: the lines of each computer on the way, oldest first, which come before this computer's own.
    var ancestors: [ReceiptCut.Segment] = []
    /// This computer's own lines of a receipt cut from its record.
    var own: ReceiptCut.Segment?

    static let live = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: true)
    static let unresolved = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: false)

    static func seq(after: UInt64?, through: UInt64) -> WorkspaceWindow {
        WorkspaceWindow(afterSeq: after, throughSeq: through, bySeq: true, fromNs: nil, toNs: nil, isResolved: true)
    }

    /// The window of a receipt cut from the records held: this computer's segment, and those of the computers above it.
    static func cut(_ cut: ReceiptCut) -> WorkspaceWindow? {
        guard let own = cut.segments.last else { return nil }
        var window = seq(after: own.afterSeq, through: own.throughSeq)
        window.ancestors = Array(cut.segments.dropLast())
        window.own = own
        return window
    }

    static func time(from: Int64?, to: Int64) -> WorkspaceWindow {
        WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: from, toNs: to, isResolved: true)
    }

    var isLive: Bool { self == .live }

    func contains(_ line: RecordLine) -> Bool {
        guard isResolved else { return false }
        if bySeq {
            if let afterSeq, line.seq <= afterSeq { return false }
            if let throughSeq, line.seq > throughSeq { return false }
            return true
        }
        if let fromNs, line.timeNs <= fromNs { return false }
        if let toNs, line.timeNs > toNs { return false }
        return true
    }

    /// Whether lines left out of a record may lie in the window.
    func reaches(_ leftOut: RecordLog.LeftOut) -> Bool {
        if isLive { return true }
        if bySeq {
            return (afterSeq ?? 0) < leftOut.seqs.upperBound && (throughSeq.map { leftOut.seqs.lowerBound <= $0 } ?? true)
        }
        return (fromNs.map { $0 < leftOut.times.upperBound } ?? true) && (toNs.map { leftOut.times.lowerBound <= $0 } ?? true)
    }
}

/// Everything a lens needs to say what it shows of a span: the lines in it, whether the record is read, and whether Ravine knows it misses something there.
struct WorkspaceSpan {
    let window: WorkspaceWindow
    /// This computer's record lines in the window, oldest first.
    let lines: [RecordLine]
    /// Every line of the span, oldest first: for a receipt that starts on a computer this one was forked from, the lines of each computer on the way, then this computer's.
    let receiptLines: [RecordLine]
    let state: LoadState<RecordLog>?
    /// Lines of the span are among those left out of the 10,000 the app holds.
    let isCut: Bool
    /// Gap lines in the window, and gaps of the receipt read.
    var gapCount: Int
    /// The lines in the span the app cannot read, oldest first: shown apart from every kind.
    var unreadable: [PresentedUnreadableLine] = []
    /// A computer this one was forked from whose lines the receipt holds, and whose record is not read.
    var notRead: UInt64?
    /// How many facts the receipt read left out, when it left any out: the record shown may then lack what the receipt holds, so an empty list says nothing about what the record holds.
    let receiptLeftOut: Int?
    let isConnected: Bool
    /// The receipt shown, when the lens shows one.
    let receiptKey: ReceiptKey?
    /// The computers whose checkpoints and records bound the receipt: this one, and those it was forked from that are still there.
    let boundsComputers: [UInt64]
    /// While the bounds are not known: why, once nothing that could find them is being read.
    let boundsProblem: String?

    var isRead: Bool { state?.value != nil }
    /// There is nothing to show of it: the record is not read, or what bounds the receipt is not known.
    var isBlocked: Bool { !isRead || !window.isResolved }
    /// Why the record could not be read again: its lines are those of the last read that worked.
    var staleError: RavineError? { isRead ? state?.error : nil }
    var error: RavineError? { isRead ? nil : state?.error }
    var unsupportedReason: String? { isRead ? nil : state?.unsupportedReason }
}

/// Reads what a scope covers from what the store holds.
@MainActor
enum WorkspaceScoping {
    static func receiptKey(computer: UInt64, span: ReceiptSpan) -> ReceiptKey {
        if let from = span.from { return .between(computer: computer, from: from, to: span.to) }
        return .receipt(span.to)
    }

    /// A computer's checkpoints, oldest first.
    static func sortedCheckpoints(store: RavineStore, computer: UInt64) -> [CheckpointRow] {
        (store.checkpointsByComputer[computer]?.value ?? []).sorted { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }
    }

    /// A checkpoint of any computer read, such as the base checkpoint of a fork.
    static func checkpoint(_ id: UInt64, store: RavineStore) -> CheckpointRow? {
        for state in store.checkpointsByComputer.values {
            if let row = state.value?.first(where: { $0.id == id }) { return row }
        }
        return nil
    }

    /// The bounds of a receipt: from the lines of its checkpoints when they are held, as the engine cuts it, across the computers it was forked from; else from the engine's own times for it; else from its checkpoints' times.
    static func window(store: RavineStore, computer: UInt64, scope: ComputerScope) -> WorkspaceWindow {
        guard case .receipt(let span) = scope else { return .live }
        if case .cut(let cut) = ReceiptCut.of(span: span, computer: computer, store: store), let window = WorkspaceWindow.cut(cut) {
            return window
        }
        if let summary = store.receiptDetailCache[receiptKey(computer: computer, span: span)]?.value?.summary {
            return .time(from: summary.from == nil ? nil : summary.startedNs, to: summary.endedNs)
        }
        guard let to = checkpoint(span.to, store: store) else { return .unresolved }
        guard let fromId = span.from ?? ReceiptWay(store: store, computer: computer).start(of: span.to) else {
            return .time(from: nil, to: to.createdAtNs)
        }
        guard let from = checkpoint(fromId, store: store) else { return .unresolved }
        return .time(from: from.createdAtNs, to: to.createdAtNs)
    }

    /// Reads the records a receipt's cut needs and does not hold: those of the computers it was forked from, for a span that starts on one of them, dropped ones too, whose records the engine keeps.
    static func loadRecordsOfCut(store: RavineStore, computer: UInt64, span: ReceiptSpan) async {
        var asked = Set<UInt64>()
        while !Task.isCancelled, store.connectionState.isLive,
              case .needsRecord(let c) = ReceiptCut.of(span: span, computer: computer, store: store),
              asked.insert(c).inserted {
            await store.loadRecords(computer: c)
        }
    }

    /// Reads a receipt, and after it the records its lines are in: what the receipt no longer waits for
    /// is then among the lines held.
    static func readReceipt(_ key: ReceiptKey, store: RavineStore, computer: UInt64, span: ReceiptSpan) async {
        await store.readReceiptUntilWhole(key) {
            await loadRecordsOfCut(store: store, computer: computer, span: span)
            await readRecordsOfCutOn(store: store, computer: computer, span: span)
        }
    }

    /// Reads on the record of each computer whose lines the receipt holds.
    static func readRecordsOfCutOn(store: RavineStore, computer: UInt64, span: ReceiptSpan) async {
        var computers = [computer]
        if case .cut(let cut) = ReceiptCut.of(span: span, computer: computer, store: store) {
            for segment in cut.segments where !computers.contains(segment.computer) { computers.append(segment.computer) }
        }
        for c in computers {
            guard !Task.isCancelled, store.connectionState.isLive else { return }
            await store.loadRecords(computer: c)
        }
    }

    /// `receiptShown`: the receipt strip is on screen and reads the receipt of `scope`.
    static func span(store: RavineStore, computer: UInt64, scope: ComputerScope, receiptShown: Bool = true) -> WorkspaceSpan {
        let state = store.recordsByComputer[computer]
        let window = window(store: store, computer: computer, scope: scope)
        let own = withoutMarks(slice(state?.value, window: window))
        let receiptLines: [RecordLine]
        if window.isLive {
            receiptLines = own
        } else if let segment = window.own, !window.ancestors.isEmpty {
            receiptLines = withoutMarks(ReceiptCut.lines(of: window.ancestors + [segment]) { store.recordsByComputer[$0]?.value })
        } else {
            receiptLines = own
        }
        let feed = store.feed(computer)
        var gaps: Int
        if window.isLive, feed.grainVersion > 0 {
            gaps = feed.grain.gapTimes.count
        } else {
            gaps = receiptLines.reduce(0) { $0 + (EpistemicClassifier.classify(recordLine: $1) == .gap ? 1 : 0) }
        }
        var leftOut: Int?
        if case .receipt(let span) = scope,
           let presentation = store.receiptPresentation(receiptKey(computer: computer, span: span)) {
            let facts = WorkspaceReceiptFacts(presentation)
            // The receipt's gaps cover lines the app may not hold; the larger count stands.
            gaps = max(gaps, facts.gapCount)
            leftOut = facts.leftOut
        }
        let cut = isCut(
            own: state?.value, window: window,
            ancestors: window.ancestors.map { ($0, store.recordsByComputer[$0.computer]?.value) })
        var key: ReceiptKey?
        var boundsComputers = [computer]
        var problem: String?
        if case .receipt(let receiptSpan) = scope {
            let receiptKey = receiptKey(computer: computer, span: receiptSpan)
            key = receiptKey
            boundsComputers += ReceiptCut.ancestors(of: computer, store: store).filter { store.projection?.computer($0) != nil }
            if !window.isResolved {
                problem = boundsProblem(
                    store: store, key: receiptKey, computers: boundsComputers, record: state, receiptShown: receiptShown)
            }
        }
        var span = WorkspaceSpan(
            window: window, lines: own, receiptLines: receiptLines, state: state, isCut: cut, gapCount: gaps,
            receiptLeftOut: leftOut, isConnected: store.connectionState.isLive,
            receiptKey: key, boundsComputers: boundsComputers, boundsProblem: problem)
        span.unreadable = unreadable(store: store, computer: computer, window: window)
        // Until it is read, the lines shown are this computer's alone.
        if case .receipt(let receiptSpan) = scope, !window.bySeq,
           case .needsRecord(let above) = ReceiptCut.of(span: receiptSpan, computer: computer, store: store), above != computer {
            span.notRead = above
        }
        return span
    }

    /// The lines of the window the app cannot read, oldest first, those of the computers on the way first, as `lines` orders the lines read.
    static func unreadable(store: RavineStore, computer: UInt64, window: WorkspaceWindow) -> [PresentedUnreadableLine] {
        guard window.isResolved else { return [] }
        func held(_ c: UInt64) -> RecordLog? { store.recordsByComputer[c]?.value }
        func shown(_ lines: [UnreadableRecordLine], _ c: UInt64) -> [PresentedUnreadableLine] {
            lines.map { PresentedUnreadableLine($0, scope: .computer(c)) }
        }
        guard let own = held(computer) else { return [] }
        if window.isLive { return shown(own.unreadable, computer) }
        let above = window.ancestors.flatMap { segment in
            shown(held(segment.computer)?.unreadable(after: segment.afterSeq, through: segment.throughSeq) ?? [], segment.computer)
        }
        let mine = window.bySeq
            ? own.unreadable(after: window.afterSeq, through: window.throughSeq)
            : own.unreadable(fromNs: window.fromNs, toNs: window.toNs)
        return above + shown(mine, computer)
    }

    /// Whether lines of the window may be among those left out, of this computer's record or of that of a computer on the way.
    static func isCut(
        own: RecordLog?, window: WorkspaceWindow, ancestors: [(segment: ReceiptCut.Segment, log: RecordLog?)]
    ) -> Bool {
        if let log = own, let leftOut = log.leftOut, window.isResolved {
            if log.lines.isEmpty || window.reaches(leftOut) { return true }
        }
        for (segment, log) in ancestors {
            guard let log, let leftOut = log.leftOut else { continue }
            if log.lines.isEmpty { return true }
            if WorkspaceWindow.seq(after: segment.afterSeq, through: segment.throughSeq).reaches(leftOut) { return true }
        }
        return false
    }

    /// Why a receipt's bounds are not known, or nil while something that could give them is still being read: the receipt, the record, or the checkpoints of its computers.
    private static func boundsProblem(
        store: RavineStore, key: ReceiptKey, computers: [UInt64], record: LoadState<RecordLog>?, receiptShown: Bool
    ) -> String? {
        guard store.connectionState.isLive else { return store.connectionState.userMessage }
        let receipt = store.receiptDetailCache[key]
        if let error = receipt?.error { return store.readText(error) }
        if let reason = receipt?.unsupportedReason { return reason }
        // Not asked yet counts as being read only when the strip is there to ask for it. Only a
        // first read counts: one read again after an answer or a failure is the live poll, every
        // two seconds, and counting it would make the alert come and go.
        let reading = (receipt == nil && receiptShown) || receipt?.isLoading == true
            || record.map(Self.isFirstRead) == true
            || computers.contains { store.checkpointsByComputer[$0].map(Self.isFirstRead) == true }
            || computers.contains { store.recordsByComputer[$0].map(Self.isFirstRead) == true }
        if reading { return nil }
        return "The bounds of this receipt are not known: Ravine has not read the checkpoints it names."
    }

    private static func isFirstRead<Value>(_ state: LoadState<Value>) -> Bool {
        state.isLoading && state.value == nil && state.error == nil && state.unsupportedReason == nil
    }

    /// `lines` without the marks Ravine writes to itself (`RecordLine.isMomentMark`).
    static func withoutMarks(_ lines: [RecordLine]) -> [RecordLine] {
        lines.contains(where: \.isMomentMark) ? lines.filter { !$0.isMomentMark } : lines
    }

    /// The lines of `log` in `window`, oldest first. Lines are held in `seq` order, so bounds by `seq` are searched for; the clock can go back between two lines, so bounds by time are checked line by line.
    static func slice(_ log: RecordLog?, window: WorkspaceWindow) -> [RecordLine] {
        guard let log else { return [] }
        let lines = log.lines
        if window.isLive { return lines }
        guard window.isResolved, !lines.isEmpty else { return [] }
        if let own = window.own { return Array(log.lines(in: own)) }
        if window.bySeq {
            let lo = window.afterSeq.map { upperBoundSeq(lines, after: $0) } ?? 0
            let hi = window.throughSeq.map { upperBoundSeq(lines, after: $0) } ?? lines.count
            return lo < hi ? Array(lines[lo..<hi]) : []
        }
        return lines.filter(window.contains)
    }

    private static func upperBoundSeq(_ lines: [RecordLine], after target: UInt64) -> Int {
        var lo = 0
        var hi = lines.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if lines[mid].seq <= target { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// The versions of the records the lines of `window` are read from, in the order of those lines: they change whenever those lines may, and reading them costs nothing per line.
    static func recordVersions(store: RavineStore, computer: UInt64, window: WorkspaceWindow) -> [UInt64] {
        let own = store.recordVersion(of: computer)
        if window.isLive { return [own] }
        return window.ancestors.map { store.recordVersion(of: $0.computer) } + [own]
    }
}

/// What a lens shows next to a span total when lines may be missing: `gap` only when Ravine recorded a gap, and `partial` when lines are missing for another reason (older lines past the app's limit, unreadable lines, or receipt facts left out).
enum SpanWholenessBadge: Equatable, Sendable {
    case gap
    case partial

    static func of(_ whole: SpanWholeness) -> SpanWholenessBadge? {
        if whole.gapCount > 0 { return .gap }
        if whole.mayLackLines { return .partial }
        return nil
    }

    var text: String {
        switch self {
        case .gap: "gap"
        case .partial: "partial"
        }
    }

    static func help(for whole: SpanWholeness) -> String? {
        switch of(whole) {
        case nil:
            return nil
        case .gap:
            return "Ravine missed part of this span, so this total may be short"
        case .partial:
            var parts: [String] = []
            if whole.isCut { parts.append("older lines are past what the app holds") }
            if whole.unreadableCount > 0 {
                parts.append(whole.unreadableCount == 1 ? "1 line is unreadable" : "\(whole.unreadableCount) lines are unreadable")
            }
            if whole.receiptLeftOut != nil { parts.append("some receipt facts were left out") }
            if whole.isStale { parts.append("the record could not be read again") }
            if whole.lacksRecord { parts.append("the record of a computer it was forked from is not read") }
            if parts.isEmpty { return "This total may be short" }
            return "Partial total: \(parts.joined(separator: "; "))"
        }
    }
}

extension OperationKind {
    var workspaceBusyTitle: String {
        switch self {
        case .setup: "Setting up"
        case .start: "Starting"
        case .stop: "Stopping"
        case .pause: "Pausing"
        case .resume: "Resuming"
        case .drop: "Dropping"
        case .setMode: "Changing network mode"
        case .allowHost: "Allowing host"
        case .revokeHost: "Revoking host"
        case .readHost: DesignCopy.Progress.read
        case .unreadHost: DesignCopy.Progress.unread
        case .attachSecret: "Attaching secret"
        case .detachSecret: "Detaching secret"
        case .deleteSecret: "Deleting secret"
        case .createCheckpoint: "Taking checkpoint"
        case .restoreCheckpoint: "Restoring checkpoint"
        case .fork: "Forking"
        case .openLink: "Opening link"
        case .openPort: "Opening port"
        case .closePort: "Closing port"
        case .changeRules: "Changing rules"
        case .answerAsk: DesignCopy.Progress.answerAsk
        case .installExtension: "Installing extension"
        case .disableExtension: "Disabling extension"
        case .enableExtension: "Enabling extension"
        case .importFiles: DesignCopy.Progress.importFiles
        case .grantService: DesignCopy.Progress.grantService
        case .revokeService: DesignCopy.Progress.revokeService
        }
    }
}
