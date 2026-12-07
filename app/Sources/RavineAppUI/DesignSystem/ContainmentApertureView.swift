import AppKit
import Observation
import QuartzCore
import SwiftUI

/// A computer's Containment Aperture in SwiftUI, drawn by `ApertureNSView`.
///
/// It draws no frame at rest. A display link runs only while an arrival pulses
/// (`DesignGeometry.Aperture.pulseSeconds`), a refused host flashes on the gate
/// (`denialFlashSeconds`) or the computer is between two states, and only while the window is
/// visible and Reduce Motion is off; it stops the moment the motion ends.
///
/// With `opensPreview`, pointing at the aperture for `hoverOpenDelaySeconds` opens its chamber
/// in a popover, which closes `hoverCloseGraceSeconds` after the pointer leaves both; a click
/// pins the popover open until a click elsewhere.
struct ContainmentApertureView: NSViewRepresentable {
    let model: ApertureModel
    var size: CGFloat
    /// Changes each time a line arrives, to pulse `pulseStratum` (0 models, 1 tools, 2 files).
    var pulseToken: Int = 0
    var pulseStratum: Int?
    /// Changes each time the boundary refuses a host, to flash the gate.
    var denialToken: Int = 0
    var highlightKind: ApertureParticleKind?
    var highlightSeq: UInt64?
    /// Opens the chamber in a popover on hover and on click.
    var opensPreview: Bool = false
    /// Takes the pointer over particles: hover reports the particle, a click opens its line.
    var isInteractive: Bool = false
    var onJumpToLine: (@MainActor (UInt64) -> Void)?
    var onFilterKind: (@MainActor (ApertureParticleKind) -> Void)?
    var onHoverParticle: (@MainActor (ApertureParticleHit?) -> Void)?

    func makeNSView(context: Context) -> ApertureNSView {
        let view = ApertureNSView(size: size)
        update(view, context: context, isNew: true)
        return view
    }

    func updateNSView(_ view: ApertureNSView, context: Context) {
        update(view, context: context, isNew: false)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ApertureNSView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }

    static func dismantleNSView(_ view: ApertureNSView, coordinator: ()) {
        view.tearDown()
    }

    private func update(_ view: ApertureNSView, context: Context, isNew: Bool) {
        view.side = size
        view.palette = context.environment.palette
        view.reduceMotion = context.environment.accessibilityReduceMotion
        view.highlightKind = highlightKind
        view.highlightSeq = highlightSeq
        view.opensPreview = opensPreview
        view.isInteractive = isInteractive
        view.onJumpToLine = onJumpToLine
        view.onFilterKind = onFilterKind
        view.onHoverParticle = onHoverParticle
        view.apply(model: model, pulseToken: pulseToken, pulseStratum: pulseStratum, denialToken: denialToken, isNew: isNew)
    }
}

