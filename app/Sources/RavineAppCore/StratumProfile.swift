import RavineClient

public enum ApertureKind: UInt8, CaseIterable, Equatable, Sendable {
    case model, tool, file, host, denied, report, gap, unreadable

    var stratum: Int? {
        switch self {
        case .model: 0
        case .tool: 1
        case .file: 2
        case .host, .denied: 3
        case .report: 4
        case .gap, .unreadable: nil
        }
    }

    var isReserved: Bool { self == .denied || self == .gap || self == .unreadable }

    init?(_ line: RecordLine) {
        switch EpistemicClassifier.classify(recordLine: line) {
        case .report: self = .report
        case .gap: self = .gap
        case .fact:
            switch line.kind {
            case .modelCall: self = .model
            case .toolCall: self = .tool
            case .fileChange: self = .file
            case .hostReached:
                switch line.hostOutcome {
                case .reached: self = .host
                case .refused: self = .denied
                case .failed: return nil
                }
            default: return nil
            }
        case .opinion, .unreadable: return nil
        }
    }

    func position(_ x: Double, _ y: Double) -> (Double, Double) {
        switch self {
        case .model: (-0.62 + x * 0.92, -0.5 + (y - 0.5) * 0.14)
        case .tool: (-0.76 + x, 0.02 + (y - 0.5) * 0.14)
        case .file: (-0.6 + x * 1.02, 0.54 + (y - 0.5) * 0.1)
        case .host: (0.62 + (x - 0.5) * 0.08, (y - 0.5) * 0.62)
        case .denied: (0.34 + (x - 0.5) * 0.1, (y - 0.5) * 0.5)
        case .report: (-0.74 + x * 0.7, -0.22 + (y - 0.5) * 0.1)
        case .gap: (-0.52 + x * 0.4, 0.29)
        case .unreadable: (0.02 + x * 0.2, 0.29)
        }
    }
}

public struct ApertureParticle: Equatable, Sendable {
    public let seq: UInt64
    public let computerId: UInt64
    public let kind: ApertureKind
    public let u: Double
    public let v: Double
    public let summary: String

    public var isDenied: Bool { kind == .denied }
    public var isReport: Bool { kind == .report }
    public var isGap: Bool { kind == .gap }
    public var isUnreadable: Bool { kind == .unreadable }

    init(seq: UInt64, computerId: UInt64, kind: ApertureKind, summary: String, ordinal: Int = 0) {
        self.seq = seq
        self.computerId = computerId
        self.kind = kind
        self.summary = summary
        let key = UInt32(truncatingIfNeeded: seq) &+ UInt32(truncatingIfNeeded: ordinal)
        (u, v) = kind.position(Self.hashUnit(key &* 7 &+ 13), Self.hashUnit(key &* 13 &+ 5))
    }

    /// The workbench multiplies signed 32-bit values in JavaScript's Number before truncating.
    private static func hashUnit(_ key: UInt32) -> Double {
        func mix(_ value: UInt32) -> UInt32 {
            let signed = Int32(bitPattern: (value >> 16) ^ value)
            return UInt32(truncatingIfNeeded: Int64(Double(signed) * 0x45d9f3b))
        }
        let mixed = mix(mix(key))
        return Double((mixed >> 16) ^ mixed) / 4_294_967_296
    }
}

public struct StratumProfile: Equatable, Sendable {
    public static let activityWindowNs: Int64 = 300_000_000_000
    public static let idleWindowNs: Int64 = 120_000_000_000
    public static let changeStepNs: Int64 = 1_000_000_000
    private static let slotCount = 12

    public static let empty = StratumProfile(log: RecordLog(), nowNs: 0)

    public let modelCount: Int
    public let toolCount: Int
    public let fileCount: Int
    public let hostCount: Int
    public let refusedCount: Int
    public let reportCount: Int
    public let gapCount: Int
    public let unreadableCount: Int
    public let isIdle: Bool
    public let hasRecentGap: Bool
    public let liveParticles: [ApertureParticle]
    public let overflowCount: Int
    public let nextChangeNs: Int64?

    public init(log: RecordLog, nowNs: Int64) {
        let computerId: UInt64?
        if case .computer(let id)? = log.lines.first?.computer { computerId = id }
        else { computerId = nil }
        self.init(log: log, nowNs: nowNs, computerId: computerId, unplacedUnreadableTime: nil)
    }

