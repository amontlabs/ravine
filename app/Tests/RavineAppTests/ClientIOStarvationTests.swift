import Darwin
import Foundation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore

/// Regression tests proving that blocking session operations (`follow` and `clientFactory`)
/// never occupy the shared `clientIO` DispatchQueue (capped at `64 + processorCount` worker
/// threads on macOS) and therefore cannot starve `CallQueue` RPCs or other sessions' sync.
@Suite(.serialized)
struct ClientIOStarvationTests {
    /// Exceeds macOS libdispatch's per-root-queue worker cap (`64 + processorCount`: 67–68 on
    /// 3–4-core CI runners, 80 on a 16-core Mac, 96 on a 32-core Mac).
    private static let sessionCount = max(96, ProcessInfo.processInfo.processorCount + 80)

    /// Concurrent sessions blocking inside `follow(timeoutMs: 90_000)` must not prevent
    /// remaining sessions from completing `first sync`, nor starve `CallQueue` reads/actions.
    @Test @MainActor func blockingFollowersDoNotStarveCallQueueOrNewSessions() async throws {
        let tracker = FollowTracker()
        let sessions: [(engine: FakeEngine, store: RavineStore)] = (0..<Self.sessionCount).map { index in
            let engine = FakeEngine()
            let store = RavineStore(
                clientFactory: { () throws(RavineError) -> any RavineClientProtocol in
                    let inner = try engine.connect()
                    return RecordingClient(
                        inner: inner,
                        onEnterFollow: { tracker.enter(index) },
                        onLeaveFollow: { tracker.leave(index) })
                },
                followTimeoutMs: 90_000,
                reconnectBackoff: ReconnectPolicy(initial: .milliseconds(2), maximum: .milliseconds(20)))
            return (engine, store)
        }
        let newcomer = Harness(followTimeoutMs: 90_000)
        var readTask: Task<Void, Never>?
        do {
            for (_, store) in sessions { store.start() }

            // Wait until every session has converged to `.live` and is simultaneously blocked
            // inside `follow(timeoutMs: 90_000)` (proving all `sessionCount` followers are blocked
            // concurrently rather than cycling sequentially or relying on a fixed sleep). Account
            // for @MainActor FIFO starvation from concurrent synchronous @MainActor sibling suites
            // on low-core runners; `followTimeoutMs` exceeds the 45s/60s wall deadlines so no
            // follower can expire while waiting.
            let enterWallDeadline = ContinuousClock.now + .seconds(45)
            let enterTimeout: Duration = .seconds(5)
            let enterStep: Duration = .milliseconds(5)
            var enterActive: Duration = .zero
            var postYields = 0
            while true {
                let allLive = sessions.allSatisfy {
                    $0.store.connectionState == .live && $0.store.projection == $0.engine.currentProjection
                }
                if allLive && tracker.activeCount == Self.sessionCount { break }
                if enterActive >= enterTimeout || ContinuousClock.now >= enterWallDeadline {
                    if postYields < 32 {
                        postYields += 1
                        await Task.yield()
                        continue
                    }
                    break
                }
                let before = ContinuousClock.now
                try await Task.sleep(for: enterStep)
                let waited = ContinuousClock.now - before
                enterActive += waited > .milliseconds(250) ? enterStep : waited
            }
            let liveCount = sessions.filter {
                $0.store.connectionState == .live && $0.store.projection == $0.engine.currentProjection
            }.count
            #expect(
                liveCount == Self.sessionCount,
                "expected all \(Self.sessionCount) sessions live, only \(liveCount) converged")
            #expect(
                tracker.activeCount == Self.sessionCount,
                "expected all \(Self.sessionCount) sessions actively blocked inside follow(), only \(tracker.activeCount) active")

