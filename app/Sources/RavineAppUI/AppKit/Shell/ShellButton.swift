import AppKit
import QuartzCore
import RavineAppCore
import RavineClient

/// One thing a button, a badge or a row draws. They stand in a line, each centered on it.
enum ShellPiece: Equatable {
    /// Ravine's mark.
    case mark(CGFloat)
    case aperture(ApertureModel)
    /// The state of a computer, by its shape as well as its color.
    case computer(ComputerState)
    case connection(EngineConnection)
    case dot(NSColor)
    case symbol(String, CGFloat, NSColor)
    case text(String, NSFont, NSColor, limit: CGFloat = .infinity, cut: NSLineBreakMode = .byTruncatingTail)
    /// A small badge in mono, on `wash` or outlined without one.
    case tag(String, NSColor, wash: NSColor? = nil)
    case space(CGFloat)
    /// Takes the room that is left.
    case gap

    private static var tagFont: NSFont { RavineFonts.monoNSFont(size: 10.5, weight: .medium) }

    @MainActor var width: CGFloat {
        switch self {
        case .mark(let side): side
        case .aperture: DesignGeometry.Aperture.titlebarSize
        case .computer, .connection: 8
        case .dot: 6
        case .symbol(let name, let size, let ink): Self.image(name, size, ink)?.size.width ?? size
        case .text(let text, let font, _, let limit, _): min(ceil((text as NSString).size(withAttributes: [.font: font]).width), limit)
        case .tag(let text, _, _): max(16, ceil((text as NSString).size(withAttributes: [.font: Self.tagFont]).width) + 8)
        case .space(let width): width
        case .gap: 0
        }
    }

    /// Draws in `box`, as wide as the piece was given, in the coordinates of a flipped view.
    @MainActor func draw(in box: NSRect, view: NSView) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        func square(_ side: CGFloat) -> NSRect {
            NSRect(x: box.minX, y: (box.midY - side / 2).rounded(), width: side, height: side)
        }
        switch self {
        case .mark(let side):
            context.setFillColor(NSColor.shell(.ink).cgColor)
            context.addPath(RavineLogoGeometry.outerPath(in: square(side)))
            context.fillPath()
            context.setFillColor(NSColor.shell(.clay).cgColor)
            context.addPath(RavineLogoGeometry.innerPath(in: square(side)))
            context.fillPath()
        case .aperture(let model):
            let palette = view.palette(or: nil)
            let place = square(width)
            context.saveGState()
            context.translateBy(x: place.minX, y: place.minY)
            ApertureRenderer.draw(
                in: context, size: width, model: model, palette: palette, isDark: palette.isDark, contextIsFlipped: true)
            context.restoreGState()
        case .computer(let state): Self.draw(state, in: square(8))
        case .connection(let connection): Self.draw(connection, in: square(8))
        case .dot(let color):
            color.setFill()
            NSBezierPath(ovalIn: square(6)).fill()
        case .symbol(let name, let size, let ink):
            guard let image = Self.image(name, size, ink) else { return }
            image.draw(
                in: NSRect(x: box.minX, y: box.midY - image.size.height / 2, width: image.size.width, height: image.size.height),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        case .text(let text, let font, let ink, _, let cut):
            Self.draw(text, font, ink, cut: cut, in: box)
        case .tag(let text, let ink, let wash):
            let place = NSRect(x: box.minX, y: box.midY - 8, width: box.width, height: 16)
            let radius = DesignTokens.Radius.badge
            if let wash {
                wash.setFill()
                NSBezierPath(roundedRect: place, xRadius: radius, yRadius: radius).fill()
            } else {
                ink.withAlphaComponent(0.5).setStroke()
                NSBezierPath(roundedRect: place.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius).stroke()
            }
            Self.draw(text, Self.tagFont, ink, cut: .byClipping, in: place.insetBy(dx: 4, dy: 0))
        case .space, .gap: break
        }
    }

