import Foundation

/// The name of each case of `api.Event`, as the engine writes it in `"kind"`.
public enum RavineEventKind: String, Codable, Sendable, CaseIterable {
    case sessionRegistered = "session_registered"
    case sessionEvicted = "session_evicted"
    case callRefused = "call_refused"
    case computerAdded = "computer_added"
    case computerState = "computer_state"
    case computerDropped = "computer_dropped"
    case computerCheckpoint = "computer_checkpoint"
    case networkMode = "network_mode"
    case hostAllowed = "host_allowed"
    case hostRevoked = "host_revoked"
    case hostRead = "host_read"
    case hostUnread = "host_unread"
    case secretAdded = "secret_added"
    case secretHost = "secret_host"
    case secretAttached = "secret_attached"
    case secretDetached = "secret_detached"
    case secretDeleted = "secret_deleted"
    case linkRequested = "link_requested"
    case linkResolved = "link_resolved"
    case portOpening = "port_opening"
    case portState = "port_state"
    case portClosed = "port_closed"
    case operationStarted = "operation_started"
    case operationFinished = "operation_finished"
    case computerEpochs = "computer_epochs"
    case ruleAdded = "rule_added"
    case ruleRemoved = "rule_removed"
    case askUnlisted = "ask_unlisted"
    case askLine = "ask_line"
    case askLineClosed = "ask_line_closed"
    case extensionRow = "extension_row"
    case extensionRowRemoved = "extension_row_removed"
    case filesImported = "files_imported"
    case serviceGranted = "service_granted"
    case serviceRevoked = "service_revoked"
    case listenersChanged = "listeners_changed"
    case portGranted = "port_granted"
    case portRevoked = "port_revoked"
}

/// What happened: every change of the state a client sees is one of these.
public enum RavineEvent: Hashable, Sendable, Decodable {
    case sessionRegistered(session: UInt64)
    case sessionEvicted(session: UInt64)
    case callRefused(CallRefused)
    case computerAdded(ComputerAdded)
    /// `pauseCause` is why it is paused, when nobody asked for it.
    case computerState(computer: UInt64, state: ComputerState, pauseCause: PauseCause? = nil)
    case computerDropped(computer: UInt64)
    case computerCheckpoint(ComputerCheckpoint)
    case networkMode(computer: UInt64, mode: NetworkMode)
    case hostAllowed(computer: UInt64, host: String)
    case hostRevoked(computer: UInt64, host: String)
    /// The boundary reads the host's encrypted traffic on the computer from now on.
    case hostRead(computer: UInt64, host: String)
    /// The boundary no longer reads the host's traffic on the computer.
    case hostUnread(computer: UInt64, host: String)
    case secretAdded(secret: UInt64, name: String)
    case secretHost(secret: UInt64, host: String)
    case secretAttached(AttachmentRow)
    case secretDetached(secret: UInt64, computer: UInt64)
    case secretDeleted(secret: UInt64)
    case linkRequested(LinkRow)
    /// `computer` in these four is the computer the link, port or operation is about; only an
    /// operation about no computer, such as deleting a secret, has none.
    case linkResolved(link: UInt64, outcome: LinkOutcome, computer: UInt64)
    case portOpening(PortRow)
    case portState(port: UInt64, state: PortState, computer: UInt64)
    case portClosed(port: UInt64, computer: UInt64)
    case operationStarted(OperationStarted)
    case operationFinished(op: UInt64, outcome: OperationOutcome, computer: UInt64?)
    /// The computer's helper generation, the number of the last policy asked for and the number
    /// of the last one its helper confirmed.
    case computerEpochs(computer: UInt64, helperGen: UInt32, policyEpoch: UInt64, ackedEpoch: UInt64)
    /// A rule of the computer is in force from now on.
    case ruleAdded(RuleRow)
    case ruleRemoved(computer: UInt64, id: String)
    /// Whether the limited computer holds requests to hosts it does not list for your answer.
    case askUnlisted(computer: UInt64, on: Bool)
    /// A line of the computer's ask was raised or changed, whole.
    case askLine(AskLineRow)
    /// A line of the computer's ask closed: its yes was spent, or it was refused.
    case askLineClosed(AskLineRef)
    /// An extension's row on a computer was added or changed, whole: installed, disabled or
    /// enabled.
    case extensionRow(ExtensionRow)
    /// An extension's row on a computer was removed: the extension was removed.
    case extensionRowRemoved(computer: UInt64, id: String)
    /// An import ended: what your Mac sent and left behind, or why nothing was placed. Told just
    /// before the import's `operation_finished`.
    case filesImported(FilesImported)
    /// The computer is granted a channel to a port of your Mac, with the grant's id.
    case serviceGranted(computer: UInt64, grant: ServiceGrant)
    /// The computer's channel to a port of your Mac is revoked.
    case serviceRevoked(computer: UInt64, port: UInt16)
    /// The whole set of TCP ports programs in the computer listen on, as it reports them; an
    /// empty set when it was cleared.
    case listenersChanged(computer: UInt64, rows: [ListenerRow])
    /// Ports you pre-granted on a computer.
    case portGranted(PortRange)
    /// A pre-grant you removed.
    case portRevoked(PortRange)

