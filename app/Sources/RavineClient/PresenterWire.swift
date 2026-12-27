import Foundation

// The JSON a presenter is asked in and answers with (`ravine_client.h`), as Swift values. Calls of the engine
// stay `JSONValue`s here: the actions they stand for are the store's.

extension JSONValue {
    /// A union as the engine writes one: the name of its case, and what it holds.
    public static func of(_ kind: String, _ data: JSONValue? = nil) -> JSONValue {
        .object(data.map { ["kind": .string(kind), "data": $0] } ?? ["kind": .string(kind)])
    }

    /// The members of an object, without those that hold nothing.
    public static func members(_ members: [String: JSONValue?]) -> JSONValue { .object(members.compactMapValues { $0 }) }

    /// What the member `key` of an object holds; nil for `null` too.
    public subscript(_ key: String) -> JSONValue? {
        guard case .object(let members) = self, let value = members[key], value != .null else { return nil }
        return value
    }

    /// The items of an array; none for anything else.
    public var items: [JSONValue] {
        if case .array(let items) = self { return items }
        return []
    }
}

// ---------------------------------------------------------------------------------------------
// What a presenter is asked
// ---------------------------------------------------------------------------------------------

/// An engine a presenter follows.
public enum PresenterHostConfig: Hashable, Sendable {
    /// The engine of this Mac, by its data directory.
    case local(dataDirectory: String)
    /// A server's, by the name the person gave it.
    case server(name: String, SSHEndpoint)

    public var json: JSONValue {
        switch self {
        case .local(let dataDirectory): .members(["data_dir": .string(dataDirectory)])
        case .server(let name, let at):
            .members([
                "name": .string(name),
                "ssh": .members([
                    "target": .string(at.sshTarget), "remote_data": at.remoteDataDir.map(JSONValue.string),
                    "remote_ravine": at.remoteRavinePath.map(JSONValue.string),
                ]),
            ])
        }
    }
}

/// Which lines of a record a window lists.
public struct PresenterRecordFilter: Hashable, Sendable {
    /// Maximum UTF-8 byte length accepted by Zig's `RecordSearchText` (`api.RecordSearchText.capacity`).
    public static let maxSearchBytes = 256

    public var kinds: Set<RecordQueryKind>?
    public var shows: RecordFilter
    public var search: String
    public var sinceNs: Int64?
    public var untilNs: Int64?

    public init(
        kinds: Set<RecordQueryKind>? = nil, shows: RecordFilter = .all, search: String = "", sinceNs: Int64? = nil, untilNs: Int64? = nil
    ) {
        self.kinds = kinds
        self.shows = shows
        self.search = search
        self.sinceNs = sinceNs
        self.untilNs = untilNs
    }

    /// Returns the longest prefix of `text` whose UTF-8 encoding is at most `maxSearchBytes` bytes,
    /// cutting cleanly on a grapheme-cluster boundary (falling back to a Unicode scalar boundary).
    public static func clampedSearch(_ text: String) -> String {
        guard text.utf8.count > maxSearchBytes else { return text }
        var end = text.startIndex
        var bytes = 0
        while end < text.endIndex {
            let next = text.index(after: end)
            let step = text.utf8.distance(from: end, to: next)
            if bytes + step > maxSearchBytes { break }
            bytes += step
            end = next
        }
        if end == text.startIndex {
            let scalars = text.unicodeScalars
            var scalarEnd = scalars.startIndex
            var scalarBytes = 0
            while scalarEnd < scalars.endIndex {
                let next = scalars.index(after: scalarEnd)
                let step = text.utf8.distance(from: scalarEnd, to: next)
                if scalarBytes + step > maxSearchBytes { break }
                scalarBytes += step
                scalarEnd = next
            }
            return String(scalars[..<scalarEnd])
        }
        return String(text[..<end])
    }

    /// Returns a copy whose `search` fits within `maxSearchBytes` UTF-8 bytes.
    public func clamped() -> Self {
        let bounded = Self.clampedSearch(search)
        guard bounded != search else { return self }
        return Self(kinds: kinds, shows: shows, search: bounded, sinceNs: sinceNs, untilNs: untilNs)
    }

    var json: JSONValue {
        let word = switch shows { case .all: "all"; case .facts: "fact"; case .reports: "report" }
        return .members([
            "kinds": kinds.map { .uint($0.reduce(0) { $0 | $1.bit }) }, "is": .string(word), "search": .string(search),
            "since_ns": sinceNs.map(JSONValue.int), "until_ns": untilNs.map(JSONValue.int),
        ])
    }
}

/// One read a window shows beside the state and the records.
public enum PresenterAsk: Hashable, Sendable {
    case checkpoints(computer: UInt64)
    case hosts(computer: UInt64)
    case sshInfo(computer: UInt64)
    case recordHead(computer: UInt64)
    case receipts(computer: UInt64, sinceNs: Int64? = nil, untilNs: Int64? = nil)
    /// From a checkpoint, nil for the one before, to another.
    case receipt(computer: UInt64, from: UInt64?, to: UInt64)
    case diff(computer: UInt64, from: UInt64, to: UInt64)
    case secrets
    case extensions
    /// An extension, and what installing it on a computer changes there when one is named.
    case `extension`(id: String, computer: UInt64? = nil)
    /// The panels of the Traffic screen.
    case panels
    case panel(computer: UInt64, extension: String, panel: String)

    public var json: JSONValue {
        switch self {
        case .checkpoints(let c): .of("checkpoints", .members(["computer": .uint(c)]))
        case .hosts(let c): .of("hosts", .members(["computer": .uint(c)]))
        case .sshInfo(let c): .of("ssh_info", .members(["computer": .uint(c)]))
        case .recordHead(let c): .of("record_head", .members(["computer": .uint(c)]))
        case .receipts(let c, let since, let until):
            .of("receipts", .members(["computer": .uint(c), "since_ns": since.map(JSONValue.int), "until_ns": until.map(JSONValue.int)]))
        case .receipt(let c, let from, let to):
            .of("receipt", .members(["computer": .uint(c), "from": from.map(JSONValue.uint), "to": .uint(to)]))
        case .diff(let c, let from, let to): .of("diff", .members(["computer": .uint(c), "from": .uint(from), "to": .uint(to)]))
        case .secrets: .of("secrets")
        case .extensions: .of("extensions")
        case .extension(let id, let c): .of("extension", .members(["id": .string(id), "computer": c.map(JSONValue.uint)]))
        case .panels: .of("panels")
        case .panel(let c, let id, let panel):
            .of("panel", .members(["computer": .uint(c), "extension": .string(id), "panel": .string(panel)]))
        }
    }
}

