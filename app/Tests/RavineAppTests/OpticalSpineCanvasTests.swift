import AppKit
import Testing

@testable import RavineAppCore
@testable import RavineAppUI
@testable import RavineClient

/// What the workspace's spine draws again, and when: images are counted, on a clock the test holds.
@MainActor
@Suite struct OpticalSpineCanvasTests {
    static let second: Int64 = 1_000_000_000
    static let start: Int64 = 1_790_000_000 * second

    /// Test-local coalescing grain binner matching Zig's midpoint projection behavior.
    struct TestGrainBinner: Sendable {
        static let binCapacity = 4_096
        private static let deniedFlag: UInt8 = 1 << 0
        private static let controlFlag: UInt8 = 1 << 1
        private static let unreadableFlag: UInt8 = 1 << 2
        private static let gapFlag: UInt8 = 1 << 3

        private struct Bin: Sendable {
            var counts = SIMD8<UInt64>.zero
            var flags: UInt8 = 0
            var first: Int64 = .max
            var last: Int64 = .min

            mutating func record(at time: Int64, stratum: Int?, flags: UInt8) {
                first = min(first, time)
                last = max(last, time)
                self.flags |= flags
                if let stratum { counts[stratum] += 1 }
            }

            mutating func merge(_ other: Bin) {
                counts &+= other.counts
                flags |= other.flags
                first = min(first, other.first)
                last = max(last, other.last)
            }
        }

        private var bins: [Int64: Bin] = [:]
        private(set) var binWidthNs: Int64 = 1_000_000

        mutating func record(_ kind: String, at timeNs: Int64, denied: Bool = false) {
            let stratum: Int?
            var flags: UInt8 = 0
            switch kind {
            case "model_call": stratum = 0
            case "tool_call": stratum = 1
            case "file_change": stratum = 2
            case "host_reached":
                if denied {
                    stratum = nil
                    flags = Self.deniedFlag
                } else {
                    stratum = 3
                }
            case "report": stratum = 4
            case "gap":
                stratum = nil
                flags = Self.gapFlag
            default:
                stratum = nil
                flags = Self.controlFlag
            }
            let index = Self.floorDividing(timeNs, by: binWidthNs)
            bins[index, default: Bin()].record(at: timeNs, stratum: stratum, flags: flags)
            while bins.count > Self.binCapacity { coalesce() }
        }

        private mutating func coalesce() {
            var merged: [Int64: Bin] = [:]
            for (index, bin) in bins { merged[index >> 1, default: Bin()].merge(bin) }
            bins = merged
            binWidthNs *= 2
        }

        private static func floorDividing(_ value: Int64, by divisor: Int64) -> Int64 {
            let quotient = value / divisor
            return value % divisor < 0 ? quotient - 1 : quotient
        }

        func project(columnCount: Int, t0: Int64, t1: Int64, keepsLater: Bool = false) -> GrainProjection {
            var result = GrainProjection(columnCount: max(0, columnCount))
            guard columnCount > 0, t1 >= t0 else { return result }
            let span = UInt64(bitPattern: t1 &- t0)
            for bin in bins.values where bin.last >= t0 && (keepsLater || bin.first <= t1) {
                let start = UInt64(bitPattern: max(bin.first, t0) &- t0)
                let end = UInt64(bitPattern: (keepsLater ? bin.last : min(bin.last, t1)) &- t0)
                let offset = start + (end - start) / 2
                let column: Int
                if offset > span { column = columnCount - 1 }
                else if span == 0 { column = 0 }
                else if offset == span { column = columnCount - 1 }
                else {
                    let product = offset.multipliedFullWidth(by: UInt64(columnCount))
                    column = Int(span.dividingFullWidth(product).quotient)
                }
                for stratum in 0..<5 { result.densities[stratum][column] += bin.counts[stratum] }
                if bin.flags & Self.deniedFlag != 0 { result.denied[column] = true }
                if bin.flags & Self.controlFlag != 0 { result.control[column] = true }
                if bin.flags & Self.unreadableFlag != 0 { result.unreadable[column] = true }
                if bin.flags & Self.gapFlag != 0 { result.gap[column] = true }
            }
            return result
        }

