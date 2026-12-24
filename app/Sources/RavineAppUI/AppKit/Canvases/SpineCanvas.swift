import AppKit
import QuartzCore
import RavineAppCore
import RavineClient

/// The bench of the workspace's spine: what a computer and those it was forked from did, as five
/// strata of grain under the rail of their checkpoints, over a scale of the clock.
///
/// The strata and the chrome are images, and one is drawn again only when what it shows changed. The
/// receipt's calipers, the needle of the line selected and the reticle under the pointer are shapes
/// over them: moving one draws no image.
///
/// Dragging a caliper trims the receipt, dragging between the two slides it, and dragging anywhere
/// else opens one. With the keyboard in the bench the arrows move the receipt a checkpoint at a time,
/// Option its start alone and Shift its end; Escape gives a drag up.
final class SpineCanvas: NSView {
    /// What is under the pointer, or the receipt a drag would open; nil once the pointer leaves.
    var onReadout: ((OpticalSpineReadout?) -> Void)?
    var onOpenReceipt: ((ReceiptSpan) -> Void)?
    /// A press on a stratum, at a moment.
    var onJump: ((_ stratum: Int, _ timeNs: Int64) -> Void)?

    private(set) var model: OpticalSpineModel?
    /// The clock the live end follows.
    var clock: () -> Int64 = GrainBenchClock.nowNs
    /// The clock's now when the bench last looked; nil when the computer is not live.
    private var liveNowNs: Int64?
    private var refresh: Task<Void, Never>?

    /// The axis the images are drawn on.
    private(set) var drawnAxis: SpineAxis?
    private(set) var drawnImages = 0
    private var palette: Palette?
    private var columns = GrainBenchColumns()
    private var columnsKey: ColumnsKey?
    private var raster = GrainRaster()
    private var chrome: SpineChrome?

    private var pointer: CGPoint?
    private var drag: Drag?
    private var readout: OpticalSpineReadout?
    /// Whether the bench has the keyboard.
    private var hasKeys = false { didSet { placeOverlays() } }

    private let ancestryLayer = CAShapeLayer()
    private let scaleLayer = CALayer()
    private let strata = (0..<DesignGeometry.GrainBench.strataCount).map { _ in CALayer() }
    private let chromeLayer = CALayer()
    private let washLayer = CAShapeLayer()
    private let caliperLayer = CAShapeLayer()
    private let knurlLayer = CAShapeLayer()
    private let needleEndsLayer = CAShapeLayer()
    private let needleLayer = CAShapeLayer()
    private let reticleLayer = CAShapeLayer()
    private let sweepLayer = CAShapeLayer()
    private let focusLayer = CAShapeLayer()

    private typealias Bench = DesignGeometry.GrainBench

    /// What the grain's columns are counted from.
    private struct ColumnsKey: Equatable {
        let computer: UInt64
        let version: UInt64
        let axis: SpineAxis
        let sources: [GrainBenchSource.Stretch]
    }

