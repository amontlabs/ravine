import AppKit
import QuartzCore
import RavineClient

// MARK: - Text and symbols

/// Text that is read and not typed: one line cut at its end, unless `lines` says more.
final class OpticalLabel: NSTextField {
    enum Face: Sendable { case sans, mono }

    var text: String {
        get { stringValue }
        set { if stringValue != newValue { stringValue = newValue } }
    }
    var paint: Paint { didSet { if paint != oldValue { textColor = paint.color } } }

    /// `italic` is for what a program reported and Ravine did not see itself.
    init(
        _ text: String = "", _ paint: Paint = .ink, face: Face = .sans, size: CGFloat = Plex.Size.body,
        weight: NSFont.Weight = .regular, italic: Bool = false, lines: Int = 1, cut: NSLineBreakMode = .byTruncatingTail
    ) {
        self.paint = paint
        super.init(frame: .zero)
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        stringValue = text
        font = face == .mono ? Plex.mono(size, weight, italic: italic) : Plex.sans(size, weight, italic: italic)
        textColor = paint.color
        maximumNumberOfLines = lines
        lineBreakMode = lines == 1 ? cut : .byWordWrapping
        cell?.truncatesLastVisibleLine = true
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// The title of a section or of a group of rows: spaced capitals, read by VoiceOver as `text`.
    static func heading(_ text: String) -> OpticalLabel {
        let label = OpticalLabel(size: Plex.Size.micro, weight: .medium)
        label.attributedStringValue = NSAttributedString(string: text.uppercased(), attributes: [
            .kern: 0.95, .font: Plex.sans(Plex.Size.micro, .medium), .foregroundColor: Paint.ink3.color,
        ])
        label.setAccessibilityLabel(text)
        return label
    }
}

/// An SF Symbol, which VoiceOver leaves to the words beside it.
final class Glyph: NSImageView {
    var paint: Paint { didSet { if paint != oldValue { contentTintColor = paint.color } } }

    init(_ symbol: String, size: CGFloat = 11, weight: NSFont.Weight = .medium, _ paint: Paint = .ink2) {
        self.paint = paint
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
        contentTintColor = paint.color
        setAccessibilityElement(false)
        setContentHuggingPriority(.required, for: .horizontal)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Tags

/// A short tag on a wash of its color: a line's number, a state, a count. With a `dot` it is an
/// alert beside a computer's name.
final class OpticalBadge: Pane {
    enum Tone: Sendable {
        case neutral, alert, attention, positive, opinion

        var ink: Paint {
            switch self {
            case .neutral: .ink2
            case .alert: .carmine
            case .attention: .amberText
            case .positive: .emeraldText
            case .opinion: .opinionText
            }
        }

        var wash: Paint {
            switch self {
            case .neutral: .hover
            case .alert: .carmineWash
            case .attention: .amberWash
            case .positive: .emeraldWash
            case .opinion: .opinionWash
            }
        }
    }

    var text: String { get { label.text } set { label.text = newValue } }
    var tone: Tone { didSet { if tone != oldValue { showTone() } } }

    private let label: OpticalLabel
    private let dot: Pane?

    init(_ text: String, _ tone: Tone = .neutral, face: OpticalLabel.Face = .mono, dot hasDot: Bool = false) {
        self.tone = tone
        label = OpticalLabel(text, face: face, size: face == .mono ? Plex.Size.small - 1 : Plex.Size.micro, weight: .medium)
        dot = hasDot ? Pane() : nil
        super.init()
        layer?.cornerRadius = DesignTokens.Radius.badge
        layer?.cornerCurve = .continuous
        dot?.layer?.cornerRadius = 2.5
        dot?.fix(width: 5, height: 5)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        pin(Stack.row([dot, label].compactMap { $0 }, spacing: 4).hug(), x: hasDot ? 6 : 5)
        fix(height: hasDot ? 17 : 16)
        showTone()
    }

    private func showTone() {
        label.paint = tone.ink
        dot?.background = tone.ink
        background = tone.wash
        needsDisplay = true
    }

    override func updateLayer() {
        super.updateLayer()
        layer?.borderColor = Paint.line.color.cgColor
        layer?.borderWidth = tone == .neutral ? 1 / pixelScale : 0
    }
}

/// A host in a list of hosts, with a button to take it out when `onRemove` is set. A longer host is
/// cut in its middle, before the button.
final class OpticalPill: Pane {
    init(_ text: String, removeLabel: String = "", removeID: String? = nil, onRemove: (@MainActor () -> Void)? = nil) {
        super.init()
        let label = OpticalLabel(text, .ink2, face: .mono, size: Plex.Size.small - 1, cut: .byTruncatingMiddle)
        label.toolTip = text
        pin(PlateView(.chip, radius: 10))
        let row = Stack.row([label], spacing: 3)
        if let onRemove {
            let remove = Pressable(label: removeLabel, id: removeID, radius: 7)
            remove.onPress = onRemove
            remove.fix(width: 14, height: 14)
            remove.center(Glyph("xmark", size: 8, weight: .semibold, .ink3))
            row.addArrangedSubview(remove)
        }
        row.edgeInsets = NSEdgeInsets(top: 0, left: 7, bottom: 0, right: onRemove == nil ? 7 : 3)
        pin(row.hug())
        fix(height: 20)
    }
}

/// A shortcut, written as the keys are named on the Mac: `⌘K`.
final class OpticalKeyCap: Pane {
    init(_ keys: String) {
        super.init()
        let label = OpticalLabel(keys, .ink3, face: .mono, size: Plex.Size.micro, weight: .medium)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.alignment = .center
        layer?.cornerRadius = DesignTokens.Radius.badge
        layer?.cornerCurve = .continuous
        pin(label, x: 4, y: 1)
        fix(height: 16)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 16).isActive = true
    }

    override func updateLayer() {
        super.updateLayer()
        layer?.borderColor = Paint.line2.color.cgColor
        layer?.borderWidth = 1 / pixelScale
    }
}

/// A line one device pixel thick.
final class OpticalDivider: Pane {
    private let vertical: Bool

