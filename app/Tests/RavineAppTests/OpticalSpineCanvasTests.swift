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

    /// The spine of a computer an hour old, whose bench is 1000 points wide: 3.6 seconds a point.
    @MainActor
    final class Bench {
        let view = OpticalSpineCanvasNSView()
        var now = start + 3600 * second
        private var series = GrainSeries()
        private var seq: UInt64 = 0

        init() {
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
        }

        /// Hands the view what SwiftUI would, and returns how many images it drew for it.
        func apply(lens: ComputerLens = .record, selected: Int64? = nil) -> Int {
            let before = view.drawnImageCount
            view.apply(OpticalSpineModel(
                computerId: 1,
                lineage: [OpticalSpineSegment(computerId: 1, name: "agent-1", startNs: start, endNs: nil, isOwn: true)],
                marks: [OpticalSpineMark(id: 1, computerId: 1, createdAtNs: start + 600 * second, trigger: .asked, isOwn: true, name: nil)],
                ownStartNs: start, t0Ns: start, t1Ns: start + 3600 * second, isLive: true,
                sources: [GrainBenchSource(series: series, fromNs: start)], grainVersion: seq, gapTimesNs: [],
                activeLens: lens, activeSpan: nil,
                selectedLineSpan: selected.map { SelectedRecordTimeSpan(computerId: 1, startNs: $0, endNs: $0) },
                verifyFailTimeNs: nil, verifyFailSeq: nil, recorderBehind: false, recorderBehindFromNs: nil))
            return view.drawnImageCount - before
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

    @Test func aLensOrASelectionDrawsNothingAgain() {
        let bench = Bench()
        #expect(bench.apply() == Self.everyImage)
        for lens in ComputerLens.allCases {
            bench.now += 30 * Self.second
            #expect(bench.apply(lens: lens) == 0, "\(lens)")
            #expect(bench.apply(lens: lens, selected: Self.start + 900 * Self.second) == 0, "\(lens)")
        }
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
}