    init(log: RecordLog, nowNs: Int64, computerId: UInt64?, unplacedUnreadableTime: Int64?) {
        var counts = Array(repeating: 0, count: ApertureKind.allCases.count)
        var reserved: [ApertureParticle] = []
        var ordinary: [(particle: ApertureParticle, inWindow: Bool)] = []
        var recentGap = false
        var latestActivity: Int64?
        var earliestExpiry: Int64?
        var lineEnd = log.lines.count
        var unreadableEnd = log.unreadable.count
        var newer = 0

        while lineEnd > 0 || unreadableEnd > 0 {
            let line = lineEnd > 0 ? log.lines[lineEnd - 1] : nil
            let unreadable = unreadableEnd > 0 ? log.unreadable[unreadableEnd - 1] : nil
            let entry: RecordEntry
            let time: Int64?
            let kind: ApertureKind?
            let active: Bool
            if let unreadable, line.map({ RecordEntry.line($0).position < unreadable.position }) ?? true {
                unreadableEnd -= 1
                entry = .unreadable(unreadable)
                // An unreadable line has only a place in sequence. Use its nearest earlier
                // readable neighbor, or its next neighbor when it precedes the first line.
                time = line?.timeNs ?? log.lines.first?.timeNs ?? unplacedUnreadableTime
                kind = .unreadable
                active = false
            } else if let line {
                lineEnd -= 1
                entry = .line(line)
                time = line.timeNs
                kind = ApertureKind(line)
                active = kind?.stratum != nil || line.isGrainControl
            } else {
                break
            }

            // Work in sequence order. A clock adjustment can make an older line's time newer.
            let expiry = time.flatMap { Self.expiry(of: $0, window: Self.activityWindowNs) }
            let inWindow = time != nil && (expiry.map { nowNs < $0 } ?? true)
            if inWindow, let expiry { earliestExpiry = min(earliestExpiry ?? expiry, expiry) }
            if active, let time { latestActivity = max(latestActivity ?? time, time) }
            if kind == .gap, inWindow || newer < 40 { recentGap = true }
            newer += 1
            if let kind {
                let index = Int(kind.rawValue)
                if inWindow { counts[index] += 1 }
                if kind.isReserved {
                    if inWindow, counts[index] <= (kind == .denied ? 2 : 1) {
                        reserved.append(Self.particle(entry, kind: kind, computerId: computerId))
                    }
                } else if ordinary.count < Self.slotCount {
                    ordinary.append((Self.particle(entry, kind: kind, computerId: computerId), inWindow))
                }
            }
            // When timestamps are monotonic, once past the activity window (which is wider than
            // idleWindowNs) with all ordinary slots filled and gap recency settled, no earlier
            // entry can change counts, reserved particles, ordinary particles, recentGap, or isIdle.
            if log.timestampsMonotonic, time != nil, !inWindow,
               ordinary.count >= Self.slotCount, recentGap || newer >= 40 {
                break
            }
        }

        modelCount = counts[Int(ApertureKind.model.rawValue)]
        toolCount = counts[Int(ApertureKind.tool.rawValue)]
        fileCount = counts[Int(ApertureKind.file.rawValue)]
        hostCount = counts[Int(ApertureKind.host.rawValue)]
        refusedCount = counts[Int(ApertureKind.denied.rawValue)]
        reportCount = counts[Int(ApertureKind.report.rawValue)]
        gapCount = counts[Int(ApertureKind.gap.rawValue)]
        unreadableCount = counts[Int(ApertureKind.unreadable.rawValue)]
        hasRecentGap = recentGap
        let rest = ordinary.prefix(Self.slotCount - reserved.count)
        liveParticles = reserved + rest.map(\.particle)
        let shown = reserved.count + rest.reduce(0) { $0 + ($1.inWindow ? 1 : 0) }
        overflowCount = counts.reduce(0, +) - shown
        if let latestActivity {
            let idleAt = Self.expiry(of: latestActivity, window: Self.idleWindowNs)
            isIdle = idleAt.map { nowNs >= $0 } ?? false
            if !isIdle, let idleAt { earliestExpiry = min(earliestExpiry ?? idleAt, idleAt) }
        } else {
            isIdle = true
        }
        nextChangeNs = earliestExpiry.flatMap(Self.coalesceChange)
    }

    /// A timestamp at the lower end of the rolling window still belongs to it.
    private static func expiry(of time: Int64, window: Int64) -> Int64? {
        let (expiry, overflow) = time.addingReportingOverflow(window + 1)
        return overflow ? nil : expiry
    }

    /// Quantizes scheduled aperture wakeups to `changeStepNs` boundaries so dense bursts expire
    /// together once per second instead of firing one wakeup per line.
    private static func coalesceChange(_ at: Int64) -> Int64? {
        let rem = ((at % changeStepNs) + changeStepNs) % changeStepNs
        if rem == 0 { return at }
        let (snapped, overflow) = at.addingReportingOverflow(changeStepNs - rem)
        return overflow ? nil : snapped
    }

