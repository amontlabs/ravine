import AppKit
import CoreText
import QuartzCore
import RavineAppCore
import RavineClient
import SwiftUI

// MARK: - Overview timeline

/// Isolated observable hover & tooltip state so 120fps mouse motion across Overview never
/// re-runs `OverviewTimelineView.body` or rebuilds `OverviewWorkbenchModel`.
@MainActor @Observable
private final class OverviewInteractionBox {
    var hoveredLaneIndex: Int?
    var tooltip: OverviewTooltipState?
    @ObservationIgnored weak var canvasView: OverviewTimelineCanvasNSView?

    func setLeftRowHover(index: Int, inside: Bool) {
        if inside {
            hoveredLaneIndex = index
            canvasView?.setExternalHoverLane(index)
        } else if hoveredLaneIndex == index {
            hoveredLaneIndex = nil
            canvasView?.setExternalHoverLane(nil)
        }
    }
}

/// The restores each computer's record holds, read from its lines once per `logVersion`, so
/// `OverviewWorkbenchModel.build` decodes no line on unrelated updates.
@MainActor
final class OverviewRestoreArcCache {
    private struct Restore {
        let timeNs: Int64
        let checkpoint: UInt64
    }

    private var cache: [UInt64: (feed: ComputerFeed, logVersion: UInt64, restores: [Restore])] = [:]

    /// The restores of `computerId`, each to its checkpoint; one to a checkpoint not known is left out.
    func arcs(
        for computerId: UInt64,
        feed: ComputerFeed,
        allCheckpointsById: [UInt64: CheckpointRow]
    ) -> [OverviewWorkbenchModel.RestoreArc] {
        restores(of: computerId, feed: feed).compactMap { restore in
            allCheckpointsById[restore.checkpoint].map {
                .init(restoreNs: restore.timeNs, targetCheckpointId: $0.id, targetNs: $0.createdAtNs)
            }
        }
    }

    /// Forgets every computer but `computers`.
    func keep(only computers: Set<UInt64>) {
        if cache.keys.contains(where: { !computers.contains($0) }) {
            cache = cache.filter { computers.contains($0.key) }
        }
    }

    private func restores(of computerId: UInt64, feed: ComputerFeed) -> [Restore] {
        if let hit = cache[computerId], hit.feed === feed, hit.logVersion == feed.logVersion { return hit.restores }
        let restores = feed.log.lines.compactMap { line -> Restore? in
            guard case .engineEvent = line.source,
                  line.kind == .event(.computerCheckpoint),
                  case .computerCheckpoint(let event) = try? line.engineEvent(),
                  !event.taken
            else { return nil }
            return Restore(timeNs: line.timeNs, checkpoint: event.checkpoint)
        }
        cache[computerId] = (feed, feed.logVersion, restores)
        return restores
    }
}

/// Every computer on one shared linear time axis (`design/workbench/index.html` 1:1):
/// 28pt axis bar (`COMPUTERS N` + Retina CoreGraphics `OverviewAxisCanvasNSView`) over a
/// scrollable split of 48pt left rows (32pt interactive aperture + bold name + inline alert chips)
/// and a dual-layer `CALayer` CoreGraphics `OverviewTimelineCanvasNSView` (cached static Retina
/// image + 120fps dynamic hover/NOW/Shift-anchor/Clay-crosshair overlay).
struct OverviewTimelineView: View {
    let store: RavineStore
    let onOpenNewComputer: () -> Void
    /// The moment of the History entry selected below the timeline, and its computer: a Clay
    /// crosshair drops across every lane and pins its timestamp pill in the axis bar.
    var crosshairNs: Int64? = nil
    var crosshairComputer: UInt64? = nil
    /// Clicking empty timeline clears History selection & crosshair.
    var onClearCrosshair: @MainActor () -> Void = {}
    /// Optional status notice shown at bottom-right of the timeline (e.g. Shift-click span status).
    var statusMessage: Binding<String?> = .constant(nil)

    @State private var interaction = OverviewInteractionBox()
    @State private var restoreArcCache = OverviewRestoreArcCache()
    @State private var shiftAnchor = HistoryPick<TimelineNodeKey>()
    @State private var localMessage: String?
    @State private var lanesScrollHasMore = false
    @State private var nowNs = GrainBenchClock.nowNs()

    @Environment(\.palette) private var palette
    @Environment(\.shellState) private var shell
    @Environment(\.shellWindowWidth) private var windowWidth

    private var history: String? { store.projection?.history }
    private var narrow: Bool { windowWidth < Metrics.narrowBreakpoint }
    private var railWidth: CGFloat { narrow ? TimelineLayout.narrowRail : TimelineLayout.wideRail }

    private var activeShiftAnchor: TimelineNodeKey? {
        shiftAnchor.value(in: history)
    }

    private var shownMessage: String? {
        statusMessage.wrappedValue ?? localMessage
    }

    var body: some View {
        let model = OverviewWorkbenchModel.build(
            store: store, nowNs: nowNs, restoreArcCache: restoreArcCache)
        let recorderBehind = store.connectionState.isLive && store.fleetSummary.recorderState == .behind
        let lanesHeight = CGFloat(max(model.lanes.count, 1)) * TimelineLayout.laneHeight

        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                // 28pt Axis Bar
                HStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text("Computers")
                            .font(RavineFonts.font(size: 10.5, weight: .medium))
                            .textCase(.uppercase)
                            .tracking(0.9)
                            .foregroundStyle(palette.ink3)
                        Text(verbatim: "\(store.fleetSummary.computers.count)")
                            .font(RavineFonts.monoFont(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(palette.ink3)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 12)
                    .frame(width: railWidth, height: TimelineLayout.axisBarHeight)
                    .background(palette.e1)

                    Hairline(vertical: true)

                    OverviewAxisCanvasRepresentable(
                        range: model.range,
                        crosshairNs: crosshairNs,
                        recorderBehind: recorderBehind
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: TimelineLayout.axisBarHeight)
                    .background(palette.e1)
                }
                .frame(height: TimelineLayout.axisBarHeight)

                Hairline()

                // Scrollable Lanes Area with .more-b bottom fade cue
                ScrollViewReader { scroller in
                    ScrollView(.vertical) {
                        ZStack(alignment: .topLeading) {
                            HStack(alignment: .top, spacing: 0) {
                                // Left column: 48pt rows
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(Array(model.lanes.enumerated()), id: \.element.id) { index, lane in
                                        OverviewLaneRowView(
                                            store: store,
                                            lane: lane,
                                            laneIndex: index,
                                            interaction: interaction,
                                            onOpenComputer: { id in store.openComputer(id) },
                                            onJumpToLine: { id, seq in
                                                shell?.requestRecordNavigation(computer: id, action: .jump(seq))
                                                store.openComputer(id)
                                                store.selectLens(.record, computer: id)
                                            },
                                            onFilterKind: { id, kind in
                                                shell?.requestRecordNavigation(computer: id, action: .filter(kind))
                                                store.openComputer(id)
                                                store.selectLens(.record, computer: id)
                                            }
                                        )
                                        .id(lane.id)
                                    }
                                }
                                .frame(width: railWidth)

                                Hairline(vertical: true)
                                    .frame(height: lanesHeight)

                                // Right column: Dual-layer CALayer CoreGraphics timeline
                                OverviewTimelineCanvasRepresentable(
                                    store: store,
                                    model: model,
                                    interaction: interaction,
                                    shiftAnchor: activeShiftAnchor,
                                    crosshairNs: crosshairNs,
                                    crosshairComputer: crosshairComputer,
                                    onClickCheckpoint: { cid, checkpoint, isShift in
                                        handleCheckpointClick(computerId: cid, checkpoint: checkpoint, isShift: isShift, model: model)
                                    },
                                    onClickLane: { cid in
                                        store.openComputer(cid)
                                    },
                                    onClickEmpty: {
                                        shiftAnchor.set(nil, in: history)
                                        localMessage = nil
                                        statusMessage.wrappedValue = nil
                                        onClearCrosshair()
                                    }
                                )
                                .frame(maxWidth: .infinity)
                                .frame(height: lanesHeight)
                            }

                            OverviewTooltipOverlay(interaction: interaction, railWidth: railWidth)
                        }
                    }
                    .scrollBottomFade(lanesScrollHasMore)
                    .onScrollGeometryChange(for: Bool.self) { geo in
                        geo.contentSize.height - geo.contentOffset.y - geo.containerSize.height > 2
                    } action: { _, hasMore in
                        if lanesScrollHasMore != hasMore { lanesScrollHasMore = hasMore }
                    }
                    .onChange(of: crosshairComputer) { _, cid in
                        guard let cid else { return }
                        withAnimation(Motion.hover) {
                            scroller.scrollTo("c-\(cid)", anchor: .center)
                        }
                    }
                }
                .background(palette.e1)
            }

            if let msg = shownMessage {
                Text(msg)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .machinedPopover(radius: Metrics.Radius.control)
                    .padding(.trailing, 14)
                    .padding(.bottom, 10)
                    .transition(.opacity)
            }
        }
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .onAppear { loadAllCheckpointsIfNeeded() }
        .onChange(of: store.fleetSummary.computers.map(\.id)) { _, _ in
            loadAllCheckpointsIfNeeded()
        }
        // Keep the live NOW edge fresh once every 15s while visible (never a frame loop).
        .task(id: nowNs) {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            while !Task.isCancelled {
                let visible = (RavineMainWindow.current ?? NSApp.mainWindow)?.occlusionState.contains(.visible) ?? false
                if visible {
                    nowNs = GrainBenchClock.nowNs()
                    return
                }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            let window = RavineMainWindow.current ?? NSApp.mainWindow
            guard let window, (note.object as? NSWindow) === window,
                  window.occlusionState.contains(.visible)
            else { return }
            nowNs = GrainBenchClock.nowNs()
        }
    }

    private func loadAllCheckpointsIfNeeded() {
        guard store.connectionState.isLive else { return }
        let store = store
        for computer in store.fleetSummary.computers where store.checkpointsByComputer[computer.id] == nil {
            Task { await store.loadCheckpoints(computer: computer.id) }
        }
    }

    private func handleCheckpointClick(
        computerId: UInt64, checkpoint: CheckpointRow, isShift: Bool, model: OverviewWorkbenchModel
    ) {
        let clicked = TimelineNodeKey(lane: computerId, checkpoint: checkpoint.id)
        if isShift {
            guard let first = activeShiftAnchor else {
                shiftAnchor.set(clicked, in: history)
                localMessage = "#\(checkpoint.id) picked"
                return
            }
            shiftAnchor.set(nil, in: history)
            if let span = model.causalSpan(between: first, and: clicked) {
                localMessage = nil
                statusMessage.wrappedValue = nil
                _ = store.openReceipt(computer: span.computer, span: span.span)
            } else {
                let low = min(first.checkpoint, clicked.checkpoint)
                let high = max(first.checkpoint, clicked.checkpoint)
                localMessage = "#\(low) is not on the way to #\(high)"
            }
            return
        }
        shiftAnchor.set(nil, in: history)
        localMessage = nil
        _ = store.openReceipt(computer: computerId, span: ReceiptSpan(endingAt: checkpoint.id))
    }
}

// MARK: - Left lane row

