import AppKit
import QuartzCore

/// A computer's Containment Aperture at the scale its side asks for (`ApertureScale`): a glyph in the
/// titlebar, three strata in a lane of Overview and in the spine, or the chamber of its preview, where
/// each line of the record is a particle.
///
/// It draws no frame at rest. A display link runs only while a line that arrived pulses, a refused host
/// flashes on the gate or the computer is between two states, and only while the aperture is seen and
/// Reduce Motion is off.
final class ApertureView: NSView {
    let side: CGFloat
    /// Whether pointing at it opens its chamber in a preview, and a press pins the preview open.
    let opensPreview: Bool
    /// Whether its particles are pointed at and pressed.
    var isInteractive = false {
        didSet {
            guard isInteractive != oldValue else { return }
            hovered = nil
            window?.invalidateCursorRects(for: self)
        }
    }
    /// The kind whose particles stand out.
    var highlightKind: ApertureParticleKind? { didSet { if highlightKind != oldValue { needsDisplay = true } } }

    var onHoverParticle: ((ApertureParticleHit?) -> Void)?
    /// A press on a particle, here or in the preview: its line in the record.
    var onJumpToLine: ((UInt64) -> Void)?
    /// A press on a kind in the preview.
    var onFilterKind: ((ApertureParticleKind) -> Void)?

    private(set) var model: ApertureModel?
    /// The particles as last drawn.
    private(set) var hits: [ApertureParticleHit] = []
    private var hovered: ApertureParticleHit? {
        didSet {
            guard hovered != oldValue else { return }
            needsDisplay = true
            onHoverParticle?(hovered)
        }
    }

    private var tokens = (pulse: 0, denial: 0)
    private var pulse: (start: CFTimeInterval, stratum: Int)?
    private var flashStart: CFTimeInterval?
    private var link: CADisplayLink?
    var isAnimating: Bool { link != nil }

    private var preview: AperturePreview?
    /// What opens or closes the preview in a moment.
    private var previewTimer: Task<Void, Never>?

