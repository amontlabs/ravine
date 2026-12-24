import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// What the workspace says of a span it does not hold whole.
@MainActor
@Suite struct WorkspaceStateTests {
    // MARK: Importing

    /// The engine of a server would read a path of this Mac on its own disk.
    @Test func filesOfThisMacAreImportedOnlyWhereTheyCanBe() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer()
        func open() throws -> Bool { SpineImportOffer.isOpen(for: try #require(h.store.projection?.computer(c)), in: h.store) }
        #expect(try !open(), "stopped")
        h.engine.autoFinish = true
        await h.store.submitAnswered(.start(computer: c))
        try await h.converge("running")
        #expect(try open())
        h.store.host = .remote("devbox")
        #expect(try !open(), "a server's")
        h.store.host = .local
        // A stop on its way holds the computer before the engine says so.
        h.engine.holdActions = true
        h.store.submit(.stop(computer: c))
        #expect(try #require(h.store.projection?.computer(c)).op == nil && !open(), "a stop was sent")
        h.engine.releaseActions()
        try await h.eventually("stopped") { h.store.projection?.computer(c)?.state == .stopped }
        await h.stop()
        #expect(try !open(), "no engine")
    }

    /// A folder can be named like a place in Ravine's own sentences.
    @Test func aFailedImportWritesItsPathsAsTheyAre() throws {
        let spec = ImportSpec(source: "/Users/a/{dest}", dest: "{source}", includeIgnored: false, includeEnv: false, httpsRemotes: false)
        let text = try #require(ImportWording.failure(.failed(.sourceUnreadable), spec: spec, home: "/Users/a"))
        #expect(text == "~/{dest} cannot be read on your Mac: nothing was copied.")
        let changed = try #require(ImportWording.failure(.failed(.sourceChanged), spec: spec, home: "/Users/a"))
        #expect(changed.contains("~/{source}"))
    }

    /// Each computer numbers its lines from one: in a receipt across a fork, an opinion on line 12 of
    /// this computer says nothing of line 12 of the one it was forked from.
    @Test func anOpinionIsShownOnTheLinesOfItsComputerAlone() {
        func report(_ computer: UInt64) -> PresentedRecordLine {
            PresentedRecordLine(Wire.recordLine(
                seq: 21, history: Wire.historyHex(1), eventSeq: 21, computer: computer, timeNs: 21, kind: "file", is: "report",
                fields: ["op": "create", "count": ["id": 1, "n": 12]], outside: "kernel_ring"))
        }
        let line = #"{"classifier":"matcher","version":1,"process":7,"target":"report","report_index":1,"report_count":1,"report_n":12,"report_source":"kernel_ring","opinion":"mismatch"}"#
        let held = [UInt64(2): LoadState(value: OpinionLog(of: line))]
        func shown(_ computer: UInt64) -> [String] {
            WorkbenchRecordFormatter.opinionFields(for: report(computer), held: held).map(\.value)
        }
        #expect(shown(2) == ["MISMATCH · disagrees with facts"])
        #expect(shown(1).isEmpty)
    }

    /// Each source numbers its lines from one, and again in each of its counts: a verdict is shown on
    /// the one line whose source, count and number it gives, and one that gives less on none.
    @Test func anOpinionIsShownOnTheLineItNames() {
        func row(_ seq: UInt64, _ source: String, count: Int, n: Int) -> PresentedRecordLine {
            PresentedRecordLine(Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: Int64(seq),
                kind: source == "disk_tap" ? "file_change" : "request", is: source == "kernel_ring" ? "report" : "fact",
                fields: ["op": "create", "count": ["id": count, "n": n]], outside: source))
        }
        let rows = ["disk_tap", "boundary", "kernel_ring"].enumerated().flatMap { at, source in
            [row(UInt64(2 * at + 1), source, count: 3, n: 12), row(UInt64(2 * at + 2), source, count: 4, n: 12)]
        }
        let head = #"{"classifier":"matcher","version":1,"process":7,"#
        func shownOn(_ line: String) -> [UInt64] {
            rows.filter { !shown(head + line, on: $0).isEmpty }.map(\.line.seq)
        }
        #expect(shownOn(#""fact_index":0,"fact_line":12,"fact_count":3,"fact_source":"disk_tap","opinion":{"matched":2}}"#) == [1])
        #expect(shownOn(#""fact_index":0,"fact_line":12,"fact_count":4,"fact_source":"boundary","opinion":{"unattributed":"no_key"}}"#) == [4])
        #expect(shownOn(#""target":"report","report_index":1,"report_count":4,"report_n":12,"report_source":"kernel_ring","opinion":"mismatch"}"#) == [6])
        // Lines of an older helper, and lines the record gave no number.
        #expect(shownOn(#""fact_index":0,"fact_line":12,"opinion":{"matched":2}}"#).isEmpty)
        #expect(shownOn(#""fact_index":0,"fact_line":12,"fact_source":"disk_tap","opinion":{"matched":2}}"#).isEmpty)
        #expect(shownOn(#""fact_index":0,"fact_line":0,"fact_count":3,"fact_source":"disk_tap","opinion":{"matched":2}}"#).isEmpty)
        #expect(shownOn(#""target":"report","report_index":1,"report_count":3,"report_n":12,"opinion":"mismatch"}"#).isEmpty)
        #expect(shownOn(#""target":"report","report_index":1,"report_count":0,"report_n":0,"opinion":"mismatch"}"#).isEmpty)
    }