/// What a window shows: all of it is read, and kept up to date while it is shown.
public struct PresenterView: Hashable, Sendable {
    public enum Lens: String, Hashable, Sendable, CaseIterable { case record, diff, network, traffic }

    /// A receipt, from a checkpoint, nil for the one before, to another.
    public struct Scope: Hashable, Sendable {
        public var from: UInt64?
        public var to: UInt64

        public init(from: UInt64?, to: UInt64) { (self.from, self.to) = (from, to) }
    }

    public struct Panel: Hashable, Sendable {
        public var `extension`: String
        public var panel: String

        public init(extension id: String, panel: String) { (self.extension, self.panel) = (id, panel) }
    }

    public var host: UInt32
    /// Nil for none, 0 for the engine's own record.
    public var computer: UInt64?
    public var lens: Lens
    /// Nil for the record as it goes on.
    public var scope: Scope?
    public var record: PresenterRecordFilter
    /// The line looked at.
    public var selected: UInt64?
    public var docks: [PresenterAsk]
    public var visiblePanels: [Panel]
    /// The records of every computer that runs are read on, and the checkpoints of every computer are read, on
    /// every host.
    public var pollsFleet: Bool

    public init(
        host: UInt32 = 0, computer: UInt64? = nil, lens: Lens = .record, scope: Scope? = nil,
        record: PresenterRecordFilter = PresenterRecordFilter(), selected: UInt64? = nil, docks: [PresenterAsk] = [],
        visiblePanels: [Panel] = [], pollsFleet: Bool = false
    ) {
        self.host = host
        self.computer = computer
        self.lens = lens
        self.scope = scope
        self.record = record
        self.selected = selected
        self.docks = docks
        self.visiblePanels = visiblePanels
        self.pollsFleet = pollsFleet
    }

    public var json: JSONValue {
        .members([
            "host": .uint(UInt64(host)), "computer": computer.map(JSONValue.uint), "lens": .string(lens.rawValue),
            "scope": scope.map { .members(["from": .uint($0.from ?? 0), "to": .uint($0.to)]) }, "record": record.json,
            "selected": selected.map(JSONValue.uint), "docks": .array(docks.map(\.json)),
            "visible_panels": .array(visiblePanels.map { .members(["extension": .string($0.extension), "panel": .string($0.panel)]) }),
            "poll_fleet": .bool(pollsFleet),
        ])
    }
}

/// The lines of a record a window lists, or of a receipt of it: `count` after the `first` ones, newest first.
public struct PresenterRecordWindow: Hashable, Sendable {
    public var computer: UInt64
    public var scope: PresenterView.Scope?
    public var filter: PresenterRecordFilter
    public var first: UInt32
    public var count: UInt32

    public init(
        computer: UInt64, scope: PresenterView.Scope? = nil, filter: PresenterRecordFilter = PresenterRecordFilter(), first: UInt32 = 0,
        count: UInt32
    ) {
        self.computer = computer
        self.scope = scope
        self.filter = filter
        self.first = first
        self.count = count
    }
}

/// What a presenter is asked to read.
public enum PresenterQuery: Hashable, Sendable {
    case fleet
    case projection(host: UInt32)
    case actions(host: UInt32)
    case recordRows(host: UInt32, PresenterRecordWindow)
    case recordInspector(host: UInt32, computer: UInt64, seq: UInt64, sub: UInt64)
    case sinceCheckpoint(host: UInt32, computer: UInt64)
    case grainGaps(host: UInt32, computer: UInt64)
    /// `categories` are the words of `History`'s: none for all of them, as no computer is for every one.
    case historyRows(host: UInt32, first: UInt32, count: UInt32, computers: [UInt64], categories: [String], search: String)
    case diff(host: UInt32, computer: UInt64, from: UInt64, to: UInt64)
    case network(host: UInt32, computer: UInt64)
    case traffic(host: UInt32)
    case aux(host: UInt32, PresenterAsk)
    case jobResult(id: UInt64)

    public var json: JSONValue {
        func of(_ kind: String, _ host: UInt32, _ rest: [String: JSONValue?] = [:]) -> JSONValue {
            .of(kind, .members(rest.merging(["host": .uint(UInt64(host))]) { $1 }))
        }
        return switch self {
        case .fleet: .of("fleet")
        case .projection(let h): of("projection", h)
        case .actions(let h): of("actions", h)
        case .recordRows(let h, let w):
            of("record_rows", h, [
                "computer": .uint(w.computer), "from": .uint(w.scope?.from ?? 0), "to": .uint(w.scope?.to ?? 0),
                "first": .uint(UInt64(w.first)), "count": .uint(UInt64(w.count)), "filter": w.filter.json,
            ])
        case .recordInspector(let h, let c, let seq, let sub):
            of("record_inspector", h, ["computer": .uint(c), "seq": .uint(seq), "sub": .uint(sub)])
        case .sinceCheckpoint(let h, let c):
            of("since_checkpoint", h, ["computer": .uint(c)])
        case .grainGaps(let h, let c):
            of("grain_gaps", h, ["computer": .uint(c)])
        case .historyRows(let h, let first, let count, let computers, let categories, let search):
            of("history_rows", h, [
                "first": .uint(UInt64(first)), "count": .uint(UInt64(count)), "computers": .array(computers.map(JSONValue.uint)),
                "categories": .array(categories.map(JSONValue.string)), "search": .string(search),
            ])
        case .diff(let h, let c, let from, let to): of("diff", h, ["computer": .uint(c), "from": .uint(from), "to": .uint(to)])
        case .network(let h, let c): of("network", h, ["computer": .uint(c)])
        case .traffic(let h): of("traffic", h)
        case .aux(let h, let ask): of("aux", h, ["ask": ask.json])
        case .jobResult(let id): .of("job_result", .members(["id": .uint(id)]))
        }
    }
}

// ---------------------------------------------------------------------------------------------
// What it answers
// ---------------------------------------------------------------------------------------------

/// What the last check of a record found, when it did not find it whole.
public struct PresenterCheck: Hashable, Sendable, Decodable {
    /// It did not run to an answer: nothing is known against the record.
    public let isUnchecked: Bool
    /// The line it found wrong, and how many it looked at.
    public let badSeq: UInt64?
    public let checkedLines: UInt64?
    /// What it failed with, as the engine names it; nil when it ran to its end.
    public let failure: String?

