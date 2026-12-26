import CryptoKit
import Darwin
import Dispatch
import Foundation

@testable import RavineAppCore
@testable import RavineClient

// ---------------------------------------------------------------------------------------------
// Self-contained protocol-v10 JSON builders for PresenterClient tests
// ---------------------------------------------------------------------------------------------

/// Protocol-v10 JSON builders for `TestPresenterBackend` and `PresenterBridge` tests.
enum PresenterTestWire {
    static func historyHex(_ n: UInt64) -> String {
        String(format: "%016llx%016llx", UInt64(0), n)
    }

    static func computerRow(
        id: UInt64,
        name: String,
        state: ComputerState = .running,
        networkMode: NetworkMode = .limited,
        lastCheckpoint: UInt64? = nil,
        parentComputer: UInt64? = nil,
        parentCheckpoint: UInt64? = nil,
        op: UInt64? = nil,
        hosts: [String] = [],
        readHosts: [String] = [],
        askUnlisted: Bool = false,
        askRevision: UInt64 = 0,
        services: [ServiceGrant] = [],
        pauseCause: PauseCause? = nil
    ) -> JSONValue {
        .members([
            "id": .uint(id),
            "name": .string(name),
            "state": .string(state.rawValue),
            "network_mode": .string(networkMode.rawValue),
            "last_checkpoint": lastCheckpoint.map(JSONValue.uint),
            "parent_computer": parentComputer.map(JSONValue.uint),
            "parent_checkpoint": parentCheckpoint.map(JSONValue.uint),
            "op": op.map(JSONValue.uint),
            "hosts": .array(hosts.map(JSONValue.string)),
            "read_hosts": .array(readHosts.map(JSONValue.string)),
            "ask_unlisted": .bool(askUnlisted),
            "ask_revision": .uint(askRevision),
            "services": .array(services.map {
                .members(["port": .uint(UInt64($0.port)), "name": .string($0.name), "grant": .uint($0.grant)])
            }),
            "pause_cause": pauseCause.map { .string($0.rawValue) },
        ])
    }

    static func askLine(
        computer: UInt64,
        fingerprint: String = String(repeating: "a", count: 64),
        line: UInt32 = 1,
        host: String = "api.example.com",
        port: UInt16 = 443,
        method: String = "GET",
        path: String = "/",
        bodySha256: String? = nil,
        ruleVersion: UInt64 = 1,
        status: AskLineStatus = .held,
        answer: AskAction? = nil,
        copies: UInt16 = 1,
        revision: UInt64 = 1,
        rule: String = "",
        tool: String = "",
        service: UInt16 = 0
    ) -> JSONValue {
        .members([
            "computer": .uint(computer),
            "fingerprint": .string(fingerprint),
            "line": .uint(UInt64(line)),
            "host": .string(host),
            "port": .uint(UInt64(port)),
            "method": .string(method),
            "path": .string(path),
            "body_sha256": bodySha256.map(JSONValue.string),
            "rule_version": .uint(ruleVersion),
            "status": .string(status.rawValue),
            "answer": answer.map { .string($0.rawValue) },
            "copies": .uint(UInt64(copies)),
            "revision": .uint(revision),
            "rule": .string(rule),
            "tool": .string(tool),
            "service": .uint(UInt64(service)),
        ])
    }

    static func linkRow(
        id: UInt64,
        computer: UInt64,
        url: String = "https://example.com/auth",
        callbackPort: UInt16? = nil,
        requestedAwakeNs: UInt64 = 1_000
    ) -> JSONValue {
        .members([
            "id": .uint(id),
            "computer": .uint(computer),
            "url": .string(url),
            "callback_port": callbackPort.map { .uint(UInt64($0)) },
            "requested_awake_ns": .uint(requestedAwakeNs),
        ])
    }

    static func secretRow(id: UInt64, name: String, hosts: [String]) -> JSONValue {
        .members(["id": .uint(id), "name": .string(name), "hosts": .array(hosts.map(JSONValue.string))])
    }

    static func attachmentRow(secret: UInt64, computer: UInt64, envVar: String) -> JSONValue {
        .members(["secret": .uint(secret), "computer": .uint(computer), "env_var": .string(envVar)])
    }

    static func portRow(
        id: UInt64,
        computer: UInt64,
        guestPort: UInt16,
        hostPort: UInt16,
        kind: PortKind = .forward,
        state: PortState = .open,
        grantedBy: PortGrantedBy = .you
    ) -> JSONValue {
        .members([
            "id": .uint(id),
            "computer": .uint(computer),
            "guest_port": .uint(UInt64(guestPort)),
            "host_port": .uint(UInt64(hostPort)),
            "kind": .string(kind.rawValue),
            "state": .string(state.rawValue),
            "granted_by": .string(grantedBy.rawValue),
        ])
    }

    static func operationRow(id: UInt64, computer: UInt64? = nil, kind: OperationKind) -> JSONValue {
        .members(["id": .uint(id), "computer": computer.map(JSONValue.uint), "kind": .string(kind.rawValue)])
    }

    static func ruleRow(computer: UInt64, rule: Rule) -> JSONValue {
        let toolJSON: JSONValue = switch rule.tool {
        case .none: .of("none")
        case .any: .of("any")
        case .equals(let k): .of("equals", .string(k))
        case .versionedPrefix(let k): .of("versioned_prefix", .string(k))
        }
        let fieldJSON: JSONValue? = rule.field.map {
            .members([
                "key": .string($0.key),
                "op": .string($0.op.rawValue),
                "values": .array($0.values.map(JSONValue.string)),
            ])
        }
        return .members([
            "computer": .uint(computer),
            "rule": .members([
                "id": .string(rule.id),
                "action": .string(rule.action.rawValue),
                "host": .string(rule.host),
                "method": .string(rule.method),
                "path": .string(rule.path),
                "reason": .string(rule.reason),
                "tool": toolJSON,
                "extension": .string(rule.extension),
                "service": .uint(UInt64(rule.service)),
                "field": fieldJSON,
            ]),
        ])
    }

    static func projection(
        history: String = historyHex(1),
        seq: UInt64 = 1,
        computers: [JSONValue] = [],
        secrets: [JSONValue] = [],
        attachments: [JSONValue] = [],
        links: [JSONValue] = [],
        ports: [JSONValue] = [],
        listeners: [JSONValue] = [],
        portGrants: [JSONValue] = [],
        operations: [JSONValue] = [],
        rules: [JSONValue] = [],
        askLines: [JSONValue] = [],
        extensions: [JSONValue] = []
    ) -> JSONValue {
        .members([
            "v": .int(10),
            "history": .string(history),
            "seq": .uint(seq),
            "computers": .array(computers),
            "secrets": .array(secrets),
            "attachments": .array(attachments),
            "links": .array(links),
            "ports": .array(ports),
            "listeners": .array(listeners),
            "port_grants": .array(portGrants),
            "operations": .array(operations),
            "rules": .array(rules),
            "ask_lines": .array(askLines),
            "extensions": .array(extensions),
        ])
    }