    public struct CallRefused: Hashable, Sendable, Decodable {
        public let session: UInt64
        public let number: UInt64
        public let code: RavineErrorCode

        private enum Keys: String, CodingKey { case session, number, code }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            session = try c.decode(UInt64.self, forKey: .session)
            number = try c.decode(UInt64.self, forKey: .number)
            let name = try c.decode(String.self, forKey: .code)
            guard let code = RavineErrorCode(engineName: name), code.isEngineCode else {
                throw DecodingError.dataCorruptedError(forKey: .code, in: c, debugDescription: "unknown failure")
            }
            self.code = code
        }
    }

    public struct ComputerAdded: Hashable, Sendable, Decodable {
        public let computer: UInt64
        public let name: String
        public let state: ComputerState
        public let networkMode: NetworkMode
        /// As `ComputerRow.parentComputer`.
        public let parentComputer: UInt64?
        public let parentCheckpoint: UInt64?
        public let op: UInt64?
    }

    /// A computer is now at `checkpoint`; `parent` is the one it was at before, if any. `taken`
    /// says the checkpoint was just taken, rather than gone back to; `label` is the text a
    /// checkpoint just taken was asked for with.
    public struct ComputerCheckpoint: Hashable, Sendable, Decodable {
        public let computer: UInt64
        public let checkpoint: UInt64
        public let parent: UInt64?
        public let taken: Bool
        public let label: String?
        public let trigger: CheckpointTrigger?

        public init(
            computer: UInt64,
            checkpoint: UInt64,
            parent: UInt64?,
            taken: Bool,
            label: String?,
            trigger: CheckpointTrigger? = nil
        ) {
            self.computer = computer
            self.checkpoint = checkpoint
            self.parent = parent
            self.taken = taken
            self.label = label
            self.trigger = trigger
        }
    }

    public struct OperationStarted: Hashable, Sendable, Decodable {
        public let op: UInt64
        public let computer: UInt64?
        public let kind: OperationKind
        /// Whether the operation holds its computer until it finishes.
        public let holdsComputer: Bool
    }

    public var kind: RavineEventKind {
        switch self {
        case .sessionRegistered: .sessionRegistered; case .sessionEvicted: .sessionEvicted
        case .callRefused: .callRefused; case .computerAdded: .computerAdded
        case .computerState: .computerState; case .computerDropped: .computerDropped
        case .computerCheckpoint: .computerCheckpoint; case .networkMode: .networkMode
        case .hostAllowed: .hostAllowed; case .hostRevoked: .hostRevoked
        case .hostRead: .hostRead; case .hostUnread: .hostUnread
        case .secretAdded: .secretAdded; case .secretHost: .secretHost
        case .secretAttached: .secretAttached; case .secretDetached: .secretDetached
        case .secretDeleted: .secretDeleted; case .linkRequested: .linkRequested
        case .linkResolved: .linkResolved; case .portOpening: .portOpening
        case .portState: .portState; case .portClosed: .portClosed
        case .operationStarted: .operationStarted; case .operationFinished: .operationFinished
        case .computerEpochs: .computerEpochs; case .ruleAdded: .ruleAdded
        case .ruleRemoved: .ruleRemoved; case .askUnlisted: .askUnlisted
        case .askLine: .askLine; case .askLineClosed: .askLineClosed
        case .extensionRow: .extensionRow; case .extensionRowRemoved: .extensionRowRemoved
        case .filesImported: .filesImported; case .serviceGranted: .serviceGranted
        case .serviceRevoked: .serviceRevoked; case .listenersChanged: .listenersChanged
        case .portGranted: .portGranted; case .portRevoked: .portRevoked
        }
    }

    private enum Keys: String, CodingKey { case kind, data }
    private enum DataKeys: String, CodingKey {
        case session, computer, state, mode, host, secret, name, link, outcome, port, op
        case helperGen, policyEpoch, ackedEpoch, id, on, grant, rows, pauseCause
    }
    private struct ListenerPayload: Decodable { let port: UInt16; let loopbackOnly: Bool; let passed: Bool }

    /// `{"kind":"<case>","data":{...}}`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let name = try c.decode(String.self, forKey: .kind)
        guard let kind = RavineEventKind(rawValue: name) else {
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown event")
        }
        func data<T: Decodable>(_ type: T.Type) throws -> T { try c.decode(T.self, forKey: .data) }
        func f<T: Decodable>(_ d: KeyedDecodingContainer<DataKeys>, _ k: DataKeys) throws -> T {
            try d.decode(T.self, forKey: k)
        }
        func withFields(_ build: (KeyedDecodingContainer<DataKeys>) throws -> RavineEvent) throws -> RavineEvent {
            try build(c.nestedContainer(keyedBy: DataKeys.self, forKey: .data))
        }
        switch kind {
        case .sessionRegistered: self = try withFields { .sessionRegistered(session: try f($0, .session)) }
        case .sessionEvicted: self = try withFields { .sessionEvicted(session: try f($0, .session)) }
        case .callRefused: self = .callRefused(try data(CallRefused.self))
        case .computerAdded: self = .computerAdded(try data(ComputerAdded.self))
        case .computerState: self = try withFields { .computerState(computer: try f($0, .computer), state: try f($0, .state), pauseCause: try $0.decodeIfPresent(PauseCause.self, forKey: .pauseCause)) }
        case .computerDropped: self = try withFields { .computerDropped(computer: try f($0, .computer)) }
        case .computerCheckpoint: self = .computerCheckpoint(try data(ComputerCheckpoint.self))
        case .networkMode: self = try withFields { .networkMode(computer: try f($0, .computer), mode: try f($0, .mode)) }
        case .hostAllowed: self = try withFields { .hostAllowed(computer: try f($0, .computer), host: try f($0, .host)) }
        case .hostRevoked: self = try withFields { .hostRevoked(computer: try f($0, .computer), host: try f($0, .host)) }
        case .hostRead: self = try withFields { .hostRead(computer: try f($0, .computer), host: try f($0, .host)) }
        case .hostUnread: self = try withFields { .hostUnread(computer: try f($0, .computer), host: try f($0, .host)) }
        case .secretAdded: self = try withFields { .secretAdded(secret: try f($0, .secret), name: try f($0, .name)) }
        case .secretHost: self = try withFields { .secretHost(secret: try f($0, .secret), host: try f($0, .host)) }
        case .secretAttached: self = .secretAttached(try data(AttachmentRow.self))
        case .secretDetached: self = try withFields { .secretDetached(secret: try f($0, .secret), computer: try f($0, .computer)) }
        case .secretDeleted: self = try withFields { .secretDeleted(secret: try f($0, .secret)) }
        case .linkRequested: self = .linkRequested(try data(LinkRow.self))
        case .linkResolved: self = try withFields { .linkResolved(link: try f($0, .link), outcome: try f($0, .outcome), computer: try f($0, .computer)) }
        case .portOpening: self = .portOpening(try data(PortRow.self))
        case .portState: self = try withFields { .portState(port: try f($0, .port), state: try f($0, .state), computer: try f($0, .computer)) }
        case .portClosed: self = try withFields { .portClosed(port: try f($0, .port), computer: try f($0, .computer)) }
        case .operationStarted: self = .operationStarted(try data(OperationStarted.self))
        case .operationFinished: self = try withFields { .operationFinished(op: try f($0, .op), outcome: try f($0, .outcome), computer: try $0.decodeIfPresent(UInt64.self, forKey: .computer)) }
        case .computerEpochs: self = try withFields { .computerEpochs(computer: try f($0, .computer), helperGen: try f($0, .helperGen), policyEpoch: try f($0, .policyEpoch), ackedEpoch: try f($0, .ackedEpoch)) }
        case .ruleAdded: self = .ruleAdded(try data(RuleRow.self))
        case .ruleRemoved: self = try withFields { .ruleRemoved(computer: try f($0, .computer), id: try f($0, .id)) }
        case .askUnlisted: self = try withFields { .askUnlisted(computer: try f($0, .computer), on: try f($0, .on)) }
        case .askLine: self = .askLine(try data(AskLineRow.self))
        case .askLineClosed: self = .askLineClosed(try data(AskLineRef.self))
        case .extensionRow: self = .extensionRow(try data(ExtensionRow.self))
        case .extensionRowRemoved: self = try withFields { .extensionRowRemoved(computer: try f($0, .computer), id: try f($0, .id)) }
        case .filesImported: self = .filesImported(try data(FilesImported.self))
        case .serviceGranted: self = try withFields { .serviceGranted(computer: try f($0, .computer), grant: try f($0, .grant)) }
        case .serviceRevoked: self = try withFields { .serviceRevoked(computer: try f($0, .computer), port: try f($0, .port)) }
        case .listenersChanged:
            self = try withFields { d in
                let computer: UInt64 = try f(d, .computer)
                let rows: [ListenerPayload] = try f(d, .rows)
                return .listenersChanged(computer: computer, rows: rows.map {
                    ListenerRow(computer: computer, port: $0.port, loopbackOnly: $0.loopbackOnly, passed: $0.passed)
                })
            }
        case .portGranted: self = .portGranted(try data(PortRange.self))
        case .portRevoked: self = .portRevoked(try data(PortRange.self))
        }
    }
}

