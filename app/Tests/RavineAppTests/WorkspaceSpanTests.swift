import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// What the lenses show of a record longer than the app holds.
@MainActor
@Suite struct WorkspaceSpanTests {
    private static let base: Int64 = 1_764_000_000_000_000_000

    private static func line(
        _ seq: UInt64, _ c: UInt64, _ kind: String, _ fields: [String: Any], outside: String? = nil
    ) -> RecordLine {
        Wire.recordLine(
            seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: c, timeNs: base + Int64(seq) * 1_000_000, kind: kind,
            fields: fields.merging(["computer_id": c]) { own, _ in own }, outside: outside)
    }

    private static func checkpoint(_ seq: UInt64, _ c: UInt64, _ id: UInt64, parent: UInt64?, taken: Bool = true) -> RecordLine {
        line(seq, c, "computer_checkpoint", ["checkpoint": id, "parent": Wire.null(parent), "taken": taken])
    }

    /// #1 at line 1,001; 12,001 lines that went wrong, one of them a host reached; #2, saved by the
    /// restore; the restore to #1 at line 13,004; 300 files; #3 at line 13,305. The app holds the
    /// newest 10,000, not the line of #1.
    private func afterARestore() async throws -> (h: Harness, computer: UInt64) {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        var lines = [Self.checkpoint(1001, c, 1, parent: nil)]
        for seq in UInt64(1002)...13_002 {
            lines.append(seq == 10_000
                ? Self.line(seq, c, "host_reached", ["host": "wrong.example", "id": 1, "way": "ended"], outside: "boundary")
                : Self.line(seq, c, "file_change", ["op": "create", "path": "/wrong/\(seq)"], outside: "disk_tap"))
        }
        lines += [Self.checkpoint(13_003, c, 2, parent: 1), Self.checkpoint(13_004, c, 1, parent: 2, taken: false)]
        for seq in UInt64(13_005)...13_304 {
            lines.append(Self.line(seq, c, "file_change", ["op": "create", "path": "/right/\(seq)"], outside: "disk_tap"))
        }
        lines.append(Self.checkpoint(13_305, c, 3, parent: 1))
        await show(lines, checkpoints: [(1, nil, 1001), (2, 1, 13_003), (3, 1, 13_305)], of: c, in: h)
        return (h, c)
    }

    private func show(_ lines: [RecordLine], checkpoints: [(UInt64, UInt64?, Int64)], of c: UInt64, in h: Harness) async {
        h.engine.locked {
            h.engine.extraRecordLines[c] = lines
            h.engine.checkpoints[c] = checkpoints.map {
                FakeEngine.Checkpoint(id: $0.0, parent: $0.1, createdAtNs: Self.base + $0.2 * 1_000_000)
            }
        }
        #expect(await h.store.loadRecords(computer: c, full: true))
        _ = await h.store.loadCheckpoints(computer: c)
    }

    /// The first and the last line of a span, and how many it has.
    private static func ends(_ span: WorkspaceSpan) -> [UInt64] {
        [span.receiptLines.first?.seq ?? 0, span.receiptLines.last?.seq ?? 0, UInt64(span.receiptLines.count)]
    }

    /// What a restore threw away is not in the receipt that goes on from it, though the line of the
    /// receipt's start is older than those held.
    @Test func aReceiptAfterARestoreHoldsNoLineOfTheBranchLeft() async throws {
        let (h, c) = try await afterARestore()
        for receipt in [ReceiptSpan(from: 1, to: 3), ReceiptSpan(endingAt: 3)] {
            let span = WorkspaceScoping.span(store: h.store, computer: c, scope: .receipt(receipt))
            #expect(Self.ends(span) == [13_004, 13_305, 302])
            #expect(!span.isCut)
        }
        // One more checkpoint before #1: its lines are older than those held, which is said.
        h.engine.locked {
            h.engine.checkpoints[c]!.insert(.init(id: 9, parent: nil, createdAtNs: Self.base), at: 0)
            h.engine.checkpoints[c]![1] = .init(id: 1, parent: 9, createdAtNs: Self.base + 1_001_000_000)
        }
        _ = await h.store.loadCheckpoints(computer: c)
        let longer = WorkspaceScoping.span(store: h.store, computer: c, scope: .receipt(ReceiptSpan(from: 9, to: 3)))
        #expect(longer.isCut)
        #expect(Self.ends(longer) == [13_004, 13_305, 302])
        await h.stop()
    }