private struct OverviewTooltipOverlay: View {
    let interaction: OverviewInteractionBox
    let railWidth: CGFloat

    @State private var width: CGFloat = 0

    var body: some View {
        if let tooltip = interaction.tooltip {
            OverviewTimelineTooltipView(tooltip: tooltip)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                .offset(x: railWidth + 1 + tooltip.x(width: width), y: tooltip.position.y)
                .allowsHitTesting(false)
        }
    }
}

private struct OverviewLaneRowView: View {
    let store: RavineStore
    let lane: OverviewWorkbenchModel.Lane
    let laneIndex: Int
    let interaction: OverviewInteractionBox
    let onOpenComputer: @MainActor (UInt64) -> Void
    let onJumpToLine: @MainActor (UInt64, UInt64) -> Void
    let onFilterKind: @MainActor (UInt64, ApertureParticleKind) -> Void

    @State private var apertureHovered = false
    @Environment(\.palette) private var palette

    private var hovered: Bool { interaction.hoveredLaneIndex == laneIndex }

    private var rowSubtitle: String? {
        if lane.state == .settingUp, lane.parentComputerId == nil, let live = store.baseImageStatus?.compactSubtitle {
            return live
        }
        if let ghostSubtitle = lane.ghostSubtitle {
            return ghostSubtitle
        }
        if lane.state == .settingUp {
            return DesignCopy.StateWord.settingUp
        }
        return nil
    }

    var body: some View {
        let summary = lane.computerId.flatMap { cid in store.fleetSummary.computers.first { $0.id == cid } }
        let alerts = OverviewLaneAlerts(summary: summary, held: lane.heldRequestCount, links: lane.waitingLinkCount).alerts
        let stopped = lane.state == .stopped
        let subtitle = rowSubtitle

        HStack(alignment: .center, spacing: 10) {
            if let cid = lane.computerId, let summary {
                OverviewLaneApertureCell(
                    feed: store.feed(cid),
                    summary: summary,
                    waiting: lane.heldRequestCount + lane.waitingLinkCount,
                    connected: store.connectionState.isConnected,
                    hovered: apertureHovered,
                    onJumpToLine: { seq in onJumpToLine(cid, seq) },
                    onFilterKind: { kind in onFilterKind(cid, kind) }
                )
                .onHover { apertureHovered = $0 }
            } else {
                ZStack {
                    BusySpinner(size: 14, color: palette.ink3)
                }
                .frame(width: 36, height: 36)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: lane.name)
                    .font(.ravine(.body, weight: lane.isGhost || stopped ? .medium : .semibold))
                    .foregroundStyle(lane.isGhost ? palette.ink2 : (stopped ? palette.ink3 : palette.ink))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let subtitle {
                    Text(verbatim: subtitle)
                        .font(RavineFonts.font(size: 11.5))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if !alerts.isEmpty {
                    ComputerAlertChips(alerts: alerts)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .frame(height: TimelineLayout.laneHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovered ? palette.e2 : palette.e1)
        .overlay(alignment: .bottom) { Hairline() }
        .contentShape(Rectangle())
        .onHover { inside in interaction.setLeftRowHover(index: laneIndex, inside: inside) }
        .onTapGesture {
            if let cid = lane.computerId { onOpenComputer(cid) }
        }
        .ravineAnimation(Motion.hover, value: hovered)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityText(alerts: alerts))
        .accessibilityHint(lane.computerId == nil ? "" : "Opens the computer live")
    }

    private func accessibilityText(alerts: [OverviewLaneAlerts.Alert]) -> String {
        var parts = [lane.name, rowSubtitle ?? lane.state.workbenchWord(lane.pauseCause)]
        parts += alerts.map(\.text)
        return parts.joined(separator: ", ")
    }
}

private struct OverviewLaneApertureCell: View {
    let feed: ComputerFeed
    let summary: FleetComputerSummary
    let waiting: Int
    let connected: Bool
    let hovered: Bool
    let onJumpToLine: @MainActor (UInt64) -> Void
    let onFilterKind: @MainActor (ApertureParticleKind) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Metrics.Radius.apertureButton, style: .continuous)
                .fill(hovered ? palette.e4 : .clear)
            ContainmentApertureView(
                model: ApertureModel(summary: summary, profile: feed.aperture, waiting: waiting, connected: connected),
                size: DesignGeometry.Aperture.overviewLaneSize,
                pulseToken: feed.pulseToken,
                pulseStratum: feed.pulseStratum,
                denialToken: feed.denialToken,
                opensPreview: true,
                onJumpToLine: onJumpToLine,
                onFilterKind: onFilterKind
            )
            .frame(width: DesignGeometry.Aperture.overviewLaneSize, height: DesignGeometry.Aperture.overviewLaneSize)
        }
        .frame(width: 36, height: 36)
        .ravineAnimation(Motion.hover, value: hovered)
    }
}

// MARK: - Tooltip

struct OverviewTooltipState: Equatable {
    let checkpointNumber: UInt64?
    let headline: String
    let meta: String
    /// The place in the lanes the tooltip asks for, and how wide the lanes are.
    let position: CGPoint
    let paneWidth: CGFloat

    /// Where a tooltip `width` wide starts: held whole inside the lanes while it fits them.
    func x(width: CGFloat) -> CGFloat {
        max(4, min(position.x, paneWidth - width - 4))
    }
}

private struct OverviewTimelineTooltipView: View {
    let tooltip: OverviewTooltipState

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 4) {
            if let n = tooltip.checkpointNumber {
                Text(verbatim: "#\(n)")
                    .font(.ravine(.small, weight: .semibold))
                    .foregroundStyle(palette.ink)
            }
            if !tooltip.headline.isEmpty {
                Text(verbatim: tooltip.headline)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink)
            }
            Text(verbatim: tooltip.meta)
                .font(RavineFonts.monoFont(size: 11.5))
                .foregroundStyle(palette.ink3)
        }
        .lineLimit(1)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .machinedPopover(radius: Metrics.Radius.control)
        .fixedSize()
    }
}

// MARK: - Workbench model & time range

struct OverviewTimeRange: Equatable, Sendable {
    static let leftMargin: CGFloat = 14
    static let rightMargin: CGFloat = 44
    static let hourNs: Int64 = 3_600_000_000_000
    static let minuteNs: Int64 = 60_000_000_000

    let t0Ns: Int64
    let t1Ns: Int64

    var spanNs: Double {
        max(Double(Self.minuteNs), TimelineAxis.span(t0Ns, t1Ns))
    }

    func x(for ns: Int64, width: CGFloat) -> CGFloat {
        let usable = max(1, width - Self.leftMargin - Self.rightMargin)
        let part = TimelineAxis.span(t0Ns, ns) / spanNs
        return Self.leftMargin + CGFloat(part) * usable
    }

    func timeNs(at x: CGFloat, width: CGFloat) -> Int64 {
        let usable = max(1, width - Self.leftMargin - Self.rightMargin)
        let part = Double((x - Self.leftMargin) / usable)
        let clamped = max(0, min(1, part))
        // The span can be wider than an `Int64` holds, never wider than a `UInt64` does.
        let offset = UInt64(exactly: (clamped * spanNs).rounded(.down)) ?? .max
        return t0Ns &+ Int64(truncatingIfNeeded: offset)
    }

    /// One mark of the axis: its moment and what is written under it.
    struct Tick: Equatable, Sendable {
        let ns: Int64
        let text: String
    }

    /// How far apart the marks of the axis are: in minutes of the clock on the wall, in days, in
    /// months or in years.
    private enum Step {
        case minutes(Int), days(Int), months(Int), years(Int)

        /// Every step, the shortest first: these many minutes, then days, months and years.
        static func all(minutes: [Int]) -> [Step] {
            minutes.map(Step.minutes) + [1, 2, 7, 14].map(Step.days) + [1, 2, 3, 6].map(Step.months)
                + [1, 2, 5, 10, 20, 50, 100, 200, 500].map(Step.years)
        }

        /// The least time between two marks of this step, in minutes.
        var leastMinutes: Double {
            switch self {
            case .minutes(let n): Double(n)
            case .days(let n): Double(n) * 1_440
            case .months(let n): Double(n) * 1_440 * (n == 1 ? 28 : 29.5)
            case .years(let n): Double(n) * 1_440 * 365
            }
        }
    }

    /// The marks of the axis, at least 70pt apart but where the clock is put forward between two, on
    /// whole steps of `calendar`'s own clock and days. A mark at the start of a day is written as its
    /// date (`7 Dec`), one on a month as the month, and the first of a year with its year; every other
    /// as `HH:MM`.
    func ticks(width: CGFloat, calendar: Calendar = WorkbenchFormat.calendar()) -> [Tick] {
        let usable = Double(max(1, width - Self.leftMargin - Self.rightMargin))
        return ticks(
            pointsPerMinute: usable / max(1, spanNs / Double(Self.minuteNs)), least: 70,
            minutes: [1, 5, 10, 15, 30, 60, 120, 240, 360, 720], calendar: calendar)
    }

    /// The same for an axis of its own scale: marks at least `least` points apart, on `minutes` of the
    /// clock while they fit, each a divisor of a day.
    func ticks(
        pointsPerMinute: Double, least: Double, minutes: [Int], calendar: Calendar = WorkbenchFormat.calendar()
    ) -> [Tick] {
        let step = Step.all(minutes: minutes).first { $0.leastMinutes * pointsPerMinute >= least } ?? .years(500)
        let start = Date(timeIntervalSince1970: Double(t0Ns) / 1_000_000_000)
        let end = Date(timeIntervalSince1970: Double(t1Ns) / 1_000_000_000)

        var out: [Tick] = []
        /// Keeps `date` when it is on the axis; false once past its end.
        func add(_ date: Date, _ text: String) -> Bool {
            guard date <= end else { return false }
            let ns = TimelineTime.ns(date)
            if ns >= t0Ns, ns <= t1Ns { out.append(Tick(ns: ns, text: text)) }
            return out.count < 512
        }
        func dayText(_ day: Date) -> String {
            let c = calendar.dateComponents([.day, .month], from: day)
            return "\(c.day ?? 1) \(WorkbenchFormat.month(c.month ?? 1))"
        }

        switch step {
        case .minutes(let n) where n <= 60:
            let stepSeconds = Double(n) * 60
            /// The first moment from `date` that is a whole step of the clock on the wall.
            func onStep(_ date: Date) -> Date {
                let offset = Double(calendar.timeZone.secondsFromGMT(for: date))
                return Date(timeIntervalSince1970: ((date.timeIntervalSince1970 + offset) / stepSeconds).rounded(.up) * stepSeconds - offset)
            }
            var tick = onStep(start)
            while add(tick, calendar.startOfDay(for: tick) == tick ? dayText(tick) : Self.clockText(tick, calendar)) {
                // A clock put forward or back by half an hour leaves the next moment between two steps.
                tick = onStep(tick + stepSeconds)
            }
        case .minutes(let n):
            var day = calendar.startOfDay(for: start)
            days: while add(day, dayText(day)) {
                for minute in stride(from: n, to: 1_440, by: n) {
                    // An hour the clock skips that day has no mark: the calendar gives another day's.
                    guard let tick = calendar.date(
                        bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day, matchingPolicy: .strict),
                        calendar.isDate(tick, inSameDayAs: day)
                    else { continue }
                    guard add(tick, Self.clockText(tick, calendar)) else { break days }
                }
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                day = calendar.startOfDay(for: next)
            }
        case .days(let n):
            // Counted from a Monday, so that weeks start on one.
            guard let monday = calendar.date(from: DateComponents(year: 2001, month: 1, day: 1)) else { break }
            let first = calendar.startOfDay(for: start)
            let past = (calendar.dateComponents([.day], from: monday, to: first).day ?? 0) % n
            var day = calendar.date(byAdding: .day, value: past > 0 ? n - past : -past, to: first)
            while let tick = day, add(calendar.startOfDay(for: tick), dayText(tick)) {
                day = calendar.date(byAdding: .day, value: n, to: tick)
            }
        case .months(let n):
            let c = calendar.dateComponents([.year, .month], from: start)
            var month = calendar.date(from: DateComponents(year: c.year, month: ((c.month ?? 1) - 1) / n * n + 1, day: 1))
            while let tick = month {
                let c = calendar.dateComponents([.year, .month], from: tick)
                let name = WorkbenchFormat.month(c.month ?? 1)
                guard add(tick, c.month == 1 ? "\(name) \(c.year ?? 0)" : name) else { break }
                month = calendar.date(byAdding: .month, value: n, to: tick)
            }
        case .years(let n):
            var year = calendar.component(.year, from: start) / n * n
            while let tick = calendar.date(from: DateComponents(year: year, month: 1, day: 1)), add(tick, "\(year)") {
                year += n
            }
        }
        return out
    }

