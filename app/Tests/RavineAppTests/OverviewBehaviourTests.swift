import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// What Overview says of time, of a kind of change, and of the way between two checkpoints.
@Suite struct OverviewBehaviourTests {
    static let day: Int64 = 24 * OverviewTimeRange.hourNs

    static func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    static func ns(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0, in calendar: Calendar) -> Int64 {
        TimelineTime.ns(calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!)
    }

    // MARK: The axis

    /// However old the oldest computer is, and however narrow the window, two labels of the axis
    /// never touch.
    @Test(arguments: ["UTC", "Europe/Paris", "America/New_York", "Asia/Kolkata", "Pacific/Auckland"])
    func axisLabelsNeverOverlap(_ zone: String) {
        let calendar = Self.calendar(zone)
        let now = Self.ns(2026, 12, 22, 14, 37, in: calendar)
        let ages: [Int64] = [
            5 * OverviewTimeRange.minuteNs, OverviewTimeRange.hourNs, 9 * OverviewTimeRange.hourNs, Self.day, 3 * Self.day,
            10 * Self.day, 60 * Self.day, 200 * Self.day, 800 * Self.day, 4000 * Self.day,
        ]
        for age in ages {
            let range = OverviewTimeRange.fit(earliestNs: now - age, latestNs: now, nowNs: now)
            for width: CGFloat in [320, 700, 1400] {
                let ticks = range.ticks(width: width, calendar: calendar)
                #expect(!ticks.isEmpty || width < 400, "no tick for \(age / Self.day) days at \(width)")
                for (a, b) in zip(ticks, ticks.dropFirst()) {
                    // A character of the axis is 6 points wide.
                    let room = range.x(for: b.ns, width: width) - range.x(for: a.ns, width: width)
                    let half = CGFloat(a.text.count + b.text.count) * 3
                    #expect(room > half + 6, "\(a.text) and \(b.text), \(age / Self.day) days at \(width)")
                }
            }
        }
    }

    /// Sixty days are marked by dates, each one the start of a local day, and no two alike.
    @Test func anAxisOfWeeksNamesItsDays() throws {
        let calendar = Self.calendar("America/New_York")
        let now = Self.ns(2026, 12, 22, 14, 37, in: calendar)
        let range = OverviewTimeRange.fit(earliestNs: now - 60 * Self.day, latestNs: now, nowNs: now)
        let ticks = range.ticks(width: 900, calendar: calendar)
        #expect(ticks.map(\.text) == ["26 Oct", "2 Nov", "9 Nov", "16 Nov", "23 Nov", "30 Nov", "7 Dec", "14 Dec", "21 Dec"])
        for tick in ticks {
            let date = Date(timeIntervalSince1970: Double(tick.ns) / 1e9)
            #expect(calendar.startOfDay(for: date) == date, "\(tick.text)")
        }
    }

    /// Where the day changes the axis says which day it is, and its hours are those of the clock
    /// on the wall, the day it is set back too.
    @Test func anAxisOfHoursNamesTheDayAtMidnight() {
        let calendar = Self.calendar("America/New_York")
        let now = Self.ns(2026, 11, 2, 9, 10, in: calendar)
        let range = OverviewTimeRange.fit(earliestNs: Self.ns(2026, 10, 31, 20, in: calendar), latestNs: now, nowNs: now)
        #expect(range.ticks(width: 560, calendar: calendar).map(\.text) == ["1 Nov", "06:00", "12:00", "18:00", "2 Nov", "06:00"])
    }

    @Test func anAxisOfYearsNamesMonthsThenYears() {
        let calendar = Self.calendar("UTC")
        let now = Self.ns(2026, 12, 22, 14, 37, in: calendar)
        let two = OverviewTimeRange.fit(earliestNs: Self.ns(2025, 2, 10, in: calendar), latestNs: now, nowNs: now)
        #expect(two.ticks(width: 700, calendar: calendar).map(\.text) == ["Apr", "Jul", "Oct", "Jan 2026", "Apr", "Jul", "Oct"])
        let ten = OverviewTimeRange.fit(earliestNs: Self.ns(2016, 6, 1, in: calendar), latestNs: now, nowNs: now)
        #expect(ten.ticks(width: 500, calendar: calendar).map(\.text) == ["2018", "2020", "2022", "2024", "2026"])
    }

