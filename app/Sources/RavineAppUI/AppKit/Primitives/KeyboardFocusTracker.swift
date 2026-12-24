import AppKit
import Observation
import RavineAppCore

/// Keys by their place on the keyboard, the same on every layout.
enum Key {
    static let press: Set<UInt16> = [36, 49, 76]
    static let returns: Set<UInt16> = [36, 76]
    static let tab: UInt16 = 48
    static let escape: UInt16 = 53
    static let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126

    /// Escape alone, or with Shift.
    static func isEscape(_ event: NSEvent) -> Bool { event.type == .keyDown && event.keyCode == escape && event.isPlain }
}

extension NSEvent {
    /// The modifiers a shortcut is told by.
    var held: ModifierFlags { modifierFlags.intersection([.command, .option, .control, .shift]) }
    /// Held with none of Command, Control and Option.
    var isPlain: Bool { held.subtracting(.shift).isEmpty }
}

/// The event the app is handling. A view reads it here when AppKit hands it none.
@MainActor
enum CurrentEvent {
    static var read: () -> NSEvent? = { NSApp?.currentEvent }
}

/// Whether the person is moving through the app with the keyboard, which is when a control shows its focus
/// ring: Tab and the arrows turn it on, and a press of the mouse turns it off. Its monitor also drops each
/// repeat of a held key that would act (`KeyRepeat`) before a button, a field or a menu sees it.
@MainActor @Observable
final class KeyboardFocusTracker {
    static let shared = KeyboardFocusTracker()

    /// Posted on the main thread when a ring may come or go, for a view that draws its own.
    static let didChangeNotification = Notification.Name("RavineKeyboardFocusTrackerDidChange")
    static let navigationKeys: Set<UInt16> = [Key.tab, Key.left, Key.right, Key.down, Key.up]

    private(set) var isKeyboardNavigating = false {
        didSet { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
    }
    /// Changes each time a window takes or loses the keyboard.
    private var keyWindows = 0 {
        didSet { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
    }
    @ObservationIgnored private var monitor: Any?

    private init() {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyWindowChanged), name: name, object: nil)
        }
    }

    @objc private func keyWindowChanged() { keyWindows += 1 }

    /// Whether `view` shows a ring: it has the keyboard of the window that has the keys, and the person moves
    /// by the keyboard.
    func rings(_ view: NSView) -> Bool {
        _ = keyWindows
        return isKeyboardNavigating && view.window?.isKeyWindow == true && view.window?.firstResponder === view
    }

    /// Starts watching, once however often it is called.
    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { event in
            // Only plain values leave the event: it is not Sendable.
            let press = event.type == .keyDown ? KeyRepeat.Press(event) : nil
            return MainActor.assumeIsolated {
                KeyboardFocusTracker.shared.passes(press, in: press.flatMap { NSApp.window(withWindowNumber: $0.windowNumber) })
            } ? event : nil
        }
    }

    /// Takes a key pressed, or nil for a press of the mouse. Whether it goes on to the app.
    func passes(_ press: KeyRepeat.Press?, in window: NSWindow?) -> Bool {
        note(type: press == nil ? .leftMouseDown : .keyDown, keyCode: press?.keyCode)
        return press.map { !KeyRepeat.acts($0, in: window) } ?? true
    }

    /// Takes one event. `keyCode` is the key of a key event and nil for any other.
    func note(type: NSEvent.EventType, keyCode: UInt16?) {
        let isKey = type == .keyDown, navigates = isKey && (isKeyboardNavigating || keyCode.map(Self.navigationKeys.contains) == true)
        if navigates != isKeyboardNavigating { isKeyboardNavigating = navigates }
    }

    /// The type of an event and, for a key event only, its key: AppKit raises an exception when it is read on
    /// a mouse event.
    nonisolated static func values(of event: NSEvent) -> (NSEvent.EventType, UInt16?) {
        (event.type, event.type == .keyDown ? event.keyCode : nil)
    }

    /// The lens of a digit alone, by the place of its key: the row of digits types signs on AZERTY.
    static func lens(for press: KeyRepeat.Press) -> ComputerLens? {
        guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return nil }
        return lensKeys[press.keyCode]
    }

    private static let lensKeys: [UInt16: ComputerLens] = [18: .record, 19: .diff, 20: .network, 21: .traffic]
}
