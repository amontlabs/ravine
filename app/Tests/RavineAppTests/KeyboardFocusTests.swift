import AppKit
import Foundation
import Testing

@testable import RavineAppUI

/// Where keyboard focus is shown: only while the person moves with the keyboard, and a mouse
/// press never reads what only a key event has.
@MainActor
@Suite(.serialized) struct KeyboardFocusTests {
    static func mouse(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// A key held down acts once: what repeats is moving, and typing.
    @Test func aHeldKeyMovesAndTypesButNeverActs() {
        func press(_ code: UInt16, _ text: String, _ modifiers: NSEvent.ModifierFlags = [], held: Bool = true) -> KeyRepeat.Press {
            Self.press(code, text, modifiers, held: held)
        }
        let everywhere: [KeyRepeat.Focus] = [.nothing, .field, .text, .page]
        // Command-Return answers, whatever has the focus; so do the shortcuts of the menus.
        for (code, text) in [(36, "\r"), (76, "\u{3}"), (45, "n"), (12, "q"), (40, "k")] as [(UInt16, String)] {
            for focus in everywhere where focus != .page {
                #expect(KeyRepeat.acts(press(code, text, .command), focus: focus), "\(text) \(focus)")
                #expect(!KeyRepeat.acts(press(code, text, .command, held: false), focus: focus), "pressed once")
            }
        }
        // Return, Space and Escape press what has the focus; Return submits a field.
        for focus in [KeyRepeat.Focus.nothing, .field] { #expect(KeyRepeat.acts(press(36, "\r"), focus: focus)) }
        #expect(!KeyRepeat.acts(press(36, "\r"), focus: .text) && !KeyRepeat.acts(press(36, "\r"), focus: .page))
        #expect(KeyRepeat.acts(press(49, " "), focus: .nothing) && !KeyRepeat.acts(press(49, " "), focus: .field))
        #expect(KeyRepeat.acts(press(53, "\u{1B}"), focus: .nothing) && KeyRepeat.acts(press(53, "\u{1B}"), focus: .field))
        // T takes a checkpoint, V verifies, Delete deletes: in a field they type.
        for (code, text) in [(17, "t"), (9, "v"), (15, "r"), (51, "\u{7F}")] as [(UInt16, String)] {
            #expect(KeyRepeat.acts(press(code, text), focus: .nothing))
            #expect(!KeyRepeat.acts(press(code, text), focus: .field))
        }
        for code: UInt16 in [123, 124, 125, 126, 116, 121, 48] {
            for focus in everywhere { #expect(!KeyRepeat.acts(press(code, ""), focus: focus)) }
        }
        for text in ["j", "k", "h", "l"] { #expect(!KeyRepeat.acts(press(38, text), focus: .nothing)) }
        #expect(!KeyRepeat.acts(press(51, "\u{7F}", .command), focus: .field) && !KeyRepeat.acts(press(6, "z", .command), focus: .field))
    }

    static func press(
        _ code: UInt16, _ text: String, _ modifiers: NSEvent.ModifierFlags = [], held: Bool = true, unmodified: String? = nil
    ) -> KeyRepeat.Press {
        KeyRepeat.Press(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: text, charactersIgnoringModifiers: unmodified ?? text, isARepeat: held, keyCode: code)!)
    }

    /// With Command down a keyboard that is not Latin gives the letter its menus have, which is not the
    /// one it types: Russian, Greek and Hebrew here, then Dvorak with QWERTY under Command.
    @Test func undoAndPasteRepeatOnEveryLayout() {
        for typed in ["я", "ζ", "ז", ";"] {
            #expect(!KeyRepeat.acts(Self.press(6, "z", .command, unmodified: typed), focus: .field), "\(typed)")
            #expect(!KeyRepeat.acts(Self.press(6, "Z", [.command, .shift], unmodified: typed.uppercased()), focus: .text), "redo, \(typed)")
        }
        #expect(!KeyRepeat.acts(Self.press(9, "v", .command, unmodified: "м"), focus: .field))
        #expect(KeyRepeat.acts(Self.press(45, "n", .command, unmodified: "z"), focus: .field), "New Computer, whatever it types")
    }

    /// A page gets the repeats of its own keys, Command ones too. Those of the app's menus act once.
    @Test func aPageGetsTheRepeatsOfItsOwnKeys() {
        final class Page: NSView { @objc func copy(_ sender: Any?) {} }
        let page = Page(), target = NSObject(), menu = NSMenu(), file = NSMenu(), top = NSMenuItem()
        menu.addItem(top)
        top.submenu = file
        func item(_ key: String, _ modifiers: NSEvent.ModifierFlags, _ action: Selector, to target: NSObject? = nil) {
            let item = NSMenuItem(title: key, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            file.addItem(item)
        }
        item("n", .command, #selector(NSObject.isProxy), to: target)
        item("q", [.command, .option], #selector(NSObject.isProxy), to: target)
        item("c", .command, #selector(NSText.copy(_:)))
        item("w", .command, #selector(NSWindow.performClose(_:)))
        func dropped(_ code: UInt16, _ text: String, _ modifiers: NSEvent.ModifierFlags = .command, held: Bool = true) -> Bool {
            KeyRepeat.acts(Self.press(code, text, modifiers, held: held), on: page, menu: menu)
        }
        #expect(!dropped(30, "]") && !dropped(36, "\r") && !dropped(40, "k") && !dropped(12, "q"), "keys of its own")
        #expect(dropped(45, "n") && dropped(12, "q", [.command, .option]) && dropped(13, "w"), "the app's")
        #expect(!dropped(8, "c"), "a command of the menus that is done to the page")
        #expect(!dropped(45, "n", held: false) && !dropped(45, "n", []))
        // A letter with Shift is another key, unless a menu asks for it so.
        item("P", .command, #selector(NSObject.isProxy), to: target)
        item("r", [.command, .shift], #selector(NSObject.isProxy), to: target)
        item("+", .command, #selector(NSObject.isProxy), to: target)
        #expect(!dropped(45, "n", [.command, .shift]) && !dropped(35, "p") && !dropped(15, "r"), "the page's")
        #expect(dropped(35, "p", [.command, .shift]) && dropped(15, "r", [.command, .shift]), "the app's")
        #expect(dropped(24, "+", [.command, .shift]) && dropped(24, "+"), "a sign some keyboards type with Shift")
        #expect(dropped(45, "n", [.command, .capsLock]))
    }

    /// A held key that acts is dropped before a button, a field or a menu of the window sees it.
    @Test func aHeldCommandReturnReachesNoShortcut() {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: .titled, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { KeyboardFocusTracker.shared.note(type: .leftMouseDown, keyCode: nil) }
        func goesOn(held: Bool, _ code: UInt16 = 36, _ modifiers: NSEvent.ModifierFlags = .command) -> Bool {
            KeyboardFocusTracker.shared.passes(Self.press(code, "", modifiers, held: held), in: window)
        }
        #expect(goesOn(held: false))
        #expect(!goesOn(held: true))
        #expect(goesOn(held: true, 125, []), "an arrow goes on moving")
        #expect(KeyboardFocusTracker.shared.passes(nil, in: window), "a press of the mouse")
    }

    static func key(_ code: UInt16, _ text: String) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
    }

    /// `keyCode` raises an exception on a mouse event, which would end the app on a click.
    @Test func aMousePressIsReadWithoutItsKey() {
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
            #expect(KeyboardFocusTracker.press(of: Self.mouse(type)) == nil)
        }
        #expect(KeyboardFocusTracker.press(of: Self.key(48, "\t"))?.keyCode == 48)
    }

    @Test func tabAndArrowsTurnTheRingsOnAndAPressTurnsThemOff() {
        let tracker = KeyboardFocusTracker.shared
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(!tracker.isKeyboardNavigating)
        tracker.note(type: .keyDown, keyCode: 0)
        #expect(!tracker.isKeyboardNavigating, "a letter is not a move")
        tracker.note(type: .keyDown, keyCode: 48)
        #expect(tracker.isKeyboardNavigating, "Tab")
        tracker.note(type: .rightMouseDown, keyCode: nil)
        #expect(!tracker.isKeyboardNavigating)
        for arrow: UInt16 in [123, 124, 125, 126] {
            tracker.note(type: .otherMouseDown, keyCode: nil)
            tracker.note(type: .keyDown, keyCode: arrow)
            #expect(tracker.isKeyboardNavigating, "arrow \(arrow)")
        }
        tracker.note(type: .keyDown, keyCode: nil)
        #expect(tracker.isKeyboardNavigating, "a key without a code changes nothing")
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(!tracker.isKeyboardNavigating)
    }

    @Test func escapeFromAnOverlayKeepsKeyboardNavigationForTheDock() {
        let tracker = KeyboardFocusTracker.shared
        let shell = ShellState()
        shell.toggleSecrets(for: .overview)
        shell.open(.jumpTo)
        tracker.note(type: .keyDown, keyCode: 48)
        defer { tracker.note(type: .leftMouseDown, keyCode: nil) }

        tracker.note(type: .keyDown, keyCode: 53)
        shell.close(.jumpTo)

        #expect(tracker.isKeyboardNavigating)
        #expect(shell.overlay == .none)
        #expect(shell.dock(for: .overview)?.isSecrets == true)
    }

    @Test func installingTwiceKeepsOneMonitor() throws {
        let tracker = KeyboardFocusTracker.shared
        // The tracker shows no one its monitor: it is read by its name.
        func monitor() throws -> AnyObject {
            try #require(Mirror(reflecting: tracker).descendant("monitor", "some")) as AnyObject
        }
        tracker.install()
        let first = try monitor()
        tracker.install()
        #expect(try monitor() === first)
    }

    /// A change is posted for the AppKit views that draw their own ring.
    @Test func aChangeIsPosted() {
        let tracker = KeyboardFocusTracker.shared
        tracker.note(type: .leftMouseDown, keyCode: nil)
        // Posted on this thread, so the observer runs before `note` returns.
        final class Count: @unchecked Sendable { var value = 0 }
        let posted = Count()
        let token = NotificationCenter.default.addObserver(
            forName: KeyboardFocusTracker.didChangeNotification, object: nil, queue: nil) { _ in posted.value += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        tracker.note(type: .keyDown, keyCode: 48)
        tracker.note(type: .keyDown, keyCode: 48)
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(posted.value == 2)
    }

    /// The rows of a lens ring only with the focus, no line selected, and the keyboard moving.
    @Test func theRowsRingOnlyForTheKeyboardWithNothingSelected() throws {
        let tracker = KeyboardFocusTracker.shared
        tracker.note(type: .leftMouseDown, keyCode: nil)
        defer { tracker.note(type: .leftMouseDown, keyCode: nil) }
        let table = RowTable(label: "Record"), hosted = HostedView(table, width: 400, height: 200)
        defer { hosted.close() }
        table.show(LatestFirstPage(oldestFirst: (1...3).map { (id: RowID($0), row: RowContent(kind: .fact, spoken: "\($0)")) }))
        func ringed() -> Bool {
            #expect((table.layer?.borderWidth ?? 0 > 0) == table.isRinged)
            return table.isRinged
        }
        #expect(hosted.window.makeFirstResponder(table.table))
        #expect(!ringed(), "a click gave it the keyboard")
        tracker.note(type: .keyDown, keyCode: 48)
        #expect(ringed())
        table.select(RowID(2))
        #expect(!ringed(), "the row says it")
        table.select(nil)
        #expect(ringed())
        #expect(hosted.window.makeFirstResponder(nil))
        #expect(!ringed())
        #expect(hosted.window.makeFirstResponder(table.table))
        #expect(ringed())
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(!ringed())
    }
}
