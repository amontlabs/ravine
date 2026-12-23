import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// A preview from the click to its window: the key of its proxy, asked of the engine once and given
// to the window alone, and the window that is a preview's by the port row of its proxy. The windows
// here are the test's: they load nothing.

/// A preview's window that only notes what it was made with and told.
@MainActor private final class StubWindow: PreviewWindow {
    let proxy: UInt64
    let key: PreviewKeyText?
    private(set) var loaded: [URL]
    private(set) var shown = 0
    private(set) var closed = false
    private let onClose: () -> Void

    init(_ target: PortPreview.Target, _ key: PreviewKeyText?, _ onClose: @escaping () -> Void) {
        proxy = target.proxy
        self.key = key
        loaded = [target.url]
        self.onClose = onClose
    }

    func start() { shown += 1 }
    func allow(_ addresses: Set<PortPreview.Address>) {}
    func load(_ url: URL, title: String) { loaded.append(url) }
    func bringForward() { shown += 1 }
    func closeWindow() { closed = true }

    /// The person closes it.
    func close() {
        closed = true
        onClose()
    }
}

/// The previews of one computer as the dock asks for them, and the windows they show in.
@MainActor private final class Previews {
    let store: RavineStore
    let engine: FakeEngine
    let computer: UInt64
    private(set) var made: [StubWindow] = []
    private(set) var windows: PreviewWindows!
    private(set) var requests: PreviewRequests!
    private var awaited: PreviewRequests.Awaited?

    init(_ store: RavineStore, _ engine: FakeEngine, _ computer: UInt64) {
        self.store = store
        self.engine = engine
        self.computer = computer
        startApp()
    }

    /// The app as it starts: no window, nothing asked for.
    func startApp() {
        made = []
        windows = PreviewWindows(webData: .init(list: { _ in }, remove: { _, _ in })) { [unowned self] target, key, _, onClose in
            let window = StubWindow(target, key, onClose)
            made.append(window)
            return window
        }
        requests = PreviewRequests(windows: windows)
        awaited = nil
    }

    func click(_ guestPort: UInt16 = 3000) {
        requests.ask(guestPort, of: computer, history: store.projection?.history, in: store)
    }

    /// The dock's view: it takes the requests further only when what they wait on changed.
    func turn() {
        let now = requests.awaited(in: store)
        guard now != awaited else { return }
        awaited = now
        requests.advance(in: store)
    }

    func ended(_ guestPort: UInt16 = 3000) -> Bool {
        turn()
        return !requests.isBusy(guestPort)
    }

    /// Lets every read that waits answer, and those after it.
    func answerKeys() {
        let waiting = engine.locked {
            engine.gateReads = false
            return engine.gatedReads
        }
        for read in waiting { engine.releaseRead(read.id) }
    }

    var proxy: PortRow? { store.projection?.previewPort(of: computer) }
    /// How many times the engine was asked for a preview's key.
    var asked: Int { engine.locked { engine.readLog.filter { $0.key.hasPrefix("previewKey:") }.count } }
    /// Every port opened and closed so far, in order.
    var changes: [OperationKind] { engine.startedKinds.filter { $0 == .openPort || $0 == .closePort } }
}

@Suite @MainActor struct PreviewRequestsTests {
    private func start(tracer: AppTracer? = nil) async throws -> (Harness, Previews) {
        let h = Harness(tracer: tracer)
        try await h.start()
        let c = try await h.setUpComputer()
        h.engine.autoFinish = true
        return (h, Previews(h.store, h.engine, c))
    }

    private func show(_ h: Harness, _ previews: Previews, _ guestPort: UInt16 = 3000) async throws {
        previews.click(guestPort)
        try await h.eventually("the preview of \(guestPort) ended") { previews.ended(guestPort) }
    }

