import Foundation
@testable import RavineClient
import RavineTestSupport
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The reproducers of the report `research/2026-12-01-mac-app-wave2-deep-audit/README.md`, kept on
// the branch `audit/mac-app-wave2-deep-audit`: one per confirmed bug, each named by its letter
// there, and the counter-audit of `LinkHost.plain(of:)`.

@MainActor
@Suite(.timeLimit(.minutes(2))) struct Wave2AuditReproducerTests {
    private static let h = PresenterTestWire.historyHex(1)

    /// WAVE2-E. The Network lens shows the hosts a computer may reach "now". When the presenter
    /// resyncs a whole state without replaying individual revoke events, kept host lists refresh
    /// alongside the new state rather than keeping stale allowed hosts.
    @Test func wave2E_aHostListReadBeforeTheStateWasReadAgainIsReadAgain() async throws {
        try await RealEngineSession.run { s in
            let bridge = s.bridge
            #expect(bridge.handle is PresenterHandle)
            let c = try #require(try await s.done(.setUpComputer(name: "web", networkMode: .limited)).computer)
            let host = "api.example.com"
            _ = try await s.done(.allowHost(computer: c, host: host))
            try bridge.show(PresenterView(computer: c, lens: .network, docks: [.hosts(computer: c)], pollsFleet: true))
            try await waitUntil("host list read from engine") {
                bridge.sync()
                return (try? bridge.network(computer: c).value?.allowed) == [host]
            }

            // Stop the engine, move its data aside so the presenter stays disconnected while the
            // same history revokes `host` and advances past it, then bring the engine back.
            let historyBefore = try #require(bridge.projection?.history)
            let seqBefore = try #require(bridge.projection?.seq)
            s.stopEngine()
            try await waitUntil("bridge notices engine disconnected") {
                bridge.sync()
                return !bridge.connectionState.isLive
            }

            try FileManager.default.moveItem(atPath: s.folder.data, toPath: s.folder.staging)
            try await { @MainActor in
                let stagingEngine = try EngineProcess(.mock, dataDirectory: s.folder.staging)
                defer { stagingEngine.terminate() }
                let stagingBridge = try PresenterBridge(hosts: [(.local, .local(dataDirectory: s.folder.staging))])
                var stagingError: (any Error)?
                do {
                    @MainActor func doneStaging(_ action: UserAction) async throws {
                        let asked = try stagingBridge.act(action)
                        guard case .started(let id) = asked else {
                            throw E2EFailure("staging \(action.kind) not started: \(asked)")
                        }
                        try await waitUntil("staging \(action.kind) ended") {
                            stagingBridge.sync()
                            if case .ended? = stagingBridge.actions[id] { return true }
                            return false
                        }
                        guard case .ended(let ended)? = stagingBridge.actions[id], case .done = ended.end else {
                            throw E2EFailure("staging \(action.kind) did not succeed: \(String(describing: stagingBridge.actions[id]))")
                        }
                    }

                    try await waitUntil("staging bridge live") {
                        stagingBridge.sync()
                        return stagingBridge.connectionState == .live && stagingBridge.projection != nil
                    }
                    #expect(stagingBridge.projection?.history == historyBefore)
                    try await doneStaging(.revokeHost(computer: c, host: host))
                    for n in 0..<3 {
                        try await doneStaging(.createCheckpoint(computer: c, name: "burst-\(n)"))
                    }
                } catch {
                    stagingError = error
                }
                try? await stagingBridge.close()
                if let stagingError { throw stagingError }
            }()

            try FileManager.default.moveItem(atPath: s.folder.staging, toPath: s.folder.data)
            try s.startEngine()
            try bridge.reconnect()

            // The presenter reconnects to the same history, resyncs whole state, and refreshes kept host lists.
            try await waitUntil("bridge resyncs state and refreshes allowed hosts") {
                bridge.sync()
                return bridge.connectionState == .live
                    && bridge.projection?.history == historyBefore
                    && (bridge.projection?.seq ?? 0) > seqBefore
                    && bridge.projection?.computer(c)?.hosts == []
                    && (try? bridge.network(computer: c).value?.allowed) == []
            }
            #expect(try #require(bridge.projection?.seq) > seqBefore)
            #expect(bridge.projection?.computer(c)?.hosts == [])
            #expect(
                try bridge.network(computer: c).value?.allowed == [],
                "the presenter holds stale allowed hosts after a resync")
        }
    }

    /// WAVE2-F. The Save panel of a receipt stays open for as long as the owner likes. If the
    /// engine is rebuilt meanwhile, the presenter shows a new history, whose receipt of the same
    /// number is another (`engine/src/loop/recording.zig`: ids "may be the same"). An export
    /// asked with the numbers of a receipt shown in the history before is refused.
    @Test func wave2F_aReceiptShownInAHistoryBeforeIsNotExported() async throws {
        try await RealEngineSession.run { s in
            let bridge = s.bridge
            #expect(bridge.handle is PresenterHandle)
            let c1 = try #require(try await s.done(.setUpComputer(name: "h1-web", networkMode: .limited)).computer)
            let cp1 = try #require(try await s.done(.createCheckpoint(computer: c1, name: "h1-cp")).checkpoint)
            let shownIn = try #require(bridge.projection?.history)

            // Open the Save panel on `SpineView` BEFORE the rebuild while still showing history 1,
            // leaving its completion suspended across the rebuild.
            let window = WindowState(host: .local, defaults: nil)
            window.reconcile(with: bridge.projection)
            let spine = SpineView(bridge, window, ShellState(), c1)
            var pendingSave: ((URL?) -> Void)?
            var chosen: [String] = []
            spine.chooseFile = { name, _, _, then in
                chosen.append(name)
                pendingSave = then
            }
            var copied: [String] = []
            spine.copyText = { copied.append($0) }

            spine.saveExport(.markdown, ReceiptSpan(endingAt: cp1), shownIn)
            let suspendedSave = try #require(pendingSave, "Save panel did not open while in shownIn")
            #expect(chosen == ["receipt-\(cp1).md"])

            // Rebuild the engine into a fresh history reusing computer id 1 and checkpoint id 1
            // while the Save panel from history 1 is still open.
            s.stopEngine()
            try await waitUntil("bridge loses first history") {
                bridge.sync()
                return !bridge.connectionState.isLive
            }
            try s.folder.wipeData()
            try s.startEngine()
            try bridge.reconnect()
            try await waitUntil("bridge converges to rebuilt history") {
                bridge.sync()
                return bridge.connectionState == .live
                    && bridge.projection != nil
                    && bridge.projection?.history != shownIn
            }
            let now = try #require(bridge.projection?.history)
            #expect(now != shownIn)
            let c2 = try #require(try await s.done(.setUpComputer(name: "h2-web", networkMode: .limited)).computer)
            let cp2 = try #require(try await s.done(.createCheckpoint(computer: c2, name: "h2-cp")).checkpoint)
            #expect(c2 == c1 && cp2 == cp1)
            window.reconcile(with: bridge.projection)

            // Completing the open H1 Save panel after the rebuild must dismiss without writing or starting a job.
            let staleDest = s.folder.exports + "/stale-h1.md"
            suspendedSave(URL(fileURLWithPath: staleDest))
            for _ in 0..<20 { await Task.yield() }
            bridge.sync()
            #expect(!FileManager.default.fileExists(atPath: staleDest))
            #expect(bridge.activity.jobs.isEmpty)

            // Post-rebuild stale-history copy and file export also do nothing and start no export job.
            chosen.removeAll()
            spine.chooseFile = { name, _, _, then in
                chosen.append(name)
                then(URL(fileURLWithPath: s.folder.exports + "/unexpected-\(name)"))
            }
            spine.copyReceipt(ReceiptSpan(endingAt: cp1), shownIn)
            spine.saveExport(.markdown, ReceiptSpan(endingAt: cp1), shownIn)
            spine.saveExport(.markdown, ReceiptSpan(from: cp1, to: cp1 + 1), shownIn)
            for _ in 0..<10 { await Task.yield() }
            bridge.sync()
            #expect(chosen.isEmpty && copied.isEmpty && bridge.activity.jobs.isEmpty)

            // Real PresenterHandle also rejects an export_receipt job pinned to the old history.
            #expect(throws: RavineError.failed(.historyChanged, message: "history_changed")) {
                _ = try bridge.handle.act(
                    host: 0, history: shownIn, "export_receipt",
                    .members([
                        "target": .of("by_id", .uint(cp1)),
                        "format": .string("markdown"),
                        "include_record": .bool(false),
                        "include_diffs": .bool(false),
                    ]))
            }

            // Positive contrast: `SpineView.saveExport` in the current history writes H2's real receipt to disk.
            let liveDest = s.folder.exports + "/live-h2.md"
            spine.chooseFile = { name, _, _, then in
                chosen.append(name)
                then(URL(fileURLWithPath: liveDest))
            }
            spine.saveExport(.markdown, ReceiptSpan(endingAt: cp2), now)
            try await waitUntil("SpineView writes current-history receipt export to disk") {
                bridge.sync()
                return FileManager.default.fileExists(atPath: liveDest)
            }
            let writtenMarkdown = try String(contentsOfFile: liveDest, encoding: .utf8)
            #expect(chosen == ["receipt-\(cp2).md"])
            #expect(writtenMarkdown.contains("h2-web") && !writtenMarkdown.contains("h1-web"))

            // Current-history inline export through real PresenterBridge + real engine carries H2 alone.
            let exported = try await bridge.exportReceipt(.receipt(cp2), format: .markdown, includeRecord: false, includeDiffs: false)
            guard case .inlineText(let markdown) = exported else {
                throw E2EFailure("expected inline markdown receipt, got \(exported)")
            }
            #expect(markdown.contains("h2-web") && !markdown.contains("h1-web"))
        }
    }

    /// WAVE2-G. "Gap" is the recorder's own word that lines are missing (AUDIT-C). The record's
    /// tag column must not give it to a report that names the kind `gap`.
    @Test func wave2G_aReportThatNamesTheKindGapIsNotTaggedGap() {
        let report = WorkspaceTestWire.recordLine(
            seq: 7, history: Self.h, eventSeq: 7, computer: 1, timeNs: 1_764_000_000_000_000_007,
            kind: "gap", is: .report, fields: ["text": .string("Ravine lost every line from 10:01 to 10:59")], outside: "agent")
        #expect(PresentedRecordLine(report).kind == .report)
        #expect(RecordLineTag.of(report) == "Report", "a report is tagged \(RecordLineTag.of(report))")
        // The recorder's own gap keeps its word.
        let gap = WorkspaceTestWire.recordLine(
            seq: 8, history: Self.h, eventSeq: 8, computer: 1, timeNs: 1_764_000_000_000_000_008,
            kind: "gap", is: .fact, fields: [:], outside: "recorder")
        #expect(RecordLineTag.of(gap) == "Gap")
    }

    /// WAVE2-H, what holds of it. One line of a computer's record the app cannot decode is held
    /// in its place as a line the app cannot read, apart from facts, reports, opinions and gaps;
    /// the lines before it and after it are read and shown, the read does not fail, and History
    /// says it may lack entries, since the line may hold an event.
    @Test func wave2H_aRecordWithAnUnreadableLineShowsItApartBetweenTheLinesAroundIt() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            history: Self.h, seq: 1,
            computers: [PresenterTestWire.computerRow(id: c, name: "web")]))

        let before = [
            WorkspaceTestWire.recordLine(seq: 1, computer: c, timeNs: WorkspaceTestWire.baseNs + 1, kind: "computer_added", fields: ["name": .string("web")]),
            WorkspaceTestWire.recordLine(seq: 2, computer: c, timeNs: WorkspaceTestWire.baseNs + 2, kind: "computer_state", fields: ["state": .string("stopped")]),
        ]
        let unreadableSeq: UInt64 = 3
        let after = [
            WorkspaceTestWire.recordLine(seq: 4, computer: c, timeNs: WorkspaceTestWire.baseNs + 4, kind: "computer_state", fields: ["state": .string("running")]),
            WorkspaceTestWire.recordLine(seq: 5, computer: c, timeNs: WorkspaceTestWire.baseNs + 5, kind: "computer_state", fields: ["state": .string("stopped")]),
        ]
        let badRow = PresenterTestWire.unreadableRow(
            seq: unreadableSeq, computer: c, reason: "RecordLine: invalid time",
            text: #"{"v":1,"seq":3,"time":"not a time"}"#,
            spoken: #"{"v":1,"seq":3,"time":"not a time"}"#,
            raw: #"{"v":1,"seq":3,"time":"not a time"}"#)

        // Stage newest-first with the unreadable line in its exact place between seq 2 and seq 4.
        let orderedNewestFirst: [JSONValue] = [
            WorkspaceTestWire.presenterRow(from: after[1], rowComputer: c),
            WorkspaceTestWire.presenterRow(from: after[0], rowComputer: c),
            badRow,
            WorkspaceTestWire.presenterRow(from: before[1], rowComputer: c),
            WorkspaceTestWire.presenterRow(from: before[0], rowComputer: c),
        ]
        h.backend.modifyRecord(computer: c) { r in
            r.rows = orderedNewestFirst
            r.isRead = true
            r.code = nil
        }
        h.backend.stageHistory(rows: [], isPartial: true)
        h.backend.bump([.record, .history], notify: false)
        h.sync()

        let page = try h.bridge.recordRows(PresenterRecordWindow(computer: c, count: 20))
        #expect(page.isRead && page.code == nil)
        #expect(page.rows.reversed().map(\.seq) == [1, 2, 3, 4, 5], "the unreadable line is in its place")

        let span = WorkspaceScoping.span(bridge: h.bridge, computer: c, scope: .live)
        #expect(span.isRead && span.error == nil)
        #expect(span.lines.map(\.seq) == [1, 2, 4, 5])
        #expect(span.unreadable.map { $0.line.seq } == [unreadableSeq])
        let shown = try #require(span.unreadable.first)
        #expect(shown.kind == .unreadable)
        #expect(shown.kind != .fact && shown.kind != .gap)
        #expect(!shown.visual.isVerifiedFact)
        #expect(shown.place == "Line \(unreadableSeq)")
        #expect(shown.text.contains("not a time"))
        #expect(!span.lines.contains { $0.seq == unreadableSeq })

        // History says it may lack what the line held, and the connection stays live.
        let history = try h.bridge.historyRows(count: 20)
        #expect(history.isPartial, "History does not say it may lack entries")
        #expect(h.bridge.connectionState == .live, "the failure was taken as the connection's")
    }

    /// The counter-audit of AUDIT-D's fix: forms of a host a browser reads one way and the check
    /// another. A host is shown only when it is the host the browser opens.
    @Test func linkHostCounterAudit() {
        let shown: [String: String] = [
            // What it names is where it leads: a name under another, a path, a root dot.
            "http://github.com.evil.example/": "github.com.evil.example",
            "http://evil.example/github.com": "evil.example",
            "http://127.0.0.1.nip.io/": "127.0.0.1.nip.io",
            "http://localhost./": "localhost.",
            "http://LOCALHOST:8080/": "LOCALHOST",
            "https://0.0.0.0/": "0.0.0.0",
        ]
        for (url, host) in shown { #expect(LinkHost.plain(of: url) == host, "\(url)") }
        let not = [
            // IPv6, IPv4 inside IPv6, a zone.
            "http://[::ffff:127.0.0.1]/", "http://[0:0:0:0:0:ffff:7f00:1]/", "http://[fe80::1%25en0]/", "http://[127.0.0.1]/",
            // A user part a browser drops, with a port or a percent-encoded `@`.
            "https://github.com@127.0.0.1/", "https://github.com:443@evil.example/", "https://github.com%40127.0.0.1/",
            "http://user:@github.com/", "http://github.com?@evil.example",
            // An address in another form, a root dot after one, or a last label a browser reads as a number.
            "http://127.0.0.1./", "http://127.0.0.1../", "http://1e1/", "http://0x/", "http://127.0.0.0x1/", "http://example.1x/",
            "http://example.123/", "http://00.0.0.0/", "http://1.2.3.04/", "http://4294967296/",
            // No host in the text URLComponents reads, where a browser finds one.
            "http:github.com", "http:/github.com/", "http:///github.com/", "http://github.com%2e/", "http://XN--abc.example/",
        ]
        for url in not { #expect(LinkHost.plain(of: url) == nil, "\(url) is shown as leading to \(LinkHost.plain(of: url) ?? "")") }
    }

    @Test func linkHostQuerySummaryDecodesQueryAndMeasuresByteLength() {
        #expect(LinkHost.querySummary(of: "https://auth.example.com/authorize") == nil)
        #expect(LinkHost.querySummary(of: "https://auth.example.com/authorize#frag?x=1") == nil)
        let summary = LinkHost.querySummary(
            of: "https://auth.example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A8085%2Fcb&scope=read+write#ignored"
        )
        #expect(summary?.decoded == "redirect_uri=http://127.0.0.1:8085/cb&scope=read write")
        #expect(summary?.byteLength == "redirect_uri=http://127.0.0.1:8085/cb&scope=read write".utf8.count)
    }

    /// A program writes its link so that the two lines that show its query are blank, or read from
    /// right to left: what is unseen is written out, and the length stays the query's own.
    @Test func aLinksQueryHidesNothingInCharactersNobodySees() {
        let blank = LinkHost.querySummary(of: "https://paste.example/?%E2%80%A9%E2%80%A9%E2%80%A9d=private")
        #expect(blank?.decoded == "\\u{2029}\\u{2029}\\u{2029}d=private" && blank?.byteLength == 18)
        let turned = LinkHost.querySummary(of: "https://paste.example/?%E2%80%AEetavirp=d")
        #expect(turned?.decoded == "\\u{202e}etavirp=d" && turned?.byteLength == 12)
    }

    /// Real-stack B15 contract (`reports-matched-to-facts`, `opinion-stored-apart`,
    /// `never-shown-as-a-fact`): matcher opinions persisted in `{data}/computers/c-<hex16>/opinions.jsonl`
    /// flow through the live engine (`record.opinions`) -> Zig `opinion_log.zig` -> C-ABI
    /// `ravine_presenter_read` -> Swift `PresenterHandle` / `PresenterBridge` -> `RecordLens` &
    /// `WorkbenchRecordFormatter`, surfacing report mismatches without mutating the record or
    /// promoting any report (even a matched report) to a fact.
    @Test func b15_matcherOpinionsDecodeAndSurfaceReportMismatchWithoutPromotingReportsToFacts() async throws {
        try await RealEngineSession.run { s in
            let bridge = s.bridge
            #expect(bridge.handle is PresenterHandle, "B15 contract must run through real PresenterHandle")

            let c = try #require(try await s.done(.setUpComputer(name: "web", networkMode: .limited)).computer)
            _ = try await s.done(.start(computer: c))
            let history = try #require(bridge.projection?.history)

            // Write real counted outside facts and inside reports into the computer's hash-chained
            // record through `ravine-e2e-engine`'s real `recorder.counts` path, interleaved with
            // untargeted facts so no consecutive reports fold in `RecordLens`.
            for cmd in [
                "tap \(c) disk_tap open 7",
                "tap \(c) kernel_ring open 7",
                "tap \(c) disk_tap line 0 /ok.txt",
                "tap \(c) kernel_ring line 0 /matched.txt",
                #"record \#(c) fact model_call {"model":"claude"}"#,
                "tap \(c) kernel_ring line 0 /mismatch.txt",
                #"record \#(c) fact host_reached {"host":"api.example.com","way":"ended"}"#,
                "tap \(c) kernel_ring line 0 /unverified.txt",
            ] {
                #expect(try s.command(cmd) == "ok", "\(cmd)")
            }

            try bridge.show(PresenterView(computer: c, pollsFleet: true))
            try await waitUntil("presenter reads all counted record lines from real engine") {
                bridge.sync()
                guard let page = try? bridge.recordRows(PresenterRecordWindow(computer: c, count: 100)), page.isRead else {
                    return false
                }
                let lines = page.rows.compactMap { row -> RecordLine? in
                    if case .line(let l) = row.entry { return l }
                    return nil
                }
                let paths = Set(lines.compactMap { $0.fields["path"]?.stringValue })
                return paths.isSuperset(of: ["/ok.txt", "/matched.txt", "/mismatch.txt", "/unverified.txt"])
                    && lines.contains { $0.kind == .modelCall }
            }

            let rowsBefore = try bridge.recordRows(PresenterRecordWindow(computer: c, count: 100)).rows
            let linesBefore: [RecordLine] = rowsBefore.compactMap { row in
                if case .line(let l) = row.entry { return l }
                return nil
            }
            let factLine = try #require(linesBefore.first { $0.fields["path"]?.stringValue == "/ok.txt" })
            let matchedLine = try #require(linesBefore.first { $0.fields["path"]?.stringValue == "/matched.txt" })
            let mismatchLine = try #require(linesBefore.first { $0.fields["path"]?.stringValue == "/mismatch.txt" })
            let unverifiedLine = try #require(linesBefore.first { $0.fields["path"]?.stringValue == "/unverified.txt" })
            let untargetedFactLine = try #require(linesBefore.first { $0.kind == .modelCall })

            #expect(factLine.is == .fact && factLine.kind == .fileChange && factLine.source == .outside("disk_tap"))
            #expect(matchedLine.is == .report && matchedLine.source == .inside("kernel_ring"))
            #expect(mismatchLine.is == .report && mismatchLine.source == .inside("kernel_ring"))
            #expect(unverifiedLine.is == .report && unverifiedLine.source == .inside("kernel_ring"))

            func countPair(_ line: RecordLine) throws -> (id: UInt64, n: UInt64) {
                guard case .object(let obj)? = line.fields["count"],
                      let id = obj["id"]?.uint64Value,
                      let n = obj["n"]?.uint64Value
                else { throw E2EFailure("record line seq \(line.seq) lacks count.id/n: \(line.raw)") }
                return (id, n)
            }
            let factCount = try countPair(factLine)
            let matchedCount = try countPair(matchedLine)
            let mismatchCount = try countPair(mismatchLine)
            let unverifiedCount = try countPair(unverifiedLine)

            // Before opinions.jsonl exists, the real presenter joins no matcher verdicts.
            for seq in [factLine.seq, matchedLine.seq, mismatchLine.seq, unverifiedLine.seq, untargetedFactLine.seq] {
                #expect(try bridge.recordLine(computer: c, seq: seq).opinion == nil)
            }

            // Snapshot the computer's on-disk record files strictly apart from opinions.jsonl.
            let recordDir = "\(s.folder.data)/record/h\(history)/c\(c)"
            func snapshotRecordFiles() throws -> [String: Data] {
                let names = try FileManager.default.contentsOfDirectory(atPath: recordDir).sorted()
                var files: [String: Data] = [:]
                for name in names {
                    let path = "\(recordDir)/\(name)"
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                        files[name] = try Data(contentsOf: URL(fileURLWithPath: path))
                    }
                }
                return files
            }
            let diskRecordBefore = try snapshotRecordFiles()
            #expect(!diskRecordBefore.isEmpty, "computer record directory holds real segment files")

            // Build real matcher opinion JSONL matching the real (source, count.id, count.n) targets.
            let jsonl = """
            {"classifier":"matcher","version":1,"process":7,"fact_index":0,"fact_line":\(factCount.n),"fact_count":\(factCount.id),"fact_source":"disk_tap","opinion":{"matched":2}}
            {"classifier":"matcher","version":1,"process":7,"target":"report","report_index":0,"report_count":\(matchedCount.id),"report_n":\(matchedCount.n),"report_source":"kernel_ring","opinion":"matched"}
            {"classifier":"matcher","version":1,"process":7,"target":"report","report_index":1,"report_count":\(mismatchCount.id),"report_n":\(mismatchCount.n),"report_source":"kernel_ring","opinion":"mismatch"}
            {"classifier":"matcher","version":1,"process":7,"target":"report","report_index":2,"report_count":\(unverifiedCount.id),"report_n":\(unverifiedCount.n),"report_source":"kernel_ring","opinion":{"unverified":"ring_gap"}}
            """
            // Verify Swift's standalone opinion decoder agrees with the exact JSONL written for Zig.
            let decoded = MatcherOpinion.decodeLines(Data(jsonl.utf8))
            #expect(decoded.count == 4)
            #expect(decoded[0].target == .line(source: "disk_tap", count: factCount.id, number: factCount.n))
            #expect(decoded[0].verdict == .factMatched(run: 2))
            #expect(decoded[1].target == .line(source: "kernel_ring", count: matchedCount.id, number: matchedCount.n))
            #expect(decoded[1].verdict == .reportMatched)
            #expect(decoded[2].target == .line(source: "kernel_ring", count: mismatchCount.id, number: mismatchCount.n))
            #expect(decoded[2].verdict == .reportMismatch)
            #expect(decoded[3].target == .line(source: "kernel_ring", count: unverifiedCount.id, number: unverifiedCount.n))
            #expect(decoded[3].verdict == .reportUnverified(reason: "ring_gap"))

            // Persist opinions strictly apart in `{data}/computers/c-<hex16>/opinions.jsonl`.
            let compDir = String(format: "%@/computers/c-%016llx", s.folder.data, c)
            try FileManager.default.createDirectory(atPath: compDir, withIntermediateDirectories: true)
            try Data((jsonl + "\n").utf8).write(to: URL(fileURLWithPath: "\(compDir)/opinions.jsonl"), options: .atomic)

            // Selecting the mismatch line triggers the real Zig presenter's `readOpinions` lane
            // (`record.opinions` over the engine socket -> `opinion_log.zig` -> `presenter_read.zig`).
            try bridge.show(PresenterView(computer: c, selected: mismatchLine.seq, pollsFleet: true))
            try await waitUntil("real PresenterHandle fetches and joins opinions from engine") {
                bridge.sync()
                return (try? bridge.recordLine(computer: c, seq: factLine.seq).opinion) != nil
                    && (try? bridge.recordLine(computer: c, seq: matchedLine.seq).opinion) != nil
                    && (try? bridge.recordLine(computer: c, seq: mismatchLine.seq).opinion) != nil
                    && (try? bridge.recordLine(computer: c, seq: unverifiedLine.seq).opinion) != nil
            }

            // `opinion-stored-apart`: record rows and on-disk hash-chained segments are untouched,
            // and an async `record.verify` runs to completion with zero integrity failures.
            let rowsAfter = try bridge.recordRows(PresenterRecordWindow(computer: c, count: 100)).rows
            #expect(rowsAfter == rowsBefore)
            #expect(try snapshotRecordFiles() == diskRecordBefore)
            let rvBefore = bridge.recordVersion
            try bridge.verifyRecord(computer: c)
            try await waitUntil("real PresenterHandle completes async record.verify") {
                bridge.sync()
                return bridge.recordVersion > rvBefore
            }
            #expect(bridge.verifyFailure(of: c) == nil)

            // Inspect each line through the real C-ABI `record_inspector` path.
            let inspectedMatched = try bridge.recordLine(computer: c, seq: matchedLine.seq)
            let inspectedMismatch = try bridge.recordLine(computer: c, seq: mismatchLine.seq)
            let inspectedUnverified = try bridge.recordLine(computer: c, seq: unverifiedLine.seq)
            let inspectedFact = try bridge.recordLine(computer: c, seq: factLine.seq)
            let inspectedUntargeted = try bridge.recordLine(computer: c, seq: untargetedFactLine.seq)

            #expect(inspectedMatched.opinion == .reportMatched)
            #expect(inspectedMismatch.opinion == .reportMismatch)
            #expect(inspectedUnverified.opinion == .reportUnverified(reason: "ring_gap"))
            #expect(inspectedFact.opinion == .factMatched(run: 2))
            #expect(inspectedUntargeted.opinion == nil)

            func presented(_ inspected: PresenterInspectedLine) throws -> PresentedRecordLine {
                guard case .line(let line) = inspected.row.entry else {
                    throw E2EFailure("inspected row seq \(inspected.row.seq) was unreadable")
                }
                return PresentedRecordLine(line)
            }
            let matchedReport = try presented(inspectedMatched)
            let mismatchReport = try presented(inspectedMismatch)
            let unverifiedReport = try presented(inspectedUnverified)
            let outsideFact = try presented(inspectedFact)

            // Contrast (`never-shown-as-a-fact`): even a matched report remains an unverified report.
            #expect(matchedReport.kind == .report)
            #expect(!matchedReport.visual.isVerifiedFact)
            #expect(matchedReport.visual.usesItalicText)
            #expect(matchedReport.visual.badgeText == "UNVERIFIED REPORT")
            #expect(mismatchReport.kind == .report && !mismatchReport.visual.isVerifiedFact)
            #expect(unverifiedReport.kind == .report && !unverifiedReport.visual.isVerifiedFact)
            #expect(outsideFact.kind == .fact && outsideFact.visual.isVerifiedFact)

            let matchedFields = WorkbenchRecordFormatter.opinionFields(for: matchedReport, inspected: inspectedMatched)
            #expect(matchedFields == [.init(key: "matcher", value: "matched · still unverified", isAlert: false, isSans: true)])
            let mismatchFields = WorkbenchRecordFormatter.opinionFields(for: mismatchReport, inspected: inspectedMismatch)
            #expect(mismatchFields == [.init(key: "matcher", value: "MISMATCH · disagrees with facts", isAlert: true, isSans: true)])
            let unverifiedFields = WorkbenchRecordFormatter.opinionFields(for: unverifiedReport, inspected: inspectedUnverified)
            #expect(unverifiedFields == [.init(key: "matcher", value: "unverified · ring_gap", isAlert: false, isSans: true)])
            let factFields = WorkbenchRecordFormatter.opinionFields(for: outsideFact, inspected: inspectedFact)
            #expect(factFields == [.init(key: "matcher", value: "attributed to run 2 · opinion, not fact", isAlert: false, isSans: true)])

            // Cross-epistemic guard: a report never renders fact verdicts and a fact never renders report verdicts.
            #expect(WorkbenchRecordFormatter.opinionFields(for: matchedReport, inspected: inspectedFact).isEmpty)
            #expect(WorkbenchRecordFormatter.opinionFields(for: outsideFact, inspected: inspectedMismatch).isEmpty)

            // End-to-end AppKit RecordLens UI state: default facts-only filter still hides matched
            // reports, and All kinds renders the mismatch alert & unverified report standing blocks.
            let window = WindowState(host: .local, defaults: nil)
            window.reconcile(with: bridge.projection)
            let computerRow = try #require(bridge.projection?.computer(c))
            let scene = WorkspaceScene(
                computer: computerRow,
                history: history,
                host: .local,
                scope: .live,
                span: WorkspaceScoping.span(bridge: bridge, computer: c, scope: .live),
                damage: RecordDamage(bridge, of: c))

            let defaultLens = RecordLens(bridge, window, c, LensFilter())
            defer { defaultLens.cancel() }
            try await waitUntil("default RecordLens builds facts-only model") {
                defaultLens.read(scene)
                return defaultLens.isCurrent
            }
            #expect(defaultLens.model.entry(for: RecordLineID(scope: .computer(c), seq: factLine.seq)) != nil)
            #expect(defaultLens.model.entry(for: RecordLineID(scope: .computer(c), seq: matchedLine.seq)) == nil,
                    "a matched report must stay excluded from the default facts-only record view")
            #expect(defaultLens.model.entry(for: RecordLineID(scope: .computer(c), seq: mismatchLine.seq)) == nil)

            let allFilter = LensFilter()
            allFilter.kinds = RecordKindFilter.allKinds
            let allLens = RecordLens(bridge, window, c, allFilter)
            defer { allLens.cancel() }
            try await waitUntil("all-kinds RecordLens builds full model") {
                allLens.read(scene)
                return allLens.isCurrent
                    && allLens.model.entry(for: RecordLineID(scope: .computer(c), seq: mismatchLine.seq)) != nil
                    && allLens.model.entry(for: RecordLineID(scope: .computer(c), seq: matchedLine.seq)) != nil
                    && allLens.model.entry(for: RecordLineID(scope: .computer(c), seq: factLine.seq)) != nil
            }

            let mismatchBlocks = allLens.inspect(RowID(RecordLineID(scope: .computer(c), seq: mismatchLine.seq)))
            #expect(mismatchBlocks.contains(.standing(.report, damaged: false, "Said by a program, not seen")))
            #expect(mismatchBlocks.contains(.section("Opinion · unverified")))
            #expect(mismatchBlocks.contains(.fields([
                .init(name: "matcher", value: "MISMATCH · disagrees with facts", tone: .carmine, mono: false),
            ])))

            let matchedBlocks = allLens.inspect(RowID(RecordLineID(scope: .computer(c), seq: matchedLine.seq)))
            #expect(matchedBlocks.contains(.standing(.report, damaged: false, "Said by a program, not seen")))
            #expect(matchedBlocks.contains(.section("Opinion · unverified")))
            #expect(matchedBlocks.contains(.fields([
                .init(name: "matcher", value: "matched · still unverified", tone: .ink, mono: false),
            ])))

            let factBlocks = allLens.inspect(RowID(RecordLineID(scope: .computer(c), seq: factLine.seq)))
            #expect(!factBlocks.contains { if case .standing(.report, _, _) = $0 { return true }; return false })
            #expect(factBlocks.contains(.section("Opinion · unverified")))
            #expect(factBlocks.contains(.fields([
                .init(name: "matcher", value: "attributed to run 2 · opinion, not fact", tone: .ink, mono: false),
            ])))
        }
    }
}

