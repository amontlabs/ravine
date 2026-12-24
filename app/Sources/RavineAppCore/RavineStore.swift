import Dispatch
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
    case engineRecordVerify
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
    /// Every secret, with whether the engine still has its value.
    case secrets
    case extensionInspect(ExtensionInspectKey)
    /// The panels of every extension that show on the Traffic screen.
    case trafficPanels
    case panel(PanelKey)

    /// The computer the read is of: its answer is kept only while the store keeps that
    /// computer's reads. Nil for a read of the engine as a whole.
    var computer: UInt64? {
        switch self {
        case .engineStatus, .engineRecord, .engineRecordVerify, .extensions, .secrets, .trafficPanels: nil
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
        case .engineStatus, .engineRecordVerify, .checkpoints, .recordHead, .recordVerify, .opinions, .hosts, .sshInfo, .receipts, .receipt, .diff,
             .extensions, .secrets, .extensionInspect, .trafficPanels, .panel: false
        }
    }

    var traceName: String {
        switch self {
        case .engineStatus: "engineStatus"; case .engineRecord: "engineRecord"
        case .engineRecordVerify: "engineRecordVerify"
        case .checkpoints: "checkpoints"; case .records: "records"
        case .recordHead: "recordHead"; case .recordVerify: "recordVerify"
        case .opinions: "opinions"; case .hosts: "hosts"; case .sshInfo: "sshInfo"
        case .receipts: "receipts"; case .receipt: "receipt"; case .diff: "diff"
        case .extensions: "extensions"; case .secrets: "secrets"; case .extensionInspect: "extensionInspect"
        case .trafficPanels: "trafficPanels"; case .panel: "panel"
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
    /// Exact on-disk line and report totals reported by `record.browse` (for truncated records).
    public private(set) var recordStatsByComputer: [UInt64: RecordDiskStats] = [:]
    /// The engine's own record, which holds every event: the secrets' too, and those of
    /// computers dropped before the app started.
    public private(set) var engineRecord: LoadState<RecordLog> = .idle
    public private(set) var engineRecordVerify: LoadState<RecordVerify> = .idle
    /// Set automatically when an engine-wide record check or read finds `log_damaged`.
    public private(set) var engineIntegrityFailure: VerifyPin?
    public private(set) var recordVerifyByComputer: [UInt64: LoadState<RecordVerify>] = [:]
    public private(set) var recordHeadByComputer: [UInt64: LoadState<RecordHead>] = [:]
    /// Per-connection dedupe for automatic `record.verify` probes/locates; kept across `ok: true`
    /// so repeated failing index/diff reads on an intact chain do not rescan on every read.
    @ObservationIgnored private var integrityVerifyAttempted: Set<UInt64> = []
    /// Per-episode dedupe for locating `firstBadSeq` after a direct chain read (`records`/`browse`) failed.
    @ObservationIgnored private var integrityChainLocateAttempted: Set<UInt64> = []
    /// Currently in-flight `record.verify` calls launched silently from indirect reads (without pre-pinning),
    /// so a non-integrity failure does not flash an amber "Could not check" banner on an unpinned computer.
    @ObservationIgnored private var silentVerifyProbes: Set<UInt64> = []
    /// Computers whose integrity probe came from a cross-fork read (`diff`/`receipt`/`export`),
    /// so an intact check walks up the fork lineage (including dropped ancestors) to find the damaged record.
    /// Kept across transient disconnects (`abandonAll`) so reconnect finishes an interrupted walk.
    @ObservationIgnored private var integrityCheckAncestors: Set<UInt64> = []
    /// Dropped ancestors that verified intact while walking up a fork lineage, waiting for their own
    /// record (`computer_added`) to load so the walk can continue to their parent.
    @ObservationIgnored private var integrityAwaitingOrigin: Set<UInt64> = []
    @ObservationIgnored private var engineIntegrityVerifyAttempted = false
    @ObservationIgnored private var engineIntegrityChainLocateAttempted = false
    @ObservationIgnored private var engineSilentVerifyProbe = false
    /// Matcher opinions read from `opinions.jsonl`, kept strictly apart from `recordsByComputer`
    /// (`opinion-stored-apart`).
    public private(set) var opinionsByComputer: [UInt64: LoadState<OpinionLog>] = [:]
    public private(set) var hostsByComputer: [UInt64: LoadState<HostLists>] = [:]
    public private(set) var sshInfoByComputer: [UInt64: LoadState<SshInfo>] = [:]
    public private(set) var receiptsByQuery: [ReceiptQueryKey: LoadState<[ReceiptSummary]>] = [:]
    public static let detailCacheCapacity = 64
    public private(set) var receiptDetailCache = LRUCache<ReceiptKey, LoadState<ReceiptDetail>>(capacity: detailCacheCapacity)
    public private(set) var diffCache = LRUCache<DiffKey, LoadState<CheckpointDiff>>(capacity: detailCacheCapacity)
    /// Every extension the engine holds, shipped, imported and missing: what the preset pickers
    /// and the Extensions panel show. Where each is installed now is the state shown's.
    public private(set) var extensionList: LoadState<ExtensionList> = .idle
    /// Every secret as the engine lists it: the state shown does not say which have lost their value. Read
    /// when a view shows the secrets, and when the engine shows no text because of them.
    public private(set) var secretList: LoadState<[SecretSummary]> = .idle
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
    /// For each computer paused for its disk, the number of the last event of the state its notice was
    /// given for.
    @ObservationIgnored private var pauseToldAt: [UInt64: UInt64] = [:]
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
    /// History shows only entries of these kinds when any is picked, each by the name its rows show.
    /// Kept here, not by a view, so the filters stay while the person opens a computer and comes back.
    public var historyKinds: Set<String> = []
    /// History shows only entries that hold this text. Kept here as the kinds are.
    public var historySearch = ""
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
    /// The last event of this history that went by and that `liveEvents` does not hold: more came than it
    /// keeps, or a state read again skipped some. Nil when none did.
    @ObservationIgnored private var liveEventsSkippedTo: UInt64?
    /// History's events miss something the shown state holds: a secret whose adding is in no
    /// event read, or a dropped computer whose record was never read and whose setup is in no
    /// event read.
    private var historyLacksEvents = false
    static let liveEventsCapacity = 2_000
    /// History's items read from each computer's record, decoded off the main actor.
    @ObservationIgnored private var recordItemsByComputer: [UInt64: [HistoryBuilder.Item]] = [:]
    /// History's items read from the engine's own record.
    @ObservationIgnored private var engineRecordItems: [HistoryBuilder.Item] = []
    /// What was read so far of each record under way, or cut by a refusal or a lost connection: it is
    /// begun from the lines held now, so it goes once others are.
    @ObservationIgnored private var recordReadings: [ReadKey: RecordReading] = [:]
    /// The `epoch` each record was last read in. The engine may have started again since the one before, also
    /// where the connection stayed: its follower connects again by itself.
    @ObservationIgnored private var recordReadIn: [ReadKey: UInt64] = [:]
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
    /// The host whose engine this follows, which History and the notices name.
    @ObservationIgnored public internal(set) var host: HostID = .local
    @ObservationIgnored private let baseImagePollInterval: Duration
    @ObservationIgnored private var baseImagePollTask: Task<Void, Never>?
    /// When each setup under way was sent.
    @ObservationIgnored private var setupsBegan: [ActionID: Date] = [:]
    @ObservationIgnored private var deferringHistoryRebuild = false
    @ObservationIgnored private var deferredHistoryRebuildNeeded = false
    private nonisolated static let baseImageIO = DispatchQueue(label: "dev.ravine.base-image-io", qos: .utility)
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
        guard shouldPollBaseImageStatus, let dir = dataDirectory else { stopBaseImagePolling(); return }
        guard baseImagePollTask == nil else { return }
        let interval = baseImagePollInterval
        baseImagePollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let next = await Self.readBaseImageStatus(dir)
                guard !Task.isCancelled, let self else { return }
                let active = next?.isActive == true ? next : nil
                if self.baseImageStatus != active { self.baseImageStatus = active }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    private nonisolated static func readBaseImageStatus(_ dataDirectory: String, since: Date? = nil) async -> BaseImageStatus? {
        await withCheckedContinuation { c in
            baseImageIO.async { c.resume(returning: BaseImageStatus.read(dataDirectory: dataDirectory, since: since)) }
        }
    }

    private func stopBaseImagePolling() {
        baseImagePollTask?.cancel(); baseImagePollTask = nil
        if baseImageStatus != nil { baseImageStatus = nil }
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

    /// `events` are those between the state shown before and `p`; nil when they did not come one by
    /// one.
    private func show(_ p: RavineProjection, after events: [EventRecord]? = nil) {
        tellPauses(from: projection, to: p, by: events)
        projection = p
        projectionObserver?(p)
        tracer?.record(category: .store, name: "store.projection", fields: [
            "history": String(p.history.prefix(8)), "seq": String(p.seq), "computers": String(p.computers.count),
            "secrets": String(p.secrets.count), "pending": String(self.actions.underWay.count),
        ])
    }

    /// Tells of each pause for a computer's disk, once: also of one from before the app opened, and
    /// none again when the engine is reached again. A notice goes once its computer is no longer
    /// paused for that, since what it asks is done.
    ///
    /// Paused so in both states, a computer is under the same pause, or under another after a resume
    /// that went by in between: what the engine said of it since tells, in `events`, or in its record
    /// once that is read again after a time the app was not connected (`tellPauseGoneBy`).
    private func tellPauses(from previous: RavineProjection?, to next: RavineProjection, by events: [EventRecord]?) {
        toasts.keep { about in
            switch about {
            case .paused(let c): next.computer(c)?.pauseCause != nil
            }
        }
        let before = previous?.history == next.history ? previous : nil
        pauseToldAt = before == nil ? [:] : pauseToldAt.filter { next.computer($0.key)?.pauseCause != nil }
        for computer in next.computers where computer.pauseCause != nil {
            let id = computer.id
            if before?.computer(id)?.pauseCause == nil || events?.contains(where: { ranOn(id, $0.event, $0.seq, upTo: next) }) == true {
                tellPause(computer, in: next)
            }
        }
    }

    /// The record of `computer` was read: tells of a pause for its disk that came after a resume the
    /// app was not told of.
    private func tellPauseGoneBy(_ computer: UInt64) {
        guard let p = projection, let row = p.computer(computer), row.pauseCause != nil,
              let items = recordItemsByComputer[computer],
              items.contains(where: { $0.history == p.history && ranOn(computer, $0.event, $0.eventSeq, upTo: p) })
        else { return }
        tellPause(row, in: p)
    }

    /// Whether `event` says that `computer` left the pause it was last told for: whatever says it is
    /// paused for its disk after that is another one.
    private func ranOn(_ computer: UInt64, _ event: RavineEvent, _ seq: UInt64, upTo p: RavineProjection) -> Bool {
        guard case .computerState(computer, _, nil) = event, let told = pauseToldAt[computer] else { return false }
        return seq > told && seq <= p.seq
    }

    private func tellPause(_ computer: ComputerRow, in p: RavineProjection) {
        guard let cause = computer.pauseCause else { return }
        pauseToldAt[computer.id] = p.seq
        toasts.push(
            .warning, UserText.paused(computer.name, for: cause, on: host), about: .paused(computer: computer.id))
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
        case .stillStarting: "stillStarting"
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

    private final class ResultBox<T>: @unchecked Sendable { var value: T? }

    /// Runs `op` in a task the store waits for in `stop()`, and returns its result.
    private func tracked<T: Sendable>(_ op: @escaping @MainActor () async -> T) async -> T {
        let box = ResultBox<T>()
        let task = spawn { box.value = await op() }
        await task.value
        return box.value!
    }

    /// Starts `op` in a task the store waits for in `stop()`, and returns the task.
    @discardableResult
    private func spawn(_ op: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = nextTaskId
        nextTaskId += 1
        let task = Task { @MainActor [weak self] in
            await op()
            self?.tasks[id] = nil
        }
        tasks[id] = task
        return task
    }

    // -----------------------------------------------------------------------------------------
    // States from the engine
    // -----------------------------------------------------------------------------------------

    /// Why nothing can be asked of the engine now.
    private var notConnected: RavineError {
        if case .disconnected(.stillStarting?) = phase { return .stillStarting }
        return .failed(.engineUnreachable, message: "")
    }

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
            if snapshot.seq > p.seq { liveEventsSkippedTo = snapshot.seq }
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
        // Re-verify automatically after a reconnect only for computers (and dropped ancestors) that
        // already surfaced damage or had a cross-fork walk interrupted, so healthy computers pay zero cost.
        let presentIds = Set(snapshot.computers.map(\.id))
        let keptIds = presentIds.union(ancestorsOfPresent(presentIds))
        for id in keptIds.sorted() {
            if feeds[id]?.verifyFailure != nil {
                integrityVerifyAttempted.insert(id)
                integrityChainLocateAttempted.insert(id)
                refresh(.recordVerify(id))
            } else if integrityCheckAncestors.contains(id) {
                integrityVerifyAttempted.insert(id)
                silentVerifyProbes.insert(id)
                refresh(.recordVerify(id))
            } else if integrityAwaitingOrigin.contains(id) {
                refresh(.records(id))
            }
        }
        rereadSshInfo()
        refresh(.engineRecord)
        if engineIntegrityFailure != nil {
            engineIntegrityVerifyAttempted = true
            engineIntegrityChainLocateAttempted = true
            refresh(.engineRecordVerify)
        }
    }

    /// Forgets how the last action ended on each key whose thing `next` changed from `previous`,
    /// in the same history: what the end said may no longer hold. Runs before the actions are
    /// settled on `next`, so an end `next` itself writes stays.
    private func forgetLastEnds(changedFrom previous: RavineProjection, to next: RavineProjection) {
        guard actions.hasLastEnds else { return }
        let keys = actions.lastEndsToForget { key in
            switch key {
            case .computer(let c): previous.computer(c)?.state != next.computer(c)?.state
            case .networkMode(let c): previous.computer(c)?.networkMode != next.computer(c)?.networkMode
            case .host(let c, let host):
                previous.computer(c)?.hosts.contains(host) != next.computer(c)?.hosts.contains(host)
                    || previous.computer(c)?.readHosts.contains(host) != next.computer(c)?.readHosts.contains(host)
            case .attachment(let s, let c):
                previous.attachments.contains { $0.secret == s && $0.computer == c }
                    != next.attachments.contains { $0.secret == s && $0.computer == c }
            case .secret(let s): previous.secrets.contains { $0.id == s } != next.secrets.contains { $0.id == s }
            case .link(let l): previous.links.contains { $0.id == l } != next.links.contains { $0.id == l }
            case .port(let p): previous.ports.first { $0.id == p } != next.ports.first { $0.id == p }
            case .newPort(let c, let guest):
                previous.ports.contains { $0.computer == c && $0.guestPort == guest }
                    != next.ports.contains { $0.computer == c && $0.guestPort == guest }
            case .portGrant(let c, let first, let last):
                previous.portGrants.contains(PortRange(computer: c, first: first, last: last))
                    != next.portGrants.contains(PortRange(computer: c, first: first, last: last))
            case .newComputer(let name): previous.computers.contains { $0.name == name } != next.computers.contains { $0.name == name }
            case .newSecret(let name): previous.secrets.contains { $0.name == name } != next.secrets.contains { $0.name == name }
            case .askUnlisted(let c): previous.computer(c)?.askUnlisted != next.computer(c)?.askUnlisted
            case .askLine(let c, let line):
                previous.askLines.first { $0.computer == c && $0.line == line }
                    != next.askLines.first { $0.computer == c && $0.line == line }
            case .extensionOn(let c, let id):
                previous.extensions.first { $0.computer == c && $0.id == id }
                    != next.extensions.first { $0.computer == c && $0.id == id }
            case .extension(let id): previous.extensions.contains { $0.id == id } != next.extensions.contains { $0.id == id }
            case .service(let c, let port):
                previous.computer(c)?.services.first { $0.port == port } != next.computer(c)?.services.first { $0.port == port }
            case .serviceRule(let c, let id):
                previous.rules.first { $0.computer == c && $0.rule.id == id } != next.rules.first { $0.computer == c && $0.rule.id == id }
            }
        }
        guard !keys.isEmpty else { return }
        actions.forgetLastEnds(keys)
    }

    /// Takes how operations ended from `events` of the history shown.
    private func noteOperations(_ events: [EventRecord]) {
        var openings: Set<UInt64> = []
        for record in events {
            switch record.event {
            case .operationFinished(let op, let outcome, let computer):
                completedOpsInHistory.record(op, outcome)
                // One whose end is not known may have opened it.
                if case .failed(let why) = outcome, why != .outcomeUnknown,
                   openings.contains(op) || projection?.operation(op)?.kind == .openLink {
                    noteLinkNotOpened(op, computer: computer)
                }
            case .operationStarted(let started):
                if started.kind == .openLink { openings.insert(started.op) }
                if started.kind == .importFiles, let c = started.computer { importsByComputer[c] = .copying(op: started.op) }
            case .filesImported(let e):
                importsByComputer[e.computer] = .ended(e)
            default:
                break
            }
        }
    }

    /// Says that the browser did not open an approved link. Where the link comes back to a port, the
    /// approval ends once the port is open, and the browser is asked only then: no action waits for it.
    /// An action that does tells its own end.
    private func noteLinkNotOpened(_ op: UInt64, computer: UInt64?) {
        let isWaitedFor = actions.underWay.contains { action in
            if case .waitingOp(let waited, _, _) = action.phase { return waited == op }
            return false
        }
        if !isWaitedFor { toasts.push(.error, UserText.linkNotOpened(in: computer.flatMap { projection?.computer($0)?.name })) }
    }

    /// What depends on the projection: names, tabs, navigation, caches, History.
    private func projectionChanged(rebuildHistory shouldRebuildHistory: Bool = true) {
        guard let p = projection else { return }
        for c in p.computers where observedComputerNames[c.id] != c.name { observedComputerNames[c.id] = c.name }
        syncPeerTabs()
        let present = Set(p.computers.map(\.id))
        if case .computer(let id) = activeView, !present.contains(id) { activeView = .overview }
        pruneComputers(keeping: present)
        syncImports(p)
        updateFleetSummary()
        if shouldRebuildHistory { rebuildHistory() }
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
        for id in Array(feeds.keys) where !recordsKept.contains(id) {
            feeds[id]?.setVerifyFailure(nil)
            feeds.removeValue(forKey: id)?.clearRecord()
        }
        let absent: (UInt64) -> Bool = { !present.contains($0) }
        drop(&checkpointsByComputer, where: absent)
        drop(&recordsByComputer) { !recordsKept.contains($0) }
        recordReadings = recordReadings.filter { $0.key.computer.map(recordsKept.contains) ?? true }
        recordReadIn = recordReadIn.filter { $0.key.computer.map(recordsKept.contains) ?? true }
        keep(&recordVersionByComputer, recordsKept)
        keep(&recordStatsByComputer, recordsKept)
        drop(&recordVerifyByComputer) { !recordsKept.contains($0) }
        drop(&recordHeadByComputer, where: absent)
        if !integrityVerifyAttempted.isEmpty { integrityVerifyAttempted = integrityVerifyAttempted.filter { recordsKept.contains($0) } }
        if !integrityChainLocateAttempted.isEmpty { integrityChainLocateAttempted = integrityChainLocateAttempted.filter { recordsKept.contains($0) } }
        if !silentVerifyProbes.isEmpty { silentVerifyProbes = silentVerifyProbes.filter { recordsKept.contains($0) } }
        if !integrityCheckAncestors.isEmpty { integrityCheckAncestors = integrityCheckAncestors.filter { recordsKept.contains($0) } }
        if !integrityAwaitingOrigin.isEmpty { integrityAwaitingOrigin = integrityAwaitingOrigin.filter { recordsKept.contains($0) } }
        drop(&opinionsByComputer, where: absent); drop(&hostsByComputer, where: absent); drop(&sshInfoByComputer, where: absent)
        keep(&scopeByComputer); keep(&lensByComputer); keep(&importsByComputer)
        drop(&receiptsByQuery) { !present.contains($0.computer) }
        drop(&extensionInspects) { $0.computer.map(absent) ?? false }
        drop(&panelViews) { !present.contains($0.computer) }
        if diffCache.keys.contains(where: { !present.contains($0.computer) }) {
            retire(diffCache.removeAll { !present.contains($0.computer) })
        }
        let receiptGone: (ReceiptKey) -> Bool = { if case .between(let c, _, _) = $0 { return !present.contains(c) }; return false }
        if receiptDetailCache.keys.contains(where: receiptGone) { retire(receiptDetailCache.removeAll(where: receiptGone)) }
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
        endEveryAction(newHistory: true)
        for feed in feeds.values { feed.setVerifyFailure(nil); feed.clearRecord() }
        fleetRecorderStatus = nil
        checkpointsByComputer = [:]; recordsByComputer = [:]; recordVersionByComputer = [:]; recordStatsByComputer = [:]
        engineRecord = .idle; engineRecordVerify = .idle; engineIntegrityFailure = nil
        engineStatus = .idle; extensionList = .idle; trafficPanels = .idle
        secretList = .idle
        recordVerifyByComputer = [:]; recordHeadByComputer = [:]; opinionsByComputer = [:]
        integrityVerifyAttempted.removeAll(); integrityChainLocateAttempted.removeAll()
        silentVerifyProbes.removeAll(); integrityCheckAncestors.removeAll(); integrityAwaitingOrigin.removeAll()
        engineIntegrityVerifyAttempted = false; engineIntegrityChainLocateAttempted = false; engineSilentVerifyProbe = false
        hostsByComputer = [:]; sshInfoByComputer = [:]; receiptsByQuery = [:]
        receiptDetailCache.removeAll(); diffCache.removeAll()
        extensionInspects = [:]; panelViews = [:]
        if extensionImport != .importing { extensionImport = .idle }
        completedOpsInHistory = CompletedOps(); importsByComputer = [:]
        observedComputerNames = [:]; historyComputerNames = [:]; historyEntries = []
        historyGeneration += 1; liveEvents = []; liveEventsSkippedTo = nil; historyLacksEvents = false
        recordItemsByComputer = [:]; engineRecordItems = []; recordReadings = [:]; recordReadIn = [:]
        scopeByComputer = [:]; lensByComputer = [:]; historyFilter = nil; historyComputers = []
        activeView = .overview; peerTabOrder = savedPeerTabOrder(history)
    }

    /// Drops every read under way or asked, of every entry: none of their answers will be
    /// kept, and every one waiting on them is told at once. Values read stay.
    private func abandonAll() {
        func idle<V>(_ s: inout LoadState<V>) { if s.isLoading { _ = s.abandon() } }
        func idle<K: Hashable, V>(_ d: inout [K: LoadState<V>]) {
            guard d.values.contains(where: \.isLoading) else { return }
            for key in Array(d.keys) { _ = d[key]?.abandon() }
        }
        func idle<K: Hashable, V>(_ c: inout LRUCache<K, LoadState<V>>) {
            if c.keys.contains(where: { c.peek($0)?.isLoading == true }) { c.modifyAll { _ = $0.abandon() } }
        }
        idle(&engineStatus); idle(&engineRecord); idle(&engineRecordVerify); idle(&extensionList); idle(&trafficPanels); idle(&secretList)
        idle(&checkpointsByComputer); idle(&recordsByComputer); idle(&recordVerifyByComputer); idle(&recordHeadByComputer)
        integrityVerifyAttempted.removeAll(keepingCapacity: true)
        integrityChainLocateAttempted.removeAll(keepingCapacity: true)
        silentVerifyProbes.removeAll(keepingCapacity: true)
        engineIntegrityVerifyAttempted = false
        engineIntegrityChainLocateAttempted = false
        engineSilentVerifyProbe = false
        idle(&opinionsByComputer); idle(&hostsByComputer); idle(&sshInfoByComputer)
        idle(&receiptsByQuery); idle(&extensionInspects); idle(&panelViews)
        idle(&receiptDetailCache); idle(&diffCache)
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
        return computer.op != nil || computer.state.isTransitional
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
        // What the engine's rows may not tell any more once it took the call.
        let intent: GhostIntent?
        switch action {
        case .closePort(let port):
            intent = action.ghostIntent(closingGuestPort: projection?.ports.first { $0.id == port }?.guestPort)
        case .removeServiceRule(let computer, let id):
            let rule = projection?.rules.first { $0.computer == computer && $0.rule.id == id }?.rule
            let letsHostThrough = rule.map { $0.action == .allow && $0.namesWholeHost } ?? false
            intent = action.ghostIntent(closingGuestPort: nil, revokedHost: letsHostThrough ? rule?.host : nil)
        default:
            intent = action.ghostIntent
        }
        actions.start(ActionUnderWay(id: id, key: key, kind: kind, connectionId: c.id, phase: .sending, intent: intent))
        if kind == .setUpComputer || kind == .setUpComputerWithCopyIn { setupsBegan[id] = Date() }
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
        let needs = AttachNeeds(secret: secretRow, computer: row, rules: projection.rules)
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

    /// What the open preview `port` asks for before it serves anyone, asked of the engine now. The
    /// answer goes to the caller alone: the store keeps none of it and traces none of it.
    public func previewKey(port: UInt64) async -> Result<PreviewKey, RavineError> {
        guard case .live(let c) = phase, projection != nil else { return .failure(notConnected) }
        let client = c.client
        // Before the reads that wait: a person asked for the window that needs it.
        let answer = await tracked {
            await c.calls.submit(.action) { () throws(RavineError) -> PreviewKey in try client.portsPreviewKey(port: port) }
        }
        if case .failure(let error) = answer, Self.readLostItsConnection(error) {
            replaceConnection(c.id, reason: Self.replacementReason(error))
        }
        return answer
    }

    /// Says that a preview could not be shown, as an open that `error` refused is said.
    public func previewFailed(_ error: RavineError) {
        toasts.push(.error, host.placed(ActionEnd.refused(error).text ?? error.userMessage))
    }

    /// Says that making `computer` from `recipe` failed, once no dialog says it.
    public func recipeFailed(computer: String, recipe: String, _ why: String) {
        toasts.push(.error, UserText.recipeFailed(computer, from: recipe, why))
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

    /// What the person reads of `ended`: nil for `done`. A sign-in refused for its port names the port, while
    /// the state shown holds the link.
    public func text(of ended: ActionEnded) -> String? {
        let code: RavineErrorCode? = switch ended.end {
        case .refused(let error): error.code
        case .failed(let code): code
        case .done, .unknown: nil
        }
        if ended.kind == .approveLink, code == .portBusy, case .link(let id) = ended.key {
            return UserText.signInPortBusy(projection?.links.first { $0.id == id }?.callbackPort)
        }
        return ended.text
    }

    /// What the person is told of an end that came from `phase`: a secret's placeholder once
    /// the state shown holds what the action made, or why it was not done. Returns true for an
    /// unknown end the person was not told of yet, which the caller says: one whose outcome
    /// became unknown was told then (`UserText.outcomeUnknown`).
    private func actionEnded(_ ended: ActionEnded, from phase: ActionPhase) -> Bool {
        traceAction("store.action.end", ended.id, ended.kind, ended.key, ["end": Self.traceName(ended.end)])
        let setupBegan = setupsBegan.removeValue(forKey: ended.id)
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
            toasts.push(notSent ? .warning : .error, host.placed(text(of: ended) ?? error.userMessage))
        case .failed(let code):
            let fallback = host.placed(text(of: ended) ?? UserText.operationFailed(code))
            if let began = setupBegan, code == .driverFailed, let dir = dataDirectory, !dir.isEmpty {
                // The engine says there why it has no Linux image, before the setup fails for it. What
                // an earlier setup left there says nothing of this one.
                spawn { [weak self] in
                    let status = await Self.readBaseImageStatus(dir, since: began)
                    self?.toasts.push(.error, status?.failureDiagnostic ?? fallback)
                }
            } else {
                toasts.push(.error, fallback)
            }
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

    private enum ErrorDisposition {
        case connectionLost, historyOrClosed, ambiguousOnly, refusal

        static func classify(_ code: RavineErrorCode) -> Self {
            switch code {
            case .outcomeUnknown, .engineUnreachable, .sessionEvicted, .invalidHandle,
                 .versionUnsupported, .unauthenticated, .socketPathTooLong: .connectionLost
            case .historyChanged, .handleClosed: .historyOrClosed
            case .protocolViolation, .outOfMemory, .unknown: .ambiguousOnly
            case .invalidInput, .numberTooLow, .contentDiffers, .sourceFull, .tableFull, .recordBehind, .notAllowed,
                 .diskTooSmall, .unknownComputer, .invalidState, .operationUnderWay, .computerRunning, .invalidHost,
                 .duplicateSecretName, .emptyHosts, .unknownSecret, .unknownCheckpoint, .unknownLink, .portBusy,
                 .expired, .unknownPort, .notSupportedInMvp, .unknownReceipt, .writeFailed, .stateDamaged, .logDamaged,
                 .driverFailed, .changedSinceShown, .unknownExtension, .shippedWithRavine, .extensionEnabled,
                 .manifestRefused, .alreadyImported, .extensionInstalled, .extensionNotInstalled, .unknownPanel,
                 .panelRefused, .ruleIdTaken, .sourceUnreadable, .destinationExists, .importTooLarge, .sourceChanged,
                 .guestDiskFull, .nothingToImport, .invalidPort, .serviceGranted, .unknownService, .onceOnly,
                 .portGrantOverlaps, .unknownPortGrant, .invalidArgument, .notInitialized, .alreadyInitialized,
                 .leftOpen, .invalidBuffer: .refusal
            }
        }
    }

    nonisolated static func outcomeIsUnknown(_ error: RavineError) -> Bool {
        guard case .failed(let code, _) = error else { return true }
        let d = ErrorDisposition.classify(code)
        return d == .connectionLost || d == .ambiguousOnly
    }

    nonisolated static func readLostItsConnection(_ error: RavineError) -> Bool {
        guard case .failed(let code, _) = error else { return false }
        let d = ErrorDisposition.classify(code)
        return d == .connectionLost || d == .historyOrClosed
    }

    private static func replacementReason(_ error: RavineError) -> ResyncReason {
        switch error.code {
        case .historyChanged: .historyMismatch
        case .sessionEvicted: .sessionEvicted
        default: .reconnected
        }
    }

    public func dismissToast(_ id: UInt64) { toasts.dismiss(id) }

    // Reads
    @discardableResult public func loadEngineStatus() async -> Bool { await read(.engineStatus) }
    @discardableResult public func loadCheckpoints(computer c: UInt64) async -> Bool { await read(.checkpoints(c)) }
    @discardableResult public func loadRecords(computer c: UInt64, full: Bool = false) async -> Bool { await read(.records(c), full: full) }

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
        // Whether the recorder is behind is in no event.
        refresh(.engineStatus)
        let computers = fleetSummary.computers.filter { !activeOnly || $0.state == .running }.map(\.id)
        deferringHistoryRebuild = true
        await FleetRecordFollower.poll(computers) { id in
            guard case .live(let current) = phase, current.id == connection.id else { return false }
            guard let row = projection?.computer(id), !activeOnly || row.state == .running,
                  recordsByComputer[id]?.isLoading != true
            else { return true }
            _ = await loadRecords(computer: id)
            return true
        }
        deferringHistoryRebuild = false
        fleetRecordFollower.end()
        if deferredHistoryRebuildNeeded {
            deferredHistoryRebuildNeeded = false
            rebuildHistory()
            await historySettled()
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
        let rows = Dictionary(projection.computers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let waiting = projection.links.reduce(into: [UInt64: Int]()) { $0[$1.computer, default: 0] += 1 }
        let computers = peerTabOrder.compactMap { id -> FleetComputerSummary? in
            guard let row = rows[id] else { return nil }
            let feed = feeds[id]
            let hasDroppedAncestorFailure = forkAncestors(of: id).contains { ancestor in
                rows[ancestor] == nil && feeds[ancestor]?.recordFailedVerify == true
            }
            return FleetComputerSummary(
                id: id, name: row.name, state: row.state, networkMode: row.networkMode,
                sshAlias: sshInfoByComputer[id]?.value?.sshAlias, waitingLinkCount: waiting[id, default: 0],
                recentRefusedCount: feed?.aperture.refusedCount ?? 0, hasRecentGap: feed?.aperture.hasRecentGap ?? false,
                hasVerifyFailure: feed?.recordFailedVerify == true || hasDroppedAncestorFailure, pauseCause: row.pauseCause)
        }
        let lag = fleetRecorderStatus.map { $0.eventSeq - min($0.eventSeq, $0.recorderAckedSeq) }
        let next = FleetSummary(computers: computers, totalWaitingLinks: projection.links.count,
                                secretCount: projection.secrets.count,
                                recorderState: fleetRecorderStatus?.recorderState, recorderLag: lag)
        if fleetSummary != next { fleetSummary = next }
    }

    private func forkParent(of computer: UInt64) -> UInt64? {
        if let parent = projection?.computer(computer)?.parentComputer { return parent }
        if case .fork(let parent, _) = ReceiptCut.origin(of: computer, store: self) { return parent }
        return nil
    }

    /// Fork ancestors of `computer`, nearest first, stepping through both present and dropped
    /// ancestors whose loaded record names their own parent.
    public func forkAncestors(of computer: UInt64) -> [UInt64] {
        var out: [UInt64] = []
        var seen: Set<UInt64> = [computer]
        var at = computer
        while let parent = forkParent(of: at), seen.insert(parent).inserted {
            out.append(parent)
            at = parent
        }
        return out
    }

    /// The nearest fork ancestor of `computer` (present or dropped) whose record has a confirmed
    /// integrity failure, if any. Accesses each ancestor's `@Observable` feed so the views update
    /// when damage is discovered or cleared.
    public func damagedAncestor(of computer: UInt64) -> (computer: UInt64, pin: VerifyPin)? {
        for ancestor in forkAncestors(of: computer) {
            if let pin = feed(ancestor).verifyFailure, !pin.couldNotCheck {
                return (ancestor, pin)
            }
        }
        return nil
    }

    private func continueAncestorWalk(above computer: UInt64, visited: Set<UInt64>) {
        guard let parent = forkParent(of: computer) else {
            // If a dropped ancestor verified intact before its own record was loaded, fetch its
            // record once so `ReceiptCut.origin` can reveal whether it was forked from a grandparent.
            if projection?.computer(computer) == nil,
               recordsByComputer[computer]?.value == nil,
               keeps(.records(computer)) {
                integrityAwaitingOrigin.insert(computer)
                refresh(.records(computer))
            }
            return
        }
        var nextVisited = visited
        guard nextVisited.insert(parent).inserted else { return }
        guard keeps(.recordVerify(parent)) else { return }
        // Mark `parent` for continuation BEFORE checking `isLoading` so an already in-flight verify
        // on `parent` will keep walking to its own parent if it passes.
        integrityCheckAncestors.insert(parent)
        if recordVerifyByComputer[parent]?.isLoading == true { return }
        if feeds[parent]?.recordFailedVerify == true {
            integrityCheckAncestors.remove(parent)
            if projection?.computer(parent) == nil { updateFleetSummary() }
            return
        }
        if integrityVerifyAttempted.insert(parent).inserted {
            if feeds[parent]?.verifyFailure == nil { silentVerifyProbes.insert(parent) }
            refresh(.recordVerify(parent))
        } else {
            integrityCheckAncestors.remove(parent)
            // Only skip past `parent` if it actually verified intact on this connection (not after an
            // unrun/refused check).
            if recordVerifyByComputer[parent]?.value?.ok == true, recordVerifyByComputer[parent]?.error == nil {
                continueAncestorWalk(above: parent, visited: nextVisited)
            }
        }
    }

    private func recordVerifySettled(_ result: Result<RecordVerify, RavineError>, computer: UInt64) {
        let wasSilent = silentVerifyProbes.remove(computer) != nil
        let feed = feed(computer)
        if case .failure(let error) = result, error.code != .logDamaged, wasSilent, feed.verifyFailure == nil {
            integrityVerifyAttempted.remove(computer)
            if !Self.readLostItsConnection(error) { integrityCheckAncestors.remove(computer) }
            return
        }
        let hadFailure = feed.recordFailedVerify
        feed.settleVerify(result)
        if hadFailure != feed.recordFailedVerify { updateFleetSummary() }
        switch result {
        case .success(let verdict) where verdict.ok:
            integrityVerifyAttempted.insert(computer)
            integrityChainLocateAttempted.remove(computer)
            if integrityCheckAncestors.remove(computer) != nil {
                continueAncestorWalk(above: computer, visited: [computer])
            }
        case .success:
            integrityCheckAncestors.remove(computer)
        case .failure(let error):
            if error.code == .logDamaged || !Self.readLostItsConnection(error) {
                integrityCheckAncestors.remove(computer)
            }
        }
    }

    private func engineRecordVerifySettled(_ result: Result<RecordVerify, RavineError>) {
        let wasSilent = engineSilentVerifyProbe
        engineSilentVerifyProbe = false
        if case .failure(let error) = result, error.code != .logDamaged, wasSilent, engineIntegrityFailure == nil {
            engineIntegrityVerifyAttempted = false
            return
        }
        let next: VerifyPin? = switch result {
        case .success(let verdict) where verdict.ok:
            nil
        case .success(let verdict):
            VerifyPin(
                seq: verdict.firstBadSeq,
                message: verdict.firstBadSeq.map { "Failed at seq \($0)" } ?? "Engine record failed verification",
                checkedLines: verdict.checkedLines)
        case .failure(let error) where error.code != .logDamaged:
            engineIntegrityFailure?.couldNotCheck != false
                ? VerifyPin(seq: nil, message: error.userMessage, checkedLines: nil, couldNotCheck: true)
                : engineIntegrityFailure
        case .failure(let error):
            VerifyPin(
                seq: engineIntegrityFailure?.seq,
                message: error.userMessage,
                checkedLines: engineIntegrityFailure?.checkedLines)
        }
        if case .success(let verdict) = result, verdict.ok {
            engineIntegrityVerifyAttempted = true
            engineIntegrityChainLocateAttempted = false
        }
        if engineIntegrityFailure != next { engineIntegrityFailure = next }
    }

    private func noteIntegrityDamage(
        computer id: UInt64, error: RavineError, pinImmediately: Bool, mayBeAncestor: Bool
    ) {
        guard keeps(.recordVerify(id)) else { return }
        let feed = feed(id)
        if pinImmediately {
            let hadFailure = feed.recordFailedVerify
            feed.noteIntegrityFailure(error)
            if hadFailure != feed.recordFailedVerify { updateFleetSummary() }
            silentVerifyProbes.remove(id)
            if mayBeAncestor { integrityCheckAncestors.insert(id) }
            if feed.verifyFailure?.seq == nil,
               integrityChainLocateAttempted.insert(id).inserted {
                integrityVerifyAttempted.insert(id)
                if recordVerifyByComputer[id]?.isLoading != true {
                    refresh(.recordVerify(id))
                }
            }
            return
        }
        if feed.recordFailedVerify {
            if feed.verifyFailure?.seq == nil,
               integrityChainLocateAttempted.insert(id).inserted {
                integrityVerifyAttempted.insert(id)
                silentVerifyProbes.remove(id)
                if recordVerifyByComputer[id]?.isLoading != true {
                    refresh(.recordVerify(id))
                }
            }
            return
        }
        if mayBeAncestor { integrityCheckAncestors.insert(id) }
        if recordVerifyByComputer[id]?.isLoading == true { return }
        if integrityVerifyAttempted.insert(id).inserted {
            if feed.verifyFailure == nil { silentVerifyProbes.insert(id) }
            refresh(.recordVerify(id))
        } else if mayBeAncestor {
            integrityCheckAncestors.remove(id)
            continueAncestorWalk(above: id, visited: [id])
        }
    }

    private func noteEngineIntegrityDamage(_ error: RavineError, pinImmediately: Bool) {
        if pinImmediately {
            let next = VerifyPin(
                seq: engineIntegrityFailure?.seq,
                message: error.userMessage,
                checkedLines: engineIntegrityFailure?.checkedLines)
            if engineIntegrityFailure != next { engineIntegrityFailure = next }
            engineSilentVerifyProbe = false
            if engineIntegrityFailure?.seq == nil, !engineIntegrityChainLocateAttempted {
                engineIntegrityChainLocateAttempted = true
                engineIntegrityVerifyAttempted = true
                if !engineRecordVerify.isLoading { refresh(.engineRecordVerify) }
            }
            return
        }
        if engineIntegrityFailure?.couldNotCheck == false {
            if engineIntegrityFailure?.seq == nil, !engineIntegrityChainLocateAttempted {
                engineIntegrityChainLocateAttempted = true
                engineIntegrityVerifyAttempted = true
                engineSilentVerifyProbe = false
                if !engineRecordVerify.isLoading { refresh(.engineRecordVerify) }
            }
            return
        }
        if engineRecordVerify.isLoading { return }
        if !engineIntegrityVerifyAttempted {
            engineIntegrityVerifyAttempted = true
            if engineIntegrityFailure == nil { engineSilentVerifyProbe = true }
            refresh(.engineRecordVerify)
        }
    }

    private func receiptComputer(for receiptId: UInt64) -> UInt64? {
        if let detail = receiptDetailCache.peek(.receipt(receiptId))?.value { return detail.summary.computer }
        for state in receiptsByQuery.values {
            if let match = state.value?.first(where: { $0.id == receiptId }) { return match.computer }
        }
        return nil
    }

    private func noteReadIntegrityDamage(for key: ReadKey, error: RavineError) {
        guard error.code == .logDamaged else { return }
        switch key {
        case .recordVerify, .engineRecordVerify, .opinions:
            return
        case .records(let id):
            noteIntegrityDamage(computer: id, error: error, pinImmediately: true, mayBeAncestor: false)
        case .engineRecord:
            noteEngineIntegrityDamage(error, pinImmediately: true)
        case .recordHead(let id), .checkpoints(let id), .hosts(let id), .sshInfo(let id):
            noteIntegrityDamage(computer: id, error: error, pinImmediately: false, mayBeAncestor: false)
        case .panel(let k):
            noteIntegrityDamage(computer: k.computer, error: error, pinImmediately: false, mayBeAncestor: false)
        case .receipts(let q):
            noteIntegrityDamage(computer: q.computer, error: error, pinImmediately: false, mayBeAncestor: false)
        case .extensionInspect(let k):
            if let id = k.computer {
                noteIntegrityDamage(computer: id, error: error, pinImmediately: false, mayBeAncestor: false)
            } else {
                noteEngineIntegrityDamage(error, pinImmediately: false)
            }
        case .diff(let d):
            noteIntegrityDamage(computer: d.computer, error: error, pinImmediately: false, mayBeAncestor: true)
        case .receipt(.between(let id, _, _)):
            noteIntegrityDamage(computer: id, error: error, pinImmediately: false, mayBeAncestor: true)
        case .receipt(.receipt(let rid)):
            if let id = receiptComputer(for: rid) {
                noteIntegrityDamage(computer: id, error: error, pinImmediately: false, mayBeAncestor: true)
            }
        case .engineStatus, .extensions, .secrets, .trafficPanels:
            noteEngineIntegrityDamage(error, pinImmediately: false)
        }
    }

    /// Reads the engine's own record as `loadRecords` reads a computer's.
    @discardableResult public func loadEngineRecord(full: Bool = false) async -> Bool { await read(.engineRecord, full: full) }
    /// Reads one newest-first page from the record on disk (paging older lines or searching the
    /// full record) and records the scope's exact on-disk totals.
    public func browseRecord(_ query: RecordBrowseQuery) async -> Result<RecordBrowsePage, RavineError> {
        guard case .live(let c) = phase else {
            return .failure(.failed(.engineUnreachable, message: connectionState.userMessage))
        }
        let client = c.client, calls = c.calls, connId = c.id
        let result = await calls.submit(.read) { () throws(RavineError) -> RecordBrowsePage in
            try client.recordBrowse(query)
        }
        guard case .live(let now) = phase, now.id == connId else {
            return .failure(.failed(.engineUnreachable, message: connectionState.userMessage))
        }
        if case .success(let page) = result, let computer = query.computer {
            let stats = RecordDiskStats(totalLines: page.totalLines, reportCount: page.reportCount)
            if recordStatsByComputer[computer] != stats { recordStatsByComputer[computer] = stats }
        } else if case .failure(let error) = result, error.code == .logDamaged {
            if let computer = query.computer {
                noteIntegrityDamage(computer: computer, error: error, pinImmediately: true, mayBeAncestor: false)
            } else {
                noteEngineIntegrityDamage(error, pinImmediately: true)
            }
        }
        return result
    }
    /// Reads exact on-disk line and report counts for `computer` without scanning record blocks.
    public func loadRecordStats(computer c: UInt64) async {
        _ = await browseRecord(RecordBrowseQuery(computer: c, limit: 0))
    }
    @discardableResult public func loadRecordHead(computer c: UInt64) async -> Bool { await read(.recordHead(c)) }
    @discardableResult public func verifyRecord(computer c: UInt64) async -> Bool {
        silentVerifyProbes.remove(c)
        return await read(.recordVerify(c))
    }
    @discardableResult public func verifyEngineRecord() async -> Bool {
        engineSilentVerifyProbe = false
        return await read(.engineRecordVerify)
    }
    /// Reads the opinions on from those held.
    @discardableResult public func loadOpinions(computer c: UInt64) async -> Bool { await read(.opinions(c)) }
    @discardableResult public func loadHosts(computer c: UInt64) async -> Bool { await read(.hosts(c)) }
    @discardableResult public func loadSshInfo(computer c: UInt64) async -> Bool { await read(.sshInfo(c)) }
    /// Reads again how each computer asked about is reached: the name of one can be taken by a host of the
    /// person's, or be free again, from one change of the computers to the next.
    func rereadSshInfo() {
        for c in sshInfoByComputer.keys { refresh(.sshInfo(c)) }
    }
    @discardableResult public func loadReceipts(_ key: ReceiptQueryKey) async -> Bool { await read(.receipts(key)) }
    @discardableResult public func loadReceipt(_ key: ReceiptKey) async -> Bool { await read(.receipt(key)) }
    @discardableResult public func loadDiff(_ key: DiffKey) async -> Bool { await read(.diff(key)) }

    /// How long after an answer that waits for lines of the record it is read again: `first`, then
    /// twice as long each time, up to `most`.
    struct ReadAgain: Sendable {
        var first: Duration = .milliseconds(500)
        var most: Duration = .seconds(60)
    }
    @ObservationIgnored var readAgain = ReadAgain()

    /// Reads a diff, and again for as long as it says that lines about its files are on their way:
    /// until it says so no more, the task ends, or the connection is lost.
    public func readDiffUntilWhole(_ key: DiffKey) async {
        await readUntilWhole(.diff(key)) { self.diffCache.peek(key)?.value?.waits ?? false }
    }

    /// Reads a receipt as `readDiffUntilWhole` reads a diff, and `then`, what is shown beside it, after
    /// each answer: the lines the receipt waited for are in the record by then.
    public func readReceiptUntilWhole(_ key: ReceiptKey, then: @MainActor () async -> Void) async {
        await readUntilWhole(.receipt(key), then: then) { self.receiptDetailCache.peek(key)?.value?.waits ?? false }
    }

    /// Reads the opinions of `computer` on, and again for as long as `line`, the one looked at, has
    /// none and may get one: the matcher decides on a line after the record holds it.
    public func readOpinions(computer: UInt64, about line: RecordLine?) async {
        await readUntilWhole(.opinions(computer)) {
            guard let line, OpinionLog.mayBeAbout(line), let log = self.opinionsByComputer[computer]?.value else { return false }
            return log.about(line) == nil
        }
    }

    /// How many times the person asked to read again what failed: what is on screen and was read once is
    /// keyed on it, so that it is read, and waited for, as it was at first.
    public private(set) var triesAgain: UInt64 = 0

    public func tryAgain() { triesAgain += 1 }

    private func readUntilWhole(
        _ key: ReadKey, then: @MainActor () async -> Void = {}, waits: () -> Bool
    ) async {
        var wait = readAgain.first
        let connection = epoch
        while !Task.isCancelled, connectionState.isLive, epoch == connection {
            await read(key)
            await then()
            // A sign that the lines came could itself come before the answer does: only time is waited for.
            guard waits() else { return }
            do { try await Task.sleep(for: wait) } catch { return }
            wait = min(wait * 2, readAgain.most)
        }
    }
    @discardableResult public func loadSecrets() async -> Bool { await read(.secrets) }

    /// The secrets of the state shown whose value the engine no longer has, as on a new Mac.
    public var secretsWithoutValue: [SecretRow] {
        let missing = Set((secretList.value ?? []).filter { $0.valueMissing == true }.map(\.id))
        return missing.isEmpty ? [] : (projection?.secrets ?? []).filter { missing.contains($0.id) }
    }

    /// Why a read failed, for the person. The engine shows no text while it lacks the value of a secret, so
    /// each such secret is named with the way out.
    public func readText(_ error: RavineError) -> String {
        let lost = secretsWithoutValue
        guard error.code == .notAllowed, !lost.isEmpty else { return error.readMessage }
        return UserText.secretValueLost(lost.map(\.name))
    }

    @discardableResult public func loadExtensions() async -> Bool { await read(.extensions) }
    @discardableResult public func loadExtensionInspect(id: String, computer: UInt64?) async -> Bool {
        await read(.extensionInspect(ExtensionInspectKey(id: id, computer: computer)))
    }
    @discardableResult public func loadTrafficPanels() async -> Bool { await read(.trafficPanels) }
    @discardableResult public func loadPanel(_ key: PanelKey) async -> Bool { await read(.panel(key)) }
    public func extensionInspect(id: String, computer: UInt64?) -> LoadState<ExtensionInspect>? {
        extensionInspects[ExtensionInspectKey(id: id, computer: computer)]
    }

    /// Imports a manifest's bytes. Importing changes no computer (`importing-changes-nothing`):
    /// the extension is kept, installed nowhere. A manifest the engine refuses comes back with
    /// its reason, the path to the part refused and what is wrong there in words. Once kept, the list and the panels are read
    /// again.
    @discardableResult
    public func importExtension(manifest: Data) async -> ExtensionImportState {
        guard case .live(let c) = phase, projection != nil else {
            extensionImport = .failed(notConnected)
            toasts.push(.warning, UserText.notConnectedForAction)
            return extensionImport
        }
        guard extensionImport != .importing else { return extensionImport }
        extensionImport = .importing
        return await performExtensionImport(manifest, path: "", on: c)
    }

    /// Imports the manifest file at `url`, read off the main actor and never past the most the
    /// engine takes (`ManifestFile`). A file too large is refused as the engine refuses one; a
    /// file not read says why.
    @discardableResult
    public func importExtension(file url: URL) async -> ExtensionImportState {
        guard extensionImport != .importing else { return extensionImport }
        extensionImport = .importing
        switch await ManifestFile.read(url) {
        case .success(let data):
            guard case .live(let c) = phase, projection != nil else {
                extensionImport = .failed(notConnected)
                toasts.push(.warning, UserText.notConnectedForAction)
                return extensionImport
            }
            return await performExtensionImport(data, path: url.path, on: c)
        case .failure(.tooLarge):
            extensionImport = .refused(ExtensionImportRefusal(code: .manifestRefused, reason: "tooLarge", field: "")
                .explained(path: url.path, manifest: Data()))
        case .failure(.unreadable(let why)):
            extensionImport = .unreadable(why)
        }
        return extensionImport
    }

    /// Imports `manifest`, picked at `path`, or empty for one that came from no file. The engine
    /// never sees the files beside it, so a map or a panel it names is checked first, and one
    /// that is refused keeps the manifest from being sent.
    private func performExtensionImport(_ manifest: Data, path: String, on c: EngineConnection) async -> ExtensionImportState {
        let client = c.client
        let answer = await tracked {
            await c.calls.submit(.action) { () throws(RavineError) -> ExtensionImportResult in
                if let refused = refusedExtensionFile(path: path, manifest: manifest) { return .refused(refused) }
                switch try client.extensionsImport(manifest: manifest) {
                case .imported(let id, let digest): return .imported(id: id, digest: digest)
                case .refused(let refusal): return .refused(refusal.explained(path: path, manifest: manifest))
                }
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
    @discardableResult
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

    private enum ReadAction {
        case ask(full: Bool, on: EngineConnection)
        case run(ReadNumber, full: Bool, on: EngineConnection)
    }

    /// Asks for `key` on the connection shown: starts a read now, or, while one is under way,
    /// joins the one asked after it. Returns the number of the read that answers the ask; nil
    /// when the store reads nothing now. A refused ask leaves no entry behind.
    private func ask(_ key: ReadKey, full: Bool) -> ReadNumber? {
        guard case .live(let c) = phase, keeps(key) else { return nil }
        return route(key, .ask(full: full, on: c))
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
    /// present, its record and verification also while a present computer was forked from it.
    private func keeps(_ key: ReadKey) -> Bool {
        guard let p = projection else { return false }
        guard let c = key.computer else { return true }
        if p.computer(c) != nil { return true }
        switch key {
        case .records, .recordVerify:
            return ancestorsOfPresent(Set(p.computers.map(\.id))).contains(c)
        default:
            return false
        }
    }

    /// Single source mapping each `ReadKey` to its `Slot`, fetch closure, and post-settle hook,
    /// serving both `ask` and follow-up `dispatch`.
    @discardableResult
    private func route(_ key: ReadKey, _ action: ReadAction) -> ReadNumber? {
        func step<V: Sendable & Equatable>(
            _ slot: Slot<V>, kept: @escaping (Result<V, RavineError>) -> Void = { _ in },
            _ body: @escaping @Sendable (any RavineClientProtocol) throws(RavineError) -> V
        ) -> ReadNumber? {
            switch action {
            case .ask(let full, let c):
                let asked = ask(slot, full)
                if case .start(let n, _) = asked { carry(key, n, c, slot, kept: kept, body) }
                return asked.number
            case .run(let n, _, let c):
                carry(key, n, c, slot, kept: kept, body)
                return nil
            }
        }
        func stepRecord(_ computer: UInt64?) -> ReadNumber? {
            switch action {
            case .ask(let full, let c):
                let asked = ask(recordSlot(computer), full)
                if case .start(let n, let f) = asked { carryRecord(computer, n, full: f, on: c) }
                return asked.number
            case .run(let n, let full, let c):
                carryRecord(computer, n, full: full, on: c)
                return nil
            }
        }
        switch key {
        case .engineStatus:
            return step(slot(\.engineStatus), kept: { result in
                if case .success(let status) = result { self.fleetRecorderStatus = status; self.updateFleetSummary() }
            }) { c throws(RavineError) in try c.engineStatus() }
        case .engineRecord: return stepRecord(nil)
        case .engineRecordVerify:
            return step(slot(\.engineRecordVerify), kept: { self.engineRecordVerifySettled($0) }) {
                c throws(RavineError) in try c.recordVerify(computer: nil)
            }
        case .checkpoints(let id): return step(slot(\.checkpointsByComputer, id)) { c throws(RavineError) in try c.checkpointsList(computer: id) }
        case .records(let id): return stepRecord(id)
        case .recordHead(let id): return step(slot(\.recordHeadByComputer, id)) { c throws(RavineError) in try c.recordHead(computer: id) }
        case .recordVerify(let id):
            return step(slot(\.recordVerifyByComputer, id), kept: { self.recordVerifySettled($0, computer: id) }) {
                c throws(RavineError) in try c.recordVerify(computer: id)
            }
        case .opinions(let id):
            switch action {
            case .ask(let full, let c):
                let asked = ask(slot(\.opinionsByComputer, id), full)
                if case .start(let n, _) = asked { carryOpinions(id, n, on: c) }
                return asked.number
            case .run(let n, _, let c):
                carryOpinions(id, n, on: c)
                return nil
            }
        case .hosts(let id): return step(slot(\.hostsByComputer, id)) { c throws(RavineError) in try c.networkListHosts(computer: id) }
        case .sshInfo(let id):
            return step(slot(\.sshInfoByComputer, id), kept: { _ in self.updateFleetSummary() }) { c throws(RavineError) in try c.computersSshInfo(computer: id) }
        case .receipts(let q):
            return step(slot(\.receiptsByQuery, q)) { c throws(RavineError) in try c.receiptsList(computer: q.computer, sinceNs: q.sinceNs, untilNs: q.untilNs) }
        case .receipt(let receipt):
            return step(receiptSlot(receipt)) { c throws(RavineError) in
                switch receipt {
                case .receipt(let id): try c.receiptsGet(receipt: id)
                case .between(let comp, let from, let to): try c.receiptsGetBetween(computer: comp, from: from, to: to)
                }
            }
        case .diff(let d): return step(diffSlot(d)) { c throws(RavineError) in try c.checkpointsDiff(computer: d.computer, from: d.from, to: d.to) }
        case .extensions: return step(slot(\.extensionList)) { c throws(RavineError) in try c.extensionsList() }
        case .secrets: return step(slot(\.secretList)) { c throws(RavineError) in try c.secretsList() }
        case .extensionInspect(let k): return step(slot(\.extensionInspects, k)) { c throws(RavineError) in try c.extensionsInspect(id: k.id, computer: k.computer) }
        case .trafficPanels: return step(slot(\.trafficPanels)) { c throws(RavineError) in try c.panelsList(where: .traffic) }
        case .panel(let k): return step(slot(\.panelViews, k)) { c throws(RavineError) in try c.panelsShow(computer: k.computer, extension: k.extension, panel: k.panel) }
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

    /// Reads a computer's opinions on from those held, each ask of it a call of its own: other reads
    /// are answered in between.
    private func carryOpinions(_ computer: UInt64, _ n: ReadNumber, on c: EngineConnection) {
        let slot = slot(\.opinionsByComputer, computer)
        let client = c.client, calls = c.calls
        var reading = OpinionReading(from: slot.get()?.value)
        spawn {
            while let ask = reading.ask {
                let answer = await calls.submit(.read) { () throws(RavineError) -> OpinionPage in
                    try client.recordOpinions(computer: computer, limit: ask.limit, afterLine: ask.afterLine)
                }
                switch answer {
                case .success(let page): reading = await Self.taking(page, in: reading)
                case .failure(let error):
                    self.settle(.opinions(computer), n, c, slot, .failure(error))
                    return
                }
                // Dropped meanwhile: nobody waits for the rest.
                guard slot.get()?.reading?.current == n else { return }
            }
            self.settle(.opinions(computer), n, c, slot, .success(reading.log))
        }
    }

    /// `reading` with `page` taken in, off the main actor.
    @concurrent private nonisolated static func taking(_ page: OpinionPage, in reading: OpinionReading) async -> OpinionReading {
        var next = reading
        next.take(page)
        return next
    }

    /// Reads a record, the engine's own when `computer` is nil, past the lines held now: each piece of it a
    /// call of its own, so that an action never waits behind more than one.
    private func carryRecord(_ computer: UInt64?, _ n: ReadNumber, full: Bool, on c: EngineConnection) {
        let key: ReadKey = computer.map { .records($0) } ?? .engineRecord
        let slot = recordSlot(computer)
        let client = c.client, calls = c.calls
        var readIn = epoch
        let sameEngine = recordReadIn[key] == readIn
        var reading: RecordReading
        if let cut = recordReadings[key], cut.full == full {
            reading = cut
            reading.goOn(sameEngine: sameEngine)
        } else {
            reading = RecordReading(
                computer: computer, before: slot.get()?.value, full: full, sameEngine: sameEngine, nowNs: Self.recordClockNs())
        }
        recordReadings[key] = nil
        spawn {
            while !reading.isWhole {
                if self.epoch != readIn {
                    readIn = self.epoch
                    reading.goOn(sameEngine: false)
                }
                let sofar = reading
                let answer = await calls.submit(.read) { () throws(RavineError) -> RecordReading in
                    var next = sofar
                    try next.readPiece(from: client)
                    return next
                }
                switch answer {
                case .success(let next):
                    // Dropped meanwhile: nobody waits for the rest.
                    guard slot.get()?.reading?.current == n else { return }
                    // The engine may have started again as it was read: it is asked again, after a look at the
                    // last line of the pieces before it.
                    guard self.epoch == readIn else { continue }
                    reading = next
                    self.recordReadings[key] = next
                    self.recordReadIn[key] = readIn
                case .failure(let error):
                    self.recordFailed(computer, key, n, c, slot, error)
                    return
                }
            }
            let ended = await reading.ended(
                items: computer.map { self.recordItemsByComputer[$0] ?? [] } ?? self.engineRecordItems,
                unplacedTime: computer.flatMap { self.feeds[$0]?.unplacedUnreadableTime }, nowNs: Self.recordClockNs())
            let settled = self.settle(key, n, c, slot, .success(ended.log)) { _ in
                self.recordReadings[key] = nil
                if let computer {
                    if ended.changed { self.recordLinesChanged(computer) }
                    if let items = ended.items {
                        self.recordItemsByComputer[computer] = items
                        self.tellPauseGoneBy(computer)
                    }
                    if let update = ended.feed {
                        let feed = self.feed(computer)
                        self.updateApertureAlerts(feed) {
                            feed.settle(log: ended.log, changed: ended.changed, update: update, nowNs: ended.apertureNowNs)
                        }
                    }
                } else if let items = ended.items {
                    self.engineRecordItems = items
                }
            }
            if settled && ended.historyDirty { self.rebuildHistory() }
            if settled, let computer, self.integrityAwaitingOrigin.remove(computer) != nil {
                self.continueAncestorWalk(above: computer, visited: [computer])
            }
        }
    }

    /// A piece of a record was refused, or its connection is gone. The pieces before it are kept for the next
    /// read, unless the engine cannot read the record at all: then the lines held go too.
    private func recordFailed(
        _ computer: UInt64?, _ key: ReadKey, _ n: ReadNumber, _ c: EngineConnection, _ slot: Slot<RecordLog>, _ error: RavineError
    ) {
        let held = slot.get()?.value != nil
        var droppedLines = false
        let settled = settle(key, n, c, slot, .failure(error)) { state in
            if let computer { self.integrityAwaitingOrigin.remove(computer) }
            guard held, state.value == nil else { return }
            droppedLines = true
            self.recordReadings[key] = nil
            if let computer {
                self.recordLinesChanged(computer)
                self.recordItemsByComputer[computer] = nil
                if let feed = self.feeds[computer] { self.updateApertureAlerts(feed) { feed.clearRecord() } }
            } else {
                self.engineRecordItems = []
            }
        }
        if settled && droppedLines { rebuildHistory() }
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
            if case .engineRecordVerify = key { engineRecordVerifySettled(.failure(e)) }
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
        // `not_allowed` is also what the engine answers while it lacks the value of a secret: the list says so.
        if case .failure(let e) = result {
            if e.code == .notAllowed, key != .secrets { refresh(.secrets) }
            if e.code == .logDamaged { noteReadIntegrityDamage(for: key, error: e) }
        }
        resume([n], kept: true)
        if case .startNext(let m, let full) = settled { route(key, .run(m, full: full, on: c)) }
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
        func noteAll<K, V>(_ prefix: String, _ d: [K: LoadState<V>]) { for (k, s) in d { note("\(prefix):\(k)", s) } }
        func noteCache<K, V>(_ prefix: String, _ c: LRUCache<K, LoadState<V>>) { for k in c.keys { note("\(prefix):\(k)", c.peek(k)) } }
        note("engineStatus", engineStatus); note("engineRecord", engineRecord); note("engineRecordVerify", engineRecordVerify)
        note("extensions", extensionList); note("trafficPanels", trafficPanels); note("secrets", secretList)
        noteAll("checkpoints", checkpointsByComputer); noteAll("records", recordsByComputer)
        noteAll("verify", recordVerifyByComputer); noteAll("head", recordHeadByComputer)
        noteAll("opinions", opinionsByComputer); noteAll("hosts", hostsByComputer); noteAll("ssh", sshInfoByComputer)
        noteAll("receipts", receiptsByQuery); noteAll("extensionInspect", extensionInspects); noteAll("panel", panelViews)
        noteCache("receipt", receiptDetailCache); noteCache("diff", diffCache)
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

    private func diffSlot(_ key: DiffKey) -> Slot<CheckpointDiff> {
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

    /// Whether a receipt of a computer of `host` can be exported to a file chosen on this Mac.
    public static func exportsToFiles(on host: HostID) -> Bool { !host.isRemote }

    public func exportReceipt(
        _ receipt: UInt64, format: ExportFormat, includeRecord: Bool = true, includeDiffs: Bool = true,
        destPath: String? = nil, history: String? = nil
    ) async -> Result<ExportOutput, ExportFailure> {
        await tracked { await self.exportNow(.receipt(receipt), format, includeRecord, includeDiffs, destPath, history) }
    }

    public func exportReceiptBetween(
        computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool = true,
        includeDiffs: Bool = true, destPath: String? = nil, history: String? = nil
    ) async -> Result<ExportOutput, ExportFailure> {
        await tracked { await self.exportNow(.between(computer: computer, from: from, to: to), format, includeRecord, includeDiffs, destPath, history) }
    }

    private func exportNow(
        _ target: ExportTarget, _ format: ExportFormat, _ includeRecord: Bool, _ includeDiffs: Bool, _ destPath: String?,
        _ shownIn: String?
    ) async -> Result<ExportOutput, ExportFailure> {
        guard case .live(let c) = phase, let history = projection?.history else {
            toasts.push(.warning, ExportFailure.notConnected.userMessage); return .failure(.notConnected)
        }
        if let shownIn, shownIn != history {
            toasts.push(.error, ExportFailure.otherHistory.userMessage); return .failure(.otherHistory)
        }
        // The engine writes the file, on the disk of its own machine.
        if destPath != nil, !Self.exportsToFiles(on: host) {
            toasts.push(.warning, ExportFailure.onServer.userMessage); return .failure(.onServer)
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
            let out: ExportOutput = switch target {
            case .receipt(let receipt):
                try client.receiptsExport(receipt: receipt, format: format, includeRecord: includeRecord, includeDiffs: includeDiffs, destPath: path)
            case .between(let computer, let from, let to):
                try client.receiptsExportBetween(computer: computer, from: from, to: to, format: format, includeRecord: includeRecord, includeDiffs: includeDiffs, destPath: path)
            }
            return .done(out)
        }
        let result: Result<ExportOutput, ExportFailure>
        switch answer {
        case .success(.done(.inlineText)) where !(projection?.history == history && phase.connection?.id == c.id):
            result = .failure(.otherHistory)
        case .success(.done(let out)): result = .success(out)
        case .success(.refused(let f)): result = .failure(f)
        case .failure(let e) where e.code == .historyChanged:
            replaceConnection(c.id, reason: .historyMismatch); result = .failure(.otherHistory)
        case .failure(let e):
            if e.code == .logDamaged, phase.connection?.id == c.id, projection?.history == history {
                switch target {
                case .between(let computer, _, _):
                    noteIntegrityDamage(computer: computer, error: e, pinImmediately: false, mayBeAncestor: true)
                case .receipt(let receiptId):
                    if let computer = receiptComputer(for: receiptId) {
                        noteIntegrityDamage(computer: computer, error: e, pinImmediately: false, mayBeAncestor: true)
                    }
                }
            }
            result = .failure(.engine(e))
        }
        switch result {
        case .success(.written): toasts.push(.success, UserText.exportWritten)
        case .success(.inlineText): break
        case .failure(let f): toasts.push(.error, f.userMessage)
        }
        return result
    }

    /// Reads again what `events` made stale, deduplicating keys across the batch.
    private func refresh(after events: [EventRecord]) {
        var keys: [ReadKey] = [], seen = Set<ReadKey>()
        func add(_ key: ReadKey) { if seen.insert(key).inserted { keys.append(key) } }
        func addInspects(_ c: UInt64) { for k in extensionInspects.keys where k.computer == c { add(.extensionInspect(k)) } }
        for record in events {
            switch record.event {
            case .computerAdded(let e): add(.checkpoints(e.computer)); add(.records(e.computer))
            case .computerCheckpoint(let e): add(.checkpoints(e.computer))
            case .hostAllowed(let c, _), .hostRevoked(let c, _), .hostRead(let c, _), .hostUnread(let c, _),
                 .networkMode(let c, _), .ruleRemoved(let c, _):
                if hostsByComputer[c] != nil { add(.hosts(c)) }; addInspects(c)
            // No operation ends with these, and nothing else reads the record of a computer that does not
            // run: its last lines, a gap where its helper went, are in it by now.
            case .computerState(let c, .stopped, _), .computerState(let c, .paused, _):
                if projection?.computer(c) != nil { add(.records(c)) }
            case .portGranted(let range), .portRevoked(let range):
                if projection?.computer(range.computer) != nil { add(.records(range.computer)) }
            // The record of a computer that is gone is not read: the engine's own holds this too.
            case .secretAdded, .secretDeleted:
                add(.engineRecord)
                if secretList.answer != nil || secretList.isLoading { add(.secrets) }
            case .computerDropped: add(.engineRecord)
            case .operationFinished(_, _, let c):
                if let c, projection?.computer(c) != nil { add(.records(c)) }
                // A computer made or dropped, by now with its SSH entry written or gone. A server's engine
                // says nothing of this Mac's settings.
                if !host.isRemote { for c in sshInfoByComputer.keys where projection?.computer(c) != nil { add(.sshInfo(c)) } }
            case .ruleAdded(let row): if hostsByComputer[row.computer] != nil { add(.hosts(row.computer)) }; addInspects(row.computer)
            case .extensionRow(let row):
                if extensionList.answer != nil || extensionList.isLoading { add(.extensions) }; addInspects(row.computer)
            case .extensionRowRemoved(let c, _):
                if extensionList.answer != nil || extensionList.isLoading { add(.extensions) }; addInspects(c)
            case .sessionRegistered, .sessionEvicted, .callRefused,
                 .computerState, .secretHost, .secretAttached, .secretDetached, .linkRequested, .linkResolved,
                 .portOpening, .portState, .portClosed, .operationStarted, .computerEpochs, .askUnlisted, .askLine,
                 .askLineClosed, .filesImported, .serviceGranted, .serviceRevoked, .listenersChanged:
                break
            }
        }
        for key in keys { refresh(key) }
    }

    // History
    private struct HistoryInputs: Sendable {
        let host: HostID
        let itemsByComputer: [UInt64: [HistoryBuilder.Item]]
        let engineItems: [HistoryBuilder.Item]
        let liveEvents: [EventRecord]
        let projection: RavineProjection?
        let names: [UInt64: String]
        let engineRecordWhole: Bool
        let lackingComputers: Set<UInt64>
    }

    private struct HistoryBuilt: Sendable {
        let entries: [HistoryEntry]; let lacksEvents: Bool; let named: [UInt64: String]
    }

    func rebuildHistory() {
        if deferringHistoryRebuild { deferredHistoryRebuildNeeded = true; return }
        historyAsked += 1
        if historyBuild == nil { startHistoryBuild() }
    }

    private func startHistoryBuild() {
        let asked = historyAsked, generation = historyGeneration
        let inputs = HistoryInputs(
            host: host,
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
            self.historyLanded = asked; self.historyBuild = nil
            if self.historyAsked > asked { self.startHistoryBuild() }
        }
    }

    func historySettled() async {
        let asked = historyAsked
        while historyLanded < asked, let build = historyBuild { await build.value }
    }

    @concurrent
    private nonisolated static func buildHistory(_ inputs: HistoryInputs) async -> HistoryBuilt {
        let items = inputs.itemsByComputer.keys.sorted().flatMap { inputs.itemsByComputer[$0] ?? [] } + inputs.engineItems
        var complete = Set(inputs.itemsByComputer.keys).subtracting(inputs.lackingComputers)
        if inputs.engineRecordWhole { complete.formUnion(inputs.names.keys) }
        let entries = HistoryBuilder.build(
            recordItems: items, liveEvents: inputs.liveEvents, projection: inputs.projection, names: inputs.names,
            completeComputers: complete, host: inputs.host)
        var named: [UInt64: String] = [:], secretsAdded = Set<UInt64>(), computersAdded = Set<UInt64>()
        for event in items.lazy.map(\.event) + inputs.liveEvents.lazy.map(\.event) {
            switch event {
            case .secretAdded(let s, _): secretsAdded.insert(s)
            case .computerAdded(let e): computersAdded.insert(e.computer); named[e.computer] = e.name
            default: break
            }
        }
        return HistoryBuilt(entries: entries, lacksEvents: lacksEvents(inputs, secretsAdded: secretsAdded, computersAdded: computersAdded), named: named)
    }

    private nonisolated static func lacksEvents(_ inputs: HistoryInputs, secretsAdded: Set<UInt64>, computersAdded: Set<UInt64>) -> Bool {
        guard let p = inputs.projection else { return false }
        if p.secrets.contains(where: { !secretsAdded.contains($0.id) }) { return true }
        let present = Set(p.computers.map(\.id))
        return inputs.names.keys.contains { !present.contains($0) && inputs.itemsByComputer[$0] == nil && !computersAdded.contains($0) }
    }

    public var visibleHistory: [HistoryEntry] {
        guard let filter = historyFilter else { return historyEntries }
        return historyEntries.filter { $0.computer == filter }
    }

    /// Whether the engine's own record, which holds every event, was read past those `liveEvents` lacks.
    private var engineRecordHoldsSkipped: Bool {
        guard let last = liveEventsSkippedTo else { return true }
        for line in (engineRecord.value?.lines ?? []).reversed() {
            guard case .engineEvent(let seq, let history) = line.source else { continue }
            return history == projection?.history && seq >= last
        }
        return false
    }

    public var historyIsPartial: Bool {
        guard let p = projection else { return true }
        if !engineRecordHoldsSkipped || historyLacksEvents { return true }
        func partial(_ state: LoadState<RecordLog>?) -> Bool {
            guard let state, let log = state.value else { return true }
            return state.error != nil || state.unsupportedReason != nil || log.mayLackLines
        }
        return partial(engineRecord) || p.computers.contains { partial(recordsByComputer[$0.id]) }
    }

    // Navigation
    public func showOverview(_ mode: OverviewMode? = nil) { if let mode { overviewMode = mode }; activeView = .overview }
    public func openComputer(_ id: UInt64) {
        guard projection?.computer(id) != nil else { return }
        if scopeByComputer[id] != .live { scopeByComputer[id] = .live }
        activeView = .computer(id)
    }
    @discardableResult
    public func openReceipt(computer id: UInt64, span: ReceiptSpan) -> Bool {
        guard span.isValid, projection?.computer(id) != nil else { return false }
        let target = ComputerScope.receipt(span)
        if scopeByComputer[id] != target { scopeByComputer[id] = target }
        activeView = .computer(id)
        return true
    }
    public func returnToLive(computer id: UInt64) {
        guard projection?.computer(id) != nil else { return }
        if scopeByComputer[id] != .live { scopeByComputer[id] = .live }
    }
    public func scope(of id: UInt64) -> ComputerScope { scopeByComputer[id] ?? .live }
    public func selectLens(_ lens: ComputerLens, computer id: UInt64) {
        guard projection?.computer(id) != nil else { return }
        if lensByComputer[id] != lens { lensByComputer[id] = lens }
    }
    public func lens(of id: UInt64) -> ComputerLens { lensByComputer[id] ?? .record }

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

    /// Moves the tabs at `offsets` to before `toOffset`, counted before any is moved.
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
        var evictedLive = false
        let over = liveEvents.count - Self.liveEventsCapacity
        if over > 0 {
            liveEventsSkippedTo = liveEvents[over - 1].seq
            liveEvents.removeFirst(over)
            evictedLive = true
        }
        forgetLastEnds(changedFrom: p, to: snapshot)
        show(snapshot, after: fresh)
        settleActions()
        refresh(after: fresh)
        // Those let go are in the engine's own record: read once for as many as are kept.
        if evictedLive, !engineRecordHoldsSkipped { refresh(.engineRecord) }
        projectionChanged(rebuildHistory: evictedLive || fresh.contains { $0.event.affectsHistory })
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

extension UserAction.Kind {
    /// What `code` means where this action's operation failed with it, and the code's own words are not
    /// true of it. A call refused with the same code has other words (`words(for:)`): there `tableFull`
    /// says that too many actions are under way.
    public func words(ofFailure code: RavineErrorCode) -> String? {
        // The most of each is `deltas_max` and `bases_max` in `engine/src/helper/storage/chain.zig`. No
        // action removes a checkpoint. A restore takes one first, so it may be at either limit.
        switch (self, code) {
        case (.createCheckpoint, .tableFull):
            "This computer holds 256 checkpoints, the most Ravine keeps of one. Fork a checkpoint to go on in a new computer."
        case (.restoreCheckpoint, .tableFull):
            "Ravine keeps at most 256 checkpoints and 128 restores of a computer, and this one is at that limit. Fork the checkpoint to go back to it in a new computer."
        case (.approveLink, .portBusy): UserText.signInPortBusy(nil)
        default: nil
        }
    }
}
