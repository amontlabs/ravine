import AppKit
import Observation
import RavineAppCore

/// The app's one key monitor. It drops each repeat of a held key that would act (`KeyRepeat`) before a
/// button, a field or a menu sees it, and knows whether the person moves by the keyboard, which is
/// when a control shows its focus ring.
@MainActor @Observable
final class AppKitKeyboardFocusTracker {
    static let shared = AppKitKeyboardFocusTracker()

    /// Tab and the arrows turn it on, a press of the mouse turns it off.
    private(set) var isKeyboardNavigating = false
    @ObservationIgnored private var monitor: Any?

    /// Starts watching, once however often it is called.
    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { event in
            // Only plain values leave the event: it is not Sendable.
            let press = event.type == .keyDown ? KeyRepeat.Press(event) : nil
            return MainActor.assumeIsolated { AppKitKeyboardFocusTracker.shared.passes(press) } ? event : nil
        }
    }

    /// Takes a key pressed, or nil for a press of the mouse. Whether it goes on to the app.
    func passes(_ press: KeyRepeat.Press?) -> Bool {
        passes(press, in: press.flatMap { NSApp.window(withWindowNumber: $0.windowNumber) })
    }

    func passes(_ press: KeyRepeat.Press?, in window: NSWindow?) -> Bool {
        let navigates = press.map { isKeyboardNavigating || Self.navigationKeys.contains($0.keyCode) } ?? false
        if navigates != isKeyboardNavigating { isKeyboardNavigating = navigates }
        return press.map { !KeyRepeat.acts($0, in: window) } ?? true
    }

    /// Tab, and the left, right, down and up arrows.
    private static let navigationKeys: Set<UInt16> = [48, 123, 124, 125, 126]

    /// The lens of a digit alone, by the place of its key: the row of digits types signs on AZERTY.
    static func lens(for press: KeyRepeat.Press) -> ComputerLens? {
        guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return nil }
        return lensKeys[press.keyCode]
    }

    private static let lensKeys: [UInt16: ComputerLens] = [18: .record, 19: .diff, 20: .network, 21: .traffic]
}