    private static func clockText(_ date: Date, _ calendar: Calendar) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    static func fit(earliestNs: Int64?, latestNs: Int64?, nowNs: Int64) -> OverviewTimeRange {
        let t1 = max(nowNs, latestNs ?? nowNs)
        let rawStart = earliestNs ?? (t1 - hourNs)
        let rawSpanSec = max(60, TimelineAxis.span(rawStart, t1) / 1_000_000_000)

        let stepNs: Int64
        if rawSpanSec >= 3600 {
            stepNs = hourNs
        } else if rawSpanSec >= 900 {
            stepNs = 15 * minuteNs
        } else if rawSpanSec >= 180 {
            stepNs = minuteNs
        } else {
            let lead = min(rawStart, t1 - minuteNs) - 30_000_000_000
            return OverviewTimeRange(t0Ns: lead, t1Ns: max(t1, lead + minuteNs))
        }
        let rem = rawStart % stepNs
        let (floored, overflow) = rawStart.subtractingReportingOverflow(rem < 0 ? rem + stepNs : rem)
        return OverviewTimeRange(t0Ns: overflow ? .min : min(floored, t1 - minuteNs), t1Ns: t1)
    }
}

struct OverviewWorkbenchModel: Equatable {
    struct RestoreArc: Equatable, Sendable {
        let restoreNs: Int64
        let targetCheckpointId: UInt64
        let targetNs: Int64
    }

    struct Lane: Identifiable, Equatable {
        let id: String
        let computerId: UInt64?
        let name: String
        let state: ComputerState
        /// Why it is paused, when nobody asked for it.
        var pauseCause: PauseCause? = nil
        let isGhost: Bool
        let ghostSubtitle: String?
        let startNs: Int64
        let endNs: Int64
        let parentComputerId: UInt64?
        let parentCheckpointId: UInt64?
        let waitingLinkCount: Int
        /// How many requests it holds for your answer.
        var heldRequestCount = 0
        let checkpoints: [CheckpointRow]
        let restoreArcs: [RestoreArc]
        let grainVersion: UInt64
    }

    let lanes: [Lane]
    let range: OverviewTimeRange

    /// Tree-orders computers (roots sorted by start time, each root followed recursively by its
    /// forks sorted by start time) and appends any in-flight setup/fork ghost lanes.
    @MainActor
    static func build(
        store: RavineStore, nowNs: Int64,
        restoreArcCache: OverviewRestoreArcCache = OverviewRestoreArcCache()
    ) -> OverviewWorkbenchModel {
        guard let projection = store.projection else {
            return OverviewWorkbenchModel(lanes: [], range: OverviewTimeRange.fit(earliestNs: nil, latestNs: nil, nowNs: nowNs))
        }

        let byId = Dictionary(projection.computers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let summaryById = Dictionary(store.fleetSummary.computers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let orderedRows = store.peerComputers
        let presentIds = Set(orderedRows.map(\.id))
        restoreArcCache.keep(only: presentIds)

        // Gather checkpoints & timestamps per computer first so we can sort tree siblings by start time.
        var checkpointsByComputer: [UInt64: [CheckpointRow]] = [:]
        var allCheckpointsById: [UInt64: CheckpointRow] = [:]
        let held = store.heldRequests
        var startByComputer: [UInt64: Int64] = [:]
        var endByComputer: [UInt64: Int64] = [:]

        for row in orderedRows {
            let feed = store.feed(row.id)
            _ = feed.logVersion
            _ = feed.grainVersion
            let cps = (store.checkpointsByComputer[row.id]?.value ?? [])
                .sorted { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }
            checkpointsByComputer[row.id] = cps
            for cp in cps { allCheckpointsById[cp.id] = cp }

            let firstLineNs = feed.log.lines.first?.timeNs
            let lastLineNs = feed.log.lines.last?.timeNs
            let firstCpNs = cps.first?.createdAtNs
            let lastCpNs = cps.last?.createdAtNs

            // What the app lets go of a long record does not move the start of its computer.
            let candidatesStart = [feed.grain.firstNs, firstLineNs, firstCpNs].compactMap { $0 }
            let startNs = candidatesStart.min() ?? (nowNs - 5 * OverviewTimeRange.minuteNs)
            startByComputer[row.id] = startNs

            if row.state == .stopped || row.state == .paused {
                let candidatesEnd = [lastLineNs, lastCpNs, startNs].compactMap { $0 }
                endByComputer[row.id] = max(startNs, candidatesEnd.max() ?? startNs)
            } else {
                endByComputer[row.id] = max(nowNs, lastLineNs ?? nowNs, lastCpNs ?? nowNs)
            }
        }

        // Build parent -> children map matching `ovLanes()` in `design/workbench/index.html`.
        var children: [UInt64: [UInt64]] = [:]
        var roots: [UInt64] = []
        let orderIndex = Dictionary(orderedRows.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })

        for row in orderedRows {
            if let parent = row.parentComputer, presentIds.contains(parent), parent != row.id {
                children[parent, default: []].append(row.id)
            } else {
                roots.append(row.id)
            }
        }

        func sortIds(_ ids: [UInt64]) -> [UInt64] {
            ids.sorted { a, b in
                let sa = startByComputer[a] ?? 0
                let sb = startByComputer[b] ?? 0
                if sa != sb { return sa < sb }
                return (orderIndex[a] ?? 0) < (orderIndex[b] ?? 0)
            }
        }

        var walkedIds: [UInt64] = []
        var visited = Set<UInt64>()
        func walk(_ id: UInt64) {
            guard visited.insert(id).inserted else { return }
            walkedIds.append(id)
            for child in sortIds(children[id] ?? []) { walk(child) }
        }
        for root in sortIds(roots) { walk(root) }
        for row in orderedRows where !visited.contains(row.id) { walk(row.id) }

        var lanes: [Lane] = []
        var earliestNs: Int64?
        var latestNs: Int64?

        for id in walkedIds {
            guard let row = byId[id] else { continue }
            let feed = store.feed(id)
            let cps = checkpointsByComputer[id] ?? []
            let parentLane = ForkSource.lane(
                parentComputer: row.parentComputer,
                parentCheckpoint: row.parentCheckpoint,
                of: row.id,
                shown: presentIds,
                parentOf: { byId[$0]?.parentComputer },
                holds: { laneId, cpId in checkpointsByComputer[laneId]?.contains { $0.id == cpId } == true }
            )
            // Exclude the inherited fork checkpoint from the child lane if the parent draws it.
            let ownCps = cps.filter { parentLane == nil || $0.id != row.parentCheckpoint }

            var startNs = startByComputer[id] ?? nowNs
            if let pcp = row.parentCheckpoint, let parentRow = allCheckpointsById[pcp] {
                startNs = max(startNs, parentRow.createdAtNs)
            }
            let endNs = max(startNs, endByComputer[id] ?? nowNs)

            let arcs = restoreArcCache.arcs(for: id, feed: feed, allCheckpointsById: allCheckpointsById)

            earliestNs = earliestNs.map { min($0, startNs) } ?? startNs
            latestNs = latestNs.map { max($0, endNs) } ?? endNs
            for cp in ownCps {
                earliestNs = earliestNs.map { min($0, cp.createdAtNs) } ?? cp.createdAtNs
                latestNs = latestNs.map { max($0, cp.createdAtNs) } ?? cp.createdAtNs
            }

            lanes.append(Lane(
                id: "c-\(id)",
                computerId: id,
                name: row.name,
                state: row.state,
                pauseCause: row.pauseCause,
                isGhost: false,
                ghostSubtitle: nil,
                startNs: startNs,
                endNs: endNs,
                parentComputerId: parentLane ?? row.parentComputer,
                parentCheckpointId: row.parentCheckpoint,
                waitingLinkCount: summaryById[id]?.waitingLinkCount ?? 0,
                heldRequestCount: held[id, default: 0],
                checkpoints: ownCps,
                restoreArcs: arcs,
                grainVersion: feed.grainVersion
            ))
        }

        // Append ghost lanes for in-flight setups and forks whose computer has not landed yet.
        for action in store.actions.underWay {
            guard let intent = action.intent else { continue }
            let acceptedComputer: UInt64? = switch action.phase {
            case .waitingOp(_, let accepted, _), .waitingState(let accepted, _): accepted.computer
            case .sending, .unknownOutcome: nil
            }
            if let cid = acceptedComputer, presentIds.contains(cid) { continue }
            switch intent {
            case .setUpComputer(let name, _):
                lanes.append(Lane(
                    id: "g-setup-\(action.id.value)",
                    computerId: nil,
                    name: name,
                    state: .settingUp,
                    isGhost: true,
                    ghostSubtitle: DesignCopy.StateWord.settingUp,
                    startNs: nowNs - 30_000_000_000,
                    endNs: nowNs,
                    parentComputerId: nil,
                    parentCheckpointId: nil,
                    waitingLinkCount: 0,
                    checkpoints: [],
                    restoreArcs: [],
                    grainVersion: 0
                ))
            case .forkComputer(let source, let cpId, let name):
                let sourceName = store.computerName(source) ?? "#\(source)"
                lanes.append(Lane(
                    id: "g-fork-\(action.id.value)",
                    computerId: nil,
                    name: name,
                    state: .settingUp,
                    isGhost: true,
                    ghostSubtitle: "\(DesignCopy.StateWord.settingUp) · fork of \(sourceName) #\(cpId)",
                    startNs: nowNs - 30_000_000_000,
                    endNs: nowNs,
                    parentComputerId: source,
                    parentCheckpointId: cpId,
                    waitingLinkCount: 0,
                    checkpoints: [],
                    restoreArcs: [],
                    grainVersion: 0
                ))
            default:
                break
            }
        }

        let range = OverviewTimeRange.fit(earliestNs: earliestNs, latestNs: latestNs, nowNs: nowNs)
        return OverviewWorkbenchModel(lanes: lanes, range: range)
    }

    func lane(for computerId: UInt64) -> Lane? {
        lanes.first { $0.computerId == computerId }
    }

    /// Where a checkpoint is drawn now: lanes move as computers come and go.
    func place(_ key: TimelineNodeKey) -> (lane: Int, row: CheckpointRow)? {
        guard let lane = lanes.firstIndex(where: { $0.computerId == key.lane }),
              let row = lanes[lane].checkpoints.first(where: { $0.id == key.checkpoint })
        else { return nil }
        return (lane, row)
    }

    func checkpoint(_ key: TimelineNodeKey) -> CheckpointRow? {
        lane(for: key.lane)?.checkpoints.first { $0.id == key.checkpoint }
    }

    /// The receipt between two checkpoints, along one computer or through the forks it came by
    /// (`validSpan` in `design/workbench/index.html`); nil when neither is on the way to the other. A way
    /// that goes on through a computer not shown, one dropped since, is the engine's to follow: it keeps
    /// that computer's record, and says so when there is no such receipt.
    func causalSpan(between a: TimelineNodeKey, and b: TimelineNodeKey) -> TimelineSpan? {
        guard a != b, a.checkpoint != b.checkpoint, checkpoint(a) != nil, checkpoint(b) != nil else { return nil }
        // Which comes first is what their parents say: the Mac's clock may have gone back between them.
        let ways = [(a, b), (b, a)].map { from, to in (from: from, to: to, isOnTheWay: isCausalAncestor(from, of: to)) }
        // Checkpoints are numbered in the order they are taken.
        let way = ways.first { $0.isOnTheWay == true }
            ?? ways.first { $0.isOnTheWay == nil && $0.from.checkpoint < $0.to.checkpoint }
        return way.map { TimelineSpan(computer: $0.to.lane, span: ReceiptSpan(from: $0.from.checkpoint, to: $0.to.checkpoint)) }
    }

    /// Nil when the way back from `descendant` leaves the computers shown before it reaches `ancestor`.
    private func isCausalAncestor(_ ancestor: TimelineNodeKey, of descendant: TimelineNodeKey) -> Bool? {
        var currentLaneId: UInt64? = descendant.lane
        var currentCpId: UInt64? = descendant.checkpoint
        var steps = 0

        while let laneId = currentLaneId, let cpId = currentCpId, steps < 4096 {
            steps += 1
            if laneId == ancestor.lane && cpId == ancestor.checkpoint { return true }
            guard let currentLane = lane(for: laneId) else { return nil }
            if let cp = currentLane.checkpoints.first(where: { $0.id == cpId }) {
                if let parent = cp.parent {
                    if currentLane.checkpoints.contains(where: { $0.id == parent }) {
                        currentCpId = parent
                        continue
                    }
                    // Parent checkpoint lives on an ancestor computer across a fork boundary.
                    if let parentComp = currentLane.parentComputerId {
                        currentLaneId = parentComp
                        currentCpId = parent
                        continue
                    }
                } else if let parentComp = currentLane.parentComputerId, let parentCp = currentLane.parentCheckpointId {
                    currentLaneId = parentComp
                    currentCpId = parentCp
                    continue
                }
            }
            return false
        }
        return false
    }
}

// MARK: - Activity Ridge & Branching Curve Geometry

/// Continuous density-based activity ridge profile for one Overview lane: a local histogram
/// smoothed with a triangular kernel, normalized and lifted above the lane's baseline (`ovRidgeProfile` 1:1).
struct OverviewRidgeProfile: Equatable, Sendable {
    static let maxBins = 4_096