    /// The aperture of a receipt counts the lines the lens beside it shows, and one whose lines are
    /// not all held does not say that there are none.
    @Test func theApertureCountsWhatTheLensShows() async throws {
        let (h, c) = try await afterARestore()
        let row = try #require(h.store.projection?.computer(c))
        func aperture(_ from: UInt64, _ to: UInt64) -> ApertureModel {
            SpineAperture.model(store: h.store, computer: row, scope: .receipt(ReceiptSpan(from: from, to: to)))
        }
        #expect(aperture(1, 3).fileCount == 300)
        #expect(aperture(1, 3).hostCount == 0)
        let long = aperture(1, 2)
        let lens = WorkspaceScoping.span(store: h.store, computer: c, scope: .receipt(ReceiptSpan(from: 1, to: 2)))
        #expect(lens.receiptLines.count > 9_000 && lens.isCut)
        #expect(long.fileCount == lens.receiptLines.count { $0.kind == .fileChange } && long.hostCount == 1)
        await h.stop()
    }

    /// A record that cannot be read again goes on: every total over it is then a lower bound, in each lens.
    @Test func aRecordThatCannotBeReadAgainIsNotWhole() throws {
        func span(_ window: WorkspaceWindow, error: RavineError?) -> WorkspaceSpan {
            let log = RecordLog(lines: [Self.line(1, 1, "host_reached", ["host": "a.example"], outside: "boundary")])
            let state = error.map { LoadState(answer: .failed($0, kept: log)) } ?? LoadState(value: log)
            return WorkspaceSpan(
                window: window, lines: [], receiptLines: [], state: state, isCut: false, gapCount: 0, receiptLeftOut: nil,
                isConnected: true, receiptKey: nil, boundsComputers: [1], boundsProblem: nil)
        }
        let damaged = RavineError.failed(.logDamaged, message: "log_damaged")
        #expect(SpanWholeness(span(.live, error: damaged)).count(3) == "≥3")
        #expect(SpanWholenessBadge.help(for: SpanWholeness(span(.live, error: damaged))) == "Partial total: the record could not be read again")
        #expect(SpanWholeness(span(.live, error: nil)).count(3) == "3")
        #expect(SpanWholeness(span(.seq(after: nil, through: 1), error: damaged)).count(3) == "3", "it ends at a line held")
    }

    /// A receipt that begins on the computer this one was forked from holds lines of it: while its record is
    /// not read, the lines shown are not said to be all.
    @Test func aReceiptSaysThatTheRecordAboveIsNotRead() async throws {
        let h = Harness()
        try await h.start()
        let main = try await h.setUpComputer("main")
        h.engine.autoFinish = true
        await h.store.submitAnswered(.createCheckpoint(computer: main))
        await h.store.submitAnswered(.createCheckpoint(computer: main))
        _ = await h.store.loadCheckpoints(computer: main)
        let taken = (h.store.checkpointsByComputer[main]?.value ?? []).map(\.id).sorted()
        await h.store.submitAnswered(.fork(computer: main, checkpoint: taken[1], name: "fork"))
        try await h.converge("fork")
        let fork = try #require(h.store.projection?.computers.first { $0.name == "fork" }?.id)
        await h.store.submitAnswered(.createCheckpoint(computer: fork))
        try await h.converge("checkpoint")
        _ = await h.store.loadCheckpoints(computer: fork)
        let last = try #require(h.store.checkpointsByComputer[fork]?.value?.last?.id)
        // The app starts again, and only the fork's record can be read.
        await h.stop()
        h.engine.locked { h.engine.failComputerRecords = true }
        let next = Harness(engine: h.engine)
        try await next.start()
        try await next.eventually("records failed") { [main, fork].allSatisfy { next.store.recordsByComputer[$0]?.error != nil } }
        h.engine.locked { h.engine.failComputerRecords = false }
        #expect(await next.store.loadRecords(computer: fork, full: true))
        for c in [main, fork] { _ = await next.store.loadCheckpoints(computer: c) }
        let span = { WorkspaceScoping.span(store: next.store, computer: fork, scope: .receipt(ReceiptSpan(from: taken[0], to: last))) }
        #expect(span().isRead && span().notRead == main)
        #expect(SpanWholeness(span()).count(3) == "≥3" && SpanWholenessBadge.of(SpanWholeness(span())) == .partial)
        #expect(await next.store.loadRecords(computer: main, full: true))
        #expect(span().notRead == nil && span().window.ancestors.map(\.computer) == [main])
        #expect(!SpanWholeness(span()).mayLackLines)
        await next.stop()
    }

