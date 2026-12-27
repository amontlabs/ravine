internal import CRavineClient
import Foundation
import RavineClient

/// The client that calls the engine through `libravine_client`.
///
/// Every buffer the library hands out is copied and freed once, before the call's status is
/// read, so a failed call frees its buffers as a successful one does. Calls run on the caller's
/// thread: the library fits in the 512 KiB stack of a secondary thread, so any thread will do.
public final class LiveRavineClient: RavineClientProtocol {
    public let handle: RavineClientHandle

    public init(handle: RavineClientHandle) {
        self.handle = handle
    }

    /// Starts the library if needed, then connects to the engine at `dataDirectory`.
    public static func open(dataDirectory: String = RavinePaths.defaultDataDirectory()) throws(RavineError) -> LiveRavineClient {
        try RavineLibrary.ensureInitialized()
        return LiveRavineClient(handle: try RavineClientHandle.open(dataDirectory: dataDirectory))
    }

    public func close() {
        handle.close()
    }

    // -----------------------------------------------------------------------------------------
    // The three shapes of a call
    // -----------------------------------------------------------------------------------------
    //
    // Each first checks the handle is open, so every call after `close()` is `handleClosed`
    // whatever its arguments. Then, as one active call of `RavineLibrary`: the call, and the
    // copying and freeing of every buffer it returned.

    /// A read: its JSON, its buffer freed whatever the status.
    private func read(_ call: (UInt64, UnsafeMutablePointer<RavineBuf>) -> RavineStatus) throws(RavineError) -> Data {
        try read(raw: handle.openRaw(), call)
    }

    private func read(raw: UInt64, _ call: (UInt64, UnsafeMutablePointer<RavineBuf>) -> RavineStatus) throws(RavineError) -> Data {
        try RavineLibrary.withActiveCall { () throws(RavineError) -> Data in
            var out = emptyBuf
            let status = call(raw, &out)
            RavineLibrary.afterCall()
            let data = consumeBuffer(&out)
            try checkStatus(status)
            return data
        }
    }

    /// A mutating call: its fields, `details_json` freed whatever the status.
    private func mutate(_ call: (UInt64, UnsafeMutablePointer<RavineAccepted>) -> RavineStatus) throws(RavineError) -> RavineAcceptedResult {
        let raw = try handle.openRaw()
        return try mutate(raw: raw, call)
    }

    private func mutate(raw: UInt64, _ call: (UInt64, UnsafeMutablePointer<RavineAccepted>) -> RavineStatus) throws(RavineError) -> RavineAcceptedResult {
        let (out, details) = try RavineLibrary.withActiveCall { () throws(RavineError) -> (RavineAccepted, Data) in
            var out = RavineAccepted()
            let status = call(raw, &out)
            RavineLibrary.afterCall()
            let details = consumeBuffer(&out.details_json)
            try checkStatus(status)
            return (out, details)
        }
        func id(_ raw: UInt64) -> UInt64? { raw == 0 ? nil : raw }
        let secretDetails: SecretAcceptedDetails? = details.isEmpty
            ? nil : try RavineJSON.decode(SecretAcceptedDetails.self, from: details)
        return RavineAcceptedResult(
            op: id(out.op), computer: id(out.computer), secret: id(out.secret),
            checkpoint: id(out.checkpoint), link: id(out.link), port: id(out.port),
            hostPort: out.host_port == 0 ? nil : out.host_port, secretDetails: secretDetails)
    }

    /// A mutating call that answers nothing but its status: what it did is in the state, which
    /// the caller follows.
    private func status(_ call: (UInt64) -> RavineStatus) throws(RavineError) -> RavineAcceptedResult {
        let raw = try handle.openRaw()
        try RavineLibrary.withActiveCall { () throws(RavineError) in
            let status = call(raw)
            RavineLibrary.afterCall()
            try checkStatus(status)
        }
        return RavineAcceptedResult()
    }

    private func mutate(
        _ str: String, _ call: (UInt64, RavineStr, UnsafeMutablePointer<RavineAccepted>) -> RavineStatus
    ) throws(RavineError) -> RavineAcceptedResult {
        try mutate { h, out in withRavineStr(str) { call(h, $0, out) } }
    }

