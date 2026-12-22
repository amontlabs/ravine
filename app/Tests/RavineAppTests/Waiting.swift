import Testing

struct TimedOut: Error, CustomStringConvertible {
    let description: String
}

/// Whether `condition` came to hold within `timeout` of time in which this test could run: true
/// as soon as it holds, false once the time is spent.
///
/// Synchronous `@MainActor` sibling tests can fill the main actor's queue (on 3-vCPU CI runners
/// above all), so one `step` can stall for seconds before the work waited on gets a turn: a
/// stalled turn counts as `step` alone, and `timeout * 8`, at least a minute, bounds the whole.
/// Past either bound the turns already queued still run before the answer is false. `pause`
/// waits out one turn; it may return early, on a change.
@MainActor
func poll(
    timeout: Duration, step: Duration,
    pause: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    _ condition: () -> Bool
) async throws -> Bool {
    let clock = ContinuousClock()
    let wallDeadline = clock.now + max(timeout * 8, .seconds(60))
    var activeElapsed: Duration = .zero
    var postDeadlineYields = 0
    while !condition() {
        if activeElapsed >= timeout || clock.now >= wallDeadline {
            if postDeadlineYields == 32 { return false }
            postDeadlineYields += 1
            await Task.yield()
            continue
        }
        let remaining = timeout - activeElapsed
        let turn = remaining < step ? max(remaining, .microseconds(100)) : step
        let before = clock.now
        try await pause(turn)
        let waited = clock.now - before
        activeElapsed += waited > max(turn * 10, .milliseconds(250)) ? turn : waited
        try Task.checkCancellation()
    }
    return true
}

/// As `poll`, and throws `TimedOut` with `what` when `condition` never held.
@MainActor
func waitUntil(
    _ what: String, timeout: Duration = .seconds(10), step: Duration = .milliseconds(5),
    _ condition: () -> Bool
) async throws {
    if try await !poll(timeout: timeout, step: step, condition) { throw TimedOut(description: what) }
}

@Suite @MainActor struct WaitingTests {
    /// A wait on what never comes ends, and fails the test that made it.
    @Test func aWaitForWhatNeverComesFails() async throws {
        #expect(try await !poll(timeout: .milliseconds(10), step: .milliseconds(2)) { false })
        await #expect(throws: TimedOut.self) {
            try await waitUntil("what never comes", timeout: .milliseconds(10)) { false }
        }
    }
}