    let xs: [CGFloat]
    let heights: [CGFloat]

    static func binCount(spanWidth: CGFloat) -> Int {
        guard spanWidth > 0 else { return 2 }
        let raw = Int((spanWidth / DesignGeometry.OverviewTimeline.ridgeBinWidth).rounded(.up))
        return min(maxBins, max(2, raw))
    }

    /// Totals only recorded fact activity (Model, Tool, File, Host and refused hosts).
    /// Unverified reports, unreadable lines, gaps and control lines are rendered with their own marks
    /// so they never raise the fact ridge (`never-shown-as-a-fact`).
    static func bins(from projection: GrainProjection) -> [UInt64] {
        let count = projection.denied.count
        var totals = Array(repeating: UInt64(0), count: count)
        for col in 0..<count {
            var sum: UInt64 = 0
            for stratum in 0..<4 {
                sum &+= projection.densities[stratum][col]
            }
            if projection.denied[col] { sum &+= 1 }
            totals[col] = sum
        }
        return totals
    }

    static func build(left: CGFloat, right: CGFloat, bins: [UInt64], maxHeight: CGFloat) -> OverviewRidgeProfile? {
        let n = bins.count
        guard right - left >= 3, n >= 2, maxHeight > 0 else { return nil }
        guard let maxBin = bins.max(), maxBin > 0 else { return nil }

        let radius = DesignGeometry.OverviewTimeline.ridgeSmoothRadius
        let denom = Double((radius + 1) * (radius + 1))
        let sw = DesignGeometry.OverviewTimeline.ridgeSmoothWeight
        let rw = 1.0 - sw
        let maxBinD = Double(maxBin)

        var raw = Array(repeating: 0.0, count: n)
        var peak = 0.0
        for i in 0..<n {
            var v = 0.0
            let lo = max(0, i - radius)
            let hi = min(n - 1, i + radius)
            for k in lo...hi {
                v += Double(bins[k]) * Double(radius + 1 - abs(k - i)) / denom
            }
            let h = (v * sw + Double(bins[i]) * rw) / maxBinD
            raw[i] = h
            if h > peak { peak = h }
        }

        let largest = max(DesignGeometry.OverviewTimeline.ridgePeakFloor, peak)
        let exponent = DesignGeometry.OverviewTimeline.ridgeExponent
        let step = (right - left) / CGFloat(n - 1)
        var xs = Array(repeating: CGFloat(0), count: n)
        var heights = Array(repeating: CGFloat(0), count: n)
        for i in 0..<n {
            xs[i] = left + CGFloat(i) * step
            heights[i] = raw[i] > 0 ? maxHeight * CGFloat(pow(raw[i] / largest, exponent)) : 0
        }
        return OverviewRidgeProfile(xs: xs, heights: heights)
    }

    static func contourOpacity(index: Int) -> Double {
        if index == 0 { return DesignGeometry.OverviewTimeline.ridgeCrestOpacity }
        return DesignGeometry.OverviewTimeline.ridgeInnerBaseOpacity
            + Double(index) * DesignGeometry.OverviewTimeline.ridgeInnerStepOpacity
    }

    static func laneAlpha(for state: ComputerState) -> Double {
        switch state {
        case .stopped: 0.50
        case .paused: 0.67
        case .notObserved: 0.55
        default: 0.94
        }
    }
}

/// Smooth horizontal-tangent S-curve connecting a parent checkpoint on its baseline to a fork's baseline
/// (`ovForkCurve` 1:1).
struct OverviewForkCurve: Equatable, Sendable {
    let fx: CGFloat
    let fy: CGFloat
    let cp1x: CGFloat
    let cp2x: CGFloat
    let curveEndX: CGFloat
    let endX: CGFloat
    let ty: CGFloat
    let railStartX: CGFloat
    let dashed: Bool

    static func make(
        fx: CGFloat, fy: CGFloat, tx: CGFloat, ty: CGFloat, childEndX: CGFloat, dashed: Bool = false
    ) -> OverviewForkCurve {
        let maxElbow = DesignGeometry.OverviewTimeline.forkMaxElbow
        let joinX = max(tx, fx)
        let dx = joinX - fx
        let curveEndX: CGFloat
        let endX: CGFloat
        if dx >= 10 {
            curveEndX = fx + min(maxElbow, dx)
            endX = joinX
        } else {
            let span = max(dx, childEndX - fx)
            let drop: CGFloat = span >= 3 ? min(14, span) : max(0, dx)
            curveEndX = fx + drop
            endX = max(joinX, curveEndX)
        }
        let cSpan = curveEndX - fx
        return OverviewForkCurve(
            fx: fx,
            fy: fy,
            cp1x: fx + cSpan * 0.65,
            cp2x: fx + cSpan * 0.35,
            curveEndX: curveEndX,
            endX: endX,
            ty: ty,
            railStartX: max(joinX, curveEndX),
            dashed: dashed
        )
    }

    func addPath(to ctx: CGContext) {
        ctx.move(to: CGPoint(x: fx, y: fy))
        ctx.addCurve(
            to: CGPoint(x: curveEndX, y: ty),
            control1: CGPoint(x: cp1x, y: fy),
            control2: CGPoint(x: cp2x, y: ty)
        )
        if endX > curveEndX {
            ctx.addLine(to: CGPoint(x: endX, y: ty))
        }
    }

    /// X coordinate where the S-curve crosses vertical position `y`, or nil outside `(fy, ty)`.
    func crossX(atY y: CGFloat) -> CGFloat? {
        let lo = min(fy, ty)
        let hi = max(fy, ty)
        guard y > lo, y < hi, hi - lo >= 1 else { return nil }
        let u = (y - fy) / (ty - fy)
        var a: CGFloat = 0
        var b: CGFloat = 1
        for _ in 0..<12 {
            let m = (a + b) * 0.5
            if m * m * (3 - 2 * m) < u { a = m } else { b = m }
        }
        let t = (a + b) * 0.5
        let mt = 1 - t
        return mt * mt * mt * fx
            + 3 * mt * mt * t * cp1x
            + 3 * mt * t * t * cp2x
            + t * t * t * curveEndX
    }
}

// MARK: - CoreGraphics Text Helper

/// One line of text, laid out once to be measured and then drawn in a y-flipped context.
private struct OverviewLabel {
    let width: CGFloat
    private let line: CTLine
    private let ascent: CGFloat
    private let descent: CGFloat

    init(_ text: String, font: NSFont) {
        line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text,
            attributes: [.font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true]))
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        self.ascent = ascent
        self.descent = descent
    }

    func draw(x: CGFloat, centerY: CGFloat, color: CGColor, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setFillColor(color)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x, y: centerY + (ascent - descent) / 2)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

// MARK: - 28pt Retina CoreGraphics Axis Canvas

private struct OverviewAxisCanvasRepresentable: NSViewRepresentable {
    let range: OverviewTimeRange
    let crosshairNs: Int64?
    let recorderBehind: Bool

    func makeNSView(context: Context) -> OverviewAxisCanvasNSView {
        let view = OverviewAxisCanvasNSView()
        update(view, context: context)
        return view
    }

    func updateNSView(_ view: OverviewAxisCanvasNSView, context: Context) {
        update(view, context: context)
    }

    private func update(_ view: OverviewAxisCanvasNSView, context: Context) {
        view.apply(
            range: range,
            crosshairNs: crosshairNs,
            recorderBehind: recorderBehind,
            palette: context.environment.palette
        )
    }
}