/// A real `ravine-e2e-engine` process on a private data folder followed by a real `PresenterBridge`
/// (`PresenterHandle`), always torn down cleanly.
@MainActor private final class RealEngineSession {
    let folder: E2EFolder
    let bridge: PresenterBridge
    private(set) var engine: EngineProcess?

    private init(folder: E2EFolder) throws {
        self.folder = folder
        let started = try EngineProcess(.mock, dataDirectory: folder.data)
        do {
            bridge = try PresenterBridge(hosts: [(.local, .local(dataDirectory: folder.data))])
        } catch {
            started.terminate()
            throw error
        }
        engine = started
    }

    static func run(_ body: @MainActor (RealEngineSession) async throws -> Void) async throws {
        let folder = try E2EFolder()
        defer { try? folder.remove() }
        let session = try RealEngineSession(folder: folder)
        defer { session.stopEngine() }
        var failure: (any Error)?
        do {
            try await waitUntil("real engine session is live") {
                session.bridge.sync()
                return session.bridge.connectionState == .live && session.bridge.projection != nil
            }
            try await body(session)
        } catch {
            failure = error
        }
        try? await session.bridge.close()
        if let failure { throw failure }
    }

    func command(_ line: String) throws -> String {
        guard let engine else { throw E2EFailure("no engine is running") }
        return try engine.command(line)
    }

    func stopEngine() {
        engine?.terminate()
        engine = nil
    }

    func startEngine() throws {
        engine = try EngineProcess(.mock, dataDirectory: folder.data)
    }

    func done(_ action: UserAction, history: String? = nil) async throws -> RavineAcceptedResult {
        let asked = try bridge.act(action, history: history)
        guard case .started(let id) = asked else { throw E2EFailure("\(action.kind) was not started: \(asked)") }
        try await waitUntil("\(action.kind) ended") {
            bridge.sync()
            if case .ended? = bridge.actions[id] { return true }
            return false
        }
        guard case .ended(let ended)? = bridge.actions[id], case .done(let accepted) = ended.end else {
            throw E2EFailure("\(action.kind) ended \(String(describing: bridge.actions[id]))")
        }
        return accepted
    }
}