    public init(isUnchecked: Bool, badSeq: UInt64? = nil, checkedLines: UInt64? = nil, failure: String? = nil) {
        self.isUnchecked = isUnchecked
        self.badSeq = badSeq
        self.checkedLines = checkedLines
        self.failure = failure
    }
}

public struct PresenterComputer: Hashable, Sendable, Decodable, Identifiable {
    public let id: UInt64
    public let name: String
    public let state: ComputerState
    public let networkMode: NetworkMode
    public let pauseCause: PauseCause?
    public let waitingLinks: Int
    /// Requests currently held waiting for an answer.
    public let waitingAsks: Int
    /// Current ask revision for answering a held request.
    public let askRevision: UInt64
    /// What its aperture counts now; nil while nothing is held of its record.
    public let refused: Int?
    public let hasGap: Bool?
    /// Why the last read of its record gave none; 0 when it did.
    public let recordCode: Int32?
    public let check: PresenterCheck?
    /// The computer it was forked from, near or far, whose record is damaged.
    public let damagedAbove: UInt64?

    private enum CodingKeys: String, CodingKey {
        case id, name, state, networkMode, pauseCause, waitingLinks, waitingAsks, askRevision
        case refused, hasGap, recordCode, check, damagedAbove
    }

    public init(
        id: UInt64, name: String, state: ComputerState, networkMode: NetworkMode,
        pauseCause: PauseCause? = nil, waitingLinks: Int = 0, waitingAsks: Int = 0, askRevision: UInt64 = 0,
        refused: Int? = nil, hasGap: Bool? = nil, recordCode: Int32? = nil, check: PresenterCheck? = nil,
        damagedAbove: UInt64? = nil
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.networkMode = networkMode
        self.pauseCause = pauseCause
        self.waitingLinks = waitingLinks
        self.waitingAsks = waitingAsks
        self.askRevision = askRevision
        self.refused = refused
        self.hasGap = hasGap
        self.recordCode = recordCode
        self.check = check
        self.damagedAbove = damagedAbove
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UInt64.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(ComputerState.self, forKey: .state)
        networkMode = try c.decode(NetworkMode.self, forKey: .networkMode)
        pauseCause = try c.decodeIfPresent(PauseCause.self, forKey: .pauseCause)
        waitingLinks = try c.decode(Int.self, forKey: .waitingLinks)
        waitingAsks = try c.decodeIfPresent(Int.self, forKey: .waitingAsks) ?? 0
        askRevision = try c.decodeIfPresent(UInt64.self, forKey: .askRevision) ?? 0
        refused = try c.decodeIfPresent(Int.self, forKey: .refused)
        hasGap = try c.decodeIfPresent(Bool.self, forKey: .hasGap)
        recordCode = try c.decodeIfPresent(Int32.self, forKey: .recordCode)
        check = try c.decodeIfPresent(PresenterCheck.self, forKey: .check)
        damagedAbove = try c.decodeIfPresent(UInt64.self, forKey: .damagedAbove)
    }
}

public struct PresenterHost: Hashable, Sendable, Decodable {
    public enum Phase: String, Hashable, Sendable, Decodable { case disconnected, connecting, live, resyncing }
    /// Why a connection takes the place of one that worked.
    public enum Reason: String, Hashable, Sendable, Decodable {
        case none, reconnected
        case outcomeUnknown = "outcome_unknown"
        case historyChanged = "history_changed"
        case sessionEvicted = "session_evicted"
    }

    public let index: UInt32
    public let name: String?
    public let isFollowed: Bool
    public let phase: Phase
    public let reason: Reason
    /// Why the last connection ended; 0 while there was none, or while it is live.
    public let code: Int32
    public let engineVersion: UInt16?
    public let recorderState: RecorderState?
    public let recorderLag: UInt64?
    /// Of the engine's own record.
    public let check: PresenterCheck?
    /// The history of the state shown, how many secrets it holds, and its computers: nil before the first.
    public let history: String?
    public let secrets: Int?
    public let computers: [PresenterComputer]?
    /// Held ask lines across all computers of this host (`[]` before the first state or when none are held).
    public let heldAsks: [AskLineRow]

    private enum CodingKeys: String, CodingKey {
        case index, name, isFollowed, phase, reason, code, engineVersion, recorderState, recorderLag
        case check, history, secrets, computers, heldAsks
    }

    public init(
        index: UInt32, name: String? = nil, isFollowed: Bool = true, phase: Phase = .live,
        reason: Reason = .none, code: Int32 = 0, engineVersion: UInt16? = nil,
        recorderState: RecorderState? = nil, recorderLag: UInt64? = nil, check: PresenterCheck? = nil,
        history: String? = nil, secrets: Int? = nil, computers: [PresenterComputer]? = nil,
        heldAsks: [AskLineRow] = []
    ) {
        self.index = index
        self.name = name
        self.isFollowed = isFollowed
        self.phase = phase
        self.reason = reason
        self.code = code
        self.engineVersion = engineVersion
        self.recorderState = recorderState
        self.recorderLag = recorderLag
        self.check = check
        self.history = history
        self.secrets = secrets
        self.computers = computers
        self.heldAsks = heldAsks
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = try c.decode(UInt32.self, forKey: .index)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        isFollowed = try c.decode(Bool.self, forKey: .isFollowed)
        phase = try c.decode(Phase.self, forKey: .phase)
        reason = try c.decode(Reason.self, forKey: .reason)
        code = try c.decode(Int32.self, forKey: .code)
        engineVersion = try c.decodeIfPresent(UInt16.self, forKey: .engineVersion)
        recorderState = try c.decodeIfPresent(RecorderState.self, forKey: .recorderState)
        recorderLag = try c.decodeIfPresent(UInt64.self, forKey: .recorderLag)
        check = try c.decodeIfPresent(PresenterCheck.self, forKey: .check)
        history = try c.decodeIfPresent(String.self, forKey: .history)
        secrets = try c.decodeIfPresent(Int.self, forKey: .secrets)
        computers = try c.decodeIfPresent([PresenterComputer].self, forKey: .computers)
        heldAsks = try c.decodeIfPresent([AskLineRow].self, forKey: .heldAsks) ?? []
    }
}

public struct PresenterFleet: Hashable, Sendable, Decodable {
    public let hosts: [PresenterHost]
    /// How far the Linux image is, as the engine that gets it ready says.
    public let image: JSONValue?

    public init(hosts: [PresenterHost], image: JSONValue? = nil) {
        self.hosts = hosts
        self.image = image
    }

    public static let empty = PresenterFleet(hosts: [], image: nil)
}