/// 28pt CoreGraphics Retina axis bar drawing adaptive ticks, neutral/amber `HH:MM` NOW
/// timestamp, and a solid Clay rounded pill with `e1` text, the crosshair's moment, when History's crosshair
/// is active, hiding any tick text that would collide with the pill.
@MainActor
final class OverviewAxisCanvasNSView: NSView {
    private var range = OverviewTimeRange(t0Ns: 0, t1Ns: OverviewTimeRange.hourNs)
    private var crosshairNs: Int64?
    private var recorderBehind = false
    private var palette = Palette(scheme: .dark)

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    func apply(range: OverviewTimeRange, crosshairNs: Int64?, recorderBehind: Bool, palette: Palette) {
        if self.range == range && self.crosshairNs == crosshairNs && self.recorderBehind == recorderBehind && self.palette == palette {
            return
        }
        self.range = range
        self.crosshairNs = crosshairNs
        self.recorderBehind = recorderBehind
        self.palette = palette
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 10 else { return }
        let W = bounds.width
        let h = bounds.height
        let font = RavineFonts.monoNSFont(size: 10, weight: .regular)

        let nx = range.x(for: range.t1Ns, width: W)
        let nowTxt = WorkbenchFormat.hourMinute(ns: range.t1Ns)
        let crossX = crosshairNs.map { range.x(for: $0, width: W) }

        // Precompute Clay crosshair pill bounds so colliding ticks & NOW text stay hidden under it.
        var pillRect: CGRect?
        var pillLabel: OverviewLabel?
        if let crossNs = crosshairNs, let cx = crossX {
            let label = OverviewLabel(WorkbenchFormat.moment(ns: crossNs), font: font)
            let bx = max(0, min(W - label.width - 10, cx - label.width / 2 - 5))
            pillRect = CGRect(x: bx, y: 4, width: label.width + 10, height: 16)
            pillLabel = label
        }

        let tickColor = palette.swatch(.ink3).opacity(0.7).cgColor
        let textColor = palette.swatch(.ink3).cgColor
        for tick in range.ticks(width: W) {
            let tx = range.x(for: tick.ns, width: W).rounded()
            let label = OverviewLabel(tick.text, font: font)
            let tw = label.width
            let l0 = max(4, tx - tw / 2)

            ctx.setFillColor(tickColor)
            ctx.fill(CGRect(x: tx, y: h - 5, width: 1, height: 5))

            let hitsNow = abs(tx - nx) < tw + 14
            let hitsPill = pillRect.map { l0 < $0.maxX + 6 && l0 + tw > $0.minX - 6 } ?? false
            if !hitsNow && !hitsPill {
                label.draw(x: l0, centerY: 12, color: textColor, in: ctx)
            }
        }

        // NOW timestamp & 7pt tick (neutral ink, or amber while recorder is behind)
        do {
            let nowSwatch = recorderBehind ? palette.swatch(.amber) : palette.swatch(.ink)
            let label = OverviewLabel(nowTxt, font: font)
            let tw = label.width
            let n0 = min(W - tw - 2, nx - tw / 2)
            let hitsPill = pillRect.map { n0 < $0.maxX + 4 && n0 + tw > $0.minX - 4 } ?? false
            if !hitsPill {
                label.draw(x: n0, centerY: 12, color: nowSwatch.opacity(0.9).cgColor, in: ctx)
            }
            ctx.setFillColor(nowSwatch.cgColor)
            ctx.fill(CGRect(x: nx.rounded(), y: h - 7, width: 1, height: 7))
        }

        // Solid Clay crosshair pill + connector down to the lanes
        if let pill = pillRect, let label = pillLabel, let cx = crossX {
            let clay = palette.swatch(.clay).cgColor
            ctx.setFillColor(clay)
            ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 3, cornerHeight: 3, transform: nil))
            ctx.fillPath()
            label.draw(x: pill.minX + 5, centerY: 12.5, color: palette.swatch(.e1).cgColor, in: ctx)
            ctx.setFillColor(clay)
            ctx.fill(CGRect(x: cx.rounded(), y: 20, width: 1, height: h - 20))
        }
    }
}

// MARK: - Dual-Layer CALayer CoreGraphics Overview Timeline Canvas

private struct OverviewTimelineCanvasRepresentable: NSViewRepresentable {
    let store: RavineStore
    let model: OverviewWorkbenchModel
    let interaction: OverviewInteractionBox
    let shiftAnchor: TimelineNodeKey?
    let crosshairNs: Int64?
    let crosshairComputer: UInt64?
    let onClickCheckpoint: @MainActor (UInt64, CheckpointRow, Bool) -> Void
    let onClickLane: @MainActor (UInt64) -> Void
    let onClickEmpty: @MainActor () -> Void

    func makeNSView(context: Context) -> OverviewTimelineCanvasNSView {
        let view = OverviewTimelineCanvasNSView()
        interaction.canvasView = view
        update(view, context: context)
        return view
    }

    func updateNSView(_ view: OverviewTimelineCanvasNSView, context: Context) {
        interaction.canvasView = view
        update(view, context: context)
    }

    static func dismantleNSView(_ view: OverviewTimelineCanvasNSView, coordinator: ()) {
        view.resetCursor()
    }

    private func update(_ view: OverviewTimelineCanvasNSView, context: Context) {
        let interaction = interaction
        view.onHoverLane = { idx in
            if interaction.hoveredLaneIndex != idx { interaction.hoveredLaneIndex = idx }
        }
        view.onHoverTooltip = { tip in
            if interaction.tooltip != tip { interaction.tooltip = tip }
        }
        view.onClickCheckpoint = onClickCheckpoint
        view.onClickLane = onClickLane
        view.onClickEmpty = onClickEmpty
        view.apply(
            store: store,
            model: model,
            externalHoverLane: view.currentExternalHoverLane,
            shiftAnchor: shiftAnchor,
            crosshairNs: crosshairNs,
            crosshairComputer: crosshairComputer,
            palette: context.environment.palette
        )
    }
}

/// 120fps per-lane `CALayer` CoreGraphics canvas for Overview's branching peer timeline:
/// - `lanesContainerLayer`: viewport-culled 48pt Retina `CALayer` strips keyed per lane, avoiding
///   monolithic full-fleet textures and re-rasterizing only lanes whose data changed.
/// - `hoverLaneLayer`, `nowRuleLayer`, `hoverRingLayer`, `shiftAnchorLayer`, `crosshairLineLayer`,
///   `crosshairDotLayer`: zero-raster GPU layers updated on mouse move & crosshair scrubs.
@MainActor
final class OverviewTimelineCanvasNSView: NSView {
    var onHoverLane: (@MainActor (Int?) -> Void)?
    var onHoverTooltip: (@MainActor (OverviewTooltipState?) -> Void)?
    var onClickCheckpoint: (@MainActor (UInt64, CheckpointRow, Bool) -> Void)?
    var onClickLane: (@MainActor (UInt64) -> Void)?
    var onClickEmpty: (@MainActor () -> Void)?

    private weak var store: RavineStore?
    private var model = OverviewWorkbenchModel(lanes: [], range: OverviewTimeRange(t0Ns: 0, t1Ns: OverviewTimeRange.hourNs))
    private var palette = Palette(scheme: .dark)
    private var externalHoverLane: Int?
    private var pointerHoverLane: Int?
    private var pointingHandActive = false
    var currentExternalHoverLane: Int? { externalHoverLane }

    func setExternalHoverLane(_ index: Int?) {
        guard externalHoverLane != index else { return }
        externalHoverLane = index
        layoutDynamicOverlays()
    }

