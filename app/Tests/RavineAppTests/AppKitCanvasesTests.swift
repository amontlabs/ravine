import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// The canvases of Optical Hardware as AppKit views: what each draws in both themes, what it draws again
/// and when, and what the pointer and the keyboard do on it.
@MainActor
@Suite(.serialized) struct AppKitCanvasesTests {
    nonisolated static let second: Int64 = 1_000_000_000
    nonisolated static let minute: Int64 = 60 * second
    nonisolated static let start: Int64 = 1_790_000_000 * second

    enum Theme: String, CaseIterable, Sendable {
        case dark, light

        @MainActor var appearance: NSAppearance { NSAppearance(named: self == .dark ? .darkAqua : .aqua)! }

        @MainActor var palette: Palette {
            let view = NSView()
            view.appearance = appearance
            return view.look
        }
    }

    // MARK: What the tests read

    /// A window far from every screen, seen or not as the test says.
    final class Stage: NSWindow {
        var isSeen = true {
            didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
        }
        override var occlusionState: NSWindow.OcclusionState { isSeen ? .visible : [] }
        /// A window that is not key keeps a press for itself.
        override var isKeyWindow: Bool { true }

        convenience init(_ view: NSView, _ theme: Theme = .dark, size: CGSize? = nil) {
            _ = NSApplication.shared
            let size = size ?? view.frame.size
            self.init(
                contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size), styleMask: [.borderless],
                backing: .buffered, defer: false)
            isReleasedWhenClosed = false
            animationBehavior = .none
            appearance = theme.appearance
            contentView = NSView(frame: NSRect(origin: .zero, size: size))
            contentView?.addSubview(view)
        }