    init(vertical: Bool = false, _ paint: Paint = .line) {
        self.vertical = vertical
        super.init(background: paint)
        setContentHuggingPriority(.required, for: vertical ? .horizontal : .vertical)
    }

    override var intrinsicContentSize: NSSize {
        let thin = 1 / pixelScale
        return NSSize(width: vertical ? thin : NSView.noIntrinsicMetric, height: vertical ? NSView.noIntrinsicMetric : thin)
    }
    override func viewDidChangeBackingProperties() { invalidateIntrinsicContentSize() }
}

// MARK: - Marks

/// An arc that turns once a second while work is under way, and stands still under Reduce Motion.
final class Spinner: NSView {
    var paint: Paint { didSet { if paint != oldValue { needsDisplay = true } } }
    private let arc = CAShapeLayer()

    init(size: CGFloat = 12, _ paint: Paint = .ink2) {
        self.paint = paint
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        arc.frame = bounds
        arc.path = CGPath(ellipseIn: bounds.insetBy(dx: 0.75, dy: 0.75), transform: nil)
        arc.fillColor = nil
        arc.lineWidth = 1.5
        arc.lineCap = .round
        arc.strokeEnd = 0.72
        layer?.addSublayer(arc)
        fix(width: size, height: size)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { arc.strokeColor = paint.color.cgColor }

    /// A layer that leaves the screen loses its animations.
    override func viewDidMoveToWindow() { arc.turn(every: 1) }
    override func viewDidUnhide() { arc.turn(every: 1) }
}

/// A state told by shape as well as by color.
final class StatusDot: NSView {
    enum Mark: Equatable, Sendable {
        /// A filled dot: running, or connected.
        case lit
        /// Two bars: paused.
        case bars
        /// A ring: stopped.
        case ring
        /// A broken ring: whether it runs is not known.
        case broken
        /// A ring whose center pulses: a change in progress. It stands still while the app does not
        /// follow the computer, whose state is then the last one read.
        case changing(isFollowed: Bool)
        /// A dashed ring that turns: connecting.
        case turning
        /// A ring with a slash: no connection.
        case slashed

        init(_ state: ComputerState, isFollowed: Bool = true) {
            self = switch state {
            case .running: .lit
            case .paused: .bars
            case .stopped: .ring
            case .notObserved: .broken
            case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring: .changing(isFollowed: isFollowed)
            }
        }
    }

    private(set) var mark: Mark
    private let line = CAShapeLayer(), core = CAShapeLayer()

    /// `label` is the state in words, read by VoiceOver and shown under the pointer.
    init(_ mark: Mark, label: String) {
        self.mark = mark
        super.init(frame: NSRect(x: 0, y: 0, width: 8, height: 8))
        wantsLayer = true
        for shape in [line, core] {
            shape.frame = bounds
            shape.fillColor = nil
            layer?.addSublayer(shape)
        }
        fix(width: 8, height: 8)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        show(mark, label: label)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ mark: Mark, label: String) {
        self.mark = mark
        toolTip = label
        setAccessibilityLabel(label)
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }
    override func viewDidMoveToWindow() { needsDisplay = true }
    override func viewDidUnhide() { needsDisplay = true }

