import Foundation
import Observation
import RavineClient

/// Where the store's connection to the engine stands. A connection is held only in the phases
/// that have one, so no phase can name a connection it does not have.
enum SessionPhase {
    /// No connection; the session tries again on its own. `lastError` is why the last one ended.
    case disconnected(lastError: RavineError?)
    /// Connected or connecting, reading the whole state for the first time.
    case syncing
    /// Following the engine on `connection`: what is shown is the engine's state.
    case live(EngineConnection)
    /// Reading the whole state again: on the connection shown when it is the same one, whose
    /// reads go on (`M5`), or on a new one being made, when it is nil.
    case resyncing(EngineConnection?, reason: ResyncReason)

    var connectionState: ConnectionState {
        switch self {
        case .disconnected(let error): .disconnected(lastError: error)
        case .syncing: .syncing
        case .live: .live
        case .resyncing(_, let reason): .resyncing(reason: reason)
        }
    }

    /// The connection whose answers the store keeps.
    var connection: EngineConnection? {
        switch self {
        case .live(let c): c
        case .resyncing(let c, _): c
        case .disconnected, .syncing: nil
        }
    }
}

/// One read the store makes of the engine: what it reads, and the entry that keeps its answer.
enum ReadKey: Hashable, Sendable {
    case engineStatus
    /// The engine's own record.
    case engineRecord
    case checkpoints(UInt64)
    case records(UInt64)
    case recordHead(UInt64)
    case recordVerify(UInt64)
    case opinions(UInt64)
    case hosts(UInt64)
    case sshInfo(UInt64)
    case receipts(ReceiptQueryKey)
    case receipt(ReceiptKey)
    case diff(DiffKey)
    /// Every extension the engine holds.
    case extensions
    case extensionInspect(ExtensionInspectKey)
    /// The panels of every extension that show on the Traffic screen.
    case trafficPanels
    case panel(PanelKey)

    /// The computer the read is of: its answer is kept only while the store keeps that
    /// computer's reads. Nil for a read of the engine as a whole.
    var computer: UInt64? {
        switch self {
        case .engineStatus, .engineRecord, .extensions, .trafficPanels: nil
        case .extensionInspect(let key): key.computer
        case .panel(let key): key.computer
        case .checkpoints(let c), .records(let c), .recordHead(let c), .recordVerify(let c), .opinions(let c), .hosts(let c), .sshInfo(let c): c
        case .receipts(let query): query.computer
        case .receipt(.receipt): nil
        case .receipt(.between(let c, _, _)): c
        case .diff(let diff): diff.computer
        }
    }

    /// Whether History is built from the read's answer: a record's lines.
    var feedsHistory: Bool {
        switch self {
        case .engineRecord, .records: true
        case .engineStatus, .checkpoints, .recordHead, .recordVerify, .opinions, .hosts, .sshInfo, .receipts, .receipt, .diff,
             .extensions, .extensionInspect, .trafficPanels, .panel: false
        }
    }

    /// What the read is, as a trace names it: never what it asks for beyond its computer.
    var traceName: String {
        switch self {
        case .engineStatus: "engineStatus"
        case .engineRecord: "engineRecord"
        case .checkpoints: "checkpoints"
        case .records: "records"
        case .recordHead: "recordHead"
        case .recordVerify: "recordVerify"
        case .opinions: "opinions"
        case .hosts: "hosts"
        case .sshInfo: "sshInfo"
        case .receipts: "receipts"
        case .receipt: "receipt"
        case .diff: "diff"
        case .extensions: "extensions"
        case .extensionInspect: "extensionInspect"
        case .trafficPanels: "trafficPanels"
        case .panel: "panel"
        }
    }
}

/// What the app shows, and the one place it changes.
///
/// It follows the protocol checked in the `## Protocol model` notes of `mac-app`. The state shown
/// is always one `libravine_client` handed out with `snapshot()`, which follows the engine and
/// applies its events itself (`mac-app-language`: the app holds no logic):
/// - `projection` changes only when a connection's first state lands, when `follow` delivered
///   events together with the state they lead to, or when the state was read again. An action
///   never changes it (`AppShowsOnlyRealStates`); within a history its event number never goes
///   back (`NeverAheadOfEngine`).
/// - Every other read goes through one entry per `ReadKey`, a `LoadState` that holds at most
///   one read under way and one asked after it, each with a `ReadNumber` never given twice. An
///   answer is kept only when it came on the connection shown, its entry still exists, and its
///   number is the read under way (`OneLiveReadPerKey`, `NoOlderAnswerKept`,
///   `AuxCacheMatchesHistory`). Every read dropped (a new connection, a computer gone, a new
///   history, an entry evicted) tells whoever waits on it at once (`EveryAskSettles`). The
///   connection's one handle is pinned by the library to the history it opened on, the one
///   shown: no action or read of it is carried out or answered in another
///   (`NoCrossHistoryMutation`, `NoCrossHistoryReadCommit`). One that fails with
///   `historyChanged` replaces the connection at once.
/// - Actions follow the protocol checked in `One action under way per key` in `mac-app`. At
///   most one action is under way per `ActionKey`, and `submit` checks the key, records the
///   action and puts its call in the connection's queue in one main-actor turn
///   (`OneCallPerKey`). An accepted call ends `done` only once the state shown is at the event
///   number the engine had right after it (`DoneMeansShown`), or as `follow` says its operation
///   ended; an end once written is never written again (`EndIsFinal`), and every action ends
///   (`EveryActionEnds`).
///
/// Every call of the engine runs off the main actor, one at a time per connection, actions
/// before reads (`CallQueue`).
@MainActor
@Observable
public final class RavineStore {
    // -----------------------------------------------------------------------------------------
    // The protocol's state
    // -----------------------------------------------------------------------------------------

    private(set) var phase: SessionPhase = .disconnected(lastError: nil)
    public var connectionState: ConnectionState { phase.connectionState }
    /// Goes up on every connection, every state read again and every disconnection: views
    /// that read on their own read again when it changes.
    public private(set) var epoch: UInt64 = 0 {
        didSet { tracer?.record(category: .store, name: "store.epoch", fields: ["epoch": String(epoch)]) }
    }
    public private(set) var projection: RavineProjection?
    public private(set) var fleetSummary = FleetSummary.empty
    @ObservationIgnored private var feeds: [UInt64: ComputerFeed] = [:]
    @ObservationIgnored private var fleetRecordFollower = FleetRecordFollower()
    @ObservationIgnored private var fleetRecorderStatus: EngineStatus?
    /// Every action under way, at most one per key, and how the most recent ones ended.
    public private(set) var actions = ActionStates()
    /// The sequences of actions sent one at a time, the most recent `sequenceCapacity` of them.
    public private(set) var sequences: [SequenceID: ActionSequence] = [:]
    @ObservationIgnored private var sequenceSteps: [SequenceID: SequenceSteps] = [:]
    @ObservationIgnored private var lastSequenceId: UInt64 = 0
    /// How many sequences are kept, the oldest forgotten first.
    public static let sequenceCapacity = 64
    /// How each operation of this history ended, as `follow` said.
    public private(set) var completedOpsInHistory = CompletedOps()
    /// Each computer's latest import of this history: under way, or how it ended, as the events
    /// `follow` delivered told it (`files_imported`).
    public private(set) var importsByComputer: [UInt64: ImportStatus] = [:]
    /// Live base-image acquisition progress read from `<dataDirectory>/base/status.json` while a
    /// computer setup is in flight; `nil` whenever idle or once the image is ready.
    public private(set) var baseImageStatus: BaseImageStatus?

    // -----------------------------------------------------------------------------------------
    // Reads of this history
    // -----------------------------------------------------------------------------------------

    public private(set) var engineStatus: LoadState<EngineStatus> = .idle
    public private(set) var checkpointsByComputer: [UInt64: LoadState<[CheckpointRow]>] = [:]
    public private(set) var recordsByComputer: [UInt64: LoadState<RecordLog>] = [:]
    /// Per computer, a number that changes whenever the lines held of its record change, so a
    /// view tells a new record from the one it worked from without reading every line. Each
    /// change takes the next number of `lastRecordVersion`, so a number is never given twice,
    /// even to a record dropped and read again. A computer with no entry holds no line.
    public private(set) var recordVersionByComputer: [UInt64: UInt64] = [:]
    /// The engine's own record, which holds every event: the secrets' too, and those of
    /// computers dropped before the app started.
    public private(set) var engineRecord: LoadState<RecordLog> = .idle
    public private(set) var recordVerifyByComputer: [UInt64: LoadState<RecordVerify>] = [:]
    public private(set) var recordHeadByComputer: [UInt64: LoadState<RecordHead>] = [:]
    /// Matcher opinions read from `opinions.jsonl`, kept strictly apart from `recordsByComputer`
    /// (`opinion-stored-apart`).
    public private(set) var opinionsByComputer: [UInt64: LoadState<[MatcherOpinion]>] = [:]
    public private(set) var hostsByComputer: [UInt64: LoadState<HostLists>] = [:]
    public private(set) var sshInfoByComputer: [UInt64: LoadState<SshInfo>] = [:]
    public private(set) var receiptsByQuery: [ReceiptQueryKey: LoadState<[ReceiptSummary]>] = [:]
    public static let detailCacheCapacity = 64
    public private(set) var receiptDetailCache = LRUCache<ReceiptKey, LoadState<ReceiptDetail>>(capacity: detailCacheCapacity)
    public private(set) var diffCache = LRUCache<DiffKey, LoadState<[DiffRow]>>(capacity: detailCacheCapacity)
    /// Every extension the engine holds, shipped, imported and missing: what the preset pickers
    /// and the Extensions panel show. Where each is installed now is the state shown's.
    public private(set) var extensionList: LoadState<ExtensionList> = .idle
    /// Each extension's manifest, grants and files, with what installing it on a computer would
    /// change there when one is named.
    public private(set) var extensionInspects: [ExtensionInspectKey: LoadState<ExtensionInspect>] = [:]
    /// The panels of the Traffic screen, of every extension the engine holds.
    public private(set) var trafficPanels: LoadState<PanelList> = .idle
    /// Each panel of a computer, as the engine folded it from the computer's record.
    public private(set) var panelViews: [PanelKey: LoadState<PanelView>] = [:]
    /// The last import of a manifest asked from the app.
    public private(set) var extensionImport: ExtensionImportState = .idle
    /// The panels a view shows now, with how many views show each: only these are folded again
    /// as a computer's record grows.
    @ObservationIgnored private var shownPanels: [PanelKey: Int] = [:]
    /// The name of every computer seen in this history, dropped ones too.
    public private(set) var observedComputerNames: [UInt64: String] = [:]
    /// The name each computer was set up with, as the events History is built from say: a
    /// computer dropped before the app started is named here, never in a state the app saw.
    public private(set) var historyComputerNames: [UInt64: String] = [:]
    /// Newest first.
    public private(set) var historyEntries: [HistoryEntry] = []

    // -----------------------------------------------------------------------------------------
    // What the person sees and chose
    // -----------------------------------------------------------------------------------------

    public private(set) var toasts = ToastQueue()
    /// Changed through `showOverview`, `openComputer` and `openReceipt`, which open only a
    /// computer the state shown holds.
    public internal(set) var activeView: ActiveView = .overview {
        didSet {
            guard activeView != oldValue else { return }
            tracer?.record(category: .store, name: "store.activeView", fields: ["view": Self.traceName(activeView)])
        }
    }
    public var overviewMode: OverviewMode = .timeline {
        didSet {
            guard overviewMode != oldValue else { return }
            tracer?.record(category: .store, name: "store.overviewMode", fields: ["mode": overviewMode.rawValue])
        }
    }
    /// History shows only this computer's entries when set.
    public var historyFilter: UInt64?
    /// History shows only entries of these kinds when any is picked. Kept here, not by a view,
    /// so the filters stay while the person opens a computer and comes back.
    public var historyCategories: Set<HistoryCategory> = []
    /// History shows only entries of these computers when any is picked. Ids belong to one
    /// history of the engine, so they are dropped when it has another.
    public var historyComputers: Set<UInt64> = []
    public private(set) var scopeByComputer: [UInt64: ComputerScope] = [:]
    public private(set) var lensByComputer: [UInt64: ComputerLens] = [:]
    /// The order of the computers' tabs, kept per history. Every computer is a peer and has one.
    public private(set) var peerTabOrder: [UInt64] = []

    // -----------------------------------------------------------------------------------------
    // Inside
    // -----------------------------------------------------------------------------------------