            // A `CallQueue` read must complete promptly rather than waiting 90s behind `follow`.
            let queue = CallQueue()
            let (readResult, task) = await Self.probeCallQueueRead(queue, expected: 42, timeout: .seconds(10))
            readTask = task
            #expect(
                readResult != nil,
                "CallQueue.submit(.read) starved for >10s while \(Self.sessionCount) sessions blocked in follow()")
            if let readResult {
                #expect(try readResult.get() == 42)
            }

            // A brand-new session starting while all others sit in `follow` must also converge
            // fast and serve an RPC over its own `CallQueue`.
            newcomer.store.start()
            try await newcomer.converge("newcomer first sync", timeout: .seconds(4))
            #expect(await newcomer.store.loadEngineStatus())
            #expect(
                tracker.activeCount == Self.sessionCount,
                "expected all \(Self.sessionCount) sessions to remain blocked in follow() throughout probe, only \(tracker.activeCount) active")

            await newcomer.stop()
            for (_, store) in sessions { await store.stop() }
            await readTask?.value
        } catch {
            await newcomer.stop()
            for (_, store) in sessions { await store.stop() }
            await readTask?.value
            throw error
        }
    }

    /// Sessions blocked inside a slow `clientFactory` (as when remote SSH hosts hang during
    /// connect) must not starve `CallQueue` or a healthy local session's `first sync`.
    @Test @MainActor func slowClientFactoriesDoNotStarveCallQueueOrHealthySessions() async throws {
        let gate = ConnectGate()
        let slowStores = (0..<Self.sessionCount).map { _ in
            RavineStore(
                clientFactory: { () throws(RavineError) -> any RavineClientProtocol in
                    gate.waitUntilReleased()
                    throw .failed(.engineUnreachable, message: "unreachable")
                },
                followTimeoutMs: 15_000,
                reconnectBackoff: ReconnectPolicy(initial: .seconds(60), maximum: .seconds(60)))
        }

        let healthy = Harness(followTimeoutMs: 15_000)
        var readTask: Task<Void, Never>?
        do {
            for store in slowStores { store.start() }

            // Wait until all factories are actively blocked (on a capped GCD queue this stalls at
            // `64 + processorCount`, never reaching `sessionCount`).
            let enterWallDeadline = ContinuousClock.now + .seconds(45)
            let enterTimeout: Duration = .seconds(5)
            let enterStep: Duration = .milliseconds(5)
            var enterActive: Duration = .zero
            var postYields = 0
            while gate.waitingCount < Self.sessionCount {
                if enterActive >= enterTimeout || ContinuousClock.now >= enterWallDeadline {
                    if postYields < 32 {
                        postYields += 1
                        await Task.yield()
                        continue
                    }
                    break
                }
                let before = ContinuousClock.now
                try await Task.sleep(for: enterStep)
                let waited = ContinuousClock.now - before
                enterActive += waited > .milliseconds(250) ? enterStep : waited
            }
            #expect(
                gate.waitingCount == Self.sessionCount,
                "expected all \(Self.sessionCount) factories to run concurrently, only \(gate.waitingCount) entered")

            // A `CallQueue` read must complete promptly.
            let queue = CallQueue()
            let (readResult, task) = await Self.probeCallQueueRead(queue, expected: 99, timeout: .seconds(10))
            readTask = task
            #expect(
                readResult != nil,
                "CallQueue.submit(.read) starved for >10s while \(gate.waitingCount) factories blocked")
            if let readResult {
                #expect(try readResult.get() == 99)
            }

            // A healthy session must connect and converge promptly.
            healthy.store.start()
            try await healthy.converge("healthy first sync", timeout: .seconds(4))

            gate.releaseAll()
            await healthy.stop()
            for store in slowStores { await store.stop() }
            await readTask?.value
        } catch {
            gate.releaseAll()
            await healthy.stop()
            for store in slowStores { await store.stop() }
            await readTask?.value
            throw error
        }
    }

    /// The session's follow loop runs with at least a 512 KiB stack (required for
    /// `libravine_client`), keeps `clientFactory`, `snapshot`, and `follow` on the same
    /// dedicated thread (separate from `CallQueue`'s `clientIO`), wakes promptly on `stop()`,
    /// and leaves no open clients across repeated start/stop cycles.
    @Test @MainActor func sessionThreadHasSufficientStackAndStopsCleanlyAcrossCycles() async throws {
        let recorder = ThreadRecorder()
        let engine = FakeEngine()

        let store = RavineStore(
            clientFactory: { () throws(RavineError) -> any RavineClientProtocol in
                recorder.recordFactory(thread: pthread_mach_thread_np(pthread_self()))
                let inner = try engine.connect()
                return RecordingClient(inner: inner, recorder: recorder)
            },
            followTimeoutMs: 60_000,
            reconnectBackoff: .immediate)

        do {
            for _ in 0..<15 {
                recorder.reset()
                store.start()
                let cycleWallDeadline = ContinuousClock.now + .seconds(45)
                let cycleTimeout: Duration = .seconds(5)
                let cycleStep: Duration = .milliseconds(2)
                var cycleActive: Duration = .zero
                var postYields = 0
                while store.connectionState != .live || recorder.followThread == nil {
                    if cycleActive >= cycleTimeout || ContinuousClock.now >= cycleWallDeadline {
                        if postYields < 16 {
                            postYields += 1
                            await Task.yield()
                            continue
                        }
                        throw TimedOut(description: "cycle did not reach follow()")
                    }
                    let before = ContinuousClock.now
                    try await Task.sleep(for: cycleStep)
                    let waited = ContinuousClock.now - before
                    cycleActive += waited > .milliseconds(250) ? cycleStep : waited
                }
                let stackBytes = try #require(recorder.followStackBytes)
                #expect(stackBytes >= 512 * 1024, "follow() ran on stack of \(stackBytes) bytes (< 512 KiB)")
                #expect(recorder.factoryThread == recorder.snapshotThread)
                #expect(recorder.snapshotThread == recorder.followThread)

                let callQueue = CallQueue()
                let callQueueThread = try await callQueue.submit(.read) { () throws(RavineError) -> mach_port_t in
                    pthread_mach_thread_np(pthread_self())
                }.get()
                #expect(callQueueThread != recorder.followThread, "session follow() must not run on CallQueue's thread")

                let stopStart = ContinuousClock.now
                await store.stop()
                let stopElapsed = ContinuousClock.now - stopStart
                #expect(stopElapsed < .seconds(15), "stop() took \(stopElapsed) against 60s follow")
                #expect(engine.openClients == 0)
            }
        } catch {
            await store.stop()
            throw error
        }
    }

    /// Calling `SessionThread.run` after `finish()` fails immediately with `.handleClosed`
    /// without hanging or spawning a thread.
    @Test func finishedSessionThreadRejectsFurtherWorkWithoutHanging() async throws {
        let unused = SessionThread()
        unused.finish()
        let rejected = await unused.run { () throws(RavineError) -> Int in 1 }
        guard case .failure(let error) = rejected else {
            Issue.record("expected handleClosed from finished unused SessionThread")
            return
        }
        #expect(error.code == .handleClosed)

        let used = SessionThread()
        let first = await used.run { () throws(RavineError) -> Int in 7 }
        #expect(try first.get() == 7)
        used.finish()
        let afterFinish = await used.run { () throws(RavineError) -> Int in 8 }
        guard case .failure(let afterError) = afterFinish else {
            Issue.record("expected handleClosed after finish()")
            return
        }
        #expect(afterError.code == .handleClosed)
    }

    /// Submits a `CallQueue` read and polls for up to `timeout` without hanging the caller if
    /// `clientIO` is starved; callers must await the returned task after unblocking.
    private static func probeCallQueueRead(
        _ queue: CallQueue, expected: Int, timeout: Duration
    ) async -> (Result<Int, RavineError>?, Task<Void, Never>) {
        let box = ResultBox()
        let task = Task {
            let result = await queue.submit(.read) { () throws(RavineError) -> Int in expected }
            box.set(result)
        }
        let deadline = ContinuousClock.now + timeout
        while box.get() == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return (box.get(), task)
    }
}

