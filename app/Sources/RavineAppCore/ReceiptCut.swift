import RavineClient

/// Where a receipt's lines lie in the records the app holds, cut as the engine cuts them
/// (`engine/src/loop/server.zig`, `receiptAcross`): a receipt is bounded by the lines of the
/// checkpoints taken at its ends, and one that starts on a computer this one was forked from
/// holds, oldest first, that computer's lines after its start up to the checkpoint the fork on
/// the way down was made from, those of every computer below it up to the checkpoint its own
/// fork was made from, and this computer's up to its end.
public struct ReceiptCut: Hashable, Sendable {
    /// The lines of one computer's record in the receipt: after `afterSeq` (from the record's
    /// first line when nil), up to and with `throughSeq`.
    public struct Segment: Hashable, Sendable {
        public let computer: UInt64
        public let afterSeq: UInt64?
        public let throughSeq: UInt64
        /// The checkpoints whose stretches these lines are, oldest first: a line of a helper's source is of
        /// the one it names, wherever it is.
        let stretches: [LinePlaces.Stretch]

        public init(computer: UInt64, afterSeq: UInt64?, throughSeq: UInt64) {
            self.init(computer: computer, afterSeq: afterSeq, throughSeq: throughSeq, stretches: [])
        }

        init(computer: UInt64, afterSeq: UInt64?, throughSeq: UInt64, stretches: [LinePlaces.Stretch]) {
            self.computer = computer
            self.afterSeq = afterSeq
            self.throughSeq = throughSeq
            self.stretches = stretches
        }

        /// The stretches follow from the two lines, in one record.
        public static func == (a: Segment, b: Segment) -> Bool {
            a.computer == b.computer && a.afterSeq == b.afterSeq && a.throughSeq == b.throughSeq
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(computer)
            hasher.combine(afterSeq)
            hasher.combine(throughSeq)
        }
    }

    /// Oldest first. The last is the computer the receipt ends on; those before it are of the
    /// computers it was forked from.
    public let segments: [Segment]

    /// The lines of `segments`, each computer's in the order of its record. A restore makes several
    /// stretches of one computer, and a line can come after lines of a later one.
    public static func lines(of segments: [Segment], log: (UInt64) -> RecordLog?) -> [RecordLine] {
        var out: [RecordLine] = [], start = 0
        for (at, segment) in segments.enumerated() {
            if at > 0, segments[at - 1].computer != segment.computer { start = out.count }
            let lines = log(segment.computer)?.lines(in: segment) ?? []
            let inOrder = out.count == start || lines.first.map { $0.seq > out[out.count - 1].seq } ?? true
            out.append(contentsOf: lines)
            if !inOrder { out[start...].sort { $0.seq < $1.seq } }
        }
        return out
    }

    /// What can be said of a receipt from the records held.
    public enum Outcome: Hashable, Sendable {
        case cut(ReceiptCut)
        /// The record of this computer is needed and not held.
        case needsRecord(UInt64)
        /// The records held do not say: a line it needs is not held, or the computer a fork was
        /// made from is not known.
        case unknown
        /// The span is not one the engine makes a receipt of: `from` is a checkpoint of no
        /// computer on the way up, or taken of one after the fork was made.
        case notOnTheWay
    }

    /// Where a computer came from.
    public enum Origin: Hashable, Sendable {
        /// Set up from nothing.
        case setUp
        /// Forked from `computer` at its checkpoint `checkpoint`.
        case fork(computer: UInt64, checkpoint: UInt64)
        /// What the app holds does not say.
        case unknown
    }

    /// A checkpoint taken, its parent checkpoint (when known), and any restore line that
    /// directly preceded resuming from that parent (mirroring `receipt_index.zig` & `server.zig`).
    struct Mark {
        let checkpoint: UInt64
        let seq: UInt64
        let parent: UInt64?
        let restoredAt: UInt64
    }

    static func takenMarks(_ log: RecordLog) -> [Mark] {
        var marks: [Mark] = []
        var restoredAt: UInt64 = 0
        var restoredTo: UInt64?
        for line in log.lines {
            guard line.is == .fact, line.kind == .event(.computerCheckpoint),
                  let cp = line.fields["checkpoint"]?.uint64Value
            else { continue }
            if line.taken == true {
                let parent: UInt64?
                if let rawParent = line.fields["parent"] {
                    switch rawParent {
                    case .null:
                        parent = nil
                    default:
                        parent = rawParent.uint64Value
                    }
                } else {
                    parent = marks.last?.checkpoint
                }
                let markRestoredAt = (parent != nil && parent == restoredTo) ? restoredAt : 0
                marks.append(Mark(checkpoint: cp, seq: line.seq, parent: parent, restoredAt: markRestoredAt))
            } else if line.taken == false {
                restoredAt = line.seq
                restoredTo = cp
            }
        }
        return marks
    }

