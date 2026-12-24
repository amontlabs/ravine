import Foundation
import RavineClient

@testable import RavineAppCore

/// The state a `FakeEngine` keeps, with rows it can change.
struct FakeState: Hashable, Sendable {
    var history: String
    var seq: UInt64
    var computers: [Computer] = []
    var secrets: [Secret] = []
    var attachments: [AttachmentRow] = []
    var links: [LinkRow] = []
    var ports: [Port] = []
    /// What each computer reports it listens on, and the ports you pre-granted.
    var listeners: [ListenerRow] = []
    var portGrants: [PortRange] = []
    var operations: [Operation] = []
    var rules: [Rule] = []
    var askLines: [AskLine] = []
    /// Every extension installed on a computer, as the core's `extension_rows` table holds it.
    var extensions: [ExtensionInstall] = []

    struct ExtensionInstall: Hashable, Sendable {
        var computer: UInt64
        var id: String
        var digest: String
        var enabled: Bool
    }

    struct Computer: Hashable, Sendable {
        var id: UInt64
        var name: String
        var state: ComputerState
        var networkMode: NetworkMode
        var lastCheckpoint: UInt64? = nil
        var parentComputer: UInt64? = nil
        var parentCheckpoint: UInt64? = nil
        var op: UInt64? = nil
        var hosts: [String] = []
        var readHosts: [String] = []
        var askUnlisted = false
        var askRevision: UInt64 = 0
        /// The ports of the Mac the computer is granted, in the order granted.
        var services: [Service] = []
        var pauseCause: PauseCause? = nil
    }

    struct Service: Hashable, Sendable {
        var port: UInt16
        var name: String
        var grant: UInt64
    }

    struct Rule: Hashable, Sendable {
        var computer: UInt64
        var id: String
        var action: RuleAction
        var host: String
        /// The tools it matches; `none` for a rule on requests.
        var tool: ToolMatch = .none
        /// The port of the Mac a rule of a service names; 0 for a rule on the network.
        var service: UInt16 = 0
        var method: String = ""
        var path: String = ""
        var field: FieldMatch? = nil
    }

    /// A line of a computer's open ask, as the core's `ask_lines` table holds it.
    struct AskLine: Hashable, Sendable {
        var computer: UInt64
        var fingerprint: String
        var line: UInt32
        var host: String
        var port: UInt16
        var method: String
        var path: String
        var status: AskLineStatus
        var answer: AskAction?
        var copies: UInt16
        var revision: UInt64
        /// The rule that holds it, empty when asking on unlisted hosts does; and the tool a tool
        /// rule holds the call for.
        var rule: String = ""
        var tool: String = ""
        /// The port of the Mac a held call goes to; 0 for a request on the network.
        var service: UInt16 = 0
    }

    struct Secret: Hashable, Sendable {
        var id: UInt64
        var name: String
        var hosts: [String]
    }

    struct Port: Hashable, Sendable {
        var id: UInt64
        var computer: UInt64
        var guestPort: UInt16
        var hostPort: UInt16
        var kind: PortKind
        var state: PortState
        var grantedBy: PortGrantedBy = .you
    }

    struct Operation: Hashable, Sendable {
        var id: UInt64
        var computer: UInt64?
        var kind: OperationKind
    }
}

/// An engine in memory, for the store's tests, with a client library in front of it as
/// `libravine_client` is: each client's follower holds its own view of the state, which `follow`
/// moves on into a new history and `snapshot` hands out. Every other call and read of a client
/// is pinned to the history it was opened in (`client.zig`): once the engine has another, the
/// client latches, and each fails with `history_changed`, or `outcome_unknown` for one already
/// sent, until the client is closed. Every fault of the protocol model is a method: `crash`,
/// `restart`, `rebuild`, ring eviction, `evictSessions`, calls whose outcome is unknown, calls
/// that answer only after the store showed their end, held follows, actions and reads, followers
/// that lag, and changes made by another client.
final class FakeEngine: @unchecked Sendable {
    struct Checkpoint {
        let id: UInt64
        let parent: UInt64?
        let createdAtNs: Int64
    }

    struct Running {
        let kind: OperationKind
        let computer: UInt64?
        /// The host a read or unread turns reading on or off for.
        var host: String? = nil
        /// A change of policy that widens what the computer may reach or read: an allow, a
        /// read, or a mode that opens it further.
        var widening = false
        /// The line of the computer's ask an answer is for.
        var line: UInt32? = nil
        /// The copy-in a setup or a start goes on to import: a failure of either ends it.
        var copyIn: ImportSpec? = nil
        /// Changes the state and returns the events of the operation's end.
        let finish: (FakeEngine, OperationOutcome) -> [(RavineEventKind, [String: Any])]
    }

    let cond = NSCondition()

    // The engine's state. Guarded by `cond`.
    private(set) var generation: UInt64 = 1
    /// The number of the last policy a grant of a service was made under.
    var policyEpoch: UInt64 = 0
    var state: FakeState
    private(set) var up = true
    /// Every whole state of every history, by "history:seq": what the app may show.
    private(set) var states: [String: FakeState] = [:]
    /// Each mutating call carried out for a client: the history the client was opened in, and
    /// the one it was carried out in (`NoCrossHistoryMutation`: always the same).
    private(set) var carriedOut: [(opened: String, engine: String)] = []

    /// The calls carried out in another history than the one their client was opened in.
    var crossHistoryCalls: Int { locked { carriedOut.filter { $0.opened != $0.engine }.count } }
    private var ring: [EventRecord] = []
    var ringCapacity = 4_096
    /// The JSON of each event of this history, by seq, for the record.
    private var eventData: [UInt64: (kind: RavineEventKind, data: [String: Any])] = [:]
    private var clients: [FakeClient] = []
    private var nextId: UInt64 = 1
    /// The number of the last line of an ask, across computers, as the core's `next_ask_line`.
    private var nextAskLine: UInt32 = 0
    private(set) var running: [UInt64: Running] = [:]
    var checkpoints: [UInt64: [Checkpoint]] = [:]
    /// The lines of this history's events already made, by record and number: a long record is asked for
    /// many times.
    private var writtenLines: [UInt64?: [UInt64: RecordLine]] = [:]
    /// The records, by computer or nil for the engine's own, that a start of the engine mended: each holds
    /// these lines and none else.
    var mendedRecords: [UInt64?: [RecordLine]] = [:]
    /// Extra record lines injected by tests, keyed by computer id.
    var extraRecordLines: [UInt64: [RecordLine]] = [:]
    /// What every diff answers; nil for an engine that has none.
    var diff: CheckpointDiff?
    /// The lines of each computer's opinions, as their file holds them: an empty one is numbered and
    /// left out of an answer.
    var opinionsByComputer: [UInt64: [String]] = [:]
    /// The asks for opinions, in order.
    var opinionAsks: [(after: UInt64?, limit: UInt32?)] = []
    /// Called before each ask for opinions is answered, with how many came before it.
    var onOpinionAsk: ((FakeEngine, Int) -> Void)?
    /// SSH info answers injected by tests, keyed by computer id.
    var sshInfoByComputer: [UInt64: SshInfo] = [:]
    /// The extensions the engine holds, apart from where they are installed. Guarded by `cond`.
    var extensionStore = FakeExtensionStore()
    /// Every extension call of a client, in order, with what it confirmed: `install:<c>:<id>:<digest>`.
    var extensionCalls: [String] = []
    /// The seqs of the lines each record read handed out, in order, by the read's key.
    var recordAnswers: [String: [[UInt64]]] = [:]
    private var callNumber: UInt64 = 0
    private var clock: Int64 = 1_764_000_000_000_000_000

    // Faults, armed by the tests. Guarded by `cond`.
    /// The next mutating call is carried out, but the caller gets `outcome_unknown`.
    var armOutcomeUnknown = false
    /// The next mutating call that starts an operation finishes it at once, and answers only
    /// once `follow` delivered the end to the caller.
    var armFollowBeatsAccepted = false
    /// Reads of `checkpoints_list`, `record_head`, `engine_status` and exports answer what they
    /// read, but only once `releaseReads()` is called. A client's first `engine_status`, the
    /// session's own check when it connects, is never held.
    var holdReads = false
    /// Reads of a computer's record answer what they read, but only once `releaseReads()` is
    /// called.
    var holdRecordReads = false
    private var readsReleased = 0
    /// `follow` hands out nothing while set: the follower lags while calls go ahead.
    var holdFollow = false
    /// The next `follow` says that its follower started again from the whole state, on a connection of its own
    /// that it made again: no call of the client fails.
    var resyncNext = false
    /// The client's mutating calls wait, once carried out, until `releaseActions()`: their
    /// answer has not come back yet. Closing the client wakes such a call, which then fails
    /// with `outcome_unknown`, as `ravine_client_close` does to a call already sent.
    var holdActions = false
    /// Held calls already have their answer, and only the thread that carries it back is late:
    /// closing the client does not change it, and it comes at `releaseActions()`.
    var lateAnswers = false
    private var actionsReleased = 0
    /// How many mutating calls are waiting.
    private(set) var actionsWaiting = 0
    /// How many mutating call attempts entered `mutate`, counted before the handle is checked
    /// (including attempts refused with `handle_closed` or `history_changed`).
    private(set) var clientCalls = 0
    /// The most whole inputs one `follow` hands out: a follower may take several to catch up.
    var inputsPerFollow = Int.max
    /// The last event of this history the store showed, as `Harness` tells it.
    private var shownSeq: UInt64 = 0
    /// How many of the newest events are not in the record yet.
    var recorderBehind: UInt64 = 0
    /// Whether this fake engine was launched with `--managed-by-app`.
    var managedByApp = true
    /// Set to `true` once `stopEngine` accepts a stop request.
    private(set) var engineStopped = false
    /// Reads of the engine's own record fail.
    var failEngineRecord = false
    /// `checkpoints_list` answers with text the client cannot decode.
    var unreadableCheckpoints = false
    /// The record line of the event of this number does not decode: a read of a computer's
    /// record hands it out as text the client cannot read, between the lines around it.
    var unreadableRecordLineAt: UInt64?
    /// The same, in the engine's own record.
    var unreadableEngineRecordLineAt: UInt64?
    /// The lines of a computer's record it says yes to are handed out as text in which the client reads not
    /// even a number.
    var numberlessRecordLines: ((UInt64) -> Bool)?
    /// Reads of every computer's own record fail.
    var failComputerRecords = false
    /// Custom `record.verify` replies keyed by computer id (`0` for the engine's own record).
    var verifyReplyByComputer: [UInt64: RecordVerify] = [:]
    /// A record read page by page hands out this many lines a page; nil is one page.
    var recordPageLines: Int?
    /// A record read page by page fails after handing out this many pages.
    var failRecordAfterPages: Int?
    /// How many pages each record read page by page handed out, in order.
    var recordPagesServed: [Int] = []
    /// Operations end as soon as they start.
    var autoFinish = false
    /// A planted fault: the library before pinning, which registered a client again in a
    /// rebuilt engine's new history and carried on there.
    var unpinned = false
    /// The outcome operations end with when `autoFinish` is on.
    var autoOutcome: OperationOutcome = .done
    /// What every import says it sent and left behind, on every end of it but a refused walk.
    var importSummary: ImportSummary? = ImportSummary(
        files: 42, dirs: 7, links: 1, bytes: 123_456, skippedIgnored: 3, skippedEnv: 1, skippedLinksOutside: 1,
        repositories: 1, sshRemotes: 1)
    /// The operation the engine starts once an operation ends, as a setup's copy-in goes on to a
    /// start and then to its import.
    private var followUps: [UInt64: (FakeEngine, OperationOutcome) -> Void] = [:]
    /// Every read a client made, in order: which client, what it read, and, for a record, from
    /// when (nil: the whole record).
    private(set) var readLog: [ReadCall] = []
    /// While set, each read waits once it read its answer, until the test releases it by its
    /// id (`gatedReads`, `releaseRead`), in any order. Closing its client wakes it.
    var gateReads = false
    private(set) var gatedReads: [GatedRead] = []
    private var releasedReads: Set<UInt64> = []
    private var nextGateId: UInt64 = 1
    /// The next read of each key fails with its error, once, after any gate.
    var failNextRead: [String: RavineError] = [:]
    /// The secrets whose value the engine no longer has.
    var secretsWithoutValue: Set<UInt64> = []
    /// What `network_list_hosts` says beside the hosts allowed and read: those seen and denied, and how many
    /// more of each the record holds.
    var hostsSeen: [String] = []
    var hostsDenied: [String] = []
    var hostsLeftOut: (seen: Int, denied: Int) = (0, 0)
    /// The ports of the Mac another program holds: a sign-in that needs one is refused.
    var portsInUse: Set<UInt16> = []
    /// The next `follow` of any client fails with this error, once, leaving the client open.
    var failNextFollow: RavineError?
    /// The next close of a client waits, before the client is closed, until `releaseClose()`.
    var holdNextClose = false
    private var closesReleased = 0
    /// How many closes are held.
    private(set) var closesWaiting = 0
    /// How many closes wait for another close of the same client to finish.
    private(set) var closesQueued = 0
    /// How many clients were opened.
    private(set) var connects = 0
    /// The value each `secrets.add` of a client was handed, in order; nil for one already wiped.
    private(set) var secretValuesReceived: [String?] = []
    /// Every call of a client that reached the engine, in order: a read's key, or "action".
    private(set) var callOrder: [String] = []
    /// What each open preview asks for, by its port, as the engine's driver holds it: a preview not
    /// in it is `forgotten`. An engine that starts again holds none (`forgetPreviewKeys`).
    private var previewKeys: [UInt64: PreviewKey] = [:]
    /// What a preview opened from now on asks for; nil gives each a key of its own.
    var previewsAsk: PreviewKey?
    /// The Mac port a preview opened from now on gets, as a preview closed and opened again gets the
    /// lowest free one; nil gives each another.
    var previewHostPort: UInt16?
    /// The kind of every operation started, in order.
    private(set) var startedKinds: [OperationKind] = []

