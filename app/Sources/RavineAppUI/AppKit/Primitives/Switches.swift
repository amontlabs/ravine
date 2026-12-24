import AppKit

/// A 26×16pt switch, Clay when on. Its knob is where the engine says it is; `pending` is what was
/// asked and is not done yet, a dashed knob at the other end, and takes no second press.
final class OpticalSwitch: Pressable {
    var isOn: Bool { didSet { if isOn != oldValue { slides = true; show() } } }
    var pending: Bool? { didSet { if pending != oldValue { show() } } }

    private let knob = GhostKnob(radius: 6)
    private var slides = false

    init(isOn: Bool = false, label: String, id: String? = nil, tip: String? = nil, onPress: (@MainActor () -> Void)? = nil) {
        self.isOn = isOn
        super.init(label: label, id: id, tip: tip, radius: 8)
        self.onPress = onPress
        pin(knob)
        fix(width: 26, height: 16)
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.switch)
        show()
    }

    override var takesPresses: Bool { super.takesPresses && pending == nil }

    private func show() {
        setAccessibilityValue(isOn ? 1 : 0)
        needsLayout = true
        needsDisplay = true
    }

    override func updateLayer() {
        super.updateLayer()
        plate.style = isOn ? .flat(.clay) : .recessed
        knob.solid.style = .flat(isOn ? .invInk : phase == .hover ? .e4 : .e3)
    }

    override func layout() {
        super.layout()
        func place(_ on: Bool) -> NSRect { NSRect(x: on ? 12 : 2, y: 2, width: 12, height: 12) }
        knob.place(solid: place(isOn), ghost: pending.map(place), slides: slides)
        slides = false
    }
}

/// A box to opt in with, its words, and why under them.
final class OpticalCheck: Pressable {
    var isOn: Bool { didSet { if isOn != oldValue { show() } } }

    private let box = PlateView(.recessed, radius: DesignTokens.Radius.badge)
    private let check = Glyph("checkmark", size: 9, weight: .bold, .invInk)

    init(_ title: String, why: String? = nil, isOn: Bool = false, id: String? = nil, onPress: (@MainActor () -> Void)? = nil) {
        self.isOn = isOn
        super.init(label: title, id: id)
        self.onPress = onPress
        let words = OpticalLabel(title, size: Plex.Size.small, lines: 0)
        let more = why.map { OpticalLabel($0, .ink3, size: Plex.Size.caption, lines: 0) }
        let text = Stack.column([words, more].compactMap { $0 }, spacing: 2)
        let place = NSView()
        place.fix(width: 14, height: 14)
        place.pin(box)
        place.center(check)
        let row = Stack.row([place, text])
        row.alignment = .top
        pin(row)
        setAccessibilityRole(.checkBox)
        setAccessibilityHelp(why)
        show()
    }

    private func show() {
        check.isHidden = !isOn
        setAccessibilityValue(isOn ? 1 : 0)
        needsDisplay = true
    }

    override func updateLayer() {
        super.updateLayer()
        box.style = isOn ? .flat(.clay) : phase == .rest ? .recessed : .flat(.e3)
    }
}

/// One choice among a few, such as `closed | limited | open`. The knob sits on what the engine says
/// (`active`). A choice that was sent and is not done (`pending`) is a dashed knob with a spinner,
/// also over the solid one: the engine says a narrower choice at once, before it is in force.
final class OpticalSegments<Option: Hashable>: Pane {
    var active: Option? { didSet { if active != oldValue { slides = true; show() } } }
    var pending: Option? { didSet { if pending != oldValue { show() } } }
    var isEnabled = true { didSet { if isEnabled != oldValue { show() } } }
    /// Called for a choice that is neither in force nor under way.
    var onSelect: (@MainActor (Option) -> Void)?

    let segments: [Segment]
    private let options: [Option]
    private let pendingLabel: String
    private let knob = GhostKnob()
    private var slides = false

    /// `pendingLabel` is what VoiceOver reads for a choice under way.
    init(
        _ options: [Option], active: Option?, label: String, id: String? = nil, pendingLabel: String = "", compact: Bool = false,
        title: (Option) -> String, onSelect: (@MainActor (Option) -> Void)? = nil
    ) {
        self.options = options
        self.active = active
        self.pendingLabel = pendingLabel
        self.onSelect = onSelect
        segments = options.map { Segment(title($0), compact: compact) }
        super.init()
        let row = Stack.row(segments, spacing: 0)
        row.distribution = .fillEqually
        pin(PlateView(.recessed))
        pin(knob)
        pin(row, x: 2, y: 2)
        fix(height: compact ? 26 : 30)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(label)
        if let id { setAccessibilityIdentifier(id) }
        for (option, segment) in zip(options, segments) {
            segment.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true
            segment.onPress = { [weak self] in
                guard let self, option != self.active, option != self.pending else { return }
                self.onSelect?(option)
            }
        }
        show()
    }

    private func show() {
        for (option, segment) in zip(options, segments) {
            segment.show(isActive: option == active, isPending: option == pending, pendingLabel)
            segment.isEnabled = isEnabled
        }
        knob.alphaValue = isEnabled ? 1 : Metrics.disabledOpacity
        needsLayout = true
    }

    override func layout() {
        super.layout()
        func place(_ option: Option?) -> NSRect? {
            guard let index = option.flatMap(options.firstIndex(of:)) else { return nil }
            let width = (bounds.width - 4) / CGFloat(options.count)
            return NSRect(x: 2 + CGFloat(index) * width, y: 2, width: width, height: bounds.height - 4)
        }
        knob.place(solid: place(active), ghost: place(pending), slides: slides)
        slides = false
    }

    /// The arrows move the keyboard along the choices. Only a press asks for one: a choice may cut a
    /// computer off its network.
    override func keyDown(with event: NSEvent) {
        let step = event.keyCode == Key.right ? 1 : event.keyCode == Key.left ? -1 : 0
        guard step != 0, let at = segments.firstIndex(where: { $0 === window?.firstResponder }) else {
            return super.keyDown(with: event)
        }
        if segments.indices.contains(at + step) { window?.makeFirstResponder(segments[at + step]) }
    }
}

/// One choice of an `OpticalSegments`.
final class Segment: Pressable {
    private let words: OpticalLabel
    private let spinner = Spinner(size: 10)
    private var isActive = false

    fileprivate init(_ title: String, compact: Bool) {
        words = OpticalLabel(title, size: compact ? Plex.Size.small : Plex.Size.body, weight: .medium)
        super.init(label: title, id: nil, radius: DesignTokens.Radius.badge)
        let row = Stack.row([spinner, words], spacing: 6)
        center(row)
        widthAnchor.constraint(greaterThanOrEqualTo: row.widthAnchor, constant: 16).isActive = true
        setAccessibilityRole(.radioButton)
    }

    fileprivate func show(isActive: Bool, isPending: Bool, _ pendingLabel: String) {
        self.isActive = isActive
        spinner.isHidden = !isPending
        setAccessibilityValue(isActive ? 1 : 0)
        setAccessibilityValueDescription(isPending ? pendingLabel : nil)
        needsDisplay = true
    }

    override func updateLayer() {
        super.updateLayer()
        words.paint = isActive || phase != .rest ? .ink : .ink2
    }
}
