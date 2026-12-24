import Foundation
import Observation
import RavineTestSupport
import Testing

@testable import RavineAppCore
@testable import RavineClient

// ---------------------------------------------------------------------------------------------
// A store following a real engine
// ---------------------------------------------------------------------------------------------

/// A test's folder, engine and store. `run` sets them up and always tears them down.
@MainActor
final class E2EEnvironment {
    let kind: EngineKind
    let folder: E2EFolder
    private(set) var engine: EngineProcess?
    let store: RavineStore
    /// What every engine of this test that has stopped wrote on its standard output and error.
    private var pastOutput = Data()

    private init(kind: EngineKind, folder: E2EFolder) {
        self.kind = kind
        self.folder = folder
        store = Self.makeStore(data: folder.data)
    }

    private static func makeStore(data: String) -> RavineStore {
        RavineStore(
            clientFactory: { () throws(RavineError) -> any RavineClientProtocol in
                try LiveRavineClient.open(dataDirectory: data)
            },
            followTimeoutMs: 100,
            reconnectBackoff: ReconnectPolicy(initial: .milliseconds(5), maximum: .milliseconds(25)),
            defaults: nil)
    }

    /// Another store on the test's engine, not started, as the app has once it starts again.
    /// The test stops it before it ends.
    func newStore() -> RavineStore {
        Self.makeStore(data: folder.data)
    }

    /// Runs `body` against a fresh engine of `kind` with a store following it live. Whatever
    /// `body` does, the store is stopped, the engine stopped and waited for, the library stopped
    /// with nothing left open and no free refused meanwhile, and the folder removed.
    static func run(_ kind: EngineKind, _ body: (E2EEnvironment) async throws -> Void) async throws {
        if RavineLibrary.isInitialized { try RavineLibrary.shutdown() }
        let refusedBefore = RavineLibrary.refusedFrees.load(ordering: .relaxed)
        let folder = try E2EFolder()
        let env = E2EEnvironment(kind: kind, folder: folder)
        var failure: (any Error)?
        do {
            try env.startEngine()
            env.store.start()
            try await env.waitLive()
            try await body(env)
        } catch {
            failure = error
        }
        await env.store.stop()
        env.engine?.terminate()
        env.engine = nil
        if RavineLibrary.isInitialized {
            #expect(throws: Never.self, "the library found a handle or a buffer left open") { try RavineLibrary.shutdown() }
        }
        #expect(RavineLibrary.refusedFrees.load(ordering: .relaxed) == refusedBefore, "the library refused a free")
        #expect(throws: Never.self, "the test folder was not removed") { try folder.remove() }
        if let failure { throw failure }
    }

    var data: String { folder.data }

    func startEngine() throws {
        precondition(engine?.isRunning != true, "an engine already runs on \(folder.data)")
        engine = try EngineProcess(kind, dataDirectory: folder.data)
    }

    /// Stops the engine cleanly and waits for it to exit.
    func stopEngine(sourceLocation: SourceLocation = #_sourceLocation) {
        engine?.terminate(sourceLocation: sourceLocation)
        if let engine { pastOutput.append(engine.output) }
        engine = nil
    }

    /// Kills the engine with SIGKILL and waits for it to exit.
    func killEngine(sourceLocation: SourceLocation = #_sourceLocation) {
        engine?.kill(sourceLocation: sourceLocation)
        if let engine { pastOutput.append(engine.output) }
        engine = nil
    }

    func command(_ line: String) throws -> String {
        guard let engine else { throw E2EFailure("no engine runs") }
        return try engine.command(line)
    }

    /// Everything every engine of this test wrote on its standard output and error.
    var engineOutput: Data { pastOutput + (engine?.output ?? Data()) }