    private func mutate(
        _ strs: [String], _ call: (UInt64, UnsafeBufferPointer<RavineStr>, UnsafeMutablePointer<RavineAccepted>) -> RavineStatus
    ) throws(RavineError) -> RavineAcceptedResult {
        try mutate { h, out in withRavineStrs(strs) { call(h, $0, out) } }
    }

    private func optI64(_ v: Int64?) -> RavineOptI64 { RavineOptI64(present: v != nil, value: v ?? 0) }
    private func readDecoded<T: Decodable>(_ type: T.Type, _ call: (UInt64, UnsafeMutablePointer<RavineBuf>) -> RavineStatus) throws(RavineError) -> T {
        try RavineJSON.decode(type, from: read(call))
    }
    private func readRows<Row: Decodable>(_ type: Row.Type, _ call: (UInt64, UnsafeMutablePointer<RavineBuf>) -> RavineStatus) throws(RavineError) -> [Row] {
        try RavineJSON.rows(type, from: read(call))
    }
    private func readText<T: Decodable>(_ type: T.Type, _ call: (UInt64, UnsafeMutablePointer<RavineBuf>) -> RavineStatus) throws(RavineError) -> T {
        try RavineJSON.decodeText(type, from: read(call))
    }

    private func recordQueryParams(_ q: RecordQuery) -> (
        computer: UInt64, since: RavineOptI64, until: RavineOptI64,
        kinds: RavineOptU64, filter: Int32, limit: RavineOptU32, afterSeq: RavineOptU64
    ) {
        (q.computer ?? 0, optI64(q.sinceNs), optI64(q.untilNs),
         RavineOptU64(present: q.kindBits != nil, value: q.kindBits ?? 0), q.filter.rawCode,
         RavineOptU32(present: q.limit != nil, value: q.limit ?? 0),
         RavineOptU64(present: q.afterSeq != nil, value: q.afterSeq ?? 0))
    }

    // -----------------------------------------------------------------------------------------
    // engine
    // -----------------------------------------------------------------------------------------

    public func engineStatus() throws(RavineError) -> EngineStatus {
        try readDecoded(EngineStatus.self) { ravine_engine_status($0, $1) }
    }

    public func engineStop(force: Bool = false, appManagedOnly: Bool = false) throws(RavineError) {
        _ = try status { ravine_engine_stop($0, force, appManagedOnly) }
    }

    /// The whole state. Handed out whole, it clears a `resync` this client owed before it
    /// began; one the library handed out and this client could not read leaves one owed, since
    /// the library counts it as handed out.
    public func snapshot() throws(RavineError) -> RavineProjection {
        let generation = handle.resyncGeneration()
        let data = try read { ravine_engine_snapshot($0, $1) }
        return try finishSnapshot(data, generationBefore: generation)
    }

    package func finishSnapshot(_ data: Data, generationBefore: UInt64) throws(RavineError) -> RavineProjection {
        let projection: RavineProjection
        do {
            projection = try RavineJSON.decode(RavineProjection.self, from: data)
        } catch {
            handle.markOwesResync()
            throw error
        }
        handle.clearResyncIfUnchanged(since: generationBefore)
        return projection
    }

    public func follow(timeoutMs: Int32) throws(RavineError) -> FollowResult {
        let raw = try handle.openRaw()
        // The library asserts it: anything below -1 would stop the process.
        guard timeoutMs >= -1 else { throw .failed(.invalidArgument, message: "timeoutMs must be >= -1") }
        // A batch the library applied and this client could not hand out whole: the caller
        // reads the whole state again before anything else.
        let pending = handle.pendingResync
        if pending.owed {
            return .resync(at: pending.at)
        }
        let (out, events) = try RavineLibrary.withActiveCall { () throws(RavineError) -> (RavineFollow, Data) in
            var out = RavineFollow()
            let status = ravine_engine_follow(raw, timeoutMs, &out)
            RavineLibrary.afterCall()
            let events = consumeBuffer(&out.events_json)
            try checkStatus(status)
            return (out, events)
        }
        return try interpretFollow(
            kind: out.kind, history: HistoryId(hi: out.history_hi, lo: out.history_lo), seq: out.seq,
            announced: out.events, eventsJSON: events)
    }

