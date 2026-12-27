import Foundation
@testable import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// What the lenses show of a record longer than the app holds.
@MainActor
@Suite struct WorkspaceSpanTests {
    private static let base: Int64 = 1_764_000_000_000_000_000

    private static func line(
        _ seq: UInt64, _ c: UInt64, _ kind: String, _ fields: [String: JSONValue], outside: String? = nil
    ) -> RecordLine {
        WorkspaceTestWire.recordLine(
            seq: seq, eventSeq: seq, computer: c, timeNs: base + Int64(seq) * 1_000_000, kind: kind,
            fields: fields.merging(["computer_id": .uint(c)]) { own, _ in own }, outside: outside)
    }

    private static func checkpoint(_ seq: UInt64, _ c: UInt64, _ id: UInt64, parent: UInt64?, taken: Bool = true) -> RecordLine {
        line(seq, c, "computer_checkpoint", [
            "checkpoint": .uint(id), "parent": parent.map(JSONValue.uint) ?? .null, "taken": .bool(taken),
        ])
    }

    /// Computer 1 after a restore: #1 -> branch thrown away (including host `wrong.example` and 9,697 files)
    /// -> #2 -> restore to #1 at seq 13,004 -> 300 right files -> #3 at seq 13,305.
    private func afterARestore() throws -> (h: PresenterHarness, computer: UInt64) {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", state: .running, lastCheckpoint: 3)]))
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 1, createdAtNs: Self.base + 1_001_000_000, parent: nil),
            PresenterTestWire.checkpointRow(id: 2, createdAtNs: Self.base + 13_003_000_000, parent: 1),
            PresenterTestWire.checkpointRow(id: 3, createdAtNs: Self.base + 13_305_000_000, parent: 1),
        ], computer: c)

        let rightBranch: [RecordLine] =
            [Self.checkpoint(13_004, c, 1, parent: 2, taken: false)]
            + (UInt64(13_005)...13_304).map { Self.line($0, c, "file_change", ["op": .string("create"), "path": .string("/right/\($0)")], outside: "disk_tap") }
            + [Self.checkpoint(13_305, c, 3, parent: 1)]

        // Representative live slice: truncated window holding 10,000 lines including host `wrong.example` and the right branch.
        var liveLines: [RecordLine] = []
        liveLines.reserveCapacity(10_000)
        for seq in UInt64(3_306)...13_002 {
            liveLines.append(seq == 10_000
                ? Self.line(seq, c, "host_reached", ["host": .string("wrong.example"), "id": .int(1), "way": .string("ended")], outside: "boundary")
                : Self.line(seq, c, "file_change", ["op": .string("create"), "path": .string("/wrong/\(seq)")], outside: "disk_tap"))
        }
        liveLines.append(Self.checkpoint(13_003, c, 2, parent: 1))
        liveLines += rightBranch

        let wrongBranch = liveLines.filter { $0.seq <= 13_003 }
        WorkspaceTestWire.stageLines(liveLines, computer: c, in: h.backend, mayLackLines: true, firstNs: Self.base + 1_001_000_000)

        let rightRowsNewest = rightBranch.reversed().map { WorkspaceTestWire.presenterRow(from: $0, rowComputer: c) }
        let wrongRowsNewest = wrongBranch.reversed().map { WorkspaceTestWire.presenterRow(from: $0, rowComputer: c) }
        let rightPage = WorkspaceTestWire.receiptPage(
            rows: rightRowsNewest,
            status: .cut,
            segments: [PresenterTestWire.receiptSegment(computer: c, name: "web", after: 13_003, through: 13_305, isCut: false)])
        let wrongPage = WorkspaceTestWire.receiptPage(
            rows: wrongRowsNewest,
            status: .cut,
            segments: [PresenterTestWire.receiptSegment(computer: c, name: "web", after: 0, through: 13_003, isCut: true)],
            mayLackLines: true)
        let longerPage = WorkspaceTestWire.receiptPage(
            rows: rightRowsNewest,
            status: .cut,
            segments: [PresenterTestWire.receiptSegment(computer: c, name: "web", after: 0, through: 13_305, isCut: true)],
            mayLackLines: true)

        var rightCounts = Array(repeating: 0, count: 8)
        rightCounts[Int(ApertureKind.file.rawValue)] = 300
        var wrongCounts = Array(repeating: 0, count: 8)
        wrongCounts[Int(ApertureKind.file.rawValue)] = wrongBranch.count { $0.kind == .fileChange }
        wrongCounts[Int(ApertureKind.host.rawValue)] = 1

        h.backend.modifyRecord(computer: c) { r in
            r.receiptPages[.init(from: 1, to: 3)] = rightPage
            r.receiptPages[.init(from: 0, to: 3)] = rightPage
            r.receiptPages[.init(from: 1, to: 2)] = wrongPage
            r.receiptPages[.init(from: 9, to: 3)] = longerPage
            r.receiptApertures[.init(from: 1, to: 3)] = (
                PresenterStratumCounts(ofKind: rightCounts, total: 300, overflow: 288, isIdle: false, hasGap: false),
                [])
            r.receiptApertures[.init(from: 1, to: 2)] = (
                PresenterStratumCounts(ofKind: wrongCounts, total: wrongCounts.reduce(0, +), overflow: 0, isIdle: false, hasGap: false),
                [])
        }
        h.sync()
        return (h, c)
    }

    /// The first and the last line of a span, and how many it has.
    private static func ends(_ span: WorkspaceSpan) -> [UInt64] {
        [span.receiptLines.first?.seq ?? 0, span.receiptLines.last?.seq ?? 0, UInt64(span.receiptLines.count)]
    }

    /// What a restore threw away is not in the receipt that goes on from it, though the line of the
    /// receipt's start is older than those held.
    @Test func aReceiptAfterARestoreHoldsNoLineOfTheBranchLeft() async throws {
        let (h, c) = try afterARestore()
        defer { Task { await h.close() } }
        for receipt in [ReceiptSpan(from: 1, to: 3), ReceiptSpan(endingAt: 3)] {
            let span = WorkspaceScoping.span(bridge: h.bridge, computer: c, scope: .receipt(receipt))
            #expect(Self.ends(span) == [13_004, 13_305, 302])
            #expect(!span.isCut)
        }
        // One more checkpoint before #1: its lines are older than those held, which is said.
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 9, createdAtNs: Self.base, parent: nil),
            PresenterTestWire.checkpointRow(id: 1, createdAtNs: Self.base + 1_001_000_000, parent: 9),
            PresenterTestWire.checkpointRow(id: 2, createdAtNs: Self.base + 13_003_000_000, parent: 1),
            PresenterTestWire.checkpointRow(id: 3, createdAtNs: Self.base + 13_305_000_000, parent: 1),
        ], computer: c)
        h.sync()
        let longer = WorkspaceScoping.span(bridge: h.bridge, computer: c, scope: .receipt(ReceiptSpan(from: 9, to: 3)))
        #expect(longer.isCut)
        #expect(Self.ends(longer) == [13_004, 13_305, 302])
    }

    /// The aperture of a receipt counts the lines the lens beside it shows, and one whose lines are
    /// not all held does not say that there are none.
    @Test func theApertureCountsWhatTheLensShows() async throws {
        let (h, c) = try afterARestore()
        defer { Task { await h.close() } }
        let row = try #require(h.bridge.projection?.computer(c))
        func aperture(_ from: UInt64, _ to: UInt64) -> ApertureModel {
            let span = WorkspaceScoping.span(bridge: h.bridge, computer: c, scope: .receipt(ReceiptSpan(from: from, to: to)))
            return SpineAperture.model(
                bridge: h.bridge, computer: row, scope: .receipt(ReceiptSpan(from: from, to: to)),
                wholenessText: SpineAperture.wholenessText(of: span))
        }
        #expect(aperture(1, 3).fileCount == 300)
        #expect(aperture(1, 3).hostCount == 0)
        let long = aperture(1, 2)
        let lens = WorkspaceScoping.span(bridge: h.bridge, computer: c, scope: .receipt(ReceiptSpan(from: 1, to: 2)))
        #expect(lens.receiptLines.count > 9_000 && lens.isCut)
        #expect(long.fileCount == lens.receiptLines.count { $0.kind == .fileChange } && long.hostCount == 1)
    }

    /// A record that cannot be read again goes on: every total over it is then a lower bound, in each lens.
    @Test func aRecordThatCannotBeReadAgainIsNotWhole() throws {
        func span(_ window: WorkspaceWindow, error: RavineError?) -> WorkspaceSpan {
            WorkspaceSpan(
                window: window, lines: [], receiptLines: [], isRead: true, recordError: error, recordUnsupportedReason: nil,
                isCut: false, gapCount: 0, receiptLeftOut: nil, isConnected: true, receiptKey: nil, boundsComputers: [1],
                boundsProblem: nil)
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
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let main: UInt64 = 1, fork: UInt64 = 2
        h.stageProjection(PresenterTestWire.projection(computers: [
            PresenterTestWire.computerRow(id: main, name: "main", lastCheckpoint: 2),
            PresenterTestWire.computerRow(id: fork, name: "fork", lastCheckpoint: 3, parentComputer: main, parentCheckpoint: 2),
        ]))
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 1, createdAtNs: Self.base + 1_000, parent: nil),
            PresenterTestWire.checkpointRow(id: 2, createdAtNs: Self.base + 2_000, parent: 1),
        ], computer: main)
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 3, createdAtNs: Self.base + 3_000, parent: 2),
        ], computer: fork)
        let ownLine = Self.line(10, fork, "file_change", ["op": .string("write"), "path": .string("/own")], outside: "disk_tap")
        let parentLine = Self.line(5, main, "file_change", ["op": .string("write"), "path": .string("/parent")], outside: "disk_tap")
        WorkspaceTestWire.stageLines([ownLine], computer: fork, in: h.backend)

        // Ancestor `main` record is not read yet -> presenter reports `needs_record`.
        h.backend.modifyRecord(computer: fork) { r in
            r.receiptPages[.init(from: 1, to: 3)] = WorkspaceTestWire.receiptPage(
                rows: [], status: .needsRecord, needsComputer: main, segments: [], isRead: true)
        }
        h.sync()

        func span() -> WorkspaceSpan {
            WorkspaceScoping.span(bridge: h.bridge, computer: fork, scope: .receipt(ReceiptSpan(from: 1, to: 3)))
        }
        #expect(span().isRead && span().notRead == main)
        #expect(SpanWholeness(span()).count(3) == "≥3" && SpanWholenessBadge.of(SpanWholeness(span())) == .partial)

        // Now `main` is read -> presenter returns full cross-fork cut.
        WorkspaceTestWire.stageLines([parentLine], computer: main, in: h.backend)
        h.backend.modifyRecord(computer: fork) { r in
            r.receiptPages[.init(from: 1, to: 3)] = WorkspaceTestWire.receiptPage(
                rows: [
                    WorkspaceTestWire.presenterRow(from: ownLine, rowComputer: fork),
                    WorkspaceTestWire.presenterRow(from: parentLine, rowComputer: main),
                ],
                status: .cut,
                segments: [
                    PresenterTestWire.receiptSegment(computer: main, name: "main", after: 1, through: 5, isCut: false),
                    PresenterTestWire.receiptSegment(computer: fork, name: "fork", after: 0, through: 10, isCut: false, forkedAt: 2),
                ])
        }
        h.backend.bump(.record, notify: false)
        h.sync()

        #expect(span().notRead == nil && span().window.ancestors.map(\.computer) == [main])
        #expect(!SpanWholeness(span()).mayLackLines)
    }

    /// A lane of Overview begins when its computer did: as lines of a long record are let go it neither
    /// moves nor changes places with another.
    @Test func aLaneKeepsItsStartAsLinesAreLetGo() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        let old: UInt64 = 1, new: UInt64 = 2
        h.stageProjection(PresenterTestWire.projection(computers: [
            PresenterTestWire.computerRow(id: old, name: "old"),
            PresenterTestWire.computerRow(id: new, name: "new"),
        ]))
        func files(_ c: UInt64, _ seqs: ClosedRange<UInt64>) -> [RecordLine] {
            seqs.map { Self.line($0, c, "file_change", ["op": .string("write"), "path": .string("/f\($0)")], outside: "disk_tap") }
        }
        let oldStartNs = Self.base + 1_001 * 1_000_000
        let newStartNs = Self.base + 2_001 * 1_000_000
        WorkspaceTestWire.stageLines(files(old, 1001...1010), computer: old, in: h.backend, firstNs: oldStartNs)
        WorkspaceTestWire.stageLines(files(new, 2001...2010), computer: new, in: h.backend, firstNs: newStartNs)
        h.sync()

        func lanes() -> [OverviewWorkbenchModel.Lane] {
            OverviewWorkbenchModel.build(bridge: h.bridge, window: h.window, nowNs: Self.base + 20_000_000_000).lanes
        }
        let before = lanes()
        #expect(before.map(\.computerId) == [old, new])

        // Older lines evicted from `old`, but presenter's `feedMeta.firstNs` preserves original start.
        WorkspaceTestWire.stageLines(files(old, 4001...4050), computer: old, in: h.backend, mayLackLines: true, firstNs: oldStartNs)
        h.sync()
        #expect((try? h.bridge.feedMeta(computer: old).mayLackLines) == true)
        #expect(lanes().map(\.computerId) == [old, new])
        #expect(lanes().map(\.startNs) == before.map(\.startNs))
    }

    /// A tab counts the lines held, which are not all of a long record: it says that there are more.
    @Test func aTabOfALongRecordSaysThatThereIsMore() async throws {
        let (h, c) = try afterARestore()
        defer { Task { await h.close() } }
        let span = WorkspaceScoping.span(bridge: h.bridge, computer: c, scope: .live)
        let counts = WorkspaceLensCountCache().counts(bridge: h.bridge, computerId: c, scope: .live, span: span)
        func tab(_ lens: ComputerLens, _ whole: SpanWholeness) -> String? { LensBar.count(lens, of: counts, whole: whole) }
        #expect(tab(.record, SpanWholeness(span)) == "≥\(WorkbenchFormat.number(10_000))")
        #expect(tab(.network, SpanWholeness(span)) == "≥1" && tab(.traffic, SpanWholeness(span)) == "0")
        #expect(tab(.diff, SpanWholeness(span)) == "300")
        #expect(tab(.record, SpanWholeness()) == WorkbenchFormat.number(10_000))
    }

    /// Live, the tab of the Diff lens counts the files between the two checkpoints it compares, not
    /// every file of the record.
    @Test func theDiffTabCountsWhatDiffLists() async throws {
        let (h, c) = try afterARestore()
        defer { Task { await h.close() } }
        let counts = WorkspaceLensCountCache().counts(
            bridge: h.bridge, computerId: c, scope: .live,
            span: WorkspaceScoping.span(bridge: h.bridge, computer: c, scope: .live))
        #expect(counts.diff == 300)
    }
}