    private struct Drag {
        let start: CGPoint
        let grip: GrainCaliperHit
        let shift: Bool
        /// The checkpoints it began among: it opens nothing once they are others.
        let marks: [UInt64]
        var moved = false
        var x: CGFloat
        /// What it opens when it ends here.
        var receipt: ReceiptSpan?
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        clipsToBounds = true
        for image in strata + [chromeLayer] { image.magnificationFilter = .nearest }
        for outline in [sweepLayer, focusLayer] { outline.fillColor = nil }
        sweepLayer.lineDashPattern = [3, 2]
        focusLayer.lineWidth = Metrics.focusRingWidth
        layer?.sublayers = [ancestryLayer, scaleLayer] + strata + [chromeLayer] + overlays

        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self))
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(contrastChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(focusShownChanged), name: KeyboardFocusTracker.didChangeNotification, object: nil)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Timeline bench")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The shapes over the images, the lowest first.
    private var overlays: [CAShapeLayer] {
        [washLayer, caliperLayer, knurlLayer, needleEndsLayer, needleLayer, reticleLayer, sweepLayer, focusLayer]
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Bench.height) }

    func apply(_ next: OpticalSpineModel) {
        let old = model
        let isSame = old?.computerId == next.computerId
        let keepsClock = isSame && old?.isLive == next.isLive
        model = next
        if let drag, !isSame || drag.marks != next.marks.map(\.id) { giveUpDrag() }
        if !isSame { drawnAxis = nil }
        if !keepsClock { liveNowNs = nil }
        if next.isLive { liveNowNs = max(liveNowNs ?? .min, clock()) }
        render()
        if !keepsClock || old?.t0Ns != next.t0Ns { scheduleRefresh() }
    }

    // MARK: Axis

    /// The bench's axis now: from the oldest moment shown to the newest, or to the clock's now while the
    /// computer is live, and never less than a minute. The pointer reads its times here, so the newest
    /// line is always within its reach.
    private func axis(for model: OpticalSpineModel) -> SpineAxis {
        let end = max(model.t1Ns, model.isLive ? liveNowNs ?? .min : .min, model.t0Ns &+ SpineAxis.leastSpanNs)
        return SpineAxis(t0: model.t0Ns, t1: end, width: bounds.width)
    }

    /// The axis to draw the images on: the one they are on until the live end has moved a whole point,
    /// so a new line does not draw all of them again. A line past its end counts in the last column.
    private func imageAxis(for model: OpticalSpineModel) -> SpineAxis {
        let next = axis(for: model)
        guard model.isLive, let drawn = drawnAxis, drawn.t0 == next.t0, drawn.width == next.width, drawn.t1 <= next.t1,
              TimelineAxis.span(drawn.t1, next.t1) < drawn.nanosecondsPerPoint
        else { return next }
        return drawn
    }

    // MARK: Images

    private func render() {
        guard let model, bounds.width >= 8 else { return }
        let palette = palette(or: nil), scale = pixelScale, axis = imageAxis(for: model)
        self.palette = palette
        drawnAxis = axis

        let key = ColumnsKey(
            computer: model.computerId, version: model.grainVersion, axis: axis, sources: model.sources.map(\.stretch))
        if key != columnsKey {
            columnsKey = key
            columns = .project(sources: model.sources, axis: axis.grainAxis, columnPitch: 2)
        }
        let chrome = SpineChrome(model, columns: columns, axis: axis, palette: palette, scale: scale)
        let opacities = GrainBenchStyle.opacities(emphasized: GrainBenchStyle.emphasizedStrata(for: model.activeLens))

        CATransaction.still {
            ancestryLayer.path = Self.ancestry(model.lineage, on: axis)
            ancestryLayer.fillColor = palette.swatch(.e0).opacity(0.55).cgColor
            scaleLayer.frame = CGRect(x: 0, y: Bench.scaleTop, width: axis.width, height: Bench.height - Bench.scaleTop)
            scaleLayer.backgroundColor = palette.cgColor(.e0)
            for (stratum, layer) in strata.enumerated() {
                layer.frame = CGRect(
                    x: 0, y: Bench.strataTop + CGFloat(stratum) * Bench.stratumPitch, width: axis.width, height: Bench.stratumPitch)
                layer.opacity = opacities[stratum]
            }
            for (stratum, image) in raster.redraw(columns, width: axis.width, palette: palette, scale: scale) {
                strata[stratum].contents = image
                drawnImages += 1
            }
            chromeLayer.frame = CGRect(x: 0, y: 0, width: axis.width, height: Bench.height)
            if chrome != self.chrome {
                self.chrome = chrome
                chromeLayer.contents = chrome.image()
                drawnImages += 1
            }
            for layer in [ancestryLayer] + overlays { layer.contentsScale = scale }
        }
        placeOverlays()
    }

    /// The stretches of the computers this one was forked from, sunk a little into the bench.
    private static func ancestry(_ lineage: [OpticalSpineSegment], on axis: SpineAxis) -> CGPath {
        let path = CGMutablePath()
        for (segment, next) in zip(lineage, lineage.dropFirst()) {
            let from = axis.x(for: segment.startNs), to = axis.x(for: next.startNs)
            if to > from { path.addRect(CGRect(x: from, y: 0, width: to - from, height: Bench.scaleTop)) }
        }
        return path
    }

    // MARK: Overlays

    private func placeOverlays() {
        guard let model, let axis = drawnAxis, let palette else { return }
        let clay = palette.swatch(.clay)
        let receipt = model.calipers(of: drag?.receipt ?? model.activeSpan, on: axis)
            .map { GrainCaliper(a: $0.xa, b: $0.xb) }
        let needle = model.selectedLineSpan.flatMap { line in
            model.lineage.contains { $0.computerId == line.computerId } ? Self.needle(of: line, on: axis) : nil
        }
        let sweep = drag.flatMap { $0.moved && $0.grip == .sweep ? GrainCaliper(a: $0.start.x, b: $0.x) : nil }
        let showsFocus = hasKeys && KeyboardFocusTracker.shared.isKeyboardNavigating

        func fill(_ layer: CAShapeLayer, _ swatch: Swatch, _ path: CGPath?) {
            layer.path = path
            layer.fillColor = swatch.cgColor
        }
        CATransaction.still {
            fill(washLayer, palette.swatch(.clayWash), receipt.map { CGPath(rect: Self.band($0), transform: nil) })
            fill(caliperLayer, clay, receipt.map(Self.jaws))
            fill(knurlLayer, palette.swatch(.e2), receipt.map(Self.knurls))
            fill(needleEndsLayer, clay.opacity(0.55), needle?.ends)
            fill(needleLayer, clay, needle?.path)
            fill(reticleLayer, palette.swatch(.ink3).opacity(0.55), drag == nil ? pointer.map {
                CGPath(rect: CGRect(x: $0.x.rounded(), y: 0, width: 1, height: Bench.scaleTop), transform: nil)
            } : nil)
            sweepLayer.path = sweep.map { CGPath(rect: Self.band($0).offsetBy(dx: 0.5, dy: 0).insetBy(dx: 0, dy: 0.5), transform: nil) }
            sweepLayer.strokeColor = clay.cgColor
            focusLayer.path = showsFocus ? CGPath(rect: bounds.insetBy(dx: 0.75, dy: 0.75), transform: nil) : nil
            focusLayer.strokeColor = palette.cgColor(.focusRing)
        }
    }

    private static func band(_ caliper: GrainCaliper) -> CGRect {
        CGRect(x: caliper.lower, y: 0, width: caliper.upper - caliper.lower, height: Bench.scaleTop)
    }

    /// The middle of each jaw and of its grip. The grips stand apart even when the two checkpoints do not.
    private static func stands(_ caliper: GrainCaliper) -> [(jaw: CGFloat, grip: CGFloat)] {
        let a = caliper.lower.rounded(), b = caliper.upper.rounded()
        let apart: CGFloat = b - a < 8 ? 2 : 0
        return [(a, a - apart), (b, b + apart)]
    }

    /// The two jaws of the calipers with their grips, and the beams that join them.
    private static func jaws(_ caliper: GrainCaliper) -> CGPath {
        let path = CGMutablePath(), band = band(caliper)
        path.addRect(CGRect(x: band.minX, y: 0, width: band.width, height: 1))
        path.addRect(CGRect(x: band.minX, y: band.maxY - 1, width: band.width, height: 1))
        for (jaw, grip) in stands(caliper) {
            path.addRect(CGRect(x: jaw - 1, y: 0, width: 2, height: band.height))
            path.addRoundedRect(in: CGRect(x: grip - 3, y: 16.5, width: 6, height: 14), cornerWidth: 2, cornerHeight: 2)
        }
        return path
    }

    private static func knurls(_ caliper: GrainCaliper) -> CGPath {
        let path = CGMutablePath()
        for (_, grip) in stands(caliper) {
            path.addRects([21, 23.5, 26].map { CGRect(x: grip - 1, y: $0, width: 2, height: 1) })
        }
        return path
    }

    /// Where the lines selected stand: a needle for one moment, a bracket along the floor for a run.
    private static func needle(of line: SelectedRecordTimeSpan, on axis: SpineAxis) -> (path: CGPath, ends: CGPath?) {
        let path = CGMutablePath()
        let xs = [axis.x(for: line.startNs).rounded(), axis.x(for: line.endNs).rounded()].sorted()
        let (from, to) = (xs[0], xs[1])
        guard to - from >= 3 else {
            path.addRect(CGRect(x: from, y: 16, width: 1, height: 31))
            path.addLines(between: [
                CGPoint(x: from - 2, y: Bench.scaleTop), CGPoint(x: from + 3, y: Bench.scaleTop),
                CGPoint(x: from + 0.5, y: Bench.scaleTop - 3),
            ])
            path.closeSubpath()
            return (path, nil)
        }
        path.addRect(CGRect(x: from, y: 45.5, width: to - from + 1, height: 1.5))
        path.addRects(xs.map { CGRect(x: $0, y: 41, width: 1, height: 6) })
        let ends = CGMutablePath()
        ends.addRects(xs.map { CGRect(x: $0, y: 16, width: 1, height: 31) })
        return (path, ends)
    }

    // MARK: Pointer

    override func mouseMoved(with event: NSEvent) {
        guard drag == nil else { return }
        point(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        guard drag == nil else { return }
        point(at: nil)
    }

    override func mouseDown(with event: NSEvent) {
        guard let model else { return super.mouseDown(with: event) }
        let start = convert(event.locationInWindow, from: nil)
        drag = Drag(
            start: start, grip: model.grip(at: start, on: axis(for: model)), shift: event.modifierFlags.contains(.shift),
            marks: model.marks.map(\.id), x: start.x)
    }

    override func mouseDragged(with event: NSEvent) {
        guard var drag, let model else { return }
        drag.x = convert(event.locationInWindow, from: nil).x
        drag.moved = drag.moved || abs(drag.x - drag.start.x) > 3
        if drag.moved {
            drag.receipt = model.receipt(dragging: drag.grip, from: drag.start.x, to: drag.x, on: axis(for: model))
        }
        self.drag = drag
        guard drag.moved else { return }
        cursor(for: drag.grip, held: true).set()
        if let receipt = drag.receipt {
            let start = receipt.from.map { "#\($0)" } ?? "start"
            say(OpticalSpineReadout(title: "Receipt", value: "\(start) → #\(receipt.to)", isClay: true))
        }
        placeOverlays()
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag, let model else { return }
        self.drag = nil
        if drag.moved {
            if let receipt = drag.receipt { onOpenReceipt?(receipt) }
        } else {
            press(at: drag.start, shift: drag.shift, in: model)
        }
        let end = convert(event.locationInWindow, from: nil)
        point(at: bounds.contains(end) ? end : nil)
    }

    /// A press on a checkpoint opens its receipt, one on a stratum the record at that moment.
    private func press(at place: CGPoint, shift: Bool, in model: OpticalSpineModel) {
        let axis = axis(for: model)
        if place.y < Bench.strataTop {
            guard let mark = model.mark(under: place, on: axis) else { return }
            if let receipt = model.receipt(pressing: mark, at: place.x, shift: shift, on: axis) { onOpenReceipt?(receipt) }
        } else if let stratum = Self.stratum(at: place.y) {
            onJump?(stratum, axis.shownTime(at: place.x))
        }
    }

    private static func stratum(at y: CGFloat) -> Int? {
        guard y >= Bench.strataTop, y < Bench.scaleTop else { return nil }
        return min(Bench.strataCount - 1, Int((y - Bench.strataTop) / Bench.stratumPitch))
    }

    /// Moves the reticle to `place`, or takes it off the bench, and says what is there.
    private func point(at place: CGPoint?) {
        pointer = place
        if let place, let model {
            let axis = axis(for: model)
            say(reading(at: place, in: model, on: axis))
            let grip = model.grip(at: place, on: axis)
            (grip == .sweep && model.mark(under: place, on: axis) != nil ? .pointingHand : cursor(for: grip, held: false)).set()
        } else {
            say(nil)
            NSCursor.arrow.set()
        }
        placeOverlays()
    }

    private func reading(at place: CGPoint, in model: OpticalSpineModel, on axis: SpineAxis) -> OpticalSpineReadout {
        if let mark = model.mark(under: place, on: axis) {
            let value = "#\(mark.id) · \(WorkbenchFormat.hourMinute(ns: mark.createdAtNs))"
            return .at(mark.createdAtNs, title: "Checkpoint", value: value)
        }
        let time = axis.shownTime(at: place.x)
        let title = Self.stratum(at: place.y).map { DesignCopy.strata[$0] }
            ?? (place.y < Bench.strataTop ? "Rail" : (model.lineage.last { time >= $0.startNs } ?? model.lineage.first)?.name)
        return .at(time, title: title ?? "", value: WorkbenchFormat.clock(ns: time))
    }

    private func say(_ next: OpticalSpineReadout?) {
        guard next != readout else { return }
        readout = next
        onReadout?(next)
    }

    private func cursor(for grip: GrainCaliperHit, held: Bool) -> NSCursor {
        switch grip {
        case .a, .b: .columnResize
        case .slide: held ? .closedHand : .openHand
        case .sweep: .crosshair
        }
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        hasKeys = super.becomeFirstResponder()
        return hasKeys
    }

    override func resignFirstResponder() -> Bool {
        hasKeys = !super.resignFirstResponder()
        return !hasKeys
    }

    override func keyDown(with event: NSEvent) {
        if drag != nil {
            // A drag holds the keys: none may change what is under it.
            if event.keyCode == Key.escape { giveUpDrag() }
            return
        }
        guard event.keyCode == Key.left || event.keyCode == Key.right,
              event.modifierFlags.isDisjoint(with: [.command, .control]), let model, let receipt = model.activeSpan
        else { return super.keyDown(with: event) }
        let end: WorkspaceShortcut.NudgeTarget =
            event.modifierFlags.contains(.shift) ? .end : event.modifierFlags.contains(.option) ? .start : .both
        if let next = model.way.nudged(receipt, end, by: event.keyCode == Key.left ? -1 : 1) { onOpenReceipt?(next) }
    }

    private enum Key {
        static let escape: UInt16 = 53, left: UInt16 = 123, right: UInt16 = 124
    }

    private func giveUpDrag() {
        drag = nil
        point(at: nil)
    }

    @objc private func focusShownChanged() { placeOverlays() }

    // MARK: Live end and lifecycle

    private var isSeen: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        return window.occlusionState.contains(.visible)
    }

    /// Draws the bench of a live computer again once its end has moved a whole point, for as long as it
    /// is seen.
    private func scheduleRefresh() {
        refresh?.cancel()
        refresh = nil
        guard let model, model.isLive, isSeen, bounds.width > 16 else { return }
        let seconds = min(
            max(axis(for: model).nanosecondsPerPoint / 1_000_000_000, GrainBenchClock.minimumSeconds), GrainBenchClock.maximumSeconds)
        refresh = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
            self?.catchUp()
        }
    }

    private func catchUp() {
        if model?.isLive == true, isSeen {
            liveNowNs = clock()
            render()
        }
        scheduleRefresh()
    }

    @objc private func contrastChanged() { render() }
    @objc private func occlusionChanged() { catchUp() }

    override func setFrameSize(_ size: NSSize) {
        let isNew = size != frame.size
        super.setFrameSize(size)
        guard isNew else { return }
        render()
        scheduleRefresh()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        render()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        render()
    }

    override func viewWillMove(toWindow next: NSWindow?) {
        super.viewWillMove(toWindow: next)
        let occlusion = NSWindow.didChangeOcclusionStateNotification
        NotificationCenter.default.removeObserver(self, name: occlusion, object: nil)
        if let next {
            NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged), name: occlusion, object: next)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        render()
        scheduleRefresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        catchUp()
    }
}

