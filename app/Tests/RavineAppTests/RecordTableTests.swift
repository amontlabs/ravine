import AppKit
import Foundation
import RavineClient
import SwiftUI
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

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
            h.engine.extraRecordLines[c] = (1001...1300).map { Self.change($0, "/old/\($0)", c) }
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
