import AppKit
import SwiftUI

/// A SwiftUI view in a window far from every screen, so a test types in its fields and nothing
/// shows.
@MainActor
final class HostedView {
    let window: NSWindow
    private let host: NSHostingView<AnyView>

    init<Content: View>(_ content: Content, width: CGFloat = 640, height: CGFloat = 720) {
        // SwiftUI makes what VoiceOver reads only once something asks for it, as VoiceOver does by this.
        NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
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

    /// Every element VoiceOver finds in the view. SwiftUI's own answer the questions of accessibility and do
    /// not say that they do, so they are asked by name.
    private var elements: [NSObject] {
        var found: [NSObject] = []
        var stack: [NSObject] = [host]
        while let next = stack.popLast(), found.count < 5_000 {
            found.append(next)
            stack.append(contentsOf: (Self.ask(next, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject })
        }
        return found
    }

    private static func ask(_ element: NSObject, _ question: String) -> Any? {
        let selector = Selector(question)
        return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
    }

    /// Presses the button that reads `label`; false when there is none.
    func press(_ label: String) -> Bool {
        let press = Selector(("accessibilityPerformPress"))
        guard let button = elements.first(where: {
            Self.ask($0, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue
                && (Self.ask($0, "accessibilityLabel") ?? Self.ask($0, "accessibilityTitle")) as? String == label
        }), button.responds(to: press) else { return false }
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        return unsafeBitCast(button.method(for: press), to: Press.self)(button, press)
    }

    /// Whether some text of the view holds `words`.
    func reads(_ words: String) -> Bool {
        elements.contains { element in
            ["accessibilityLabel", "accessibilityValue"].contains { (Self.ask(element, $0) as? String)?.contains(words) ?? false }
        }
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