private final class ResultBox: Sendable {
    private let value = Mutex<Result<Int, RavineError>?>(nil)
    func get() -> Result<Int, RavineError>? { value.withLock { $0 } }
    func set(_ result: Result<Int, RavineError>) { value.withLock { $0 = result } }
}

private final class ConnectGate: @unchecked Sendable {
    private let cond = NSCondition()
    private var released = false
    private var waiting = 0

    var waitingCount: Int {
        cond.lock()
        defer { cond.unlock() }
        return waiting
    }

    func waitUntilReleased() {
        cond.lock()
        defer { cond.unlock() }
        waiting += 1
        while !released { cond.wait() }
    }

    func releaseAll() {
        cond.lock()
        released = true
        cond.broadcast()
        cond.unlock()
    }
}

private final class FollowTracker: Sendable {
    private let active = Mutex<Set<Int>>([])

    var activeCount: Int { active.withLock { $0.count } }

    func enter(_ index: Int) {
        active.withLock { _ = $0.insert(index) }
    }

    func leave(_ index: Int) {
        active.withLock { _ = $0.remove(index) }
    }
}

private final class ThreadRecorder: Sendable {
    private struct Data {
        var factoryThread: mach_port_t?
        var snapshotThread: mach_port_t?
        var followThread: mach_port_t?
        var followStackBytes: Int?
    }

