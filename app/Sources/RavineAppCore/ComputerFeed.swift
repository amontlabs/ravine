import Observation
import RavineClient

public struct ArrivalBatch: Equatable, Sendable {
    public let id: UInt64
    public let strataMask: UInt8
    public let hadDenied: Bool
    public let hadGap: Bool
    public let isBurst: Bool
    public let seqs: [UInt64]
}

@MainActor
@Observable
public final class ComputerFeed {
    public let id: UInt64
    public private(set) var logVersion: UInt64 = 0
    @ObservationIgnored public private(set) var log = RecordLog()
    public private(set) var aperture = StratumProfile.empty
    public private(set) var grainVersion: UInt64 = 0
    @ObservationIgnored public private(set) var grain = GrainSeries()
    public private(set) var lastArrival: ArrivalBatch?
    public private(set) var pulseToken: Int = 0
    public private(set) var pulseStratum: Int? = nil
    public private(set) var denialToken: Int = 0
    public private(set) var verifyFailure: VerifyPin?

    @ObservationIgnored private(set) var unplacedUnreadableTime: Int64?
    @ObservationIgnored private var lastApertureClock: Int64?
    @ObservationIgnored private var lastArrivalId: UInt64 = 0

    public init(id: UInt64) { self.id = id }

    func settle(log: RecordLog, changed: Bool, update: RecordFeedRead, nowNs: Int64) {
        if changed {
            self.log = log
            logVersion += 1
        }
        if update.replacesGrain {
            if grain != update.grain {
                grain = update.grain
                grainVersion += 1
            }
        } else if update.grain.binCount > 0 {
            grain.append(update.grain)
            grainVersion += 1
        }
        if update.arrivals.count > 0 {
            lastArrivalId += 1
            let batch = update.arrivals.batch(id: lastArrivalId)
            lastArrival = batch
            if !update.isInitial {
                if batch.strataMask & 0b00111 != 0 {
                    pulseStratum = (0..<3).first { (batch.strataMask & (1 << $0)) != 0 }
                    pulseToken += 1
                }
                if batch.hadDenied {
                    denialToken += 1
                }
            }
        }
        if log.lines.isEmpty, !log.unreadable.isEmpty {
            unplacedUnreadableTime = unplacedUnreadableTime ?? update.observedAt
        } else {
            unplacedUnreadableTime = nil
        }
        if changed || lastApertureClock.map({ nowNs < $0 }) == true ||
            aperture.nextChangeNs.map({ nowNs >= $0 }) == true {
            if let precomputed = update.precomputedAperture,
               update.precomputedApertureNowNs == nowNs,
               update.precomputedUnplacedTime == unplacedUnreadableTime {
                lastApertureClock = nowNs
                if aperture != precomputed { aperture = precomputed }
            } else {
                refreshClock(nowNs: nowNs)
            }
        }
    }

    func refreshClock(nowNs: Int64) {
        lastApertureClock = nowNs
        let next = StratumProfile(
            log: log, nowNs: nowNs, computerId: id, unplacedUnreadableTime: unplacedUnreadableTime)
        if aperture != next { aperture = next }
    }

    func settleVerify(_ result: Result<RecordVerify, RavineError>) {
        switch result {
        case .success(let result) where result.ok:
            setVerifyFailure(nil)
        case .success(let result):
            let message = result.firstBadSeq.map { "Failed at seq \($0)" } ?? "Record failed verification"
            setVerifyFailure(VerifyPin(seq: result.firstBadSeq, message: message, checkedLines: result.checkedLines))
        case .failure(let error) where error.code != .logDamaged && error.code != .stateDamaged:
            // A check that did not run takes nothing back from the last one that did.
            if verifyFailure?.couldNotCheck != false {
                setVerifyFailure(VerifyPin(seq: nil, message: error.userMessage, checkedLines: nil, couldNotCheck: true))
            }
        case .failure(let error):
            // An error tells nothing about a corrupt line the last completed check located.
            setVerifyFailure(VerifyPin(seq: verifyFailure?.seq, message: error.userMessage,
                                       checkedLines: verifyFailure?.checkedLines))
        }
    }

    /// Surfaces an integrity failure observed on a live read (e.g. `log_damaged`), upgrading any
    /// prior `couldNotCheck` state while preserving a line number already located by `record.verify`.
    func noteIntegrityFailure(_ error: RavineError) {
        setVerifyFailure(VerifyPin(
            seq: verifyFailure?.seq,
            message: error.userMessage,
            checkedLines: verifyFailure?.checkedLines))
    }

    /// Whether a check found something wrong, and not only that it could not run.
    var recordFailedVerify: Bool { verifyFailure?.couldNotCheck == false }

    func setVerifyFailure(_ pin: VerifyPin?) {
        if verifyFailure != pin { verifyFailure = pin }
    }

    func clearRecord() {
        if log.lastSeq != nil || log.mayLackLines {
            log = RecordLog()
            logVersion += 1
        }
        if grain.binCount > 0 {
            grain = GrainSeries()
            grainVersion += 1
        }
        if aperture != .empty { aperture = .empty }
        if lastArrival != nil { lastArrival = nil }
        if pulseStratum != nil { pulseStratum = nil }
        unplacedUnreadableTime = nil
        lastApertureClock = nil
    }
}