        func source(fromNs: Int64? = nil, throughNs: Int64? = nil, isAncestor: Bool = false) -> GrainBenchSource {
            let snapshot = self
            return GrainBenchSource(fromNs: fromNs, throughNs: throughNs, isAncestor: isAncestor) { count, t0, t1, keepsLater in
                snapshot.project(columnCount: count, t0: t0, t1: t1, keepsLater: keepsLater)
            }
        }
    }

    /// The spine of a computer an hour old unless told otherwise, whose bench is 1000 points wide:
    /// 3.6 seconds a point.
    @MainActor
    final class Bench {
        let view = SpineCanvas()
        var now: Int64
        private(set) var binner = TestGrainBinner()
        private var seq: UInt64 = 0
        private var lastLineNs = start

        init(age: Int64 = 3600 * second) {
            now = start + age
            view.clock = { [unowned self] in now }
            view.appearance = NSAppearance(named: .darkAqua)
            view.frame = CGRect(x: 0, y: 0, width: 1000, height: DesignTokens.Layout.spineHeight)
            for kind in ["model_call", "tool_call", "file_change", "host_reached", "report"] { record(kind, at: start + 60 * second) }
        }

        func record(_ kind: String, at timeNs: Int64, denied: Bool = false) {
            seq += 1
            binner.record(kind, at: timeNs, denied: denied)
            lastLineNs = max(lastLineNs, timeNs)
        }

        /// Hands the view what the workspace would, and returns how many images it drew for it.
        @discardableResult
        func apply(lens: ComputerLens = .record, selected: Int64? = nil, isLive: Bool = true) -> Int {
            let before = view.drawnImages
            view.apply(model(lens: lens, selected: selected, isLive: isLive))
            return view.drawnImages - before
        }

        private func model(lens: ComputerLens, selected: Int64?, isLive: Bool = true) -> OpticalSpineModel {
            OpticalSpineModel(
                computerId: 1,
                lineage: [OpticalSpineSegment(computerId: 1, name: "agent-1", startNs: start, endNs: nil, isOwn: true)],
                marks: [OpticalSpineMark(id: 1, computerId: 1, createdAtNs: start + 600 * second, trigger: .asked, isOwn: true, name: nil)],
                way: ReceiptWay(.init(id: 1, forkedAt: nil, checkpoints: []), ancestors: []),
                ownStartNs: start, t0Ns: start, t1Ns: max(lastLineNs, start + 60 * second), isLive: isLive,
                sources: [binner.source(fromNs: start)], grainVersion: seq, gapTimesNs: [],
                activeLens: lens, activeSpan: nil,
                selectedLineSpan: selected.map { SelectedRecordTimeSpan(computerId: 1, startNs: $0, endNs: $0) },
                verifyFailTimeNs: nil, verifyFailSeq: nil, recorderBehind: false, recorderBehindFromNs: nil)
        }

        /// Every layer of the bench, the lowest first: the two of the ground, five strata, the chrome, then
        /// the overlays.
        var layers: [CALayer] { view.layer?.sublayers ?? [] }

        /// The overlay filled with `color`, when it shows.
        func shown(_ color: CGColor) -> CAShapeLayer? {
            layers.compactMap { $0 as? CAShapeLayer }.first { $0.path != nil && $0.fillColor == color }
        }

        /// What each stratum's layer holds, from Model to Report.
        func strata() throws -> [Data] {
            try Self.strata(of: view)
        }

        /// What a view that never drew before holds for the same lines, at the same moment.
        func freshStrata() throws -> [Data] {
            let fresh = SpineCanvas()
            fresh.clock = { [unowned self] in now }
            fresh.appearance = view.appearance
            fresh.frame = view.frame
            fresh.apply(model(lens: .record, selected: nil))
            return try Self.strata(of: fresh)
        }