    @ObservationIgnored let session: EngineSessionController
    /// The events `follow` delivered in this history, for History until the record holds them.
    @ObservationIgnored private var liveEvents: [EventRecord] = []
    /// Events of this history went by that `liveEvents` does not hold: more came than it keeps,
    /// or a state read again skipped some.
    @ObservationIgnored private var liveEventsSkipped = false
    /// History's events miss something the shown state holds: a secret whose adding is in no
    /// event read, or a dropped computer whose record was never read and whose setup is in no
    /// event read.
    private var historyLacksEvents = false
    static let liveEventsCapacity = 2_000
    /// History's items read from each computer's record, decoded off the main actor.
    @ObservationIgnored private var recordItemsByComputer: [UInt64: [HistoryBuilder.Item]] = [:]
    /// History's items read from the engine's own record.
    @ObservationIgnored private var engineRecordItems: [HistoryBuilder.Item] = []
    /// The last number given in `recordVersionByComputer`. It only goes up.
    @ObservationIgnored private var lastRecordVersion: UInt64 = 0
    /// The last `ReadNumber` given. It only goes up, for the life of the store.
    @ObservationIgnored private var lastReadNumber: UInt64 = 0
    /// Who waits on each read asked: told whether its answer was kept once it is, or at once
    /// when the read is dropped.
    @ObservationIgnored private var readWaiters: [ReadNumber: [CheckedContinuation<Bool, Never>]] = [:]
    /// The last `ActionID` given. It only goes up, for the life of the store.
    @ObservationIgnored private var lastActionId: UInt64 = 0
    /// The action whose queued call holds each secret's value: one at most, whatever its key,
    /// as a call wipes the value once it returned. An action that passes the same
    /// `SecretBytes` while another holds it is not started, and leaves the value to that call.
    /// The entry keeps the value alive until it is removed, so its address, the key, is never
    /// given to another value meanwhile; the call wiped it already.
    @ObservationIgnored private var secretOwners: [ObjectIdentifier: (owner: ActionID, value: SecretBytes)] = [:]
    /// History's builds: how many were asked for, the newest asked for that landed, the one
    /// running, and a number a new history raises, so a build of the history before lands nothing.
    @ObservationIgnored private var historyAsked: UInt64 = 0
    @ObservationIgnored private var historyLanded: UInt64 = 0
    @ObservationIgnored private var historyBuild: Task<Void, Never>?
    @ObservationIgnored private var historyGeneration: UInt64 = 0
    @ObservationIgnored private var tasks: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextTaskId: UInt64 = 1
    /// Goes up with each `start` and `stop`, so a `stop` that finishes after a new `start` leaves
    /// the new run alone.
    @ObservationIgnored private var lifecycle: UInt64 = 0
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let peerTabOrderKey: String
    /// Engine data directory when known (for reading `<data>/base/status.json` diagnostics).
    @ObservationIgnored private let dataDirectory: String?
    @ObservationIgnored private let baseImagePollInterval: Duration
    @ObservationIgnored private var baseImagePollTask: Task<Void, Never>?
    /// Told of every projection the store shows, and of every connection state, in order: for
    /// the tests of the protocol.
    @ObservationIgnored var projectionObserver: ((RavineProjection) -> Void)?
    @ObservationIgnored var connectionObserver: ((ConnectionState) -> Void)?
    /// Records the store's changes in category `store` when tracing is on. Its fields never
    /// hold a secret's value: actions are named by their kind only.
    @ObservationIgnored private let tracer: AppTracer?

    public init(
        clientFactory: @escaping EngineSessionController.ClientFactory,
        followTimeoutMs: Int32 = 1000,
        reconnectBackoff: ReconnectPolicy = .standard,
        defaults: UserDefaults? = nil,
        peerTabOrderKey: String = "ravine.peerTabOrder",
        tracer: AppTracer? = nil,
        dataDirectory: String? = nil,
        baseImagePollInterval: Duration = .milliseconds(250)
    ) {
        session = EngineSessionController(
            clientFactory: clientFactory, followTimeoutMs: followTimeoutMs, reconnectBackoff: reconnectBackoff)
        self.defaults = defaults
        self.peerTabOrderKey = peerTabOrderKey
        self.tracer = tracer
        self.dataDirectory = dataDirectory
        self.baseImagePollInterval = baseImagePollInterval
        if let tracer, tracer.isEnabled {
            // Held weakly: a store that is gone is left out of every snapshot.
            tracer.registerStateDumper(name: "store") { [weak self] in self?.traceState() }
        }
    }

    deinit {
        baseImagePollTask?.cancel()
        session.shutDown()
    }

    /// Connects to the engine and follows it until `stop()`.
    public func start() {
        lifecycle += 1
        session.start(delegate: self)
    }

    /// Closes the connection and waits for every call the store started to return.
    public func stop() async {
        lifecycle += 1
        let mine = lifecycle
        // Everything that stops the run happens here, on the main actor, before any wait: a
        // `start` that comes while this waits starts a new run that nothing below touches.
        let retiring = session.shutDown()
        let pollTask = baseImagePollTask
        stopBaseImagePolling()
        markDisconnected(nil)
        for loop in retiring { await loop.value }
        await pollTask?.value
        guard lifecycle == mine else { return }
        while let (id, task) = tasks.first {
            await task.value
            tasks[id] = nil
            guard lifecycle == mine else { return }
        }
        // Every call of the run that stopped has answered, and no state of it will come: what
        // is still under way can no longer be told.
        endEveryAction(newHistory: false)
        while let build = historyBuild {
            await build.value
            guard lifecycle == mine else { return }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Base-image progress polling (active only while first-start computer setup is under way)
    // -----------------------------------------------------------------------------------------

    private var shouldPollBaseImageStatus: Bool {
        guard session.isRunning, let dir = dataDirectory, !dir.isEmpty else { return false }
        if actions.underWay.contains(where: { $0.kind == .setUpComputer }) { return true }
        if projection?.computers.contains(where: { $0.state == .settingUp && $0.parentComputer == nil }) == true {
            return true
        }
        return false
    }

    private func syncBaseImagePolling() {
        guard shouldPollBaseImageStatus, let dir = dataDirectory else {
            stopBaseImagePolling()
            return
        }
        guard baseImagePollTask == nil else { return }
        let interval = baseImagePollInterval
        baseImagePollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let next = await Task.detached(priority: .utility) {
                    BaseImageStatus.read(dataDirectory: dir)
                }.value
                guard !Task.isCancelled, let self else { return }
                let active = next?.isActive == true ? next : nil
                if self.baseImageStatus != active {
                    self.baseImageStatus = active
                }
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
            }
        }
    }

    private func stopBaseImagePolling() {
        baseImagePollTask?.cancel()
        baseImagePollTask = nil
        if baseImageStatus != nil {
            baseImageStatus = nil
        }
    }

    /// Connects again now instead of waiting out the rest of a backoff.
    public func reconnectNow() {
        session.reconnectNow()
    }

    /// Asks the currently connected engine to stop cleanly over its live pinned handle.
    /// Returns `nil` when the engine accepted the stop (or no live connection exists), or the
    /// error returned by the engine/client.
    public func requestEngineStop(force: Bool = false, appManagedOnly: Bool = true) async -> RavineError? {
        guard case .live(let connection) = phase else { return nil }
        let client = connection.client
        let call = connection.calls.enqueue(.action) { () throws(RavineError) -> Void in
            try client.engineStop(force: force, appManagedOnly: appManagedOnly)
        }
        switch await call.value {
        case .success: return nil
        case .failure(let error): return error
        }
    }

    private var isLive: Bool {
        if case .live = phase { return true }
        return false
    }

    private func show(_ p: RavineProjection) {
        projection = p
        projectionObserver?(p)
        tracer?.record(category: .store, name: "store.projection", fields: [
            "history": String(p.history.prefix(8)), "seq": String(p.seq), "computers": String(p.computers.count),
            "secrets": String(p.secrets.count), "pending": String(self.actions.underWay.count),
        ])
    }

    private func setPhase(_ p: SessionPhase) {
        phase = p
        let s = p.connectionState
        connectionObserver?(s)
        tracer?.record(category: .store, name: "store.connection", fields: Self.traceFields(s))
    }

    // -----------------------------------------------------------------------------------------
    // Tracing
    // -----------------------------------------------------------------------------------------

    /// What a snapshot of the tracer shows of the store: counts and names, never a value.
    private func traceState() -> [String: String] {
        var state = Self.traceFields(connectionState)
        state["epoch"] = String(epoch)
        state["history"] = projection.map { String($0.history.prefix(8)) } ?? "none"
        state["seq"] = projection.map { String($0.seq) } ?? "none"
        state["computers"] = String(projection?.computers.count ?? 0)
        state["secrets"] = String(projection?.secrets.count ?? 0)
        state["pending"] = String(actions.underWay.count)
        state["activeView"] = Self.traceName(activeView)
        state["overviewMode"] = overviewMode.rawValue
        return state
    }

    private static func traceFields(_ s: ConnectionState) -> [String: String] {
        switch s {
        case .disconnected(let error):
            var fields = ["state": "disconnected"]
            if let error { fields["error"] = traceCode(error) }
            return fields
        case .syncing: return ["state": "syncing"]
        case .live: return ["state": "live"]
        case .resyncing(let reason): return ["state": "resyncing", "reason": "\(reason)"]
        }
    }

    /// The name of an error's code, without the text it came with.
    private static func traceCode(_ error: RavineError) -> String {
        switch error {
        case .failed(let code, _): "\(code)"
        case .decodingFailed: "decodingFailed"
        case .unsupportedVersion: "unsupportedVersion"
        }
    }

    private static func traceName(_ view: ActiveView) -> String {
        switch view {
        case .overview: "overview"
        case .computer(let id): "computer:\(id)"
        }
    }

    /// `more` is built only when the store's events are traced. An action is named by its kind
    /// and the computer its key names, never by a value it carries.
    private func traceAction(
        _ name: String, _ id: ActionID?, _ kind: UserAction.Kind, _ key: ActionKey,
        _ more: @autoclosure () -> [String: String] = [:]
    ) {
        tracer?.record(category: .store, name: name, fields: {
            var fields = more()
            fields["kind"] = kind.rawValue
            if let id { fields["action"] = String(id.value) }
            if let c = key.computer { fields["computer"] = String(c) }
            return fields
        }())
    }

    // -----------------------------------------------------------------------------------------
    // Tasks
    // -----------------------------------------------------------------------------------------

    /// Runs `op` in a task the store waits for in `stop()`, and returns its result.
    private func tracked<T: Sendable>(_ op: @escaping @MainActor () async -> T) async -> T {
        let task = Task { @MainActor in await op() }
        let id = register(task)
        let value = await task.value
        tasks[id] = nil
        return value
    }

    /// Starts `op` in a task the store waits for in `stop()`, and returns the task.
    @discardableResult
    private func spawn(_ op: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let task = Task { @MainActor in await op() }
        let id = register(task)
        Task { @MainActor [weak self] in
            await task.value
            self?.tasks[id] = nil
        }
        return task
    }

    private func register<T: Sendable>(_ task: Task<T, Never>) -> UInt64 {
        let id = nextTaskId
        nextTaskId += 1
        tasks[id] = Task { _ = await task.value }
        return id
    }

    // -----------------------------------------------------------------------------------------
    // States from the engine
    // -----------------------------------------------------------------------------------------

    private func markDisconnected(_ error: RavineError?) {
        epoch += 1
        setPhase(.disconnected(lastError: error))
        abandonAll()
    }

    /// A state that replaces the one shown, on connection `c`: a connection's first, or one
    /// read again.
    private func commitWhole(_ snapshot: RavineProjection, on c: EngineConnection, status: EngineStatus? = nil) {
        if projection?.history != snapshot.history {
            wipeHistory(for: snapshot.history)
        } else if let p = projection {
            // The events between the two states were not delivered one by one.
            if snapshot.seq > p.seq { liveEventsSkipped = true }
            forgetLastEnds(changedFrom: p, to: snapshot)
        }
        if let status { fleetRecorderStatus = status }
        show(snapshot)
        setPhase(.live(c))
        settleActions()
        projectionChanged()
        for computer in snapshot.computers {
            refresh(.checkpoints(computer.id))
            refresh(.records(computer.id))
            // The events that changed its hosts may be among those not delivered one by one:
            // a list a view asked for is read again with the state.
            if hostsByComputer[computer.id] != nil { refresh(.hosts(computer.id)) }
        }
        refresh(.engineRecord)
    }

    /// Forgets how the last action ended on each key whose thing `next` changed from `previous`,
    /// in the same history: what the end said may no longer hold. Runs before the actions are
    /// settled on `next`, so an end `next` itself writes stays.
    private func forgetLastEnds(changedFrom previous: RavineProjection, to next: RavineProjection) {
        func attached(_ p: RavineProjection, _ s: UInt64, _ c: UInt64) -> Bool {
            p.attachments.contains { $0.secret == s && $0.computer == c }
        }
        func portOpen(_ p: RavineProjection, _ c: UInt64, _ guest: UInt16) -> Bool {
            p.ports.contains { $0.computer == c && $0.guestPort == guest }
        }
        actions.forgetLastEnds { key in
            switch key {
            case .computer(let c):
                previous.computer(c)?.state != next.computer(c)?.state
            case .networkMode(let c):
                previous.computer(c)?.networkMode != next.computer(c)?.networkMode
            case .host(let c, let host):
                previous.computer(c)?.hosts.contains(host) != next.computer(c)?.hosts.contains(host)
            case .attachment(let s, let c):
                attached(previous, s, c) != attached(next, s, c)
            case .secret(let s):
                previous.secrets.contains { $0.id == s } != next.secrets.contains { $0.id == s }
            case .link(let l):
                previous.links.contains { $0.id == l } != next.links.contains { $0.id == l }
            case .port(let p):
                previous.ports.first { $0.id == p } != next.ports.first { $0.id == p }
            case .newPort(let c, let guest):
                portOpen(previous, c, guest) != portOpen(next, c, guest)
            case .portGrant(let c, let first, let last):
                previous.portGrants.contains(PortRange(computer: c, first: first, last: last))
                    != next.portGrants.contains(PortRange(computer: c, first: first, last: last))
            case .newComputer(let name):
                previous.computers.contains { $0.name == name } != next.computers.contains { $0.name == name }
            case .newSecret(let name):
                previous.secrets.contains { $0.name == name } != next.secrets.contains { $0.name == name }
            case .askUnlisted(let c):
                previous.computer(c)?.askUnlisted != next.computer(c)?.askUnlisted
            case .askLine(let c, let line):
                previous.askLines.first { $0.computer == c && $0.line == line }
                    != next.askLines.first { $0.computer == c && $0.line == line }
            case .extensionOn(let c, let id):
                previous.extensions.first { $0.computer == c && $0.id == id }
                    != next.extensions.first { $0.computer == c && $0.id == id }
            case .extension(let id):
                previous.extensions.contains { $0.id == id } != next.extensions.contains { $0.id == id }
            case .service(let c, let port):
                previous.computer(c)?.services.first { $0.port == port } != next.computer(c)?.services.first { $0.port == port }
            case .serviceRule(let c, let id):
                previous.rules.first { $0.computer == c && $0.rule.id == id } != next.rules.first { $0.computer == c && $0.rule.id == id }
            }
        }
    }

