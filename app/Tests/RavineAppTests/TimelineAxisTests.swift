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
        let axis = TimelineAxis(times: times, viewportWidth: 800)
        #expect(axis.positions.count == 2)
        #expect(axis.positions[0] < axis.positions[1])
        let middle = axis.x(0, endX: axis.width)
        #expect(middle > axis.positions[0] && middle < axis.positions[1])
        #expect(TimelineAxis.span(Int64.min, Int64.max) > 0)
        #expect(TimelineAxis.span(1_000, 3_000) == 2_000)
    }

    /// The same times on the axis the app draws, its first tick and the moment under the pointer
    /// at both of its ends, and the clock text of the earliest moment there is.
    @Test func theDrawnAxisHoldsTimesFurtherApartThanAnInt64() throws {
        for (first, last): (Int64, Int64) in [(-6_000_000_000_000_000_000, 6_000_000_000_000_000_000), (.min, .max)] {
            let range = OverviewTimeRange.fit(earliestNs: first, latestNs: last, nowNs: 0)
            #expect(range.t0Ns <= first && range.t1Ns == last)
            #expect(range.x(for: first, width: 800) < range.x(for: 0, width: 800))
            #expect(range.x(for: 0, width: 800) < range.x(for: last, width: 800))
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