        private static func strata(of view: SpineCanvas) throws -> [Data] {
            let images = try #require(view.layer?.sublayers)
            return try images[2...6].map { layer in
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
            view.onJump = { _, timeNs in opened = timeNs }
            view.mouseDown(with: try pointer(.leftMouseDown, x: x))
            view.mouseUp(with: try pointer(.leftMouseUp, x: x))
            return try #require(opened)
        }

        /// What the readout says with the pointer at `x`.
        func hover(x: CGFloat) throws -> String {
            var readout: OpticalSpineReadout?
            view.onReadout = { readout = $0 }
            view.mouseExited(with: try pointer(.mouseMoved, x: x))
            view.mouseMoved(with: try pointer(.mouseMoved, x: x))
            return try #require(readout).value
        }
    }

    /// A computer whose first checkpoint is two weeks old, and one of a year and a half: every mark
    /// under the spine is told from the others, and is a date.
    @Test func theSpineSaysTheDay() throws {
        var calendar = WorkbenchFormat.calendar()
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Paris"))
        func ns(_ year: Int, _ month: Int, _ day: Int, _ hour: Int) throws -> Int64 {
            Int64(try #require(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)))
                .timeIntervalSince1970) * 1_000_000_000
        }
        // The bench of a window 1,260 points wide. The clock is put back on 25 October.
        func texts(_ t0: Int64, _ t1: Int64) -> [String] {
            SpineAxis(t0: t0, t1: t1, width: 1_260 - 158 - 420).ticks(calendar: calendar).map(\.text)
        }
        let twoWeeks = texts(try ns(2026, 10, 14, 9), try ns(2026, 10, 28, 9))
        #expect(twoWeeks.count >= 6 && Set(twoWeeks).count == twoWeeks.count, "\(twoWeeks)")
        #expect(twoWeeks.allSatisfy { $0.hasSuffix(" Oct") }, "\(twoWeeks)")
        let long = texts(try ns(2025, 4, 3, 9), try ns(2026, 10, 14, 9))
        #expect(long.contains("Jan 2026") && Set(long).count >= 4, "\(long)")
        // Within a day the marks are the clock's, and the day's first is its date.
        #expect(texts(try ns(2026, 10, 14, 20), try ns(2026, 10, 15, 4)).contains("15 Oct"))
        #expect(texts(try ns(2026, 10, 14, 9), try ns(2026, 10, 14, 10)).contains("09:30"))
    }

    /// What the pointer reads names the day of a moment that is not today.
    @Test func aReadoutOfAnotherDaySaysIt() throws {
        let day: Int64 = 86_400_000_000_000
        let now = GrainBenchClock.nowNs()
        #expect(OpticalSpineReadout.at(now, title: "Checkpoint", value: "#12 · 14:02", nowNs: now).title == "Checkpoint")
        let old = OpticalSpineReadout.at(now - 14 * day, title: "Checkpoint", value: "#12 · 14:02", nowNs: now)
        #expect(old.title == "\(try #require(WorkbenchFormat.dayUnlessToday(ns: now - 14 * day, nowNs: now))) · Checkpoint")
        #expect(old.value == "#12 · 14:02")
    }

    /// The five strata and the chrome.
    static let everyImage = 6

    @Test func aNewLineDrawsItsStratumAlone() {
        let bench = Bench()
        #expect(bench.apply() == Self.everyImage)
        bench.now += Self.second
        bench.record("tool_call", at: bench.now)
        #expect(bench.apply() == 1)
        // A refused host is a mark of the chrome, and no line of a stratum.
        bench.now += Self.second
        bench.record("host_reached", at: bench.now, denied: true)
        #expect(bench.apply() == 1)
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
        #expect(bench.apply(lens: .diff) > 0 && bench.view.drawnAxis?.t1 == bench.now)
        #expect(bench.apply(lens: .network) == 0)
    }

