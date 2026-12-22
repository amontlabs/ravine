import AppKit
import QuartzCore
import RavineAppCore
import RavineClient

// The grain bench: a computer's record as five strata of density marks (Model, Tool, File,
// Host, Report) along a time axis, for the workspace's spine (`OpticalSpineCanvasNSView`).
//
// Each stratum is one offscreen `CGImage` on a layer of its own, so a lens that emphasizes one
// stratum only sets the opacity of the five layers and draws nothing again.

// MARK: - Axis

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

    var isEmpty: Bool { knots.count < 2 }
    var startNs: Int64? { knots.first?.timeNs }
    var endNs: Int64? { knots.last?.timeNs }

    /// The axis with the live end moved to `nowNs` at `x`: the last knot is replaced when it
    /// already sits at `x`, else one is added after it.
    func withLiveEnd(nowNs: Int64, x: CGFloat) -> GrainAxis {
        var list = knots
        if let last = list.last, abs(last.x - x) < 0.5 { list.removeLast() }
        if let last = list.last, nowNs <= last.timeNs || x <= last.x { return self }
        list.append(GrainKnot(timeNs: nowNs, x: x))
        return GrainAxis(knots: list)
    }

    /// The x of moment `ns`, held to the ends of the axis. Nil without knots.
    func x(for ns: Int64) -> CGFloat? {
        guard let first = knots.first, let last = knots.last else { return nil }
        if ns <= first.timeNs { return first.x }
        if ns >= last.timeNs { return last.x }
        var low = 0
        var high = knots.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if knots[mid].timeNs <= ns { low = mid } else { high = mid }
        }
        let a = knots[low], b = knots[high]
        guard b.timeNs > a.timeNs else { return a.x }
        let part = CGFloat(TimelineAxis.span(a.timeNs, ns) / TimelineAxis.span(a.timeNs, b.timeNs))
        return a.x + (b.x - a.x) * part
    }

    /// The moment at `x`, held to the ends of the axis. Nil without knots.
    func time(at x: CGFloat) -> Int64? {
        guard let first = knots.first, let last = knots.last else { return nil }
        if x <= first.x { return first.timeNs }
        if x >= last.x { return last.timeNs }
        guard let index = knots.indices.dropFirst().first(where: { knots[$0].x >= x }) else { return last.timeNs }
        let a = knots[index - 1], b = knots[index]
        guard b.x > a.x else { return b.timeNs }
        let part = Double((x - a.x) / (b.x - a.x))
        let span = UInt64(bitPattern: b.timeNs &- a.timeNs)
        let scaled = max(0, min(Double(span), Double(span) * part))
        let delta: UInt64 = scaled >= Double(UInt64.max) ? span : UInt64(scaled)
        return a.timeNs &+ Int64(bitPattern: delta)
    }
}

// MARK: - Sources

/// Grain to draw on a bench, between two moments when given: a computer's own record, or the
/// part of a computer it was forked from that lies on its way, drawn fainter.
struct GrainBenchSource: Sendable {
    let series: GrainSeries
    var fromNs: Int64?
    var throughNs: Int64?
    var isAncestor = false

    /// The source without its grain: what a bench compares, beside the grain's version, to know
    /// whether to count again.
    struct Stretch: Equatable {
        let fromNs: Int64?
        let throughNs: Int64?
        let isAncestor: Bool
    }

    var stretch: Stretch { Stretch(fromNs: fromNs, throughNs: throughNs, isAncestor: isAncestor) }
}

// MARK: - Style

/// How a bench's strata are drawn.
struct GrainBenchStyle: Equatable, Sendable {
    /// The height of one stratum.
    var pitch: CGFloat
    /// A mark's height for one line, two or three, and four or more.
    var barHeights: [CGFloat]
    /// Floors column x positions to whole points (used by the 58pt Optical Spine).
    var roundsColumnXDown = false
    /// How opaque a mark of the computer's own record and one of a computer it was forked from are.
    var ownAlpha: CGFloat = 0.86
    var ancestorAlpha: CGFloat = 0.42

