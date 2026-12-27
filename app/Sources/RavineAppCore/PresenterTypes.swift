import RavineClient

/// Densities indexed by stratum (model, tool, file, host, report), then by time column.
public struct GrainProjection: Equatable, Sendable {
    public internal(set) var densities: [[UInt64]]
    public internal(set) var denied: [Bool]
    public internal(set) var control: [Bool]
    public internal(set) var unreadable: [Bool]
    public internal(set) var gap: [Bool]

    public init(columnCount: Int) {
        let count = max(0, columnCount)
        densities = Array(repeating: Array(repeating: 0, count: count), count: 5)
        denied = Array(repeating: false, count: count)
        control = denied
        unreadable = denied
        gap = denied
    }
}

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

    public init(seq: UInt64, computerId: UInt64, kind: ApertureKind, u: Double, v: Double, summary: String) {
        self.seq = seq
        self.computerId = computerId
        self.kind = kind
        self.u = u
        self.v = v
        self.summary = summary
    }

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
    static let slotCount = 12

    public static let empty = StratumProfile(
        modelCount: 0, toolCount: 0, fileCount: 0, hostCount: 0, refusedCount: 0, reportCount: 0,
        gapCount: 0, unreadableCount: 0, isIdle: true, hasRecentGap: false, liveParticles: [],
        overflowCount: 0, nextChangeNs: nil)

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

    public init(
        modelCount: Int, toolCount: Int, fileCount: Int, hostCount: Int, refusedCount: Int, reportCount: Int,
        gapCount: Int, unreadableCount: Int, isIdle: Bool, hasRecentGap: Bool, liveParticles: [ApertureParticle],
        overflowCount: Int, nextChangeNs: Int64?
    ) {
        self.modelCount = modelCount
        self.toolCount = toolCount
        self.fileCount = fileCount
        self.hostCount = hostCount
        self.refusedCount = refusedCount
        self.reportCount = reportCount
        self.gapCount = gapCount
        self.unreadableCount = unreadableCount
        self.isIdle = isIdle
        self.hasRecentGap = hasRecentGap
        self.liveParticles = liveParticles
        self.overflowCount = overflowCount
        self.nextChangeNs = nextChangeNs
    }
}

/// A receipt's aperture allocates positions to kinds represented by its cut.
public struct ReceiptApertureSlots: Equatable, Sendable {
    public struct Slot: Equatable, Sendable {
        public let kind: ApertureKind
        public let u: Double
        public let v: Double

        public init(kind: ApertureKind, u: Double, v: Double) {
            self.kind = kind
            self.u = u
            self.v = v
        }
    }

    public static let capacity = 12
    public static let empty = ReceiptApertureSlots(
        slots: [], counts: Dictionary(uniqueKeysWithValues: ApertureKind.allCases.map { ($0, 0) }), total: 0)

    public let slots: [Slot]
    public let counts: [ApertureKind: Int]
    public let total: Int
    public var hasGap: Bool { counts[.gap, default: 0] > 0 }
    public var overflowCount: Int { max(0, total - slots.count) }

    public init(slots: [Slot], counts: [ApertureKind: Int], total: Int) {
        self.slots = slots
        self.counts = counts
        self.total = total
    }
}