    private static func particle(_ entry: RecordEntry, kind: ApertureKind, computerId: UInt64?) -> ApertureParticle {
        switch entry {
        case .unreadable(let line):
            return ApertureParticle(
                seq: line.seq ?? line.after ?? 0, computerId: computerId ?? 0, kind: kind,
                summary: PresentedUnreadableLine.title, ordinal: line.seq == nil ? line.ordinal + 1 : 0)
        case .line(let line):
            let id: UInt64
            if case .computer(let scoped) = line.computer { id = scoped }
            else { id = computerId ?? line.computerId ?? 0 }
            let title: String
            let field: String?
            switch kind {
            case .model: (title, field) = ("Model", "model")
            case .tool: (title, field) = ("Tool", "tool")
            case .file: (title, field) = ("File", "path")
            case .host: (title, field) = ("Host reached", "host")
            case .denied: (title, field) = ("Host refused", "host")
            case .report: (title, field) = ("Unverified report", nil)
            case .gap: (title, field) = ("Gap in the record", nil)
            case .unreadable: (title, field) = (PresentedUnreadableLine.title, nil)
            }
            if let value = field.flatMap({ line.fields[$0]?.stringValue }), !value.isEmpty {
                let start = value.prefix(120)
                return ApertureParticle(seq: line.seq, computerId: id, kind: kind,
                                        summary: "\(title) · \(ShownText.escaped(String(start)))\(start.endIndex < value.endIndex ? "…" : "")")
            }
            return ApertureParticle(seq: line.seq, computerId: id, kind: kind, summary: "\(title) · #\(line.seq)")
        }
    }
}

/// A receipt's aperture allocates positions to kinds represented by its cut.
public struct ReceiptApertureSlots: Equatable, Sendable {
    public struct Slot: Equatable, Sendable {
        public let kind: ApertureKind
        public let u: Double
        public let v: Double
    }

    public static let capacity = 12
    public let slots: [Slot]
    public let counts: [ApertureKind: Int]
    public let total: Int
    public var hasGap: Bool { counts[.gap, default: 0] > 0 }
    public var overflowCount: Int { max(0, total - slots.count) }

    public static func compute(
        segments: [(segment: ReceiptCut.Segment, log: RecordLog)], computerId: UInt64, toCheckpoint: UInt64
    ) -> Self {
        var counts = Dictionary(uniqueKeysWithValues: ApertureKind.allCases.map { ($0, 0) })
        for (segment, log) in segments {
            for line in log.lines(in: segment) {
                if let kind = ApertureKind(line) { counts[kind, default: 0] += 1 }
            }
            counts[.unreadable, default: 0] += log.unreadable(after: segment.afterSeq, through: segment.throughSeq).count
        }

        let kinds = ApertureKind.allCases
        let ordinary = kinds.filter { !$0.isReserved }
        var allocation: [ApertureKind: Int] = [:]
        for kind in kinds where kind.isReserved && counts[kind, default: 0] > 0 { allocation[kind] = 1 }
        let left = capacity - allocation.count
        let ordinaryCount = ordinary.reduce(0) { $0 + counts[$1, default: 0] }
        if ordinaryCount > 0 {
            let shares = ordinary.map { kind in
                let share = Double(counts[kind, default: 0]) / Double(ordinaryCount) * Double(left)
                let whole = Int(share)
                return (kind: kind, whole: whole, remainder: share - Double(whole))
            }
            for share in shares { allocation[share.kind] = share.whole }
            let unused = left - shares.reduce(0) { $0 + $1.whole }
            let byRemainder = shares.sorted {
                $0.remainder == $1.remainder ? $0.kind.rawValue < $1.kind.rawValue : $0.remainder > $1.remainder
            }
            for share in byRemainder.prefix(unused) { allocation[share.kind, default: 0] += 1 }
        }

        let hash = "\(computerId)#\(toCheckpoint)".utf16.reduce(UInt32(2_166_136_261)) {
            ($0 ^ UInt32($1)) &* 16_777_619
        }
        let seed = Int(hash % 97) + 1
        var slots: [Slot] = []
        for kind in kinds {
            for _ in 0..<allocation[kind, default: 0] {
                let index = seed + slots.count
                let (u, v) = kind.position(halton(index, base: 2), halton(index, base: 3))
                slots.append(Slot(kind: kind, u: u, v: v))
            }
        }
        return Self(slots: slots, counts: counts, total: counts.values.reduce(0, +))
    }

