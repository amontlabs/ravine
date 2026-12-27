import AppKit
import RavineAppCore
import RavineClient

/// Which button each click of a quick series belongs to. A click may take its button away, as when a
/// row is removed, and bring another under the pointer: the next click of the series was meant for
/// the first, so the other does not take it. One button takes every click of a series on itself.
struct ClickSeries {
    /// The last click of the series, its place in it and when it was made, and the button that took the
    /// first of them.
    private var last: (owner: UUID, count: Int, at: TimeInterval)?

    /// Whether the button `owner` takes click `count` of a series, made at `at` in the time of events.
    mutating func takes(count: Int, at time: TimeInterval, interval: TimeInterval, by owner: UUID) -> Bool {
        if let last, last.owner != owner, count > last.count, time > last.at, time - last.at <= interval {
            self.last = (last.owner, count, time)
            return false
        }
        last = (owner, count, time)
        return true
    }

    @MainActor private static var shared = ClickSeries()

    /// `takes` for the event being handled. Anything but a click of the mouse, a key or VoiceOver among
    /// them, acts on what it is on.
    @MainActor static func takesEvent(by owner: UUID) -> Bool {
        guard let event = CurrentEvent.read(), event.type == .leftMouseUp || event.type == .leftMouseDown else { return true }
        // The next click of a series starts within the interval, and ends when the button is let go.
        return shared.takes(
            count: event.clickCount, at: event.timestamp, interval: 2 * NSEvent.doubleClickInterval, by: owner)
    }
}
