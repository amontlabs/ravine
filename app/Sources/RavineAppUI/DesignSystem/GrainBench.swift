import Foundation
import RavineAppCore
import RavineClient

/// A moment and where it sits across a bench.
struct GrainKnot: Equatable, Sendable {
    let timeNs: Int64
    let x: CGFloat
}

/// Where each moment sits across a bench: between two knots time runs evenly, so a bench can
/// follow an axis that is not linear in time, such as Overview's, whose checkpoints keep a least
/// step between them. The spine's has two knots, its ends: its checkpoints stand at their real
/// times.
struct GrainAxis: Equatable, Sendable {
    /// Left to right, time never going back.
    let knots: [GrainKnot]

    /// Keeps the knots that move right and forward in time; a knot that would turn time back or
    /// sit left of the one before is dropped.
    init(knots: [GrainKnot]) {
        var kept: [GrainKnot] = []
        for knot in knots {
            if let last = kept.last, knot.x < last.x || knot.timeNs < last.timeNs { continue }
            if let last = kept.last, knot.x == last.x, knot.timeNs == last.timeNs { continue }
            kept.append(knot)
        }
        self.knots = kept
    }
}

/// Grain to draw on a bench, between two moments when given: a computer's own record, or the
/// part of a computer it was forked from that lies on its way, drawn fainter.
struct GrainBenchSource: Sendable {
    typealias Project = @Sendable (_ columnCount: Int, _ t0: Int64, _ t1: Int64, _ keepsLater: Bool) -> GrainProjection

    let project: Project
    var fromNs: Int64?
    var throughNs: Int64?
    var isAncestor = false

    init(
        fromNs: Int64? = nil,
        throughNs: Int64? = nil,
        isAncestor: Bool = false,
        project: @escaping Project
    ) {
        self.project = project
        self.fromNs = fromNs
        self.throughNs = throughNs
        self.isAncestor = isAncestor
    }

    /// Empty grain source returning zeroed columns.
    static func empty(fromNs: Int64? = nil, throughNs: Int64? = nil, isAncestor: Bool = false) -> GrainBenchSource {
        GrainBenchSource(fromNs: fromNs, throughNs: throughNs, isAncestor: isAncestor) { count, _, _, _ in
            GrainProjection(columnCount: count)
        }
    }

    /// Projects a computer's grain through `bridge` (evaluated on the main actor).
    @MainActor
    static func presenter(
        _ bridge: PresenterBridge,
        computer: UInt64,
        scope: PresenterView.Scope? = nil,
        host: HostID? = nil,
        fromNs: Int64? = nil,
        throughNs: Int64? = nil,
        isAncestor: Bool = false
    ) -> GrainBenchSource {
        GrainBenchSource(fromNs: fromNs, throughNs: throughNs, isAncestor: isAncestor) { columnCount, t0, t1, keepsLater in
            MainActor.assumeIsolated {
                (try? bridge.grainProject(
                    computer: computer, scope: scope, columnCount: columnCount, t0: t0, t1: t1,
                    keepsLater: keepsLater, on: host)) ?? GrainProjection(columnCount: columnCount)
            }
        }
    }

    /// The source without its grain: what a bench compares, beside the grain's version, to know
    /// whether to count again.
    struct Stretch: Equatable, Sendable {
        let fromNs: Int64?
        let throughNs: Int64?
        let isAncestor: Bool
    }

    var stretch: Stretch { Stretch(fromNs: fromNs, throughNs: throughNs, isAncestor: isAncestor) }
}

/// How a bench's strata are drawn.
enum GrainBenchStyle {
    /// How much of the bench the lens leaves at full strength: all of it for Record, the
    /// strata it reads for the others.
    static func emphasizedStrata(for lens: ComputerLens) -> IndexSet? {
        switch lens {
        case .record: nil
        case .diff: IndexSet(integer: 2)
        case .network: IndexSet(integer: 3)
        case .traffic: IndexSet([0, 1])
        }
    }

    /// The opacity of each stratum's layer with `emphasized` set: every one full when nil, the
    /// others dimmed as the workbench's `EMPH` dims them.
    static func opacities(emphasized: IndexSet?) -> [Float] {
        (0..<DesignGeometry.GrainBench.strataCount).map {
            emphasized == nil || emphasized!.contains($0) ? 1 : 0.4
        }
    }
}

/// The grain of a bench in columns: for each column its x, the density of each stratum of the
/// computer's own record and of those it was forked from, and the marks it holds.
struct GrainBenchColumns: Equatable, Sendable {
    var xs: [CGFloat] = []
    /// Indexed by stratum, then column.
    var own: [[UInt64]] = Array(repeating: [], count: 5)
    var ancestor: [[UInt64]] = Array(repeating: [], count: 5)
    var denied: [Bool] = []
    var control: [Bool] = []
    var unreadable: [Bool] = []

