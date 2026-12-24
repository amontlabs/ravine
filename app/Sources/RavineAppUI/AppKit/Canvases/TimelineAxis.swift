import AppKit

/// A moment picked outside the timeline, in History, and the computer it is of.
struct TimelineCrosshair: Equatable {
    var timeNs: Int64
    var computer: UInt64?
}

/// The bar over Overview's lanes: the ticks of their clock, now at the right, and the moment of the
/// crosshair on a Clay pill, which hides the ticks it would cover.
final class TimelineAxisView: NSView {
    private var range = OverviewTimeRange(t0Ns: 0, t1Ns: OverviewTimeRange.hourNs)
    private var recorderBehind = false
    /// The same as the lanes' (`TimelineCanvas.crosshair`).
    var crosshair: TimelineCrosshair? { didSet { if crosshair != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // The lanes under it say what they hold; a clock's scale says nothing more.
        setAccessibilityElement(false)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(contrastChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: TimelineLayout.axisBarHeight)
    }

    func apply(_ range: OverviewTimeRange, recorderBehind: Bool) {
        guard range != self.range || recorderBehind != self.recorderBehind else { return }
        self.range = range
        self.recorderBehind = recorderBehind
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 10 else { return }
        let width = bounds.width, floor = bounds.height
        let palette = palette(or: nil), font = RavineFonts.monoNSFont(size: 10)
        func stands(_ timeNs: Int64) -> CGFloat { range.x(for: timeNs, width: width) }

        let pill = crosshair.map { crosshair in
            let label = CanvasLabel(WorkbenchFormat.moment(ns: crosshair.timeNs), font), x = stands(crosshair.timeNs)
            let left = max(0, min(width - label.width - 10, x - label.width / 2 - 5))
            return (label: label, x: x, frame: CGRect(x: left, y: 4, width: label.width + 10, height: 16))
        }
        func isClear(_ left: CGFloat, _ label: CanvasLabel, by room: CGFloat) -> Bool {
            pill.map { left >= $0.frame.maxX + room || left + label.width <= $0.frame.minX - room } ?? true
        }

        let now = stands(range.t1Ns), ink3 = palette.swatch(.ink3)
        for tick in range.ticks(width: width) {
            let x = stands(tick.ns).rounded(), label = CanvasLabel(tick.text, font)
            ctx.fill([CGRect(x: x, y: floor - 5, width: 1, height: 5)], ink3.opacity(0.7))
            let left = max(4, x - label.width / 2)
            if abs(x - now) >= label.width + 14, isClear(left, label, by: 6) {
                label.draw(in: ctx, x: left, middle: 12, ink3)
            }
        }

        // Now is amber while the recorder is behind it.
        let ink = palette.swatch(recorderBehind ? .amber : .ink)
        let label = CanvasLabel(WorkbenchFormat.hourMinute(ns: range.t1Ns), font)
        let left = min(width - label.width - 2, now - label.width / 2)
        if isClear(left, label, by: 4) { label.draw(in: ctx, x: left, middle: 12, ink.opacity(0.9)) }
        ctx.fill([CGRect(x: now.rounded(), y: floor - 7, width: 1, height: 7)], ink)

        guard let pill else { return }
        let clay = palette.swatch(.clay)
        ctx.setFillColor(clay.cgColor)
        ctx.addPath(CGPath(roundedRect: pill.frame, cornerWidth: 3, cornerHeight: 3, transform: nil))
        ctx.fillPath()
        pill.label.draw(in: ctx, x: pill.frame.minX + 5, middle: 12.5, palette.swatch(.e1))
        // Down to the lanes, where the crosshair goes on.
        ctx.fill([CGRect(x: pill.x.rounded(), y: 20, width: 1, height: floor - 20)], clay)
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    @objc private func contrastChanged() { needsDisplay = true }
}