    /// Each stratum sits at its own pitch under the rail, and a lens dims the ones it does not read.
    @Test func eachStratumIsALayerThatALensDims() {
        let bench = Bench()
        for lens in ComputerLens.allCases {
            bench.apply(lens: lens)
            let strata = bench.layers[2...6]
            #expect(strata.map(\.opacity) == GrainBenchStyle.opacities(emphasized: GrainBenchStyle.emphasizedStrata(for: lens)), "\(lens)")
            for (index, layer) in strata.enumerated() {
                #expect(layer.frame.minY == DesignGeometry.GrainBench.strataTop + CGFloat(index) * DesignGeometry.GrainBench.stratumPitch)
                #expect(layer.frame.height == DesignGeometry.GrainBench.stratumPitch)
            }
        }
    }

    @Test func aRefusedHostIsACarmineMarkOfTheChrome() throws {
        let bench = Bench()
        bench.apply()
        let carmine = Palette(isDark: true).swatch(.carmine)
        // On a screen of one pixel to a point the mark falls between two rows, at half strength each.
        func marks() throws -> Int {
            let contents = try #require(bench.layers[7].contents)
            return Wave2OverviewSpineV3Tests.pixels(in: contents as! CGImage, near: carmine, alphaOver: 60)
        }
        #expect(try marks() == 0)
        bench.record("host_reached", at: bench.now, denied: true)
        bench.apply()
        #expect(try marks() > 0)
    }

    @Test func theNeedleIsClayOnlyWhileALineIsSelected() throws {
        let bench = Bench()
        let clay = Palette(isDark: true).swatch(.clay).cgColor
        let moment = Self.start + 900 * Self.second
        bench.apply(selected: moment)
        let x = try #require(bench.view.drawnAxis?.x(for: moment))
        #expect(abs(try #require(bench.shown(clay)?.path?.boundingBox).midX - x) <= 3)
        bench.apply()
        #expect(bench.shown(clay) == nil)
    }

    @Test func aBenchThatIsNotLiveEndsAtItsNewestLine() {
        let bench = Bench()
        bench.record("tool_call", at: Self.start + 1800 * Self.second)
        bench.apply(isLive: false)
        #expect(bench.view.drawnAxis?.t1 == Self.start + 1800 * Self.second)
        bench.apply()
        #expect(bench.view.drawnAxis?.t1 == bench.now)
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
        #expect(bench.apply() > 0, "the images whose columns moved, and the chrome")
        #expect(bench.view.drawnAxis?.t1 == bench.now)
    }

    @Test func aNewSizeOrPaletteDrawsEverythingAgain() {
        let bench = Bench()
        #expect(bench.apply() == Self.everyImage)
        var before = bench.view.drawnImages
        bench.view.setFrameSize(NSSize(width: 700, height: DesignTokens.Layout.spineHeight))
        #expect(bench.view.drawnImages - before == Self.everyImage)
        before = bench.view.drawnImages
        bench.view.appearance = NSAppearance(named: .aqua)
        bench.view.displayIfNeeded()
        #expect(bench.view.drawnImages - before == Self.everyImage)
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
        let bin = bench.binner.binWidthNs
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
    }

    /// Wherever the end cuts the lines, each is counted in one column: any end, bins of any width.
    @Test func everyLineCountsOnceWhereverTheEndFalls() {
        var random = SplitMix64(state: 7)
        let day = 86_400 * Self.second
        // A computer a day old: its bins last long enough to hold several lines.
        var dayOld = TestGrainBinner()
        for i in 0..<4_200 { dayOld.record("host_reached", at: Int64(i) * day / 4_200) }
        for round in 0..<200 {
            var binner = round.isMultiple(of: 2) ? dayOld : TestGrainBinner()
            let count = Int.random(in: 1...40, using: &random)
            let base = Int64.random(in: 0..<day, using: &random)
            var times: [Int64] = []
            for _ in 0..<count { times.append(base + Int64.random(in: 0..<(60 * Self.second), using: &random)) }
            for time in times { binner.record("tool_call", at: time) }
            let end = base + Int64.random(in: 0..<(60 * Self.second), using: &random)
            let axis = GrainAxis(knots: [GrainKnot(timeNs: 0, x: 8), GrainKnot(timeNs: max(1, end), x: 992)])
            let columns = GrainBenchColumns.project(sources: [binner.source(fromNs: 0)], axis: axis, columnPitch: 2)
            #expect(columns.own[1].reduce(0, +) == UInt64(count), "round \(round)")
            let past = times.filter { $0 > end + binner.binWidthNs }.count
            #expect(columns.own[1].last! >= UInt64(past), "round \(round)")
        }
    }

