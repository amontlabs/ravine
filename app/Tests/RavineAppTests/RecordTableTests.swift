import AppKit
import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// The lists of the other lenses go where a key or another lens takes the selection.
@MainActor
@Suite struct LensListTests {
    @Test func theNetworkListFollowsItsSelection() async throws {
        let shown = try await HostedWorkspace(.record, (100..<200).map { ("host_reached", ["host": "h\($0).example", "id": $0, "way": "ended"]) })
        // Asked for by another lens before the list is there.
                await shown.hosted.settle { shown.table.page.count > 0 }
        shown.h.store.selectLens(.network, computer: shown.computer)
        shown.view.network.picked = RowID("h190.example")
        shown.view.network.reveals = true
        await shown.hosted.settle { shown.shows("h190.example") }
        #expect(shown.shows("h190.example") && shown.view.lens === shown.view.network)
        await shown.close()
    }

    @Test func theTrafficListFollowsItsSelection() async throws {
        let shown = try await HostedWorkspace(.record, (100..<200).map {
            ("model_call", ["id": $0, "request": 1, "side": "request", "fact": "model_asked=gpt-6"])
        })
        await shown.hosted.settle { shown.table.page.count > 0 }
        shown.h.store.selectLens(.traffic, computer: shown.computer)
        shown.view.traffic.ask(for: RecordLineID(scope: .computer(shown.computer), seq: 1005))
        shown.view.traffic.reveals = true
        await shown.hosted.settle { shown.table.selection != nil && shown.place > 1_000 }
        #expect(shown.place > 1_000 && shown.view.lens === shown.view.traffic)
        await shown.close()
    }

    /// Live, the files changed since the last checkpoint are listed, said to come from the record, above
    /// the diff of the two checkpoints before.
    @Test func theLiveDiffListsWhatTheRecordHoldsSinceTheLastCheckpoint() async throws {
        let live = try await HostedWorkspace(.diff, [
            ("file_change", ["op": "write", "path": "/old", "size": 1]),
            ("computer_checkpoint", ["checkpoint": 2, "parent": 1, "taken": true]),
            ("file_change", ["op": "write", "path": "/new", "size": 1]),
            ("file_change", ["op": "write", "path": "/new", "size": 2]),
        ])
        await live.hosted.settle { live.hosted.reads("Since #2, from the record") }
        #expect(live.hosted.reads("Since #2, from the record"))
        let since = live.view.lens.head.map { head in live.hosted.seen.filter { $0.isDescendant(of: head) } } ?? []
        func says(_ words: String) -> Bool { live.hosted.reads(words) || since.compactMap { $0 as? RowView }.contains { $0.content.copied.contains(words) } }
        #expect(says("/new") && says("1 file") && !says("/old"))
        live.hosted.close()
        let receipt = HostedWorkspace(.diff, live.h, live.computer, scope: .receipt(ReceiptSpan(from: 1, to: 2)))
        await receipt.hosted.settle(for: 20)
        #expect(!receipt.hosted.reads("from the record"))
        await receipt.close()
    }

