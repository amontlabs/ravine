import AppKit
import Testing

@testable import RavineAppUI

/// The preview an aperture opens on hover or on a click: how it closes, and what it keeps.
@MainActor
@Suite(.serialized) struct AperturePreviewTests {
    /// `keyCode` raises an exception on a mouse event, which would end the app on a click made
    /// while a preview is open.
    @Test func aPressIsReadWithoutItsKey() {
        let view = ApertureNSView(size: DesignGeometry.Aperture.overviewLaneSize)
        defer { view.tearDown() }
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown] {
            #expect(!view.dismissesPreview(for: KeyboardFocusTests.mouse(type)))
        }
    }

    /// The row and the particle the pointer was on are state of the preview's views, and no
    /// pointer event says they were left when the preview goes: only new views start clean.
    @Test func aClosedPreviewLeavesNoViewForTheNextOne() async {
        _ = NSApplication.shared
        // Far from any screen, so the test shows nothing.
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 400, height: 400), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = ApertureNSView(size: DesignGeometry.Aperture.overviewLaneSize)
        window.contentView?.addSubview(view)
        view.opensPreview = true
        view.apply(model: ApertureRendererTests.model(), pulseToken: 0, pulseStratum: nil, denialToken: 0, isNew: true)
        defer { view.tearDown(); window.close() }

        weak var closed: NSView?
        autoreleasepool {
            #expect(view.accessibilityPerformPress())
            closed = window.childWindows?.first?.contentView
            #expect(closed != nil)
            #expect(view.dismissesPreview(for: KeyboardFocusTests.key(53, "\u{1b}")))
        }
        await Task.yield()
        #expect(window.childWindows?.isEmpty != false)
        #expect(closed == nil, "the preview's views outlived it")
    }
}
