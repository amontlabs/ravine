import AppKit
import Foundation
import RavineClient
import SwiftUI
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
    static func series() -> GrainSeries {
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
        var series = GrainSeries()
        series.append(lines: lines[...], unreadableTimes: [])
        return series
    }

    static let axis = GrainAxis(knots: [GrainKnot(timeNs: 0, x: 6), GrainKnot(timeNs: 10 * second, x: 406)])

    static func bench(_ content: GrainBenchContent) -> GrainBenchNSView {
        let view = GrainBenchNSView()
        view.frame = CGRect(x: 0, y: 0, width: 412, height: DesignTokens.Layout.spineHeight)
        view.palette = Palette(scheme: .dark)
        view.apply(content)
        return view
    }

    static func content(version: UInt64 = 1) -> GrainBenchContent {
        GrainBenchContent(
            sources: [GrainBenchSource(series: series())], grainVersion: version, axis: axis, style: .spine)
    }

    // MARK: Restore arcs

    /// A restore is drawn to the checkpoint it names as that checkpoint is now, though the record
    /// has not changed: once its row lands, at its time, and no more once it is gone.
    @Test func aRestoreArcFollowsItsCheckpoint() throws {
        let feed = ComputerFeed(id: 1)
        var record = ReceiptCutTests.Builder(1)
        record.taken(7)
        record.wentBack(7)
        let restoreNs = try #require(record.lines.last?.timeNs)
        feed.settle(log: RecordLog(lines: record.lines), changed: true, update: RecordFeedRead(before: nil, base: nil, observedAt: 0), nowNs: 0)
        let cache = OverviewRestoreArcCache()
        func arcs(_ row: CheckpointRow) -> [OverviewWorkbenchModel.RestoreArc] {
            cache.arcs(for: 1, feed: feed, allCheckpointsById: [row.id: row])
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
    }

    // MARK: Grain bench

    @Test func theBenchDrawsFiveStrataEachOnALayerOfItsOwn() {
        let view = Self.bench(Self.content())
        #expect(view.stratumLayers.count == 5)
        #expect(view.stratumLayers.allSatisfy { $0.contents != nil })
        #expect(view.rasterizeCount == 1)
        // Each stratum's layer sits at its own pitch under the rail.
        for (index, layer) in view.stratumLayers.enumerated() {
            #expect(layer.frame.minY == DesignGeometry.GrainBench.strataTop + CGFloat(index) * DesignGeometry.GrainBench.stratumPitch)
            #expect(layer.frame.height == DesignGeometry.GrainBench.stratumPitch)
        }
        // Every stratum holds its line; the Host stratum its refused host too.
        let columns = view.columns
        #expect(columns.own[0].reduce(0, +) == 2)
        for stratum in 1...4 { #expect(columns.own[stratum].reduce(0, +) >= 1, "stratum \(stratum)") }
        #expect(columns.denied.contains(true))
        #expect(columns.gap.contains(true))
    }

    @Test func aLensMovesOnlyTheOpacityOfTheStrata() {
        let view = Self.bench(Self.content())
        let drawn = view.rasterizeCount
        let images = view.stratumLayers.map { $0.contents as AnyObject? }
        for lens in ComputerLens.allCases {
            var next = view.content
            next.emphasizedStrata = GrainBenchStyle.emphasizedStrata(for: lens)
            view.apply(next)
            let expected = GrainBenchStyle.opacities(emphasized: next.emphasizedStrata)
            #expect(view.stratumLayers.map(\.opacity) == expected, "\(lens)")
            #expect(view.rasterizeCount == drawn, "\(lens) drew the grain again")
            #expect(zip(view.stratumLayers, images).allSatisfy { ($0.contents as AnyObject?) === $1 }, "\(lens)")
        }
        #expect(GrainBenchStyle.emphasizedStrata(for: .record) == nil)
        #expect(GrainBenchStyle.emphasizedStrata(for: .diff) == IndexSet(integer: 2))
        #expect(GrainBenchStyle.emphasizedStrata(for: .network) == IndexSet(integer: 3))
        #expect(GrainBenchStyle.emphasizedStrata(for: .traffic) == IndexSet([0, 1]))
        #expect(GrainBenchStyle.opacities(emphasized: nil as IndexSet?) == [1, 1, 1, 1, 1])
        #expect(GrainBenchStyle.opacities(emphasized: IndexSet(integer: 3)) == [0.4, 0.4, 0.4, 1, 0.4])
        #expect(GrainBenchStyle.opacities(emphasized: IndexSet([0, 1])) == [1, 1, 0.4, 0.4, 0.4])
    }

    @Test func newGrainOrANewAxisDrawsAgainAndOverlaysDoNot() {
        let view = Self.bench(Self.content())
        var next = view.content
        next.caliper = GrainCaliper(a: 60, b: 200)
        next.needleX = 120
        next.crosshairX = 140
        view.apply(next)
        #expect(view.rasterizeCount == 1, "an overlay drew the grain again")
        next.grainVersion = 2
        view.apply(next)
        #expect(view.rasterizeCount == 2)
        next.axis = GrainAxis(knots: [GrainKnot(timeNs: 0, x: 6), GrainKnot(timeNs: 20 * Self.second, x: 406)])
        view.apply(next)
        #expect(view.rasterizeCount == 3)
    }

    @Test func theOverlaysFollowTheirPlaces() {
        var content = Self.content()
        content.caliper = GrainCaliper(a: 200, b: 60)
        content.needleX = 120.3
        content.crosshairX = 140
        content.crosshairMarkY = 12
        let view = Self.bench(content)
        #expect(!view.spanFillLayer.isHidden && !view.caliperLayer.isHidden)
        let span = view.spanFillLayer.path?.boundingBox
        #expect(span == CGRect(x: 60, y: 0, width: 140, height: DesignGeometry.GrainBench.scaleTop))
        let calipers = view.caliperLayer.path?.boundingBox ?? .null
        #expect(calipers.minX <= 57 && calipers.maxX >= 203, "\(calipers)")
        #expect(!view.needleLayer.isHidden)
        let needle = view.needleLayer.path?.boundingBox ?? .null
        #expect(needle.maxY == DesignGeometry.GrainBench.scaleTop)
        #expect(abs(needle.midX - 120.5) <= 3)
        let cross = view.crosshairLayer.path?.boundingBox ?? .null
        #expect(!view.crosshairLayer.isHidden)
        #expect(cross.minX >= 136 && cross.maxX <= 145)
        #expect(view.nowLayer.isHidden, "a bench that is not live and names no now draws no rule")

        // Cleared, they hide.
        var cleared = view.content
        cleared.caliper = nil
        cleared.needleX = nil
        cleared.crosshairX = nil
        view.apply(cleared)
        #expect(view.spanFillLayer.isHidden && view.caliperLayer.isHidden && view.needleLayer.isHidden && view.crosshairLayer.isHidden)
    }

    @Test func theOverlaysAreClayAndNowIsNeutral() {
        let palette = Palette(scheme: .light)
        var content = Self.content()
        content.caliper = GrainCaliper(a: 60, b: 200)
        content.crosshairX = 140
        content.needleX = 100
        content.nowX = 400
        let view = Self.bench(content)
        view.palette = palette
        view.apply(view.content)
        let clay = palette.swatch(.clay).cgColor
        #expect(view.caliperLayer.fillColor == clay)
        #expect(view.needleLayer.fillColor == clay)
        #expect(view.crosshairLayer.fillColor == clay)
        #expect(view.nowLayer.fillColor == palette.swatch(.lineStrong).cgColor)
        #expect(view.nowLayer.fillColor != clay)
    }

    @Test func aBenchOffScreenOrNotLiveSchedulesNothing() {
        var content = Self.content()
        let view = Self.bench(content)
        #expect(!view.isRefreshScheduled)
        // Live, but in no window: nothing sleeps toward the next point either.
        content.isLive = true
        content.liveEndX = 406
        view.clock = { 12 * Self.second }
        view.apply(content)
        #expect(!view.isVisibleOnScreen)
        #expect(!view.isRefreshScheduled)
        // The live end sits at the clock's now.
        #expect(view.drawnAxis.endNs == 12 * Self.second)
        #expect(view.drawnAxis.knots.last?.x == 406)
        view.tearDown()
        #expect(!view.isRefreshScheduled)
    }

    @Test func theLiveEndWaitsOneWholePoint() {
        // A minute over 120 points: half a second a point.
        let minute = GrainAxis(knots: [GrainKnot(timeNs: 0, x: 0), GrainKnot(timeNs: 60 * Self.second, x: 120)])
        #expect(GrainBenchClock.refreshDelaySeconds(axis: minute) == 0.5)
        // An hour over 100 points: 36 seconds.
        let hour = GrainAxis(knots: [GrainKnot(timeNs: 0, x: 0), GrainKnot(timeNs: 3_600 * Self.second, x: 100)])
        #expect(GrainBenchClock.refreshDelaySeconds(axis: hour) == 36)
        // Never a frame loop, and never longer than a minute.
        let tiny = GrainAxis(knots: [GrainKnot(timeNs: 0, x: 0), GrainKnot(timeNs: Self.second, x: 500)])
        #expect(GrainBenchClock.refreshDelaySeconds(axis: tiny) == GrainBenchClock.minimumSeconds)
        let day = GrainAxis(knots: [GrainKnot(timeNs: 0, x: 0), GrainKnot(timeNs: 86_400 * Self.second, x: 50)])
        #expect(GrainBenchClock.refreshDelaySeconds(axis: day) == GrainBenchClock.maximumSeconds)
        #expect(GrainBenchClock.refreshDelaySeconds(axis: GrainAxis(knots: [])) == nil)
    }

    @Test func aRefusedHostIsACarmineMarkInTheHostStratum() throws {
        let palette = Palette(scheme: .dark)
        let columns = GrainBenchColumns.project(sources: [GrainBenchSource(series: Self.series())], axis: Self.axis, columnPitch: 2)
        let image = try #require(GrainBenchRaster.image(
            stratum: 3, columns: columns, style: .spine, palette: palette, width: 412, scale: 2))
        let carmine = palette.swatch(.carmine)
        #expect(Self.pixels(in: image, near: carmine) > 0)
        let model = try #require(GrainBenchRaster.image(
            stratum: 0, columns: columns, style: .spine, palette: palette, width: 412, scale: 2))
        #expect(Self.pixels(in: model, near: carmine) == 0)
        #expect(Self.pixels(in: model, near: palette.swatch(.ink)) > 0)
    }

    @Test func theAxisPlacesMomentsBetweenItsKnots() {
        let axis = GrainAxis(knots: [
            GrainKnot(timeNs: 0, x: 10), GrainKnot(timeNs: 10, x: 110), GrainKnot(timeNs: 20, x: 130),
        ])
        #expect(axis.x(for: 5) == 60)
        #expect(axis.x(for: 15) == 120)
        #expect(axis.x(for: -5) == 10)
        #expect(axis.x(for: 99) == 130)
        #expect(axis.time(at: 60) == 5)
        #expect(axis.time(at: 120) == 15)
        // A knot that turns time back is dropped.
        #expect(GrainAxis(knots: [GrainKnot(timeNs: 10, x: 0), GrainKnot(timeNs: 5, x: 20)]).knots.count == 1)
        // The live end replaces a knot already at its place and comes after the last otherwise.
        #expect(axis.withLiveEnd(nowNs: 40, x: 130).knots.last == GrainKnot(timeNs: 40, x: 130))
        #expect(axis.withLiveEnd(nowNs: 40, x: 200).knots.count == 4)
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
        for row in rows {
            let point = CGPoint(x: range.x(for: row.createdAtNs, width: 900), y: TimelineLayout.lineOffset + 4)
            #expect(OverviewTimelineCanvasNSView.hitTest(point: point, model: model, width: 900)?.checkpoint?.id == row.id)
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
        #expect(alerts.map(\.text) == ["2 links", "3 refused", "gap", "verify"])
        #expect(alerts.map(\.tone) == [.amber, .carmine, .amber, .carmine])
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
        #expect(TimelineLayout.lineOffset == rail)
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

    @Test func aReportTitleIsSetSlantedByItsFont() throws {
        #expect(HistoryRowText.titleUsesItalic(.of(.report)))
        #expect(!HistoryRowText.titleUsesItalic(.of(.fact)))
        // The slant is the font's, which `.italic()` cannot give a family with no italic face.
        let upright = RavineFonts.nsFont(size: 13, weight: .regular, italic: false)
        let slanted = RavineFonts.nsFont(size: 13, weight: .regular, italic: true)
        #expect(upright != slanted)

        // No `.italic(` call is left in Overview's code.
        let folder = TerminologyTests.repository.appendingPathComponent("app/Sources/RavineAppUI/Overview")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let code = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            #expect(!code.contains { $0.contains(".italic(") }, "\(file.lastPathComponent) calls .italic(")
        }
        let history = try String(
            contentsOf: folder.appendingPathComponent("OverviewHistoryView.swift"), encoding: .utf8)
        #expect(history.contains("HistoryRowText.titleFont(spec)"))
        #expect(history.contains("italic: titleUsesItalic(spec)"))
    }

    // MARK: Spine

    static func spineLine(_ ids: [UInt64], width: CGFloat = 600) -> SpineLine {
        var parent: UInt64?
        let checkpoints = ids.map { id in
            defer { parent = id }
            return WorkspaceReviewTests.checkpoint(id, parent: parent)
        }
        return SpineLine(layout: SpineLayout(width: width, count: checkpoints.count, origin: nil), checkpoints: checkpoints, base: nil)
    }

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

    @Test func theSpineTakesItsReceiptByItsCalipers() throws {
        let line = Self.spineLine([1, 2, 3, 4, 5])
        let region = SpineRegion(start: 0, end: 3)
        let a = line.x(0), b = line.x(3)
        #expect(line.grip(at: a, in: region) == .start)
        #expect(line.grip(at: a + 6.5, in: region) == .start)
        #expect(line.grip(at: a - 6.5, in: region) == .start)
        #expect(line.grip(at: b - 6.5, in: region) == .end)
        #expect(line.grip(at: b + 6.5, in: region) == .end)
        #expect(line.grip(at: (a + b) / 2, in: region) == .body)
        #expect(line.grip(at: b + 7, in: region) == nil)

        // A drag on a caliper trims, between them slides, outside sweeps.
        let open = region
        let scope = ComputerScope.receipt(ReceiptSpan(from: 1, to: 4))
        let trimEnd = try #require(SpineDrag.begin(at: b + 6, on: line, open: open, scope: scope))
        #expect(trimEnd.grip == .end)
        let trimStart = try #require(SpineDrag.begin(at: a - 6, on: line, open: open, scope: scope))
        #expect(trimStart.grip == .start)
        let slide = try #require(SpineDrag.begin(at: (a + b) / 2, on: line, open: open, scope: scope))
        #expect(slide.grip == .body)
        let sweep = try #require(SpineDrag.begin(at: line.x(4), on: line, open: open, scope: scope))
        if case .sweep = sweep.kind {} else { Issue.record("a drag outside the calipers did not sweep") }

        // Dragged past the other caliper, the two swap.
        var drag = trimEnd
        drag.move(to: 0, on: line, scope: scope)
        #expect(drag.region == SpineRegion(start: 0, end: 1))
        // Escape lets go: nothing opens.
        drag.cancel()
        #expect(drag.opening(on: line, offBy: 0, scope: scope) == nil)
    }

    @Test func aReceiptApertureIsFrozenWithClayBrackets() throws {
        let computer = Wire.decode(ComputerRow.self, [
            "id": 1, "name": "main", "state": "running", "network_mode": "limited", "last_checkpoint": 4, "hosts": [], "read_hosts": [], "ask_unlisted": false, "ask_revision": 0, "services": [Any](),
        ])
        var log = RecordLog()
        log.merge([Self.line(1, at: 1, kind: "model_call"), Self.line(2, at: 2, kind: "tool_call")])
        let slots = ReceiptApertureSlots.compute(
            segments: [(segment: ReceiptCut.Segment(computer: 1, afterSeq: nil, throughSeq: 2), log: log)],
            computerId: 1, toCheckpoint: 4)
        let receipt = ApertureModel(computer: computer, receipt: slots, spanText: "#2 → #4")
        #expect(receipt.isReceipt)
        #expect(receipt.receiptSpanText == "#2 → #4")
        #expect(receipt.modelCount == 1 && receipt.toolCount == 1)
        let live = ApertureModel(computer: computer, profile: .empty, waitingLinkCount: 0)
        #expect(!live.isReceipt)

        // The receipt's aperture carries Clay at its corners; the live one has none.
        let palette = Palette(scheme: .dark)
        let clay = palette.swatch(.clay)
        let size = DesignGeometry.Aperture.spineCapSize
        #expect(Self.pixels(in: try Self.render(receipt, size: size, palette: palette), near: clay) > 0)
        #expect(Self.pixels(in: try Self.render(live, size: size, palette: palette), near: clay) == 0)
    }

    @Test func theLeftCapShowsTheMostPressingAlert() {
        #expect(SpineAlert(verifyFailed: true, refused: 2, gap: true) == SpineAlert(verifyFailed: true, refused: 0, gap: false))
        #expect(SpineAlert(verifyFailed: true, refused: 0, gap: false)?.text == "verify")
        #expect(SpineAlert(verifyFailed: false, refused: 2, gap: true)?.text == "2 refused")
        #expect(SpineAlert(verifyFailed: false, refused: 2, gap: true)?.tone == .carmine)
        #expect(SpineAlert(verifyFailed: false, refused: 0, gap: true)?.tone == .amber)
        #expect(SpineAlert(verifyFailed: false, refused: 0, gap: false) == nil)
    }

    @Test func aLineTakesTheStratumTheBenchDrawsItIn() {
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "model_call")) == 0)
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "tool_call")) == 1)
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "file_change")) == 2)
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "host_reached")) == 3)
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "report", epistemic: "report")) == 4)
        #expect(SpineBench.stratum(of: Self.line(1, at: 1, kind: "gap")) == nil)
    }

    @Test func firstCheckpointNonForkReceiptHasNonZeroCaliperWidth() throws {
        let line = Self.spineLine([1], width: 600)
        let region = try #require(line.region(of: .receipt(ReceiptSpan(endingAt: 1))))
        #expect(region == SpineRegion(start: -1, end: 0))
        let a = line.x(region.start)
        let b = line.x(region.end)
        #expect(a == SpineLayout.padding)
        #expect(b > a, "expected non-zero caliper width for first checkpoint on non-fork timeline, got \(a)..<\(b)")
        #expect(b - a == SpineLayout.leadingRoom)
        #expect(line.grip(at: a, in: region) == .start)
        #expect(line.grip(at: (a + b) / 2, in: region) == .body)
        #expect(line.grip(at: b, in: region) == .end)
    }

    @Test func spineLiveEndAxisResolvesTimestampsInLiveZoneAndWithZeroCheckpoints() throws {
        let t0 = 10 * Self.second
        let tNow = 40 * Self.second
        // One checkpoint at x = 30, live zone extending to x = 330.
        let oneCkpt = SpineBench.AxisMeta(
            axis: GrainAxis(knots: [GrainKnot(timeNs: 0, x: 8), GrainKnot(timeNs: t0, x: 30)]),
            isLive: true, liveEndX: 330)
        let resolvedOne = oneCkpt.resolvedAxis(nowNs: tNow)
        let midTime = try #require(resolvedOne.time(at: 180))
        #expect(midTime == 25 * Self.second)
        #expect(resolvedOne.x(for: 25 * Self.second) == 180)

        // Zero checkpoints: only the record's start knot at x = 8, plus live end at x = 308.
        let zeroCkpt = SpineBench.AxisMeta(
            axis: GrainAxis(knots: [GrainKnot(timeNs: t0, x: 8)]),
            isLive: true, liveEndX: 308)
        let resolvedZero = zeroCkpt.resolvedAxis(nowNs: tNow)
        #expect(resolvedZero.time(at: 158) == 25 * Self.second)
        #expect(resolvedZero.x(for: 25 * Self.second) == 158)

        // Non-live axis is never extended.
        let stopped = SpineBench.AxisMeta(axis: oneCkpt.axis, isLive: false, liveEndX: 330)
        #expect(stopped.resolvedAxis(nowNs: tNow) == oneCkpt.axis)
    }

    @Test func spineRailStaysClearOfModelStratumAndVerifyFailXLocatesSeq() {
        #expect(SpineBench.railHeight == DesignGeometry.GrainBench.railBottom)
        #expect(SpineBench.railHeight < DesignGeometry.GrainBench.strataTop)
        var log = RecordLog()
        log.merge([
            Self.line(1, at: 10, kind: "model_call"),
            Self.line(3, at: 30, kind: "tool_call"),
            Self.line(5, at: 50, kind: "file_change"),
        ])
        #expect(SpineBench.timeNs(forSeq: 1, in: log) == 10 * Self.second)
        #expect(SpineBench.timeNs(forSeq: 3, in: log) == 30 * Self.second)
        // Missing seq anchors to the preceding readable line.
        #expect(SpineBench.timeNs(forSeq: 4, in: log) == 30 * Self.second)
        #expect(SpineBench.timeNs(forSeq: 1, in: RecordLog()) == nil)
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
            title: "Checkpoint #7", kind: .fact, source: .record(lineSeq: 1), revert: nil)
        let restore = HistoryEntry(
            id: "h1:2", eventSeq: 2, time: nil, computer: 1, category: .restore,
            title: "Restored web to checkpoint #3", kind: .fact, source: .record(lineSeq: 2), revert: nil)
        let lifecycle = HistoryEntry(
            id: "h1:3", eventSeq: 3, time: nil, computer: 1, category: .lifecycle,
            title: "Started web", kind: .fact, source: .record(lineSeq: 3), revert: nil)
        #expect(HistoryRowOpen.checkpointId(of: ckpt) == 7)
        #expect(HistoryRowOpen.checkpointId(of: restore) == 3)
        #expect(HistoryRowOpen.checkpointId(of: lifecycle) == nil)
        #expect(HistoryRowOpen.matchesHistory(ckpt, current: "h1"))
        #expect(!HistoryRowOpen.matchesHistory(ckpt, current: "h2"))
    }

    @Test func timelineAxisPreservesFractionalViewportWidthAndOffsetsCheckpointLabels() {
        let range = OverviewTimeRange(t0Ns: 0, t1Ns: 100 * Self.second)
        #expect(range.x(for: 100 * Self.second, width: 883.5) == 883.5 - OverviewTimeRange.rightMargin)
        // The number of a checkpoint starts past its 2pt stem, never on it.
        let label = OverviewTimelineCanvasNSView.numberOffset(of: WorkspaceReviewTests.checkpoint(1, parent: nil))
        #expect(label > 1)
    }

    @Test func spineScaleClampsEdgeTimestampsInsideTheBench() {
        #expect(SpineScale.clampedLabelX(30, width: 400) == SpineScale.edgePad)
        #expect(SpineScale.clampedLabelX(0, width: 400) == SpineScale.edgePad)
        #expect(SpineScale.clampedLabelX(200, width: 400) == 200)
        #expect(SpineScale.clampedLabelX(390, width: 400) == 400 - SpineScale.edgePad)
        #expect(SpineScale.clampedLabelX(10, width: 60) == 30)
    }

    @Test func overviewTimeRangeMapsLinearTimeAndPicksAdaptiveTicks() {
        let hour = OverviewTimeRange.hourNs
        let range = OverviewTimeRange(t0Ns: 9 * hour, t1Ns: 14 * hour + 32 * OverviewTimeRange.minuteNs)
        let width: CGFloat = 1000
        #expect(range.x(for: range.t0Ns, width: width) == OverviewTimeRange.leftMargin)
        #expect(range.x(for: range.t1Ns, width: width) == width - OverviewTimeRange.rightMargin)
        // 5.5 hours across ~942pt -> ~2.84 pt/min -> 30-min ticks (>= 70pt apart).
        #expect(range.tickStepMinutes(width: width) == 30)
        // Short 10-min span across ~942pt -> ~94 pt/min -> 1-min ticks.
        let short = OverviewTimeRange(t0Ns: 0, t1Ns: 10 * OverviewTimeRange.minuteNs)
        #expect(short.tickStepMinutes(width: width) == 1)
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

        let image = try #require(OverviewTimelineCanvasNSView.renderStaticImage(
            model: model, store: nil, width: 600, height: 144, scale: 2, palette: Palette(scheme: .dark)
        ))
        #expect(image.width == 1200 && image.height == 288)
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
        var nonFactSeries = GrainSeries()
        nonFactSeries.append(lines: [
            Self.line(1, at: 10, kind: "report", epistemic: "report"),
            Self.line(2, at: 20, kind: "gap"),
            Self.line(3, at: 30, kind: "control"),
        ][...], unreadableTimes: [40 * Self.second])
        let nonFactProj = nonFactSeries.project(columnCount: 20, t0: 0, t1: 60 * Self.second)
        let nonFactBins = OverviewRidgeProfile.bins(from: nonFactProj)
        #expect(nonFactBins.allSatisfy { $0 == 0 })
        #expect(OverviewRidgeProfile.build(left: 10, right: 200, bins: nonFactBins, maxHeight: maxH) == nil)
        #expect(nonFactProj.densities[4].contains { $0 > 0 })
        #expect(nonFactProj.unreadable.contains(true))
        #expect(nonFactProj.control.contains(true))

        // Rendered image of a non-fact-only lane keeps the upper ridge zone completely empty.
        let store = RavineStore(clientFactory: { () throws(RavineError) -> any RavineClientProtocol in
            throw RavineError.failed(.engineUnreachable, message: "unused")
        })
        let feed = store.feed(9)
        let entries: [RecordEntry] = [
            .line(Self.line(1, at: 10, kind: "report", epistemic: "report")),
            .line(Self.line(2, at: 30, kind: "control")),
            .unreadable(UnreadableRecordLine(seq: 3, after: 2, ordinal: 0, raw: "{bad", reason: "bad", bytes: Data([0xFF]))),
        ]
        let log = RecordLog(entries: entries)
        var update = RecordFeedRead(before: nil, base: nil, observedAt: 60 * Self.second)
        update.append(entries)
        update.finish(log: log, changed: true)
        feed.settle(log: log, changed: true, update: update, nowNs: 60 * Self.second)

        let lane = OverviewWorkbenchModel.Lane(
            id: "c-9", computerId: 9, name: "report-only", state: .running, isGhost: false, ghostSubtitle: nil,
            startNs: 0, endNs: 60 * Self.second, parentComputerId: nil, parentCheckpointId: nil,
            waitingLinkCount: 0, checkpoints: [], restoreArcs: [], grainVersion: 1
        )
        let model = OverviewWorkbenchModel(lanes: [lane], range: OverviewTimeRange(t0Ns: 0, t1Ns: 60 * Self.second))
        let image = try #require(OverviewTimelineCanvasNSView.renderStaticImage(
            model: model, store: store, width: 400, height: 48, scale: 2, palette: Palette(scheme: .dark)
        ))
        // Upper ridge area (y = 5..28pt -> 10..56px at 2x) must remain empty of fact-ridge ink.
        let upperRidge = try #require(image.cropping(to: CGRect(x: 20, y: 10, width: 700, height: 46)))
        #expect(Self.nonTransparentPixels(in: upperRidge) == 0)
        // Below/on baseline (y = 34..42pt -> 68..84px at 2x) holds the dotted report / control / unreadable marks.
        let belowBaseline = try #require(image.cropping(to: CGRect(x: 20, y: 70, width: 700, height: 16)))
        #expect(Self.nonTransparentPixels(in: belowBaseline) > 0)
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

    @Test func overviewStaticRasterDrawsRidgesForksGapsRefusedAndPreservesHoverPerformance() throws {
        let store = RavineStore(clientFactory: { () throws(RavineError) -> any RavineClientProtocol in
            throw RavineError.failed(.engineUnreachable, message: "unused")
        })
        let feed1 = store.feed(1)
        let feed2 = store.feed(2)

        func seed(_ feed: ComputerFeed, lines: [RecordLine], nowNs: Int64) {
            let entries = lines.map(RecordEntry.line)
            let log = RecordLog(entries: entries)
            var update = RecordFeedRead(before: nil, base: nil, observedAt: nowNs)
            update.append(entries)
            update.finish(log: log, changed: true)
            feed.settle(log: log, changed: true, update: update, nowNs: nowNs)
        }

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
        seed(feed1, lines: lines1, nowNs: 300 * Self.second)

        // Populate forked computer 2 with its own activity burst.
        var lines2: [RecordLine] = []
        for sec in stride(from: Int64(130), through: Int64(240), by: 5) {
            lines2.append(Self.line(seq, at: sec, kind: "tool_call")); seq += 1
            lines2.append(Self.line(seq, at: sec + 1, kind: "file_change")); seq += 1
        }
        seed(feed2, lines: lines2, nowNs: 300 * Self.second)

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

        for scheme in [ColorScheme.dark, .light] {
            let palette = Palette(scheme: scheme)
            let image = try #require(OverviewTimelineCanvasNSView.renderStaticImage(
                model: model, store: store, width: 600, height: 96, scale: 2, palette: palette
            ))
            // Ridge area above lane 0's baseline (y in 5..31pt -> 10..62px at 2x) holds visible activity pixels.
            let ridgeCrop = try #require(image.cropping(to: CGRect(x: 40, y: 12, width: 1000, height: 48)))
            #expect(Self.nonTransparentPixels(in: ridgeCrop) > 200, "\(scheme) ridge area was empty")

            // Fork corridor between lane 0 baseline and lane 1 baseline holds the branching line.
            let fxPx = Int(model.range.x(for: 100 * Self.second, width: 600) * 2)
            let forkCrop = try #require(image.cropping(to: CGRect(x: max(0, fxPx - 4), y: 74, width: 60, height: 80)))
            #expect(Self.nonTransparentPixels(in: forkCrop) > 40, "\(scheme) fork curve missing")

            // Gap amber and refused host carmine marks are both rendered.
            #expect(Self.pixels(in: image, near: palette.swatch(.amber)) > 0, "\(scheme) gap mark missing")
            #expect(Self.pixels(in: image, near: palette.swatch(.carmine)) > 0, "\(scheme) refused host mark missing")
        }

        // Checkpoint hit-testing targets the baseline/checkpoint strip below y = 27, while ridge hits open the lane.
        let cp1X = model.range.x(for: cp1.createdAtNs, width: 600)
        let cpHit = try #require(OverviewTimelineCanvasNSView.hitTest(point: CGPoint(x: cp1X, y: 38), model: model, width: 600))
        #expect(cpHit.laneIndex == 0 && cpHit.checkpoint?.id == 1)
        let ridgeHit = try #require(OverviewTimelineCanvasNSView.hitTest(point: CGPoint(x: cp1X, y: 14), model: model, width: 600))
        #expect(ridgeHit.laneIndex == 0 && ridgeHit.checkpoint == nil)
        #expect(OverviewTimelineCanvasNSView.hitTest(point: CGPoint(x: cp1X, y: 120), model: model, width: 600) == nil)

        // Hover & crosshair updates never trigger a static re-raster.
        let view = OverviewTimelineCanvasNSView(frame: CGRect(x: 0, y: 0, width: 600, height: 96))
        view.apply(
            store: store, model: model, externalHoverLane: nil, shiftAnchor: nil,
            crosshairNs: nil, crosshairComputer: nil, palette: Palette(scheme: .dark)
        )
        let rastersAfterInit = view.staticRasterCount
        #expect(rastersAfterInit == 1)
        view.setExternalHoverLane(0)
        view.apply(
            store: store, model: model, externalHoverLane: 1,
            shiftAnchor: TimelineNodeKey(lane: 1, checkpoint: 1),
            crosshairNs: 150 * Self.second, crosshairComputer: 1,
            palette: Palette(scheme: .dark)
        )
        #expect(view.staticRasterCount == rastersAfterInit)
    }

    /// Every lane in view holds a strip wherever the timeline is scrolled to, by a point or by lanes,
    /// and after lanes came and went under a clip that did not move.
    @Test func everyLaneInViewHoldsAStripWhileScrolling() throws {
        let store = Harness().store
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
        let canvas = OverviewTimelineCanvasNSView()
        func show(_ count: Int) {
            canvas.frame = CGRect(x: 0, y: 0, width: 600, height: CGFloat(count) * laneH)
            canvas.apply(
                store: store, model: model(count), externalHoverLane: nil, shiftAnchor: nil,
                crosshairNs: nil, crosshairComputer: nil, palette: Palette(scheme: .dark))
        }
        scroll.documentView = canvas
        show(40)
        func expectStripsInView() throws {
            let visible = canvas.convert(scroll.contentView.bounds, from: scroll.contentView)
            let top = canvas.bounds.height - visible.maxY
            let first = max(0, Int((top / laneH).rounded(.down)))
            let last = min(Int(canvas.bounds.height / laneH), Int(((top + visible.height) / laneH).rounded(.up)))
            let strips = try #require(canvas.rasteredLanes)
            #expect(strips.lowerBound <= first && strips.upperBound >= last)
            #expect(canvas.laneStripCount == strips.count)
        }
        for y in [0, 1, laneH - 1, laneH, 7.5 * laneH, 7.5 * laneH + 1, 30 * laneH, 36 * laneH, 2 * laneH] {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
            try expectStripsInView()
        }
        show(6)
        try expectStripsInView()
        show(40)
        try expectStripsInView()
    }

    @Test func historyDisplayKindsAndQueryFilterMatchWorkbenchCategories() {
        let entries = [
            HistoryEntry(id: "h:1", eventSeq: 1, time: nil, computer: 1, category: .checkpoint, title: "Checkpoint #18 of dev-box", kind: .fact, source: .record(lineSeq: 1), revert: nil),
            HistoryEntry(id: "h:2", eventSeq: 2, time: nil, computer: 2, category: .boundary, title: "Allowed github.com on fix-auth", kind: .fact, source: .record(lineSeq: 2), revert: nil),
            HistoryEntry(id: "h:3", eventSeq: 3, time: nil, computer: 2, category: .boundary, title: "Gave secret github to fix-auth as GITHUB_TOKEN", kind: .fact, source: .record(lineSeq: 3), revert: nil),
            HistoryEntry(id: "h:4", eventSeq: 4, time: nil, computer: 2, category: .boundary, title: "Approved a browser sign-in link", kind: .fact, source: .record(lineSeq: 4), revert: nil),
            HistoryEntry(id: "h:5", eventSeq: 5, time: nil, computer: 3, category: .lifecycle, title: "Stopped scratch", kind: .fact, source: .record(lineSeq: 5), revert: nil),
        ]
        #expect(entries.map(HistoryDisplayKind.of) == [.checkpoint, .network, .secret, .link, .lifecycle])

        let names: [UInt64: String] = [1: "dev-box", 2: "fix-auth", 3: "scratch"]
        let filtered = HistoryQueryFilter.filter(
            entries: entries,
            displayKinds: [.network, .secret],
            categories: [],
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
    static func pixels(in image: CGImage, near swatch: Swatch) -> Int {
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
            guard alpha > 200 else { continue }
            let rgb = (0..<3).map { Int(data[i + $0]) * 255 / alpha }
            if zip(rgb, target).allSatisfy({ abs($0 - $1) <= 24 }) { count += 1 }
        }
        return count
    }

    static func nonTransparentPixels(in image: CGImage) -> Int {
        let width = image.width, height = image.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return 0 }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var count = 0
        for i in stride(from: 3, to: data.count, by: 4) where data[i] > 20 { count += 1 }
        return count
    }
}
