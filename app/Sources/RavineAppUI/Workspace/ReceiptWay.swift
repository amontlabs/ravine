import RavineAppCore
import RavineClient

/// The way to each checkpoint of a computer: the checkpoints its disk went through, from parent to
/// parent, up through the computers it was forked from. A receipt goes from one of them to the
/// checkpoint and, when it names no start, begins at the nearest, as the engine cuts it
/// (`causalPieces` and `receiptAcross` in `engine/src/loop/server.zig`): after a restore that is the
/// checkpoint restored, not the one taken last.
struct ReceiptWay {
    struct Computer {
        let id: UInt64
        /// The checkpoint it was forked at; nil for one set up from nothing.
        let forkedAt: UInt64?
        let checkpoints: [CheckpointRow]
        /// The checkpoint its disk came from last: the one saved last, or the one restored since.
        var at: UInt64? = nil
    }

    private struct Mark {
        let createdAtNs: Int64
        let parent: UInt64?

        func order(_ id: UInt64) -> (Int64, UInt64) { (createdAtNs, id) }
    }

    /// The computer's own checkpoints, oldest first.
    private let own: [UInt64]
    private let at: UInt64?
    private let forkedAt: UInt64?
    private var marks: [UInt64: Mark] = [:]
    private var children: [UInt64: [UInt64]] = [:]

    init(_ computer: Computer, ancestors: [Computer]) {
        own = computer.checkpoints.sorted { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }.map(\.id)
        at = computer.at
        forkedAt = computer.forkedAt
        for c in [computer] + ancestors {
            for row in c.checkpoints where marks[row.id] == nil {
                let parent = row.parent ?? c.forkedAt
                marks[row.id] = Mark(createdAtNs: row.createdAtNs, parent: parent)
                if let parent { children[parent, default: []].append(row.id) }
            }
        }
    }

    @MainActor
    init(bridge: PresenterBridge, computer: UInt64, segments: [PresenterReceiptSegment] = [], on host: HostID? = nil) {
        let projection: RavineProjection? = (host == nil || host == bridge.shownHost) ? bridge.projection : nil
        let segmentForks = Dictionary(
            segments.compactMap { seg in seg.forkedAt.map { (seg.computer, $0) } },
            uniquingKeysWith: { first, _ in first })
        var ancestorIds = bridge.forkAncestors(of: computer, on: host)
        for seg in segments.reversed() where seg.computer != computer && !ancestorIds.contains(seg.computer) {
            ancestorIds.append(seg.computer)
        }
        func read(_ id: UInt64) -> Computer {
            let row = projection?.computer(id)
            let checkpoints = (try? bridge.kept(.checkpoints(computer: id), on: host).value) ?? []
            return Computer(
                id: id,
                forkedAt: row?.parentCheckpoint ?? segmentForks[id],
                checkpoints: checkpoints,
                at: row?.lastCheckpoint)
        }
        self.init(read(computer), ancestors: ancestorIds.map(read))
    }

    /// Where the receipt that ends at `checkpoint` begins; nil when it begins with the computer, or
    /// while the checkpoint is not read.
    func start(of checkpoint: UInt64) -> UInt64? { marks[checkpoint]?.parent }

    /// The checkpoints a receipt that ends at `checkpoint` can begin at, nearest first.
    func way(to checkpoint: UInt64) -> [UInt64] {
        var way: [UInt64] = []
        var seen: Set<UInt64> = [checkpoint]
        var at = checkpoint
        while let parent = marks[at]?.parent, seen.insert(parent).inserted {
            way.append(parent)
            at = parent
        }
        return way
    }

    /// Whether `start` is on the way to `checkpoint`; nil when the way goes on through a computer that is
    /// not among those read, one dropped since: only the engine then knows.
    func isOnTheWay(_ start: UInt64, to checkpoint: UInt64) -> Bool? {
        let way = way(to: checkpoint)
        if way.contains(start) { return true }
        return marks[way.last ?? checkpoint] == nil ? nil : false
    }

    /// The computer's checkpoints a receipt that begins at `start` can end at, oldest first: every
    /// one when it begins with the computer.
    func ends(from start: UInt64?) -> [UInt64] {
        guard let start else { return own }
        var below: Set<UInt64> = []
        var next = children[start] ?? []
        while let at = next.popLast() {
            if at != start, below.insert(at).inserted { next += children[at] ?? [] }
        }
        return own.filter(below.contains)
    }

    /// The two checkpoints the Diff lens compares: the ends of the receipt shown, or, live, the
    /// newest checkpoint and the one it came from, when the computer went on from it.
    func compared(_ scope: ComputerScope) -> (from: UInt64, to: UInt64)? {
        switch scope {
        case .receipt(let span): (span.from ?? start(of: span.to)).map { ($0, span.to) }
        case .live: nothingSince == nil ? own.max().flatMap { newest in start(of: newest).map { ($0, newest) } } : nil
        }
    }

    /// The checkpoint the computer went back to or was forked at, when none was saved since: live,
    /// there is nothing to compare it with.
    var nothingSince: UInt64? {
        // Checkpoints are numbered in the order they are saved, whatever the Mac's clock did. One in
        // neither list is newer than the lists read.
        // A fork that saved none has no last checkpoint of its own: it is at the one it was forked at.
        guard let at = at ?? (own.isEmpty ? forkedAt : nil), marks[at] != nil || at == forkedAt, at != own.max()
        else { return nil }
        return at
    }

    /// `span` as the engine can make it: a start that is not on the way to its end moves back to the
    /// nearest that is.
    func opened(_ span: ReceiptSpan) -> ReceiptSpan {
        guard let from = span.from, marks[span.to] != nil else { return span }
        let way = way(to: span.to)
        if way.contains(from) { return span }
        guard let mark = marks[from]?.order(from),
              let nearest = way.first(where: { id in marks[id].map { $0.order(id) < mark } ?? false })
        else { return ReceiptSpan(endingAt: span.to) }
        return ReceiptSpan(from: nearest, to: span.to)
    }

    /// The receipt `span` becomes when its start, its end or both move one checkpoint along; nil when
    /// there is none that way.
    func nudged(_ span: ReceiptSpan, _ target: WorkspaceShortcut.NudgeTarget, by delta: Int) -> ReceiptSpan? {
        let from = span.from ?? start(of: span.to)
        /// The end `delta` along `ends`, which holds the end shown.
        func movedEnd(in ends: [UInt64]) -> UInt64? {
            guard let at = ends.firstIndex(of: span.to), ends.indices.contains(at + delta) else { return nil }
            return ends[at + delta]
        }
        switch target {
        case .end:
            return movedEnd(in: ends(from: from)).map { end in from.map { ReceiptSpan(from: $0, to: end) } ?? ReceiptSpan(endingAt: end) }
        case .start:
            // The way goes back in time: one checkpoint earlier is one further along it.
            let way = way(to: span.to)
            guard let from, let at = way.firstIndex(of: from), way.indices.contains(at - delta) else { return nil }
            return ReceiptSpan(from: way[at - delta], to: span.to)
        case .both:
            guard let end = movedEnd(in: own) else { return nil }
            guard let from else { return ReceiptSpan(endingAt: end) }
            let way = way(to: end)
            guard let length = self.way(to: span.to).firstIndex(of: from), way.indices.contains(length) else { return nil }
            return ReceiptSpan(from: way[length], to: end)
        }
    }
}