    private static func image(_ name: String, _ size: CGFloat, _ ink: NSColor) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(
            .init(pointSize: size, weight: .medium).applying(.init(hierarchicalColor: ink)))
    }

    private static func draw(_ text: String, _ font: NSFont, _ ink: NSColor, cut: NSLineBreakMode, in box: NSRect) {
        let line = NSMutableParagraphStyle()
        line.lineBreakMode = cut
        let height = ceil(font.ascender - font.descender)
        (text as NSString).draw(
            in: NSRect(x: box.minX, y: (box.midY - height / 2).rounded(), width: box.width, height: height),
            withAttributes: [.font: font, .foregroundColor: ink, .paragraphStyle: line])
    }

    private static func ring(_ box: NSRect, _ ink: NSColor, dash: [CGFloat] = []) {
        let ring = NSBezierPath(ovalIn: box.insetBy(dx: 0.75, dy: 0.75))
        ring.lineWidth = 1.5
        ring.setLineDash(dash, count: dash.count, phase: 0)
        ink.setStroke()
        ring.stroke()
    }

    private static func draw(_ state: ComputerState, in box: NSRect) {
        let ink = NSColor.shell(.ink2)
        switch state {
        case .running:
            NSColor.shell(.emerald).setFill()
            NSBezierPath(ovalIn: box).fill()
        case .paused:
            ink.setFill()
            for x in [1.75, 4.75] { NSRect(x: box.minX + x, y: box.minY, width: 1.5, height: box.height).fill() }
        case .stopped: ring(box, ink)
        case .notObserved: ring(box, ink, dash: [2, 2])
        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
            ring(box, ink)
            NSColor.shell(.ink).setFill()
            NSBezierPath(ovalIn: box.insetBy(dx: 2.25, dy: 2.25)).fill()
        }
    }

    private static func draw(_ connection: EngineConnection, in box: NSRect) {
        switch connection {
        case .connected:
            NSColor.shell(.emerald).setFill()
            NSBezierPath(ovalIn: box).fill()
        case .connecting: ring(box, .shell(.ink2), dash: [2, 1.6])
        case .disconnected:
            ring(box, .shell(.crimson))
            let slash = NSBezierPath()
            slash.move(to: NSPoint(x: box.minX + 1.5, y: box.maxY - 1.5))
            slash.line(to: NSPoint(x: box.maxX - 1.5, y: box.minY + 1.5))
            slash.lineWidth = 1.5
            slash.stroke()
        }
    }
}

extension [ShellPiece] {
    /// The width the pieces want, `spacing` apart.
    @MainActor func width(spacing: CGFloat) -> CGFloat {
        reduce(0) { $0 + $1.width } + spacing * CGFloat(Swift.max(count - 1, 0))
    }

    /// Draws the pieces in `box`. A gap takes what is left over; when there is too little room, the
    /// first text is cut.
    @MainActor func draw(in box: NSRect, spacing: CGFloat, view: NSView) {
        let left = box.width - width(spacing: spacing)
        let gives = firstIndex { if case .text = $0 { true } else { false } }
        var x = box.minX
        for (index, piece) in enumerated() {
            var width = piece.width
            if piece == .gap { width = Swift.max(left, 0) } else if index == gives, left < 0 { width = Swift.max(width + left, 0) }
            piece.draw(in: NSRect(x: x, y: box.minY, width: width, height: box.height), view: view)
            x += width + spacing
        }
    }
}

/// A button of the window: its pieces on the surface `look` names.
final class ShellButton: NSButton {
    enum Look {
        /// Nothing at rest, a fill while pointed at; small beside a text.
        case flat, small
        /// Raised, and compact beside a text.
        case raised, compact
        /// The one main answer, and one that cannot be undone.
        case primary, danger
        /// Amber: something waits for the owner.
        case waiting
        /// A row of a list, as wide as the list.
        case row

        var height: CGFloat {
            switch self {
            case .flat, .row: 28
            case .raised, .primary, .danger: 26
            case .compact: 22
            case .waiting: 20
            case .small: 18
            }
        }
        var padding: CGFloat {
            switch self {
            case .raised, .primary, .danger, .row: 9
            case .flat, .compact, .waiting: 7
            case .small: 4
            }
        }
        var radius: CGFloat {
            switch self {
            case .waiting: 10
            case .compact, .small, .row: DesignTokens.Radius.badge
            default: DesignTokens.Radius.control
            }
        }
        var ink: NSColor {
            switch self {
            case .primary: .shell(.invInk)
            case .danger: .white
            case .waiting: .shell(.amber)
            default: .shell(.ink)
            }
        }
    }

