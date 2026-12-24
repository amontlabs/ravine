import AppKit
import RavineAppCore
import RavineClient

// A secret is typed into a field that hides it, and goes from the field straight into
// `SecretBytes`. It is never a `String` the app keeps, and no view reads it.
//
// What cannot be kept out of reach: AppKit holds the typed text in the field and in its field
// editor, and `stringValue` hands out a `String` that Swift cannot wipe. So the text stays in
// those for as short a time as possible: the field empties itself, its editor and the editor's
// undo actions as soon as the bytes are taken, and whenever it leaves the screen.
//
// Nothing tells how a secret is typed. The field says whether it holds something, never how
// much, and it calls nobody on each key. Of the keys pressed in it the trace names Escape, Return
// and Tab alone, without their modifiers and without saying whether a key repeats. Anything else
// typed leaves one `input.secretInput` mark for the whole time the field has the keyboard.

/// A single-line field for a secret. Its owner reads the secret with `takeSecretBytesAndClear()`
/// when the person confirms.
final class SecretField: NSSecureTextField, NSTextFieldDelegate {
    /// True while nothing is typed.
    private(set) var isEmpty = true
    /// What was pasted last is of several lines, and was left out: a value is one line.
    private(set) var refusesLines = false
    /// `isEmpty` or `refusesLines` changed.
    var onChange: (() -> Void)?
    /// Return was pressed in the field. While it is nil, Return is left to the window, so a
    /// panel's default button can take it.
    var onSubmit: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    /// Takes the keyboard as soon as the field is in a window.
    var focusWhenAttached = false
    /// The tracer told that a secret's field has the keyboard, so that it keeps nothing typed.
    var tracer = AppTracer.shared

    private var marksInput = true
    private var hasKeyboard = false {
        didSet {
            guard hasKeyboard != oldValue else { return }
            tracer.setSecretFieldActive(hasKeyboard)
            tracer.record(category: .focus, name: "focus.secretField", fields: ["secretFieldActive": String(hasKeyboard)])
            marksInput = true
            onFocusChange?(hasKeyboard)
        }
    }