/// An action, as the presenter says it.
public struct PresenterAction: Hashable, Sendable {
    public enum Phase: Hashable, Sendable {
        case sending
        /// The engine took it, and started `op` when it says one.
        case accepted(op: UInt64?)
        case unknownOutcome
    }

    public enum End: Hashable, Sendable {
        case done
        case refused(RavineErrorCode)
        case failed(RavineErrorCode)
        case unknown
    }

    public let id: UInt64
    /// The call of the engine, without the value of a secret.
    public let call: JSONValue
    public let phase: Phase
    public let accepted: RavineAcceptedResult
    /// The port of the computer a closed one led to, and the host a removed rule let through whole.
    public let guestPort: UInt16?
    public let host: String?
    /// How it ended; nil while it is under way.
    public let end: End?
    /// What it acted on is another now, or acted on since: how it ended says nothing of it any more.
    public let isPast: Bool

    init?(_ row: JSONValue) {
        guard let id = row["id"]?.uint64Value, let call = row["call"] else { return nil }
        self.id = id
        self.call = call
        switch row["phase"]?.stringValue {
        case "sending": phase = .sending
        case "accepted": phase = .accepted(op: row["op"]?.uint64Value)
        case "unknown_outcome": phase = .unknownOutcome
        default: return nil
        }
        accepted = RavineAcceptedResult(accepted: row["accepted"])
        guestPort = row["guest_port"]?.uint64Value.flatMap(UInt16.init(exactly:))
        host = row["host"]?.stringValue
        let code = RavineErrorCode(rawCode: Int32(truncatingIfNeeded: row["code"]?.int64Value ?? 0))
        switch row["end"]?.stringValue {
        case nil: end = nil
        case "done": end = .done
        case "refused": end = .refused(code)
        case "failed": end = .failed(code)
        case "unknown": end = .unknown
        default: return nil
        }
        isPast = row["is_past"]?.boolValue ?? false
    }
}

extension RavineAcceptedResult {
    /// What `accepted` says, as the C interface fills it in (`detailsOf` in `engine/src/client/c.zig`).
    init(accepted: JSONValue?) {
        let data = accepted?["data"], kind = accepted?["kind"]?.stringValue
        func id(_ key: String) -> UInt64? { data?[key]?.uint64Value }
        self.init(
            op: kind == "op" ? data?.uint64Value : id("op"), computer: id("computer"), secret: id("secret"), checkpoint: id("checkpoint"),
            link: kind == "link_denied" ? data?.uint64Value : id("link"), port: id("port"),
            hostPort: id("host_port").flatMap(UInt16.init(exactly:)),
            secretDetails: kind == "secret" || kind == "attachment"
                ? data.flatMap { try? RavineJSON.decoder().decode(SecretAcceptedDetails.self, from: $0.json()) } : nil)
    }
}

/// Calls sent one at a time, each once the one before it ended done.
public struct PresenterSequence: Hashable, Sendable, Identifiable {
    public enum State: String, Hashable, Sendable { case running, done, stopped }

    public let id: UInt64
    public let steps: Int
    /// The step under way, or the one it stopped at, and its action once it was started.
    public let at: Int
    public let action: UInt64?
    public let state: State
    /// Why the step it stopped at was not started; nil for one that was and did not end done.
    public let code: RavineErrorCode?

    init?(_ row: JSONValue) {
        guard let id = row["id"]?.uint64Value, let steps = row["steps"]?.uint64Value, let at = row["at"]?.uint64Value,
              let state = row["state"]?.stringValue.flatMap(State.init)
        else { return nil }
        let action = row["action"]?.uint64Value ?? 0, code = row["code"]?.int64Value ?? 0
        (self.id, self.steps, self.at, self.state) = (id, Int(steps), Int(at), state)
        self.action = action == 0 ? nil : action
        self.code = code == 0 ? nil : RavineErrorCode(rawCode: Int32(truncatingIfNeeded: code))
    }
}

/// A copy of the Mac's files into a computer.
public struct PresenterImport: Hashable, Sendable {
    public enum State: String, Hashable, Sendable { case copying, ended, unseen }

    public let computer: UInt64
    public let op: UInt64
    public let state: State
    public let ended: FilesImported?

    init?(_ row: JSONValue) {
        guard let computer = row["computer"]?.uint64Value, let op = row["op"]?.uint64Value,
              let state = row["state"]?.stringValue.flatMap(State.init)
        else { return nil }
        (self.computer, self.op, self.state) = (computer, op, state)
        var ended = row["event"].flatMap { try? RavineJSON.decoder().decode(FilesImported.self, from: $0.json()) }
        ended?.ignoredFolder = row["ignored_folder_copied"]?.boolValue ?? false
        ended?.words = row["why"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        self.ended = ended
    }
}

/// An operation that failed.
public struct PresenterFailedOperation: Hashable, Sendable {
    public let op: UInt64
    public let kind: OperationKind?
    public let computer: UInt64?
    public let code: RavineErrorCode
    /// An action waited for it, and says so itself.
    public let isWaitedFor: Bool

    init?(_ row: JSONValue) {
        guard let op = row["op"]?.uint64Value, let code = row["code"]?.int64Value else { return nil }
        self.op = op
        kind = row["kind"]?.stringValue.flatMap(OperationKind.init)
        computer = row["computer"]?.uint64Value
        self.code = RavineErrorCode(rawCode: Int32(truncatingIfNeeded: code))
        isWaitedFor = row["is_waited_for"]?.boolValue ?? false
    }
}

/// A job, asked once and answered once.
public struct PresenterJob: Hashable, Sendable, Decodable, Identifiable {
    public enum State: String, Hashable, Sendable, Decodable { case queued, ended; case underWay = "under_way" }

    public let id: UInt64
    /// Nil for one of this Mac.
    public let host: UInt32?
    public let what: String
    public let state: State
    public let code: Int32
    /// Where one that says is, and the bytes it sent of how many.
    public let progress: String?
    public let sent: UInt64?
    public let total: UInt64?
}

/// What is under way on a host and how the last ones ended, oldest first.
public struct PresenterActions: Hashable, Sendable {
    public let underWay: [PresenterAction]
    public let ended: [PresenterAction]
    public let sequences: [PresenterSequence]
    public let imports: [PresenterImport]
    public let failed: [PresenterFailedOperation]
    public let jobs: [PresenterJob]

    public static let none = PresenterActions(.null)

