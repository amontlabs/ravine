import AppKit
import Foundation
@testable import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// Offscreen `WorkspaceView` over `PresenterHarness` for lens list and state tests.
@MainActor
struct PresenterHostedWorkspace {
    let h: PresenterHarness
    let computer: UInt64
    let view: WorkspaceView
    let hosted: HostedView

    init(
        _ lens: ComputerLens = .record,
        _ lines: [(String, [String: JSONValue])],
        scope: ComputerScope = .live,
        checkpoints: [(UInt64, UInt64?)] = [],
        since: JSONValue? = nil
    ) throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", state: .running, lastCheckpoint: checkpoints.last?.0)]))
        let decoded = lines.enumerated().map { at, line in
            WorkspaceTestWire.recordLine(
                seq: UInt64(1001 + at),
                eventSeq: 1,
                computer: c,
                timeNs: WorkspaceTestWire.baseNs + Int64(at) * 1_000_000,
                kind: line.0,
                is: line.0 == "report" ? .report : .fact,
                fields: line.1,
                outside: line.0 == "computer_checkpoint" ? nil : (line.0 == "file_change" ? "disk_tap" : "boundary"))
        }
        WorkspaceTestWire.stageLines(decoded, computer: c, in: h.backend)
        if !checkpoints.isEmpty {
            h.backend.stageCheckpoints(
                checkpoints.map { PresenterTestWire.checkpointRow(id: $0.0, createdAtNs: WorkspaceTestWire.baseNs + Int64($0.0), parent: $0.1) },
                computer: c)
        }
        if let since {
            h.backend.stageSinceCheckpoint(since, computer: c)
        }
        h.sync()
        self.init(lens, h, c, scope: scope)
    }

    init(_ lens: ComputerLens, _ h: PresenterHarness, _ computer: UInt64, scope: ComputerScope = .live) {
        h.window.openComputer(computer)
        h.window.selectLens(lens, computer: computer)
        if case .receipt(let span) = scope { h.window.openReceipt(computer: computer, span: span) }
        view = WorkspaceView(bridge: h.bridge, window: h.window, shell: ShellState(), computer: computer)
        hosted = HostedView(view, width: 1_000, height: 420)
        (self.h, self.computer) = (h, computer)
    }

    var table: RowTable { view.lensView.table! }
    /// How far down the list is.
    var place: CGFloat { table.contentView.bounds.minY }
    var rows: [RowContent] { (0..<table.page.count).map(table.page.row(at:)) }

    /// Whether the row whose words hold `words` is selected and in view.
    func shows(_ words: String) -> Bool {
        guard let row = table.selection.flatMap(table.page.index(of:)), table.page.row(at: row).copied.contains(words) else { return false }
        return table.documentVisibleRect.contains(table.table.rect(ofRow: row))
    }

    func close() async {
        hosted.close()
        await h.close()
    }
}

/// The lists of the other lenses go where a key or another lens takes the selection.
@MainActor
@Suite struct LensListTests {
    @Test func theNetworkListFollowsItsSelection() async throws {
        let shown = try PresenterHostedWorkspace(.record, (100..<200).map {
            ("host_reached", ["host": .string("h\($0).example"), "id": .int(Int64($0)), "way": .string("ended")])
        })
        await shown.hosted.settle { shown.table.page.count > 0 }
        shown.h.window.selectLens(.network, computer: shown.computer)
        shown.view.network.picked = RowID("h190.example")
        shown.view.network.reveals = true
        await shown.hosted.settle { shown.shows("h190.example") }
        #expect(shown.shows("h190.example") && shown.view.lens === shown.view.network)
        await shown.close()
    }

    @Test func theTrafficListFollowsItsSelection() async throws {
        let shown = try PresenterHostedWorkspace(.record, (100..<200).map {
            ("model_call", ["id": .int(Int64($0)), "request": .int(1), "side": .string("request"), "fact": .string("model_asked=gpt-6")])
        })
        await shown.hosted.settle { shown.table.page.count > 0 }
        shown.h.window.selectLens(.traffic, computer: shown.computer)
        shown.view.traffic.ask(for: RecordLineID(scope: .computer(shown.computer), seq: 1005))
        shown.view.traffic.reveals = true
        await shown.hosted.settle { shown.table.selection != nil && shown.place > 1_000 }
        #expect(shown.place > 1_000 && shown.view.lens === shown.view.traffic)
        await shown.close()
    }