/// Grain and arrival metadata collected from a read while its pages are still held. Everything
/// is discarded if a later page fails. Bins can outlive the oldest rows of the app's record.
struct RecordFeedRead: Sendable {
    struct Arrivals: Sendable {
        private(set) var count = 0
        private var strata: UInt8 = 0
        private var denied = false
        private var gap = false
        private var seqs: [UInt64] = []

        mutating func record(_ kind: ApertureKind, seq: UInt64?) {
            count += 1
            if let stratum = kind.stratum { strata |= 1 << stratum }
            denied = denied || kind == .denied
            gap = gap || kind == .gap
            if let seq { seqs.append(seq) }
        }

        func batch(id: UInt64) -> ArrivalBatch {
            ArrivalBatch(id: id, strataMask: strata, hadDenied: denied, hadGap: gap,
                         isBurst: count > 1, seqs: seqs)
        }
    }

    let observedAt: Int64
    let isInitial: Bool
    private(set) var replacesGrain: Bool
    private(set) var grain = GrainSeries()
    private(set) var arrivals = Arrivals()
    private(set) var precomputedAperture: StratumProfile?
    private(set) var precomputedApertureNowNs: Int64?
    private(set) var precomputedUnplacedTime: Int64?
    private var through: RecordPosition?
    private let wasThrough: RecordPosition?
    private var lastReadableTime: Int64?
    private var hasUnplacedUnreadable = false
    private var overlap = false

    init(before: RecordLog?, base: RecordLog?, observedAt: Int64) {
        self.observedAt = observedAt
        self.isInitial = before == nil
        wasThrough = Self.frontier(before)
        through = Self.frontier(base)
        lastReadableTime = base?.lines.last?.timeNs
        replacesGrain = base == nil
    }

    mutating func append(_ page: [RecordEntry]) {
        let firstReadableTime = lastReadableTime ?? page.lazy.compactMap { entry -> Int64? in
            if case .line(let line) = entry { return line.timeNs }
            return nil
        }.first
        for entry in page {
            let position = entry.position
            if let through, position <= through {
                overlap = true
                continue
            }
            through = position
            switch entry {
            case .line(let line):
                placeUnreadable(at: line.timeNs)
                grain.append(line)
                lastReadableTime = line.timeNs
            case .unreadable:
                if let time = lastReadableTime ?? firstReadableTime { grain.appendUnreadable(at: time) }
                else { hasUnplacedUnreadable = true }
            }
        }
    }

    mutating func finish(
        log: RecordLog, changed: Bool, computerId: UInt64? = nil,
        priorUnplacedUnreadableTime: Int64? = nil, apertureNowNs: Int64? = nil
    ) {
        placeUnreadable(at: observedAt)
        if changed { collectArrivals(in: log) }
        if changed, let apertureNowNs {
            let unplaced: Int64? = (log.lines.isEmpty && !log.unreadable.isEmpty)
                ? (priorUnplacedUnreadableTime ?? observedAt) : nil
            precomputedAperture = StratumProfile(
                log: log, nowNs: apertureNowNs, computerId: computerId, unplacedUnreadableTime: unplaced)
            precomputedApertureNowNs = apertureNowNs
            precomputedUnplacedTime = unplaced
        }
        guard overlap else { return }
        // An answer that rewrote a previously read position cannot be applied as a tail.
        grain = GrainSeries()
        replacesGrain = changed
        if changed {
            grain.append(lines: log.lines[...],
                         unreadableTimes: log.unreadable.map { log.timeAnchor(for: $0) ?? observedAt })
        }
    }

    private mutating func placeUnreadable(at time: Int64) {
        guard hasUnplacedUnreadable else { return }
        // A bin stores a mark, so all unplaced lines at this time share it.
        grain.appendUnreadable(at: time)
        hasUnplacedUnreadable = false
    }

    /// Arrival identities name rows the feed still holds. An initial read may contain more
    /// history than the row limit, despite all of it contributing to grain.
    private mutating func collectArrivals(in log: RecordLog) {
        var line = wasThrough?.seq.map { seq in log.lines.partitionPoint { $0.seq <= seq } } ?? 0
        var unreadable = wasThrough.map { end in log.unreadable.partitionPoint { $0.position <= end } } ?? 0
        while line < log.lines.count || unreadable < log.unreadable.count {
            if unreadable < log.unreadable.count,
               line == log.lines.count || log.unreadable[unreadable].position < RecordEntry.line(log.lines[line]).position {
                arrivals.record(.unreadable, seq: log.unreadable[unreadable].seq)
                unreadable += 1
            } else {
                let record = log.lines[line]
                if let kind = ApertureKind(record) { arrivals.record(kind, seq: record.seq) }
                line += 1
            }
        }
    }

    private static func frontier(_ log: RecordLog?) -> RecordPosition? {
        guard let log else { return nil }
        let numbered = log.lastSeq.map { RecordPosition(seq: $0, sub: 0) }
        guard let unreadable = log.unreadable.last?.position else { return numbered }
        return max(numbered ?? unreadable, unreadable)
    }
}