    /// Takes how operations ended from `events` of the history shown.
    private func noteOperations(_ events: [EventRecord]) {
        for record in events {
            switch record.event {
            case .operationFinished(let op, let outcome, _):
                completedOpsInHistory.record(op, outcome)
            case .operationStarted(let started):
                if started.kind == .importFiles, let c = started.computer { importsByComputer[c] = .copying(op: started.op) }
            case .filesImported(let e):
                importsByComputer[e.computer] = .ended(e)
            case .sessionRegistered, .sessionEvicted, .callRefused, .computerAdded, .computerState,
                 .computerDropped, .computerCheckpoint, .networkMode, .hostAllowed, .hostRevoked, .hostRead, .hostUnread,
                 .secretAdded, .secretHost, .secretAttached, .secretDetached, .secretDeleted, .linkRequested, .linkResolved,
                 .portOpening, .portState, .portClosed, .computerEpochs, .ruleAdded, .ruleRemoved, .askUnlisted, .askLine,
                 .askLineClosed, .extensionRow, .extensionRowRemoved, .serviceGranted, .serviceRevoked, .listenersChanged, .portGranted, .portRevoked:
                break
            }
        }
    }

    /// What depends on the projection: names, tabs, navigation, caches, History.
    private func projectionChanged() {
        guard let p = projection else { return }
        for c in p.computers { observedComputerNames[c.id] = c.name }
        syncPeerTabs()
        let present = Set(p.computers.map(\.id))
        if case .computer(let id) = activeView, !present.contains(id) { activeView = .overview }
        pruneComputers(keeping: present)
        syncImports(p)
        updateFleetSummary()
        rebuildHistory()
        syncBaseImagePolling()
    }

    /// Puts away the line of a computer's import that ended; one under way stays.
    public func dismissImport(computer c: UInt64) {
        switch importsByComputer[c] {
        case .ended?, .unseen?: importsByComputer[c] = nil
        default: break
        }
    }

    /// Keeps each computer's import status to the state shown: an import the state shows under
    /// way is copying, and one said to copy whose operation is gone with no end told (a resync
    /// skipped its events) becomes unseen: its result is not known, and it is no longer shown
    /// copying for ever.
    private func syncImports(_ p: RavineProjection) {
        let running = Set(p.operations.filter { $0.kind == .importFiles }.map(\.id))
        for op in p.operations where op.kind == .importFiles {
            guard let c = op.computer else { continue }
            if importsByComputer[c] != .copying(op: op.id) { importsByComputer[c] = .copying(op: op.id) }
        }
        for (c, status) in importsByComputer {
            if case .copying(let op) = status, !running.contains(op) { importsByComputer[c] = .unseen }
        }
    }

    /// Drops what was read of computers that are gone, and every read of them under way. Their
    /// History stays, and so do the records of gone computers a present one was forked from, at
    /// any depth: a receipt that starts on one of them is cut from its record.
    private func pruneComputers(keeping present: Set<UInt64>) {
        func keep<V>(_ d: inout [UInt64: V], _ kept: Set<UInt64> = present) {
            if d.keys.contains(where: { !kept.contains($0) }) { d = d.filter { kept.contains($0.key) } }
        }
        let recordsKept = present.union(ancestorsOfPresent(present))
        for id in Array(feeds.keys) where !present.contains(id) {
            feeds[id]?.setVerifyFailure(nil)
            if !recordsKept.contains(id) {
                feeds.removeValue(forKey: id)?.clearRecord()
            }
        }
        drop(&checkpointsByComputer) { !present.contains($0) }
        drop(&recordsByComputer) { !recordsKept.contains($0) }
        keep(&recordVersionByComputer, recordsKept)
        drop(&recordVerifyByComputer) { !present.contains($0) }
        drop(&recordHeadByComputer) { !present.contains($0) }
        drop(&opinionsByComputer) { !present.contains($0) }
        drop(&hostsByComputer) { !present.contains($0) }
        drop(&sshInfoByComputer) { !present.contains($0) }
        keep(&scopeByComputer)
        keep(&lensByComputer)
        keep(&importsByComputer)
        drop(&receiptsByQuery) { !present.contains($0.computer) }
        drop(&extensionInspects) { key in key.computer.map { !present.contains($0) } ?? false }
        drop(&panelViews) { !present.contains($0.computer) }
        if diffCache.keys.contains(where: { !present.contains($0.computer) }) {
            retire(diffCache.removeAll { !present.contains($0.computer) })
        }
        func gone(_ key: ReceiptKey) -> Bool {
            if case .between(let c, _, _) = key { return !present.contains(c) }
            return false
        }
        if receiptDetailCache.keys.contains(where: gone) {
            retire(receiptDetailCache.removeAll(where: gone))
        }
    }

    /// Removes the entries of `d` whose key `gone` names, and drops every read of them.
    private func drop<K: Hashable, V>(_ d: inout [K: LoadState<V>], where gone: (K) -> Bool) {
        guard d.keys.contains(where: gone) else { return }
        var kept: [K: LoadState<V>] = [:]
        var dropped: [ReadNumber] = []
        for (key, var state) in d {
            if gone(key) { dropped += state.abandon() } else { kept[key] = state }
        }
        d = kept
        resume(dropped, kept: false)
    }

    /// Drops every read of entries removed from a cache.
    private func retire<V>(_ removed: [LoadState<V>]) {
        var dropped: [ReadNumber] = []
        for var state in removed { dropped += state.abandon() }
        resume(dropped, kept: false)
    }

    /// The computers present ones were forked from, at any depth, as the state shown names
    /// them and, for one that is gone, as its record held names its own source.
    private func ancestorsOfPresent(_ present: Set<UInt64>) -> Set<UInt64> {
        var found = Set<UInt64>()
        for start in present {
            var current = projection?.computer(start)?.parentComputer
            while let c = current, !present.contains(c), found.insert(c).inserted {
                guard case .fork(let parent, _) = ReceiptCut.origin(of: c, store: self) else { break }
                current = parent
            }
        }
        return found
    }

    /// A new history: nothing read in the old one holds in it, and no read of it goes on.
    private func wipeHistory(for history: String) {
        abandonAll()
        // An action under way in the old history never ends there: its outcome is not known.
        // The keys of the old history name other things in the new one.
        endEveryAction(newHistory: true)
        for feed in feeds.values {
            feed.setVerifyFailure(nil)
            feed.clearRecord()
        }
        // A computer number in the next snapshot can keep its empty feed so its existing
        // observers also see the first read of the new history. Pruning retires the rest.
        fleetRecorderStatus = nil
        checkpointsByComputer = [:]
        recordsByComputer = [:]
        recordVersionByComputer = [:]
        engineRecord = .idle
        recordVerifyByComputer = [:]
        recordHeadByComputer = [:]
        opinionsByComputer = [:]
        hostsByComputer = [:]
        sshInfoByComputer = [:]
        receiptsByQuery = [:]
        receiptDetailCache.removeAll()
        diffCache.removeAll()
        // Where extensions are installed, and what a panel folds, belong to the old history.
        extensionList = .idle
        extensionInspects = [:]
        trafficPanels = .idle
        panelViews = [:]
        if extensionImport != .importing { extensionImport = .idle }
        completedOpsInHistory = CompletedOps()
        importsByComputer = [:]
        observedComputerNames = [:]
        historyComputerNames = [:]
        historyEntries = []
        historyGeneration += 1
        liveEvents = []
        liveEventsSkipped = false
        historyLacksEvents = false
        recordItemsByComputer = [:]
        engineRecordItems = []
        engineStatus = .idle
        scopeByComputer = [:]
        lensByComputer = [:]
        historyFilter = nil
        historyComputers = []
        activeView = .overview
        peerTabOrder = savedPeerTabOrder(history)
    }

    /// Drops every read under way or asked, of every entry: none of their answers will be
    /// kept, and every one waiting on them is told at once. Values read stay.
    private func abandonAll() {
        func idle<K: Hashable, V>(_ d: inout [K: LoadState<V>]) {
            guard d.values.contains(where: \.isLoading) else { return }
            for key in Array(d.keys) { _ = d[key]?.abandon() }
        }
        if engineStatus.isLoading { _ = engineStatus.abandon() }
        if engineRecord.isLoading { _ = engineRecord.abandon() }
        idle(&checkpointsByComputer)
        idle(&recordsByComputer)
        idle(&recordVerifyByComputer)
        idle(&recordHeadByComputer)
        idle(&opinionsByComputer)
        idle(&hostsByComputer)
        idle(&sshInfoByComputer)
        idle(&receiptsByQuery)
        if extensionList.isLoading { _ = extensionList.abandon() }
        idle(&extensionInspects)
        if trafficPanels.isLoading { _ = trafficPanels.abandon() }
        idle(&panelViews)
        if receiptDetailCache.keys.contains(where: { receiptDetailCache.peek($0)?.isLoading == true }) {
            receiptDetailCache.modifyAll { _ = $0.abandon() }
        }
        if diffCache.keys.contains(where: { diffCache.peek($0)?.isLoading == true }) {
            diffCache.modifyAll { _ = $0.abandon() }
        }
        // No read is under way any more: whoever still waits waits on a read dropped.
        let waiting = readWaiters
        readWaiters = [:]
        for continuation in waiting.values.joined() { continuation.resume(returning: false) }
    }

    // -----------------------------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------------------------

    /// Why `submit` would send nothing on `key` now: no connection is live, or an action is
    /// under way on it. Nil when it would send.
    public func blocked(_ key: ActionKey) -> NotStarted? {
        guard case .live = phase, projection != nil else { return .notConnected }
        if let existing = actions[key] { return .alreadyUnderWay(existing.id) }
        return nil
    }

    /// Whether computer `id` is held: an action is under way on it, an operation holds it, or
    /// it is between two states.
    public func computerIsHeld(_ id: UInt64) -> Bool {
        if actions[.computer(id)] != nil { return true }
        guard let computer = projection?.computer(id) else { return false }
        return computer.op != nil || Self.isBetweenStates(computer.state)
    }

    private static func isBetweenStates(_ state: ComputerState) -> Bool {
        switch state {
        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring: true
        // Not observed stays so until something is seen: a stop may be asked of it.
        case .running, .paused, .stopped, .notObserved: false
        }
    }