    private let data = Mutex(Data())

    var factoryThread: mach_port_t? { data.withLock { $0.factoryThread } }
    var snapshotThread: mach_port_t? { data.withLock { $0.snapshotThread } }
    var followThread: mach_port_t? { data.withLock { $0.followThread } }
    var followStackBytes: Int? { data.withLock { $0.followStackBytes } }

    func recordFactory(thread: mach_port_t) {
        data.withLock {
            if $0.factoryThread == nil {
                $0.factoryThread = thread
            }
        }
    }

    func recordSnapshot(thread: mach_port_t) {
        data.withLock { if $0.snapshotThread == nil { $0.snapshotThread = thread } }
    }

    func recordFollow(thread: mach_port_t, stackBytes: Int) {
        data.withLock {
            if $0.followThread == nil {
                $0.followThread = thread
                $0.followStackBytes = stackBytes
            }
        }
    }

    func reset() {
        data.withLock { $0 = Data() }
    }
}

private final class RecordingClient: RavineClientProtocol, @unchecked Sendable {
    private let inner: any RavineClientProtocol
    private let recorder: ThreadRecorder?
    private let onEnterFollow: (@Sendable () -> Void)?
    private let onLeaveFollow: (@Sendable () -> Void)?

    init(
        inner: any RavineClientProtocol,
        recorder: ThreadRecorder? = nil,
        onEnterFollow: (@Sendable () -> Void)? = nil,
        onLeaveFollow: (@Sendable () -> Void)? = nil
    ) {
        self.inner = inner
        self.recorder = recorder
        self.onEnterFollow = onEnterFollow
        self.onLeaveFollow = onLeaveFollow
    }

