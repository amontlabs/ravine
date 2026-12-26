import Foundation
import RavineAppCore
import RavineClient

enum WorkspaceMetrics {
    static let recordRefresh: Duration = .seconds(2)
    static let maxSpanRows: UInt32 = 100_000
    static let recordLimitText = "the newest 10,000 lines, up to 64 MiB, with older reports left out before facts"
}

/// Memoizes one shared `WorkspaceSpan` per `(computerId, host, scope, versions, receiptShown)` so
/// `WorkspaceView`, `WorkspaceLensCountCache`, and the active lens share a single read from `PresenterBridge`.
@MainActor
final class WorkspaceSpanCache {
    struct Key: Equatable {
        let computerId: UInt64
        let host: HostID
        let scope: ComputerScope
        let history: String?
        let isConnected: Bool
        let recordVersion: UInt64
        let auxVersion: UInt64
        let receiptShown: Bool
    }

    private let cache = LastValueCache<Key, WorkspaceSpan>()

    static func makeKey(
        bridge: PresenterBridge,
        computerId: UInt64,
        scope: ComputerScope,
        on host: HostID? = nil,
        receiptShown: Bool = true
    ) -> Key {
        let target = host ?? bridge.shownHost ?? .local
        let history = (target == bridge.shownHost ? bridge.projection?.history : nil) ?? bridge.host(target)?.history
        return Key(
            computerId: computerId,
            host: target,
            scope: scope,
            history: history,
            isConnected: bridge.connectionState(on: target).isLive,
            recordVersion: bridge.recordVersion,
            auxVersion: bridge.auxVersion,
            receiptShown: receiptShown)
    }

    func resolve(
        bridge: PresenterBridge,
        computerId: UInt64,
        scope: ComputerScope,
        on host: HostID? = nil,
        receiptShown: Bool = true
    ) -> WorkspaceSpan {
        cache.value(for: Self.makeKey(bridge: bridge, computerId: computerId, scope: scope, on: host, receiptShown: receiptShown)) {
            WorkspaceScoping.span(bridge: bridge, computer: computerId, scope: scope, on: host, receiptShown: receiptShown)
        }
    }
}

/// The counts of the lenses not on screen, read from the lines of the span in one pass and kept until
/// those lines, or the diff counted, may have changed.
@MainActor
final class WorkspaceLensCountCache {
    private struct Key: Equatable {
        let computerId: UInt64
        let host: HostID
        let window: WorkspaceWindow
        let recordVersion: UInt64
        let auxVersion: UInt64
        let unreadableCount: Int
        let includeReports: Bool
        let diffRowCount: Int?
        let compared: ReceiptSpan?
    }

    private var cachedKey: Key?
    private var cachedCounts = LensCounts()