    /// Sends `action` to the engine, or says why it sends nothing. In one main-actor turn, with
    /// no suspension, it checks that a connection is live and that no action is under way on
    /// the action's key, records the action as under way and puts its call in the connection's
    /// queue: two submits of one key in one turn start one call. The state shown does not
    /// change here: the action is under way until the state shows its end.
    ///
    /// `history` is the history the view that asked for it was drawn in. The connection is the
    /// one of the history shown, so an action that names something by its number
    /// (`UserAction.namesByNumber`) is sent only while the store shows that history: in another,
    /// the same number names another thing.
    ///
    /// When it sends nothing because no connection is live, or because of the history, it says
    /// so in a notice; an action under way on the key, or a secret's value another queued call
    /// holds, is the views' to show.
    @discardableResult
    public func submit(_ action: UserAction, history shownIn: String? = nil) -> Submission {
        let kind = action.kind
        let key = action.key
        // A secret's value is wiped on every way out: here when nothing is sent, and by the
        // call's job once its call returned when it is, or when a queued call holds the same
        // value.
        let secret = action.secretValue.map(ObjectIdentifier.init)
        var queued = false
        defer { if !queued, secret.flatMap({ secretOwners[$0] }) == nil { action.discard() } }
        if action.namesByNumber, let shownIn, shownIn != projection?.history {
            traceAction("store.action.unsent", nil, kind, key, ["reason": "otherHistory"])
            toasts.push(.warning, UserText.otherHistory)
            return .notStarted(.otherHistory)
        }
        guard case .live(let c) = phase, projection != nil else {
            traceAction("store.action.unsent", nil, kind, key, ["reason": "notConnected"])
            toasts.push(.warning, UserText.notConnectedForAction)
            return .notStarted(.notConnected)
        }
        if let existing = actions[key] {
            traceAction("store.action.unsent", nil, kind, key, ["reason": "alreadyUnderWay"])
            return .notStarted(.alreadyUnderWay(existing.id))
        }
        if let secret, let held = secretOwners[secret] {
            // Another action's queued call holds this value, and wipes it once it returned.
            traceAction("store.action.unsent", nil, kind, key, ["reason": "secretHeld"])
            return .notStarted(.secretValueInUse(held.owner))
        }
        lastActionId += 1
        let id = ActionID(value: lastActionId)
        let intent: GhostIntent?
        if case .closePort(let port) = action {
            intent = action.ghostIntent(closingGuestPort: projection?.ports.first { $0.id == port }?.guestPort)
        } else {
            intent = action.ghostIntent
        }
        actions.start(ActionUnderWay(id: id, key: key, kind: kind, connectionId: c.id, phase: .sending, intent: intent))
        syncBaseImagePolling()
        traceAction("store.action.start", id, kind, key)
        let client = c.client
        let call = c.calls.enqueue(.action) { () throws(RavineError) -> ActionAnswer in
            defer { action.discard() }
            // Once the engine has another history than the one the handle opened on, the library
            // carries out no call of it there: each fails with `historyChanged`, or
            // `outcomeUnknown` when it was already sent.
            let accepted = try action.call(on: client)
            // The engine's event number right after the acceptance, on the same handle: a state
            // at it or later holds what the call did. Nil when it cannot be read.
            let reaching = (try? client.engineStatus())?.eventSeq
            return ActionAnswer(accepted: accepted, reaching: reaching)
        }
        queued = true
        if let secret, let value = action.secretValue { secretOwners[secret] = (id, value) }
        let connection = c.id
        spawn {
            let answer = await call.value
            // The call wiped the value: it is no one's now.
            if let secret { self.secretOwners[secret] = nil }
            self.callReturned(id, answer, connection: connection)
        }
        return .started(id)
    }

    /// Sends `steps` one at a time, in order: each once the one before it ended done, never two
    /// at once. A step the store does not send, or that ends otherwise, stops the sequence, and
    /// no step after it is sent. Each step is sent as `submit` sends it, in history `shownIn`.
    @discardableResult
    public func submitInOrder(_ steps: [UserAction], history shownIn: String? = nil) -> SequenceID {
        lastSequenceId += 1
        let id = SequenceID(value: lastSequenceId)
        guard let first = steps.first else {
            keep(ActionSequence(id: id, kinds: [], keys: [], phase: .done))
            return id
        }
        let phase: ActionSequence.Phase = switch submit(first, history: shownIn) {
        case .started(let action): .running(step: 0, action: action)
        case .notStarted(let why): .stopped(step: 0, .notStarted(why))
        }
        keep(ActionSequence(id: id, kinds: steps.map(\.kind), keys: steps.map(\.key), phase: phase))
        let rest = Array(steps.dropFirst())
        if case .running = phase {
            sequenceSteps[id] = SequenceSteps(history: shownIn, rest: rest)
        } else {
            for step in rest { step.discard() }
        }
        return id
    }

    /// Attaches `secret` to `computer` under `envVar`, after allowing and reading the secret's
    /// hosts the person ticked (`AttachNeeds.steps`), one step at a time. The attach is checked
    /// first as the engine checks it, in the state shown: when the engine would refuse it,
    /// nothing is sent, not even what was ticked, and the sequence stops at its first step.
    @discardableResult
    public func submitAttach(
        secret: UInt64, computer: UInt64, envVar: String, allow: Bool, read: Bool, history shownIn: String? = nil
    ) -> SequenceID {
        let attach = UserAction.attachSecret(secret: secret, computer: computer, envVar: envVar)
        // Another history, or no state yet: `submit` says why when it refuses the attach.
        guard let projection, shownIn == nil || shownIn == projection.history else {
            return submitInOrder([attach], history: shownIn)
        }
        let why: NotStarted?
        if let existing = actions[attach.key] {
            why = .alreadyUnderWay(existing.id)
        } else {
            why = AttachNeeds.refusal(secret: secret, computer: computer, envVar: envVar, in: projection).map {
                .attachRefused($0)
            }
        }
        if let why {
            lastSequenceId += 1
            let id = SequenceID(value: lastSequenceId)
            traceAction("store.action.unsent", nil, attach.kind, attach.key, ["reason": "attachRefused"])
            keep(ActionSequence(id: id, kinds: [attach.kind], keys: [attach.key], phase: .stopped(step: 0, .notStarted(why))))
            return id
        }
        // `refusal` found both rows; without them only the attach is sent, for the engine to refuse.
        guard let row = projection.computer(computer), let secretRow = projection.secrets.first(where: { $0.id == secret })
        else { return submitInOrder([attach], history: shownIn) }
        let needs = AttachNeeds(secret: secretRow, computer: row)
        return submitInOrder(
            needs.steps(secret: secret, computer: computer, envVar: envVar, allow: allow, read: read), history: shownIn)
    }

    /// Opens what previewing `guestPort` of `computer` needs, one step at a time: a forward of the
    /// port when none is there, then the computer's preview proxy when it has none
    /// (`PortPreview.steps`). Done at once when both are there.
    @discardableResult
    public func submitPreview(computer: UInt64, guestPort: UInt16, history shownIn: String? = nil) -> SequenceID {
        // Another history, or no state yet: `submit` says why when it refuses the forward.
        guard let projection, shownIn == nil || shownIn == projection.history else {
            return submitInOrder([.openPort(computer: computer, guestPort: guestPort, kind: .forward)], history: shownIn)
        }
        return submitInOrder(PortPreview.steps(computer: computer, guestPort: guestPort, in: projection), history: shownIn)
    }

    /// Whether what previewing `guestPort` of `computer` needs is opening or closing now
    /// (`PortPreview.isBusy`): a preview asked for meanwhile would find nothing to show, so the
    /// view shows it under way and takes no click.
    public func previewIsBusy(computer: UInt64, guestPort: UInt16) -> Bool {
        guard let projection else { return false }
        return PortPreview.isBusy(computer: computer, guestPort: guestPort, in: projection, actions: actions)
    }

    private func keep(_ sequence: ActionSequence) {
        sequences[sequence.id] = sequence
        guard sequences.count > Self.sequenceCapacity else { return }
        // The oldest that is not under way goes first; one under way is kept until it ends.
        if let oldest = sequences.values.filter({ !$0.isBusy }).map(\.id).min() { sequences[oldest] = nil }
    }

    /// Moves on the sequence whose step under way is the action that `ended`.
    private func sequenceStepEnded(_ ended: ActionEnded) {
        guard let sequence = sequences.values.first(where: {
            if case .running(_, let action) = $0.phase { return action == ended.id }
            return false
        }), case .running(let step, _) = sequence.phase else { return }
        let id = sequence.id
        guard case .done = ended.end else {
            sequences[id]?.phase = .stopped(step: step, .ended(ended.end))
            for rest in sequenceSteps.removeValue(forKey: id)?.rest ?? [] { rest.discard() }
            return
        }
        guard var steps = sequenceSteps[id], !steps.rest.isEmpty else {
            sequences[id]?.phase = .done
            sequenceSteps[id] = nil
            return
        }
        let next = steps.rest.removeFirst()
        switch submit(next, history: steps.history) {
        case .started(let action):
            sequences[id]?.phase = .running(step: step + 1, action: action)
            sequenceSteps[id] = steps
        case .notStarted(let why):
            sequences[id]?.phase = .stopped(step: step + 1, .notStarted(why))
            for rest in steps.rest { rest.discard() }
            sequenceSteps[id] = nil
        }
    }

    /// Sends a revert from History, only if the engine still has the history it was offered in.
    @discardableResult
    public func submitRevert(_ revert: HistoryRevertAction) -> Submission {
        guard projection?.history == revert.history else {
            traceAction("store.action.unsent", nil, revert.action.kind, revert.action.key, ["reason": "otherHistory"])
            toasts.push(.warning, UserText.otherHistory)
            return .notStarted(.otherHistory)
        }
        return submit(revert.action, history: revert.history)
    }

    private struct ActionAnswer: Sendable {
        let accepted: RavineAcceptedResult
        /// The engine's event number read right after the acceptance; nil when it could not be.
        let reaching: UInt64?
    }

    /// The call of action `id`, sent on connection `connection`, returned `answer`.
    private func callReturned(_ id: ActionID, _ answer: Result<ActionAnswer, RavineError>, connection: UInt64) {
        // An action no longer under way ended without its answer, in a new history: dropped.
        guard case .underWay(let action) = actions[id], action.phase == .sending else { return }
        if tracer?.isEnabled == true {
            let fields: [String: String] = switch answer {
            case .success(let a): [
                "answer": "accepted", "op": a.accepted.op.map { String($0) } ?? "none",
                "reaching": a.reaching.map { String($0) } ?? "none",
            ]
            case .failure(let e): ["answer": "failed", "error": Self.traceCode(e)]
            }
            traceAction("store.action.answer", id, action.kind, action.key, fields)
        }
        switch answer {
        case .success(let a):
            let accepted = a.accepted
            if let op = accepted.op, !accepted.isUnchanged {
                actions.move(id, to: .waitingOp(op, accepted: accepted, reaching: a.reaching))
            } else {
                actions.move(id, to: .waitingState(accepted: accepted, reaching: a.reaching))
            }
            // With no event number, only the state of a connection opened after this one surely
            // holds the acceptance: this one is replaced while it is still the open one. A newer
            // one is never replaced: its state gives the number (`settleActions`).
            if a.reaching == nil { replaceConnection(connection, reason: .reconnected) }
        case .failure(let error) where error.code == .historyChanged:
            // The library refused the call before sending it: the engine has a new history, and
            // nothing was changed. The connection is of the old one: it is replaced at once.
            end(id, .refused(error))
            replaceConnection(connection, reason: .historyMismatch)
        case .failure(let error) where Self.outcomeIsUnknown(error):
            guard session.isRunning else {
                // The session stopped, its close lost the answer: no state of it will say what
                // happened, and nothing is read again. The action ends here, told once.
                end(id, .unknown)
                break
            }
            // Only the state of a connection opened after this answer can say what happened: one
            // already open, even a replacement, may have read its state before the call landed.
            let lostAfter = max(connection, session.highestConnectionId)
            actions.move(id, to: .unknownOutcome(lostAfter: lostAfter))
            toasts.push(.warning, UserText.outcomeUnknown(error))
            if let active = session.activeConnectionId, active <= lostAfter {
                replaceConnection(active, reason: .outcomeUnknown)
            }
        case .failure(let error):
            // Refused, by the engine or by the library before anything was sent: nothing was
            // changed. A call that waited behind the close of its connection gets
            // `handleClosed`: the connection that replaced the closed one stays.
            end(id, .refused(error))
        }
        settleActions()
    }

    /// Ends what the state shown now settles, and gives an event number to an action accepted
    /// without one once a connection opened after its call's is live. Runs after every state
    /// shown and every call's answer.
    private func settleActions() {
        guard !actions.isEmpty else { return }
        let live: UInt64? = if case .live(let c) = phase { c.id } else { nil }
        let seq = projection?.seq
        let running = Set(projection?.operations.map(\.id) ?? [])
        for action in actions.underWay {
            // The state of a connection opened after the call's holds its acceptance: the
            // library accepts a call only for a reply read before its handle was closed, and the
            // session closes a connection before it opens the next.
            let fromLater = live.map { $0 > action.connectionId } == true ? seq : nil
            switch action.phase {
            case .sending:
                break
            case .unknownOutcome(let lostAfter):
                if let live, live > lostAfter { end(action.id, .unknown) }
            case .waitingState(let accepted, let reaching):
                guard let r = reaching ?? fromLater else { continue }
                if reaching == nil { actions.move(action.id, to: .waitingState(accepted: accepted, reaching: r)) }
                if let seq, seq >= r { end(action.id, .done(accepted)) }
            case .waitingOp(let op, let accepted, let reaching):
                if let outcome = completedOpsInHistory[op] {
                    switch outcome {
                    case .done: end(action.id, .done(accepted))
                    case .failed(let code): end(action.id, .failed(code))
                    }
                    continue
                }
                guard let r = reaching ?? fromLater else { continue }
                if reaching == nil { actions.move(action.id, to: .waitingOp(op, accepted: accepted, reaching: r)) }
                // Not running in a state that holds its start: it ended, in events the store was
                // not handed one by one. How is not known.
                if let seq, seq >= r, !running.contains(op) { end(action.id, .unknown) }
            }
        }
    }

    /// Ends action `id` as `end`, if it is under way.
    private func end(_ id: ActionID, _ end: ActionEnd) {
        guard case .underWay(let action) = actions[id], let ended = actions.end(id, end) else { return }
        syncBaseImagePolling()
        // A removed extension leaves the list, and its panels with it, whether or not a computer
        // had a row of it to send an event for.
        // What was read of it goes too: it is never read again (`unknown_extension`), and the same
        // id imported again never shows the old manifest's grants and files while it is read.
        if ended.kind == .removeExtension, case .done = ended.end {
            if case .extension(let id) = ended.key {
                drop(&extensionInspects) { $0.id == id }
                drop(&panelViews) { $0.extension == id }
            }
            refresh(.extensions)
            refresh(.trafficPanels)
        }
        if actionEnded(ended, from: action.phase) { toasts.push(.warning, UserText.unknownActionOutcome) }
        sequenceStepEnded(ended)
    }

