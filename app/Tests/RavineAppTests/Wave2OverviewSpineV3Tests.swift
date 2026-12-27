import AppKit
import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The grain bench shared by Overview's lanes and the workspace's spine, Overview's crosshair on
// the timeline's axis, the spine's calipers and receipt aperture, and History's report titles.

@MainActor
@Suite struct Wave2OverviewSpineV3Tests {
    static let second: Int64 = 1_000_000_000

    static func line(
        _ seq: UInt64, at seconds: Int64, kind: String, fields: [String: Any] = [:], epistemic: String = "fact"
    ) -> RecordLine {
        Wire.recordLine(
            seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1,
            timeNs: seconds * second, kind: kind, is: epistemic, fields: fields, outside: "test")
    }

    /// One line of each stratum, a refused host, and a gap.
    static func series() -> AppKitCanvasesTests.TestGrain {
        let lines = [
            line(1, at: 1, kind: "model_call"),
            line(2, at: 2, kind: "tool_call"),
            line(3, at: 3, kind: "file_change"),
            line(4, at: 4, kind: "host_reached", fields: ["host": "api.example.com"]),
            line(5, at: 5, kind: "host_reached", fields: ["host": "evil.example", "denied": true]),
            line(6, at: 6, kind: "report", epistemic: "report"),
            line(7, at: 7, kind: "gap"),
            line(8, at: 8, kind: "model_call"),
        ]
        return AppKitCanvasesTests.TestGrain(lines)
    }

    static let axis = GrainAxis(knots: [GrainKnot(timeNs: 0, x: 6), GrainKnot(timeNs: 10 * second, x: 406)])

    // MARK: Restore arcs

    /// A restore is drawn to the checkpoint it names as that checkpoint is now, though the record
    /// has not changed: once its row lands, at its time, and no more once it is gone.
    @Test func aRestoreArcFollowsItsCheckpoint() async throws {
        let h = try PresenterHarness()
        let history = PresenterTestWire.historyHex(1)
        let restoreNs = 25 * Self.second
        h.stageProjection(PresenterTestWire.projection(
            history: history,
            computers: [PresenterTestWire.computerRow(id: 1, name: "web", state: .running)]))
        h.backend.modifyRecord(computer: 1) { rec in
            rec.rows = [
                PresenterTestWire.recordRow(
                    seq: 2, computer: 1, timeNs: restoreNs, kind: "computer_checkpoint",
                    fields: ["computer_id": .uint(1), "checkpoint": .uint(7), "taken": .bool(false)],
                    outside: nil, eventSeq: 2, history: history),
                PresenterTestWire.recordRow(
                    seq: 1, computer: 1, timeNs: 10 * Self.second, kind: "computer_checkpoint",
                    fields: ["computer_id": .uint(1), "checkpoint": .uint(7), "taken": .bool(true)],
                    outside: nil, eventSeq: 1, history: history),
            ]
        }
        h.backend.bump(.record, notify: false)
        h.sync()

        let cache = OverviewRestoreArcCache()
        func arcs(_ row: CheckpointRow) -> [OverviewWorkbenchModel.RestoreArc] {
            cache.arcs(for: 1, in: h.bridge, allCheckpointsById: [row.id: row])
        }
        func row(_ id: UInt64, at seconds: Int64) -> CheckpointRow {
            Wire.decode(CheckpointRow.self, [
                "id": id, "created_at_ns": seconds * Self.second, "trigger": "asked",
                "label": NSNull(), "parent": NSNull(),
            ])
        }
        #expect(arcs(row(8, at: 20)).isEmpty)
        #expect(arcs(row(7, at: 10)) == [.init(restoreNs: restoreNs, targetCheckpointId: 7, targetNs: 10 * Self.second)])
        #expect(arcs(row(7, at: 11)).map(\.targetNs) == [11 * Self.second])
        #expect(arcs(row(8, at: 20)).isEmpty)
        await h.close()
    }

    // MARK: Grain bench

    @Test func aLensEmphasizesTheStrataItReads() {
        #expect(GrainBenchStyle.emphasizedStrata(for: .record) == nil)
        #expect(GrainBenchStyle.emphasizedStrata(for: .diff) == IndexSet(integer: 2))
        #expect(GrainBenchStyle.emphasizedStrata(for: .network) == IndexSet(integer: 3))
        #expect(GrainBenchStyle.emphasizedStrata(for: .traffic) == IndexSet([0, 1]))
        #expect(GrainBenchStyle.opacities(emphasized: nil as IndexSet?) == [1, 1, 1, 1, 1])
        #expect(GrainBenchStyle.opacities(emphasized: IndexSet(integer: 3)) == [0.4, 0.4, 0.4, 1, 0.4])
        #expect(GrainBenchStyle.opacities(emphasized: IndexSet([0, 1])) == [1, 1, 0.4, 0.4, 0.4])
    }

