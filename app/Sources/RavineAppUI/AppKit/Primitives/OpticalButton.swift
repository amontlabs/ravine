import AppKit

/// What every control that is pressed shares: its plate, hover and focus ring, one press for each
/// click or key, and what VoiceOver reads.
class Pressable: NSControl {
    /// What a press does. A press runs the action that was there when it began: an action names a
    /// computer or a host of the history it was drawn in, and one set while the mouse is down names
    /// another.
    var onPress: (@MainActor () -> Void)?
    let plate: PlateView

    private(set) var isHovering = false { didSet { if isHovering != oldValue { needsDisplay = true } } }
    private(set) var isPressed = false { didSet { if isPressed != oldValue { needsDisplay = true } } }
    private final var pinned: (@MainActor () -> Void)?
    private final let clicks = UUID()

    /// `label` is what VoiceOver reads. `id` is the accessibility identifier the
    /// control is found by. `tip` is shown under the pointer, and says it in six words or fewer.
    init(label: String, id: String?, tip: String? = nil, plate style: Plate.Style? = nil, radius: CGFloat = DesignTokens.Radius.control) {
        plate = PlateView(style, radius: radius)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        focusRingType = .none
        pin(plate)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        if let id { setAccessibilityIdentifier(id) }
        self.tip = tip
        showTip()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // MARK: State

    var tip: String? { didSet { if tip != oldValue { showTip() } } }

    private func showTip() {
        assert(Self.isShort(tip), "a tooltip is six words or fewer: \(tip ?? "")")
        toolTip = tip
        setAccessibilityHelp(tip)
    }

    nonisolated static func isShort(_ tip: String?) -> Bool {
        (tip ?? "").split(whereSeparator: \.isWhitespace).count <= 6
    }

    /// Whether a press does something now.
    var takesPresses: Bool { isEnabled }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override func isAccessibilityEnabled() -> Bool { takesPresses }
    /// Its words are its label: VoiceOver does not read them again inside it.
    override func accessibilityChildren() -> [Any]? { [] }

    var phase: Plate.Phase { !takesPresses ? .rest : isPressed ? .pressed : isHovering ? .hover : .rest }

    /// Called again when the pointer, a press, focus or anything `@Observable` it reads changes.
    override func updateLayer() {
        plate.phase = phase
        plate.isRinged = isEnabled && window?.firstResponder === self && KeyboardFocusTracker.shared.isKeyboardNavigating
        alphaValue = isEnabled ? 1 : Metrics.disabledOpacity
    }

    override var wantsUpdateLayer: Bool { true }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    // MARK: Pointer

    /// The bar a control sits in may drag the window. A control never does.
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    private func holds(_ event: NSEvent) -> Bool {
        window != nil && bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        // The pointer may be over a menu that lies on this control.
        let content = window?.contentView
        let point = content?.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        isHovering = content?.hitTest(point) === self
    }

    override func mouseExited(with event: NSEvent) { isHovering = false }

    override func mouseDown(with event: NSEvent) {
        guard takesPresses else { return }
        pinned = onPress
        isPressed = true
    }

    override func mouseDragged(with event: NSEvent) { isPressed = pinned != nil && holds(event) }

    override func mouseUp(with event: NSEvent) {
        let action = pinned
        pinned = nil
        isPressed = false
        // The second click of a double click whose first took a row away belongs to that row.
        guard let action, takesPresses, holds(event), ClickSeries.takesEvent(by: clicks) else { return }
        action()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isHovering = false
        isPressed = false
        pinned = nil
    }

    // MARK: Keyboard and VoiceOver

    /// Tab reaches it when the Mac moves the keyboard to every control. A click leaves the keyboard
    /// where it was, so a field beside it keeps what is typed.
    override var acceptsFirstResponder: Bool { takesPresses && NSApplication.shared.currentEvent?.type != .leftMouseDown }
    override var canBecomeKeyView: Bool { super.canBecomeKeyView && NSApplication.shared.isFullKeyboardAccessEnabled }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    /// Space and Return press it, once for each time the key goes down.
    override func keyDown(with event: NSEvent) {
        guard Key.press.contains(event.keyCode), event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else {
            return super.keyDown(with: event)
        }
        if takesPresses, !event.isARepeat { onPress?() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard takesPresses, let onPress else { return false }
        onPress()
        return true
    }
}

/// Keys by their place on the keyboard, the same on every layout.
enum Key {
    static let press: Set<UInt16> = [36, 49, 76]
    static let escape: UInt16 = 53
    static let left: UInt16 = 123
    static let right: UInt16 = 124
    static let down: UInt16 = 125
    static let up: UInt16 = 126
}

/// The one button of the app: a title, a symbol or both on a machined plate.
final class OpticalButton: Pressable {
    enum Style: Sendable {
        /// The default.
        case raised
        /// Something to copy, sunk into its bar.
        case recessed
        /// No plate until the pointer is on it. Toolbars and rows.
        case subtle
        /// The one ordinary confirm of a panel.
        case primary
        /// Only for outside control.
        case clay
        /// Only for a decision that waits for the owner.
        case amber
        /// Only for an action that ends or erases something.
        case carmine
        /// Sent and not done yet.
        case ghost
    }

    var title: String { didSet { if title != oldValue { words.text = title } } }
    var style: Style { didSet { if style != oldValue { needsDisplay = true } } }
    /// Held down: a toggle that is on, or the button of an open menu.
    var isOn = false { didSet { if isOn != oldValue { needsDisplay = true } } }
    /// What it does was sent and is not done: a spinner in the place of its content, whose width it
    /// keeps, and no press.
    var isBusy = false { didSet { if isBusy != oldValue { showBusy() } } }

    private let words: OpticalLabel
    private let glyph: Glyph?
    private let content: Stack
    private let spinner: Spinner

    /// A button with a symbol and no title is square, and reads `label` or its `tip`.
    init(
        _ title: String = "", symbol: String? = nil, style: Style = .raised, compact: Bool = false, id: String? = nil,
        label: String? = nil, tip: String? = nil, onPress: (@MainActor () -> Void)? = nil
    ) {
        self.title = title
        self.style = style
        let iconOnly = title.isEmpty
        words = OpticalLabel(title, size: compact ? Plex.Size.small : Plex.Size.body, weight: .medium)
        glyph = symbol.map { Glyph($0, size: iconOnly ? (compact ? 11 : 13) : (compact ? 10 : 11)) }
        content = .row([glyph, iconOnly ? nil : words].compactMap { $0 }, spacing: 6).hug()
        spinner = Spinner(size: compact ? 10 : 12)
        super.init(label: label ?? (iconOnly ? tip ?? "" : title), id: id, tip: tip)
        self.onPress = onPress

        let height = Metrics.controlHeight(compact: compact)
        center(content)
        center(spinner)
        spinner.isHidden = true
        fix(width: iconOnly ? height : nil, height: height)
        if !iconOnly {
            widthAnchor.constraint(equalTo: content.widthAnchor, constant: compact ? 16 : 24).isActive = true
        }
        setContentHuggingPriority(.required, for: .horizontal)
    }

    override var takesPresses: Bool { super.takesPresses && !isBusy }

    private func showBusy() {
        spinner.isHidden = !isBusy
        content.alphaValue = isBusy ? 0 : 1
        setAccessibilityValue(isBusy ? "In progress" : nil)
        needsDisplay = true
    }

    override func updateLayer() {
        super.updateLayer()
        let lit = isOn || phase != .rest
        let (surface, ink): (Plate.Style?, Paint) = switch style {
        case .raised: (isOn ? .well : .raised, .ink)
        case .recessed: (.recessed, lit ? .ink : .ink2)
        case .subtle: (isOn || phase == .pressed ? .well : phase == .hover ? .flat(.e3) : nil, lit ? .ink : .ink2)
        case .primary: (.primary, .invInk)
        case .clay: (.accent, .invInk)
        case .amber: (.amber, .onAmber)
        case .carmine: (.carmine, .onDanger)
        case .ghost: (.ghost, .ink2)
        }
        plate.style = surface
        words.paint = ink
        glyph?.paint = ink
        spinner.paint = ink
        setAccessibilitySelected(isOn)
    }
}
