import AppKit
import QuartzCore
import RavineAppCore
import RavineClient

// The grain bench: a computer's record as five strata of density marks (Model, Tool, File,
// Host, Report) along a time axis, with the overlays drawn over it (a receipt's calipers, the
// timing needle, History's crosshair and the neutral `NOW` rule) for the workspace's spine.
//
// Each stratum is one offscreen `CGImage` on a layer of its own, so a lens that emphasizes one
// stratum only sets the opacity of the five layers and draws nothing again. The overlays are
// shape layers, moved without implicit animation. Nothing runs at rest: a live bench sleeps once
// until the live end has moved one whole point, and only while its window is visible.

// MARK: - Axis

/// A moment and where it sits across a bench.
struct GrainKnot: Equatable, Sendable {
    let timeNs: Int64
    let x: CGFloat
}

/// Where each moment sits across a bench: between two knots time runs evenly, so a bench can
/// follow an axis that is not linear in time, such as Overview's, whose checkpoints keep a least
/// step between them, or the spine's, whose checkpoints are evenly spaced.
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

    /// How long the live end takes to move one whole point: the time one point of the last
    /// interval stands for. Nil when there is no last interval.
    var nanosecondsPerPointAtEnd: Double? {
        guard knots.count >= 2 else { return nil }
        let a = knots[knots.count - 2], b = knots[knots.count - 1]
        let width = b.x - a.x
        guard width >= 1 else { return nil }
        return TimelineAxis.span(a.timeNs, b.timeNs) / Double(width)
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

/// Where a bench's strata and overlays sit, from the top of the bench.
struct GrainBenchStyle: Equatable, Sendable {
    /// The top of the first stratum.
    var strataTop: CGFloat
    /// The height of one stratum.
    var pitch: CGFloat
    /// A mark's height for one line, two or three, and four or more.
    var barHeights: [CGFloat]
    /// The width of one column of grain; a mark is one point wide inside it.
    var columnPitch: CGFloat = 2
    /// The bottom of what the calipers hold.
    var bandBottom: CGFloat
    /// Draws an amber tick in the Report stratum where the record has a gap.
    var drawsGapTicks = true
    /// Draws Host refused `=` and Report unreadable/gap overlays inside the stratum bitmap.
    var drawsStratumAnnotations = true
    /// Floors column x positions to whole points (used by the 58pt Optical Spine).
    var roundsColumnXDown = false
    /// How opaque a mark of the computer's own record and one of a computer it was forked from are.
    var ownAlpha: CGFloat = 0.86
    var ancestorAlpha: CGFloat = 0.42

    var strataBottom: CGFloat { strataTop + pitch * CGFloat(DesignGeometry.GrainBench.strataCount) }

    /// The spine's 58pt bench: rail above, five strata at 6pt, scale below.
    static let spine = GrainBenchStyle(
        strataTop: DesignGeometry.GrainBench.strataTop, pitch: DesignGeometry.GrainBench.stratumPitch,
        barHeights: [2, 3, 4], bandBottom: DesignGeometry.GrainBench.scaleTop)

    /// Pure density-mark strata for `OpticalSpineCanvasNSView` (annotations live on `chromeLayer`).
    static let opticalSpine = GrainBenchStyle(
        strataTop: DesignGeometry.GrainBench.strataTop, pitch: DesignGeometry.GrainBench.stratumPitch,
        barHeights: [2, 3, 4], bandBottom: DesignGeometry.GrainBench.scaleTop,
        drawsGapTicks: false, drawsStratumAnnotations: false, roundsColumnXDown: true)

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

    @_disfavoredOverload
    static func opacities(emphasized: Int?) -> [Float] {
        opacities(emphasized: emphasized.map { IndexSet(integer: $0) })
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
    var gap: [Bool] = []
    var unreadable: [Bool] = []

    var count: Int { xs.count }

    /// Projects every source onto `axis`, one column per `columnPitch` points of each interval
    /// between two knots. A moment on a knot is counted once, in the interval it starts.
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
            out.gap += Array(repeating: false, count: columns)
            out.unreadable += Array(repeating: false, count: columns)
            let isLastInterval = index == knots.count - 2
            for source in sources {
                let from = max(t0, source.fromNs ?? t0)
                let through = min(t1, source.throughNs ?? t1)
                if through >= from {
                    // The columns of the clipped stretch, inside this interval.
                    let span = TimelineAxis.span(t0, t1)
                    let startPart = span > 0 ? TimelineAxis.span(t0, from) / span : 0
                    let endPart = span > 0 ? TimelineAxis.span(t0, through) / span : 1
                    let first = min(columns - 1, max(0, Int(startPart * Double(columns))))
                    let last = min(columns - 1, max(first, Int((endPart * Double(columns)).rounded(.up)) - 1))
                    let projected = source.series.project(columnCount: last - first + 1, t0: from, t1: through)
                    for c in 0...(last - first) {
                        let column = base + first + c
                        for s in 0..<5 {
                            let n = projected.densities[s][c]
                            guard n > 0 else { continue }
                            if source.isAncestor { out.ancestor[s][column] &+= n } else { out.own[s][column] &+= n }
                        }
                        if projected.denied[c] { out.denied[column] = true }
                        if projected.control[c] { out.control[column] = true }
                        if projected.gap[c] { out.gap[column] = true }
                        if projected.unreadable[c] { out.unreadable[column] = true }
                    }
                }
                if isLastInterval, source.throughNs == nil, t1 < Int64.max {
                    let tailFrom = max(t1 + 1, source.fromNs ?? (t1 + 1))
                    let trailing = source.series.project(columnCount: 1, t0: tailFrom, t1: Int64.max)
                    let column = base + columns - 1
                    for s in 0..<5 {
                        let n = trailing.densities[s][0]
                        guard n > 0 else { continue }
                        if source.isAncestor { out.ancestor[s][column] &+= n } else { out.own[s][column] &+= n }
                    }
                    if trailing.denied[0] { out.denied[column] = true }
                    if trailing.control[0] { out.control[column] = true }
                    if trailing.gap[0] { out.gap[column] = true }
                    if trailing.unreadable[0] { out.unreadable[column] = true }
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

        guard style.drawsStratumAnnotations else {
            return ctx.makeImage()
        }

        if stratum == 3 {
            // A refused host: a carmine `=` in the Host stratum.
            var rects: [CGRect] = []
            for column in 0..<columns.count where columns.denied[column] {
                let x = columns.xs[column] - 1
                rects.append(CGRect(x: x, y: mid - 1.5, width: 3, height: 1))
                rects.append(CGRect(x: x, y: mid + 0.5, width: 3, height: 1))
            }
            fill(rects, palette.swatch(.carmine))
        }

        if stratum == 4 {
            // A line nobody can read: a hollow tick, since what it was is not known.
            ctx.setStrokeColor(palette.swatch(.ink2).opacity(0.95).cgColor)
            ctx.setLineWidth(1)
            for column in 0..<columns.count where columns.unreadable[column] {
                ctx.stroke(CGRect(x: columns.xs[column] - 0.5, y: mid - 2, width: 2, height: 4))
            }
            if style.drawsGapTicks {
                // A gap in the record: an amber tick, dashed through the stratum.
                var rects: [CGRect] = []
                for column in 0..<columns.count where columns.gap[column] {
                    var y: CGFloat = 0
                    while y < style.pitch {
                        rects.append(CGRect(x: columns.xs[column], y: y, width: 1, height: min(2, style.pitch - y)))
                        y += 3
                    }
                }
                fill(rects, palette.swatch(.amber))
            }
        }
        return ctx.makeImage()
    }
}

// MARK: - Overlays

/// A receipt held between two calipers on a bench, at `a` and `b`.
struct GrainCaliper: Equatable, Sendable {
    var a: CGFloat
    var b: CGFloat
    /// The calipers are held by a drag.
    var isHeld = false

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

/// The paths of a bench's overlays, in points from its top-left corner.
enum GrainBenchOverlayGeometry {
    /// The wash between the calipers.
    static func spanRect(_ caliper: GrainCaliper, style: GrainBenchStyle) -> CGRect {
        CGRect(x: caliper.lower, y: 0, width: max(0, caliper.upper - caliper.lower), height: style.bandBottom)
    }

    /// Two calipers: a hairline along the top and bottom of the span, a 2pt edge at each end
    /// and a handle bar standing across the strata.
    static func caliperPath(_ caliper: GrainCaliper, style: GrainBenchStyle, scale: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let a = crisp(caliper.lower, scale: scale), b = crisp(caliper.upper, scale: scale)
        let hair = 1 / max(scale, 1)
        path.addRect(CGRect(x: a, y: 0, width: max(0, b - a), height: hair))
        path.addRect(CGRect(x: a, y: style.bandBottom - hair, width: max(0, b - a), height: hair))
        let handleHeight = min(14, style.strataBottom - style.strataTop)
        let handleTop = style.strataTop + (style.strataBottom - style.strataTop - handleHeight) / 2
        for x in [a, b] {
            path.addRect(CGRect(x: x - 1, y: 0, width: 2, height: style.bandBottom))
            path.addRoundedRect(
                in: CGRect(x: x - 3, y: handleTop, width: 6, height: handleHeight), cornerWidth: 2, cornerHeight: 2)
        }
        return path
    }

    /// The timing needle: a hairline across the strata, capped from below by a small triangle.
    static func needlePath(x: CGFloat, style: GrainBenchStyle, scale: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let cx = crisp(x, scale: scale)
        let top = max(0, style.strataTop - 1)
        path.addRect(CGRect(x: cx, y: top, width: 1, height: style.bandBottom - top))
        path.move(to: CGPoint(x: cx - 2, y: style.bandBottom))
        path.addLine(to: CGPoint(x: cx + 3, y: style.bandBottom))
        path.addLine(to: CGPoint(x: cx + 0.5, y: style.bandBottom - 3))
        path.closeSubpath()
        return path
    }

    /// A vertical hairline through the whole bench, and a ring at `markY` when given.
    static func rulePath(x: CGFloat, height: CGFloat, markY: CGFloat?, scale: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let cx = crisp(x, scale: scale)
        path.addRect(CGRect(x: cx, y: 0, width: 1, height: height))
        if let markY {
            path.addEllipse(in: CGRect(x: cx + 0.5 - 3.5, y: markY - 3.5, width: 7, height: 7))
        }
        return path
    }

    /// A carmine tack at `x` and a broken carmine rail from `x` to `endX`, marking where record
    /// verification first failed.
    static func verifyFailPath(x: CGFloat, endX: CGFloat, style: GrainBenchStyle, scale: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let cx = crisp(x, scale: scale)
        let ex = max(cx, crisp(endX, scale: scale))
        let railY = max(2, style.strataTop - 6)
        path.addRect(CGRect(x: cx - 0.5, y: railY, width: 1.5, height: max(0, style.bandBottom - railY)))
        path.move(to: CGPoint(x: cx + 0.25, y: railY - 3))
        path.addLine(to: CGPoint(x: cx + 3.25, y: railY))
        path.addLine(to: CGPoint(x: cx + 0.25, y: railY + 3))
        path.addLine(to: CGPoint(x: cx - 2.75, y: railY))
        path.closeSubpath()
        var cursor = cx + 4
        let dash: CGFloat = 4
        let gap: CGFloat = 3
        while cursor < ex {
            let w = min(dash, ex - cursor)
            path.addRect(CGRect(x: cursor, y: railY - 1, width: w, height: 2))
            cursor += dash + gap
        }
        return path
    }

    /// `x` on a device pixel.
    static func crisp(_ x: CGFloat, scale: CGFloat) -> CGFloat {
        let scale = max(scale, 1)
        return (x * scale).rounded() / scale
    }
}

// MARK: - Live end

/// When a live bench draws next: once its live end has moved one whole point, never sooner than
/// `minimumSeconds` and never later than `maximumSeconds`.
enum GrainBenchClock {
    static let minimumSeconds: Double = 0.5
    static let maximumSeconds: Double = 60

    static func refreshDelaySeconds(axis: GrainAxis) -> Double? {
        guard let perPoint = axis.nanosecondsPerPointAtEnd, perPoint > 0 else { return nil }
        return min(max(perPoint / 1_000_000_000, minimumSeconds), maximumSeconds)
    }

    static func nowNs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000_000_000)
    }
}

// MARK: - View

/// Everything a bench draws, as SwiftUI hands it over.
struct GrainBenchContent {
    var sources: [GrainBenchSource]
    /// Changes whenever the grain of any source does.
    var grainVersion: UInt64
    var axis: GrainAxis
    var style: GrainBenchStyle
    var emphasizedStratum: Int? = nil
    var emphasizedStrata: IndexSet? = nil
    /// The live end of the axis moves with the clock, to `liveEndX`.
    var isLive = false
    var liveEndX: CGFloat? = nil
    var caliper: GrainCaliper? = nil
    var needleX: CGFloat? = nil
    var crosshairX: CGFloat? = nil
    var crosshairMarkY: CGFloat? = nil
    /// The neutral `NOW` rule; for a live bench, where its live end is.
    var nowX: CGFloat? = nil
    /// Where record verification first failed, if it did.
    var verifyFailX: CGFloat? = nil

    var resolvedEmphasizedStrata: IndexSet? {
        emphasizedStrata ?? emphasizedStratum.map { IndexSet(integer: $0) }
    }
}

/// Draws a bench: five stratum layers from offscreen images, and five overlay shape layers.
@MainActor
final class GrainBenchNSView: NSView {
    /// The palette of the SwiftUI environment; without one, the view's appearance.
    var palette: Palette? {
        didSet { if palette != oldValue { setNeedsRaster() } }
    }

    /// The clock of the live end, for tests.
    var clock: () -> Int64 = GrainBenchClock.nowNs
    /// Overrides window occlusion in tests without ordering a window on screen.
    var visibilityOverride: Bool?

    /// How many times the five stratum images were drawn.
    private(set) var rasterizeCount = 0
    /// How many times a live-end refresh timer was scheduled.
    private(set) var refreshScheduleCount = 0
    /// Whether a single sleep until the live end moves is scheduled.
    var isRefreshScheduled: Bool { refreshTask != nil }

    private(set) var content = GrainBenchContent(sources: [], grainVersion: 0, axis: GrainAxis(knots: []), style: .spine)
    /// Set by the first `apply`; until then there is nothing to draw.
    private var hasContent = false
    /// The axis last drawn, with the live end where the clock put it.
    private(set) var drawnAxis = GrainAxis(knots: [])
    private(set) var columns = GrainBenchColumns()

    private let root = CALayer()
    private(set) var stratumLayers: [CALayer] = []
    let spanFillLayer = CAShapeLayer()
    let caliperLayer = CAShapeLayer()
    let needleLayer = CAShapeLayer()
    let crosshairLayer = CAShapeLayer()
    let nowLayer = CAShapeLayer()
    let verifyFailLayer = CAShapeLayer()

    private struct RasterKey: Equatable {
        let grainVersion: UInt64
        let axis: GrainAxis
        let style: GrainBenchStyle
        let width: CGFloat
        let scale: CGFloat
        let palette: Palette
        let sources: [GrainBenchSource.Stretch]
    }

    private var rasterKey: RasterKey?
    private var needsRaster = true
    nonisolated(unsafe) private var refreshTask: Task<Void, Never>?
    private var liveNowNs: Int64?
    private var emphasisApplied = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        root.isGeometryFlipped = true
        root.masksToBounds = true
        layer?.addSublayer(root)
        for _ in 0..<DesignGeometry.GrainBench.strataCount {
            let stratum = CALayer()
            stratum.contentsGravity = .resize
            stratum.magnificationFilter = .nearest
            root.addSublayer(stratum)
            stratumLayers.append(stratum)
        }
        for overlay in [spanFillLayer, caliperLayer, nowLayer, verifyFailLayer, crosshairLayer, needleLayer] {
            overlay.lineWidth = 0
            overlay.isHidden = true
            root.addSublayer(overlay)
        }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        refreshTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    /// The pointer goes to the view under the bench.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var effectivePalette: Palette { palette(or: palette) }
    private var scale: CGFloat { pixelScale }

    // MARK: Content

    /// Takes what SwiftUI hands over. The grain is drawn again only when what it is drawn from
    /// changed; a lens moves opacities and an overlay moves shapes.
    func apply(_ next: GrainBenchContent) {
        let wasInitialized = hasContent
        let old = content
        content = next
        hasContent = true
        let oldSources = old.sources.map(\.stretch)
        let nextSources = next.sources.map(\.stretch)
        let scheduleInputsChanged =
            !wasInitialized || next.isLive != old.isLive || next.liveEndX != old.liveEndX || next.axis != old.axis
        if !wasInitialized || next.grainVersion != old.grainVersion || next.axis != old.axis || next.style != old.style
            || next.isLive != old.isLive || next.liveEndX != old.liveEndX || nextSources != oldSources {
            if next.axis != old.axis || next.isLive != old.isLive || (next.isLive && next.grainVersion != old.grainVersion) {
                liveNowNs = nil
            }
            setNeedsRaster()
        }
        if next.resolvedEmphasizedStrata != old.resolvedEmphasizedStrata || !emphasisApplied {
            applyEmphasis()
        }
        let axisBefore = drawnAxis
        _ = rasterIfNeeded()
        layoutOverlays()
        if scheduleInputsChanged && drawnAxis == axisBefore {
            scheduleRefresh()
        }
    }

    /// Sets each stratum layer's opacity for the lens. Nothing is drawn.
    private func applyEmphasis() {
        emphasisApplied = true
        let opacities = GrainBenchStyle.opacities(emphasized: content.resolvedEmphasizedStrata)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (layer, opacity) in zip(stratumLayers, opacities) { layer.opacity = opacity }
        CATransaction.commit()
    }

    private func setNeedsRaster() {
        needsRaster = true
        if superview != nil || window != nil { needsLayout = true }
    }

    /// The axis drawn now: SwiftUI's, with the live end at the clock's now.
    func currentAxis() -> GrainAxis {
        guard content.isLive, let endX = content.liveEndX else { return content.axis }
        let now = liveNowNs ?? clock()
        liveNowNs = now
        return content.axis.withLiveEnd(nowNs: now, x: endX)
    }

    /// Draws the five stratum images again when anything they are drawn from changed.
    @discardableResult
    func rasterIfNeeded() -> Bool {
        // A bench with no size or no content yet waits for both, so it draws once when they arrive.
        guard hasContent, bounds.width > 0, bounds.height > 0 else { return false }
        let axis = currentAxis()
        let width = bounds.width
        let key = RasterKey(
            grainVersion: content.grainVersion, axis: axis, style: content.style, width: width, scale: scale,
            palette: effectivePalette, sources: content.sources.map(\.stretch))
        guard needsRaster || key != rasterKey else { return false }
        needsRaster = false
        rasterKey = key
        let axisChanged = axis != drawnAxis
        drawnAxis = axis
        columns = GrainBenchColumns.project(sources: content.sources, axis: axis, columnPitch: content.style.columnPitch)
        rasterizeCount += 1
        let style = content.style
        let palette = effectivePalette
        let scale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.frame = bounds
        for (index, layer) in stratumLayers.enumerated() {
            layer.frame = CGRect(x: 0, y: style.strataTop + CGFloat(index) * style.pitch, width: width, height: style.pitch)
            layer.contentsScale = scale
            layer.contents = width > 0
                ? GrainBenchRaster.image(stratum: index, columns: columns, style: style, palette: palette, width: width, scale: scale)
                : nil
        }
        CATransaction.commit()
        if axisChanged { scheduleRefresh() }
        return true
    }

    /// Moves the overlays where `content` puts them. Nothing is drawn but the shapes.
    func layoutOverlays() {
        let palette = effectivePalette
        let style = content.style
        let scale = scale
        let height = max(bounds.height, style.bandBottom)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.frame = bounds
        for overlay in [spanFillLayer, caliperLayer, nowLayer, verifyFailLayer, crosshairLayer, needleLayer] {
            overlay.frame = bounds
            overlay.contentsScale = scale
        }
        if let caliper = content.caliper {
            spanFillLayer.path = CGPath(rect: GrainBenchOverlayGeometry.spanRect(caliper, style: style), transform: nil)
            spanFillLayer.fillColor = palette.swatch(.clayWash).opacity(caliper.isHeld ? 1.4 : 1).cgColor
            caliperLayer.path = GrainBenchOverlayGeometry.caliperPath(caliper, style: style, scale: scale)
            caliperLayer.fillColor = palette.swatch(.clay).cgColor
            spanFillLayer.isHidden = false
            caliperLayer.isHidden = false
        } else {
            spanFillLayer.isHidden = true
            caliperLayer.isHidden = true
        }
        if let x = content.needleX {
            needleLayer.path = GrainBenchOverlayGeometry.needlePath(x: x, style: style, scale: scale)
            needleLayer.fillColor = palette.swatch(.clay).cgColor
            needleLayer.isHidden = false
        } else {
            needleLayer.isHidden = true
        }
        if let x = content.crosshairX {
            crosshairLayer.path = GrainBenchOverlayGeometry.rulePath(x: x, height: height, markY: content.crosshairMarkY, scale: scale)
            crosshairLayer.fillColor = palette.swatch(.clay).cgColor
            crosshairLayer.isHidden = false
        } else {
            crosshairLayer.isHidden = true
        }
        if let x = content.nowX ?? (content.isLive ? content.liveEndX : nil) {
            nowLayer.path = GrainBenchOverlayGeometry.rulePath(x: x, height: height, markY: nil, scale: scale)
            nowLayer.fillColor = palette.swatch(.lineStrong).cgColor
            nowLayer.isHidden = false
        } else {
            nowLayer.isHidden = true
        }
        if let x = content.verifyFailX {
            let endX = content.liveEndX ?? content.nowX ?? drawnAxis.knots.last?.x ?? bounds.width
            verifyFailLayer.path = GrainBenchOverlayGeometry.verifyFailPath(x: x, endX: endX, style: style, scale: scale)
            verifyFailLayer.fillColor = palette.swatch(.carmine).cgColor
            verifyFailLayer.isHidden = false
        } else {
            verifyFailLayer.isHidden = true
        }
        CATransaction.commit()
    }

    // MARK: Live end

    /// Whether the bench shows on screen now: in a window that is not hidden or covered.
    var isVisibleOnScreen: Bool {
        if let visibilityOverride { return visibilityOverride && !isHiddenOrHasHiddenAncestor }
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        return window.occlusionState.contains(.visible)
    }

    /// Sleeps once until the live end has moved one whole point, then draws and sleeps again.
    /// Nothing is scheduled for a bench that is not live or not on screen.
    func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        guard content.isLive, content.liveEndX != nil, isVisibleOnScreen,
              let delay = GrainBenchClock.refreshDelaySeconds(axis: drawnAxis)
        else { return }
        refreshScheduleCount += 1
        refreshTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.refreshTask = nil
            self.liveNowNs = self.clock()
            self.needsRaster = true
            self.rasterIfNeeded()
            self.layoutOverlays()
            if self.refreshTask == nil { self.scheduleRefresh() }
        }
    }

    func tearDown() {
        refreshTask?.cancel()
        refreshTask = nil
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: AppKit

    override func layout() {
        super.layout()
        rasterIfNeeded()
        layoutOverlays()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed {
            needsRaster = true
            rasterIfNeeded()
            layoutOverlays()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsRaster = true
        rasterIfNeeded()
        layoutOverlays()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsRaster = true
        rasterIfNeeded()
        layoutOverlays()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(occlusionChanged(_:)),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
            rasterIfNeeded()
            layoutOverlays()
        }
        scheduleRefresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        scheduleRefresh()
    }

    @objc private func occlusionChanged(_ note: Notification) {
        // Back on screen, the live end catches up at once.
        if isVisibleOnScreen, content.isLive {
            liveNowNs = clock()
            needsRaster = true
            rasterIfNeeded()
            layoutOverlays()
        }
        scheduleRefresh()
    }
}
