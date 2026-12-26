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

    init() {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyWindowChanged), name: name, object: nil)
        }
    }

    isolated deinit {
        NotificationCenter.default.removeObserver(self)
        if let monitor { NSEvent.removeMonitor(monitor) }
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
        ) { [weak self] event in
            // Only plain values leave the event: it is not Sendable.
            let press = Self.press(of: event)
            return MainActor.assumeIsolated {
                guard let self else { return true }
                return self.passes(press, in: press.flatMap { NSApp.window(withWindowNumber: $0.windowNumber) })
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

    /// The key of a key event, and nil for any other: AppKit raises an exception when it is read on a mouse
    /// event.
    nonisolated static func press(of event: NSEvent) -> KeyRepeat.Press? { event.type == .keyDown ? KeyRepeat.Press(event) : nil }

    /// The lens of a digit alone, by the place of its key: the row of digits types signs on AZERTY.
    static func lens(for press: KeyRepeat.Press) -> ComputerLens? {
        guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return nil }
        return lensKeys[press.keyCode]
    }

    private static let lensKeys: [UInt16: ComputerLens] = [18: .record, 19: .diff, 20: .network, 21: .traffic]
}

/// Maintains a deterministic closed `nextKeyView` loop for any window, trapping Tab cleanly inside
/// the topmost open `AnchoredSurface` or `OverlayHost` plate when present, and otherwise ordering
/// visible enabled controls across the full window (TopBar -> Strips -> Sidebar -> Stage -> Dock).
@MainActor
enum KeyViewLoop {
    /// Recomputes and wires `window`'s closed `nextKeyView` loop for its active focus scope.
    static func refresh(in window: NSWindow?) {
        guard let window, let content = window.contentView else { return }
        clearLinks(in: content)
        let views = keyViews(in: window)
        window.autorecalculatesKeyViewLoop = false
        if views.count > 1 {
            for index in views.indices {
                views[index].nextKeyView = views[(index + 1) % views.count]
            }
        }
        window.initialFirstResponder = views.first
    }

    /// Collects visible, enabled key views in `window`'s active focus scope in visual/tree order.
    static func keyViews(in window: NSWindow?) -> [NSView] {
        guard let window, let content = window.contentView else { return [] }
        // `Pressable.acceptsFirstResponder` temporarily returns false during `.leftMouseDown` to
        // keep clicks from stealing field focus, which must not drop buttons opened by mouseDown
        // (e.g. `StatusItem`'s menu bar deck) from the keyboard loop.
        let previousRead = CurrentEvent.read
        CurrentEvent.read = { nil }
        defer { CurrentEvent.read = previousRead }

        if let surface = topmostAnchoredSurface(in: content) {
            var inside: [NSView] = []
            collect(in: surface.card, into: &inside)
            return inside.isEmpty ? [surface] : inside
        }
        if let plate = activeOverlayPlate(in: content) {
            var inside: [NSView] = []
            collect(in: plate, into: &inside)
            return inside
        }
        var views: [NSView] = []
        collect(in: content, into: &views)
        return views
    }

    private static func topmostAnchoredSurface(in view: NSView) -> AnchoredSurface? {
        guard !view.isHidden else { return nil }
        for subview in view.subviews.reversed() {
            if let found = topmostAnchoredSurface(in: subview) { return found }
        }
        if let surface = view as? AnchoredSurface, surface.isOpen {
            return surface
        }
        return nil
    }

    private static func activeOverlayPlate(in view: NSView) -> NSView? {
        guard !view.isHidden else { return nil }
        for subview in view.subviews.reversed() {
            if let found = activeOverlayPlate(in: subview) { return found }
        }
        if let overlay = view as? OverlayHost, let plate = overlay.plate, !plate.isHidden {
            return plate
        }
        return nil
    }

    private static func clearLinks(in view: NSView) {
        if view.nextKeyView != nil { view.nextKeyView = nil }
        guard !(view is NSTextField) else { return }
        for subview in view.subviews {
            clearLinks(in: subview)
        }
    }

    private static func collect(in view: NSView, into out: inout [NSView]) {
        guard !view.isHidden else { return }
        if let field = view as? NSTextField {
            if field.isEditable && field.isEnabled && field.canBecomeKeyView {
                out.append(field)
            }
            // Never recurse into NSTextField's internal field editor subviews.
            return
        }
        if let textView = view as? NSTextView {
            if !textView.isFieldEditor && textView.canBecomeKeyView {
                out.append(textView)
            }
            return
        }
        if let pressable = view as? Pressable {
            guard pressable.isEnabled else { return }
            if pressable.takesPresses && pressable.acceptsFirstResponder {
                out.append(pressable)
            }
            for subview in pressable.subviews {
                collect(in: subview, into: &out)
            }
            return
        }
        if let control = view as? NSControl {
            guard control.isEnabled else { return }
            if control.canBecomeKeyView {
                out.append(control)
            }
            return
        }
        if view is OverlayHost { return }
        if view.canBecomeKeyView {
            out.append(view)
        }
        for subview in view.subviews {
            collect(in: subview, into: &out)
        }
    }
}
