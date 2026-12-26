import Foundation
@testable import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The reproducers of the report `research/2026-12-01-mac-app-wave2-deep-audit/README.md`, kept on
// the branch `audit/mac-app-wave2-deep-audit`: one per confirmed bug, each named by its letter
// there, and the counter-audit of `LinkHost.plain(of:)`.

@MainActor
@Suite struct Wave2AuditReproducerTests {
    private static let h = PresenterTestWire.historyHex(1)

    /// WAVE2-E. The Network lens shows the hosts a computer may reach "now". When the presenter
    /// resyncs a whole state without replaying individual revoke events, kept host lists refresh
    /// alongside the new state rather than keeping stale allowed hosts.
    @Test func wave2E_aHostListReadBeforeTheStateWasReadAgainIsReadAgain() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let c: UInt64 = 1
        let host = "api.example.com"
        h.stageProjection(PresenterTestWire.projection(
            history: Self.h, seq: 1,
            computers: [PresenterTestWire.computerRow(id: c, name: "web", hosts: [host])]))
        h.backend.stageHostLists(PresenterTestWire.hostLists(allowed: [host]), computer: c)
        h.sync()
        #expect(try h.bridge.network(computer: c).value?.allowed == [host])

        // Resync skips the revoke event and brings a fresh state + refreshed aux host list.
        h.stageProjection(
            PresenterTestWire.projection(
                history: Self.h, seq: 2,
                computers: [PresenterTestWire.computerRow(id: c, name: "web", hosts: [host])]),
            phase: .resyncing)
        #expect(h.bridge.connectionState == .resyncing(reason: .reconnected))

        h.stageProjection(
            PresenterTestWire.projection(
                history: Self.h, seq: 6,
                computers: [PresenterTestWire.computerRow(id: c, name: "web", hosts: [])]),
            phase: .live)
        h.backend.stageHostLists(PresenterTestWire.hostLists(allowed: []), computer: c)
        h.sync()

