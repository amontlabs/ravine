import AppKit
import QuartzCore
import RavineAppCore
import RavineClient

/// Overview's lanes: every computer on one axis of time, its activity as a ridge of contours over its
/// rail, its checkpoints under it, and each fork as a curve from the checkpoint it was made at.
///
/// A lane is one image, drawn again only when the lane changed, and only lanes in view have one. What
/// follows the pointer or the crosshair is a layer over them: moving it draws no image.
final class TimelineCanvas: NSView {
    /// What is under a place: a lane, and the checkpoint there if any.
    struct Hit: Equatable {
        let lane: Int
        let checkpoint: CheckpointRow?
    }

    var onHoverLane: ((Int?) -> Void)?
    var onOpenComputer: ((UInt64) -> Void)?
    /// A press on a checkpoint of a computer, and whether Shift was held.
    var onPickCheckpoint: ((_ computer: UInt64, CheckpointRow, _ shift: Bool) -> Void)?
    /// A press where there is no lane.
    var onClear: (() -> Void)?

    /// The lane lit from outside: the pointer is on its name, beside the canvas.
    var litLane: Int? { didSet { if litLane != oldValue { placeOverlays() } } }
    /// The checkpoint picked first of the two a receipt goes between.
    var anchor: TimelineNodeKey? { didSet { if anchor != oldValue { placeOverlays() } } }
    var crosshair: TimelineCrosshair? { didSet { if crosshair != oldValue { placeOverlays() } } }

    private(set) var model = OverviewWorkbenchModel(lanes: [], range: OverviewTimeRange(t0Ns: 0, t1Ns: OverviewTimeRange.hourNs))
    private var grain: (UInt64) -> GrainSeries = { _ in GrainSeries() }
    private var palette: Palette?

    /// The lanes that hold an image, each with what it was drawn from.
    private(set) var strips: [Int: (key: LaneStrip.Key, layer: CALayer)] = [:]
    private(set) var drawnStrips = 0
    private var hover: (place: CGPoint, hit: Hit)? {
        didSet { if hover?.hit.lane != oldValue?.hit.lane { onHoverLane?(hover?.hit.lane) } }
    }

    private let lanesLayer = CALayer()
    private let litLayer = CALayer()
    private let nowLayer = CALayer()
    private let hoverRing = CAShapeLayer()
    private let anchorRing = CAShapeLayer()
    private let crosshairLayer = CALayer()
    private let crosshairRing = CAShapeLayer()
    private let tooltip = TimelineTooltip()