    init(_ answer: JSONValue) {
        func rows<Row>(_ key: String, _ row: (JSONValue) -> Row?) -> [Row] { (answer[key]?.items ?? []).compactMap(row) }
        underWay = rows("under_way", PresenterAction.init)
        ended = rows("ended", PresenterAction.init)
        sequences = rows("sequences", PresenterSequence.init)
        imports = rows("imports", PresenterImport.init)
        failed = rows("failed", PresenterFailedOperation.init)
        jobs = rows("jobs") { try? RavineJSON.decoder().decode(PresenterJob.self, from: $0.json()) }
    }
}

/// A line of a record as a window lists it.
public struct PresenterRecordRow: Hashable, Sendable {
    /// Of a receipt: the computer whose record holds it.
    public let computer: UInt64?
    /// The line's number, or that of the line before one that names none, which `sub` then counts from 1.
    public let seq: UInt64
    public let sub: UInt64
    public let entry: RecordEntry

    public init(computer: UInt64? = nil, seq: UInt64, sub: UInt64 = 0, entry: RecordEntry) {
        self.computer = computer
        self.seq = seq
        self.sub = sub
        self.entry = entry
    }

    init?(_ row: JSONValue) {
        guard let seq = row["seq"]?.uint64Value, let sub = row["sub"]?.uint64Value, let text = row["raw"]?.stringValue else { return nil }
        (self.seq, self.sub) = (seq, sub)
        computer = row["computer"]?.uint64Value
        entry = Data(text.utf8).withUnsafeBytes { stored in
            if case .object(let read)? = row["row"], let line = RecordLine(raw: stored, row: read) { return .line(line) }
            guard case .object(var members) = row else { return .unreadable(UnreadableRecordLine(stored: stored, row: [:], after: nil, ordinal: 0)) }
            // The number is that of the line before for one that names none.
            if sub > 0 { members["seq"] = nil }
            return .unreadable(UnreadableRecordLine(
                stored: stored, row: members, after: sub > 0 && seq > 0 ? seq : nil, ordinal: Int(clamping: max(sub, 1) - 1)))
        }
    }
}

/// How a receipt's lines were cut from the records held, or why they could not be (`record_rows` in `ravine_client.h`).
public enum PresenterReceiptStatus: String, Hashable, Sendable, Decodable {
    case cut
    case needsRecord = "needs_record"
    case unknown
    case notOnTheWay = "not_on_the_way"
}

/// One computer's stretch of lines in a receipt cut, oldest first.
public struct PresenterReceiptSegment: Hashable, Sendable {
    public let computer: UInt64
    public let name: String
    /// Lines after this seq (`0` means from the start of the record).
    public let after: UInt64
    public let through: UInt64
    /// Whether lines let go of may lie in this segment.
    public let isCut: Bool
    /// The checkpoint `computer` was forked at; nil when set up from nothing or unknown.
    public let forkedAt: UInt64?

    /// `after` as an optional seq (`nil` when `0`, meaning from the start of the record).
    public var afterSeq: UInt64? { after == 0 ? nil : after }

    public init(computer: UInt64, name: String, after: UInt64, through: UInt64, isCut: Bool, forkedAt: UInt64? = nil) {
        self.computer = computer
        self.name = name
        self.after = after
        self.through = through
        self.isCut = isCut
        self.forkedAt = forkedAt
    }

    init?(_ row: JSONValue) {
        guard let computer = row["computer"]?.uint64Value,
              let name = row["name"]?.stringValue,
              let after = row["after"]?.uint64Value,
              let through = row["through"]?.uint64Value
        else { return nil }
        self.computer = computer
        self.name = name
        self.after = after
        self.through = through
        self.isCut = row["is_cut"]?.boolValue ?? false
        self.forkedAt = row["forked_at"]?.uint64Value
    }
}

/// What the lines held say of a computer's files since the checkpoint its disk was last at, taken or
/// gone back to, or the one it was forked at (`since_checkpoint` in `ravine_client.h`).
public struct PresenterSinceCheckpoint: Hashable, Sendable {
    public let checkpoint: UInt64?
    /// File-change lines since `checkpoint`, oldest first.
    public let fileChanges: [PresenterRecordRow]
    /// All lines held that say changes of files are missing, oldest first.
    public let fileGaps: [PresenterRecordRow]
    /// Counts whose lines, when missing, hide no file (those of lines let go of among them).
    public let otherCounts: [UInt64]
    public let fileGapCount: Int
    public let unreadableCount: Int
    public let isCut: Bool

    public init(
        checkpoint: UInt64?, fileChanges: [PresenterRecordRow], fileGaps: [PresenterRecordRow],
        otherCounts: [UInt64] = [], fileGapCount: Int = 0, unreadableCount: Int = 0, isCut: Bool = false
    ) {
        self.checkpoint = checkpoint
        self.fileChanges = fileChanges
        self.fileGaps = fileGaps
        self.otherCounts = otherCounts
        self.fileGapCount = fileGapCount
        self.unreadableCount = unreadableCount
        self.isCut = isCut
    }

    init(_ answer: JSONValue) {
        checkpoint = answer["checkpoint"]?.uint64Value
        fileChanges = (answer["file_changes"]?.items ?? []).compactMap(PresenterRecordRow.init)
        fileGaps = (answer["file_gaps"]?.items ?? []).compactMap(PresenterRecordRow.init)
        otherCounts = (answer["other_counts"]?.items ?? []).compactMap(\.uint64Value)
        fileGapCount = Int(answer["file_gap_count"]?.uint64Value ?? 0)
        unreadableCount = Int(answer["unreadable_count"]?.uint64Value ?? 0)
        isCut = answer["is_cut"]?.boolValue ?? false
    }
}

/// When the gaps of a computer's record were, newest 4096 at most (`grain_gaps` in `ravine_client.h`).
public struct PresenterGrainGaps: Hashable, Sendable, Decodable {
    public let gapTimes: [Int64]

    public init(gapTimes: [Int64]) { self.gapTimes = gapTimes }
}

/// The lines of a record a window listed, newest first, and how much of it there is.
public struct PresenterRecordPage: Hashable, Sendable {
    /// What was read of the disk for the list the window shows.
    public struct Disk: Hashable, Sendable {
        public let isReading: Bool
        public let hasOlder: Bool
        public let reachedStart: Bool
        public let searchedAll: Bool
        public let isFull: Bool
        public let isUnavailable: Bool

        public init(
            isReading: Bool = false, hasOlder: Bool = false, reachedStart: Bool = false,
            searchedAll: Bool = false, isFull: Bool = false, isUnavailable: Bool = false
        ) {
            self.isReading = isReading
            self.hasOlder = hasOlder
            self.reachedStart = reachedStart
            self.searchedAll = searchedAll
            self.isFull = isFull
            self.isUnavailable = isUnavailable
        }
    }