/// Draws one aperture with `ApertureRenderer` and runs its few moments of motion.
@MainActor
final class ApertureNSView: NSView, NSPopoverDelegate {
    var side: CGFloat {
        didSet { if side != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } }
    }

    /// The palette of the SwiftUI environment. Without one the palette follows the view's
    /// appearance and the Mac's Increase Contrast setting.
    var palette: Palette? {
        didSet {
            if palette != oldValue {
                if let palette { popoverBox?.palette = palette }
                needsDisplay = true
            }
        }
    }

    var reduceMotion = false {
        didSet { if reduceMotion != oldValue { updateMotion() } }
    }

    var highlightKind: ApertureParticleKind? {
        didSet { if highlightKind != oldValue { needsDisplay = true } }
    }

    var highlightSeq: UInt64? {
        didSet { if highlightSeq != oldValue { needsDisplay = true } }
    }

    var opensPreview = false {
        didSet { if opensPreview != oldValue { updateTracking() } }
    }

    var isInteractive = false {
        didSet { if isInteractive != oldValue { updateTracking() } }
    }

    var onJumpToLine: (@MainActor (UInt64) -> Void)?
    var onFilterKind: (@MainActor (ApertureParticleKind) -> Void)?
    var onHoverParticle: (@MainActor (ApertureParticleHit?) -> Void)?

    private(set) var model: ApertureModel?
    /// The particles of the last frame, for the pointer.
    private(set) var lastHits: [ApertureParticleHit] = []
    private var hoveredSeq: UInt64?

    // Motion
    private var pulseToken: Int?
    private var denialToken: Int?
    private var pulseStratum: Int?
    private var pulseStart: CFTimeInterval?
    private var flashStart: CFTimeInterval?
    nonisolated(unsafe) private var link: CADisplayLink?
    /// The number of frames drawn by the display link, for tests and traces.
    private(set) var animatedFrameCount = 0
    var isAnimating: Bool { link != nil }

    // Preview
    private var tracking: NSTrackingArea?
    nonisolated(unsafe) private var openTask: Task<Void, Never>?
    nonisolated(unsafe) private var closeTask: Task<Void, Never>?
    private var popover: NSPopover?
    private var popoverBox: AperturePopoverBox?
    private var isPinned = false
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(size: CGFloat) {
        side = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.needsDisplay = true
                self?.updateMotion()
            }
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        link?.invalidate()
        openTask?.cancel()
        closeTask?.cancel()
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        NotificationCenter.default.removeObserver(self)
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    /// Takes a new model, and starts the pulse or the flash when their token changed since the
    /// last update. The first update only records the tokens: an aperture that appears does not
    /// replay what happened before it was shown.
    func apply(model: ApertureModel, pulseToken: Int, pulseStratum: Int?, denialToken: Int, isNew: Bool) {
        let now = CACurrentMediaTime()
        if model.isReceipt {
            pulseStart = nil
            flashStart = nil
            self.pulseStratum = nil
        } else {
            if let old = self.pulseToken, pulseToken != 0, let pulseStratum, old != pulseToken {
                pulseStart = now
                self.pulseStratum = pulseStratum
            }
            if let old = self.denialToken, denialToken != 0, old != denialToken {
                flashStart = now
            }
        }
        self.pulseToken = pulseToken
        self.denialToken = denialToken
        if model != self.model {
            self.model = model
            popoverBox?.model = model
            needsDisplay = true
            setAccessibilityLabel(Self.spokenText(model))
        }
        if isNew { needsDisplay = true }
        updateMotion()
    }

    /// The aperture in words, for VoiceOver.
    nonisolated static func spokenText(_ model: ApertureModel) -> String {
        let state: String
        switch model.lifecycle {
        case .running: state = DesignCopy.StateWord.running
        case .paused: state = DesignCopy.StateWord.paused
        case .stopped: state = DesignCopy.StateWord.stopped
        case .transitional: state = DesignCopy.StateWord.starting
        case .notObserved: state = DesignCopy.StateWord.notObserved
        }
        var parts = [model.computerName, state, model.boundaryMode.word]
        if model.refusedCount > 0 { parts.append("\(model.refusedCount) refused") }
        if model.hasRecentGap { parts.append(DesignCopy.EpistemicBadge.gap.lowercased()) }
        return parts.joined(separator: ", ")
    }

    func tearDown() {
        stopLink()
        openTask?.cancel()
        closeTask?.cancel()
        popover?.delegate = nil
        popover?.close()
        popover = nil
        popoverBox = nil
        isPinned = false
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Drawing

    var effectivePalette: Palette {
        if let palette { return palette }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return Palette(
            scheme: dark ? .dark : .light,
            highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let model, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let now = CACurrentMediaTime()
        let palette = effectivePalette
        let size = min(bounds.width, bounds.height)
        ctx.saveGState()
        ctx.translateBy(x: (bounds.width - size) / 2, y: (bounds.height - size) / 2)
        lastHits = ApertureRenderer.draw(
            in: ctx, size: size, model: model, palette: palette, isDark: palette.isDark,
            highlightKind: highlightKind, highlightSeq: highlightSeq ?? hoveredSeq,
            pulseStratum: pulseStratum, pulseProgress: progress(since: pulseStart, over: DesignGeometry.Aperture.pulseSeconds, now: now),
            flashProgress: progress(since: flashStart, over: DesignGeometry.Aperture.denialFlashSeconds, now: now),
            spinnerAngle: spinnerAngle(now: now), contextIsFlipped: true)
        ctx.restoreGState()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(occlusionChanged(_:)),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
        } else {
            openTask?.cancel()
            closeTask?.cancel()
            popover?.close()
        }
        updateMotion()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateMotion()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateMotion()
    }

    @objc private func occlusionChanged(_ note: Notification) {
        updateMotion()
        needsDisplay = true
    }

    // MARK: Motion

    private var motionAllowed: Bool {
        !reduceMotion && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var isVisibleOnScreen: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        return window.occlusionState.contains(.visible)
    }

    private func progress(since start: CFTimeInterval?, over duration: Double, now: CFTimeInterval) -> Double {
        guard let start, motionAllowed, duration > 0 else { return 1 }
        return min(1, max(0, (now - start) / duration))
    }

    private func spinnerAngle(now: CFTimeInterval) -> Double {
        guard motionAllowed else { return 0 }
        let period = ApertureRenderer.spinnerPeriod
        return now.truncatingRemainder(dividingBy: period) / period * 360
    }

    /// Whether something moves in the next frame.
    private func needsMotion(now: CFTimeInterval) -> Bool {
        guard motionAllowed, let model, !model.isReceipt else { return false }
        if model.lifecycle == .transitional { return true }
        if pulseStratum != nil, progress(since: pulseStart, over: DesignGeometry.Aperture.pulseSeconds, now: now) < 1 {
            return true
        }
        if progress(since: flashStart, over: DesignGeometry.Aperture.denialFlashSeconds, now: now) < 1 { return true }
        return false
    }

    private func updateMotion() {
        let now = CACurrentMediaTime()
        if needsMotion(now: now) && isVisibleOnScreen {
            startLink()
        } else {
            stopLink()
            // Motion that ended while nothing drew is settled in one last still frame.
            if pulseStart != nil, progress(since: pulseStart, over: DesignGeometry.Aperture.pulseSeconds, now: now) >= 1 {
                pulseStart = nil
                needsDisplay = true
            }
            if flashStart != nil, progress(since: flashStart, over: DesignGeometry.Aperture.denialFlashSeconds, now: now) >= 1 {
                flashStart = nil
                needsDisplay = true
            }
        }
    }

    private func startLink() {
        guard link == nil else { return }
        let link = displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        animatedFrameCount += 1
        needsDisplay = true
        let now = CACurrentMediaTime()
        if !needsMotion(now: now) || !isVisibleOnScreen {
            updateMotion()
        }
    }

    // MARK: Pointer

    private func updateTracking() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = nil
        guard opensPreview || isInteractive else { return }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard opensPreview else { return }
        closeTask?.cancel()
        closeTask = nil
        guard popover?.isShown != true else { return }
        openTask?.cancel()
        openTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(DesignGeometry.Aperture.hoverOpenDelaySeconds))
            guard !Task.isCancelled, let self else { return }
            self.showPopover(pinned: false)
        }
    }

    override func mouseExited(with event: NSEvent) {
        if isInteractive, hoveredSeq != nil {
            hoveredSeq = nil
            needsDisplay = true
            onHoverParticle?(nil)
        }
        guard opensPreview else { return }
        openTask?.cancel()
        openTask = nil
        scheduleClose()
    }

    override func mouseMoved(with event: NSEvent) {
        guard isInteractive else { return }
        let location = convert(event.locationInWindow, from: nil)
        let hit = ApertureParticleHit.nearest(to: offsetIntoSquare(location), in: lastHits)
        if hit?.seq != hoveredSeq {
            hoveredSeq = hit?.seq
            needsDisplay = true
            onHoverParticle?(hit)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if isInteractive {
            let location = convert(event.locationInWindow, from: nil)
            if let hit = ApertureParticleHit.nearest(to: offsetIntoSquare(location), in: lastHits),
               let seq = hit.seq
            {
                onJumpToLine?(seq)
                return
            }
        }
        guard opensPreview else {
            super.mouseDown(with: event)
            return
        }
        openTask?.cancel()
        if popover?.isShown == true && isPinned {
            popover?.close()
        } else {
            showPopover(pinned: true)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard opensPreview else { return false }
        showPopover(pinned: true)
        return true
    }

    private func offsetIntoSquare(_ point: NSPoint) -> CGPoint {
        let size = min(bounds.width, bounds.height)
        return CGPoint(x: point.x - (bounds.width - size) / 2, y: point.y - (bounds.height - size) / 2)
    }

    /// Closes a popover that is not pinned once the pointer has been out of both the aperture
    /// and the popover for the grace period.
    fileprivate func scheduleClose() {
        guard !isPinned else { return }
        closeTask?.cancel()
        closeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(DesignGeometry.Aperture.hoverCloseGraceSeconds))
            guard !Task.isCancelled, let self, !self.isPinned else { return }
            self.popover?.close()
        }
    }

    fileprivate func cancelClose() {
        closeTask?.cancel()
        closeTask = nil
    }

    private func showPopover(pinned: Bool) {
        guard let model, window != nil else { return }
        isPinned = pinned
        let popover = self.popover ?? NSPopover()
        popover.delegate = self
        popover.behavior = pinned ? .transient : .applicationDefined
        popover.animates = motionAllowed
        let box = popoverBox ?? AperturePopoverBox(model: model, palette: effectivePalette)
        box.model = model
        box.palette = effectivePalette
        popoverBox = box
        if popover.contentViewController == nil {
            let content = AperturePopoverContent(
                box: box,
                onJumpToLine: { [weak self] seq in
                    self?.popover?.close()
                    self?.onJumpToLine?(seq)
                },
                onFilterKind: { [weak self] kind in
                    self?.popover?.close()
                    self?.onFilterKind?(kind)
                },
                onPointerInside: { [weak self] inside in
                    if inside { self?.cancelClose() } else { self?.scheduleClose() }
                })
            let host = NSHostingController(rootView: content)
            host.sizingOptions = [.preferredContentSize]
            popover.contentViewController = host
        }
        self.popover = popover
        if !popover.isShown {
            let edge: NSRectEdge = convert(bounds, to: nil).minX < 180 ? .maxX : .maxY
            popover.show(relativeTo: bounds, of: self, preferredEdge: edge)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        isPinned = false
        closeTask?.cancel()
        closeTask = nil
    }
}

