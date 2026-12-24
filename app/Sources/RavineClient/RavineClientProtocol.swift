import Foundation

/// Every call the app makes to the engine. `LiveRavineClient` makes them through
/// `libravine_client`; tests of the app's store and views pass a client of their own.
///
/// Every call blocks until the engine answers, and `follow` until events come or the time runs
/// out: call them off the main thread. A client holds no state of its own and keeps nothing
/// between calls: what it returns is what the engine said.
public protocol RavineClientProtocol: Sendable {
    // engine
    func engineStatus() throws(RavineError) -> EngineStatus
    /// The whole state, at the history and event number `follow` then goes on from.
    func snapshot() throws(RavineError) -> RavineProjection
    /// Waits up to `timeoutMs` (-1: no limit) for the engine's next events.
    func follow(timeoutMs: Int32) throws(RavineError) -> FollowResult
    /// Asks the engine process to stop cleanly. When `force` is false, refuses while any computer
    /// is not stopped or an operation is under way. When `appManagedOnly` is true, refuses unless
    /// the engine was started with `--managed-by-app`.
    func engineStop(force: Bool, appManagedOnly: Bool) throws(RavineError)

    // computers
    func computersSetup(name: String, networkMode: NetworkMode) throws(RavineError) -> RavineAcceptedResult
    /// Sets a computer up, then starts it and copies `copyIn` from your Mac into it once it runs:
    /// three operations, each the follow-up of the one before (kinds `setup`, `start`,
    /// `import_files`). The copy's end is told by one `files_imported` event.
    func computersSetup(name: String, networkMode: NetworkMode, copyIn: ImportSpec) throws(RavineError) -> RavineAcceptedResult
    /// Copies a file or a folder of your Mac into a running computer, once: an operation of kind
    /// `import_files` that holds the computer until it ends, told by one `files_imported` event.
    func computersImport(computer: UInt64, spec: ImportSpec) throws(RavineError) -> RavineAcceptedResult
    func computersList() throws(RavineError) -> [ComputerSummary]
    func computersGet(computer: UInt64) throws(RavineError) -> ComputerSummary
    func computersStart(computer: UInt64) throws(RavineError) -> RavineAcceptedResult
    func computersStop(computer: UInt64) throws(RavineError) -> RavineAcceptedResult
    func computersPause(computer: UInt64) throws(RavineError) -> RavineAcceptedResult
    func computersResume(computer: UInt64) throws(RavineError) -> RavineAcceptedResult
    func computersDrop(computer: UInt64) throws(RavineError) -> RavineAcceptedResult
    func computersSshInfo(computer: UInt64) throws(RavineError) -> SshInfo

    // network
    func networkSetMode(computer: UInt64, mode: NetworkMode) throws(RavineError) -> RavineAcceptedResult
    func networkAllowHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult
    func networkRevokeHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult
    func networkReadHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult
    func networkUnreadHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult
    func networkListHosts(computer: UInt64) throws(RavineError) -> HostLists
    /// A rule on requests, or, when `rule.tool` matches tools, a tool rule as
    /// `networkAddToolRule` adds it, or, when `rule.service` is a port, a rule of that service.
    func networkAddRule(computer: UInt64, rule: Rule) throws(RavineError) -> RavineAcceptedResult
    /// A tool rule: it matches the tools a limited computer's model call to `host` turns on that
    /// the provider runs, and no request. `tool` is not `none`. `reason` may be empty.
    func networkAddToolRule(
        computer: UInt64, id: String, action: RuleAction, host: String, tool: ToolMatch, reason: String
    ) throws(RavineError) -> RavineAcceptedResult
    /// Grants `computer` a channel to `127.0.0.1:port` of this Mac under the label `name`, in every
    /// network mode. It is in the computer's row once its boundary applied it.
    func networkGrantService(computer: UInt64, port: UInt16, name: String) throws(RavineError) -> RavineAcceptedResult
    /// Takes that channel back: gone from the row at once, in force once the boundary confirms
    /// after it cut every connection under the grant.
    func networkRevokeService(computer: UInt64, port: UInt16) throws(RavineError) -> RavineAcceptedResult
    func networkRemoveRule(computer: UInt64, id: String) throws(RavineError) -> RavineAcceptedResult
    func networkAskUnlisted(computer: UInt64, on: Bool) throws(RavineError) -> RavineAcceptedResult
    /// Your answer to line `line` of the ask line for `fingerprint`, on the ask as it was at
    /// `revision`: refused with `expired` when the ask changed since.
    func networkAnswerAsk(computer: UInt64, fingerprint: String, line: UInt32, action: AskAction, revision: UInt64) throws(RavineError) -> RavineAcceptedResult
    /// Sets aside a line whose request ended unanswered, or whose answer was never confirmed spent.
    func networkDismissAsk(computer: UInt64, fingerprint: String, line: UInt32) throws(RavineError) -> RavineAcceptedResult

