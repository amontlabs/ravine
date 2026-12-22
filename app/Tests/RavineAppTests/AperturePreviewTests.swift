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
}
