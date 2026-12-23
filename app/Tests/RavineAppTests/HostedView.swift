import AppKit
import SwiftUI

/// A SwiftUI view in a window far from every screen, so a test types in its fields and nothing
/// shows.
@MainActor
final class HostedView {
    let window: NSWindow
    private let host: NSHostingView<AnyView>

    init<Content: View>(_ content: Content, width: CGFloat = 640, height: CGFloat = 720) {
        _ = NSApplication.shared
        window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: AnyView(content.frame(width: width, height: height)))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
    }

    func close() { window.close() }

    /// The text fields shown, by their accessibility identifier.
    func field(_ identifier: String? = nil) -> NSTextField? {
        var stack: [NSView] = [host]
        while let view = stack.popLast() {
            if let field = view as? NSTextField, field.isEditable,
                identifier == nil || field.accessibilityIdentifier() == identifier
            {
                return field
            }
            stack.append(contentsOf: view.subviews.reversed())
        }
        return nil
    }

    /// Puts the keyboard in `field` and gives its editor.
    func edit(_ field: NSTextField) -> NSTextView? {
        window.makeFirstResponder(field)
        return field.currentEditor() as? NSTextView
    }

    /// Lets SwiftUI take in what changed, `turns` times over.
    func settle(for turns: Int) async {
        for _ in 0..<turns {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Lets SwiftUI take in what changed, until `done` holds or half a second went by.
    @discardableResult
    func settle(until done: () -> Bool = { false }) async -> Bool {
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return done()
    }
}
