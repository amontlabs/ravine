import Foundation
import RavineClient
import Synchronization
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

/// In-memory simulation of preview port opening/closing and `preview_key` jobs on `TestPresenterBackend`.
private final class PreviewSim: @unchecked Sendable {
    struct PortEntry {
        let id: UInt64
        let computer: UInt64
        let guestPort: UInt16
        let hostPort: UInt16
        let kind: PortKind
        var state: PortState = .open
    }

    private let lock = NSLock()
    let backend: TestPresenterBackend
    let history = PresenterTestWire.historyHex(1)
    let computerId: UInt64 = 1
    var seq: UInt64 = 1
    var nextPortId: UInt64 = 1
    var nextHostPort: UInt16 = 41_000
    var fixedPreviewHostPort: UInt16?
    var nextActionId: UInt64 = 1
    var ports: [PortEntry] = []
    var sequences: [JSONValue] = []
    var changes: [OperationKind] = []
    var asked = 0
    var keysByProxy: [UInt64: PreviewKey] = [:]
    var forcedPreviewKey: PreviewKey?
    var failNextKey: [UInt64: RavineError] = [:]
    var failNextClosePort: RavineError?
    var gateKeys = false
    var pendingKeys: [(jobId: UInt64, proxy: UInt64)] = []
    var holdNotify = false
    let tracer: AppTracer?

    static func key(for proxy: UInt64) -> PreviewKeyText {
        PreviewKeyText(String(format: "%064llx", proxy))!
    }

    init(tracer: AppTracer? = nil) {
        self.tracer = tracer
        self.backend = TestPresenterBackend(hostNames: [nil])
        stageNow(notify: false)
        backend.setActHandler { [weak self] recorded, backend throws(RavineError) in
            guard let self else { throw .failed(.handleClosed, message: "closed") }
            return try self.handleAct(recorded, backend: backend)
        }
    }

    func locked<R>(_ body: (PreviewSim) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }

    func forgetKeys() {
        lock.withLock {
            for port in ports where port.kind == .preview {
                keysByProxy[port.id] = .forgotten
            }
        }
    }

    func openPortExternal(guestPort: UInt16, kind: PortKind) {
        lock.withLock {
            _ = openPortLocked(guestPort: guestPort, kind: kind)
            stageNow(notify: !holdNotify)
        }
    }

    func closePortExternal(id: UInt64) {
        lock.withLock {
            closePortLocked(id: id)
            stageNow(notify: !holdNotify)
        }
    }

    func releaseNotify() {
        lock.withLock { holdNotify = false }
        backend.bump([.fleet, .projection, .actions], notify: true)
    }

    func answerPendingKeys() {
        let pending = lock.withLock { () -> [(jobId: UInt64, proxy: UInt64)] in
            gateKeys = false
            let out = pendingKeys
            pendingKeys.removeAll()
            return out
        }
        for item in pending {
            let answer = lock.withLock { buildKeyJobAnswerLocked(jobId: item.jobId, proxy: item.proxy) }
            backend.stageJobResult(id: item.jobId, answer, notify: true)
        }
    }