// MARK: - Receipts under the pointer

/// What the pointer takes hold of and opens on the bench: always a receipt the engine can make, so what
/// a drag shows is what it opens.
extension OpticalSpineModel {
    /// The caliper under `place`, the receipt between them, or the bench. `a` is the caliper of the
    /// receipt's start and `b` that of its end, wherever a clock set back put them.
    fileprivate func grip(at place: CGPoint, on axis: SpineAxis) -> GrainCaliperHit {
        let ends = calipers(of: activeSpan, on: axis)
        let grip = GrainCaliperHit.hit(x: place.x, caliper: ends.map { GrainCaliper(a: $0.xa, b: $0.xb) })
        switch grip {
        case .a, .b: return ends.map { $0.xa > $0.xb } == true ? (grip == .a ? .b : .a) : grip
        case .slide: return place.y < DesignGeometry.GrainBench.scaleTop ? .slide : .sweep
        case .sweep: return .sweep
        }
    }

    /// The checkpoint on the rail within 5 points of `place`, the later of two as near.
    fileprivate func mark(under place: CGPoint, on axis: SpineAxis) -> OpticalSpineMark? {
        guard place.y < DesignGeometry.GrainBench.strataTop else { return nil }
        return nearest(to: place.x, among: marks.reversed(), on: axis)
            .flatMap { abs(axis.x(for: $0.createdAtNs) - place.x) <= 5 ? $0 : nil }
    }