    /// What one follow of the library says. When the library handed out events this client
    /// cannot read whole, or a kind it does not know, the library has already moved its state
    /// past them: the next `follow` says `resync`, until a `snapshot` succeeds.
    package func interpretFollow(kind: Int32, history: HistoryId, seq: UInt64, announced: UInt32, eventsJSON: Data) throws(RavineError) -> FollowResult {
        let at = FollowPosition(history: history, seq: seq)
        handle.noteFollow(at)
        switch kind {
        case Int32(RAVINE_FOLLOW_NONE.rawValue):
            return .none(at: at)
        case Int32(RAVINE_FOLLOW_RESYNC.rawValue):
            return .resync(at: at)
        case Int32(RAVINE_FOLLOW_EVENTS.rawValue):
            do throws(RavineError) {
                let events = try FollowResult.decodeEvents(eventsJSON)
                guard events.count == Int(announced) else {
                    throw .decodingFailed("RavineFollow: \(events.count) events where \(announced) were announced")
                }
                // The library hands out events only when some were applied.
                guard let batch = EventBatch(events) else {
                    throw .decodingFailed("RavineFollow: events announced with none handed out")
                }
                return .events(at: at, batch)
            } catch {
                handle.markOwesResync()
                throw error
            }
        default:
            handle.markOwesResync()
            throw .decodingFailed("RavineFollow: kind \(kind)")
        }
    }