    // MARK: The receipts the pointer opens

    /// A spine 1000 points wide whose checkpoints stand each at its place, and what the pointer opens
    /// and shows on it.
    @MainActor
    private final class Rail {
        let view = SpineCanvas()
        let model: OpticalSpineModel
        private(set) var shown: [String] = []

        /// `own` and `came` are the checkpoints of the computer and of the one it was forked from at
        /// `forkedAt`, each with the checkpoint it came from and the minute it was taken.
        init(own: [(id: UInt64, parent: UInt64?, minute: Int64)], came: [(id: UInt64, parent: UInt64?, minute: Int64)] = [],
             forkedAt: UInt64? = nil, receipt: ReceiptSpan? = nil) {
            func rows(_ list: [(id: UInt64, parent: UInt64?, minute: Int64)]) -> [CheckpointRow] {
                list.map {
                    try! RavineJSON.decoder().decode(
                        CheckpointRow.self,
                        from: PresenterTestWire.checkpointRow(
                            id: $0.id, createdAtNs: start + $0.minute * 60 * second, trigger: .asked, label: nil, parent: $0.parent
                        ).json())
                }
            }
            let way = ReceiptWay(
                .init(id: 2, forkedAt: forkedAt, checkpoints: rows(own)), ancestors: [.init(id: 1, forkedAt: nil, checkpoints: rows(came))])
            let marks = (rows(came).map { ($0, false) } + rows(own).map { ($0, true) })
                .sorted { ($0.0.createdAtNs, $0.0.id) < ($1.0.createdAtNs, $1.0.id) }
                .map { OpticalSpineMark(id: $0.0.id, computerId: $0.1 ? 2 : 1, createdAtNs: $0.0.createdAtNs, trigger: .asked, isOwn: $0.1, name: nil) }
            model = OpticalSpineModel(
                computerId: 2, lineage: [OpticalSpineSegment(computerId: 2, name: "b", startNs: start, endNs: nil, isOwn: true)],
                marks: marks, way: way, ownStartNs: start, t0Ns: start, t1Ns: start + 3600 * second, isLive: false, sources: [], grainVersion: 0,
                gapTimesNs: [], activeLens: .record, activeSpan: receipt, verifyFailTimeNs: nil, verifyFailSeq: nil,
                recorderBehind: false, recorderBehindFromNs: nil)
            view.frame = CGRect(x: 0, y: 0, width: 1000, height: DesignTokens.Layout.spineHeight)
            view.onReadout = { [unowned self] in if let readout = $0, readout.title == "Receipt" { shown.append(readout.value) } }
            view.apply(model)
        }

        func x(_ minute: Double) -> CGFloat {
            SpineAxis(t0: model.t0Ns, t1: model.t1Ns, width: 1000).x(for: start + Int64(minute * 60) * second)
        }

        private func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, shift: Bool) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: view.bounds.height - y), modifierFlags: shift ? .shift : [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }

        private func opened(_ act: () -> Void) -> ReceiptSpan? {
            var opened: ReceiptSpan?
            view.onOpenReceipt = { opened = $0 }
            act()
            return opened
        }

        func click(_ minute: Double, shift: Bool = false) -> ReceiptSpan? {
            opened {
                view.mouseDown(with: event(.leftMouseDown, x: x(minute), y: 4, shift: shift))
                view.mouseUp(with: event(.leftMouseUp, x: x(minute), y: 4, shift: shift))
            }
        }

