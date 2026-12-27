import Foundation
import RavineClient

/// Where a receipt's lines lie in the records the app holds, as the library cuts it from them, by the
/// rules the engine cuts it with (`engine/src/appcore/receipt_cut.zig`).
public struct ReceiptCut: Hashable, Sendable {
    /// The lines of one computer's record in the receipt: after `afterSeq` (from the record's
    /// first line when nil), up to and with `throughSeq`.
    public struct Segment: Hashable, Sendable {
        public let computer: UInt64
        public let afterSeq: UInt64?
        public let throughSeq: UInt64
        /// Which of them, and which lines beside, when their places do not say it.
        let kept: LinePlaces.Kept?

        public init(computer: UInt64, afterSeq: UInt64?, throughSeq: UInt64) {
            self.init(computer: computer, afterSeq: afterSeq, throughSeq: throughSeq, kept: nil)
        }

        init(computer: UInt64, afterSeq: UInt64?, throughSeq: UInt64, kept: LinePlaces.Kept?) {
            self.computer = computer
            self.afterSeq = afterSeq
            self.throughSeq = throughSeq
            self.kept = kept
        }

        /// What is kept follows from the two lines, in one record.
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

    public typealias Origin = ComputerOrigin

    /// Cuts `span` of `computer`. `log` gives a computer's record when it is held; `origin` where
    /// a computer came from. A receipt whose first lines are older than those held is cut from the
    /// lines held: what a restore on its way left is not in it.
    public static func of(
        span: ReceiptSpan, computer: UInt64, log: (UInt64) -> RecordLog?, origin: (UInt64) -> Origin
    ) -> Outcome {
        struct Answer: Decodable {
            struct Segment: Decodable {
                let computer, after, through: UInt64
                let kept: LinePlaces.Kept.Answer?
            }
            let outcome: String
            let computer: UInt64?
            let segments: [Segment]
        }
        // The records of the way are given as it asks for them.
        var records: [String] = [], places: [UInt64: [LinePlace]] = [:]
        while true {
            let request = "{\"computer\":\(computer),\"from\":\(json(span.from)),\"to\":\(span.to),\"records\":[\(records.joined(separator: ","))]}"
            guard let answer = try? cutReceipt(Answer.self, request: Data(request.utf8)) else { return .unknown }
            switch answer.outcome {
            case "cut":
                return .cut(ReceiptCut(segments: answer.segments.map {
                    Segment(
                        computer: $0.computer, afterSeq: $0.after == 0 ? nil : $0.after, throughSeq: $0.through,
                        kept: $0.kept?.kept(places[$0.computer] ?? []))
                }))
            case "needs_record":
                guard let needed = answer.computer, places[needed] == nil else { return .unknown }
                guard let held = log(needed) else { return .needsRecord(needed) }
                let asked = held.places.asked
                records.append(record(held, asked, of: needed, origin: origin(needed)))
                places[needed] = asked.places
            case "not_on_the_way": return .notOnTheWay
            default: return .unknown
            }
        }
    }

    /// What is held of the record of `computer`, as `ravine_receipt_cut` takes it.
    private static func record(_ log: RecordLog, _ asked: LinePlaces.Asked, of computer: UInt64, origin: Origin) -> String {
        let from = switch origin {
        case .setUp: "{\"set_up\":{}}"
        case .fork(let parent, let checkpoint): "{\"fork\":{\"computer\":\(parent),\"checkpoint\":\(checkpoint)}}"
        case .unknown: "null"
        }
        let unreadable = log.unreadable.map { "{\"seq\":\(json($0.seq)),\"after\":\(json($0.after))}" }.joined(separator: ",")
        let heldFrom = log.isTruncated ? log.places.heldFrom(in: log) : 0
        return "{\"computer\":\(computer),\"origin\":\(from),\"held_from\":\(heldFrom),\"first\":\(json(log.lines.first?.seq))"
            + ",\"let_go\":\(json(log.leftOut?.seqs.lowerBound)),\"unreadable\":[\(unreadable)],\(asked.members)}"
    }

    private static func json(_ number: UInt64?) -> String { number.map(String.init) ?? "null" }

    /// Cuts `span` of `computer` from what `store` holds.
    @MainActor
    public static func of(span: ReceiptSpan, computer: UInt64, store: RavineStore) -> Outcome {
        of(span: span, computer: computer,
           log: { store.recordsByComputer[$0]?.value },
           origin: { origin(of: $0, store: store) })
    }

    /// Where a computer came from: as the state shown says, else as the `computer_added` line
    /// of its record says, when either is held.
    @MainActor
    public static func origin(of computer: UInt64, store: RavineStore) -> Origin {
        if let row = store.projection?.computer(computer) {
            return origin(parentComputer: row.parentComputer, parentCheckpoint: row.parentCheckpoint)
        }
        return store.recordsByComputer[computer]?.value?.origin ?? .unknown
    }

    static func origin(parentComputer: UInt64?, parentCheckpoint: UInt64?) -> Origin {
        switch (parentComputer, parentCheckpoint) {
        case (nil, nil): .setUp
        case (let pc?, let cp?): .fork(computer: pc, checkpoint: cp)
        default: .unknown
        }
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