    func resetCursor() {
        if pointingHandActive {
            pointingHandActive = false
            NSCursor.arrow.set()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            resetCursor()
            detachScrollObserver()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        attachScrollObserver()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachScrollObserver()
        rasterStaticIfNeeded()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private var hoveredCheckpoint: TimelineNodeKey?
    private var shiftAnchor: TimelineNodeKey?
    private var crosshairNs: Int64?
    private var crosshairComputer: UInt64?
    private weak var observedClipView: NSClipView?

    private let root = CALayer()
    private let hoverLaneLayer = CALayer()
    private let lanesContainerLayer = CALayer()
    private var laneLayers: [Int: CALayer] = [:]
    private var laneKeys: [Int: LaneStaticKey] = [:]
    /// The lanes that held a strip after the last pass.
    private(set) var rasteredLanes: Range<Int>?
    private let nowRuleLayer = CALayer()
    private let hoverRingLayer = CAShapeLayer()
    private let shiftAnchorLayer = CAShapeLayer()
    private let crosshairLineLayer = CALayer()
    private let crosshairDotLayer = CAShapeLayer()

    /// Everything a lane's strip is drawn from, but for the grain of its computer, whose version is
    /// in `lane`.
    private struct LaneStrip: Equatable {
        let lane: OverviewWorkbenchModel.Lane
        let range: OverviewTimeRange
        /// The fork this lane comes from.
        let childFork: OverviewForkCurve?
        /// Every fork that crosses the lane.
        let intersectingForks: [OverviewForkCurve]
        /// The checkpoints of the lane that others were forked from.
        let forkSources: Set<UInt64>
        let isFirst: Bool
        let isLast: Bool
    }

    private struct LaneStaticKey: Equatable {
        let strip: LaneStrip
        let width: Int
        let scale: CGFloat
        let palette: Palette
    }

    private struct ForkPlan {
        let allForks: [OverviewForkCurve]
        let childForks: [Int: OverviewForkCurve]
        let forkSourceCheckpoints: [UInt64: Set<UInt64>]

        static func build(model: OverviewWorkbenchModel, width W: CGFloat) -> ForkPlan {
            let laneH = TimelineLayout.laneHeight
            let railOffset = DesignGeometry.OverviewTimeline.railOffset
            let lanes = model.lanes
            let range = model.range
            let nowX = range.x(for: range.t1Ns, width: W)
            let indexByComputer = Dictionary(
                lanes.enumerated().compactMap { idx, lane in lane.computerId.map { ($0, idx) } },
                uniquingKeysWith: { a, _ in a }
            )
            var allForks: [OverviewForkCurve] = []
            var childForks: [Int: OverviewForkCurve] = [:]
            var sources: [UInt64: Set<UInt64>] = [:]
            for (i, lane) in lanes.enumerated() {
                guard let parentCid = lane.parentComputerId,
                      let parentCpId = lane.parentCheckpointId,
                      let pIdx = indexByComputer[parentCid],
                      let mk = lanes[pIdx].checkpoints.first(where: { $0.id == parentCpId })
                else { continue }
                let a = range.x(for: lane.startNs, width: W)
                let b = range.x(for: lane.endNs, width: W)
                let railEnd: CGFloat = lane.isGhost
                    ? max(a + 4, nowX)
                    : ((lane.state == .stopped || lane.state == .paused) ? max(b, min(nowX - 8, a + 10)) : b)
                let fx = range.x(for: mk.createdAtNs, width: W)
                let fy = CGFloat(pIdx) * laneH + railOffset + 0.5
                let ty = CGFloat(i) * laneH + railOffset + 0.5
                let curve = OverviewForkCurve.make(
                    fx: fx, fy: fy, tx: a, ty: ty, childEndX: railEnd, dashed: lane.isGhost
                )
                allForks.append(curve)
                childForks[i] = curve
                sources[parentCid, default: []].insert(parentCpId)
            }
            return ForkPlan(allForks: allForks, childForks: childForks, forkSourceCheckpoints: sources)
        }

        func strip(of index: Int, in model: OverviewWorkbenchModel) -> LaneStrip {
            let lane = model.lanes[index]
            let y0 = CGFloat(index) * TimelineLayout.laneHeight
            let y1 = y0 + TimelineLayout.laneHeight
            return LaneStrip(
                lane: lane,
                range: model.range,
                childFork: childForks[index],
                intersectingForks: allForks.filter { min($0.fy, $0.ty) - 4 <= y1 && max($0.fy, $0.ty) + 4 >= y0 },
                forkSources: lane.computerId.flatMap { forkSourceCheckpoints[$0] } ?? [],
                isFirst: index == 0,
                isLast: index == model.lanes.count - 1)
        }
    }

    private(set) var staticRasterCount = 0
    var laneStripCount: Int { laneLayers.values.count { $0.contents != nil } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        root.isGeometryFlipped = true
        root.masksToBounds = true
        layer?.addSublayer(root)

        hoverLaneLayer.isHidden = true
        root.addSublayer(hoverLaneLayer)

        root.addSublayer(lanesContainerLayer)
        root.addSublayer(nowRuleLayer)

        hoverRingLayer.fillColor = nil
        hoverRingLayer.lineWidth = 1
        hoverRingLayer.isHidden = true
        root.addSublayer(hoverRingLayer)

        shiftAnchorLayer.fillColor = nil
        shiftAnchorLayer.lineWidth = 1.5
        shiftAnchorLayer.isHidden = true
        root.addSublayer(shiftAnchorLayer)

        crosshairLineLayer.isHidden = true
        root.addSublayer(crosshairLineLayer)

        crosshairDotLayer.lineWidth = 1.5
        crosshairDotLayer.isHidden = true
        root.addSublayer(crosshairDotLayer)

        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private var scale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private func attachScrollObserver() {
        let nextClip = enclosingScrollView?.contentView
        guard nextClip !== observedClipView else { return }
        detachScrollObserver()
        observedClipView = nextClip
        if let clip = nextClip {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(clipBoundsDidChange(_:)),
                name: NSView.boundsDidChangeNotification, object: clip
            )
        }
    }

    private func detachScrollObserver() {
        if let old = observedClipView {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: old)
            observedClipView = nil
        }
    }

    /// Between two lanes a scroll moves only the clip: the strips change when a lane comes into view
    /// or leaves it.
    @objc private func clipBoundsDidChange(_ note: Notification) {
        if visibleLaneRange(laneCount: model.lanes.count) != rasteredLanes { rasterStaticIfNeeded() }
    }

    func apply(
        store: RavineStore,
        model: OverviewWorkbenchModel,
        externalHoverLane: Int?,
        shiftAnchor: TimelineNodeKey?,
        crosshairNs: Int64?,
        crosshairComputer: UInt64?,
        palette: Palette
    ) {
        self.store = store
        self.model = model
        self.externalHoverLane = externalHoverLane
        self.shiftAnchor = shiftAnchor
        self.crosshairNs = crosshairNs
        self.crosshairComputer = crosshairComputer
        self.palette = palette
        attachScrollObserver()
        rasterStaticIfNeeded()
        layoutDynamicOverlays()
    }

    override func layout() {
        super.layout()
        rasterStaticIfNeeded()
        layoutDynamicOverlays()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        rasterStaticIfNeeded()
        layoutDynamicOverlays()
    }

    private func visibleLaneRange(laneCount: Int) -> Range<Int> {
        guard laneCount > 0 else { return 0..<0 }
        guard let clip = enclosingScrollView?.contentView else { return 0..<laneCount }
        let vis = convert(clip.bounds, from: clip)
        guard vis.height > 0, bounds.height > 0 else { return 0..<laneCount }
        let laneH = TimelineLayout.laneHeight
        let topY = max(0, bounds.height - vis.maxY)
        let bottomY = min(bounds.height, bounds.height - vis.minY)
        let first = max(0, Int((topY / laneH).rounded(.down)) - 2)
        let last = min(laneCount, Int((bottomY / laneH).rounded(.up)) + 2)
        return first..<max(first, last)
    }

    // MARK: - Per-lane 48pt Retina CALayer strips (`ovStatic` 1:1)

    private func rasterStaticIfNeeded() {
        let W = bounds.width
        let laneH = TimelineLayout.laneHeight
        let laneCount = model.lanes.count
        let Hh = max(bounds.height, CGFloat(laneCount) * laneH)
        guard W > 10, Hh > 0 else { return }

        let sc = scale
        let intW = Int(W.rounded())
        let visible = visibleLaneRange(laneCount: laneCount)
        rasteredLanes = visible
        let forkPlan = ForkPlan.build(model: model, width: W)
        let monoFont = RavineFonts.monoNSFont(size: 9.5, weight: .medium)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.frame = bounds
        lanesContainerLayer.frame = CGRect(x: 0, y: 0, width: W, height: Hh)

        for idx in Array(laneLayers.keys) where !visible.contains(idx) {
            laneLayers[idx]?.removeFromSuperlayer()
            laneLayers.removeValue(forKey: idx)
            laneKeys.removeValue(forKey: idx)
        }

        var didRasterAny = false
        for i in visible {
            let strip = forkPlan.strip(of: i, in: model)
            let key = LaneStaticKey(strip: strip, width: intW, scale: sc, palette: palette)
            let layer: CALayer
            if let existing = laneLayers[i] {
                layer = existing
            } else {
                let created = CALayer()
                created.contentsGravity = .resize
                created.magnificationFilter = .nearest
                lanesContainerLayer.addSublayer(created)
                laneLayers[i] = created
                layer = created
            }
            layer.frame = CGRect(x: 0, y: CGFloat(i) * laneH, width: W, height: laneH)
            layer.contentsScale = sc

            if laneKeys[i] != key {
                laneKeys[i] = key
                layer.contents = Self.image(width: W, height: laneH, scale: sc) { ctx in
                    ctx.translateBy(x: 0, y: -CGFloat(i) * laneH)
                    Self.drawLane(strip, at: i, store: store, width: W, palette: palette, monoFont: monoFont, in: ctx)
                }
                didRasterAny = true
            }
        }
        CATransaction.commit()

        if didRasterAny {
            staticRasterCount += 1
        }
    }

    /// A bitmap drawn by `draw` in points from its top left corner.
    private static func image(width: CGFloat, height: CGFloat, scale: CGFloat, draw: (CGContext) -> Void) -> CGImage? {
        let pixelW = Int((width * scale).rounded(.up))
        let pixelH = Int((height * scale).rounded(.up))
        guard pixelW > 0, pixelH > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: pixelW, height: pixelH, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(pixelH))
        ctx.scaleBy(x: scale, y: -scale)
        draw(ctx)
        return ctx.makeImage()
    }

    /// Every lane in one image, as the strips show them one under the other, for the tests.
    static func renderStaticImage(
        model: OverviewWorkbenchModel,
        store: RavineStore?,
        width W: CGFloat,
        height Hh: CGFloat,
        scale: CGFloat,
        palette: Palette
    ) -> CGImage? {
        let laneH = TimelineLayout.laneHeight
        let forkPlan = ForkPlan.build(model: model, width: W)
        let monoFont = RavineFonts.monoNSFont(size: 9.5, weight: .medium)
        return image(width: W, height: Hh, scale: scale) { ctx in
            for i in model.lanes.indices {
                ctx.saveGState()
                ctx.clip(to: CGRect(x: 0, y: CGFloat(i) * laneH, width: W, height: laneH))
                drawLane(
                    forkPlan.strip(of: i, in: model), at: i, store: store, width: W, palette: palette,
                    monoFont: monoFont, in: ctx)
                ctx.restoreGState()
            }
        }
    }

    private static func drawLane(
        _ strip: LaneStrip,
        at laneIndex: Int,
        store: RavineStore?,
        width W: CGFloat,
        palette: Palette,
        monoFont: NSFont,
        in ctx: CGContext
    ) {
        let lane = strip.lane
        let range = strip.range
        let laneH = TimelineLayout.laneHeight
        let railOffset = DesignGeometry.OverviewTimeline.railOffset
        let maxRidgeH = railOffset - DesignGeometry.OverviewTimeline.ridgeTopInset
        let y0 = CGFloat(laneIndex) * laneH
        let ry = y0 + railOffset + 0.5
        let nowX = range.x(for: range.t1Ns, width: W)
        let a = range.x(for: lane.startNs, width: W)
        let b = range.x(for: lane.endNs, width: W)

        // 1. Horizontal 1px lane dividers straddling lane boundaries (0.5pt inside each strip)
        ctx.setFillColor(palette.swatch(.line).cgColor)
        if !strip.isFirst {
            ctx.fill(CGRect(x: 0, y: y0 - 0.5, width: W, height: 1))
        }
        if !strip.isLast {
            ctx.fill(CGRect(x: 0, y: y0 + laneH - 0.5, width: W, height: 1))
        }

        let railEnd: CGFloat = lane.isGhost
            ? max(a + 4, nowX)
            : ((lane.state == .stopped || lane.state == .paused) ? max(b, min(nowX - 8, a + 10)) : b)
        let clampedStartNs = max(range.t0Ns, lane.startNs)
        let clampedEndNs = min(range.t1Ns, lane.endNs)
        let leftX = lane.isGhost ? a : range.x(for: clampedStartNs, width: W)
        let rightX = lane.isGhost ? railEnd : range.x(for: clampedEndNs, width: W)

        var profile: OverviewRidgeProfile?
        var deniedXs: [CGFloat] = []
        var reportXs: [CGFloat] = []
        var unreadableXs: [CGFloat] = []
        var controlXs: [CGFloat] = []
        var gapTimes: [Int64] = []

        if !lane.isGhost, let cid = lane.computerId, let store {
            let feed = store.feed(cid)
            gapTimes = feed.grain.gapTimes.filter { $0 >= range.t0Ns && $0 <= range.t1Ns }
            let spanW = rightX - leftX
            if spanW >= 3, clampedEndNs > clampedStartNs {
                let binCount = OverviewRidgeProfile.binCount(spanWidth: spanW)
                let proj = feed.grain.project(columnCount: binCount, t0: clampedStartNs, t1: clampedEndNs)
                let bins = OverviewRidgeProfile.bins(from: proj)
                profile = OverviewRidgeProfile.build(left: leftX, right: rightX, bins: bins, maxHeight: maxRidgeH)
                let step = spanW / CGFloat(binCount - 1)
                for col in 0..<binCount {
                    let cx = leftX + CGFloat(col) * step
                    if proj.denied[col] { deniedXs.append(cx) }
                    if proj.densities[4][col] > 0 { reportXs.append(cx) }
                    if proj.unreadable[col] { unreadableXs.append(cx) }
                    if proj.control[col] { controlXs.append(cx) }
                }
            } else if clampedEndNs >= clampedStartNs {
                let proj = feed.grain.project(columnCount: 1, t0: clampedStartNs, t1: clampedEndNs)
                let midX = (leftX + rightX) * 0.5
                if proj.denied.first == true { deniedXs.append(midX) }
                if (proj.densities[4].first ?? 0) > 0 { reportXs.append(midX) }
                if proj.unreadable.first == true { unreadableXs.append(midX) }
                if proj.control.first == true { controlXs.append(midX) }
            }
        }

        let ink2 = palette.swatch(.ink2)

        // 2. Continuous density-based activity ridge (translucent body fill + nested contours)
        if !lane.isGhost, let profile {
            let contourCount = DesignGeometry.OverviewTimeline.ridgeContourCount
            let laneAlpha = OverviewRidgeProfile.laneAlpha(for: lane.state)
            let n = profile.xs.count
            ctx.saveGState()
            ctx.setLineJoin(.round)
            ctx.setLineCap(.round)
            ctx.setLineWidth(DesignGeometry.OverviewTimeline.ridgeStrokeWidth)
            ctx.setFillColor(ink2.opacity(DesignGeometry.OverviewTimeline.ridgeFillOpacity * laneAlpha).cgColor)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: leftX, y: ry))
            for j in 0..<n {
                ctx.addLine(to: CGPoint(x: profile.xs[j], y: ry - profile.heights[j]))
            }
            ctx.addLine(to: CGPoint(x: rightX, y: ry))
            ctx.closePath()
            ctx.fillPath()