    @Test func theGrainHoldsALineInItsStratumAndDrawsItInInk() throws {
        let palette = Palette(isDark: true)
        let columns = GrainBenchColumns.project(sources: [Self.series().benchSource()], axis: Self.axis, columnPitch: 2)
        #expect(columns.own[0].reduce(0, +) == 2)
        for stratum in 1...4 { #expect(columns.own[stratum].reduce(0, +) >= 1, "stratum \(stratum)") }
        #expect(columns.denied.contains(true))
        var raster = GrainRaster()
        let images = raster.redraw(columns, width: 412, palette: palette, scale: 2)
        #expect(images.map(\.stratum) == [0, 1, 2, 3, 4])
        for (stratum, image) in images {
            #expect(Self.pixels(in: try #require(image), near: palette.swatch(.ink)) > 0, "stratum \(stratum)")
        }
    }

    @Test func theAxisPlacesMomentsBetweenItsKnots() {
        // Three lines, in the middle of the first stretch, at the knot and in the middle of the second.
        let source = AppKitCanvasesTests.grainBenchSource(
            [(1, 5), (2, 10), (3, 15)].map { Self.line($0, at: $1, kind: "model_call") })
        let axis = GrainAxis(knots: [
            GrainKnot(timeNs: 0, x: 10), GrainKnot(timeNs: 10 * Self.second, x: 110), GrainKnot(timeNs: 20 * Self.second, x: 130),
        ])
        let columns = GrainBenchColumns.project(sources: [source], axis: axis, columnPitch: 2)
        let places = zip(columns.xs, columns.own[0]).filter { $0.1 > 0 }.map(\.0)
        #expect(places.count == 3)
        for (place, wanted) in zip(places, [60, 110, 120] as [CGFloat]) { #expect(abs(place - wanted) <= 4, "\(places)") }
        // A knot that turns time back is dropped.
        #expect(GrainAxis(knots: [GrainKnot(timeNs: 10, x: 0), GrainKnot(timeNs: 5, x: 20)]).knots.count == 1)
    }

    // MARK: Overview

    @Test func theCrosshairFallsWhereTheTimelinePutsItsCheckpoints() {
        let rows = [(1, 100), (2, 160), (3, 1_000), (4, 1_030)].map { id, seconds in
            Wire.decode(CheckpointRow.self, [
                "id": id, "created_at_ns": seconds * Self.second, "trigger": "asked", "label": NSNull(), "parent": NSNull(),
            ])
        }
        let range = OverviewTimeRange(t0Ns: 40 * Self.second, t1Ns: 1_200 * Self.second)
        let lane = OverviewWorkbenchModel.Lane(
            id: "c-1", computerId: 1, name: "dev-box", state: .running, isGhost: false, ghostSubtitle: nil,
            startNs: 40 * Self.second, endNs: 1_200 * Self.second, parentComputerId: nil, parentCheckpointId: nil,
            waitingLinkCount: 0, checkpoints: rows, restoreArcs: [], grainVersion: 0)
        let model = OverviewWorkbenchModel(lanes: [lane], range: range)
        let canvas = Self.canvas(model, width: 900, height: 48)
        for row in rows {
            let point = CGPoint(x: range.x(for: row.createdAtNs, width: 900), y: DesignGeometry.OverviewTimeline.railOffset + 4)
            #expect(canvas.hit(at: point)?.checkpoint?.id == row.id)
        }
        // Between two checkpoints, the moment under the crosshair is the moment it was put at.
        for ns in [130 * Self.second, 500 * Self.second, 1_010 * Self.second] {
            #expect(abs(range.timeNs(at: range.x(for: ns, width: 900), width: 900) - ns) < 1_000)
        }
        // The live end is at the end of every lane, and the record before the first checkpoint
        // leads in from the left.
        #expect(range.x(for: 1_200 * Self.second, width: 900) == 900 - OverviewTimeRange.rightMargin)
        #expect(range.x(for: 40 * Self.second, width: 900) < range.x(for: rows[0].createdAtNs, width: 900))
        // History's moment, as a date, maps to the same nanoseconds.
        let date = Date(timeIntervalSince1970: 500)
        #expect(TimelineTime.ns(date) == 500 * Self.second)
    }

    @Test func aLaneSaysItsAlertsAndNoStateCaption() {
        let summary = FleetComputerSummary(
            id: 1, name: "agent", state: .running, networkMode: .limited, sshAlias: nil, waitingLinkCount: 2,
            recentRefusedCount: 3, hasRecentGap: true, hasVerifyFailure: true)
        let alerts = OverviewLaneAlerts(summary: summary).alerts
        #expect(alerts.map(\.text) == ["2 links", "3 refused", "gap", "damaged"])
        #expect(alerts.map(\.tone) == [.attention, .alert, .attention, .alert])
        #expect(!alerts.contains { $0.text.localizedCaseInsensitiveContains("running") || $0.text.contains("limited") })
        let quiet = FleetComputerSummary(
            id: 2, name: "idle", state: .stopped, networkMode: .closed, sshAlias: nil, waitingLinkCount: 0,
            recentRefusedCount: 0, hasRecentGap: false, hasVerifyFailure: false)
        #expect(OverviewLaneAlerts(summary: quiet).alerts.isEmpty)
        #expect(OverviewLaneAlerts(summary: nil).alerts.isEmpty)
        let one = FleetComputerSummary(
            id: 3, name: "one", state: .running, networkMode: .open, sshAlias: nil, waitingLinkCount: 1,
            recentRefusedCount: 0, hasRecentGap: false, hasVerifyFailure: false)
        #expect(OverviewLaneAlerts(summary: one).alerts.map(\.text) == ["1 link"])
    }

    @Test func theLaneGeometryFollowsTheDesign() {
        #expect(TimelineLayout.laneHeight == 48)
        #expect(TimelineLayout.wideRail == 216)
        #expect(TimelineLayout.narrowRail == 188)
        #expect(Metrics.narrowBreakpoint == 1120)
        // Baseline leaves ridge room above and checkpoint labels below inside the 48pt lane.
        let rail = DesignGeometry.OverviewTimeline.railOffset
        let topInset = DesignGeometry.OverviewTimeline.ridgeTopInset
        #expect(rail > topInset && rail < TimelineLayout.laneHeight)
        #expect(rail + 8 < TimelineLayout.laneHeight)
        #expect(DesignGeometry.OverviewTimeline.checkpointHitMinY < rail)
        #expect(DesignGeometry.OverviewTimeline.ridgeContourCount == 8)
    }

    @Test func historyKeepsTheTimelineRoomAndAFewRows() {
        #expect(OverviewSplit.height(260, total: 800) == 260)
        #expect(OverviewSplit.height(10, total: 800) == OverviewSplit.minHeight)
        let total: CGFloat = 600
        let most = Double(total) - OverviewSplit.minTimeline - Double(OverviewSplit.barHeight + OverviewSplit.dividerHeight)
        #expect(OverviewSplit.height(5_000, total: total) == most)
        // A window too short for both still shows a few rows.
        #expect(OverviewSplit.height(5_000, total: 200) == OverviewSplit.minHeight)
        #expect(OverviewSplit.height(.nan, total: 800) == OverviewSplit.defaultHeight)
        // Auto-sizing fills slack below a small fleet up to 62% of Overview height.
        let autoSmall = OverviewSplit.autoHeight(laneCount: 2, total: 860)
        let autoLarge = OverviewSplit.autoHeight(laneCount: 14, total: 860)
        #expect(autoSmall > OverviewSplit.defaultHeight)
        #expect(autoSmall > autoLarge)
        #expect(autoLarge >= OverviewSplit.minHeight)
    }

    // MARK: History

    /// The title of what a program reports leans by its font: Plex is bundled without an italic face.
    @Test func aReportTitleIsSetSlantedByItsFont() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "web", state: .running)]))
        let pane = HistoryPane(bridge: h.bridge, window: h.window, shell: ShellState())
        func title(_ kind: EpistemicKind) throws -> OpticalLabel {
            let row = HistoryEntryRow(pane, bridge: h.bridge)
            row.entry = HistoryEntry(
                id: "h1:1", eventSeq: 1, time: nil, computer: c, category: .lifecycle, title: "Backup finished", kind: kind,
                source: .record(lineSeq: 1, of: nil), revert: nil)
            let hosted = HostedView(row, width: 960, height: HistoryEntryRow.height)
            defer { hosted.close() }
            return try #require(hosted.views(OpticalLabel.self).first { $0.text == "Backup finished" })
        }
        func lean(_ label: OpticalLabel) throws -> CGFloat { CTFontGetMatrix(try #require(label.font) as CTFont).c }
        let report = try title(.report), fact = try title(.fact)
        #expect(try lean(report) == RavineFonts.obliqueness && report.paint == .ink2)
        #expect(try lean(fact) == 0 && fact.paint == .ink)
        #expect(report.font?.familyName == fact.font?.familyName && report.font?.pointSize == fact.font?.pointSize)
        await h.close()
    }

    // MARK: Spine

    @Test func aCaliperIsTakenWithinSixAndAHalfPoints() {
        let caliper = GrainCaliper(a: 100, b: 200)
        #expect(GrainCaliperHit.tolerance == 6.5)
        #expect(GrainCaliperHit.hit(x: 100, caliper: caliper) == .a)
        #expect(GrainCaliperHit.hit(x: 93.5, caliper: caliper) == .a)
        #expect(GrainCaliperHit.hit(x: 106.5, caliper: caliper) == .a)
        #expect(GrainCaliperHit.hit(x: 93, caliper: caliper) == .sweep)
        #expect(GrainCaliperHit.hit(x: 107, caliper: caliper) == .slide)
        #expect(GrainCaliperHit.hit(x: 150, caliper: caliper) == .slide)
        #expect(GrainCaliperHit.hit(x: 193.5, caliper: caliper) == .b)
        #expect(GrainCaliperHit.hit(x: 206.5, caliper: caliper) == .b)
        #expect(GrainCaliperHit.hit(x: 207, caliper: caliper) == .sweep)
        #expect(GrainCaliperHit.hit(x: 150, caliper: nil) == .sweep)
        // Calipers given the wrong way round are read in order.
        #expect(GrainCaliperHit.hit(x: 100, caliper: GrainCaliper(a: 200, b: 100)) == .a)
        // Two calipers within reach of one another: the nearer one is taken.
        let close = GrainCaliper(a: 100, b: 108)
        #expect(GrainCaliperHit.hit(x: 101, caliper: close) == .a)
        #expect(GrainCaliperHit.hit(x: 107, caliper: close) == .b)
    }

    @Test func aReceiptApertureIsFrozenWithClayBrackets() throws {
        let computer = Wire.decode(ComputerRow.self, [
            "id": 1, "name": "main", "state": "running", "network_mode": "limited", "last_checkpoint": 4, "hosts": [], "read_hosts": [], "ask_unlisted": false, "ask_revision": 0, "services": [Any](),
        ])
        let slots = ReceiptApertureSlots(
            slots: [
                .init(kind: .model, u: -0.3, v: -0.5),
                .init(kind: .tool, u: 0.1, v: 0.02),
            ],
            counts: Dictionary(uniqueKeysWithValues: ApertureKind.allCases.map { kind in
                (kind, (kind == .model || kind == .tool) ? 1 : 0)
            }),
            total: 2)
        let receipt = ApertureModel(computer: computer, receipt: slots, spanText: "#2 → #4")
        #expect(receipt.isReceipt)
        #expect(receipt.receiptSpanText == "#2 → #4")
        #expect(receipt.modelCount == 1 && receipt.toolCount == 1)
        let live = ApertureModel(computer: computer, profile: .empty, waiting: 0)
        #expect(!live.isReceipt)

        // The receipt's aperture carries Clay at its corners; the live one has none.
        let palette = Palette(isDark: true)
        let clay = palette.swatch(.clay)
        let size = DesignGeometry.Aperture.spineCapSize
        #expect(Self.pixels(in: try Self.render(receipt, size: size, palette: palette), near: clay) > 0)
        #expect(Self.pixels(in: try Self.render(live, size: size, palette: palette), near: clay) == 0)
    }

    @Test func aLineTakesTheStratumTheBenchDrawsItIn() {
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "model_call")) == 0)
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "tool_call")) == 1)
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "file_change")) == 2)
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "host_reached")) == 3)
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "report", epistemic: "report")) == 4)
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "gap")) == nil)
    }

    @Test func theSpineFindsTheMomentOfALineThatFailedTheCheck() {
        let lines = [
            Self.line(1, at: 10, kind: "model_call"),
            Self.line(3, at: 30, kind: "tool_call"),
            Self.line(5, at: 50, kind: "file_change"),
        ]
        #expect(SpineBench.timeNs(forSeq: 1, in: lines) == 10 * Self.second)
        #expect(SpineBench.timeNs(forSeq: 3, in: lines) == 30 * Self.second)
        // Missing seq anchors to the preceding readable line.
        #expect(SpineBench.timeNs(forSeq: 4, in: lines) == 30 * Self.second)
        #expect(SpineBench.timeNs(forSeq: 1, in: []) == nil)
    }

    @Test func overviewShiftClickSpanAndHistoryDoubleClickOpenTarget() {
        let a = TimelineNodeKey(lane: 1, checkpoint: 4)
        let b = TimelineNodeKey(lane: 1, checkpoint: 1)
        let lane = OverviewWorkbenchModel.Lane(
            id: "c-1", computerId: 1, name: "dev-box", state: .running, isGhost: false, ghostSubtitle: nil,
            startNs: 0, endNs: 10_000, parentComputerId: nil, parentCheckpointId: nil, waitingLinkCount: 0,
            checkpoints: [WorkspaceReviewTests.checkpoint(1, parent: nil), WorkspaceReviewTests.checkpoint(4, parent: 1)],
            restoreArcs: [], grainVersion: 0)
        let model = OverviewWorkbenchModel(lanes: [lane], range: OverviewTimeRange(t0Ns: 0, t1Ns: 10_000))
        #expect(model.causalSpan(between: a, and: b) == TimelineSpan(computer: 1, span: ReceiptSpan(from: 1, to: 4)))
        #expect(model.causalSpan(between: a, and: a) == nil)
        #expect(model.causalSpan(between: a, and: TimelineNodeKey(lane: 1, checkpoint: 9)) == nil)

        let ckpt = HistoryEntry(
            id: "h1:1", eventSeq: 1, time: nil, computer: 1, category: .checkpoint,
            title: "Checkpoint #7", kind: .fact, source: .record(lineSeq: 1, of: nil), revert: nil)
        let restore = HistoryEntry(
            id: "h1:2", eventSeq: 2, time: nil, computer: 1, category: .restore,
            title: "Restored web to checkpoint #3", kind: .fact, source: .record(lineSeq: 2, of: nil), revert: nil)
        let lifecycle = HistoryEntry(
            id: "h1:3", eventSeq: 3, time: nil, computer: 1, category: .lifecycle,
            title: "Started web", kind: .fact, source: .record(lineSeq: 3, of: nil), revert: nil)
        #expect(HistoryRowOpen.checkpointId(of: ckpt) == 7)
        #expect(HistoryRowOpen.checkpointId(of: restore) == 3)
        #expect(HistoryRowOpen.checkpointId(of: lifecycle) == nil)
        #expect(HistoryRowOpen.matchesHistory(ckpt, current: "h1"))
        #expect(!HistoryRowOpen.matchesHistory(ckpt, current: "h2"))
    }

    /// The number of a checkpoint starts past its 2pt stem, never on it.
    @Test func theNumberOfACheckpointStandsBesideItsStem() throws {
        let row = Wire.decode(CheckpointRow.self, [
            "id": 1, "created_at_ns": 50 * Self.second, "trigger": "asked", "label": NSNull(), "parent": NSNull(),
        ] as [String: Any])
        let lane = OverviewWorkbenchModel.Lane(
            id: "c-1", computerId: 1, name: "dev-box", state: .running, isGhost: false, ghostSubtitle: nil, startNs: 0, endNs: 100 * Self.second,
            parentComputerId: nil, parentCheckpointId: nil, waitingLinkCount: 0, checkpoints: [row], restoreArcs: [], grainVersion: 0)
        let canvas = Self.canvas(
            OverviewWorkbenchModel(lanes: [lane], range: OverviewTimeRange(t0Ns: 0, t1Ns: 100 * Self.second)), width: 600, height: 48)
        let pixels = try AppKitCanvasesTests.Pixels(canvas)
        let x = canvas.model.range.x(for: row.createdAtNs, width: 600).rounded(), under = DesignGeometry.OverviewTimeline.railOffset + 2
        func inked(_ left: CGFloat, _ width: CGFloat) -> Int { pixels.inked(in: CGRect(x: left, y: under, width: width, height: 8)) }
        #expect(inked(x - 1, 2) > 0, "its stem")
        #expect(inked(x + 1, 1.5) == 0, "a gap after it")
        #expect(inked(x + 3, 12) > 0, "its number")
    }

    @Test func timelineAxisPreservesFractionalViewportWidth() {
        let range = OverviewTimeRange(t0Ns: 0, t1Ns: 100 * Self.second)
        #expect(range.x(for: 100 * Self.second, width: 883.5) == 883.5 - OverviewTimeRange.rightMargin)
    }

    @Test func overviewTimeRangeMapsLinearTimeAndPicksAdaptiveTicks() {
        let hour = OverviewTimeRange.hourNs
        let range = OverviewTimeRange(t0Ns: 9 * hour, t1Ns: 14 * hour + 32 * OverviewTimeRange.minuteNs)
        let width: CGFloat = 1000
        #expect(range.x(for: range.t0Ns, width: width) == OverviewTimeRange.leftMargin)
        #expect(range.x(for: range.t1Ns, width: width) == width - OverviewTimeRange.rightMargin)
        // 5.5 hours across ~942pt -> ~2.84 pt/min -> 30-min ticks (>= 70pt apart).
        func steps(_ range: OverviewTimeRange) -> Set<Int64> {
            let ticks = range.ticks(width: width).map(\.ns)
            return Set(zip(ticks, ticks.dropFirst()).map { ($1 - $0) / OverviewTimeRange.minuteNs })
        }
        #expect(steps(range) == [30])
        // Short 10-min span across ~942pt -> ~94 pt/min -> 1-min ticks.
        let short = OverviewTimeRange(t0Ns: 0, t1Ns: 10 * OverviewTimeRange.minuteNs)
        #expect(steps(short) == [1])
    }

    @Test func overviewCausalSpanValidatesLineageAndStaticRasterDrawsImage() throws {
        let cp1 = WorkspaceReviewTests.checkpoint(1, parent: nil)
        let cp2 = WorkspaceReviewTests.checkpoint(2, parent: 1)
        let cp3 = WorkspaceReviewTests.checkpoint(3, parent: 1) // fork child checkpoint
        let cp4 = WorkspaceReviewTests.checkpoint(4, parent: nil) // unrelated computer
        let lane1 = OverviewWorkbenchModel.Lane(
            id: "c-1", computerId: 1, name: "dev-box", state: .running, isGhost: false, ghostSubtitle: nil,
            startNs: 0, endNs: 300 * Self.second, parentComputerId: nil, parentCheckpointId: nil,
            waitingLinkCount: 1, checkpoints: [cp1, cp2], restoreArcs: [], grainVersion: 0
        )
        let lane2 = OverviewWorkbenchModel.Lane(
            id: "c-2", computerId: 2, name: "fix-auth", state: .paused, isGhost: false, ghostSubtitle: nil,
            startNs: 100 * Self.second, endNs: 250 * Self.second, parentComputerId: 1, parentCheckpointId: 1,
            waitingLinkCount: 0, checkpoints: [cp3], restoreArcs: [], grainVersion: 0
        )
        let lane3 = OverviewWorkbenchModel.Lane(
            id: "c-3", computerId: 3, name: "scratch", state: .stopped, isGhost: false, ghostSubtitle: nil,
            startNs: 120 * Self.second, endNs: 200 * Self.second, parentComputerId: nil, parentCheckpointId: nil,
            waitingLinkCount: 0, checkpoints: [cp4], restoreArcs: [], grainVersion: 0
        )
        let model = OverviewWorkbenchModel(
            lanes: [lane1, lane2, lane3],
            range: OverviewTimeRange(t0Ns: 0, t1Ns: 300 * Self.second)
        )

        #expect(
            model.causalSpan(between: TimelineNodeKey(lane: 1, checkpoint: 1), and: TimelineNodeKey(lane: 1, checkpoint: 2))
                == TimelineSpan(computer: 1, span: ReceiptSpan(from: 1, to: 2))
        )
        #expect(
            model.causalSpan(between: TimelineNodeKey(lane: 1, checkpoint: 1), and: TimelineNodeKey(lane: 2, checkpoint: 3))
                == TimelineSpan(computer: 2, span: ReceiptSpan(from: 1, to: 3))
        )
        #expect(
            model.causalSpan(between: TimelineNodeKey(lane: 1, checkpoint: 2), and: TimelineNodeKey(lane: 3, checkpoint: 4))
                == nil
        )

        let canvas = Self.canvas(model, width: 600, height: 144)
        #expect(canvas.strips.count == 3)
        for (_, layer) in canvas.strips.values {
            let image = try #require(layer.contents) as! CGImage
            #expect(CGFloat(image.width) == 600 * canvas.pixelScale && CGFloat(image.height) == 48 * canvas.pixelScale)
        }
    }

    @Test func overviewRidgeProfileBuildsSmoothDensityContoursAndClampsToLaneBounds() throws {
        let maxH = DesignGeometry.OverviewTimeline.railOffset - DesignGeometry.OverviewTimeline.ridgeTopInset
        // Empty bins or narrow spans emit no ridge profile.
        #expect(OverviewRidgeProfile.build(left: 10, right: 200, bins: Array(repeating: 0, count: 40), maxHeight: maxH) == nil)
        #expect(OverviewRidgeProfile.build(left: 10, right: 12, bins: [5, 5], maxHeight: maxH) == nil)

        // Single isolated event yields a smooth symmetric peak strictly bounded by maxH.
        var single = Array(repeating: UInt64(0), count: 41)
        single[20] = 4
        let singleProfile = try #require(OverviewRidgeProfile.build(left: 20, right: 220, bins: single, maxHeight: maxH))
        #expect(singleProfile.xs.count == 41)
        #expect(singleProfile.heights[20] > 0 && singleProfile.heights[20] <= maxH)
        #expect(abs(singleProfile.heights[19] - singleProfile.heights[21]) < 0.001)
        #expect(singleProfile.heights[20] > singleProfile.heights[19])
        #expect(singleProfile.heights[19] > singleProfile.heights[15])
        #expect(singleProfile.heights[0] == 0 && singleProfile.heights[40] == 0)

        // Sustained dense burst reaches full maxH without ever exceeding it.
        let dense = Array(repeating: UInt64(12), count: 30)
        let denseProfile = try #require(OverviewRidgeProfile.build(left: 0, right: 120, bins: dense, maxHeight: maxH))
        #expect(abs((denseProfile.heights.max() ?? 0) - maxH) < 0.001)
        #expect(denseProfile.heights.allSatisfy { $0 >= 0 && $0 <= maxH + 0.001 })

        // Bin counts clamp cleanly and contour opacities follow the study progression.
        #expect(OverviewRidgeProfile.binCount(spanWidth: 1) == 2)
        #expect(OverviewRidgeProfile.binCount(spanWidth: 50_000) == OverviewRidgeProfile.maxBins)
        #expect(OverviewRidgeProfile.contourOpacity(index: 0) == DesignGeometry.OverviewTimeline.ridgeCrestOpacity)
        for idx in 1..<(DesignGeometry.OverviewTimeline.ridgeContourCount - 1) {
            #expect(OverviewRidgeProfile.contourOpacity(index: idx) < OverviewRidgeProfile.contourOpacity(index: idx + 1))
        }

        // Unverified reports, unreadable lines, gaps and control lines never raise the fact ridge.
        let nonFactGrain = AppKitCanvasesTests.TestGrain(
            [
                Self.line(1, at: 10, kind: "report", epistemic: "report"),
                Self.line(2, at: 20, kind: "gap"),
                Self.line(3, at: 30, kind: "control"),
            ],
            unreadable: [40 * Self.second])
        let nonFactProj = nonFactGrain.project(columnCount: 20, t0: 0, t1: 60 * Self.second)
        let nonFactBins = OverviewRidgeProfile.bins(from: nonFactProj)
        #expect(nonFactBins.allSatisfy { $0 == 0 })
        #expect(OverviewRidgeProfile.build(left: 10, right: 200, bins: nonFactBins, maxHeight: maxH) == nil)
        #expect(nonFactProj.densities[4].contains { $0 > 0 })
        #expect(nonFactProj.unreadable.contains(true))
        #expect(nonFactProj.control.contains(true))

        // Rendered image of a non-fact-only lane keeps the upper ridge zone completely empty.
        let renderGrain = AppKitCanvasesTests.TestGrain(
            [
                Self.line(1, at: 10, kind: "report", epistemic: "report"),
                Self.line(3, at: 30, kind: "control"),
            ],
            unreadable: [40 * Self.second])
        let lane = OverviewWorkbenchModel.Lane(
            id: "c-9", computerId: 9, name: "report-only", state: .running, isGhost: false, ghostSubtitle: nil,
            startNs: 0, endNs: 60 * Self.second, parentComputerId: nil, parentCheckpointId: nil,
            waitingLinkCount: 0, checkpoints: [], restoreArcs: [], grainVersion: 1
        )
        let model = OverviewWorkbenchModel(lanes: [lane], range: OverviewTimeRange(t0Ns: 0, t1Ns: 60 * Self.second))
        let pixels = try AppKitCanvasesTests.Pixels(Self.canvas(model, width: 400, height: 48) { id in
            id == 9 ? renderGrain.timelineSource : .empty
        })
        // Before the line of now, the ridge's room over the rail holds no ink, and the dotted report, the control line and the one that
        // cannot be read have their marks on it and under it.
        #expect(pixels.inked(in: CGRect(x: 10, y: 5, width: 330, height: 23)) == 0)
        #expect(pixels.inked(in: CGRect(x: 10, y: 35, width: 350, height: 8)) > 0)
    }

    @Test func overviewForkCurveProducesMonotonicBranchingPathsAcrossLeadCases() throws {
        // Long lead: S-curve drops in forkMaxElbow, then runs horizontally to child start.
        let wide = OverviewForkCurve.make(fx: 100, fy: 33.5, tx: 160, ty: 81.5, childEndX: 400)
        #expect(wide.curveEndX == 100 + DesignGeometry.OverviewTimeline.forkMaxElbow)
        #expect(wide.endX == 160)
        #expect(wide.railStartX == 160)

        // Medium lead: S-curve lands directly on child start.
        let medium = OverviewForkCurve.make(fx: 100, fy: 33.5, tx: 112, ty: 81.5, childEndX: 400)
        #expect(medium.curveEndX == 112 && medium.endX == 112 && medium.railStartX == 112)

        // Instant fork (tx == fx): curves smoothly into child without protruding left stub.
        let instant = OverviewForkCurve.make(fx: 100, fy: 33.5, tx: 100, ty: 81.5, childEndX: 300)
        #expect(instant.curveEndX == 114 && instant.endX == 114 && instant.railStartX == 114)

        // Tiny instant child: never overshoots childEndX.
        let tiny = OverviewForkCurve.make(fx: 100, fy: 33.5, tx: 100, ty: 81.5, childEndX: 105)
        #expect(tiny.curveEndX == 105 && tiny.endX == 105 && tiny.railStartX == 105)

        // Verify strict X monotonicity along the Bezier for all non-degenerate curves.
        for curve in [wide, medium, instant, tiny] {
            var prevX = curve.fx - 1
            for step in 0...20 {
                let t = CGFloat(step) / 20
                let mt = 1 - t
                let x = mt * mt * mt * curve.fx
                    + 3 * mt * mt * t * curve.cp1x
                    + 3 * mt * t * t * curve.cp2x
                    + t * t * t * curve.curveEndX
                #expect(x >= prevX - 0.0001, "non-monotonic X at step \(step)")
                prevX = x
            }
        }

        // Crossing lookup returns nil outside (fy, ty) and lies inside [fx, curveEndX] between them.
        #expect(wide.crossX(atY: 33.5) == nil)
        #expect(wide.crossX(atY: 81.5) == nil)
        let midX = try #require(wide.crossX(atY: 57.5))
        #expect(midX > wide.fx && midX < wide.curveEndX)
    }

    @Test func overviewStaticRasterDrawsRidgesForksGapsRefusedAndPreservesHoverPerformance() async throws {
        // Populate computer 1 with bursts of activity, a refused host, and a record gap.
        var lines1: [RecordLine] = []
        var seq: UInt64 = 1
        for sec in stride(from: Int64(20), through: Int64(280), by: 4) {
            lines1.append(Self.line(seq, at: sec, kind: "model_call")); seq += 1
            lines1.append(Self.line(seq, at: sec + 1, kind: "tool_call")); seq += 1
            lines1.append(Self.line(seq, at: sec + 2, kind: "file_change")); seq += 1
        }
        lines1.append(Self.line(seq, at: 150, kind: "gap")); seq += 1
        lines1.append(Self.line(seq, at: 210, kind: "host_reached", fields: ["host": "blocked.example", "denied": true])); seq += 1

        // Populate forked computer 2 with its own activity burst.
        var lines2: [RecordLine] = []
        for sec in stride(from: Int64(130), through: Int64(240), by: 5) {
            lines2.append(Self.line(seq, at: sec, kind: "tool_call")); seq += 1
            lines2.append(Self.line(seq, at: sec + 1, kind: "file_change")); seq += 1
        }

        let grain1 = AppKitCanvasesTests.TestGrain(lines1)
        let grain2 = AppKitCanvasesTests.TestGrain(lines2)
        let h = try PresenterHarness()
        h.backend.stageGrainGaps(grain1.gapTimes, computer: 1)
        h.backend.stageGrainGaps(grain2.gapTimes, computer: 2)
        h.backend.setGrainProjectHandler { request, capacity in
            let g = request.computer == 1 ? grain1 : request.computer == 2 ? grain2 : AppKitCanvasesTests.TestGrain([])
            let proj = g.project(columnCount: capacity, t0: request.fromNs, t1: request.toNs, keepsLater: request.keepsLater)
            return (0..<capacity).map { col in
                PresenterGrainColumn(
                    counts: (proj.densities[0][col], proj.densities[1][col], proj.densities[2][col], proj.densities[3][col], proj.densities[4][col]),
                    isDenied: proj.denied[col], isControl: proj.control[col], isUnreadable: proj.unreadable[col], isGap: proj.gap[col])
            }
        }
        h.sync()

        let cp1 = Wire.decode(CheckpointRow.self, [
            "id": 1, "created_at_ns": 100 * Self.second, "trigger": "asked", "label": "base", "parent": NSNull(),
        ] as [String: Any])
        let cp2 = Wire.decode(CheckpointRow.self, [
            "id": 2, "created_at_ns": 240 * Self.second, "trigger": "scheduled", "label": NSNull(), "parent": 1,
        ] as [String: Any])
        let cp3 = Wire.decode(CheckpointRow.self, [
            "id": 3, "created_at_ns": 200 * Self.second, "trigger": "asked", "label": "forked", "parent": 1,
        ] as [String: Any])

        let lane1 = OverviewWorkbenchModel.Lane(
            id: "c-1", computerId: 1, name: "dev-box", state: .running, isGhost: false, ghostSubtitle: nil,
            startNs: 0, endNs: 300 * Self.second, parentComputerId: nil, parentCheckpointId: nil,
            waitingLinkCount: 0, checkpoints: [cp1, cp2], restoreArcs: [], grainVersion: 1
        )
        let lane2 = OverviewWorkbenchModel.Lane(
            id: "c-2", computerId: 2, name: "fix-auth", state: .paused, isGhost: false, ghostSubtitle: nil,
            startNs: 120 * Self.second, endNs: 250 * Self.second, parentComputerId: 1, parentCheckpointId: 1,
            waitingLinkCount: 0, checkpoints: [cp3], restoreArcs: [], grainVersion: 1
        )
        let model = OverviewWorkbenchModel(
            lanes: [lane1, lane2],
            range: OverviewTimeRange(t0Ns: 0, t1Ns: 300 * Self.second)
        )

        for isDark in [true, false] {
            let canvas = Self.canvas(model, bridge: h.bridge, width: 600, height: 96, dark: isDark), palette = Palette(isDark: isDark)
            let pixels = try AppKitCanvasesTests.Pixels(canvas), scheme = isDark ? "dark" : "light"
            // The room over the first rail holds the ridge of what its computer did.
            #expect(pixels.inked(in: CGRect(x: 20, y: 6, width: 500, height: 24)) > 200, "\(scheme) ridge area was empty")
            // Between the two rails the line of the fork goes from its checkpoint down.
            let from = model.range.x(for: 100 * Self.second, width: 600)
            #expect(pixels.inked(in: CGRect(x: max(0, from - 2), y: 37, width: 30, height: 40)) > 40, "\(scheme) fork curve missing")
            #expect(pixels.near(palette.swatch(.amber)) > 0, "\(scheme) gap mark missing")
            #expect(pixels.near(palette.swatch(.carmine)) > 0, "\(scheme) refused host mark missing")
        }

        // Checkpoint hit-testing targets the baseline/checkpoint strip below y = 27, while ridge hits open the lane.
        let cp1X = model.range.x(for: cp1.createdAtNs, width: 600)
        let canvas = Self.canvas(model, bridge: h.bridge, width: 600, height: 96)
        let cpHit = try #require(canvas.hit(at: CGPoint(x: cp1X, y: 38)))
        #expect(cpHit.lane == 0 && cpHit.checkpoint?.id == 1)
        let ridgeHit = try #require(canvas.hit(at: CGPoint(x: cp1X, y: 14)))
        #expect(ridgeHit.lane == 0 && ridgeHit.checkpoint == nil)
        #expect(canvas.hit(at: CGPoint(x: cp1X, y: 120)) == nil)

        // What is pointed at or picked draws no lane again.
        #expect(canvas.drawnStrips == 2)
        canvas.litLane = 0
        canvas.anchor = TimelineNodeKey(lane: 1, checkpoint: 1)
        canvas.crosshair = TimelineCrosshair(timeNs: 150 * Self.second, computer: 1)
        canvas.apply(model, bridge: h.bridge)
        #expect(canvas.drawnStrips == 2)
        await h.close()
    }

    /// Every lane in view holds a strip wherever the timeline is scrolled to, by a point or by lanes,
    /// and after lanes came and went under a clip that did not move.
    @Test func everyLaneInViewHoldsAStripWhileScrolling() {
        let laneH = TimelineLayout.laneHeight
        func model(_ count: Int) -> OverviewWorkbenchModel {
            let lanes = (0..<count).map { i in
                OverviewWorkbenchModel.Lane(
                    id: "c-\(i)", computerId: UInt64(i + 1), name: "c\(i)", state: .running, isGhost: false,
                    ghostSubtitle: nil, startNs: 0, endNs: 100 * Self.second, parentComputerId: nil,
                    parentCheckpointId: nil, waitingLinkCount: 0, checkpoints: [], restoreArcs: [], grainVersion: 1)
            }
            return OverviewWorkbenchModel(lanes: lanes, range: OverviewTimeRange(t0Ns: 0, t1Ns: 100 * Self.second))
        }
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 600, height: 4 * laneH))
        let canvas = TimelineCanvas()
        func show(_ count: Int) {
            canvas.frame = CGRect(x: 0, y: 0, width: 600, height: CGFloat(count) * laneH)
            canvas.apply(model(count)) { _ in .empty }
        }
        scroll.documentView = canvas
        show(40)
        func expectStripsInView() {
            let visible = canvas.convert(scroll.contentView.bounds, from: scroll.contentView)
            let first = max(0, Int((visible.minY / laneH).rounded(.down)))
            let last = min(Int(canvas.bounds.height / laneH), Int((visible.maxY / laneH).rounded(.up)))
            #expect(Set(canvas.strips.keys).isSuperset(of: first..<last), "\(visible)")
            #expect(canvas.strips.values.allSatisfy { $0.layer.contents != nil && $0.layer.superlayer != nil })
        }
        for y in [0, 1, laneH - 1, laneH, 7.5 * laneH, 7.5 * laneH + 1, 30 * laneH, 36 * laneH, 2 * laneH] {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
            expectStripsInView()
        }
        show(6)
        expectStripsInView()
        show(40)
        expectStripsInView()
    }

    @Test func historyDisplayKindsAndQueryFilterMatchWorkbenchCategories() {
        let entries = [
            HistoryEntry(id: "h:1", eventSeq: 1, time: nil, computer: 1, category: .checkpoint, title: "Checkpoint #18 of dev-box", kind: .fact, source: .record(lineSeq: 1, of: nil), revert: nil),
            HistoryEntry(id: "h:2", eventSeq: 2, time: nil, computer: 2, category: .boundary, title: "Allowed github.com on fix-auth", kind: .fact, source: .record(lineSeq: 2, of: nil), revert: nil),
            HistoryEntry(id: "h:3", eventSeq: 3, time: nil, computer: 2, category: .boundary, title: "Gave secret github to fix-auth as GITHUB_TOKEN", kind: .fact, source: .record(lineSeq: 3, of: nil), revert: nil),
            HistoryEntry(id: "h:4", eventSeq: 4, time: nil, computer: 2, category: .boundary, title: "Approved a browser sign-in link", kind: .fact, source: .record(lineSeq: 4, of: nil), revert: nil),
            HistoryEntry(id: "h:5", eventSeq: 5, time: nil, computer: 3, category: .lifecycle, title: "Stopped scratch", kind: .fact, source: .record(lineSeq: 5, of: nil), revert: nil),
        ]
        #expect(entries.map(HistoryDisplayKind.of) == [.checkpoint, .network, .secret, .link, .lifecycle])

        let names: [UInt64: String] = [1: "dev-box", 2: "fix-auth", 3: "scratch"]
        let filtered = HistoryQueryFilter.filter(
            entries: entries,
            displayKinds: [.network, .secret],
            computers: [2],
            query: "github",
            computerName: { names[$0] ?? "" }
        )
        #expect(filtered.map(\.id) == ["h:2", "h:3"])
    }

    // MARK: Pixels

    static func render(_ model: ApertureModel, size: CGFloat, palette: Palette) throws -> CGImage {
        let scale: CGFloat = 2
        let side = Int(size * scale)
        let ctx = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.scaleBy(x: scale, y: scale)
        _ = ApertureRenderer.draw(in: ctx, size: size, model: model, palette: palette, isDark: palette.isDark)
        return try #require(ctx.makeImage())
    }

    /// How many opaque pixels of `image` are within a few steps of `swatch`.
    static func pixels(in image: CGImage, near swatch: Swatch, alphaOver leastAlpha: Int = 200) -> Int {
        let width = image.width, height = image.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return 0 }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let target = [swatch.red, swatch.green, swatch.blue].map { Int(($0 * 255).rounded()) }
        var count = 0
        for i in stride(from: 0, to: data.count, by: 4) {
            let alpha = Int(data[i + 3])
            guard alpha > leastAlpha else { continue }
            let rgb = (0..<3).map { Int(data[i + $0]) * 255 / alpha }
            if zip(rgb, target).allSatisfy({ abs($0 - $1) <= 24 }) { count += 1 }
        }
        return count
    }

    /// The lanes of `model` as Overview draws them, with optional grain projection.
    static func canvas(
        _ model: OverviewWorkbenchModel,
        bridge: PresenterBridge? = nil,
        width: CGFloat,
        height: CGFloat,
        dark: Bool = true,
        grain: ((UInt64) -> TimelineCanvas.GrainSource)? = nil
    ) -> TimelineCanvas {
        let canvas = TimelineCanvas(frame: CGRect(x: 0, y: 0, width: width, height: height))
        canvas.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if let grain {
            canvas.apply(model, grain: grain)
        } else if let bridge {
            canvas.apply(model, bridge: bridge)
        } else {
            canvas.apply(model) { _ in .empty }
        }
        return canvas
    }
}
