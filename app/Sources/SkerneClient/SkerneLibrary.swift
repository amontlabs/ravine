internal import CSkerneClient
import Foundation
import Synchronization

/// The process-wide start and stop of `libskerne_client`: `skerne_client_init` before any call,
/// `skerne_client_deinit` at the end.
///
/// The app starts it once with `ensureInitialized()`, which does nothing when it is started
/// already. Tests start and stop it with `initialize()` and `shutdown()`.
///
/// Every call into the library runs inside `withActiveCall`, from before the call until every
/// buffer it returned is copied and freed. `shutdown()` closes every handle still open, which
/// wakes the calls waiting on them, waits until no call is active, and only then stops the
/// library: no buffer is freed by the library while this module still reads it, and no buffer
/// of a library started again is freed by a call of the one before.
public enum SkerneLibrary {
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
        weak var handle: SkerneClientHandle?
    }

    static let gate = Gate()

    /// Frees of a buffer the library refused. Each is a bug of this module: tests check it
    /// stays 0.
    static let refusedFrees = Atomic<Int>(0)

    /// Called in every call after the library returned and before its buffers are read, for a
    /// test that holds a call there.
    static let afterCallHook = Mutex<(@Sendable () -> Void)?>(nil)

    static func afterCall() {
        let hook = afterCallHook.withLock { $0 }
        hook?()
    }

    /// Starts the library if it is not started.
    public static func ensureInitialized() throws(SkerneError) {
        try start(failIfStarted: false)
    }

    /// Starts the library. Starting it twice is `alreadyInitialized`.
    public static func initialize() throws(SkerneError) {
        try start(failIfStarted: true)
    }

    private static func start(failIfStarted: Bool) throws(SkerneError) {
        let g = gate
        g.cond.lock()
        defer { g.cond.unlock() }
        while g.state == .shuttingDown { g.cond.wait() }
        if g.state == .initialized {
            guard failIfStarted else { return }
            throw .failed(.alreadyInitialized, message: "already_initialized")
        }
        try checkStatus(skerne_client_init())
        g.state = .initialized
        g.cond.broadcast()
    }

    /// Stops the library. Every handle still open is closed first, which wakes the calls that
    /// wait on it; the library is stopped once every call has returned and freed its buffers.
    /// Fails with `notInitialized` when it was not started, and with `leftOpen` when the library
    /// still found a handle or a buffer, which is a bug of this module.
    public static func shutdown() throws(SkerneError) {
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
            var claimed: (id: ObjectIdentifier, raw: UInt64, handle: SkerneClientHandle)?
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
        let status = skerne_client_deinit()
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
    static func withActiveCall<R>(_ body: () throws(SkerneError) -> R) throws(SkerneError) -> R {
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
    static func register(_ handle: SkerneClientHandle, raw: UInt64) {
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

    /// Called before every `skerne_client_close`, for a test that holds a close there.
    static let beforeCloseHook = Mutex<(@Sendable () -> Void)?>(nil)

    private static func closeInLibrary(_ raw: UInt64) {
        let hook = beforeCloseHook.withLock { $0 }
        hook?()
        let status = skerne_client_close(raw)
        var message = status.message
        freeBuffer(&message)
    }
}

// ---------------------------------------------------------------------------------------------
// Owned buffers and statuses
// ---------------------------------------------------------------------------------------------

var emptyBuf: SkerneBuf { SkerneBuf(ptr: nil, len: 0) }

/// Frees a buffer the library filled, once, and sets it to `{NULL, 0}`. A refused free returns
/// a status whose message is itself a buffer: that one is freed too.
func freeBuffer(_ buf: inout SkerneBuf) {
    guard buf.ptr != nil else { return }
    var status = skerne_buf_free(&buf)
    if status.code != Int32(SKERNE_OK.rawValue) {
        SkerneLibrary.refusedFrees.add(1, ordering: .relaxed)
        // The library could not take the buffer back; it is not handed to it again.
        buf = emptyBuf
        if status.message.ptr != nil {
            let again = skerne_buf_free(&status.message)
            if again.code != Int32(SKERNE_OK.rawValue) { SkerneLibrary.refusedFrees.add(1, ordering: .relaxed) }
        }
    }
}

/// Copies the bytes of a buffer the library filled, then frees it. `{NULL, 0}` is no bytes.
func consumeBuffer(_ buf: inout SkerneBuf) -> Data {
    defer { freeBuffer(&buf) }
    guard let ptr = buf.ptr, buf.len > 0 else { return Data() }
    return Data(bytes: ptr, count: buf.len)
}

/// Throws the failure a status names, after freeing its message, which it always frees, even on
/// success.
func checkStatus(_ status: SkerneStatus) throws(SkerneError) {
    var message = status.message
    let text = consumeBuffer(&message)
    guard status.code != Int32(SKERNE_OK.rawValue) else { return }
    throw SkerneError.failed(
        SkerneErrorCode(rawCode: status.code),
        message: String(decoding: text, as: UTF8.self))
}

/// The header's own numbers for every named code, read from the C module, so a test holds the
/// Swift table against them.
func headerErrorCodes() -> [(name: String, raw: Int32)] {
    let codes: [(String, CSkerneClient.SkerneErrorCode)] = [
        ("engine_unreachable", SKERNE_ENGINE_UNREACHABLE),
        ("version_unsupported", SKERNE_VERSION_UNSUPPORTED),
        ("unauthenticated", SKERNE_UNAUTHENTICATED),
        ("invalid_input", SKERNE_INVALID_INPUT),
        ("session_evicted", SKERNE_SESSION_EVICTED),
        ("number_too_low", SKERNE_NUMBER_TOO_LOW),
        ("content_differs", SKERNE_CONTENT_DIFFERS),
        ("source_full", SKERNE_SOURCE_FULL),
        ("table_full", SKERNE_TABLE_FULL),
        ("record_behind", SKERNE_RECORD_BEHIND),
        ("outcome_unknown", SKERNE_OUTCOME_UNKNOWN),
        ("not_allowed", SKERNE_NOT_ALLOWED),
        ("disk_too_small", SKERNE_DISK_TOO_SMALL),
        ("unknown_computer", SKERNE_UNKNOWN_COMPUTER),
        ("invalid_state", SKERNE_INVALID_STATE),
        ("operation_under_way", SKERNE_OPERATION_UNDER_WAY),
        ("computer_running", SKERNE_COMPUTER_RUNNING),
        ("invalid_host", SKERNE_INVALID_HOST),
        ("duplicate_secret_name", SKERNE_DUPLICATE_SECRET_NAME),
        ("empty_hosts", SKERNE_EMPTY_HOSTS),
        ("unknown_secret", SKERNE_UNKNOWN_SECRET),
        ("unknown_checkpoint", SKERNE_UNKNOWN_CHECKPOINT),
        ("unknown_link", SKERNE_UNKNOWN_LINK),
        ("port_busy", SKERNE_PORT_BUSY),
        ("expired", SKERNE_EXPIRED),
        ("unknown_port", SKERNE_UNKNOWN_PORT),
        ("not_supported_in_mvp", SKERNE_NOT_SUPPORTED_IN_MVP),
        ("unknown_receipt", SKERNE_UNKNOWN_RECEIPT),
        ("write_failed", SKERNE_WRITE_FAILED),
        ("state_damaged", SKERNE_STATE_DAMAGED),
        ("log_damaged", SKERNE_LOG_DAMAGED),
        ("driver_failed", SKERNE_DRIVER_FAILED),
        ("invalid_handle", SKERNE_INVALID_HANDLE),
        ("handle_closed", SKERNE_HANDLE_CLOSED),
        ("invalid_argument", SKERNE_INVALID_ARGUMENT),
        ("out_of_memory", SKERNE_OUT_OF_MEMORY),
        ("not_initialized", SKERNE_NOT_INITIALIZED),
        ("already_initialized", SKERNE_ALREADY_INITIALIZED),
        ("left_open", SKERNE_LEFT_OPEN),
        ("protocol_violation", SKERNE_PROTOCOL_VIOLATION),
        ("invalid_buffer", SKERNE_INVALID_BUFFER),
        ("socket_path_too_long", SKERNE_SOCKET_PATH_TOO_LONG),
        ("history_changed", SKERNE_HISTORY_CHANGED),
    ]
    return codes.map { ($0.0, Int32($0.1.rawValue)) }
}