    /// One read a client made.
    struct ReadCall: Hashable {
        let session: UInt64
        let key: String
        /// For a record read: the line it goes on after, nil for the whole record.
        let afterSeq: UInt64??
    }

    /// The key of a client's first `engine_status`, the session's own check when it connects.
    static let connectStatus = "connect-status"

    /// One read waiting at the gate.
    struct GatedRead: Hashable {
        let id: UInt64
        let session: UInt64
        let key: String
    }

    init() {
        state = FakeState(history: Wire.historyHex(1), seq: 0)
        states[key(state)] = state
    }

    private func key(_ p: FakeState) -> String { "\(p.history):\(p.seq)" }

    func id() -> UInt64 {
        defer { nextId += 1 }
        return nextId
    }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        cond.lock()
        defer { cond.unlock() }
        return try body()
    }

    // -----------------------------------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------------------------------

    /// Appends one input's events. Called with `cond` held, after the state was changed.
    func input(_ events: [(RavineEventKind, [String: Any])]) {
        guard !events.isEmpty else { return }
        for (i, (kind, data)) in events.enumerated() {
            state.seq += 1
            let record = Wire.record(state.seq, ends: i == events.count - 1, kind, data)
            ring.append(record)
            eventData[state.seq] = (kind, data)
        }
        if ring.count > ringCapacity { ring.removeFirst(ring.count - ringCapacity) }
        states[key(state)] = state
        cond.broadcast()
    }

    /// The kind of every event of this history, oldest first. Read with `cond` held.
    var eventKinds: [RavineEventKind] { eventData.keys.sorted().compactMap { eventData[$0]?.kind } }

    var currentState: FakeState { locked { state } }
    var history: String { locked { state.history } }

    private var cachedProjectionByKey: [String: (state: FakeState, projection: RavineProjection)] = [:]

    /// Decoded projection of `s`, cached by history:seq when `s` is unchanged. Called with `cond` held.
    private func projection(for s: FakeState) -> RavineProjection {
        let k = key(s)
        if let hit = cachedProjectionByKey[k], hit.state == s { return hit.projection }
        let p = Wire.projection(s)
        cachedProjectionByKey[k] = (s, p)
        return p
    }

    /// Whether the engine had `p`, whole, at its history and event number.
    func hadState(_ p: RavineProjection) -> Bool {
        locked { states["\(p.history):\(p.seq)"].map { projection(for: $0) } == p }
    }

    var currentProjection: RavineProjection { locked { projection(for: state) } }

    /// The store showed `p`.
    func noteShown(_ p: RavineProjection) {
        locked {
            if p.history == state.history { shownSeq = max(shownSeq, p.seq) }
            cond.broadcast()
        }
    }

    // -----------------------------------------------------------------------------------------
    // Faults of the whole engine
    // -----------------------------------------------------------------------------------------

    /// The engine stops: every connection is closed and connecting fails until `restart`.
    func crash() {
        locked {
            up = false
            for c in clients { c.closed = true }
            clients = []
            cond.broadcast()
        }
    }

    /// The engine comes back with the same history and state.
    func restart() {
        locked {
            up = true
            cond.broadcast()
        }
    }

    /// The engine comes back with a new history: same computers with the same numbers, events
    /// numbered again. Running operations are lost, as a rebuilt engine forgets them. Open
    /// clients stay open, as the library's do: their followers say `resync` when they next
    /// follow, and their calls and reads fail with `history_changed`.
    func rebuild() {
        locked {
            up = true
            generation += 1
            running = [:]
            ring = []
            eventData = [:]
            writtenLines = [:]
            shownSeq = 0
            var next = state
            next.history = Wire.historyHex(generation)
            next.seq = 1
            next.operations = []
            for i in next.computers.indices { next.computers[i].op = nil }
            state = next
            checkpoints = [:]
            states[key(state)] = state
            cond.broadcast()
        }
    }

    /// The engine closes every session: their next `follow` fails with `session_evicted`.
    func evictSessions() {
        locked {
            var events: [(RavineEventKind, [String: Any])] = []
            for c in clients {
                c.evicted = true
                events.append((.sessionEvicted, ["session": c.session]))
            }
            clients = []
            input(events)
        }
    }

    /// Blocks until `n` mutating calls of clients came to the engine, for at most `seconds`, and
    /// returns once the last of them has returned or is held: a call holds the engine's lock from
    /// when it is counted until then. A test on the main actor that calls it holds the store
    /// still meanwhile. False when they did not come.
    func waitForClientCalls(_ n: Int, seconds: Double = 30) -> Bool {
        locked {
            let deadline = Date().addingTimeInterval(seconds)
            while clientCalls < n {
                if !cond.wait(until: deadline) { return clientCalls >= n }
            }
            return true
        }
    }

    /// Blocks until another close queues behind a held close, reads `connects`, releases the held
    /// close, and returns `connects`. Runs on a caller-owned thread so Swift's cooperative pool
    /// is never blocked by polling.
    func waitForQueuedCloseAndRelease(seconds: Double = 30) -> Int {
        locked {
            let deadline = Date().addingTimeInterval(seconds)
            while closesQueued == 0 {
                if !cond.wait(until: deadline) { break }
            }
            let current = connects
            closesReleased += 1
            cond.broadcast()
            return current
        }
    }

    /// Dispatches `waitForQueuedCloseAndRelease` synchronously onto a non-isolated GCD queue so
    /// neither `@MainActor` nor Swift's cooperative pool can starve or inherit main-actor checks.
    func startReleaseOnQueuedClose(seconds: Double = 30) -> @Sendable () async -> Int {
        final class IntBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func set(_ v: Int) { lock.withLock { value = v } }
            func get() -> Int { lock.withLock { value } }
        }
        let group = DispatchGroup()
        let box = IntBox()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            box.set(self.waitForQueuedCloseAndRelease(seconds: seconds))
            group.leave()
        }
        return {
            await withCheckedContinuation { continuation in
                group.notify(queue: .global(qos: .userInitiated)) {
                    continuation.resume(returning: box.get())
                }
            }
        }
    }

    func releaseReads() {
        locked {
            readsReleased += 1
            cond.broadcast()
        }
    }

    func releaseActions() {
        locked {
            actionsReleased += 1
            cond.broadcast()
        }
    }

    func releaseClose() {
        locked {
            closesReleased += 1
            cond.broadcast()
        }
    }

    func releaseFollow() {
        locked {
            holdFollow = false
            cond.broadcast()
        }
    }

    // -----------------------------------------------------------------------------------------
    // Connections
    // -----------------------------------------------------------------------------------------

    func connect() throws(RavineError) -> any RavineClientProtocol {
        cond.lock()
        defer { cond.unlock() }
        guard up else { throw .failed(.engineUnreachable, message: "engine_unreachable") }
        let client = FakeClient(engine: self, session: id(), history: state.history)
        connects += 1
        clients.append(client)
        input([(.sessionRegistered, ["session": client.session])])
        // Opening fills the follower with the whole state.
        client.cursorHistory = state.history
        client.cursorSeq = state.seq
        return client
    }

    var openClients: Int { locked { clients.filter { !$0.closed }.count } }

    /// Closes `client` once. A close while another of the same client runs waits for it, as
    /// `RavineClientHandle.close()` does.
    func close(_ client: FakeClient) {
        locked {
            if client.closing {
                closesQueued += 1
                cond.broadcast()
                while client.closing { cond.wait() }
                closesQueued -= 1
                return
            }
            if client.closed {
                // Closed already, by a close or by eviction: nothing to wait for.
                clients.removeAll { $0 === client }
                return
            }
            client.closing = true
            defer { client.closing = false }
            if holdNextClose {
                holdNextClose = false
                let ticket = closesReleased
                closesWaiting += 1
                cond.broadcast()
                let deadline = Date().addingTimeInterval(30)
                while closesReleased == ticket, cond.wait(until: deadline) {}
                closesWaiting -= 1
            }
            client.closed = true
            clients.removeAll { $0 === client }
            cond.broadcast()
        }
    }

    private func check(_ client: FakeClient) throws(RavineError) {
        if client.closed { throw .failed(.handleClosed, message: "handle_closed") }
        if client.evicted {
            client.closed = true
            throw .failed(.sessionEvicted, message: "session_evicted")
        }
        guard up else { throw .failed(.engineUnreachable, message: "engine_unreachable") }
    }

    /// A call or read of `client`, other than `follow` and `snapshot`, is carried out only in
    /// the history the client was opened in. Once the engine has another, the client latches:
    /// this and every later one fails with `history_changed`. Called with `cond` held.
    private func checkPinned(_ client: FakeClient) throws(RavineError) {
        try check(client)
        if unpinned {
            client.sessionHistory = state.history
            return
        }
        if client.historyChanged || client.sessionHistory != state.history {
            client.historyChanged = true
            throw .failed(.historyChanged, message: "history_changed")
        }
    }

    /// A call already sent finds, once it waited, that the engine was rebuilt under it: its
    /// answer is lost with the old engine, and the client latches. Called with `cond` held.
    private func lostToRebuild(_ client: FakeClient) -> Bool {
        guard client.sessionHistory != state.history else { return false }
        if unpinned {
            client.sessionHistory = state.history
        } else {
            client.historyChanged = true
        }
        return true
    }

    /// The follower's view: never ahead of what `follow` reached.
    func snapshot(_ client: FakeClient) throws(RavineError) -> RavineProjection {
        cond.lock()
        defer { cond.unlock() }
        try check(client)
        guard let view = states["\(client.cursorHistory):\(client.cursorSeq)"] else {
            throw .failed(.protocolViolation, message: "no view")
        }
        return projection(for: view)
    }

    func follow(_ client: FakeClient, timeoutMs: Int32) throws(RavineError) -> FollowResult {
        cond.lock()
        defer { cond.unlock() }
        let deadline = Date().addingTimeInterval(Double(max(timeoutMs, 0)) / 1000)
        while true {
            try check(client)
            if let failure = failNextFollow {
                failNextFollow = nil
                throw failure
            }
            if holdFollow {
                if !cond.wait(until: deadline) {
                    return .none(at: FollowPosition(history: Wire.historyId(client.cursorHistory), seq: client.cursorSeq))
                }
                continue
            }
            let oldest = ring.first?.seq ?? (state.seq + 1)
            if resyncNext || client.cursorHistory != state.history || (client.cursorSeq + 1 < oldest && client.cursorSeq < state.seq) {
                resyncNext = false
                client.cursorHistory = state.history
                client.cursorSeq = state.seq
                return .resync(at: FollowPosition(history: Wire.historyId(state.history), seq: state.seq))
            }
            if state.seq > client.cursorSeq {
                var events: [EventRecord] = []
                var inputs = 0
                for record in ring where record.seq > client.cursorSeq {
                    events.append(record)
                    if record.endsInput {
                        inputs += 1
                        if inputs >= inputsPerFollow { break }
                    }
                }
                let last = events.last?.seq ?? state.seq
                client.cursorSeq = last
                cond.broadcast()
                let at = FollowPosition(history: Wire.historyId(state.history), seq: last)
                guard let batch = EventBatch(events) else { return .none(at: at) }
                return .events(at: at, batch)
            }
            if !cond.wait(until: deadline) {
                return .none(at: FollowPosition(history: Wire.historyId(client.cursorHistory), seq: client.cursorSeq))
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Calls
    // -----------------------------------------------------------------------------------------

    private func refuse(_ client: FakeClient?, _ code: RavineErrorCode) -> RavineError {
        callNumber += 1
        if let client {
            input([(.callRefused, ["session": client.session, "number": callNumber, "code": code.engineName ?? ""])])
        }
        return .failed(code, message: code.engineName ?? "")
    }

    /// Carries out a mutating call for `client` (nil: another client, such as `ravine`).
    func mutate(
        _ client: FakeClient?, _ body: (FakeEngine) throws(RavineError) -> RavineAcceptedResult
    ) throws(RavineError) -> RavineAcceptedResult {
        cond.lock()
        defer { cond.unlock() }
        if let client {
            clientCalls += 1
            callOrder.append("action")
            cond.broadcast()
            // Never carried out in a history the client was not opened in.
            try checkPinned(client)
        } else if !up {
            throw .failed(.engineUnreachable, message: "")
        }
        let lost = client != nil && armOutcomeUnknown
        if client != nil { armOutcomeUnknown = false }
        let race = client != nil && armFollowBeatsAccepted
        if client != nil { armFollowBeatsAccepted = false }
        let accepted: RavineAcceptedResult
        do {
            accepted = try body(self)
        } catch {
            throw refuse(client, error.code ?? .invalidInput)
        }
        callNumber += 1
        if let client { carriedOut.append((client.openedHistory, state.history)) }
        if let op = accepted.op, autoFinish || race {
            finishLocked(op, outcome: autoOutcome)
        }
        if race, let client, accepted.op != nil {
            // Answer only once the store shows the operation's end, which `follow` delivered.
            let end = state.seq
            let history = state.history
            let deadline = Date().addingTimeInterval(30)
            while shownSeq < end, state.history == history, !client.closed, cond.wait(until: deadline) {}
            // Closed before its answer came, as `ravine_client_close` cancels a call already sent.
            if client.closed { throw .failed(.outcomeUnknown, message: "outcome_unknown") }
            if lostToRebuild(client) { throw .failed(.outcomeUnknown, message: "outcome_unknown") }
        }
        if let client, holdActions {
            let ticket = actionsReleased
            actionsWaiting += 1
            cond.broadcast()
            let deadline = Date().addingTimeInterval(30)
            while holdActions, actionsReleased == ticket, lateAnswers || !client.closed, cond.wait(until: deadline) {}
            actionsWaiting -= 1
            // Closed before its answer came, as `ravine_client_close` cancels a call already sent.
            if client.closed && !lateAnswers { throw .failed(.outcomeUnknown, message: "outcome_unknown") }
            // The engine was rebuilt while the call waited for its answer.
            if lostToRebuild(client) { throw .failed(.outcomeUnknown, message: "outcome_unknown") }
            // Armed while the call waited.
            if armOutcomeUnknown {
                armOutcomeUnknown = false
                throw .failed(.outcomeUnknown, message: "outcome_unknown")
            }
        }
        if lost { throw .failed(.outcomeUnknown, message: "outcome_unknown") }
        return accepted
    }

    /// Ends operation `op`, as its driver would.
    func finish(_ op: UInt64, outcome: OperationOutcome = .done) {
        locked { finishLocked(op, outcome: outcome) }
    }

    func finishAll(outcome: OperationOutcome = .done) {
        locked {
            for op in running.keys.sorted() { finishLocked(op, outcome: outcome) }
        }
    }

    /// Leaves `files_imported` out of what operations end with, as a follow resync that skipped it.
    var dropsImportEnds = false

    var runningOps: [UInt64] { locked { running.keys.sorted() } }

    private func finishLocked(_ op: UInt64, outcome: OperationOutcome) {
        guard let r = running.removeValue(forKey: op) else { return }
        var events = r.finish(self, outcome)
        if dropsImportEnds { events.removeAll { $0.0 == .filesImported } }
        if let spec = r.copyIn, let c = r.computer, case .failed = outcome {
            events.append(filesImported(c, op, spec, outcome, walked: false))
        }
        state.operations.removeAll { $0.id == op }
        if let c = r.computer, let i = state.computers.firstIndex(where: { $0.id == c }), state.computers[i].op == op {
            state.computers[i].op = nil
        }
        events.append((.operationFinished, ["op": op, "outcome": Self.outcomeJSON(outcome), "computer": Wire.null(r.computer)]))
        input(events)
        // A pre-granted forward whose pre-grant was revoked while it opened closes once open.
        if r.kind == .openPort, let c = r.computer { closeUnwantedPorts(c) }
        if let next = followUps.removeValue(forKey: op) { next(self, outcome) }
    }

    /// Starts `next` as the follow-up of `op`, and ends it at once when operations do.
    private func then(_ op: UInt64, _ next: @escaping (FakeEngine) -> UInt64?) {
        followUps[op] = { e, outcome in
            guard case .done = outcome, let started = next(e) else { return }
            if e.autoFinish { e.finishLocked(started, outcome: e.autoOutcome) }
        }
    }

    static func outcomeJSON(_ outcome: OperationOutcome) -> [String: Any] {
        switch outcome {
        case .done: ["kind": "done"]
        case .failed(let code): ["kind": "failed", "data": code.engineName ?? ""]
        }
    }

    static func specJSON(_ spec: ImportSpec) -> [String: Any] {
        [
            "source": spec.source, "dest": spec.dest, "include_ignored": spec.includeIgnored,
            "include_env": spec.includeEnv, "https_remotes": spec.httpsRemotes,
        ]
    }

    static func summaryJSON(_ s: ImportSummary?) -> Any {
        guard let s else { return NSNull() }
        return [
            "files": s.files, "dirs": s.dirs, "links": s.links, "bytes": s.bytes,
            "skipped_ignored": s.skippedIgnored, "skipped_env": s.skippedEnv,
            "skipped_links_outside": s.skippedLinksOutside, "skipped_special": s.skippedSpecial,
            "skipped_unreadable": s.skippedUnreadable, "repositories": s.repositories, "ssh_remotes": s.sshRemotes,
            "remotes_rewritten": s.remotesRewritten, "credentials_removed": s.credentialsRemoved,
            "attempts": s.attempts,
        ] as [String: Any]
    }

    /// The `files_imported` event of an import, or of a copy-in that ended before its import.
    func filesImported(_ c: UInt64, _ op: UInt64, _ spec: ImportSpec, _ outcome: OperationOutcome, walked: Bool) -> (RavineEventKind, [String: Any]) {
        (.filesImported, [
            "computer": c, "op": op, "spec": Self.specJSON(spec), "outcome": Self.outcomeJSON(outcome),
            "summary": walked ? Self.summaryJSON(importSummary) : NSNull(),
        ])
    }

    /// Copies `spec` into running computer `c`: an operation that holds it until it ends.
    func importFiles(_ c: UInt64, _ spec: ImportSpec) throws(RavineError) -> RavineAcceptedResult {
        let row = try idle(c)
        guard row.state == .running else { throw .failed(.invalidState, message: "") }
        if ImportSpec.destProblem(spec.dest) != nil || !spec.source.hasPrefix("/") {
            throw .failed(.invalidInput, message: "")
        }
        let op = startImport(c, spec)
        return RavineAcceptedResult(op: op, computer: c)
    }

    private func startImport(_ c: UInt64, _ spec: ImportSpec) -> UInt64 {
        var op: UInt64 = 0
        op = start(.importFiles, computer: c, holds: true) { e, outcome in
            let walked: Bool = switch outcome {
            case .failed(.sourceUnreadable), .failed(.importTooLarge), .failed(.nothingToImport): false
            default: true
            }
            return [e.filesImported(c, op, spec, outcome, walked: walked)]
        }
        return op
    }

    /// Sets a computer up, then starts it and imports `copyIn`, each operation the follow-up of
    /// the one before. A setup or a start that fails ends the copy-in with its own event.
    func setup(name: String, mode: NetworkMode, copyIn: ImportSpec) throws(RavineError) -> RavineAcceptedResult {
        if ImportSpec.destProblem(copyIn.dest) != nil || !copyIn.source.hasPrefix("/") {
            throw .failed(.invalidInput, message: "")
        }
        let accepted = try setup(name: name, mode: mode)
        guard let setupOp = accepted.op, let c = accepted.computer else { return accepted }
        running[setupOp]?.copyIn = copyIn
        then(setupOp) { e in
            guard let started = try? e.lifecycle(c, .start), let startOp = started.op else { return nil }
            e.running[startOp]?.copyIn = copyIn
            e.then(startOp) { e in e.startImport(c, copyIn) }
            return startOp
        }
        return accepted
    }

    /// Starts an operation: its row, and the computer it holds.
    func start(
        _ kind: OperationKind, computer: UInt64?, holds: Bool, host: String? = nil,
        first: [(RavineEventKind, [String: Any])] = [], after: [(RavineEventKind, [String: Any])] = [],
        widening: Bool = false, line: UInt32? = nil,
        finish: @escaping (FakeEngine, OperationOutcome) -> [(RavineEventKind, [String: Any])]
    ) -> UInt64 {
        let op = id()
        startedKinds.append(kind)
        state.operations.append(.init(id: op, computer: computer, kind: kind))
        if holds, let computer, let i = index(computer) { state.computers[i].op = op }
        running[op] = Running(kind: kind, computer: computer, host: host, widening: widening, line: line, finish: finish)
        let started: (RavineEventKind, [String: Any]) = (.operationStarted, [
            "op": op, "computer": Wire.null(computer), "kind": kind.rawValue, "holds_computer": holds,
        ])
        input(first + [started] + after)
        return op
    }

    func index(_ computer: UInt64) -> Int? {
        state.computers.firstIndex { $0.id == computer }
    }

    private func computer(_ c: UInt64) throws(RavineError) -> FakeState.Computer {
        guard let i = index(c) else { throw .failed(.unknownComputer, message: "") }
        return state.computers[i]
    }

    private func idle(_ c: UInt64) throws(RavineError) -> FakeState.Computer {
        let row = try computer(c)
        if row.op != nil { throw .failed(.operationUnderWay, message: "") }
        return row
    }

    private func setState(_ c: UInt64, _ s: ComputerState) -> (RavineEventKind, [String: Any]) {
        var cause: PauseCause?
        if let i = index(c) {
            state.computers[i].state = s
            // As the core: kept while an operation may put the pause back, and gone otherwise.
            if ![.paused, .resuming, .stopping, .restoring].contains(s) { state.computers[i].pauseCause = nil }
            cause = state.computers[i].pauseCause
        }
        return (.computerState, ["computer": c, "state": s.rawValue, "pause_cause": cause.map { $0.rawValue as Any } ?? NSNull()])
    }

    /// Another client resumed `c`, whether or not this app is connected, and its helper paused it
    /// again before any client was told of either.
    func resumedByAnother(_ c: UInt64, thenPaused cause: PauseCause) {
        locked {
            guard let i = index(c), state.computers[i].state == .paused, state.computers[i].op == nil else { return }
            input([setState(c, .running)])
            state.computers[i].pauseCause = cause
            input([setState(c, .paused)])
        }
    }

    /// The helper of computer `c` paused it for the disk under it, and nobody asked for that. As the
    /// core, it takes it only of a computer that runs with no operation on it.
    func pauseForDisk(_ c: UInt64, _ cause: PauseCause) {
        locked {
            guard let i = index(c), state.computers[i].state == .running, state.computers[i].op == nil else { return }
            state.computers[i].pauseCause = cause
            input([setState(c, .paused)])
        }
    }

    /// The helper of computer `c` is gone and nobody asked for that: as the core, the computer is stopped
    /// at once, by no operation. With `gap`, the recorder first says in its record that lines are missing,
    /// as it does when a helper's link closes.
    func exit(_ c: UInt64, gap: Bool = false) {
        locked {
            guard let i = index(c), [.running, .paused, .notObserved].contains(state.computers[i].state) else { return }
            if gap {
                // Its line takes the number of an event that no computer's record holds.
                input([(.sessionRegistered, ["session": id()])])
                extraRecordLines[c, default: []].append(Wire.recordLine(
                    seq: state.seq, history: state.history, eventSeq: 0, computer: c,
                    timeNs: 1_764_000_000_000_000_000 + Int64(state.seq) * 1_000_000, kind: "gap",
                    fields: ["cause": "source_died"], outside: "recorder"))
            }
            input([setState(c, .stopped)])
        }
    }

    private func tick() -> Int64 {
        clock += 1_000_000_000
        return clock
    }

    private func takeCheckpoint(_ c: UInt64) -> (RavineEventKind, [String: Any])? {
        guard let i = index(c) else { return nil }
        let cp = (generation << 32) | id()
        let parent = state.computers[i].lastCheckpoint ?? state.computers[i].parentCheckpoint
        state.computers[i].lastCheckpoint = cp
        checkpoints[c, default: []].append(Checkpoint(id: cp, parent: parent, createdAtNs: tick()))
        return (.computerCheckpoint, ["computer": c, "checkpoint": cp, "parent": Wire.null(parent), "taken": true, "label": NSNull()])
    }

    // The calls. Each changes the state, then hands out the events of that change.

    func setup(name: String, mode: NetworkMode) throws(RavineError) -> RavineAcceptedResult {
        guard !name.isEmpty else { throw .failed(.invalidInput, message: "") }
        let c = id()
        state.computers.append(.init(id: c, name: name, state: .settingUp, networkMode: mode))
        let added: (RavineEventKind, [String: Any]) = (.computerAdded, [
            "computer": c, "name": name, "state": "setting_up", "network_mode": mode.rawValue,
            "parent_computer": NSNull(), "parent_checkpoint": NSNull(), "op": NSNull(),
        ])
        let op = start(.setup, computer: c, holds: true, first: [added]) { e, outcome in
            if case .failed = outcome {
                return e.dropRows(c)
            }
            return [e.setState(c, .stopped)]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// Removes a computer and the rows that belong to it, as a drop does.
    func dropRows(_ c: UInt64) -> [(RavineEventKind, [String: Any])] {
        state.computers.removeAll { $0.id == c }
        state.attachments.removeAll { $0.computer == c }
        state.links.removeAll { $0.computer == c }
        state.ports.removeAll { $0.computer == c }
        state.listeners.removeAll { $0.computer == c }
        state.portGrants.removeAll { $0.computer == c }
        return [(.computerDropped, ["computer": c])]
    }

    func lifecycle(_ c: UInt64, _ kind: OperationKind) throws(RavineError) -> RavineAcceptedResult {
        let row = try idle(c)
        let (allowed, during, to): ([ComputerState], ComputerState, ComputerState) = switch kind {
        case .start: ([.stopped], .starting, .running)
        case .stop: ([.running, .paused, .notObserved], .stopping, .stopped)
        case .pause: ([.running], .pausing, .paused)
        case .resume: ([.paused], .resuming, .running)
        default: ([.stopped], .dropping, .stopped)
        }
        guard allowed.contains(row.state) else { throw .failed(.invalidState, message: "") }
        let before = row.state
        if kind == .drop {
            let op = start(.drop, computer: c, holds: true, after: [setState(c, .dropping)]) { e, outcome in
                if case .failed = outcome { return [e.setState(c, before)] }
                return e.dropRows(c)
            }
            return RavineAcceptedResult(op: op, computer: c)
        }
        let op = start(kind, computer: c, holds: true, after: [setState(c, during)]) { e, outcome in
            if case .failed = outcome { return [e.setState(c, before)] }
            return [e.setState(c, to)]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// As the core: while one change that widens a computer's policy is under way, another is
    /// refused. A narrowing never waits for one.
    private func wideningUnderWay(_ c: UInt64) -> Bool {
        running.values.contains { $0.widening && $0.computer == c }
    }

    /// Whether `host` is being read or unread on `c` (`pendingReadHost` in the core).
    private func readingUnderWay(_ c: UInt64, _ host: String) -> Bool {
        running.values.contains { ($0.kind == .readHost || $0.kind == .unreadHost) && $0.computer == c && $0.host == host }
    }

    /// Whether going from mode `from` to `to` reaches less.
    private static func narrows(_ from: NetworkMode, _ to: NetworkMode) -> Bool {
        switch (from, to) {
        case (.open, .limited), (.open, .closed), (.limited, .closed): true
        default: false
        }
    }

    /// As the core: a narrower mode is in the row at the call, before the helper confirms it; a wider one once
    /// it does.
    func setMode(_ c: UInt64, _ mode: NetworkMode) throws(RavineError) -> RavineAcceptedResult {
        let row = try idle(c)
        if row.networkMode == mode { return RavineAcceptedResult() }
        let widening = !Self.narrows(row.networkMode, mode)
        if widening && wideningUnderWay(c) { throw .failed(.operationUnderWay, message: "") }
        if !widening, let i = index(c) {
            state.computers[i].networkMode = mode
            let op = start(.setMode, computer: c, holds: false, first: [(.networkMode, ["computer": c, "mode": mode.rawValue])]) { _, _ in [] }
            return RavineAcceptedResult(op: op, computer: c)
        }
        let op = start(.setMode, computer: c, holds: false, widening: true) { e, outcome in
            guard outcome == .done, let i = e.index(c) else { return [] }
            e.state.computers[i].networkMode = mode
            return [(.networkMode, ["computer": c, "mode": mode.rawValue])]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    func allowHost(_ c: UInt64, _ host: String) throws(RavineError) -> RavineAcceptedResult {
        let row = try computer(c)
        guard host.contains(".") else { throw .failed(.invalidHost, message: "") }
        if row.hosts.contains(host) { return RavineAcceptedResult() }
        if wideningUnderWay(c) { throw .failed(.operationUnderWay, message: "") }
        let op = start(.allowHost, computer: c, holds: false, widening: true) { e, outcome in
            guard outcome == .done, let i = e.index(c), !e.state.computers[i].hosts.contains(host) else { return [] }
            e.state.computers[i].hosts.append(host)
            return [(.hostAllowed, ["computer": c, "host": host])]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// As the core: a grant widens what the computer may reach, so it is in the row once the helper
    /// confirms, with the id of the policy that made it; a port below 1024, a port granted already
    /// and a ninth grant are refused.
    func grantService(_ c: UInt64, _ port: UInt16, _ name: String) throws(RavineError) -> RavineAcceptedResult {
        let row = try computer(c)
        guard port >= 1024 else { throw .failed(.invalidPort, message: "") }
        guard !row.services.contains(where: { $0.port == port }) else { throw .failed(.serviceGranted, message: "") }
        guard row.services.count < 8 else { throw .failed(.tableFull, message: "") }
        if wideningUnderWay(c) { throw .failed(.operationUnderWay, message: "") }
        let op = start(.grantService, computer: c, holds: false, widening: true) { e, outcome in
            guard outcome == .done, let i = e.index(c), !e.state.computers[i].services.contains(where: { $0.port == port }) else { return [] }
            e.policyEpoch += 1
            let grant = FakeState.Service(port: port, name: name, grant: e.policyEpoch)
            e.state.computers[i].services.append(grant)
            return [(.serviceGranted, ["computer": c, "grant": ["port": port, "name": name, "grant": grant.grant] as [String: Any]])]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// As the core: a narrowing, in the row from the call on; the operation ends once the helper
    /// has cut every call under the grant.
    func revokeService(_ c: UInt64, _ port: UInt16) throws(RavineError) -> RavineAcceptedResult {
        let row = try computer(c)
        guard row.services.contains(where: { $0.port == port }) else { throw .failed(.unknownService, message: "") }
        if let i = index(c) { state.computers[i].services.removeAll { $0.port == port } }
        let op = start(.revokeService, computer: c, holds: false, first: [(.serviceRevoked, ["computer": c, "port": port])]) { _, _ in [] }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// A rule of the computer: an allow widens, so it is in force once the helper confirms.
    func addRule(_ c: UInt64, _ rule: RavineClient.Rule) throws(RavineError) -> RavineAcceptedResult {
        _ = try computer(c)
        if state.rules.contains(where: { $0.computer == c && $0.id == rule.id }) { throw .failed(.ruleIdTaken, message: "") }
        let row = FakeState.Rule(
            computer: c, id: rule.id, action: rule.action, host: rule.host, tool: rule.tool, service: rule.service,
            method: rule.method, path: rule.path, field: rule.field)
        let widening = rule.action == .allow
        if widening && wideningUnderWay(c) { throw .failed(.operationUnderWay, message: "") }
        let op = start(.changeRules, computer: c, holds: false, widening: widening) { e, outcome in
            guard outcome == .done else { return [] }
            e.state.rules.append(row)
            return [(.ruleAdded, Wire.rule(row))]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    func removeRule(_ c: UInt64, _ id: String) throws(RavineError) -> RavineAcceptedResult {
        _ = try computer(c)
        guard state.rules.contains(where: { $0.computer == c && $0.id == id }) else { throw .failed(.invalidInput, message: "") }
        state.rules.removeAll { $0.computer == c && $0.id == id }
        let op = start(.changeRules, computer: c, holds: false, first: [(.ruleRemoved, ["computer": c, "id": id])]) { _, _ in [] }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// Like `unreadHost`: off the list at the call.
    func revokeHost(_ c: UInt64, _ host: String) throws(RavineError) -> RavineAcceptedResult {
        let row = try computer(c)
        guard let at = row.hosts.firstIndex(of: host), let i = index(c) else { return RavineAcceptedResult() }
        state.computers[i].hosts.remove(at: at)
        let op = start(.revokeHost, computer: c, holds: false, first: [(.hostRevoked, ["computer": c, "host": host])]) { _, _ in [] }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// Like `allowHost`: in force once the helper confirms, which is when the operation ends.
    func readHost(_ c: UInt64, _ host: String) throws(RavineError) -> RavineAcceptedResult {
        let row = try computer(c)
        guard host.contains(".") else { throw .failed(.invalidHost, message: "") }
        if readingUnderWay(c, host) { throw .failed(.operationUnderWay, message: "") }
        if row.readHosts.contains(host) { return RavineAcceptedResult() }
        if wideningUnderWay(c) { throw .failed(.operationUnderWay, message: "") }
        let op = start(.readHost, computer: c, holds: false, host: host, widening: true) { e, outcome in
            guard outcome == .done, let i = e.index(c), !e.state.computers[i].readHosts.contains(host) else { return [] }
            e.state.computers[i].readHosts.append(host)
            return [(.hostRead, ["computer": c, "host": host])]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// As the core: a narrowing, wanted from the call on. The host leaves the read list and
    /// `host_unread` is written when it is called; the operation's end changes nothing more.
    func unreadHost(_ c: UInt64, _ host: String) throws(RavineError) -> RavineAcceptedResult {
        let row = try computer(c)
        if readingUnderWay(c, host) { throw .failed(.operationUnderWay, message: "") }
        guard let at = row.readHosts.firstIndex(of: host), let i = index(c) else { return RavineAcceptedResult() }
        state.computers[i].readHosts.remove(at: at)
        let op = start(.unreadHost, computer: c, holds: false, host: host, first: [(.hostUnread, ["computer": c, "host": host])]) { _, _ in [] }
        return RavineAcceptedResult(op: op, computer: c)
    }

    func addSecret(_ name: String, _ hosts: [String], _ value: SecretBytes) throws(RavineError) -> RavineAcceptedResult {
        defer { value.wipe() }
        secretValuesReceived.append(value.isWiped ? nil : value.withUnsafeBytes { String(decoding: $0, as: UTF8.self) })
        guard !hosts.isEmpty else { throw .failed(.emptyHosts, message: "") }
        guard !state.secrets.contains(where: { $0.name == name }) else { throw .failed(.duplicateSecretName, message: "") }
        let s = id()
        state.secrets.append(.init(id: s, name: name, hosts: hosts))
        input([(.secretAdded, ["secret": s, "name": name])] + hosts.map { (.secretHost, ["secret": s, "host": $0]) })
        let details = Wire.decode(SecretAcceptedDetails.self, [
            "v": 1, "op": NSNull(), "computer": NSNull(), "secret": s, "name": name, "allowed_hosts": hosts,
            "placeholder": String(format: "ravine-secret-%016llx", s),
        ] as [String: Any])
        return RavineAcceptedResult(secret: s, secretDetails: details)
    }

    func attach(_ s: UInt64, _ c: UInt64, _ env: String) throws(RavineError) -> RavineAcceptedResult {
        _ = try idle(c)
        guard state.secrets.contains(where: { $0.id == s }) else { throw .failed(.unknownSecret, message: "") }
        // As the core: a variable it does not take, a secret already attached here, or a
        // variable another secret is read under here, is `invalid_input`.
        guard TextKind.envVar.takes(env) else { throw .failed(.invalidInput, message: "") }
        if running.values.contains(where: { $0.kind == .attachSecret || $0.kind == .detachSecret || $0.kind == .deleteSecret }) {
            throw .failed(.operationUnderWay, message: "")
        }
        if state.attachments.contains(where: { $0.computer == c && ($0.secret == s || $0.envVar == env) }) {
            throw .failed(.invalidInput, message: "")
        }
        // As the core: attaches under way count against the table, so their end always has room.
        if attachRefusal(
            held: state.attachments.filter { $0.computer == c }.count,
            attachments: state.attachments.count + running.values.filter { $0.kind == .attachSecret }.count,
            operations: running.count) != nil
        {
            throw .failed(.tableFull, message: "")
        }
        let op = start(.attachSecret, computer: c, holds: false) { e, outcome in
            guard outcome == .done, e.index(c) != nil, e.state.secrets.contains(where: { $0.id == s }) else { return [] }
            let row = Wire.decode(AttachmentRow.self, ["secret": s, "computer": c, "env_var": env] as [String: Any])
            e.state.attachments.append(row)
            return [(.secretAttached, ["secret": s, "computer": c, "env_var": env])]
        }
        // As the engine's `secrets.attach`: the placeholder, without the secret's name.
        let details = Wire.decode(SecretAcceptedDetails.self, [
            "v": 1, "op": op, "computer": c, "secret": s, "name": NSNull(), "allowed_hosts": NSNull(),
            "placeholder": String(format: "ravine-secret-%016llx", s),
        ] as [String: Any])
        return RavineAcceptedResult(op: op, computer: c, secret: s, secretDetails: details)
    }

    /// As the core: the secret is off the computer's list at the call.
    func detach(_ s: UInt64, _ c: UInt64) throws(RavineError) -> RavineAcceptedResult {
        guard let at = state.attachments.firstIndex(where: { $0.secret == s && $0.computer == c }) else {
            throw .failed(.unknownSecret, message: "")
        }
        if running.values.contains(where: { $0.kind == .attachSecret || $0.kind == .detachSecret || $0.kind == .deleteSecret }) {
            throw .failed(.operationUnderWay, message: "")
        }
        state.attachments.remove(at: at)
        let op = start(.detachSecret, computer: c, holds: false, first: [(.secretDetached, ["secret": s, "computer": c])]) { _, _ in [] }
        return RavineAcceptedResult(op: op, computer: c, secret: s)
    }

    /// As the core: from the call on the secret is attached nowhere; it goes once every helper wiped it.
    func deleteSecret(_ s: UInt64) throws(RavineError) -> RavineAcceptedResult {
        guard state.secrets.contains(where: { $0.id == s }) else { throw .failed(.unknownSecret, message: "") }
        if running.values.contains(where: { $0.kind == .attachSecret || $0.kind == .detachSecret || $0.kind == .deleteSecret }) {
            throw .failed(.operationUnderWay, message: "")
        }
        let detached: [(RavineEventKind, [String: Any])] = state.attachments.filter { $0.secret == s }
            .map { (.secretDetached, ["secret": s, "computer": $0.computer]) }
        state.attachments.removeAll { $0.secret == s }
        let op = start(.deleteSecret, computer: nil, holds: false, first: detached) { e, outcome in
            guard outcome == .done, e.state.secrets.contains(where: { $0.id == s }) else { return [] }
            e.state.secrets.removeAll { $0.id == s }
            return [(.secretDeleted, ["secret": s])]
        }
        return RavineAcceptedResult(op: op, secret: s)
    }

    func createCheckpoint(_ c: UInt64) throws(RavineError) -> RavineAcceptedResult {
        _ = try idle(c)
        let op = start(.createCheckpoint, computer: c, holds: true) { e, outcome in
            guard outcome == .done, let event = e.takeCheckpoint(c) else { return [] }
            return [event]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    func restore(_ c: UInt64, _ cp: UInt64) throws(RavineError) -> RavineAcceptedResult {
        let row = try idle(c)
        guard row.state == .stopped else { throw .failed(.computerRunning, message: "") }
        guard checkpoints[c]?.contains(where: { $0.id == cp }) ?? false else { throw .failed(.unknownCheckpoint, message: "") }
        let op = start(.restoreCheckpoint, computer: c, holds: true, after: [setState(c, .restoring)]) { e, outcome in
            guard outcome == .done, let i = e.index(c) else { return [e.setState(c, .stopped)] }
            var events: [(RavineEventKind, [String: Any])] = []
            if let saved = e.takeCheckpoint(c) { events.append(saved) }
            let parent = e.state.computers[i].lastCheckpoint
            e.state.computers[i].lastCheckpoint = cp
            events.append((.computerCheckpoint, ["computer": c, "checkpoint": cp, "parent": Wire.null(parent), "taken": false, "label": NSNull()]))
            events.append(e.setState(c, .stopped))
            return events
        }
        return RavineAcceptedResult(op: op, computer: c, checkpoint: cp)
    }

    func fork(_ c: UInt64, _ cp: UInt64, _ name: String) throws(RavineError) -> RavineAcceptedResult {
        let source = try computer(c)
        // Its own, or the one it was forked at, which only the computer above it lists.
        guard source.parentCheckpoint == cp || checkpoints[c]?.contains(where: { $0.id == cp }) ?? false
        else { throw .failed(.unknownCheckpoint, message: "") }
        let f = id()
        // Closed when its source is, and limited otherwise: a fork is never open.
        let mode: NetworkMode = source.networkMode == .closed ? .closed : .limited
        state.computers.append(.init(
            id: f, name: name, state: .settingUp, networkMode: mode, parentComputer: c, parentCheckpoint: cp))
        let added: (RavineEventKind, [String: Any]) = (.computerAdded, [
            "computer": f, "name": name, "state": "setting_up", "network_mode": mode.rawValue,
            "parent_computer": c, "parent_checkpoint": cp, "op": NSNull(),
        ])
        let op = start(.fork, computer: f, holds: true, first: [added]) { e, outcome in
            if case .failed = outcome { return e.dropRows(f) }
            return [e.setState(f, .stopped)]
        }
        return RavineAcceptedResult(op: op, computer: f, checkpoint: cp)
    }

    /// A forward of `guest`, or with kind `preview` and guest port 0 the computer's preview proxy:
    /// one forward per guest port and one preview per computer, as the engine holds them.
    func openPort(
        _ c: UInt64, _ guest: UInt16, _ kind: PortKind, by grantedBy: PortGrantedBy = .you
    ) throws(RavineError) -> RavineAcceptedResult {
        _ = try computer(c)
        switch kind {
        case .preview: guard guest == 0 else { throw .failed(.invalidInput, message: "") }
        case .forward, .oneshotCallback: guard guest != 0 else { throw .failed(.invalidInput, message: "") }
        }
        guard !state.ports.contains(where: { $0.computer == c && $0.guestPort == guest && ($0.kind == .preview) == (kind == .preview) }) else {
            throw .failed(.portBusy, message: "")
        }
        let p = id()
        let host = (kind == .preview ? previewHostPort : nil) ?? UInt16(40_000 + p % 1000)
        if kind == .preview { previewKeys[p] = previewsAsk ?? .key(Self.previewKey(p)) }
        state.ports.append(.init(id: p, computer: c, guestPort: guest, hostPort: host, kind: kind, state: .opening, grantedBy: grantedBy))
        let opening: (RavineEventKind, [String: Any]) = (.portOpening, [
            "id": p, "computer": c, "guest_port": guest, "host_port": host, "kind": kind.rawValue, "state": "opening",
            "granted_by": grantedBy.rawValue,
        ])
        let op = start(.openPort, computer: c, holds: false, after: [opening]) { e, outcome in
            guard let i = e.state.ports.firstIndex(where: { $0.id == p }) else { return [] }
            if case .failed = outcome {
                e.state.ports.remove(at: i)
                return [(.portClosed, ["port": p, "computer": c])]
            }
            e.state.ports[i].state = .open
            return [(.portState, ["port": p, "state": "open", "computer": c])]
        }
        return RavineAcceptedResult(op: op, computer: c, port: p, hostPort: host)
    }

    /// Pre-grants ports `first` through `last` of `c`; a listener there not passed over opens.
    func grantPorts(_ c: UInt64, _ first: UInt16, _ last: UInt16) throws(RavineError) -> RavineAcceptedResult {
        _ = try computer(c)
        guard TextKind.portRange.takes("\(first)-\(last)") else { throw .failed(.invalidInput, message: "") }
        guard !state.portGrants.contains(where: { $0.computer == c && $0.overlaps(first: first, last: last) }) else {
            throw .failed(.portGrantOverlaps, message: "")
        }
        state.portGrants.append(PortRange(computer: c, first: first, last: last))
        input([(.portGranted, ["computer": c, "first": first, "last": last])])
        try realiseGrants(c)
        return RavineAcceptedResult(computer: c)
    }

    /// Revokes the pre-grant of exactly `first` through `last`: each open port it opened that no
    /// other pre-grant covers closes, and one still opening closes once open, as the engine does.
    func revokePorts(_ c: UInt64, _ first: UInt16, _ last: UInt16) throws(RavineError) -> RavineAcceptedResult {
        guard TextKind.portRange.takes("\(first)-\(last)") else { throw .failed(.invalidInput, message: "") }
        guard let i = state.portGrants.firstIndex(of: PortRange(computer: c, first: first, last: last)) else {
            throw .failed(.unknownPortGrant, message: "")
        }
        state.portGrants.remove(at: i)
        input([(.portRevoked, ["computer": c, "first": first, "last": last])])
        closeUnwantedPorts(c)
        return RavineAcceptedResult(computer: c)
    }

    /// Closes each open port of `c` a pre-grant opened that no pre-grant covers any more.
    private func closeUnwantedPorts(_ c: UInt64) {
        let unwanted = state.ports.filter { p in
            p.computer == c && p.grantedBy == .preGrant && p.state == .open
                && !state.portGrants.contains { $0.computer == c && $0.contains(p.guestPort) }
        }
        for p in unwanted {
            guard let op = (try? closePort(p.id))?.op else { continue }
            if autoFinish { finishLocked(op, outcome: autoOutcome) }
        }
    }

    /// The computer reports what it listens on, whole: `(port, loopback only)`.
    func reportListeners(_ c: UInt64, _ rows: [(UInt16, Bool)]) throws(RavineError) {
        let passed = Set(state.listeners.filter { $0.computer == c && $0.passed }.map(\.port))
        state.listeners.removeAll { $0.computer == c }
        state.listeners += rows.map { ListenerRow(computer: c, port: $0.0, loopbackOnly: $0.1, passed: passed.contains($0.0)) }
        input([(.listenersChanged, [
            "computer": c,
            "rows": rows.map { ["port": $0.0, "loopback_only": $0.1, "passed": passed.contains($0.0)] as [String: Any] },
        ])])
        try realiseGrants(c)
    }

    /// Opens a forward for every listener of `c` a pre-grant covers that is not passed over and
    /// has none.
    private func realiseGrants(_ c: UInt64) throws(RavineError) {
        for l in state.listeners where l.computer == c && !l.passed
            && state.portGrants.contains(where: { $0.computer == c && $0.contains(l.port) })
            && !state.ports.contains(where: { $0.computer == c && $0.kind == .forward && $0.guestPort == l.port }) {
            _ = try openPort(c, l.port, .forward, by: .preGrant)
        }
    }

    /// The key of preview `p`: another for each opening.
    static func previewKey(_ p: UInt64) -> PreviewKeyText { PreviewKeyText(String(format: "%064llx", p))! }

    /// The engine started again: its driver holds no key of a preview opened before.
    func forgetPreviewKeys() { locked { previewKeys.removeAll() } }

    /// As the engine's `ports.preview_key`. Called with `cond` held.
    func previewKey(of p: UInt64) throws(RavineError) -> PreviewKey {
        guard let row = state.ports.first(where: { $0.id == p }), row.kind == .preview else {
            throw .failed(.unknownPort, message: "unknown_port")
        }
        guard row.state == .open else { throw .failed(.operationUnderWay, message: "operation_under_way") }
        return previewKeys[p] ?? .forgotten
    }

    func closePort(_ p: UInt64) throws(RavineError) -> RavineAcceptedResult {
        guard let i = state.ports.firstIndex(where: { $0.id == p }), state.ports[i].state == .open else {
            throw .failed(.unknownPort, message: "")
        }
        state.ports[i].state = .closing
        previewKeys[p] = nil
        let c = state.ports[i].computer
        let op = start(.closePort, computer: c, holds: false, after: [(.portState, ["port": p, "state": "closing", "computer": c])]) { e, _ in
            guard let j = e.state.ports.firstIndex(where: { $0.id == p }) else { return [] }
            e.state.ports.remove(at: j)
            return [(.portClosed, ["port": p, "computer": c])]
        }
        return RavineAcceptedResult(op: op, port: p)
    }

    // -----------------------------------------------------------------------------------------
    // Rules and asks
    // -----------------------------------------------------------------------------------------

    /// The next revision of computer `c`'s ask, as the core counts it: each line raised or
    /// changed takes the next. Called with `cond` held.
    private func nextAskRevision(_ i: Int) -> UInt64 {
        state.computers[i].askRevision += 1
        return state.computers[i].askRevision
    }

    /// Writes line `at` of the ask table as its event, with the next revision.
    private func askLineChanged(_ at: Int, computer i: Int) -> (RavineEventKind, [String: Any]) {
        state.askLines[at].revision = nextAskRevision(i)
        return (.askLine, Wire.askLine(state.askLines[at]))
    }

    /// The helper of computer `c` holds a request to `host` for an answer, as its `held` report:
    /// a copy of a request already held is counted on its line, a new one opens the next line.
    @discardableResult
    func holdRequest(
        _ c: UInt64, host: String, method: String = "GET", path: String = "/", port: UInt16 = 0, rule: String = "", tool: String = "",
        service: UInt16 = 0
    ) -> UInt32? {
        locked {
            guard let i = index(c) else { return nil }
            let fingerprint = String(repeating: String(format: "%02x", host.utf8.count + path.utf8.count), count: 32)
            if let at = state.askLines.firstIndex(where: {
                $0.computer == c && $0.fingerprint == fingerprint && ($0.status == .held || $0.status == .notAnswered)
            }) {
                state.askLines[at].copies += 1
                // As the core: a copy joining a held line keeps the ask's revision.
                if state.askLines[at].status == .held {
                    input([(.askLine, Wire.askLine(state.askLines[at]))])
                } else {
                    state.askLines[at].status = .held
                    input([askLineChanged(at, computer: i)])
                }
                return state.askLines[at].line
            }
            nextAskLine += 1
            state.askLines.append(.init(
                computer: c, fingerprint: fingerprint, line: nextAskLine, host: host, port: port, method: method, path: path,
                status: .held, answer: nil, copies: 1, revision: 0, rule: rule, tool: tool, service: service))
            input([askLineChanged(state.askLines.count - 1, computer: i)])
            return nextAskLine
        }
    }

    /// As the core: turning asking off narrows what the computer may do and is in force from the
    /// call on; turning it on widens it and is in force once the helper applies it.
    func setAskUnlisted(_ c: UInt64, _ on: Bool) throws(RavineError) -> RavineAcceptedResult {
        let row = try computer(c)
        if row.askUnlisted == on { return RavineAcceptedResult() }
        if on && wideningUnderWay(c) { throw .failed(.operationUnderWay, message: "") }
        var first: [(RavineEventKind, [String: Any])] = []
        if !on, let i = index(c) {
            state.computers[i].askUnlisted = false
            first.append((.askUnlisted, ["computer": c, "on": false]))
        }
        let op = start(.changeRules, computer: c, holds: false, first: first, widening: on) { e, outcome in
            guard on, outcome == .done, let i = e.index(c) else { return [] }
            e.state.computers[i].askUnlisted = true
            return [(.askUnlisted, ["computer": c, "on": true])]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// As the core: an answer is taken only on the ask as it is now (`expired` otherwise). Allow
    /// & add and Always deny first add rule `ask-<line>`. The line is answered at the call and
    /// closes once the helper carried the answer out; if that fails, it opens again.
    func answerAsk(_ c: UInt64, _ fingerprint: String, _ line: UInt32, _ action: AskAction, _ revision: UInt64) throws(RavineError) -> RavineAcceptedResult {
        let row = try computer(c)
        guard let i = index(c), let at = state.askLines.firstIndex(where: { $0.computer == c && $0.fingerprint == fingerprint }),
              state.askLines[at].line == line, revision == row.askRevision
        else { throw .failed(.expired, message: "") }
        guard state.askLines[at].status == .held || state.askLines[at].status == .notAnswered else {
            throw .failed(.invalidInput, message: "")
        }
        // A held call to a service is answered once: never a rule.
        if state.askLines[at].service != 0, action == .allowAndAdd || action == .alwaysDeny { throw .failed(.onceOnly, message: "") }
        // As the core: a line a rule holds is never allowed and added, since a hold beats an allow.
        if action == .allowAndAdd, !state.askLines[at].rule.isEmpty { throw .failed(.invalidInput, message: "") }
        var first: [(RavineEventKind, [String: Any])] = []
        let host = state.askLines[at].host
        let ruleAction: RuleAction? = switch action {
        case .allowAndAdd: .allow
        case .alwaysDeny: .deny
        case .allowOnce, .deny: nil
        }
        if let ruleAction {
            // As the core's `askRule`: a line a tool rule holds is answered on that tool when a
            // rule can name its kind, else on every tool of the host.
            let rule = FakeState.Rule(
                computer: c, id: "ask-\(line)", action: ruleAction, host: host, tool: AskDenyScope.toolMatch(of: state.askLines[at].tool))
            state.rules.append(rule)
            first.append((.ruleAdded, Wire.rule(rule)))
        }
        state.askLines[at].status = .answered
        state.askLines[at].answer = action
        first.append(askLineChanged(at, computer: i))
        let op = start(.answerAsk, computer: c, holds: false, first: first, line: line) { e, outcome in
            guard let i = e.index(c), let at = e.state.askLines.firstIndex(where: { $0.computer == c && $0.line == line }) else { return [] }
            // An answer whose outcome is not known may be written at the helper: its line stays
            // answered, as the core keeps it.
            if outcome == .failed(.outcomeUnknown) { return [] }
            guard outcome == .done else {
                e.state.askLines[at].status = .held
                e.state.askLines[at].answer = nil
                return [e.askLineChanged(at, computer: i)]
            }
            e.state.askLines.remove(at: at)
            let revision = e.nextAskRevision(i)
            return [(.askLineClosed, ["computer": c, "fingerprint": fingerprint, "line": line, "revision": revision])]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// The helper of computer `c` lets the held request of `line` end at Ravine's limit: its
    /// line waits, not answered, for the same request sent again.
    func endHold(_ c: UInt64, line: UInt32) {
        locked {
            guard let i = index(c), let at = state.askLines.firstIndex(where: { $0.computer == c && $0.line == line }),
                  state.askLines[at].status == .held
            else { return }
            state.askLines[at].status = .notAnswered
            input([askLineChanged(at, computer: i)])
        }
    }

    /// As the core: a line whose request still waits is not set aside (`operation_under_way`); a
    /// line the ask does not hold is `expired`. One answered is withdrawn: its answer becomes a
    /// Deny (an Always deny stays one), sent as an operation, and the line closes once it is done,
    /// as it does when the helper says the yes is used up.
    func dismissAsk(_ c: UInt64, _ fingerprint: String, _ line: UInt32) throws(RavineError) -> RavineAcceptedResult {
        _ = try computer(c)
        guard let i = index(c), let at = state.askLines.firstIndex(where: { $0.computer == c && $0.fingerprint == fingerprint }),
              state.askLines[at].line == line
        else { throw .failed(.expired, message: "") }
        switch state.askLines[at].status {
        case .held: throw .failed(.operationUnderWay, message: "")
        case .answered: return withdraw(c, computer: i, at: at)
        case .notAnswered: break
        }
        state.askLines.remove(at: at)
        let revision = nextAskRevision(i)
        input([(.askLineClosed, ["computer": c, "fingerprint": fingerprint, "line": line, "revision": revision])])
        return RavineAcceptedResult(computer: c)
    }

    private func withdraw(_ c: UInt64, computer i: Int, at: Int) -> RavineAcceptedResult {
        let line = state.askLines[at].line
        let fingerprint = state.askLines[at].fingerprint
        var first: [(RavineEventKind, [String: Any])] = []
        if state.askLines[at].answer != .alwaysDeny && state.askLines[at].answer != .deny {
            state.askLines[at].answer = .deny
            first.append(askLineChanged(at, computer: i))
        }
        // An answer of this line on its way sends the Deny once it ends.
        if running.values.contains(where: { $0.kind == .answerAsk && $0.computer == c && $0.line == line }) {
            input(first)
            return RavineAcceptedResult(computer: c)
        }
        let op = start(.answerAsk, computer: c, holds: false, first: first, line: line) { e, outcome in
            guard outcome == .done, let i = e.index(c), let at = e.state.askLines.firstIndex(where: { $0.computer == c && $0.line == line })
            else { return [] }
            e.state.askLines.remove(at: at)
            let revision = e.nextAskRevision(i)
            return [(.askLineClosed, ["computer": c, "fingerprint": fingerprint, "line": line, "revision": revision])]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// A program in computer `c` asks to open a browser sign-in link.
    func requestLink(_ c: UInt64, url: String = "https://example.com/sign-in") -> UInt64? {
        locked {
            guard index(c) != nil else { return nil }
            let l = id()
            let row: [String: Any] = [
                "id": l, "computer": c, "url": url, "callback_port": 8_400, "requested_awake_ns": 1,
            ]
            state.links.append(Wire.decode(LinkRow.self, row))
            input([(.linkRequested, row)])
            return l
        }
    }

    func resolveLink(_ l: UInt64, _ outcome: LinkOutcome) throws(RavineError) -> RavineAcceptedResult {
        guard let i = state.links.firstIndex(where: { $0.id == l }) else { throw .failed(.unknownLink, message: "") }
        if outcome == .approved, let port = state.links[i].callbackPort, portsInUse.contains(port) {
            throw .failed(.portBusy, message: "")
        }
        let c = state.links[i].computer
        state.links.remove(at: i)
        input([(.linkResolved, ["link": l, "outcome": outcome.rawValue, "computer": c])])
        return RavineAcceptedResult(link: l)
    }

    // -----------------------------------------------------------------------------------------
    // Reads
    // -----------------------------------------------------------------------------------------

    /// Waits while reads are held. Called with `cond` held. A read whose client is closed while
    /// it waits fails with `engine_unreachable` (or `outcome_unknown` when the engine may have
    /// written a file for it), matching `client.zig` when `ravine_client_close` wakes it. One whose
    /// engine was rebuilt while it waited lost its answer with the old engine: the library sends
    /// it again, finds the new history and latches, so it fails with `history_changed`, or with
    /// `outcome_unknown` when the engine may have written a file for it.
    private func slowRead(_ client: FakeClient, writesFile: Bool, held: KeyPath<FakeEngine, Bool>) throws(RavineError) {
        let ticket = readsReleased
        let deadline = Date().addingTimeInterval(30)
        readsWaiting += 1
        cond.broadcast()
        while self[keyPath: held] && readsReleased == ticket && !client.closed {
            if !cond.wait(until: deadline) { break }
        }
        readsWaiting -= 1
        if client.closed {
            throw writesFile
                ? .failed(.outcomeUnknown, message: "outcome_unknown")
                : .failed(.engineUnreachable, message: "engine_unreachable")
        }
        if lostToRebuild(client) {
            throw writesFile
                ? .failed(.outcomeUnknown, message: "outcome_unknown")
                : .failed(.historyChanged, message: "history_changed")
        }
    }

    /// How many reads are held.
    private(set) var readsWaiting = 0

    /// Waits at the gate until the test releases this read. Called with `cond` held.
    private func gated(_ client: FakeClient, _ key: String) throws(RavineError) {
        let gate = GatedRead(id: nextGateId, session: client.session, key: key)
        nextGateId += 1
        gatedReads.append(gate)
        cond.broadcast()
        let deadline = Date().addingTimeInterval(30)
        // With `lateAnswers`, the answer is read and only its way back is late: closing the
        // client does not end the wait.
        while !releasedReads.contains(gate.id) && !(client.closed && !lateAnswers) {
            if !cond.wait(until: deadline) { break }
        }
        gatedReads.removeAll { $0.id == gate.id }
        releasedReads.remove(gate.id)
        cond.broadcast()
        if client.closed && !lateAnswers { throw .failed(.engineUnreachable, message: "engine_unreachable") }
        if lostToRebuild(client) { throw .failed(.historyChanged, message: "history_changed") }
    }

    /// Lets the gated read `id` answer.
    func releaseRead(_ id: UInt64) {
        locked {
            releasedReads.insert(id)
            cond.broadcast()
        }
    }

    /// How many reads of `key` client `session` made, or every client when nil.
    func reads(of key: String, session: UInt64? = nil) -> [ReadCall] {
        locked { readLog.filter { $0.key == key && (session == nil || $0.session == session) } }
    }

    func read<T>(
        _ client: FakeClient, key: String, afterSeq: UInt64?? = nil, slow: Bool = false, writesFile: Bool = false,
        heldBy: KeyPath<FakeEngine, Bool>? = nil, _ body: (FakeEngine) throws(RavineError) -> T
    ) throws(RavineError) -> T {
        cond.lock()
        defer { cond.unlock() }
        // Never answered from a history the client was not opened in.
        try checkPinned(client)
        readLog.append(ReadCall(session: client.session, key: key, afterSeq: afterSeq))
        callOrder.append(key)
        cond.broadcast()
        let failure = failNextRead.removeValue(forKey: key)
        let answer = Result { () throws(RavineError) -> T in try body(self) }
        // The session's own check when it connects is never held.
        if gateReads && key != Self.connectStatus { try gated(client, key) }
        if let failure { throw failure }
        let value = try answer.get()
        // A slow read answers late with what it read when it was asked.
        if slow { try slowRead(client, writesFile: writesFile, held: \.holdReads) }
        // One held by its own switch answers late, as a slow read, only while that switch is on.
        else if let heldBy, self[keyPath: heldBy] { try slowRead(client, writesFile: writesFile, held: heldBy) }
        return value
    }

    /// The client's `engine_status`: held as a slow read, except the client's first, which is
    /// the session's own check when it connects.
    func status(_ client: FakeClient) throws(RavineError) -> EngineStatus {
        let first = locked {
            defer { client.checkedStatus = true }
            return !client.checkedStatus
        }
        return try read(client, key: first ? Self.connectStatus : "status", slow: !first) { $0.engineStatusRow() }
    }

    func engineStatusRow() -> EngineStatus {
        Wire.decode(EngineStatus.self, [
            "v": 7, "version": 4, "history": state.history, "event_seq": state.seq,
            "recorder_acked_seq": state.seq - min(state.seq, recorderBehind),
            "recorder_state": recorderBehind > 0 ? "behind" : "running", "computers_count": state.computers.count,
        ] as [String: Any])
    }

    func stopEngine(_ client: FakeClient, force: Bool, appManagedOnly: Bool) throws(RavineError) {
        let error: RavineError? = locked {
            if client.closed { return .failed(.handleClosed, message: "handle_closed") }
            if client.historyChanged || client.openedHistory != state.history {
                client.historyChanged = true
                return .failed(.historyChanged, message: "history_changed")
            }
            if appManagedOnly && !managedByApp {
                return .failed(.notAllowed, message: "not_allowed")
            }
            if !force {
                if state.computers.contains(where: { $0.state != .stopped }) {
                    return .failed(.computerRunning, message: "computer_running")
                }
                if !running.isEmpty {
                    return .failed(.operationUnderWay, message: "operation_under_way")
                }
            }
            engineStopped = true
            return nil
        }
        if let error { throw error }
    }

    func checkpointRows(_ c: UInt64) -> [CheckpointRow] {
        (checkpoints[c] ?? []).map {
            Wire.decode(CheckpointRow.self, [
                "id": $0.id, "created_at_ns": $0.createdAtNs, "trigger": "asked", "label": NSNull(),
                "parent": Wire.null($0.parent),
            ] as [String: Any])
        }
    }

    /// The record head's hash names the history, so a test can tell which history it is of.
    func recordHeadRow() -> RecordHead {
        Wire.decode(RecordHead.self, ["seq": state.seq, "hash": state.history + state.history, "time_ns": clock] as [String: Any])
    }

    /// The record of computer `c`: one line for each event of this history that names it. The
    /// engine's own record, for a nil `c`, holds every event.
    func recordLines(_ c: UInt64?) -> [RecordLine] {
        if let mended = mendedRecords[c] { return mended }
        let lines = eventData.keys.sorted().compactMap { seq -> RecordLine? in
            guard let (kind, data) = eventData[seq] else { return nil }
            if let c, (data["computer"] as? UInt64) != c { return nil }
            if let written = writtenLines[c, default: [:]][seq] { return written }
            var fields: [String: Any] = [:]
            for (k, v) in data {
                switch k {
                case "computer": fields["computer_id"] = v
                case "kind": fields[kind == .portOpening ? "port_kind" : "operation_kind"] = v
                default: fields[k] = v
                }
            }
            let line = Wire.recordLine(
                seq: seq, history: state.history, eventSeq: seq, computer: c,
                timeNs: 1_764_000_000_000_000_000 + Int64(seq) * 1_000_000, kind: kind.rawValue, fields: fields)
            writtenLines[c, default: [:]][seq] = line
            return line
        }
        guard let extra = c.flatMap({ extraRecordLines[$0] }), !extra.isEmpty else { return lines }
        return (lines + extra).sorted { $0.seq < $1.seq }
    }
}

/// One connection to a `FakeEngine`.
final class FakeClient: RavineClientProtocol, @unchecked Sendable {
    let engine: FakeEngine
    let session: UInt64
    // Guarded by `engine.cond`.
    var closed = false
    /// A close of the client is running.
    var closing = false
    var evicted = false
    /// The history the client was opened in: its calls and reads are carried out only in it.
    let openedHistory: String
    /// The history its calls are carried out in: `openedHistory`, unless the engine is
    /// `unpinned`.
    var sessionHistory: String
    /// The engine was found in another history: every call and read fails with
    /// `history_changed` until the client is closed.
    var historyChanged = false
    /// Whether the client answered its first `engine_status`.
    var checkedStatus = false
    /// Where the follower's view is.
    var cursorHistory = ""
    var cursorSeq: UInt64 = 0

    init(engine: FakeEngine, session: UInt64, history: String) {
        self.engine = engine
        self.session = session
        openedHistory = history
        sessionHistory = history
    }

    private func notHere<T>() throws(RavineError) -> T {
        throw .failed(.notSupportedInMvp, message: "not_supported_in_mvp")
    }

    func engineStatus() throws(RavineError) -> EngineStatus { try engine.status(self) }
    func snapshot() throws(RavineError) -> RavineProjection { try engine.snapshot(self) }
    func follow(timeoutMs: Int32) throws(RavineError) -> FollowResult { try engine.follow(self, timeoutMs: timeoutMs) }
    func engineStop(force: Bool, appManagedOnly: Bool) throws(RavineError) {
        try engine.stopEngine(self, force: force, appManagedOnly: appManagedOnly)
    }

    func computersSetup(name: String, networkMode: NetworkMode) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.setup(name: name, mode: networkMode) }
    }
    func computersSetup(name: String, networkMode: NetworkMode, copyIn: ImportSpec) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.setup(name: name, mode: networkMode, copyIn: copyIn) }
    }
    func computersImport(computer: UInt64, spec: ImportSpec) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.importFiles(computer, spec) }
    }
    func computersList() throws(RavineError) -> [ComputerSummary] { try notHere() }
    func computersGet(computer: UInt64) throws(RavineError) -> ComputerSummary { try notHere() }
    func computersStart(computer: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.lifecycle(computer, .start) }
    }
    func computersStop(computer: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.lifecycle(computer, .stop) }
    }
    func computersPause(computer: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.lifecycle(computer, .pause) }
    }
    func computersResume(computer: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.lifecycle(computer, .resume) }
    }
    func computersDrop(computer: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.lifecycle(computer, .drop) }
    }
    func computersSshInfo(computer: UInt64) throws(RavineError) -> SshInfo {
        try engine.read(self, key: "ssh:\(computer)") { e throws(RavineError) in
            if let info = e.sshInfoByComputer[computer] { return info }
            throw .failed(.notSupportedInMvp, message: "not_supported_in_mvp")
        }
    }

    func networkSetMode(computer: UInt64, mode: NetworkMode) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.setMode(computer, mode) }
    }
    func networkAllowHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.allowHost(computer, host) }
    }
    func networkRevokeHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.revokeHost(computer, host) }
    }
    func networkReadHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.readHost(computer, host) }
    }
    func networkUnreadHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.unreadHost(computer, host) }
    }
    func networkAddRule(computer: UInt64, rule: Rule) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.addRule(computer, rule) }
    }
    func networkRemoveRule(computer: UInt64, id: String) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.removeRule(computer, id) }
    }
    func networkGrantService(computer: UInt64, port: UInt16, name: String) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.grantService(computer, port, name) }
    }
    func networkRevokeService(computer: UInt64, port: UInt16) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.revokeService(computer, port) }
    }
    func networkAskUnlisted(computer: UInt64, on: Bool) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.setAskUnlisted(computer, on) }
    }
    func networkAnswerAsk(computer: UInt64, fingerprint: String, line: UInt32, action: AskAction, revision: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.answerAsk(computer, fingerprint, line, action, revision) }
    }
    func networkDismissAsk(computer: UInt64, fingerprint: String, line: UInt32) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.dismissAsk(computer, fingerprint, line) }
    }
    func networkListHosts(computer: UInt64) throws(RavineError) -> HostLists {
        try engine.read(self, key: "hosts:\(computer)") { e throws(RavineError) in
            guard let i = e.index(computer) else { throw .failed(.unknownComputer, message: "") }
            return Wire.decode(HostLists.self, ["allowed": e.state.computers[i].hosts, "read": e.state.computers[i].readHosts, "seen": e.hostsSeen, "denied": e.hostsDenied,
                "seen_left_out": e.hostsLeftOut.seen, "denied_left_out": e.hostsLeftOut.denied] as [String: Any])
        }
    }

    func secretsAdd(name: String, allowedHosts: [String], value: SecretBytes) throws(RavineError) -> RavineAcceptedResult {
        defer { value.wipe() }
        return try engine.mutate(self) { e throws(RavineError) in try e.addSecret(name, allowedHosts, value) }
    }
    func secretsList() throws(RavineError) -> [SecretSummary] {
        try engine.read(self, key: "secrets") { e in
            e.state.secrets.map { s in
                Wire.decode(SecretSummary.self, [
                    "id": s.id, "name": s.name, "allowed_hosts": s.hosts,
                    "attached_computers": e.state.attachments.filter { $0.secret == s.id }.map(\.computer),
                    "value_missing": e.secretsWithoutValue.contains(s.id),
                ] as [String: Any])
            }
        }
    }
    func secretsAttach(secret: UInt64, computer: UInt64, envVar: String) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.attach(secret, computer, envVar) }
    }
    func secretsDetach(secret: UInt64, computer: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.detach(secret, computer) }
    }
    func secretsDelete(secret: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.deleteSecret(secret) }
    }

    func checkpointsCreate(computer: UInt64, label: String?) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.createCheckpoint(computer) }
    }
    func checkpointsList(computer: UInt64) throws(RavineError) -> [CheckpointRow] {
        try engine.read(self, key: "checkpoints:\(computer)", slow: true) { e throws(RavineError) in
            if e.unreadableCheckpoints { throw .decodingFailed("Rows<CheckpointRow>: type mismatch at rows.0.trigger") }
            return e.checkpointRows(computer)
        }
    }
    func checkpointsRestore(computer: UInt64, checkpoint: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.restore(computer, checkpoint) }
    }
    func checkpointsFork(computer: UInt64, checkpoint: UInt64, name: String) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.fork(computer, checkpoint, name) }
    }
    func checkpointsDiff(computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> CheckpointDiff {
        try engine.read(self, key: "diff:\(computer)") { e throws(RavineError) in
            guard let diff = e.diff else { throw .failed(.notSupportedInMvp, message: "not_supported_in_mvp") }
            return diff
        }
    }

    func linksListPending() throws(RavineError) -> [LinkRow] { try notHere() }
    func linksApprove(link: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.resolveLink(link, .approved) }
    }
    func linksDeny(link: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.resolveLink(link, .denied) }
    }

    func portsList(computer: UInt64?) throws(RavineError) -> PortList { try notHere() }
    func portsOpen(computer: UInt64, guestPort: UInt16, kind: PortKind) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.openPort(computer, guestPort, kind) }
    }
    func portsClose(port: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.closePort(port) }
    }
    func portsPreviewKey(port: UInt64) throws(RavineError) -> PreviewKey {
        try engine.read(self, key: "previewKey:\(port)") { e throws(RavineError) in try e.previewKey(of: port) }
    }
    func portsGrant(computer: UInt64, first: UInt16, last: UInt16) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.grantPorts(computer, first, last) }
    }
    func portsRevoke(computer: UInt64, first: UInt16, last: UInt16) throws(RavineError) -> RavineAcceptedResult {
        try engine.mutate(self) { e throws(RavineError) in try e.revokePorts(computer, first, last) }
    }

    func recordEntries(_ query: RecordQuery) throws(RavineError) -> [RecordEntry] {
        let key = query.computer.map { "records:\($0)" } ?? "engineRecord"
        return try engine.read(
            self, key: key, afterSeq: .some(query.afterSeq),
            heldBy: query.computer == nil ? nil : \.holdRecordReads
        ) { e throws(RavineError) in
            if query.computer == nil, e.failEngineRecord { throw .failed(.logDamaged, message: "log_damaged") }
            if query.computer != nil, e.failComputerRecords { throw .failed(.logDamaged, message: "log_damaged") }
            let matching = e.recordLines(query.computer).filter { line in
                (query.afterSeq.map { line.seq > $0 } ?? true) && (query.sinceNs.map { line.timeNs >= $0 } ?? true)
            }
            let lines = Array(matching.prefix(query.limit.map(Int.init) ?? matching.count))
            e.recordAnswers[key, default: []].append(lines.map(\.seq))
            let bad = query.computer == nil ? e.unreadableEngineRecordLineAt : e.unreadableRecordLineAt
            let numberless = query.computer == nil ? nil : e.numberlessRecordLines
            guard bad != nil || numberless != nil else { return lines.map(RecordEntry.line) }
            // The answer goes through the client's own reading of the text the engine hands out.
            let text = lines.map { line in
                if numberless?(line.seq) == true { return #"{"v":1}"# }
                return line.seq == bad ? #"{"v":1,"seq":\#(line.seq),"time":"not a time"}"# : line.raw
            }.joined(separator: "\n")
            return RecordLine.decodeEntries(Data(text.utf8), after: query.afterSeq)
        }
    }
    func recordEntries(_ query: RecordQuery, onPage: ([RecordEntry]) -> Void) throws(RavineError) {
        let entries = try recordEntries(query)
        let (size, failAfter) = engine.locked { (engine.recordPageLines, engine.failRecordAfterPages) }
        guard let size, size > 0 else {
            onPage(entries)
            engine.locked { engine.recordPagesServed.append(1) }
            return
        }
        var served = 0
        defer { engine.locked { engine.recordPagesServed.append(served) } }
        for start in stride(from: 0, to: entries.count, by: size) {
            if let failAfter, served == failAfter { throw .failed(.logDamaged, message: "log_damaged") }
            onPage(Array(entries[start..<min(start + size, entries.count)]))
            served += 1
        }
    }
    func recordHead(computer: UInt64?) throws(RavineError) -> RecordHead {
        try engine.read(self, key: "head:\(computer ?? 0)", slow: true) { $0.recordHeadRow() }
    }
    func recordVerify(computer: UInt64?) throws(RavineError) -> RecordVerify {
        try engine.read(self, key: "verify:\(computer ?? 0)") { e in
            if let custom = e.verifyReplyByComputer[computer ?? 0] { return custom }
            return Wire.decode(RecordVerify.self, ["ok": true, "checked_lines": 1, "first_bad_seq": NSNull()] as [String: Any])
        }
    }
    func recordOpinions(computer: UInt64, limit: UInt32?, afterLine: UInt64?) throws(RavineError) -> OpinionPage {
        try engine.read(self, key: "opinions:\(computer)") { e in
            e.onOpinionAsk?(e, e.opinionAsks.count)
            e.opinionAsks.append((afterLine, limit))
            let all = e.opinionsByComputer[computer] ?? []
            let rest = all.dropFirst(Int(min(UInt64(all.count), afterLine ?? 0))).filter { !$0.isEmpty }
            return OpinionPage(lines: rest.prefix(limit.map(Int.init) ?? rest.count).map { OpinionPage.Line($0) })
        }
    }

    func receiptsList(computer: UInt64, sinceNs: Int64?, untilNs: Int64?) throws(RavineError) -> [ReceiptSummary] {
        try engine.read(self, key: "receipts:\(computer)") { _ in [] }
    }
    func receiptsGet(receipt: UInt64) throws(RavineError) -> ReceiptDetail {
        try engine.read(self, key: "receipt:\(receipt)") { e in
            Wire.decode(ReceiptDetail.self, [
                "summary": [
                    "id": receipt, "computer": 1, "from": 1, "to": 2, "started_ns": 1, "ended_ns": 2,
                    "title": "Receipt \(receipt)",
                ] as [String: Any],
                "facts": [
                    ["kind": "file_change", "text": "wrote src/app.ts"],
                    ["kind": "gap", "text": "no line from 10:01 to 10:02"],
                ],
                "omitted_facts": 0,
            ] as [String: Any])
        }
    }
    func receiptsGetBetween(computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> ReceiptDetail {
        try receiptsGet(receipt: to)
    }
    func receiptsExport(
        receipt: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?
    ) throws(RavineError) -> ExportOutput {
        try engine.read(self, key: "export:\(receipt)", slow: true, writesFile: destPath != nil) { _ in
            destPath.map { ExportOutput.written(path: $0) } ?? .inlineText("# Receipt \(receipt)\n")
        }
    }
    func receiptsExportBetween(
        computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool,
        destPath: String?
    ) throws(RavineError) -> ExportOutput {
        try engine.read(self, key: "export:\(from)-\(to)", slow: true, writesFile: destPath != nil) { _ in
            destPath.map { ExportOutput.written(path: $0) } ?? .inlineText("# Receipt #\(from) to #\(to) of computer \(computer)\n")
        }
    }

    func networkAddToolRule(
        computer: UInt64, id: String, action: RuleAction, host: String, tool: ToolMatch, reason: String
    ) throws(RavineError) -> RavineAcceptedResult { try notHere() }
    func extensionsList() throws(RavineError) -> ExtensionList {
        try engine.read(self, key: "extensions") { e in e.extensionList() }
    }
    func extensionsInspect(id: String, computer: UInt64?) throws(RavineError) -> ExtensionInspect {
        try engine.read(self, key: "extensionInspect:\(id):\(computer.map(String.init) ?? "-")") { e throws(RavineError) in
            try e.extensionInspect(id: id, computer: computer)
        }
    }
    func extensionsImport(manifest: Data) throws(RavineError) -> ExtensionImportResult {
        try engine.importExtension(self, manifest)
    }
    func extensionsInstall(computer: UInt64, id: String, shownDigest: String) throws(RavineError) -> RavineAcceptedResult {
        engine.locked { engine.extensionCalls.append("install:\(computer):\(id):\(shownDigest)") }
        return try engine.mutate(self) { e throws(RavineError) in try e.installExtension(computer, id, shownDigest) }
    }
    func extensionsEnable(computer: UInt64, id: String, shownDigest: String) throws(RavineError) -> RavineAcceptedResult {
        engine.locked { engine.extensionCalls.append("enable:\(computer):\(id):\(shownDigest)") }
        return try engine.mutate(self) { e throws(RavineError) in try e.enableExtension(computer, id, shownDigest) }
    }
    func extensionsDisable(computer: UInt64, id: String) throws(RavineError) -> RavineAcceptedResult {
        engine.locked { engine.extensionCalls.append("disable:\(computer):\(id)") }
        return try engine.mutate(self) { e throws(RavineError) in try e.disableExtension(computer, id) }
    }
    func extensionsRemove(id: String) throws(RavineError) -> RavineAcceptedResult {
        engine.locked { engine.extensionCalls.append("remove:\(id)") }
        return try engine.mutate(self) { e throws(RavineError) in try e.removeExtension(id) }
    }
    func panelsList(where: PanelWhere?) throws(RavineError) -> PanelList {
        try engine.read(self, key: "panels") { e in e.panelList(where: `where`) }
    }
    func panelsShow(computer: UInt64, extension: String, panel: String) throws(RavineError) -> PanelView {
        try engine.read(self, key: "panel:\(computer):\(`extension`):\(panel)") { e throws(RavineError) in
            try e.panelView(computer: computer, extension: `extension`, panel: panel)
        }
    }

    func close() {
        engine.close(self)
    }
}
