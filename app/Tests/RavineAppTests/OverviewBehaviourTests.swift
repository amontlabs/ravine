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
}