    /// Ends every action under way `unknown`, oldest first: in a new history, or once the store
    /// stopped. One notice says so, for all of them.
    private func endEveryAction(newHistory: Bool) {
        // A new history forgets every key's last end even when nothing is under way.
        let phases = Dictionary(uniqueKeysWithValues: actions.underWay.map { ($0.id, $0.phase) })
        let ended = newHistory ? actions.newHistory() : actions.endAll(.unknown)
        syncBaseImagePolling()
        var untold = false
        for e in ended {
            if let phase = phases[e.id], actionEnded(e, from: phase) { untold = true }
        }
        if untold { toasts.push(.warning, UserText.unknownActionOutcome) }
        // Each ended `unknown`: their sequences stop here, before anything else is sent.
        for e in ended { sequenceStepEnded(e) }
    }

    /// What the person is told of an end that came from `phase`: a secret's placeholder once
    /// the state shown holds what the action made, or why it was not done. Returns true for an
    /// unknown end the person was not told of yet, which the caller says: one whose outcome
    /// became unknown was told then (`UserText.outcomeUnknown`).
    private func actionEnded(_ ended: ActionEnded, from phase: ActionPhase) -> Bool {
        traceAction("store.action.end", ended.id, ended.kind, ended.key, ["end": Self.traceName(ended.end)])
        switch ended.end {
        case .done(let accepted):
            if let details = accepted.secretDetails, let placeholder = details.placeholder,
               shows(madeBy: ended.kind, accepted)
            {
                toasts.push(
                    .success, UserText.placeholderReady(name: details.secretName),
                    detail: ToastItem.CopyableDetail(title: "Placeholder", text: placeholder))
            }
        case .refused(let error):
            let notSent = error.code == .handleClosed || error.code == .historyChanged
            toasts.push(notSent ? .warning : .error, ended.end.text ?? error.userMessage)
        case .failed(let code):
            let diagnostic: String? = if ended.kind == .setUpComputer,
                                         code == .driverFailed,
                                         let dir = dataDirectory,
                                         let status = BaseImageStatus.read(dataDirectory: dir)
            {
                status.failureDiagnostic
            } else {
                nil
            }
            toasts.push(.error, diagnostic ?? ended.end.text ?? UserText.operationFailed(code))
        case .unknown:
            if case .unknownOutcome = phase { return false }
            return true
        }
        return false
    }

    /// Whether the state shown still holds the secret, or the attachment, an accepted call
    /// made: another client may have deleted or detached it before the state showed the call.
    private func shows(madeBy kind: UserAction.Kind, _ accepted: RavineAcceptedResult) -> Bool {
        guard let p = projection, let secret = accepted.secret else { return false }
        if kind == .attachSecret {
            return p.attachments.contains { $0.secret == secret && $0.computer == accepted.computer }
        }
        return p.secrets.contains { $0.id == secret }
    }

    private static func traceName(_ end: ActionEnd) -> String {
        switch end {
        case .done: "done"
        case .refused: "refused"
        case .failed: "failed"
        case .unknown: "unknown"
        }
    }

    /// Has the session replace connection `id` at once, if it is still the open one. When it is
    /// the one shown, nothing more is taken from it, and every read on it is dropped.
    private func replaceConnection(_ id: UInt64, reason: ResyncReason) {
        guard session.restartConnection(ifCurrent: id, reason: reason), id == phase.connection?.id else { return }
        epoch += 1
        setPhase(.resyncing(nil, reason: reason))
        abandonAll()
    }

    /// Whether the call may have been carried out though its answer did not say so: the
    /// engine's own refusals and the library's refusals made before anything was sent say it
    /// was not. Every code is named here, so a new one is classed when it is added; a code
    /// this build does not know may be anything, so it counts as unknown.
    nonisolated static func outcomeIsUnknown(_ error: RavineError) -> Bool {
        switch error {
        // The answer came and could not be read: what it said is not known.
        case .decodingFailed, .unsupportedVersion: return true
        case .failed(let code, _):
            switch code {
            // Said by the library once the request may have left whole (`client.zig`,
            // `noteUnresolved`): sent and not answered, the connection lost after sending,
            // or the reply not read.
            case .outcomeUnknown, .engineUnreachable, .sessionEvicted, .invalidHandle, .protocolViolation,
                 .outOfMemory, .versionUnsupported, .unauthenticated, .socketPathTooLong:
                return true
            // The engine's answer to the call: it refused it, and changed nothing. A driver's
            // failure or a write that failed is a refusal too when it is the call's answer; an
            // operation that ends with one says so in `operationFinished`.
            case .invalidInput, .numberTooLow, .contentDiffers, .sourceFull, .tableFull, .recordBehind, .notAllowed,
                 .diskTooSmall, .unknownComputer, .invalidState, .operationUnderWay, .computerRunning, .invalidHost,
                 .duplicateSecretName, .emptyHosts, .unknownSecret, .unknownCheckpoint, .unknownLink, .portBusy,
                 .expired, .unknownPort, .notSupportedInMvp, .unknownReceipt, .writeFailed, .stateDamaged, .logDamaged,
                 .driverFailed, .changedSinceShown, .unknownExtension, .shippedWithRavine, .extensionEnabled,
                 .manifestRefused, .alreadyImported, .extensionInstalled, .extensionNotInstalled, .unknownPanel,
                 .panelRefused, .ruleIdTaken, .sourceUnreadable, .destinationExists, .importTooLarge, .sourceChanged,
                 .guestDiskFull, .nothingToImport, .invalidPort, .serviceGranted, .unknownService, .onceOnly, .portGrantOverlaps, .unknownPortGrant:
                return false
            // The library refused the call before sending anything.
            case .handleClosed, .invalidArgument, .notInitialized, .alreadyInitialized, .leftOpen, .invalidBuffer,
                 .historyChanged:
                return false
            case .unknown:
                return true
            }
        }
    }

    /// Whether a read failed because its connection is gone or of another history, not because
    /// of what it asked: its answer says nothing, and the connection is replaced. Every other
    /// failure is the read's own answer (`M2`), shown as its error.
    nonisolated static func readLostItsConnection(_ error: RavineError) -> Bool {
        switch error {
        case .decodingFailed, .unsupportedVersion: return false
        case .failed(let code, _):
            switch code {
            case .historyChanged, .handleClosed, .engineUnreachable, .sessionEvicted, .invalidHandle, .outcomeUnknown:
                return true
            // A read meets these only when its connection dropped and the library could not open
            // it again (`ReadClient.reconnect` in `engine/src/client/client.zig`): the handle no
            // longer reaches the engine. The new connection is opened by the session, which waits
            // out its backoff after an open that fails the same way, so this never spins.
            case .versionUnsupported, .unauthenticated, .socketPathTooLong:
                return true
            // `protocolViolation` and `outOfMemory` end the connection too, but the library opens
            // it again on the next call of the same handle: they are the read's own answer.
            case .invalidInput, .numberTooLow, .contentDiffers, .sourceFull, .tableFull, .recordBehind, .notAllowed,
                 .diskTooSmall, .unknownComputer, .invalidState, .operationUnderWay, .computerRunning, .invalidHost,
                 .duplicateSecretName, .emptyHosts, .unknownSecret, .unknownCheckpoint, .unknownLink, .portBusy,
                 .expired, .unknownPort, .notSupportedInMvp, .unknownReceipt, .writeFailed, .stateDamaged, .logDamaged,
                 .driverFailed, .changedSinceShown, .unknownExtension, .shippedWithRavine, .extensionEnabled,
                 .manifestRefused, .alreadyImported, .extensionInstalled, .extensionNotInstalled, .unknownPanel,
                 .panelRefused, .ruleIdTaken, .sourceUnreadable, .destinationExists, .importTooLarge, .sourceChanged,
                 .guestDiskFull, .nothingToImport, .invalidPort, .serviceGranted, .unknownService, .onceOnly, .portGrantOverlaps, .unknownPortGrant,
                 .invalidArgument, .outOfMemory, .notInitialized, .alreadyInitialized,
                 .leftOpen, .protocolViolation, .invalidBuffer, .unknown:
                return false
            }
        }
    }

    /// Why a connection a read found gone is replaced.
    private static func replacementReason(_ error: RavineError) -> ResyncReason {
        switch error.code {
        case .historyChanged: .historyMismatch
        case .sessionEvicted: .sessionEvicted
        default: .reconnected
        }
    }

    public func dismissToast(_ id: UInt64) {
        toasts.dismiss(id)
    }

    // -----------------------------------------------------------------------------------------
    // Reads
    // -----------------------------------------------------------------------------------------

    @discardableResult
    public func loadEngineStatus() async -> Bool { await read(.engineStatus) }

    @discardableResult
    public func loadCheckpoints(computer c: UInt64) async -> Bool { await read(.checkpoints(c)) }

    /// Reads a computer's record: the lines after the last one held, or all of it when `full`
    /// or when none is held. Lines are merged and decoded off the main actor. A whole read asked
    /// while another read of the record is under way is not undone by it: the read after it is
    /// whole (`FullReadNeverUndone`).
    @discardableResult
    public func loadRecords(computer c: UInt64, full: Bool = false) async -> Bool { await read(.records(c), full: full) }

    public func feed(_ computer: UInt64) -> ComputerFeed {
        if let feed = feeds[computer] { return feed }
        let feed = ComputerFeed(id: computer)
        feeds[computer] = feed
        return feed
    }

    public func refreshApertureClock(computer: UInt64, nowNs: Int64) {
        guard let feed = feeds[computer] else { return }
        updateApertureAlerts(feed) { feed.refreshClock(nowNs: nowNs) }
    }

    /// One cancellable pass over the fleet. A visible Overview or switcher may ask again.
    public func pollFleetRecords(activeOnly: Bool = true) async {
        guard case .live(let connection) = phase, fleetRecordFollower.begin() else { return }
        defer { fleetRecordFollower.end() }
        let computers = fleetSummary.computers.filter { !activeOnly || $0.state == .running }.map(\.id)
        await FleetRecordFollower.poll(computers) { id in
            guard case .live(let current) = phase, current.id == connection.id else { return false }
            guard let row = projection?.computer(id), !activeOnly || row.state == .running,
                  recordsByComputer[id]?.isLoading != true
            else { return true }
            _ = await loadRecords(computer: id)
            return true
        }
    }

    private func updateApertureAlerts(_ feed: ComputerFeed, _ update: () -> Void) {
        let previous = feed.aperture
        update()
        if previous.refusedCount != feed.aperture.refusedCount || previous.hasRecentGap != feed.aperture.hasRecentGap {
            updateFleetSummary()
        }
    }

    private func updateFleetSummary() {
        guard let projection else { return }
        let rows = Dictionary(uniqueKeysWithValues: projection.computers.map { ($0.id, $0) })
        let waiting = projection.links.reduce(into: [UInt64: Int]()) { $0[$1.computer, default: 0] += 1 }
        let computers = peerTabOrder.compactMap { id -> FleetComputerSummary? in
            guard let row = rows[id] else { return nil }
            let feed = feeds[id]
            return FleetComputerSummary(
                id: id, name: row.name, state: row.state, networkMode: row.networkMode,
                sshAlias: sshInfoByComputer[id]?.value?.sshAlias, waitingLinkCount: waiting[id, default: 0],
                recentRefusedCount: feed?.aperture.refusedCount ?? 0, hasRecentGap: feed?.aperture.hasRecentGap ?? false,
                hasVerifyFailure: feed?.verifyFailure != nil)
        }
        let lag = fleetRecorderStatus.map { $0.eventSeq - min($0.eventSeq, $0.recorderAckedSeq) }
        let next = FleetSummary(computers: computers, totalWaitingLinks: projection.links.count,
                                secretCount: projection.secrets.count,
                                recorderState: fleetRecorderStatus?.recorderState, recorderLag: lag)
        if fleetSummary != next { fleetSummary = next }
    }

    private func recordVerifySettled(_ result: Result<RecordVerify, RavineError>, computer: UInt64) {
        let feed = feed(computer)
        let hadFailure = feed.verifyFailure != nil
        feed.settleVerify(result)
        if hadFailure != (feed.verifyFailure != nil) { updateFleetSummary() }
    }

    /// Reads the engine's own record as `loadRecords` reads a computer's.
    @discardableResult
    public func loadEngineRecord(full: Bool = false) async -> Bool { await read(.engineRecord, full: full) }

    @discardableResult
    public func loadRecordHead(computer c: UInt64) async -> Bool { await read(.recordHead(c)) }

    @discardableResult
    public func verifyRecord(computer c: UInt64) async -> Bool { await read(.recordVerify(c)) }

    @discardableResult
    public func loadOpinions(computer c: UInt64) async -> Bool { await read(.opinions(c)) }

    @discardableResult
    public func loadHosts(computer c: UInt64) async -> Bool { await read(.hosts(c)) }

    @discardableResult
    public func loadSshInfo(computer c: UInt64) async -> Bool { await read(.sshInfo(c)) }

    @discardableResult
    public func loadReceipts(_ key: ReceiptQueryKey) async -> Bool { await read(.receipts(key)) }

