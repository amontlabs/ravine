import Foundation
import Testing

@testable import RavineAppUI

/// The time axis of Overview's timeline, from checkpoint times as the engine sends them.
@Suite struct TimelineAxisTests {
    /// Two checkpoint times more than an `Int64` of nanoseconds apart, about 292 years, as a
    /// corrupt engine can send them: the axis places both, in order, and a moment between them
    /// between them, without trapping.
    @Test func timesFurtherApartThanAnInt64HoldsArePlaced() {
        let times: [Int64] = [-6_000_000_000_000_000_000, 6_000_000_000_000_000_000]
        let range = OverviewTimeRange.fit(earliestNs: times[0], latestNs: times[1], nowNs: 0)
        let first = range.x(for: times[0], width: 800), last = range.x(for: times[1], width: 800)
        let middle = range.x(for: 0, width: 800)
        #expect(first < middle && middle < last)
        #expect(TimelineAxis.span(Int64.min, Int64.max) > 0)
        #expect(TimelineAxis.span(1_000, 3_000) == 2_000)
    }

    /// Its start, its first tick and the moment under the pointer
    /// at both of its ends, and the clock text of the earliest moment there is.
    @Test func theDrawnAxisHoldsTimesFurtherApartThanAnInt64() throws {
        for (first, last): (Int64, Int64) in [(-6_000_000_000_000_000_000, 6_000_000_000_000_000_000), (.min, .max)] {
            let range = OverviewTimeRange.fit(earliestNs: first, latestNs: last, nowNs: 0)
            #expect(range.t0Ns <= first && range.t1Ns == last)
            #expect(range.timeNs(at: 0, width: 800) == range.t0Ns)
            #expect(range.timeNs(at: 800, width: 800) > last - OverviewTimeRange.hourNs)
            let step = Int64(range.tickStepMinutes(width: 800)) * OverviewTimeRange.minuteNs
            #expect(try #require(range.firstTickNs(stepNs: step)) >= range.t0Ns)
        }
        #expect(OverviewTimeRange(t0Ns: .max - 1, t1Ns: .max).firstTickNs(stepNs: OverviewTimeRange.minuteNs) == nil)
        #expect(WorkbenchFormat.clockWithMillis(ns: .min).hasSuffix(".145"))
        #expect(WorkbenchFormat.clockWithMillis(ns: -1).hasSuffix(".999"))
    }
}
