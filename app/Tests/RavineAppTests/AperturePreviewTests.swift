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

    /// A line that leaves the window while the pointer rests on its particle is pointed at no more:
    /// it would dim every other particle, and the caption would go on naming it.
    @Test func aParticleThatIsGoneIsNotPointedAt() async throws {
        let view = ApertureNSView(size: DesignGeometry.Aperture.popoverSize)
        defer { view.tearDown() }
        view.isInteractive = true
        var said: [UInt64?] = []
        view.onHoverParticle = { said.append($0?.seq) }
        var model = ApertureRendererTests.model()
        model.lifecycle = .running
        model.particles = [ApertureParticleItem(seq: 1, kind: .model), ApertureParticleItem(seq: 2, kind: .file)]
        func show() throws {
            view.apply(model: model, pulseToken: 0, pulseStratum: nil, denialToken: 0, isNew: false)
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
        }
        try show()
        let point = try #require(view.lastHits.first { $0.seq == 1 }).point
        view.mouseMoved(with: try #require(NSEvent.mouseEvent(
            with: .mouseMoved, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
        #expect(said == [1])

        // One more line changes nothing for the particle still there.
        model.particles.append(ApertureParticleItem(seq: 3, kind: .tool))
        try show()
        for _ in 0..<5 { await Task.yield() }
        #expect(said == [1])
        model.particles.removeFirst()
        try show()
        for _ in 0..<5 { await Task.yield() }
        #expect(said == [1, nil])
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
