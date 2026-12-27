import AppKit
@testable import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// What the workspace says of a span it does not hold whole.
@MainActor
@Suite struct WorkspaceStateTests {
    // MARK: Importing

    /// The engine of a server would read a path of this Mac on its own disk.
    @Test func filesOfThisMacAreImportedOnlyWhereTheyCanBe() async throws {
        let h = try PresenterHarness(hosts: [.local, .remote("devbox")])
        defer { Task { await h.close() } }
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", state: .stopped)]))
        func open(on host: HostID = .local) throws -> Bool {
            SpineImportOffer.isOpen(for: try #require(h.bridge.projection?.computer(c)), in: h.bridge, on: host)
        }
        #expect(try !open(), "stopped")

        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", state: .running)]))
        #expect(try open())
        h.stageProjection(
            PresenterTestWire.projection(computers: [PresenterTestWire.computerRow(id: c, name: "web", state: .running)]),
            on: .remote("devbox"))
        #expect(try !open(on: .remote("devbox")), "a server's")

        // A stop on its way holds the computer before the engine says so.
        h.backend.stageActions(.members([
            "v": .int(10),
            "under_way": .array([
                .members([
                    "id": .uint(1),
                    "call": UserAction.stop(computer: c).engineCall,
                    "phase": .string("sending"),
                ]),
            ]),
            "ended": .array([]),
            "sequences": .array([]),
            "imports": .array([]),
            "failed": .array([]),
            "jobs": .array([]),
        ]))
        h.sync()
        #expect(try #require(h.bridge.projection?.computer(c)).op == nil && !open(), "a stop was sent")

        // Disconnected engine cannot import.
        h.backend.stageActions(.members([
            "v": .int(10), "under_way": .array([]), "ended": .array([]), "sequences": .array([]),
            "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]))
        h.stageProjection(
            PresenterTestWire.projection(computers: [PresenterTestWire.computerRow(id: c, name: "web", state: .running)]),
            phase: .disconnected)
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

    /// Each computer numbers its lines from one: in a receipt across a fork, an opinion on line 21 of
    /// computer 2 says nothing of line 21 of computer 1.
    @Test func anOpinionIsShownOnTheLinesOfItsComputerAlone() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        h.stageProjection(PresenterTestWire.projection(computers: [
            PresenterTestWire.computerRow(id: 1, name: "parent"),
            PresenterTestWire.computerRow(id: 2, name: "fork", parentComputer: 1),
        ]))
        func report(_ computer: UInt64) -> PresentedRecordLine {
            PresentedRecordLine(WorkspaceTestWire.recordLine(
                seq: 21, eventSeq: 21, computer: computer, timeNs: 21, kind: "file", is: .report,
                fields: ["op": .string("create"), "count": .object(["id": .int(1), "n": .int(12)])], outside: "kernel_ring"))
        }
        WorkspaceTestWire.stageLines([report(1).line], computer: 1, in: h.backend)
        WorkspaceTestWire.stageLines([report(2).line], computer: 2, in: h.backend)
        h.backend.modifyRecord(computer: 2) { r in
            r.opinions[21] = .object(["report_mismatch": .null])
        }
        h.backend.bump(.record, notify: false)
        h.sync()

        func shown(_ computer: UInt64) -> [String] {
            let inspected = try? h.bridge.recordLine(computer: computer, seq: 21)
            return WorkbenchRecordFormatter.opinionFields(for: report(computer), inspected: inspected).map(\.value)
        }
        #expect(shown(2) == ["MISMATCH · disagrees with facts"])
        #expect(shown(1).isEmpty)
    }

    /// Each matcher verdict decodes and renders only for its matching epistemic kind (fact vs report).
    @Test func anOpinionIsShownOnTheLineItNames() {
        func row(_ seq: UInt64, _ source: String, isReport: Bool) -> PresentedRecordLine {
            PresentedRecordLine(WorkspaceTestWire.recordLine(
                seq: seq, eventSeq: seq, computer: 1, timeNs: Int64(seq),
                kind: source == "disk_tap" ? "file_change" : "request", is: isReport ? .report : .fact,
                fields: ["op": .string("create"), "count": .object(["id": .int(3), "n": .int(12)])], outside: source))
        }
        let factRow = row(1, "disk_tap", isReport: false)
        let reportRow = row(6, "kernel_ring", isReport: true)

        #expect(WorkbenchRecordFormatter.opinionFields(for: factRow, verdict: .factMatched(run: 2)).map(\.value)
            == ["attributed to run 2 · opinion, not fact"])
        #expect(WorkbenchRecordFormatter.opinionFields(for: factRow, verdict: .factUnattributed(reason: "no_key")).map(\.value)
            == ["unattributed · no_key"])
        #expect(WorkbenchRecordFormatter.opinionFields(for: reportRow, verdict: .reportMismatch).map(\.value)
            == ["MISMATCH · disagrees with facts"])
        // A fact verdict never renders on a report row, and a report verdict never renders on a fact row.
        #expect(WorkbenchRecordFormatter.opinionFields(for: reportRow, verdict: .factMatched(run: 2)).isEmpty)
        #expect(WorkbenchRecordFormatter.opinionFields(for: factRow, verdict: .reportMismatch).isEmpty)
        #expect(WorkbenchRecordFormatter.opinionFields(for: factRow, verdict: nil).isEmpty)
    }

    // MARK: Files

    /// A program inside can report a change of any file: the Diff lens lists only those Ravine saw.
    @Test func aReportedChangeIsNotListedAsSeen() {
        func change(_ seq: UInt64, is epistemic: RecordLineIs) -> RecordLine {
            WorkspaceTestWire.recordLine(
                seq: seq, eventSeq: seq, computer: 1, timeNs: Int64(seq), kind: "file_change",
                is: epistemic, fields: ["op": .string("write"), "path": .string("/work/a")],
                outside: epistemic == .fact ? "disk_tap" : "agent")
        }
        #expect(DiffLens.changesSeen(in: [change(1, is: .fact), change(2, is: .report)]).map(\.line.seq) == [1])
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
            var fields: [String: JSONValue] = ["op": .string(old == nil ? "write" : "rename"), "path": .string(path)]
            if let old { fields["old_path"] = .string(old) }
            return PresentedRecordLine(WorkspaceTestWire.recordLine(
                seq: seq, eventSeq: seq, computer: 1, timeNs: Int64(seq), kind: "file_change",
                fields: fields, outside: "disk_tap"))
        }
        let byPath = DiffLens.byPath([change(1, composed), change(2, decomposed), change(3, decomposed, from: composed)])
        #expect(byPath[FilePath(composed)]?.map(\.line.seq) == [3, 1])
        #expect(byPath[FilePath(decomposed)]?.map(\.line.seq) == [3, 2])
    }