    /// A lane of Overview begins when its computer did: as lines of a long record are let go it neither
    /// moves nor changes places with another.
    @Test func aLaneKeepsItsStartAsLinesAreLetGo() async throws {
        let h = Harness()
        try await h.start()
        let old = try await h.setUpComputer("old"), new = try await h.setUpComputer("new")
        func files(_ c: UInt64, _ seqs: ClosedRange<UInt64>) -> [RecordLine] {
            seqs.map { Self.line($0, c, "file_change", ["op": "write", "path": "/f\($0)"], outside: "disk_tap") }
        }
        await show(files(old, 1001...1010), checkpoints: [], of: old, in: h)
        await show(files(new, 2001...2010), checkpoints: [], of: new, in: h)
        func lanes() -> [OverviewWorkbenchModel.Lane] { OverviewWorkbenchModel.build(store: h.store, nowNs: Self.base + 20_000_000_000).lanes }
        let before = lanes()
        #expect(before.map(\.computerId) == [old, new])
        h.engine.locked { h.engine.extraRecordLines[old]! += files(old, 3001...14_000) }
        #expect(await h.store.loadRecords(computer: old))
        #expect(h.store.recordsByComputer[old]?.value?.isTruncated == true)
        #expect(lanes().map(\.computerId) == [old, new])
        #expect(lanes().map(\.startNs) == before.map(\.startNs))
        await h.stop()
    }

    /// Verify reads the whole record, however little of it the app holds.
    @Test func verifyingCountsTheLinesOfTheRecord() async throws {
        let (h, c) = try await afterARestore()
        #expect(SpineMorePopover.verifying(h.store.feed(c).log) == "Verifying \(WorkbenchFormat.number(13_305)) lines…")
        #expect(SpineMorePopover.verifying(RecordLog()) == "Verifying…")
        await h.stop()
    }

    /// A tab counts the lines held, which are not all of a long record: it says that there are more.
    @Test func aTabOfALongRecordSaysThatThereIsMore() async throws {
        let (h, c) = try await afterARestore()
        let span = WorkspaceScoping.span(store: h.store, computer: c, scope: .live)
        let counts = WorkspaceLensCountCache().counts(store: h.store, computerId: c, scope: .live, span: span)
        func tab(_ lens: ComputerLens, _ whole: SpanWholeness) -> String? { WorkspaceLensBar.count(lens, of: counts, whole: whole) }
        #expect(tab(.record, SpanWholeness(span)) == "≥\(WorkbenchFormat.number(10_000))")
        #expect(tab(.network, SpanWholeness(span)) == "≥1" && tab(.traffic, SpanWholeness(span)) == "0")
        #expect(tab(.diff, SpanWholeness(span)) == "300")
        #expect(tab(.record, SpanWholeness()) == WorkbenchFormat.number(10_000))
        await h.stop()
    }

    /// Live, the tab of the Diff lens counts the files between the two checkpoints it compares, not
    /// every file of the record.
    @Test func theDiffTabCountsWhatDiffLists() async throws {
        let (h, c) = try await afterARestore()
        let counts = WorkspaceLensCountCache().counts(
            store: h.store, computerId: c, scope: .live, span: WorkspaceScoping.span(store: h.store, computer: c, scope: .live))
        #expect(counts.diff == 300)
        await h.stop()
    }
}