    static func checkpointRow(
        id: UInt64,
        createdAtNs: Int64 = 1_764_000_000_000_000_000,
        trigger: CheckpointTrigger = .asked,
        label: String? = nil,
        parent: UInt64? = nil
    ) -> JSONValue {
        .members([
            "id": .uint(id),
            "created_at_ns": .int(createdAtNs),
            "trigger": .string(trigger.rawValue),
            "label": label.map(JSONValue.string),
            "parent": parent.map(JSONValue.uint),
        ])
    }

    static func secretSummary(
        id: UInt64,
        name: String,
        allowedHosts: [String] = [],
        attachedComputers: [UInt64] = [],
        valueMissing: Bool? = false
    ) -> JSONValue {
        .members([
            "id": .uint(id),
            "name": .string(name),
            "allowed_hosts": .array(allowedHosts.map(JSONValue.string)),
            "attached_computers": .array(attachedComputers.map(JSONValue.uint)),
            "value_missing": valueMissing.map(JSONValue.bool),
        ])
    }

    static func hostLists(
        allowed: [String] = [],
        read: [String] = [],
        seen: [String] = [],
        denied: [String] = [],
        seenLeftOut: UInt32 = 0,
        deniedLeftOut: UInt32 = 0,
        services: [ServiceGrant] = []
    ) -> JSONValue {
        .members([
            "allowed": .array(allowed.map(JSONValue.string)),
            "read": .array(read.map(JSONValue.string)),
            "seen": .array(seen.map(JSONValue.string)),
            "denied": .array(denied.map(JSONValue.string)),
            "seen_left_out": .uint(UInt64(seenLeftOut)),
            "denied_left_out": .uint(UInt64(deniedLeftOut)),
            "services": .array(services.map {
                .members(["port": .uint(UInt64($0.port)), "name": .string($0.name), "grant": .uint($0.grant)])
            }),
        ])
    }

    static func diffRow(path: String, kind: DiffKind, sizeBefore: UInt64? = nil, sizeAfter: UInt64? = nil) -> JSONValue {
        .members([
            "path": .string(path),
            "kind": .string(kind.rawValue),
            "size_before": sizeBefore.map(JSONValue.uint),
            "size_after": sizeAfter.map(JSONValue.uint),
        ])
    }

    static func checkpointDiff(
        rows: [JSONValue] = [],
        gaps: [JSONValue]? = [],
        omittedGaps: UInt32 = 0
    ) -> JSONValue {
        .members([
            "rows": .array(rows),
            "gaps": gaps.map(JSONValue.array),
            "omitted_gaps": .uint(UInt64(omittedGaps)),
        ])
    }

    /// Builds a valid `PresenterRecordRow` JSON object whose `raw` and `row` decode cleanly via `RecordLine(raw:row:)`.
    static func recordRow(
        seq: UInt64,
        computer: UInt64? = 1,
        rowComputer: UInt64? = nil,
        timeNs: Int64 = 1_764_000_000_000_000_000,
        kind: String,
        is isWhat: RecordLineIs = .fact,
        fields: [String: JSONValue] = [:],
        outside: String? = "boundary",
        inside: String? = nil,
        eventSeq: UInt64? = nil,
        history: String? = nil,
        outcome: String? = nil,
        writtenBack: Bool = false,
        moment: Bool = false
    ) -> JSONValue {
        let scopeStr = computer.map { "c\($0)" } ?? "engine"
        let sourceVal: JSONValue
        if let inside {
            sourceVal = .object(["inside": .string(inside)])
        } else if let outside {
            sourceVal = .object(["outside": .string(outside)])
        } else {
            var ev: [String: JSONValue] = ["engine_event": .uint(eventSeq ?? seq)]
            if let history { ev["history"] = .string(history) }
            sourceVal = .object(ev)
        }
        var stored: [String: JSONValue] = fields
        stored["v"] = .int(inside != nil ? 2 : 1)
        stored["seq"] = .uint(seq)
        stored["prev"] = .string(String(repeating: "0", count: 64))
        stored["time"] = .string(rfc3339(ns: timeNs))
        stored["computer"] = .string(scopeStr)
        stored["source"] = sourceVal
        stored["is"] = .string(isWhat.rawValue)
        stored["kind"] = .string(kind)
        let rawText = String(decoding: JSONValue.object(stored).json(), as: UTF8.self)

        let shown: String
        let query: String
        if isWhat == .report {
            shown = "report"
            query = "report"
        } else if kind == "gap" || kind == "silence" || (kind == "disk_gap" && !writtenBack) {
            shown = "gap"
            query = "gap"
        } else {
            shown = "fact"
            switch kind {
            case "model_call", "tool_call", "file_change", "host_reached": query = kind
            default: query = "control"
            }
        }
        let readRow = JSONValue.members([
            "seq": .uint(seq),
            "time_ns": .int(timeNs),
            "shown": .string(shown),
            "query": .string(query),
            "outcome": outcome.map(JSONValue.string),
            "written_back": writtenBack ? .bool(true) : nil,
            "moment": moment ? .bool(true) : nil,
        ])
        return .members([
            "computer": rowComputer.map(JSONValue.uint),
            "seq": .uint(seq),
            "sub": .uint(0),
            "row": readRow,
            "raw": .string(rawText),
        ])
    }

    static func unreadableRow(
        seq: UInt64,
        sub: UInt64 = 0,
        computer: UInt64? = nil,
        reason: String = "RecordLine: invalid JSON",
        version: Int? = nil,
        text: String = "bad",
        textMore: Int = 0,
        spoken: String = "bad",
        spokenMore: Int = 0,
        raw: String = "bad"
    ) -> JSONValue {
        .members([
            "computer": computer.map(JSONValue.uint),
            "seq": .uint(seq),
            "sub": .uint(sub),
            "unreadable": .string(reason),
            "v": version.map { .int(Int64($0)) },
            "text": .string(text),
            "text_more": .int(Int64(textMore)),
            "spoken": .string(spoken),
            "spoken_more": .int(Int64(spokenMore)),
            "raw": .string(raw),
        ])
    }

    static func receiptSegment(
        computer: UInt64,
        name: String,
        after: UInt64 = 0,
        through: UInt64,
        isCut: Bool = false,
        forkedAt: UInt64? = nil
    ) -> JSONValue {
        .members([
            "computer": .uint(computer),
            "name": .string(name),
            "after": .uint(after),
            "through": .uint(through),
            "is_cut": .bool(isCut),
            "forked_at": forkedAt.map(JSONValue.uint),
        ])
    }

    static func historyRow(
        seq: UInt64,
        history: String? = historyHex(1),
        timeNs: Int64? = 1_764_000_000_000_000_000,
        lineSeq: UInt64? = nil,
        recordOf: UInt64? = nil,
        computer: UInt64? = 1,
        category: HistoryCategory,
        title: String,
        revert: JSONValue? = nil
    ) -> JSONValue {
        .members([
            "seq": .uint(seq),
            "history": history.map(JSONValue.string),
            "time_ns": timeNs.map(JSONValue.int),
            "line_seq": lineSeq.map(JSONValue.uint),
            "record_of": recordOf.map(JSONValue.uint),
            "computer": computer.map(JSONValue.uint),
            "category": .string(category.rawValue),
            "title": .string(title),
            "revert": revert,
        ])
    }

