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
        private(set) var series = GrainSeries()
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
        func apply(lens: ComputerLens = .record, selected: Int64? = nil, verifyFailed: Int64? = nil, isLive: Bool = true) -> Int {
            let before = view.drawnImageCount
            view.apply(model(lens: lens, selected: selected, verifyFailed: verifyFailed, isLive: isLive))
            return view.drawnImageCount - before
        }

        private func model(lens: ComputerLens, selected: Int64?, verifyFailed: Int64? = nil, isLive: Bool = true) -> OpticalSpineModel {
            OpticalSpineModel(
                computerId: 1,
                lineage: [OpticalSpineSegment(computerId: 1, name: "agent-1", startNs: start, endNs: nil, isOwn: true)],
                marks: [OpticalSpineMark(id: 1, computerId: 1, createdAtNs: start + 600 * second, trigger: .asked, isOwn: true, name: nil)],
                ownStartNs: start, t0Ns: start, t1Ns: max(lastLineNs, start + 60 * second), isLive: isLive,
                sources: [GrainBenchSource(series: series, fromNs: start)], grainVersion: seq, gapTimesNs: [],
                activeLens: lens, activeSpan: nil,
                selectedLineSpan: selected.map { SelectedRecordTimeSpan(computerId: 1, startNs: $0, endNs: $0) },
                verifyFailTimeNs: verifyFailed, verifyFailSeq: nil, recorderBehind: false, recorderBehindFromNs: nil)
        }

        /// Every layer of the bench, the lowest first: the backdrop, five strata, the chrome, then the
        /// overlays.
        var layers: [CALayer] { view.layer?.sublayers?.first?.sublayers ?? [] }

        /// The overlay filled with `color`, when it shows.
        func shown(_ color: CGColor) -> CAShapeLayer? {
            layers.compactMap { $0 as? CAShapeLayer }.first { !$0.isHidden && $0.fillColor == color }
        }

        /// What each stratum's layer holds, from Model to Report.
        func strata() throws -> [Data] {
            try Self.strata(of: view)
        }

        /// What a view that never drew before holds for the same lines, at the same moment.
        func freshStrata() throws -> [Data] {
            let fresh = OpticalSpineCanvasNSView()
            fresh.clock = { [unowned self] in now }
            fresh.palette = view.palette
            fresh.frame = view.frame
            fresh.apply(model(lens: .record, selected: nil))
            defer { fresh.tearDown() }
            return try Self.strata(of: fresh)
        }

        private static func strata(of view: OpticalSpineCanvasNSView) throws -> [Data] {
            let images = try #require(view.layer?.sublayers?.first?.sublayers)
            return try images[1...5].map { layer in
                let contents = try #require(layer.contents)
                let image = contents as! CGImage
                return try #require(image.dataProvider?.data) as Data
            }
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

    /// Each stratum sits at its own pitch under the rail, and a lens dims the ones it does not read.
    @Test func eachStratumIsALayerThatALensDims() {
        let bench = Bench()
        for lens in ComputerLens.allCases {
            bench.apply(lens: lens)
            let strata = bench.layers[1...5]
            #expect(strata.map(\.opacity) == GrainBenchStyle.opacities(emphasized: GrainBenchStyle.emphasizedStrata(for: lens)), "\(lens)")
            for (index, layer) in strata.enumerated() {
                #expect(layer.frame.minY == DesignGeometry.GrainBench.strataTop + CGFloat(index) * DesignGeometry.GrainBench.stratumPitch)
                #expect(layer.frame.height == DesignGeometry.GrainBench.stratumPitch)
            }
        }
        bench.view.tearDown()
    }

    @Test func aRefusedHostIsACarmineMarkOfTheChrome() throws {
        let bench = Bench()
        bench.apply()
        let carmine = Palette(scheme: .dark).swatch(.carmine)
        // On a screen of one pixel to a point the mark falls between two rows, at half strength each.
        func marks() throws -> Int {
            let contents = try #require(bench.layers[6].contents)
            return Wave2OverviewSpineV3Tests.pixels(in: contents as! CGImage, near: carmine, alphaOver: 60)
        }
        #expect(try marks() == 0)
        bench.record("host_reached", at: bench.now, fields: ["host": "evil.example", "denied": true])
        bench.apply()
        #expect(try marks() > 0)
        bench.view.tearDown()
    }

    @Test func theNeedleIsClayAndAFailedCheckCarmineOnlyWhileThereIsOne() throws {
        let bench = Bench()
        let palette = Palette(scheme: .dark)
        let clay = palette.swatch(.clay).cgColor, carmine = palette.swatch(.carmine).cgColor
        let moment = Self.start + 900 * Self.second
        bench.apply(selected: moment, verifyFailed: moment)
        let x = try #require(bench.view.drawnAxis?.x(for: moment))
        #expect(abs(try #require(bench.shown(clay)?.path?.boundingBox).midX - x) <= 3)
        #expect(abs(try #require(bench.shown(carmine)?.path?.boundingBox).minX - x) <= 4)
        bench.apply()
        #expect(bench.shown(clay) == nil && bench.shown(carmine) == nil)
        bench.view.tearDown()
    }

    @Test func aBenchThatIsNotLiveEndsAtItsNewestLine() {
        let bench = Bench()
        bench.record("tool_call", at: Self.start + 1800 * Self.second)
        bench.apply(isLive: false)
        #expect(bench.view.drawnAxis?.t1 == Self.start + 1800 * Self.second)
        bench.apply()
        #expect(bench.view.drawnAxis?.t1 == bench.now)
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

    /// A window that is on screen when the test says so.
    private final class SeenWindow: NSWindow {
        var isSeen = true {
            didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
        }
        override var occlusionState: NSWindow.OcclusionState { isSeen ? .visible : [] }
    }

    /// The waits of a view for its next refresh, which end when the test says so.
    @MainActor
    private final class Pauses {
        private(set) var asked: [Double] = []
        private var last: AsyncStream<Void>.Continuation?

        func wait(_ seconds: Double) async throws {
            asked.append(seconds)
            let (over, end) = AsyncStream<Void>.makeStream()
            last = end
            for await _ in over {}
            try Task.checkCancellation()
        }

        func end() { last?.finish() }

        /// What was asked for once every task that was ready has run.
        func settled() async -> [Double] {
            for _ in 0..<50 { await Task.yield() }
            return asked
        }
    }

    /// The live end is drawn again each time it moved a whole point, half a second to a minute
    /// apart, and only for a computer that runs, on a window that is seen.
    @Test func theLiveEndIsDrawnAgainByItselfWhileItIsSeen() async {
        let bench = Bench()
        let pauses = Pauses()
        bench.view.pause = { try await pauses.wait($0) }
        let window = SeenWindow(contentRect: bench.view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(bench.view)
        #expect(await pauses.settled().isEmpty)

        bench.apply()
        let point = (bench.view.drawnAxis?.nanosecondsPerPoint ?? 0) / Double(Self.second)
        #expect((3.6...3.8).contains(point))
        #expect(await pauses.settled() == [point])
        let before = bench.view.drawnImageCount
        bench.now += 4 * Self.second
        pauses.end()
        #expect(await pauses.settled().count == 2)
        #expect(bench.view.drawnImageCount - before == Self.everyImage)
        #expect(bench.view.drawnAxis?.t1 == bench.now)

        // Out of sight nothing waits, and what is seen again is up to date at once.
        window.isSeen = false
        bench.now += 40 * Self.second
        pauses.end()
        #expect(await pauses.settled().count == 2)
        #expect(bench.view.drawnAxis?.t1 != bench.now)
        window.isSeen = true
        #expect(bench.view.drawnAxis?.t1 == bench.now)
        #expect(await pauses.settled().count == 3)

        // A computer that stopped has no live end.
        bench.apply(isLive: false)
        pauses.end()
        #expect(await pauses.settled().count == 3)
        bench.view.tearDown()

        for (age, seconds) in [(60 * Self.second, 0.5), (10 * 86_400 * Self.second, 60)] {
            let other = Bench(age: age)
            let asked = Pauses()
            other.view.pause = { try await asked.wait($0) }
            window.contentView?.addSubview(other.view)
            other.apply()
            #expect(await asked.settled() == [seconds])
            other.view.tearDown()
        }
        window.close()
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

    /// A record may hold a time before 1970: a clock set wrong, or a server that sends one.
    @Test func thePointerReadsAnyAxisThereCanBe() async {
        await #expect(processExitsWith: .success) {
            let ends: [(Int64, Int64)] = [
                (-5_000_000_000, 60_000_000_000), (.min, .max), (.min, .min + 1), (.max - 1, .max), (0, .max), (.min, 0),
            ]
            for (t0, t1) in ends {
                let axis = SpineAxis(t0: t0, t1: t1, width: 1000)
                for x in stride(from: -50 as CGFloat, through: 1050, by: 50) {
                    let shown = axis.shownTime(at: x)
                    precondition(shown >= t0 && shown <= t1)
                }
            }
        }
        let axis = SpineAxis(t0: -5 * Self.second, t1: 95 * Self.second, width: 1000)
        #expect(abs(axis.time(at: axis.x(for: 0))) < Self.second / 1000)
    }

    /// The images' end cuts the grain's last bin when lines before and after it share one.
    @Test func aKeptImageHoldsWhatAFreshViewWouldDraw() throws {
        let bench = Bench()
        // Enough lines for a bin to last half a second, all in the first half of the bench.
        for i in 0..<6000 { bench.record("tool_call", at: Self.start + Int64(i) * 300_000_000) }
        let bin = bench.series.binWidthNs
        #expect(bin > Self.second / 4)
        // The first line of the bin is what the images' end is drawn at; the second is past it.
        bench.now = (bench.now / bin + 1) * bin
        bench.record("tool_call", at: bench.now)
        bench.apply()
        let end = bench.view.drawnAxis?.t1
        bench.now += bin / 2
        for kind in ["tool_call", "model_call", "report"] { bench.record(kind, at: bench.now) }
        bench.apply()
        #expect(bench.view.drawnAxis?.t1 == end)
        let kept = try bench.strata()
        let fresh = try bench.freshStrata()
        for (stratum, name) in DesignCopy.strata.enumerated() {
            #expect(kept[stratum] == fresh[stratum], "\(name)")
        }
        bench.view.tearDown()
    }

    /// Wherever the end cuts the lines, each is counted in one column: any end, bins of any width.
    @Test func everyLineCountsOnceWhereverTheEndFalls() {
        var random = SplitMix64(state: 7)
        let day = 86_400 * Self.second
        // A computer a day old: its bins last long enough to hold several lines.
        var dayOld = GrainSeries()
        dayOld.append(lines: (0..<4_200).map { Self.line("host_reached", at: Int64($0) * day / 4_200) }[...], unreadableTimes: [])
        for round in 0..<200 {
            var series = round.isMultiple(of: 2) ? dayOld : GrainSeries()
            let count = Int.random(in: 1...40, using: &random)
            let base = Int64.random(in: 0..<day, using: &random)
            var times: [Int64] = []
            for _ in 0..<count { times.append(base + Int64.random(in: 0..<(60 * Self.second), using: &random)) }
            series.append(lines: times.map { Self.line("tool_call", at: $0) }[...], unreadableTimes: [])
            let end = base + Int64.random(in: 0..<(60 * Self.second), using: &random)
            let axis = GrainAxis(knots: [GrainKnot(timeNs: 0, x: 8), GrainKnot(timeNs: max(1, end), x: 992)])
            let columns = GrainBenchColumns.project(sources: [GrainBenchSource(series: series, fromNs: 0)], axis: axis, columnPitch: 2)
            #expect(columns.own[1].reduce(0, +) == UInt64(count), "round \(round)")
            let past = times.filter { $0 > end + series.binWidthNs }.count
            #expect(columns.own[1].last! >= UInt64(past), "round \(round)")
        }
    }

    private static func line(_ kind: String, at timeNs: Int64) -> RecordLine {
        Wire.recordLine(
            seq: 1, history: Wire.historyHex(1), eventSeq: 1, computer: 1, timeNs: timeNs, kind: kind, fields: [:], outside: "test")
    }

    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
