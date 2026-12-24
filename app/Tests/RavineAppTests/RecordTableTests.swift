import AppKit
import Foundation
import Observation
import RavineClient
import SwiftUI
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// The lists of the other lenses go where a key or another lens takes the selection.
@MainActor
@Suite struct LensListTests {
    private static func scrolls(under view: NSView?) -> [NSScrollView] {
        guard let view else { return [] }
        return [view as? NSScrollView].compactMap { $0 } + view.subviews.flatMap(scrolls)
    }

    /// A list of `rows` rows in a window that shows fourteen: how far down it is.
    private static func place(_ hosted: HostedView, rows: Int) -> CGFloat? {
        scrolls(under: hosted.window.contentView)
            .first { ($0.documentView?.frame.height ?? 0) >= CGFloat(rows) * DesignTokens.Layout.rowHeight }?.contentView.bounds.minY
    }

    private func open(_ lines: [(String, [String: Any])]) async throws -> (h: Harness, computer: UInt64) {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        h.engine.locked {
            h.engine.extraRecordLines[c] = lines.enumerated().map { at, line in
                Wire.recordLine(
                    seq: UInt64(1001 + at), history: Wire.historyHex(1), eventSeq: 1, computer: c,
                    timeNs: 1_764_000_000_000_000_000 + Int64(at) * 1_000_000, kind: line.0, fields: line.1,
                    outside: line.0 == "computer_checkpoint" ? nil : "boundary")
            }
        }
        #expect(await h.store.loadRecords(computer: c, full: true))
        return (h, c)
    }

    @Test func theNetworkListFollowsItsSelection() async throws {
        let (h, c) = try await open((100..<200).map { ("host_reached", ["host": "h\($0).example", "id": $0, "way": "ended"]) })
        // Asked for by another lens before the list is there.
        let asked = HostedView(
            NetworkLensView(store: h.store, computerId: c, scope: .live, showsInspector: false, selectedHostRequest: "h190.example"),
            width: 600, height: 400)
        await asked.settle { (Self.place(asked, rows: 100) ?? 0) > 1_000 }
        #expect(try #require(Self.place(asked, rows: 100)) > 1_000)
        asked.close()
        await h.stop()
    }

    @Test func theTrafficListFollowsItsSelection() async throws {
        let (h, c) = try await open((100..<200).map {
            ("model_call", ["id": $0, "request": 1, "side": "request", "fact": "model_asked=gpt-6"])
        })
        let asked = HostedView(
            TrafficLensView(
                store: h.store, computerId: c, scope: .live, showsInspector: false,
                selectedLineRequest: RecordLineID(scope: .computer(c), seq: 1005)),
            width: 600, height: 400)
        await asked.settle { (Self.place(asked, rows: 100) ?? 0) > 1_000 }
        #expect(try #require(Self.place(asked, rows: 100)) > 1_000)
        asked.close()
        await h.stop()
    }

    /// Live, the files changed since the last checkpoint are listed, said to come from the record, above
    /// the diff of the two checkpoints before.
    @Test func theLiveDiffListsWhatTheRecordHoldsSinceTheLastCheckpoint() async throws {
        let (h, c) = try await open([
            ("file_change", ["op": "write", "path": "/old", "size": 1]),
            ("computer_checkpoint", ["checkpoint": 2, "parent": 1, "taken": true]),
            ("file_change", ["op": "write", "path": "/new", "size": 1]),
            ("file_change", ["op": "write", "path": "/new", "size": 2]),
        ])
        let live = HostedView(
            DiffPaneView(store: h.store, computerId: c, scope: .live, showsInspector: false), width: 600, height: 400)
        #expect(await live.settle { live.reads("Since #2, from the record") })
        #expect(live.reads("/new") && live.reads("1 file") && !live.reads("/old"))
        live.close()
        let receipt = HostedView(
            DiffPaneView(store: h.store, computerId: c, scope: .receipt(ReceiptSpan(from: 1, to: 2)), showsInspector: false),
            width: 600, height: 400)
        await receipt.settle(for: 20)
        #expect(!receipt.reads("from the record"))
        receipt.close()
        await h.stop()
    }