    private static func row(_ path: String) -> DiffRow {
        WorkspaceTestWire.decode(DiffRow.self, PresenterTestWire.diffRow(path: path, kind: .added, sizeAfter: 1))
    }

    /// A filter that hides every row does not make the lens say that there is nothing.
    @Test func aFilterThatHidesAllSaysSo() {
        #expect(LensEmptyText.diff(filtered: true) == "No files match" && LensEmptyText.diff(filtered: false) == "No changes on disk")
        #expect(LensEmptyText.network(filtered: true) == "No hosts match" && LensEmptyText.network(filtered: false) == "No host reached")
        #expect(LensEmptyText.traffic(filtered: true) == "No calls match" && LensEmptyText.traffic(filtered: false) == "No calls recorded")
    }

    /// Show in Diff of a file that is not in the diff shows no other in its place.
    @Test func aFileThatIsNotInTheDiffSelectsNothing() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let alike = ["/caf\u{E9}", "/cafe\u{301}"]
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", lastCheckpoint: 2)]))
        WorkspaceTestWire.stageLines([], computer: c, in: h.backend)
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 1, createdAtNs: WorkspaceTestWire.baseNs + 1, parent: nil),
            PresenterTestWire.checkpointRow(id: 2, createdAtNs: WorkspaceTestWire.baseNs + 2, parent: 1),
        ], computer: c)
        h.backend.stageDiff(
            PresenterTestWire.checkpointDiff(rows: (["/a", "/b"] + alike).map { PresenterTestWire.diffRow(path: $0, kind: .added, sizeAfter: 1) }, gaps: []),
            computer: c, from: 1, to: 2)
        h.sync()

        let shown = PresenterHostedWorkspace(.diff, h, c), lens = shown.view.diff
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

    /// Polish #5: Transitioning `pair` across `nil` (`(1,2) -> nil -> (2,3)`) must clear a stale `FilePath`
    /// picked on `(1,2)` so it never survives onto `(2,3)`.
    @Test func diffLensClearsStalePickAcrossNilPairTransition() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", lastCheckpoint: 3)]))
        WorkspaceTestWire.stageLines([], computer: c, in: h.backend)
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 1, createdAtNs: WorkspaceTestWire.baseNs + 1, parent: nil),
            PresenterTestWire.checkpointRow(id: 2, createdAtNs: WorkspaceTestWire.baseNs + 2, parent: 1),
            PresenterTestWire.checkpointRow(id: 3, createdAtNs: WorkspaceTestWire.baseNs + 3, parent: 2),
        ], computer: c)
        h.backend.stageDiff(
            PresenterTestWire.checkpointDiff(rows: [PresenterTestWire.diffRow(path: "/from-one-two", kind: .added, sizeAfter: 10)], gaps: []),
            computer: c, from: 1, to: 2)
        h.backend.stageDiff(
            PresenterTestWire.checkpointDiff(rows: [PresenterTestWire.diffRow(path: "/from-two-three", kind: .added, sizeAfter: 20)], gaps: []),
            computer: c, from: 2, to: 3)
        h.sync()

        let shown = PresenterHostedWorkspace(.diff, h, c, scope: .receipt(ReceiptSpan(from: 1, to: 2)))
        let lens = shown.view.diff
        #expect(await shown.hosted.settle { lens.hasDiff && lens.pair == .init(from: 1, to: 2) })
        lens.picked = RowID(FilePath("/from-one-two"))
        await shown.hosted.settle(for: 4)
        #expect(lens.picked == RowID(FilePath("/from-one-two")))

        // Transition `(1,2) -> nil` by viewing checkpoint #1 (no parent checkpoint -> no diff pair).
        h.window.openReceipt(computer: c, span: ReceiptSpan(endingAt: 1))
        #expect(await shown.hosted.settle { lens.pair == nil })
        #expect(lens.picked == nil, "leaving (1,2) through nil must clear picked")
        #expect(!lens.hasDiff)

        // Transition `nil -> (2,3)`: stale `/from-one-two` must NEVER survive onto `(2,3)`.
        h.window.openReceipt(computer: c, span: ReceiptSpan(from: 2, to: 3))
        #expect(await shown.hosted.settle { lens.hasDiff && lens.pair == .init(from: 2, to: 3) })
        #expect(lens.picked == nil)
        #expect(lens.notListed == nil)
        #expect(lens.selected == RowID(FilePath("/from-two-three")))
        await shown.close()
    }

    /// Polish #5: While a diff is still loading (`hasDiff == false`), `notListed` must stay `nil` and
    /// `"Not among the changes from #from to #to."` must never flash in the inspector.
    @Test func diffLensNeverFlashesNotListedWhileDiffIsLoading() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", lastCheckpoint: 2)]))
        WorkspaceTestWire.stageLines([], computer: c, in: h.backend)
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 1, createdAtNs: WorkspaceTestWire.baseNs + 1, parent: nil),
            PresenterTestWire.checkpointRow(id: 2, createdAtNs: WorkspaceTestWire.baseNs + 2, parent: 1),
        ], computer: c)
        // Diff (1,2) is still loading: `isShown: true`, `value: nil`.
        h.backend.stageDiff(nil, computer: c, from: 1, to: 2, isShown: true)
        h.sync()

        let shown = PresenterHostedWorkspace(.diff, h, c)
        let lens = shown.view.diff
        lens.picked = RowID(FilePath("/target.txt"))
        await shown.hosted.settle { lens.pair == .init(from: 1, to: 2) }

        #expect(!lens.hasDiff)
        #expect(lens.notListed == nil, "notListed must be gated on hasDiff while loading")
        let loadingBlocks = lens.inspect(RowID(FilePath("/target.txt")))
        let loadingSaysNotListed = loadingBlocks.contains { block in
            if case .fields(let fields) = block {
                return fields.contains { $0.value == DiffRowText.notListed(from: 1, to: 2) }
            }
            return false
        }
        #expect(!loadingSaysNotListed, "Not-among-changes text must never flash while loading")

        // Diff (1,2) arrives without `/target.txt` -> now `hasDiff == true` and `notListed` triggers cleanly.
        h.backend.stageDiff(
            PresenterTestWire.checkpointDiff(rows: [PresenterTestWire.diffRow(path: "/other.txt", kind: .added, sizeAfter: 1)], gaps: []),
            computer: c, from: 1, to: 2)
        h.sync()
        #expect(await shown.hosted.settle { lens.hasDiff })
        #expect(lens.notListed == FilePath("/target.txt"))
        #expect(lens.selected == nil)
        #expect(lens.subject == RowID(FilePath("/target.txt")))
        let loadedBlocks = lens.inspect(RowID(FilePath("/target.txt")))
        let loadedSaysNotListed = loadedBlocks.contains { block in
            if case .fields(let fields) = block {
                return fields.contains { $0.value == DiffRowText.notListed(from: 1, to: 2) }
            }
            return false
        }
        #expect(loadedSaysNotListed)
        await shown.close()
    }

    /// A gap of the diff stands over its files and is the row selected with none chosen, but never in the
    /// place of a file asked for.
    @Test func aGapIsSelectedOnlyWhenNothingElseWasAskedFor() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", lastCheckpoint: 2)]))
        WorkspaceTestWire.stageLines([], computer: c, in: h.backend)
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 1, createdAtNs: WorkspaceTestWire.baseNs + 1, parent: nil),
            PresenterTestWire.checkpointRow(id: 2, createdAtNs: WorkspaceTestWire.baseNs + 2, parent: 1),
        ], computer: c)
        h.backend.stageDiff(
            PresenterTestWire.checkpointDiff(
                rows: ["/a", "/b"].map { PresenterTestWire.diffRow(path: $0, kind: .added, sizeAfter: 1) },
                gaps: [.object(["kind": .string("gap"), "text": .string(#"{"missing":4,"cause":"disk_tap_behind"}"#)])]),
            computer: c, from: 1, to: 2)
        h.sync()

        let shown = PresenterHostedWorkspace(.diff, h, c), lens = shown.view.diff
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

    /// Opening a receipt syncs its scope into the presenter view so Zig reads both the receipt and its records.
    @Test func theRecordIsReadOnAfterTheReceiptIsWhole() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", lastCheckpoint: 1)]))
        #expect(h.window.openReceipt(computer: c, span: ReceiptSpan(endingAt: 1)))
        try h.window.syncView(to: h.bridge)
        let shown = try #require(h.backend.lastShownView)
        #expect(shown["computer"]?.uint64Value == c)
        #expect(shown["scope"]?["to"]?.uint64Value == 1)
    }

    /// Trying again bumps `WindowState.triesAgain` so every reload key notices and re-reads.
    @Test func tryingAgainStartsTheReadingAgain() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let before = WorkspaceReload(id: 1, bridge: h.bridge, window: h.window)
        #expect(WorkspaceReload(id: 1, bridge: h.bridge, window: h.window) == before)
        h.window.tryAgain()
        #expect(WorkspaceReload(id: 1, bridge: h.bridge, window: h.window) != before)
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
        func fact(_ text: String) -> ReceiptFact {
            WorkspaceTestWire.decode(ReceiptFact.self, .object(["kind": .string("gap"), "text": .string(text)]))
        }
        let line = WorkspaceTestWire.recordLine(
            seq: 4, eventSeq: 4, computer: 1, timeNs: 4, kind: "gap",
            fields: ["count": .object(["id": .int(5)]), "first": .int(4), "missing": .int(2)], outside: "recorder")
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
            WorkspaceTestWire.recordLine(
                seq: seq, eventSeq: seq, computer: 1, timeNs: Int64(seq) * 1_000_000_000, kind: "gap",
                fields: ["count": .object(["id": .int(Int64(count))]), "first": .int(Int64(first)), "missing": .int(2)], outside: "recorder")
        }
        func said(_ count: Int, _ first: Int) -> ReceiptFact {
            WorkspaceTestWire.decode(
                ReceiptFact.self,
                .object(["kind": .string("gap"), "text": .string("{\"count\":{\"id\":\(count)},\"first\":\(first),\"missing\":2}")]))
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
        func gap(_ seq: UInt64, _ fields: [String: JSONValue]) -> RecordLine {
            WorkspaceTestWire.recordLine(
                seq: seq, eventSeq: seq, computer: 1, timeNs: Int64(seq), kind: "gap", fields: fields, outside: "recorder")
        }
        func missing(_ count: Int) -> [String: JSONValue] {
            ["count": .object(["id": .int(Int64(count))]), "first": .int(1), "missing": .int(3)]
        }
        let gaps = [gap(3, missing(5)), gap(4, missing(6)), gap(5, missing(9)), gap(6, ["missing": .null, "cause": .string("recorder_stopped")])]
        // Count 6 is `boundary` (reported in `otherCounts`), count 5 is `disk_tap`, count 9 is unknown.
        let since = PresenterSinceCheckpoint(checkpoint: 1, fileChanges: [], fileGaps: [], otherCounts: [6])
        func fact(_ text: String) -> PresentedFact { PresentedFact(kind: .gap, factKind: .gap, text: text) }
        let items = DiffGapItem.of(
            lines: gaps,
            receiptGaps: [
                fact(#"{"count":{"id":6},"first":7,"missing":1}"#), fact(#"{"count":{"id":5},"first":7,"missing":1}"#),
                fact(#"{"missing":null,"cause":"not_yet_recorded","source":{"outside":"boundary"}}"#),
                fact(#"{"missing":null,"cause":"not_yet_recorded","source":{"outside":"disk_tap"}}"#), fact("cut to f"),
            ],
            computer: 1, pin: nil, mayHideFiles: { fields, _ in since.mayHideFiles(fields) })
        #expect(items.compactMap(\.seq) == [6, 5, 3])
        #expect(items.filter { $0.line == nil }.map(\.id) == ["receipt:1", "receipt:3", "receipt:4"])
    }

    /// The Record shows a receipt's own lines, and live this computer's: a gap offers to go to its line
    /// only where the Record then shows it.
    @Test func aGapLeadsToItsLineOnlyWhereTheRecordShowsIt() {
        func line(_ seq: UInt64, _ computer: UInt64 = 1) -> RecordLine {
            WorkspaceTestWire.recordLine(
                seq: seq, eventSeq: seq, computer: computer, timeNs: Int64(seq), kind: "gap",
                fields: ["count": .object(["id": .int(5)]), "first": .int(1), "missing": .int(2)], outside: "recorder")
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
        func gap(_ seq: UInt64, _ kind: String = "gap", _ fields: [String: JSONValue]? = nil) -> RecordLine {
            WorkspaceTestWire.recordLine(
                seq: seq, eventSeq: seq, computer: 1, timeNs: Int64(seq) * 1_000_000_000,
                kind: kind,
                fields: fields ?? ["count": .object(["id": .int(5)]), "first": .uint(seq), "missing": .int(2)],
                outside: "recorder")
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
        let disk: [String: JSONValue] = ["count": .object(["id": .int(6), "n": .int(40)]), "reason": .string("paused_by_fault"), "block": .int(0)]
        #expect(listed([gap(4, "disk_gap", disk)], [fact("{\"count\":{\"id\":6,\"n\":40},\"reason\":\"paused_by_fault\",\"block\":0}")]) == [4])
        // What cannot be told apart is listed twice: a silence, which can come twice at one place, a
        // fact cut to fit, and one that names no count.
        #expect(listed([gap(4, "silence", ["count": .object(["id": .int(5)]), "after": .int(3)])], [fact("{\"count\":{\"id\":5},\"after\":3}")]) == [4, nil])
        #expect(listed([gap(4)], [fact("{\"count\":{\"id\":5},\"first\":4,\"miss")]) == [4, nil])
        #expect(listed([gap(4, "disk_gap", ["reason": .string("overflow")])], [fact("{\"reason\":\"overflow\"}")]) == [4, nil])
        // One held line accounts for one gap, the last that matches: facts come oldest first.
        let twice = DiffGapItem.of(lines: [gap(4)], receiptGaps: [fact(4), fact(9), fact(4)], computer: 1, pin: nil)
        #expect(twice.map(\.id) == ["line:computer(1):4", "receipt:0", "receipt:1"])
        // A gap a program inside reports is not one Ravine found.
        let said = WorkspaceTestWire.recordLine(
            seq: 5, eventSeq: 5, computer: 1, timeNs: 5, kind: "gap", is: .report,
            fields: ["missing": .int(3)], outside: "agent")
        #expect(DiffGapItem.of(lines: [said], receiptGaps: [], computer: 1, pin: nil).isEmpty)
        #expect(DiffGapItem.of(lines: [], receiptGaps: [fact("a")], computer: 1, pin: nil).map(\.text) == ["a"])
    }

    /// Each computer numbers its counts from one, and a fact does not say whose it is: across a fork a
    /// line of the fork can have the very fields of a gap of the computer it was forked from.
    @Test func aGapOfTheComputerForkedFromIsNotTakenForTheForks() {
        let line = WorkspaceTestWire.recordLine(
            seq: 3, eventSeq: 3, computer: 2, timeNs: 3_000_000_000, kind: "gap",
            fields: ["count": .object(["id": .int(3)]), "after": .int(0), "missing": .null, "cause": .string("source_died")], outside: "recorder")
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
            let segments = computers.enumerated().map {
                PresenterReceiptSegment(
                    computer: $1, name: "c\($1)", after: UInt64($0 * 10 + 1), through: UInt64($0 * 10 + 5), isCut: false)
            }
            return WorkspaceWindow.cut(segments)!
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