    let look: Look
    var pieces: [ShellPiece] = [] {
        didSet {
            guard pieces != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }
    var spacing: CGFloat = 6
    /// Held down for as long as what it opened shows.
    var isOn = false { didSet { if isOn != oldValue { needsDisplay = true } } }
    var onPress: @MainActor () -> Void
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }

    init(_ look: Look, id: String? = nil, _ onPress: @escaping @MainActor () -> Void = {}) {
        self.look = look
        self.onPress = onPress
        super.init(frame: .zero)
        title = ""
        isBordered = false
        focusRingType = .none
        target = self
        action = #selector(press)
        if let id { setAccessibilityIdentifier(id) }
        setContentHuggingPriority(look == .row ? .defaultLow : .required, for: .horizontal)
        setContentCompressionResistancePriority(look == .row ? .defaultLow : .required, for: .horizontal)
    }

    /// A button that only says `words`.
    convenience init(_ look: Look, _ words: String, id: String? = nil, _ onPress: @escaping @MainActor () -> Void = {}) {
        self.init(look, id: id, onPress)
        say(words)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// Shows `words`, with `symbol` before them and `after` them.
    func say(_ words: String, symbol: String? = nil, after: [ShellPiece] = []) {
        let font = RavineFonts.nsFont(size: look == .compact ? 12 : 12.5, weight: .medium)
        pieces = (symbol.map { [.symbol($0, 11, look.ink)] } ?? []) + [.text(words, font, look.ink)] + after
        setAccessibilityLabel(words)
    }

    /// Names the button by a symbol alone: `words` are its tooltip and its spoken name.
    func show(symbol: String, size: CGFloat = 11, words: String) {
        pieces = [.symbol(symbol, size, look == .flat || look == .small ? .shell(.ink3) : look.ink)]
        toolTip = words
        setAccessibilityLabel(words)
    }

    @objc private func press() { onPress() }

    override var isFlipped: Bool { true }
    override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.4 } }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(pieces.width(spacing: spacing)) + 2 * look.padding, height: look.height)
    }

    /// Its ring comes and goes with the keyboard.
    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        // The deck of the menu bar is used while another app is the active one.
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let down = isEnabled && (isOn || isHighlighted), lit = down || isEnabled && hovering
        let edge = bounds.insetBy(dx: 0.5, dy: 0.5)
        let plate = NSBezierPath(roundedRect: edge, xRadius: look.radius, yRadius: look.radius)
        switch look {
        case .flat, .small, .row: fill(plate, lit ? .shell(look == .row ? .e4 : .e3) : nil)
        case .raised, .compact:
            fill(plate, .shell(lit ? .e4 : .e3))
            NSColor.shell(down ? .line2 : .line).setStroke()
            plate.stroke()
        case .primary: fill(plate, NSColor.shell(.inv).withAlphaComponent(lit ? 0.88 : 1))
        case .danger: fill(plate, lit ? NSColor.shell(.dangerBg).blended(withFraction: 0.12, of: .black) : .shell(.dangerBg))
        case .waiting:
            fill(plate, lit ? NSColor.shell(.amber).withAlphaComponent(0.18) : .shell(.amberWash))
            NSColor.shell(.amber).withAlphaComponent(0.35).setStroke()
            plate.stroke()
        }
        pieces.draw(in: bounds.insetBy(dx: look.padding, dy: 0), spacing: spacing, view: self)
        if window?.firstResponder === self, AppKitKeyboardFocusTracker.shared.isKeyboardNavigating {
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: look.radius, yRadius: look.radius)
            ring.lineWidth = 1.5
            NSColor.shell(.focusRing).setStroke()
            ring.stroke()
        }
    }

    private func fill(_ plate: NSBezierPath, _ color: NSColor?) {
        color?.setFill()
        if color != nil { plate.fill() }
    }
}