    init(placeholder: String, identifier: String? = nil, compact: Bool = false) {
        super.init(frame: .zero)
        super.delegate = self
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        allowsEditingTextAttributes = false
        isAutomaticTextCompletionEnabled = false
        lineBreakMode = .byClipping
        cell?.usesSingleLineMode = true
        cell?.isScrollable = true
        let font = LensFont.sans(compact ? DesignTokens.FontSize.small : DesignTokens.FontSize.body)
        self.font = font
        textColor = LensPaint.ink
        placeholderAttributedString = NSAttributedString(
            string: placeholder, attributes: [.foregroundColor: LensPaint.ink3, .font: font])
        setAccessibilityLabel(placeholder)
        setAccessibilityIdentifier(identifier)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The field is its own delegate from the start and stays it, so it alone hears the commands
    /// typed in it. Nothing is set here, not even the field again: AppKit lets the delegate go
    /// while the field is freed, when no reference to the field may be made.
    override var delegate: (any NSTextFieldDelegate)? {
        get { super.delegate }
        set {}
    }

    // MARK: The secret

    /// Reads the typed text into new `SecretBytes` as UTF-8, empties the field at once, and
    /// returns the bytes. `nil` when nothing is typed, or when the text could not be copied
    /// whole: bytes that were not filled in are wiped and never handed on.
    func takeSecretBytesAndClear() -> SecretBytes? {
        defer { clear() }
        // While the field is edited its text is in the field editor, whose own storage is read
        // in place. `stringValue` would copy the text into a Swift `String`.
        let editor = currentEditor() as? NSTextView
        let text: NSString = editor?.textStorage?.mutableString ?? (objectValue as? NSString) ?? (stringValue as NSString)
        let length = text.length
        let count = text.lengthOfBytes(using: String.Encoding.utf8.rawValue)
        guard length > 0, count > 0 else { return nil }

        let bytes = SecretBytes(count: count)
        let copied = bytes.withMutableBytes { destination -> Bool in
            guard destination.count == count, let base = destination.baseAddress else { return false }
            var used = 0
            let done = text.getBytes(
                base, maxLength: count, usedLength: &used, encoding: String.Encoding.utf8.rawValue, options: [],
                range: NSRange(location: 0, length: length), remaining: nil)
            return done && used == count
        }
        guard copied else {
            bytes.wipe()
            return nil
        }
        return bytes
    }

    /// Empties the field, its field editor and the editor's undo actions.
    ///
    /// The editor goes first: setting `stringValue` ends the editing, and the editor is gone by
    /// then. Only the actions that touch the editor's own text are dropped from the undo stack,
    /// since the window's stack holds work that has nothing to do with a secret.
    func clear() {
        if let editor = currentEditor() as? NSTextView {
            if let storage = editor.textStorage {
                editor.undoManager?.removeAllActions(withTarget: storage)
                storage.setAttributedString(NSAttributedString())
            }
            editor.undoManager?.removeAllActions(withTarget: editor)
            editor.string = ""
        }
        stringValue = ""
        // Editing ended with no word from AppKit: the tracer is told that the keyboard left.
        if currentEditor() == nil { hasKeyboard = false }
        note(isEmpty: true, refusesLines: false)
    }

    /// Puts the cursor in the field.
    func focus() {
        guard isEnabled else { return }
        window?.makeFirstResponder(self)
    }

    private func note(isEmpty: Bool, refusesLines: Bool) {
        guard isEmpty != self.isEmpty || refusesLines != self.refusesLines else { return }
        self.isEmpty = isEmpty
        self.refusesLines = refusesLines
        onChange?()
    }

    // MARK: Leaving the screen

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, window != nil { leaveScreen() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidHide() {
        super.viewDidHide()
        leaveScreen()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard focusWhenAttached, window != nil else { return }
        focusWhenAttached = false
        Task { [weak self] in self?.focus() }
    }

    /// The field left the window or was hidden, as a dock or a panel that closes takes it off
    /// the screen: its text is emptied at once. AppKit may not end the editing of a field that
    /// leaves the screen, so the tracer is told here that the keyboard left it.
    private func leaveScreen() {
        clear()
        hasKeyboard = false
    }

    /// AppKit drops the first responder of a field that is disabled without saying so.
    override var isEnabled: Bool {
        didSet { if !isEnabled { hasKeyboard = false } }
    }

    // MARK: Editing

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            hardenEditor()
            hasKeyboard = true
        }
        return accepted
    }

    override func textDidBeginEditing(_ notification: Notification) {
        super.textDidBeginEditing(notification)
        hardenEditor()
        hasKeyboard = true
    }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        if marksInput {
            marksInput = false
            tracer.record(category: .input, name: "input.secretInput")
        }
        note(isEmpty: ((currentEditor() as? NSTextView)?.textStorage?.length ?? 0) == 0, refusesLines: false)
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        hasKeyboard = false
    }

    /// The field editor is shared by the fields of a window and takes back its defaults each
    /// time it moves. Everything that would keep or change what is typed is turned off: undo,
    /// spelling, substitutions, completions and rich text.
    func hardenEditor() {
        guard let editor = currentEditor() as? NSTextView else { return }
        editor.allowsUndo = false
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.insertionPointColor = LensPaint.ink
    }

    /// Takes what is pasted as `ravine secrets add` does: one newline at the end is the end of
    /// the copied line and not part of the value, and text of several lines is left out whole.
    /// AppKit would put a space in the place of each newline, in a value nobody can see.
    @objc(textView:shouldChangeTextInRange:replacementString:)
    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString text: String?) -> Bool {
        guard let text, text.contains(where: \.isNewline) else { return true }
        let line = text.last?.isNewline == true ? text.dropLast() : text[...]
        guard !line.contains(where: \.isNewline) else {
            note(isEmpty: isEmpty, refusesLines: true)
            NSSound.beep()
            return false
        }
        if !line.isEmpty { textView.insertText(String(line), replacementRange: range) }
        return false
    }

    /// The keys that leave or confirm the field are the only ones the trace names.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.cancelOperation(_:)):
            trace(key: "escape")
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            trace(key: "tab")
        case #selector(NSResponder.insertNewline(_:)):
            trace(key: "return")
            if let onSubmit {
                onSubmit()
                return true
            }
        default:
            break
        }
        return false
    }

    private func trace(key: String) {
        tracer.record(
            category: .input, name: "input.keyDown",
            fields: ["keyName": key, "modifiers": TraceRedaction.redactedToken])
    }
}