        #expect(h.bridge.projection?.computer(c)?.hosts == [])
        #expect(
            try h.bridge.network(computer: c).value?.allowed == [],
            "the presenter holds stale allowed hosts after a resync")
    }

    /// WAVE2-F. The Save panel of a receipt stays open for as long as the owner likes. If the
    /// engine is rebuilt meanwhile, the presenter shows a new history, whose receipt of the same
    /// number is another (`engine/src/loop/recording.zig`: ids "may be the same"). An export
    /// asked with the numbers of a receipt shown in the history before is refused.
    @Test func wave2F_aReceiptShownInAHistoryBeforeIsNotExported() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let shownIn = PresenterTestWire.historyHex(1)
        let now = PresenterTestWire.historyHex(2)
        h.stageProjection(PresenterTestWire.projection(
            history: shownIn, seq: 1,
            computers: [PresenterTestWire.computerRow(id: 1, name: "web")]))

        let currentHistory = LockedHistory(shownIn)
        h.backend.setActHandler { action, backend throws(RavineError) in
            guard action.kind == "export_receipt" else { return .queued(1) }
            if let seen = action.history, seen != currentHistory.get() {
                throw .failed(.historyChanged, message: "history_changed")
            }
            let jobId: UInt64 = 42
            backend.stageJobResult(
                id: jobId,
                PresenterTestWire.jobAnswer(
                    id: jobId, what: "export_receipt", state: .ended, code: 0,
                    result: .string("# Receipt 1\n")),
                notify: true)
            return .queued(jobId)
        }

        // Engine rebuilds to a new history.
        currentHistory.set(now)
        h.stageProjection(PresenterTestWire.projection(
            history: now, seq: 1,
            computers: [PresenterTestWire.computerRow(id: 1, name: "web")]))
        #expect(h.bridge.projection?.history == now && now != shownIn)

        let spine = SpineView(h.bridge, h.window, ShellState(), 1)
        var chosen: [String] = []
        spine.chooseFile = { name, _, _, then in
            chosen.append(name)
            then(URL(fileURLWithPath: "/tmp/wave2f-\(name)"))
        }
        var copied: [String] = []
        spine.copyText = { copied.append($0) }

        // Stale-history copy and file export do nothing and send no export job.
        spine.copyReceipt(ReceiptSpan(endingAt: 1), shownIn)
        spine.saveExport(.markdown, ReceiptSpan(endingAt: 1), shownIn)
        spine.saveExport(.markdown, ReceiptSpan(from: 1, to: 2), shownIn)
        for _ in 0..<10 { await Task.yield() }
        #expect(chosen.isEmpty && copied.isEmpty && h.backend.recordedActions.isEmpty)

        // Current-history export succeeds through PresenterBridge.
        let exported = try await h.bridge.exportReceipt(.receipt(1), format: .markdown, includeRecord: false, includeDiffs: false)
        #expect(exported == .inlineText("# Receipt 1\n"))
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

    @Test func b15_matcherOpinionsDecodeAndSurfaceReportMismatchWithoutPromotingReportsToFacts() async throws {
        let jsonl = """
        {"classifier":"matcher","version":1,"process":7,"fact_index":0,"fact_line":4,"fact_count":1,"fact_source":"disk_tap","opinion":{"matched":2}}
        {"classifier":"matcher","version":1,"process":7,"target":"report","report_index":0,"report_count":1,"report_n":11,"report_source":"kernel_ring","opinion":"matched"}
        {"classifier":"matcher","version":1,"process":7,"target":"report","report_index":1,"report_count":1,"report_n":12,"report_source":"kernel_ring","opinion":"mismatch"}
        {"classifier":"matcher","version":1,"process":7,"target":"report","report_index":2,"report_count":1,"report_n":13,"report_source":"kernel_ring","opinion":{"unverified":"ring_gap"}}
        """
        let decoded = MatcherOpinion.decodeLines(Data(jsonl.utf8))
        #expect(decoded.count == 4)
        #expect(decoded[0].target == .line(source: "disk_tap", count: 1, number: 4))
        #expect(decoded[0].verdict == .factMatched(run: 2))
        #expect(decoded[1].target == .line(source: "kernel_ring", count: 1, number: 11))
        #expect(decoded[1].verdict == .reportMatched)
        #expect(decoded[2].target == .line(source: "kernel_ring", count: 1, number: 12))
        #expect(decoded[2].verdict == .reportMismatch)
        #expect(decoded[3].target == .line(source: "kernel_ring", count: 1, number: 13))
        #expect(decoded[3].verdict == .reportUnverified(reason: "ring_gap"))

        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            history: Self.h, seq: 1,
            computers: [PresenterTestWire.computerRow(id: c, name: "web")]))

        let matchedReport = PresentedRecordLine(WorkspaceTestWire.recordLine(
            seq: 20, history: Self.h, eventSeq: 20, computer: c, timeNs: 1_764_000_000_000_000_020,
            kind: "file", is: .report, fields: ["op": .string("create"), "count": .object(["id": .int(1), "n": .int(11)])], outside: "kernel_ring"
        ))
        let mismatchReport = PresentedRecordLine(WorkspaceTestWire.recordLine(
            seq: 21, history: Self.h, eventSeq: 21, computer: c, timeNs: 1_764_000_000_000_000_021,
            kind: "file", is: .report, fields: ["op": .string("create"), "count": .object(["id": .int(1), "n": .int(12)])], outside: "kernel_ring"
        ))
        let outsideFact = PresentedRecordLine(WorkspaceTestWire.recordLine(
            seq: 22, history: Self.h, eventSeq: 22, computer: c, timeNs: 1_764_000_000_000_000_022,
            kind: "file_change", is: .fact, fields: ["op": .string("create"), "path": .string("/ok.txt"), "count": .object(["id": .int(1), "n": .int(4)])], outside: "disk_tap"
        ))

        WorkspaceTestWire.stageLines([matchedReport.line, mismatchReport.line, outsideFact.line], computer: c, in: h.backend)
        h.sync()
        let rowsBefore = try h.bridge.recordRows(PresenterRecordWindow(computer: c, count: 10)).rows

        // Stage matcher opinions alongside the record; record rows themselves stay completely unchanged.
        h.backend.modifyRecord(computer: c) { r in
            r.opinions[20] = .object(["report_matched": .null])
            r.opinions[21] = .object(["report_mismatch": .null])
            r.opinions[22] = .object(["fact_matched": .uint(2)])
        }
        h.backend.bump(.record, notify: false)
        h.sync()
        let rowsAfter = try h.bridge.recordRows(PresenterRecordWindow(computer: c, count: 10)).rows
        #expect(rowsAfter == rowsBefore)

        let inspectedMatched = try h.bridge.recordLine(computer: c, seq: 20)
        let inspectedMismatch = try h.bridge.recordLine(computer: c, seq: 21)
        let inspectedFact = try h.bridge.recordLine(computer: c, seq: 22)

        // Matched report stays unverified; mismatch report is flagged as an alert.
        #expect(matchedReport.kind == .report)
        let matchedFields = WorkbenchRecordFormatter.opinionFields(for: matchedReport, inspected: inspectedMatched)
        #expect(matchedFields == [.init(key: "matcher", value: "matched · still unverified", isAlert: false, isSans: true)])
        let mismatchFields = WorkbenchRecordFormatter.opinionFields(for: mismatchReport, inspected: inspectedMismatch)
        #expect(mismatchFields == [.init(key: "matcher", value: "MISMATCH · disagrees with facts", isAlert: true, isSans: true)])
        let factFields = WorkbenchRecordFormatter.opinionFields(for: outsideFact, inspected: inspectedFact)
        #expect(factFields == [.init(key: "matcher", value: "attributed to run 2 · opinion, not fact", isAlert: false, isSans: true)])
    }
}

private final class LockedHistory: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String

    init(_ value: String) { self.value = value }
    func get() -> String { lock.withLock { value } }
    func set(_ next: String) { lock.withLock { value = next } }
}
