import Foundation
import RavineAppCore
import RavineClient

/// One segment of a computer's lineage drawn along the 58pt Optical Spine, oldest first.
struct OpticalSpineSegment: Equatable, Sendable {
    let computerId: UInt64
    let name: String
    let startNs: Int64
    let endNs: Int64?
    let isOwn: Bool
}

/// One checkpoint mark on the 58pt Optical Spine rail (own or ancestor up to the fork).
struct OpticalSpineMark: Equatable, Sendable {
    let id: UInt64
    let computerId: UInt64
    let createdAtNs: Int64
    let trigger: CheckpointTrigger
    let isOwn: Bool
    let name: String?

    /// Drawn as a ring: taken before something that could not be undone.
    var isRing: Bool { trigger == .beforeRestore || trigger == .beforeDrop }

    /// Whether it stands before `other` on the spine.
    func isBefore(_ other: OpticalSpineMark) -> Bool { (createdAtNs, id) < (other.createdAtNs, other.id) }
}

/// Hover or drag-preview readout displayed in the Spine's left cap.
struct OpticalSpineReadout: Equatable, Sendable {
    let title: String
    let value: String
    var isClay: Bool = false

    /// The readout of the moment `ns`: `title` with its day before it when that is not today, as the
    /// value has room for the clock alone. The day comes first, for a long title is cut at its end.
    static func at(_ ns: Int64, title: String, value: String, nowNs: Int64 = GrainBenchClock.nowNs()) -> OpticalSpineReadout {
        let day = WorkbenchFormat.dayUnlessToday(ns: ns, nowNs: nowNs)
        return OpticalSpineReadout(title: [day, title].compactMap { $0 }.joined(separator: " · "), value: value)
    }
}

/// Complete immutable snapshot handed to `OpticalSpineCanvasNSView`.
struct OpticalSpineModel {
    let computerId: UInt64
    let lineage: [OpticalSpineSegment]
    let marks: [OpticalSpineMark]
    /// Where a receipt to each mark can begin: the marks stand by their time, those of a branch a
    /// restore left too.
    let way: ReceiptWay
    let ownStartNs: Int64
    let t0Ns: Int64
    let t1Ns: Int64
    let isLive: Bool
    let sources: [GrainBenchSource]
    let grainVersion: UInt64
    let gapTimesNs: [Int64]
    var activeLens: ComputerLens
    let activeSpan: ReceiptSpan?
    var selectedLineSpan: SelectedRecordTimeSpan?
    let verifyFailTimeNs: Int64?
    let verifyFailSeq: UInt64?
    let recorderBehind: Bool
    let recorderBehindFromNs: Int64?
}

/// Where each moment sits across the spine, and the moment under each place. A moment before the
/// start or after the end falls outside the bench rather than at its edge.
struct SpineAxis: Equatable, Sendable {
    let t0: Int64
    let t1: Int64
    /// The bench's whole width, its paddings included.
    let width: CGFloat

    static let leastSpanNs: Int64 = 60_000_000_000
    private static let padLeft = DesignGeometry.GrainBench.padLeft
    private static let padRight = DesignGeometry.GrainBench.padRight

    private var usable: CGFloat { max(1, width - Self.padLeft - Self.padRight) }
    private var span: Double { max(Double(Self.leastSpanNs), TimelineAxis.span(t0, t1)) }

    var startX: CGFloat { x(for: t0) }
    var endX: CGFloat { x(for: t1) }
    var nanosecondsPerPoint: Double { TimelineAxis.span(t0, t1) / Double(usable) }

    /// The same stretch as a bench's axis, for the grain's columns.
    var grainAxis: GrainAxis {
        GrainAxis(knots: [
            GrainKnot(timeNs: t0, x: Self.padLeft),
            GrainKnot(timeNs: t1, x: max(Self.padLeft + 1, width - Self.padRight)),
        ])
    }

    func x(for ns: Int64) -> CGFloat {
        let dt: Double = ns >= t0 ? TimelineAxis.span(t0, ns) : -TimelineAxis.span(ns, t0)
        return Self.padLeft + CGFloat(dt / span) * usable
    }

    func time(at x: CGFloat) -> Int64 {
        let delta = Double((x - Self.padLeft) / usable) * span
        // From any moment, the first and last ones an `Int64` holds are up to 2^64 away.
        let room = UInt64(bitPattern: delta >= 0 ? Int64.max &- t0 : t0 &- Int64.min)
        let way = abs(delta)
        let steps = Int64(bitPattern: way >= Double(room) ? room : UInt64(way.rounded()))
        return delta >= 0 ? t0 &+ steps : t0 &- steps
    }

    /// The clock ticks of the scale, at least 62 points apart: a day's first is its date, as on
    /// Overview's axis, and past a day apart every one is a date.
    func ticks(calendar: Calendar = WorkbenchFormat.calendar()) -> [OverviewTimeRange.Tick] {
        let minutes = TimelineAxis.span(t0, t1) / 60_000_000_000 < 15
            ? [1, 2, 5, 10, 15] : [5, 10, 15, 30, 60, 120, 240, 480, 720]
        return OverviewTimeRange(t0Ns: t0, t1Ns: t1).ticks(
            pointsPerMinute: 60_000_000_000 / nanosecondsPerPoint, least: 62, minutes: minutes, calendar: calendar)
    }

    /// The moment under `x`, held between the start and the end.
    func shownTime(at x: CGFloat) -> Int64 { min(max(time(at: x), t0), t1) }
}

extension OpticalSpineModel {
    /// Where the two ends of the receipt `span` stand, and the checkpoint it starts from: the one it
    /// names, or the one the engine begins it at when it names none. Nil when its end is not shown.
    func calipers(of span: ReceiptSpan?, on axis: SpineAxis) -> (xa: CGFloat, xb: CGFloat, from: UInt64?)? {
        guard let span, let end = marks.first(where: { $0.id == span.to }) else { return nil }
        let from = span.from ?? way.start(of: span.to)
        let fromNs = marks.first { $0.id == from }?.createdAtNs ?? ownStartNs
        return (axis.x(for: fromNs), axis.x(for: end.createdAtNs), from)
    }

    /// The receipt of `end` from the checkpoint `start` asked for, or from the one before it that the
    /// engine can begin at. Nil for a start taken after the end that is not on the way to it.
    func receipt(from start: UInt64, to end: UInt64) -> ReceiptSpan? {
        guard let endMark = marks.first(where: { $0.id == end && $0.isOwn }) else { return nil }
        if let startMark = marks.first(where: { $0.id == start }), !startMark.isBefore(endMark), !way.way(to: end).contains(start) {
            return nil
        }
        let opened = way.opened(ReceiptSpan(from: start, to: end))
        // With no start to move back to, the engine begins the receipt where it begins one of `end` alone.
        return opened.from == nil ? receipt(endingAt: end) : opened
    }

    /// The receipt that ends at `end`, from the nearest checkpoint on the way to it.
    func receipt(endingAt end: UInt64) -> ReceiptSpan {
        way.start(of: end).map { ReceiptSpan(from: $0, to: end) } ?? ReceiptSpan(endingAt: end)
    }
}