    public static func compute(
        segments: [ReceiptCut.Segment], computerId: UInt64, toCheckpoint: UInt64, log: (UInt64) -> RecordLog?
    ) -> Self {
        compute(segments: segments.compactMap { segment in log(segment.computer).map { (segment, $0) } },
                computerId: computerId, toCheckpoint: toCheckpoint)
    }

    private static func halton(_ index: Int, base: Int) -> Double {
        var index = index
        var fraction = 1.0
        var result = 0.0
        while index > 0 {
            fraction /= Double(base)
            result += fraction * Double(index % base)
            index /= base
        }
        return result
    }
}

extension RecordLog {
    /// The lines of `segment`, oldest first. A line of a helper's source is of the checkpoint it names,
    /// whose own line can come before it.
    public func lines(in segment: ReceiptCut.Segment) -> ArraySlice<RecordLine> {
        func slice(after: UInt64?, through: UInt64) -> ArraySlice<RecordLine> {
            let start = after.map { after in lines.partitionPoint { $0.seq <= after } } ?? 0
            let end = lines.partitionPoint { $0.seq <= through }
            return lines[min(start, end)..<end]
        }
        guard let kept = segment.kept else { return slice(after: segment.afterSeq, through: segment.throughSeq) }
        let bounds = (segment.afterSeq ?? 0) + 1...max(segment.throughSeq, (segment.afterSeq ?? 0) + 1)
        let elsewhere = kept.places.keys.compactMap(places.span) + kept.with.map { $0...$0 }
        let read = elsewhere.reduce(bounds) { min($0.lowerBound, $1.lowerBound)...max($0.upperBound, $1.upperBound) }
        return slice(after: read.lowerBound > 0 ? read.lowerBound - 1 : nil, through: read.upperBound).filter { line in
            kept.holds(line, isWithin: line.seq >= bounds.lowerBound && line.seq <= segment.throughSeq)
        }[...]
    }

    /// The lines held that say changes of files are missing. Which checkpoints they reach is the
    /// engine's to say.
    public var fileGaps: [RecordLine] {
        let gaps = places.files.gaps
        return gaps.isEmpty ? [] : lines.filter { gaps.contains($0.seq) }
    }

    /// Whether what a gap with `fields` lacks may be a change of a file: false only when the record says
    /// that it is of a source that reports none.
    public func mayHideFiles(_ fields: [String: JSONValue]) -> Bool { places.mayHideFiles(fields) }

    /// What the lines held say of the files since the computer's disk was last at a checkpoint.
    public struct SinceCheckpoint: Sendable {
        /// The checkpoint, taken or gone back to, or the one the computer was forked at.
        public let checkpoint: UInt64
        /// The changes Ravine saw, oldest first.
        public let fileChanges: [RecordLine]
        /// The gaps since then that may hide a change of a file.
        public let fileGapCount: Int
        public let unreadableCount: Int
        /// Some of the lines since then are past what the app holds.
        public let isCut: Bool
    }

    /// Nil for a computer that never was at a checkpoint. A line of the disk's source names the
    /// checkpoint its change came after, as its line can come after that of a later one.
    public func sinceCheckpoint(forkedAt: UInt64?) -> SinceCheckpoint? {
        let files = places.files
        guard let checkpoint = files.at?.checkpoint ?? forkedAt else { return nil }
        let from = files.at?.seq ?? 0
        var changes: [RecordLine] = [], gaps = 0
        for line in lines {
            let isFile = line.kind == .fileChange && line.is == .fact
            guard isFile || line.reading.shown == .gap,
                  files.since?.holds(line, isWithin: line.seq > from) ?? (line.seq > from)
            else { continue }
            if isFile { changes.append(line) } else if places.mayHideFiles(line.fields) { gaps += 1 }
        }
        return SinceCheckpoint(
            checkpoint: checkpoint, fileChanges: changes, fileGapCount: gaps,
            unreadableCount: unreadable.count { $0.position.seq.map { $0 > from } ?? true },
            isCut: leftOut.map { lines.isEmpty || $0.seqs.upperBound > from } ?? false)
    }

    func timeAnchor(for unreadable: UnreadableRecordLine) -> Int64? {
        let next = lines.partitionPoint { RecordEntry.line($0).position < unreadable.position }
        return next > 0 ? lines[next - 1].timeNs : lines.first?.timeNs
    }
}

extension RecordLine {
    var isGrainControl: Bool {
        guard EpistemicClassifier.classify(recordLine: self) == .fact else { return false }
        switch kind {
        case .control, .event: return true
        default: return false
        }
    }
}