    /// Pure density-mark strata for `OpticalSpineCanvasNSView` (annotations live on `chromeLayer`).
    static let opticalSpine = GrainBenchStyle(
        pitch: DesignGeometry.GrainBench.stratumPitch, barHeights: [2, 3, 4], roundsColumnXDown: true)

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

// MARK: - Projection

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

    var count: Int { xs.count }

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
                    projected = source.series.project(
                        columnCount: last - first + 1, t0: from, t1: through, keepsLater: keepsLater)
                } else if keepsLater {
                    first = columns - 1
                    projected = source.series.project(columnCount: 1, t0: from, t1: Int64.max)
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

// MARK: - Raster

/// Draws one stratum of a bench into an image of its own, `pitch` points tall.
enum GrainBenchRaster {
    /// The height of a mark for `count` lines in a column.
    static func barHeight(_ count: UInt64, style: GrainBenchStyle) -> CGFloat {
        let heights = style.barHeights
        guard heights.count >= 3 else { return 1 }
        return count == 1 ? heights[0] : count <= 3 ? heights[1] : heights[2]
    }

    /// A bitmap `width` by `height` points at `scale`, or nil when it is empty of size. Its origin
    /// is at the top left, in points, as the layers of a bench are laid out.
    static func context(width: CGFloat, height: CGFloat, scale: CGFloat) -> CGContext? {
        let pixelWidth = Int((width * scale).rounded(.up))
        let pixelHeight = Int((height * scale).rounded(.up))
        guard pixelWidth > 0, pixelHeight > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
        ctx.scaleBy(x: scale, y: -scale)
        return ctx
    }

    /// The image of stratum `stratum`, `width` points wide at `scale`, or nil when it is empty
    /// of size. Drawn with the top of the image at the top of the stratum.
    static func image(
        stratum: Int, columns: GrainBenchColumns, style: GrainBenchStyle, palette: Palette, width: CGFloat, scale: CGFloat
    ) -> CGImage? {
        guard let ctx = context(width: width, height: style.pitch, scale: scale) else { return nil }
        let mid = style.pitch / 2
        let ink = palette.swatch(.ink)

        func fill(_ rects: [CGRect], _ swatch: Swatch) {
            guard !rects.isEmpty else { return }
            ctx.setFillColor(swatch.cgColor)
            ctx.fill(rects)
        }

        if stratum < 4 {
            for (counts, alpha) in [(columns.ancestor[stratum], style.ancestorAlpha), (columns.own[stratum], style.ownAlpha)] {
                var rects: [CGRect] = []
                rects.reserveCapacity(columns.count / 2)
                for (column, n) in counts.enumerated() where n > 0 {
                    let h = barHeight(n, style: style)
                    let x = style.roundsColumnXDown ? columns.xs[column].rounded(.down) : columns.xs[column]
                    rects.append(CGRect(x: x, y: mid - h / 2, width: 1, height: h))
                }
                fill(rects, ink.opacity(Double(alpha)))
            }
        } else {
            // Reports are what a program said and nobody checked: dotted specks.
            var rects: [CGRect] = []
            for column in 0..<columns.count where columns.own[4][column] + columns.ancestor[4][column] > 0 {
                let x = style.roundsColumnXDown ? columns.xs[column].rounded(.down) : columns.xs[column]
                rects.append(CGRect(x: x, y: mid - 1.5, width: 1, height: 1))
                rects.append(CGRect(x: x, y: mid + 0.5, width: 1, height: 1))
            }
            fill(rects, ink.opacity(0.9))
        }

        return ctx.makeImage()
    }
}

// MARK: - Overlays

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

// MARK: - Live end

/// When a live bench draws next: once its live end has moved one whole point, never sooner than
/// `minimumSeconds` and never later than `maximumSeconds`.
enum GrainBenchClock {
    static let minimumSeconds: Double = 0.5
    static let maximumSeconds: Double = 60

    static func nowNs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000_000_000)
    }
}
