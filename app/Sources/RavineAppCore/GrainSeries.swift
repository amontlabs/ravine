import RavineClient

/// Densities indexed by stratum (model, tool, file, host, report), then by time column.
public struct GrainProjection: Equatable, Sendable {
    public internal(set) var densities: [[UInt64]]
    public internal(set) var denied: [Bool]
    public internal(set) var control: [Bool]
    public internal(set) var unreadable: [Bool]
    public internal(set) var gap: [Bool]

    init(columnCount: Int) {
        densities = Array(repeating: Array(repeating: 0, count: columnCount), count: 5)
        denied = Array(repeating: false, count: columnCount)
        control = denied
        unreadable = denied
        gap = denied
    }
}

/// A computer's grain through every read kept. Empty time bins take no space. The bin width
/// doubles as adjacent pairs coalesce, preserving counts and marks through compaction.
public struct GrainSeries: Equatable, Sendable {
    public static let binCapacity = 4_096

    private struct Bin: Equatable, Sendable {
        var counts = SIMD8<UInt64>.zero
        var flags: UInt8 = 0
        var first: Int64 = .max
        var last: Int64 = .min

        mutating func record(at time: Int64, stratum: Int?, flags: UInt8) {
            first = min(first, time)
            last = max(last, time)
            self.flags |= flags
            if let stratum { counts[stratum] += 1 }
        }

        mutating func merge(_ other: Bin) {
            counts &+= other.counts
            flags |= other.flags
            first = min(first, other.first)
            last = max(last, other.last)
        }
    }

    private static let deniedFlag: UInt8 = 1 << 0
    private static let controlFlag: UInt8 = 1 << 1
    private static let unreadableFlag: UInt8 = 1 << 2
    private static let gapFlag: UInt8 = 1 << 3

    private var bins: [Int64: Bin] = [:]
    public private(set) var binWidthNs: Int64 = 1_000_000
    public private(set) var gapTimes: [Int64] = []
    public var binCount: Int { bins.count }
    /// The first moment of every read kept, of lines let go since too.
    public var firstNs: Int64? { bins.values.lazy.map(\.first).min() }

    public init() {}

    public mutating func append(lines: ArraySlice<RecordLine>, unreadableTimes: [Int64]) {
        for line in lines { append(line) }
        for time in unreadableTimes { appendUnreadable(at: time) }
    }

    /// Appends just the portions of ancestor records that lie on the cut.
    public mutating func append(segments: [ReceiptCut.Segment], log: (UInt64) -> RecordLog?) {
        for segment in segments {
            guard let log = log(segment.computer) else { continue }
            let unreadableTimes = log.unreadable(after: segment.afterSeq, through: segment.throughSeq)
                .compactMap { log.timeAnchor(for: $0) }
            append(lines: log.lines(in: segment), unreadableTimes: unreadableTimes)
        }
    }

    mutating func append(_ line: RecordLine) {
        switch ApertureKind(line) {
        case .gap:
            gapTimes.append(line.timeNs)
            trimGapTimes()
            record(at: line.timeNs, flags: Self.gapFlag)
        case .denied:
            record(at: line.timeNs, flags: Self.deniedFlag)
        case let kind?:
            record(at: line.timeNs, stratum: kind.stratum)
        case nil:
            if line.isGrainControl { record(at: line.timeNs, flags: Self.controlFlag) }
        }
    }

    mutating func appendUnreadable(at time: Int64) {
        record(at: time, flags: Self.unreadableFlag)
    }

    /// Adds the grain staged by a single successful tail read.
    mutating func append(_ delta: Self) {
        guard !delta.bins.isEmpty else { return }
        while binWidthNs < delta.binWidthNs { coalesce() }
        let scale = binWidthNs / delta.binWidthNs
        for (index, bin) in delta.bins {
            bins[Self.floorDividing(index, by: scale), default: Bin()].merge(bin)
        }
        gapTimes.append(contentsOf: delta.gapTimes)
        trimGapTimes()
        compact()
    }

    private mutating func trimGapTimes() {
        if gapTimes.count > Self.binCapacity {
            gapTimes.removeFirst(gapTimes.count - Self.binCapacity)
        }
    }

    private mutating func record(at time: Int64, stratum: Int? = nil, flags: UInt8 = 0) {
        let index = Self.floorDividing(time, by: binWidthNs)
        bins[index, default: Bin()].record(at: time, stratum: stratum, flags: flags)
        compact()
    }

    private mutating func compact() {
        while bins.count > Self.binCapacity { coalesce() }
    }

    private mutating func coalesce() {
        var merged: [Int64: Bin] = [:]
        for (index, bin) in bins { merged[index >> 1, default: Bin()].merge(bin) }
        bins = merged
        binWidthNs *= 2
    }

    private static func floorDividing(_ value: Int64, by divisor: Int64) -> Int64 {
        let quotient = value / divisor
        return value % divisor < 0 ? quotient - 1 : quotient
    }

    /// A compacted bin's counts and marks land at the midpoint of its occupied span inside
    /// the request. When a column cuts a bin the projection has the bin's time precision.
    ///
    /// With `keepsLater`, what comes after `t1` counts in the last column, and a bin that `t1` cuts
    /// lands once, where its whole span puts it.
    public func project(columnCount: Int, t0: Int64, t1: Int64, keepsLater: Bool = false) -> GrainProjection {
        var result = GrainProjection(columnCount: max(0, columnCount))
        guard columnCount > 0, t1 >= t0 else { return result }
        let span = UInt64(bitPattern: t1 &- t0)
        for bin in bins.values where bin.last >= t0 && (keepsLater || bin.first <= t1) {
            let start = UInt64(bitPattern: max(bin.first, t0) &- t0)
            let end = UInt64(bitPattern: (keepsLater ? bin.last : min(bin.last, t1)) &- t0)
            let offset = start + (end - start) / 2
            let column: Int
            if offset > span { column = columnCount - 1 }
            else if span == 0 { column = 0 }
            else if offset == span { column = columnCount - 1 }
            else {
                let product = offset.multipliedFullWidth(by: UInt64(columnCount))
                column = Int(span.dividingFullWidth(product).quotient)
            }
            for stratum in 0..<5 { result.densities[stratum][column] += bin.counts[stratum] }
            if bin.flags & Self.deniedFlag != 0 { result.denied[column] = true }
            if bin.flags & Self.controlFlag != 0 { result.control[column] = true }
            if bin.flags & Self.unreadableFlag != 0 { result.unreadable[column] = true }
            if bin.flags & Self.gapFlag != 0 { result.gap[column] = true }
        }
        return result
    }
}
