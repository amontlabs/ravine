import AppKit
import RavineAppCore
@testable import RavineClient
import Testing
@testable import RavineAppUI

@Suite struct Wave3WorkspaceRecordV3Tests {
    @MainActor
    @Test func newestIsFirstAndSlicesKeepAncestralSequenceNumbersDistinct() async throws {
        let above = Wire.recordLine(
            seq: 2, history: Wire.historyHex(1), eventSeq: 2, computer: 9,
            timeNs: 1_764_000_000_123_000_000, kind: "host_reached", fields: ["host": "parent.example"])
        let lines = [above] + (1...3).map { WorkspaceReviewTests.recordLine($0) }
        let model = try #require(await RecorderModel.build(lines: lines, key: WorkspaceReviewTests.key(lines), version: 1))
        #expect(model.rows.map(\.id) == lines.map { RecordLineID(scope: $0.computer, seq: $0.seq) })
        #expect(model.row(atDisplay: 0).line.seq == 3)
        #expect(model.displayRow(RecordLineID(scope: .computer(9), seq: 2)) == 3)
        #expect(model.displayRow(seq: 2, preferredScope: .computer(1)) == 1)
        #expect(model.displayRow(seq: 2, preferredScope: .computer(9)) == 3)
        #expect(model.displayRow(seq: 2, preferredScope: .computer(99)) == 1)
        #expect(model.displayRow(seq: 5, preferredScope: .computer(1)) == nil)
    }

    @Test func prependsKeepTheTopOrOffsetTheViewportByExactlyTheInsertedHeight() {
        var viewport = LatestFirstViewport()
        #expect(viewport.prepend(3, originY: 224.5, inset: 0) == 308.5)
        #expect(viewport.pendingNewCount == 3)
        #expect(viewport.prepend(2, originY: 308.5, inset: 0) == 364.5)
        #expect(viewport.pendingNewCount == 5)
        #expect(viewport.prepend(4, originY: -2, inset: 6) == -6)
        #expect(viewport.pendingNewCount == 0)
        #expect(!LatestFirstViewport.isAtTop(originY: -1.5, inset: 6))
    }