    func close() { inner.close() }
    func engineStatus() throws(RavineError) -> EngineStatus { try inner.engineStatus() }
    func engineStop(force: Bool, appManagedOnly: Bool) throws(RavineError) { try inner.engineStop(force: force, appManagedOnly: appManagedOnly) }
    func snapshot() throws(RavineError) -> RavineProjection {
        recorder?.recordSnapshot(thread: pthread_mach_thread_np(pthread_self()))
        return try inner.snapshot()
    }
    func follow(timeoutMs: Int32) throws(RavineError) -> FollowResult {
        recorder?.recordFollow(
            thread: pthread_mach_thread_np(pthread_self()),
            stackBytes: pthread_get_stacksize_np(pthread_self()))
        onEnterFollow?()
        defer { onLeaveFollow?() }
        return try inner.follow(timeoutMs: timeoutMs)
    }
    func computersSetup(name: String, networkMode: NetworkMode) throws(RavineError) -> RavineAcceptedResult { try inner.computersSetup(name: name, networkMode: networkMode) }
    func computersSetup(name: String, networkMode: NetworkMode, copyIn: ImportSpec) throws(RavineError) -> RavineAcceptedResult { try inner.computersSetup(name: name, networkMode: networkMode, copyIn: copyIn) }
    func computersImport(computer: UInt64, spec: ImportSpec) throws(RavineError) -> RavineAcceptedResult { try inner.computersImport(computer: computer, spec: spec) }
    func computersList() throws(RavineError) -> [ComputerSummary] { try inner.computersList() }
    func computersGet(computer: UInt64) throws(RavineError) -> ComputerSummary { try inner.computersGet(computer: computer) }
    func computersStart(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.computersStart(computer: computer) }
    func computersStop(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.computersStop(computer: computer) }
    func computersPause(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.computersPause(computer: computer) }
    func computersResume(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.computersResume(computer: computer) }
    func computersDrop(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.computersDrop(computer: computer) }
    func computersSshInfo(computer: UInt64) throws(RavineError) -> SshInfo { try inner.computersSshInfo(computer: computer) }
    func networkSetMode(computer: UInt64, mode: NetworkMode) throws(RavineError) -> RavineAcceptedResult { try inner.networkSetMode(computer: computer, mode: mode) }
    func networkAllowHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { try inner.networkAllowHost(computer: computer, host: host) }
    func networkRevokeHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { try inner.networkRevokeHost(computer: computer, host: host) }
    func networkReadHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { try inner.networkReadHost(computer: computer, host: host) }
    func networkUnreadHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { try inner.networkUnreadHost(computer: computer, host: host) }
    func networkListHosts(computer: UInt64) throws(RavineError) -> HostLists { try inner.networkListHosts(computer: computer) }
    func networkAddRule(computer: UInt64, rule: Rule) throws(RavineError) -> RavineAcceptedResult { try inner.networkAddRule(computer: computer, rule: rule) }
    func networkAddToolRule(computer: UInt64, id: String, action: RuleAction, host: String, tool: ToolMatch, reason: String) throws(RavineError) -> RavineAcceptedResult { try inner.networkAddToolRule(computer: computer, id: id, action: action, host: host, tool: tool, reason: reason) }
    func networkGrantService(computer: UInt64, port: UInt16, name: String) throws(RavineError) -> RavineAcceptedResult { try inner.networkGrantService(computer: computer, port: port, name: name) }
    func networkRevokeService(computer: UInt64, port: UInt16) throws(RavineError) -> RavineAcceptedResult { try inner.networkRevokeService(computer: computer, port: port) }
    func networkRemoveRule(computer: UInt64, id: String) throws(RavineError) -> RavineAcceptedResult { try inner.networkRemoveRule(computer: computer, id: id) }
    func networkAskUnlisted(computer: UInt64, on: Bool) throws(RavineError) -> RavineAcceptedResult { try inner.networkAskUnlisted(computer: computer, on: on) }
    func networkAnswerAsk(computer: UInt64, fingerprint: String, line: UInt32, action: AskAction, revision: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.networkAnswerAsk(computer: computer, fingerprint: fingerprint, line: line, action: action, revision: revision) }
    func networkDismissAsk(computer: UInt64, fingerprint: String, line: UInt32) throws(RavineError) -> RavineAcceptedResult { try inner.networkDismissAsk(computer: computer, fingerprint: fingerprint, line: line) }
    func secretsAdd(name: String, allowedHosts: [String], value: SecretBytes) throws(RavineError) -> RavineAcceptedResult { try inner.secretsAdd(name: name, allowedHosts: allowedHosts, value: value) }
    func secretsList() throws(RavineError) -> [SecretSummary] { try inner.secretsList() }
    func secretsAttach(secret: UInt64, computer: UInt64, envVar: String) throws(RavineError) -> RavineAcceptedResult { try inner.secretsAttach(secret: secret, computer: computer, envVar: envVar) }
    func secretsDetach(secret: UInt64, computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.secretsDetach(secret: secret, computer: computer) }
    func secretsDelete(secret: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.secretsDelete(secret: secret) }
    func checkpointsCreate(computer: UInt64, label: String?) throws(RavineError) -> RavineAcceptedResult { try inner.checkpointsCreate(computer: computer, label: label) }
    func checkpointsList(computer: UInt64) throws(RavineError) -> [CheckpointRow] { try inner.checkpointsList(computer: computer) }
    func checkpointsRestore(computer: UInt64, checkpoint: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.checkpointsRestore(computer: computer, checkpoint: checkpoint) }
    func checkpointsFork(computer: UInt64, checkpoint: UInt64, name: String) throws(RavineError) -> RavineAcceptedResult { try inner.checkpointsFork(computer: computer, checkpoint: checkpoint, name: name) }
    func checkpointsDiff(computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> [DiffRow] { try inner.checkpointsDiff(computer: computer, from: from, to: to) }
    func linksListPending() throws(RavineError) -> [LinkRow] { try inner.linksListPending() }
    func linksApprove(link: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.linksApprove(link: link) }
    func linksDeny(link: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.linksDeny(link: link) }
    func portsList(computer: UInt64?) throws(RavineError) -> PortList { try inner.portsList(computer: computer) }
    func portsOpen(computer: UInt64, guestPort: UInt16, kind: PortKind) throws(RavineError) -> RavineAcceptedResult { try inner.portsOpen(computer: computer, guestPort: guestPort, kind: kind) }
    func portsClose(port: UInt64) throws(RavineError) -> RavineAcceptedResult { try inner.portsClose(port: port) }
    func portsGrant(computer: UInt64, first: UInt16, last: UInt16) throws(RavineError) -> RavineAcceptedResult { try inner.portsGrant(computer: computer, first: first, last: last) }
    func portsRevoke(computer: UInt64, first: UInt16, last: UInt16) throws(RavineError) -> RavineAcceptedResult { try inner.portsRevoke(computer: computer, first: first, last: last) }
    func recordEntries(_ query: RecordQuery) throws(RavineError) -> [RecordEntry] { try inner.recordEntries(query) }
    func recordEntries(_ query: RecordQuery, onPage: ([RecordEntry]) -> Void) throws(RavineError) { try inner.recordEntries(query, onPage: onPage) }
    func recordHead(computer: UInt64?) throws(RavineError) -> RecordHead { try inner.recordHead(computer: computer) }
    func recordVerify(computer: UInt64?) throws(RavineError) -> RecordVerify { try inner.recordVerify(computer: computer) }
    func recordOpinions(computer: UInt64, limit: UInt32?, afterLine: UInt64?) throws(RavineError) -> [MatcherOpinion] { try inner.recordOpinions(computer: computer, limit: limit, afterLine: afterLine) }
    func receiptsList(computer: UInt64, sinceNs: Int64?, untilNs: Int64?) throws(RavineError) -> [ReceiptSummary] { try inner.receiptsList(computer: computer, sinceNs: sinceNs, untilNs: untilNs) }
    func receiptsGet(receipt: UInt64) throws(RavineError) -> ReceiptDetail { try inner.receiptsGet(receipt: receipt) }
    func receiptsGetBetween(computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> ReceiptDetail { try inner.receiptsGetBetween(computer: computer, from: from, to: to) }
    func receiptsExport(receipt: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?) throws(RavineError) -> ExportOutput { try inner.receiptsExport(receipt: receipt, format: format, includeRecord: includeRecord, includeDiffs: includeDiffs, destPath: destPath) }
    func receiptsExportBetween(computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?) throws(RavineError) -> ExportOutput { try inner.receiptsExportBetween(computer: computer, from: from, to: to, format: format, includeRecord: includeRecord, includeDiffs: includeDiffs, destPath: destPath) }
    func extensionsList() throws(RavineError) -> ExtensionList { try inner.extensionsList() }
    func extensionsInspect(id: String, computer: UInt64?) throws(RavineError) -> ExtensionInspect { try inner.extensionsInspect(id: id, computer: computer) }
    func extensionsImport(manifest: Data) throws(RavineError) -> ExtensionImportResult { try inner.extensionsImport(manifest: manifest) }
    func extensionsInstall(computer: UInt64, id: String, shownDigest: String) throws(RavineError) -> RavineAcceptedResult { try inner.extensionsInstall(computer: computer, id: id, shownDigest: shownDigest) }
    func extensionsEnable(computer: UInt64, id: String, shownDigest: String) throws(RavineError) -> RavineAcceptedResult { try inner.extensionsEnable(computer: computer, id: id, shownDigest: shownDigest) }
    func extensionsDisable(computer: UInt64, id: String) throws(RavineError) -> RavineAcceptedResult { try inner.extensionsDisable(computer: computer, id: id) }
    func extensionsRemove(id: String) throws(RavineError) -> RavineAcceptedResult { try inner.extensionsRemove(id: id) }
    func panelsList(where location: PanelWhere?) throws(RavineError) -> PanelList { try inner.panelsList(where: location) }
    func panelsShow(computer: UInt64, extension: String, panel: String) throws(RavineError) -> PanelView { try inner.panelsShow(computer: computer, extension: `extension`, panel: panel) }
}
