import AppKit
import Foundation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The app delegate's quit, from the request to the answer AppKit waits for. AppKit is the test's:
// nothing ends and no window shows.

@Suite(.serialized) @MainActor struct QuitDelegateTests {
    @MainActor private final class AppKitStub {
        /// AppKit refuses to terminate, without a word to the delegate, while a sheet that prevents it
        /// is up.
        var refuses = false
        private(set) var terminates = 0
        private(set) var replies: [Bool] = []
        private(set) var reasons: [String] = []
        private(set) var notConnected: [String] = []
        var quitsWithComputersRunning = false
        /// What the person sees while the computers stop, and its two ways out.
        private(set) var progress: (model: QuitProgressModel, cancel: @MainActor () -> Void, keepRunning: @MainActor () -> Void)?
        weak var delegate: RavineAppDelegate?

        var surface: QuitSurface {
            QuitSurface(
                terminate: { [unowned self] in
                    terminates += 1
                    if !refuses { _ = delegate?.applicationShouldTerminate(NSApplication.shared) }
                },
                reply: { [unowned self] in replies.append($0) },
                quitsWithComputersRunning: { [unowned self] in
                    reasons.append($0)
                    return quitsWithComputersRunning
                },
                saysNotConnected: { [unowned self] in notConnected.append($0) },
                showProgress: { [unowned self] in progress = ($0, $1, $2) })
        }
    }

    /// Wraps `TestPresenterBackend` so `close(quitMode: .stopAll, ...)` refuses with `.operationUnderWay`
    /// while a computer is setting up, while `.detach` always succeeds and leaves computers running.
    private final class QuitClient: PresenterClient, @unchecked Sendable {
        private let lock = NSLock()
        let inner: TestPresenterBackend
        var hasSettingUp: Bool
        private var closeModesStorage: [PresenterQuitMode] = []

        var closeModes: [PresenterQuitMode] { lock.withLock { closeModesStorage } }

        init(hasSettingUp: Bool, server: HostID? = nil) {
            self.inner = TestPresenterBackend(hostNames: [nil] + (server.map { [$0.displayName] } ?? []))
            self.hasSettingUp = hasSettingUp
        }

        /// The computers it was asked to stop, in order.
        var stops: [UInt64] {
            inner.recordedActions.compactMap { action in
                guard action.kind == "call", case .stop(let id)? = action.data.flatMap(UserAction.init(engineCall:)) else { return nil }
                return id
            }
        }

        var isClosed: Bool { inner.isClosed }
        func watch(on queue: DispatchQueue, _ onWake: @escaping @Sendable (PresenterVersions) -> Void) throws(RavineError) {
            try inner.watch(on: queue, onWake)
        }
        func show(viewJSON: Data) throws(RavineError) { try inner.show(viewJSON: viewJSON) }
        func act(actionJSON: Data, secret: SecretBytes?) throws(RavineError) -> PresenterActed {
            try inner.act(actionJSON: actionJSON, secret: secret)
        }
        func read<T>(queryJSON: Data, _ body: (UnsafeRawBufferPointer) throws(RavineError) -> T) throws(RavineError) -> T {
            try inner.read(queryJSON: queryJSON, body)
        }
        func grainProject(request: PresenterGrainRequest, capacity: Int) throws(RavineError) -> [PresenterGrainColumn] {
            try inner.grainProject(request: request, capacity: capacity)
        }
        func stratumCounts(host: UInt32, computer: UInt64, nowNs: Int64) throws(RavineError) -> (counts: PresenterStratumCounts, particles: [PresenterParticle]) {
            try inner.stratumCounts(host: host, computer: computer, nowNs: nowNs)
        }
        func receiptAperture(host: UInt32, computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> (counts: PresenterStratumCounts, slots: [PresenterReceiptSlot]) {
            try inner.receiptAperture(host: host, computer: computer, from: from, to: to)
        }
        func feedMeta(host: UInt32, computer: UInt64) throws(RavineError) -> PresenterFeedMeta {
            try inner.feedMeta(host: host, computer: computer)
        }
        func beginClose(quitMode: PresenterQuitMode, timeoutMs: UInt32) { inner.beginClose(quitMode: quitMode, timeoutMs: timeoutMs) }
        func close(quitMode: PresenterQuitMode, timeoutMs: UInt32) async throws(RavineError) {
            let blocked = lock.withLock { () -> Bool in
                closeModesStorage.append(quitMode)
                return quitMode == .stopAll && hasSettingUp
            }
            try await inner.close(quitMode: quitMode, timeoutMs: timeoutMs)
            if blocked {
                throw .failed(.operationUnderWay, message: "operation_under_way")
            }
        }
        func pollVersions() throws(RavineError) -> PresenterVersions { try inner.pollVersions() }
    }

