import AppKit

/// What every control that is pressed shares: its plate, hover and focus ring, one press for each
/// click or key, and what VoiceOver reads.
class Pressable: NSControl {
    /// What a press does. A press runs the action that was there when it began: an action names a
    /// computer or a host of the history it was drawn in, and one set while the mouse is down names
    /// another.
    var onPress: (@MainActor () -> Void)?
    /// The pointer came over the control, or left it: `pointer` says which.
    final var onHover: (@MainActor () -> Void)?
    /// Where on the screen the pointer came over the control; nil while it is not over it.
    private(set) final var pointer: NSPoint? { didSet { onHover?() } }
    let plate: PlateView
    var focusTracker: KeyboardFocusTracker = .shared { didSet { if focusTracker !== oldValue { needsDisplay = true } } }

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
        followPointer()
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

    /// Whether a press does something now: never on a control that is not on screen.
    var takesPresses: Bool { isEnabled && !isHiddenOrHasHiddenAncestor && window != nil }
    override var isEnabled: Bool {
        didSet {
            if !isEnabled { letGo() }
            needsDisplay = true
        }
    }
    override func isAccessibilityEnabled() -> Bool { takesPresses }
    /// Its words are its label: VoiceOver does not read them again inside it.
    override func accessibilityChildren() -> [Any]? { [] }

    var phase: Plate.Phase { !takesPresses ? .rest : isPressed ? .pressed : isHovering ? .hover : .rest }

    /// Called again when the pointer, a press, focus or anything `@Observable` it reads changes.
    override func updateLayer() {
        plate.phase = phase
        plate.isRinged = isEnabled && focusTracker.rings(self)
        alphaValue = isEnabled ? 1 : Metrics.disabledOpacity
    }

    override var wantsUpdateLayer: Bool { true }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    // MARK: Pointer

    /// The bar a control sits in may drag the window. A control never does.
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    /// In a window that never has the keyboard every click is a first one.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { window?.canBecomeKey == false }

    private func holds(_ event: NSEvent) -> Bool {
        window != nil && bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        // The pointer may be over a menu that lies on this control.
        let content = window?.contentView
        let point = content?.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        isHovering = content?.hitTest(point) === self
        if isHovering { pointer = window?.convertPoint(toScreen: event.locationInWindow) ?? point }
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        pointer = nil
    }

    override func mouseDown(with event: NSEvent) {
        guard takesPresses else { return }
        pinned = onPress
        isPressed = true
    }

    override func mouseDragged(with event: NSEvent) { isPressed = pinned != nil && takesPresses && holds(event) }

    override func mouseUp(with event: NSEvent) {
        let action = pinned
        letGo()
        // The second click of a double click whose first took a row away belongs to that row.
        guard let action, takesPresses, holds(event), ClickSeries.takesEvent(by: clicks) else { return }
        action()
    }

    /// Ends a press that does nothing.
    final func letGo() {
        pinned = nil
        isPressed = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        leave()
        // A panel that takes no app forward is used while another app is the active one.
        guard window?.styleMask.contains(.nonactivatingPanel) == true else { return }
        trackingAreas.forEach(removeTrackingArea)
        followPointer(when: .activeAlways)
    }

    override func viewDidHide() {
        super.viewDidHide()
        leave()
    }

    private func leave() {
        isHovering = false
        if pointer != nil { pointer = nil }
        letGo()
    }

    // MARK: Keyboard and VoiceOver

