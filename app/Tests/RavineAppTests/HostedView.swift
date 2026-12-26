import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// A view of the app in a window far from every screen, so a test types in its fields and presses its
/// buttons and nothing shows. Places are from the view's top left corner.
@MainActor
final class HostedView {
    /// The window of a test is not the key one of the Mac, and one that is not gets keys and first clicks
    /// otherwise.
    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    let window: NSWindow
    private let room = Pane(), content = Pane()

    /// `content` has the whole room, or with `fills` false the height it asks for.
    init(_ view: NSView, width: CGFloat = 640, height: CGFloat = 720, fills: Bool = true) {
        _ = NSApplication.shared
        window = KeyWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor), view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            view.topAnchor.constraint(equalTo: content.topAnchor),
            fills
                ? view.bottomAnchor.constraint(equalTo: content.bottomAnchor)
                : view.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
        ])
        // The size is the one given, whatever the view asks for: a window grows with its own content view.
        room.frame = NSRect(x: 0, y: 0, width: width, height: height)
        content.frame = room.bounds
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = []
        room.addSubview(content)
        window.contentView = room
        draw()
    }

    func close() {
        window.contentView = nil
        window.close()
    }

    /// Lays out and draws what changed, as a turn of the run loop does.
    func draw() {
        window.layoutIfNeeded()
        window.displayIfNeeded()
    }

    /// Every view a person sees, those of a menu that is open among them.
    var seen: [NSView] {
        func all(_ view: NSView) -> [NSView] { view.isHidden ? [] : [view] + view.subviews.flatMap(all) }
        return all(room)
    }

    func views<V: NSView>(_ type: V.Type) -> [V] { seen.compactMap { $0 as? V } }

    /// The field with this accessibility identifier, or the first one.
    func field(_ identifier: String? = nil) -> NSTextField? {
        views(NSTextField.self).first { $0.isEditable && (identifier == nil || $0.accessibilityIdentifier() == identifier) }
    }

    func button(_ label: String) -> Pressable? { views(Pressable.self).first { $0.accessibilityLabel() == label } }

    /// Presses the button that reads `label`, as VoiceOver does; false when there is none, or it takes no press.
    func press(_ label: String) -> Bool {
        defer { draw() }
        return button(label)?.accessibilityPerformPress() ?? false
    }

    /// Clicks the mouse at `point`.
    func click(_ point: CGPoint) throws {
        // A window that is not ordered in takes no click. It is far from every screen: nothing shows.
        if !window.isVisible {
            window.animationBehavior = .none
            window.orderFrontRegardless()
        }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.take(try #require(NSEvent.mouseEvent(
                with: type, location: content.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
        draw()
    }

    /// Where the button that reads `label` is.
    func frame(ofButton label: String) -> CGRect? { button(label).map { $0.convert($0.bounds, to: content) } }
    func middle(ofButton label: String) -> CGPoint? { frame(ofButton: label).map { CGPoint(x: $0.midX, y: $0.midY) } }

    /// Whether some text of the view holds `words`, on screen or as VoiceOver reads it.
    func reads(_ words: String) -> Bool {
        seen.contains { view in
            [(view as? NSTextField)?.stringValue, view.accessibilityLabel(), view.accessibilityValue() as? String, view.accessibilityValueDescription()]
                .contains { $0?.contains(words) == true }
        }
    }

    /// Puts the keyboard in `field` and gives its editor.
    func edit(_ field: NSTextField) -> NSTextView? {
        window.makeFirstResponder(field)
        return field.currentEditor() as? NSTextView
    }

    /// Draws what changed, `turns` times over.
    func settle(for turns: Int) async {
        for _ in 0..<turns {
            draw()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Draws what changed, until `done` holds or half a second went by.
    @discardableResult
    func settle(until done: () -> Bool = { false }) async -> Bool {
        for _ in 0..<100 {
            draw()
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return done()
    }
}