    /// Live, the files changed since the last checkpoint are listed, said to come from the record, above
    /// the diff of the two checkpoints before.
    @Test func theLiveDiffListsWhatTheRecordHoldsSinceTheLastCheckpoint() async throws {
        let new1 = WorkspaceTestWire.recordLine(
            seq: 1003, computer: 1, timeNs: WorkspaceTestWire.baseNs + 2_000_000, kind: "file_change",
            fields: ["op": .string("write"), "path": .string("/new"), "size": .int(1)], outside: "disk_tap")
        let new2 = WorkspaceTestWire.recordLine(
            seq: 1004, computer: 1, timeNs: WorkspaceTestWire.baseNs + 3_000_000, kind: "file_change",
            fields: ["op": .string("write"), "path": .string("/new"), "size": .int(2)], outside: "disk_tap")
        let sinceJSON = JSONValue.members([
            "v": .int(10),
            "checkpoint": .uint(2),
            "file_changes": .array([
                WorkspaceTestWire.presenterRow(from: new1, rowComputer: 1),
                WorkspaceTestWire.presenterRow(from: new2, rowComputer: 1),
            ]),
            "file_gaps": .array([]),
            "file_gap_count": .int(0),
            "unreadable_count": .int(0),
            "is_cut": .bool(false),
            "other_counts": .array([]),
        ])
        let live = try PresenterHostedWorkspace(.diff, [
            ("file_change", ["op": .string("write"), "path": .string("/old"), "size": .int(1)]),
            ("computer_checkpoint", ["checkpoint": .int(2), "parent": .int(1), "taken": .bool(true)]),
            ("file_change", ["op": .string("write"), "path": .string("/new"), "size": .int(1)]),
            ("file_change", ["op": .string("write"), "path": .string("/new"), "size": .int(2)]),
        ], since: sinceJSON)
        await live.hosted.settle { live.hosted.reads("Since #2, from the record") }
        #expect(live.hosted.reads("Since #2, from the record"))
        let since = live.view.lens.head.map { head in live.hosted.seen.filter { $0.isDescendant(of: head) } } ?? []
        func says(_ words: String) -> Bool {
            live.hosted.reads(words) || since.compactMap { $0 as? RowView }.contains { $0.content.copied.contains(words) }
        }
        #expect(says("/new") && says("1 file") && !says("/old"))
        live.hosted.close()
        let receipt = PresenterHostedWorkspace(.diff, live.h, live.computer, scope: .receipt(ReceiptSpan(from: 1, to: 2)))
        await receipt.hosted.settle(for: 20)
        #expect(!receipt.hosted.reads("from the record"))
        await receipt.close()
    }

    /// Down goes to the next row and brings the list along; Up at the top of it brings the row above
    /// out from under the header.
    @Test func theDiffListFollowsTheKeys() async throws {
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
                rows: (100..<200).map { PresenterTestWire.diffRow(path: "/f\($0)", kind: .added, sizeAfter: 1) },
                gaps: []),
            computer: c, from: 1, to: 2)
        h.sync()

        let shown = PresenterHostedWorkspace(.diff, h, c)
        await shown.hosted.settle { shown.table.page.count >= 100 }
        #expect(shown.table.page.count >= 100 && shown.place == 0)
        for _ in 0..<40 { _ = shown.view.performKeyEquivalent(with: WorkspaceTestWire.keyEvent(38, "j")) }
        await shown.hosted.settle { shown.place > 500 }
        #expect(shown.place > 500 && shown.shows("/f"))
        // Up at the top of what is in view brings the row above out from under the header.
        let top = shown.table.table.rows(in: shown.table.documentVisibleRect).location + 1
        shown.table.select(shown.table.page.id(at: top), reveal: false)
        for _ in 0..<3 { _ = shown.view.performKeyEquivalent(with: WorkspaceTestWire.keyEvent(40, "k")) }
        #expect(shown.shows("/f"))
        await shown.close()
    }

    /// A file asked for before the checkpoints are read is shown once they are.
    @Test func aFileAskedForEarlyIsShown() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web")]))
        WorkspaceTestWire.stageLines([], computer: c, in: h.backend)
        h.backend.stageCheckpoints([], computer: c)
        h.backend.stageDiff(
            PresenterTestWire.checkpointDiff(
                rows: (100..<200).map { PresenterTestWire.diffRow(path: "/f\($0)", kind: .added, sizeAfter: 1) },
                gaps: []),
            computer: c, from: 1, to: 2)
        h.sync()

        let shown = PresenterHostedWorkspace(.diff, h, c)
        shown.view.diff.picked = RowID(FilePath("/f190"))
        shown.view.diff.reveals = true
        await shown.hosted.settle(for: 4)
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", lastCheckpoint: 2)]))
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 1, createdAtNs: WorkspaceTestWire.baseNs + 1, parent: nil),
            PresenterTestWire.checkpointRow(id: 2, createdAtNs: WorkspaceTestWire.baseNs + 2, parent: 1),
        ], computer: c)
        h.sync()
        await shown.hosted.settle { shown.shows("/f190") }
        #expect(shown.shows("/f190") && shown.place > 1_000)
        await shown.close()
    }
}