    private func handleAct(_ recorded: TestPresenterBackend.RecordedAction, backend: TestPresenterBackend) throws(RavineError) -> PresenterActed {
        switch recorded.kind {
        case "preview":
            lock.lock()
            defer { lock.unlock() }
            guard recorded.history == nil || recorded.history == history else {
                throw .failed(.historyChanged, message: "history_changed")
            }
            let guestPort = UInt16(recorded.data?["guest_port"]?.uint64Value ?? 0)
            let seqId = nextActionId
            nextActionId += 1
            if !ports.contains(where: { $0.computer == computerId && $0.kind == .forward && $0.guestPort == guestPort }) {
                _ = openPortLocked(guestPort: guestPort, kind: .forward)
            }
            if !ports.contains(where: { $0.computer == computerId && $0.kind == .preview }) {
                _ = openPortLocked(guestPort: 0, kind: .preview)
            }
            sequences.append(.members([
                "id": .uint(seqId), "steps": .uint(1), "at": .uint(1), "state": .string("done"),
            ]))
            stageNow(notify: true)
            return .queued(seqId)
        case "sequence":
            lock.lock()
            defer { lock.unlock() }
            guard recorded.history == nil || recorded.history == history else {
                throw .failed(.historyChanged, message: "history_changed")
            }
            let seqId = nextActionId
            nextActionId += 1
            for step in recorded.data?.items ?? [] {
                applyCallLocked(step)
            }
            sequences.append(.members([
                "id": .uint(seqId), "steps": .uint(UInt64(recorded.data?.items.count ?? 0)),
                "at": .uint(UInt64(recorded.data?.items.count ?? 0)), "state": .string("done"),
            ]))
            stageNow(notify: true)
            return .queued(seqId)
        case "call":
            lock.lock()
            defer { lock.unlock() }
            guard recorded.history == nil || recorded.history == history else {
                throw .failed(.historyChanged, message: "history_changed")
            }
            let id = nextActionId
            nextActionId += 1
            if let call = recorded.data {
                if case .closePort = UserAction(engineCall: call), let err = failNextClosePort {
                    failNextClosePort = nil
                    throw err
                }
                applyCallLocked(call)
            }
            stageNow(notify: true)
            return .queued(id)
        case "preview_key":
            return lock.withLock {
                let proxy = recorded.data?["port"]?.uint64Value ?? 0
                asked += 1
                let jobId = nextActionId
                nextActionId += 1
                if gateKeys {
                    pendingKeys.append((jobId: jobId, proxy: proxy))
                } else {
                    let answer = buildKeyJobAnswerLocked(jobId: jobId, proxy: proxy)
                    backend.stageJobResult(id: jobId, answer, notify: true)
                }
                return .queued(jobId)
            }
        default:
            return .queued(0)
        }
    }

    private func applyCallLocked(_ call: JSONValue) {
        switch UserAction(engineCall: call) {
        case .openPort(_, let guestPort, let kind):
            _ = openPortLocked(guestPort: guestPort, kind: kind)
        case .closePort(let id):
            closePortLocked(id: id)
        default:
            break
        }
    }

