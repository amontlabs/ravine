import AppKit
import WebKit

/// What a key held down may do again: move, and type. What a key does to a computer, to a question or
/// to a list it does once for each press, so that a key held a moment too long never answers what its
/// first press brought on screen.
enum KeyRepeat {
    /// What takes the keys of a window.
    enum Focus: Equatable, Sendable {
        /// A control, a list, or the window itself.
        case nothing
        /// A field of one line, where Return submits.
        case field
        /// A text of several lines, where Return is typed.
        case text
        /// A page of a computer, whose keys are its own.
        case page
    }

    /// The plain values of a key event, which can leave the event's own closure.
    struct Press: Equatable, Sendable {
        let keyCode: UInt16
        let modifiers: NSEvent.ModifierFlags
        /// What the key gives, as the menus read it with Command down: on a keyboard that is not Latin,
        /// that is the Latin letter, and not the one the key types.
        let characters: String?
        let unmodified: String?
        let isRepeat: Bool
        let windowNumber: Int

        nonisolated init(_ event: NSEvent) {
            keyCode = event.keyCode
            modifiers = event.modifierFlags
            unmodified = event.charactersIgnoringModifiers?.lowercased()
            characters = modifiers.contains(.command) ? event.characters?.lowercased() : unmodified
            isRepeat = event.isARepeat
            windowNumber = event.windowNumber
        }
    }

    private static let returnKeys: Set<UInt16> = [36, 76]
    private static let escapeKey: UInt16 = 53
    private static let deleteKeys: Set<UInt16> = [51, 117]
    /// Tab, Home, Page Up, End, Page Down and the arrows.
    private static let movingKeys: Set<UInt16> = [48, 115, 116, 119, 121, 123, 124, 125, 126]
    private static let movingLetters: Set<String> = ["h", "j", "k", "l"]
    /// Undo, redo and paste.
    private static let editingLetters: Set<String> = ["z", "v"]

    /// Whether `press` is a repeat that would act, and is to be dropped.
    static func acts(_ press: Press, focus: Focus) -> Bool {
        guard press.isRepeat, !movingKeys.contains(press.keyCode) else { return false }
        // Whether the app's own menus have the key is asked apart (`acts(_:on:menu:)`).
        if focus == .page { return false }
        let typing = focus != .nothing
        if press.modifiers.contains(.command) {
            return !typing || !(deleteKeys.contains(press.keyCode) || editingLetters.contains(press.characters ?? ""))
        }
        if returnKeys.contains(press.keyCode) || press.keyCode == escapeKey { return focus != .text }
        if typing { return false }
        return press.modifiers.contains(.control) || !movingLetters.contains(press.characters ?? "")
    }

    @MainActor
    /// Whether `press` is a repeat to drop in `window`.
    static func acts(_ press: Press, in window: NSWindow?) -> Bool {
        let focus = focus(in: window)
        guard focus == .page, let page = window?.firstResponder else { return acts(press, focus: focus) }
        return acts(press, on: page, menu: NSApplication.shared.mainMenu)
    }

    /// Whether `press` is a repeat of a key of the app's menus while `page` has the keys. Every other
    /// key is the page's own, and so is a command of the menus that is done to the page, such as Cut.
    @MainActor
    static func acts(_ press: Press, on page: NSResponder, menu: NSMenu?) -> Bool {
        guard press.isRepeat, press.modifiers.contains(.command), !(press.characters.map(editingLetters.contains) ?? false)
        else { return false }
        return (menu?.items ?? []).contains { item in
            if let submenu = item.submenu { return acts(press, on: page, menu: submenu) }
            return isKey(press, of: item) && !(item.target == nil && item.action.map(page.responds(to:)) ?? false)
        }
    }

    @MainActor
    private static func isKey(_ press: Press, of item: NSMenuItem) -> Bool {
        let key = item.keyEquivalent.lowercased()
        guard !key.isEmpty, key == press.characters || key == press.unmodified else { return false }
        // A letter with Shift is another key than the letter, and a menu can say it with a capital.
        // Any other sign may need Shift to be typed at all, on one keyboard and not on another.
        let isLetter = key != key.uppercased()
        var asked = item.keyEquivalentModifierMask
        if isLetter, item.keyEquivalent != key { asked.insert(.shift) }
        let compared: NSEvent.ModifierFlags = isLetter ? [.command, .option, .control, .shift] : [.command, .option, .control]
        return press.modifiers.intersection(compared) == asked.intersection(compared)
    }

    @MainActor
    static func focus(in window: NSWindow?) -> Focus {
        guard let window else { return .nothing }
        // The name typed in a save panel is a field of another process.
        if window is NSSavePanel { return .field }
        var responder = window.firstResponder
        if let text = responder as? NSTextView { return text.isFieldEditor ? .field : text.isEditable ? .text : .nothing }
        if responder is NSText || responder is NSTextField { return .field }
        while let view = responder as? NSView {
            if view is WKWebView { return .page }
            responder = view.superview
        }
        return .nothing
    }
}
