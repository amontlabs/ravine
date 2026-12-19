import Dispatch
import Foundation
import RavineClient
import Synchronization

/// The queue every connection's `CallQueue` runs its calls on. A call blocks its thread until the
/// engine answers, so it never runs on the main actor or on a thread of Swift's cooperative pool,
/// which must never wait: it runs on a worker thread of this queue, in whose 512 KiB stack the
/// library fits.
///
/// Long-blocking session work (`clientFactory`, `follow`, and session `snapshot`) runs on a
/// `SessionThread` instead, never on `clientIO`, so blocking followers or slow connects cannot
/// exhaust libdispatch's bounded worker pool and starve `CallQueue`.
let clientIO = DispatchQueue(label: "dev.ravine.client-io", qos: .userInitiated, attributes: .concurrent)

/// The calls of one connection, one at a time, in a fixed order: every action asked before any
/// read still waiting, and within each kind first come first served.
///
/// The library carries out one call of a handle at a time (`call_mutex` in `c.zig`), so calls
/// sent to it at once would only wait on its lock, each holding a thread, in an order the lock
/// does not keep. Here they wait in this queue instead, and one thread at a time carries them
/// out: an action the person asked for never waits behind reads asked before it, only behind
/// the call already being carried out.
public final class CallQueue: Sendable {
    /// Which kind a call is: an action goes before every read waiting.
    public enum Kind: Sendable {
        case action
        case read
    }

    private typealias Job = @Sendable () -> Void

    private struct Waiting: ~Copyable {
        /// A thread is carrying out the calls.
        var busy = false
        var actions: [Job?] = []
        var reads: [Job?] = []
        /// The next action and read in `actions` and `reads`; those before were taken.
        var nextAction = 0
        var nextRead = 0

        mutating func take() -> Job? {
            if nextAction < actions.count {
                let job = actions[nextAction]
                actions[nextAction] = nil
                nextAction += 1
                Self.compact(&actions, &nextAction)
                return job
            }
            if nextRead < reads.count {
                let job = reads[nextRead]
                reads[nextRead] = nil
                nextRead += 1
                Self.compact(&reads, &nextRead)
                return job
            }
            busy = false
            return nil
        }

        /// Releases consumed slots once empty or half-consumed past 32 entries, so sustained
        /// queues never grow without bound or retain completed closures.
        private static func compact(_ queue: inout [Job?], _ next: inout Int) {
            if next == queue.count {
                queue.removeAll(keepingCapacity: true)
                next = 0
            } else if next >= 32, next * 2 >= queue.count {
                queue.removeFirst(next)
                next = 0
            }
        }
    }

    private let waiting = Mutex(Waiting())

    public init() {}

    /// How many calls wait for their turn, not counting the one being carried out.
    var waitingCount: Int {
        waiting.withLock { ($0.actions.count - $0.nextAction) + ($0.reads.count - $0.nextRead) }
    }

    /// Carries out `work` off the caller's thread once every call before it in the queue's
    /// order is done, and returns what it returned. The call joins the queue before this
    /// suspends, so calls asked one after the other on one actor keep their order: this runs on
    /// the caller's actor (`isolation`), and so does the continuation's body, which
    /// `withCheckedContinuation` runs where it is called before it suspends.
    public func submit<T: Sendable>(
        _ kind: Kind, isolation: isolated (any Actor)? = #isolation,
        _ work: @Sendable @escaping () throws(RavineError) -> T
    ) async -> Result<T, RavineError> {
        await withCheckedContinuation { continuation in
            append(kind) {
                continuation.resume(returning: Result { () throws(RavineError) -> T in try work() })
            }
        }
    }

    /// Puts `work` in the queue now, without suspending, and returns the call it joined as:
    /// its answer can be waited for later. Calls put in one after the other, from one thread
    /// or one actor, are carried out in that order within their kind.
    public func enqueue<T: Sendable>(
        _ kind: Kind, _ work: @Sendable @escaping () throws(RavineError) -> T
    ) -> QueuedCall<T> {
        let call = QueuedCall<T>()
        append(kind) { call.answer(Result { () throws(RavineError) -> T in try work() }) }
        return call
    }

    private func append(_ kind: Kind, _ job: @escaping Job) {
        let first = waiting.withLock { w -> Bool in
            switch kind {
            case .action: w.actions.append(job)
            case .read: w.reads.append(job)
            }
            guard !w.busy else { return false }
            w.busy = true
            return true
        }
        if first { clientIO.async { self.drain() } }
    }