            for ci in 0..<contourCount {
                let k = CGFloat(1.0 - Double(ci) / Double(contourCount))
                let op = OverviewRidgeProfile.contourOpacity(index: ci) * laneAlpha
                ctx.setStrokeColor(ink2.opacity(op).cgColor)
                ctx.beginPath()
                var open = false
                for j in 0..<(n - 1) {
                    if profile.heights[j] == 0 && profile.heights[j + 1] == 0 {
                        open = false
                        continue
                    }
                    if !open {
                        ctx.move(to: CGPoint(x: profile.xs[j], y: ry - profile.heights[j] * k))
                        open = true
                    }
                    ctx.addLine(to: CGPoint(x: profile.xs[j + 1], y: ry - profile.heights[j + 1] * k))
                }
                ctx.strokePath()
            }
            ctx.restoreGState()
        }

        // 3. Fork branching curve knockout halo (transparent clear so e2 row hover shines through)
        if !strip.intersectingForks.isEmpty {
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            ctx.setLineWidth(DesignGeometry.OverviewTimeline.forkHaloWidth)
            ctx.setLineCap(.butt)
            ctx.setLineJoin(.round)
            for fork in strip.intersectingForks {
                ctx.beginPath()
                fork.addPath(to: ctx)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }

        // 4. Baseline rail or ghost lane outline
        if lane.isGhost {
            ctx.saveGState()
            ctx.setStrokeColor(palette.swatch(.ink3).cgColor)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [3, 3])
            ctx.move(to: CGPoint(x: a, y: ry))
            ctx.addLine(to: CGPoint(x: railEnd, y: ry))
            ctx.strokePath()
            ctx.stroke(CGRect(x: a + 0.5, y: y0 + 11.5, width: max(4, railEnd - a), height: railOffset - 11.5))
            ctx.restoreGState()
        } else {
            let railStart = strip.childFork.map { min(railEnd, $0.railStartX) } ?? a
            if strip.childFork == nil || railEnd > railStart {
                ctx.saveGState()
                ctx.setStrokeColor(ink2.opacity(OverviewRidgeProfile.laneAlpha(for: lane.state)).cgColor)
                ctx.setLineWidth(DesignGeometry.OverviewTimeline.railStrokeWidth)
                ctx.setLineCap(.butt)
                ctx.move(to: CGPoint(x: railStart, y: ry))
                ctx.addLine(to: CGPoint(x: strip.childFork == nil ? max(railStart + 1, railEnd) : railEnd, y: ry))
                ctx.strokePath()
                ctx.restoreGState()
            }
        }

        // 5. Clear branching curves on top of baselines
        if !strip.intersectingForks.isEmpty {
            ctx.saveGState()
            ctx.setLineWidth(DesignGeometry.OverviewTimeline.forkStrokeWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let ink3 = palette.swatch(.ink3)
            for fork in strip.intersectingForks {
                ctx.setStrokeColor(ink3.opacity(fork.dashed ? 0.72 : 0.85).cgColor)
                ctx.setLineDash(phase: 0, lengths: fork.dashed ? [3, 3] : [])
                ctx.beginPath()
                fork.addPath(to: ctx)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }

        guard !lane.isGhost else { return }

        // 6. Restore arcs, gaps, refused marks, end caps, waiting dots, checkpoints & #N labels
        if !lane.restoreArcs.isEmpty {
            ctx.saveGState()
            ctx.setStrokeColor(ink2.cgColor)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [1.5, 2])
            for arc in lane.restoreArcs {
                let xa = range.x(for: arc.restoreNs, width: W)
                let xb = range.x(for: arc.targetNs, width: W)
                ctx.move(to: CGPoint(x: xa, y: ry - 1))
                ctx.addCurve(
                    to: CGPoint(x: xb, y: ry - 1),
                    control1: CGPoint(x: xa, y: y0 + 6),
                    control2: CGPoint(x: xb, y: y0 + 6)
                )
            }
            ctx.strokePath()
            ctx.restoreGState()
        }

        if !gapTimes.isEmpty {
            ctx.saveGState()
            ctx.setStrokeColor(palette.swatch(.amber).cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineDash(phase: 0, lengths: [2, 2])
            for gapNs in gapTimes {
                let gx = range.x(for: gapNs, width: W).rounded() + 0.5
                ctx.move(to: CGPoint(x: gx, y: y0 + 4))
                ctx.addLine(to: CGPoint(x: gx, y: y0 + laneH - 4))
            }
            ctx.strokePath()
            ctx.restoreGState()
        }

        if !controlXs.isEmpty {
            var rects: [CGRect] = []
            var lastX: CGFloat = -.greatestFiniteMagnitude
            for cx in controlXs where cx - lastX >= 3 {
                lastX = cx
                rects.append(CGRect(x: cx.rounded(), y: y0 + railOffset + 1, width: 1, height: 3))
            }
            if !rects.isEmpty {
                ctx.setFillColor(palette.swatch(.ink3).opacity(0.7).cgColor)
                ctx.fill(rects)
            }
        }

        if !reportXs.isEmpty {
            var rects: [CGRect] = []
            var lastX: CGFloat = -.greatestFiniteMagnitude
            for rx in reportXs where rx - lastX >= 3 {
                lastX = rx
                let px = rx.rounded()
                rects.append(CGRect(x: px, y: y0 + railOffset + 2, width: 1, height: 1))
                rects.append(CGRect(x: px, y: y0 + railOffset + 4, width: 1, height: 1))
            }
            if !rects.isEmpty {
                ctx.setFillColor(ink2.opacity(0.85).cgColor)
                ctx.fill(rects)
            }
        }

        if !unreadableXs.isEmpty {
            ctx.saveGState()
            ctx.setStrokeColor(ink2.opacity(0.9).cgColor)
            ctx.setLineWidth(1)
            var lastX: CGFloat = -.greatestFiniteMagnitude
            for ux in unreadableXs where ux - lastX >= 4 {
                lastX = ux
                ctx.stroke(CGRect(x: ux.rounded() - 0.5, y: ry - 2, width: 2, height: 4))
            }
            ctx.restoreGState()
        }

        if !deniedXs.isEmpty {
            ctx.saveGState()
            ctx.setStrokeColor(palette.swatch(.carmine).cgColor)
            ctx.setLineWidth(1.5)
            var lastX: CGFloat = -.greatestFiniteMagnitude
            for dx in deniedXs where dx - lastX >= 4 {
                lastX = dx
                let rx = dx.rounded() + 0.5
                ctx.move(to: CGPoint(x: rx, y: ry - 4.5))
                ctx.addLine(to: CGPoint(x: rx, y: ry + 2.5))
            }
            ctx.strokePath()
            ctx.restoreGState()
        }

        if lane.state == .stopped {
            ctx.setStrokeColor(ink2.cgColor)
            ctx.setLineWidth(1)
            ctx.stroke(CGRect(x: railEnd.rounded() + 0.5, y: ry - 2.5, width: 5, height: 5))
        } else if lane.state == .paused {
            ctx.setFillColor(ink2.cgColor)
            ctx.fill([
                CGRect(x: railEnd.rounded() + 2, y: y0 + railOffset - 3, width: 1, height: 7),
                CGRect(x: railEnd.rounded() + 5, y: y0 + railOffset - 3, width: 1, height: 7),
            ])
        }

        if lane.waitingLinkCount + lane.heldRequestCount > 0 {
            ctx.setFillColor(palette.swatch(.amber).cgColor)
            ctx.fillEllipse(in: CGRect(x: nowX + 12 - 3, y: ry - 3, width: 6, height: 6))
        }

        for mk in lane.checkpoints {
            let sx = range.x(for: mk.createdAtNs, width: W).rounded()
            switch mk.trigger {
            case .asked:
                ctx.setFillColor(palette.swatch(.ink).cgColor)
                ctx.fill(CGRect(x: sx - 1, y: y0 + railOffset + 1, width: 2, height: 8))
            case .scheduled:
                ctx.setFillColor(ink2.cgColor)
                ctx.fill(CGRect(x: sx, y: y0 + railOffset + 1, width: 1, height: 5))
            case .beforeRestore, .beforeDrop:
                ctx.setStrokeColor(ink2.cgColor)
                ctx.setLineWidth(1)
                ctx.strokeEllipse(in: CGRect(x: sx + 0.5 - 3, y: y0 + railOffset + 5.5 - 3, width: 6, height: 6))
            }
        }

        let labelY = y0 + railOffset + 7.5
        var stemBlocks: [(a: CGFloat, b: CGFloat, id: UInt64?)] = lane.checkpoints.map { mk in
            let sx = range.x(for: mk.createdAtNs, width: W).rounded()
            let isRing = mk.trigger == .beforeRestore || mk.trigger == .beforeDrop
            return isRing ? (sx - 3, sx + 4, mk.id) : (sx - 1.5, sx + 1.5, mk.id)
        }
        for fork in strip.intersectingForks {
            if let cx = fork.crossX(atY: labelY) {
                stemBlocks.append((cx - 3.5, cx + 3.5, nil))
            }
        }
        let orderedForNumbers = lane.checkpoints.sorted { a, b in
            let pa = a.trigger == .asked ? 0 : 1
            let pb = b.trigger == .asked ? 0 : 1
            if pa != pb { return pa < pb }
            return a.createdAtNs > b.createdAtNs
        }
        var placed: [(CGFloat, CGFloat)] = []
        for mk in orderedForNumbers {
            let sx = range.x(for: mk.createdAtNs, width: W).rounded()
            let offset = numberOffset(of: mk)
            let label = OverviewLabel("#\(mk.id)", font: monoFont)
            let tw = label.width
            let candidates = strip.forkSources.contains(mk.id) ? [sx - offset - tw, sx + offset] : [sx + offset, sx - offset - tw]
            guard let r0 = candidates.first(where: { left in
                let right = left + tw
                guard left >= 2, right <= W - 2 else { return false }
                if placed.contains(where: { left < $0.1 + 6 && right > $0.0 - 6 }) { return false }
                if stemBlocks.contains(where: { $0.id != mk.id && left < $0.b + 1 && right > $0.a - 1 }) { return false }
                return true
            }) else { continue }
            placed.append((r0, r0 + tw))
            let color = mk.trigger == .asked ? ink2.cgColor : palette.swatch(.ink3).cgColor
            label.draw(x: r0, centerY: labelY, color: color, in: ctx)
        }
    }

    /// How far from the middle of a checkpoint's mark its number starts: past the ring of one taken
    /// before a restore or a drop, or past the stem of the others.
    static func numberOffset(of checkpoint: CheckpointRow) -> CGFloat {
        checkpoint.trigger == .beforeRestore || checkpoint.trigger == .beforeDrop ? 5 : 3
    }

    // MARK: - 120fps Dynamic Overlays (0 static re-raster!)

    private func layoutDynamicOverlays() {
        let W = bounds.width
        let Hh = max(bounds.height, CGFloat(model.lanes.count) * TimelineLayout.laneHeight)
        guard W > 0, Hh > 0 else { return }
        let sc = scale
        let laneH = TimelineLayout.laneHeight
        let range = model.range

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.frame = bounds

        // 1. Hover lane fill behind static image
        let activeHoverLane = pointerHoverLane ?? externalHoverLane
        if let idx = activeHoverLane, idx >= 0, idx < model.lanes.count {
            hoverLaneLayer.isHidden = false
            hoverLaneLayer.backgroundColor = palette.swatch(.e2).cgColor
            hoverLaneLayer.frame = CGRect(x: 0, y: CGFloat(idx) * laneH, width: W, height: laneH)
        } else {
            hoverLaneLayer.isHidden = true
        }

        // 2. NOW vertical hairline (`ink @ 0.35`)
        let nx = range.x(for: range.t1Ns, width: W).rounded()
        nowRuleLayer.backgroundColor = palette.swatch(.ink).opacity(0.35).cgColor
        nowRuleLayer.frame = CGRect(x: nx, y: 0, width: 1, height: Hh)

        let railOffset = DesignGeometry.OverviewTimeline.railOffset
        let markYOffset = railOffset + 5.5

        // 3. Hovered checkpoint ring (`r = 5`, `ink`, 1pt)
        if let (laneIndex, mk) = hoveredCheckpoint.flatMap(model.place) {
            let mx = range.x(for: mk.createdAtNs, width: W)
            let my = CGFloat(laneIndex) * laneH + markYOffset
            hoverRingLayer.isHidden = false
            hoverRingLayer.frame = bounds
            hoverRingLayer.contentsScale = sc
            hoverRingLayer.strokeColor = palette.swatch(.ink).cgColor
            hoverRingLayer.path = CGPath(ellipseIn: CGRect(x: mx - 5, y: my - 5, width: 10, height: 10), transform: nil)
        } else {
            hoverRingLayer.isHidden = true
        }

        // 4. Shift-click anchor ring (`r = 5.5`, `clay`, 1.5pt)
        if let (laneIdx, mk) = shiftAnchor.flatMap(model.place) {
            let mx = range.x(for: mk.createdAtNs, width: W)
            let my = CGFloat(laneIdx) * laneH + markYOffset
            shiftAnchorLayer.isHidden = false
            shiftAnchorLayer.frame = bounds
            shiftAnchorLayer.contentsScale = sc
            shiftAnchorLayer.strokeColor = palette.swatch(.clay).cgColor
            shiftAnchorLayer.path = CGPath(ellipseIn: CGRect(x: mx - 5.5, y: my - 5.5, width: 11, height: 11), transform: nil)
        } else {
            shiftAnchorLayer.isHidden = true
        }

        // 5. History Clay crosshair + hollow ring filled `e1` centered on the lane's baseline
        if let crossNs = crosshairNs {
            let cx = range.x(for: crossNs, width: W).rounded()
            crosshairLineLayer.isHidden = false
            crosshairLineLayer.backgroundColor = palette.swatch(.clay).cgColor
            crosshairLineLayer.frame = CGRect(x: cx, y: 0, width: 1, height: Hh)

            if let cid = crosshairComputer, let laneIdx = model.lanes.firstIndex(where: { $0.computerId == cid }) {
                let cy = CGFloat(laneIdx) * laneH + railOffset + 0.5
                crosshairDotLayer.isHidden = false
                crosshairDotLayer.frame = bounds
                crosshairDotLayer.contentsScale = sc
                crosshairDotLayer.fillColor = palette.swatch(.e1).cgColor
                crosshairDotLayer.strokeColor = palette.swatch(.clay).cgColor
                crosshairDotLayer.path = CGPath(ellipseIn: CGRect(x: cx + 0.5 - 3.5, y: cy - 3.5, width: 7, height: 7), transform: nil)
            } else {
                crosshairDotLayer.isHidden = true
            }
        } else {
            crosshairLineLayer.isHidden = true
            crosshairDotLayer.isHidden = true
        }

        CATransaction.commit()
    }

    // MARK: - Hit testing & direct pointer interaction

    struct HitResult: Equatable {
        let laneIndex: Int
        let lane: OverviewWorkbenchModel.Lane
        let checkpoint: CheckpointRow?
    }

    static func hitTest(point: CGPoint, model: OverviewWorkbenchModel, width: CGFloat) -> HitResult? {
        let laneH = TimelineLayout.laneHeight
        let idx = Int((point.y / laneH).rounded(.down))
        guard idx >= 0, idx < model.lanes.count else { return nil }
        let lane = model.lanes[idx]
        let y0 = CGFloat(idx) * laneH
        if !lane.isGhost, point.y - y0 >= DesignGeometry.OverviewTimeline.checkpointHitMinY {
            var best: CheckpointRow?
            var bestDist: CGFloat = 6
            for cp in lane.checkpoints {
                let d = abs(model.range.x(for: cp.createdAtNs, width: width) - point.x)
                if d <= bestDist {
                    bestDist = d
                    best = cp
                }
            }
            if let best { return HitResult(laneIndex: idx, lane: lane, checkpoint: best) }
        }
        return HitResult(laneIndex: idx, lane: lane, checkpoint: nil)
    }

    private func hitTest(at point: CGPoint) -> HitResult? {
        Self.hitTest(point: point, model: model, width: bounds.width)
    }

    private func topLeftPoint(for event: NSEvent) -> CGPoint {
        let raw = convert(event.locationInWindow, from: nil)
        return CGPoint(x: raw.x, y: bounds.height - raw.y)
    }

    override func mouseMoved(with event: NSEvent) {
        let p = topLeftPoint(for: event)
        let hit = hitTest(at: p)
        pointerHoverLane = hit?.laneIndex
        if let hit, let cp = hit.checkpoint, let cid = hit.lane.computerId {
            hoveredCheckpoint = TimelineNodeKey(lane: cid, checkpoint: cp.id)
        } else {
            hoveredCheckpoint = nil
        }
        layoutDynamicOverlays()
        onHoverLane?(hit?.laneIndex)

        if let hit {
            if !pointingHandActive {
                pointingHandActive = true
                NSCursor.pointingHand.set()
            }
            let tipX = p.x + 12
            let tipY = p.y + 38 > bounds.height ? max(4, p.y - 32) : max(4, p.y + 14)
            if let cp = hit.checkpoint {
                let desc = cp.label.flatMap { $0.isEmpty ? nil : $0 } ?? cp.trigger.title.lowercased()
                let meta = "· \(hit.lane.name) · \(WorkbenchFormat.moment(ns: cp.createdAtNs))"
                onHoverTooltip?(OverviewTooltipState(checkpointNumber: cp.id, headline: desc, meta: meta, position: CGPoint(x: tipX, y: tipY), paneWidth: bounds.width))
            } else {
                let tNs = model.range.timeNs(at: p.x, width: bounds.width)
                let meta = "· \(WorkbenchFormat.moment(ns: tNs))"
                onHoverTooltip?(OverviewTooltipState(checkpointNumber: nil, headline: hit.lane.name, meta: meta, position: CGPoint(x: tipX, y: tipY), paneWidth: bounds.width))
            }
        } else {
            resetCursor()
            onHoverTooltip?(nil)
        }
    }

    override func mouseExited(with event: NSEvent) {
        pointerHoverLane = nil
        hoveredCheckpoint = nil
        layoutDynamicOverlays()
        resetCursor()
        onHoverLane?(nil)
        onHoverTooltip?(nil)
    }

    override func mouseDown(with event: NSEvent) {
        let p = topLeftPoint(for: event)
        guard let hit = hitTest(at: p) else {
            onClickEmpty?()
            return
        }
        if let cp = hit.checkpoint, let cid = hit.lane.computerId {
            onClickCheckpoint?(cid, cp, event.modifierFlags.contains(.shift))
        } else if let cid = hit.lane.computerId {
            onClickLane?(cid)
        }
    }
}