    override func updateLayer() {
        let box = CGRect(x: 0, y: 0, width: 8, height: 8)
        let ring = CGPath(ellipseIn: box.insetBy(dx: 0.75, dy: 0.75), transform: nil)
        var (ringed, dashes, inner): (Paint?, [NSNumber]?, (path: CGPath, paint: Paint)?) = (.ink2, nil, nil)
        switch mark {
        case .lit:
            (ringed, inner) = (nil, (CGPath(ellipseIn: box, transform: nil), .emerald))
        case .bars:
            let bars = CGMutablePath()
            bars.addRects([CGRect(x: 1.75, y: 0, width: 1.5, height: 8), CGRect(x: 4.75, y: 0, width: 1.5, height: 8)])
            (ringed, inner) = (nil, (bars, .ink2))
        case .ring: break
        case .broken: dashes = [2, 2]
        case .changing: inner = (CGPath(ellipseIn: box.insetBy(dx: 2.25, dy: 2.25), transform: nil), .ink)
        case .turning: dashes = [2, 1.6]
        case .slashed:
            let slash = CGMutablePath()
            slash.addRoundedRect(
                in: CGRect(x: -4.5, y: -0.75, width: 9, height: 1.5), cornerWidth: 0.75, cornerHeight: 0.75,
                transform: CGAffineTransform(translationX: 4, y: 4).rotated(by: .pi / 4))
            (ringed, inner) = (.carmine, (slash, .carmine))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        line.path = ringed == nil ? nil : ring
        line.strokeColor = ringed?.color.cgColor
        line.lineWidth = 1.5
        line.lineDashPattern = dashes
        core.path = inner?.path
        core.fillColor = inner?.paint.color.cgColor
        CATransaction.commit()

        if mark == .turning { line.turn(every: 2) } else { line.removeAnimation(forKey: "turn") }
        if mark == .changing(isFollowed: true) { core.pulse() } else { core.removeAnimation(forKey: "pulse") }
    }
}

extension CALayer {
    fileprivate func turn(every seconds: Double) {
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        (turn.fromValue, turn.toValue, turn.duration) = (0, -2 * Double.pi, seconds)
        keep(turn, "turn")
    }

    /// Dims to 55% and back every 1.4 seconds.
    fileprivate func pulse() {
        let pulse = CABasicAnimation(keyPath: "opacity")
        (pulse.fromValue, pulse.toValue, pulse.duration, pulse.autoreverses) = (1, 0.55, 0.7, true)
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        keep(pulse, "pulse")
    }

    private func keep(_ animation: CABasicAnimation, _ key: String) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return removeAnimation(forKey: key) }
        guard self.animation(forKey: key) == nil else { return }
        animation.repeatCount = .infinity
        add(animation, forKey: key)
    }
}

/// The knob of a switch or of a segmented control. The solid knob is where the engine says it is and
/// never where it was asked to go; the dashed one is where it was asked to go, until that is done.
final class GhostKnob: NSView {
    let solid: PlateView
    let ghost: PlateView

    init(_ style: Plate.Style = .raised, radius: CGFloat = DesignTokens.Radius.badge) {
        solid = PlateView(style, radius: radius)
        ghost = PlateView(.ghost, radius: radius)
        super.init(frame: .zero)
        addSubview(solid)
        addSubview(ghost)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Nil is no knob: nothing chosen, or nothing under way. `slides` moves the solid knob there.
    func place(solid at: NSRect?, ghost asked: NSRect?, slides: Bool) {
        let from = solid.frame
        for (knob, place) in [(solid, at), (ghost, asked)] {
            knob.isHidden = place == nil
            if let place { knob.frame = knob.frame(forAlignmentRect: place) }
        }
        guard slides, at != nil, from.width > 0, from.minX != solid.frame.minX else { return }
        let slide = CABasicAnimation(keyPath: "position.x")
        (slide.fromValue, slide.toValue, slide.isAdditive) = (from.minX - solid.frame.minX, 0, true)
        solid.layer?.play(slide, seconds: DesignTokens.Motion.dockSeconds)
    }
}

/// What a list says when it shows nothing: one line, a spinner while it is still being read, and at
/// most one thing to do about it.
final class EmptyStateView: Pane {
    init(_ text: String, isReading: Bool = false, action: OpticalButton? = nil) {
        super.init()
        let label = OpticalLabel(text, .ink2, weight: .medium, lines: 0)
        label.alignment = .center
        let said = Stack.row([isReading ? Spinner() : nil, label].compactMap { $0 })
        let column = Stack.column([said, action].compactMap { $0 }, fills: false)
        column.alignment = .centerX
        center(column)
        column.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48).isActive = true
    }
}