    @discardableResult
    private func openPortLocked(guestPort: UInt16, kind: PortKind) -> PortEntry {
        let id = nextPortId
        nextPortId += 1
        let hostPort: UInt16
        if kind == .preview, let fixed = fixedPreviewHostPort {
            hostPort = fixed
        } else {
            hostPort = nextHostPort
            nextHostPort += 1
        }
        let entry = PortEntry(id: id, computer: computerId, guestPort: guestPort, hostPort: hostPort, kind: kind)
        ports.append(entry)
        changes.append(.openPort)
        if let tracer {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    tracer.record(category: .store, name: "action.openPort", fields: ["port": "\(id)"])
                }
            } else {
                Task { @MainActor in
                    tracer.record(category: .store, name: "action.openPort", fields: ["port": "\(id)"])
                }
            }
        }
        if kind == .preview {
            keysByProxy[id] = forcedPreviewKey ?? .key(Self.key(for: id))
        }
        return entry
    }

    private func closePortLocked(id: UInt64) {
        ports.removeAll { $0.id == id }
        changes.append(.closePort)
    }

    private func buildKeyJobAnswerLocked(jobId: UInt64, proxy: UInt64) -> JSONValue {
        if let err = failNextKey.removeValue(forKey: proxy) {
            return PresenterTestWire.jobAnswer(
                id: jobId, host: 0, what: "preview_key", state: .ended,
                code: err.code?.rawCode ?? RavineErrorCode.driverFailed.rawCode,
                result: .string(err.code?.engineName ?? "driver_failed"))
        }
        let key = forcedPreviewKey ?? keysByProxy[proxy] ?? .key(Self.key(for: proxy))
        let resultJSON: JSONValue = switch key {
        case .key(let text): .of("key", .string(text.text))
        case .none: .of("none")
        case .forgotten: .of("forgotten")
        }
        return PresenterTestWire.jobAnswer(id: jobId, host: 0, what: "preview_key", state: .ended, code: 0, result: resultJSON)
    }

    private func stageNow(notify: Bool) {
        seq += 1
        let proj = PresenterTestWire.projection(
            history: history,
            seq: seq,
            computers: [PresenterTestWire.computerRow(id: computerId, name: "dev-box", state: .running)],
            ports: ports.map {
                PresenterTestWire.portRow(id: $0.id, computer: $0.computer, guestPort: $0.guestPort, hostPort: $0.hostPort, kind: $0.kind, state: $0.state)
            })
        backend.stageProjection(proj, host: 0, phase: .live, bump: [.fleet, .projection], notify: notify)
        backend.stageActions(.members([
            "v": .int(10), "under_way": .array([]), "ended": .array([]), "sequences": .array(sequences),
            "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]), host: 0, notify: notify)
    }
}

/// The previews of one computer as the dock asks for them, and the windows they show in.
@MainActor private final class Previews {
    let bridge: PresenterBridge
    let window: WindowState
    let sim: PreviewSim
    let computer: UInt64
    private(set) var made: [StubWindow] = []
    private(set) var windows: PreviewWindows!
    private(set) var requests: PreviewRequests!
    private var awaited: PreviewRequests.Awaited?

    init(_ bridge: PresenterBridge, _ window: WindowState, _ sim: PreviewSim, _ computer: UInt64) {
        self.bridge = bridge
        self.window = window
        self.sim = sim
        self.computer = computer
        startApp()
    }

    /// The app as it starts: no window, nothing asked for.
    func startApp() {
        made = []
        windows = PreviewWindows(webData: .init(list: { _ in }, remove: { _, _ in })) { [unowned self] target, key, _, onClose in
            let w = StubWindow(target, key, onClose)
            made.append(w)
            return w
        }
        requests = PreviewRequests(windows: windows)
        awaited = nil
    }

    func click(_ guestPort: UInt16 = 3000) {
        requests.ask(guestPort, of: computer, history: bridge.projection?.history, in: bridge, window: window)
    }

    /// The dock's view: it takes the requests further only when what they wait on changed.
    func turn() {
        bridge.sync()
        let now = requests.awaited(in: bridge, window: window)
        guard now != awaited else { return }
        awaited = now
        requests.advance(in: bridge, window: window)
    }

    func ended(_ guestPort: UInt16 = 3000) -> Bool {
        turn()
        return !requests.isBusy(guestPort)
    }

    func answerKeys() { sim.answerPendingKeys() }

    var proxy: PortRow? { bridge.projection?.previewPort(of: computer) }
    var asked: Int { sim.locked { $0.asked } }
    var changes: [OperationKind] { sim.locked { $0.changes } }
}

@Suite @MainActor struct PreviewRequestsTests {
    private func start(tracer: AppTracer? = nil) throws -> (PresenterBridge, WindowState, PreviewSim, Previews) {
        let sim = PreviewSim(tracer: tracer)
        let bridge = try PresenterBridge(client: sim.backend, hosts: [.local])
        let window = WindowState(host: .local, tracer: tracer)
        bridge.sync()
        window.reconcile(with: bridge.projection)
        return (bridge, window, sim, Previews(bridge, window, sim, sim.computerId))
    }

    private func show(_ previews: Previews, _ guestPort: UInt16 = 3000) async throws {
        previews.click(guestPort)
        try await waitUntil("the preview of \(guestPort) ended") { previews.ended(guestPort) }
    }

    /// The window is made with the key of its own preview, asked for once. A second click brings it
    /// forward, and so does one on another port of the computer: neither asks for the key again.
    @Test func aWindowIsMadeWithItsPreviewsKey() async throws {
        let (bridge, _, _, previews) = try start()
        try await show(previews)
        let window = try #require(previews.made.first)
        let proxy = try #require(previews.proxy)
        #expect(window.proxy == proxy.id && window.key == PreviewSim.key(for: proxy.id))
        #expect(previews.asked == 1)

        try await show(previews)
        try await show(previews, 4000)
        #expect(previews.made.count == 1 && !window.closed)
        #expect(window.shown == 3 && window.loaded.compactMap(\.port).count == 3)
        #expect(previews.asked == 1)

        // Closed by the person, its proxy closes with it.
        window.close()
        try await waitUntil("the proxy closed") {
            bridge.sync()
            return previews.proxy == nil
        }
        try await bridge.close()
    }

    /// The preview windows follow what the app watches of each host. A port opened while a preview is
    /// open is part of it: the page in the window may load that port from then on.
    @Test func aPortOpenedOrClosedAfterThePreviewIsFollowed() async throws {
        let (bridge, _, _, previews) = try start()
        try await show(previews)
        func followed() -> PreviewKeep { PreviewKeep(host: .local, bridge: bridge) }
        let one = followed()
        _ = try bridge.act(.openPort(computer: previews.computer, guestPort: 8000, kind: .forward))
        try await waitUntil("8000 open") {
            bridge.sync()
            return bridge.projection?.ports.contains { $0.guestPort == 8000 } == true
        }
        let two = followed()
        #expect(two != one)
        let port = try #require(bridge.projection?.ports.first { $0.guestPort == 8000 })
        _ = try bridge.act(.closePort(port: port.id))
        try await waitUntil("8000 closed") {
            bridge.sync()
            return bridge.projection?.ports.contains { $0.guestPort == 8000 } == false
        }
        #expect(followed() != two)
        try await bridge.close()
    }

    /// An engine that started again while a preview was open no longer has its key: the app closes
    /// the preview and opens it again, once, and its window has the new one's key. A window that is
    /// there has its key and is never asked about.
    @Test func aForgottenKeyClosesThePreviewAndOpensItOnce() async throws {
        let (bridge, window, sim, previews) = try start()
        try await show(previews)
        sim.forgetKeys()
        try await show(previews)
        #expect(previews.made.count == 1 && previews.asked == 1)

        let old = try #require(previews.proxy).id
        let before = previews.changes
        previews.startApp()
        try await show(previews)
        let proxy = try #require(previews.proxy)
        #expect(proxy.id != old)
        #expect(previews.changes == before + [.closePort, .openPort])
        #expect(previews.made.map(\.key) == [PreviewSim.key(for: proxy.id)])
        #expect(previews.asked == 3)
        #expect(window.toasts.items.isEmpty)
        try await bridge.close()
    }

    /// Forgotten again right after it was opened: said as a failed open, with no third try.
    @Test func aKeyForgottenTwiceIsAFailedOpen() async throws {
        let (bridge, window, sim, previews) = try start()
        sim.locked { $0.forcedPreviewKey = .forgotten }
        try await show(previews)
        #expect(previews.made.isEmpty && previews.asked == 2)
        #expect(previews.changes == [.openPort, .openPort, .closePort, .openPort])
        #expect(window.toasts.items.map(\.message) == [RavineErrorCode.driverFailed.userMessage])
        try await bridge.close()
    }

    /// A preview whose proxy asks for no key is shown without one: one of an older helper, and every
    /// one of an engine that does not know the question. Its window says who else can use it.
    @Test(arguments: [true, false]) func aPreviewWithNoKeyIsShownWithoutOne(engineKnows: Bool) async throws {
        let (bridge, window, sim, previews) = try start()
        sim.locked { $0.forcedPreviewKey = PreviewKey.none }
        try await show(previews, 4000)
        previews.startApp()
        let proxy = try #require(previews.proxy)
        if !engineKnows {
            sim.locked { $0.failNextKey[proxy.id] = .failed(.invalidInput, message: "invalid_input") }
        }
        try await show(previews)
        #expect(previews.made.count == 1 && previews.made.first?.key == nil)
        #expect(window.toasts.items.isEmpty)
        #expect(!previews.changes.contains(.closePort))
        try await bridge.close()
        #expect(PreviewWindowController.notices(guarded: true, keyed: true).isEmpty)
        #expect(PreviewWindowController.notices(guarded: true, keyed: false) == [DesignCopy.Ports.previewShared])
        #expect(PreviewWindowController.notices(guarded: false, keyed: false).count == 2)
    }

    /// Any other refusal of the read is said, and shows no window.
    @Test func aRefusedKeyIsAFailedOpen() async throws {
        let (bridge, window, sim, previews) = try start()
        try await show(previews)
        previews.startApp()
        let proxy = try #require(previews.proxy)
        sim.locked { $0.failNextKey[proxy.id] = .failed(.driverFailed, message: "driver_failed") }
        try await show(previews)
        #expect(previews.made.isEmpty)
        #expect(window.toasts.items.map(\.message) == [RavineErrorCode.driverFailed.userMessage])
        // The next click asks again.
        try await show(previews)
        #expect(previews.made.map(\.key) == [PreviewSim.key(for: proxy.id)])
        try await bridge.close()
    }

    /// While the key is being asked for, the button is under way: a second click sends nothing, and
    /// one on another port waits its turn, so the preview both need is closed and opened once.
    @Test func clicksWhileTheKeyIsAskedForCloseAndOpenOnce() async throws {
        let (bridge, window, sim, previews) = try start()
        try await show(previews)
        sim.forgetKeys()
        previews.startApp()
        let before = previews.changes
        sim.locked { $0.gateKeys = true }
        previews.click()
        try await waitUntil("the key's read waits") {
            previews.turn()
            return sim.locked { !$0.pendingKeys.isEmpty }
        }
        #expect(!bridge.previewIsBusy(computer: previews.computer, guestPort: 3000), "nothing else holds the button")
        previews.click()
        previews.click(4000)
        #expect(previews.requests.isBusy(3000) && previews.requests.isBusy(4000))
        #expect(previews.changes == before)
        previews.answerKeys()
        try await waitUntil("both ended") { previews.ended() && previews.ended(4000) }
        #expect(previews.changes == before + [.closePort, .openPort, .openPort])
        #expect(previews.made.count == 1)
        #expect(previews.made.first?.loaded.map { $0.host() } == ["3000.c\(previews.computer).localhost", "4000.c\(previews.computer).localhost"])
        #expect(window.toasts.items.isEmpty)
        try await bridge.close()
    }

    enum Meanwhile: CaseIterable { case closed, openedAgain, dockLeft }

    /// An answer that comes once the preview closed, once another one is open in its place, or once
    /// the dock shows another computer, shows nothing and closes nothing: a window made with it would
    /// give the new preview the old one's key.
    @Test(arguments: Meanwhile.allCases) func aLateAnswerIsDropped(_ meanwhile: Meanwhile) async throws {
        let (bridge, window, sim, previews) = try start()
        try await show(previews)
        if meanwhile != .openedAgain { sim.forgetKeys() }
        previews.startApp()
        let proxy = try #require(previews.proxy)
        sim.locked { $0.gateKeys = true }
        previews.click()
        try await waitUntil("the key's read waits") {
            previews.turn()
            return sim.locked { $0.pendingKeys.contains { $0.proxy == proxy.id } }
        }
        switch meanwhile {
        case .closed, .openedAgain:
            sim.closePortExternal(id: proxy.id)
            if meanwhile == .openedAgain {
                sim.openPortExternal(guestPort: 0, kind: .preview)
            }
            try await waitUntil("the preview changed") {
                bridge.sync()
                return previews.proxy?.id != proxy.id && (previews.proxy == nil || previews.proxy?.state == .open)
                    && (previews.proxy != nil) == (meanwhile == .openedAgain)
            }
        case .dockLeft:
            previews.requests.removeAll()
        }
        let before = previews.changes
        previews.answerKeys()
        try await waitUntil("the answer came") {
            sim.locked { $0.pendingKeys.isEmpty } && previews.ended()
        }
        #expect(previews.made.isEmpty && previews.changes == before && window.toasts.items.isEmpty)
        try await bridge.close()
    }

    /// The key is in nothing the bridge traces of it, nor in a dump, nor in how it prints.
    @Test func theKeyIsInNoTrace() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-key-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("trace.jsonl")
        let tracer = AppTracer(config: TracerConfig(
            enabled: true, categories: .all, enableStepCapture: true, outputPath: file.path))
        let (bridge, _, _, previews) = try start(tracer: tracer)
        try await show(previews)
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
        try await bridge.close()
    }

    /// Closing a preview window whose `closePort` is refused surfaces the error as a toast on `window`
    /// instead of discarding it silently.
    @Test func closingAWindowWithRefusedClosePortSurfacesErrorToast() async throws {
        let (bridge, window, sim, previews) = try start()
        try await show(previews)
        let firstWindow = try #require(previews.made.first)
        sim.locked { $0.failNextClosePort = .failed(.driverFailed, message: "driver_failed") }
        firstWindow.close()
        #expect(window.toasts.items.map(\.kind) == [.error])
        #expect(window.toasts.items.map(\.message) == [RavineErrorCode.driverFailed.userMessage])

        // Re-opening after a failed close still finds the open proxy; an unreachable close surfaces a warning toast.
        try await show(previews)
        let secondWindow = try #require(previews.made.last)
        sim.locked { $0.failNextClosePort = .failed(.engineUnreachable, message: "engine_unreachable") }
        secondWindow.close()
        #expect(window.toasts.items.map(\.kind) == [.error, .warning])
        #expect(window.toasts.items.last?.message == UserText.notConnectedForAction)
        try await bridge.close()
    }
}

/// A window follows the port row of its proxy, not the proxy's port, which the next preview gets.
@Suite(.serialized) @MainActor struct PreviewWindowByRowTests {
    private func start() throws -> (FleetStore, PreviewSim, Previews) {
        let sim = PreviewSim()
        sim.locked { $0.fixedPreviewHostPort = 20_001 }
        let bridge = try PresenterBridge(client: sim.backend, hosts: [.local])
        let fleet = FleetStore(bridge: bridge, registry: nil, cliLinkReader: EngineLauncherTests.noCliLink)
        fleet.sync()
        return (fleet, sim, Previews(bridge, fleet.window(for: .local), sim, sim.computerId))
    }

    /// Closes the preview and opens it again as another client does, at the same Mac port, before
    /// the app looks at its state again.
    private func reopen(_ fleet: FleetStore, _ sim: PreviewSim, _ previews: Previews) async throws {
        let old = try #require(previews.proxy)
        sim.locked { $0.holdNotify = true }
        sim.closePortExternal(id: old.id)
        sim.openPortExternal(guestPort: 0, kind: .preview)
        sim.releaseNotify()
        try await waitUntil("the new preview shows") {
            fleet.sync()
            return previews.proxy.map { $0.id != old.id && $0.state == .open } == true
        }
        #expect(previews.proxy?.hostPort == old.hostPort)
    }

    @Test func theNextPreviewAtTheSamePortGetsAWindowOfItsOwn() async throws {
        let (fleet, sim, previews) = try start()
        previews.click()
        try await waitUntil("shown") { previews.ended() }
        let first = try #require(previews.made.first)
        try await reopen(fleet, sim, previews)
        previews.click()
        try await waitUntil("shown again") { previews.ended() }
        let proxy = try #require(previews.proxy)
        #expect(first.closed)
        #expect(previews.made.map(\.proxy) == [first.proxy, proxy.id])
        #expect(previews.made.last?.key == PreviewSim.key(for: proxy.id) && previews.made.last?.closed == false)
        await fleet.stopRemoteHosts()
        try await fleet.bridge.close()
    }

    @Test func aWindowClosesOnceItsPreviewIsAnotherAtTheSamePort() async throws {
        let (fleet, sim, previews) = try start()
        previews.click()
        try await waitUntil("shown") { previews.ended() }
        let window = try #require(previews.made.first)
        previews.windows.sync(fleet: fleet)
        #expect(!window.closed)
        try await reopen(fleet, sim, previews)
        previews.windows.sync(fleet: fleet)
        #expect(window.closed)
        // The preview opened since is not its own to close.
        #expect(previews.proxy?.state == .open && previews.changes.last == .openPort)
        await fleet.stopRemoteHosts()
        try await fleet.bridge.close()
    }

    /// The person closes the window of a preview that is another's by then: that one stays open.
    @Test func closingAWindowClosesOnlyItsOwnPreview() async throws {
        let (fleet, sim, previews) = try start()
        previews.click()
        try await waitUntil("shown") { previews.ended() }
        let window = try #require(previews.made.first)
        try await reopen(fleet, sim, previews)
        let before = previews.changes
        window.close()
        fleet.sync()
        #expect(previews.changes == before && previews.proxy?.state == .open)
        await fleet.stopRemoteHosts()
        try await fleet.bridge.close()
    }
}