/// The Record's list as it stands in its window: it stays where the reader put it while lines come,
/// runs grow and connections drop.
@MainActor
@Suite struct RecordTableTests {
    /// A computer's record on show: 300 files, then the same file five times, which is one row.
    @MainActor private final class Shown {
        let h: PresenterHarness
        let computer: UInt64
        let view: WorkspaceView
        let hosted: HostedView
        var lines: [RecordLine]

        init(h: PresenterHarness, computer: UInt64, view: WorkspaceView, hosted: HostedView, lines: [RecordLine]) {
            self.h = h
            self.computer = computer
            self.view = view
            self.hosted = hosted
            self.lines = lines
        }

        var scroll: RowTable { view.lensView.table! }
        var table: RowTableView { scroll.table }
        var place: CGFloat { scroll.contentView.bounds.minY }

        func scroll(to y: CGFloat) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        /// A line comes, and the presenter delivers it.
        func comes(_ seq: UInt64, _ path: String) async {
            lines.append(RecordTableTests.change(seq, path, computer))
            WorkspaceTestWire.stageLines(lines, computer: computer, in: h.backend)
            h.sync()
            await hosted.settle()
        }

        func close() async {
            hosted.close()
            await h.close()
        }
    }

    nonisolated static func change(_ seq: UInt64, _ path: String, _ computer: UInt64) -> RecordLine {
        WorkspaceTestWire.recordLine(
            seq: seq, eventSeq: seq, computer: computer,
            timeNs: WorkspaceTestWire.baseNs + Int64(seq) * 1_000_000, kind: "file_change",
            fields: ["op": .string("write"), "path": .string(path)], outside: "disk_tap")
    }

    private func open() async throws -> Shown {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", state: .running)]))
        let initial = (UInt64(1001)...1300).map { Self.change($0, "/old-\($0)", c) }
            + (UInt64(1301)...1305).map { Self.change($0, "/app.log", c) }
        WorkspaceTestWire.stageLines(initial, computer: c, in: h.backend)
        h.sync()
        h.window.openComputer(c)
        let view = WorkspaceView(bridge: h.bridge, window: h.window, shell: ShellState(), computer: c)
        let hosted = HostedView(view, width: 1_000, height: 420)
        await hosted.settle { (view.lensView.table?.table.numberOfRows ?? 0) > 300 }
        #expect(try #require(view.lensView.table).table.numberOfRows > 300)
        return Shown(h: h, computer: c, view: view, hosted: hosted, lines: initial)
    }

    /// The selection of a run is the line that was its newest. Once another line joins the run, the
    /// row selected is still the run's, and the list stays where it is scrolled to.
    @Test func aRunSelectedDoesNotPullTheListBack() async throws {
        for joined in ["/other", "/app.log"] {
            let shown = try await open()
            shown.table.selectRowIndexes([0], byExtendingSelection: false)
            await shown.hosted.settle()
            await shown.comes(1306, joined)
            #expect(shown.table.selectedRow == (joined == "/app.log" ? 0 : 1))
            shown.scroll(to: 4_000)
            await shown.hosted.settle()
            #expect(shown.place == 4_000)
            await shown.comes(1307, "/another")
            #expect(shown.place >= 4_000, "\(joined)")
            await shown.close()
        }
    }

    /// The lines are the same after a connection dropped and came back: so are the place in the list
    /// and the runs unfolded.
    @Test func aConnectionThatDropsMovesNothing() async throws {
        let shown = try await open()
        let folded = shown.table.numberOfRows
        shown.table.selectRowIndexes([0], byExtendingSelection: false)
        #expect(shown.view.performKeyEquivalent(with: WorkspaceTestWire.keyEvent(49, " ")))
        await shown.hosted.settle { shown.table.numberOfRows == folded + 4 }
        #expect(shown.table.numberOfRows == folded + 4)
        shown.table.deselectAll(nil)
        shown.scroll(to: 4_000)
        await shown.hosted.settle()
        let history = shown.h.bridge.projection?.history

        // Connection drops in the same history.
        shown.h.stageProjection(
            PresenterTestWire.projection(
                computers: [PresenterTestWire.computerRow(id: shown.computer, name: "web", state: .running)]),
            phase: .disconnected)
        #expect(!shown.h.bridge.connectionState.isLive)
        await shown.hosted.settle()
        #expect(shown.place == 4_000 && shown.table.numberOfRows == folded + 4, "disconnected")

        // Connection comes back in the same history.
        shown.h.stageProjection(
            PresenterTestWire.projection(
                computers: [PresenterTestWire.computerRow(id: shown.computer, name: "web", state: .running)]),
            phase: .live)
        await shown.hosted.settle()
        #expect(shown.h.bridge.projection?.history == history)
        #expect(shown.place >= 4_000 && shown.table.numberOfRows >= folded + 4, "connected again")
        await shown.close()
    }
}