    @discardableResult
    public func loadReceipt(_ key: ReceiptKey) async -> Bool { await read(.receipt(key)) }

    @discardableResult
    public func loadDiff(_ key: DiffKey) async -> Bool { await read(.diff(key)) }

    @discardableResult
    public func loadExtensions() async -> Bool { await read(.extensions) }

    @discardableResult
    public func loadExtensionInspect(id: String, computer: UInt64?) async -> Bool {
        await read(.extensionInspect(ExtensionInspectKey(id: id, computer: computer)))
    }

    @discardableResult
    public func loadTrafficPanels() async -> Bool { await read(.trafficPanels) }

    @discardableResult
    public func loadPanel(_ key: PanelKey) async -> Bool { await read(.panel(key)) }

    /// The inspection of `id` with what it would change on `computer`, if read.
    public func extensionInspect(id: String, computer: UInt64?) -> LoadState<ExtensionInspect>? {
        extensionInspects[ExtensionInspectKey(id: id, computer: computer)]
    }

    /// Imports a manifest's bytes. Importing changes no computer (`importing-changes-nothing`):
    /// the extension is kept, installed nowhere. A manifest the engine refuses comes back with
    /// its reason and the path to the part refused. Once kept, the list and the panels are read
    /// again.
    @discardableResult
    public func importExtension(manifest: Data) async -> ExtensionImportState {
        guard case .live(let c) = phase, projection != nil else {
            extensionImport = .failed(.failed(.engineUnreachable, message: ""))
            toasts.push(.warning, UserText.notConnectedForAction)
            return extensionImport
        }
        guard extensionImport != .importing else { return extensionImport }
        extensionImport = .importing
        let client = c.client
        let answer = await tracked {
            await c.calls.submit(.action) { () throws(RavineError) -> ExtensionImportResult in
                try client.extensionsImport(manifest: manifest)
            }
        }
        switch answer {
        case .success(.imported(let id, let digest)):
            extensionImport = .imported(id: id, digest: digest)
            refresh(.extensions)
            refresh(.trafficPanels)
        case .success(.refused(let refusal)):
            extensionImport = .refused(refusal)
        case .failure(let error):
            extensionImport = .failed(error)
            if Self.readLostItsConnection(error) { replaceConnection(c.id, reason: Self.replacementReason(error)) }
        }
        return extensionImport
    }

    /// Imports the manifest file at `url`, read off the main actor and never past the most the
    /// engine takes (`ManifestFile`). A file too large is refused as the engine refuses one; a
    /// file not read says why.
    @discardableResult
    public func importExtension(file url: URL) async -> ExtensionImportState {
        guard extensionImport != .importing else { return extensionImport }
        switch await ManifestFile.read(url) {
        case .success(let data):
            return await importExtension(manifest: data)
        case .failure(.tooLarge):
            extensionImport = .refused(ExtensionImportRefusal(code: .manifestRefused, reason: "tooLarge", field: ""))
        case .failure(.unreadable(let why)):
            extensionImport = .unreadable(why)
        }
        return extensionImport
    }

    /// The file picker could not hand over the file picked.
    public func noteImportUnreadable(_ why: String) {
        if extensionImport != .importing { extensionImport = .unreadable(why) }
    }

    /// A view shows panel `key` from now on: it is folded again as the record grows.
    public func panelShown(_ key: PanelKey) {
        shownPanels[key, default: 0] += 1
    }

    /// A view stopped showing panel `key`.
    public func panelHidden(_ key: PanelKey) {
        guard let n = shownPanels[key] else { return }
        shownPanels[key] = n > 1 ? n - 1 : nil
    }

    /// The panels of `computer` listed now are `keys`: what was read of any other is dropped, with
    /// its read, so a panel no longer listed, or of an extension no longer enabled there, is
    /// never read again.
    public func keepPanels(of computer: UInt64, _ keys: Set<PanelKey>) {
        drop(&panelViews) { $0.computer == computer && !keys.contains($0) }
    }

    /// Forgets what the last import said.
    public func clearExtensionImport() {
        if extensionImport != .importing { extensionImport = .idle }
    }

    /// Asks for `key` and waits until the read that answers the ask ends. True when its answer
    /// was kept (a value, an error or "unsupported"); false when the read was refused or
    /// dropped. Every ask returns: a dropped read tells its waiters at once.
    private func read(_ key: ReadKey, full: Bool = false) async -> Bool {
        let kept = await withCheckedContinuation { continuation in
            // Asked and registered in one step on the main actor: no answer can come between.
            guard let number = ask(key, full: full) else {
                continuation.resume(returning: false)
                return
            }
            readWaiters[number, default: []].append(continuation)
        }
        // A record read kept is in History once its build lands.
        if kept, key.feedsHistory { await historySettled() }
        return kept
    }

    /// Asks for `key` without waiting for it: for the reads the store makes on its own.
    private func refresh(_ key: ReadKey, full: Bool = false) {
        _ = ask(key, full: full)
    }

    /// Asks for `key` on the connection shown: starts a read now, or, while one is under way,
    /// joins the one asked after it. Returns the number of the read that answers the ask; nil
    /// when the store reads nothing now: no connection is live, or the computer read is not
    /// kept. A refused ask leaves no entry behind.
    private func ask(_ key: ReadKey, full: Bool) -> ReadNumber? {
        guard case .live(let c) = phase, keeps(key) else { return nil }
        let asked: ReadAsk
        switch key {
        case .engineStatus: asked = ask(slot(\.engineStatus), full)
        case .engineRecord: asked = ask(recordSlot(nil), full)
        case .checkpoints(let id): asked = ask(slot(\.checkpointsByComputer, id), full)
        case .records(let id): asked = ask(recordSlot(id), full)
        case .recordHead(let id): asked = ask(slot(\.recordHeadByComputer, id), full)
        case .recordVerify(let id): asked = ask(slot(\.recordVerifyByComputer, id), full)
        case .opinions(let id): asked = ask(slot(\.opinionsByComputer, id), full)
        case .hosts(let id): asked = ask(slot(\.hostsByComputer, id), full)
        case .sshInfo(let id): asked = ask(slot(\.sshInfoByComputer, id), full)
        case .receipts(let query): asked = ask(slot(\.receiptsByQuery, query), full)
        case .receipt(let receipt): asked = ask(receiptSlot(receipt), full)
        case .diff(let diff): asked = ask(diffSlot(diff), full)
        case .extensions: asked = ask(slot(\.extensionList), full)
        case .extensionInspect(let k): asked = ask(slot(\.extensionInspects, k), full)
        case .trafficPanels: asked = ask(slot(\.trafficPanels), full)
        case .panel(let k): asked = ask(slot(\.panelViews, k), full)
        }
        if case .start(let n, let full) = asked { dispatch(key, n, full: full, on: c) }
        return asked.number
    }

    private func ask<V>(_ slot: Slot<V>, _ full: Bool) -> ReadAsk {
        var state = slot.get() ?? .idle
        let asked = state.ask(full: full, number: nextReadNumber)
        slot.put(state)
        return asked
    }

    private func nextReadNumber() -> ReadNumber {
        lastReadNumber += 1
        return ReadNumber(value: lastReadNumber)
    }

    /// Whether the store keeps what is read for `key`: a computer's reads only while it is
    /// present, its record also while a present computer was forked from it, as
    /// `pruneComputers` keeps them. A read of the engine as a whole is kept while a state is
    /// shown.
    private func keeps(_ key: ReadKey) -> Bool {
        guard let p = projection else { return false }
        guard let c = key.computer else { return true }
        if p.computer(c) != nil { return true }
        guard case .records = key else { return false }
        return ancestorsOfPresent(Set(p.computers.map(\.id))).contains(c)
    }

    /// Starts read `n` of `key` on connection `c`, in the connection's queue.
    private func dispatch(_ key: ReadKey, _ n: ReadNumber, full: Bool, on c: EngineConnection) {
        switch key {
        case .engineStatus:
            carry(key, n, c, slot(\.engineStatus), kept: { result in
                if case .success(let status) = result {
                    self.fleetRecorderStatus = status
                    self.updateFleetSummary()
                }
            }) { client throws(RavineError) in try client.engineStatus() }
        case .engineRecord:
            carryRecord(nil, n, full: full, on: c)
        case .checkpoints(let id):
            carry(key, n, c, slot(\.checkpointsByComputer, id)) { client throws(RavineError) in try client.checkpointsList(computer: id) }
        case .records(let id):
            carryRecord(id, n, full: full, on: c)
        case .recordHead(let id):
            carry(key, n, c, slot(\.recordHeadByComputer, id)) { client throws(RavineError) in try client.recordHead(computer: id) }
        case .recordVerify(let id):
            carry(key, n, c, slot(\.recordVerifyByComputer, id), kept: { result in
                self.recordVerifySettled(result, computer: id)
            }) { client throws(RavineError) in try client.recordVerify(computer: id) }
        case .opinions(let id):
            carry(key, n, c, slot(\.opinionsByComputer, id)) { client throws(RavineError) in
                try client.recordOpinions(computer: id, limit: nil, afterLine: nil)
            }
        case .hosts(let id):
            carry(key, n, c, slot(\.hostsByComputer, id)) { client throws(RavineError) in try client.networkListHosts(computer: id) }
        case .sshInfo(let id):
            carry(key, n, c, slot(\.sshInfoByComputer, id), kept: { _ in
                self.updateFleetSummary()
            }) { client throws(RavineError) in try client.computersSshInfo(computer: id) }
        case .receipts(let q):
            carry(key, n, c, slot(\.receiptsByQuery, q)) { client throws(RavineError) in
                try client.receiptsList(computer: q.computer, sinceNs: q.sinceNs, untilNs: q.untilNs)
            }
        case .receipt(let receipt):
            carry(key, n, c, receiptSlot(receipt)) { client throws(RavineError) in
                switch receipt {
                case .receipt(let id): try client.receiptsGet(receipt: id)
                case .between(let computer, let from, let to): try client.receiptsGetBetween(computer: computer, from: from, to: to)
                }
            }
        case .diff(let d):
            carry(key, n, c, diffSlot(d)) { client throws(RavineError) in
                try client.checkpointsDiff(computer: d.computer, from: d.from, to: d.to)
            }
        case .extensions:
            carry(key, n, c, slot(\.extensionList)) { client throws(RavineError) in try client.extensionsList() }
        case .extensionInspect(let k):
            carry(key, n, c, slot(\.extensionInspects, k)) { client throws(RavineError) in
                try client.extensionsInspect(id: k.id, computer: k.computer)
            }
        case .trafficPanels:
            carry(key, n, c, slot(\.trafficPanels)) { client throws(RavineError) in try client.panelsList(where: .traffic) }
        case .panel(let k):
            carry(key, n, c, slot(\.panelViews, k)) { client throws(RavineError) in
                try client.panelsShow(computer: k.computer, extension: k.extension, panel: k.panel)
            }
        }
    }

    /// Carries out read `n` of `key` and settles its answer.
    private func carry<V: Sendable & Equatable>(
        _ key: ReadKey, _ n: ReadNumber, _ c: EngineConnection, _ slot: Slot<V>,
        kept: @escaping (Result<V, RavineError>) -> Void = { _ in },
        _ body: @escaping @Sendable (any RavineClientProtocol) throws(RavineError) -> V
    ) {
        let client = c.client
        let calls = c.calls
        spawn {
            let result = await calls.submit(.read) { () throws(RavineError) -> V in try body(client) }
            self.settle(key, n, c, slot, result) { _ in kept(result) }
        }
    }

    /// Reads a record, the engine's own when `computer` is nil, past the lines held now: those
    /// the read before kept, since only one read of an entry is under way at a time. It goes on
    /// after the last line held by its seq, never by its time, which a wall clock that stepped
    /// back would put after lines still to read. A whole read starts from nothing.
    private func carryRecord(_ computer: UInt64?, _ n: ReadNumber, full: Bool, on c: EngineConnection) {
        let key: ReadKey = computer.map { .records($0) } ?? .engineRecord
        let slot = recordSlot(computer)
        let before = slot.get()?.value
        let base = full ? nil : before
        let query = RecordQuery(computer: computer, afterSeq: base?.lastSeq)
        let client = c.client
        let calls = c.calls
        spawn {
            let answer = await calls.submit(.read) { () throws(RavineError) -> RecordRead in
                // A line the app cannot read is kept in its place; the lines around it are read.
                // Each page is merged as it comes, so the log stays within its bounds while the
                // read runs: no more than one page past them is ever held. A read that fails
                // drops what it merged.
                var log = base ?? RecordLog()
                var merged = false
                var update = computer.map { _ in
                    RecordFeedRead(before: before, base: base, observedAt: Self.recordClockNs())
                }
                try client.recordEntries(query) { page in
                    if log.merge(entries: page) { merged = true }
                    update?.append(page)
                }
                // Compared byte for byte off the main actor with the lines held when the read
                // started, which are still those held when it is kept. A read from those lines
                // compares only the lines it brought; a whole read compares every line, each
                // with `memcmp`.
                let changed = base != nil ? merged : !log.sameBytes(as: before)
                update?.finish(log: log, changed: changed)
                let items = (changed || before == nil) ? HistoryBuilder.recordItems(log.lines) : nil
                return RecordRead(log: log, items: items, changed: changed, feed: update)
            }
            var droppedLines = false
            let settled = self.settle(key, n, c, slot, answer.map(\.log)) { state in
                switch answer {
                case .success(let read):
                    if let computer {
                        if read.changed { self.recordLinesChanged(computer) }
                        if let items = read.items { self.recordItemsByComputer[computer] = items }
                        if let update = read.feed {
                            let feed = self.feed(computer)
                            self.updateApertureAlerts(feed) {
                                feed.settle(log: read.log, changed: read.changed, update: update, nowNs: Self.recordClockNs())
                            }
                        }
                    } else if let items = read.items {
                        self.engineRecordItems = items
                    }
                case .failure:
                    // An answer that the engine does not support this drops the lines held.
                    if before != nil, state.value == nil {
                        droppedLines = true
                        if let computer {
                            self.recordLinesChanged(computer)
                            self.recordItemsByComputer[computer] = nil
                            if let feed = self.feeds[computer] {
                                self.updateApertureAlerts(feed) { feed.clearRecord() }
                            }
                        } else {
                            self.engineRecordItems = []
                        }
                    }
                }
            }
            let readChanged: Bool = if case .success(let read) = answer { read.changed } else { false }
            if settled && (readChanged || before == nil || droppedLines) { self.rebuildHistory() }
        }
    }