    @MainActor private final class App {
        let appKit = AppKitStub()
        let fleet: FleetStore
        let delegate: RavineAppDelegate
        private(set) var clients: [QuitClient] = []
        private var settingUp = false
        private var computers: [(name: String, state: ComputerState)] = []
        private var seq: UInt64 = 0
        /// Why no new connections can be opened.
        var opensNoMore: RavineError?

        var latestClient: QuitClient { clients.last! }

        init(launcher: EngineLauncher? = nil, server: HostID? = nil) throws {
            let launcher = launcher ?? EngineLauncher(
                config: EngineLaunchConfig(
                    dataDirectory: "/nonexistent/ravine-quit-delegate", executableDirectory: "/app/MacOS", environment: [:]),
                probeEngine: { _ throws(RavineError) in },
                stopIdle: { _, _ throws(RavineError) in false },
                spawnProcess: { _, _ in SpawnedEngine(syntheticExited: true) },
                resolvePlan: { _ in nil })

            final class Box { weak var app: App? }
            let box = Box()
            let initialClient = QuitClient(hasSettingUp: false, server: server)
            let initialBridge = try PresenterBridge(client: initialClient, hosts: [.local] + (server.map { [$0] } ?? []))
            let fleet = FleetStore(
                bridge: initialBridge,
                registry: nil,
                defaults: nil,
                cliLinkReader: FleetHarness.noCliLink,
                bridgeFactory: { _ throws(RavineError) in
                    if let error = box.app?.opensNoMore { throw error }
                    let fresh = QuitClient(hasSettingUp: box.app?.settingUp ?? false)
                    let bridge = try PresenterBridge(client: fresh, hosts: [.local])
                    box.app?.clients.append(fresh)
                    box.app?.stage(on: fresh)
                    bridge.sync()
                    return bridge
                })
            self.fleet = fleet
            self.delegate = RavineAppDelegate(launcher: launcher, fleet: fleet, quitSurface: appKit.surface)
            self.clients = [initialClient]
            box.app = self
            appKit.delegate = delegate
        }

        /// `web` runs with `others`, and `new` is still being set up when `settingUp`.
        func start(settingUp: Bool, others: [(name: String, state: ComputerState)] = []) {
            self.settingUp = settingUp
            latestClient.hasSettingUp = settingUp
            set([("web", .running)] + others + (settingUp ? [("new", .settingUp)] : []))
        }

        /// The computers as the engine has them now, numbered from 1.
        func set(_ computers: [(name: String, state: ComputerState)]) {
            self.computers = computers
            stage(on: latestClient)
            fleet.sync()
        }

        private func stage(on client: QuitClient) {
            seq += 1
            let rows = computers.enumerated().map { index, computer in
                PresenterTestWire.computerRow(id: UInt64(index + 1), name: computer.name, state: computer.state, networkMode: .limited)
            }
            client.inner.stageProjection(PresenterTestWire.projection(seq: seq, computers: rows), host: 0, phase: .live, notify: false)
        }

        func cleanUp() async {
            await fleet.stopRemoteHosts()
            if !fleet.bridge.isClosed { try? await fleet.bridge.close() }
        }
    }

    /// This Mac's engine ends while the app is open: the app starts it again by itself, and "Reconnect now" at
    /// once. One that runs and does not answer yet is said to be starting, never not to run.
    @Test func anEngineLostWhileTheAppIsOpenIsStartedAgain() async throws {
        let isUp = Mutex(true), probes = Mutex(0), child = SpawnedEngine(syntheticExited: false)
        let launcher = EngineLauncher(
            config: EngineLaunchConfig(
                dataDirectory: "/nonexistent/ravine-lost-engine", executableDirectory: "/app/MacOS", environment: [:],
                startupTimeout: .milliseconds(20), pollInterval: .milliseconds(5), restartCooldown: .seconds(600)),
            probeEngine: { _ throws(RavineError) in
                probes.withLock { $0 += 1 }
                if !isUp.withLock({ $0 }) { throw .failed(.engineUnreachable, message: "gone") }
            },
            stopIdle: { _, _ throws(RavineError) in false },
            spawnProcess: { _, _ in child },
            resolvePlan: { _ in EngineLauncherTests.someEngine })
        let app = try App(launcher: launcher)
        app.start(settingUp: false)
        let bridge = app.fleet.bridge, client = app.latestClient.inner
        func reconnects() -> Int { client.recordedActions.count { $0.kind == "reconnect" } }
        #expect(bridge.connectionState(on: .local) == .live && launcher.launchCount == 0)

        isUp.withLock { $0 = false }
        client.modifyHost(0) { ($0.phase, $0.code) = (.disconnected, RavineErrorCode.engineUnreachable.rawCode) }
        client.bump(.fleet, notify: false)
        app.fleet.sync()
        try await waitUntil("the engine is started again", timeout: .seconds(3)) { launcher.launchCount == 1 }
        try await waitUntil("it is said to be starting", timeout: .seconds(3)) {
            bridge.connectionState(on: .local) == .disconnected(lastError: .stillStarting)
        }
        #expect(EngineWait.of(.stillStarting, on: .local) == .starting)

        // It answers now, and the next try by itself is ten minutes away.
        try await waitUntil("the try is over", timeout: .seconds(3)) { probes.withLock { $0 } > 1 && !app.fleet.isStartingLocalEngine }
        isUp.withLock { $0 = true }
        let before = reconnects()
        app.fleet.reconnect(.local)
        try await waitUntil("the app connects to it", timeout: .seconds(3)) { reconnects() > before + 1 }
        #expect(launcher.launchCount == 1, "the one that runs is not started twice")
        client.modifyHost(0) { ($0.phase, $0.code) = (.live, 0) }
        client.bump(.fleet, notify: false)
        app.fleet.sync()
        #expect(bridge.connectionState(on: .local) == .live && bridge.localStartError == nil)
        await app.cleanUp()
    }