        /// Sends the window a press or a move of the mouse at `place` of `view`.
        func send(_ type: NSEvent.EventType, at place: CGPoint, of view: NSView) {
            sendEvent(AppKitCanvasesTests.mouse(type, at: place, of: view))
        }
    }

    static func mouse(_ type: NSEvent.EventType, at place: CGPoint, of view: NSView, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: view.convert(place, to: nil), modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    static func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow? = nil) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window?.windowNumber ?? 0,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
    }

    /// The pixels of an image, from its top left corner.
    struct Pixels {
        let width: Int
        let height: Int
        /// Pixels to a point.
        let scale: CGFloat
        private let bytes: [UInt8]

        init(_ image: CGImage, scale: CGFloat) {
            width = image.width
            height = image.height
            self.scale = scale
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            CGContext(
                data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                .draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            self.bytes = bytes
        }

        /// What `view` shows, with its layers and its subviews.
        @MainActor init(_ view: NSView) throws {
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            self.init(try #require(bitmap.cgImage), scale: CGFloat(bitmap.pixelsHigh) / view.bounds.height)
        }

        /// How many pixels of `room`, in points, `holds` is true of.
        private func count(in room: CGRect?, _ holds: ([Int], Int) -> Bool) -> Int {
            let room = room.map { CGRect(x: $0.minX * scale, y: $0.minY * scale, width: $0.width * scale, height: $0.height * scale) }
                ?? CGRect(x: 0, y: 0, width: width, height: height)
            let kept = room.intersection(CGRect(x: 0, y: 0, width: width, height: height)).integral
            guard !kept.isEmpty else { return 0 }
            var count = 0
            for y in Int(kept.minY)..<Int(kept.maxY) {
                for x in Int(kept.minX)..<Int(kept.maxX) {
                    let at = (y * width + x) * 4, alpha = Int(bytes[at + 3])
                    if holds(alpha == 0 ? [0, 0, 0] : (0..<3).map { Int(bytes[at + $0]) * 255 / alpha }, alpha) { count += 1 }
                }
            }
            return count
        }

        func inked(in room: CGRect? = nil) -> Int { count(in: room) { _, alpha in alpha > 20 } }

        /// The pixels within a few steps of `swatch`, of an opacity over `least`. On a screen of one pixel to
        /// a point a mark may fall between two rows, at half its strength.
        func near(_ swatch: Swatch, in room: CGRect? = nil, over least: Int = 120) -> Int {
            let target = [swatch.red, swatch.green, swatch.blue].map { Int(($0 * 255).rounded()) }
            return count(in: room) { color, alpha in alpha > least && zip(color, target).allSatisfy { abs($0 - $1) <= 26 } }
        }
    }

    static func line(_ kind: String, at timeNs: Int64, _ fields: [String: Any] = [:]) -> RecordLine {
        Wire.recordLine(
            seq: 1, history: Wire.historyHex(1), eventSeq: 1, computer: 1, timeNs: timeNs, kind: kind,
            is: kind == "report" ? "report" : "fact", fields: fields, outside: "test")
    }

    /// Pure in-memory grain projector for canvas tests (decoupled from legacy store/series types).
    struct TestGrain: Sendable {
        enum SampleKind: Sendable {
            case stratum(Int), denied, control, unreadable, gap
        }

        let samples: [(timeNs: Int64, kind: SampleKind)]
        let gapTimes: [Int64]

        init(_ lines: [RecordLine], unreadable: [Int64] = []) {
            var out: [(Int64, SampleKind)] = []
            var gaps: [Int64] = []
            for line in lines {
                switch EpistemicClassifier.classify(recordLine: line) {
                case .report:
                    out.append((line.timeNs, .stratum(4)))
                case .gap:
                    out.append((line.timeNs, .gap))
                    gaps.append(line.timeNs)
                case .fact:
                    switch line.kind {
                    case .modelCall: out.append((line.timeNs, .stratum(0)))
                    case .toolCall: out.append((line.timeNs, .stratum(1)))
                    case .fileChange: out.append((line.timeNs, .stratum(2)))
                    case .hostReached:
                        if line.hostOutcome == .refused {
                            out.append((line.timeNs, .denied))
                        } else if line.hostOutcome == .reached {
                            out.append((line.timeNs, .stratum(3)))
                        }
                    default:
                        out.append((line.timeNs, .control))
                    }
                case .opinion, .unreadable:
                    break
                }
            }
            for t in unreadable { out.append((t, .unreadable)) }
            samples = out
            gapTimes = gaps
        }

        func project(columnCount: Int, t0: Int64, t1: Int64, keepsLater: Bool = false) -> GrainProjection {
            var out = GrainProjection(columnCount: columnCount)
            guard columnCount > 0, t1 >= t0 else { return out }
            let span = TimelineAxis.span(t0, t1)
            for (t, kind) in samples {
                if t < t0 { continue }
                if t > t1 && !keepsLater { continue }
                let col: Int = if t > t1 {
                    columnCount - 1
                } else if span <= 0 {
                    0
                } else {
                    min(columnCount - 1, max(0, Int((TimelineAxis.span(t0, t) / span) * Double(columnCount))))
                }
                switch kind {
                case .stratum(let s): out.densities[s][col] &+= 1
                case .denied: out.denied[col] = true
                case .control: out.control[col] = true
                case .unreadable: out.unreadable[col] = true
                case .gap: out.gap[col] = true
                }
            }
            return out
        }

        func benchSource(fromNs: Int64? = nil, throughNs: Int64? = nil, isAncestor: Bool = false) -> GrainBenchSource {
            GrainBenchSource(fromNs: fromNs, throughNs: throughNs, isAncestor: isAncestor) { count, t0, t1, keepsLater in
                project(columnCount: count, t0: t0, t1: t1, keepsLater: keepsLater)
            }
        }

        var timelineSource: TimelineCanvas.GrainSource {
            TimelineCanvas.GrainSource(source: benchSource(), gapTimes: { gapTimes })
        }
    }

    static func grainSource(_ lines: [RecordLine], unreadable: [Int64] = []) -> TimelineCanvas.GrainSource {
        TestGrain(lines, unreadable: unreadable).timelineSource
    }

    static func grainBenchSource(
        _ lines: [RecordLine], unreadable: [Int64] = [], fromNs: Int64? = nil, throughNs: Int64? = nil, isAncestor: Bool = false
    ) -> GrainBenchSource {
        TestGrain(lines, unreadable: unreadable).benchSource(fromNs: fromNs, throughNs: throughNs, isAncestor: isAncestor)
    }

    static func checkpoint(
        _ id: UInt64, at timeNs: Int64, _ trigger: String = "asked", parent: UInt64? = nil, label: String? = nil
    ) -> CheckpointRow {
        Wire.decode(CheckpointRow.self, [
            "id": id, "created_at_ns": timeNs, "trigger": trigger, "label": label.map { $0 as Any } ?? NSNull(),
            "parent": Wire.null(parent),
        ])
    }

    // MARK: - Grain

    /// Three columns: one line, two lines and four, of the computer itself and of the one it came from.
    private static func columns(own: [UInt64], ancestor: [UInt64] = [0, 0, 0], in stratum: Int) -> GrainBenchColumns {
        var columns = GrainBenchColumns()
        columns.xs = [2.4, 10, 20]
        for each in 0..<5 {
            columns.own[each] = each == stratum ? own : [0, 0, 0]
            columns.ancestor[each] = each == stratum ? ancestor : [0, 0, 0]
        }
        return columns
    }

    @Test(arguments: Theme.allCases) func aColumnIsTallerWithMoreLinesAndAReportIsDotted(_ theme: Theme) throws {
        var raster = GrainRaster()
        func strata(_ columns: GrainBenchColumns) throws -> [Pixels] {
            try raster.redraw(columns, width: 40, palette: theme.palette, scale: 2).map { Pixels(try #require($0.image), scale: 2) }
        }
        func bars(_ pixels: Pixels) -> [Int] {
            [2, 10, 20].map { pixels.inked(in: CGRect(x: $0, y: 0, width: 1, height: 6)) }
        }
        let facts = try strata(Self.columns(own: [1, 2, 4], in: 1))
        #expect(facts.map(\.height) == Array(repeating: 12, count: 5))
        // Two pixels wide: 2, 3 and 4 points tall.
        #expect(bars(facts[1]) == [8, 12, 16])
        #expect(facts[1].inked() == 36, "nothing beside the bars")
        #expect(facts[0].inked() == 0 && facts[4].inked() == 0)

        // Two specks and nothing between them, however many reports.
        let reports = try strata(Self.columns(own: [1, 0, 4], ancestor: [0, 1, 0], in: 4))
        #expect(bars(try #require(reports.last)) == [8, 8, 8])
        #expect(try #require(reports.last).inked(in: CGRect(x: 0, y: 2.5, width: 40, height: 1)) == 0)

        // What came with a fork is fainter than what the computer did.
        let ink = theme.palette.swatch(.ink)
        let forked = try strata(Self.columns(own: [1, 0, 0], ancestor: [0, 1, 0], in: 0))[0]
        #expect(forked.near(ink, in: CGRect(x: 2, y: 0, width: 1, height: 6)) == 8)
        #expect(forked.near(ink, in: CGRect(x: 10, y: 0, width: 1, height: 6)) == 0)
        #expect(bars(forked)[1] == 8)
    }

    @Test func aStratumIsRasteredAgainOnlyWhenWhatItShowsChanged() {
        var raster = GrainRaster()
        func redrawn(_ columns: GrainBenchColumns, _ theme: Theme = .dark, width: CGFloat = 40, scale: CGFloat = 2) -> [Int] {
            raster.redraw(columns, width: width, palette: theme.palette, scale: scale).map(\.stratum)
        }
        #expect(redrawn(Self.columns(own: [1, 0, 0], in: 1)) == [0, 1, 2, 3, 4])
        #expect(redrawn(Self.columns(own: [1, 0, 0], in: 1)) == [])
        #expect(redrawn(Self.columns(own: [1, 1, 0], in: 1)) == [1])
        #expect(redrawn(Self.columns(own: [1, 1, 0], in: 1), .light) == [0, 1, 2, 3, 4])
        #expect(redrawn(Self.columns(own: [1, 1, 0], in: 1), .light, scale: 1) == [0, 1, 2, 3, 4])
        #expect(redrawn(Self.columns(own: [1, 1, 0], in: 1), .light, width: 41, scale: 1) == [0, 1, 2, 3, 4])
    }

    // MARK: - Spine

    typealias Taken = (id: UInt64, parent: UInt64?, minute: Int64)

    /// A bench 1000 points wide, over an hour. Computer 2 is shown, forked from computer 1 when there are
    /// checkpoints that `came` with it.
    @MainActor
    final class Bench {
        let canvas = SpineCanvas(frame: CGRect(x: 0, y: 0, width: 1000, height: DesignGeometry.GrainBench.height))
        var now = start + 60 * minute
        var isLive = false
        var lens = ComputerLens.record
        var receipt: ReceiptSpan?
        var selected: ClosedRange<Int64>?
        var damagedFrom: Int64?
        var lines: [RecordLine] = []
        let own: [CheckpointRow]
        let came: [CheckpointRow]
        let forkedAt: UInt64?

        private(set) var said: [OpticalSpineReadout?] = []
        private(set) var opened: [ReceiptSpan] = []
        private(set) var jumps: [(stratum: Int, timeNs: Int64)] = []

        init(own: [Taken] = [], came: [Taken] = [], forkedAt: UInt64? = nil, receipt: ReceiptSpan? = nil, _ theme: Theme = .dark) {
            func rows(_ taken: [Taken]) -> [CheckpointRow] {
                taken.map { checkpoint($0.id, at: start + $0.minute * minute, parent: $0.parent) }
            }
            self.own = rows(own)
            self.came = rows(came)
            self.forkedAt = forkedAt
            self.receipt = receipt
            canvas.appearance = theme.appearance
            canvas.clock = { [weak self] in self?.now ?? 0 }
            canvas.onReadout = { [weak self] in self?.said.append($0) }
            canvas.onOpenReceipt = { [weak self] in self?.opened.append($0) }
            canvas.onJump = { [weak self] in self?.jumps.append(($0, $1)) }
            show()
        }

        /// #1, #2, #3, then a restore to #1, #4 and #5.
        static func restored(_ receipt: ReceiptSpan? = nil) -> Bench {
            Bench(own: [(1, nil, 10), (2, 1, 20), (3, 2, 30), (4, 1, 40), (5, 4, 50)], receipt: receipt)
        }

        /// Hands the canvas what it is to show, and returns how many images it drew for it.
        @discardableResult
        func show() -> Int {
            let before = canvas.drawnImages
            let marks = (came.map { ($0, false) } + own.map { ($0, true) }).map { row, isOwn in
                OpticalSpineMark(
                    id: row.id, computerId: isOwn ? 2 : 1, createdAtNs: row.createdAtNs, trigger: row.trigger, isOwn: isOwn, name: nil)
            }.sorted { $0.isBefore($1) }
            let forkNs = came.first { $0.id == forkedAt }?.createdAtNs
            let child = OpticalSpineSegment(computerId: 2, name: "fix-auth", startNs: forkNs ?? start, endNs: nil, isOwn: true)
            let parent = OpticalSpineSegment(computerId: 1, name: "dev-box", startNs: start, endNs: forkNs, isOwn: false)
            canvas.apply(OpticalSpineModel(
                computerId: 2, lineage: (forkNs == nil ? [] : [parent]) + [child], marks: marks,
                way: ReceiptWay(
                    .init(id: 2, forkedAt: forkedAt, checkpoints: own), ancestors: [.init(id: 1, forkedAt: nil, checkpoints: came)]),
                ownStartNs: child.startNs, t0Ns: start, t1Ns: start + 60 * minute, isLive: isLive,
                sources: [grainBenchSource(lines, fromNs: start)], grainVersion: UInt64(lines.count), gapTimesNs: [],
                activeLens: lens, activeSpan: receipt,
                selectedLineSpan: selected.map { SelectedRecordTimeSpan(computerId: 2, startNs: $0.lowerBound, endNs: $0.upperBound) },
                verifyFailTimeNs: damagedFrom, verifyFailSeq: nil, recorderBehind: false, recorderBehindFromNs: nil))
            return canvas.drawnImages - before
        }

        func x(_ minute: Double) -> CGFloat {
            SpineAxis(t0: start, t1: start + 60 * AppKitCanvasesTests.minute, width: 1000)
                .x(for: start + Int64(minute * 60) * second)
        }

        /// A place over the Tool stratum, or on the rail.
        func place(_ minute: Double, onRail: Bool = false) -> CGPoint { CGPoint(x: x(minute), y: onRail ? 4 : 25) }

        func press(_ place: CGPoint, _ flags: NSEvent.ModifierFlags = []) {
            canvas.mouseDown(with: mouse(.leftMouseDown, at: place, of: canvas, flags))
        }

        func drag(to place: CGPoint) { canvas.mouseDragged(with: mouse(.leftMouseDragged, at: place, of: canvas)) }
        func release(_ place: CGPoint) { canvas.mouseUp(with: mouse(.leftMouseUp, at: place, of: canvas)) }

        /// What a press at a checkpoint's minute opens.
        func click(_ minute: Double, _ flags: NSEvent.ModifierFlags = []) -> ReceiptSpan? {
            opened = []
            press(place(minute, onRail: true), flags)
            release(place(minute, onRail: true))
            return opened.last
        }

        /// What a drag opens. What it said last is that.
        func drag(_ from: Double, _ to: Double, sourceLocation: SourceLocation = #_sourceLocation) -> ReceiptSpan? {
            opened = []
            said = []
            press(place(from))
            drag(to: place(to))
            release(place(to))
            let words = opened.last.map { "\($0.from.map { "#\($0)" } ?? "start") → #\($0.to)" }
            #expect(said.last { $0?.isClay == true }??.value == words, sourceLocation: sourceLocation)
            return opened.last
        }

        var pixels: Pixels { get throws { try Pixels(canvas) } }

        /// The shape filled or drawn with `token`, when there is one.
        func shape(_ token: Palette.Token, alpha: Double = 1, stroked: Bool = false) -> CGPath? {
            let color = canvas.look.swatch(token).opacity(alpha).cgColor
            return (canvas.layer?.sublayers ?? []).compactMap { $0 as? CAShapeLayer }
                .first { (stroked ? $0.strokeColor : $0.fillColor) == color && $0.path != nil }?.path
        }

        /// The Clay between the calipers.
        var wash: CGRect? { shape(.clayWash)?.boundingBox }
        var reticle: CGRect? { shape(.ink3, alpha: 0.55)?.boundingBox }
        var sweep: CGRect? { shape(.clay, stroked: true)?.boundingBox }
    }

    /// The five strata and the chrome.
    static let everyImage = 6

    @Test func aLineDrawsItsStratumAloneAndALensOrASelectionNothing() {
        let bench = Bench(own: [(1, nil, 10)])
        #expect(bench.canvas.drawnImages == Self.everyImage)
        #expect(bench.show() == 0)
        bench.lines.append(Self.line("tool_call", at: Self.start + 20 * Self.minute))
        #expect(bench.show() == 1)
        // A refused host is a line of the Host stratum's, drawn as a mark of the chrome.
        bench.lines.append(Self.line("host_reached", at: Self.start + 25 * Self.minute, ["host": "evil.example", "denied": true]))
        #expect(bench.show() == 1)
        for lens in ComputerLens.allCases {
            bench.lens = lens
            bench.selected = (Self.start + 30 * Self.minute)...(Self.start + 31 * Self.minute)
            #expect(bench.show() == 0, "\(lens)")
            let strata = bench.canvas.layer?.sublayers?.filter { $0.frame.height == DesignGeometry.GrainBench.stratumPitch } ?? []
            #expect(strata.map(\.opacity) == GrainBenchStyle.opacities(emphasized: GrainBenchStyle.emphasizedStrata(for: lens)))
            #expect(strata.map(\.frame.minY) == [17, 23, 29, 35, 41])
        }
        bench.canvas.setFrameSize(NSSize(width: 700, height: 58))
        #expect(bench.canvas.drawnAxis?.width == 700)
        let before = bench.canvas.drawnImages
        bench.canvas.appearance = Theme.light.appearance
        #expect(bench.canvas.drawnImages - before == Self.everyImage)
    }

    @Test(arguments: Theme.allCases) func theBenchDrawsItsStrataItsMarksAndItsNeedle(_ theme: Theme) throws {
        let bench = Bench(own: [(3, 2, 40)], came: [(1, nil, 10), (2, 1, 20)], forkedAt: 2, theme)
        let empty = try bench.pixels
        for (index, kind) in ["model_call", "tool_call", "file_change", "host_reached", "report"].enumerated() {
            bench.lines += (0..<9).map { Self.line(kind, at: Self.start + Int64(30 + index) * Self.minute + $0 * Self.second) }
        }
        bench.lines.append(Self.line("host_reached", at: Self.start + 50 * Self.minute, ["host": "evil.example", "denied": true]))
        bench.selected = (Self.start + 45 * Self.minute)...(Self.start + 45 * Self.minute)
        bench.show()
        let pixels = try bench.pixels
        let palette = theme.palette
        for stratum in 0..<5 {
            let room = CGRect(x: bench.x(Double(30 + stratum)) - 2, y: 17 + CGFloat(stratum) * 6, width: 5, height: 6)
            #expect(empty.near(palette.swatch(.ink), in: room) == 0)
            #expect(pixels.near(palette.swatch(.ink), in: room, over: 60) > 0, "\(DesignCopy.strata[stratum])")
        }
        #expect(pixels.near(palette.swatch(.carmine), in: CGRect(x: bench.x(50) - 4, y: 35, width: 8, height: 6), over: 60) > 0)
        #expect(pixels.near(palette.swatch(.carmine)) < 40, "one refused host, and no damage")
        #expect(pixels.near(palette.swatch(.clay), in: CGRect(x: bench.x(45) - 3, y: 16, width: 7, height: 31)) > 0)
        #expect(bench.shape(.clay)?.boundingBox.midX == bench.x(45).rounded() + 0.5)
    }

    // MARK: Calipers

    /// The states of a drag, one after the other: it opens a receipt only when it is let go, and draws no
    /// image on the way.
    @Test func aDragGoesFromTheReticleToTheReceiptItOpens() {
        let bench = Bench.restored()
        bench.canvas.mouseMoved(with: Self.mouse(.mouseMoved, at: bench.place(31), of: bench.canvas))
        #expect(bench.reticle?.minX == bench.x(31).rounded())
        #expect(bench.said.last??.title.hasSuffix("Tool") == true)
        #expect(bench.wash == nil && bench.sweep == nil)
        let drawn = bench.canvas.drawnImages

        bench.press(bench.place(31))
        #expect(bench.sweep == nil, "a press is no drag yet")
        bench.drag(to: CGPoint(x: bench.x(31) + 2, y: 25))
        #expect(bench.sweep == nil && bench.wash == nil)

        bench.drag(to: bench.place(49))
        #expect(bench.reticle == nil)
        #expect(bench.sweep.map { abs($0.minX - bench.x(31)) <= 1 && abs($0.maxX - bench.x(49)) <= 1 } == true)
        #expect(bench.wash.map { abs($0.minX - bench.x(40)) < 1 && abs($0.maxX - bench.x(50)) < 1 } == true, "snapped to #4 → #5")
        #expect(bench.said.last == OpticalSpineReadout(title: "Receipt", value: "#4 → #5", isClay: true))
        #expect(bench.opened.isEmpty)

        bench.release(bench.place(49))
        #expect(bench.opened == [ReceiptSpan(from: 4, to: 5)])
        #expect(bench.sweep == nil && bench.wash == nil, "the receipt shows once it is open")
        #expect(bench.reticle != nil)
        #expect(bench.canvas.drawnImages == drawn)

        // Open, its ends are Clay and a caliper moves alone.
        bench.receipt = ReceiptSpan(from: 4, to: 5)
        #expect(bench.show() == 1, "the numbers of its ends")
        #expect(bench.wash != nil)
        #expect(bench.drag(40, 23) == ReceiptSpan(from: 1, to: 5))
        bench.canvas.mouseExited(with: Self.mouse(.mouseMoved, at: .zero, of: bench.canvas))
        #expect(bench.reticle == nil && bench.said.last == .some(nil))
    }

    @Test func escapeOrOtherCheckpointsGiveADragUp() {
        let bench = Bench.restored()
        bench.press(bench.place(31))
        bench.drag(to: bench.place(49))
        bench.canvas.keyDown(with: Self.key(53))
        #expect(bench.sweep == nil && bench.wash == nil && bench.said.last == .some(nil))
        bench.drag(to: bench.place(20))
        bench.release(bench.place(20))
        #expect(bench.opened.isEmpty)

        let shorter = Bench(own: [(1, nil, 10), (2, 1, 20)])
        shorter.press(shorter.place(5))
        shorter.drag(to: shorter.place(19))
        #expect(shorter.wash != nil)
        shorter.canvas.apply(Bench(own: [(1, nil, 10)]).canvas.model!)
        #expect(shorter.wash == nil)
        shorter.release(shorter.place(19))
        #expect(shorter.opened.isEmpty)
    }

    /// A drag shows the receipt it opens, and both begin at a checkpoint the disk went through: never on
    /// the branch a restore left.
    @Test func aDragOpensAReceiptTheEngineCanMake() {
        let restored = Bench.restored
        #expect(restored(nil).drag(31, 50) == ReceiptSpan(from: 4, to: 5))
        #expect(restored(nil).drag(22, 41) == ReceiptSpan(from: 1, to: 4))
        #expect(restored(nil).drag(2, 11) == ReceiptSpan(endingAt: 1))
        // The start stays on the way to the end.
        #expect(restored(ReceiptSpan(from: 4, to: 5)).drag(40, 32) == ReceiptSpan(from: 4, to: 5))
        // The end, past the restore, takes the start back to where the two branches part.
        #expect(restored(ReceiptSpan(from: 2, to: 3)).drag(30, 40) == ReceiptSpan(from: 1, to: 4))
        #expect(restored(ReceiptSpan(from: 1, to: 4)).drag(40, 49) == ReceiptSpan(from: 1, to: 5))
        // The whole receipt slides, as many checkpoints long as it was.
        #expect(restored(ReceiptSpan(from: 1, to: 4)).drag(25, 35) == ReceiptSpan(from: 4, to: 5))
        #expect(restored(ReceiptSpan(from: 4, to: 5)).drag(45, 35) == ReceiptSpan(from: 1, to: 4))
        #expect(restored(ReceiptSpan(from: 1, to: 5)).drag(30, 20) == ReceiptSpan(from: 1, to: 5), "#4 has no two before it")
    }

    /// Computer 2, forked at #4 of a computer that was restored to #1 before: a receipt begins before the
    /// fork, and never on the branch its parent left.
    @Test func aReceiptReachesAcrossAFork() {
        func fork(_ receipt: ReceiptSpan? = nil) -> Bench {
            Bench(own: [(5, 4, 50), (6, 5, 55)], came: [(1, nil, 10), (2, 1, 20), (3, 2, 30), (4, 1, 40)], forkedAt: 4, receipt: receipt)
        }
        #expect(fork().drag(8, 55) == ReceiptSpan(from: 1, to: 6))
        #expect(fork(ReceiptSpan(from: 5, to: 6)).drag(50, 41) == ReceiptSpan(from: 4, to: 6))
        #expect(fork(ReceiptSpan(from: 5, to: 6)).drag(50, 21) == ReceiptSpan(from: 1, to: 6), "#2 is on the branch left")
        #expect(fork().click(30) == ReceiptSpan(from: 1, to: 5))
        #expect(fork().click(55) == ReceiptSpan(from: 5, to: 6))
    }

    @Test func aPressOpensACheckpointsReceiptOrTheRecordAtAMoment() {
        #expect(Bench.restored().click(40) == ReceiptSpan(from: 1, to: 4))
        #expect(Bench.restored().click(10) == ReceiptSpan(endingAt: 1))
        #expect(Bench.restored().click(15) == nil, "no checkpoint is there")
        // With Shift the end nearer to the press moves.
        #expect(Bench.restored(ReceiptSpan(from: 4, to: 5)).click(30, .shift) == ReceiptSpan(from: 1, to: 5))
        #expect(Bench.restored(ReceiptSpan(from: 1, to: 2)).click(30, .shift) == ReceiptSpan(from: 1, to: 3))

        let bench = Bench()
        for stratum in 0..<5 {
            let place = CGPoint(x: 400, y: 20 + CGFloat(stratum) * 6)
            bench.press(place)
            bench.release(place)
        }
        #expect(bench.jumps.map(\.stratum) == [0, 1, 2, 3, 4])
        #expect(Set(bench.jumps.map(\.timeNs)) == [bench.canvas.drawnAxis!.time(at: 400)])
    }

    /// The Mac's clock went back between #2 and #3, so the receipt's start stands after its end: each
    /// caliper still moves its own end.
    @Test func aClockSetBackMixesNoCalipers() {
        func bench(_ receipt: ReceiptSpan) -> Bench {
            Bench(own: [(1, nil, 10), (2, 1, 50), (3, 2, 18), (4, 3, 30)], receipt: receipt)
        }
        #expect(bench(ReceiptSpan(from: 3, to: 4)).drag(18, 49) == ReceiptSpan(from: 2, to: 4))
        #expect(bench(ReceiptSpan(from: 2, to: 3)).drag(50, 11) == ReceiptSpan(from: 1, to: 3))
        #expect(bench(ReceiptSpan(from: 2, to: 3)).drag(18, 30) == ReceiptSpan(from: 2, to: 4))
    }

    // MARK: Keyboard

    @Test func theArrowsMoveTheReceiptACheckpointAtATime() {
        final class Shell: NSResponder {
            var keys: [UInt16] = []
            override func keyDown(with event: NSEvent) { keys.append(event.keyCode) }
        }
        let shell = Shell()
        let bench = Bench(own: [(1, nil, 10), (2, 1, 20), (3, 2, 30), (4, 3, 40)], receipt: ReceiptSpan(from: 2, to: 3))
        bench.canvas.nextResponder = shell
        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> ReceiptSpan? {
            let count = bench.opened.count
            bench.canvas.keyDown(with: Self.key(code, flags))
            return bench.opened.count > count ? bench.opened.last : nil
        }
        let (left, right): (UInt16, UInt16) = (123, 124)
        #expect(press(right) == ReceiptSpan(from: 3, to: 4))
        #expect(press(left) == ReceiptSpan(from: 1, to: 2))
        #expect(press(right, .shift) == ReceiptSpan(from: 2, to: 4))
        #expect(press(left, .option) == ReceiptSpan(from: 1, to: 3))
        #expect(press(right, .option) == nil, "a receipt has two ends")
        #expect(shell.keys.isEmpty)

        // Every other key is the window's, and so are the arrows while no receipt shows.
        #expect(press(right, .command) == nil && press(125) == nil && press(53) == nil)
        bench.receipt = nil
        bench.show()
        #expect(press(left) == nil)
        #expect(shell.keys == [right, 125, 53, left])

        // During a drag no key changes what is under it.
        bench.press(bench.place(12))
        bench.drag(to: bench.place(31))
        #expect(press(left) == nil && shell.keys.count == 4 && bench.sweep != nil)
    }

    /// In a window, a press gives the bench the keyboard: Escape reaches the drag with no monitor of the
    /// app's events.
    @Test func escapeReachesADragThroughTheWindow() {
        let bench = Bench.restored()
        let stage = Stage(bench.canvas)
        defer { stage.close() }
        stage.orderFrontRegardless()
        stage.send(.leftMouseDown, at: bench.place(31), of: bench.canvas)
        #expect(stage.firstResponder === bench.canvas)
        stage.send(.leftMouseDragged, at: bench.place(49), of: bench.canvas)
        #expect(bench.sweep != nil)
        stage.sendEvent(Self.key(53, in: stage))
        #expect(bench.sweep == nil)
        stage.send(.leftMouseUp, at: bench.place(49), of: bench.canvas)
        #expect(bench.opened.isEmpty)
    }

    @Test func theFocusRingShowsOnlyForTheKeyboard() {
        let bench = Bench()
        let keys = KeyboardFocusTracker()
        bench.canvas.focusTracker = keys
        let stage = Stage(bench.canvas)
        defer { stage.close() }
        keys.note(type: .leftMouseDown, keyCode: nil)
        #expect(stage.makeFirstResponder(bench.canvas))
        #expect(bench.shape(.focusRing, stroked: true) == nil)
        keys.note(type: .keyDown, keyCode: 48)
        #expect(bench.shape(.focusRing, stroked: true)?.boundingBox.width == 998.5)
        #expect(stage.makeFirstResponder(nil))
        #expect(bench.shape(.focusRing, stroked: true) == nil)
    }

    // MARK: Damage

    /// From the damaged line on the rail is carmine, and before it as it was, in both themes. A line of
    /// the computer it was forked from marks what came after it, on the fork too.
    @Test(arguments: Theme.allCases) func damageMarksTheRailFromItsLineOn(_ theme: Theme) throws {
        let bench = Bench(own: [(3, 2, 40)], came: [(1, nil, 10), (2, 1, 20)], forkedAt: 2, theme)
        let carmine = theme.palette.swatch(.carmine)
        func rail(_ from: Double, _ to: Double) throws -> Int {
            try bench.pixels.near(carmine, in: CGRect(x: bench.x(from), y: 11, width: bench.x(to) - bench.x(from), height: 1))
        }
        #expect(try bench.pixels.near(carmine) == 0)
        for (minute, damaged) in [(35.0, (36.0, 59.0)), (15.0, (16.0, 59.0))] {
            bench.damagedFrom = Self.start + Int64(minute) * Self.minute
            #expect(bench.show() == 1, "the chrome alone")
            #expect(try rail(0, minute - 1) == 0)
            let scale = try bench.pixels.scale, long = Double((bench.x(damaged.1) - bench.x(damaged.0)) * scale * scale)
            // Dashes: two points in four.
            #expect(abs(Double(try rail(damaged.0, damaged.1)) / long - 0.5) < 0.05)
            let tack = CGRect(x: bench.x(minute) - 3, y: 0, width: 6, height: 10)
            #expect(try bench.pixels.near(carmine, in: tack) > 0)
        }
        bench.damagedFrom = nil
        bench.show()
        #expect(try bench.pixels.near(carmine) == 0)
    }

    // MARK: Live end

    @Test func theLiveEndMovesByWholePointsAndThePointerReadsTheRealOne() {
        let bench = Bench()
        bench.isLive = true
        bench.now += 10 * Self.second
        bench.show()
        let drawn = bench.canvas.drawnAxis?.t1
        #expect(drawn == bench.now)
        // An hour over 991 points is 3.6 seconds a point.
        bench.now += 3 * Self.second
        #expect(bench.show() == 0 && bench.canvas.drawnAxis?.t1 == drawn)
        bench.press(CGPoint(x: 999, y: 25))
        bench.release(CGPoint(x: 999, y: 25))
        #expect(bench.jumps.last?.timeNs == bench.now)
        bench.now += 3 * Self.second
        #expect(bench.show() > 0 && bench.canvas.drawnAxis?.t1 == bench.now)
    }

    /// A live bench draws itself again as its end moves, while its window is seen.
    @Test func aLiveBenchKeepsUpWhileItIsSeen() async throws {
        let bench = Bench()
        let stage = Stage(bench.canvas)
        defer { stage.close() }
        // Four thousand points over an hour: 0.9 seconds a point.
        bench.canvas.setFrameSize(NSSize(width: 4000, height: 58))
        bench.isLive = true
        bench.show()
        bench.now += Self.minute
        for _ in 0..<60 where bench.canvas.drawnAxis?.t1 != bench.now { try await Task.sleep(for: .milliseconds(50)) }
        #expect(bench.canvas.drawnAxis?.t1 == bench.now)

        stage.isSeen = false
        let end = bench.now
        bench.now += Self.minute
        try await Task.sleep(for: .milliseconds(1_100))
        #expect(bench.canvas.drawnAxis?.t1 == end)
        stage.isSeen = true
        #expect(bench.canvas.drawnAxis?.t1 == bench.now, "up to date as soon as it is seen")

        // A computer that stopped has no live end.
        bench.isLive = false
        bench.show()
        let last = bench.canvas.drawnAxis?.t1
        bench.now += Self.minute
        try await Task.sleep(for: .milliseconds(1_100))
        #expect(bench.canvas.drawnAxis?.t1 == last)
    }

    // MARK: - Timeline

    /// Two computers over 300 seconds: one busy, with a gap and a refused host, and a fork of its #1.
    @MainActor
    final class Lanes {
        let canvas = TimelineCanvas(frame: CGRect(x: 0, y: 0, width: 600, height: 144))
        var grains: [UInt64: TimelineCanvas.GrainSource] = [:]
        private(set) var hovered: [Int?] = []
        private(set) var opened: [UInt64] = []
        private(set) var picked: [(computer: UInt64, checkpoint: UInt64, shift: Bool)] = []
        private(set) var swept: [(computer: UInt64, span: ReceiptSpan)] = []
        private(set) var cleared = 0

        static func lane(
            _ id: UInt64?, _ name: String, _ state: ComputerState = .running, from: Int64 = 0, to: Int64 = 300,
            fork: (computer: UInt64, checkpoint: UInt64)? = nil, checkpoints: [CheckpointRow] = [], version: UInt64 = 1
        ) -> OverviewWorkbenchModel.Lane {
            .init(
                id: name, computerId: id, name: name, state: state, isGhost: id == nil, ghostSubtitle: nil, startNs: from * second,
                endNs: to * second, parentComputerId: fork?.computer, parentCheckpointId: fork?.checkpoint, waitingLinkCount: 0,
                checkpoints: checkpoints, restoreArcs: [], grainVersion: version)
        }

        static func family(version: UInt64 = 1) -> OverviewWorkbenchModel {
            .init(
                lanes: [
                    lane(1, "dev-box", checkpoints: [
                        checkpoint(1, at: 100 * second, label: "base"), checkpoint(2, at: 240 * second, "scheduled", parent: 1),
                    ], version: version),
                    lane(2, "fix-auth", .paused, from: 120, to: 250, fork: (1, 1), checkpoints: [checkpoint(3, at: 200 * second, parent: 1)]),
                    lane(nil, "next", .settingUp, from: 270, fork: (1, 2)),
                ],
                range: OverviewTimeRange(t0Ns: 0, t1Ns: 300 * second))
        }

        init(_ theme: Theme = .dark, _ model: OverviewWorkbenchModel = Lanes.family()) {
            var lines = stride(from: Int64(20), through: 280, by: 4).flatMap { at in
                ["model_call", "tool_call", "file_change"].map { line($0, at: at * second) }
            }
            lines.append(line("gap", at: 150 * second))
            lines.append(line("host_reached", at: 210 * second, ["host": "evil.example", "denied": true]))
            grains[1] = grainSource(lines)
            grains[2] = grainSource(stride(from: Int64(130), through: 240, by: 5).map { line("tool_call", at: $0 * second) })
            canvas.appearance = theme.appearance
            canvas.onHoverLane = { [weak self] in self?.hovered.append($0) }
            canvas.onOpenComputer = { [weak self] in self?.opened.append($0) }
            canvas.onPickCheckpoint = { [weak self] in self?.picked.append(($0, $1.id, $2)) }
            canvas.onSweepReceipt = { [weak self] in self?.swept.append(($0, $1)) }
            canvas.onClear = { [weak self] in self?.cleared += 1 }
            show(model)
        }

        func show(_ model: OverviewWorkbenchModel, history: String? = nil) {
            canvas.apply(model, history: history) { [grains] in grains[$0] ?? .empty }
        }
        func x(_ seconds: Int64) -> CGFloat { canvas.model.range.x(for: seconds * second, width: canvas.bounds.width) }
        func move(to place: CGPoint) { canvas.mouseMoved(with: mouse(.mouseMoved, at: place, of: canvas)) }

        func press(_ place: CGPoint, _ flags: NSEvent.ModifierFlags = []) {
            canvas.mouseDown(with: mouse(.leftMouseDown, at: place, of: canvas, flags))
            canvas.mouseUp(with: mouse(.leftMouseUp, at: place, of: canvas, flags))
        }

        func sweepDown(_ place: CGPoint) { canvas.mouseDown(with: mouse(.leftMouseDown, at: place, of: canvas)) }
        func sweepMove(_ place: CGPoint) { canvas.mouseDragged(with: mouse(.leftMouseDragged, at: place, of: canvas)) }
        func sweepUp(_ place: CGPoint) { canvas.mouseUp(with: mouse(.leftMouseUp, at: place, of: canvas)) }

        /// Live Clay wash band box during a drag sweep, if any.
        var sweepWash: CGRect? {
            let color = canvas.look.cgColor(.clayWash)
            return (canvas.layer?.sublayers ?? []).compactMap { $0 as? CAShapeLayer }
                .first { $0.fillColor == color && $0.path != nil }?.path?.boundingBox
        }

        /// Live Clay caliper box during a drag sweep, if any.
        var sweepCaliper: CGRect? {
            let color = canvas.look.cgColor(.clay)
            return (canvas.layer?.sublayers ?? []).compactMap { $0 as? CAShapeLayer }
                .first { $0.fillColor == color && $0.path != nil }?.path?.boundingBox
        }

        /// Where the tooltip lies over the lanes, while it shows.
        var tooltip: CGRect? { canvas.subviews.last.flatMap { $0.isHidden ? nil : $0.frame } }
    }

    @Test(arguments: Theme.allCases) func theLanesDrawRidgesForksAndMarks(_ theme: Theme) throws {
        let lanes = Lanes(theme), palette = theme.palette
        let pixels = try Pixels(lanes.canvas)
        #expect(lanes.canvas.strips.count == 3)
        // A ridge over each rail that did something, and none over the lane still being set up.
        #expect(pixels.inked(in: CGRect(x: 40, y: 6, width: 500, height: 24)) > 200)
        #expect(pixels.inked(in: CGRect(x: lanes.x(140), y: 48 + 6, width: lanes.x(230) - lanes.x(140), height: 24)) > 200)
        #expect(pixels.inked(in: CGRect(x: lanes.x(10), y: 96 + 6, width: lanes.x(200) - lanes.x(10), height: 24)) == 0)
        // The curve of the fork leaves #1 for the second lane.
        #expect(pixels.inked(in: CGRect(x: lanes.x(100) + 1, y: 40, width: 18, height: 36)) > 40)
        #expect(pixels.near(palette.swatch(.amber), in: CGRect(x: lanes.x(150) - 2, y: 0, width: 4, height: 48)) > 0)
        #expect(pixels.near(palette.swatch(.carmine), in: CGRect(x: lanes.x(210) - 4, y: 28, width: 8, height: 8)) > 0)
        #expect(pixels.near(palette.swatch(.clay)) == 0, "Clay is for what is picked")

        lanes.canvas.crosshair = TimelineCrosshair(timeNs: 180 * Self.second, computer: 2)
        let crossed = try Pixels(lanes.canvas)
        let across = CGRect(x: lanes.x(180) - 1, y: 0, width: 3, height: 144)
        #expect(crossed.near(palette.swatch(.clay), in: across) >= Int(crossed.scale) * 140)
        #expect(crossed.near(palette.swatch(.clay), in: CGRect(x: lanes.x(180) - 6, y: 48 + 28, width: 4, height: 12)) > 0, "its ring")
    }

    /// Reports, control lines and unreadable lines have marks of their own and raise no ridge.
    @Test func onlyFactsRaiseTheRidge() throws {
        let lanes = Lanes()
        lanes.grains[1] = Self.grainSource(
            [Self.line("report", at: 50 * Self.second), Self.line("control", at: 150 * Self.second)], unreadable: [250 * Self.second])
        lanes.show(.init(lanes: [Lanes.lane(1, "dev-box", version: 2)], range: OverviewTimeRange(t0Ns: 0, t1Ns: 300 * Self.second)))
        let strip = try #require(lanes.canvas.strips[0]?.layer.contents)
        let pixels = Pixels(strip as! CGImage, scale: lanes.canvas.pixelScale)
        #expect(pixels.inked(in: CGRect(x: 0, y: 5, width: 600, height: 24)) == 0)
        for seconds: Int64 in [50, 150, 250] {
            let under = CGRect(x: lanes.x(seconds) - 2, y: 35, width: 4, height: 8)
            #expect(pixels.inked(in: under) > 0, "\(seconds)")
        }
    }

    /// The pointer, the crosshair and the checkpoint picked draw no lane; a line draws its own lane alone,
    /// and another theme every one.
    @Test func onlyWhatChangedDrawsALaneAgain() {
        let lanes = Lanes()
        #expect(lanes.canvas.drawnStrips == 3)
        lanes.move(to: CGPoint(x: 200, y: 10))
        lanes.canvas.crosshair = TimelineCrosshair(timeNs: 180 * Self.second, computer: 1)
        lanes.canvas.anchor = TimelineNodeKey(lane: 1, checkpoint: 1)
        lanes.canvas.litLane = 1
        lanes.show(Lanes.family())
        #expect(lanes.canvas.drawnStrips == 3)
        lanes.show(Lanes.family(version: 2))
        #expect(lanes.canvas.drawnStrips == 4)
        lanes.canvas.appearance = Theme.light.appearance
        #expect(lanes.canvas.drawnStrips == 7)
        lanes.show(Lanes.family(version: 2))
        #expect(lanes.canvas.drawnStrips == 7)
    }

    @Test func thePointerLightsALaneAndSaysWhatIsThere() throws {
        let lanes = Lanes()
        #expect(lanes.tooltip == nil)
        lanes.move(to: CGPoint(x: lanes.x(200), y: 48 + 12))
        #expect(lanes.hovered == [1])
        let first = try #require(lanes.tooltip)
        #expect(first.minX > lanes.x(200) && first.minY > 48 + 12 && first.width > 60)
        #expect(lanes.canvas.hit(at: CGPoint(x: lanes.x(200), y: 48 + 12))?.checkpoint == nil, "the ridge is the lane's")
        #expect(lanes.canvas.hit(at: CGPoint(x: lanes.x(200) + 5, y: 48 + 40))?.checkpoint?.id == 3)

        // At the far corner the tooltip stays whole inside the lanes.
        lanes.move(to: CGPoint(x: 598, y: 142))
        let last = try #require(lanes.tooltip)
        #expect(last.maxX <= 596 && last.maxY <= 144)
        lanes.canvas.mouseExited(with: Self.mouse(.mouseMoved, at: .zero, of: lanes.canvas))
        #expect(lanes.tooltip == nil && lanes.hovered == [1, 2, nil])

        // A computer that goes from under a pointer that rests is pointed at no more.
        lanes.move(to: CGPoint(x: 300, y: 130))
        lanes.show(.init(lanes: [Lanes.family().lanes[0]], range: Lanes.family().range))
        #expect(lanes.tooltip == nil && lanes.hovered.last == .some(nil))
    }

    @Test func aPressOpensTheComputerOrPicksTheCheckpoint() {
        let lanes = Lanes()
        lanes.press(CGPoint(x: lanes.x(100), y: 12))
        lanes.press(CGPoint(x: 300, y: 48 + 10))
        #expect(lanes.opened == [1, 2] && lanes.picked.isEmpty)
        lanes.press(CGPoint(x: lanes.x(100), y: 38))
        lanes.press(CGPoint(x: lanes.x(200), y: 48 + 38), .shift)
        #expect(lanes.picked.map(\.checkpoint) == [1, 3] && lanes.picked.map(\.shift) == [false, true])
        lanes.press(CGPoint(x: 300, y: 96 + 10))
        #expect(lanes.opened.count == 2 && lanes.cleared == 0, "a computer still being set up opens nothing")
        lanes.canvas.setFrameSize(NSSize(width: 600, height: 300))
        lanes.press(CGPoint(x: 300, y: 200))
        #expect(lanes.cleared == 1)
        // One let go of elsewhere than it began opens nothing.
        lanes.canvas.mouseDown(with: Self.mouse(.leftMouseDown, at: CGPoint(x: lanes.x(100), y: 12), of: lanes.canvas))
        lanes.canvas.mouseUp(with: Self.mouse(.leftMouseUp, at: CGPoint(x: 300, y: 48 + 10), of: lanes.canvas))
        #expect(lanes.opened.count == 2 && lanes.picked.count == 2 && lanes.cleared == 1)
    }

    /// Dragging past slop from checkpoint A to checkpoint B paints a live Clay sweep band + 2pt caliper
    /// ticks without redrawing any lane strip, and releasing fires `onSweepReceipt` and clears the band.
    @Test(arguments: Theme.allCases) func aTimelineDragSweepsACausalReceiptWithClayBand(_ theme: Theme) throws {
        let lanes = Lanes(theme)
        let drawnBefore = lanes.canvas.drawnStrips
        let cp1 = CGPoint(x: lanes.x(100), y: 38)
        let cp2 = CGPoint(x: lanes.x(240), y: 38)

        // Small movement within slop draws no sweep band.
        lanes.sweepDown(cp1)
        lanes.sweepMove(CGPoint(x: cp1.x + 2, y: cp1.y))
        #expect(lanes.sweepWash == nil && lanes.sweepCaliper == nil && lanes.canvas.activeSweep == nil)

        // Past slop to #2: live Clay wash + 2pt caliper ticks cover #1..#2 on lane 0, zero strip redraws.
        lanes.sweepMove(cp2)
        let wash = try #require(lanes.sweepWash)
        let caliper = try #require(lanes.sweepCaliper)
        #expect(abs(wash.minX - lanes.x(100).rounded()) <= 1 && abs(wash.maxX - lanes.x(240).rounded()) <= 1)
        #expect(wash.minY == 0 && wash.height == TimelineLayout.laneHeight)
        #expect(abs(caliper.minX - (wash.minX - 1)) <= 0.5 && abs(caliper.maxX - (wash.maxX + 1)) <= 0.5)
        #expect(lanes.canvas.activeSweep == TimelineSpan(computer: 1, span: ReceiptSpan(from: 1, to: 2)))
        #expect(lanes.canvas.drawnStrips == drawnBefore, "live sweep never redraws lane strips")
        #expect(lanes.swept.isEmpty, "opens only on mouseUp")

        // Pixel check confirms Clay renders visibly on the canvas during the drag.
        let pixels = try Pixels(lanes.canvas)
        #expect(pixels.near(theme.palette.swatch(.clay), in: CGRect(x: wash.minX - 2, y: 0, width: 4, height: 48)) > 0)

        // Releasing fires `onSweepReceipt` and clears both sweep layers.
        lanes.sweepUp(cp2)
        #expect(lanes.swept.count == 1 && lanes.swept[0].computer == 1 && lanes.swept[0].span == ReceiptSpan(from: 1, to: 2))
        #expect(lanes.sweepWash == nil && lanes.sweepCaliper == nil && lanes.canvas.activeSweep == nil)
        #expect(lanes.opened.isEmpty && lanes.picked.isEmpty)

        // Reverse drag (#2 -> #1) resolves the same causal span.
        lanes.sweepDown(cp2)
        lanes.sweepMove(cp1)
        #expect(lanes.canvas.activeSweep == TimelineSpan(computer: 1, span: ReceiptSpan(from: 1, to: 2)))
        lanes.sweepUp(cp1)
        #expect(lanes.swept.count == 2 && lanes.swept[1].computer == 1 && lanes.swept[1].span == ReceiptSpan(from: 1, to: 2))

        // Cross-fork drag from parent #1 (lane 0) to forked child #3 (lane 1) spans both lanes and opens on child.
        let cp3 = CGPoint(x: lanes.x(200), y: 48 + 38)
        lanes.sweepDown(cp1)
        lanes.sweepMove(cp3)
        let crossWash = try #require(lanes.sweepWash)
        #expect(crossWash.minY == 0 && crossWash.height == TimelineLayout.laneHeight * 2)
        #expect(lanes.canvas.activeSweep == TimelineSpan(computer: 2, span: ReceiptSpan(from: 1, to: 3)))
        lanes.sweepUp(cp3)
        #expect(lanes.swept.count == 3 && lanes.swept[2].computer == 2 && lanes.swept[2].span == ReceiptSpan(from: 1, to: 3))
    }

    /// Dragging across non-causal branches left behind by a restore (or across unrelated computers) paints
    /// no Clay sweep band and fires nothing on release; Escape cancels an active drag cleanly.
    @Test func aTimelineDragRejectsNonCausalBranchesAcrossARestoreAndUnrelatedLanes() {
        // Lane 1: #1 -> #2 -> #3, restored to #1, then #4 (parent: #1) -> #5 (parent: #4).
        // Lane 2: unrelated computer with #6.
        let restoredModel = OverviewWorkbenchModel(
            lanes: [
                Lanes.lane(1, "dev-box", checkpoints: [
                    Self.checkpoint(1, at: 20 * Self.second, parent: nil),
                    Self.checkpoint(2, at: 60 * Self.second, parent: 1),
                    Self.checkpoint(3, at: 100 * Self.second, parent: 2),
                    Self.checkpoint(4, at: 160 * Self.second, parent: 1),
                    Self.checkpoint(5, at: 220 * Self.second, parent: 4),
                ]),
                Lanes.lane(2, "scratch", checkpoints: [
                    Self.checkpoint(6, at: 180 * Self.second, parent: nil),
                ]),
            ],
            range: OverviewTimeRange(t0Ns: 0, t1Ns: 300 * Self.second))
        let lanes = Lanes(.dark, restoredModel)

        func pt(_ sec: Int64, lane: Int = 0) -> CGPoint {
            CGPoint(x: lanes.x(sec), y: CGFloat(lane) * TimelineLayout.laneHeight + 38)
        }

        // #2 and #4 lie on different branches after the restore to #1: rejected.
        lanes.sweepDown(pt(60))
        lanes.sweepMove(pt(160))
        #expect(lanes.canvas.activeSweep == nil && lanes.sweepWash == nil && lanes.sweepCaliper == nil)
        lanes.sweepUp(pt(160))
        #expect(lanes.swept.isEmpty)

        // #3 and #5 also lie on disjoint branches: rejected.
        lanes.sweepDown(pt(100))
        lanes.sweepMove(pt(220))
        #expect(lanes.canvas.activeSweep == nil && lanes.sweepWash == nil)
        lanes.sweepUp(pt(220))
        #expect(lanes.swept.isEmpty)

        // Unrelated lanes (#1 on lane 0 to #6 on lane 1): rejected.
        lanes.sweepDown(pt(20, lane: 0))
        lanes.sweepMove(pt(180, lane: 1))
        #expect(lanes.canvas.activeSweep == nil && lanes.sweepWash == nil)
        lanes.sweepUp(pt(180, lane: 1))
        #expect(lanes.swept.isEmpty)

        // Causal ancestor across the restore (#1 -> #5): accepted!
        lanes.sweepDown(pt(20))
        lanes.sweepMove(pt(220))
        #expect(lanes.canvas.activeSweep == TimelineSpan(computer: 1, span: ReceiptSpan(from: 1, to: 5)))
        #expect(lanes.sweepWash != nil && lanes.sweepCaliper != nil)
        lanes.sweepUp(pt(220))
        #expect(lanes.swept.count == 1 && lanes.swept[0].computer == 1 && lanes.swept[0].span == ReceiptSpan(from: 1, to: 5))

        // Escape mid-drag cancels the sweep and clears layers so mouseUp fires nothing.
        lanes.sweepDown(pt(20))
        lanes.sweepMove(pt(60))
        #expect(lanes.sweepWash != nil)
        lanes.canvas.keyDown(with: Self.key(53))
        #expect(lanes.sweepWash == nil && lanes.sweepCaliper == nil && lanes.canvas.activeSweep == nil)
        lanes.sweepUp(pt(60))
        #expect(lanes.swept.count == 1)
    }

    /// A hand moves a few points while it clicks: a press let go on what it went down on is a click, as long as
    /// what it crossed is no receipt.
    @Test func aPressThatMovesAFewPointsIsStillAClick() {
        let lanes = Lanes()
        func click(_ place: CGPoint) {
            let end = CGPoint(x: place.x + 5, y: place.y)
            lanes.sweepDown(place)
            lanes.sweepMove(end)
            lanes.sweepUp(end)
        }
        click(CGPoint(x: lanes.x(100), y: 38))
        #expect(lanes.picked.map(\.checkpoint) == [1] && lanes.opened.isEmpty)
        click(CGPoint(x: lanes.x(170), y: 48 + 15))
        #expect(lanes.opened == [2])
        // Let go elsewhere, it is none.
        lanes.sweepDown(CGPoint(x: lanes.x(170), y: 48 + 15))
        lanes.sweepMove(CGPoint(x: lanes.x(180), y: 15))
        lanes.sweepUp(CGPoint(x: lanes.x(180), y: 96 + 15))
        #expect(lanes.opened == [2] && lanes.picked.count == 1 && lanes.swept.isEmpty)
    }

    /// What was under a press may be another's once the lanes changed: it opens nothing.
    @Test func aPressTheLanesChangedUnderDoesNothing() {
        func model(_ ids: [UInt64], checkpoints: [UInt64] = [1]) -> OverviewWorkbenchModel {
            .init(lanes: ids.map { id in
                Lanes.lane(id, "c\(id)", checkpoints: checkpoints.map { Self.checkpoint($0, at: Int64(100 * $0) * Self.second) })
            }, range: OverviewTimeRange(t0Ns: 0, t1Ns: 300 * Self.second))
        }
        let before = model([1, 2])
        let others: [(String, OverviewWorkbenchModel, String)] = [
            ("another order of the computers, with checkpoints numbered alike", model([2, 1]), "a"),
            ("a checkpoint more", model([1, 2], checkpoints: [1, 2]), "a"),
            ("another history, whose numbers are alike", before, "b"),
        ]
        for (what, after, history) in others {
            for moves in [false, true] {
                let lanes = Lanes(.dark, before)
                lanes.show(before, history: "a")
                let place = CGPoint(x: lanes.x(100), y: 38)
                lanes.sweepDown(place)
                if moves { lanes.sweepMove(CGPoint(x: place.x + 5, y: place.y)) }
                lanes.show(after, history: history)
                lanes.sweepUp(place)
                #expect(lanes.picked.isEmpty && lanes.opened.isEmpty && lanes.swept.isEmpty, "\(what), moved: \(moves)")
            }
        }
        // The same lanes drawn again leave it as it was.
        let lanes = Lanes(.dark, before)
        lanes.show(before, history: "a")
        lanes.sweepDown(CGPoint(x: lanes.x(100), y: 38))
        lanes.show(before, history: "a")
        lanes.sweepUp(CGPoint(x: lanes.x(100), y: 38))
        #expect(lanes.picked.count == 1)
    }

    /// Every lane in view holds an image wherever the timeline is scrolled, and in a window made taller,
    /// and none far out of view does.
    @Test func theLanesInViewAreTheOnesDrawn() {
        let height = TimelineLayout.laneHeight
        let lanes = Lanes(.dark, .init(
            lanes: (1...40).map { (id: UInt64) in Lanes.lane(id, "c\(id)") }, range: OverviewTimeRange(t0Ns: 0, t1Ns: 300 * Self.second)))
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 600, height: 4 * height))
        scroll.documentView = lanes.canvas
        lanes.canvas.setFrameSize(NSSize(width: 600, height: 40 * height))
        func expectOnlyLanesInView() {
            let seen = scroll.contentView.bounds, drawn = Set(lanes.canvas.strips.keys)
            let first = Int(seen.minY / height), last = min(39, Int((seen.maxY / height).rounded(.up)) - 1)
            #expect(drawn.isSuperset(of: first...last), "\(seen)")
            #expect(drawn.count <= last - first + 5, "\(seen)")
        }
        for top in [0, 1, height, 7.5 * height, 30 * height, 36 * height, 2 * height] {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: top))
            expectOnlyLanesInView()
        }
        scroll.setFrameSize(NSSize(width: 600, height: 20 * height))
        expectOnlyLanesInView()
        #expect(lanes.canvas.strips.count > 20)
    }

    @Test(arguments: Theme.allCases) func theAxisPinsTheCrosshairOverTheTicks(_ theme: Theme) throws {
        let axis = TimelineAxisView(frame: CGRect(x: 0, y: 0, width: 600, height: TimelineLayout.axisBarHeight))
        axis.appearance = theme.appearance
        let range = OverviewTimeRange(t0Ns: Self.start, t1Ns: Self.start + 60 * Self.minute), palette = theme.palette
        axis.apply(range, recorderBehind: false)
        let plain = try Pixels(axis)
        #expect(plain.inked() > 100)
        #expect(plain.near(palette.swatch(.clay)) == 0 && plain.near(palette.swatch(.amber)) == 0)
        axis.apply(range, recorderBehind: true)
        axis.crosshair = TimelineCrosshair(timeNs: Self.start + 30 * Self.minute)
        let pinned = try Pixels(axis)
        let x = range.x(for: Self.start + 30 * Self.minute, width: 600)
        #expect(pinned.near(palette.swatch(.clay), in: CGRect(x: x - 60, y: 4, width: 120, height: 16)) > 300)
        #expect(pinned.near(palette.swatch(.clay), in: CGRect(x: x - 1, y: 20, width: 3, height: 8)) > 0, "down to the lanes")
        #expect(pinned.near(palette.swatch(.amber), in: CGRect(x: 540, y: 0, width: 60, height: 28)) > 0, "now, behind")
    }

    // MARK: - Aperture

    static func aperture(_ lifecycle: ApertureLifecycle = .running, receipt: Bool = false, computer: UInt64 = 1) -> ApertureModel {
        var model = ApertureRendererTests.model(lifecycle, receipt: receipt)
        model.computerId = computer
        return model
    }

    /// The three scales in both themes: a glyph, three bars, and a chamber of one particle for each line.
    @Test(arguments: Theme.allCases) func anApertureDrawsAtEachOfItsScales(_ theme: Theme) throws {
        typealias Sizes = DesignGeometry.Aperture
        let palette = theme.palette
        for side in [Sizes.titlebarSize, Sizes.overviewLaneSize, Sizes.spineCapSize, Sizes.popoverSize] {
            let view = ApertureView(side: side)
            view.appearance = theme.appearance
            #expect(view.intrinsicContentSize == NSSize(width: side, height: side))
            view.apply(Self.aperture())
            let running = try Pixels(view)
            #expect(running.near(palette.swatch(.ink)) > 0, "\(side)")
            // Carmine and Amber are for the chamber: the small ones stay calm.
            let isChamber = side == Sizes.popoverSize
            #expect((running.near(palette.swatch(.carmine)) > 0) == isChamber, "\(side)")
            #expect((running.near(palette.swatch(.amber)) > 0) == isChamber, "\(side)")
            #expect(view.hits.map(\.seq) == (isChamber ? (10...17).map { $0 } : []), "\(side)")
            view.apply(Self.aperture(receipt: true))
            let corners = try Pixels(view).near(palette.swatch(.clay))
            #expect((corners > 0) == (side != Sizes.titlebarSize), "the corners of a receipt, \(side)")
            view.apply(Self.aperture(.stopped))
            let inside = CGRect(x: side * 0.3, y: side * 0.3, width: side * 0.4, height: side * 0.4)
            #expect(try Pixels(view).near(palette.swatch(.ink), in: inside) == 0, "stopped, it holds nothing, \(side)")
        }
    }

    /// A line or a refusal moves the aperture for a moment, on a window that is seen, and what happened
    /// before the computer was shown does not.
    @Test func onlyWhatHappensWhileItIsShownMoves() async throws {
        let mayMove = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let view = ApertureView(side: 32)
        let stage = Stage(view)
        defer { stage.close() }
        view.apply(Self.aperture(), pulseToken: 5, pulseStratum: 1, denialToken: 2)
        #expect(!view.isAnimating)
        view.apply(Self.aperture(), pulseToken: 6, pulseStratum: 1, denialToken: 2)
        #expect(view.isAnimating == mayMove)
        // Another computer's lines are not this one's.
        view.apply(Self.aperture(computer: 2), pulseToken: 40, pulseStratum: 0, denialToken: 9)
        #expect(!view.isAnimating)
        view.apply(Self.aperture(computer: 2), pulseToken: 40, pulseStratum: 0, denialToken: 10)
        #expect(view.isAnimating == mayMove)
        stage.isSeen = false
        #expect(!view.isAnimating)
        stage.isSeen = true
        #expect(view.isAnimating == mayMove)
        // No screen steps the display link of a window that is on none: the next line ends the motion.
        try await Task.sleep(for: .seconds(DesignGeometry.Aperture.denialFlashSeconds + 0.05))
        view.apply(Self.aperture(computer: 2), pulseToken: 40, pulseStratum: 0, denialToken: 10)
        #expect(!view.isAnimating, "at rest nothing runs")
        view.apply(Self.aperture(.transitional, computer: 2), pulseToken: 40, denialToken: 10)
        #expect(view.isAnimating == mayMove)
        view.removeFromSuperview()
        #expect(!view.isAnimating)
    }

    /// Pointing at a particle reads its recorded line, and a press on it goes there.
    @Test func aParticleReadsItsLineAndAPressGoesToIt() throws {
        let view = ApertureView(side: DesignGeometry.Aperture.popoverSize)
        view.isInteractive = true
        var read: [String?] = [], jumps: [UInt64] = []
        view.onHoverParticle = { read.append($0?.text) }
        view.onJumpToLine = { jumps.append($0) }
        view.apply(Self.aperture())
        _ = try Pixels(view)
        let file = try #require(view.hits.first { $0.kind == .file }).point
        view.mouseMoved(with: Self.mouse(.mouseMoved, at: CGPoint(x: file.x + 2, y: file.y), of: view))
        view.mouseDown(with: Self.mouse(.leftMouseDown, at: file, of: view))
        #expect(read == ["12 · src/main.rs"] && jumps == [12])
        // One more line changes nothing for the particle still there.
        var more = Self.aperture()
        more.particles.append(ApertureParticleItem(seq: 90, kind: .tool))
        view.apply(more)
        _ = try Pixels(view)
        #expect(read == ["12 · src/main.rs"])
        // The line left the window of the aperture while the pointer rested on it.
        var without = Self.aperture()
        without.particles.removeAll { $0.seq == 12 }
        view.apply(without)
        #expect(read == ["12 · src/main.rs", nil])
        view.mouseDown(with: Self.mouse(.leftMouseDown, at: CGPoint(x: 1, y: 1), of: view))
        #expect(jumps == [12])
    }

    // MARK: Preview

    /// An aperture in the corner of a window, with a view beside it.
    @MainActor
    final class Peek {
        final class Beside: NSView {
            var events: [NSEvent.EventType] = []
            override func mouseDown(with event: NSEvent) { events.append(event.type) }
            override func mouseUp(with event: NSEvent) { events.append(event.type) }
        }

        let view = ApertureView(side: DesignGeometry.Aperture.overviewLaneSize, opensPreview: true)
        let beside = Beside(frame: CGRect(x: 500, y: 20, width: 100, height: 40))
        let stage: Stage
        var jumps: [UInt64] = []
        var filters: [ApertureParticleKind] = []

        init(_ theme: Theme = .dark) {
            view.setFrameOrigin(NSPoint(x: 4, y: 460))
            stage = Stage(view, theme, size: CGSize(width: 640, height: 500))
            stage.contentView?.addSubview(beside)
            stage.orderFrontRegardless()
            view.onJumpToLine = { [weak self] in self?.jumps.append($0) }
            view.onFilterKind = { [weak self] in self?.filters.append($0) }
            view.apply(aperture())
        }

        var panel: NSWindow? { stage.childWindows?.first }
        var chamber: ApertureChamber? { panel?.contentView?.subviews.first as? ApertureChamber }

        func press(_ view: NSView, at place: CGPoint = CGPoint(x: 5, y: 5)) {
            stage.send(.leftMouseDown, at: place, of: view)
            stage.send(.leftMouseUp, at: place, of: view)
        }
    }

    @Test(arguments: Theme.allCases) func aPressPinsTheChamberInsideTheWindow(_ theme: Theme) throws {
        let peek = Peek(theme)
        defer { peek.stage.close() }
        peek.press(peek.view)
        let panel = try #require(peek.panel), chamber = try #require(peek.chamber)
        #expect(panel.accessibilityIdentifier() == "ravine.aperture.preview")
        #expect(peek.stage.frame.contains(panel.convertToScreen(chamber.convert(chamber.bounds, to: nil))))
        #expect(chamber.aperture.side == DesignGeometry.Aperture.popoverSize)
        let pixels = try Pixels(chamber)
        #expect(pixels.near(theme.palette.swatch(.e3), in: CGRect(x: 130, y: 20, width: 150, height: 80)) > 1_000)
        #expect(pixels.near(theme.palette.swatch(.e0), in: CGRect(x: 14, y: 118, width: 260, height: 22)) > 1_000, "the well of the line")

        // It follows the computer while it is open.
        let tall = chamber.frame.height
        peek.view.apply(Self.aperture(.stopped))
        #expect(peek.chamber === chamber && chamber.frame.height == tall - 34, "a stopped computer has no line to point at")
        // A second press on the aperture takes it away.
        peek.press(peek.view)
        #expect(peek.panel == nil)
    }

    @Test func aPressOnAParticleOfThePreviewGoesToItsLine() throws {
        let peek = Peek()
        defer { peek.stage.close() }
        peek.press(peek.view)
        let chamber = try #require(peek.chamber), panel = try #require(peek.panel)
        _ = try Pixels(chamber)
        let tool = try #require(chamber.aperture.hits.first { $0.kind == .tool }).point
        let hint = try Pixels(chamber).near(Theme.dark.palette.swatch(.ink), in: CGRect(x: 14, y: 118, width: 260, height: 22))
        chamber.aperture.mouseMoved(with: Self.mouse(.mouseMoved, at: tool, of: chamber.aperture))
        let line = try Pixels(chamber).near(Theme.dark.palette.swatch(.ink), in: CGRect(x: 14, y: 118, width: 260, height: 22))
        #expect(hint == 0 && line > 0, "its line is written in ink")
        panel.sendEvent(Self.mouse(.leftMouseDown, at: tool, of: chamber.aperture))
        #expect(peek.jumps == [11] && peek.panel == nil)
    }

    @Test func aRowOfThePreviewFiltersTheRecordToItsKind() throws {
        let peek = Peek()
        defer { peek.stage.close() }
        for (index, kind) in ApertureParticleKind.allCases.enumerated() {
            peek.press(peek.view)
            let chamber = try #require(peek.chamber), panel = try #require(peek.panel)
            let place = CGPoint(x: 40, y: chamber.bounds.height - 12 - 26 * CGFloat(ApertureParticleKind.allCases.count - index) + 13)
            let row = try #require(chamber.hitTest(chamber.convert(place, to: chamber.superview)))
            row.mouseEntered(with: Self.mouse(.mouseMoved, at: place, of: chamber))
            #expect(chamber.aperture.highlightKind == kind)
            panel.sendEvent(Self.mouse(.leftMouseDown, at: place, of: chamber))
            panel.sendEvent(Self.mouse(.leftMouseUp, at: place, of: chamber))
            #expect(peek.filters.last == kind && peek.panel == nil)
        }
    }

    /// A press elsewhere closes the preview and still does what it was for, and Escape closes it alone.
    @Test func aPressElsewhereOrEscapeClosesThePreview() {
        let peek = Peek()
        defer { peek.stage.close() }
        peek.press(peek.view)
        #expect(peek.panel != nil)
        peek.press(peek.beside)
        #expect(peek.panel == nil)
        #expect(peek.beside.events == [.leftMouseDown, .leftMouseUp])
        #expect(peek.stage.contentView?.subviews.count == 2, "nothing is left over the window")

        peek.press(peek.view)
        #expect(peek.panel != nil && peek.stage.firstResponder === peek.view)
        peek.stage.sendEvent(Self.key(53, in: peek.stage))
        #expect(peek.panel == nil)
        #expect(!peek.view.closePreview(), "there is none left to close")
    }

    /// The preview opens once the pointer rests on the aperture and closes once it has left both.
    @Test func thePointerOpensAndClosesAPreview() async throws {
        let peek = Peek()
        defer { peek.stage.close() }
        func settles(_ isOpen: Bool) async throws -> Bool {
            for _ in 0..<60 where (peek.panel != nil) != isOpen { try await Task.sleep(for: .milliseconds(25)) }
            return (peek.panel != nil) == isOpen
        }
        let event = Self.mouse(.mouseMoved, at: CGPoint(x: 5, y: 5), of: peek.view)
        peek.view.mouseEntered(with: event)
        #expect(peek.panel == nil)
        #expect(try await settles(true))
        // From the aperture onto the preview it stays.
        peek.view.mouseExited(with: event)
        peek.chamber?.mouseEntered(with: event)
        try await Task.sleep(for: .milliseconds(400))
        #expect(peek.panel != nil)
        peek.chamber?.mouseExited(with: event)
        #expect(try await settles(false))
        // A pointer that only passes over opens nothing.
        peek.view.mouseEntered(with: event)
        peek.view.mouseExited(with: event)
        try await Task.sleep(for: .milliseconds(300))
        #expect(peek.panel == nil)
    }

    /// The next preview starts with nothing pointed at: the views of the last one are gone.
    @Test func aClosedPreviewLeavesNoViews() async {
        let peek = Peek()
        defer { peek.stage.close() }
        weak var closed: ApertureChamber?
        autoreleasepool {
            #expect(peek.view.accessibilityPerformPress())
            closed = peek.chamber
            #expect(closed != nil)
            #expect(peek.view.closePreview())
        }
        await Task.yield()
        #expect(closed == nil)
    }

    // MARK: - Mark

    @Test(arguments: Theme.allCases) func theMarkIsAnInkHoodOverAClayCore(_ theme: Theme) throws {
        let mark = BrandMarkView(side: 44), palette = theme.palette
        mark.appearance = theme.appearance
        #expect(mark.intrinsicContentSize == NSSize(width: 44, height: 44))
        let unit = 44 / DesignGeometry.BrandMark.viewBox
        let hood = CGRect(x: 24 * unit, y: 13 * unit, width: 24 * unit, height: 6 * unit)
        let core = CGRect(x: 34 * unit, y: 34 * unit, width: 14 * unit, height: 14 * unit)
        let drawn = try Pixels(mark), scale = drawn.scale * drawn.scale
        #expect(Double(drawn.near(palette.swatch(.ink), in: hood)) >= hood.width * hood.height * scale * 0.9)
        #expect(Double(drawn.near(palette.swatch(.clay), in: core)) >= core.width * core.height * scale * 0.9)
        #expect(drawn.near(palette.swatch(.ink), in: core) == 0)
        mark.isEmpty = true
        let empty = try Pixels(mark)
        #expect(empty.near(palette.swatch(.ink)) == 0 && empty.near(palette.swatch(.ink3), in: hood) > 0)
    }
}
