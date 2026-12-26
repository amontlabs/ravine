import AppKit
import Foundation
import RavineClient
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
        var quitsWithComputersRunning = false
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
                showsProgress: false)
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

        init(hasSettingUp: Bool) {
            self.inner = TestPresenterBackend(hostNames: [nil])
            self.hasSettingUp = hasSettingUp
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

        var latestClient: QuitClient { clients.last! }

        init() throws {
            let launcher = EngineLauncher(
                config: EngineLaunchConfig(
                    dataDirectory: "/nonexistent/ravine-quit-delegate", executableDirectory: "/app/MacOS", environment: [:]),
                probeEngine: { _ throws(RavineError) in },
                stopIdle: { _, _ throws(RavineError) in false },
                spawnProcess: { _, _ in SpawnedEngine(syntheticExited: true) },
                resolvePlan: { _ in nil })

            final class Box { weak var app: App? }
            let box = Box()
            let initialClient = QuitClient(hasSettingUp: false)
            let initialBridge = try PresenterBridge(client: initialClient, hosts: [.local])
            let fleet = FleetStore(
                bridge: initialBridge,
                registry: nil,
                defaults: nil,
                cliLinkReader: FleetHarness.noCliLink,
                bridgeFactory: { _ throws(RavineError) in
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

        /// `web` runs, and `new` is still being set up when `settingUp`.
        func start(settingUp: Bool) {
            self.settingUp = settingUp
            latestClient.hasSettingUp = settingUp
            stage(on: latestClient)
            fleet.sync()
        }

        private func stage(on client: QuitClient) {
            var computers = [PresenterTestWire.computerRow(id: 1, name: "web", state: .running, networkMode: .limited)]
            if settingUp {
                computers.append(PresenterTestWire.computerRow(id: 2, name: "new", state: .settingUp, networkMode: .limited))
            }
            client.inner.stageProjection(PresenterTestWire.projection(computers: computers), host: 0, phase: .live, notify: false)
        }

        func cleanUp() async {
            await fleet.stopRemoteHosts()
            if !fleet.bridge.isClosed { try? await fleet.bridge.close() }
        }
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