    public let rows: [PresenterRecordRow]
    public let hasMore: Bool
    /// The record was read to its end once.
    public let isRead: Bool
    /// Why its last read gave none.
    public let code: RavineErrorCode?
    public let held: Int
    public let mayLackLines: Bool
    public let totalLines: UInt64
    public let totalReports: UInt64
    public let disk: Disk
    /// For a receipt query (`to != 0`): how the receipt was cut, or why it was not. Nil for whole-record queries.
    public let receiptStatus: PresenterReceiptStatus?
    /// When `receiptStatus == .needsRecord`, the computer whose record must be read first.
    public let needsComputer: UInt64?
    /// When `receiptStatus == .cut`, the segments spanning the receipt, oldest first.
    public let segments: [PresenterReceiptSegment]

    public init(
        rows: [PresenterRecordRow], hasMore: Bool = false, isRead: Bool = true, code: RavineErrorCode? = nil,
        held: Int = 0, mayLackLines: Bool = false, totalLines: UInt64 = 0, totalReports: UInt64 = 0,
        disk: Disk = Disk(), receiptStatus: PresenterReceiptStatus? = nil, needsComputer: UInt64? = nil,
        segments: [PresenterReceiptSegment] = []
    ) {
        self.rows = rows
        self.hasMore = hasMore
        self.isRead = isRead
        self.code = code
        self.held = held
        self.mayLackLines = mayLackLines
        self.totalLines = totalLines
        self.totalReports = totalReports
        self.disk = disk
        self.receiptStatus = receiptStatus
        self.needsComputer = needsComputer
        self.segments = segments
    }

    init(_ answer: JSONValue) {
        func flag(_ of: JSONValue?, _ key: String) -> Bool { of?[key]?.boolValue ?? false }
        rows = (answer["rows"]?.items ?? []).compactMap(PresenterRecordRow.init)
        hasMore = flag(answer, "has_more")
        isRead = flag(answer, "is_read")
        code = PresenterRecordPage.code(answer["code"])
        held = Int(answer["held"]?.uint64Value ?? 0)
        mayLackLines = flag(answer, "may_lack_lines")
        totalLines = answer["total_lines"]?.uint64Value ?? 0
        totalReports = answer["total_reports"]?.uint64Value ?? 0
        let disk = answer["disk"]
        self.disk = Disk(
            isReading: flag(disk, "is_reading"), hasOlder: flag(disk, "has_older"), reachedStart: flag(disk, "reached_start"),
            searchedAll: flag(disk, "searched_all"), isFull: flag(disk, "is_full"), isUnavailable: flag(disk, "is_unavailable"))
        receiptStatus = answer["receipt_status"]?.stringValue.flatMap(PresenterReceiptStatus.init(rawValue:))
        needsComputer = answer["needs_computer"]?.uint64Value
        segments = (answer["segments"]?.items ?? []).compactMap(PresenterReceiptSegment.init)
    }

    fileprivate static func code(_ said: JSONValue?) -> RavineErrorCode? {
        guard let code = said?.int64Value, code != 0 else { return nil }
        return RavineErrorCode(rawCode: Int32(truncatingIfNeeded: code))
    }
}

/// One line, and what the matcher says of it.
public struct PresenterInspectedLine: Hashable, Sendable {
    public let row: PresenterRecordRow
    public let opinion: MatcherOpinion.Verdict?

    public init(row: PresenterRecordRow, opinion: MatcherOpinion.Verdict? = nil) {
        self.row = row
        self.opinion = opinion
    }

    init?(_ answer: JSONValue) {
        guard let row = PresenterRecordRow(answer) else { return nil }
        self.row = row
        opinion = answer["opinion"].flatMap(MatcherOpinion.Verdict.init(presenter:))
    }
}

extension MatcherOpinion.Verdict {
    /// As `opinion_log.Verdict` is written: an object with one member, the name of its case.
    init?(presenter said: JSONValue) {
        guard case .object(let members) = said, let (kind, data) = members.first, members.count == 1 else { return nil }
        let text = data.stringValue ?? ""
        switch kind {
        case "fact_matched": self = .factMatched(run: data.uint64Value.flatMap(UInt32.init(exactly:)) ?? 0)
        case "fact_unattributed": self = .factUnattributed(reason: text)
        case "fact_unverified_touched": self = .factUnverifiedTouched
        case "report_matched": self = .reportMatched
        case "report_mismatch": self = .reportMismatch
        case "report_unverified": self = .reportUnverified(reason: text)
        default: self = .other(text)
        }
    }
}

/// An entry of History, as the presenter says it.
public struct PresenterHistoryRow: Hashable, Sendable {
    public let seq: UInt64
    /// Nil for one of the first version of the record, which names none.
    public let history: String?
    /// When it was written; nil while no line of a record read yet holds it.
    public let timeNs: Int64?
    /// The line's number in its record; nil while no line of a record read yet holds it.
    public let lineSeq: UInt64?
    /// The computer whose record holds the line; nil for the engine's own record or a live event.
    public let recordOf: UInt64?
    public let computer: UInt64?
    public let category: String
    public let title: String
    /// The call that takes it back, in the history shown.
    public let revert: JSONValue?

    public init(
        seq: UInt64, history: String? = nil, timeNs: Int64? = nil, lineSeq: UInt64? = nil,
        recordOf: UInt64? = nil, computer: UInt64? = nil, category: String, title: String,
        revert: JSONValue? = nil
    ) {
        self.seq = seq
        self.history = history
        self.timeNs = timeNs
        self.lineSeq = lineSeq
        self.recordOf = recordOf
        self.computer = computer
        self.category = category
        self.title = title
        self.revert = revert
    }

    init?(_ row: JSONValue) {
        guard let seq = row["seq"]?.uint64Value, let category = row["category"]?.stringValue, let title = row["title"]?.stringValue
        else { return nil }
        (self.seq, self.category, self.title) = (seq, category, title)
        history = row["history"]?.stringValue
        timeNs = row["time_ns"]?.int64Value
        lineSeq = row["line_seq"]?.uint64Value
        recordOf = row["record_of"]?.uint64Value
        computer = row["computer"]?.uint64Value
        revert = row["revert"]
    }
}

public struct PresenterHistoryPage: Hashable, Sendable {
    public let rows: [PresenterHistoryRow]
    public let hasMore: Bool
    /// It may miss events.
    public let isPartial: Bool
    /// Every computer of the history shown named by the state or a line read, by its id.
    public let computerNames: [UInt64: String]