    private struct RecordRead: Sendable {
        let log: RecordLog
        let items: [HistoryBuilder.Item]?
        /// Whether `log` holds other lines than were held when the read started.
        let changed: Bool
        let feed: RecordFeedRead?
    }

    private nonisolated static func recordClockNs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000_000_000)
    }

    /// Takes the answer of read `n` of `key`, which came on connection `c`. It is kept only when
    /// `c` is the connection shown, the entry is still there, and `n` is its read under way;
    /// anything else is dropped as it is, and never replaces a connection. A failure that says
    /// the connection is gone keeps nothing, drops every read of the entry and replaces the
    /// connection. `kept` runs once the answer is kept, before anyone waiting on it is told.
    /// Returns whether it was kept.
    @discardableResult
    private func settle<V>(
        _ key: ReadKey, _ n: ReadNumber, _ c: EngineConnection, _ slot: Slot<V>, _ result: Result<V, RavineError>,
        kept: (LoadState<V>) -> Void = { _ in }
    ) -> Bool {
        // The entry is never made again here: what a drop or a new history removed stays gone.
        guard phase.connection?.id == c.id, var state = slot.get(), state.reading?.current == n else {
            traceReadAnswer(key, n, c, taken: "dropped")
            return false
        }
        if case .failure(let e) = result, Self.readLostItsConnection(e) {
            traceReadAnswer(key, n, c, taken: "lostConnection")
            if case .recordVerify(let id) = key { recordVerifySettled(.failure(e), computer: id) }
            let dropped = state.abandon()
            slot.put(state)
            resume(dropped, kept: false)
            replaceConnection(c.id, reason: Self.replacementReason(e))
            return false
        }
        guard let settled = state.settle(n, result) else {
            traceReadAnswer(key, n, c, taken: "dropped")
            return false
        }
        traceReadAnswer(key, n, c, taken: "kept")
        slot.put(state)
        kept(state)
        resume([n], kept: true)
        if case .startNext(let m, let full) = settled { dispatch(key, m, full: full, on: c) }
        return true
    }

    /// How the answer of read `n` of `key`, which came on connection `c`, was taken: kept,
    /// dropped as it is, or taken as the sign that the connection is gone.
    private func traceReadAnswer(_ key: ReadKey, _ n: ReadNumber, _ c: EngineConnection, taken: String) {
        tracer?.record(category: .store, name: "store.read.answer", fields: {
            var fields = ["read": key.traceName, "number": String(n.value), "connection": String(c.id), "taken": taken]
            if let computer = key.computer { fields["computer"] = String(computer) }
            return fields
        }())
    }

    /// Every read under way or asked, by entry, and every read someone waits on: for the tests
    /// of the protocol, which check that each waiter waits on a read under way or asked.
    var readsInFlight: (byEntry: [String: [ReadNumber]], waitedOn: Set<ReadNumber>) {
        var byEntry: [String: [ReadNumber]] = [:]
        func note<V>(_ name: String, _ state: LoadState<V>?) {
            guard let reading = state?.reading else { return }
            byEntry[name] = switch reading {
            case .one(let n): [n]
            case .oneThenAgain(let n, let m, _): [n, m]
            }
        }
        note("engineStatus", engineStatus)
        note("engineRecord", engineRecord)
        for (c, s) in checkpointsByComputer { note("checkpoints:\(c)", s) }
        for (c, s) in recordsByComputer { note("records:\(c)", s) }
        for (c, s) in recordVerifyByComputer { note("verify:\(c)", s) }
        for (c, s) in recordHeadByComputer { note("head:\(c)", s) }
        for (c, s) in opinionsByComputer { note("opinions:\(c)", s) }
        for (c, s) in hostsByComputer { note("hosts:\(c)", s) }
        for (c, s) in sshInfoByComputer { note("ssh:\(c)", s) }
        for (q, s) in receiptsByQuery { note("receipts:\(q)", s) }
        for k in receiptDetailCache.keys { note("receipt:\(k)", receiptDetailCache.peek(k)) }
        for k in diffCache.keys { note("diff:\(k)", diffCache.peek(k)) }
        note("extensions", extensionList)
        for (k, s) in extensionInspects { note("extensionInspect:\(k)", s) }
        note("trafficPanels", trafficPanels)
        for (k, s) in panelViews { note("panel:\(k)", s) }
        return (byEntry, Set(readWaiters.keys))
    }

    /// Tells everyone waiting on `numbers` whether the read's answer was kept.
    private func resume(_ numbers: [ReadNumber], kept: Bool) {
        for n in numbers {
            for continuation in readWaiters.removeValue(forKey: n) ?? [] { continuation.resume(returning: kept) }
        }
    }

    /// Where one entry of the store's reads is kept: read and written in place.
    private struct Slot<V: Sendable & Equatable> {
        let get: @MainActor () -> LoadState<V>?
        let put: @MainActor (LoadState<V>) -> Void
    }

    private func slot<V>(_ path: ReferenceWritableKeyPath<RavineStore, LoadState<V>>) -> Slot<V> {
        Slot(get: { self[keyPath: path] }, put: { self[keyPath: path] = $0 })
    }

    private func slot<K: Hashable, V>(_ path: ReferenceWritableKeyPath<RavineStore, [K: LoadState<V>]>, _ key: K) -> Slot<V> {
        Slot(get: { self[keyPath: path][key] }, put: { self[keyPath: path][key] = $0 })
    }

    private func recordSlot(_ computer: UInt64?) -> Slot<RecordLog> {
        guard let computer else { return slot(\.engineRecord) }
        return slot(\.recordsByComputer, computer)
    }

    /// An entry of a cache: an entry being read is never evicted, and the reads of one that is
    /// are dropped.
    private func receiptSlot(_ key: ReceiptKey) -> Slot<ReceiptDetail> {
        Slot(get: { self.receiptDetailCache.peek(key) },
             put: { self.retire(self.receiptDetailCache.set(key, $0, protecting: \.isLoading)) })
    }

    private func diffSlot(_ key: DiffKey) -> Slot<[DiffRow]> {
        Slot(get: { self.diffCache.peek(key) }, put: { self.retire(self.diffCache.set(key, $0, protecting: \.isLoading)) })
    }

    /// The version of the record of `computer` (see `recordVersionByComputer`): 0 before a read
    /// has landed, or after the record is dropped or wiped.
    public func recordVersion(of computer: UInt64) -> UInt64 {
        recordVersionByComputer[computer] ?? 0
    }

    /// Gives the record of `computer` the next version, while the store keeps it.
    private func recordLinesChanged(_ computer: UInt64) {
        guard keeps(.records(computer)) else { return }
        lastRecordVersion += 1
        recordVersionByComputer[computer] = lastRecordVersion
        // A panel is a fold of the record: the panels a view shows now are folded again.
        for key in panelViews.keys where key.computer == computer && shownPanels[key] != nil { refresh(.panel(key)) }
    }

    /// A receipt as the app shows it, once read.
    public func receiptPresentation(_ key: ReceiptKey) -> ReceiptPresentation? {
        receiptDetailCache[key]?.value.map(ReceiptPresentation.init(detail:))
    }

    private enum ExportAnswer: Sendable {
        case done(ExportOutput)
        case refused(ExportFailure)
    }

    /// What an export exports: a receipt named by its id, or the span between two checkpoints.
    private enum ExportTarget: Sendable {
        case receipt(UInt64)
        case between(computer: UInt64, from: UInt64, to: UInt64)
    }

    /// Exports a receipt of the history shown. With `destPath`, the engine writes it there; the
    /// path is checked and its folder's links resolved off the main actor first. `history` names
    /// the history the receipt was shown in: once the store shows another, whose receipt of the
    /// same number is another, the export is refused with `otherHistory`. A caller that keeps a
    /// receipt's numbers past the moment it read them, as a Save panel does, passes it.
    public func exportReceipt(
        _ receipt: UInt64, format: ExportFormat, includeRecord: Bool = true, includeDiffs: Bool = true,
        destPath: String? = nil, history: String? = nil
    ) async -> Result<ExportOutput, ExportFailure> {
        await tracked {
            await self.exportNow(.receipt(receipt), format, includeRecord, includeDiffs, destPath, history)
        }
    }

    /// Exports the span from checkpoint `from` to checkpoint `to` of `computer`, as
    /// `exportReceipt` exports one receipt, `history` included. `from` may be a checkpoint of a
    /// computer `computer` was forked from.
    public func exportReceiptBetween(
        computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool = true,
        includeDiffs: Bool = true, destPath: String? = nil, history: String? = nil
    ) async -> Result<ExportOutput, ExportFailure> {
        await tracked {
            await self.exportNow(
                .between(computer: computer, from: from, to: to), format, includeRecord, includeDiffs, destPath, history)
        }
    }

    private func exportNow(
        _ target: ExportTarget, _ format: ExportFormat, _ includeRecord: Bool, _ includeDiffs: Bool, _ destPath: String?,
        _ shownIn: String?
    ) async -> Result<ExportOutput, ExportFailure> {
        guard case .live(let c) = phase, let history = projection?.history else {
            toasts.push(.warning, ExportFailure.notConnected.userMessage)
            return .failure(.notConnected)
        }
        // The connection is pinned to the history shown now, so it would export that history's
        // receipt of the same number.
        if let shownIn, shownIn != history {
            toasts.push(.error, ExportFailure.otherHistory.userMessage)
            return .failure(.otherHistory)
        }
        let client = c.client
        let answer = await c.calls.submit(.read) { () throws(RavineError) -> ExportAnswer in
            var path: String?
            if let destPath {
                switch ExportPath.resolve(destPath) {
                case .failure(let f): return .refused(f)
                case .success(let p): path = p
                }
            }
            // The receipt's numbers are of the history shown, the one the handle is pinned to:
            // once the engine has another, the export fails with `historyChanged`.
            let out: ExportOutput
            switch target {
            case .receipt(let receipt):
                out = try client.receiptsExport(
                    receipt: receipt, format: format, includeRecord: includeRecord, includeDiffs: includeDiffs, destPath: path)
            case .between(let computer, let from, let to):
                out = try client.receiptsExportBetween(
                    computer: computer, from: from, to: to, format: format, includeRecord: includeRecord,
                    includeDiffs: includeDiffs, destPath: path)
            }
            return .done(out)
        }
        let result: Result<ExportOutput, ExportFailure>
        switch answer {
        case .success(.done(.inlineText)) where !(projection?.history == history && phase.connection?.id == c.id):
            // The connection shown changed while the text was made: it may not be of the receipt
            // shown.
            result = .failure(.otherHistory)
        case .success(.done(let out)): result = .success(out)
        case .success(.refused(let f)): result = .failure(f)
        case .failure(let e) where e.code == .historyChanged:
            replaceConnection(c.id, reason: .historyMismatch)
            result = .failure(.otherHistory)
        case .failure(let e): result = .failure(.engine(e))
        }
        switch result {
        case .success(.written): toasts.push(.success, UserText.exportWritten)
        case .success(.inlineText): break
        case .failure(let f): toasts.push(.error, f.userMessage)
        }
        return result
    }

    // -----------------------------------------------------------------------------------------
    // Reads the store keeps fresh on its own
    // -----------------------------------------------------------------------------------------

    /// Reads again what `events` made stale, so Overview and History have what they show. The
    /// state shown holds the rest: each kind of event says here what it refreshes, if anything.
    private func refresh(after events: [EventRecord]) {
        for record in events {
            switch record.event {
            case .computerAdded(let e):
                refresh(.checkpoints(e.computer))
                refresh(.records(e.computer))
            case .computerCheckpoint(let e):
                refresh(.checkpoints(e.computer))
            case .hostAllowed(let c, _), .hostRevoked(let c, _), .hostRead(let c, _), .hostUnread(let c, _),
                 .networkMode(let c, _), .ruleRemoved(let c, _):
                // Only lists a view asked for are kept fresh.
                if hostsByComputer[c] != nil { refresh(.hosts(c)) }
                // What installing an extension there would change depends on its hosts and rules.
                refreshInspects(computer: c)
            case .secretAdded, .secretDeleted:
                // Only the engine's own record holds a secret's events.
                refresh(.engineRecord)
            case .operationFinished(_, _, let computer):
                // An operation's lines are in its computer's record once it ended.
                if let c = computer, projection?.computer(c) != nil { refresh(.records(c)) }
            case .computerDropped:
                // What was read of it goes with it (`pruneComputers`).
                break
            case .sessionRegistered, .sessionEvicted, .callRefused:
                // About connections to the engine: nothing the app reads.
                break
            case .ruleAdded(let row):
                // A rule that allows a host lists it.
                if hostsByComputer[row.computer] != nil { refresh(.hosts(row.computer)) }
                refreshInspects(computer: row.computer)
            case .extensionRow(let row):
                // Where it is installed is the state shown's; the list and inspections say it too.
                if extensionList.answer != nil || extensionList.isLoading { refresh(.extensions) }
                refreshInspects(computer: row.computer)
            case .extensionRowRemoved(let c, _):
                if extensionList.answer != nil || extensionList.isLoading { refresh(.extensions) }
                refreshInspects(computer: c)
            case .computerState, .secretHost, .secretAttached, .secretDetached, .linkRequested, .linkResolved,
                 .portOpening, .portState, .portClosed, .operationStarted, .computerEpochs, .askUnlisted, .askLine,
                 .askLineClosed, .filesImported, .serviceGranted, .serviceRevoked, .listenersChanged, .portGranted, .portRevoked:
                // The state shown holds them; a computer's record is read again once the
                // operation that wrote them ends.
                break
            }
        }
    }

    /// Reads again the inspections a view asked for with `computer` named: what installing an
    /// extension there would change.
    private func refreshInspects(computer c: UInt64) {
        for key in extensionInspects.keys where key.computer == c { refresh(.extensionInspect(key)) }
    }

    // -----------------------------------------------------------------------------------------
    // History
    // -----------------------------------------------------------------------------------------

    /// What History is built from, read on the main actor: each part a value, copied in O(1).
    private struct HistoryInputs: Sendable {
        let itemsByComputer: [UInt64: [HistoryBuilder.Item]]
        let engineItems: [HistoryBuilder.Item]
        let liveEvents: [EventRecord]
        let projection: RavineProjection?
        let names: [UInt64: String]
        /// The engine's own record is read and holds every line: none cut, none unreadable.
        let engineRecordWhole: Bool
        /// Computers whose record is read but may lack lines: cut, or holding a line the app
        /// cannot read, which may be one of their events.
        let lackingComputers: Set<UInt64>
    }

    private struct HistoryBuilt: Sendable {
        let entries: [HistoryEntry]
        let lacksEvents: Bool
        let named: [UInt64: String]
    }

    /// Builds History again from what is read now. The build walks every event of every record
    /// held, so it runs off the main actor, one at a time: one asked for while another runs
    /// starts when that one lands, from what is read then. A build lands only in the history it
    /// was asked in.
    func rebuildHistory() {
        historyAsked += 1
        if historyBuild == nil { startHistoryBuild() }
    }

    private func startHistoryBuild() {
        let asked = historyAsked
        let generation = historyGeneration
        let inputs = HistoryInputs(
            itemsByComputer: recordItemsByComputer, engineItems: engineRecordItems, liveEvents: liveEvents,
            projection: projection, names: observedComputerNames,
            engineRecordWhole: engineRecord.value.map { !$0.mayLackLines } ?? false,
            lackingComputers: Set(recordsByComputer.compactMap { $0.value.value?.mayLackLines == true ? $0.key : nil }))
        historyBuild = Task { @MainActor [weak self] in
            let built = await Self.buildHistory(inputs)
            guard let self else { return }
            if self.historyGeneration == generation {
                if built.entries != self.historyEntries { self.historyEntries = built.entries }
                if built.lacksEvents != self.historyLacksEvents { self.historyLacksEvents = built.lacksEvents }
                if built.named != self.historyComputerNames { self.historyComputerNames = built.named }
            }
            self.historyLanded = asked
            self.historyBuild = nil
            if self.historyAsked > asked { self.startHistoryBuild() }
        }
    }

    /// Waits until History holds what was read, and the state shown, before this call.
    func historySettled() async {
        let asked = historyAsked
        while historyLanded < asked, let build = historyBuild { await build.value }
    }

    @concurrent
    private nonisolated static func buildHistory(_ inputs: HistoryInputs) async -> HistoryBuilt {
        // An event is kept once, from the first line that holds it: a computer's lines first,
        // then the engine's own, which hold the same fields for the events of each computer.
        let items = inputs.itemsByComputer.keys.sorted().flatMap { inputs.itemsByComputer[$0] ?? [] } + inputs.engineItems
        // A record that may lack lines may lack an event that changed what is known of its
        // computer: what came before it is not carried past it.
        var complete = Set(inputs.itemsByComputer.keys).subtracting(inputs.lackingComputers)
        // The engine's own record holds every event: read whole, it holds every computer's.
        if inputs.engineRecordWhole { complete.formUnion(inputs.names.keys) }
        let entries = HistoryBuilder.build(
            recordItems: items, liveEvents: inputs.liveEvents, projection: inputs.projection, names: inputs.names,
            completeComputers: complete)
        var named: [UInt64: String] = [:]
        var secretsAdded = Set<UInt64>()
        var computersAdded = Set<UInt64>()
        for event in items.lazy.map(\.event) + inputs.liveEvents.lazy.map(\.event) {
            switch event {
            case .secretAdded(let s, _): secretsAdded.insert(s)
            case .computerAdded(let e):
                computersAdded.insert(e.computer)
                named[e.computer] = e.name
            default: break
            }
        }
        return HistoryBuilt(
            entries: entries,
            lacksEvents: lacksEvents(inputs, secretsAdded: secretsAdded, computersAdded: computersAdded),
            named: named)
    }

    /// Whether the shown state holds what no event read explains: a secret whose adding is in
    /// no record line or event read, or a dropped computer whose record was never read and
    /// whose setup is in none. The engine's own record holds both once it is read.
    private nonisolated static func lacksEvents(
        _ inputs: HistoryInputs, secretsAdded: Set<UInt64>, computersAdded: Set<UInt64>
    ) -> Bool {
        guard let p = inputs.projection else { return false }
        if p.secrets.contains(where: { !secretsAdded.contains($0.id) }) { return true }
        let present = Set(p.computers.map(\.id))
        return inputs.names.keys.contains {
            !present.contains($0) && inputs.itemsByComputer[$0] == nil && !computersAdded.contains($0)
        }
    }

    /// History as shown: every entry, or one computer's when `historyFilter` is set.
    public var visibleHistory: [HistoryEntry] {
        guard let filter = historyFilter else { return historyEntries }
        return historyEntries.filter { $0.computer == filter }
    }

    /// Whether History may lack entries: the engine's own record or a computer's is not read,
    /// could not be read, holds a line the app cannot read, or was cut to its limit; events went
    /// by that the store does not hold; or the shown state holds what no event read explains.
    public var historyIsPartial: Bool {
        guard let p = projection else { return true }
        if liveEventsSkipped || historyLacksEvents { return true }
        func partial(_ state: LoadState<RecordLog>?) -> Bool {
            guard let state, let log = state.value else { return true }
            return state.error != nil || state.unsupportedReason != nil || log.mayLackLines
        }
        if partial(engineRecord) { return true }
        return p.computers.contains { partial(recordsByComputer[$0.id]) }
    }

    // -----------------------------------------------------------------------------------------
    // Navigation
    // -----------------------------------------------------------------------------------------

    /// Opens Overview, in `mode` when one is given.
    public func showOverview(_ mode: OverviewMode? = nil) {
        if let mode { overviewMode = mode }
        activeView = .overview
    }

    public func openComputer(_ id: UInt64) {
        guard projection?.computer(id) != nil else { return }
        scopeByComputer[id] = .live
        activeView = .computer(id)
    }

    /// Opens a computer scoped to a receipt. A span that names no checkpoint, or the same one
    /// twice, or a computer that is gone, opens nothing.
    @discardableResult
    public func openReceipt(computer id: UInt64, span: ReceiptSpan) -> Bool {
        guard span.isValid, projection?.computer(id) != nil else { return false }
        scopeByComputer[id] = .receipt(span)
        activeView = .computer(id)
        return true
    }

    /// Shows computer `id` live again. A computer the state shown does not hold keeps nothing.
    public func returnToLive(computer id: UInt64) {
        guard projection?.computer(id) != nil else { return }
        scopeByComputer[id] = .live
    }

    public func scope(of id: UInt64) -> ComputerScope {
        scopeByComputer[id] ?? .live
    }

    /// Picks the lens computer `id` shows. A computer the state shown does not hold keeps
    /// nothing.
    public func selectLens(_ lens: ComputerLens, computer id: UInt64) {
        guard projection?.computer(id) != nil else { return }
        lensByComputer[id] = lens
    }

    public func lens(of id: UInt64) -> ComputerLens {
        lensByComputer[id] ?? .record
    }

    // -----------------------------------------------------------------------------------------
    // Tabs
    // -----------------------------------------------------------------------------------------

    private func tabKey(_ history: String) -> String { "\(peerTabOrderKey).\(history)" }

    private func savedPeerTabOrder(_ history: String) -> [UInt64] {
        let saved = (defaults?.array(forKey: tabKey(history)) as? [NSNumber])?.map(\.uint64Value) ?? []
        var seen = Set<UInt64>()
        return saved.filter { seen.insert($0).inserted }
    }

    private func syncPeerTabs() {
        guard let p = projection else { return }
        let present = Set(p.computers.map(\.id))
        var seen = Set<UInt64>()
        var order = peerTabOrder.filter { present.contains($0) && seen.insert($0).inserted }
        for c in p.computers where seen.insert(c.id).inserted { order.append(c.id) }
        setPeerTabOrder(order)
    }

    private func setPeerTabOrder(_ order: [UInt64]) {
        guard order != peerTabOrder else { return }
        peerTabOrder = order
        if let history = projection?.history {
            defaults?.set(order.map { NSNumber(value: $0) }, forKey: tabKey(history))
        }
    }

    /// Moves the tabs at `offsets` to before `toOffset`, as SwiftUI's `onMove` asks.
    public func movePeerTab(fromOffsets offsets: IndexSet, toOffset: Int) {
        let valid = offsets.filter { $0 >= 0 && $0 < peerTabOrder.count }
        guard !valid.isEmpty else { return }
        let moving = valid.map { peerTabOrder[$0] }
        var rest = peerTabOrder.enumerated().filter { !valid.contains($0.offset) }.map(\.element)
        let target = toOffset - valid.filter { $0 < toOffset }.count
        rest.insert(contentsOf: moving, at: min(max(target, 0), rest.count))
        setPeerTabOrder(rest)
        updateFleetSummary()
    }

    /// Moves tab `id` to just before tab `before`, or to the end when `before` is nil.
    public func movePeerTab(id: UInt64, before: UInt64?) {
        guard id != before, peerTabOrder.contains(id) else { return }
        var order = peerTabOrder.filter { $0 != id }
        let at = before.flatMap { b in order.firstIndex(of: b) } ?? order.count
        order.insert(id, at: at)
        setPeerTabOrder(order)
        updateFleetSummary()
    }
}