    // computers
    public func computersSetup(name: String, networkMode: NetworkMode) throws(RavineError) -> RavineAcceptedResult {
        try mutate(name) { ravine_computers_setup($0, $1, networkMode.rawCode, $2) }
    }
    public func computersSetup(name: String, networkMode: NetworkMode, copyIn: ImportSpec) throws(RavineError) -> RavineAcceptedResult {
        try mutate(name) { h, n, out in withImportSpec(copyIn) { ravine_computers_setup_with_copy_in(h, n, networkMode.rawCode, $0, out) } }
    }
    public func computersImport(computer: UInt64, spec: ImportSpec) throws(RavineError) -> RavineAcceptedResult {
        try mutate { h, out in withImportSpec(spec) { ravine_computers_import(h, computer, $0, out) } }
    }
    public func computersList() throws(RavineError) -> [ComputerSummary] { try readRows(ComputerSummary.self) { ravine_computers_list($0, $1) } }
    public func computersGet(computer: UInt64) throws(RavineError) -> ComputerSummary { try readDecoded(ComputerSummary.self) { ravine_computers_get($0, computer, $1) } }
    public func computersStart(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_computers_start($0, computer, $1) } }
    public func computersStop(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_computers_stop($0, computer, $1) } }
    public func computersPause(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_computers_pause($0, computer, $1) } }
    public func computersResume(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_computers_resume($0, computer, $1) } }
    public func computersDrop(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_computers_drop($0, computer, $1) } }
    public func computersSshInfo(computer: UInt64) throws(RavineError) -> SshInfo { try readDecoded(SshInfo.self) { ravine_computers_ssh_info($0, computer, $1) } }

    // network
    public func networkSetMode(computer: UInt64, mode: NetworkMode) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_network_set_mode($0, computer, mode.rawCode, $1) } }
    public func networkAllowHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { try mutate(host) { ravine_network_allow_host($0, computer, $1, $2) } }
    public func networkRevokeHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { try mutate(host) { ravine_network_revoke_host($0, computer, $1, $2) } }
    public func networkReadHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { try mutate(host) { ravine_network_read_host($0, computer, $1, $2) } }
    public func networkUnreadHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { try mutate(host) { ravine_network_unread_host($0, computer, $1, $2) } }
    public func networkListHosts(computer: UInt64) throws(RavineError) -> HostLists { try readDecoded(HostLists.self) { ravine_network_list_hosts($0, computer, $1) } }

    public func networkAddRule(computer: UInt64, rule: Rule) throws(RavineError) -> RavineAcceptedResult {
        // Each kind of rule has a call of its own, without the other kinds' fields: a rule that
        // names one is refused, never sent with it lost.
        if rule.isServiceRule {
            guard rule.host.isEmpty, !rule.isToolRule else { throw .failed(.invalidArgument, message: "a service rule names no host or tool") }
            return try networkAddServiceRule(computer: computer, rule: rule)
        }
        guard rule.field == nil else { throw .failed(.invalidArgument, message: "only a service rule names a field") }
        if rule.isToolRule {
            guard rule.method.isEmpty, rule.path.isEmpty else { throw .failed(.invalidArgument, message: "a tool rule names no method or path") }
            return try networkAddToolRule(computer: computer, id: rule.id, action: rule.action, host: rule.host, tool: rule.tool, reason: rule.reason)
        }
        return try mutate([rule.id, rule.host, rule.method, rule.path, rule.reason]) { h, s, out in
            ravine_network_add_rule(h, computer, s[0], rule.action.rawCode, s[1], s[2], s[3], s[4], out)
        }
    }

    private func networkAddServiceRule(computer: UInt64, rule: Rule) throws(RavineError) -> RavineAcceptedResult {
        try mutate([rule.id, rule.method, rule.path, rule.reason, rule.field?.key ?? ""] + (rule.field?.values ?? [])) { h, s, out in
            let rest = s.count > 5 ? UnsafeBufferPointer(rebasing: s[5...]) : UnsafeBufferPointer<RavineStr>(start: nil, count: 0)
            return ravine_network_add_service_rule(
                h, computer, s[0], rule.action.rawCode, rule.service, s[1], s[2], s[4],
                rule.field?.op.rawCode ?? 0, rest.baseAddress, rest.count, s[3], out)
        }
    }

    public func networkGrantService(computer: UInt64, port: UInt16, name: String) throws(RavineError) -> RavineAcceptedResult { try mutate(name) { ravine_network_grant_service($0, computer, port, $1, $2) } }
    public func networkRevokeService(computer: UInt64, port: UInt16) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_network_revoke_service($0, computer, port, $1) } }
    public func networkAddToolRule(computer: UInt64, id: String, action: RuleAction, host: String, tool: ToolMatch, reason: String) throws(RavineError) -> RavineAcceptedResult {
        try mutate([id, host, tool.kind, reason]) { h, s, out in ravine_network_add_tool_rule(h, computer, s[0], action.rawCode, s[1], tool.rawCode, s[2], s[3], out) }
    }
    public func networkRemoveRule(computer: UInt64, id: String) throws(RavineError) -> RavineAcceptedResult { try mutate(id) { ravine_network_remove_rule($0, computer, $1, $2) } }
    public func networkAskUnlisted(computer: UInt64, on: Bool) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_network_ask_unlisted($0, computer, on, $1) } }
    public func networkAnswerAsk(computer: UInt64, fingerprint: String, line: UInt32, action: AskAction, revision: UInt64) throws(RavineError) -> RavineAcceptedResult {
        try mutate(fingerprint) { ravine_network_answer_ask($0, computer, $1, line, action.rawCode, revision, $2) }
    }
    public func networkDismissAsk(computer: UInt64, fingerprint: String, line: UInt32) throws(RavineError) -> RavineAcceptedResult {
        try mutate(fingerprint) { ravine_network_dismiss_ask($0, computer, $1, line, $2) }
    }

    // secrets
    public func secretsAdd(name: String, allowedHosts: [String], value: SecretBytes) throws(RavineError) -> RavineAcceptedResult {
        // The bytes are wiped on every way out: here when the handle is closed, else inside
        // `consumeAndWipe`, under its lock, whatever the call does.
        let raw: UInt64
        do { raw = try handle.openRaw() } catch { value.wipe(); throw error }
        return try value.consumeAndWipe { (bytes) throws(RavineError) -> RavineAcceptedResult in
            try mutate(raw: raw) { h, out in
                withRavineStr(name) { nameStr in
                    withRavineStrs(allowedHosts) { hosts in
                        ravine_secrets_add(
                            h, nameStr, hosts.baseAddress, hosts.count,
                            bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count, out)
                    }
                }
            }
        }
    }
    public func secretsList() throws(RavineError) -> [SecretSummary] { try readRows(SecretSummary.self) { ravine_secrets_list($0, $1) } }
    public func secretsAttach(secret: UInt64, computer: UInt64, envVar: String) throws(RavineError) -> RavineAcceptedResult { try mutate(envVar) { ravine_secrets_attach($0, secret, computer, $1, $2) } }
    public func secretsDetach(secret: UInt64, computer: UInt64) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_secrets_detach($0, secret, computer, $1) } }
    public func secretsDelete(secret: UInt64) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_secrets_delete($0, secret, $1) } }

    // checkpoints
    public func checkpointsCreate(computer: UInt64, label: String?) throws(RavineError) -> RavineAcceptedResult {
        try mutate { h, out in withOptionalRavineStr(label) { ravine_checkpoints_create(h, computer, $0, out) } }
    }
    public func checkpointsList(computer: UInt64) throws(RavineError) -> [CheckpointRow] { try readRows(CheckpointRow.self) { ravine_checkpoints_list($0, computer, $1) } }
    public func checkpointsRestore(computer: UInt64, checkpoint: UInt64) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_checkpoints_restore($0, computer, checkpoint, $1) } }
    public func checkpointsFork(computer: UInt64, checkpoint: UInt64, name: String) throws(RavineError) -> RavineAcceptedResult { try mutate(name) { ravine_checkpoints_fork($0, computer, checkpoint, $1, $2) } }
    public func checkpointsDiff(computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> CheckpointDiff { try readDecoded(CheckpointDiff.self) { ravine_checkpoints_diff($0, computer, from, to, $1) } }

    // links & ports
    public func linksListPending() throws(RavineError) -> [LinkRow] { try readRows(LinkRow.self) { ravine_links_list_pending($0, $1) } }
    public func linksApprove(link: UInt64) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_links_approve($0, link, $1) } }
    public func linksDeny(link: UInt64) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_links_deny($0, link, $1) } }
    public func portsList(computer: UInt64?) throws(RavineError) -> PortList { try readDecoded(PortList.self) { ravine_ports_list($0, computer ?? 0, $1) } }
    public func portsOpen(computer: UInt64, guestPort: UInt16, kind: PortKind) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_ports_open($0, computer, guestPort, kind.rawCode, $1) } }
    public func portsClose(port: UInt64) throws(RavineError) -> RavineAcceptedResult { try mutate { ravine_ports_close($0, port, $1) } }
    public func portsPreviewKey(port: UInt64) throws(RavineError) -> PreviewKey { try readDecoded(PreviewKey.self) { ravine_ports_preview_key($0, port, $1) } }
    public func portsGrant(computer: UInt64, first: UInt16, last: UInt16) throws(RavineError) -> RavineAcceptedResult { try status { ravine_ports_grant($0, computer, first, last) } }
    public func portsRevoke(computer: UInt64, first: UInt16, last: UInt16) throws(RavineError) -> RavineAcceptedResult { try status { ravine_ports_revoke($0, computer, first, last) } }

    // record
    public func recordEntries(_ query: RecordQuery) throws(RavineError) -> [RecordEntry] {
        let p = recordQueryParams(query)
        return RecordLine.decodeEntries(try read { ravine_record_query($0, p.computer, p.since, p.until, p.kinds, p.filter, p.limit, p.afterSeq, $1) }, after: query.afterSeq)
    }

    public func recordEntries(_ query: RecordQuery, onPage: ([RecordEntry]) -> Void) throws(RavineError) {
        let raw = try handle.openRaw()
        let p = recordQueryParams(query)
        let result = withoutActuallyEscaping(onPage) { onPage -> Result<Void, RavineError> in
            let sink = RecordPageSink(after: query.afterSeq, onPage: onPage)
            let context = Unmanaged.passUnretained(sink).toOpaque()
            return Result { () throws(RavineError) in
                try RavineLibrary.withActiveCall { () throws(RavineError) in
                    let status = withExtendedLifetime(sink) {
                        ravine_record_query_pages(
                            raw, p.computer, p.since, p.until, p.kinds, p.filter, p.limit, p.afterSeq,
                            { lines, len, ctx in
                                guard let ctx else { return }
                                Unmanaged<RecordPageSink>.fromOpaque(ctx).takeUnretainedValue().take(lines, len)
                            }, context)
                    }
                    RavineLibrary.afterCall()
                    try checkStatus(status)
                }
            }
        }
        try result.get()
    }

    public func recordBrowse(_ query: RecordBrowseQuery) throws(RavineError) -> RecordBrowsePage {
        let computer = query.computer ?? 0
        let since = optI64(query.sinceNs)
        let until = optI64(query.untilNs)
        let kinds = RavineOptU64(present: query.kindBits != nil, value: query.kindBits ?? 0)
        let filter = query.filter.rawCode
        let limit = RavineOptU32(present: query.limit != nil, value: query.limit ?? 0)
        let afterSeq = RavineOptU64(present: query.afterSeq != nil, value: query.afterSeq ?? 0)
        let beforeSeq = RavineOptU64(present: query.beforeSeq != nil, value: query.beforeSeq ?? 0)
        var nextBefore = RavineOptU64(present: false, value: 0)
        var totalLines: UInt64 = 0
        var reportCount: UInt64 = 0
        let data = try read { rawHandle, outBuf in
            withRavineStr(query.search ?? "") { searchStr in
                ravine_record_browse(
                    rawHandle, computer, since, until, kinds, filter, limit, afterSeq, beforeSeq,
                    searchStr, outBuf, &nextBefore, &totalLines, &reportCount)
            }
        }
        let entries = RecordLine.decodeEntries(data, after: query.afterSeq)
        return RecordBrowsePage(
            entries: entries,
            nextBeforeSeq: nextBefore.present ? nextBefore.value : nil,
            totalLines: totalLines,
            reportCount: reportCount)
    }

    public func recordHead(computer: UInt64?) throws(RavineError) -> RecordHead { try readDecoded(RecordHead.self) { ravine_record_head($0, computer ?? 0, $1) } }
    public func recordVerify(computer: UInt64?) throws(RavineError) -> RecordVerify { try readDecoded(RecordVerify.self) { ravine_record_verify($0, computer ?? 0, $1) } }
    public func recordOpinions(computer: UInt64, limit: UInt32?, afterLine: UInt64?) throws(RavineError) -> OpinionPage {
        OpinionPage(try read {
            ravine_record_opinions($0, computer, RavineOptU32(present: limit != nil, value: limit ?? 0), RavineOptU64(present: afterLine != nil, value: afterLine ?? 0), $1)
        })
    }

    // receipts
    public func receiptsList(computer: UInt64, sinceNs: Int64?, untilNs: Int64?) throws(RavineError) -> [ReceiptSummary] {
        try readRows(ReceiptSummary.self) { ravine_receipts_list($0, computer, optI64(sinceNs), optI64(untilNs), $1) }
    }
    public func receiptsGet(receipt: UInt64) throws(RavineError) -> ReceiptDetail { try readDecoded(ReceiptDetail.self) { ravine_receipts_get($0, receipt, $1) } }
    public func receiptsGetBetween(computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> ReceiptDetail { try readDecoded(ReceiptDetail.self) { ravine_receipts_get_between($0, computer, from, to, $1) } }
    public func receiptsExport(receipt: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?) throws(RavineError) -> ExportOutput {
        try export(destPath) { ravine_receipts_export($0, receipt, format.rawCode, includeRecord, includeDiffs, $1, $2) }
    }
    public func receiptsExportBetween(computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?) throws(RavineError) -> ExportOutput {
        try export(destPath) { ravine_receipts_export_between($0, computer, from, to, format.rawCode, includeRecord, includeDiffs, $1, $2) }
    }

    // extensions & panels
    public func extensionsList() throws(RavineError) -> ExtensionList { try readText(ExtensionList.self) { ravine_extensions_list($0, $1) } }
    public func extensionsInspect(id: String, computer: UInt64?) throws(RavineError) -> ExtensionInspect {
        try ExtensionInspect.decode(read { h, out in withRavineStr(id) { ravine_extensions_inspect(h, $0, computer ?? 0, out) } })
    }
    public func extensionsImport(manifest: Data) throws(RavineError) -> ExtensionImportResult {
        let data: Data
        do {
            data = try read { h, out in
                manifest.withUnsafeBytes { raw in
                    // Never NULL, even for no bytes, which the engine refuses as text that is not JSON.
                    withUnsafePointer(to: CChar(0)) { none in
                        ravine_extensions_import(h, RavineStr(ptr: raw.baseAddress?.assumingMemoryBound(to: CChar.self) ?? none, len: raw.count), out)
                    }
                }
            }
        } catch {
            if let refusal = ExtensionImportRefusal.of(error) { return .refused(refusal) }
            throw error
        }
        let imported = try RavineJSON.decode(ExtensionImported.self, from: data)
        return .imported(id: imported.id, digest: imported.digest)
    }
    public func extensionsInstall(computer: UInt64, id: String, shownDigest: String) throws(RavineError) -> RavineAcceptedResult { try mutate([id, shownDigest]) { ravine_extensions_install($0, computer, $1[0], $1[1], $2) } }
    public func extensionsEnable(computer: UInt64, id: String, shownDigest: String) throws(RavineError) -> RavineAcceptedResult { try mutate([id, shownDigest]) { ravine_extensions_enable($0, computer, $1[0], $1[1], $2) } }
    public func extensionsDisable(computer: UInt64, id: String) throws(RavineError) -> RavineAcceptedResult { try mutate(id) { ravine_extensions_disable($0, computer, $1, $2) } }
    public func extensionsRemove(id: String) throws(RavineError) -> RavineAcceptedResult { try mutate(id) { ravine_extensions_remove($0, $1, $2) } }
    public func panelsList(where screen: PanelWhere?) throws(RavineError) -> PanelList { try readText(PanelList.self) { ravine_panels_list($0, screen?.rawCode ?? 0, $1) } }
    public func panelsShow(computer: UInt64, extension: String, panel: String) throws(RavineError) -> PanelView {
        try readText(PanelView.self) { h, out in withRavineStrs([`extension`, panel]) { ravine_panels_show(h, computer, $0[0], $0[1], out) } }
    }

    /// An export, to `destPath` or, when it is nil, back as text. The library reads a path of no
    /// bytes as no destination, so an empty `destPath` is refused here rather than sent: an
    /// export asked for a file never comes back as text. A closed handle is reported first.
    private func export(
        _ destPath: String?, _ call: (UInt64, RavineStr, UnsafeMutablePointer<RavineBuf>) -> RavineStatus
    ) throws(RavineError) -> ExportOutput {
        let raw = try handle.openRaw()
        guard let destPath else {
            let data = try read(raw: raw) { h, out in call(h, RavineStr(ptr: nil, len: 0), out) }
            return try ExportOutput.decode(data, wroteToPath: false)
        }
        guard !destPath.isEmpty else { throw .failed(.invalidArgument, message: "destPath is empty") }
        let data = try read(raw: raw) { h, out in withRavineStr(destPath) { call(h, $0, out) } }
        return try ExportOutput.decode(data, wroteToPath: true)
    }
}

/// Where `ravine_record_query_pages` hands each page: decoded there, from a copy of its bytes, and
/// handed on. The page is the library's only for the call; nothing decoded keeps it.
private final class RecordPageSink {
    private var decoder: RecordEntryDecoder
    private let onPage: ([RecordEntry]) -> Void

    init(after: UInt64?, onPage: @escaping ([RecordEntry]) -> Void) {
        decoder = RecordEntryDecoder(after: after)
        self.onPage = onPage
    }

    func take(_ lines: UnsafePointer<CChar>?, _ len: Int) {
        guard let lines, len > 0 else { return }
        autoreleasepool {
            let page = Data(bytes: lines, count: len)
            onPage(decoder.decode(page))
        }
    }
}
