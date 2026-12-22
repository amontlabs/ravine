import AppKit
import CoreText
import QuartzCore
import RavineAppCore
import RavineClient
import SwiftUI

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

    /// Drawn as a ring: taken before something that could not be undone.
    var isRing: Bool { trigger == .beforeRestore || trigger == .beforeDrop }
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
    var activeLens: ComputerLens
    let activeSpan: ReceiptSpan?
    var selectedLineSpan: SelectedRecordTimeSpan?
    let verifyFailTimeNs: Int64?
    let verifyFailSeq: UInt64?
    let recorderBehind: Bool
    let recorderBehindFromNs: Int64?
}

// MARK: - Axis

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
        if delta >= 0 {
            return t0 &+ Int64(min(delta, Double(Int64.max - t0)).rounded())
        }
        return t0 &- Int64(min(-delta, Double(UInt64(bitPattern: t0 &- Int64.min))).rounded())
    }

    /// The moment under `x`, held between the start and the end.
    func shownTime(at x: CGFloat) -> Int64 { min(max(time(at: x), t0), t1) }
}

extension OpticalSpineModel {
    /// Where the two ends of the receipt `span` stand, and the checkpoint it starts from: the
    /// one it names, or the one before its end when it names none. Nil when its end is not shown.
    func calipers(of span: ReceiptSpan?, on axis: SpineAxis) -> (xa: CGFloat, xb: CGFloat, from: UInt64?)? {
        guard let span, let end = marks.first(where: { $0.id == span.to }) else { return nil }
        let from: UInt64?
        let fromNs: Int64
        if let named = span.from {
            from = named
            fromNs = marks.first { $0.id == named }?.createdAtNs ?? ownStartNs
        } else {
            let own = marks.filter(\.isOwn)
            let before = own.firstIndex { $0.id == span.to }.flatMap { $0 > 0 ? own[$0 - 1] : nil }
                ?? marks.last { !$0.isOwn && $0.createdAtNs < end.createdAtNs }
            from = before?.id
            fromNs = before?.createdAtNs ?? ownStartNs
        }
        return (axis.x(for: fromNs), axis.x(for: end.createdAtNs), from)
    }
}

// MARK: - Chrome

/// Draws what lies over the strata: the rail with its gaps, the checkpoints and their numbers, the
/// marks of refused hosts and unreadable lines, and the scale strip under them.
private struct SpineChromePen {
    let ctx: CGContext
    let model: OpticalSpineModel
    let columns: GrainBenchColumns
    let span: ReceiptSpan?
    let axis: SpineAxis
    let palette: Palette

    private static let railY = DesignGeometry.GrainBench.railBaseline
    private static let scaleTop = DesignGeometry.GrainBench.scaleTop

    func draw() {
        let gaps = model.gapTimesNs.map(axis.x(for:)).sorted()
        drawRefusedHosts()
        drawUnreadableLines()
        drawControlTicks()
        drawRail(gaps: gaps)
        drawRecorderBehind()
        drawGaps(gaps)
        drawForkDividers()
        for mark in model.marks { drawStem(mark) }
        drawNumbers(gaps: gaps)
        drawScale()
    }

    private func fill(_ rects: [CGRect], _ swatch: Swatch) {
        guard !rects.isEmpty else { return }
        ctx.setFillColor(swatch.cgColor)
        ctx.fill(rects)
    }

    private func roundedX(_ ns: Int64) -> CGFloat { axis.x(for: ns).rounded() }

    /// Where each child in the lineage starts.
    private var forks: [CGFloat] { model.lineage.dropFirst().map { roundedX($0.startNs) } }

    /// A carmine `=` in the Host stratum, at full strength under every lens.
    private func drawRefusedHosts() {
        let y = DesignGeometry.GrainBench.strataTop + 3 * DesignGeometry.GrainBench.stratumPitch + 3
        var rects: [CGRect] = []
        for column in 0..<columns.count where columns.denied[column] {
            let x = columns.xs[column].rounded(.down) - 1
            rects.append(CGRect(x: x, y: y - 1.5, width: 3, height: 1))
            rects.append(CGRect(x: x, y: y + 0.5, width: 3, height: 1))
        }
        fill(rects, palette.swatch(.carmine))
    }