    /// Walks causal checkpoint parents on one computer from `to` back to `from` (or start of the
    /// computer when `from == nil`), excluding rolled-back stretches after restores, mirroring
    /// `Engine.causalPieces` in `engine/src/loop/server.zig`. Returns nil if `from` is not on
    /// `to`'s causal ancestry.
    private static func causalSegments(
        computer: UInt64, log: RecordLog, marks: [Mark], from: Mark?, to: Mark
    ) -> [Segment]? {
        let startSeq = from?.seq ?? 0
        var end = to
        var segments: [Segment] = []
        var steps = 0
        while end.seq != startSeq {
            if end.seq < startSeq { return nil }
            steps += 1
            if steps > marks.count { return nil }
            let previous = end.parent.flatMap { p in marks.first(where: { $0.checkpoint == p }) }
            let previousSeq = previous?.seq ?? 0
            if previousSeq >= end.seq { return nil }
            if previousSeq < startSeq { return nil }
            let restoreAfter = end.restoredAt > 0 ? end.restoredAt - 1 : 0
            let after = max(previousSeq, restoreAfter)
            let afterOpt: UInt64? = after == 0 ? nil : after
            let stretch = [log.places.stretch(of: end.checkpoint)].compactMap { $0 }
            if let last = segments.last, last.afterSeq == end.seq {
                segments[segments.count - 1] = Segment(
                    computer: computer, afterSeq: afterOpt, throughSeq: last.throughSeq, stretches: stretch + last.stretches)
            } else {
                segments.append(Segment(computer: computer, afterSeq: afterOpt, throughSeq: end.seq, stretches: stretch))
            }
            if let prev = previous {
                end = prev
            } else {
                break
            }
        }
        if from != nil && end.seq != startSeq { return nil }
        return segments.reversed()
    }

    /// Cuts `span` of `computer`. `log` gives a computer's record when it is held; `origin` where
    /// a computer came from.
    public static func of(
        span: ReceiptSpan, computer: UInt64, log: (UInt64) -> RecordLog?, origin: (UInt64) -> Origin
    ) -> Outcome {
        guard let target = log(computer) else { return .needsRecord(computer) }
        let marks = takenMarks(target)
        guard let toIndex = marks.firstIndex(where: { $0.checkpoint == span.to }) else { return .unknown }
        let toMark = marks[toIndex]
        guard let from = span.from else {
            let parentMark = toMark.parent.flatMap { p in marks.first(where: { $0.checkpoint == p }) }
            // With older lines cut, a first mark held may not be the record's first, or its
            // parent may have been trimmed out. A line the app cannot read between the start and
            // this mark may be a checkpoint or restore itself.
            if parentMark == nil && target.isTruncated { return .unknown }
            let restoreAfter = toMark.restoredAt > 0 ? toMark.restoredAt - 1 : 0
            let afterVal = max(parentMark?.seq ?? 0, restoreAfter)
            let after: UInt64? = afterVal == 0 ? nil : afterVal
            let start = after.map { RecordPosition(seq: $0, sub: 0) }
            let end = RecordPosition(seq: toMark.seq, sub: 0)
            if target.unreadable.contains(where: { u in (start.map { u.position > $0 } ?? true) && u.position < end }) {
                return .unknown
            }
            return .cut(ReceiptCut(segments: [Segment(
                computer: computer, afterSeq: after, throughSeq: toMark.seq,
                stretches: [target.places.stretch(of: span.to)].compactMap { $0 })]))
        }
        if let f = marks.first(where: { $0.checkpoint == from }) {
            guard let segments = causalSegments(computer: computer, log: target, marks: marks, from: f, to: toMark) else {
                return .notOnTheWay
            }
            return .cut(ReceiptCut(segments: segments))
        }
        // `from` may be on a computer this one was forked from. A record cut short, or holding a
        // line the app cannot read, may have lost its line.
        if target.mayLackLines { return .unknown }
        guard let ownSegments = causalSegments(computer: computer, log: target, marks: marks, from: nil, to: toMark) else {
            return .unknown
        }
        var segments = Array(ownSegments.reversed())
        var child = computer
        var walked: Set<UInt64> = [computer]
        // The checkpoint the child was forked at when its parent did not take it: the parent
        // holds it from a computer above it, which it was forked from at that checkpoint or a
        // later one, since checkpoints are numbered in the order they are taken.
        var through: UInt64?
        while true {
            let parentId: UInt64
            let forkPoint: UInt64
            switch origin(child) {
            // The top of the lineage, and `from` was not on the way.
            case .setUp: return .notOnTheWay
            case .unknown: return .unknown
            case .fork(let c, let cp):
                parentId = c
                forkPoint = cp
            }
            // The checkpoint the child holds, which this parent took or holds in turn.
            if let cp = through, cp > forkPoint { return .notOnTheWay }
            let held = through ?? forkPoint
            guard walked.insert(parentId).inserted else { return .unknown }
            guard let parent = log(parentId) else { return .needsRecord(parentId) }
            let parentMarks = takenMarks(parent)
            let fromMark = parentMarks.first { $0.checkpoint == from }
            if let forkMark = parentMarks.first(where: { $0.checkpoint == held }) {
                if held == from { break }
                if let f = fromMark {
                    guard let parentSegs = causalSegments(computer: parentId, log: parent, marks: parentMarks, from: f, to: forkMark) else {
                        return .notOnTheWay
                    }
                    segments.append(contentsOf: parentSegs.reversed())
                    break
                }
                if parent.mayLackLines { return .unknown }
                guard let parentSegs = causalSegments(computer: parentId, log: parent, marks: parentMarks, from: nil, to: forkMark) else {
                    return .unknown
                }
                segments.append(contentsOf: parentSegs.reversed())
                through = nil
            } else {
                if parent.mayLackLines { return .unknown }
                // None of the parent's lines is on the way, and a checkpoint it took is after.
                if fromMark != nil { return .notOnTheWay }
                through = held
            }
            child = parentId
        }
        return .cut(ReceiptCut(segments: segments.reversed()))
    }