/// Live-updating state box shared with an open aperture popover so arrivals refresh it in place.
@MainActor
@Observable
final class AperturePopoverBox {
    var model: ApertureModel
    var palette: Palette

    init(model: ApertureModel, palette: Palette) {
        self.model = model
        self.palette = palette
    }
}

/// The popover of an aperture: the 96pt chamber, the line under the pointer, and one row per
/// kind that filters the record to it.
struct AperturePopoverContent: View {
    let box: AperturePopoverBox
    let onJumpToLine: @MainActor (UInt64) -> Void
    let onFilterKind: @MainActor (ApertureParticleKind) -> Void
    let onPointerInside: @MainActor (Bool) -> Void

    private var model: ApertureModel { box.model }
    private var palette: Palette { box.palette }

    init(
        box: AperturePopoverBox,
        onJumpToLine: @escaping @MainActor (UInt64) -> Void,
        onFilterKind: @escaping @MainActor (ApertureParticleKind) -> Void,
        onPointerInside: @escaping @MainActor (Bool) -> Void
    ) {
        self.box = box
        self.onJumpToLine = onJumpToLine
        self.onFilterKind = onFilterKind
        self.onPointerInside = onPointerInside
    }

    init(
        model: ApertureModel,
        palette: Palette,
        onJumpToLine: @escaping @MainActor (UInt64) -> Void,
        onFilterKind: @escaping @MainActor (ApertureParticleKind) -> Void,
        onPointerInside: @escaping @MainActor (Bool) -> Void
    ) {
        self.init(
            box: AperturePopoverBox(model: model, palette: palette),
            onJumpToLine: onJumpToLine,
            onFilterKind: onFilterKind,
            onPointerInside: onPointerInside
        )
    }