    /// The window is made with the key of its own preview, asked for once. A second click brings it
    /// forward, and so does one on another port of the computer: neither asks for the key again.
    @Test func aWindowIsMadeWithItsPreviewsKey() async throws {
        let (h, previews) = try await start()
        try await show(h, previews)
        let window = try #require(previews.made.first)
        let proxy = try #require(previews.proxy)
        #expect(window.proxy == proxy.id && window.key == FakeEngine.previewKey(proxy.id))
        #expect(previews.asked == 1)

        try await show(h, previews)
        try await show(h, previews, 4000)
        #expect(previews.made.count == 1 && !window.closed)
        #expect(window.shown == 3 && window.loaded.compactMap(\.port).count == 3)
        #expect(previews.asked == 1)

        // Closed by the person, its proxy closes with it.
        window.close()
        try await h.eventually("the proxy closed") { previews.proxy == nil }
        await h.stop()
    }

    /// The preview windows follow what the app watches of each host. A port opened while a preview is
    /// open is part of it: the page in the window may load that port from then on.
    @Test func aPortOpenedOrClosedAfterThePreviewIsFollowed() async throws {
        let (h, previews) = try await start()
        try await show(h, previews)
        func followed() -> PreviewKeep { PreviewKeep(host: .local, projection: h.store.projection) }
        let one = followed()
        await h.store.submitAnswered(.openPort(computer: previews.computer, guestPort: 8000, kind: .forward))
        try await h.converge("8000 open")
        let two = followed()
        #expect(two != one)
        let port = try #require(h.store.projection?.ports.first { $0.guestPort == 8000 })
        await h.store.submitAnswered(.closePort(port: port.id))
        try await h.converge("8000 closed")
        #expect(followed() != two)
        await h.stop()
    }

    /// An engine that started again while a preview was open no longer has its key: the app closes
    /// the preview and opens it again, once, and its window has the new one's key. A window that is
    /// there has its key and is never asked about.
    @Test func aForgottenKeyClosesThePreviewAndOpensItOnce() async throws {
        let (h, previews) = try await start()
        try await show(h, previews)
        h.engine.forgetPreviewKeys()
        try await show(h, previews)
        #expect(previews.made.count == 1 && previews.asked == 1)

        let old = try #require(previews.proxy).id
        let before = previews.changes
        previews.startApp()
        try await show(h, previews)
        let proxy = try #require(previews.proxy)
        #expect(proxy.id != old)
        #expect(previews.changes == before + [.closePort, .openPort])
        #expect(previews.made.map(\.key) == [FakeEngine.previewKey(proxy.id)])
        #expect(previews.asked == 3)
        #expect(h.store.toasts.items.isEmpty)
        await h.stop()
    }

    /// Forgotten again right after it was opened: said as a failed open, with no third try.
    @Test func aKeyForgottenTwiceIsAFailedOpen() async throws {
        let (h, previews) = try await start()
        h.engine.locked { h.engine.previewsAsk = .forgotten }
        try await show(h, previews)
        #expect(previews.made.isEmpty && previews.asked == 2)
        #expect(previews.changes == [.openPort, .openPort, .closePort, .openPort])
        #expect(h.store.toasts.items.map(\.message) == [RavineErrorCode.driverFailed.userMessage])
        await h.stop()
    }

    /// A preview whose proxy asks for no key is shown without one: one of an older helper, and every
    /// one of an engine that does not know the question. Its window says who else can use it.
    @Test(arguments: [true, false]) func aPreviewWithNoKeyIsShownWithoutOne(engineKnows: Bool) async throws {
        let (h, previews) = try await start()
        h.engine.locked { h.engine.previewsAsk = PreviewKey.none }
        try await show(h, previews, 4000)
        previews.startApp()
        let proxy = try #require(previews.proxy)
        if !engineKnows {
            h.engine.locked {
                h.engine.failNextRead["previewKey:\(proxy.id)"] = .failed(.invalidInput, message: "invalid_input")
            }
        }
        try await show(h, previews)
        #expect(previews.made.count == 1 && previews.made.first?.key == nil)
        #expect(h.store.toasts.items.isEmpty)
        #expect(!previews.changes.contains(.closePort))
        await h.stop()
        #expect(PreviewWindowController.notices(guarded: true, keyed: true).isEmpty)
        #expect(PreviewWindowController.notices(guarded: true, keyed: false) == [DesignCopy.Ports.previewShared])
        #expect(PreviewWindowController.notices(guarded: false, keyed: false).count == 2)
    }