    /// Down goes to the next row and brings the list along; Up at the top of it brings the row above
    /// out from under the header.
    @Test func theDiffListFollowsTheKeys() async throws {
        let (h, c) = try await open([])
        h.engine.locked {
            h.engine.diff = CheckpointDiff(
                rows: (100..<200).map { Wire.decode(DiffRow.self, ["path": "/f\($0)", "kind": "added", "size_after": 1]) }, gaps: [])
            h.engine.checkpoints[c] = [(1, nil), (2, 1)].map { .init(id: $0.0, parent: $0.1, createdAtNs: 1_764_000_000_000_000_000 + Int64($0.0)) }
        }
        _ = await h.store.loadCheckpoints(computer: c)
        let keys = Keys()
        let hosted = HostedView(Lens(store: h.store, computer: c, keys: keys), width: 600, height: 400)
        await hosted.settle { Self.place(hosted, rows: 100) != nil }
        #expect(Self.place(hosted, rows: 100) == 0)
        for _ in 0..<40 {
            keys.event = LensStepEvent(lens: .diff, action: .step(1))
            await hosted.settle(for: 2)
        }
        await hosted.settle { (Self.place(hosted, rows: 100) ?? 0) > 500 }
        #expect(try #require(Self.place(hosted, rows: 100)) > 500)
        hosted.close()
        await h.stop()
    }

    /// A file asked for before the checkpoints are read is shown once they are.
    @Test func aFileAskedForEarlyIsShown() async throws {
        let (h, c) = try await open([])
        h.engine.locked {
            h.engine.diff = CheckpointDiff(
                rows: (100..<200).map { Wire.decode(DiffRow.self, ["path": "/f\($0)", "kind": "added", "size_after": 1]) }, gaps: [])
            h.engine.checkpoints[c] = []
        }
        _ = await h.store.loadCheckpoints(computer: c)
        let hosted = HostedView(
            DiffPaneView(store: h.store, computerId: c, scope: .live, showsInspector: false, selectedPathRequest: "/f190"),
            width: 600, height: 400)
        await hosted.settle(for: 4)
        h.engine.locked {
            h.engine.checkpoints[c] = [(1, nil), (2, 1)].map { .init(id: $0.0, parent: $0.1, createdAtNs: 1_764_000_000_000_000_000 + Int64($0.0)) }
        }
        _ = await h.store.loadCheckpoints(computer: c)
        await hosted.settle { (Self.place(hosted, rows: 100) ?? 0) > 1_000 }
        #expect(try #require(Self.place(hosted, rows: 100)) > 1_000)
        hosted.close()
        await h.stop()
    }

    @Observable @MainActor final class Keys { var event: LensStepEvent? }

    private struct Lens: View {
        let store: RavineStore
        let computer: UInt64
        let keys: Keys

        var body: some View {
            DiffPaneView(store: store, computerId: computer, scope: .live, showsInspector: false, stepEvent: keys.event)
        }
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
        let hosted: HostedView
        let scroll: NSScrollView

        var table: RecorderTableView { scroll.documentView as! RecorderTableView }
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

    private static func table(under view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let scroll = view as? NSScrollView, scroll.documentView is RecorderTableView { return scroll }
        return view.subviews.lazy.compactMap(table).first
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
        let hosted = HostedView(
            FlightRecorderView(store: h.store, computerId: c, scope: .live, showsInspector: false), width: 600, height: 400)
        await hosted.settle { Self.table(under: hosted.window.contentView).map { ($0.documentView as! NSTableView).numberOfRows > 300 } ?? false }
        let scroll = try #require(Self.table(under: hosted.window.contentView))
        return Shown(h: h, computer: c, hosted: hosted, scroll: scroll)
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
        #expect(shown.table.onToggleFoldRow?(0) == true)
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