    static func check(_ check: PresenterCheck?) -> JSONValue? {
        guard let check else { return nil }
        return .members([
            "is_unchecked": .bool(check.isUnchecked),
            "bad_seq": check.badSeq.map(JSONValue.uint),
            "checked_lines": check.checkedLines.map(JSONValue.uint),
            "failure": check.failure.map(JSONValue.string),
        ])
    }

    static func presenterComputer(_ c: PresenterComputer) -> JSONValue {
        .members([
            "id": .uint(c.id),
            "name": .string(c.name),
            "state": .string(c.state.rawValue),
            "network_mode": .string(c.networkMode.rawValue),
            "pause_cause": c.pauseCause.map { .string($0.rawValue) },
            "waiting_links": .int(Int64(c.waitingLinks)),
            "waiting_asks": .int(Int64(c.waitingAsks)),
            "ask_revision": .uint(c.askRevision),
            "refused": c.refused.map { .int(Int64($0)) },
            "has_gap": c.hasGap.map(JSONValue.bool),
            "record_code": c.recordCode.map { .int(Int64($0)) },
            "check": check(c.check),
            "damaged_above": c.damagedAbove.map(JSONValue.uint),
        ])
    }

    static func jobAnswer(
        id: UInt64,
        host: UInt32? = 0,
        what: String = "job",
        state: PresenterJob.State = .ended,
        code: Int32 = 0,
        result: JSONValue? = nil,
        progress: String? = nil,
        sent: UInt64? = nil,
        total: UInt64? = nil
    ) -> JSONValue {
        .members([
            "v": .int(10),
            "id": .uint(id),
            "host": host.map { .uint(UInt64($0)) },
            "what": .string(what),
            "state": .string(state.rawValue),
            "code": .int(Int64(code)),
            "result": result,
            "progress": progress.map(JSONValue.string),
            "sent": sent.map(JSONValue.uint),
            "total": total.map(JSONValue.uint),
        ])
    }

    private static func rfc3339(ns: Int64) -> String {
        let secs = ns >= 0 ? ns / 1_000_000_000 : (ns - 999_999_999) / 1_000_000_000
        let frac = ns - secs * 1_000_000_000
        var t = time_t(secs)
        var tm = Darwin.tm()
        gmtime_r(&t, &tm)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%09lldZ",
            tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, frac)
    }
}

// ---------------------------------------------------------------------------------------------
// In-memory PresenterClient test double
// ---------------------------------------------------------------------------------------------

/// In-memory `PresenterClient` test double.
/// Every staged read serializes to real protocol-v10 JSON so `PresenterWire` decoders run unchanged.
final class TestPresenterBackend: PresenterClient, @unchecked Sendable {
    struct RecordedAction: Equatable, Sendable {
        let raw: Data
        let json: JSONValue
        let host: UInt32
        let history: String?
        let kind: String
        let data: JSONValue?
        /// Length and SHA-256 hex digest computed inside `SecretBytes.consumeAndWipe` when a secret was passed.
        /// Plaintext secret bytes never leave `consumeAndWipe`.
        let secretLength: Int?
        let secretSha256: String?

        func matchesSecret(_ expected: some Sequence<UInt8>) -> Bool {
            guard let secretLength, let secretSha256 else { return false }
            var hasher = SHA256()
            var count = 0
            let handled: Bool = expected.withContiguousStorageIfAvailable { buf in
                count = buf.count
                hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
                return true
            } ?? false
            if !handled {
                var byte: UInt8 = 0
                defer { _ = withUnsafeMutableBytes(of: &byte) { memset_s($0.baseAddress!, 1, 0, 1) } }
                for b in expected {
                    byte = b
                    withUnsafeBytes(of: &byte) { hasher.update(bufferPointer: $0) }
                    count += 1
                }
            }
            guard count == secretLength else { return false }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return digest == secretSha256
        }
    }

    struct ReceiptScopeKey: Hashable, Sendable {
        let from: UInt64
        let to: UInt64
    }

    struct RecordLineKey: Hashable, Sendable {
        let seq: UInt64
        let sub: UInt64
    }

    struct KeptEntry: Sendable {
        var isShown: Bool
        var code: RavineErrorCode?
        var value: JSONValue?

        init(isShown: Bool = true, code: RavineErrorCode? = nil, value: JSONValue? = nil) {
            self.isShown = isShown
            self.code = code
            self.value = value
        }
    }

    struct RecordData: Sendable {
        var rows: [JSONValue] = []
        var isRead = true
        var code: RavineErrorCode?
        var mayLackLines = false
        var totalLines: UInt64?
        var totalReports: UInt64?
        var disk = PresenterRecordPage.Disk()
        var receiptPages: [ReceiptScopeKey: JSONValue] = [:]
        var inspector: [RecordLineKey: JSONValue] = [:]
        var opinions: [UInt64: JSONValue] = [:]
        var sinceCheckpoint: JSONValue?
        var sinceCheckpointError: RavineError?
        var grainGaps: [Int64] = []
        var grainGapsError: RavineError?
        /// Nil for one worked out from `rows`.
        var feedMeta: PresenterFeedMeta?
        /// Moves on each time `rows` or `receiptPages` hold something else, as the log version of a record does.
        fileprivate(set) var logVersion: UInt64 = 1
        var grainColumns: [PresenterGrainColumn]?
        var stratum: (counts: PresenterStratumCounts, particles: [PresenterParticle])?
        var receiptApertures: [ReceiptScopeKey: (counts: PresenterStratumCounts, slots: [PresenterReceiptSlot])] = [:]
    }

    struct RecordRead: Equatable { let computer: UInt64, count: UInt64 }