    @MainActor
    @Test func liveScrollFlushesTheLatestSnapshotWithAllSurvivingRows() async throws {
        let lines = (1...8).map { WorkspaceReviewTests.recordLine($0) }
        func build(_ slice: Range<Int>, version: Int, after old: RecorderModel = .empty) async throws -> RecorderModel {
            let input = Array(lines[slice])
            return try #require(await RecorderModel.build(
                lines: input, key: WorkspaceReviewTests.key(input, version: UInt64(version)), version: version, reusing: old))
        }
        let shown = try await build(0..<4, version: 1)
        let first = try await build(1..<6, version: 2, after: shown)
        let last = try await build(2..<8, version: 3, after: first)
        var updates = LatestFirstUpdates<RecorderModel>()
        #expect(updates.receive(shown)?.version == 1)
        updates.beginScroll()
        #expect(updates.receive(first) == nil)
        #expect(updates.receive(last) == nil)
        let ended = updates.endScroll()
        let settled = try #require(ended)
        #expect(settled.revision.delta(from: shown.revision, oldCount: shown.rows.count, newCount: settled.rows.count)
                == .prepend(newCount: 4, evictedFromEnd: 2))
        #expect(settled.rows.indices.map { settled.row(atDisplay: $0).line.seq } == [8, 7, 6, 5, 4, 3])
        #expect(updates.endScroll() == nil)
        #expect(!updates.isLiveScrolling)
    }

    @MainActor
    @Test func rewrittenOverlapRequiresAFullReload() async throws {
        let lines = [WorkspaceReviewTests.recordLine(1), WorkspaceReviewTests.recordLine(2)]
        let old = try #require(await RecorderModel.build(lines: lines, key: WorkspaceReviewTests.key(lines), version: 1))
        let changed = [lines[0], WorkspaceReviewTests.recordLine(2, text: "changed"), WorkspaceReviewTests.recordLine(3)]
        let new = try #require(await RecorderModel.build(
            lines: changed, key: WorkspaceReviewTests.key(changed, version: 2), version: 2, reusing: old))
        #expect(new.revision.delta(from: old.revision, oldCount: old.rows.count, newCount: new.rows.count) == .fullReload)
    }

    /// Verifies that building a 50,000-line record model stays linear (no quadratic blowup) and
    /// indexed row lookups stay logarithmic even in unoptimized Debug (`-Onone`) builds on busy
    /// 3-vCPU CI runners where wall-clock scheduling pauses can stretch a ~100ms build to ~1-2s.
    @Test func fiftyThousandLinesBuildAndSearchStayLinearAndLogarithmic() async throws {
        let count = 50_000
        let hash = String(repeating: "0", count: 64)
        let template = try RecordLine.decode(line: """
        {"v":1,"seq":1,"prev":"\(hash)","time":"2026-12-07T10:00:00.000000000Z","computer":"c1","source":{"outside":"test"},"is":"fact","kind":"host_reached","host":"a.example"}
        """)
        let lines = (1...count).map { seq in
            RecordLine(
                v: template.v, seq: UInt64(seq), prev: hash, time: template.time, timeString: template.timeString,
                timeNs: template.timeNs, computer: template.computer, source: template.source, is: template.is,
                kind: template.kind, fields: template.fields,
                raw: "{\"v\":1,\"seq\":\(seq),\"prev\":\"\(hash)\",\"time\":\"\(template.timeString)\",\"computer\":\"c1\",\"source\":{\"outside\":\"test\"},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"a.example\"}",
                reading: template.reading)
        }
        let key = RecorderKey(
            count: lines.count, firstSeq: lines.first?.seq, lastSeq: lines.last?.seq, shown: lines.count,
            versions: [1], window: .live, pill: .all, search: "")
        let clock = ContinuousClock()
        let buildStarted = clock.now
        let model = try #require(await RecorderModel.build(lines: lines, key: key, version: 1))
        let buildElapsed = buildStarted.duration(to: clock.now)

        let probes: [UInt64] = [50_000, 49_999, 25_001, 25_000, 512, 1, 0, 50_001]
        let rows = probes.map { model.displayRow(RecordLineID(scope: .computer(1), seq: $0)) }
        #expect(rows == [0, 1, 24_999, 25_000, 49_488, 49_999, nil, nil])
        // An O(N^2) regression on 50,000 lines takes tens of seconds to minutes in Debug Swift.
        #expect(buildElapsed < .seconds(10), "Building 50,000-line record took \(buildElapsed)")

        // 1,000 binary-search probes take ~1-2ms; a linear-scan regression (50M steps) takes >10s.
        let searchStarted = clock.now
        var matched = 0
        for i in 0..<1_000 {
            let seq = UInt64((i * 49) % count + 1)
            if model.displayRow(RecordLineID(scope: .computer(1), seq: seq)) == count - Int(seq) {
                matched += 1
            }
        }
        let searchElapsed = searchStarted.duration(to: clock.now)
        #expect(matched == 1_000)
        #expect(searchElapsed < .seconds(2), "1,000 indexed lookups in 50,000 lines took \(searchElapsed)")
    }

    @MainActor
    @Test func failedVerificationMarksOnlyItsRecordAtAndAboveTheFailure() {
        let pin = VerifyPin(seq: 50, message: "Failed at seq 50", checkedLines: 60)
        let rows = [49, 50, 51].map { RecorderModel.DisplayRow(PresentedRecordLine(WorkspaceReviewTests.recordLine($0))) }
        #expect(rows.map { $0.isTampered(failedFrom: pin.seq, computerId: 1) } == [false, true, true])
        #expect(!rows[2].isTampered(failedFrom: pin.seq, computerId: 2))
        #expect(!rows[2].isTampered(failedFrom: nil, computerId: 1))
    }

    @MainActor
    @Test func physicalLensKeysWorkOnAZERTYAndRespectInputsAndPresentations() {
        let keys: [(UInt16, String, ComputerLens)] = [
            (18, "&", .record), (19, "é", .diff), (20, "\"", .network), (21, "'", .traffic),
        ]
        for (code, characters, lens) in keys {
            #expect(LensKeyMonitor.resolve(keyCode: code, characters: characters, modifiers: []) == .lens(lens))
            #expect(LensKeyMonitor.resolve(keyCode: code, characters: characters, modifiers: [.shift]) == .lens(lens))
            #expect(LensKeyMonitor.resolve(keyCode: code, characters: characters, modifiers: [], isTextFocused: true) == nil)
            #expect(LensKeyMonitor.resolve(keyCode: code, characters: characters, modifiers: [], isOverlayOpen: true) == nil)
            #expect(LensKeyMonitor.resolve(keyCode: code, characters: characters, modifiers: [], hasPresentation: true) == nil)
            for modifier: NSEvent.ModifierFlags in [.command, .control, .option] {
                #expect(LensKeyMonitor.resolve(keyCode: code, characters: characters, modifiers: modifier) == nil)
            }
        }
        #expect(LensKeyMonitor.resolve(keyCode: 11, characters: "B", modifiers: [.capsLock]) == .boundary)
        #expect(LensKeyMonitor.resolve(keyCode: 11, characters: "B", modifiers: [.shift]) == nil)
        #expect(LensKeyMonitor.resolve(keyCode: 9, characters: "v", modifiers: []) == nil)
        #expect(LensKeyMonitor.resolve(keyCode: 15, characters: "r", modifiers: []) == .receipt)
        #expect(LensKeyMonitor.resolve(keyCode: 17, characters: "t", modifiers: []) == .takeCheckpoint)
        #expect(LensKeyMonitor.resolve(keyCode: 17, characters: "T", modifiers: [.capsLock]) == .takeCheckpoint)
        #expect(LensKeyMonitor.resolve(keyCode: 17, characters: "T", modifiers: [.shift]) == nil)
        #expect(LensKeyMonitor.resolve(keyCode: 17, characters: "t", modifiers: [], isTextFocused: true) == nil)
        #expect(LensKeyMonitor.resolve(keyCode: 17, characters: "t", modifiers: [], isOverlayOpen: true) == nil)
        #expect(LensKeyMonitor.resolve(keyCode: 17, characters: "t", modifiers: [], hasPresentation: true) == nil)
        #expect(LensKeyMonitor.resolve(keyCode: 3, characters: "f", modifiers: []) == .focusFilter)
        #expect(LensKeyMonitor.resolve(keyCode: 3, characters: "F", modifiers: [.capsLock]) == .focusFilter)
        #expect(LensKeyMonitor.resolve(keyCode: 3, characters: "F", modifiers: [.shift]) == nil)
        #expect(LensKeyMonitor.resolve(keyCode: 3, characters: "f", modifiers: [.command]) == nil)
        #expect(LensKeyMonitor.resolve(keyCode: 3, characters: "f", modifiers: [], isTextFocused: true) == nil)
        #expect(LensKeyMonitor.resolve(keyCode: 5, characters: "g", modifiers: []) == .newest)
        #expect(LensKeyMonitor.resolve(keyCode: 38, characters: "j", modifiers: []) == .step(1))
        #expect(LensKeyMonitor.resolve(keyCode: 40, characters: "k", modifiers: []) == .step(-1))
        #expect(LensKeyMonitor.resolve(keyCode: 125, characters: nil, modifiers: [], isTableFocused: false) == .step(1))
        #expect(LensKeyMonitor.resolve(keyCode: 126, characters: nil, modifiers: [], isTableFocused: false) == .step(-1))
        #expect(LensKeyMonitor.resolve(keyCode: 125, characters: nil, modifiers: [], isTableFocused: true) == nil)
        #expect(LensKeyMonitor.resolve(keyCode: 126, characters: nil, modifiers: [], isTableFocused: true) == nil)
    }

    @MainActor
    @Test func anOpenDockHidesTheInspectorOnlyBelow1360Points() {
        #expect(ComputerWorkspaceView.suppressesInspector(width: 1359, dockOpen: true))
        #expect(!ComputerWorkspaceView.suppressesInspector(width: 1359, dockOpen: false))
        #expect(!ComputerWorkspaceView.suppressesInspector(width: 1360, dockOpen: true))
        #expect(!ComputerWorkspaceView.suppressesInspector(width: 0, dockOpen: true))
    }

    @MainActor
    @Test func recordEscapeUnwindsOverlayAndDockBeforeSelectionAndSearch() {
        #expect(RecorderEscapeAction.resolve(overlay: .panel(.jumpTo), dockOpen: false, hasSelection: true, hasSearch: true) == .shell)
        #expect(RecorderEscapeAction.resolve(overlay: .switcher, dockOpen: false, hasSelection: true, hasSearch: true) == .shell)
        #expect(RecorderEscapeAction.resolve(overlay: ShellOverlay.none, dockOpen: true, hasSelection: true, hasSearch: true) == .shell)
        #expect(RecorderEscapeAction.resolve(overlay: ShellOverlay.none, dockOpen: false, hasSelection: true, hasSearch: true) == .clearSelection)
        #expect(RecorderEscapeAction.resolve(overlay: ShellOverlay.none, dockOpen: false, hasSelection: false, hasSearch: true) == .clearSearch)
        #expect(RecorderEscapeAction.resolve(overlay: ShellOverlay.none, dockOpen: false, hasSelection: false, hasSearch: false) == .shell)
        #expect(RecorderEscapeAction.resolve(overlay: nil, dockOpen: false, hasSelection: true, hasSearch: false) == .clearSelection)

        final class OneRowSource: NSObject, NSTableViewDataSource {
            func numberOfRows(in tableView: NSTableView) -> Int { 1 }
        }
        let source = OneRowSource()
        let table = RecorderTableView()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("record")))
        table.dataSource = source
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        var escapes = 0
        table.onEscape = { escapes += 1 }
        table.escapeToShellFirst = true
        table.cancelOperation(nil)
        #expect(escapes == 1)
        #expect(table.selectedRow == 0)
    }

    @MainActor
    @Test func receiptShortcutResolvesNewestOwnCheckpointAndSkipsEmptyFork() {
        #expect(ComputerWorkspaceView.receiptShortcutSpan(ownCheckpoints: [], lastReceipt: nil) == nil)
        let own = [
            WorkspaceReviewTests.checkpoint(2, parent: 1),
            WorkspaceReviewTests.checkpoint(5, parent: 2),
        ]
        #expect(ComputerWorkspaceView.receiptShortcutSpan(ownCheckpoints: own, lastReceipt: nil) == ReceiptSpan(endingAt: 5))
        let previous = ReceiptSpan(from: 1, to: 2)
        #expect(ComputerWorkspaceView.receiptShortcutSpan(ownCheckpoints: own, lastReceipt: previous) == previous)
    }

    @MainActor
    @Test func consecutiveIdenticalRunsFoldAtThreeAndUnfoldWithBrackets() async throws {
        let baseNs: Int64 = 1_764_000_000_000_000_000
        let lines: [RecordLine] = [
            Wire.recordLine(
                seq: 1, history: Wire.historyHex(1), eventSeq: 1, computer: 1, timeNs: baseNs + 1_000_000_000,
                kind: "tool_call", fields: ["tool": "bash", "side": "request", "command": "ls"]),
            Wire.recordLine(
                seq: 2, history: Wire.historyHex(1), eventSeq: 2, computer: 1, timeNs: baseNs + 2_000_000_000,
                kind: "tool_call", fields: ["tool": "bash", "side": "request", "command": "ls"]),
            Wire.recordLine(
                seq: 3, history: Wire.historyHex(1), eventSeq: 3, computer: 1, timeNs: baseNs + 3_000_000_000,
                kind: "host_reached", fields: ["host": "api.anthropic.com:443", "bytes_out": 1_000, "bytes_in": 500]),
            Wire.recordLine(
                seq: 4, history: Wire.historyHex(1), eventSeq: 4, computer: 1, timeNs: baseNs + 4_000_000_000,
                kind: "host_reached", fields: ["host": "api.anthropic.com:443", "bytes_out": 2_000, "bytes_in": 1_500]),
            Wire.recordLine(
                seq: 5, history: Wire.historyHex(1), eventSeq: 5, computer: 1, timeNs: baseNs + 5_000_000_000,
                kind: "host_reached", fields: ["host": "api.anthropic.com:443", "bytes_out": 3_000, "bytes_in": 2_000]),
            Wire.recordLine(
                seq: 6, history: Wire.historyHex(1), eventSeq: 6, computer: 1, timeNs: baseNs + 6_000_000_000,
                kind: "file_change", fields: ["op": "write", "path": "src/main.swift", "size": 1_800]),
        ]
        let folded = try #require(await RecorderModel.build(lines: lines, key: WorkspaceReviewTests.key(lines), version: 1))
        // Newest first: [seq 6, folded(3..5), seq 2, seq 1]. A 2-line run must not fold.
        #expect(folded.entries.count == 4)
        guard case .line(let top, let topBracket, _, _) = folded.entries[0] else {
            Issue.record("expected single newest entry")
            return
        }
        #expect(top.id.seq == 6 && topBracket == nil)
        guard case .folded(let run) = folded.entries[1] else {
            Issue.record("expected ≥3 identical host_reached lines to fold")
            return
        }
        #expect(run.count == 3)
        #expect(run.oldest.id.seq == 3 && run.newest.id.seq == 5)
        #expect(run.aggregatedMetric == "↑ 6.0 KB ↓ 4.0 KB")
        let span = folded.selectionSpan(for: run.id, fallbackComputer: 1)
        #expect(span == SelectedRecordTimeSpan(computerId: 1, startNs: baseNs + 3_000_000_000, endNs: baseNs + 5_000_000_000))

        let unfoldKey = RecorderKey(
            count: lines.count, firstSeq: lines.first?.seq, lastSeq: lines.last?.seq, shown: lines.count,
            versions: [1], window: .live, pill: .all, search: "", unfoldedKeys: [run.foldKey])
        let unfolded = try #require(await RecorderModel.build(lines: lines, key: unfoldKey, version: 2, reusing: folded))
        #expect(unfolded.entries.count == 6)
        let brackets: [(UInt64, RecorderModel.FoldBracket?, String?, Int?)] = unfolded.entries[1...3].compactMap { entry in
            guard case .line(let row, let bracket, let fk, let count) = entry else { return nil }
            return (row.id.seq, bracket, fk, count)
        }
        #expect(brackets.count == 3)
        #expect(brackets[0] == (5, .top, run.foldKey, 3))
        #expect(brackets[1] == (4, .mid, run.foldKey, 3))
        #expect(brackets[2] == (3, .bot, run.foldKey, 3))
        #expect(unfolded.newestLineID(inFoldKey: run.foldKey)?.seq == 5)
        #expect(unfolded.entries.filter { if case .line(_, _, run.foldKey, _) = $0 { true } else { false } }.last?.primaryLineID?.seq == 3)
    }

    /// A date stands between two lines of different days, above the older ones. A run of equal lines ends
    /// at the change of day, and no key or click lands on the date.
    @MainActor
    @Test func aDateDividesTheLinesWhereTheDayChanges() async throws {
        let calendar = WorkbenchFormat.calendar()
        let midnight = try #require(calendar.date(from: DateComponents(year: 2025, month: 12, day: 4)))
        let midnightNs = Int64(midnight.timeIntervalSince1970) * 1_000_000_000
        func reached(_ seq: UInt64, _ secondsAfterMidnight: Int64) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: midnightNs + secondsAfterMidnight * 1_000_000_000,
                kind: "host_reached", fields: ["host": "api.anthropic.com:443", "bytes_out": 1, "bytes_in": 1])
        }
        let before = [reached(1, -4), reached(2, -3), reached(3, -1)]
        let lines = before + [reached(4, 0), reached(5, 1), reached(6, 2)]
        let same = try #require(await RecorderModel.build(lines: before, key: WorkspaceReviewTests.key(before), version: 1))
        #expect(same.entries.count == 1, "no date while the day does not change")

        let model = try #require(await RecorderModel.build(lines: lines, key: WorkspaceReviewTests.key(lines), version: 2, reusing: same))
        guard model.entries.count == 3, case .folded(let newer) = model.entries[0], case .day(_, let ns) = model.entries[1],
              case .folded(let older) = model.entries[2]
        else {
            Issue.record("expected the older day under its date")
            return
        }
        #expect(newer.oldest.id.seq == 4 && older.newest.id.seq == 3)
        #expect(WorkbenchFormat.day(ns: ns, nowNs: midnightNs) == "3 Dec")
        #expect(WorkbenchFormat.day(ns: ns, nowNs: midnightNs + 60 * 86_400_000_000_000) == "3 Dec 2025")
        #expect(model.entriesRevision.generation == same.entriesRevision.generation, "the lines held keep their place")
        #expect(model.line(from: older.id, by: -1) == newer.id && model.line(from: newer.id, by: 1) == older.id)
        #expect(!model.entries[1].holdsLine)
    }

    @MainActor
    @Test func crossForkSegmentsInsertHeadersAboveEachComputersSlice() async throws {
        let baseNs: Int64 = 1_764_000_000_000_000_000
        let lines: [RecordLine] = [
            Wire.recordLine(seq: 10, history: Wire.historyHex(1), eventSeq: 10, computer: 9, timeNs: baseNs + 1, kind: "file_change", fields: ["op": "write", "path": "a.rs"]),
            Wire.recordLine(seq: 11, history: Wire.historyHex(1), eventSeq: 11, computer: 9, timeNs: baseNs + 2, kind: "file_change", fields: ["op": "write", "path": "b.rs"]),
            Wire.recordLine(seq: 1, history: Wire.historyHex(1), eventSeq: 12, computer: 1, timeNs: baseNs + 3, kind: "file_change", fields: ["op": "write", "path": "c.rs"]),
            Wire.recordLine(seq: 2, history: Wire.historyHex(1), eventSeq: 13, computer: 1, timeNs: baseNs + 4, kind: "file_change", fields: ["op": "write", "path": "d.rs"]),
        ]
        let segments = [
            RecorderSegmentMeta(scope: .computer(9), computerName: "dev-box", spanDetail: "from start → #13"),
            RecorderSegmentMeta(scope: .computer(1), computerName: "fix-auth", spanDetail: "from fork at #13 → #15"),
        ]
        let key = RecorderKey(
            count: lines.count, firstSeq: lines.first?.seq, lastSeq: lines.last?.seq, shown: lines.count,
            versions: [1], window: .live, pill: .all, search: "", segments: segments)
        let model = try #require(await RecorderModel.build(lines: lines, key: key, version: 1))
        #expect(model.entries.count == 6)
        guard case .segment(_, let childName, let childDetail) = model.entries[0],
              case .segment(_, let parentName, let parentDetail) = model.entries[3]
        else {
            Issue.record("expected cross-fork segment headers above each computer's slice")
            return
        }
        #expect(childName == "fix-auth" && childDetail == "from fork at #13 → #15")
        #expect(parentName == "dev-box" && parentDetail == "from start → #13")
        #expect(model.entries[1].primaryLineID == RecordLineID(scope: .computer(1), seq: 2))
        #expect(model.entries[4].primaryLineID == RecordLineID(scope: .computer(9), seq: 11))
    }

    @Test func workbenchFormatNumbersBytesMetricsAndFoldKeys() {
        #expect(WorkbenchFormat.number(2_333) == "2\u{202F}333")
        #expect(WorkbenchFormat.number(42) == "42")
        #expect(WorkbenchFormat.bytes(512) == "512 B")
        #expect(WorkbenchFormat.bytes(1_800) == "1.8 KB")
        #expect(WorkbenchFormat.bytes(47_000) == "47 KB")
        #expect(WorkbenchFormat.bytes(3_300_000) == "3.3 MB")
        #expect(WorkbenchFormat.tokens(950) == "950")
        #expect(WorkbenchFormat.tokens(28_100) == "28.1k")
        #expect(WorkbenchFormat.durationMs(162) == "162 ms")
        #expect(WorkbenchFormat.durationMs(8_200) == "8.2 s")

        let modelReply = Wire.recordLine(
            seq: 1, history: Wire.historyHex(1), eventSeq: 1, computer: 1, timeNs: 1, kind: "model_call",
            fields: ["side": "reply", "tokens_in": 28_100, "tokens_out": 1_900, "ms": 8_200])
        #expect(WorkbenchFormat.recordMetric(for: modelReply) == "28.1k in · 1.9k out · 8.2 s")
        #expect(WorkbenchFormat.foldKey(for: modelReply) == nil)

        let toolReply = Wire.recordLine(
            seq: 2, history: Wire.historyHex(1), eventSeq: 2, computer: 1, timeNs: 2, kind: "tool_call",
            fields: ["side": "reply", "tool": "edit", "path": "a.rs", "ms": 162])
        #expect(WorkbenchFormat.recordMetric(for: toolReply) == "162 ms")
        #expect(WorkbenchFormat.foldKey(for: toolReply) == "t|edit|reply|a.rs")

        let hostAllowed = Wire.recordLine(
            seq: 3, history: Wire.historyHex(1), eventSeq: 3, computer: 1, timeNs: 3, kind: "host_reached",
            fields: ["host": "api.anthropic.com:443", "bytes_out": 47_000, "bytes_in": 7_400])
        #expect(WorkbenchFormat.recordMetric(for: hostAllowed) == "↑ 47 KB ↓ 7.4 KB")
        #expect(WorkbenchFormat.foldKey(for: hostAllowed) == "h|api.anthropic.com:443|false")

        let hostRefused = Wire.recordLine(
            seq: 4, history: Wire.historyHex(1), eventSeq: 4, computer: 1, timeNs: 4, kind: "host_reached",
            fields: ["host": "evil.example:443", "denied": true, "bytes_out": 100])
        #expect(WorkbenchFormat.recordMetric(for: hostRefused) == "")
        #expect(WorkbenchFormat.foldKey(for: hostRefused) == "h|evil.example:443|true")

        let reportLine = Wire.recordLine(
            seq: 5, history: Wire.historyHex(1), eventSeq: 5, computer: 1, timeNs: 5, kind: "host_reached",
            is: "report", fields: ["host": "api.anthropic.com:443"], outside: "agent")
        // Reports fold only in their own `r|` namespace and can never fold with a fact of the same kind.
        #expect(WorkbenchFormat.foldKey(for: reportLine) == "r|report")
        #expect(WorkbenchFormat.foldKey(for: reportLine) != WorkbenchFormat.foldKey(for: hostAllowed))
    }

    /// A count no whole number of 64 bits holds is no count, and a fraction counts its whole part.
    @Test func aCountTooLargeToHoldIsNoCount() {
        let huge = Wire.recordLine(
            seq: 1, history: Wire.historyHex(1), eventSeq: 1, computer: 1, timeNs: 1, kind: "host_reached",
            fields: ["host": "api.example.com:443", "bytes_out": 1e30, "bytes_in": 900.5])
        #expect(huge.fields["bytes_out"] == .double(1e30))
        #expect(WorkbenchFormat.recordMetric(for: huge) == "↓ 900 B")
    }

    @Test func computerAddedWithNullParentCheckpointFormatsAsSetUpNotForkedNull() {
        let added = Wire.recordLine(
            seq: 1, history: Wire.historyHex(1), eventSeq: 1, computer: 1, timeNs: 1, kind: "computer_added",
            fields: ["name": "fix-auth", "parent_checkpoint": NSNull()])
        #expect(WorkbenchRecordFormatter.controlText(added) == "Set up fix-auth")

        let forked = Wire.recordLine(
            seq: 2, history: Wire.historyHex(1), eventSeq: 2, computer: 2, timeNs: 2, kind: "computer_added",
            fields: ["name": "try-b", "parent_checkpoint": 13])
        #expect(WorkbenchRecordFormatter.controlText(forked) == "Forked try-b at #13")

        let opStart = Wire.recordLine(
            seq: 3, history: Wire.historyHex(1), eventSeq: 3, computer: 1, timeNs: 3, kind: "operation_started",
            fields: ["op": 2, "operation_kind": "start"])
        #expect(WorkbenchRecordFormatter.controlText(opStart) == "Started start #2")

        let opDone = Wire.recordLine(
            seq: 4, history: Wire.historyHex(1), eventSeq: 4, computer: 1, timeNs: 4, kind: "operation_finished",
            fields: ["op": 2, "outcome": ["kind": "done"]])
        #expect(WorkbenchRecordFormatter.controlText(opDone) == "Operation #2 finished")
    }

    /// The mark of a checkpoint's moment, which each source of a computer's helper writes, is a word
    /// of Ravine's to itself: the record shown leaves it out, and the raw log the app holds keeps it.
    @MainActor
    @Test func marksOfMomentsAreNotShown() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer()
        func line(_ seq: UInt64, kind: String, _ fields: [String: Any], outside: String? = "disk_tap", inside: String? = nil) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: c, timeNs: Int64(seq) * 1_000_000_000,
                kind: kind, is: inside == nil ? "fact" : "report", fields: fields, outside: outside, inside: inside)
        }
        let mark: [String: Any] = ["control": "checkpoint_moment", "since": 3]
        h.engine.locked {
            h.engine.extraRecordLines[c] = [
                line(10_000, kind: "file_change", ["op": "create", "path": "/a", "since": 2]),
                line(10_001, kind: "control", mark),
                // The same words from another source are that source's own.
                line(10_002, kind: "control", mark, outside: "test"),
                line(10_003, kind: "control", mark, outside: "boundary"),
                line(10_004, kind: "control", mark, outside: nil, inside: "kernel_ring"),
                line(10_005, kind: "control", mark, outside: nil, inside: "cli_report"),
            ]
        }
        await h.store.loadRecords(computer: c)
        #expect(h.store.recordsByComputer[c]?.value?.lines.map(\.seq).filter { $0 >= 10_000 } == [10_000, 10_001, 10_002, 10_003, 10_004, 10_005])
        let span = WorkspaceScoping.span(store: h.store, computer: c, scope: .live)
        #expect(span.receiptLines.map(\.seq).filter { $0 >= 10_000 } == [10_000, 10_002])
        #expect(span.lines.map(\.seq).filter { $0 >= 10_000 } == [10_000, 10_002])
    }

    /// The counts of the lenses not on screen follow the record: a read that finds no new line
    /// keeps them, a line that lands is counted, and a receipt counts its own lines only.
    @MainActor
    @Test func lensCountsFollowTheRecord() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer()
        func line(_ seq: UInt64, kind: String, _ fields: [String: Any]) -> RecordLine {
            Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: c, timeNs: Int64(seq) * 1_000_000_000,
                kind: kind, fields: fields, outside: "test")
        }
        let cache = WorkspaceLensCountCache()
        func counts() -> LensCounts {
            cache.counts(
                store: h.store, computerId: c, scope: .live,
                span: WorkspaceScoping.span(store: h.store, computer: c, scope: .live))
        }
        h.engine.locked {
            h.engine.extraRecordLines[c] = [
                line(10_000, kind: "host_reached", ["host": "a.example:443"]),
                line(10_001, kind: "model_call", ["side": "request"]),
            ]
        }
        #expect(await h.store.loadRecords(computer: c))
        let first = counts()
        #expect(first.network == 1 && first.traffic == 1)
        #expect(await h.store.loadRecords(computer: c))
        #expect(counts() == first)
        h.engine.locked { h.engine.extraRecordLines[c]?.append(line(10_002, kind: "host_reached", ["host": "b.example:443"])) }
        #expect(await h.store.loadRecords(computer: c))
        #expect(counts().network == 2 && counts().record == first.record + 1)
        await h.stop()
    }
}
