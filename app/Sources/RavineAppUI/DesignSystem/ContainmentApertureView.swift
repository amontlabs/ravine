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
final class ApertureNSView: NSView {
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
        didSet {
            if isInteractive != oldValue {
                updateTracking()
                window?.invalidateCursorRects(for: self)
            }
        }
    }

    var onJumpToLine: (@MainActor (UInt64) -> Void)?
    var onFilterKind: (@MainActor (ApertureParticleKind) -> Void)?
    var onHoverParticle: (@MainActor (ApertureParticleHit?) -> Void)?

    private(set) var model: ApertureModel?
    /// The particles of the last frame, for the pointer.
    private(set) var lastHits: [ApertureParticleHit] = []
    private var hoveredHit: ApertureParticleHit?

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
    private var previewPanel: NSPanel?
    private var popoverController: NSHostingController<AnyView>?
    private var popoverBox: AperturePopoverBox?
    nonisolated(unsafe) private var dismissMonitor: Any?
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
        if let dismissMonitor { NSEvent.removeMonitor(dismissMonitor) }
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
        let state: String = model.stateWord ?? {
            switch model.lifecycle {
            case .running: DesignCopy.StateWord.running
            case .paused: DesignCopy.StateWord.paused
            case .stopped: DesignCopy.StateWord.stopped
            case .transitional: DesignCopy.StateWord.starting
            case .notObserved: DesignCopy.StateWord.notObserved
            }
        }()
        var parts = [model.computerName, state, model.boundaryMode.word]
        if model.refusedCount > 0 { parts.append("\(model.refusedCount) refused") }
        if model.hasRecentGap { parts.append(DesignCopy.EpistemicBadge.gap.lowercased()) }
        return parts.joined(separator: ", ")
    }

    func tearDown() {
        stopLink()
        openTask?.cancel()
        closeTask?.cancel()
        closePreview(destroy: true)
        popoverBox = nil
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
            highlightKind: highlightKind, highlightSeq: highlightSeq ?? hoveredHit?.seq,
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
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(occlusionChanged(_:)),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowResignedKey(_:)),
                name: NSWindow.didResignKeyNotification, object: window)
        } else {
            openTask?.cancel()
            closeTask?.cancel()
            closePreview()
        }
        updateMotion()
    }

    @objc private func windowResignedKey(_ note: Notification) {
        closePreview()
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
        guard previewPanel?.isVisible != true else { return }
        openTask?.cancel()
        openTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(DesignGeometry.Aperture.hoverOpenDelaySeconds))
            guard !Task.isCancelled, let self else { return }
            self.showPopover(pinned: false)
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isInteractive {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    override func mouseExited(with event: NSEvent) {
        if isInteractive, hoveredHit != nil {
            hoveredHit = nil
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
        if hit != hoveredHit {
            hoveredHit = hit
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
        if previewPanel?.isVisible == true && isPinned {
            closePreview()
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

    /// Closes a preview panel that is not pinned once the pointer has been out of both the
    /// aperture and the preview for the grace period.
    fileprivate func scheduleClose() {
        guard !isPinned else { return }
        closeTask?.cancel()
        closeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(DesignGeometry.Aperture.hoverCloseGraceSeconds))
            guard !Task.isCancelled, let self, !self.isPinned else { return }
            self.closePreview()
        }
    }

    fileprivate func cancelClose() {
        closeTask?.cancel()
        closeTask = nil
    }

    private static let previewShadowBleed: CGFloat = 18

    private func closePreview(destroy: Bool = false) {
        isPinned = false
        closeTask?.cancel()
        closeTask = nil
        if let dismissMonitor {
            NSEvent.removeMonitor(dismissMonitor)
            self.dismissMonitor = nil
        }
        if let panel = previewPanel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            if destroy {
                panel.close()
                previewPanel = nil
                popoverController = nil
            }
        }
    }

    /// Presents the 96pt chamber preview as a borderless child `NSPanel` clamped strictly inside
    /// the parent window's bounds (`placeMenu` in `design/workbench/index.html:3019-3027`),
    /// reusing one `NSHostingController` across hovers so opening a preview allocates no view tree.
    private func showPopover(pinned: Bool) {
        guard let model, let window else { return }
        isPinned = pinned
        let box = popoverBox ?? AperturePopoverBox(model: model, palette: effectivePalette)
        box.model = model
        box.palette = effectivePalette
        popoverBox = box

        if let existing = previewPanel, existing.isVisible {
            positionPreviewPanel(existing, in: window)
            return
        }

        let bleed = Self.previewShadowBleed
        let controller: NSHostingController<AnyView>
        if let existing = popoverController {
            controller = existing
        } else {
            let content = AperturePopoverContent(
                box: box,
                onJumpToLine: { [weak self] seq in
                    self?.closePreview()
                    self?.onJumpToLine?(seq)
                },
                onFilterKind: { [weak self] kind in
                    self?.closePreview()
                    self?.onFilterKind?(kind)
                },
                onPointerInside: { [weak self] inside in
                    if inside { self?.cancelClose() } else { self?.scheduleClose() }
                })
                .padding(bleed)
            let created = NSHostingController(rootView: AnyView(content))
            popoverController = created
            controller = created
        }

        let fit = controller.view.fittingSize
        controller.view.frame = NSRect(origin: .zero, size: fit)

        let panel: NSPanel
        if let existing = previewPanel {
            panel = existing
        } else {
            let created = NSPanel(
                contentRect: NSRect(origin: .zero, size: fit),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false)
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false
            created.isReleasedWhenClosed = false
            created.hidesOnDeactivate = true
            created.contentViewController = controller
            created.setAccessibilityIdentifier("ravine.aperture.preview")
            previewPanel = created
            panel = created
        }
        panel.level = window.level
        positionPreviewPanel(panel, in: window)
        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        installDismissMonitor()
    }

    private func positionPreviewPanel(_ panel: NSPanel, in window: NSWindow) {
        let bleed = Self.previewShadowBleed
        let fit = panel.contentView?.fittingSize ?? panel.frame.size
        let cardW = max(1, fit.width - 2 * bleed)
        let cardH = max(1, fit.height - 2 * bleed)

        let anchorScreen = window.convertToScreen(convert(bounds, to: nil))
        let winFrame = window.frame
        let margin: CGFloat = 8

        let cardLeft = min(max(anchorScreen.minX, winFrame.minX + margin), winFrame.maxX - cardW - margin)
        let belowBottom = anchorScreen.minY - 4 - cardH
        let cardBottom: CGFloat
        if belowBottom >= winFrame.minY + margin {
            cardBottom = belowBottom
        } else {
            let maxBottom = winFrame.maxY - cardH - margin
            cardBottom = max(winFrame.minY + margin, min(anchorScreen.maxY + 4, maxBottom))
        }
        panel.setFrame(
            NSRect(
                x: (cardLeft - bleed).rounded(),
                y: (cardBottom - bleed).rounded(),
                width: fit.width,
                height: fit.height),
            display: true)
    }

    private func installDismissMonitor() {
        if let dismissMonitor { NSEvent.removeMonitor(dismissMonitor) }
        dismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            let isKeyDown = event.type == .keyDown
            let keyCode = event.keyCode
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, let panel = self.previewPanel, panel.isVisible else { return false }
                if isKeyDown {
                    if keyCode == 53 {
                        self.closePreview()
                        return true
                    }
                    return false
                }
                let screenPoint = NSEvent.mouseLocation
                let cardRect = panel.frame.insetBy(dx: Self.previewShadowBleed, dy: Self.previewShadowBleed)
                if cardRect.contains(screenPoint) {
                    return false
                }
                if let window = self.window {
                    let anchorRect = window.convertToScreen(self.convert(self.bounds, to: nil))
                    if anchorRect.contains(screenPoint) {
                        return false
                    }
                }
                self.closePreview()
                return false
            }
            return consumed ? nil : event
        }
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
        let interactive = model.lifecycle == .running || model.isReceipt
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                ContainmentApertureView(
                    model: model, size: DesignGeometry.Aperture.popoverSize,
                    highlightKind: hoverKind, isInteractive: interactive,
                    onJumpToLine: onJumpToLine,
                    onHoverParticle: { hoverHit = $0 })
                    .frame(width: DesignGeometry.Aperture.popoverSize, height: DesignGeometry.Aperture.popoverSize)
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.computerName)
                        .font(.ravine(.body, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(subtitleLine)
                        .font(RavineFonts.monoFont(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.top, 3)
                    Text(windowCaption)
                        .font(RavineFonts.font(size: 11.5))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if interactive {
                let captionText: String = if let hit = hoverHit {
                    hit.text
                } else if model.particles.isEmpty {
                    "No recent recorded lines"
                } else {
                    "Hover a particle to inspect line"
                }
                HStack(spacing: 0) {
                    Text(captionText)
                        .font(hoverHit != nil ? RavineFonts.monoFont(size: 11, weight: .medium) : RavineFonts.font(size: 11))
                        .foregroundStyle(hoverHit != nil ? palette.ink : palette.ink3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(minHeight: 26, alignment: .leading)
                .machinedRecess(radius: Metrics.Radius.control)
            }
            VStack(spacing: 0) {
                ForEach(ApertureParticleKind.allCases, id: \.self) { kind in
                    row(kind, count: model.count(of: kind))
                }
            }
        }
        .padding(12)
        .frame(width: 292, alignment: .leading)
        .machinedPopover(radius: Metrics.Radius.popover)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
        .onHover { onPointerInside($0) }
    }

    private var subtitleLine: String {
        if model.isReceipt {
            if let span = model.receiptSpanText, !span.isEmpty {
                return "Receipt · \(span)"
            }
            return "Receipt"
        }
        return "\(model.stateWord ?? Self.lifecycleWord(model.lifecycle)) · \(model.boundaryMode.word)"
    }

    private var windowCaption: String {
        if model.isReceipt { return "Frozen span" }
        return model.lifecycle == .running ? "Last 5 min" : "Inactive"
    }

    private static func lifecycleWord(_ lifecycle: ApertureLifecycle) -> String {
        switch lifecycle {
        case .running: DesignCopy.StateWord.running
        case .paused: DesignCopy.StateWord.paused
        case .stopped: DesignCopy.StateWord.stopped
        case .transitional: DesignCopy.StateWord.starting
        case .notObserved: DesignCopy.StateWord.notObserved
        }
    }

    private static func rowTitle(for kind: ApertureParticleKind) -> String {
        switch kind {
        case .model: DesignCopy.KindLabel.modelCall
        case .tool: DesignCopy.KindLabel.toolCall
        case .file: DesignCopy.KindLabel.fileChange
        case .host: DesignCopy.KindLabel.hostReached
        case .report: "Reports"
        case .gap: "Gaps"
        case .unreadable: "Unreadable"
        }
    }

    private func row(_ kind: ApertureParticleKind, count: Int) -> some View {
        let title = Self.rowTitle(for: kind)
        return Button {
            onFilterKind(kind)
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(RavineFonts.font(size: 12.5))
                    .foregroundStyle(palette.ink)
                Spacer(minLength: 8)
                switch kind {
                case .host:
                    HStack(spacing: 4) {
                        Text(WorkbenchFormat.number(count))
                            .font(RavineFonts.monoFont(size: 12))
                            .foregroundStyle(palette.ink2)
                        if model.refusedCount > 0 {
                            Text(verbatim: "(refused \(WorkbenchFormat.number(model.refusedCount)))")
                                .font(RavineFonts.monoFont(size: 12))
                                .foregroundStyle(palette.carmine)
                        }
                    }
                case .gap:
                    Text(count > 0 ? WorkbenchFormat.number(count) : "0")
                        .font(RavineFonts.monoFont(size: 12))
                        .foregroundStyle(count > 0 ? palette.amber : palette.ink2)
                default:
                    Text(WorkbenchFormat.number(count))
                        .font(RavineFonts.monoFont(size: 12))
                        .foregroundStyle(palette.ink2)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background {
                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                    .fill(hoverKind == kind ? palette.e4 : .clear)
            }
            .contentShape(Rectangle())
            .padding(.horizontal, -8)
        }
        .buttonStyle(.plain)
        .help("Show \(title) in Record")
        .onHover { inside in
            if inside { hoverKind = kind } else if hoverKind == kind { hoverKind = nil }
        }
        .ravineAnimation(Motion.hover, value: hoverKind == kind)
    }
}