    /// Any other refusal of the read is said, and shows no window.
    @Test func aRefusedKeyIsAFailedOpen() async throws {
        let (h, previews) = try await start()
        try await show(h, previews)
        previews.startApp()
        let proxy = try #require(previews.proxy)
        h.engine.locked { h.engine.failNextRead["previewKey:\(proxy.id)"] = .failed(.driverFailed, message: "driver_failed") }
        try await show(h, previews)
        #expect(previews.made.isEmpty)
        #expect(h.store.toasts.items.map(\.message) == [RavineErrorCode.driverFailed.userMessage])
        // The next click asks again.
        try await show(h, previews)
        #expect(previews.made.map(\.key) == [FakeEngine.previewKey(proxy.id)])
        await h.stop()
    }

    /// While the key is being asked for, the button is under way: a second click sends nothing, and
    /// one on another port waits its turn, so the preview both need is closed and opened once.
    @Test func clicksWhileTheKeyIsAskedForCloseAndOpenOnce() async throws {
        let (h, previews) = try await start()
        try await show(h, previews)
        h.engine.forgetPreviewKeys()
        previews.startApp()
        let before = previews.changes
        h.engine.locked { h.engine.gateReads = true }
        previews.click()
        try await h.eventually("the key's read waits") {
            previews.turn()
            return h.engine.locked { h.engine.gatedReads.contains { $0.key.hasPrefix("previewKey:") } }
        }
        #expect(!h.store.previewIsBusy(computer: previews.computer, guestPort: 3000), "nothing else holds the button")
        previews.click()
        previews.click(4000)
        #expect(previews.requests.isBusy(3000) && previews.requests.isBusy(4000))
        #expect(previews.changes == before)
        previews.answerKeys()
        try await h.eventually("both ended") { previews.ended() && previews.ended(4000) }
        #expect(previews.changes == before + [.closePort, .openPort, .openPort])
        #expect(previews.made.count == 1)
        #expect(previews.made.first?.loaded.compactMap { PortPreview.guestPort(ofHost: $0.host() ?? "", computer: previews.computer) } == [3000, 4000])
        #expect(h.store.toasts.items.isEmpty)
        await h.stop()
    }

    enum Meanwhile: CaseIterable { case closed, openedAgain, dockLeft }

    /// An answer that comes once the preview closed, once another one is open in its place, or once
    /// the dock shows another computer, shows nothing and closes nothing: a window made with it would
    /// give the new preview the old one's key.
    @Test(arguments: Meanwhile.allCases) func aLateAnswerIsDropped(_ meanwhile: Meanwhile) async throws {
        let (h, previews) = try await start()
        try await show(h, previews)
        if meanwhile != .openedAgain { h.engine.forgetPreviewKeys() }
        previews.startApp()
        let proxy = try #require(previews.proxy)
        h.engine.locked { h.engine.gateReads = true }
        previews.click()
        try await h.eventually("the key's read waits") {
            previews.turn()
            return h.engine.locked { h.engine.gatedReads.contains { $0.key == "previewKey:\(proxy.id)" } }
        }
        switch meanwhile {
        case .closed, .openedAgain:
            // By another client, as `ravine ports close` and `ports open` do.
            _ = try h.engine.mutate(nil) { e throws(RavineError) in try e.closePort(proxy.id) }
            if meanwhile == .openedAgain {
                _ = try h.engine.mutate(nil) { e throws(RavineError) in try e.openPort(previews.computer, 0, .preview) }
            }
            try await h.eventually("the preview changed") {
                previews.proxy?.id != proxy.id && (previews.proxy == nil || previews.proxy?.state == .open)
                    && (previews.proxy != nil) == (meanwhile == .openedAgain)
            }
        case .dockLeft:
            previews.requests.removeAll()
        }
        let before = previews.changes
        previews.answerKeys()
        try await h.eventually("the answer came") { h.engine.locked { h.engine.gatedReads.isEmpty } && previews.ended() }
        try await h.converge("settled")
        #expect(previews.made.isEmpty && previews.changes == before && h.store.toasts.items.isEmpty)
        await h.stop()
    }