    /// Checks a secret's value is nowhere: in no file of the test's folder (the engine's data and
    /// the exports) and not in what the engines wrote, in any encoding. Its name, which the
    /// engine keeps, must be found, so the scan is known to read the engine's files.
    /// With `exports`, the test wrote exports, and the scan must have read them.
    func expectSecretNowhere(
        value: String, name: String, _ when: String, exports: Bool = false, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let output = engineOutput
        #expect(!output.isEmpty, "\(when): nothing the engines printed was captured", sourceLocation: sourceLocation)
        let scan = try folder.scan(for: value, extra: [("engine output", output)])
        #expect(scan.filesRead.contains { $0.hasPrefix("d/") }, "\(when): the scan read no file of the engine", sourceLocation: sourceLocation)
        if exports {
            #expect(scan.filesRead.contains { $0.hasPrefix("out/") }, "\(when): the scan read no export", sourceLocation: sourceLocation)
        }
        #expect(scan.found.isEmpty, "\(when): the secret's value is in \(scan.found)", sourceLocation: sourceLocation)
        let control = try folder.scan(for: name)
        #expect(
            control.found.contains { $0.hasPrefix("d/") }, "\(when): the scan did not find the secret's name in the engine's data",
            sourceLocation: sourceLocation)
    }

    // -----------------------------------------------------------------------------------------
    // Waiting on the store
    // -----------------------------------------------------------------------------------------

    /// Waits until `condition` holds of the store, checking it with adaptive backoff for at most `timeout`.
    func waitUntil(
        _ what: String, timeout: Duration = .seconds(30), sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var delayMs = 1
        while !condition() {
            guard clock.now < deadline else {
                let p = store.projection
                throw E2EFailure(
                    "timed out after \(timeout) waiting for \(what) (\(sourceLocation.fileName):\(sourceLocation.line)); "
                        + "connection \(store.connectionState), computers \(p?.computers.map { "\($0.name)=\($0.state.rawValue)" } ?? []), "
                        + "pending \(store.actions.underWay.map(\.kind.rawValue)), toasts \(store.toasts.items.map(\.message))")
            }
            try await Task.sleep(for: .milliseconds(delayMs))
            delayMs = min(delayMs * 2, 15)
        }
    }

    func waitLive(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil("the store to be live", sourceLocation: sourceLocation) {
            store.connectionState == .live && store.projection != nil
        }
    }

    var projection: RavineProjection {
        get throws {
            guard let p = store.projection else { throw E2EFailure("no state is shown") }
            return p
        }
    }

    func computer(named name: String) -> ComputerRow? {
        store.projection?.computers.first { $0.name == name }
    }

    func computer(_ id: UInt64) -> ComputerRow? {
        store.projection?.computer(id)
    }

    /// A client of its own on the engine, apart from the store's, for what a test checks the
    /// store against: on the test's data, or on `dataDirectory`. It is closed before this returns.
    func withOwnClient<T>(dataDirectory: String? = nil, _ body: (LiveRavineClient) throws -> T) throws -> T {
        let client = try LiveRavineClient.open(dataDirectory: dataDirectory ?? folder.data)
        defer { client.close() }
        return try body(client)
    }

    /// Makes a new history apart from the test's data: an engine in a folder of its own, whose
    /// first computer, `e2e-rebuilt`, has the number of the first computer of the history before.
    /// `also` does more on it once it is set up, and the engine is stopped again. Returns the new
    /// history and that computer; `startStagedHistory` puts it in the old one's place.
    func stageNewHistory(
        _ also: (EngineProcess, LiveRavineClient, UInt64) throws -> Void = { _, _, _ in }
    ) throws -> (history: String, computer: UInt64) {
        let staging = try EngineProcess(.mock, dataDirectory: folder.staging)
        let made = Result { () throws -> (history: String, computer: UInt64) in
            try withOwnClient(dataDirectory: folder.staging) { client in
                let accepted = try client.computersSetup(name: "e2e-rebuilt", networkMode: .limited)
                let id = try #require(accepted.computer)
                try Self.spin("e2e-rebuilt is set up") { try client.computersGet(computer: id).state == .stopped }
                try also(staging, client, id)
                return (try client.snapshot().history, id)
            }
        }
        staging.terminate()
        return try made.get()
    }

    /// Starts the engine again on the history `stageNewHistory` made, in place of the data it had.
    func startStagedHistory() throws {
        try folder.wipeData()
        try FileManager.default.moveItem(atPath: folder.staging, toPath: folder.data)
        try startEngine()
    }

    /// Asks `done` every 2 ms, holding the thread, for at most 10 s.
    static func spin(_ what: String, until done: () throws -> Bool) throws {
        let until = Date().addingTimeInterval(10)
        while try !done() {
            guard Date() < until else { throw E2EFailure("timed out waiting until \(what)") }
            usleep(2_000)
        }
    }

    // -----------------------------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------------------------

    /// Sends `action` and waits until it ended and `settled` holds. It must end done, and raise
    /// no error notice.
    func act(
        _ action: UserAction, _ what: String, sourceLocation: SourceLocation = #_sourceLocation,
        until settled: () -> Bool = { true }
    ) async throws {
        let toastIdsBefore = Set(store.toasts.items.map(\.id))
        guard let id = await store.submitAnswered(action) else {
            throw E2EFailure("\(what) was not sent (\(sourceLocation.fileName):\(sourceLocation.line))")
        }
        try await waitUntil(what, sourceLocation: sourceLocation) {
            if case .ended? = store.actions[id] { return settled() }
            return false
        }
        if case .ended(let ended)? = store.actions[id], case .done = ended.end {} else {
            Issue.record("\(what) ended \(String(describing: store.actions[id]))", sourceLocation: sourceLocation)
        }
        let newErrors = store.toasts.items.filter { $0.kind == .error && !toastIdsBefore.contains($0.id) }
        #expect(newErrors.isEmpty, "\(what) raised \(newErrors.map(\.message))", sourceLocation: sourceLocation)
    }

    /// Sends `action`, which the engine must refuse or fail with `code`, and waits until it
    /// resolved with that error's notice.
    func actFails(
        _ action: UserAction, with code: RavineErrorCode, _ what: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let before = Set(store.toasts.items.map(\.id))
        guard let id = await store.submitAnswered(action) else {
            throw E2EFailure("\(what) was not sent (\(sourceLocation.fileName):\(sourceLocation.line))")
        }
        try await waitUntil("\(what) to fail with \(code)", sourceLocation: sourceLocation) {
            !store.actions.underWay.contains { $0.id == id }
                && store.toasts.items.contains { $0.kind == .error && !before.contains($0.id) && $0.message == code.userMessage }
        }
    }

    var errorToasts: [ToastItem] { store.toasts.items.filter { $0.kind == .error } }

    /// Sets up a computer and waits until it is stopped.
    func setUp(_ name: String, mode: NetworkMode = .limited) async throws -> UInt64 {
        try await act(.setUpComputer(name: name, networkMode: mode), "set up \(name)") {
            computer(named: name)?.state == .stopped
        }
        guard let id = computer(named: name)?.id else { throw E2EFailure("\(name) is not shown") }
        return id
    }

    /// Takes a checkpoint and returns its number, read back from the engine's list.
    func checkpoint(_ computer: UInt64, label: String) async throws -> UInt64 {
        let before = self.computer(computer)?.lastCheckpoint
        try await act(.createCheckpoint(computer: computer, name: label), "checkpoint \(label)") {
            let last = self.computer(computer)?.lastCheckpoint
            return last != nil && last != before
        }
        #expect(await store.loadCheckpoints(computer: computer))
        guard let row = store.checkpointsByComputer[computer]?.value?.first(where: { $0.label == label }) else {
            throw E2EFailure("checkpoint \(label) is not listed")
        }
        #expect(row.trigger == .asked)
        #expect(self.computer(computer)?.lastCheckpoint == row.id)
        return row.id
    }
}

extension RavineStore {
    /// `submit`, then waits until the engine answered the call, or the action ended without its
    /// answer: for a test that needs the call taken before it goes on. Nil when it was not
    /// started.
    @discardableResult
    func submitAnswered(_ action: UserAction, history: String? = nil) async -> ActionID? {
        await answered(submit(action, history: history))
    }

    /// `submitRevert`, then waits as `submitAnswered` does.
    @discardableResult
    func submitRevertAnswered(_ revert: HistoryRevertAction) async -> ActionID? {
        await answered(submitRevert(revert))
    }

    private func answered(_ submission: Submission) async -> ActionID? {
        guard case .started(let id) = submission else { return nil }
        // Woken by each change of `actions`, so the call's answer is seen in the turn after the
        // one that took it, before the session can do anything more.
        while case .underWay(let action)? = actions[id], action.phase == .sending {
            await withCheckedContinuation { (woken: CheckedContinuation<Void, Never>) in
                withObservationTracking { _ = self.actions } onChange: { woken.resume() }
            }
        }
        return id
    }
}