    /// Down goes to the next row and brings the list along; Up at the top of it brings the row above
    /// out from under the header.
    @Test func theDiffListFollowsTheKeys() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        h.engine.locked {
            h.engine.diff = CheckpointDiff(
                rows: (100..<200).map { Wire.decode(DiffRow.self, ["path": "/f\($0)", "kind": "added", "size_after": 1]) }, gaps: [])
            h.engine.checkpoints[c] = [(1, nil), (2, 1)].map { .init(id: $0.0, parent: $0.1, createdAtNs: 1_764_000_000_000_000_000 + Int64($0.0)) }
        }
        _ = await h.store.loadCheckpoints(computer: c)
        let shown = HostedWorkspace(.diff, h, c)
        await shown.hosted.settle { shown.table.page.count >= 100 }
        #expect(shown.table.page.count >= 100 && shown.place == 0)
        for _ in 0..<40 { _ = shown.view.performKeyEquivalent(with: KeyboardFocusTests.key(38, "j")) }
        await shown.hosted.settle { shown.place > 500 }
        #expect(shown.place > 500 && shown.shows("/f"))
        // Up at the top of what is in view brings the row above out from under the header.
        let top = shown.table.table.rows(in: shown.table.documentVisibleRect).location + 1
        shown.table.select(shown.table.page.id(at: top), reveal: false)
        for _ in 0..<3 { _ = shown.view.performKeyEquivalent(with: KeyboardFocusTests.key(40, "k")) }
        #expect(shown.shows("/f"))
        await shown.close()
    }

    /// A file asked for before the checkpoints are read is shown once they are.
    @Test func aFileAskedForEarlyIsShown() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        h.engine.locked {
            h.engine.diff = CheckpointDiff(
                rows: (100..<200).map { Wire.decode(DiffRow.self, ["path": "/f\($0)", "kind": "added", "size_after": 1]) }, gaps: [])
            h.engine.checkpoints[c] = []
        }
        _ = await h.store.loadCheckpoints(computer: c)
        let shown = HostedWorkspace(.diff, h, c)
        shown.view.diff.picked = RowID(FilePath("/f190"))
        shown.view.diff.reveals = true
        await shown.hosted.settle(for: 4)
        h.engine.locked {
            h.engine.checkpoints[c] = [(1, nil), (2, 1)].map { .init(id: $0.0, parent: $0.1, createdAtNs: 1_764_000_000_000_000_000 + Int64($0.0)) }
        }
        _ = await h.store.loadCheckpoints(computer: c)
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
    @MainActor private struct Shown {
        let h: Harness
        let computer: UInt64
        let view: WorkspaceView
        let hosted: HostedView

        var scroll: RowTable { view.lensView.table! }
        var table: RowTableView { scroll.table }
        var place: CGFloat { scroll.contentView.bounds.minY }

        func scroll(to y: CGFloat) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        /// A line comes, and the app reads it.
        func comes(_ seq: UInt64, _ path: String) async {
            h.engine.locked { h.engine.extraRecordLines[computer, default: []].append(RecordTableTests.change(seq, path, computer)) }
            await h.store.loadRecords(computer: computer)
            await hosted.settle()
        }

        func close() async {
            hosted.close()
            await h.stop()
        }
    }

    nonisolated static func change(_ seq: UInt64, _ path: String, _ computer: UInt64) -> RecordLine {
        Wire.recordLine(
            seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: computer,
            timeNs: 1_764_000_000_000_000_000 + Int64(seq) * 1_000_000, kind: "file_change",
            fields: ["op": "write", "path": path], outside: "disk_tap")
    }

    private func open() async throws -> Shown {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        h.engine.locked {
            h.engine.extraRecordLines[c] = (1001...1300).map { Self.change($0, "/old-\($0)", c) }
                + (1301...1305).map { Self.change($0, "/app.log", c) }
        }
        #expect(await h.store.loadRecords(computer: c, full: true))
        let view = WorkspaceView(store: h.store, shell: ShellState(), computer: c), hosted = HostedView(view, width: 1_000, height: 420)
        await hosted.settle { (view.lensView.table?.table.numberOfRows ?? 0) > 300 }
        #expect(try #require(view.lensView.table).table.numberOfRows > 300)
        return Shown(h: h, computer: c, view: view, hosted: hosted)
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
        #expect(shown.view.performKeyEquivalent(with: KeyboardFocusTests.key(49, " ")))
        await shown.hosted.settle { shown.table.numberOfRows == folded + 4 }
        #expect(shown.table.numberOfRows == folded + 4)
        shown.table.deselectAll(nil)
        shown.scroll(to: 4_000)
        await shown.hosted.settle()
        let history = shown.h.store.projection?.history
        shown.h.engine.crash()
        try await shown.h.eventually("disconnected") { !shown.h.store.connectionState.isLive }
        await shown.hosted.settle()
        #expect(shown.place == 4_000 && shown.table.numberOfRows == folded + 4, "disconnected")
        shown.h.engine.restart()
        try await shown.h.converge("connected again")
        await shown.hosted.settle()
        #expect(shown.h.store.projection?.history == history)
        // Other lines may have come with the connection: they are counted above the place.
        #expect(shown.place >= 4_000 && shown.table.numberOfRows >= folded + 4, "connected again")
        await shown.close()
    }
}