    private typealias Lines = DesignGeometry.OverviewTimeline

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        clipsToBounds = true
        for (ring, width) in [(hoverRing, 1), (anchorRing, 1.5), (crosshairRing, 1.5)] {
            ring.fillColor = nil
            ring.lineWidth = width
        }
        layer?.sublayers = [litLayer, lanesLayer, nowLayer, hoverRing, anchorRing, crosshairLayer, crosshairRing, tooltip.layer]
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(contrastChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(max(1, model.lanes.count)) * TimelineLayout.laneHeight)
    }

    /// Shows `model`. `grain` gives a computer's own, whose version is in its lane.
    func apply(_ model: OverviewWorkbenchModel, grain: @escaping (UInt64) -> GrainSeries) {
        let isTaller = model.lanes.count != self.model.lanes.count
        self.model = model
        self.grain = grain
        if isTaller { invalidateIntrinsicContentSize() }
        // The lanes may have moved under a pointer that has not.
        if let hover { self.hover = hit(at: hover.place).map { (hover.place, $0) } }
        render()
    }

    // MARK: Lanes

    /// The lanes in view, and two more on each side so that a scroll finds them drawn.
    private var lanesInView: Range<Int> {
        let seen = visibleRect
        guard seen.height > 0 else { return 0..<0 }
        let first = max(0, Int((seen.minY / TimelineLayout.laneHeight).rounded(.down)) - 2)
        let last = min(model.lanes.count, Int((seen.maxY / TimelineLayout.laneHeight).rounded(.up)) + 2)
        return first..<max(first, last)
    }

    private func render() {
        guard bounds.width > 10 else { return }
        let palette = palette(or: nil), scale = pixelScale
        self.palette = palette
        let forks = TimelineForks(model, width: bounds.width), seen = lanesInView
        CATransaction.still {
            for (lane, strip) in strips where !seen.contains(lane) {
                strip.layer.removeFromSuperlayer()
                strips[lane] = nil
            }
            for lane in seen {
                let strip = LaneStrip(lane, of: model, forks: forks, width: bounds.width, palette: palette)
                let key = LaneStrip.Key(strip: strip, scale: scale)
                let layer = strips[lane]?.layer ?? CALayer()
                layer.frame = CGRect(
                    x: 0, y: CGFloat(lane) * TimelineLayout.laneHeight, width: bounds.width, height: TimelineLayout.laneHeight)
                guard strips[lane]?.key != key else { continue }
                if layer.superlayer == nil {
                    layer.magnificationFilter = .nearest
                    lanesLayer.addSublayer(layer)
                }
                layer.contents = strip.image(grain: strip.lane.computerId.map(grain), scale: scale)
                strips[lane] = (key, layer)
                drawnStrips += 1
            }
        }
        placeOverlays()
    }

    // MARK: Overlays

    private func placeOverlays() {
        guard let palette, bounds.width > 10 else { return }
        let width = bounds.width, height = bounds.height, scale = pixelScale, laneHeight = TimelineLayout.laneHeight
        func stands(_ timeNs: Int64) -> CGFloat { model.range.x(for: timeNs, width: width) }
        func ring(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) -> CGPath {
            CGPath(ellipseIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius), transform: nil)
        }
        func ring(around key: TimelineNodeKey, _ radius: CGFloat) -> CGPath? {
            model.place(key).map { lane, checkpoint in
                ring(stands(checkpoint.createdAtNs), CGFloat(lane) * laneHeight + Lines.railOffset + 5.5, radius)
            }
        }
        CATransaction.still {
            for layer in [hoverRing, anchorRing, crosshairRing] { layer.contentsScale = scale }

            let lit = (hover?.hit.lane ?? litLane).flatMap { model.lanes.indices.contains($0) ? $0 : nil }
            litLayer.isHidden = lit == nil
            litLayer.backgroundColor = palette.cgColor(.e2)
            litLayer.frame = CGRect(x: 0, y: CGFloat(lit ?? 0) * laneHeight, width: width, height: laneHeight)

            nowLayer.backgroundColor = palette.swatch(.ink).opacity(0.35).cgColor
            nowLayer.frame = CGRect(x: stands(model.range.t1Ns).rounded(), y: 0, width: 1, height: height)

            hoverRing.path = hoveredCheckpoint.flatMap { ring(around: $0, 5) }
            hoverRing.strokeColor = palette.cgColor(.ink)
            anchorRing.path = anchor.flatMap { ring(around: $0, 5.5) }
            anchorRing.strokeColor = palette.cgColor(.clay)

            let cross = crosshair.map { stands($0.timeNs).rounded() }
            crosshairLayer.isHidden = cross == nil
            crosshairLayer.backgroundColor = palette.cgColor(.clay)
            crosshairLayer.frame = CGRect(x: cross ?? 0, y: 0, width: 1, height: height)
            let lane = crosshair?.computer.flatMap { computer in model.lanes.firstIndex { $0.computerId == computer } }
            crosshairRing.path = cross.flatMap { x in
                lane.map { ring(x + 0.5, CGFloat($0) * laneHeight + Lines.railOffset + 0.5, 3.5) }
            }
            crosshairRing.strokeColor = palette.cgColor(.clay)
            crosshairRing.fillColor = palette.cgColor(.e1)

            tooltip.show(hover.flatMap(words), at: hover?.place ?? .zero, in: bounds.size, palette: palette, scale: scale)
        }
    }

    private var hoveredCheckpoint: TimelineNodeKey? {
        guard let hit = hover?.hit, let checkpoint = hit.checkpoint, let computer = model.lanes[hit.lane].computerId else { return nil }
        return TimelineNodeKey(lane: computer, checkpoint: checkpoint.id)
    }

    /// What the tooltip says: the checkpoint under the pointer, or the lane and the moment there.
    private func words(of place: CGPoint, _ hit: Hit) -> TimelineTooltip.Words {
        let name = model.lanes[hit.lane].name
        guard let checkpoint = hit.checkpoint else {
            let time = model.range.timeNs(at: place.x, width: bounds.width)
            return .init(headline: name, meta: "· \(WorkbenchFormat.moment(ns: time))")
        }
        let label = checkpoint.label.flatMap { $0.isEmpty ? nil : $0 } ?? checkpoint.trigger.title.lowercased()
        return .init(
            number: "#\(checkpoint.id)", headline: label, meta: "· \(name) · \(WorkbenchFormat.moment(ns: checkpoint.createdAtNs))")
    }

    // MARK: Pointer

    /// The checkpoints are under the rail and up to six points beside the pointer; the ridge over it is
    /// the lane's.
    func hit(at place: CGPoint) -> Hit? {
        let index = Int((place.y / TimelineLayout.laneHeight).rounded(.down))
        guard place.y >= 0, model.lanes.indices.contains(index) else { return nil }
        let lane = model.lanes[index]
        func distance(_ checkpoint: CheckpointRow) -> CGFloat {
            abs(model.range.x(for: checkpoint.createdAtNs, width: bounds.width) - place.x)
        }
        let isUnderRail = place.y - CGFloat(index) * TimelineLayout.laneHeight >= Lines.checkpointHitMinY
        let nearest = isUnderRail && !lane.isGhost ? lane.checkpoints.reversed().min { distance($0) < distance($1) } : nil
        return Hit(lane: index, checkpoint: nearest.flatMap { distance($0) <= 6 ? $0 : nil })
    }

    override func mouseMoved(with event: NSEvent) { point(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { point(at: nil) }

    private func point(at place: CGPoint?) {
        hover = place.flatMap { place in hit(at: place).map { (place, $0) } }
        placeOverlays()
        (hover == nil ? NSCursor.arrow : .pointingHand).set()
    }

    override func mouseDown(with event: NSEvent) {
        guard let hit = hit(at: convert(event.locationInWindow, from: nil)) else {
            onClear?()
            return
        }
        // A computer still being set up has nothing to open.
        guard let computer = model.lanes[hit.lane].computerId else { return }
        if let checkpoint = hit.checkpoint {
            onPickCheckpoint?(computer, checkpoint, event.modifierFlags.contains(.shift))
        } else {
            onOpenComputer?(computer)
        }
    }

    // MARK: Lifecycle

    private weak var clip: NSClipView?

    /// Scrolling moves only the clip, and making it taller changes only its frame: the lanes that need
    /// an image follow both.
    private func followClip() {
        let next = enclosingScrollView?.contentView
        guard next !== clip else { return }
        let changes = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification]
        for change in changes {
            if let clip { NotificationCenter.default.removeObserver(self, name: change, object: clip) }
            if let next { NotificationCenter.default.addObserver(self, selector: #selector(clipChanged), name: change, object: next) }
        }
        next?.postsBoundsChangedNotifications = true
        next?.postsFrameChangedNotifications = true
        clip = next
    }

    @objc private func clipChanged() {
        if Set(lanesInView) != Set(strips.keys) { render() }
    }

    @objc private func contrastChanged() { render() }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        followClip()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        followClip()
        hover = nil
        render()
    }

    override func setFrameSize(_ size: NSSize) {
        let isNew = size != frame.size
        super.setFrameSize(size)
        if isNew { render() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        render()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        render()
    }
}

// MARK: - Tooltip

/// The line beside the pointer, on a plate of its own. Its text is one image, drawn again only when it
/// says something else.
@MainActor
private final class TimelineTooltip {
    struct Words: Equatable {
        var number: String?
        let headline: String
        let meta: String
    }

    let layer = CALayer()
    private let plate = PopoverPlate(radius: DesignTokens.Radius.control)
    private let text = CALayer()
    private var drawn: (words: Words, palette: Palette, scale: CGFloat)?

    init() {
        layer.isHidden = true
        layer.sublayers = [plate.layer, text]
    }

    /// Shows `words` under `place`, held whole inside `room` while it fits there, or nothing.
    func show(_ words: Words?, at place: CGPoint, in room: CGSize, palette: Palette, scale: CGFloat) {
        layer.isHidden = words == nil
        guard let words else { return }
        if drawn.map({ $0 != (words, palette, scale) }) ?? true {
            drawn = (words, palette, scale)
            draw(words, palette: palette, scale: scale)
        }
        let size = layer.bounds.size
        let left = max(4, min(place.x + 12, room.width - size.width - 4))
        let top = max(4, place.y + 38 > room.height ? place.y - 32 : place.y + 14)
        layer.frame = CGRect(origin: CGPoint(x: left.rounded(), y: top.rounded()), size: size)
    }

    private func draw(_ words: Words, palette: Palette, scale: CGFloat) {
        let small = DesignTokens.FontSize.small
        let pieces = [
            words.number.map { (CanvasLabel($0, RavineFonts.nsFont(size: small, weight: .semibold)), Palette.Token.ink) },
            (CanvasLabel(words.headline, RavineFonts.nsFont(size: small)), .ink),
            (CanvasLabel(words.meta, RavineFonts.monoNSFont(size: 11.5)), .ink3),
        ].compactMap { $0 }
        let size = CGSize(width: (pieces.map(\.0.width).reduce(12, +) + CGFloat(pieces.count) * 4).rounded(.up), height: 26)
        layer.bounds.size = size
        plate.lay(size, palette: palette)
        text.frame = CGRect(origin: .zero, size: size)
        text.contentsScale = scale
        text.contents = CGImage.raster(width: size.width, height: size.height, scale: scale) { ctx in
            var x: CGFloat = 8
            for (label, token) in pieces {
                label.draw(in: ctx, x: x, middle: size.height / 2, palette.swatch(token))
                x += label.width + 4
            }
        }
    }
}

// MARK: - Forks

/// The curves from the checkpoints computers were forked at to the lanes of the forks.
struct TimelineForks {
    /// From the first lane down, each with the lane it ends at.
    let curves: [(lane: Int, curve: OverviewForkCurve)]
    /// The checkpoints they start at.
    let sources: Set<TimelineNodeKey>

    init(_ model: OverviewWorkbenchModel, width: CGFloat) {
        var curves: [(lane: Int, curve: OverviewForkCurve)] = []
        var sources: Set<TimelineNodeKey> = []
        func railY(_ lane: Int) -> CGFloat {
            CGFloat(lane) * TimelineLayout.laneHeight + DesignGeometry.OverviewTimeline.railOffset + 0.5
        }
        for (index, lane) in model.lanes.enumerated() {
            guard let computer = lane.parentComputerId, let checkpoint = lane.parentCheckpointId,
                  let source = model.place(TimelineNodeKey(lane: computer, checkpoint: checkpoint))
            else { continue }
            sources.insert(TimelineNodeKey(lane: computer, checkpoint: checkpoint))
            curves.append((index, .make(
                fx: model.range.x(for: source.row.createdAtNs, width: width), fy: railY(source.lane),
                tx: model.range.x(for: lane.startNs, width: width), ty: railY(index),
                childEndX: LaneStrip.railEnd(of: lane, on: model.range, width: width), dashed: lane.isGhost)))
        }
        self.curves = curves
        self.sources = sources
    }
}

// MARK: - Lane

/// Everything one lane is drawn from but the grain of its computer, whose version is in `lane`: two
/// equal ones are one image. y runs down from the top of the lane.
struct LaneStrip: Equatable {
    /// A strip on a screen of its scale.
    struct Key: Equatable {
        let strip: LaneStrip
        let scale: CGFloat
    }

    let lane: OverviewWorkbenchModel.Lane
    let range: OverviewTimeRange
    let width: CGFloat
    let palette: Palette
    private let index: Int
    private let isLast: Bool
    /// The curve of the fork this lane is.
    private let fork: OverviewForkCurve?
    /// Every curve that comes near the lane, in the canvas' own y.
    private let crossing: [OverviewForkCurve]
    /// The lane's checkpoints that computers were forked at.
    private let forkedAt: Set<UInt64>

    private typealias Lines = DesignGeometry.OverviewTimeline
    private static let height = TimelineLayout.laneHeight
    private static let railY = Lines.railOffset + 0.5

    init(_ index: Int, of model: OverviewWorkbenchModel, forks: TimelineForks, width: CGFloat, palette: Palette) {
        let lane = model.lanes[index], top = CGFloat(index) * Self.height
        self.lane = lane
        self.index = index
        self.width = width
        self.palette = palette
        range = model.range
        isLast = index == model.lanes.count - 1
        fork = forks.curves.first { $0.lane == index }?.curve
        crossing = forks.curves.map(\.curve).filter { min($0.fy, $0.ty) - 4 <= top + Self.height && max($0.fy, $0.ty) + 4 >= top }
        forkedAt = Set(forks.sources.lazy.filter { $0.lane == lane.computerId }.map(\.checkpoint))
    }

    /// Where the rail of `lane` ends: now for a computer that runs, its last moment for one that stopped,
    /// far enough from its start to be seen.
    static func railEnd(of lane: OverviewWorkbenchModel.Lane, on range: OverviewTimeRange, width: CGFloat) -> CGFloat {
        let start = range.x(for: lane.startNs, width: width), end = range.x(for: lane.endNs, width: width)
        let now = range.x(for: range.t1Ns, width: width)
        if lane.isGhost { return max(start + 4, now) }
        return lane.state == .stopped || lane.state == .paused ? max(end, min(now - 8, start + 10)) : end
    }

    private func x(_ timeNs: Int64) -> CGFloat { range.x(for: timeNs, width: width) }

    func image(grain: GrainSeries?, scale: CGFloat) -> CGImage? {
        .raster(width: width, height: Self.height, scale: scale) { ctx in
            // A line between two lanes is half in each.
            let edges = (index > 0 ? [-0.5] : []) + (isLast ? [] : [Self.height - 0.5])
            ctx.fill(edges.map { CGRect(x: 0, y: $0, width: width, height: 1) }, palette.swatch(.line))
            guard !lane.isGhost else {
                drawForks(in: ctx, halo: true)
                drawGhost(in: ctx)
                drawForks(in: ctx, halo: false)
                return
            }
            let marks = grain.map { LaneGrain($0, on: self) }
            if let ridge = marks?.ridge { draw(ridge, in: ctx) }
            drawForks(in: ctx, halo: true)
            drawRail(in: ctx)
            drawForks(in: ctx, halo: false)
            drawRestores(in: ctx)
            if let marks { draw(marks, in: ctx) }
            drawEnd(in: ctx)
            drawCheckpoints(in: ctx)
        }
    }

    /// What a lane's grain says: the ridge of its facts, and where its other marks stand.
    fileprivate struct LaneGrain {
        var ridge: OverviewRidgeProfile?
        var gaps: [CGFloat] = []
        var controls: [CGFloat] = []
        var reports: [CGFloat] = []
        var unreadable: [CGFloat] = []
        var refused: [CGFloat] = []

        init(_ grain: GrainSeries, on strip: LaneStrip) {
            let range = strip.range
            gaps = grain.gapTimes.filter { $0 >= range.t0Ns && $0 <= range.t1Ns }.map(strip.x)
            let start = max(range.t0Ns, strip.lane.startNs), end = min(range.t1Ns, strip.lane.endNs)
            guard end >= start else { return }
            let left = strip.x(start), right = strip.x(end)
            // A lane too short for a ridge keeps its marks, in its middle.
            let isWide = right - left >= 3
            let bins = isWide ? OverviewRidgeProfile.binCount(spanWidth: right - left) : 1
            let counts = grain.project(columnCount: bins, t0: start, t1: end)
            func places(_ holds: (Int) -> Bool, apart: CGFloat) -> [CGFloat] {
                var kept: [CGFloat] = []
                for bin in 0..<bins where holds(bin) {
                    let x = isWide ? left + CGFloat(bin) * (right - left) / CGFloat(bins - 1) : (left + right) / 2
                    if kept.last.map({ x - $0 >= apart }) ?? true { kept.append(x) }
                }
                return kept
            }
            controls = places({ counts.control[$0] }, apart: 3)
            reports = places({ counts.densities[4][$0] > 0 }, apart: 3)
            unreadable = places({ counts.unreadable[$0] }, apart: 4)
            refused = places({ counts.denied[$0] }, apart: 4)
            ridge = .build(
                left: left, right: right, bins: OverviewRidgeProfile.bins(from: counts),
                maxHeight: Lines.railOffset - Lines.ridgeTopInset)
        }
    }

    // MARK: Ridge and forks

    /// How much was done over time: a faint body, and contours nested in it, the crest the strongest.
    private func draw(_ ridge: OverviewRidgeProfile, in ctx: CGContext) {
        let ink = palette.swatch(.ink2).opacity(OverviewRidgeProfile.laneAlpha(for: lane.state))
        /// The ridge at `part` of its height. A contour leaves the rail where nothing was done.
        func addContour(at part: CGFloat, whole: Bool) {
            var isDown = false
            for (bin, (x, height)) in zip(ridge.xs, ridge.heights).enumerated() {
                let point = CGPoint(x: x, y: Self.railY - height * part)
                let isFlat = height == 0 && (bin == 0 || ridge.heights[bin - 1] == 0)
                if isDown && (whole || !isFlat) { ctx.addLine(to: point) } else { ctx.move(to: point) }
                isDown = true
            }
        }
        if let left = ridge.xs.first, let right = ridge.xs.last {
            ctx.setFillColor(ink.opacity(Lines.ridgeFillOpacity).cgColor)
            addContour(at: 1, whole: true)
            ctx.addLine(to: CGPoint(x: right, y: Self.railY))
            ctx.addLine(to: CGPoint(x: left, y: Self.railY))
            ctx.fillPath()
        }
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        ctx.setLineWidth(Lines.ridgeStrokeWidth)
        for contour in 0..<Lines.ridgeContourCount {
            ctx.setStrokeColor(ink.opacity(OverviewRidgeProfile.contourOpacity(index: contour)).cgColor)
            addContour(at: 1 - CGFloat(contour) / CGFloat(Lines.ridgeContourCount), whole: false)
            ctx.strokePath()
        }
    }

    /// The curves of the forks that cross the lane, or the halo that clears what they pass over: clear, so
    /// a lit lane shows through it.
    private func drawForks(in ctx: CGContext, halo: Bool) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: 0, y: -CGFloat(index) * Self.height)
        ctx.setLineJoin(.round)
        ctx.setLineCap(halo ? .butt : .round)
        ctx.setLineWidth(halo ? Lines.forkHaloWidth : Lines.forkStrokeWidth)
        ctx.setBlendMode(halo ? .clear : .normal)
        for curve in crossing {
            ctx.setStrokeColor(palette.swatch(.ink3).opacity(curve.dashed ? 0.72 : 0.85).cgColor)
            ctx.setLineDash(phase: 0, lengths: curve.dashed && !halo ? [3, 3] : [])
            curve.addPath(to: ctx)
            ctx.strokePath()
        }
    }

    // MARK: Rail

    /// A computer still being set up: the dashed outline of a lane to come.
    private func drawGhost(in ctx: CGContext) {
        let start = x(lane.startNs), end = Self.railEnd(of: lane, on: range, width: width)
        ctx.saveGState()
        ctx.setStrokeColor(palette.cgColor(.ink3))
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [3, 3])
        ctx.strokeLineSegments(between: [CGPoint(x: start, y: Self.railY), CGPoint(x: end, y: Self.railY)])
        ctx.stroke(CGRect(x: start + 0.5, y: 11.5, width: max(4, end - start), height: Lines.railOffset - 11.5))
        ctx.restoreGState()
    }

    private func drawRail(in ctx: CGContext) {
        let end = Self.railEnd(of: lane, on: range, width: width)
        let start = fork.map { min(end, $0.railStartX) } ?? x(lane.startNs)
        // A fork too short for a rail of its own is the end of its curve.
        guard fork == nil || end > start else { return }
        ctx.setLineCap(.butt)
        ctx.setStrokeColor(palette.swatch(.ink2).opacity(OverviewRidgeProfile.laneAlpha(for: lane.state)).cgColor)
        ctx.setLineWidth(Lines.railStrokeWidth)
        ctx.strokeLineSegments(between: [
            CGPoint(x: start, y: Self.railY), CGPoint(x: fork == nil ? max(start + 1, end) : end, y: Self.railY),
        ])
    }

    /// Each restore as a dotted arc back to its checkpoint.
    private func drawRestores(in ctx: CGContext) {
        guard !lane.restoreArcs.isEmpty else { return }
        ctx.saveGState()
        ctx.setStrokeColor(palette.cgColor(.ink2))
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [1.5, 2])
        for arc in lane.restoreArcs {
            let from = x(arc.restoreNs), to = x(arc.targetNs)
            ctx.move(to: CGPoint(x: from, y: Self.railY - 1))
            ctx.addCurve(
                to: CGPoint(x: to, y: Self.railY - 1), control1: CGPoint(x: from, y: 6), control2: CGPoint(x: to, y: 6))
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// The marks of what is no plain fact, each its own: an amber dashed line for a gap, ticks and dots
    /// under the rail for control lines and reports, a hollow box for an unreadable line, and a carmine
    /// stroke through the rail for a refused host.
    private func draw(_ marks: LaneGrain, in ctx: CGContext) {
        let ink2 = palette.swatch(.ink2), under = Lines.railOffset
        ctx.saveGState()
        ctx.setLineDash(phase: 0, lengths: [2, 2])
        ctx.setLineWidth(1.5)
        ctx.setStrokeColor(palette.cgColor(.amber))
        for gap in marks.gaps {
            let x = gap.rounded() + 0.5
            ctx.strokeLineSegments(between: [CGPoint(x: x, y: 4), CGPoint(x: x, y: Self.height - 4)])
        }
        ctx.restoreGState()
        ctx.fill(marks.controls.map { CGRect(x: $0.rounded(), y: under + 1, width: 1, height: 3) }, palette.swatch(.ink3).opacity(0.7))
        ctx.fill(
            marks.reports.flatMap { x in [2, 4].map { CGRect(x: x.rounded(), y: under + $0, width: 1, height: 1) } }, ink2.opacity(0.85))
        ctx.setStrokeColor(ink2.opacity(0.9).cgColor)
        ctx.setLineWidth(1)
        for x in marks.unreadable { ctx.stroke(CGRect(x: x.rounded() - 0.5, y: Self.railY - 2, width: 2, height: 4)) }
        ctx.setStrokeColor(palette.cgColor(.carmine))
        ctx.setLineWidth(1.5)
        ctx.setLineCap(.butt)
        for refused in marks.refused {
            let x = refused.rounded() + 0.5
            ctx.strokeLineSegments(between: [CGPoint(x: x, y: Self.railY - 4.5), CGPoint(x: x, y: Self.railY + 2.5)])
        }
    }

    /// A square ends the rail of a computer that stopped and two bars that of a paused one. An amber dot
    /// past now says something waits for the owner.
    private func drawEnd(in ctx: CGContext) {
        let end = Self.railEnd(of: lane, on: range, width: width).rounded()
        if lane.state == .stopped {
            ctx.setStrokeColor(palette.cgColor(.ink2))
            ctx.setLineWidth(1)
            ctx.stroke(CGRect(x: end + 0.5, y: Self.railY - 2.5, width: 5, height: 5))
        } else if lane.state == .paused {
            ctx.fill([2, 5].map { CGRect(x: end + $0, y: Lines.railOffset - 3, width: 1, height: 7) }, palette.swatch(.ink2))
        }
        if lane.waitingLinkCount + lane.heldRequestCount > 0 {
            ctx.setFillColor(palette.cgColor(.amber))
            ctx.fillEllipse(in: CGRect(x: x(range.t1Ns) + 9, y: Self.railY - 3, width: 6, height: 6))
        }
    }

    // MARK: Checkpoints

    /// The checkpoints under the rail, a tall stem when asked for, a short one when scheduled and a ring
    /// when taken before a restore or a drop, then their numbers where there is room: those asked for
    /// first, the latest before the others.
    private func drawCheckpoints(in ctx: CGContext) {
        let under = Lines.railOffset, middle = under + 7.5, ink2 = palette.swatch(.ink2)
        /// What a number stays clear of; the mark of its own checkpoint does not count.
        var taken: [(a: CGFloat, b: CGFloat, owner: UInt64?)] = []
        for checkpoint in lane.checkpoints {
            let x = x(checkpoint.createdAtNs).rounded()
            switch checkpoint.trigger {
            case .asked: ctx.fill([CGRect(x: x - 1, y: under + 1, width: 2, height: 8)], palette.swatch(.ink))
            case .scheduled: ctx.fill([CGRect(x: x, y: under + 1, width: 1, height: 5)], ink2)
            case .beforeRestore, .beforeDrop:
                ctx.setStrokeColor(ink2.cgColor)
                ctx.setLineWidth(1)
                ctx.strokeEllipse(in: CGRect(x: x - 2.5, y: under + 2.5, width: 6, height: 6))
            }
            let isRing = Self.isRing(checkpoint)
            taken.append((x - (isRing ? 3 : 1.5) - 1, x + (isRing ? 4 : 1.5) + 1, checkpoint.id))
        }
        for curve in crossing {
            if let x = curve.crossX(atY: CGFloat(index) * Self.height + middle) { taken.append((x - 4.5, x + 4.5, nil)) }
        }

        func rank(_ checkpoint: CheckpointRow) -> Int { checkpoint.trigger == .asked ? 0 : 1 }
        let font = RavineFonts.monoNSFont(size: 9.5, weight: .medium)
        for checkpoint in lane.checkpoints.sorted(by: { (rank($0), $1.createdAtNs) < (rank($1), $0.createdAtNs) }) {
            let x = x(checkpoint.createdAtNs).rounded(), offset: CGFloat = Self.isRing(checkpoint) ? 5 : 3
            let label = CanvasLabel("#\(checkpoint.id)", font)
            let right = x + offset, left = x - offset - label.width
            // A curve leaves the checkpoint a computer was forked at on its right.
            guard let a = (forkedAt.contains(checkpoint.id) ? [left, right] : [right, left]).first(where: { a in
                let b = a + label.width
                return a >= 2 && b <= width - 2 && !taken.contains { $0.owner != checkpoint.id && a < $0.b && b > $0.a }
            }) else { continue }
            taken.append((a - 6, a + label.width + 6, nil))
            label.draw(in: ctx, x: a, middle: middle, checkpoint.trigger == .asked ? ink2 : palette.swatch(.ink3))
        }
    }

    private static func isRing(_ checkpoint: CheckpointRow) -> Bool {
        checkpoint.trigger == .beforeRestore || checkpoint.trigger == .beforeDrop
    }
}
