import Foundation
import RavineAppCore
import RavineClient

/// When the answers of a row that waits for the owner take a click. Programs in a computer decide
/// when such rows come, go and change place, and a person needs longer than that to see it: a row
/// takes clicks once it has stood where it is for `wait`, so a click lands on the row it was
/// aimed at or on none.
struct RowStanding: Equatable {
    static let wait: Duration = .milliseconds(700)

    /// Where the row was last drawn; nil before it is drawn once.
    private var place: CGFloat?
    /// Since when it stands there: from its first moment, before it is drawn once.
    private(set) var since: ContinuousClock.Instant

    init(now: ContinuousClock.Instant = .now) {
        since = now
    }

    /// Takes where the row is drawn now. Whether it was not there before.
    @discardableResult
    mutating func drawn(at y: CGFloat, now: ContinuousClock.Instant = .now) -> Bool {
        if let place, abs(place - y) < 0.5 { return false }
        place = y
        since = now
        return true
    }

    func takesClicks(now: ContinuousClock.Instant = .now) -> Bool {
        since.duration(to: now) >= Self.wait
    }
}
