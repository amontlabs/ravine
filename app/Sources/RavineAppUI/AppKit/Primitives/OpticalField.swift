import AppKit

/// A field of one line, sunk into its surface. It never holds a secret: a secret is typed into a
/// field that hides it.
final class OpticalField: Pane, NSTextFieldDelegate {
    /// The person changed the text. Setting `text` calls nothing.
    var onChange: (@MainActor (String) -> Void)?
    var onSubmit: (@MainActor () -> Void)?
    /// Whether Escape was used here. When it was not, it goes on to what is around the field.
    var onEscape: (@MainActor () -> Bool)?
    /// Down is 1 and up is -1, for a field over a list.
    var onArrow: (@MainActor (Int) -> Void)?
    /// Backspace with nothing left to erase.
    var onDeleteWhenEmpty: (@MainActor () -> Void)?

    var text: String {
        get { input.stringValue }
        set { if input.stringValue != newValue { input.stringValue = newValue } }
    }
    var placeholder: String { didSet { if placeholder != oldValue { showPlaceholder() } } }
    var isEnabled: Bool {
        get { input.isEnabled }
        set {
            guard newValue != input.isEnabled else { return }
            if !newValue { blur() }
            input.isEnabled = newValue
            alphaValue = newValue ? 1 : Metrics.disabledOpacity
            window?.invalidateCursorRects(for: self)
        }
    }

    private(set) var isEditing = false { didSet { plate.isRinged = isEditing } }
    let input = Input()
    private let plate = PlateView(.recessed)

    /// `id` and `label` are those of the text itself. `accessory` stands after it, such as a key cap
    /// or a button that empties the field.
    init(
        _ placeholder: String, id: String? = nil, label: String? = nil, face: OpticalLabel.Face = .sans, compact: Bool = false,
        symbol: String? = nil, accessory: NSView? = nil
    ) {
        self.placeholder = placeholder
        super.init()
        let size = Metrics.controlTextSize(compact: compact).rawValue
        input.font = face == .mono ? Plex.mono(size - 1) : Plex.sans(size)
        input.textColor = Paint.ink.color
        input.delegate = self
        input.onFocus = { [weak self] in self?.isEditing = true }
        input.setAccessibilityLabel(label ?? placeholder)
        if let id { input.setAccessibilityIdentifier(id) }

        let glyph = symbol.map { Glyph($0, size: compact ? 10 : 11, .ink3) }
        pin(plate)
        pin(Stack.row([glyph, input, accessory].compactMap { $0 }, spacing: 6), x: compact ? 7 : 9)
        fix(height: Metrics.controlHeight(compact: compact))
        showPlaceholder()
    }

    /// Escape takes the keyboard out of the field, and closes nothing around it.
    func leavingOnEscape() -> OpticalField {
        onEscape = { [weak self] in
            self?.blur()
            return true
        }
        return self
    }

    /// Puts the keyboard in the field, with its text selected.
    func focus() { window?.makeFirstResponder(input) }

    /// Takes the keyboard out of the field and leaves its text.
    func blur() { if isEditing { window?.takeKeyboardBack() } }

    private func showPlaceholder() {
        input.placeholderAttributedString = NSAttributedString(
            string: placeholder, attributes: [.font: input.font ?? Plex.sans(), .foregroundColor: Paint.ink3.color])
    }

    // MARK: Pointer

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { if isEnabled { focus() } }
    override func resetCursorRects() { addCursorRect(bounds, cursor: isEnabled ? .iBeam : .arrow) }

    // MARK: Editing

    func controlTextDidChange(_ notification: Notification) { onChange?(text) }
    func controlTextDidEndEditing(_ notification: Notification) { isEditing = false }

    override func takeEscape() -> Bool { onEscape?() ?? false }

    /// The keys that are not text. True for those used here, which the field then leaves alone.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline(_:)):
            guard let onSubmit else { return false }
            onSubmit()
        // On its own the field would offer to complete the word.
        case #selector(NSResponder.cancelOperation(_:)): cancelOperation(control)
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard let onArrow else { return false }
            onArrow(command == #selector(NSResponder.moveDown(_:)) ? 1 : -1)
        case #selector(NSResponder.deleteBackward(_:)):
            guard text.isEmpty, let onDeleteWhenEmpty else { return false }
            onDeleteWhenEmpty()
        default:
            return false
        }
        return true
    }

    /// The text itself, with no bezel of its own.
    final class Input: NSTextField {
        fileprivate var onFocus: (@MainActor () -> Void)?

        fileprivate init() {
            super.init(frame: .zero)
            isBordered = false
            drawsBackground = false
            focusRingType = .none
            lineBreakMode = .byTruncatingTail
            cell?.isScrollable = true
            cell?.usesSingleLineMode = true
            setContentHuggingPriority(.defaultLow, for: .horizontal)
            setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            (currentEditor() as? NSTextView)?.insertionPointColor = Paint.ink.color
            onFocus?()
            return true
        }
    }
}