    /// Whenever the clock is put forward or back, by an hour or by half of one, the marks go on to
    /// the end of the axis, each at the time of the wall it says.
    @Test(arguments: [
        ("Europe/Paris", 3, 29), ("Europe/Paris", 10, 25), ("America/New_York", 3, 8), ("America/New_York", 11, 1),
        ("Australia/Lord_Howe", 10, 4), ("Australia/Lord_Howe", 4, 5),
    ])
    func theAxisGoesOnPastAChangeOfTheClock(_ zone: String, _ month: Int, _ day: Int) {
        let calendar = Self.calendar(zone)
        let start = Self.ns(2026, month, day - 1, 19, in: calendar)
        for hours: Int64 in [6, 10, 14, 18, 20, 26, 40, 60, 90] {
            for width: CGFloat in [500, 1000] {
                let range = OverviewTimeRange(t0Ns: start, t1Ns: start + hours * OverviewTimeRange.hourNs)
                let ticks = range.ticks(width: width, calendar: calendar)
                let what = "\(zone) \(day)/\(month), \(hours) h at \(width): \(ticks.map(\.text))"
                let gaps = zip(ticks, ticks.dropFirst()).map { $1.ns - $0.ns }
                let step = gaps.sorted()[gaps.count / 2]
                // One mark is passed over at most.
                #expect(gaps.allSatisfy { $0 <= 2 * step }, "\(what)")
                #expect(range.t1Ns - (ticks.last?.ns ?? 0) <= 2 * step, "\(what)")
                for tick in ticks {
                    let at = Date(timeIntervalSince1970: Double(tick.ns) / 1e9)
                    let clock = calendar.dateComponents([.hour, .minute], from: at)
                    let midnight = calendar.startOfDay(for: at) == at
                    #expect(tick.text == (midnight ? "\(calendar.component(.day, from: at)) \(WorkbenchFormat.month(calendar.component(.month, from: at)))"
                        : String(format: "%02d:%02d", clock.hour!, clock.minute!)), "\(what)")
                    if step >= OverviewTimeRange.hourNs { #expect(clock.minute == 0, "\(what)") }
                }
            }
        }
        // Two-hour marks: the hour skipped in spring has none, and the next one follows.
        let night = OverviewTimeRange(t0Ns: start, t1Ns: start + 20 * OverviewTimeRange.hourNs).ticks(width: 1000, calendar: calendar)
        #expect(night.prefix(3).map(\.text) == ["20:00", "22:00", "\(day) \(WorkbenchFormat.month(month))"])
        #expect(night.contains { $0.text == "04:00" } && night.contains { $0.text == "14:00" })
    }

    /// The axis and every date beside it are Gregorian, whatever calendar the Mac is set to: their
    /// months have Gregorian names.
    @Test(arguments: [Calendar.Identifier.hebrew, .islamicUmmAlQura, .persian, .japanese, .buddhist])
    func everyDateIsOfOneCalendar(_ identifier: Calendar.Identifier) {
        var mac = Calendar(identifier: identifier)
        mac.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        let calendar = WorkbenchFormat.calendar(mac)
        #expect(calendar.identifier == .gregorian && calendar.timeZone == mac.timeZone)
        let gregorian = Self.calendar("Pacific/Auckland")
        let range = OverviewTimeRange(t0Ns: Self.ns(2026, 10, 20, in: gregorian), t1Ns: Self.ns(2026, 12, 19, in: gregorian))
        #expect(range.ticks(width: 1200, calendar: calendar) == range.ticks(width: 1200, calendar: gregorian))
        #expect(range.ticks(width: 1200, calendar: calendar).first?.text == "26 Oct")
    }

    // MARK: Dates

    @Test func aDaySaysItsYearInAnotherYear() {
        let calendar = WorkbenchFormat.calendar()
        let now = Self.ns(2026, 12, 22, 14, 37, in: calendar)
        let then = Self.ns(2026, 12, 4, 9, 5, in: calendar), before = Self.ns(2025, 12, 4, 9, 5, in: calendar)
        #expect(WorkbenchFormat.date(ns: then, nowNs: now) == "4 Dec")
        #expect(WorkbenchFormat.date(ns: before, nowNs: now) == "Dec 2025")
        #expect(WorkbenchFormat.fullMoment(ns: then) == "4 Dec 2026 09:05:00")
    }

    /// A moment of another day says its day, and one of another year its year.
    @Test func aMomentOfAnotherDaySaysItsDay() {
        let calendar = Calendar.current
        let now = Self.ns(2026, 12, 22, 14, 37, in: calendar)
        #expect(WorkbenchFormat.moment(ns: Self.ns(2026, 12, 22, 9, 5, in: calendar), nowNs: now) == "09:05:00")
        #expect(WorkbenchFormat.moment(ns: Self.ns(2026, 12, 21, 23, 59, in: calendar), nowNs: now) == "21 Dec 23:59:00")
        #expect(WorkbenchFormat.moment(ns: Self.ns(2025, 12, 22, 14, 37, in: calendar), nowNs: now) == "22 Dec 2025 14:37:00")
        #expect(WorkbenchFormat.moment(ns: Self.ns(2026, 12, 21, 23, 59, in: calendar), nowNs: now, seconds: false) == "21 Dec 23:59")
    }

    /// The tooltip of a checkpoint with a long name, near the right edge, stays whole in the lanes.
    @MainActor @Test func aWideTooltipStaysInsideTheLanes() throws {
        typealias Canvases = AppKitCanvasesTests
        let long = Canvases.checkpoint(7, at: 290 * Canvases.second, label: String(repeating: "long name ", count: 6))
        let lanes = Canvases.Lanes(.dark, OverviewWorkbenchModel(
            lanes: [Canvases.Lanes.lane(1, "web", checkpoints: [long])], range: OverviewTimeRange(t0Ns: 0, t1Ns: 300 * Canvases.second)))
        lanes.move(to: CGPoint(x: lanes.x(290), y: 38))
        let wide = try #require(lanes.tooltip)
        #expect(wide.width > 300 && abs(wide.maxX - 596) <= 1)
        lanes.move(to: CGPoint(x: lanes.x(20), y: 10))
        #expect(try #require(lanes.tooltip).minX == (lanes.x(20) + 12).rounded(), "one with room stands beside the pointer")
        lanes.canvas.setFrameSize(NSSize(width: 200, height: 144))
        lanes.move(to: CGPoint(x: lanes.x(290), y: 38))
        #expect(try #require(lanes.tooltip).minX == 4, "wider than the lanes: its start shows")
    }

    // MARK: Kinds of change

    static func entry(
        _ title: String, _ category: HistoryCategory = .boundary, id: String = "h1:1", computer: UInt64? = 1
    ) -> HistoryEntry {
        HistoryEntry(
            id: id, eventSeq: 1, time: nil, computer: computer, category: category, title: title, kind: .fact,
            source: .record(lineSeq: 1, of: nil), revert: nil)
    }

    /// A host, a computer or a rule named like a kind of change is not filed under it.
    @Test func aNameNeverDecidesTheKindOfAChange() {
        for title in [
            "Allowed api.linkedin.com on web", "Revoked secrets.example.com on web", "Allowed example.com on secret-lab",
            "Added a rule that denies GET /links on api.example.com on web", "Opened port 3000 of linker",
            "Set the network of uplink to open",
        ] {
            #expect(HistoryDisplayKind.of(Self.entry(title)) == .network, "\(title)")
        }
        for title in [
            "Added secret link", "Deleted secret link", "Gave secret GH to web as GH_TOKEN", "Took secret GH back from web",
        ] {
            #expect(HistoryDisplayKind.of(Self.entry(title)) == .secret, "\(title)")
        }
        for title in ["Approved a browser sign-in link", "Denied a browser sign-in link"] {
            #expect(HistoryDisplayKind.of(Self.entry(title)) == .link, "\(title)")
        }
    }

    // MARK: Checkpoints

    /// Stepping to a checkpoint picks the moment it was taken, not the later restore to it, nor
    /// the checkpoint of the same number of an earlier history.
    @Test func steppingToACheckpointPicksTheMomentItWasTaken() {
        let stop = OverviewCheckpointStep.Stop(computer: 1, checkpoint: 5, ns: 100)
        let history = [
            Self.entry("Restored web to checkpoint #5", .restore, id: "h2:9"),
            Self.entry("Checkpoint #5 of web", .checkpoint, id: "h2:7"),
            Self.entry("Checkpoint #5 of web", .checkpoint, id: "h1:7"),
        ]
        #expect(OverviewCheckpointStep.entry(for: stop, in: history, current: "h2")?.id == "h2:7")
        #expect(OverviewCheckpointStep.entry(for: stop, in: [history[0], history[2]], current: "h2") == nil)
    }

    /// The arrow keys go on from the checkpoint they stopped at, whatever was taken or dropped
    /// since on either side of it.
    @Test func steppingGoesOnFromTheCheckpointItStoppedAt() {
        func stop(_ checkpoint: UInt64) -> OverviewCheckpointStep.Stop { .init(computer: 1, checkpoint: checkpoint, ns: Int64(checkpoint)) }
        let all = [3, 1, 4, 2].map(stop)
        #expect(OverviewCheckpointStep.next(from: nil, delta: 1, in: all) == stop(1))
        #expect(OverviewCheckpointStep.next(from: nil, delta: -1, in: all) == stop(4))
        #expect(OverviewCheckpointStep.next(from: stop(4), delta: 1, in: all) == stop(4))
        let without1 = [2, 3, 4].map(stop)
        #expect(OverviewCheckpointStep.next(from: stop(3), delta: 1, in: without1) == stop(4))
        #expect(OverviewCheckpointStep.next(from: stop(3), delta: -1, in: [2, 4].map(stop)) == stop(2))
        #expect(OverviewCheckpointStep.next(from: stop(3), delta: 1, in: [2, 4].map(stop)) == stop(4))
        #expect(OverviewCheckpointStep.next(from: stop(3), delta: 1, in: []) == nil)
    }

    /// The ring under the pointer follows its checkpoint when a computer above goes away, and goes
    /// with it.
    @Test func aCheckpointIsPlacedInTheLaneItHasNow() {
        func lane(_ id: UInt64, _ checkpoints: [UInt64]) -> OverviewWorkbenchModel.Lane {
            .init(
                id: "c-\(id)", computerId: id, name: "c\(id)", state: .running, isGhost: false, ghostSubtitle: nil,
                startNs: 0, endNs: 10_000, parentComputerId: nil, parentCheckpointId: nil, waitingLinkCount: 0,
                checkpoints: checkpoints.map { id in
                    Wire.decode(CheckpointRow.self, [
                        "id": id, "created_at_ns": Int64(id), "trigger": "asked", "label": NSNull(), "parent": NSNull(),
                    ])
                }, restoreArcs: [], grainVersion: 0)
        }
        let range = OverviewTimeRange(t0Ns: 0, t1Ns: 10_000)
        let key = TimelineNodeKey(lane: 2, checkpoint: 7)
        #expect(OverviewWorkbenchModel(lanes: [lane(1, [3]), lane(2, [7])], range: range).place(key)?.lane == 1)
        #expect(OverviewWorkbenchModel(lanes: [lane(2, [7])], range: range).place(key)?.lane == 0)
        #expect(OverviewWorkbenchModel(lanes: [lane(2, [])], range: range).place(key) == nil)
    }

    // MARK: Waiting

    /// What waits for you on a computer is its held requests and its links.
    @MainActor
    @Test func aLaneSaysTheRequestsItHolds() {
        func summary(links: Int) -> FleetComputerSummary {
            FleetComputerSummary(
                id: 1, name: "web", state: .running, networkMode: .limited, sshAlias: nil, waitingLinkCount: links,
                recentRefusedCount: 0, hasRecentGap: false, hasVerifyFailure: false)
        }
        #expect(OverviewLaneAlerts(summary: summary(links: 0), held: 2).alerts.map(\.text) == ["2 held"])
        #expect(OverviewLaneAlerts(summary: summary(links: 1), held: 1).alerts.map(\.text) == ["1 held", "1 link"])
        #expect(OverviewLaneAlerts(summary: summary(links: 0), held: 0).alerts.isEmpty)

        func ask(_ computer: UInt64, _ line: Int, _ status: String) -> AskLineRow {
            Wire.decode(AskLineRow.self, [
                "computer": computer, "fingerprint": String(repeating: "a", count: 64), "line": line, "host": "api.example.com",
                "port": 0, "method": "GET", "path": "/a", "body_sha256": NSNull(), "rule_version": 1, "status": status,
                "answer": NSNull(), "copies": 1, "revision": 1, "rule": "", "tool": "", "service": 0,
            ])
        }
        #expect([ask(1, 1, "held"), ask(1, 2, "held"), ask(1, 3, "not_answered"), ask(2, 1, "held")].heldByComputer == [1: 2, 2: 1])
    }

    // MARK: Restoring

    /// ⌘↩ answers a question only while it can be seen: else it brings its row into sight, whether the
    /// search hid it, History is folded or it was scrolled away, and restores nothing.
    @Test func aRestoreIsConfirmedOnlyWhileItsRowIsSeen() {
        let revert = HistoryRevertAction(history: "h1", call: .restoreCheckpoint(computer: 1, checkpoint: 5))
        let asked = HistoryEntry(
            id: "h1:7", eventSeq: 7, time: nil, computer: 1, category: .checkpoint, title: "Checkpoint #5 of web",
            kind: .fact, source: .record(lineSeq: 7, of: nil), revert: revert)
        let other = Self.entry("Allowed example.com on web", id: "h1:8")
        let all = [other, asked]
        #expect(OverviewInlineRestore.answer("h1:7", in: all, shown: all, seen: "h1:7") == .restore(computer: 1, checkpoint: 5, revert))
        #expect(OverviewInlineRestore.answer("h1:7", in: all, shown: all, seen: nil) == .bringIntoSight("h1:7"), "scrolled away")
        #expect(OverviewInlineRestore.answer("h1:7", in: all, shown: [other], seen: "h1:7") == .bringIntoSight("h1:7"), "hidden by the search")
        #expect(OverviewInlineRestore.answer("h1:7", in: [other], shown: [other], seen: nil) == .nothing, "no longer in History")
        #expect(OverviewInlineRestore.answer("h1:8", in: all, shown: all, seen: "h1:8") == .nothing)
        #expect(OverviewInlineRestore.answer(nil, in: all, shown: all, seen: nil) == .nothing)
    }

    /// The bar of History is as wide as its pane, however many filters are picked.
    @MainActor
    @Test func theHistoryBarIsNoWiderThanItsPane() async throws {
        let h = Harness()
        try await h.start()
        var computers: Set<UInt64> = []
        for n in 1...4 { computers.insert(try await h.setUpComputer("a-computer-with-a-long-name-\(n)")) }
        for (kinds, picked) in [([], []), ([.network], []), (Set(HistoryDisplayKind.allCases), computers)] as [(Set<HistoryDisplayKind>, Set<UInt64>)] {
            (h.store.historyDisplayKinds, h.store.historyComputers) = (kinds, picked)
            for width in [691.0, 440, 1_260] {
                let pane = HistoryPane(store: h.store, shell: ShellState()), hosted = HostedView(pane, width: width, height: 320)
                await hosted.settle(for: 2)
                #expect(pane.filter.title == (kinds.isEmpty ? "Filter" : "Filter · \(kinds.count + picked.count)"))
                #expect(pane.search.frame.width >= 120)
                let bar = try #require(pane.search.superview?.superview)
                for view in hosted.seen where view.isDescendant(of: bar) {
                    let place = view.convert(view.bounds, to: pane)
                    #expect(place.maxX <= width && place.minX >= 0, "\(type(of: view)) with \(kinds.count) filters in \(width)")
                }
                hosted.close()
            }
        }
        await h.stop()
    }

    /// The question a row asked before a restore is answered once the restore is done: it does not come back
    /// when the row can offer the restore again.
    @MainActor
    @Test func aRestoreThatIsDoneIsNotAskedAgain() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        h.engine.autoFinish = true
        for _ in 0..<2 {
            // The second is refused while the first is under way.
            await h.store.submitAnswered(.createCheckpoint(computer: c))
            try await h.converge("a checkpoint")
            try await h.eventually("the computer is free") { h.store.actions.underWay.isEmpty }
        }
        _ = await h.store.loadCheckpoints(computer: c)
        let taken = try #require(h.store.checkpointsByComputer[c]?.value?.map(\.id))
        try #require(taken.count == 2)
        let first = try #require(taken.min())
        let hosted = HostedView(
            OverviewView(store: h.store, shell: ShellState(), defaults: try #require(UserDefaults(suiteName: "overview-\(UUID().uuidString)"))),
            width: 1_100, height: 760)
        await hosted.settle { hosted.reads("Restore #\(first)…") }
        let question = "Restore web to #\(first)?"
        #expect(hosted.press("Restore #\(first)…"))
        await hosted.settle { hosted.reads(question) }
        #expect(hosted.reads(question))
        h.engine.autoFinish = false
        #expect(hosted.press("Restore"))
        try await h.eventually("the restore runs") { h.store.projection?.computer(c)?.op != nil }
        await hosted.settle { !hosted.reads(question) }
        #expect(!hosted.reads(question), "the row offers none while it runs")
        h.engine.finishAll()
        try await h.converge("restored")
        await hosted.settle(for: 6)
        h.engine.autoFinish = true
        await h.store.submitAnswered(.createCheckpoint(computer: c))
        try await h.converge("another checkpoint")
        await hosted.settle { hosted.reads("Restore #\(first)…") }
        #expect(hosted.reads("Restore #\(first)…"), "the row can offer it again")
        #expect(!hosted.reads(question))
        hosted.close()
        await h.stop()
    }

    // MARK: Opening

    /// Each record numbers its lines apart: an entry whose line is held of the engine's own record alone opens
    /// its computer with no line picked, never another line that has its number there.
    @MainActor @Test func anEntryOpensALineOfItsComputersOwnRecordOnly() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        let history = h.engine.history
        func entry(in computer: UInt64?) throws -> HistoryEntry {
            let line = Wire.recordLine(
                seq: 14_050, history: history, eventSeq: 900, computer: computer, timeNs: 1_764_000_000_000_000_000,
                kind: "host_allowed", fields: ["computer_id": c, "host": "api.github.com"])
            return try #require(HistoryBuilder.build(
                recordItems: HistoryBuilder.recordItems([line]), liveEvents: [], projection: nil, names: [c: "web"]).first)
        }
        let shell = ShellState()
        HistoryRowOpen.open(try entry(in: nil), in: h.store, shell: shell)
        #expect(h.store.activeView == .computer(c) && h.store.lens(of: c) == .record)
        #expect(shell.pendingRecordNavigation == nil)
        HistoryRowOpen.open(try entry(in: c), in: h.store, shell: shell)
        #expect(shell.pendingRecordNavigation?.action == .jump(14_050))
        await h.stop()
    }

    // MARK: The way

    /// The Mac's clock went back between #1 and #2: #1 is still on the way to #2.
    @Test func theWayBetweenCheckpointsIsTheirParentsNotTheirClock() {
        func checkpoint(_ id: UInt64, at ns: Int64, parent: UInt64?) -> CheckpointRow {
            Wire.decode(CheckpointRow.self, [
                "id": id, "created_at_ns": ns, "trigger": "asked", "label": NSNull(), "parent": Wire.null(parent),
            ])
        }
        let lane = OverviewWorkbenchModel.Lane(
            id: "c-1", computerId: 1, name: "web", state: .running, isGhost: false, ghostSubtitle: nil,
            startNs: 0, endNs: 10_000, parentComputerId: nil, parentCheckpointId: nil, waitingLinkCount: 0,
            checkpoints: [checkpoint(1, at: 5_000, parent: nil), checkpoint(2, at: 1_000, parent: 1)],
            restoreArcs: [], grainVersion: 0)
        let model = OverviewWorkbenchModel(lanes: [lane], range: OverviewTimeRange(t0Ns: 0, t1Ns: 10_000))
        let a = TimelineNodeKey(lane: 1, checkpoint: 1), b = TimelineNodeKey(lane: 1, checkpoint: 2)
        let span = TimelineSpan(computer: 1, span: ReceiptSpan(from: 1, to: 2))
        #expect(model.causalSpan(between: a, and: b) == span)
        #expect(model.causalSpan(between: b, and: a) == span)
    }

    /// `last` was forked at #3 of `mid`, forked at #2 of `main` and dropped since: whether #1 is on the way
    /// to #4 is not the app's to deny. Between checkpoints of computers that are all there, it is.
    @Test func theWayThroughADroppedComputerIsTheEnginesToSay() {
        func checkpoint(_ id: UInt64, parent: UInt64?) -> CheckpointRow {
            Wire.decode(CheckpointRow.self, [
                "id": id, "created_at_ns": Int64(id) * 1_000, "trigger": "asked", "label": NSNull(), "parent": Wire.null(parent),
            ])
        }
        func lane(_ id: UInt64, from parent: (UInt64, UInt64)?, _ checkpoints: [CheckpointRow]) -> OverviewWorkbenchModel.Lane {
            OverviewWorkbenchModel.Lane(
                id: "c-\(id)", computerId: id, name: "c\(id)", state: .running, isGhost: false, ghostSubtitle: nil,
                startNs: 0, endNs: 10_000, parentComputerId: parent?.0, parentCheckpointId: parent?.1, waitingLinkCount: 0,
                checkpoints: checkpoints, restoreArcs: [], grainVersion: 0)
        }
        let model = OverviewWorkbenchModel(
            lanes: [lane(1, from: nil, [checkpoint(1, parent: nil), checkpoint(2, parent: 1)]), lane(3, from: (2, 3), [checkpoint(4, parent: 3)]),
                    lane(5, from: nil, [checkpoint(6, parent: nil)])],
            range: OverviewTimeRange(t0Ns: 0, t1Ns: 10_000))
        func span(_ a: (UInt64, UInt64), _ b: (UInt64, UInt64)) -> TimelineSpan? {
            model.causalSpan(between: TimelineNodeKey(lane: a.0, checkpoint: a.1), and: TimelineNodeKey(lane: b.0, checkpoint: b.1))
        }
        let asked = TimelineSpan(computer: 3, span: ReceiptSpan(from: 1, to: 4))
        #expect(span((1, 1), (3, 4)) == asked && span((3, 4), (1, 1)) == asked)
        #expect(span((1, 2), (5, 6)) == nil, "both were set up from nothing")

        let way = ReceiptWay(.init(id: 3, forkedAt: 3, checkpoints: [checkpoint(4, parent: 3)]), ancestors: [])
        #expect(way.isOnTheWay(1, to: 4) == nil && way.isOnTheWay(3, to: 4) == true)
        let known = ReceiptWay(.init(id: 5, forkedAt: nil, checkpoints: [checkpoint(6, parent: nil)]), ancestors: [])
        #expect(known.isOnTheWay(1, to: 6) == false)
    }
}