/// An event with its number. `endsInput` marks the last event of one input.
public struct EventRecord: Hashable, Sendable, Decodable {
    public let seq: UInt64
    public let endsInput: Bool
    public let event: RavineEvent
}

/// Where the client's state is: the history and the number of the last event applied.
public struct FollowPosition: Hashable, Sendable {
    public let history: HistoryId
    public let seq: UInt64

    public init(history: HistoryId, seq: UInt64) {
        self.history = history
        self.seq = seq
    }

    /// The history as `RavineProjection.history` writes it.
    public var historyHex: String { history.hex }
}

/// The events one `follow` handed out, in order: never empty, so an empty batch cannot be
/// written down.
public struct EventBatch: Hashable, Sendable {
    public let records: [EventRecord]

    /// Nil for no event.
    public init?(_ records: [EventRecord]) {
        guard !records.isEmpty else { return nil }
        self.records = records
    }
}

/// What one `follow` found.
public enum FollowResult: Hashable, Sendable {
    /// Nothing new before the time ran out; the state is still at `at`.
    case none(at: FollowPosition)
    /// Whole inputs' events were applied, and the state is now at `at`.
    case events(at: FollowPosition, EventBatch)
    /// The client's state is not the one last handed out: read it again with `snapshot()`.
    /// `at` is where the library says the state is, or nil when no `follow` reached the
    /// library yet, so no position is made up.
    case resync(at: FollowPosition?)