    /// Where a computer came from: as the state shown says, else as the `computer_added` line
    /// of its record says, when either is held.
    @MainActor
    public static func origin(of computer: UInt64, store: RavineStore) -> Origin {
        if let row = store.projection?.computer(computer) {
            return origin(parentComputer: row.parentComputer, parentCheckpoint: row.parentCheckpoint)
        }
        return origin(record: store.recordsByComputer[computer]?.value, of: computer)
    }

    /// Where `computer` came from, as the `computer_added` line of its record says, read by its
    /// two parent fields alone, as the engine's `originOf` reads them
    /// (`engine/src/loop/server.zig`). Where the engine turns to something else, the app holds
    /// nothing it could turn to, so where the computer came from is not known: a line that names
    /// neither field sends the engine to its state, which no longer holds the computer when the
    /// app reads its record, and a fork recorded by protocol v1, which names its checkpoint and
    /// not the computer it was forked from, sends it to the other records. A parent named in
    /// part, one that is the computer itself, or one that is not a number is damage.
    static func origin(record: RecordLog?, of computer: UInt64) -> Origin {
        guard let added = record?.added, let parent = added.parent, let checkpoint = added.checkpoint else {
            return .unknown
        }
        switch (checkpoint, parent) {
        case (.none, .absent), (.none, .none):
            return .setUp
        case (.id(let cp), .id(let pc)):
            return pc == computer ? .unknown : .fork(computer: pc, checkpoint: cp)
        case (.absent, _), (.none, .id), (.id, .none), (.id, .absent):
            return .unknown
        }
    }

    /// The two parent fields of a `computer_added` line, nil for one that is damage.
    struct AddedLine: Equatable, Sendable {
        let seq: UInt64
        fileprivate let parent: ParentField?
        fileprivate let checkpoint: ParentField?

        init(_ line: RecordLine) {
            seq = line.seq
            parent = ParentField(line.fields["parent_computer"])
            checkpoint = ParentField(line.fields["parent_checkpoint"])
        }
    }

    /// A parent field of a `computer_added` line, as the engine's `idField` reads it.
    fileprivate enum ParentField: Equatable, Sendable {
        case absent
        case none
        case id(UInt64)

        /// Nil for damage: anything but null or a number above zero that fits a signed 64-bit
        /// integer, as the engine reads JSON numbers.
        init?(_ value: JSONValue?) {
            switch value {
            case nil: self = .absent
            case .null?: self = .none
            case .int(let n)? where n > 0: self = .id(UInt64(n))
            case .uint(let n)? where n > 0 && n <= UInt64(Int64.max): self = .id(n)
            default: return nil
            }
        }
    }

    static func origin(parentComputer: UInt64?, parentCheckpoint: UInt64?) -> Origin {
        switch (parentComputer, parentCheckpoint) {
        case (nil, nil): .setUp
        case (let pc?, let cp?): .fork(computer: pc, checkpoint: cp)
        default: .unknown
        }
    }

    /// Cuts `span` of `computer` from what `store` holds.
    @MainActor
    public static func of(span: ReceiptSpan, computer: UInt64, store: RavineStore) -> Outcome {
        of(span: span, computer: computer,
           log: { store.recordsByComputer[$0]?.value },
           origin: { origin(of: $0, store: store) })
    }

    /// The computers above `computer` by forks, nearest first, as far as the state shown names
    /// them. A computer dropped since ends the walk.
    @MainActor
    public static func ancestors(of computer: UInt64, store: RavineStore) -> [UInt64] {
        var out: [UInt64] = []
        var seen: Set<UInt64> = [computer]
        var at = computer
        while let parent = store.projection?.computer(at)?.parentComputer, seen.insert(parent).inserted {
            out.append(parent)
            guard store.projection?.computer(parent) != nil else { break }
            at = parent
        }
        return out
    }
}