    private func nearest(to x: CGFloat, among marks: [OpticalSpineMark], on axis: SpineAxis) -> OpticalSpineMark? {
        marks.min { abs(axis.x(for: $0.createdAtNs) - x) < abs(axis.x(for: $1.createdAtNs) - x) }
    }

    /// The receipt to `end` from the start of the one shown, or from where the engine begins it.
    private func receipt(movingEndTo end: UInt64) -> ReceiptSpan? {
        guard let start = activeSpan?.from else { return receipt(endingAt: end) }
        return receipt(from: start, to: end)
    }

    /// The receipt that ends at `end`, from the checkpoint nearest to `x` of those it can begin at.
    private func receipt(startingNear x: CGFloat, to end: UInt64, on axis: SpineAxis) -> ReceiptSpan? {
        let starts = Set(way.way(to: end))
        return nearest(to: x, among: marks.filter { starts.contains($0.id) }, on: axis).map { ReceiptSpan(from: $0.id, to: end) }
    }

    fileprivate func receipt(dragging grip: GrainCaliperHit, from x0: CGFloat, to x: CGFloat, on axis: SpineAxis) -> ReceiptSpan? {
        let own = marks.filter(\.isOwn)
        guard grip != .sweep else {
            guard let end = nearest(to: max(x0, x), among: own, on: axis)?.id else { return nil }
            return receipt(startingNear: min(x0, x), to: end, on: axis) ?? receipt(endingAt: end)
        }
        guard let shown = activeSpan else { return nil }
        switch grip {
        case .a:
            return receipt(startingNear: x, to: shown.to, on: axis) ?? shown
        case .b:
            // An end the start is not on the way to brings the start back with it.
            let ends = own.filter { receipt(movingEndTo: $0.id) != nil }
            return nearest(to: x, among: ends, on: axis).flatMap { receipt(movingEndTo: $0.id) } ?? shown
        case .slide, .sweep:
            // As long as it was, in checkpoints on the way.
            guard let ends = calipers(of: shown, on: axis),
                  let end = nearest(to: ends.xb + x - x0, among: own, on: axis),
                  let old = own.firstIndex(where: { $0.id == shown.to }), let new = own.firstIndex(of: end), new != old,
                  let moved = way.nudged(shown, .both, by: new - old)
            else { return shown }
            return moved.from == nil ? receipt(endingAt: moved.to) : moved
        }
    }

