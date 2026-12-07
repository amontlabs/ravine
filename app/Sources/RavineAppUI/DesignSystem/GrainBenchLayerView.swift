import AppKit
import CoreText
import QuartzCore
import RavineAppCore
import RavineClient
import SwiftUI

// The grain bench: a computer's record as five strata of density marks (Model, Tool, File,
// Host, Report) along a time axis, with the overlays drawn over it (a receipt's calipers, the
// timing needle, History's crosshair and the neutral `NOW` rule). Overview's lanes and the
// workspace's spine draw it alike.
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
    /// How opaque a mark of the computer's own record and one of a computer it was forked from are.
    var ownAlpha: CGFloat = 0.86
    var ancestorAlpha: CGFloat = 0.42

    var strataBottom: CGFloat { strataTop + pitch * CGFloat(DesignGeometry.GrainBench.strataCount) }

    /// The spine's 58pt bench: rail above, five strata at 6pt, scale below.
    static let spine = GrainBenchStyle(
        strataTop: DesignGeometry.GrainBench.strataTop, pitch: DesignGeometry.GrainBench.stratumPitch,
        barHeights: [2, 3, 4], bandBottom: DesignGeometry.GrainBench.scaleTop)

    /// An Overview lane: five strata at 4pt below the computer's line at `strataTop`. The line
    /// already marks gaps, so the lane draws none of its own.
    static func lane(strataTop: CGFloat, height: CGFloat) -> GrainBenchStyle {
        GrainBenchStyle(
            strataTop: strataTop, pitch: DesignGeometry.OverviewTimeline.grainStratumPitch, barHeights: [1, 2, 3],
            bandBottom: height, drawsGapTicks: false, ownAlpha: 0.8)
    }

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

    /// The image of stratum `stratum`, `width` points wide at `scale`, or nil when it is empty
    /// of size. Drawn with the top of the image at the top of the stratum.
    static func image(
        stratum: Int, columns: GrainBenchColumns, style: GrainBenchStyle, palette: Palette, width: CGFloat, scale: CGFloat
    ) -> CGImage? {
        let pixelWidth = Int((width * scale).rounded(.up))
        let pixelHeight = Int((style.pitch * scale).rounded(.up))
        guard pixelWidth > 0, pixelHeight > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        // Top-left origin in points, as the bench's layers are laid out.
        ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
        ctx.scaleBy(x: scale, y: -scale)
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
                for (column, n) in counts.enumerated() where n > 0 {
                    let h = barHeight(n, style: style)
                    rects.append(CGRect(x: columns.xs[column], y: mid - h / 2, width: 1, height: h))
                }
                fill(rects, ink.opacity(Double(alpha)))
            }
        } else {
            // Reports are what a program said and nobody checked: dotted specks.
            var rects: [CGRect] = []
            for column in 0..<columns.count where columns.own[4][column] + columns.ancestor[4][column] > 0 {
                let x = columns.xs[column]
                rects.append(CGRect(x: x, y: mid - 1.5, width: 1, height: 1))
                rects.append(CGRect(x: x, y: mid + 0.5, width: 1, height: 1))
            }
            fill(rects, ink.opacity(0.9))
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

/// A grain bench in SwiftUI, drawn by `GrainBenchNSView`. It takes no clicks: the view it sits
/// under handles the pointer.
struct GrainBenchLayerView: NSViewRepresentable {
    let content: GrainBenchContent

    func makeNSView(context: Context) -> GrainBenchNSView {
        let view = GrainBenchNSView()
        view.palette = context.environment.palette
        view.apply(content)
        return view
    }

    func updateNSView(_ view: GrainBenchNSView, context: Context) {
        view.palette = context.environment.palette
        view.apply(content)
    }

    static func dismantleNSView(_ view: GrainBenchNSView, coordinator: ()) {
        view.tearDown()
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

    private struct SourceKey: Equatable {
        let fromNs: Int64?
        let throughNs: Int64?
        let isAncestor: Bool

        init(_ source: GrainBenchSource) {
            fromNs = source.fromNs
            throughNs = source.throughNs
            isAncestor = source.isAncestor
        }
    }

    private struct RasterKey: Equatable {
        let grainVersion: UInt64
        let axis: GrainAxis
        let style: GrainBenchStyle
        let width: CGFloat
        let scale: CGFloat
        let palette: Palette
        let sources: [SourceKey]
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

    var effectivePalette: Palette {
        if let palette { return palette }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return Palette(scheme: dark ? .dark : .light, highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }

    private var scale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    // MARK: Content

    /// Takes what SwiftUI hands over. The grain is drawn again only when what it is drawn from
    /// changed; a lens moves opacities and an overlay moves shapes.
    func apply(_ next: GrainBenchContent) {
        let wasInitialized = hasContent
        let old = content
        content = next
        hasContent = true
        let oldSources = old.sources.map(SourceKey.init)
        let nextSources = next.sources.map(SourceKey.init)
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
            palette: effectivePalette, sources: content.sources.map(SourceKey.init))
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

// MARK: - 58pt Optical Spine Canvas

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
}

/// Hover or drag-preview readout displayed in the Spine's left cap.
struct OpticalSpineReadout: Equatable, Sendable {
    let title: String
    let value: String
    var isClay: Bool = false
}

/// Complete immutable snapshot handed to `OpticalSpineCanvasNSView`.
struct OpticalSpineModel {
    let computerId: UInt64
    let lineage: [OpticalSpineSegment]
    let marks: [OpticalSpineMark]
    let ownStartNs: Int64
    let t0Ns: Int64
    let t1Ns: Int64
    let isLive: Bool
    let sources: [GrainBenchSource]
    let grainVersion: UInt64
    let gapTimesNs: [Int64]
    let activeLens: ComputerLens
    let activeSpan: ReceiptSpan?
    let selectedLineSpan: SelectedRecordTimeSpan?
    let verifyFailTimeNs: Int64?
    let verifyFailSeq: UInt64?
    let recorderBehind: Bool
    let recorderBehindFromNs: Int64?
}

/// 120fps dual-layer CoreGraphics + CALayer host for the 58pt Optical Spine center bench.
struct OpticalSpineCanvasView: NSViewRepresentable {
    let model: OpticalSpineModel
    let onReadoutChange: @MainActor (OpticalSpineReadout?) -> Void
    let onOpenReceipt: @MainActor (ReceiptSpan) -> Void
    let onJumpToStratumTime: @MainActor (Int, Int64) -> Void

    func makeNSView(context: Context) -> OpticalSpineCanvasNSView {
        let view = OpticalSpineCanvasNSView()
        view.palette = context.environment.palette
        view.onReadoutChange = onReadoutChange
        view.onOpenReceipt = onOpenReceipt
        view.onJumpToStratumTime = onJumpToStratumTime
        view.apply(model)
        return view
    }

    func updateNSView(_ view: OpticalSpineCanvasNSView, context: Context) {
        view.palette = context.environment.palette
        view.onReadoutChange = onReadoutChange
        view.onOpenReceipt = onOpenReceipt
        view.onJumpToStratumTime = onJumpToStratumTime
        view.apply(model)
    }

    static func dismantleNSView(_ view: OpticalSpineCanvasNSView, coordinator: ()) {
        view.tearDown()
    }
}

/// Dual-layer CoreGraphics + CALayer 58pt Optical Spine canvas matching `design/workbench/index.html`.
///
/// Static layers (`backdropLayer`, 5 `stratumLayers`, `chromeLayer`) rasterize into cached
/// `CGImage`s only when their inputs change; lens switches adjust only `stratumLayers[i].opacity`,
/// and 120fps pointer hover, caliper dragging, sweep boxes, and selection timing needles update
/// solely `CAShapeLayer` paths without re-rasterizing any bitmap.
@MainActor
final class OpticalSpineCanvasNSView: NSView {
    var palette: Palette? {
        didSet {
            if palette != oldValue {
                invalidateStatic()
                updateAllLayers()
            }
        }
    }

    var onReadoutChange: (@MainActor (OpticalSpineReadout?) -> Void)?
    var onOpenReceipt: (@MainActor (ReceiptSpan) -> Void)?
    var onJumpToStratumTime: (@MainActor (Int, Int64) -> Void)?

    private var model: OpticalSpineModel?
    private var liveNowNs: Int64?
    private var hoverPoint: CGPoint?
    private var lastReadout: OpticalSpineReadout?
    private var activeDrag: ActiveDrag?
    private var previewSpan: ReceiptSpan?
    private var trackingArea: NSTrackingArea?
    private var currentCursor: CursorKind = .arrow
    nonisolated(unsafe) private var refreshTask: Task<Void, Never>?
    nonisolated(unsafe) private var escapeMonitor: Any?

    private let root = CALayer()
    private let backdropLayer = CALayer()
    private var stratumLayers: [CALayer] = []
    private let chromeLayer = CALayer()
    private let spanFillLayer = CAShapeLayer()
    private let caliperLayer = CAShapeLayer()
    private let caliperKnurlLayer = CAShapeLayer()
    private let verifyEraseLayer = CAShapeLayer()
    private let verifyFailLayer = CAShapeLayer()
    private let needleDimLayer = CAShapeLayer()
    private let needleLayer = CAShapeLayer()
    private let hoverLayer = CAShapeLayer()
    private let sweepLayer = CAShapeLayer()

    private struct SourceKey: Equatable {
        let fromNs: Int64?
        let throughNs: Int64?
        let isAncestor: Bool

        init(_ s: GrainBenchSource) {
            fromNs = s.fromNs
            throughNs = s.throughNs
            isAncestor = s.isAncestor
        }
    }

    private struct StrataKey: Equatable {
        let computerId: UInt64
        let grainVersion: UInt64
        let t0Ns: Int64
        let t1Ns: Int64
        let ownStartNs: Int64
        let lineage: [OpticalSpineSegment]
        let sources: [SourceKey]
        let width: Int
        let scale: CGFloat
        let palette: Palette
    }

    private struct ChromeKey: Equatable {
        let strata: StrataKey
        let marks: [OpticalSpineMark]
        let span: ReceiptSpan?
        let gapTimesNs: [Int64]
        let verifyFailTimeNs: Int64?
        let verifyFailSeq: UInt64?
        let recorderBehind: Bool
        let recorderBehindFromNs: Int64?
    }

    private enum DragMode { case a, b, slide, sweep }

    private struct ActiveDrag {
        var mode: DragMode?
        let x0: CGFloat
        let y0: CGFloat
        var x: CGFloat
        var moved: Bool
        let shift: Bool
        let inBand: Bool
        let markSignature: [UInt64]
    }

    private enum CursorKind: Equatable {
        case arrow, crosshair, pointingHand, resize, openHand, closedHand

        @MainActor var nsCursor: NSCursor {
            switch self {
            case .arrow: .arrow
            case .crosshair: .crosshair
            case .pointingHand: .pointingHand
            case .resize: .columnResize
            case .openHand: .openHand
            case .closedHand: .closedHand
            }
        }
    }

    private var cachedStrataKey: StrataKey?
    private var cachedChromeKey: ChromeKey?
    private var cachedColumns = GrainBenchColumns()
    private var appliedLens: ComputerLens?

    private static let padLeft = DesignGeometry.GrainBench.padLeft
    private static let padRight = DesignGeometry.GrainBench.padRight
    private static let strataTop = DesignGeometry.GrainBench.strataTop
    private static let stratumPitch = DesignGeometry.GrainBench.stratumPitch
    private static let scaleTop = DesignGeometry.GrainBench.scaleTop
    private static let benchHeight = DesignGeometry.GrainBench.height
    private static let railY = DesignGeometry.GrainBench.railBaseline

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        root.isGeometryFlipped = true
        root.masksToBounds = true
        layer?.addSublayer(root)

        backdropLayer.contentsGravity = .resize
        backdropLayer.magnificationFilter = .nearest
        root.addSublayer(backdropLayer)

        for _ in 0..<DesignGeometry.GrainBench.strataCount {
            let stratum = CALayer()
            stratum.contentsGravity = .resize
            stratum.magnificationFilter = .nearest
            root.addSublayer(stratum)
            stratumLayers.append(stratum)
        }

        chromeLayer.contentsGravity = .resize
        chromeLayer.magnificationFilter = .nearest
        root.addSublayer(chromeLayer)

        for overlay in [
            spanFillLayer, caliperLayer, caliperKnurlLayer,
            verifyEraseLayer, verifyFailLayer,
            needleDimLayer, needleLayer,
            hoverLayer, sweepLayer,
        ] {
            overlay.lineWidth = 0
            overlay.isHidden = true
            root.addSublayer(overlay)
        }
        sweepLayer.fillColor = nil
        sweepLayer.lineWidth = 1
        sweepLayer.lineDashPattern = [3, 2]

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Timeline bench")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        refreshTask?.cancel()
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        NotificationCenter.default.removeObserver(self)
    }

    /// Converts an AppKit event location into `root`'s top-left coordinate space.
    /// `OpticalSpineCanvasNSView` keeps the default unflipped backing layer and flips `root` once
    /// (matching `GrainBenchNSView` and `OverviewTimelineCanvasNSView`) so all `CGImage` strata
    /// and `CAShapeLayer` overlays share top-left coordinates without double-flipping.
    private func topLeftPoint(for event: NSEvent) -> CGPoint {
        let raw = convert(event.locationInWindow, from: nil)
        return CGPoint(x: raw.x, y: bounds.height - raw.y)
    }

    private var effectivePalette: Palette {
        if let palette { return palette }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return Palette(
            scheme: dark ? .dark : .light,
            highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }

    private var backingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    func apply(_ next: OpticalSpineModel) {
        let old = model
        model = next
        if let drag = activeDrag, drag.markSignature != next.marks.map(\.id) {
            cancelActiveDrag()
        }
        if old?.computerId != next.computerId || old?.isLive != next.isLive || old?.grainVersion != next.grainVersion {
            liveNowNs = nil
        }
        if appliedLens != next.activeLens {
            applyLensEmphasis(next.activeLens)
        }
        updateAllLayers()
        if old?.computerId != next.computerId || old?.isLive != next.isLive || old?.t0Ns != next.t0Ns {
            scheduleLiveRefresh()
        }
    }

    func tearDown() {
        refreshTask?.cancel()
        refreshTask = nil
        stopEscapeMonitor()
        setCursor(.arrow)
        NotificationCenter.default.removeObserver(self)
    }

    private func invalidateStatic() {
        cachedStrataKey = nil
        cachedChromeKey = nil
    }

    // MARK: Coordinate math

    private func resolvedTimeBounds(for m: OpticalSpineModel) -> (t0: Int64, t1: Int64) {
        let t0 = m.t0Ns
        let baseEnd: Int64
        if m.isLive {
            let now = liveNowNs ?? GrainBenchClock.nowNs()
            liveNowNs = now
            baseEnd = max(m.t1Ns, now)
        } else {
            baseEnd = m.t1Ns
        }
        let minEnd = t0 &+ 60_000_000_000
        return (t0, max(baseEnd, minEnd))
    }

    private func xForTime(_ ns: Int64, t0: Int64, t1: Int64, width: CGFloat) -> CGFloat {
        let usable = max(1, width - Self.padLeft - Self.padRight)
        let span = max(60_000_000_000.0, TimelineAxis.span(t0, t1))
        let dt: Double = ns >= t0 ? TimelineAxis.span(t0, ns) : -TimelineAxis.span(ns, t0)
        return Self.padLeft + CGFloat(dt / span) * usable
    }

    private func timeForX(_ x: CGFloat, t0: Int64, t1: Int64, width: CGFloat) -> Int64 {
        let usable = max(1, width - Self.padLeft - Self.padRight)
        let span = max(60_000_000_000.0, TimelineAxis.span(t0, t1))
        let part = Double((x - Self.padLeft) / usable)
        let delta = part * span
        if delta >= 0 {
            let clamped = min(delta, Double(Int64.max - t0))
            return t0 &+ Int64(clamped.rounded())
        } else {
            let mag = min(-delta, Double(UInt64(bitPattern: t0 &- Int64.min)))
            return t0 &- Int64(mag.rounded())
        }
    }

    private func effectiveSpan(for m: OpticalSpineModel) -> ReceiptSpan? {
        previewSpan ?? m.activeSpan
    }

    private func resolvedSpanXs(
        _ span: ReceiptSpan?, in m: OpticalSpineModel, t0: Int64, t1: Int64, width: CGFloat
    ) -> (xa: CGFloat, xb: CGFloat, effectiveFromId: UInt64?)? {
        guard let span, let mt = m.marks.first(where: { $0.id == span.to }) else { return nil }
        let ta: Int64
        let fromId: UInt64?
        if let explicitFrom = span.from {
            fromId = explicitFrom
            ta = m.marks.first(where: { $0.id == explicitFrom })?.createdAtNs ?? m.ownStartNs
        } else {
            let own = m.marks.filter(\.isOwn)
            if let idx = own.firstIndex(where: { $0.id == span.to }), idx > 0 {
                fromId = own[idx - 1].id
                ta = own[idx - 1].createdAtNs
            } else if let prior = m.marks.last(where: { !$0.isOwn && $0.createdAtNs < mt.createdAtNs }) {
                fromId = prior.id
                ta = prior.createdAtNs
            } else {
                fromId = nil
                ta = m.ownStartNs
            }
        }
        return (xForTime(ta, t0: t0, t1: t1, width: width), xForTime(mt.createdAtNs, t0: t0, t1: t1, width: width), fromId)
    }

    // MARK: Rendering

    private func applyLensEmphasis(_ lens: ComputerLens) {
        appliedLens = lens
        let opacities = GrainBenchStyle.opacities(emphasized: GrainBenchStyle.emphasizedStrata(for: lens))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (layer, opacity) in zip(stratumLayers, opacities) {
            layer.opacity = opacity
        }
        CATransaction.commit()
    }

    private func updateAllLayers() {
        guard let m = model, bounds.width >= 8, bounds.height > 0 else { return }
        let width = bounds.width
        let intWidth = Int(width.rounded())
        let scale = backingScale
        let palette = effectivePalette
        let (t0, t1) = resolvedTimeBounds(for: m)
        let span = effectiveSpan(for: m)

        let strataKey = StrataKey(
            computerId: m.computerId, grainVersion: m.grainVersion, t0Ns: t0, t1Ns: t1,
            ownStartNs: m.ownStartNs, lineage: m.lineage, sources: m.sources.map(SourceKey.init),
            width: intWidth, scale: scale, palette: palette)
        let chromeKey = ChromeKey(
            strata: strataKey, marks: m.marks, span: span, gapTimesNs: m.gapTimesNs,
            verifyFailTimeNs: m.verifyFailTimeNs, verifyFailSeq: m.verifyFailSeq,
            recorderBehind: m.recorderBehind, recorderBehindFromNs: m.recorderBehindFromNs)

        let needsStrata = strataKey != cachedStrataKey
        let needsChrome = needsStrata || chromeKey != cachedChromeKey

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.frame = bounds

        if needsStrata {
            cachedStrataKey = strataKey
            let axis = GrainAxis(knots: [
                GrainKnot(timeNs: t0, x: Self.padLeft),
                GrainKnot(timeNs: t1, x: max(Self.padLeft + 1, width - Self.padRight)),
            ])
            let columns = GrainBenchColumns.project(sources: m.sources, axis: axis, columnPitch: 2)
            cachedColumns = columns

            backdropLayer.frame = CGRect(x: 0, y: 0, width: width, height: Self.benchHeight)
            backdropLayer.contentsScale = scale
            backdropLayer.contents = renderBackdrop(m: m, t0: t0, t1: t1, width: width, scale: scale, palette: palette)

            for st in 0..<DesignGeometry.GrainBench.strataCount {
                let layer = stratumLayers[st]
                layer.frame = CGRect(
                    x: 0, y: Self.strataTop + CGFloat(st) * Self.stratumPitch,
                    width: width, height: Self.stratumPitch)
                layer.contentsScale = scale
                layer.contents = renderStratum(st: st, columns: columns, width: width, scale: scale, palette: palette)
            }
            applyLensEmphasis(m.activeLens)
        }

        if needsChrome {
            cachedChromeKey = chromeKey
            chromeLayer.frame = CGRect(x: 0, y: 0, width: width, height: Self.benchHeight)
            chromeLayer.contentsScale = scale
            chromeLayer.contents = renderChrome(
                m: m, columns: cachedColumns, span: span, t0: t0, t1: t1,
                width: width, scale: scale, palette: palette)
        }

        layoutDynamicOverlays(m: m, span: span, t0: t0, t1: t1, width: width, scale: scale, palette: palette)
        CATransaction.commit()
    }

    private func makeBitmapContext(width: CGFloat, height: CGFloat, scale: CGFloat) -> CGContext? {
        let pxW = Int((width * scale).rounded(.up))
        let pxH = Int((height * scale).rounded(.up))
        guard pxW > 0, pxH > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: scale, y: -scale)
        return ctx
    }

    private func renderBackdrop(
        m: OpticalSpineModel, t0: Int64, t1: Int64, width: CGFloat, scale: CGFloat, palette: Palette
    ) -> CGImage? {
        guard let ctx = makeBitmapContext(width: width, height: Self.benchHeight, scale: scale) else { return nil }
        if m.lineage.count > 1 {
            ctx.setFillColor(palette.swatch(.e0).opacity(0.55).cgColor)
            for i in 0..<(m.lineage.count - 1) {
                let a = xForTime(m.lineage[i].startNs, t0: t0, t1: t1, width: width)
                let b = xForTime(m.lineage[i + 1].startNs, t0: t0, t1: t1, width: width)
                if b > a { ctx.fill(CGRect(x: a, y: 0, width: b - a, height: Self.scaleTop)) }
            }
        }
        ctx.setFillColor(palette.swatch(.e0).cgColor)
        ctx.fill(CGRect(x: 0, y: Self.scaleTop, width: width, height: Self.benchHeight - Self.scaleTop))
        return ctx.makeImage()
    }

    private func renderStratum(
        st: Int, columns: GrainBenchColumns, width: CGFloat, scale: CGFloat, palette: Palette
    ) -> CGImage? {
        guard let ctx = makeBitmapContext(width: width, height: Self.stratumPitch, scale: scale) else { return nil }
        let mid = Self.stratumPitch / 2
        let ink = palette.swatch(.ink)

        if st < 4 {
            for (counts, alpha) in [(columns.ancestor[st], 0.42), (columns.own[st], 0.86)] {
                var rects: [CGRect] = []
                rects.reserveCapacity(columns.count / 2)
                for col in 0..<columns.count {
                    let n = counts[col]
                    guard n > 0 else { continue }
                    let h: CGFloat = n == 1 ? 2 : (n <= 3 ? 3 : 4)
                    rects.append(CGRect(x: columns.xs[col].rounded(.down), y: mid - h / 2, width: 1, height: h))
                }
                if !rects.isEmpty {
                    ctx.setFillColor(ink.opacity(alpha).cgColor)
                    ctx.fill(rects)
                }
            }
        } else {
            var rects: [CGRect] = []
            for col in 0..<columns.count where columns.own[4][col] + columns.ancestor[4][col] > 0 {
                let cx = columns.xs[col].rounded(.down)
                rects.append(CGRect(x: cx, y: mid - 1.5, width: 1, height: 1))
                rects.append(CGRect(x: cx, y: mid + 0.5, width: 1, height: 1))
            }
            if !rects.isEmpty {
                ctx.setFillColor(ink.opacity(0.9).cgColor)
                ctx.fill(rects)
            }
        }
        return ctx.makeImage()
    }

    private func renderChrome(
        m: OpticalSpineModel, columns: GrainBenchColumns, span: ReceiptSpan?,
        t0: Int64, t1: Int64, width: CGFloat, scale: CGFloat, palette: Palette
    ) -> CGImage? {
        guard let ctx = makeBitmapContext(width: width, height: Self.benchHeight, scale: scale) else { return nil }
        let endX = xForTime(t1, t0: t0, t1: t1, width: width)

        // 1. Refused hosts: carmine "=" in Host stratum (always full alpha).
        do {
            let yc = Self.strataTop + 3 * Self.stratumPitch + 3
            var rects: [CGRect] = []
            for col in 0..<columns.count where columns.denied[col] {
                let cx = columns.xs[col].rounded(.down)
                rects.append(CGRect(x: cx - 1, y: yc - 1.5, width: 3, height: 1))
                rects.append(CGRect(x: cx - 1, y: yc + 0.5, width: 3, height: 1))
            }
            if !rects.isEmpty {
                ctx.setFillColor(palette.swatch(.carmine).cgColor)
                ctx.fill(rects)
            }
        }

        // 2. Unreadable lines: hollow 2x4 rect at y = 41.5.
        do {
            ctx.setStrokeColor(palette.swatch(.ink2).opacity(0.95).cgColor)
            ctx.setLineWidth(1)
            for col in 0..<columns.count where columns.unreadable[col] {
                let cx = columns.xs[col].rounded(.down)
                ctx.stroke(CGRect(x: cx - 0.5, y: 41.5, width: 2, height: 4))
            }
        }

        // 3. Control ticks hanging below the rail (y = 12..16).
        do {
            var rects: [CGRect] = []
            for col in 0..<columns.count where col < columns.control.count && columns.control[col] {
                rects.append(CGRect(x: columns.xs[col].rounded(.down), y: 12, width: 1, height: 4))
            }
            if !rects.isEmpty {
                ctx.setFillColor(palette.swatch(.ink3).opacity(0.9).cgColor)
                ctx.fill(rects)
            }
        }

        // 4. Rail at y = 11, broken amber at record gaps.
        let gx = m.gapTimesNs.map { xForTime($0, t0: t0, t1: t1, width: width) }.sorted()
        do {
            ctx.setFillColor(palette.swatch(.ink3).opacity(0.7).cgColor)
            var fromX = xForTime(t0, t0: t0, t1: t1, width: width)
            for g in gx {
                if g - 3 > fromX {
                    ctx.fill(CGRect(x: fromX, y: Self.railY, width: g - 3 - fromX, height: 1))
                }
                fromX = max(fromX, g + 3)
            }
            if endX > fromX {
                ctx.fill(CGRect(x: fromX, y: Self.railY, width: endX - fromX, height: 1))
            }
        }

        // 5. Recorder behind: amber dashed tail past behindFrom.
        if m.recorderBehind, let behindFrom = m.recorderBehindFromNs {
            let bx = max(xForTime(t0, t0: t0, t1: t1, width: width), xForTime(behindFrom, t0: t0, t1: t1, width: width))
            if endX > bx {
                ctx.setFillColor(palette.swatch(.e2).cgColor)
                ctx.fill(CGRect(x: bx, y: Self.railY, width: endX - bx, height: 1))
                var dashes: [CGRect] = []
                var xx = bx.rounded()
                while xx < endX {
                    dashes.append(CGRect(x: xx, y: Self.railY, width: min(2, endX - xx), height: 1))
                    xx += 3
                }
                ctx.setFillColor(palette.swatch(.amber).cgColor)
                ctx.fill(dashes)
            }
        }

        // 6. Gap amber caps and vertical dashed curtain (y = 0..47).
        if !gx.isEmpty {
            var gapRects: [CGRect] = []
            for g in gx {
                gapRects.append(CGRect(x: g - 3, y: Self.railY, width: 2, height: 1))
                gapRects.append(CGRect(x: g + 1, y: Self.railY, width: 2, height: 1))
                let rx = g.rounded()
                var y: CGFloat = 0
                while y < Self.scaleTop {
                    gapRects.append(CGRect(x: rx, y: y, width: 1, height: min(2, Self.scaleTop - y)))
                    y += 4
                }
            }
            ctx.setFillColor(palette.swatch(.amber).cgColor)
            ctx.fill(gapRects)
        }

        // 7. Full-height fork dividers at each child's start.
        if m.lineage.count > 1 {
            ctx.setFillColor(palette.swatch(.line2).cgColor)
            for i in 1..<m.lineage.count {
                let fx = xForTime(m.lineage[i].startNs, t0: t0, t1: t1, width: width).rounded()
                ctx.fill(CGRect(x: fx, y: 0, width: 1, height: Self.benchHeight))
            }
        }

        // 8. Vertical checkpoint stems (ancestor marks at 0.55 alpha).
        for mk in m.marks {
            let sx = xForTime(mk.createdAtNs, t0: t0, t1: t1, width: width).rounded()
            let alpha = mk.isOwn ? 1.0 : 0.55
            switch mk.trigger {
            case .asked:
                ctx.setFillColor(palette.swatch(.ink).opacity(alpha).cgColor)
                ctx.fill(CGRect(x: sx - 1, y: 2, width: 2, height: 9))
            case .scheduled:
                ctx.setFillColor(palette.swatch(.ink2).opacity(alpha).cgColor)
                ctx.fill(CGRect(x: sx, y: 6, width: 1, height: 5))
            case .beforeRestore, .beforeDrop:
                ctx.setStrokeColor(palette.swatch(.ink2).opacity(alpha).cgColor)
                ctx.setLineWidth(1)
                ctx.strokeEllipse(in: CGRect(x: sx + 0.5 - 3, y: 7.5 - 3, width: 6, height: 6))
            }
        }

        // 9. Collision-thinned #N numbers along the rail (6pt clearance, receipt endpoints win).
        let spanInfo = resolvedSpanXs(span, in: m, t0: t0, t1: t1, width: width)
        let endFromId = spanInfo?.effectiveFromId
        let endToId = span?.to
        let monoTagFont = RavineFonts.monoNSFont(size: 9.5, weight: .medium)

        struct Obstacle { let a: CGFloat; let b: CGFloat; let owner: UInt64? }
        var blocks: [Obstacle] = []
        for mk in m.marks {
            let sx = xForTime(mk.createdAtNs, t0: t0, t1: t1, width: width).rounded()
            let isRing = mk.trigger == .beforeRestore || mk.trigger == .beforeDrop
            blocks.append(isRing ? Obstacle(a: sx - 3, b: sx + 4, owner: mk.id) : Obstacle(a: sx - 1.5, b: sx + 1.5, owner: mk.id))
        }
        for i in 1..<m.lineage.count {
            let fx = xForTime(m.lineage[i].startNs, t0: t0, t1: t1, width: width).rounded()
            blocks.append(Obstacle(a: fx - 1, b: fx + 1, owner: nil))
        }
        for g in gx { blocks.append(Obstacle(a: g - 3, b: g + 3, owner: nil)) }
        if let vTime = m.verifyFailTimeNs {
            let vx = xForTime(vTime, t0: t0, t1: t1, width: width).rounded()
            blocks.append(Obstacle(a: vx - 4, b: vx + 4, owner: nil))
        }

        func priority(_ mk: OpticalSpineMark) -> Int {
            if mk.id == endFromId || mk.id == endToId { return 0 }
            switch mk.trigger {
            case .asked: return 1
            case .beforeRestore, .beforeDrop: return 2
            case .scheduled: return 3
            }
        }

        let sortedMarks = m.marks.sorted { a, b in
            let pa = priority(a), pb = priority(b)
            if pa != pb { return pa < pb }
            return a.createdAtNs > b.createdAtNs
        }

        var placed: [(CGFloat, CGFloat)] = []
        func fits(_ r0: CGFloat, _ r1: CGFloat, owner: UInt64) -> Bool {
            guard r0 >= 2, r1 <= width - 2 else { return false }
            if placed.contains(where: { r0 < $0.1 + 6 && r1 > $0.0 - 6 }) { return false }
            if blocks.contains(where: { $0.owner != owner && r0 < $0.b + 1 && r1 > $0.a - 1 }) { return false }
            return true
        }

        for mk in sortedMarks {
            let sx = xForTime(mk.createdAtNs, t0: t0, t1: t1, width: width).rounded()
            let txt = "#\(mk.id)"
            let isEnd = mk.id == endFromId || mk.id == endToId
            let color = isEnd ? palette.nsClay : (mk.isOwn ? palette.nsInk2 : palette.nsInk3)
            let line = makeCTLine(txt, font: monoTagFont, color: color)
            let tw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let isRing = mk.trigger == .beforeRestore || mk.trigger == .beforeDrop
            let tries: [CGFloat]
            if mk.id == endToId {
                tries = [sx - 4 - tw, sx + 4]
            } else if mk.id == endFromId {
                tries = [sx + 4, sx - 4 - tw]
            } else {
                let offset: CGFloat = isRing ? 6 : 3
                tries = [sx + offset, sx - offset - tw]
            }
            guard let r0 = tries.first(where: { fits($0, $0 + tw, owner: mk.id) }) else { continue }
            placed.append((r0, r0 + tw))
            drawCTLine(line, at: CGPoint(x: r0, y: 9.5), in: ctx)
        }

        // 10. Bottom 11pt scale strip: segment names + adaptive non-overlapping HH:MM ticks.
        let segFont = RavineFonts.nsFont(size: 9.5, weight: .medium)
        var taken: [(CGFloat, CGFloat)] = []
        for i in 1..<m.lineage.count {
            let fx = xForTime(m.lineage[i].startNs, t0: t0, t1: t1, width: width).rounded()
            taken.append((fx - 3, fx + 3))
        }
        for s in m.lineage {
            let sx = max(2, xForTime(s.startNs, t0: t0, t1: t1, width: width) + 4)
            let color = s.isOwn ? palette.nsInk2 : palette.nsInk3
            let line = makeCTLine(s.name, font: segFont, color: color)
            let tw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            if sx + tw <= width - 2 {
                drawCTLine(line, at: CGPoint(x: sx, y: 56), in: ctx)
                taken.append((sx - 6, sx + tw + 6))
            }
        }

        let tickFont = RavineFonts.monoNSFont(size: 9, weight: .regular)
        let spanMins = max(1.0, TimelineAxis.span(t0, t1) / 60_000_000_000.0)
        let pxPerMin = Double(max(1, width - Self.padLeft - Self.padRight)) / spanMins
        let candidates = spanMins < 15 ? [1, 2, 5, 10, 15] : [5, 10, 15, 30, 60, 120, 240, 480, 720, 1440]
        let stepMin = candidates.first { Double($0) * pxPerMin >= 62 } ?? candidates.last ?? 240
        let stepNs = Int64(stepMin) * 60_000_000_000

        let tzOffsetNs = Int64(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: Double(t0) / 1_000_000_000))) * 1_000_000_000
        let localStart = t0 &+ tzOffsetNs
        let rem = localStart % stepNs
        let firstLocal = rem == 0 ? localStart : (rem > 0 ? localStart &+ (stepNs - rem) : localStart &- rem)
        var t = firstLocal &- tzOffsetNs
        var tickCount = 0
        while t <= t1 && tickCount < 200 {
            tickCount += 1
            let sx = xForTime(t, t0: t0, t1: t1, width: width).rounded()
            let txt = WorkbenchFormat.hourMinute(ns: t)
            let line = makeCTLine(txt, font: tickFont, color: palette.nsInk3)
            let tw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let r0 = sx - tw / 2
            let r1 = sx + tw / 2
            if r0 >= 2, r1 <= width - 2, !taken.contains(where: { r0 < $0.1 && r1 > $0.0 }) {
                ctx.setFillColor(palette.swatch(.ink3).opacity(0.45).cgColor)
                ctx.fill(CGRect(x: sx, y: Self.scaleTop, width: 1, height: 1.5))
                drawCTLine(line, at: CGPoint(x: r0, y: 56.5), in: ctx)
                taken.append((r0 - 4, r1 + 4))
            }
            t = t &+ stepNs
        }

        return ctx.makeImage()
    }

    private func makeCTLine(_ text: String, font: NSFont, color: NSColor) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
    }

    private func drawCTLine(_ line: CTLine, at point: CGPoint, in ctx: CGContext) {
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = point
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: 120fps Dynamic Overlays

    private func layoutDynamicOverlays(
        m: OpticalSpineModel, span: ReceiptSpan?, t0: Int64, t1: Int64,
        width: CGFloat, scale: CGFloat, palette: Palette
    ) {
        for overlay in [
            spanFillLayer, caliperLayer, caliperKnurlLayer,
            verifyEraseLayer, verifyFailLayer,
            needleDimLayer, needleLayer,
            hoverLayer, sweepLayer,
        ] {
            overlay.frame = bounds
            overlay.contentsScale = scale
        }

        // 1. Clay Receipt Calipers (active receipt or drag preview)
        if let xs = resolvedSpanXs(span, in: m, t0: t0, t1: t1, width: width) {
            let xa = min(xs.xa, xs.xb)
            let xb = max(xs.xa, xs.xb)
            spanFillLayer.path = CGPath(rect: CGRect(x: xa, y: 0, width: max(0, xb - xa), height: Self.scaleTop), transform: nil)
            spanFillLayer.fillColor = palette.swatch(.clayWash).cgColor
            spanFillLayer.isHidden = false

            let calPath = CGMutablePath()
            calPath.addRect(CGRect(x: xa, y: 0, width: max(0, xb - xa), height: 1))
            calPath.addRect(CGRect(x: xa, y: Self.scaleTop - 1, width: max(0, xb - xa), height: 1))

            let knurlPath = CGMutablePath()
            let rxA = xa.rounded()
            let rxB = xb.rounded()
            // Keep both 6pt knurled jaws visually distinct even when two checkpoints sit close together.
            let gripA = (rxB - rxA) < 8 ? rxA - 2 : rxA
            let gripB = (rxB - rxA) < 8 ? rxB + 2 : rxB
            for (hx, gx) in [(rxA, gripA), (rxB, gripB)] {
                calPath.addRect(CGRect(x: hx - 1, y: 0, width: 2, height: Self.scaleTop))
                calPath.addRoundedRect(in: CGRect(x: gx - 3, y: 16.5, width: 6, height: 14), cornerWidth: 2, cornerHeight: 2)
                knurlPath.addRect(CGRect(x: gx - 1, y: 21, width: 2, height: 1))
                knurlPath.addRect(CGRect(x: gx - 1, y: 23.5, width: 2, height: 1))
                knurlPath.addRect(CGRect(x: gx - 1, y: 26, width: 2, height: 1))
            }
            caliperLayer.path = calPath
            caliperLayer.fillColor = palette.swatch(.clay).cgColor
            caliperLayer.isHidden = false

            caliperKnurlLayer.path = knurlPath
            caliperKnurlLayer.fillColor = palette.swatch(.e2).cgColor
            caliperKnurlLayer.isHidden = false
        } else {
            spanFillLayer.isHidden = true
            caliperLayer.isHidden = true
            caliperKnurlLayer.isHidden = true
        }

        // 2. Carmine verify-failed tack + broken carmine rail
        if let failTime = m.verifyFailTimeNs {
            let fx = xForTime(failTime, t0: t0, t1: t1, width: width).rounded()
            let ex = xForTime(t1, t0: t0, t1: t1, width: width).rounded()
            verifyEraseLayer.path = CGPath(rect: CGRect(x: fx, y: Self.railY, width: max(1, ex - fx + 1), height: 1), transform: nil)
            verifyEraseLayer.fillColor = palette.swatch(.e2).cgColor
            verifyEraseLayer.isHidden = false

            let vPath = CGMutablePath()
            var xx = fx
            while xx < ex {
                vPath.addRect(CGRect(x: xx, y: Self.railY, width: min(2, ex - xx), height: 1))
                xx += 4
            }
            vPath.addRect(CGRect(x: fx - 1, y: 0, width: 2, height: Self.railY))
            vPath.move(to: CGPoint(x: fx - 3.5, y: 0))
            vPath.addLine(to: CGPoint(x: fx + 3.5, y: 0))
            vPath.addLine(to: CGPoint(x: fx, y: 4))
            vPath.closeSubpath()
            verifyFailLayer.path = vPath
            verifyFailLayer.fillColor = palette.swatch(.carmine).cgColor
            verifyFailLayer.isHidden = false
        } else {
            verifyEraseLayer.isHidden = true
            verifyFailLayer.isHidden = true
        }

        // 3. Clay timing needle (single line or folded-run floor bracket)
        if let sel = m.selectedLineSpan, m.lineage.contains(where: { $0.computerId == sel.computerId }) {
            let a = xForTime(sel.startNs, t0: t0, t1: t1, width: width).rounded()
            let z = xForTime(sel.endNs, t0: t0, t1: t1, width: width).rounded()
            let lo = min(a, z)
            let hi = max(a, z)
            if hi - lo >= 3 {
                let dim = CGMutablePath()
                dim.addRect(CGRect(x: lo, y: 16, width: 1, height: 31))
                dim.addRect(CGRect(x: hi, y: 16, width: 1, height: 31))
                needleDimLayer.path = dim
                needleDimLayer.fillColor = palette.swatch(.clay).opacity(0.55).cgColor
                needleDimLayer.isHidden = false

                let solid = CGMutablePath()
                solid.addRect(CGRect(x: lo, y: 45.5, width: hi - lo + 1, height: 1.5))
                solid.addRect(CGRect(x: lo, y: 41, width: 1, height: 6))
                solid.addRect(CGRect(x: hi, y: 41, width: 1, height: 6))
                needleLayer.path = solid
                needleLayer.fillColor = palette.swatch(.clay).cgColor
                needleLayer.isHidden = false
            } else {
                needleDimLayer.isHidden = true
                let needle = CGMutablePath()
                needle.addRect(CGRect(x: lo, y: 16, width: 1, height: 31))
                needle.move(to: CGPoint(x: lo - 2, y: Self.scaleTop))
                needle.addLine(to: CGPoint(x: lo + 3, y: Self.scaleTop))
                needle.addLine(to: CGPoint(x: lo + 0.5, y: Self.scaleTop - 3))
                needle.closeSubpath()
                needleLayer.path = needle
                needleLayer.fillColor = palette.swatch(.clay).cgColor
                needleLayer.isHidden = false
            }
        } else {
            needleDimLayer.isHidden = true
            needleLayer.isHidden = true
        }

        // 4. Hover hairline (only when hovering and not dragging)
        if let hover = hoverPoint, activeDrag == nil {
            hoverLayer.path = CGPath(rect: CGRect(x: hover.x.rounded(), y: 0, width: 1, height: Self.scaleTop), transform: nil)
            hoverLayer.fillColor = palette.swatch(.ink3).opacity(0.55).cgColor
            hoverLayer.isHidden = false
        } else {
            hoverLayer.isHidden = true
        }

        // 5. Sweep preview box (1pt dashed Clay)
        if let drag = activeDrag, drag.mode == .sweep, drag.moved {
            let lo = min(drag.x0, drag.x)
            let hi = max(drag.x0, drag.x)
            sweepLayer.path = CGPath(rect: CGRect(x: lo + 0.5, y: 0.5, width: max(0, hi - lo), height: Self.scaleTop - 1), transform: nil)
            sweepLayer.strokeColor = palette.swatch(.clay).cgColor
            sweepLayer.isHidden = false
        } else {
            sweepLayer.isHidden = true
        }
    }

    private func refreshOverlaysOnly() {
        guard let m = model, bounds.width >= 8, bounds.height > 0 else { return }
        let (t0, t1) = resolvedTimeBounds(for: m)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutDynamicOverlays(
            m: m, span: effectiveSpan(for: m), t0: t0, t1: t1,
            width: bounds.width, scale: backingScale, palette: effectivePalette)
        CATransaction.commit()
    }

    // MARK: Pointer Interactions

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    private func nearestMark(at x: CGFloat, in marks: [OpticalSpineMark], maxDist: CGFloat, t0: Int64, t1: Int64) -> OpticalSpineMark? {
        var best: OpticalSpineMark?
        var bestDist = maxDist
        for mk in marks {
            let d = abs(xForTime(mk.createdAtNs, t0: t0, t1: t1, width: bounds.width) - x)
            if d <= bestDist {
                bestDist = d
                best = mk
            }
        }
        return best
    }

    private func nearestMarkUnbounded(at x: CGFloat, in marks: [OpticalSpineMark], t0: Int64, t1: Int64) -> OpticalSpineMark? {
        marks.min {
            abs(xForTime($0.createdAtNs, t0: t0, t1: t1, width: bounds.width) - x)
                < abs(xForTime($1.createdAtNs, t0: t0, t1: t1, width: bounds.width) - x)
        }
    }

    private func setCursor(_ next: CursorKind) {
        if next != .arrow || currentCursor != .arrow {
            next.nsCursor.set()
        }
        currentCursor = next
    }

    private func publishReadout(_ next: OpticalSpineReadout?) {
        guard next != lastReadout else { return }
        lastReadout = next
        onReadoutChange?(next)
    }

    private func computeHoverReadout(at point: CGPoint, m: OpticalSpineModel, t0: Int64, t1: Int64) -> OpticalSpineReadout {
        let rawT = timeForX(point.x, t0: t0, t1: t1, width: bounds.width)
        let clampedT = min(max(rawT, t0), t1)
        if point.y < Self.strataTop {
            if let mk = nearestMark(at: point.x, in: m.marks, maxDist: 5, t0: t0, t1: t1) {
                return OpticalSpineReadout(title: "Checkpoint", value: "#\(mk.id) · \(WorkbenchFormat.hourMinute(ns: mk.createdAtNs))")
            }
            return OpticalSpineReadout(title: "Rail", value: WorkbenchFormat.clock(ns: clampedT))
        }
        if point.y < Self.scaleTop {
            let st = min(4, max(0, Int((point.y - Self.strataTop) / Self.stratumPitch)))
            return OpticalSpineReadout(title: DesignCopy.strata[st], value: WorkbenchFormat.clock(ns: clampedT))
        }
        let seg = m.lineage.last(where: { clampedT >= $0.startNs }) ?? m.lineage.first
        return OpticalSpineReadout(title: seg?.name ?? "", value: WorkbenchFormat.clock(ns: clampedT))
    }

    private func updateHoverCursor(at point: CGPoint, m: OpticalSpineModel, t0: Int64, t1: Int64) {
        if let xs = resolvedSpanXs(m.activeSpan, in: m, t0: t0, t1: t1, width: bounds.width) {
            let xa = min(xs.xa, xs.xb), xb = max(xs.xa, xs.xb)
            if abs(point.x - xa) <= GrainCaliperHit.tolerance || abs(point.x - xb) <= GrainCaliperHit.tolerance {
                setCursor(.resize)
                return
            }
            if point.x > xa && point.x < xb && point.y < Self.scaleTop {
                setCursor(.openHand)
                return
            }
        }
        if point.y < Self.strataTop, nearestMark(at: point.x, in: m.marks, maxDist: 5, t0: t0, t1: t1) != nil {
            setCursor(.pointingHand)
            return
        }
        setCursor(.crosshair)
    }

    override func mouseMoved(with event: NSEvent) {
        guard activeDrag == nil, let m = model, bounds.width >= 8 else { return }
        let p = topLeftPoint(for: event)
        hoverPoint = p
        let (t0, t1) = resolvedTimeBounds(for: m)
        publishReadout(computeHoverReadout(at: p, m: m, t0: t0, t1: t1))
        updateHoverCursor(at: p, m: m, t0: t0, t1: t1)
        refreshOverlaysOnly()
    }

    override func mouseExited(with event: NSEvent) {
        guard activeDrag == nil else { return }
        hoverPoint = nil
        publishReadout(nil)
        setCursor(.arrow)
        refreshOverlaysOnly()
    }

    override func mouseDown(with event: NSEvent) {
        guard event.buttonNumber == 0, let m = model, bounds.width >= 8 else {
            super.mouseDown(with: event)
            return
        }
        let p = topLeftPoint(for: event)
        let (t0, t1) = resolvedTimeBounds(for: m)
        var mode: DragMode?
        var inBand = false
        if let xs = resolvedSpanXs(m.activeSpan, in: m, t0: t0, t1: t1, width: bounds.width) {
            let xa = min(xs.xa, xs.xb), xb = max(xs.xa, xs.xb)
            let da = abs(p.x - xa), db = abs(p.x - xb)
            if da <= GrainCaliperHit.tolerance || db <= GrainCaliperHit.tolerance {
                mode = db < da ? .b : .a
            } else if p.x > xa && p.x < xb && p.y < Self.scaleTop {
                inBand = true
            }
        }
        activeDrag = ActiveDrag(
            mode: mode, x0: p.x, y0: p.y, x: p.x, moved: false,
            shift: event.modifierFlags.contains(.shift), inBand: inBand,
            markSignature: m.marks.map(\.id))
        startEscapeMonitor()
    }

    override func mouseDragged(with event: NSEvent) {
        guard var drag = activeDrag, let m = model, bounds.width >= 8 else { return }
        let p = topLeftPoint(for: event)
        drag.x = p.x
        if !drag.moved && abs(p.x - drag.x0) > 3 {
            drag.moved = true
            if drag.mode == nil { drag.mode = drag.inBand ? .slide : .sweep }
        }
        activeDrag = drag
        guard drag.moved else { return }

        let (t0, t1) = resolvedTimeBounds(for: m)
        let nextPreview = computeDragPreview(drag, in: m, t0: t0, t1: t1)
        previewSpan = nextPreview
        switch drag.mode {
        case .a, .b: setCursor(.resize)
        case .slide: setCursor(.closedHand)
        case .sweep, nil: setCursor(.crosshair)
        }
        if let nextPreview {
            let text = nextPreview.from.map { "#\($0) → #\(nextPreview.to)" } ?? "start → #\(nextPreview.to)"
            publishReadout(OpticalSpineReadout(title: "Receipt", value: text, isClay: true))
        }
        // Keep drags 100% zero-raster (shape layers only); `mouseUp` re-tints `#N` chrome labels.
        refreshOverlaysOnly()
    }

    override func mouseUp(with event: NSEvent) {
        stopEscapeMonitor()
        guard let drag = activeDrag else { return }
        activeDrag = nil
        let pending = previewSpan
        previewSpan = nil
        let p = topLeftPoint(for: event)
        let inside = bounds.contains(p)

        if drag.moved {
            if let span = pending, let m = model, isValidSpan(span, in: m) {
                onOpenReceipt?(span)
            }
            if inside, let m = model {
                hoverPoint = p
                let (t0, t1) = resolvedTimeBounds(for: m)
                publishReadout(computeHoverReadout(at: p, m: m, t0: t0, t1: t1))
                updateHoverCursor(at: p, m: m, t0: t0, t1: t1)
            } else {
                hoverPoint = nil
                publishReadout(nil)
                setCursor(.arrow)
            }
            updateAllLayers()
            return
        }

        if let m = model {
            let (t0, t1) = resolvedTimeBounds(for: m)
            handleClick(x: drag.x0, y: drag.y0, shift: drag.shift, in: m, t0: t0, t1: t1)
            if inside {
                hoverPoint = p
                publishReadout(computeHoverReadout(at: p, m: m, t0: t0, t1: t1))
                updateHoverCursor(at: p, m: m, t0: t0, t1: t1)
            }
        }
        refreshOverlaysOnly()
    }

    private func computeDragPreview(_ drag: ActiveDrag, in m: OpticalSpineModel, t0: Int64, t1: Int64) -> ReceiptSpan? {
        let own = m.marks.filter(\.isOwn)
        let marks = m.marks
        let cur = m.activeSpan
        switch drag.mode {
        case .a:
            guard let cur, let toM = marks.first(where: { $0.id == cur.to }) else { return cur }
            let candidates = marks.filter { ($0.createdAtNs, $0.id) < (toM.createdAtNs, toM.id) }
            guard let mk = nearestMarkUnbounded(at: drag.x, in: candidates, t0: t0, t1: t1) else { return cur }
            return ReceiptSpan(from: mk.id, to: cur.to)
        case .b:
            guard let cur else { return nil }
            let fromMark = cur.from.flatMap { id in marks.first(where: { $0.id == id }) }
            let candidates = own.filter { mk in
                guard let fromMark else { return true }
                return (mk.createdAtNs, mk.id) > (fromMark.createdAtNs, fromMark.id)
            }
            guard let mk = nearestMarkUnbounded(at: drag.x, in: candidates, t0: t0, t1: t1) else { return cur }
            return cur.from.map { ReceiptSpan(from: $0, to: mk.id) } ?? ReceiptSpan(endingAt: mk.id)
        case .slide:
            guard let cur, let xs = resolvedSpanXs(cur, in: m, t0: t0, t1: t1, width: bounds.width) else { return cur }
            guard let tgt = nearestMarkUnbounded(at: xs.xb + (drag.x - drag.x0), in: own, t0: t0, t1: t1),
                  let ib = marks.firstIndex(where: { $0.id == cur.to }),
                  let it = marks.firstIndex(where: { $0.id == tgt.id })
            else { return cur }
            let ia = cur.from.flatMap { id in marks.firstIndex(where: { $0.id == id }) } ?? -1
            let delta = it - ib
            let na = ia < 0 ? -1 : ia + delta
            if ia >= 0 && (na < 0 || na >= it) { return cur }
            return na < 0 ? ReceiptSpan(endingAt: tgt.id) : ReceiptSpan(from: marks[na].id, to: tgt.id)
        case .sweep:
            let lo = min(drag.x0, drag.x)
            let hi = max(drag.x0, drag.x)
            guard let to = nearestMarkUnbounded(at: hi, in: own, t0: t0, t1: t1) else { return nil }
            let candidates = marks.filter { ($0.createdAtNs, $0.id) < (to.createdAtNs, to.id) }
            let fm = nearestMarkUnbounded(at: lo, in: candidates, t0: t0, t1: t1)
            return fm.map { ReceiptSpan(from: $0.id, to: to.id) } ?? ReceiptSpan(endingAt: to.id)
        case nil:
            return cur
        }
    }

    private func handleClick(x: CGFloat, y: CGFloat, shift: Bool, in m: OpticalSpineModel, t0: Int64, t1: Int64) {
        let own = m.marks.filter(\.isOwn)
        let ownIds = Set(own.map(\.id))
        if y < Self.strataTop {
            guard let mk = nearestMark(at: x, in: m.marks, maxDist: 5, t0: t0, t1: t1) else { return }
            if shift, let cur = m.activeSpan, let xs = resolvedSpanXs(cur, in: m, t0: t0, t1: t1, width: bounds.width) {
                let toA = abs(x - xs.xa) < abs(x - xs.xb)
                if toA {
                    if let toM = m.marks.first(where: { $0.id == cur.to }), toM.createdAtNs > mk.createdAtNs {
                        onOpenReceipt?(ReceiptSpan(from: mk.id, to: cur.to))
                    }
                } else if ownIds.contains(mk.id) {
                    let next = cur.from.map { ReceiptSpan(from: $0, to: mk.id) } ?? ReceiptSpan(endingAt: mk.id)
                    if isValidSpan(next, in: m) { onOpenReceipt?(next) }
                }
                return
            }
            if ownIds.contains(mk.id) {
                if let idx = m.marks.firstIndex(where: { $0.id == mk.id }), idx > 0 {
                    onOpenReceipt?(ReceiptSpan(from: m.marks[idx - 1].id, to: mk.id))
                } else {
                    onOpenReceipt?(ReceiptSpan(endingAt: mk.id))
                }
                return
            }
            // Clicked an ancestor mark
            if let cur = m.activeSpan {
                let next = ReceiptSpan(from: mk.id, to: cur.to)
                if isValidSpan(next, in: m) { onOpenReceipt?(next) }
            } else if let firstOwn = own.first {
                let next = ReceiptSpan(from: mk.id, to: firstOwn.id)
                if isValidSpan(next, in: m) { onOpenReceipt?(next) }
            }
            return
        }
        if y < Self.scaleTop {
            let st = min(4, max(0, Int((y - Self.strataTop) / Self.stratumPitch)))
            let t = min(max(timeForX(x, t0: t0, t1: t1, width: bounds.width), t0), t1)
            onJumpToStratumTime?(st, t)
        }
    }

    private func isValidSpan(_ span: ReceiptSpan, in m: OpticalSpineModel) -> Bool {
        guard let toM = m.marks.first(where: { $0.id == span.to && $0.isOwn }) else { return false }
        guard let fromId = span.from else { return true }
        guard let fromM = m.marks.first(where: { $0.id == fromId }) else { return false }
        return (fromM.createdAtNs, fromM.id) < (toM.createdAtNs, toM.id)
    }

    private func cancelActiveDrag() {
        stopEscapeMonitor()
        guard activeDrag != nil else { return }
        activeDrag = nil
        previewSpan = nil
        publishReadout(nil)
        setCursor(.arrow)
        updateAllLayers()
    }

    private func startEscapeMonitor() {
        stopEscapeMonitor()
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.activeDrag != nil else { return false }
                self.cancelActiveDrag()
                return true
            }
            return consumed ? nil : event
        }
    }

    private func stopEscapeMonitor() {
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
    }

    // MARK: Live Refresh & Lifecycle

    private var isVisibleOnScreen: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        return window.occlusionState.contains(.visible)
    }

    private func scheduleLiveRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        guard let m = model, m.isLive, isVisibleOnScreen, bounds.width > 16 else { return }
        let (t0, t1) = resolvedTimeBounds(for: m)
        let usable = Double(max(1, bounds.width - Self.padLeft - Self.padRight))
        let perPoint = TimelineAxis.span(t0, t1) / usable
        let delay = min(max(perPoint / 1_000_000_000, GrainBenchClock.minimumSeconds), GrainBenchClock.maximumSeconds)
        refreshTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.refreshTask = nil
            self.liveNowNs = GrainBenchClock.nowNs()
            self.updateAllLayers()
            self.scheduleLiveRefresh()
        }
    }

    override func layout() {
        super.layout()
        updateAllLayers()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed {
            invalidateStatic()
            updateAllLayers()
            scheduleLiveRefresh()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateStatic()
        updateAllLayers()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        invalidateStatic()
        updateAllLayers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowOcclusionChanged(_:)),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
            updateAllLayers()
        }
        scheduleLiveRefresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        scheduleLiveRefresh()
    }

    @objc private func windowOcclusionChanged(_ note: Notification) {
        if isVisibleOnScreen, model?.isLive == true {
            liveNowNs = GrainBenchClock.nowNs()
            updateAllLayers()
        }
        scheduleLiveRefresh()
    }
}