    /// A hollow tick in the Report stratum.
    private func drawUnreadableLines() {
        ctx.setStrokeColor(palette.swatch(.ink2).opacity(0.95).cgColor)
        ctx.setLineWidth(1)
        for column in 0..<columns.count where columns.unreadable[column] {
            ctx.stroke(CGRect(x: columns.xs[column].rounded(.down) - 0.5, y: 41.5, width: 2, height: 4))
        }
    }

    /// Short ticks hanging below the rail.
    private func drawControlTicks() {
        let ticks = (0..<columns.count).filter { columns.control[$0] }.map {
            CGRect(x: columns.xs[$0].rounded(.down), y: 12, width: 1, height: 4)
        }
        fill(ticks, palette.swatch(.ink3).opacity(0.9))
    }

    /// The rail, broken 3 points either side of each gap.
    private func drawRail(gaps: [CGFloat]) {
        ctx.setFillColor(palette.swatch(.ink3).opacity(0.7).cgColor)
        var from = axis.startX
        for gap in gaps {
            if gap - 3 > from { ctx.fill(CGRect(x: from, y: Self.railY, width: gap - 3 - from, height: 1)) }
            from = max(from, gap + 3)
        }
        let end = axis.endX
        if end > from { ctx.fill(CGRect(x: from, y: Self.railY, width: end - from, height: 1)) }
    }

    /// An amber dashed tail from where the recorder is behind.
    private func drawRecorderBehind() {
        guard model.recorderBehind, let behindFrom = model.recorderBehindFromNs else { return }
        let start = max(axis.startX, axis.x(for: behindFrom)), end = axis.endX
        guard end > start else { return }
        fill([CGRect(x: start, y: Self.railY, width: end - start, height: 1)], palette.swatch(.e2))
        let dashes = stride(from: start.rounded(), to: end, by: 3).map {
            CGRect(x: $0, y: Self.railY, width: min(2, end - $0), height: 1)
        }
        fill(dashes, palette.swatch(.amber))
    }

    /// Amber caps where the rail breaks, and a dashed curtain down through the strata.
    private func drawGaps(_ gaps: [CGFloat]) {
        var rects: [CGRect] = []
        for gap in gaps {
            rects.append(CGRect(x: gap - 3, y: Self.railY, width: 2, height: 1))
            rects.append(CGRect(x: gap + 1, y: Self.railY, width: 2, height: 1))
            for y in stride(from: 0, to: Self.scaleTop, by: 4) {
                rects.append(CGRect(x: gap.rounded(), y: y, width: 1, height: min(2, Self.scaleTop - y)))
            }
        }
        fill(rects, palette.swatch(.amber))
    }

    private func drawForkDividers() {
        fill(forks.map { CGRect(x: $0, y: 0, width: 1, height: DesignGeometry.GrainBench.height) }, palette.swatch(.line2))
    }

    /// A checkpoint on the rail: a tall stem when asked for, a short one when scheduled, a ring
    /// when taken before a restore or a drop. One of a computer this was forked from is fainter.
    private func drawStem(_ mark: OpticalSpineMark) {
        let x = roundedX(mark.createdAtNs)
        let alpha = mark.isOwn ? 1.0 : 0.55
        switch mark.trigger {
        case .asked:
            fill([CGRect(x: x - 1, y: 2, width: 2, height: 9)], palette.swatch(.ink).opacity(alpha))
        case .scheduled:
            fill([CGRect(x: x, y: 6, width: 1, height: 5)], palette.swatch(.ink2).opacity(alpha))
        case .beforeRestore, .beforeDrop:
            ctx.setStrokeColor(palette.swatch(.ink2).opacity(alpha).cgColor)
            ctx.setLineWidth(1)
            ctx.strokeEllipse(in: CGRect(x: x + 0.5 - 3, y: 7.5 - 3, width: 6, height: 6))
        }
    }

