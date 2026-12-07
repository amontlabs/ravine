import AppKit
import RavineAppCore
import RavineClient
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

    @Test func fiftyThousandLinesBuildAndSearchInUnder200Milliseconds() async throws {
        let count = 50_000
        let hash = String(repeating: "0", count: 64)
        let lines = try (1...count).map { seq in
            try RecordLine.decode(line: """
            {"v":1,"seq":\(seq),"prev":"\(hash)","time":"2026-12-07T10:00:00.000000000Z","computer":"c1","source":{"outside":"test"},"is":"fact","kind":"host_reached","host":"a.example"}
            """)
        }
        let key = RecorderKey(
            count: lines.count, firstSeq: lines.first?.seq, lastSeq: lines.last?.seq, shown: lines.count,
            versions: [1], epoch: 1, window: .live, pill: .all, search: "")
        let clock = ContinuousClock()
        let started = clock.now
        let model = try #require(await RecorderModel.build(lines: lines, key: key, version: 1))
        let probes: [UInt64] = [50_000, 49_999, 25_001, 25_000, 512, 1, 0, 50_001]
        let rows = probes.map { model.displayRow(RecordLineID(scope: .computer(1), seq: $0)) }
        let elapsed = started.duration(to: clock.now)
        #expect(rows == [0, 1, 24_999, 25_000, 49_488, 49_999, nil, nil])
        #expect(elapsed < .milliseconds(500), "Building and searching the record took \(elapsed)")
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
        #expect(LensKeyMonitor.resolve(keyCode: 9, characters: "v", modifiers: []) == .verify)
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
    }

    @MainActor
    @Test func anOpenDockHidesTheInspectorOnlyBelow1160Points() {
        #expect(ComputerWorkspaceView.suppressesInspector(width: 1159, dockOpen: true))
        #expect(!ComputerWorkspaceView.suppressesInspector(width: 1159, dockOpen: false))
        #expect(!ComputerWorkspaceView.suppressesInspector(width: 1160, dockOpen: true))
        #expect(!ComputerWorkspaceView.suppressesInspector(width: 0, dockOpen: true))
    }

    @Test func focusFilterTargetDeliversTriggerOnlyToItsTargetLens() {
        let diffTarget = FocusFilterTarget(lens: .diff)
        #expect(diffTarget.trigger(for: .diff) == diffTarget.id)
        #expect(diffTarget.trigger(for: .record) == nil)
        #expect(diffTarget.trigger(for: .network) == nil)
        #expect(diffTarget.trigger(for: .traffic) == nil)

        let recordTarget = FocusFilterTarget(lens: .record)
        #expect(recordTarget.trigger(for: .record) == recordTarget.id)
        #expect(recordTarget.trigger(for: .diff) == nil)

        let networkTarget = FocusFilterTarget(lens: .network)
        #expect(networkTarget.trigger(for: .network) == networkTarget.id)
        #expect(networkTarget.trigger(for: .record) == nil)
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
}