    // secrets
    /// `value` is wiped before this returns, whatever the outcome.
    func secretsAdd(name: String, allowedHosts: [String], value: SecretBytes) throws(RavineError) -> RavineAcceptedResult
    func secretsList() throws(RavineError) -> [SecretSummary]
    func secretsAttach(secret: UInt64, computer: UInt64, envVar: String) throws(RavineError) -> RavineAcceptedResult
    func secretsDetach(secret: UInt64, computer: UInt64) throws(RavineError) -> RavineAcceptedResult
    func secretsDelete(secret: UInt64) throws(RavineError) -> RavineAcceptedResult

    // checkpoints
    /// A nil `label` is no label; an empty one is passed on as it is.
    func checkpointsCreate(computer: UInt64, label: String?) throws(RavineError) -> RavineAcceptedResult
    func checkpointsList(computer: UInt64) throws(RavineError) -> [CheckpointRow]
    func checkpointsRestore(computer: UInt64, checkpoint: UInt64) throws(RavineError) -> RavineAcceptedResult
    func checkpointsFork(computer: UInt64, checkpoint: UInt64, name: String) throws(RavineError) -> RavineAcceptedResult
    func checkpointsDiff(computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> CheckpointDiff

    // links
    func linksListPending() throws(RavineError) -> [LinkRow]
    func linksApprove(link: UInt64) throws(RavineError) -> RavineAcceptedResult
    func linksDeny(link: UInt64) throws(RavineError) -> RavineAcceptedResult

    // ports
    /// nil lists the ports, listeners and pre-grants of every computer.
    func portsList(computer: UInt64?) throws(RavineError) -> PortList
    /// A forward of `guestPort`, or with kind `preview` and guest port 0 the computer's preview proxy.
    func portsOpen(computer: UInt64, guestPort: UInt16, kind: PortKind) throws(RavineError) -> RavineAcceptedResult
    func portsClose(port: UInt64) throws(RavineError) -> RavineAcceptedResult
    /// What the open preview `port` asks for before it serves anyone. An engine of before keys
    /// refuses it with `invalidInput`.
    func portsPreviewKey(port: UInt64) throws(RavineError) -> PreviewKey
    /// Pre-grants ports `first` through `last` of `computer`: a listener on one of them opens with no click.
    func portsGrant(computer: UInt64, first: UInt16, last: UInt16) throws(RavineError) -> RavineAcceptedResult
    /// Removes the pre-grant of exactly `first` through `last`.
    func portsRevoke(computer: UInt64, first: UInt16, last: UInt16) throws(RavineError) -> RavineAcceptedResult

    // record
    // A nil computer reads the engine's own record, which holds every event.
    /// Every line the query answers, a line this build cannot read kept in its place.
    func recordEntries(_ query: RecordQuery) throws(RavineError) -> [RecordEntry]
    /// The same lines, handed to `onPage` page by page as the engine answers them, so a caller
    /// that keeps only what it needs never holds the whole record. A failure after some pages
    /// is thrown: the pages handed out before it belong to no whole answer.
    func recordEntries(_ query: RecordQuery, onPage: ([RecordEntry]) -> Void) throws(RavineError)
    /// Newest-first disk paging and substring search over a record (with exact on-disk totals).
    func recordBrowse(_ query: RecordBrowseQuery) throws(RavineError) -> RecordBrowsePage
    func recordHead(computer: UInt64?) throws(RavineError) -> RecordHead
    func recordVerify(computer: UInt64?) throws(RavineError) -> RecordVerify
    /// Matcher opinions stored apart from the computer's record (`opinions.jsonl`): the lines after
    /// line `afterLine` of the file, at most `limit` of them.
    func recordOpinions(computer: UInt64, limit: UInt32?, afterLine: UInt64?) throws(RavineError) -> OpinionPage

    // receipts
    func receiptsList(computer: UInt64, sinceNs: Int64?, untilNs: Int64?) throws(RavineError) -> [ReceiptSummary]
    func receiptsGet(receipt: UInt64) throws(RavineError) -> ReceiptDetail
    /// The span from checkpoint `from` to checkpoint `to`, taken of `computer`. `from` is taken
    /// of `computer` before `to`, or of a computer `computer` descends from by forks, at or before
    /// the checkpoint the fork on the way down was made from.
    func receiptsGetBetween(computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> ReceiptDetail
    /// With no `destPath` the export's text comes back; with one, the engine writes it there.
    func receiptsExport(
        receipt: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?
    ) throws(RavineError) -> ExportOutput
    /// The span `receiptsGetBetween` reads, exported as `receiptsExport` does.
    func receiptsExportBetween(
        computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool,
        destPath: String?
    ) throws(RavineError) -> ExportOutput

    // extensions
    /// Every extension the engine holds, shipped and imported, with where each is installed.
    func extensionsList() throws(RavineError) -> ExtensionList
    /// An extension's manifest, grants, digest and files; with `computer`, what installing or
    /// enabling it there would change.
    func extensionsInspect(id: String, computer: UInt64?) throws(RavineError) -> ExtensionInspect
    /// Imports a manifest: it changes no computer. A manifest the engine refuses, or an id
    /// already taken, is an answer (`ExtensionImportResult.refused`). Sent again after the
    /// connection drops, it fails with `outcomeUnknown`.
    func extensionsImport(manifest: Data) throws(RavineError) -> ExtensionImportResult
    /// Installs an extension on a computer, confirming the grants shown under `shownDigest`, 64
    /// hex digits: a manifest changed since is refused with `changedSinceShown`.
    func extensionsInstall(computer: UInt64, id: String, shownDigest: String) throws(RavineError) -> RavineAcceptedResult
    /// Enables an extension installed and disabled on a computer, confirming the grants shown.
    func extensionsEnable(computer: UInt64, id: String, shownDigest: String) throws(RavineError) -> RavineAcceptedResult
    /// Takes an extension's rules out of a computer; its hosts stay.
    func extensionsDisable(computer: UInt64, id: String) throws(RavineError) -> RavineAcceptedResult
    /// Removes an imported extension no computer has enabled.
    func extensionsRemove(id: String) throws(RavineError) -> RavineAcceptedResult

    // panels
    /// Every panel of every extension the engine holds; with `where`, those of that screen only,
    /// refused ones left out.
    func panelsList(where: PanelWhere?) throws(RavineError) -> PanelList
    /// Panel `panel` (its id, or its name in the manifest) of `extension` over the record of
    /// `computer`.
    func panelsShow(computer: UInt64, extension: String, panel: String) throws(RavineError) -> PanelView

    /// Closes the connection. Every later call fails with `handleClosed`.
    func close()
}

/// Where the engine keeps its data, as `ravine-engine` finds it without `--data`.
public enum RavinePaths {
    /// `$RAVINE_DATA` when it is set and not empty. Otherwise `Library/Application Support/Ravine`
    /// under `$HOME`, as `ravine-engine` finds it; an app opened from the Finder may have no
    /// `$HOME`, and then the user's home folder (`NSHomeDirectory()`) stands in for it.
    public static func defaultDataDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let data = environment["RAVINE_DATA"], !data.isEmpty { return data }
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return (home as NSString).appendingPathComponent("Library/Application Support/Ravine")
    }
}

extension RavineClientProtocol {
    /// One page holding every line, for a client that does not read in pages.
    public func recordEntries(_ query: RecordQuery, onPage: ([RecordEntry]) -> Void) throws(RavineError) {
        onPage(try recordEntries(query))
    }