    public init(rows: [PresenterHistoryRow], hasMore: Bool, isPartial: Bool, computerNames: [UInt64: String] = [:]) {
        self.rows = rows
        self.hasMore = hasMore
        self.isPartial = isPartial
        self.computerNames = computerNames
    }

    init(_ answer: JSONValue) {
        rows = (answer["rows"]?.items ?? []).compactMap(PresenterHistoryRow.init)
        hasMore = answer["has_more"]?.boolValue ?? false
        isPartial = answer["is_partial"]?.boolValue ?? true
        var names: [UInt64: String] = [:]
        if case .object(let members)? = answer["computer_names"] {
            for (key, value) in members {
                if let id = UInt64(key), let name = value.stringValue { names[id] = name }
            }
        }
        computerNames = names
    }
}

/// What the engine answered last to an ask.
public struct PresenterKept<Value: Sendable>: Sendable {
    /// The window shows it, so it is kept up to date.
    public let isShown: Bool
    /// Why the last read gave none; nil when it gave `value`, or before the first.
    public let code: RavineErrorCode?
    public let value: Value?

    public init(isShown: Bool, code: RavineErrorCode? = nil, value: Value? = nil) {
        self.isShown = isShown
        self.code = code
        self.value = value
    }
}

/// An ask, with how its answer is read.
public struct PresenterKeptAsk<Value: Sendable>: Sendable {
    public let ask: PresenterAsk
    fileprivate let decode: @Sendable (Data) throws(RavineError) -> PresenterKept<Value>
}

private struct KeptEnvelope<Value: Decodable>: Decodable {
    let isShown: Bool
    let code: Int32?
    let value: Value?
}

private struct KeptRows<Row: Decodable & Sendable>: Decodable, Sendable { let rows: [Row] }

extension PresenterKeptAsk {
    private static func of<Form: Decodable & Sendable>(
        _ ask: PresenterAsk, as _: Form.Type, _ value: @escaping @Sendable (Form) -> Value
    ) -> Self {
        Self(ask: ask) { (data) throws(RavineError) in
            let said = try RavineJSON.decode(KeptEnvelope<Form>.self, from: data)
            return PresenterKept(
                isShown: said.isShown, code: said.code.flatMap { $0 == 0 ? nil : RavineErrorCode(rawCode: $0) }, value: said.value.map(value))
        }
    }
}

extension PresenterKeptAsk where Value == [CheckpointRow] {
    public static func checkpoints(computer: UInt64) -> Self {
        of(.checkpoints(computer: computer), as: KeptRows<CheckpointRow>.self) { $0.rows }
    }
}

extension PresenterKeptAsk where Value == HostLists {
    public static func hosts(computer: UInt64) -> Self { of(.hosts(computer: computer), as: HostLists.self) { $0 } }
}

extension PresenterKeptAsk where Value == SshInfo {
    public static func sshInfo(computer: UInt64) -> Self { of(.sshInfo(computer: computer), as: SshInfo.self) { $0 } }
}

extension PresenterKeptAsk where Value == RecordHead {
    public static func recordHead(computer: UInt64) -> Self { of(.recordHead(computer: computer), as: RecordHead.self) { $0 } }
}

extension PresenterKeptAsk where Value == [ReceiptSummary] {
    public static func receipts(computer: UInt64, sinceNs: Int64? = nil, untilNs: Int64? = nil) -> Self {
        of(.receipts(computer: computer, sinceNs: sinceNs, untilNs: untilNs), as: KeptRows<ReceiptSummary>.self) { $0.rows }
    }
}

extension PresenterKeptAsk where Value == ReceiptDetail {
    /// `from` is nil for the checkpoint before `to`.
    public static func receipt(computer: UInt64, from: UInt64?, to: UInt64) -> Self {
        of(.receipt(computer: computer, from: from, to: to), as: ReceiptDetail.self) { $0 }
    }
}

extension PresenterKeptAsk where Value == CheckpointDiff {
    public static func diff(computer: UInt64, from: UInt64, to: UInt64) -> Self {
        of(.diff(computer: computer, from: from, to: to), as: CheckpointDiff.self) { $0 }
    }
}

extension PresenterKeptAsk where Value == [SecretSummary] {
    public static var secrets: Self { of(.secrets, as: KeptRows<SecretSummary>.self) { $0.rows } }
}

extension PresenterKeptAsk where Value == ExtensionList {
    public static var extensions: Self { of(.extensions, as: ExtensionList.self) { $0 } }
}

extension PresenterKeptAsk where Value == ExtensionInspect {
    /// Its manifest is the extension's own text, whose keys no strategy may rename: it is read apart.
    public static func `extension`(id: String, computer: UInt64? = nil) -> Self {
        Self(ask: .extension(id: id, computer: computer)) { (data) throws(RavineError) in
            let said = JSONValue.object(try data.withUnsafeBytes { (bytes) throws(RavineError) in try RavineJSON.object(bytes) })
            return PresenterKept(
                isShown: said["is_shown"]?.boolValue ?? false, code: PresenterRecordPage.code(said["code"]),
                value: try said["value"].map { (value) throws(RavineError) in try ExtensionInspect.decode(value.json()) })
        }
    }
}

extension PresenterKeptAsk where Value == PanelList {
    public static var panels: Self { of(.panels, as: PanelList.self) { $0 } }
}

extension PresenterKeptAsk where Value == PanelView {
    public static func panel(computer: UInt64, extension id: String, panel: String) -> Self {
        of(.panel(computer: computer, extension: id, panel: panel), as: PanelView.self) { $0 }
    }
}

/// What a job answered once it ended.
public struct PresenterJobAnswer<Result: Decodable & Sendable>: Sendable, Decodable {
    public let job: PresenterJob
    /// What it gave; nil while it is not over, when it gives nothing, and when it failed with no answer.
    public let result: Result?
    /// Why it failed, in the words of what refused it.
    public let words: String?

    private enum Keys: String, CodingKey { case result }

    public init(from decoder: any Decoder) throws {
        job = try PresenterJob(from: decoder)
        let c = try decoder.container(keyedBy: Keys.self)
        guard job.state == .ended, c.contains(.result) else {
            (result, words) = (nil, nil)
            return
        }
        // One that failed answers in a form of its own, in words, or not at all.
        result = job.code == 0 ? try c.decode(Result.self, forKey: .result) : try? c.decode(Result.self, forKey: .result)
        words = job.code == 0 ? nil : try? c.decode(String.self, forKey: .result)
    }

