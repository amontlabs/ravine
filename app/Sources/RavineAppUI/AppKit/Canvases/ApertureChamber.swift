import AppKit
import QuartzCore

/// What an aperture's preview holds: the 96 point chamber, the line of the particle under the pointer,
/// and a row for each kind of line, which filters the record to it.
final class ApertureChamber: NSView {
    var onJumpToLine: ((UInt64) -> Void)? {
        get { aperture.onJumpToLine }
        set { aperture.onJumpToLine = newValue }
    }
    var onFilterKind: ((ApertureParticleKind) -> Void)?
    var onPointerInside: ((Bool) -> Void)?

    let aperture = ApertureView(side: DesignGeometry.Aperture.popoverSize)
    private(set) var model: ApertureModel
    private let plate = PopoverPlate(radius: DesignTokens.Radius.popover)
    private let name = NSTextField(labelWithString: "")
    private let state = NSTextField(labelWithString: "")
    private let period = NSTextField(labelWithString: "")
    private let line = ApertureLineWell()
    private let rows = ApertureParticleKind.allCases.map { ApertureKindRow($0) }

    private static let width: CGFloat = 292
    private static let padding: CGFloat = 12

    init(_ model: ApertureModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(plate.layer)
        for label in [name, state, period] { label.lineBreakMode = .byTruncatingTail }
        name.font = .ravine(.body, weight: .semibold)
        state.font = RavineFonts.monoNSFont(size: 11.5, weight: .medium)
        period.font = RavineFonts.nsFont(size: 11.5)
        subviews = [aperture, name, state, period, line] + rows
        aperture.onHoverParticle = { [weak self] in self?.say($0) }
        for row in rows {
            row.onPress = { [weak self] in self?.onFilterKind?($0) }
            row.onHover = { [weak self] kind, isInside in
                guard let aperture = self?.aperture else { return }
                if isInside { aperture.highlightKind = kind } else if aperture.highlightKind == kind { aperture.highlightKind = nil }
            }
        }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        show(model)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    func show(_ model: ApertureModel) {
        self.model = model
        aperture.isInteractive = model.lifecycle == .running || model.isReceipt
        aperture.apply(model)
        name.stringValue = model.computerName
        state.stringValue = model.isReceipt
            ? ["Receipt", model.receiptSpanText ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
            : "\(model.stateText) · \(model.boundaryMode.word)"
        period.stringValue = model.isReceipt ? "Frozen span" : model.lifecycle == .running ? "Last 5 min" : "Inactive"
        for row in rows { row.show(model.count(of: row.kind), refused: row.kind == .host ? model.refusedCount : 0) }
        if line.line == nil { say(nil) }
        place()
    }

    /// The line of the particle under the pointer, or what to do to read one.
    private func say(_ hit: ApertureParticleHit?) {
        line.line = hit?.text
        line.hint = model.particles.isEmpty ? "No recent recorded lines" : "Hover a particle to inspect line"
    }

    private func place() {
        let side = DesignGeometry.Aperture.popoverSize, inner = Self.width - 2 * Self.padding
        aperture.frame = CGRect(x: Self.padding, y: Self.padding, width: side, height: side)
        // The three lines beside the chamber, together in its middle.
        let texts: [(NSTextField, gap: CGFloat)] = [(name, 0), (state, 3), (period, 2)]
        var y = Self.padding + (side - texts.reduce(0) { $0 + $1.0.intrinsicContentSize.height + $1.gap }) / 2
        for (label, gap) in texts {
            let height = label.intrinsicContentSize.height
            // A text field sets its text 2 points in.
            label.frame = CGRect(x: 2 * Self.padding + side - 2, y: y + gap, width: inner - side - Self.padding + 4, height: height)
            y += gap + height
        }
        y = Self.padding + side + 8
        line.isHidden = !aperture.isInteractive
        if aperture.isInteractive {
            line.frame = CGRect(x: Self.padding, y: y, width: inner, height: 26)
            y += 26 + 8
        }
        for row in rows {
            row.frame = CGRect(x: Self.padding - 8, y: y, width: inner + 16, height: 26)
            y += 26
        }
        setFrameSize(NSSize(width: Self.width, height: y + Self.padding))
        restyle()
    }

    private func restyle() {
        let palette = palette(or: nil)
        name.textColor = palette.nsInk
        state.textColor = palette.nsInk2
        period.textColor = palette.nsInk3
        CATransaction.still { plate.lay(bounds.size, palette: palette) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyle()
    }

    override func mouseEntered(with event: NSEvent) { onPointerInside?(true) }
    override func mouseExited(with event: NSEvent) { onPointerInside?(false) }
}

extension ApertureModel {
    /// What the computer is doing, in the words its state is written in.
    var stateText: String {
        stateWord ?? {
            switch lifecycle {
            case .running: DesignCopy.StateWord.running
            case .paused: DesignCopy.StateWord.paused
            case .stopped: DesignCopy.StateWord.stopped
            case .transitional: DesignCopy.StateWord.starting
            case .notObserved: DesignCopy.StateWord.notObserved
            }
        }()
    }

    /// The aperture in words, for VoiceOver.
    var spoken: String {
        var parts = [computerName, stateText, boundaryMode.word]
        if isWaiting { parts.append("waiting for you") }
        if refusedCount > 0 { parts.append("\(refusedCount) refused") }
        if hasRecentGap { parts.append(DesignCopy.EpistemicBadge.gap.lowercased()) }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Pieces

/// A recess that holds one line of the record, or a hint while there is none.
private final class ApertureLineWell: NSView {
    var line: String? { didSet { if line != oldValue { changed() } } }
    var hint = "" { didSet { if hint != oldValue { changed() } } }

    override var isFlipped: Bool { true }

    private func changed() {
        needsDisplay = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(line ?? hint)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let palette = palette(or: nil)
        func shape(inset: CGFloat) -> CGPath {
            let radius = DesignTokens.Radius.control - inset
            return CGPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        ctx.saveGState()
        ctx.addPath(shape(inset: 0))
        ctx.clip()
        ctx.fill([bounds], palette.swatch(.e0))
        // Each edge is the plate around the well: a line where it stands in, or the shadow it casts there.
        for edge in palette.shadow(.recess) {
            ctx.saveGState()
            if edge.blur > 0 {
                ctx.setShadow(offset: CGSize(width: edge.x, height: -edge.y), blur: edge.blur, color: edge.color.cgColor)
            }
            ctx.addRect(bounds.insetBy(dx: -8, dy: -8))
            ctx.addPath(shape(inset: edge.spread))
            ctx.setFillColor(edge.blur > 0 ? palette.cgColor(.e3) : edge.color.cgColor)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()
        }
        ctx.restoreGState()

        let font = line == nil ? RavineFonts.nsFont(size: 11) : RavineFonts.monoNSFont(size: 11, weight: .medium)
        drawLine(line ?? hint, font, line == nil ? palette.nsInk3 : palette.nsInk, in: bounds.insetBy(dx: 8, dy: 0))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// A kind of line and how many there are, which a press filters the record to.
private final class ApertureKindRow: NSView {
    let kind: ApertureParticleKind
    var onPress: ((ApertureParticleKind) -> Void)?
    var onHover: ((ApertureParticleKind, Bool) -> Void)?
    private var count = 0
    private var refused = 0
    private var isLit = false { didSet { if isLit != oldValue { needsDisplay = true } } }

    init(_ kind: ApertureParticleKind) {
        self.kind = kind
        super.init(frame: .zero)
        toolTip = "Show \(title) in Record"
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var title: String {
        switch kind {
        case .report: "Reports"
        case .gap: "Gaps"
        default: kind.title
        }
    }

    func show(_ count: Int, refused: Int) {
        guard (count, refused) != (self.count, self.refused) || accessibilityLabel() == nil else { return }
        self.count = count
        self.refused = refused
        needsDisplay = true
        setAccessibilityLabel("\(title), \(count)" + (refused > 0 ? ", \(refused) refused" : ""))
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let palette = palette(or: nil), mono = RavineFonts.monoNSFont(size: 12), inside = bounds.insetBy(dx: 8, dy: 0)
        if isLit {
            palette.nsE4.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: DesignTokens.Radius.badge, yRadius: DesignTokens.Radius.badge).fill()
        }
        drawLine(title, RavineFonts.nsFont(size: 12.5), palette.nsInk, in: inside)
        var right = inside
        if refused > 0 {
            right.size.width -= 4 + drawLine("(refused \(WorkbenchFormat.number(refused)))", mono, palette.nsCarmine, in: right, atRight: true)
        }
        drawLine(WorkbenchFormat.number(count), mono, kind == .gap && count > 0 ? palette.nsAmber : palette.nsInk2, in: right, atRight: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func light(_ isInside: Bool) {
        isLit = isInside
        onHover?(kind, isInside)
    }

    override func mouseEntered(with event: NSEvent) { light(true) }
    override func mouseExited(with event: NSEvent) { light(false) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?(kind) }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?(kind)
        return true
    }
}

extension NSView {
    /// Draws one line of text in the middle of `room`, cut at its end when it is too long. Returns its width.
    @discardableResult
    fileprivate func drawLine(_ text: String, _ font: NSFont, _ color: NSColor, in room: CGRect, atRight: Bool = false) -> CGFloat {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let line = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        let size = line.size(), width = min(room.width, size.width.rounded(.up))
        line.draw(in: CGRect(x: atRight ? room.maxX - width : room.minX, y: room.midY - size.height / 2, width: width, height: size.height))
        return width
    }
}

/// The plate of a popover or a tooltip: `e3` with a hairline of light on its top edge, a lip and the
/// shadow of a popover. y runs down in its layer.
@MainActor
final class PopoverPlate {
    let layer = CALayer()
    private let lip = CALayer()
    private let face = CALayer()
    private let light = CALayer()
    private let radius: CGFloat

    init(radius: CGFloat) {
        self.radius = radius
        layer.sublayers = [lip, face]
        face.sublayers = [light]
        face.masksToBounds = true
        for (shape, radius) in [(face, radius), (lip, radius + 1)] {
            shape.cornerRadius = radius
            shape.cornerCurve = .continuous
        }
        lip.borderWidth = 1
    }

    func lay(_ size: CGSize, palette: Palette) {
        let bounds = CGRect(origin: .zero, size: size)
        layer.frame = bounds
        face.frame = bounds
        face.backgroundColor = palette.cgColor(.e3)
        light.frame = CGRect(x: 0, y: 0, width: size.width, height: 1)
        light.backgroundColor = palette.shadow(.spec).first?.color.cgColor
        lip.frame = bounds.insetBy(dx: -1, dy: -1)
        for edge in palette.shadow(.pop) {
            if edge.blur == 0 {
                lip.borderColor = edge.color.cgColor
            } else {
                layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
                layer.shadowColor = edge.color.opacity(1 / edge.color.alpha).cgColor
                layer.shadowOpacity = Float(edge.color.alpha)
                layer.shadowRadius = edge.blur / 2
                layer.shadowOffset = CGSize(width: edge.x, height: edge.y)
            }
        }
    }
}

// MARK: - Panel

/// The chamber in a panel over the window of its aperture, held whole inside that window. While it is
/// pinned a backdrop covers the window under it, so a press elsewhere closes it.
@MainActor
final class AperturePreview {
    let panel: NSPanel
    let chamber: ApertureChamber
    private weak var aperture: ApertureView?
    private var backdrop: PreviewBackdrop?
    var isPinned: Bool { backdrop != nil }

    /// The room of the plate's shadow around the chamber.
    private static let bleed: CGFloat = 18

    init(_ model: ApertureModel, beside aperture: ApertureView, in window: NSWindow) {
        self.aperture = aperture
        chamber = ApertureChamber(model)
        chamber.setFrameOrigin(NSPoint(x: Self.bleed, y: Self.bleed))
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.appearance = aperture.effectiveAppearance
        panel.level = window.level
        panel.setAccessibilityIdentifier("ravine.aperture.preview")
        panel.contentView = NSView()
        panel.contentView?.addSubview(chamber)
        place()
        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
    }

    func show(_ model: ApertureModel) {
        chamber.show(model)
        place()
    }

    func pin(onPressElsewhere close: @escaping () -> Void) {
        guard backdrop == nil, let content = aperture?.window?.contentView else { return }
        let backdrop = PreviewBackdrop(frame: content.bounds)
        backdrop.autoresizingMask = [.width, .height]
        backdrop.aperture = aperture
        backdrop.onPress = close
        content.addSubview(backdrop)
        self.backdrop = backdrop
    }

    func close() {
        backdrop?.removeFromSuperview()
        backdrop = nil
        panel.parent?.removeChildWindow(panel)
        panel.close()
        panel.contentView = nil
    }

    /// Under the aperture where there is room, else over it.
    private func place() {
        guard let aperture, let window = aperture.window else { return }
        let size = chamber.frame.size, margin: CGFloat = 8, inside = window.frame.insetBy(dx: margin, dy: margin)
        let anchor = window.convertToScreen(aperture.convert(aperture.bounds, to: nil))
        let left = min(max(anchor.minX, inside.minX), inside.maxX - size.width)
        let under = anchor.minY - 4 - size.height
        let bottom = under >= inside.minY ? under : max(inside.minY, min(anchor.maxY + 4, inside.maxY - size.height))
        panel.setFrame(
            CGRect(origin: CGPoint(x: left.rounded(), y: bottom.rounded()), size: size).insetBy(dx: -Self.bleed, dy: -Self.bleed),
            display: true)
    }
}

/// Covers a window while a preview is pinned over it. A press closes the preview, then goes on to what it
/// hit; one on the aperture is the aperture's.
private final class PreviewBackdrop: NSView {
    weak var aperture: NSView?
    var onPress: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let aperture, let superview else { return super.hitTest(point) }
        return aperture.bounds.contains(aperture.convert(point, from: superview)) ? nil : super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { passOn(event) }
    override func rightMouseDown(with event: NSEvent) { passOn(event) }

    private func passOn(_ event: NSEvent) {
        let window = window
        onPress?()
        window?.sendEvent(event)
    }
}