    @State private var hoverKind: ApertureParticleKind?
    @State private var hoverHit: ApertureParticleHit?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ContainmentApertureView(
                    model: model, size: DesignGeometry.Aperture.popoverSize,
                    highlightKind: hoverKind, isInteractive: !model.isReceipt,
                    onJumpToLine: onJumpToLine,
                    onHoverParticle: { hoverHit = $0 })
                    .frame(width: DesignGeometry.Aperture.popoverSize, height: DesignGeometry.Aperture.popoverSize)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.computerName)
                        .font(.ravine(.body, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                    Text(ApertureNSView.spokenText(model).components(separatedBy: ", ").dropFirst().joined(separator: " · "))
                        .font(.ravine(.caption))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(2)
                    if let span = model.receiptSpanText {
                        Text(span)
                            .font(.ravineMono(.caption))
                            .foregroundStyle(palette.ink3)
                    }
                }
            }
            let captionText: String = if !model.isReceipt, let hit = hoverHit {
                hit.text
            } else if model.isReceipt {
                "Proportional span summary"
            } else if model.particles.isEmpty {
                "No recent recorded lines"
            } else {
                "Hover a particle to inspect line"
            }
            Text(captionText)
                .font(.ravineMono(.caption))
                .foregroundStyle(!model.isReceipt && hoverHit != nil ? palette.ink2 : palette.ink3)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 0) {
                ForEach(ApertureParticleKind.allCases, id: \.self) { kind in
                    let count = model.count(of: kind)
                    if count > 0 { row(kind, count: count) }
                }
            }
        }
        .padding(12)
        .frame(width: 292, alignment: .leading)
        .background(palette.e3)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
        .onHover { onPointerInside($0) }
    }

    private func row(_ kind: ApertureParticleKind, count: Int) -> some View {
        Button {
            onFilterKind(kind)
        } label: {
            HStack(spacing: 8) {
                Text(kind.title)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink)
                Spacer(minLength: 8)
                if kind == .host && model.refusedCount > 0 {
                    Text("\(model.refusedCount) refused")
                        .font(.ravineMono(.small, weight: .medium))
                        .foregroundStyle(palette.carmine)
                }
                Text("\(count)")
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink3)
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background {
                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                    .fill(hoverKind == kind ? palette.e4 : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hoverKind = kind } else if hoverKind == kind { hoverKind = nil }
        }
    }
}