    /// The checkpoints' numbers along the rail, each on the side of its stem that has room. With
    /// too little room for all, the receipt's ends come first, then the checkpoints asked for.
    private func drawNumbers(gaps: [CGFloat]) {
        let from = model.calipers(of: span, on: axis)?.from
        let to = span?.to
        let font = RavineFonts.monoNSFont(size: 9.5, weight: .medium)

        // What a number must stay clear of; the stem of its own checkpoint does not count.
        struct Obstacle { let a: CGFloat; let b: CGFloat; let owner: UInt64? }
        var obstacles = model.marks.map { mark in
            let x = roundedX(mark.createdAtNs)
            return mark.isRing ? Obstacle(a: x - 3, b: x + 4, owner: mark.id) : Obstacle(a: x - 1.5, b: x + 1.5, owner: mark.id)
        }
        obstacles += forks.map { Obstacle(a: $0 - 1, b: $0 + 1, owner: nil) }
        obstacles += gaps.map { Obstacle(a: $0 - 3, b: $0 + 3, owner: nil) }
        if let failed = model.verifyFailTimeNs {
            let x = roundedX(failed)
            obstacles.append(Obstacle(a: x - 4, b: x + 4, owner: nil))
        }

        func priority(_ mark: OpticalSpineMark) -> Int {
            if mark.id == from || mark.id == to { return 0 }
            return mark.trigger == .asked ? 1 : mark.isRing ? 2 : 3
        }
        let byPriority = model.marks.sorted { a, b in
            let pa = priority(a), pb = priority(b)
            return pa != pb ? pa < pb : a.createdAtNs > b.createdAtNs
        }

        var placed: [(a: CGFloat, b: CGFloat)] = []
        func fits(_ a: CGFloat, _ b: CGFloat, owner: UInt64) -> Bool {
            a >= 2 && b <= axis.width - 2
                && !placed.contains { a < $0.b + 6 && b > $0.a - 6 }
                && !obstacles.contains { $0.owner != owner && a < $0.b + 1 && b > $0.a - 1 }
        }
        for mark in byPriority {
            let x = roundedX(mark.createdAtNs)
            let isEnd = mark.id == from || mark.id == to
            let (line, width) = text("#\(mark.id)", font: font, color: isEnd ? .clay : mark.isOwn ? .ink2 : .ink3)
            // The number at either end of the receipt goes inside the receipt when it fits there.
            let offset: CGFloat = isEnd ? 4 : mark.isRing ? 6 : 3
            let right = x + offset, left = x - offset - width
            let sides = mark.id == to ? [left, right] : [right, left]
            guard let a = sides.first(where: { fits($0, $0 + width, owner: mark.id) }) else { continue }
            placed.append((a, a + width))
            draw(line, at: CGPoint(x: a, y: 9.5))
        }
    }

    /// The strip under the strata: the name of each computer in the lineage where it starts, then
    /// as many clock ticks as fit between them.
    private func drawScale() {
        let nameFont = RavineFonts.nsFont(size: 9.5, weight: .medium)
        var taken: [(a: CGFloat, b: CGFloat)] = forks.map { ($0 - 3, $0 + 3) }
        for segment in model.lineage {
            let x = max(2, axis.x(for: segment.startNs) + 4)
            let (line, width) = text(segment.name, font: nameFont, color: segment.isOwn ? .ink2 : .ink3)
            guard x + width <= axis.width - 2 else { continue }
            draw(line, at: CGPoint(x: x, y: 56))
            taken.append((x - 6, x + width + 6))
        }

        let tickFont = RavineFonts.monoNSFont(size: 9, weight: .regular)
        let step = tickStepNs
        var tick = firstTick(step: step)
        var count = 0
        while tick <= axis.t1 && count < 200 {
            count += 1
            let x = roundedX(tick)
            let (line, width) = text(WorkbenchFormat.hourMinute(ns: tick), font: tickFont, color: .ink3)
            let a = x - width / 2, b = x + width / 2
            if a >= 2, b <= axis.width - 2, !taken.contains(where: { a < $0.b && b > $0.a }) {
                fill([CGRect(x: x, y: Self.scaleTop, width: 1, height: 1.5)], palette.swatch(.ink3).opacity(0.45))
                draw(line, at: CGPoint(x: a, y: 56.5))
                taken.append((a - 4, b + 4))
            }
            tick = tick &+ step
        }
    }

