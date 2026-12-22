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

    static func key(_ code: UInt16, _ text: String) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
    }

    /// `keyCode` raises an exception on a mouse event, which would end the app on a click.
    @Test func aMousePressIsReadWithoutItsKey() {
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
            let (read, code) = KeyboardFocusTracker.values(of: Self.mouse(type))
            #expect(read == type)
            #expect(code == nil)
        }
        let (read, code) = KeyboardFocusTracker.values(of: Self.key(48, "\t"))
        #expect(read == .keyDown)
        #expect(code == 48)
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

    /// The record's table rings only with the focus, no line selected, and the keyboard moving.
    @Test func theRecordTableRingsOnlyForTheKeyboardWithNothingSelected() {
        #expect(RecorderTableView.showsFocusRing(isFocused: true, hasSelection: false, isKeyboardNavigating: true))
        #expect(!RecorderTableView.showsFocusRing(isFocused: true, hasSelection: true, isKeyboardNavigating: true))
        #expect(!RecorderTableView.showsFocusRing(isFocused: true, hasSelection: false, isKeyboardNavigating: false))
        #expect(!RecorderTableView.showsFocusRing(isFocused: false, hasSelection: false, isKeyboardNavigating: true))
    }
}
