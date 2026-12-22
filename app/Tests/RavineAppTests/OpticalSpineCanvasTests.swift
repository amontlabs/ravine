import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// What the workspace's spine draws again, and when: images are counted, on a clock the test holds.
@MainActor
@Suite struct OpticalSpineCanvasTests {
    static let second: Int64 = 1_000_000_000
    static let start: Int64 = 1_790_000_000 * second

    /// The spine of a computer an hour old unless told otherwise, whose bench is 1000 points wide:
    /// 3.6 seconds a point.
    @MainActor
    final class Bench {
        let view = OpticalSpineCanvasNSView()
        var now: Int64
        private var series = GrainSeries()
        private var seq: UInt64 = 0
        private var lastLineNs = start

        init(age: Int64 = 3600 * second) {
            now = start + age
            view.clock = { [unowned self] in now }
            view.palette = Palette(scheme: .dark)
            view.frame = CGRect(x: 0, y: 0, width: 1000, height: DesignTokens.Layout.spineHeight)
            for kind in ["model_call", "tool_call", "file_change", "host_reached", "report"] { record(kind, at: start + 60 * second) }
        }

        func record(_ kind: String, at timeNs: Int64, fields: [String: Any] = [:]) {
            seq += 1
            let line = Wire.recordLine(
                seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: timeNs, kind: kind,
                is: kind == "report" ? "report" : "fact", fields: fields, outside: "test")
            series.append(lines: [line][...], unreadableTimes: [])
            lastLineNs = max(lastLineNs, timeNs)
        }

        /// Hands the view what SwiftUI would, and returns how many images it drew for it.
        @discardableResult
        func apply(lens: ComputerLens = .record, selected: Int64? = nil) -> Int {
            let before = view.drawnImageCount
            view.apply(model(lens: lens, selected: selected))
            return view.drawnImageCount - before
        }

        private func model(lens: ComputerLens, selected: Int64?) -> OpticalSpineModel {
            OpticalSpineModel(
                computerId: 1,
                lineage: [OpticalSpineSegment(computerId: 1, name: "agent-1", startNs: start, endNs: nil, isOwn: true)],
                marks: [OpticalSpineMark(id: 1, computerId: 1, createdAtNs: start + 600 * second, trigger: .asked, isOwn: true, name: nil)],
                ownStartNs: start, t0Ns: start, t1Ns: max(lastLineNs, start + 60 * second), isLive: true,
                sources: [GrainBenchSource(series: series, fromNs: start)], grainVersion: seq, gapTimesNs: [],
                activeLens: lens, activeSpan: nil,
                selectedLineSpan: selected.map { SelectedRecordTimeSpan(computerId: 1, startNs: $0, endNs: $0) },
                verifyFailTimeNs: nil, verifyFailSeq: nil, recorderBehind: false, recorderBehindFromNs: nil)
        }

        /// A pointer event `x` points from the left, over the Tool stratum.
        func pointer(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            let y = DesignGeometry.GrainBench.strataTop + 1.5 * DesignGeometry.GrainBench.stratumPitch
            return try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: view.bounds.height - y), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }

        /// The moment a click at `x` opens the record at.
        func click(x: CGFloat) throws -> Int64 {
            var opened: Int64?
            view.onJumpToStratumTime = { _, timeNs in opened = timeNs }
            view.mouseDown(with: try pointer(.leftMouseDown, x: x))
            view.mouseUp(with: try pointer(.leftMouseUp, x: x))
            return try #require(opened)
        }