    /// Projects every source onto `axis`, one column per `columnPitch` points of each interval
    /// between two knots. A moment on an inner knot counts in the interval it ends.
    static func project(sources: [GrainBenchSource], axis: GrainAxis, columnPitch: CGFloat) -> GrainBenchColumns {
        var out = GrainBenchColumns()
        let knots = axis.knots
        guard knots.count >= 2, columnPitch > 0 else { return out }
        for index in 0..<(knots.count - 1) {
            let a = knots[index], b = knots[index + 1]
            let width = b.x - a.x
            guard width > 0 else { continue }
            let columns = max(1, Int((width / columnPitch).rounded(.down)))
            let t0: Int64
            if index == 0 {
                t0 = a.timeNs
            } else {
                guard a.timeNs < Int64.max else { continue }
                t0 = a.timeNs + 1
            }
            let t1 = b.timeNs
            guard t1 >= t0 else { continue }
            let base = out.xs.count
            out.xs += (0..<columns).map { a.x + CGFloat($0) * width / CGFloat(columns) }
            for s in 0..<5 {
                out.own[s] += Array(repeating: 0, count: columns)
                out.ancestor[s] += Array(repeating: 0, count: columns)
            }
            out.denied += Array(repeating: false, count: columns)
            out.control += Array(repeating: false, count: columns)
            out.unreadable += Array(repeating: false, count: columns)
            let isLastInterval = index == knots.count - 2
            for source in sources {
                let from = max(t0, source.fromNs ?? t0)
                let through = min(t1, source.throughNs ?? t1)
                // A source with no end of its own keeps what comes after the axis, in the last column.
                let keepsLater = isLastInterval && source.throughNs == nil
                let first: Int
                let projected: GrainProjection
                if through >= from {
                    // The columns of the clipped stretch, inside this interval.
                    let span = TimelineAxis.span(t0, t1)
                    let startPart = span > 0 ? TimelineAxis.span(t0, from) / span : 0
                    let endPart = span > 0 ? TimelineAxis.span(t0, through) / span : 1
                    first = min(columns - 1, max(0, Int(startPart * Double(columns))))
                    let last = min(columns - 1, max(first, Int((endPart * Double(columns)).rounded(.up)) - 1))
                    projected = source.project(last - first + 1, from, through, keepsLater)
                } else if keepsLater {
                    first = columns - 1
                    projected = source.project(1, from, Int64.max, false)
                } else {
                    continue
                }
                for c in projected.denied.indices {
                    let column = base + first + c
                    for s in 0..<5 {
                        let n = projected.densities[s][c]
                        guard n > 0 else { continue }
                        if source.isAncestor { out.ancestor[s][column] &+= n } else { out.own[s][column] &+= n }
                    }
                    if projected.denied[c] { out.denied[column] = true }
                    if projected.control[c] { out.control[column] = true }
                    if projected.unreadable[c] { out.unreadable[column] = true }
                }
            }
        }
        return out
    }
}

/// A receipt held between two calipers on a bench, at `a` and `b`.
struct GrainCaliper: Equatable, Sendable {
    var a: CGFloat
    var b: CGFloat

    var lower: CGFloat { min(a, b) }
    var upper: CGFloat { max(a, b) }
}

/// What a pointer at `x` on a bench takes hold of: a caliper's left or right handle, the span
/// between them to slide it, or the bench outside them to sweep a new span.
enum GrainCaliperHit: Equatable, Sendable {
    case a, b, slide, sweep

    /// How far either side of a caliper the pointer takes its handle.
    static let tolerance: CGFloat = 6.5

    /// The nearer handle wins when both are in reach.
    static func hit(x: CGFloat, caliper: GrainCaliper?) -> GrainCaliperHit {
        guard let caliper else { return .sweep }
        let toA = abs(x - caliper.lower)
        let toB = abs(x - caliper.upper)
        if toA <= tolerance || toB <= tolerance { return toB < toA ? .b : .a }
        if x > caliper.lower, x < caliper.upper { return .slide }
        return .sweep
    }
}

/// When a live bench draws next: once its live end has moved one whole point, never sooner than
/// `minimumSeconds` and never later than `maximumSeconds`.
enum GrainBenchClock {
    static let minimumSeconds: Double = 0.5
    static let maximumSeconds: Double = 60

    static func nowNs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000_000_000)
    }
}