/// Pieces that take no click.
final class ShellTag: NSView {
    var pieces: [ShellPiece] {
        didSet {
            guard pieces != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    init(_ pieces: [ShellPiece] = []) {
        self.pieces = pieces
        super.init(frame: .zero)
        setContentHuggingPriority(.required, for: .horizontal)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// What the pieces say, in a tooltip and to VoiceOver.
    func explain(_ words: String) {
        toolTip = words
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(words)
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: ceil(pieces.width(spacing: 6)), height: 18) }
    override func draw(_ dirtyRect: NSRect) { pieces.draw(in: bounds, spacing: 6, view: self) }
}

/// An arc that turns while work is under way, and stands still under Reduce Motion.
final class ShellSpinner: NSView {
    private let arc = CAShapeLayer()
    private let side: CGFloat = 11

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        arc.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        arc.path = CGPath(ellipseIn: arc.bounds.insetBy(dx: 0.75, dy: 0.75), transform: nil)
        arc.strokeEnd = 0.72
        arc.lineWidth = 1.5
        arc.lineCap = .round
        arc.fillColor = nil
        layer?.addSublayer(arc)
        setContentHuggingPriority(.required, for: .horizontal)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { arc.strokeColor = NSColor.shell(.ink2).cgColor }

    override func layout() {
        super.layout()
        arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        arc.removeAllAnimations()
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.byValue = -2 * CGFloat.pi
        turn.duration = 1
        turn.repeatCount = .infinity
        arc.add(turn, forKey: "turn")
    }
}

/// The raised surface of a panel, a menu or a notice, which clips what it holds to its corners.
final class ShellPlate: NSView {
    init(_ content: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        super.init(frame: .zero)
        let clip = NSView()
        clip.wantsLayer = true
        clip.layer?.cornerRadius = DesignTokens.Radius.popover
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        clip.pinShell(in: self)
        content.pinShell(in: clip, insets: insets)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer, let drop = palette(or: nil).shadow(.pop).first else { return }
        layer.backgroundColor = NSColor.shell(.e3).cgColor
        layer.cornerRadius = DesignTokens.Radius.popover
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = NSColor.shell(.line).cgColor
        // AppKit lets it fall down the screen whichever way the views around it count.
        let under = NSShadow()
        under.shadowColor = drop.color.nsColor
        under.shadowBlurRadius = drop.blur / 2
        under.shadowOffset = NSSize(width: drop.x, height: -drop.y)
        shadow = under
    }
}

/// Controls of a row that programs in a computer can move or bring at any moment. They take a click
/// once the row stood where it is for `RowStanding.wait`, so a click lands on the row it was aimed at
/// or on none. The keyboard and VoiceOver answer the row they are on: they do not wait.
final class StandingControls: NSStackView {
    private var standing = RowStanding()
    private var wake: Task<Void, Never>?

    override func hitTest(_ point: NSPoint) -> NSView? { standing.takesClicks() ? super.hitTest(point) : nil }

    /// Whatever moves the row moves it by the frame of a view it is in, or by a scroll.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self)
        wake?.cancel()
        guard window != nil else { return }
        for view in sequence(first: self as NSView, next: \.superview) {
            view.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(mayHaveMoved), name: NSView.frameDidChangeNotification, object: view)
            guard view is NSClipView else { continue }
            view.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(mayHaveMoved), name: NSView.boundsDidChangeNotification, object: view)
        }
        mayHaveMoved()
        waitToStand()
    }

    @objc private func mayHaveMoved() {
        guard let content = window?.contentView else { return }
        // Counted from the top, which a window made taller or shorter leaves where it is.
        let middle = convert(NSPoint(x: bounds.midX, y: bounds.midY), to: content).y
        if standing.drawn(at: content.isFlipped ? middle : content.bounds.height - middle) { waitToStand() }
    }

    private func waitToStand() {
        alphaValue = 0.4
        wake?.cancel()
        wake = Task { [weak self] in
            guard let since = self?.standing.since else { return }
            do { try await Task.sleep(until: since + RowStanding.wait, clock: .continuous) } catch { return }
            self?.alphaValue = 1
        }
    }
}