    /// The receipt a press on `mark` opens: the one that ends there, or, on a computer this one was
    /// forked from, the one that begins there. With Shift the nearer end of the receipt shown moves to it.
    fileprivate func receipt(pressing mark: OpticalSpineMark, at x: CGFloat, shift: Bool, on axis: SpineAxis) -> ReceiptSpan? {
        if shift, let shown = activeSpan, let ends = calipers(of: shown, on: axis) {
            if abs(x - ends.xa) < abs(x - ends.xb) { return receipt(from: mark.id, to: shown.to) }
            return mark.isOwn ? receipt(movingEndTo: mark.id) : nil
        }
        if mark.isOwn { return receipt(endingAt: mark.id) }
        return (activeSpan?.to ?? marks.first(where: \.isOwn)?.id).flatMap { receipt(from: mark.id, to: $0) }
    }
}

// MARK: - Chrome

/// What lies over the strata: the rail with its gaps, its damage and its checkpoints, the marks of
/// refused hosts and unreadable lines, and the scale under them. Two equal ones are one image.
private struct SpineChrome: Equatable {
    let axis: SpineAxis
    let lineage: [OpticalSpineSegment]
    let marks: [OpticalSpineMark]
    /// The checkpoints at the two ends of the receipt shown.
    let from: UInt64?
    let to: UInt64?
    /// Where lines are missing, left to right.
    let gaps: [CGFloat]
    let refused: [CGFloat]
    let unreadable: [CGFloat]
    let controls: [CGFloat]
    /// Where the recorder fell behind, and where the record is damaged from.
    let behindFrom: CGFloat?
    let damagedFrom: CGFloat?
    let palette: Palette
    let scale: CGFloat