    /// Where the state is, when this result says.
    public var position: FollowPosition? {
        switch self {
        case .none(let at), .events(let at, _): at
        case .resync(let at): at
        }
    }

    private struct Events: Decodable {
        let events: [EventRecord]
        /// The operations of the imports among them that copied a folder Git ignores.
        let ignoredFoldersCopied: [UInt64]?
        /// What the engine kept of the imports among them that stopped over a file, or went on without
        /// a folder.
        let importNotes: [ImportNote]?
    }

    private struct ImportNote: Decodable {
        let op: UInt64
        let words: String
    }

    /// `{"v":10,"events":[...]}`, with `"ignored_folders_copied":[...]` and `"import_notes":[...]` when
    /// there is one.
    package static func decodeEvents(_ data: Data) throws(RavineError) -> [EventRecord] {
        let told = try RavineJSON.decode(Events.self, from: data)
        let ignored = told.ignoredFoldersCopied ?? [], notes = told.importNotes ?? []
        guard !ignored.isEmpty || !notes.isEmpty else { return told.events }
        return told.events.map { record in
            guard case .filesImported(var line) = record.event else { return record }
            line.ignoredFolder = ignored.contains(line.op)
            line.words = notes.first { $0.op == line.op }?.words
            return EventRecord(seq: record.seq, endsInput: record.endsInput, event: .filesImported(line))
        }
    }
}

extension RavineEvent.ComputerAdded {
    private enum Keys: String, CodingKey { case computer, name, state, networkMode, op }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        computer = try c.decode(UInt64.self, forKey: .computer)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(ComputerState.self, forKey: .state)
        networkMode = try c.decode(NetworkMode.self, forKey: .networkMode)
        let parent = try ParentFields.decode(decoder)
        parentComputer = parent.computer
        parentCheckpoint = parent.checkpoint
        op = try c.decodeIfPresent(UInt64.self, forKey: .op)
    }
}
