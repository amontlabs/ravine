import Foundation
import Observation
import RavineTestSupport
import Testing

@testable import RavineAppCore
@testable import RavineClient
@testable import RavineLegacyFFI

// ---------------------------------------------------------------------------------------------
// A presenter bridge and fleet store following a real engine
// ---------------------------------------------------------------------------------------------

/// A test's folder, engine, presenter bridge and fleet store. `run` sets them up and always tears
/// them down.
@MainActor
final class E2EEnvironment {
    let kind: EngineKind
    let folder: E2EFolder
    private(set) var engine: EngineProcess?
    let bridge: PresenterBridge
    let fleet: FleetStore
    var window: WindowState { fleet.selectedWindow }
    /// What every engine of this test that has stopped wrote on its standard output and error.
    private var pastOutput = Data()

    private init(kind: EngineKind, folder: E2EFolder) throws {
        self.kind = kind
        self.folder = folder
        let made = try Self.makeStack(data: folder.data)
        bridge = made.bridge
        fleet = made.fleet
    }

    private static func makeStack(data: String) throws -> (bridge: PresenterBridge, fleet: FleetStore) {
        let bridge = try PresenterBridge(hosts: [(.local, .local(dataDirectory: data))])
        let fleet = FleetStore(
            bridge: bridge,
            registry: nil,
            defaults: nil,
            sshIncludeReader: { .installed(dataDirectory: data) },
            cliLinkReader: { LocalCliLinkState(status: .absent, linkPath: "/l", targetPath: nil, dirOnPath: false) })
        return (bridge, fleet)
    }

    /// Another bridge and fleet store on the test's engine, as the app has once it starts again.
    /// The test closes `bridge` before it ends.
    func newStack() throws -> (bridge: PresenterBridge, fleet: FleetStore) {
        try Self.makeStack(data: folder.data)
    }