    /// Stop Computers and Quit fails, as a computer is still being set up, and the person quits all
    /// the same: the quit AppKit waits for is answered. A second one, asked from inside the first, never is.
    @Test func quittingAfterAFailedStopAnswersTheQuitUnderWay() async throws {
        let app = try App()
        app.start(settingUp: true)
        app.appKit.quitsWithComputersRunning = true
        app.delegate.requestQuit(override: .stopComputers)
        try await waitUntil("AppKit is answered") { !app.appKit.replies.isEmpty }
        #expect(app.appKit.reasons == ["new is still setting up and cannot be stopped until setup finishes."])
        #expect(app.appKit.replies == [true] && app.appKit.terminates == 1)
        #expect(app.fleet.bridge.projection?.computers.first { $0.name == "web" }?.state == .running)
        #expect(!app.clients.flatMap(\.closeModes).contains(.stopIdle))
        await app.cleanUp()
    }

    /// The same, and the person stays: AppKit is told so, and a later quit asks anew.
    @Test func stayingAfterAFailedStopLeavesTheAppOpen() async throws {
        let app = try App()
        app.start(settingUp: true)
        app.delegate.requestQuit(override: .stopComputers)
        try await waitUntil("AppKit is answered") { !app.appKit.replies.isEmpty }
        #expect(app.appKit.replies == [false] && app.appKit.terminates == 1)
        #expect(app.fleet.bridge.connectionState(on: .local).isLive)
        app.appKit.quitsWithComputersRunning = true
        app.delegate.requestQuit(override: .stopComputers)
        try await waitUntil("AppKit is answered") { app.appKit.replies.count == 2 }
        #expect(app.appKit.replies == [false, true])
        await app.cleanUp()
    }

    /// The person cancels while the computers stop: nothing more is stopped, not the engine either, and the app
    /// stays open on the connection it had.
    @Test func cancellingWhileComputersStopStopsNothingMore() async throws {
        let app = try App()
        app.start(settingUp: false, others: [("db", .running), ("new", .starting)])
        let bridge = app.fleet.bridge, client = app.latestClient
        app.delegate.requestQuit(override: .stopComputers)
        try await waitUntil("the stop is under way", timeout: .seconds(3)) { !client.closeModes.isEmpty || client.stops == [1, 2] }
        try #require(app.appKit.progress).cancel()
        #expect(app.appKit.replies == [false])
        // The last one can be stopped only now, and `web` has stopped as it was asked.
        app.set([("web", .stopped), ("db", .stopping), ("new", .running)])
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(client.closeModes.isEmpty, "neither the computers nor the engine are stopped by a close")
        #expect(client.stops == [1, 2])
        #expect(app.fleet.bridge === bridge && !bridge.isClosed && bridge.connectionState(on: .local) == .live)
        #expect(bridge.projection?.computer(3)?.state == .running)

        // A later quit asks anew.
        app.delegate.requestQuit(override: .keepRunning)
        try await waitUntil("AppKit is answered") { app.appKit.replies.count == 2 }
        #expect(app.appKit.replies == [false, true] && client.closeModes == [.detach])
        await app.cleanUp()
    }