    /// Fallback newest-first browse over `recordEntries` for mock or older clients without native disk browse.
    public func recordBrowse(_ query: RecordBrowseQuery) throws(RavineError) -> RecordBrowsePage {
        let all = try recordEntries(RecordQuery(computer: query.computer))
        let totalLines = UInt64(all.count)
        let reportCount = UInt64(all.reduce(0) { acc, entry in
            if case .line(let line) = entry, line.is == .report, !line.isMomentMark { return acc + 1 }
            return acc
        })
        if query.limit == 0 {
            return RecordBrowsePage(entries: [], nextBeforeSeq: nil, totalLines: totalLines, reportCount: reportCount)
        }
        let filtered = try recordEntries(RecordQuery(
            computer: query.computer, sinceNs: query.sinceNs, untilNs: query.untilNs,
            kinds: query.kinds, filter: query.filter, limit: nil, afterSeq: query.afterSeq
        ))
        let needle = (query.search ?? "").trimmingCharacters(in: .whitespaces)
        var matching: [RecordEntry] = []
        for entry in filtered {
            if let before = query.beforeSeq, let seq = entry.seq, seq >= before { continue }
            if case .line(let line) = entry {
                if let until = query.untilNs, line.timeNs >= until { continue }
                switch query.filter {
                case .all: break
                case .facts: if line.is == .report { continue }
                case .reports: if line.is != .report { continue }
                }
                if let kinds = query.kinds {
                    let qk: RecordQueryKind
                    if line.is == .report {
                        qk = .report
                    } else {
                        switch line.kind {
                        case .modelCall: qk = .modelCall
                        case .toolCall: qk = .toolCall
                        case .fileChange: qk = .fileChange
                        case .hostReached, .firstSeenHost, .lookup, .handshakeFailed, .requestRefused,
                             .foreignCredential, .secretSwapped, .placeholderSeen, .request, .replyRefused,
                             .requestBodyNotRead, .replyCut, .secretRemoved, .reply, .replyRewritten,
                             .websocket, .held, .holdEnded, .yesSpent, .yesNotKept, .hostReconnected,
                             .hostNotReached, .requestCut, .network:
                            qk = .hostReached
                        case .gap, .diskGap, .silence: qk = .gap
                        case .report: qk = .report
                        default: qk = .control
                        }
                    }
                    if !kinds.contains(qk) { continue }
                }
            }
            if !needle.isEmpty {
                let raw: String = switch entry {
                case .line(let line): line.raw
                case .unreadable(let u): u.raw
                }
                if !raw.localizedStandardContains(needle) { continue }
            }
            matching.append(entry)
        }
        if let limit = query.limit.map(Int.init), matching.count > limit {
            let kept = Array(matching.suffix(limit))
            let nextBefore = kept.first?.seq
            return RecordBrowsePage(entries: kept, nextBeforeSeq: nextBefore, totalLines: totalLines, reportCount: reportCount)
        }
        return RecordBrowsePage(entries: matching, nextBeforeSeq: nil, totalLines: totalLines, reportCount: reportCount)
    }

    /// The lines the query answers; fails at the first line this build cannot read.
    public func recordQuery(_ query: RecordQuery) throws(RavineError) -> [RecordLine] {
        var lines: [RecordLine] = []
        for entry in try recordEntries(query) {
            switch entry {
            case .line(let line): lines.append(line)
            case .unreadable(let u): throw .decodingFailed(u.reason)
            }
        }
        return lines
    }
}