    /// Runs `body` against a fresh engine of `kind` with a presenter bridge following it live.
    /// Whatever `body` does, the bridge is closed, the engine stopped and waited for, any legacy
    /// client library started by raw verification checks is stopped with nothing left open and no
    /// free refused meanwhile, and the folder removed.
    static func run(_ kind: EngineKind, _ body: (E2EEnvironment) async throws -> Void) async throws {
        if RavineLibrary.isInitialized { try RavineLibrary.shutdown() }
        let refusedBefore = RavineBuffers.refusedFrees.load(ordering: .relaxed)
        let folder = try E2EFolder()
        let env = try E2EEnvironment(kind: kind, folder: folder)
        var failure: (any Error)?
        do {
            try env.startEngine()
            try await env.waitLive()
            try await body(env)
        } catch {
            failure = error
        }
        await env.fleet.firstLocalSetupRead.value
        if !env.bridge.isClosed {
            try? await env.bridge.close()
        }
        env.engine?.terminate()
        env.engine = nil
        if RavineLibrary.isInitialized {
            #expect(throws: Never.self, "the library found a handle or a buffer left open") { try RavineLibrary.shutdown() }
        }
        #expect(RavineBuffers.refusedFrees.load(ordering: .relaxed) == refusedBefore, "the library refused a free")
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
    // Waiting on the presenter bridge & fleet store
    // -----------------------------------------------------------------------------------------

    /// Waits until `condition` holds, syncing the fleet store and bridge with adaptive backoff for
    /// at most `timeout`.
    func waitUntil(
        _ what: String, timeout: Duration = .seconds(30), sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var delayMs = 1
        while true {
            if !bridge.isClosed { fleet.sync() }
            if condition() { return }
            guard clock.now < deadline else {
                let p = bridge.projection
                throw E2EFailure(
                    "timed out after \(timeout) waiting for \(what) (\(sourceLocation.fileName):\(sourceLocation.line)); "
                        + "connection \(bridge.connectionState), computers \(p?.computers.map { "\($0.name)=\($0.state.rawValue)" } ?? []), "
                        + "pending \(bridge.actions.underWay.map(\.kind.rawValue)), toasts \(window.toasts.items.map(\.message))")
            }
            try await Task.sleep(for: .milliseconds(delayMs))
            delayMs = min(delayMs * 2, 15)
        }
    }

    func waitLive(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil("the bridge to be live", sourceLocation: sourceLocation) {
            bridge.connectionState == .live && bridge.projection != nil
        }
    }

    var projection: RavineProjection {
        get throws {
            guard let p = bridge.projection else { throw E2EFailure("no state is shown") }
            return p
        }
    }

    func computer(named name: String) -> ComputerRow? {
        bridge.projection?.computers.first { $0.name == name }
    }

    func computer(_ id: UInt64) -> ComputerRow? {
        bridge.projection?.computer(id)
    }

    /// A raw client of its own on the engine, apart from the presenter bridge, for what a test
    /// checks the presenter against: on the test's data, or on `dataDirectory`. Closed before return.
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
    // Reads driven through PresenterView
    // -----------------------------------------------------------------------------------------

    /// Adds `ask` to the window's active docks (syncing `PresenterView` into Zig) and waits until
    /// `ready` holds on the kept `LoadState`.
    @discardableResult
    func loadKept<Value: Equatable>(
        _ ask: PresenterKeptAsk<Value>,
        timeout: Duration = .seconds(15),
        sourceLocation: SourceLocation = #_sourceLocation,
        until ready: (LoadState<Value>) -> Bool = { $0.value != nil || $0.error != nil || $0.unsupportedReason != nil }
    ) async throws -> LoadState<Value> {
        var docks = window.activeDocks
        if !docks.contains(ask.ask) {
            docks.append(ask.ask)
            try window.syncView(to: bridge, docks: docks)
        } else {
            try window.syncView(to: bridge)
            try? bridge.readAgain()
        }
        var latest = LoadState<Value>()
        try await waitUntil("kept \(ask.ask)", timeout: timeout, sourceLocation: sourceLocation) {
            guard let state = try? bridge.kept(ask) else { return false }
            latest = state
            return ready(state)
        }
        return latest
    }

    /// Ensures the presenter is reading `computer`'s record (and optionally cutting `scope`), and
    /// waits until `ready` holds on `bridge.recordRows(...)`.
    func loadRecordPage(
        computer: UInt64,
        scope: PresenterView.Scope? = nil,
        count: UInt32 = 4_000,
        timeout: Duration = .seconds(15),
        sourceLocation: SourceLocation = #_sourceLocation,
        until ready: (PresenterRecordPage) -> Bool = { $0.isRead }
    ) async throws -> PresenterRecordPage {
        try bridge.show(PresenterView(
            computer: computer,
            scope: scope,
            docks: window.activeDocks,
            pollsFleet: true))
        var latest = PresenterRecordPage(rows: [], isRead: false)
        try await waitUntil("record rows of computer \(computer)", timeout: timeout, sourceLocation: sourceLocation) {
            guard let page = try? bridge.recordRows(PresenterRecordWindow(computer: computer, scope: scope, count: count)) else {
                return false
            }
            latest = page
            return ready(page)
        }
        return latest
    }

    /// Oldest-first decoded `RecordLine`s from a newest-first `PresenterRecordPage`.
    static func linesOldestFirst(from page: PresenterRecordPage) -> [RecordLine] {
        page.rows.reversed().compactMap { if case .line(let line) = $0.entry { line } else { nil } }
    }

    /// History entries currently read by the presenter for the shown host.
    func historyEntries(count: UInt32 = 500) -> [HistoryEntry] {
        guard let page = try? bridge.historyRows(count: count) else { return [] }
        let history = bridge.projection?.history
        return page.rows.compactMap { $0.historyEntry(in: history) }
    }

    // -----------------------------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------------------------

    /// Sends `action` through `bridge` and waits until it ended and `settled` holds. It must end
    /// done, and raise no error notice.
    func act(
        _ action: UserAction, _ what: String, history: String? = nil, sourceLocation: SourceLocation = #_sourceLocation,
        until settled: () -> Bool = { true }
    ) async throws {
        let toastIdsBefore = Set(window.toasts.items.map(\.id))
        let submission = try bridge.act(action, history: history)
        guard case .started(let id) = submission else {
            throw E2EFailure("\(what) was not sent: \(submission) (\(sourceLocation.fileName):\(sourceLocation.line))")
        }
        try await waitUntil(what, sourceLocation: sourceLocation) {
            if case .ended? = bridge.actions[id] { return settled() }
            return false
        }
        if case .ended(let ended)? = bridge.actions[id], case .done = ended.end {} else {
            Issue.record("\(what) ended \(String(describing: bridge.actions[id]))", sourceLocation: sourceLocation)
        }
        let newErrors = window.toasts.items.filter { $0.kind == .error && !toastIdsBefore.contains($0.id) }
        #expect(newErrors.isEmpty, "\(what) raised \(newErrors.map(\.message))", sourceLocation: sourceLocation)
    }

    /// Sends `action`, which the engine must refuse or fail with `code`, and waits until it
    /// resolved with that error's notice.
    func actFails(
        _ action: UserAction, with code: RavineErrorCode, _ what: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let before = Set(window.toasts.items.map(\.id))
        let submission = try bridge.act(action)
        guard case .started(let id) = submission else {
            throw E2EFailure("\(what) was not sent: \(submission) (\(sourceLocation.fileName):\(sourceLocation.line))")
        }
        try await waitUntil("\(what) to fail with \(code)", sourceLocation: sourceLocation) {
            if case .ended? = bridge.actions[id] {
                return window.toasts.items.contains { $0.kind == .error && !before.contains($0.id) && $0.message == code.userMessage }
            }
            return false
        }
    }

    var errorToasts: [ToastItem] { window.toasts.items.filter { $0.kind == .error } }

    /// Sets up a computer and waits until it is stopped.
    func setUp(_ name: String, mode: NetworkMode = .limited) async throws -> UInt64 {
        try await act(.setUpComputer(name: name, networkMode: mode), "set up \(name)") {
            computer(named: name)?.state == .stopped
        }
        guard let id = computer(named: name)?.id else { throw E2EFailure("\(name) is not shown") }
        return id
    }

    /// Takes a checkpoint and returns its number, read back from the presenter's checkpoint list.
    func checkpoint(_ computer: UInt64, label: String) async throws -> UInt64 {
        let before = self.computer(computer)?.lastCheckpoint
        try await act(.createCheckpoint(computer: computer, name: label), "checkpoint \(label)") {
            let last = self.computer(computer)?.lastCheckpoint
            return last != nil && last != before
        }
        let listed = try await loadKept(.checkpoints(computer: computer)) { state in
            state.value?.contains { $0.label == label } == true
        }
        guard let row = listed.value?.first(where: { $0.label == label }) else {
            throw E2EFailure("checkpoint \(label) is not listed")
        }
        #expect(row.trigger == .asked)
        #expect(self.computer(computer)?.lastCheckpoint == row.id)
        return row.id
    }
}