    private typealias Bench = DesignGeometry.GrainBench
    private static let railY = Bench.railBaseline

    init(_ model: OpticalSpineModel, columns: GrainBenchColumns, axis: SpineAxis, palette: Palette, scale: CGFloat) {
        func places(_ held: [Bool]) -> [CGFloat] {
            zip(columns.xs, held).filter(\.1).map { $0.0.rounded(.down) }
        }
        self.axis = axis
        lineage = model.lineage
        marks = model.marks
        from = model.calipers(of: model.activeSpan, on: axis)?.from
        to = model.activeSpan?.to
        gaps = model.gapTimesNs.map(axis.x(for:)).sorted()
        refused = places(columns.denied)
        unreadable = places(columns.unreadable)
        controls = places(columns.control)
        behindFrom = model.recorderBehind ? model.recorderBehindFromNs.map { max(axis.startX, axis.x(for: $0)) } : nil
        damagedFrom = model.verifyFailTimeNs.map { max(axis.startX, axis.x(for: $0)).rounded() }
        self.palette = palette
        self.scale = scale
    }

    func image() -> CGImage? {
        .raster(width: axis.width, height: Bench.height, scale: scale) { ctx in
            drawGrainMarks(in: ctx)
            drawRail(in: ctx)
            drawGaps(in: ctx)
            drawDamage(in: ctx)
            ctx.fill(forks.map { CGRect(x: $0, y: 0, width: 1, height: Bench.height) }, palette.swatch(.line2))
            for mark in marks { draw(mark, in: ctx) }
            drawNumbers(in: ctx)
            drawScale(in: ctx)
        }
    }