    init(side: CGFloat, opensPreview: Bool = false) {
        self.side = side
        self.opensPreview = opensPreview
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self))
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    /// Shows `model`. A line of `pulseStratum` pulses when `pulseToken` changed and a refused host flashes
    /// when `denialToken` did, but not what happened before this computer was shown here.
    func apply(_ model: ApertureModel, pulseToken: Int = 0, pulseStratum: Int? = nil, denialToken: Int = 0) {
        if model.isReceipt || model.computerId != self.model?.computerId {
            pulse = nil
            flashStart = nil
        } else {
            let now = CACurrentMediaTime()
            if pulseToken != 0, pulseToken != tokens.pulse, let pulseStratum { pulse = (now, pulseStratum) }
            if denialToken != 0, denialToken != tokens.denial { flashStart = now }
        }
        tokens = (pulseToken, denialToken)
        if model != self.model {
            self.model = model
            needsDisplay = true
            setAccessibilityLabel(model.spoken)
            if let hit = hovered, !model.particles.contains(where: { $0.seq == hit.seq && $0.kind == hit.kind }) { hovered = nil }
            preview?.show(model)
        }
        updateMotion()
    }

    // MARK: Drawing

    /// The square it is drawn in, in the middle of its bounds.
    private var square: CGRect {
        let size = min(bounds.width, bounds.height)
        return CGRect(x: (bounds.width - size) / 2, y: (bounds.height - size) / 2, width: size, height: size)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let model, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let now = CACurrentMediaTime(), palette = palette(or: nil)
        let period = ApertureRenderer.spinnerPeriod
        ctx.saveGState()
        ctx.translateBy(x: square.minX, y: square.minY)
        hits = ApertureRenderer.draw(
            in: ctx, size: square.width, model: model, palette: palette, isDark: palette.isDark,
            highlightKind: highlightKind, highlightSeq: hovered?.seq,
            pulseStratum: pulse?.stratum, pulseProgress: progress(since: pulse?.start, over: DesignGeometry.Aperture.pulseSeconds, at: now),
            flashProgress: progress(since: flashStart, over: DesignGeometry.Aperture.denialFlashSeconds, at: now),
            spinnerAngle: model.turns && mayMove ? now.truncatingRemainder(dividingBy: period) / period * 360 : 0,
            contextIsFlipped: true)
        ctx.restoreGState()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        preview?.panel.appearance = effectiveAppearance
    }

    @objc private func displayOptionsChanged() {
        needsDisplay = true
        updateMotion()
    }

    // MARK: Motion

    private var mayMove: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private var isSeen: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        return window.occlusionState.contains(.visible)
    }

    private func progress(since start: CFTimeInterval?, over seconds: Double, at now: CFTimeInterval) -> Double {
        guard let start, mayMove else { return 1 }
        return min(1, max(0, (now - start) / seconds))
    }

    /// Runs the display link while something moves in the next frame. A motion that ended while nothing
    /// was drawn is settled in one last still frame.
    private func updateMotion() {
        let now = CACurrentMediaTime()
        if pulse != nil, progress(since: pulse?.start, over: DesignGeometry.Aperture.pulseSeconds, at: now) >= 1 {
            pulse = nil
            needsDisplay = true
        }
        if flashStart != nil, progress(since: flashStart, over: DesignGeometry.Aperture.denialFlashSeconds, at: now) >= 1 {
            flashStart = nil
            needsDisplay = true
        }
        let moves = pulse != nil || flashStart != nil || (model?.turns == true && mayMove)
        if moves, isSeen {
            guard link == nil else { return }
            link = displayLink(target: self, selector: #selector(step))
            link?.add(to: .main, forMode: .common)
        } else {
            link?.invalidate()
            link = nil
        }
    }

    @objc private func step() {
        needsDisplay = true
        updateMotion()
    }

    // MARK: Pointer

    private func particle(under event: NSEvent) -> ApertureParticleHit? {
        let place = convert(event.locationInWindow, from: nil)
        return .nearest(to: CGPoint(x: place.x - square.minX, y: place.y - square.minY), in: hits)
    }

    override func resetCursorRects() {
        if isInteractive { addCursorRect(bounds, cursor: .crosshair) }
    }

    override func mouseMoved(with event: NSEvent) {
        if isInteractive { hovered = particle(under: event) }
    }

    override func mouseEntered(with event: NSEvent) {
        if opensPreview { pointer(isInside: true) }
    }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
        if opensPreview { pointer(isInside: false) }
    }

    /// The preview's panel never takes the keyboard, so every press in it is a first one.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isInteractive }

    override func mouseDown(with event: NSEvent) {
        if isInteractive, let line = particle(under: event)?.seq {
            onJumpToLine?(line)
        } else if opensPreview {
            if preview?.isPinned == true { closePreview() } else { openPreview(pinned: true) }
        } else {
            super.mouseDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard opensPreview else { return false }
        openPreview(pinned: true)
        return true
    }

    // MARK: Preview

    /// A press gives it the keyboard, so that Escape closes the preview. Tab passes over it.
    override var acceptsFirstResponder: Bool { opensPreview }
    override var canBecomeKeyView: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, closePreview() { return }
        super.keyDown(with: event)
    }

    /// The pointer came over the aperture or its preview, or left them. The preview opens once it rests on
    /// the aperture, and one that is not pinned closes a moment after it left both.
    private func pointer(isInside: Bool) {
        previewTimer?.cancel()
        previewTimer = nil
        guard isInside ? preview == nil : preview?.isPinned == false else { return }
        let seconds = isInside ? DesignGeometry.Aperture.hoverOpenDelaySeconds : DesignGeometry.Aperture.hoverCloseGraceSeconds
        previewTimer = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
            if isInside { self?.openPreview(pinned: false) } else { self?.closePreview() }
        }
    }

    private func openPreview(pinned: Bool) {
        guard let model, let window else { return }
        previewTimer?.cancel()
        if preview == nil {
            preview = AperturePreview(model, beside: self, in: window)
            preview?.chamber.onPointerInside = { [weak self] in self?.pointer(isInside: $0) }
            preview?.chamber.onJumpToLine = { [weak self] line in
                self?.closePreview()
                self?.onJumpToLine?(line)
            }
            preview?.chamber.onFilterKind = { [weak self] kind in
                self?.closePreview()
                self?.onFilterKind?(kind)
            }
        }
        if pinned { preview?.pin { [weak self] in self?.closePreview() } }
    }

    /// Takes the preview away with its views, so that the next one starts with nothing pointed at.
    /// Returns whether there was one: a window that has the Escape of a preview nobody pressed asks first.
    @discardableResult
    func closePreview() -> Bool {
        previewTimer?.cancel()
        previewTimer = nil
        guard let preview else { return false }
        self.preview = nil
        preview.close()
        return true
    }

    // MARK: Lifecycle

    override func viewWillMove(toWindow next: NSWindow?) {
        super.viewWillMove(toWindow: next)
        closePreview()
        for (name, change) in [
            (NSWindow.didChangeOcclusionStateNotification, #selector(occlusionChanged)),
            (NSWindow.didResignKeyNotification, #selector(windowResignedKey)),
        ] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            if let next { NotificationCenter.default.addObserver(self, selector: change, name: name, object: next) }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMotion()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateMotion()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateMotion()
    }

    @objc private func occlusionChanged() { updateMotion() }
    @objc private func windowResignedKey() { closePreview() }
}