    /// Each computer is asked to stop once it can, the person sees how many are left, and the engine ends only
    /// after the last one stopped.
    @Test func theEngineStopsOnlyOnceEveryComputerDid() async throws {
        let app = try App()
        app.start(settingUp: false, others: [("db", .running), ("new", .starting)])
        let client = app.latestClient
        app.delegate.requestQuit(override: .stopComputers)
        func status() -> String? { app.appKit.progress?.model.status }
        try await waitUntil("the first two are asked", timeout: .seconds(3)) { client.stops == [1, 2] && status() == "Stopping 3 computers…" }
        app.set([("web", .stopped), ("db", .stopping), ("new", .running)])
        try await waitUntil("the third is asked", timeout: .seconds(3)) { client.stops == [1, 2, 3] && status() == "Stopping 2 of 3 computers…" }
        app.set([("web", .stopped), ("db", .stopped), ("new", .stopping)])
        try await waitUntil("one is left", timeout: .seconds(3)) { status() == "Stopping 1 of 3 computers…" }
        #expect(client.closeModes.isEmpty && app.appKit.replies.isEmpty)
        app.set([("web", .stopped), ("db", .stopped), ("new", .stopped)])
        try await waitUntil("AppKit is answered", timeout: .seconds(5)) { !app.appKit.replies.isEmpty }
        #expect(client.closeModes == [.stopIdle] && app.appKit.replies == [true])
        await app.cleanUp()
    }

    /// An app that cannot open says why in the words every other failure has, and one button ends it.
    @Test func anAppThatCannotOpenSaysWhy() {
        let alert = RavineAppDelegate.openingAlert(.failed(.tableFull, message: "table_full"))
        #expect(alert.messageText == "Ravine couldn't open." && alert.informativeText == RavineErrorCode.tableFull.userMessage)
        #expect(alert.buttons.map(\.title) == ["Quit"])
    }

    /// The person stays while the app has no connections: it opens others, and says so where it cannot.
    @Test func stayingOpenConnectsAgain() async throws {
        let app = try App()
        app.start(settingUp: false)
        let closed = app.fleet.bridge
        try await closed.close()
        app.opensNoMore = .failed(.tableFull, message: "")
        app.delegate.requestQuit(override: .stopComputers)
        try await waitUntil("AppKit is answered") { !app.appKit.replies.isEmpty }
        #expect(app.appKit.reasons == [UserText.notConnected] && app.appKit.replies == [false])
        #expect(app.appKit.notConnected == [RavineErrorCode.tableFull.userMessage])
        #expect(app.fleet.bridge === closed)

        app.opensNoMore = nil
        app.delegate.requestQuit(override: .stopComputers)
        try await waitUntil("AppKit is answered") { app.appKit.replies.count == 2 }
        #expect(app.appKit.replies == [false, false] && app.appKit.notConnected.count == 1)
        #expect(app.fleet.bridge !== closed && !app.fleet.bridge.isClosed)
        #expect(app.fleet.bridge.connectionState(on: .local).isLive)
        await app.cleanUp()
    }

    /// An operation of this Mac is under way while a server is shown: the engine it is of is not stopped as an idle
    /// one.
    @Test func anOperationUnderWayIsSeenWhileAServerIsShown() async throws {
        let devbox = HostID.remote("devbox")
        let app = try App(server: devbox)
        let client = app.latestClient.inner
        func stage(operations: [JSONValue]) {
            client.stageProjection(PresenterTestWire.projection(
                computers: [PresenterTestWire.computerRow(id: 1, name: "web", state: .stopped, networkMode: .limited)],
                operations: operations), host: 0, phase: .live, notify: false)
        }
        stage(operations: [PresenterTestWire.operationRow(id: 1, computer: 1, kind: .setMode)])
        client.stageProjection(PresenterTestWire.projection(history: PresenterTestWire.historyHex(2)), host: 1, phase: .live, notify: false)
        app.fleet.sync()
        let bridge = app.fleet.bridge
        try bridge.show(PresenterView(), on: devbox)
        #expect(bridge.shownHost == devbox && bridge.projection?.operations.isEmpty == true)
        app.delegate.requestQuit(override: .keepRunning)
        try await waitUntil("AppKit is answered") { !app.appKit.replies.isEmpty }
        #expect(app.latestClient.closeModes == [.detach], "an idle engine would have been stopped")
        await app.cleanUp()
    }

    /// AppKit refuses Stop Computers and Quit while a Save panel is up. A later quit, from the Dock,
    /// has no override: it does as the person set, here to leave the computers running.
    @Test func aQuitAppKitRefusedIsForgotten() async throws {
        let app = try App()
        app.start(settingUp: false)
        let before = QuitBehavior.load()
        QuitBehavior.keepRunning.save()
        defer { before.save() }
        app.appKit.refuses = true
        app.delegate.requestQuit(override: .stopComputers)
        app.appKit.refuses = false
        _ = app.delegate.applicationShouldTerminate(NSApplication.shared)
        try await waitUntil("AppKit is answered") { !app.appKit.replies.isEmpty }
        #expect(app.appKit.replies == [true])
        #expect(app.latestClient.closeModes == [.detach])
        #expect(app.fleet.bridge.projection?.computers.map(\.state) == [.running])
        await app.cleanUp()
    }
}