        /// What a drag opens. What it showed last is that.
        func drag(_ from: Double, _ to: Double, sourceLocation: SourceLocation = #_sourceLocation) -> ReceiptSpan? {
            let y = DesignGeometry.GrainBench.strataTop + 4
            shown = []
            let opened = opened {
                view.mouseDown(with: event(.leftMouseDown, x: x(from), y: y, shift: false))
                view.mouseDragged(with: event(.leftMouseDragged, x: x(to), y: y, shift: false))
                view.mouseUp(with: event(.leftMouseUp, x: x(to), y: y, shift: false))
            }
            #expect(shown.last == opened.map { "\($0.from.map { "#\($0)" } ?? "start") → #\($0.to)" }, sourceLocation: sourceLocation)
            return opened
        }
    }

    /// #1, #2, #3, then a restore to #1, #4 and #5.
    private static func restored(_ receipt: ReceiptSpan? = nil) -> Rail {
        Rail(own: [(1, nil, 10), (2, 1, 20), (3, 2, 30), (4, 1, 40), (5, 4, 50)], receipt: receipt)
    }

    /// A drag shows the receipt it opens, and both begin at a checkpoint the disk went through: never
    /// on the branch a restore left.
    @Test func aDragShowsTheReceiptItOpens() {
        // A sweep: the start nearest to where it began, of those on the way to its end.
        #expect(Self.restored().drag(31, 50) == ReceiptSpan(from: 4, to: 5))
        #expect(Self.restored().drag(22, 41) == ReceiptSpan(from: 1, to: 4))
        #expect(Self.restored().drag(22, 31) == ReceiptSpan(from: 2, to: 3))
        #expect(Self.restored().drag(2, 11) == ReceiptSpan(endingAt: 1))
        // The start: over the branch left behind it stays on the way.
        #expect(Self.restored(ReceiptSpan(from: 4, to: 5)).drag(40, 23) == ReceiptSpan(from: 1, to: 5))
        #expect(Self.restored(ReceiptSpan(from: 4, to: 5)).drag(40, 32) == ReceiptSpan(from: 4, to: 5))
        // The end: past the restore, the start goes back to where the two branches part.
        #expect(Self.restored(ReceiptSpan(from: 2, to: 3)).drag(30, 40) == ReceiptSpan(from: 1, to: 4))
        #expect(Self.restored(ReceiptSpan(from: 1, to: 4)).drag(40, 49) == ReceiptSpan(from: 1, to: 5))
        // The whole receipt: as many checkpoints long as it was, counted along the way.
        #expect(Self.restored(ReceiptSpan(from: 1, to: 4)).drag(25, 35) == ReceiptSpan(from: 4, to: 5))
        #expect(Self.restored(ReceiptSpan(from: 4, to: 5)).drag(45, 35) == ReceiptSpan(from: 1, to: 4))
        #expect(Self.restored(ReceiptSpan(from: 1, to: 5)).drag(30, 20) == ReceiptSpan(from: 1, to: 5), "#4 has no two before it")
    }

    @Test func aClickOpensFromWhereTheEngineBegins() {
        #expect(Self.restored().click(40) == ReceiptSpan(from: 1, to: 4))
        #expect(Self.restored().click(50) == ReceiptSpan(from: 4, to: 5))
        #expect(Self.restored().click(10) == ReceiptSpan(endingAt: 1))
        // With Shift the end nearer to the click moves.
        #expect(Self.restored(ReceiptSpan(from: 4, to: 5)).click(30, shift: true) == ReceiptSpan(from: 1, to: 5), "from the last before #3")
        #expect(Self.restored(ReceiptSpan(from: 1, to: 3)).click(40, shift: true) == ReceiptSpan(from: 1, to: 4))
        #expect(Self.restored(ReceiptSpan(from: 1, to: 2)).click(30, shift: true) == ReceiptSpan(from: 1, to: 3))
        // Computer 2, forked at #2 of a computer that was restored to #1 before.
        let fork = Rail(own: [(5, 4, 50), (6, 5, 55)], came: [(1, nil, 10), (2, 1, 20), (3, 2, 30), (4, 1, 40)], forkedAt: 4)
        #expect(fork.click(10) == ReceiptSpan(from: 1, to: 5))
        #expect(fork.click(30) == ReceiptSpan(from: 1, to: 5))
        #expect(fork.click(55) == ReceiptSpan(from: 5, to: 6))
    }

    /// The Mac's clock went back an hour between #2 and #3: the parent stands after its child.
    @Test func aClockSetBackLosesNoReceipt() {
        func rail(_ receipt: ReceiptSpan? = nil) -> Rail { Rail(own: [(1, nil, 10), (2, 1, 50), (3, 2, 18), (4, 3, 30)], receipt: receipt) }
        #expect(rail().click(18) == ReceiptSpan(from: 2, to: 3))
        #expect(rail(ReceiptSpan(from: 3, to: 4)).drag(18, 49) == ReceiptSpan(from: 2, to: 4))
        #expect(rail(ReceiptSpan(from: 1, to: 4)).click(18, shift: true) == ReceiptSpan(from: 3, to: 4))
        // #2 and #4 stand before their parents, and #3 was taken after a restore to #1: no checkpoint
        // on the way to #3 is older than #2, so the receipt begins where the engine begins one of #3.
        let parted = Rail(own: [(1, nil, 50), (2, 1, 18), (4, 2, 22), (3, 1, 30)], receipt: ReceiptSpan(from: 2, to: 4))
        #expect(parted.drag(22, 30) == ReceiptSpan(from: 1, to: 3))
    }

    @Test func damagesReadsPresenterBridgeVerifyFailureAndDamagedAncestor() async throws {
        let h = try PresenterHarness()
        defer { Task { await h.close() } }
        h.stageProjection(PresenterTestWire.projection(computers: [
            PresenterTestWire.computerRow(id: 1, name: "base", lastCheckpoint: 10),
            PresenterTestWire.computerRow(id: 2, name: "child", parentComputer: 1, parentCheckpoint: 10),
        ]))
        h.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 10, createdAtNs: Self.start + 100 * Self.second),
        ], computer: 1)
        h.backend.modifyRecord(computer: 1) { record in
            record.rows = [
                PresenterTestWire.recordRow(seq: 15, computer: 1, timeNs: Self.start + 150 * Self.second, kind: "tool_call"),
                PresenterTestWire.recordRow(seq: 5, computer: 1, timeNs: Self.start + 50 * Self.second, kind: "tool_call"),
            ]
        }
        // Ancestor damage before the fork checkpoint appears in child's damages.
        h.backend.stageCheck(computer: 1, check: PresenterCheck(isUnchecked: false, badSeq: 5, checkedLines: 20))
        h.backend.stageCheck(computer: 2, check: nil, damagedAbove: 1)
        h.sync()
        let beforeFork = OpticalSpineModel.damages(h.bridge, 2)
        #expect(beforeFork.count == 1)
        #expect(beforeFork.first?.computer == 1 && beforeFork.first?.seq == 5 && beforeFork.first?.timeNs == Self.start + 50 * Self.second)

        // Ancestor damage strictly after the fork checkpoint is excluded from child's past.
        h.backend.stageCheck(computer: 1, check: PresenterCheck(isUnchecked: false, badSeq: 15, checkedLines: 20))
        h.sync()
        #expect(OpticalSpineModel.damages(h.bridge, 2).isEmpty)

        // An unchecked failure is not confirmed damage; a confirmed failure on child itself is reported.
        h.backend.stageCheck(computer: 2, check: PresenterCheck(isUnchecked: true, failure: "record_behind"), damagedAbove: 1)
        h.sync()
        #expect(OpticalSpineModel.damages(h.bridge, 2).isEmpty)
        h.backend.modifyRecord(computer: 2) { record in
            record.rows = [
                PresenterTestWire.recordRow(seq: 20, computer: 2, timeNs: Self.start + 200 * Self.second, kind: "model_call"),
            ]
        }
        h.backend.stageCheck(computer: 2, check: PresenterCheck(isUnchecked: false, badSeq: 20, checkedLines: 25), damagedAbove: 1)
        h.sync()
        let own = OpticalSpineModel.damages(h.bridge, 2)
        #expect(own.count == 1 && own[0].computer == 2 && own[0].seq == 20 && own[0].timeNs == Self.start + 200 * Self.second)
        await h.close()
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
