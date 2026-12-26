import RavineClient
import Testing

@testable import RavineAppCore

// The rules of one read entry, as the protocol model of the reads states them, checked
// on `LoadState` alone: one read under way and one asked after it (`OneLiveReadPerKey`), only
// the answer of the read under way kept (`NoOlderAnswerKept`), a whole read never undone by a
// read asked after it (`FullReadNeverUndone`), and every read dropped named so its waiters are
// told (`EveryAskSettles`).
struct LoadStateTests {
    /// Gives numbers in order.
    final class Numbers {
        var last: UInt64 = 0
        func next() -> ReadNumber {
            last += 1
            return ReadNumber(value: last)
        }
    }

    @Test func asksWhileAReadIsUnderWayJoinOneReadAfterIt() {
        let numbers = Numbers()
        var state = LoadState<Int>()
        let first = state.ask(full: false, number: numbers.next)
        #expect(first == .start(ReadNumber(value: 1), full: false))
        let second = state.ask(full: false, number: numbers.next)
        #expect(second == .wait(ReadNumber(value: 2)))
        let third = state.ask(full: false, number: numbers.next)
        #expect(third == .wait(ReadNumber(value: 2)), "a third ask made a read of its own")
        #expect(numbers.last == 2)
        #expect(state.isLoading)

        #expect(state.settle(ReadNumber(value: 1), .success(10)) == .startNext(ReadNumber(value: 2), full: false))
        #expect(state.value == 10 && state.isLoading, "loading ends only when the last read asked ends")
        #expect(state.settle(ReadNumber(value: 2), .success(11)) == .done)
        #expect(state.value == 11 && !state.isLoading)
    }

    /// A whole read asked between two others makes the read after the one under way whole.
    @Test func aWholeReadIsNeverUndoneByAPartOneAskedAfterIt() {
        let numbers = Numbers()
        var state = LoadState<Int>()
        _ = state.ask(full: false, number: numbers.next)
        _ = state.ask(full: true, number: numbers.next)
        _ = state.ask(full: false, number: numbers.next)
        #expect(state.reading == .oneThenAgain(ReadNumber(value: 1), next: ReadNumber(value: 2), full: true))
        #expect(state.settle(ReadNumber(value: 1), .success(1)) == .startNext(ReadNumber(value: 2), full: true))
    }

    /// An answer of a read that is not the one under way changes nothing: not one dropped
    /// before, nor one asked after it.
    @Test func anOlderAnswerIsNeverKept() {
        let numbers = Numbers()
        var state = LoadState<Int>()
        let first = state.ask(full: false, number: numbers.next).number
        #expect(state.abandon() == [first])
        // Asked again after the drop: a new read, which the old answer must not settle.
        let second = state.ask(full: false, number: numbers.next).number
        #expect(second != first)
        #expect(state.settle(first, .success(1)) == nil, "a dropped read's answer was kept")
        #expect(state.value == nil && state.isLoading)
        // Nor does the answer of the read asked after the one under way, before its turn.
        let next = state.ask(full: false, number: numbers.next).number
        #expect(state.settle(next, .success(3)) == nil)
        #expect(state.settle(second, .success(2)) == .startNext(next, full: false))
        #expect(state.settle(second, .success(9)) == nil, "the same answer was kept twice")
        #expect(state.value == 2)
    }

    /// Dropping names every read under way or asked, and keeps what was read.
    @Test func abandonNamesEveryReadAndKeepsTheValue() {
        let numbers = Numbers()
        var state = LoadState<Int>(value: 5)
        #expect(state.abandon().isEmpty)
        let first = state.ask(full: false, number: numbers.next).number
        let next = state.ask(full: true, number: numbers.next).number
        #expect(state.abandon() == [first, next])
        #expect(!state.isLoading && state.value == 5)
    }

    /// A failure keeps the value read before it; "not supported" drops it, as the engine says
    /// there is nothing to show; a value read again clears both.
    @Test func answersAreOneOfThreeKinds() {
        let numbers = Numbers()
        var state = LoadState<Int>(value: 1)
        let failure = RavineError.decodingFailed("x")
        _ = state.settle(state.ask(full: false, number: numbers.next).number, .failure(failure))
        #expect(state.answer == .failed(failure, kept: 1))
        #expect(state.value == 1 && state.error == failure && state.unsupportedReason == nil)
        _ = state.settle(state.ask(full: false, number: numbers.next).number, .failure(.failed(.notSupportedInMvp, message: "")))
        #expect(state.answer == .unsupported(reason: RavineErrorCode.notSupportedInMvp.userMessage))
        #expect(state.value == nil && state.error == nil)
        _ = state.settle(state.ask(full: false, number: numbers.next).number, .success(2))
        #expect(state.answer == .value(2) && state.error == nil && state.unsupportedReason == nil)
    }
}