    /// Why it failed; nil when it did not.
    public var error: RavineError? {
        guard job.code != 0 else { return nil }
        let code = RavineErrorCode(rawCode: job.code)
        return .failed(code, message: words ?? code.engineName ?? "code \(job.code)")
    }
}

extension ExtensionImportResult: Decodable {
    private enum Keys: String, CodingKey { case kind, data }
    private struct Refused: Decodable { let code: String, reason: String, field: String }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "imported":
            let of = try c.decode(ExtensionImported.self, forKey: .data)
            self = .imported(id: of.id, digest: of.digest)
        case "refused":
            let of = try c.decode(Refused.self, forKey: .data)
            self = .refused(ExtensionImportRefusal(
                code: RavineErrorCode(engineName: of.code) ?? .manifestRefused, reason: of.reason, field: of.field))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown answer to an import")
        }
    }
}

/// The answer of a job that says only that it is over.
public struct PresenterNoAnswer: Decodable, Sendable {}

// ---------------------------------------------------------------------------------------------
// The handle's and client's functions, over these
// ---------------------------------------------------------------------------------------------

extension PresenterHandle {
    public static func open(hosts: [PresenterHostConfig]) throws(RavineError) -> PresenterHandle {
        try open(JSONValue.members(["hosts": .array(hosts.map(\.json))]).json())
    }
}

extension PresenterClient {
    public func show(_ view: PresenterView) throws(RavineError) { try show(viewJSON: view.json.json()) }

    /// Asks host `host` to do `kind`, held to `history`, that of the state the person saw.
    public func act(
        host: UInt32 = 0, history: String? = nil, _ kind: String, _ data: JSONValue? = nil, secret: SecretBytes? = nil
    ) throws(RavineError) -> PresenterActed {
        try act(
            actionJSON: JSONValue.members([
                "host": .uint(UInt64(host)), "history": history.map(JSONValue.string), "do": .of(kind, data),
            ]).json(), secret: secret)
    }

    /// Retries an automatic integrity check of `computer`'s record (0 for the engine's own).
    /// Only for retrying a failed or unrun automatic check (`mac-app-design-v4`), never a manual button.
    public func verifyRecord(host: UInt32 = 0, history: String? = nil, computer: UInt64) throws(RavineError) {
        _ = try act(host: host, history: history, "verify_record", .members(["computer": .uint(computer)]))
    }

    /// The answer to `query` as `type`, decoded from the read's own memory, which is wiped after.
    public func read<T: Decodable>(_ type: T.Type, _ query: PresenterQuery) throws(RavineError) -> T {
        try readData(query) { (data) throws(RavineError) in try RavineJSON.decode(type, from: data) }
    }

    /// The answer to `query`, an object.
    private func readObject(_ query: PresenterQuery) throws(RavineError) -> JSONValue {
        try read(queryJSON: query.json.json()) { (bytes) throws(RavineError) in .object(try RavineJSON.object(bytes)) }
    }

    private func readData<T>(_ query: PresenterQuery, _ body: (Data) throws(RavineError) -> T) throws(RavineError) -> T {
        try read(queryJSON: query.json.json()) { (bytes) throws(RavineError) in
            guard let base = bytes.baseAddress else { return try body(Data()) }
            return try body(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: bytes.count, deallocator: .none))
        }
    }

    public func fleet() throws(RavineError) -> PresenterFleet { try read(PresenterFleet.self, .fleet) }

    /// The whole state; nil before the first is read.
    public func projection(host: UInt32) throws(RavineError) -> RavineProjection? {
        do { return try read(RavineProjection.self, .projection(host: host)) } catch where error.code == .engineUnreachable { return nil }
    }

    public func actions(host: UInt32) throws(RavineError) -> PresenterActions { PresenterActions(try readObject(.actions(host: host))) }

    public func recordRows(host: UInt32, _ window: PresenterRecordWindow) throws(RavineError) -> PresenterRecordPage {
        PresenterRecordPage(try readObject(.recordRows(host: host, window)))
    }

    public func recordLine(host: UInt32, computer: UInt64, seq: UInt64, sub: UInt64 = 0) throws(RavineError) -> PresenterInspectedLine {
        let answer = try readObject(.recordInspector(host: host, computer: computer, seq: seq, sub: sub))
        guard let line = PresenterInspectedLine(answer) else { throw .decodingFailed("PresenterInspectedLine: no line") }
        return line
    }

    public func sinceCheckpoint(host: UInt32, computer: UInt64) throws(RavineError) -> PresenterSinceCheckpoint {
        PresenterSinceCheckpoint(try readObject(.sinceCheckpoint(host: host, computer: computer)))
    }

    public func grainGaps(host: UInt32, computer: UInt64) throws(RavineError) -> PresenterGrainGaps {
        try read(PresenterGrainGaps.self, .grainGaps(host: host, computer: computer))
    }

    public func historyRows(
        host: UInt32, first: UInt32 = 0, count: UInt32, computers: [UInt64] = [], categories: [String] = [], search: String = ""
    ) throws(RavineError) -> PresenterHistoryPage {
        PresenterHistoryPage(try readObject(
            .historyRows(host: host, first: first, count: count, computers: computers, categories: categories, search: search)))
    }

    /// What the engine answered last to `of`, which is read while the window shows it.
    public func kept<Value>(host: UInt32, _ of: PresenterKeptAsk<Value>) throws(RavineError) -> PresenterKept<Value> {
        try kept(of, .aux(host: host, of.ask))
    }

    public func diff(host: UInt32, computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> PresenterKept<CheckpointDiff> {
        try kept(.diff(computer: computer, from: from, to: to), .diff(host: host, computer: computer, from: from, to: to))
    }

    public func network(host: UInt32, computer: UInt64) throws(RavineError) -> PresenterKept<HostLists> {
        try kept(.hosts(computer: computer), .network(host: host, computer: computer))
    }

    public func traffic(host: UInt32) throws(RavineError) -> PresenterKept<PanelList> { try kept(.panels, .traffic(host: host)) }

    private func kept<Value>(_ of: PresenterKeptAsk<Value>, _ query: PresenterQuery) throws(RavineError) -> PresenterKept<Value> {
        try readData(query) { (data) throws(RavineError) in try of.decode(data) }
    }

    /// Where job `id` is. One that ended is forgotten with this answer.
    public func jobResult<Result>(_ id: UInt64, as _: Result.Type) throws(RavineError) -> PresenterJobAnswer<Result> {
        try read(PresenterJobAnswer<Result>.self, .jobResult(id: id))
    }
}
