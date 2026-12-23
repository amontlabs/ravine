import AppKit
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

    @MainActor private final class App {
        let engine = FakeEngine()
        let appKit = AppKitStub()
        let delegate: RavineAppDelegate
        var store: RavineStore { delegate.store }

        init() {
            let engine = engine
            let launcher = EngineLauncher(
                config: EngineLaunchConfig(
                    dataDirectory: "/nonexistent/ravine-quit-delegate", executableDirectory: "/app/MacOS", environment: [:]),
                openClient: { _ throws(RavineError) in try engine.connect() },
                spawnProcess: { _, _ in SpawnedEngine(syntheticExited: true) },
                fileExists: { _ in false }, isExecutable: { _ in false })
            let store = FleetHarness.store(of: engine)
            let fleet = FleetStore(
                local: store, registry: nil, transportFactory: { SSHRelayTransport(endpoint: $0.endpoint) },
                cliLinkReader: FleetHarness.noCliLink)
            delegate = RavineAppDelegate(launcher: launcher, store: store, fleet: fleet, quitSurface: appKit.surface)
            appKit.delegate = delegate
        }

        /// `web` runs, and `new` is still being set up when `settingUp`.
        func start(settingUp: Bool) async throws {
            store.start()
            try await waitUntil("live") { self.store.connectionState.isLive }
            engine.autoFinish = true
            await store.submitAnswered(.setUpComputer(name: "web", networkMode: .limited))
            try await shown()
            await store.submitAnswered(.start(computer: try #require(store.projection?.computers.first?.id)))
            try await shown()
            engine.autoFinish = false
            guard settingUp else { return }
            await store.submitAnswered(.setUpComputer(name: "new", networkMode: .limited))
            try await waitUntil("new is set up") {
                self.store.projection?.computers.contains { $0.name == "new" && $0.state == .settingUp } == true
            }
        }

        func shown() async throws {
            try await waitUntil("shown") {
                self.store.projection == self.engine.currentProjection && self.store.actions.underWay.isEmpty
            }
        }
    }

    /// Stop Computers and Quit fails, as a computer is still being set up, and the person quits all
    /// the same: the quit AppKit waits for is answered. A second one, asked from inside the first, never is.
    @Test func quittingAfterAFailedStopAnswersTheQuitUnderWay() async throws {
        let app = App()
        try await app.start(settingUp: true)
        app.appKit.quitsWithComputersRunning = true
        app.delegate.requestQuit(override: .stopComputers)
        try await waitUntil("AppKit is answered") { !app.appKit.replies.isEmpty }
        #expect(app.appKit.reasons == ["new is still setting up and cannot be stopped until setup finishes."])
        #expect(app.appKit.replies == [true] && app.appKit.terminates == 1)
        #expect(app.engine.currentState.computers.first { $0.name == "web" }?.state == .running)
        #expect(!app.engine.engineStopped)
    }

    /// The same, and the person stays: AppKit is told so, and a later quit asks anew.
    @Test func stayingAfterAFailedStopLeavesTheAppOpen() async throws {
        let app = App()
        try await app.start(settingUp: true)
        app.delegate.requestQuit(override: .stopComputers)
        try await waitUntil("AppKit is answered") { !app.appKit.replies.isEmpty }
        #expect(app.appKit.replies == [false] && app.appKit.terminates == 1)
        #expect(app.store.connectionState.isLive)
        app.appKit.quitsWithComputersRunning = true
        app.delegate.requestQuit(override: .stopComputers)
        try await waitUntil("AppKit is answered") { app.appKit.replies.count == 2 }
        #expect(app.appKit.replies == [false, true])
    }

    /// AppKit refuses Stop Computers and Quit while a Save panel is up. A later quit, from the Dock,
    /// has no override: it does as the person set, here to leave the computers running.
    @Test func aQuitAppKitRefusedIsForgotten() async throws {
        let app = App()
        try await app.start(settingUp: false)
        let before = QuitBehavior.load()
        QuitBehavior.keepRunning.save()
        defer { before.save() }
        app.appKit.refuses = true
        app.delegate.requestQuit(override: .stopComputers)
        app.appKit.refuses = false
        _ = app.delegate.applicationShouldTerminate(NSApplication.shared)
        try await waitUntil("AppKit is answered") { !app.appKit.replies.isEmpty }
        #expect(app.appKit.replies == [true])
        #expect(app.engine.currentState.computers.map(\.state) == [.running])
    }
}