    /// The least round number of minutes that leaves 62 points between two ticks.
    private var tickStepNs: Int64 {
        let pointsPerMinute = 60_000_000_000 / axis.nanosecondsPerPoint
        let minutes = TimelineAxis.span(axis.t0, axis.t1) / 60_000_000_000 < 15
            ? [1, 2, 5, 10, 15] : [5, 10, 15, 30, 60, 120, 240, 480, 720, 1440]
        let step = minutes.first { Double($0) * pointsPerMinute >= 62 } ?? minutes[minutes.count - 1]
        return Int64(step) * 60_000_000_000
    }

    /// The first moment from the start that is a whole number of steps past midnight, local time.
    private func firstTick(step: Int64) -> Int64 {
        let start = Date(timeIntervalSince1970: Double(axis.t0) / 1_000_000_000)
        let offset = Int64(TimeZone.current.secondsFromGMT(for: start)) * 1_000_000_000
        let local = axis.t0 &+ offset
        let past = local % step
        return (past == 0 ? local : past > 0 ? local &+ (step - past) : local &- past) &- offset
    }

    private func text(_ string: String, font: NSFont, color: Palette.Token) -> (line: CTLine, width: CGFloat) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: string, attributes: [.font: font, .foregroundColor: palette.nsColor(color)]))
        return (line, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
    }

    private func draw(_ line: CTLine, at point: CGPoint) {
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = point
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

// MARK: - Canvas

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
    /// Every overlay, the lowest first.
    private var overlays: [CAShapeLayer] {
        [
            spanFillLayer, caliperLayer, caliperKnurlLayer,
            verifyEraseLayer, verifyFailLayer,
            needleDimLayer, needleLayer,
            hoverLayer, sweepLayer,
        ]
    }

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

    // What each image is drawn from: one is drawn again only when its key changed.

    private struct BackdropKey: Equatable {
        let axis: SpineAxis
        let lineage: [OpticalSpineSegment]
        let scale: CGFloat
        let palette: Palette
    }

    private struct StratumKey: Equatable {
        let own: [UInt64]
        let ancestor: [UInt64]
        let axis: SpineAxis
        let scale: CGFloat
        let palette: Palette
    }

    private struct ChromeKey: Equatable {
        let axis: SpineAxis
        let lineage: [OpticalSpineSegment]
        let ownStartNs: Int64
        let marks: [OpticalSpineMark]
        let span: ReceiptSpan?
        let gapTimesNs: [Int64]
        let verifyFailTimeNs: Int64?
        let recorderBehind: Bool
        let recorderBehindFromNs: Int64?
        let denied: [Bool]
        let unreadable: [Bool]
        let control: [Bool]
        let scale: CGFloat
        let palette: Palette
    }

    /// What the grain's columns are counted from.
    private struct ColumnsKey: Equatable {
        let computerId: UInt64
        let grainVersion: UInt64
        let axis: SpineAxis
        let sources: [SourceKey]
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

    private var backdropKey: BackdropKey?
    private var stratumKeys = [StratumKey?](repeating: nil, count: DesignGeometry.GrainBench.strataCount)
    private var chromeKey: ChromeKey?
    private var columnsKey: ColumnsKey?
    private var columns = GrainBenchColumns()
    private var appliedLens: ComputerLens?

    /// The axis last drawn, with the live end where the clock put it.
    private(set) var drawnAxis: SpineAxis?
    /// How many images were drawn, for tests.
    private(set) var drawnImageCount = 0
    /// The clock of the live end, for tests.
    var clock: () -> Int64 = GrainBenchClock.nowNs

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

        for overlay in overlays {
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
        if old?.computerId != next.computerId { drawnAxis = nil }
        // The live end follows the clock when lines arrive and on the view's own refresh: a lens
        // or a selection moves nothing.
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

    // MARK: Axis

    /// The bench's axis now: from the oldest moment shown to the newest, or to the clock's now
    /// while the computer is live, and never less than a minute. The live end stays where it was
    /// drawn until it has moved one whole point; a line past it counts in the last column.
    private func axis(for m: OpticalSpineModel) -> SpineAxis {
        var end = m.t1Ns
        if m.isLive {
            let now = liveNowNs ?? clock()
            liveNowNs = now
            end = max(end, now)
        }
        let next = SpineAxis(t0: m.t0Ns, t1: max(end, m.t0Ns &+ SpineAxis.leastSpanNs), width: bounds.width)
        if m.isLive, let drawn = drawnAxis, drawn.t0 == next.t0, drawn.width == next.width, drawn.t1 <= next.t1,
           TimelineAxis.span(drawn.t1, next.t1) < drawn.nanosecondsPerPoint {
            return drawn
        }
        return next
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
        let scale = backingScale
        let palette = effectivePalette
        let axis = axis(for: m)
        let span = previewSpan ?? m.activeSpan
        drawnAxis = axis

        let columnsKey = ColumnsKey(
            computerId: m.computerId, grainVersion: m.grainVersion, axis: axis, sources: m.sources.map(SourceKey.init))
        if columnsKey != self.columnsKey {
            self.columnsKey = columnsKey
            columns = GrainBenchColumns.project(sources: m.sources, axis: axis.grainAxis, columnPitch: 2)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.frame = bounds

        let backdropKey = BackdropKey(axis: axis, lineage: m.lineage, scale: scale, palette: palette)
        if backdropKey != self.backdropKey {
            self.backdropKey = backdropKey
            show(renderBackdrop(m: m, on: axis, scale: scale, palette: palette), on: backdropLayer, y: 0, height: Self.benchHeight, scale: scale)
        }
        for (stratum, layer) in stratumLayers.enumerated() {
            let key = StratumKey(
                own: columns.own[stratum], ancestor: columns.ancestor[stratum], axis: axis, scale: scale, palette: palette)
            guard key != stratumKeys[stratum] else { continue }
            stratumKeys[stratum] = key
            let image = GrainBenchRaster.image(
                stratum: stratum, columns: columns, style: .opticalSpine, palette: palette, width: axis.width, scale: scale)
            show(image, on: layer, y: Self.strataTop + CGFloat(stratum) * Self.stratumPitch, height: Self.stratumPitch, scale: scale)
        }
        let chromeKey = ChromeKey(
            axis: axis, lineage: m.lineage, ownStartNs: m.ownStartNs, marks: m.marks, span: span,
            gapTimesNs: m.gapTimesNs, verifyFailTimeNs: m.verifyFailTimeNs, recorderBehind: m.recorderBehind,
            recorderBehindFromNs: m.recorderBehindFromNs, denied: columns.denied, unreadable: columns.unreadable,
            control: columns.control, scale: scale, palette: palette)
        if chromeKey != self.chromeKey {
            self.chromeKey = chromeKey
            show(renderChrome(m: m, columns: columns, span: span, on: axis, scale: scale, palette: palette), on: chromeLayer, y: 0, height: Self.benchHeight, scale: scale)
        }

        layoutDynamicOverlays(m: m, span: span, on: axis, scale: scale, palette: palette)
        CATransaction.commit()
    }

    private func show(_ image: CGImage?, on layer: CALayer, y: CGFloat, height: CGFloat, scale: CGFloat) {
        drawnImageCount += 1
        layer.frame = CGRect(x: 0, y: y, width: bounds.width, height: height)
        layer.contentsScale = scale
        layer.contents = image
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
        m: OpticalSpineModel, on axis: SpineAxis, scale: CGFloat, palette: Palette
    ) -> CGImage? {
        guard let ctx = makeBitmapContext(width: axis.width, height: Self.benchHeight, scale: scale) else { return nil }
        if m.lineage.count > 1 {
            ctx.setFillColor(palette.swatch(.e0).opacity(0.55).cgColor)
            for i in 0..<(m.lineage.count - 1) {
                let a = axis.x(for: m.lineage[i].startNs)
                let b = axis.x(for: m.lineage[i + 1].startNs)
                if b > a { ctx.fill(CGRect(x: a, y: 0, width: b - a, height: Self.scaleTop)) }
            }
        }
        ctx.setFillColor(palette.swatch(.e0).cgColor)
        ctx.fill(CGRect(x: 0, y: Self.scaleTop, width: axis.width, height: Self.benchHeight - Self.scaleTop))
        return ctx.makeImage()
    }

    private func renderChrome(
        m: OpticalSpineModel, columns: GrainBenchColumns, span: ReceiptSpan?, on axis: SpineAxis, scale: CGFloat, palette: Palette
    ) -> CGImage? {
        guard let ctx = makeBitmapContext(width: axis.width, height: Self.benchHeight, scale: scale) else { return nil }
        SpineChromePen(ctx: ctx, model: m, columns: columns, span: span, axis: axis, palette: palette).draw()
        return ctx.makeImage()
    }

    // MARK: 120fps Dynamic Overlays

    private func layoutDynamicOverlays(
        m: OpticalSpineModel, span: ReceiptSpan?, on axis: SpineAxis, scale: CGFloat, palette: Palette
    ) {
        for overlay in overlays {
            overlay.frame = bounds
            overlay.contentsScale = scale
        }

        // 1. Clay Receipt Calipers (active receipt or drag preview)
        if let xs = m.calipers(of: span, on: axis) {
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
            let fx = axis.x(for: failTime).rounded()
            let ex = axis.endX.rounded()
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
            let a = axis.x(for: sel.startNs).rounded()
            let z = axis.x(for: sel.endNs).rounded()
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
        let axis = axis(for: m)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutDynamicOverlays(
            m: m, span: previewSpan ?? m.activeSpan, on: axis,
            scale: backingScale, palette: effectivePalette)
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

    private func nearestMark(at x: CGFloat, in marks: [OpticalSpineMark], maxDist: CGFloat, on axis: SpineAxis) -> OpticalSpineMark? {
        var best: OpticalSpineMark?
        var bestDist = maxDist
        for mk in marks {
            let d = abs(axis.x(for: mk.createdAtNs) - x)
            if d <= bestDist {
                bestDist = d
                best = mk
            }
        }
        return best
    }

    private func nearestMarkUnbounded(at x: CGFloat, in marks: [OpticalSpineMark], on axis: SpineAxis) -> OpticalSpineMark? {
        marks.min {
            abs(axis.x(for: $0.createdAtNs) - x)
                < abs(axis.x(for: $1.createdAtNs) - x)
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

    private func computeHoverReadout(at point: CGPoint, m: OpticalSpineModel, on axis: SpineAxis) -> OpticalSpineReadout {
        let clampedT = axis.shownTime(at: point.x)
        if point.y < Self.strataTop {
            if let mk = nearestMark(at: point.x, in: m.marks, maxDist: 5, on: axis) {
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

    private func updateHoverCursor(at point: CGPoint, m: OpticalSpineModel, on axis: SpineAxis) {
        if let xs = m.calipers(of: m.activeSpan, on: axis) {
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
        if point.y < Self.strataTop, nearestMark(at: point.x, in: m.marks, maxDist: 5, on: axis) != nil {
            setCursor(.pointingHand)
            return
        }
        setCursor(.crosshair)
    }

    override func mouseMoved(with event: NSEvent) {
        guard activeDrag == nil, let m = model, bounds.width >= 8 else { return }
        let p = topLeftPoint(for: event)
        hoverPoint = p
        let axis = axis(for: m)
        publishReadout(computeHoverReadout(at: p, m: m, on: axis))
        updateHoverCursor(at: p, m: m, on: axis)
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
        let axis = axis(for: m)
        var mode: DragMode?
        var inBand = false
        if let xs = m.calipers(of: m.activeSpan, on: axis) {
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

        let axis = axis(for: m)
        let nextPreview = computeDragPreview(drag, in: m, on: axis)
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
                let axis = axis(for: m)
                publishReadout(computeHoverReadout(at: p, m: m, on: axis))
                updateHoverCursor(at: p, m: m, on: axis)
            } else {
                hoverPoint = nil
                publishReadout(nil)
                setCursor(.arrow)
            }
            updateAllLayers()
            return
        }

        if let m = model {
            let axis = axis(for: m)
            handleClick(x: drag.x0, y: drag.y0, shift: drag.shift, in: m, on: axis)
            if inside {
                hoverPoint = p
                publishReadout(computeHoverReadout(at: p, m: m, on: axis))
                updateHoverCursor(at: p, m: m, on: axis)
            }
        }
        refreshOverlaysOnly()
    }

    private func computeDragPreview(_ drag: ActiveDrag, in m: OpticalSpineModel, on axis: SpineAxis) -> ReceiptSpan? {
        let own = m.marks.filter(\.isOwn)
        let marks = m.marks
        let cur = m.activeSpan
        switch drag.mode {
        case .a:
            guard let cur, let toM = marks.first(where: { $0.id == cur.to }) else { return cur }
            let candidates = marks.filter { ($0.createdAtNs, $0.id) < (toM.createdAtNs, toM.id) }
            guard let mk = nearestMarkUnbounded(at: drag.x, in: candidates, on: axis) else { return cur }
            return ReceiptSpan(from: mk.id, to: cur.to)
        case .b:
            guard let cur else { return nil }
            let fromMark = cur.from.flatMap { id in marks.first(where: { $0.id == id }) }
            let candidates = own.filter { mk in
                guard let fromMark else { return true }
                return (mk.createdAtNs, mk.id) > (fromMark.createdAtNs, fromMark.id)
            }
            guard let mk = nearestMarkUnbounded(at: drag.x, in: candidates, on: axis) else { return cur }
            return cur.from.map { ReceiptSpan(from: $0, to: mk.id) } ?? ReceiptSpan(endingAt: mk.id)
        case .slide:
            guard let cur, let xs = m.calipers(of: cur, on: axis) else { return cur }
            guard let tgt = nearestMarkUnbounded(at: xs.xb + (drag.x - drag.x0), in: own, on: axis),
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
            guard let to = nearestMarkUnbounded(at: hi, in: own, on: axis) else { return nil }
            let candidates = marks.filter { ($0.createdAtNs, $0.id) < (to.createdAtNs, to.id) }
            let fm = nearestMarkUnbounded(at: lo, in: candidates, on: axis)
            return fm.map { ReceiptSpan(from: $0.id, to: to.id) } ?? ReceiptSpan(endingAt: to.id)
        case nil:
            return cur
        }
    }

    private func handleClick(x: CGFloat, y: CGFloat, shift: Bool, in m: OpticalSpineModel, on axis: SpineAxis) {
        let own = m.marks.filter(\.isOwn)
        let ownIds = Set(own.map(\.id))
        if y < Self.strataTop {
            guard let mk = nearestMark(at: x, in: m.marks, maxDist: 5, on: axis) else { return }
            if shift, let cur = m.activeSpan, let xs = m.calipers(of: cur, on: axis) {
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
            let t = axis.shownTime(at: x)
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
        let axis = axis(for: m)
        let delay = min(max(axis.nanosecondsPerPoint / 1_000_000_000, GrainBenchClock.minimumSeconds), GrainBenchClock.maximumSeconds)
        refreshTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.refreshTask = nil
            self.liveNowNs = self.clock()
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
            updateAllLayers()
            scheduleLiveRefresh()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAllLayers()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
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
            liveNowNs = clock()
            updateAllLayers()
        }
        scheduleLiveRefresh()
    }
}