    /// What the inspector shows of the opinions of `text`, which are computer 1's, beside `row`.
    private func shown(_ text: String, on row: PresentedRecordLine) -> [String] {
        WorkbenchRecordFormatter.opinionFields(for: row, held: [1: LoadState(value: OpinionLog(of: text))]).map(\.value)
    }

    // MARK: Files

    /// A program inside can report a change of any file: the Diff lens lists only those Ravine saw.
    @Test func aReportedChangeIsNotListedAsSeen() {
        func change(_ seq: UInt64, is epistemic: String) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: Int64(seq), kind: "file_change",
                is: epistemic, fields: ["op": "write", "path": "/work/a"], outside: epistemic == "fact" ? "disk_tap" : "agent")
        }
        #expect(DiffLens.changesSeen(in: [change(1, is: "fact"), change(2, is: "report")]).map(\.line.seq) == [1])
    }

    /// Two files of a disk can have names that differ only in how an accent is written: each has its own
    /// row, its own lines, and is selected alone.
    @Test func filesWhoseNamesReadAlikeAreToldApart() throws {
        let composed = "/work/caf\u{E9}", decomposed = "/work/cafe\u{301}"
        #expect(composed == decomposed, "Swift's text calls them equal")
        let rows = [Self.row(composed), Self.row(decomposed)]
        #expect(Set(rows.map(\.file)).count == 2)
        #expect(RowID(rows[0].file) != RowID(rows[1].file))
        func change(_ seq: UInt64, _ path: String, from old: String? = nil) -> PresentedRecordLine {
            var fields: [String: Any] = ["op": old == nil ? "write" : "rename", "path": path]
            fields["old_path"] = old
            return PresentedRecordLine(Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: Int64(seq), kind: "file_change",
                fields: fields, outside: "disk_tap"))
        }
        let byPath = DiffLens.byPath([change(1, composed), change(2, decomposed), change(3, decomposed, from: composed)])
        #expect(byPath[FilePath(composed)]?.map(\.line.seq) == [3, 1])
        #expect(byPath[FilePath(decomposed)]?.map(\.line.seq) == [3, 2])
    }

    private static func row(_ path: String) -> DiffRow {
        Wire.decode(DiffRow.self, ["path": path, "kind": "added", "size_after": 1])
    }

    /// A filter that hides every row does not make the lens say that there is nothing.
    @Test func aFilterThatHidesAllSaysSo() {
        #expect(LensEmptyText.diff(filtered: true) == "No files match" && LensEmptyText.diff(filtered: false) == "No changes on disk")
        #expect(LensEmptyText.network(filtered: true) == "No hosts match" && LensEmptyText.network(filtered: false) == "No host reached")
        #expect(LensEmptyText.traffic(filtered: true) == "No calls match" && LensEmptyText.traffic(filtered: false) == "No calls recorded")
    }

    /// Show in Diff of a file that is not in the diff shows no other in its place.
    @Test func aFileThatIsNotInTheDiffSelectsNothing() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        let alike = ["/caf\u{E9}", "/cafe\u{301}"]
        h.engine.locked {
            h.engine.diff = CheckpointDiff(rows: (["/a", "/b"] + alike).map(Self.row), gaps: [])
            h.engine.checkpoints[c] = [(1, nil), (2, 1)].map { .init(id: $0.0, parent: $0.1, createdAtNs: 1_764_000_000_000_000_000 + Int64($0.0)) }
        }
        _ = await h.store.loadCheckpoints(computer: c)
        let shown = HostedWorkspace(.diff, h, c), lens = shown.view.diff
        #expect(await shown.hosted.settle { lens.rows.count == 4 })
        func selected(_ asked: RowID?, search: String = "") async -> RowID? {
            shown.view.filter.text = search
            lens.picked = asked
            await shown.hosted.settle(for: 4)
            #expect(shown.table.selection == lens.selected)
            return lens.selected
        }
        func file(_ path: String) -> RowID { RowID(FilePath(path)) }
        #expect(await selected(nil) == file("/a"), "with none chosen the first row")
        #expect(await selected(file("/new")) == nil)
        #expect(await selected(file("/b")) == file("/b"))
        // One the filter hides is in the diff: the first row shown is selected.
        #expect(await selected(file("/b"), search: "a") == file("/a"))
        for path in alike { #expect(await selected(file(path)) == file(path)) }
        #expect(DiffRowText.notListed(from: 3, to: 4) == "Not among the changes from #3 to #4.")
        await shown.close()
    }

    /// A gap of the diff stands over its files and is the row selected with none chosen, but never in the
    /// place of a file asked for.
    @Test func aGapIsSelectedOnlyWhenNothingElseWasAskedFor() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        h.engine.locked {
            h.engine.diff = CheckpointDiff(
                rows: ["/a", "/b"].map(Self.row), gaps: [StoreStateMachineTests.gapFact(#"{"missing":4,"cause":"disk_tap_behind"}"#)])
            h.engine.checkpoints[c] = [(1, nil), (2, 1)].map { .init(id: $0.0, parent: $0.1, createdAtNs: 1_764_000_000_000_000_000 + Int64($0.0)) }
        }
        _ = await h.store.loadCheckpoints(computer: c)
        let shown = HostedWorkspace(.diff, h, c), lens = shown.view.diff
        #expect(await shown.hosted.settle { lens.rows.count == 3 })
        #expect(shown.rows.map(\.kind) == [.gap, nil, nil])
        #expect(lens.selected == lens.rows.id(at: 0))
        lens.picked = RowID(FilePath("/new"))
        await shown.hosted.settle(for: 4)
        #expect(lens.selected == nil && shown.table.selection == nil)
        lens.picked = RowID(FilePath("/b"))
        await shown.hosted.settle(for: 4)
        #expect(lens.selected == RowID(FilePath("/b")))
        await shown.close()
    }

    // MARK: Lines on their way

    /// Lines can come to the record between its read and the receipt's: the receipt then waits for
    /// nothing, and the record held lacks them. It is read on after each answer of the receipt.
    @Test func theRecordIsReadOnAfterTheReceiptIsWhole() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer()
        #expect(await h.store.loadRecords(computer: c))
        let before = h.engine.locked { h.engine.readLog.count }
        await WorkspaceScoping.readReceipt(.receipt(1), store: h.store, computer: c, span: ReceiptSpan(endingAt: 1))
        let keys = h.engine.locked { h.engine.readLog.dropFirst(before).map(\.key) }
        let receipt = try #require(keys.lastIndex { $0.hasPrefix("receipt") }), record = keys.lastIndex { $0.hasPrefix("record") }
        #expect(record.map { $0 > receipt } == true, "\(keys)")
        await h.stop()
    }

    /// Trying again starts the reading that failed as it was started at first: one that then waits for
    /// lines goes on until it is whole.
    @Test func tryingAgainStartsTheReadingAgain() async throws {
        let h = Harness()
        let before = WorkspaceReload(id: 1, store: h.store)
        #expect(WorkspaceReload(id: 1, store: h.store) == before)
        h.store.tryAgain()
        #expect(WorkspaceReload(id: 1, store: h.store) != before)
    }

    // MARK: Reads refused

    /// The engine hands out no text that might show a secret's value, as while the Keychain is locked:
    /// one code says so of a read and of an export, and neither is an action the person may not take.
    @Test func aReadKeptBackForASecretSaysSo() {
        let kept = RavineError.failed(.notAllowed, message: "not_allowed")
        #expect(kept.readMessage == "Ravine does not show this: it might show a secret's value.")
        #expect(ExportFailure.engine(kept).userMessage
            == "Ravine does not write this: the place is in its own data or behind a link, or the text might show a secret's value.")
        let other = RavineError.failed(.logDamaged, message: "log_damaged")
        #expect(other.readMessage == other.userMessage && ExportFailure.engine(other).userMessage == other.userMessage)
    }

    // MARK: Gaps

    /// What a diff is missing is the engine's to say: gaps no line of the record tells, and those whose
    /// lines the app does not hold.
    @Test func aGapTheEngineSaysOfADiffIsListed() {
        func fact(_ text: String) -> ReceiptFact { Wire.decode(ReceiptFact.self, ["kind": "gap", "text": text]) }
        let line = Wire.recordLine(
            seq: 4, history: Wire.historyHex(1), eventSeq: 4, computer: 1, timeNs: 4, kind: "gap",
            fields: ["count": ["id": 5], "first": 4, "missing": 2], outside: "recorder")
        let recorded = #"{"count":{"id":5},"first":4,"missing":2}"#, other = #"{"count":{"id":5},"first":9,"missing":1}"#
        let diff = CheckpointDiff(rows: [], gaps: [
            fact(#"{"missing":null,"cause":"not_yet_recorded"}"#), fact(#"{"missing":null,"cause":"source_died"}"#), fact(recorded), fact(other),
        ], omittedGaps: 3)
        let receipt = [PresentedFact(kind: .gap, factKind: .gap, text: other)]
        let items = DiffGapItem.of(lines: [line], receiptGaps: receipt, diff: diff, computer: 1, pin: nil)
        #expect(items.map(\.text) == [
            "2 lines missing from the record", "1 line missing from the record", "File changes are still on their way to the record",
            "File changes may be missing: the computer stopped before they were all in the record", "3 more gaps",
        ])
        // A receipt waits for each source of the computer's helper, and names it.
        func words(_ source: String) -> String? {
            RecordLineWords.gap(named: #"{"missing":null,"cause":"not_yet_recorded","source":\#(source)}"#)
        }
        #expect(words(#"{"outside":"disk_tap"}"#) == "File changes are still on their way to the record")
        #expect(words(#"{"outside":"boundary"}"#) == "Hosts and calls are still on their way to the record")
        #expect(words(#"{"inside":"kernel_ring"}"#) == "Reports of Ravine's kernel are still on their way to the record")
        #expect(words(#"{"inside":"cli_report"}"#) == "Reports of programs are still on their way to the record")
        #expect(items.map(\.seq) == [4, nil, nil, nil, nil])
    }

    /// The line that says a gap of files stands where the helper's end was read, which can be in the
    /// next checkpoint's span: the gap is listed where the engine says it, with that line's time.
    @Test func aGapOfFilesIsListedInTheDiffTheEngineSaysItOf() {
        func gap(_ seq: UInt64, count: Int, first: Int) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: Int64(seq) * 1_000_000_000, kind: "gap",
                fields: ["count": ["id": count], "first": first, "missing": 2], outside: "recorder")
        }
        func said(_ count: Int, _ first: Int) -> ReceiptFact {
            Wire.decode(ReceiptFact.self, ["kind": "gap", "text": "{\"count\":{\"id\":\(count)},\"first\":\(first),\"missing\":2}"])
        }
        // Count 5 is the disk's, count 6 the network's. Lines 4 and 9 are the disk's; the span holds 7 to 9.
        let disk = [gap(4, count: 5, first: 1), gap(9, count: 5, first: 8)], network = gap(8, count: 6, first: 3)
        func listed(_ diff: CheckpointDiff?) -> [UInt64?] {
            DiffGapItem.of(lines: [network, disk[1]], receiptGaps: [], diff: diff, fileGaps: disk, computer: 1, pin: nil).map(\.seq)
        }
        #expect(listed(CheckpointDiff(rows: [], gaps: [said(5, 1)])) == [8, 4])
        #expect(listed(CheckpointDiff(rows: [], gaps: [said(5, 8)])) == [9, 8])
        #expect(listed(CheckpointDiff(rows: [], gaps: [])) == [8], "the engine says that no file is missing")
        // It left some out, or cannot say: the lines of the span stay.
        #expect(listed(CheckpointDiff(rows: [], gaps: [said(5, 1)], omittedGaps: 1)) == [9, 8, 4, nil])
        #expect(listed(CheckpointDiff(rows: [])) == [9, 8])
        #expect(listed(nil) == [9, 8])
        // The receipt names the same gap: it is listed once, across a fork too.
        for acrossAFork in [false, true] {
            let items = DiffGapItem.of(
                lines: [network], receiptGaps: [PresentedFact(kind: .gap, factKind: .gap, text: said(5, 1).text)],
                diff: CheckpointDiff(rows: [], gaps: [said(5, 1)]), fileGaps: disk, computer: 1, pin: nil, acrossAFork: acrossAFork)
            #expect(items.map(\.seq) == [8, 4])
        }
    }

    /// Files lists the gaps that may hide a change of a file: those of the disk's source, and any whose
    /// source is not known. Lines the network's source lost hide none.
    @Test func filesListsOnlyTheGapsThatMayHideAFile() {
        func opened(_ seq: UInt64, count: Int, _ source: [String: Any]) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: Int64(seq), kind: "mark",
                fields: ["mark": "count_open", "count": ["id": count, "source": source], "process": 1, "source_version": 2], outside: "recorder")
        }
        func gap(_ seq: UInt64, _ fields: [String: Any]) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: Int64(seq), kind: "gap", fields: fields, outside: "recorder")
        }
        func missing(_ count: Int) -> [String: Any] { ["count": ["id": count], "first": 1, "missing": 3] }
        let gaps = [gap(3, missing(5)), gap(4, missing(6)), gap(5, missing(9)), gap(6, ["missing": NSNull(), "cause": "recorder_stopped"])]
        let log = RecordLog(lines: [opened(1, count: 5, ["outside": "disk_tap"]), opened(2, count: 6, ["outside": "boundary"])] + gaps)
        func fact(_ text: String) -> PresentedFact { PresentedFact(kind: .gap, factKind: .gap, text: text) }
        let items = DiffGapItem.of(
            lines: gaps,
            receiptGaps: [
                fact(#"{"count":{"id":6},"first":7,"missing":1}"#), fact(#"{"count":{"id":5},"first":7,"missing":1}"#),
                fact(#"{"missing":null,"cause":"not_yet_recorded","source":{"outside":"boundary"}}"#),
                fact(#"{"missing":null,"cause":"not_yet_recorded","source":{"outside":"disk_tap"}}"#), fact("cut to f"),
            ],
            computer: 1, pin: nil, mayHideFiles: { fields, _ in log.mayHideFiles(fields) })
        #expect(items.compactMap(\.seq) == [6, 5, 3])
        #expect(items.filter { $0.line == nil }.map(\.id) == ["receipt:1", "receipt:3", "receipt:4"])
    }

    /// The Record shows a receipt's own lines, and live this computer's: a gap offers to go to its line
    /// only where the Record then shows it.
    @Test func aGapLeadsToItsLineOnlyWhereTheRecordShowsIt() {
        func line(_ seq: UInt64, _ computer: UInt64 = 1) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: computer, timeNs: Int64(seq), kind: "gap",
                fields: ["count": ["id": 5], "first": 1, "missing": 2], outside: "recorder")
        }
        let shown = [line(7), line(3, 2)]
        func leads(_ to: RecordLine, live: Bool) -> Bool {
            DiffGapItem.recordShows(to.lineID, live: live, computer: 1, receiptLines: shown)
        }
        #expect(leads(line(7), live: false) && leads(line(3, 2), live: false))
        #expect(!leads(line(4), live: false), "the line is of another receipt")
        #expect(leads(line(4), live: true) && !leads(line(3, 2), live: true))
    }

    /// A gap a receipt names is left out only when its own line is listed. The engine sends the oldest
    /// facts of a receipt and the app holds the newest lines, so the two can name different gaps.
    @Test func aGapOfAReceiptIsListedOnceAndNeverLost() {
        func gap(_ seq: UInt64, _ kind: String = "gap", _ fields: [String: Any]? = nil) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: Int64(seq) * 1_000_000_000,
                kind: kind, fields: fields ?? ["count": ["id": 5], "first": Int(seq), "missing": 2], outside: "recorder")
        }
        /// The fact as the engine writes it: the line's own fields, as JSON.
        func fact(_ first: Int) -> PresentedFact {
            fact("{\"count\":{\"id\":5},\"first\":\(first),\"missing\":2}")
        }
        func fact(_ text: String) -> PresentedFact { PresentedFact(kind: .gap, factKind: .gap, text: text) }
        func listed(_ lines: [RecordLine], _ facts: [PresentedFact]) -> [UInt64?] {
            DiffGapItem.of(lines: lines, receiptGaps: facts, computer: 1, pin: nil).map(\.seq)
        }
        #expect(listed([gap(4), gap(9)], [fact(4), fact(9)]) == [9, 4])
        #expect(listed([gap(15_000)], [fact(10)]) == [15_000, nil], "another gap, whose line is not held")
        #expect(listed([gap(20), gap(21), gap(22)], [fact(1), fact(2), fact(3)]).count == 6)
        #expect(listed([gap(4), gap(9)], [fact(1), fact(4)]) == [9, 4, nil])
        let disk: [String: Any] = ["count": ["id": 6, "n": 40], "reason": "paused_by_fault", "block": 0]
        #expect(listed([gap(4, "disk_gap", disk)], [fact("{\"count\":{\"id\":6,\"n\":40},\"reason\":\"paused_by_fault\",\"block\":0}")]) == [4])
        // What cannot be told apart is listed twice: a silence, which can come twice at one place, a
        // fact cut to fit, and one that names no count.
        #expect(listed([gap(4, "silence", ["count": ["id": 5], "after": 3])], [fact("{\"count\":{\"id\":5},\"after\":3}")]) == [4, nil])
        #expect(listed([gap(4)], [fact("{\"count\":{\"id\":5},\"first\":4,\"miss")]) == [4, nil])
        #expect(listed([gap(4, "disk_gap", ["reason": "overflow"])], [fact("{\"reason\":\"overflow\"}")]) == [4, nil])
        // One held line accounts for one gap, the last that matches: facts come oldest first.
        let twice = DiffGapItem.of(lines: [gap(4)], receiptGaps: [fact(4), fact(9), fact(4)], computer: 1, pin: nil)
        #expect(twice.map(\.id) == ["line:computer(1):4", "receipt:0", "receipt:1"])
        // A gap a program inside reports is not one Ravine found.
        let said = Wire.recordLine(
            seq: 5, history: Wire.historyHex(1), eventSeq: 5, computer: 1, timeNs: 5, kind: "gap", is: "report",
            fields: ["missing": 3], outside: "agent")
        #expect(DiffGapItem.of(lines: [said], receiptGaps: [], computer: 1, pin: nil).isEmpty)
        #expect(DiffGapItem.of(lines: [], receiptGaps: [fact("a")], computer: 1, pin: nil).map(\.text) == ["a"])
    }

    /// Each computer numbers its counts from one, and a fact does not say whose it is: across a fork a
    /// line of the fork can have the very fields of a gap of the computer it was forked from.
    @Test func aGapOfTheComputerForkedFromIsNotTakenForTheForks() {
        let line = Wire.recordLine(
            seq: 3, history: Wire.historyHex(1), eventSeq: 3, computer: 2, timeNs: 3_000_000_000, kind: "gap",
            fields: ["count": ["id": 3], "after": 0, "missing": NSNull(), "cause": "source_died"], outside: "recorder")
        let fact = PresentedFact(
            kind: .gap, factKind: .gap, text: #"{"count":{"id":3},"after":0,"missing":null,"cause":"source_died"}"#)
        func count(_ facts: Int, acrossAFork: Bool, whole: Bool) -> Int {
            DiffGapItem.of(
                lines: [line], receiptGaps: Array(repeating: fact, count: facts), computer: 2, pin: nil,
                acrossAFork: acrossAFork, receiptIsWhole: whole).count
        }
        #expect(count(2, acrossAFork: true, whole: true) == 2, "the receipt names every gap: the line held is one of the two")
        #expect(count(1, acrossAFork: true, whole: true) == 1)
        #expect(count(1, acrossAFork: true, whole: false) == 2, "the line's own fact can be among those not sent")
        #expect(count(1, acrossAFork: false, whole: false) == 1)
    }

    /// A restore cuts one computer's record in pieces, and the first receipt of a fork begins at a
    /// checkpoint of another computer though every line is the fork's: each is of one record.
    @Test func onlyAPieceOfAnotherComputerCrossesAFork() {
        func window(_ computers: [UInt64]) -> WorkspaceWindow {
            let segments = computers.enumerated().map { ReceiptCut.Segment(computer: $1, afterSeq: UInt64($0 * 10 + 1), throughSeq: UInt64($0 * 10 + 5)) }
            return WorkspaceWindow.cut(ReceiptCut(segments: segments))!
        }
        func crosses(_ window: WorkspaceWindow, from: UInt64?, forkedAt: UInt64? = nil) -> Bool {
            DiffGapItem.crossesAFork(window: window, from: from, computer: 2, own: [4, 5, 6], forkedAt: forkedAt)
        }
        #expect(!crosses(window([2, 2]), from: 4), "a restore")
        #expect(!crosses(window([2]), from: 3, forkedAt: 3), "the first receipt of a fork")
        #expect(!crosses(.time(from: 1, to: 9), from: 3, forkedAt: 3))
        #expect(crosses(window([1, 2]), from: 2, forkedAt: 3))
        #expect(crosses(window([1, 2, 2]), from: 2, forkedAt: 3))
        // Cut by time, the span does not say whose lines it lacks.
        #expect(crosses(.time(from: 1, to: 9), from: 2, forkedAt: 3) && !crosses(.time(from: 1, to: 9), from: 4, forkedAt: 3))
        #expect(!crosses(window([2]), from: nil))
    }

    // MARK: Files whose names turn text around

    /// A file's name shows what it holds, and never turns the row around it.
    @Test func aFilesNameShowsWhatCannotBeSeen() {
        #expect(DiffRowText.path("a\u{202E}gpj.exe") == #"a\u{202e}gpj.exe"#)
        #expect(DiffRowText.path("/work/a b") == "/work/a b")
    }
}

extension OpinionLog {
    /// The opinions of `text`, the whole of their file.
    init(of text: String) {
        self.init()
        append(OpinionPage(Data(text.utf8)).lines[...])
    }
}