    struct HostData: Sendable {
        var index: UInt32
        var name: String?
        var isFollowed = true
        var phase: PresenterHost.Phase = .live
        var reason: PresenterHost.Reason = .none
        var code: Int32 = 0
        var engineVersion: UInt16? = 10
        var recorderState: RecorderState? = .running
        var recorderLag: UInt64? = 0
        var check: PresenterCheck?
        var history: String?
        var secretsCount: Int?
        var computers: [PresenterComputer]?
        var heldAsks: [JSONValue] = []
        var projection: JSONValue?
        var actions: JSONValue = .members([
            "v": .int(10), "under_way": .array([]), "ended": .array([]), "sequences": .array([]),
            "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ])
        var records: [UInt64: RecordData] = [:]
        var historyRows: [JSONValue] = []
        var historyIsPartial = false
        var historyComputerNames: [UInt64: String] = [:]
        var aux: [PresenterAsk: KeptEntry] = [:]
    }

    private let lock = NSLock()
    private var closed = false
    private var watchQueue: DispatchQueue?
    private var onWake: (@Sendable (PresenterVersions) -> Void)?
    private var versions = PresenterVersions()
    private var hosts: [UInt32: HostData] = [:]
    private var nextHostIndex: UInt32 = 0
    private var nextActionId: UInt64 = 1
    private var fleetImage: JSONValue?
    private var jobResults: [UInt64: JSONValue] = [:]

    // Observations
    private var recordedActionsStorage: [RecordedAction] = []
    private var shownViewsStorage: [JSONValue] = []
    private var recordReadsStorage: [RecordRead] = []
    private var verifiedRecordsStorage: [(host: UInt32, computer: UInt64)] = []
    private var closeCallsStorage: [(quitMode: PresenterQuitMode, timeoutMs: UInt32)] = []

    // Hooks / fault injection
    private var actHandler: (@Sendable (RecordedAction, TestPresenterBackend) throws(RavineError) -> PresenterActed)?
    private var showHandler: (@Sendable (JSONValue) throws(RavineError) -> Void)?
    private var grainProjectHandler: (@Sendable (PresenterGrainRequest, Int) throws(RavineError) -> [PresenterGrainColumn])?
    private var closeErrorStorage: RavineError?
    private var readErrorStorage: RavineError?

    init(hostNames: [String?] = [nil]) {
        for name in hostNames {
            let index = nextHostIndex
            nextHostIndex += 1
            hosts[index] = HostData(index: index, name: name)
        }
    }

    // -----------------------------------------------------------------------------------------
    // Staging & inspection API
    // -----------------------------------------------------------------------------------------

    var isClosed: Bool { lock.withLock { closed } }
    var recordedActions: [RecordedAction] { lock.withLock { recordedActionsStorage } }
    /// Every page of a record read, with how many lines were asked for: none for one read for what is said of it alone.
    var recordReads: [RecordRead] { lock.withLock { recordReadsStorage } }
    var shownViews: [JSONValue] { lock.withLock { shownViewsStorage } }
    var lastShownView: JSONValue? { lock.withLock { shownViewsStorage.last } }
    var verifiedRecords: [(host: UInt32, computer: UInt64)] { lock.withLock { verifiedRecordsStorage } }
    var closeCalls: [(quitMode: PresenterQuitMode, timeoutMs: UInt32)] { lock.withLock { closeCallsStorage } }

    func clearRecordedActions() { lock.withLock { recordedActionsStorage.removeAll() } }
    func clearShownViews() { lock.withLock { shownViewsStorage.removeAll() } }

    func setActHandler(_ handler: (@Sendable (RecordedAction, TestPresenterBackend) throws(RavineError) -> PresenterActed)?) {
        lock.withLock { actHandler = handler }
    }

    func setShowHandler(_ handler: (@Sendable (JSONValue) throws(RavineError) -> Void)?) {
        lock.withLock { showHandler = handler }
    }

    func setGrainProjectHandler(_ handler: (@Sendable (PresenterGrainRequest, Int) throws(RavineError) -> [PresenterGrainColumn])?) {
        lock.withLock { grainProjectHandler = handler }
    }

    func setCloseError(_ error: RavineError?) { lock.withLock { closeErrorStorage = error } }
    func setReadError(_ error: RavineError?) { lock.withLock { readErrorStorage = error } }
    func setFleetImage(_ image: JSONValue?) { lock.withLock { fleetImage = image } }

    func modifyHost(_ index: UInt32 = 0, _ body: (inout HostData) -> Void) {
        lock.withLock {
            var data = hosts[index] ?? HostData(index: index)
            body(&data)
            hosts[index] = data
            if index >= nextHostIndex { nextHostIndex = index + 1 }
        }
    }

    func modifyRecord(host: UInt32 = 0, computer: UInt64, _ body: (inout RecordData) -> Void) {
        modifyHost(host) { h in
            var record = h.records[computer] ?? RecordData()
            let before = record
            body(&record)
            if record.rows != before.rows || record.receiptPages != before.receiptPages { record.logVersion += 1 }
            h.records[computer] = record
        }
    }

    /// Stages a full projection JSON on `host`, deriving `HostData`'s `history`, `secretsCount`,
    /// `computers`, and `heldAsks` automatically (preserving existing per-computer record metadata/checks).
    func stageProjection(
        _ projection: JSONValue,
        host: UInt32 = 0,
        phase: PresenterHost.Phase = .live,
        reason: PresenterHost.Reason = .none,
        code: Int32 = 0,
        recorderState: RecorderState? = .running,
        recorderLag: UInt64? = 0,
        bump topics: PresenterTopics = [.fleet, .projection],
        notify: Bool = false
    ) {
        modifyHost(host) { h in
            h.phase = phase
            h.reason = reason
            h.code = code
            h.recorderState = recorderState
            h.recorderLag = recorderLag
            h.projection = projection
            h.history = projection["history"]?.stringValue
            h.secretsCount = projection["secrets"]?.items.count ?? 0
            let links = projection["links"]?.items ?? []
            let asks = projection["ask_lines"]?.items ?? []
            let heldAsks = asks.filter { $0["status"]?.stringValue == AskLineStatus.held.rawValue }
            h.heldAsks = heldAsks
            let existingById = Dictionary((h.computers ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            h.computers = (projection["computers"]?.items ?? []).compactMap { row -> PresenterComputer? in
                guard let id = row["id"]?.uint64Value,
                      let name = row["name"]?.stringValue,
                      let state = row["state"]?.stringValue.flatMap(ComputerState.init(rawValue:)),
                      let mode = row["network_mode"]?.stringValue.flatMap(NetworkMode.init(rawValue:))
                else { return nil }
                let prior = existingById[id]
                let linkCount = links.count { $0["computer"]?.uint64Value == id }
                let askCount = heldAsks.count { $0["computer"]?.uint64Value == id }
                let askRev = row["ask_revision"]?.uint64Value ?? 0
                let pause = row["pause_cause"]?.stringValue.flatMap(PauseCause.init(rawValue:))
                return PresenterComputer(
                    id: id, name: name, state: state, networkMode: mode, pauseCause: pause,
                    waitingLinks: linkCount, waitingAsks: askCount, askRevision: askRev,
                    refused: prior?.refused, hasGap: prior?.hasGap, recordCode: prior?.recordCode,
                    check: prior?.check, damagedAbove: prior?.damagedAbove)
            }
        }
        if !topics.isEmpty { bump(topics, notify: notify) }
    }

    func stageCheck(host: UInt32 = 0, computer: UInt64? = nil, check: PresenterCheck?, damagedAbove: UInt64? = nil, notify: Bool = false) {
        modifyHost(host) { h in
            if let computer {
                h.computers = h.computers?.map { c in
                    guard c.id == computer else { return c }
                    return PresenterComputer(
                        id: c.id, name: c.name, state: c.state, networkMode: c.networkMode,
                        pauseCause: c.pauseCause, waitingLinks: c.waitingLinks, waitingAsks: c.waitingAsks,
                        askRevision: c.askRevision, refused: c.refused, hasGap: c.hasGap,
                        recordCode: c.recordCode, check: check, damagedAbove: damagedAbove ?? c.damagedAbove)
                }
            } else {
                h.check = check
            }
        }
        bump([.fleet, .record], notify: notify)
    }

    func stageAux(_ ask: PresenterAsk, host: UInt32 = 0, isShown: Bool = true, code: RavineErrorCode? = nil, value: JSONValue? = nil, notify: Bool = false) {
        modifyHost(host) { $0.aux[ask] = KeptEntry(isShown: isShown, code: code, value: value) }
        bump(.aux, notify: notify)
    }

    func stageCheckpoints(_ rows: [JSONValue], computer: UInt64, host: UInt32 = 0, isShown: Bool = true, code: RavineErrorCode? = nil, notify: Bool = false) {
        stageAux(.checkpoints(computer: computer), host: host, isShown: isShown, code: code, value: code == nil ? .members(["rows": .array(rows)]) : nil, notify: notify)
    }

    func stageSecrets(_ rows: [JSONValue], host: UInt32 = 0, isShown: Bool = true, code: RavineErrorCode? = nil, notify: Bool = false) {
        stageAux(.secrets, host: host, isShown: isShown, code: code, value: code == nil ? .members(["rows": .array(rows)]) : nil, notify: notify)
    }

    func stageHostLists(_ value: JSONValue, computer: UInt64, host: UInt32 = 0, isShown: Bool = true, code: RavineErrorCode? = nil, notify: Bool = false) {
        stageAux(.hosts(computer: computer), host: host, isShown: isShown, code: code, value: value, notify: notify)
    }

    func stageDiff(_ value: JSONValue?, computer: UInt64, from: UInt64, to: UInt64, host: UInt32 = 0, isShown: Bool = true, code: RavineErrorCode? = nil, notify: Bool = false) {
        stageAux(.diff(computer: computer, from: from, to: to), host: host, isShown: isShown, code: code, value: value, notify: notify)
    }

    func stageExtensions(_ value: JSONValue, host: UInt32 = 0, isShown: Bool = true, code: RavineErrorCode? = nil, notify: Bool = false) {
        stageAux(.extensions, host: host, isShown: isShown, code: code, value: value, notify: notify)
    }

    func stagePanels(_ value: JSONValue, host: UInt32 = 0, isShown: Bool = true, code: RavineErrorCode? = nil, notify: Bool = false) {
        stageAux(.panels, host: host, isShown: isShown, code: code, value: value, notify: notify)
    }

    func stagePanel(_ value: JSONValue, computer: UInt64, extension id: String, panel: String, host: UInt32 = 0, isShown: Bool = true, code: RavineErrorCode? = nil, notify: Bool = false) {
        stageAux(.panel(computer: computer, extension: id, panel: panel), host: host, isShown: isShown, code: code, value: value, notify: notify)
    }

    func stageActions(_ json: JSONValue, host: UInt32 = 0, notify: Bool = false) {
        modifyHost(host) { $0.actions = json }
        bump(.actions, notify: notify)
    }

    func stageJobResult(id: UInt64, _ json: JSONValue, notify: Bool = false) {
        lock.withLock { jobResults[id] = json }
        bump(.jobs, notify: notify)
    }

    func stageHistory(
        rows: [JSONValue],
        computerNames: [UInt64: String] = [:],
        isPartial: Bool = false,
        host: UInt32 = 0,
        notify: Bool = false
    ) {
        modifyHost(host) { h in
            h.historyRows = rows
            h.historyComputerNames = computerNames
            h.historyIsPartial = isPartial
        }
        bump(.history, notify: notify)
    }

    func stageSinceCheckpoint(_ json: JSONValue, computer: UInt64, host: UInt32 = 0, notify: Bool = false) {
        modifyRecord(host: host, computer: computer) {
            $0.sinceCheckpoint = json
            $0.sinceCheckpointError = nil
        }
        bump(.record, notify: notify)
    }

    func stageGrainGaps(_ gapTimes: [Int64], computer: UInt64, host: UInt32 = 0, notify: Bool = false) {
        modifyRecord(host: host, computer: computer) {
            $0.grainGaps = gapTimes
            $0.grainGapsError = nil
        }
        bump(.record, notify: notify)
    }

    /// Marks `topics` dirty, advances their counters, and optionally wakes the registered watcher.
    func bump(_ topics: PresenterTopics, notify: Bool = true) {
        let target: (DispatchQueue, @Sendable (PresenterVersions) -> Void)? = lock.withLock {
            guard !closed, !topics.isEmpty else { return nil }
            versions.total += 1
            versions.dirty.formUnion(topics)
            if topics.contains(.fleet) { versions.fleet += 1 }
            if topics.contains(.projection) { versions.projection += 1 }
            if topics.contains(.actions) { versions.actions += 1 }
            if topics.contains(.record) { versions.record += 1 }
            if topics.contains(.history) { versions.history += 1 }
            if topics.contains(.aux) { versions.aux += 1 }
            if topics.contains(.jobs) { versions.jobs += 1 }
            guard notify, let q = watchQueue, let cb = onWake else { return nil }
            return (q, cb)
        }
        guard let (queue, cb) = target else { return }
        queue.async { [weak self] in
            guard let self, let v = try? self.pollVersions(), !v.dirty.isEmpty else { return }
            cb(v)
        }
    }

    private func withLocked<R>(_ body: () throws(RavineError) -> R) throws(RavineError) -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // -----------------------------------------------------------------------------------------
    // PresenterClient conformance
    // -----------------------------------------------------------------------------------------

    func watch(on queue: DispatchQueue, _ onWake: @escaping @Sendable (PresenterVersions) -> Void) throws(RavineError) {
        let shouldWake: Bool = try withLocked { () throws(RavineError) in
            guard !closed else { throw Self.closedError }
            guard self.onWake == nil else { throw .failed(.invalidArgument, message: "already watched") }
            self.watchQueue = queue
            self.onWake = onWake
            return !versions.dirty.isEmpty
        }
        if shouldWake {
            queue.async { [weak self] in
                guard let self, let v = try? self.pollVersions(), !v.dirty.isEmpty else { return }
                onWake(v)
            }
        }
    }

    func pollVersions() throws(RavineError) -> PresenterVersions {
        try withLocked { () throws(RavineError) in
            guard !closed else { throw Self.closedError }
            let current = versions
            versions.dirty = []
            return current
        }
    }

    func show(viewJSON: Data) throws(RavineError) {
        let parsed = try Self.parseObject(viewJSON)
        let handler: (@Sendable (JSONValue) throws(RavineError) -> Void)? = try withLocked { () throws(RavineError) in
            guard !closed else { throw Self.closedError }
            return showHandler
        }
        if let search = parsed["record"]?["search"]?.stringValue,
           search.utf8.count > PresenterRecordFilter.maxSearchBytes
        {
            throw .failed(.invalidArgument, message: "invalid_argument")
        }
        try handler?(parsed)
        try withLocked { () throws(RavineError) in
            guard !closed else { throw Self.closedError }
            shownViewsStorage.append(parsed)
        }
        bump(.record, notify: true)
    }

    func act(actionJSON: Data, secret: SecretBytes?) throws(RavineError) -> PresenterActed {
        defer { secret?.wipe() }
        try withLocked { () throws(RavineError) in
            guard !closed else { throw Self.closedError }
        }
        var secretLength: Int?
        var secretSha256: String?
        if let secret {
            let (len, digest) = try secret.consumeAndWipe { raw -> (Int, String) in
                var hasher = SHA256()
                hasher.update(bufferPointer: UnsafeRawBufferPointer(raw))
                let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                return (raw.count, hex)
            }
            secretLength = len
            secretSha256 = digest
        }
        let parsed = try Self.parseObject(actionJSON)
        let host = UInt32(parsed["host"]?.uint64Value ?? 0)
        let history = parsed["history"]?.stringValue
        let doObj = parsed["do"]
        let kind = doObj?["kind"]?.stringValue ?? ""
        let data = doObj?["data"]

        // Enforce Zig's `adds_secret` and `SecretValue.capacity` guards when a secret is supplied.
        if let secretLength {
            let addsSecret = kind == "call"
                && data?["kind"]?.stringValue == "secrets"
                && data?["data"]?["kind"]?.stringValue == "add"
            if secretLength > 0 && !addsSecret {
                throw .failed(.invalidArgument, message: "invalid_argument")
            }
            if secretLength > 65_536 {
                throw .failed(.invalidInput, message: "invalid_input")
            }
        }

        let recorded = RecordedAction(
            raw: actionJSON, json: parsed, host: host, history: history, kind: kind, data: data,
            secretLength: secretLength, secretSha256: secretSha256)

        let handler: (@Sendable (RecordedAction, TestPresenterBackend) throws(RavineError) -> PresenterActed)? =
            try withLocked { () throws(RavineError) in
                guard !closed else { throw Self.closedError }
                recordedActionsStorage.append(recorded)
                return actHandler
            }
        if let handler { return try handler(recorded, self) }

        return try withLocked { () throws(RavineError) in
            guard !closed else { throw Self.closedError }
            switch kind {
            case "follow_host":
                let index = nextHostIndex
                nextHostIndex += 1
                let name = data?["name"]?.stringValue
                hosts[index] = HostData(index: index, name: name)
                return .queued(UInt64(index))
            case "unfollow_host":
                hosts[host]?.isFollowed = false
                return .queued(0)
            case "verify_record":
                guard let h = hosts[host] else {
                    throw .failed(.invalidArgument, message: "invalid_argument")
                }
                guard let computer = data?["computer"]?.uint64Value else {
                    throw .failed(.invalidArgument, message: "invalid_argument")
                }
                guard h.isFollowed, h.phase == .live, let current = h.history else {
                    throw .failed(.engineUnreachable, message: "engine_unreachable")
                }
                if let seen = history, seen != current {
                    throw .failed(.historyChanged, message: "history_changed")
                }
                let known = computer == 0
                    || (h.computers?.contains(where: { $0.id == computer }) ?? false)
                    || h.records[computer] != nil
                guard known else {
                    throw .failed(.unknownComputer, message: "unknown_computer")
                }
                verifiedRecordsStorage.append((host: host, computer: computer))
                return .queued(0)
            case "read_older", "read_again", "reconnect", "dismiss_import":
                return .queued(0)
            default:
                let id = nextActionId
                nextActionId += 1
                return .queued(id)
            }
        }
    }

    func read<T>(queryJSON: Data, _ body: (UnsafeRawBufferPointer) throws(RavineError) -> T) throws(RavineError) -> T {
        let query = try Self.parseObject(queryJSON)
        let payload = try answerQuery(query)
        var bytes = payload.json()
        defer {
            let count = bytes.count
            bytes.withUnsafeMutableBytes { buf in
                if let base = buf.baseAddress, count > 0 {
                    _ = memset_s(base, count, 0, count)
                }
            }
        }
        return try bytes.withUnsafeBytes { raw throws(RavineError) in try body(raw) }
    }

    func grainProject(request: PresenterGrainRequest, capacity: Int) throws(RavineError) -> [PresenterGrainColumn] {
        guard capacity >= 0 else { throw .failed(.invalidArgument, message: "negative capacity") }
        let (handler, hostData) = try withLocked { () throws(RavineError) in
            guard !closed else { throw Self.closedError }
            return (grainProjectHandler, hosts[request.host])
        }
        if let handler { return try handler(request, capacity) }
        guard let record = hostData?.records[request.computer] else {
            throw .failed(.unknownComputer, message: "unknown_computer")
        }
        if let cols = record.grainColumns {
            if cols.count >= capacity { return Array(cols.prefix(capacity)) }
            return cols + Array(repeating: PresenterGrainColumn(), count: capacity - cols.count)
        }
        return Array(repeating: PresenterGrainColumn(), count: capacity)
    }

    func stratumCounts(
        host: UInt32, computer: UInt64, nowNs: Int64
    ) throws(RavineError) -> (counts: PresenterStratumCounts, particles: [PresenterParticle]) {
        try withLocked { () throws(RavineError) in
            guard !closed else { throw Self.closedError }
            guard let record = hosts[host]?.records[computer] else {
                throw .failed(.unknownComputer, message: "unknown_computer")
            }
            return record.stratum ?? (PresenterStratumCounts(), [])
        }
    }

    func receiptAperture(
        host: UInt32, computer: UInt64, from: UInt64, to: UInt64
    ) throws(RavineError) -> (counts: PresenterStratumCounts, slots: [PresenterReceiptSlot]) {
        try withLocked { () throws(RavineError) in
            guard !closed else { throw Self.closedError }
            guard let record = hosts[host]?.records[computer] else {
                throw .failed(.unknownComputer, message: "unknown_computer")
            }
            guard to != 0, let aperture = record.receiptApertures[ReceiptScopeKey(from: from, to: to)] else {
                throw .failed(.unknownReceipt, message: "unknown_receipt")
            }
            return aperture
        }
    }

    func feedMeta(host: UInt32, computer: UInt64) throws(RavineError) -> PresenterFeedMeta {
        try withLocked { () throws(RavineError) in
            guard !closed else { throw Self.closedError }
            guard let record = hosts[host]?.records[computer] else {
                throw .failed(.unknownComputer, message: "unknown_computer")
            }
            if let meta = record.feedMeta { return meta }
            return PresenterFeedMeta(
                logVersion: record.logVersion, grainVersion: 1,
                lastSeq: record.rows.compactMap { $0["seq"]?.uint64Value }.max(),
                lines: record.rows.count, mayLackLines: record.mayLackLines)
        }
    }

    func beginClose(quitMode: PresenterQuitMode, timeoutMs: UInt32) {
        lock.withLock {
            closed = true
            watchQueue = nil
            onWake = nil
        }
    }

    func close(quitMode: PresenterQuitMode, timeoutMs: UInt32) async throws(RavineError) {
        let error: RavineError? = lock.withLock {
            closed = true
            watchQueue = nil
            onWake = nil
            closeCallsStorage.append((quitMode: quitMode, timeoutMs: timeoutMs))
            return closeErrorStorage
        }
        if let error { throw error }
    }

    // -----------------------------------------------------------------------------------------
    // Query dispatch -> protocol-v10 JSON
    // -----------------------------------------------------------------------------------------

    private func answerQuery(_ query: JSONValue) throws(RavineError) -> JSONValue {
        try withLocked { () throws(RavineError) in
            guard !closed else { throw Self.closedError }
            if let readErrorStorage { throw readErrorStorage }
            guard let kind = query["kind"]?.stringValue else {
                throw .failed(.invalidArgument, message: "invalid_argument")
            }
            let data = query["data"]
            switch kind {
            case "fleet":
                let sorted = hosts.keys.sorted().compactMap { hosts[$0] }.map { h -> JSONValue in
                    .members([
                        "index": .uint(UInt64(h.index)),
                        "name": h.name.map(JSONValue.string),
                        "is_followed": .bool(h.isFollowed),
                        "phase": .string(h.phase.rawValue),
                        "reason": .string(h.reason.rawValue),
                        "code": .int(Int64(h.code)),
                        "engine_version": h.engineVersion.map { .uint(UInt64($0)) },
                        "recorder_state": h.recorderState.map { .string($0.rawValue) },
                        "recorder_lag": h.recorderLag.map(JSONValue.uint),
                        "check": PresenterTestWire.check(h.check),
                        "history": h.history.map(JSONValue.string),
                        "secrets": h.secretsCount.map { .int(Int64($0)) },
                        "computers": h.computers.map { .array($0.map(PresenterTestWire.presenterComputer)) },
                        "held_asks": h.history != nil ? .array(h.heldAsks) : nil,
                    ])
                }
                return .members(["v": .int(10), "hosts": .array(sorted), "image": fleetImage])

            case "projection":
                let h = try hostLocked(data)
                guard let projection = h.projection else {
                    throw .failed(.engineUnreachable, message: "engine_unreachable")
                }
                return projection

            case "actions":
                return try hostLocked(data).actions

            case "record_rows":
                if let search = data?["filter"]?["search"]?.stringValue,
                   search.utf8.count > PresenterRecordFilter.maxSearchBytes
                {
                    throw .failed(.invalidArgument, message: "invalid_argument")
                }
                let h = try hostLocked(data)
                let computer = data?["computer"]?.uint64Value ?? 0
                let from = data?["from"]?.uint64Value ?? 0
                let to = data?["to"]?.uint64Value ?? 0
                recordReadsStorage.append(RecordRead(computer: computer, count: data?["count"]?.uint64Value ?? 0))
                if to == 0, from != 0 { throw .failed(.unknownReceipt, message: "unknown_receipt") }
                guard let record = h.records[computer] else {
                    throw .failed(.unknownComputer, message: "unknown_computer")
                }
                if to != 0, let page = record.receiptPages[ReceiptScopeKey(from: from, to: to)] {
                    return page
                }
                let first = Int(data?["first"]?.uint64Value ?? 0)
                let count = Int(data?["count"]?.uint64Value ?? 0)
                let filter = data?["filter"]
                let filtered = Self.filterRecordRows(record.rows, filter: filter)
                let slice = Array(filtered.dropFirst(first).prefix(count))
                let hasMore = filtered.count > first + count
                let reports = record.totalReports ?? UInt64(record.rows.count {
                    $0["row"]?["shown"]?.stringValue == "report" && $0["row"]?["moment"]?.boolValue != true
                })
                var members: [String: JSONValue?] = [
                    "v": .int(10),
                    "rows": .array(slice),
                    "has_more": .bool(hasMore),
                    "is_read": .bool(record.isRead),
                    "code": record.code.map { .int(Int64($0.rawCode)) },
                    "held": .uint(UInt64(record.rows.count)),
                    "may_lack_lines": .bool(record.mayLackLines),
                    "total_lines": .uint(record.totalLines ?? UInt64(record.rows.count)),
                    "total_reports": .uint(reports),
                    "disk": .members([
                        "is_reading": .bool(record.disk.isReading),
                        "has_older": .bool(record.disk.hasOlder),
                        "reached_start": .bool(record.disk.reachedStart),
                        "searched_all": .bool(record.disk.searchedAll),
                        "is_full": .bool(record.disk.isFull),
                        "is_unavailable": .bool(record.disk.isUnavailable),
                    ]),
                ]
                if to != 0 {
                    members["receipt_status"] = .string("unknown")
                    members["segments"] = .array([])
                }
                return .members(members)

            case "record_inspector":
                let h = try hostLocked(data)
                let computer = data?["computer"]?.uint64Value ?? 0
                let seq = data?["seq"]?.uint64Value ?? 0
                let sub = data?["sub"]?.uint64Value ?? 0
                guard let record = h.records[computer] else {
                    throw .failed(.unknownComputer, message: "unknown_computer")
                }
                if let explicit = record.inspector[RecordLineKey(seq: seq, sub: sub)] { return explicit }
                guard let row = record.rows.first(where: { $0["seq"]?.uint64Value == seq && ($0["sub"]?.uint64Value ?? 0) == sub }),
                      case .object(var members) = row
                else {
                    throw .failed(.unknownReceipt, message: "unknown_receipt")
                }
                members["v"] = .int(10)
                if let opinion = record.opinions[seq] { members["opinion"] = opinion }
                return .object(members)

            case "since_checkpoint":
                let h = try hostLocked(data)
                let computer = data?["computer"]?.uint64Value ?? 0
                guard computer != 0, let record = h.records[computer] else {
                    throw .failed(.unknownComputer, message: "unknown_computer")
                }
                if let err = record.sinceCheckpointError { throw err }
                if let explicit = record.sinceCheckpoint { return explicit }
                return .members([
                    "v": .int(10),
                    "checkpoint": nil,
                    "file_changes": .array([]),
                    "file_gaps": .array([]),
                    "file_gap_count": .int(0),
                    "unreadable_count": .int(0),
                    "is_cut": .bool(false),
                    "other_counts": .array([]),
                ])

            case "grain_gaps":
                let h = try hostLocked(data)
                let computer = data?["computer"]?.uint64Value ?? 0
                guard let record = h.records[computer] else {
                    throw .failed(.unknownComputer, message: "unknown_computer")
                }
                if let err = record.grainGapsError { throw err }
                return .members(["v": .int(10), "gap_times": .array(record.grainGaps.map(JSONValue.int))])

            case "history_rows":
                let h = try hostLocked(data)
                let first = Int(data?["first"]?.uint64Value ?? 0)
                let count = Int(data?["count"]?.uint64Value ?? 0)
                let computers = Set((data?["computers"]?.items ?? []).compactMap(\.uint64Value))
                let categories = Set((data?["categories"]?.items ?? []).compactMap(\.stringValue))
                let search = (data?["search"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let filtered = h.historyRows.filter { row in
                    if !computers.isEmpty {
                        guard let c = row["computer"]?.uint64Value, computers.contains(c) else { return false }
                    }
                    if !categories.isEmpty {
                        guard let cat = row["category"]?.stringValue, categories.contains(cat) else { return false }
                    }
                    if !search.isEmpty {
                        let title = (row["title"]?.stringValue ?? "").lowercased()
                        let compName = row["computer"]?.uint64Value.flatMap { h.historyComputerNames[$0]?.lowercased() } ?? ""
                        if !title.contains(search) && !compName.contains(search) { return false }
                    }
                    return true
                }
                let slice = Array(filtered.dropFirst(first).prefix(count))
                var namesObj: [String: JSONValue] = [:]
                for (id, name) in h.historyComputerNames { namesObj[String(id)] = .string(name) }
                return .members([
                    "v": .int(10),
                    "rows": .array(slice),
                    "has_more": .bool(filtered.count > first + count),
                    "is_partial": .bool(h.historyIsPartial),
                    "computer_names": .object(namesObj),
                ])

            case "diff":
                let h = try hostLocked(data)
                let ask = PresenterAsk.diff(
                    computer: data?["computer"]?.uint64Value ?? 0,
                    from: data?["from"]?.uint64Value ?? 0,
                    to: data?["to"]?.uint64Value ?? 0)
                return Self.keptEnvelope(h.aux[ask])

            case "network":
                let h = try hostLocked(data)
                return Self.keptEnvelope(h.aux[.hosts(computer: data?["computer"]?.uint64Value ?? 0)])

            case "traffic":
                let h = try hostLocked(data)
                return Self.keptEnvelope(h.aux[.panels])

            case "aux":
                let h = try hostLocked(data)
                guard let askJSON = data?["ask"], let ask = Self.parseAsk(askJSON) else {
                    throw .failed(.invalidArgument, message: "invalid_argument")
                }
                return Self.keptEnvelope(h.aux[ask])

            case "job_result":
                guard let id = data?["id"]?.uint64Value, let result = jobResults[id] else {
                    throw .failed(.invalidArgument, message: "invalid_argument")
                }
                if result["state"]?.stringValue == PresenterJob.State.ended.rawValue {
                    jobResults[id] = nil
                }
                return result

            default:
                throw .failed(.invalidArgument, message: "invalid_argument")
            }
        }
    }

    private func hostLocked(_ data: JSONValue?) throws(RavineError) -> HostData {
        let index = UInt32(data?["host"]?.uint64Value ?? 0)
        guard let host = hosts[index] else { throw .failed(.invalidArgument, message: "unknown host") }
        return host
    }

    private static func keptEnvelope(_ entry: KeptEntry?) -> JSONValue {
        guard let entry else { return .members(["v": .int(10), "is_shown": .bool(false)]) }
        return .members([
            "v": .int(10),
            "is_shown": .bool(entry.isShown),
            "code": entry.code.map { .int(Int64($0.rawCode)) },
            "value": entry.value,
        ])
    }

    private static func filterRecordRows(_ rows: [JSONValue], filter: JSONValue?) -> [JSONValue] {
        let shows = filter?["is"]?.stringValue ?? "all"
        let search = (filter?["search"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let kindsBits = filter?["kinds"]?.uint64Value
        let sinceNs = filter?["since_ns"]?.int64Value
        let untilNs = filter?["until_ns"]?.int64Value
        return rows.filter { row in
            if case .object(let readRow)? = row["row"] {
                if let moment = readRow["moment"], moment != .null, moment.boolValue != false {
                    return false
                }
                if let kindsBits {
                    guard let q = readRow["query"]?.stringValue,
                          let kind = RecordQueryKind(rawValue: q),
                          (kindsBits & kind.bit) != 0
                    else { return false }
                }
                let isReport = readRow["query"]?.stringValue == "report" || readRow["shown"]?.stringValue == "report"
                if shows == "fact", isReport { return false }
                if shows == "report", !isReport { return false }
                if sinceNs != nil || untilNs != nil {
                    guard let timeNs = readRow["time_ns"]?.int64Value else { return false }
                    if let sinceNs, timeNs < sinceNs { return false }
                    if let untilNs, timeNs >= untilNs { return false }
                }
            } else if kindsBits != nil || shows != "all" {
                return false
            }
            if !search.isEmpty {
                let raw = row["raw"]?.stringValue ?? ""
                if !raw.localizedStandardContains(search) { return false }
            }
            return true
        }
    }

    private static func parseAsk(_ json: JSONValue) -> PresenterAsk? {
        guard let kind = json["kind"]?.stringValue else { return nil }
        let d = json["data"]
        switch kind {
        case "checkpoints": return d?["computer"]?.uint64Value.map { .checkpoints(computer: $0) }
        case "hosts": return d?["computer"]?.uint64Value.map { .hosts(computer: $0) }
        case "ssh_info": return d?["computer"]?.uint64Value.map { .sshInfo(computer: $0) }
        case "record_head": return d?["computer"]?.uint64Value.map { .recordHead(computer: $0) }
        case "receipts":
            return d?["computer"]?.uint64Value.map {
                .receipts(computer: $0, sinceNs: d?["since_ns"]?.int64Value, untilNs: d?["until_ns"]?.int64Value)
            }
        case "receipt":
            guard let c = d?["computer"]?.uint64Value, let to = d?["to"]?.uint64Value else { return nil }
            return .receipt(computer: c, from: d?["from"]?.uint64Value, to: to)
        case "diff":
            guard let c = d?["computer"]?.uint64Value, let from = d?["from"]?.uint64Value, let to = d?["to"]?.uint64Value else { return nil }
            return .diff(computer: c, from: from, to: to)
        case "secrets": return .secrets
        case "extensions": return .extensions
        case "extension":
            guard let id = d?["id"]?.stringValue else { return nil }
            return .extension(id: id, computer: d?["computer"]?.uint64Value)
        case "panels": return .panels
        case "panel":
            guard let c = d?["computer"]?.uint64Value, let ext = d?["extension"]?.stringValue, let p = d?["panel"]?.stringValue else { return nil }
            return .panel(computer: c, extension: ext, panel: p)
        default: return nil
        }
    }

    private static func parseObject(_ data: Data) throws(RavineError) -> JSONValue {
        try data.withUnsafeBytes { raw throws(RavineError) in .object(try RavineJSON.object(raw)) }
    }

    private static let closedError = RavineError.failed(.handleClosed, message: "the presenter is closed")
}

// ---------------------------------------------------------------------------------------------
// PresenterHarness — MainActor test fixture pairing TestPresenterBackend + PresenterBridge + WindowState
// ---------------------------------------------------------------------------------------------

/// A backend, the bridge over it, and the state of a window on each host.
@MainActor
final class PresenterHarness {
    let backend: TestPresenterBackend
    let bridge: PresenterBridge
    private(set) var windows: [HostID: WindowState]
    private var hostIndices: [HostID: UInt32]

    var window: WindowState { windows[.local] ?? windows.values.first! }

    init(hosts: [HostID] = [.local], defaults: UserDefaults? = nil) throws {
        var names: [String?] = []
        var indices: [HostID: UInt32] = [:]
        var wins: [HostID: WindowState] = [:]
        for host in hosts where indices[host] == nil {
            let idx = UInt32(names.count)
            indices[host] = idx
            switch host {
            case .local:
                names.append(nil)
                wins[host] = WindowState(host: host, defaults: defaults)
            case .remote(let name):
                names.append(name)
                wins[host] = WindowState(host: host, defaults: defaults, peerTabOrderKey: "ravine.peerTabOrder.\(name)")
            }
        }
        let backend = TestPresenterBackend(hostNames: names)
        let bridge = try PresenterBridge(client: backend, hosts: hosts)
        self.backend = backend
        self.bridge = bridge
        self.windows = wins
        self.hostIndices = indices
    }

    func hostIndex(of host: HostID) -> UInt32 { hostIndices[host] ?? 0 }

    func window(for host: HostID) -> WindowState {
        if let existing = windows[host] { return existing }
        let created = WindowState(host: host)
        windows[host] = created
        return created
    }

    /// Stages a projection on `host` and synchronously pulls it into `bridge` and `window(for: host)`.
    func stageProjection(
        _ projection: JSONValue,
        on host: HostID = .local,
        phase: PresenterHost.Phase = .live,
        recorderState: RecorderState? = .running,
        recorderLag: UInt64? = 0,
        sync: Bool = true
    ) {
        backend.stageProjection(
            projection, host: hostIndex(of: host), phase: phase,
            recorderState: recorderState, recorderLag: recorderLag, notify: false)
        if sync { self.sync() }
    }

    /// Synchronously applies any dirty backend topics into `bridge` and reconciles the shown host's `WindowState`.
    func sync() {
        bridge.sync()
        if let shown = bridge.shownHost {
            window(for: shown).reconcile(with: bridge.projection)
        }
    }

    func close() async {
        try? await bridge.close()
    }
}