extension RavineStore: EngineSessionDelegate {
    func sessionConnecting(reason: ResyncReason?) {
        epoch += 1
        setPhase(projection == nil ? .syncing : .resyncing(nil, reason: reason ?? .reconnected))
        abandonAll()
    }

    func sessionLive(_ connection: EngineConnection, snapshot: RavineProjection, status: EngineStatus) {
        // Reads of any other connection are dropped before this one is shown.
        if phase.connection?.id != connection.id { abandonAll() }
        epoch += 1
        commitWhole(snapshot, on: connection, status: status)
    }

    func sessionFollowed(connection id: UInt64, events: EventBatch, snapshot: RavineProjection) {
        guard case .live(let c) = phase, c.id == id, let p = projection, snapshot.history == p.history,
              snapshot.seq > p.seq
        else { return }
        let fresh = events.records.filter { $0.seq > p.seq }
        noteOperations(fresh)
        liveEvents.append(contentsOf: fresh)
        if liveEvents.count > Self.liveEventsCapacity {
            liveEvents.removeFirst(liveEvents.count - Self.liveEventsCapacity)
            liveEventsSkipped = true
        }
        forgetLastEnds(changedFrom: p, to: snapshot)
        show(snapshot)
        settleActions()
        refresh(after: fresh)
        projectionChanged()
    }

    /// The state read again on the same connection: its reads go on (`M5`), and how the
    /// operations of the events `follow` delivered ended is kept, though the events are not
    /// shown one by one. Such a state may stop short of an acceptance, so an action ends only on
    /// its event number.
    func sessionResynced(connection id: UInt64, snapshot: RavineProjection, events: [EventRecord]) {
        guard let c = phase.connection, c.id == id, let p = projection, snapshot.history == p.history,
              snapshot.seq >= p.seq
        else { return }
        epoch += 1
        setPhase(.resyncing(c, reason: .followResync))
        noteOperations(events.filter { $0.seq > p.seq })
        commitWhole(snapshot, on: c)
    }

    func sessionDisconnected(_ error: RavineError?) {
        markDisconnected(error)
    }
}