        /// What the readout says with the pointer at `x`.
        func hover(x: CGFloat) throws -> String {
            var readout: OpticalSpineReadout?
            view.onReadoutChange = { readout = $0 }
            view.mouseExited(with: try pointer(.mouseMoved, x: x))
            view.mouseMoved(with: try pointer(.mouseMoved, x: x))
            return try #require(readout).value
        }
    }

    /// The backdrop, five strata and the chrome.
    static let everyImage = 7

    @Test func aNewLineDrawsItsStratumAlone() {
        let bench = Bench()
        #expect(bench.apply() == Self.everyImage)
        bench.now += Self.second
        bench.record("tool_call", at: bench.now)
        #expect(bench.apply() == 1)
        // A refused host is a mark of the chrome, and no line of a stratum.
        bench.now += Self.second
        bench.record("host_reached", at: bench.now, fields: ["host": "evil.example", "denied": true])
        #expect(bench.apply() == 1)
        bench.view.tearDown()
    }

    /// A lens or a selection draws nothing for itself; the live end alone moves the images, once it
    /// has moved a point.
    @Test func aLensOrASelectionDrawsNothingAgain() {
        let bench = Bench()
        #expect(bench.apply() == Self.everyImage)
        for lens in ComputerLens.allCases {
            bench.now += Self.second / 2
            #expect(bench.apply(lens: lens) == 0, "\(lens)")
            #expect(bench.apply(lens: lens, selected: Self.start + 900 * Self.second) == 0, "\(lens)")
        }
        bench.now += 4 * Self.second
        #expect(bench.apply(lens: .diff) == Self.everyImage)
        #expect(bench.apply(lens: .network) == 0)
        bench.view.tearDown()
    }

    @Test func theLiveEndMovesByWholePoints() {
        let bench = Bench()
        #expect(bench.apply() == Self.everyImage)
        let end = bench.view.drawnAxis?.t1
        #expect(end == bench.now)
        bench.now += 3 * Self.second
        bench.record("model_call", at: bench.now)
        #expect(bench.apply() == 1)
        #expect(bench.view.drawnAxis?.t1 == end)
        bench.now += 3 * Self.second
        bench.record("model_call", at: bench.now)
        #expect(bench.apply() == Self.everyImage)
        #expect(bench.view.drawnAxis?.t1 == bench.now)
        bench.view.tearDown()
    }

    @Test func aNewSizeOrPaletteDrawsEverythingAgain() {
        let bench = Bench()
        #expect(bench.apply() == Self.everyImage)
        var before = bench.view.drawnImageCount
        bench.view.setFrameSize(NSSize(width: 700, height: DesignTokens.Layout.spineHeight))
        #expect(bench.view.drawnImageCount - before == Self.everyImage)
        before = bench.view.drawnImageCount
        bench.view.palette = Palette(scheme: .light)
        #expect(bench.view.drawnImageCount - before == Self.everyImage)
        bench.view.tearDown()
    }

    /// Ten days across the bench are 14 minutes a point, so the images' end stays while lines arrive.
    @Test func thePointerReadsTheRealEndWhileTheImagesKeepTheirs() throws {
        let bench = Bench(age: 10 * 86_400 * Self.second)
        bench.record("tool_call", at: bench.now)
        bench.apply()
        let drawnEnd = bench.view.drawnAxis?.t1
        bench.now += 3 * Self.second
        bench.record("tool_call", at: bench.now)
        bench.apply()
        #expect(bench.view.drawnAxis?.t1 == drawnEnd)
        #expect(try bench.click(x: 999) == bench.now)
        #expect(try bench.hover(x: 999) == WorkbenchFormat.clock(ns: bench.now))

        // A lens or a selection brings the pointer's end to the clock too.
        bench.now += 5 * Self.second
        #expect(bench.apply(lens: .diff) == 0)
        #expect(try bench.click(x: 999) == bench.now)
        bench.now += 5 * Self.second
        #expect(bench.apply(lens: .diff, selected: Self.start + 900 * Self.second) == 0)
        #expect(try bench.hover(x: 999) == WorkbenchFormat.clock(ns: bench.now))

        // Away from the edge a click reads the same axis, from the start to the clock's now.
        let axis = SpineAxis(t0: Self.start, t1: bench.now, width: 1000)
        #expect(try bench.click(x: 400) == axis.time(at: 400))
        bench.view.tearDown()
    }
}