    private func x(_ timeNs: Int64) -> CGFloat { axis.x(for: timeNs).rounded() }

    /// Where each computer that was forked from the one before it starts.
    private var forks: [CGFloat] { lineage.dropFirst().map { x($0.startNs) } }

    /// A strip of the rail, one point thick.
    private func rail(_ from: CGFloat, _ to: CGFloat) -> CGRect {
        CGRect(x: from, y: Self.railY, width: max(0, to - from), height: 1)
    }

    /// A refused host is a carmine `=` in the Host stratum, at full strength under every lens, an
    /// unreadable line a hollow tick in the Report one, and a control line a short tick under the rail.
    private func drawGrainMarks(in ctx: CGContext) {
        let host = Bench.strataTop + 3.5 * Bench.stratumPitch
        ctx.fill(refused.flatMap { x in [-1.5, 0.5].map { CGRect(x: x - 1, y: host + $0, width: 3, height: 1) } }, palette.swatch(.carmine))
        ctx.setStrokeColor(palette.swatch(.ink2).opacity(0.95).cgColor)
        ctx.setLineWidth(1)
        for x in unreadable { ctx.stroke(CGRect(x: x - 0.5, y: 41.5, width: 2, height: 4)) }
        ctx.fill(controls.map { CGRect(x: $0, y: 12, width: 1, height: 4) }, palette.swatch(.ink3).opacity(0.9))
    }

    /// The rail, broken 3 points either side of each gap, and in amber dashes from where the recorder
    /// is behind.
    private func drawRail(in ctx: CGContext) {
        var from = axis.startX
        var strips: [CGRect] = []
        for gap in gaps {
            strips.append(rail(from, gap - 3))
            from = max(from, gap + 3)
        }
        strips.append(rail(from, axis.endX))
        ctx.fill(strips.filter { $0.width > 0 }, palette.swatch(.ink3).opacity(0.7))
        guard let behindFrom, behindFrom < axis.endX else { return }
        dash(from: behindFrom, every: 3, .amber, in: ctx)
    }

    /// Takes the rail off from `from` to its end and dashes it there instead, 2 points in each `step`.
    private func dash(from: CGFloat, every step: CGFloat, _ token: Palette.Token, in ctx: CGContext) {
        ctx.clear(rail(from, axis.endX.rounded(.up)))
        let dashes = stride(from: from.rounded(), to: axis.endX, by: step).map { rail($0, min($0 + 2, axis.endX)) }
        ctx.fill(dashes, palette.swatch(token))
    }

    /// Amber caps where the rail breaks, and a dashed curtain down through the strata.
    private func drawGaps(in ctx: CGContext) {
        let curtain = stride(from: 0, to: Bench.scaleTop, by: 4)
        ctx.fill(gaps.flatMap { gap in
            [rail(gap - 3, gap - 1), rail(gap + 1, gap + 3)]
                + curtain.map { CGRect(x: gap.rounded(), y: $0, width: 1, height: min(2, Bench.scaleTop - $0)) }
        }, palette.swatch(.amber))
    }

    /// A record that failed its check holds nothing sure from the damaged line on: a carmine tack where
    /// it is, and the rail in carmine from there up to now.
    private func drawDamage(in ctx: CGContext) {
        guard let damagedFrom else { return }
        dash(from: damagedFrom, every: 4, .carmine, in: ctx)
        ctx.fill([CGRect(x: damagedFrom - 1, y: 0, width: 2, height: Self.railY)], palette.swatch(.carmine))
        ctx.addLines(between: [
            CGPoint(x: damagedFrom - 3.5, y: 0), CGPoint(x: damagedFrom + 3.5, y: 0), CGPoint(x: damagedFrom, y: 4),
        ])
        ctx.fillPath()
    }