    /// Tab reaches it when the Mac moves the keyboard to every control. A click leaves the keyboard
    /// where it was, so a field beside it keeps what is typed.
    override var acceptsFirstResponder: Bool { takesPresses && CurrentEvent.read()?.type != .leftMouseDown }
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
        guard Key.press.contains(event.keyCode), event.isPlain else { return super.keyDown(with: event) }
        if takesPresses, !event.isARepeat { onPress?() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard takesPresses, let onPress else { return false }
        onPress()
        return true
    }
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
        /// Says that something waits for the owner, and leads to it.
        case waiting
        /// Only for an action that ends or erases something.
        case carmine
        /// Sent and not done yet.
        case ghost
    }

    /// Without a title the button is a square around its symbol.
    var title: String { didSet { if title != oldValue { showTitle() } } }
    var style: Style { didSet { if style != oldValue { needsDisplay = true } } }
    /// Held down: a toggle that is on, or the button of an open menu.
    var isOn = false { didSet { if isOn != oldValue { needsDisplay = true } } }
    /// What it does was sent and is not done: a spinner in the place of its content, whose width it
    /// keeps, and no press.
    var isBusy = false { didSet { if isBusy != oldValue { showBusy() } } }

    let words: OpticalLabel
    let glyph: Glyph?
    private let content: Stack
    private let spinner: Spinner
    private let hasMore: Bool
    /// VoiceOver reads the title, which can change, unless it was given other words.
    private let isReadByTitle: Bool
    private lazy var square = widthAnchor.constraint(equalTo: heightAnchor)
    private lazy var wide = widthAnchor.constraint(equalTo: content.widthAnchor, constant: frameHeight == Metrics.compactHeight ? 16 : 24)
    private let frameHeight: CGFloat

    /// `before` and `after` stand on each side of the title. A button with a symbol alone reads `label` or
    /// its `tip`.
    init(
        _ title: String = "", symbol: String? = nil, style: Style = .raised, compact: Bool = false, id: String? = nil,
        label: String? = nil, tip: String? = nil, face: OpticalLabel.Face = .sans, weight: NSFont.Weight = .medium,
        cut: NSLineBreakMode = .byTruncatingTail, before: [NSView] = [], after: [NSView] = [], onPress: (@MainActor () -> Void)? = nil
    ) {
        self.title = title
        self.style = style
        hasMore = !before.isEmpty || !after.isEmpty
        let iconOnly = title.isEmpty && !hasMore
        isReadByTitle = label == nil && !title.isEmpty
        frameHeight = Metrics.controlHeight(compact: compact)
        words = OpticalLabel(title, face: face, size: (compact ? Plex.Size.small : Plex.Size.body) - (face == .mono ? 1 : 0), weight: weight, cut: cut)
        glyph = symbol.map { Glyph($0, size: iconOnly ? (compact ? 11 : 13) : (compact ? 10 : 11)) }
        content = .row(before + [glyph, words].compactMap { $0 } + after, spacing: 6).hug()
        spinner = Spinner(size: compact ? 10 : 12)
        super.init(label: label ?? (title.isEmpty ? tip ?? "" : title), id: id, tip: tip, radius: style == .waiting ? 10 : DesignTokens.Radius.control)
        self.onPress = onPress
        center(content)
        center(spinner)
        spinner.isHidden = true
        fix(height: frameHeight)
        setContentHuggingPriority(.required, for: .horizontal)
        showTitle()
    }

    /// A button that copies what `text` gives, and says so for a moment.
    static func copying(_ label: String? = nil, style: Style = .raised, _ text: @escaping @MainActor () -> String) -> OpticalButton {
        let title = DesignCopy.Onboarding.copy, symbol = "doc.on.doc", moment = Moment()
        let button = OpticalButton(title, symbol: symbol, style: style, compact: true, label: label)
        button.onPress = { [weak button] in
            let say: @MainActor (String, String) -> Void = { words, mark in
                button?.title = words
                button?.glyph?.symbol = mark
            }
            Clipboard.copy(text())
            moment.show { say(DesignCopy.Onboarding.copied, "checkmark") } then: { say(title, symbol) }
        }
        return button
    }

    override var takesPresses: Bool { super.takesPresses && !isBusy }

    private func showTitle() {
        words.text = title
        words.isHidden = title.isEmpty
        let isSquare = title.isEmpty && !hasMore
        (isSquare ? wide : square).isActive = false
        (isSquare ? square : wide).isActive = true
        if isReadByTitle { setAccessibilityLabel(title) }
    }

    private func showBusy() {
        if isBusy { letGo() }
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
        case .waiting: (.waiting, .amberText)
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

/// A row of a list that is pressed: its views in a line, lit under the pointer and while it is on.
class RowButton: Pressable {
    var isOn = false { didSet { if isOn != oldValue { needsDisplay = true } } }
    private let lit: Paint

    init(
        _ views: [NSView?] = [], label: String = "", id: String? = nil, lit: Paint = .e4, height: CGFloat = DesignTokens.Layout.rowHeight,
        x: CGFloat = 9, spacing: CGFloat = 9, onPress: (@MainActor () -> Void)? = nil
    ) {
        self.lit = lit
        super.init(label: label, id: id, radius: DesignTokens.Radius.badge)
        self.onPress = onPress
        pin(Stack.filled(views.compactMap { $0 }, spacing: spacing), x: x)
        fix(height: height)
        setContentHuggingPriority(.init(1), for: .horizontal)
    }

    override func updateLayer() {
        super.updateLayer()
        plate.style = isOn || phase != .rest ? .flat(lit) : nil
        setAccessibilitySelected(isOn)
    }
}

/// Tells a pointer that came over a row from a row that came under a pointer that stands still, as when a
/// list is narrowed or scrolled by the keyboard: that one takes no pick.
struct PointerRest {
    private var place = NSEvent.mouseLocation

    /// Whether the pointer moved to `place` since it was last asked.
    mutating func moved(to next: NSPoint) -> Bool {
        defer { place = next }
        return next != place
    }
}