    /// Carries out the calls in order until none is left.
    private func drain() {
        while let job = waiting.withLock({ $0.take() }) {
            job()
        }
    }
}

/// A call put in a `CallQueue`: its answer once the call is carried out. Every call in the queue
/// is carried out, a call of a closed handle too, which the library answers at once: so every
/// wait on `value` returns.
public final class QueuedCall<T: Sendable>: Sendable {
    private enum State {
        case waiting([CheckedContinuation<Result<T, RavineError>, Never>])
        case answered(Result<T, RavineError>)
    }

    private let state = Mutex(State.waiting([]))

    init() {}

    /// The call's answer, once it was carried out.
    public var value: Result<T, RavineError> {
        get async {
            await withCheckedContinuation { continuation in
                let answered = state.withLock { s -> Result<T, RavineError>? in
                    switch s {
                    case .answered(let result):
                        return result
                    case .waiting(var waiters):
                        waiters.append(continuation)
                        s = .waiting(waiters)
                        return nil
                    }
                }
                if let answered { continuation.resume(returning: answered) }
            }
        }
    }

    fileprivate func answer(_ result: Result<T, RavineError>) {
        let waiters = state.withLock { s -> [CheckedContinuation<Result<T, RavineError>, Never>] in
            guard case .waiting(let waiters) = s else { return [] }
            s = .answered(result)
            return waiters
        }
        for waiter in waiters { waiter.resume(returning: result) }
    }
}

/// One dedicated thread for one session run: opens a connection, reads its state, and follows it
/// one call at a time, outside libdispatch's bounded worker pool and outside Swift's cooperative
/// pool.
///
/// The OS thread is started lazily on the first `run` call with a 512 KiB stack (in which
/// `libravine_client` fits) and exits as soon as `finish()` is called (or the instance is
/// deallocated) once any in-flight call returns.
final class SessionThread: Sendable {
    private static let stackSize = 512 * 1024

    private typealias Job = @Sendable () -> Void

    /// Shared inbox retained by both `SessionThread` and the OS thread while the loop runs,
    /// avoiding a retain cycle so `SessionThread.deinit` can always signal shutdown.
    private final class Inbox: @unchecked Sendable {
        private let cond = NSCondition()
        private var jobs: [Job?] = []
        private var nextJob = 0
        private var started = false
        private var finished = false

        func enqueue(_ job: @escaping Job) -> Bool {
            cond.lock()
            guard !finished else {
                cond.unlock()
                return false
            }
            let shouldStart = !started
            if shouldStart { started = true }
            jobs.append(job)
            cond.signal()
            cond.unlock()
            if shouldStart {
                let thread = Thread { [self] in
                    self.loop()
                }
                thread.name = "dev.ravine.session"
                thread.qualityOfService = .userInitiated
                thread.stackSize = SessionThread.stackSize
                thread.start()
            }
            return true
        }

        func finish() {
            cond.lock()
            finished = true
            cond.broadcast()
            cond.unlock()
        }

        private func loop() {
            while let job = take() {
                autoreleasepool {
                    job()
                }
            }
        }

        private func take() -> Job? {
            cond.lock()
            defer { cond.unlock() }
            while nextJob == jobs.count {
                if finished { return nil }
                cond.wait()
            }
            let job = jobs[nextJob]
            jobs[nextJob] = nil
            nextJob += 1
            if nextJob == jobs.count {
                jobs.removeAll(keepingCapacity: true)
                nextJob = 0
            } else if nextJob >= 32, nextJob * 2 >= jobs.count {
                jobs.removeFirst(nextJob)
                nextJob = 0
            }
            return job
        }
    }

    private let inbox = Inbox()

    deinit {
        inbox.finish()
    }

    /// Signals the thread to exit once all already-queued calls have finished. Non-blocking.
    func finish() {
        inbox.finish()
    }

    /// Runs `work` on this session's dedicated thread and resumes the caller with its result.
    func run<T: Sendable>(
        _ work: @Sendable @escaping () throws(RavineError) -> T
    ) async -> Result<T, RavineError> {
        await withCheckedContinuation { continuation in
            let accepted = inbox.enqueue {
                continuation.resume(returning: Result { () throws(RavineError) -> T in try work() })
            }
            if !accepted {
                continuation.resume(returning: .failure(.failed(.handleClosed, message: "handle_closed")))
            }
        }
    }
}