// MARK: - Lane Alerts

/// The alerts of a computer, on its lane and in the menu bar panel: amber waits for the owner, carmine
/// was refused or is wrong. Nothing for a computer that needs nothing.
struct OverviewLaneAlerts: Equatable {
    struct Alert: Equatable, Hashable {
        let tone: AlertChip.Tone
        let text: String
    }

    let alerts: [Alert]

    /// `held` and `links` are the requests and the links that can be answered now: every link of the
    /// computer when nil.
    init(summary: FleetComputerSummary?, held: Int = 0, links: Int? = nil) {
        guard let summary else {
            alerts = []
            return
        }
        var list: [Alert] = []
        if held > 0 { list.append(Alert(tone: .amber, text: "\(held) held")) }
        let links = links ?? summary.waitingLinkCount
        if links > 0 { list.append(Alert(tone: .amber, text: links == 1 ? "1 link" : "\(links) links")) }
        if summary.recentRefusedCount > 0 {
            list.append(Alert(tone: .carmine, text: "\(summary.recentRefusedCount) refused"))
        }
        if summary.hasRecentGap {
            list.append(Alert(tone: .amber, text: "gap"))
        }
        if summary.hasVerifyFailure {
            list.append(Alert(tone: .carmine, text: "damaged"))
        }
        alerts = list
    }
}

// MARK: - Shared Timeline Layout & Time

enum TimelineLayout {
    static let narrowRail: CGFloat = DesignTokens.Layout.overviewLabelNarrowWidth
    static let wideRail: CGFloat = DesignTokens.Layout.overviewLabelWidth
    static let axisBarHeight: CGFloat = 28
    static let laneHeight: CGFloat = DesignTokens.Layout.overviewLaneHeight
    static let lineOffset: CGFloat = DesignGeometry.OverviewTimeline.railOffset
}

struct TimelineNodeKey: Hashable, Sendable {
    let lane: UInt64
    let checkpoint: UInt64
}

struct TimelineSpan: Equatable, Sendable {
    let computer: UInt64
    let span: ReceiptSpan
}

enum TimelineAxis {
    /// The nanoseconds between two times, which can be more than an `Int64` holds.
    static func span(_ from: Int64, _ to: Int64) -> Double {
        let (difference, overflow) = to.subtractingReportingOverflow(from)
        return overflow ? Double(to) - Double(from) : Double(difference)
    }
}

enum TimelineTime {
    static func ns(_ date: Date) -> Int64 {
        let value = date.timeIntervalSince1970 * 1_000_000_000
        guard value.isFinite else { return 0 }
        return Int64(max(min(value, 9.2e18), -9.2e18))
    }
}

extension CheckpointTrigger {
    var title: String {
        switch self {
        case .asked: "Asked"
        case .scheduled: "Scheduled"
        case .beforeRestore: "Before restore"
        case .beforeDrop: "Before drop"
        }
    }
}
