internal import CRavineClient
import Foundation
import RavineClient
import Synchronization

/// The process-wide start and stop of `libravine_client`: `ravine_client_init` before any call,
/// `ravine_client_deinit` at the end.
///
/// The app starts it once with `ensureInitialized()`, which does nothing when it is started
/// already. Tests start and stop it with `initialize()` and `shutdown()`.
///
/// Every call into the library runs inside `withActiveCall`, from before the call until every
/// buffer it returned is copied and freed. `shutdown()` closes every handle still open, which
/// wakes the calls waiting on them, waits until no call is active, and only then stops the
/// library: no buffer is freed by the library while this module still reads it, and no buffer
/// of a library started again is freed by a call of the one before.
public enum RavineLibrary {
    enum State {
        case uninitialized
        case initialized
        case shuttingDown
    }

    /// The library's state, the calls under way and the handles open. `cond` guards the rest.
    final class Gate: @unchecked Sendable {
        let cond = NSCondition()
        var state = State.uninitialized
        var activeCalls = 0
        var handles: [ObjectIdentifier: (raw: UInt64, handle: WeakHandle)] = [:]
    }

    struct WeakHandle {
        weak var handle: RavineClientHandle?
    }

    static let gate = Gate()

    /// Frees of a buffer the library refused. Each is a bug of this module: tests check it
    /// stays 0.
    package static var refusedFreesCount: Int { RavineBuffers.refusedFrees.load(ordering: .relaxed) }

    /// Called in every call after the library returned and before its buffers are read, for a
    /// test that holds a call there.
    package static let afterCallHook = Mutex<(@Sendable () -> Void)?>(nil)

    package static func afterCall() {
        let hook = afterCallHook.withLock { $0 }
        hook?()
    }

    /// Starts the library if it is not started.
    public static func ensureInitialized() throws(RavineError) {
        try start(failIfStarted: false)
    }

    /// Starts the library. Starting it twice is `alreadyInitialized`.
    public static func initialize() throws(RavineError) {
        try start(failIfStarted: true)
    }

    private static func start(failIfStarted: Bool) throws(RavineError) {
        let g = gate
        g.cond.lock()
        defer { g.cond.unlock() }
        while g.state == .shuttingDown { g.cond.wait() }
        if g.state == .initialized {
            guard failIfStarted else { return }
            throw .failed(.alreadyInitialized, message: "already_initialized")
        }
        try checkStatus(ravine_client_init())
        g.state = .initialized
        g.cond.broadcast()
    }

    /// Stops the library. Every handle still open is closed first, which wakes the calls that
    /// wait on it; the library is stopped once every call has returned and freed its buffers.
    /// Fails with `notInitialized` when it was not started, and with `leftOpen` when the library
    /// still found a handle or a buffer, which is a bug of this module.
    public static func shutdown() throws(RavineError) {
        let g = gate
        g.cond.lock()
        defer { g.cond.unlock() }
        while g.state == .shuttingDown { g.cond.wait() }
        guard g.state == .initialized else { throw .failed(.notInitialized, message: "not_initialized") }
        g.state = .shuttingDown
        while true {
            // A handle still open is closed by this stop, as its own `close()` would: through
            // `.closing`, so a `close()` on another thread waits until the library closed it.
            // A handle another thread is closing, or one going away, is left to that thread,
            // which removes its entry and wakes this one.
            var claimed: (id: ObjectIdentifier, raw: UInt64, handle: RavineClientHandle)?
            for (id, entry) in g.handles {
                if let handle = entry.handle.handle, handle.claimClose() {
                    claimed = (id, entry.raw, handle)
                    break
                }
            }
            if let c = claimed {
                g.cond.unlock()
                closeInLibrary(c.raw)
                g.cond.lock()
                g.handles.removeValue(forKey: c.id)
                g.cond.broadcast()
                g.cond.unlock()
                c.handle.finishClose()
                g.cond.lock()
                continue
            }
            if !g.handles.isEmpty || g.activeCalls > 0 {
                g.cond.wait()
                continue
            }
            break
        }
        // No call is active and none can start: the library frees nothing anyone still reads.
        let status = ravine_client_deinit()
        g.state = .uninitialized
        g.cond.broadcast()
        try checkStatus(status)
    }

    public static var isInitialized: Bool {
        gate.cond.lock()
        defer { gate.cond.unlock() }
        return gate.state == .initialized
    }

    /// Runs `body`, a call into the library and the reading and freeing of what it returned,
    /// as an active call: `shutdown()` waits for it. Refused with `notInitialized` when the
    /// library is not started or is stopping.
    package static func withActiveCall<R>(_ body: () throws(RavineError) -> R) throws(RavineError) -> R {
        let g = gate
        g.cond.lock()
        guard g.state == .initialized else {
            g.cond.unlock()
            throw .failed(.notInitialized, message: "not_initialized")
        }
        g.activeCalls += 1
        g.cond.unlock()
        defer {
            g.cond.lock()
            g.activeCalls -= 1
            g.cond.broadcast()
            g.cond.unlock()
        }
        return try body()
    }

    /// Records an open handle, so that `shutdown()` closes it. Called inside the active call
    /// that opened it; a handle made while the library is stopped has nothing to close.
    static func register(_ handle: RavineClientHandle, raw: UInt64) {
        gate.cond.lock()
        defer { gate.cond.unlock() }
        guard gate.state != .uninitialized else { return }
        gate.handles[ObjectIdentifier(handle)] = (raw, WeakHandle(handle: handle))
    }

    /// Closes the handle `id` in the library, for the thread that moved it to `.closing`. Its
    /// entry is removed only once the library closed it, so `shutdown()` waits for it. A close
    /// counts as an active call even while the library stops, so the library is never stopped
    /// under it. A handle the library never held, or one of a library since stopped, has
    /// nothing to close.
    static func close(_ id: ObjectIdentifier) {
        let g = gate
        g.cond.lock()
        guard let entry = g.handles[id] else {
            g.cond.unlock()
            return
        }
        guard g.state != .uninitialized else {
            g.handles.removeValue(forKey: id)
            g.cond.unlock()
            return
        }
        g.activeCalls += 1
        g.cond.unlock()
        closeInLibrary(entry.raw)
        g.cond.lock()
        g.handles.removeValue(forKey: id)
        g.activeCalls -= 1
        g.cond.broadcast()
        g.cond.unlock()
    }

    /// Called before every `ravine_client_close`, for a test that holds a close there.
    package static let beforeCloseHook = Mutex<(@Sendable () -> Void)?>(nil)

    private static func closeInLibrary(_ raw: UInt64) {
        let hook = beforeCloseHook.withLock { $0 }
        hook?()
        let status = ravine_client_close(raw)
        var message = status.message
        freeBuffer(&message)
    }
}
