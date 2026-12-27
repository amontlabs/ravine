import CoreGraphics
import Foundation
import RavineAppCore
import RavineClient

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
        bridge: PresenterBridge,
        window: WindowState,
        nowNs: Int64,
        host: HostID? = nil,
        restoreArcCache: OverviewRestoreArcCache = OverviewRestoreArcCache()
    ) -> OverviewWorkbenchModel {
        let resolvedHost = host ?? bridge.shownHost ?? window.host
        guard let projection = bridge.projection else {
            return OverviewWorkbenchModel(lanes: [], range: OverviewTimeRange.fit(earliestNs: nil, latestNs: nil, nowNs: nowNs))
        }

        let byId = Dictionary(projection.computers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let summary = bridge.host(resolvedHost)?.summary ?? bridge.fleetSummary
        let summaryById = Dictionary(summary.computers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let orderedRows = window.peerComputers(in: projection)
        let presentIds = Set(orderedRows.map(\.id))
        restoreArcCache.keep(only: presentIds)

        // Gather checkpoints & timestamps per computer first so we can sort tree siblings by start time.
        var checkpointsByComputer: [UInt64: [CheckpointRow]] = [:]
        var allCheckpointsById: [UInt64: CheckpointRow] = [:]
        let held = bridge.heldRequests(on: resolvedHost)
        var metaByComputer: [UInt64: PresenterFeedMeta] = [:]
        var startByComputer: [UInt64: Int64] = [:]
        var endByComputer: [UInt64: Int64] = [:]

        for row in orderedRows {
            let meta = try? bridge.feedMeta(computer: row.id, on: resolvedHost)
            if let meta { metaByComputer[row.id] = meta }
            let cps = ((try? bridge.kept(.checkpoints(computer: row.id), on: resolvedHost).value) ?? [])
                .sorted { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }
            checkpointsByComputer[row.id] = cps
            for cp in cps { allCheckpointsById[cp.id] = cp }

            var firstLineNs = meta?.firstNs
            var lastLineNs: Int64?
            if let meta, meta.lines > 0 || meta.lastSeq != nil {
                if let newest = try? bridge.recordRows(PresenterRecordWindow(computer: row.id, count: 1), on: resolvedHost).rows.first,
                   case .line(let line) = newest.entry
                {
                    lastLineNs = line.timeNs
                }
                if firstLineNs == nil {
                    if meta.lines <= 1 {
                        firstLineNs = lastLineNs
                    } else if let oldest = try? bridge.recordRows(
                        PresenterRecordWindow(computer: row.id, first: UInt32(meta.lines - 1), count: 1),
                        on: resolvedHost
                    ).rows.first,
                        case .line(let line) = oldest.entry
                    {
                        firstLineNs = line.timeNs
                    }
                }
            }
            let firstCpNs = cps.first?.createdAtNs
            let lastCpNs = cps.last?.createdAtNs

            // What the app lets go of a long record does not move the start of its computer.
            let candidatesStart = [firstLineNs, firstCpNs].compactMap { $0 }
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
            let meta = metaByComputer[id]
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

            let arcs = restoreArcCache.arcs(
                for: id, in: bridge, on: resolvedHost, meta: meta, allCheckpointsById: allCheckpointsById)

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
                grainVersion: meta?.grainVersion ?? 0
            ))
        }

        // Append ghost lanes for in-flight setups and forks whose computer has not landed yet.
        for action in bridge.actions.underWay {
            guard let intent = action.intent else { continue }
            let acceptedComputer: UInt64? = switch action.phase {
            case .waitingOp(let op, let accepted, _):
                accepted.computer
                    ?? projection.operation(op)?.computer
                    ?? projection.computers.first(where: { $0.op == op })?.id
            case .waitingState(let accepted, _):
                accepted.computer
            case .sending, .unknownOutcome:
                nil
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
                let sourceName = bridge.computerName(source, on: resolvedHost) ?? "#\(source)"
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

/// The restores each computer's record holds, read from its control lines once per `logVersion`, so
/// `OverviewWorkbenchModel.build` decodes no line on unrelated updates.
@MainActor
final class OverviewRestoreArcCache {
    private struct Restore {
        let timeNs: Int64
        let checkpoint: UInt64
    }

    private struct CacheKey: Equatable {
        let bridge: ObjectIdentifier
        let host: HostID?
        let logVersion: UInt64
        let lines: Int
    }

    private var cache: [UInt64: (key: CacheKey, restores: [Restore])] = [:]

    /// The restores of `computerId`, each to its checkpoint; one to a checkpoint not known is left out.
    func arcs(
        for computerId: UInt64,
        in bridge: PresenterBridge,
        on host: HostID? = nil,
        meta: PresenterFeedMeta? = nil,
        allCheckpointsById: [UInt64: CheckpointRow]
    ) -> [OverviewWorkbenchModel.RestoreArc] {
        restores(of: computerId, in: bridge, on: host, meta: meta).compactMap { restore in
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

    private func restores(
        of computerId: UInt64,
        in bridge: PresenterBridge,
        on host: HostID?,
        meta: PresenterFeedMeta?
    ) -> [Restore] {
        guard let resolvedMeta = meta ?? (try? bridge.feedMeta(computer: computerId, on: host)) else { return [] }
        let key = CacheKey(
            bridge: ObjectIdentifier(bridge), host: host,
            logVersion: resolvedMeta.logVersion, lines: resolvedMeta.lines)
        if let hit = cache[computerId], hit.key == key { return hit.restores }
        guard let page = try? bridge.recordRows(
            PresenterRecordWindow(
                computer: computerId,
                filter: PresenterRecordFilter(kinds: [.control], shows: .facts),
                count: 10_000),
            on: host)
        else {
            return []
        }
        let restores = page.rows.reversed().compactMap { row -> Restore? in
            guard case .line(let line) = row.entry,
                  case .engineEvent = line.source,
                  line.kind == .event(.computerCheckpoint),
                  case .computerCheckpoint(let event) = try? line.engineEvent(),
                  !event.taken
            else { return nil }
            return Restore(timeNs: line.timeNs, checkpoint: event.checkpoint)
        }
        cache[computerId] = (key, restores)
        return restores
    }
}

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

/// The alerts of a computer, on its lane and in the menu bar panel: amber waits for the owner, carmine
/// was refused or is wrong. Nothing for a computer that needs nothing.
struct OverviewLaneAlerts: Equatable {
    struct Alert: Equatable, Hashable {
        let tone: OpticalBadge.Tone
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
        if held > 0 { list.append(Alert(tone: .attention, text: "\(held) held")) }
        let links = links ?? summary.waitingLinkCount
        if links > 0 { list.append(Alert(tone: .attention, text: links == 1 ? "1 link" : "\(links) links")) }
        if summary.recentRefusedCount > 0 {
            list.append(Alert(tone: .alert, text: "\(summary.recentRefusedCount) refused"))
        }
        if summary.hasRecentGap {
            list.append(Alert(tone: .attention, text: "gap"))
        }
        if summary.hasVerifyFailure {
            list.append(Alert(tone: .alert, text: "damaged"))
        }
        alerts = list
    }
}

enum TimelineLayout {
    static let narrowRail: CGFloat = DesignTokens.Layout.overviewLabelNarrowWidth
    static let wideRail: CGFloat = DesignTokens.Layout.overviewLabelWidth
    static let axisBarHeight: CGFloat = 28
    static let laneHeight: CGFloat = DesignTokens.Layout.overviewLaneHeight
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