    /// A checkpoint: a tall stem when asked for, a short one when scheduled, a ring when taken before a
    /// restore or a drop. One of a computer this one was forked from is fainter.
    private func draw(_ mark: OpticalSpineMark, in ctx: CGContext) {
        let x = x(mark.createdAtNs), alpha = mark.isOwn ? 1.0 : 0.55
        switch mark.trigger {
        case .asked:
            ctx.fill([CGRect(x: x - 1, y: 2, width: 2, height: 9)], palette.swatch(.ink).opacity(alpha))
        case .scheduled:
            ctx.fill([CGRect(x: x, y: 6, width: 1, height: 5)], palette.swatch(.ink2).opacity(alpha))
        case .beforeRestore, .beforeDrop:
            ctx.setStrokeColor(palette.swatch(.ink2).opacity(alpha).cgColor)
            ctx.setLineWidth(1)
            ctx.strokeEllipse(in: CGRect(x: x - 2.5, y: 4.5, width: 6, height: 6))
        }
    }

    /// The checkpoints' numbers along the rail, each on the side of its stem that has room. With too
    /// little room for all, the receipt's ends come first, then the checkpoints asked for.
    private func drawNumbers(in ctx: CGContext) {
        /// What a number stays clear of; the stem of its own checkpoint does not count.
        struct Obstacle { let a, b: CGFloat; var owner: UInt64? }
        var obstacles = marks.map { mark in
            let x = x(mark.createdAtNs)
            return mark.isRing ? Obstacle(a: x - 3, b: x + 4, owner: mark.id) : Obstacle(a: x - 1.5, b: x + 1.5, owner: mark.id)
        }
        obstacles += forks.map { Obstacle(a: $0 - 1, b: $0 + 1) }
        obstacles += gaps.map { Obstacle(a: $0 - 3, b: $0 + 3) }
        if let damagedFrom { obstacles.append(Obstacle(a: damagedFrom - 4, b: damagedFrom + 4)) }

        func isEnd(_ mark: OpticalSpineMark) -> Bool { mark.id == from || mark.id == to }
        func rank(_ mark: OpticalSpineMark) -> Int {
            isEnd(mark) ? 0 : mark.trigger == .asked ? 1 : mark.isRing ? 2 : 3
        }
        let font = RavineFonts.monoNSFont(size: 9.5, weight: .medium)
        var placed: [Obstacle] = []
        // Of two as important, the later first.
        for mark in marks.sorted(by: { (rank($0), $1.createdAtNs) < (rank($1), $0.createdAtNs) }) {
            let x = x(mark.createdAtNs)
            let label = CanvasLabel("#\(mark.id)", font)
            // The number at either end of the receipt goes inside the receipt when it fits there.
            let offset: CGFloat = isEnd(mark) ? 4 : mark.isRing ? 6 : 3
            let right = x + offset, left = x - offset - label.width
            guard let a = (mark.id == to ? [left, right] : [right, left]).first(where: { a in
                let b = a + label.width
                return a >= 2 && b <= axis.width - 2 && !placed.contains { a < $0.b + 6 && b > $0.a - 6 }
                    && !obstacles.contains { $0.owner != mark.id && a < $0.b + 1 && b > $0.a - 1 }
            }) else { continue }
            placed.append(Obstacle(a: a, b: a + label.width))
            label.draw(in: ctx, x: a, baseline: 9.5, palette.swatch(isEnd(mark) ? .clay : mark.isOwn ? .ink2 : .ink3))
        }
    }

    /// The strip under the strata: the name of each computer where it starts, then as many ticks of the
    /// clock as fit between them.
    private func drawScale(in ctx: CGContext) {
        let nameFont = RavineFonts.nsFont(size: 9.5, weight: .medium)
        var taken = forks.map { (a: $0 - 3, b: $0 + 3) }
        for segment in lineage {
            let x = max(2, axis.x(for: segment.startNs) + 4)
            let label = CanvasLabel(segment.name, nameFont)
            guard x + label.width <= axis.width - 2 else { continue }
            label.draw(in: ctx, x: x, baseline: 56, palette.swatch(segment.isOwn ? .ink2 : .ink3))
            taken.append((x - 6, x + label.width + 6))
        }
        let tickFont = RavineFonts.monoNSFont(size: 9)
        for tick in axis.ticks() {
            let x = x(tick.ns)
            let label = CanvasLabel(tick.text, tickFont)
            let a = x - label.width / 2, b = x + label.width / 2
            guard a >= 2, b <= axis.width - 2, !taken.contains(where: { a < $0.b && b > $0.a }) else { continue }
            ctx.fill([CGRect(x: x, y: Bench.scaleTop, width: 1, height: 1.5)], palette.swatch(.ink3).opacity(0.45))
            label.draw(in: ctx, x: a, baseline: 56.5, palette.swatch(.ink3))
            taken.append((a - 4, b + 4))
        }
    }
}