    func counts(
        bridge: PresenterBridge,
        computerId: UInt64,
        scope: ComputerScope,
        span: WorkspaceSpan,
        on host: HostID? = nil,
        includeReports: Bool = false
    ) -> LensCounts {
        let target = host ?? bridge.shownHost ?? .local
        let pair = ReceiptWay(bridge: bridge, computer: computerId, segments: span.segments, on: target).compared(scope)
        // Live with no two checkpoints to compare, the Diff lens lists nothing.
        let diffRowCount: Int? = if pair == nil && scope.isLive {
            0
        } else if let pair {
            (try? bridge.diff(DiffKey(computer: computerId, from: pair.from, to: pair.to), on: target).value?.rows.count)
        } else {
            nil
        }
        let compared = scope.isLive && diffRowCount == nil ? pair.map { ReceiptSpan(from: $0.from, to: $0.to) } : nil
        let key = Key(
            computerId: computerId,
            host: target,
            window: span.window,
            recordVersion: bridge.recordVersion,
            auxVersion: bridge.auxVersion,
            unreadableCount: span.unreadable.count,
            includeReports: includeReports,
            diffRowCount: diffRowCount,
            compared: compared)
        if cachedKey == key { return cachedCounts }

        let lines = span.receiptLines
        var hosts = Set<String>()
        var visibleRecordCount = 0
        for line in lines {
            if includeReports || line.is != .report { visibleRecordCount += 1 }
            guard line.is == .fact else { continue }
            if line.kind == .hostReached, let reached = line.reachedHost {
                hosts.insert(reached)
            }
        }
        let next = LensCounts(
            record: visibleRecordCount + span.unreadable.count,
            diff: diffRowCount ?? Self.filesChanged(in: compared.map {
                WorkspaceScoping.span(bridge: bridge, computer: computerId, scope: .receipt($0), on: target, receiptShown: false)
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

/// What a one-shot read or view reload is keyed on: the thing read, the host & history it is read on,
/// connectivity, and the person's asking to try again.
struct WorkspaceReload<ID: Hashable>: Hashable {
    let id: ID
    let host: HostID
    let history: String?
    let isLive: Bool
    let triesAgain: UInt64

    @MainActor
    init(id: ID, bridge: PresenterBridge, window: WindowState, on host: HostID? = nil) {
        let target = host ?? window.host
        self.id = id
        self.host = target
        history = (target == bridge.shownHost ? bridge.projection?.history : nil) ?? bridge.host(target)?.history
        isLive = bridge.connectionState(on: target).isLive
        triesAgain = window.triesAgain
    }

    @MainActor
    init(id: ID, bridge: PresenterBridge, triesAgain: UInt64 = 0, on host: HostID? = nil) {
        let target = host ?? bridge.shownHost ?? .local
        self.id = id
        self.host = target
        history = (target == bridge.shownHost ? bridge.projection?.history : nil) ?? bridge.host(target)?.history
        isLive = bridge.connectionState(on: target).isLive
        self.triesAgain = triesAgain
    }

    @MainActor
    init(id: ID, model: ShellModel) {
        self.init(id: id, bridge: model.bridge, window: model.window, on: model.host)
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
    /// For a receipt that starts on a computer this one was forked from: the segments of each computer
    /// on the way, oldest first, which come before this computer's own.
    var ancestors: [PresenterReceiptSegment] = []
    /// This computer's own segment of a receipt cut by the presenter.
    var own: PresenterReceiptSegment?

    static let live = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: true)
    static let unresolved = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: false)

    static func seq(after: UInt64?, through: UInt64) -> WorkspaceWindow {
        WorkspaceWindow(afterSeq: after, throughSeq: through, bySeq: true, fromNs: nil, toNs: nil, isResolved: true)
    }

    /// The window of a receipt cut by the presenter: this computer's segment, and those of the computers above it.
    static func cut(_ segments: [PresenterReceiptSegment]) -> WorkspaceWindow? {
        guard let own = segments.last else { return nil }
        var window = seq(after: own.afterSeq, through: own.through)
        window.ancestors = Array(segments.dropLast())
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

/// Everything a lens needs to say what it shows of a span: the lines in it, whether the record is read,
/// and whether Ravine knows it misses something there.
struct WorkspaceSpan {
    let window: WorkspaceWindow
    /// This computer's record lines in the window, oldest first.
    let lines: [RecordLine]
    /// Every line of the span, oldest first: for a receipt that starts on a computer this one was
    /// forked from, the lines of each computer on the way, then this computer's.
    let receiptLines: [RecordLine]
    let isRead: Bool
    let recordError: RavineError?
    let recordUnsupportedReason: String?
    /// Lines of the span are among those left out of what the app holds.
    let isCut: Bool
    /// Gap lines in the window, and gaps of the receipt read.
    var gapCount: Int
    /// The lines in the span the app cannot read, oldest first: shown apart from every kind.
    var unreadable: [PresentedUnreadableLine] = []
    /// A computer this one was forked from whose lines the receipt holds, and whose record is not read.
    var notRead: UInt64?
    /// How many facts the receipt read left out, when it left any out: the record shown may then lack
    /// what the receipt holds, so an empty list says nothing about what the record holds.
    let receiptLeftOut: Int?
    let isConnected: Bool
    /// The receipt shown, when the lens shows one.
    let receiptKey: ReceiptKey?
    /// The computers whose checkpoints and records bound the receipt.
    let boundsComputers: [UInt64]
    /// While the bounds are not known: why, once nothing that could find them is being read.
    let boundsProblem: String?
    /// Disk browser state reported by `PresenterRecordPage.disk`.
    var disk: PresenterRecordPage.Disk = .init()
    /// Total lines on disk reported by `PresenterRecordPage.totalLines`.
    var totalLines: UInt64 = 0
    /// Total reports on disk reported by `PresenterRecordPage.totalReports`.
    var totalReports: UInt64 = 0
    /// Held entry count reported by `PresenterRecordPage.held`.
    var heldCount: Int = 0
    /// Receipt segments reported by `PresenterRecordPage.segments`, oldest first.
    var segments: [PresenterReceiptSegment] = []

    /// There is nothing to show of it: the record is not read, or what bounds the receipt is not known.
    var isBlocked: Bool { !isRead || !window.isResolved }
    /// Why the record could not be read again: its lines are those of the last read that worked.
    var staleError: RavineError? { isRead ? recordError : nil }
    var error: RavineError? { isRead ? nil : recordError }
    var unsupportedReason: String? { isRead ? nil : recordUnsupportedReason }
}

/// Reads what a scope covers from `PresenterBridge`.
@MainActor
enum WorkspaceScoping {
    static func receiptKey(computer: UInt64, span: ReceiptSpan) -> ReceiptKey {
        if let from = span.from { return .between(computer: computer, from: from, to: span.to) }
        return .receipt(span.to)
    }

    /// A computer's checkpoints, oldest first.
    static func sortedCheckpoints(bridge: PresenterBridge, computer: UInt64, on host: HostID? = nil) -> [CheckpointRow] {
        ((try? bridge.kept(.checkpoints(computer: computer), on: host).value) ?? [])
            .sorted { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }
    }

    /// A checkpoint of any computer in `computers` (or of the shown host's projection when omitted).
    static func checkpoint(
        _ id: UInt64,
        bridge: PresenterBridge,
        computers: [UInt64]? = nil,
        on host: HostID? = nil
    ) -> CheckpointRow? {
        let search: [UInt64] = if let computers {
            computers
        } else {
            (host == nil || host == bridge.shownHost ? bridge.projection?.computers.map(\.id) : nil)
                ?? (host ?? bridge.shownHost).flatMap { bridge.host($0)?.computers?.map(\.id) }
                ?? []
        }
        for computer in search {
            if let row = (try? bridge.kept(.checkpoints(computer: computer), on: host).value)?.first(where: { $0.id == id }) {
                return row
            }
        }
        return nil
    }

    /// Decodes presenter rows (newest-first on wire) into oldest-first readable lines (excluding moment marks)
    /// and unreadable lines.
    static func decodeRows(
        _ rows: [PresenterRecordRow],
        defaultComputer: UInt64
    ) -> (lines: [RecordLine], unreadable: [PresentedUnreadableLine]) {
        var lines: [RecordLine] = []
        var unreadable: [PresentedUnreadableLine] = []
        lines.reserveCapacity(rows.count)
        for row in rows.reversed() {
            let scope = RecordScope.computer(row.computer ?? defaultComputer)
            switch row.entry {
            case .line(let line):
                if !line.isMomentMark { lines.append(line) }
            case .unreadable(let bad):
                unreadable.append(PresentedUnreadableLine(bad, scope: scope))
            }
        }
        return (lines, unreadable)
    }

    /// `lines` without the marks Ravine writes to itself (`RecordLine.isMomentMark`).
    static func withoutMarks(_ lines: [RecordLine]) -> [RecordLine] {
        lines.contains(where: \.isMomentMark) ? lines.filter { !$0.isMomentMark } : lines
    }

    /// The lines of `lines` (oldest first) in `window`, oldest first.
    static func slice(_ lines: [RecordLine], window: WorkspaceWindow) -> [RecordLine] {
        if window.isLive { return lines }
        guard window.isResolved, !lines.isEmpty else { return [] }
        return lines.filter(window.contains)
    }

    /// Reads the span of `computer` under `scope` directly from `PresenterBridge.recordRows`.
    static func span(
        bridge: PresenterBridge,
        computer: UInt64,
        scope: ComputerScope,
        on host: HostID? = nil,
        receiptShown: Bool = true
    ) -> WorkspaceSpan {
        let target = host ?? bridge.shownHost ?? .local
        let isConnected = bridge.connectionState(on: target).isLive
        let scopeWire: PresenterView.Scope? = if case .receipt(let s) = scope { PresenterView.Scope(s) } else { nil }

        let pageResult: Result<PresenterRecordPage, RavineError>
        do throws(RavineError) {
            pageResult = .success(try bridge.recordRows(
                PresenterRecordWindow(
                    computer: computer,
                    scope: scopeWire,
                    filter: PresenterRecordFilter(),
                    first: 0,
                    count: WorkspaceMetrics.maxSpanRows),
                on: target))
        } catch {
            pageResult = .failure(error)
        }

        let page: PresenterRecordPage?
        let isRead: Bool
        var recordError: RavineError?
        var recordUnsupportedReason: String?

        switch pageResult {
        case .success(let p):
            page = p
            isRead = p.isRead
            if let code = p.code {
                if code == .notSupportedInMvp {
                    recordUnsupportedReason = RavineErrorCode.notSupportedInMvp.userMessage
                } else {
                    recordError = .failed(code, message: code.engineName ?? "code \(code.rawCode)")
                }
            }
        case .failure(let err):
            page = nil
            isRead = false
            if err.code == .notSupportedInMvp {
                recordUnsupportedReason = err.userMessage
            } else if err.code == .unknownComputer {
                // Record is not yet held by the presenter: check host computer summary for an explicit read failure.
                if let rawCode = bridge.host(target)?.computers?.first(where: { $0.id == computer })?.recordCode, rawCode != 0 {
                    let code = RavineErrorCode(rawCode: rawCode)
                    if code == .notSupportedInMvp {
                        recordUnsupportedReason = code.userMessage
                    } else {
                        recordError = .failed(code, message: code.engineName ?? "code \(rawCode)")
                    }
                }
            } else if isConnected {
                recordError = err
            }
        }

        switch scope {
        case .live:
            let decoded: (lines: [RecordLine], unreadable: [PresentedUnreadableLine]) =
                page.map { decodeRows($0.rows, defaultComputer: computer) } ?? (lines: [], unreadable: [])
            let grainGapsCount = (try? bridge.grainGaps(computer: computer, on: target).gapTimes.count) ?? 0
            let lineGapsCount = decoded.lines.reduce(0) { $0 + (EpistemicClassifier.classify(recordLine: $1) == .gap ? 1 : 0) }
            let gaps = max(grainGapsCount, lineGapsCount)
            let isCut = (page?.mayLackLines == true) || (page?.hasMore == true)
            return WorkspaceSpan(
                window: .live,
                lines: decoded.lines,
                receiptLines: decoded.lines,
                isRead: isRead,
                recordError: recordError,
                recordUnsupportedReason: recordUnsupportedReason,
                isCut: isCut,
                gapCount: gaps,
                unreadable: decoded.unreadable,
                notRead: nil,
                receiptLeftOut: nil,
                isConnected: isConnected,
                receiptKey: nil,
                boundsComputers: [computer],
                boundsProblem: nil,
                disk: page?.disk ?? .init(),
                totalLines: page?.totalLines ?? 0,
                totalReports: page?.totalReports ?? 0,
                heldCount: page?.held ?? decoded.lines.count + decoded.unreadable.count,
                segments: [])

        case .receipt(let receiptSpan):
            let rKey = receiptKey(computer: computer, span: receiptSpan)
            let projection: RavineProjection? = (target == bridge.shownHost) ? bridge.projection : nil
            let ancestors = bridge.forkAncestors(of: computer, on: target)
            let boundsComputers = [computer] + ancestors.filter { projection?.computer($0) != nil }
            let receiptRead = try? bridge.kept(.receipt(computer: computer, from: receiptSpan.from, to: receiptSpan.to), on: target)

            var window = WorkspaceWindow.unresolved
            var ownLines: [RecordLine] = []
            var receiptLines: [RecordLine] = []
            var unreadable: [PresentedUnreadableLine] = []
            var isCut = false
            var notRead: UInt64?
            var segments: [PresenterReceiptSegment] = []

            if let page, page.receiptStatus == .cut, let cutWindow = WorkspaceWindow.cut(page.segments) {
                window = cutWindow
                segments = page.segments
                let decoded = decodeRows(page.rows, defaultComputer: computer)
                receiptLines = decoded.lines
                ownLines = decoded.lines.filter { $0.computer == .computer(computer) }
                unreadable = decoded.unreadable
                isCut = page.segments.contains(where: \.isCut) || page.hasMore
            } else {
                if let page, page.receiptStatus == .needsRecord, let above = page.needsComputer, above != computer {
                    notRead = above
                }
                window = timeWindowFallback(
                    bridge: bridge,
                    computer: computer,
                    span: receiptSpan,
                    receiptDetail: receiptRead?.value,
                    computers: [computer] + ancestors,
                    on: target)
                if window.isResolved,
                   let wholePage = try? bridge.recordRows(
                       PresenterRecordWindow(
                           computer: computer,
                           scope: nil,
                           filter: PresenterRecordFilter(),
                           first: 0,
                           count: WorkspaceMetrics.maxSpanRows),
                       on: target)
                {
                    let decoded = decodeRows(wholePage.rows, defaultComputer: computer)
                    let sliced = slice(decoded.lines, window: window)
                    ownLines = sliced
                    receiptLines = sliced
                    isCut = wholePage.mayLackLines || wholePage.hasMore
                }
            }

            var gaps = receiptLines.reduce(0) { $0 + (EpistemicClassifier.classify(recordLine: $1) == .gap ? 1 : 0) }
            var leftOut: Int?
            if let detail = receiptRead?.value {
                let facts = WorkspaceReceiptFacts(ReceiptPresentation(detail: detail))
                gaps = max(gaps, facts.gapCount)
                leftOut = facts.leftOut
            }

            let problem: String? = window.isResolved ? nil : boundsProblem(
                bridge: bridge,
                receiptStatus: page?.receiptStatus,
                receipt: receiptRead,
                computers: boundsComputers,
                isRead: isRead,
                isConnected: isConnected,
                receiptShown: receiptShown,
                on: target)

            return WorkspaceSpan(
                window: window,
                lines: ownLines,
                receiptLines: receiptLines,
                isRead: isRead,
                recordError: recordError,
                recordUnsupportedReason: recordUnsupportedReason,
                isCut: isCut,
                gapCount: gaps,
                unreadable: unreadable,
                notRead: notRead,
                receiptLeftOut: leftOut,
                isConnected: isConnected,
                receiptKey: rKey,
                boundsComputers: boundsComputers,
                boundsProblem: problem,
                disk: page?.disk ?? .init(),
                totalLines: page?.totalLines ?? 0,
                totalReports: page?.totalReports ?? 0,
                heldCount: page?.held ?? receiptLines.count + unreadable.count,
                segments: segments)
        }
    }

    private static func timeWindowFallback(
        bridge: PresenterBridge,
        computer: UInt64,
        span: ReceiptSpan,
        receiptDetail: ReceiptDetail?,
        computers: [UInt64],
        on host: HostID
    ) -> WorkspaceWindow {
        if let summary = receiptDetail?.summary {
            return .time(from: summary.from == nil ? nil : summary.startedNs, to: summary.endedNs)
        }
        guard let to = checkpoint(span.to, bridge: bridge, computers: computers, on: host) else { return .unresolved }
        guard let fromId = span.from ?? ReceiptWay(bridge: bridge, computer: computer, on: host).start(of: span.to) else {
            return .time(from: nil, to: to.createdAtNs)
        }
        guard let from = checkpoint(fromId, bridge: bridge, computers: computers, on: host) else { return .unresolved }
        return .time(from: from.createdAtNs, to: to.createdAtNs)
    }

    private static func boundsProblem(
        bridge: PresenterBridge,
        receiptStatus: PresenterReceiptStatus?,
        receipt: LoadState<ReceiptDetail>?,
        computers: [UInt64],
        isRead: Bool,
        isConnected: Bool,
        receiptShown: Bool,
        on host: HostID
    ) -> String? {
        guard isConnected else { return bridge.connectionState(on: host).userMessage }
        if let error = receipt?.error { return bridge.readText(error, on: host) }
        if let reason = receipt?.unsupportedReason { return reason }
        if receiptStatus == .notOnTheWay {
            return "The bounds of this receipt are not known: the start checkpoint is not on the way to the end checkpoint."
        }
        let reading = (receipt == nil && receiptShown)
            || receipt?.isLoading == true
            || !isRead
            || computers.contains { id in
                guard let cp = try? bridge.kept(.checkpoints(computer: id), on: host) else { return false }
                return cp.isLoading && cp.value == nil && cp.error == nil && cp.unsupportedReason == nil
            }
        if reading { return nil }
        return "The bounds of this receipt are not known: Ravine has not read the checkpoints it names."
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

    /// The versions of the records the lines of `window` are read from, in the order of those lines.
    static func recordVersions(
        bridge: PresenterBridge,
        computer: UInt64,
        window: WorkspaceWindow,
        on host: HostID? = nil
    ) -> [UInt64] {
        let own = (try? bridge.feedMeta(computer: computer, on: host).logVersion) ?? bridge.recordVersion
        if window.isLive { return [own] }
        return window.ancestors.map {
            (try? bridge.feedMeta(computer: $0.computer, on: host).logVersion) ?? bridge.recordVersion
        } + [own]
    }
}

/// What a lens shows next to a span total when lines may be missing: `gap` only when Ravine recorded a gap,
/// and `partial` when lines are missing for another reason (older lines past the app's limit, unreadable
/// lines, or receipt facts left out).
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