    /// The key is in nothing the store traces of it, nor in a dump, nor in how it prints.
    @Test func theKeyIsInNoTrace() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-key-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("trace.jsonl")
        let tracer = AppTracer(config: TracerConfig(
            enabled: true, categories: .all, enableStepCapture: true, outputPath: file.path))
        let (h, previews) = try await start(tracer: tracer)
        try await show(h, previews)
        let key = try #require(previews.made.first?.key)
        let answer = PreviewKey.key(key)
        tracer.record(category: .store, name: "test.key", fields: ["answer": "\(answer)", "reflected": String(reflecting: answer)])
        _ = tracer.dumpSnapshot(reason: "test")
        tracer.flush()
        let written = try String(contentsOf: file, encoding: .utf8)
        #expect(written.contains("test.key") && written.contains("openPort"))
        #expect(!written.contains(key.text))
        var dumped = ""
        dump(answer, to: &dumped)
        #expect(!dumped.contains(key.text) && "\(answer)".contains("…"))
        await h.stop()
    }
}

/// A window follows the port row of its proxy, not the proxy's port, which the next preview gets.
@Suite(.serialized) @MainActor struct PreviewWindowByRowTests {
    private func start() async throws -> (FleetHarness, Previews) {
        let h = try FleetHarness(remotes: [:])
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local, h.localEngine)
        h.localEngine.locked {
            h.localEngine.autoFinish = true
            h.localEngine.previewHostPort = 20_001
        }
        let c = try #require(h.localEngine.currentState.computers.first?.id)
        return (h, Previews(h.fleet.local, h.localEngine, c))
    }

    /// Closes the preview and opens it again as another client does, at the same Mac port, before
    /// the app looks at its state again.
    private func reopen(_ h: FleetHarness, _ previews: Previews) async throws {
        let old = try #require(previews.proxy)
        let engine = h.localEngine
        engine.locked { engine.holdFollow = true }
        _ = try engine.mutate(nil) { e throws(RavineError) in try e.closePort(old.id) }
        _ = try engine.mutate(nil) { e throws(RavineError) in try e.openPort(previews.computer, 0, .preview) }
        engine.releaseFollow()
        try await h.eventually("the new preview shows") { previews.proxy.map { $0.id != old.id && $0.state == .open } == true }
        #expect(previews.proxy?.hostPort == old.hostPort)
    }

    @Test func theNextPreviewAtTheSamePortGetsAWindowOfItsOwn() async throws {
        let (h, previews) = try await start()
        previews.click()
        try await h.eventually("shown") { previews.ended() }
        let first = try #require(previews.made.first)
        try await reopen(h, previews)
        previews.click()
        try await h.eventually("shown again") { previews.ended() }
        let proxy = try #require(previews.proxy)
        #expect(first.closed)
        #expect(previews.made.map(\.proxy) == [first.proxy, proxy.id])
        #expect(previews.made.last?.key == FakeEngine.previewKey(proxy.id) && previews.made.last?.closed == false)
        await h.cleanUp()
    }

    @Test func aWindowClosesOnceItsPreviewIsAnotherAtTheSamePort() async throws {
        let (h, previews) = try await start()
        previews.click()
        try await h.eventually("shown") { previews.ended() }
        let window = try #require(previews.made.first)
        previews.windows.sync(fleet: h.fleet)
        #expect(!window.closed)
        try await reopen(h, previews)
        previews.windows.sync(fleet: h.fleet)
        #expect(window.closed)
        // The preview opened since is not its own to close.
        #expect(previews.proxy?.state == .open && previews.changes.last == .openPort)
        await h.cleanUp()
    }

    /// The person closes the window of a preview that is another's by then: that one stays open.
    @Test func closingAWindowClosesOnlyItsOwnPreview() async throws {
        let (h, previews) = try await start()
        previews.click()
        try await h.eventually("shown") { previews.ended() }
        let window = try #require(previews.made.first)
        try await reopen(h, previews)
        let before = previews.changes
        window.close()
        try await h.settle(.local, h.localEngine, "settled")
        #expect(previews.changes == before && previews.proxy?.state == .open)
        await h.cleanUp()
    }
}
