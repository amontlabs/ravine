internal import CRavineClient
import Foundation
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
    static let refusedFrees = Atomic<Int>(0)

    /// Called in every call after the library returned and before its buffers are read, for a
    /// test that holds a call there.
    static let afterCallHook = Mutex<(@Sendable () -> Void)?>(nil)

    static func afterCall() {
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
    static func withActiveCall<R>(_ body: () throws(RavineError) -> R) throws(RavineError) -> R {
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
    static let beforeCloseHook = Mutex<(@Sendable () -> Void)?>(nil)

    private static func closeInLibrary(_ raw: UInt64) {
        let hook = beforeCloseHook.withLock { $0 }
        hook?()
        let status = ravine_client_close(raw)
        var message = status.message
        freeBuffer(&message)
    }
}

// ---------------------------------------------------------------------------------------------
// Owned buffers and statuses
// ---------------------------------------------------------------------------------------------

var emptyBuf: RavineBuf { RavineBuf(ptr: nil, len: 0) }

/// Frees a buffer the library filled, once, and sets it to `{NULL, 0}`. A refused free returns
/// a status whose message is itself a buffer: that one is freed too.
func freeBuffer(_ buf: inout RavineBuf) {
    guard buf.ptr != nil else { return }
    var status = ravine_buf_free(&buf)
    if status.code != Int32(RAVINE_OK.rawValue) {
        RavineLibrary.refusedFrees.add(1, ordering: .relaxed)
        // The library could not take the buffer back; it is not handed to it again.
        buf = emptyBuf
        if status.message.ptr != nil {
            let again = ravine_buf_free(&status.message)
            if again.code != Int32(RAVINE_OK.rawValue) { RavineLibrary.refusedFrees.add(1, ordering: .relaxed) }
        }
    }
}

/// Copies the bytes of a buffer the library filled, then frees it. `{NULL, 0}` is no bytes.
func consumeBuffer(_ buf: inout RavineBuf) -> Data {
    defer { freeBuffer(&buf) }
    guard let ptr = buf.ptr, buf.len > 0 else { return Data() }
    return Data(bytes: ptr, count: buf.len)
}

/// Throws the failure a status names, after freeing its message, which it always frees, even on
/// success.
func checkStatus(_ status: RavineStatus) throws(RavineError) {
    var message = status.message
    let text = consumeBuffer(&message)
    guard status.code != Int32(RAVINE_OK.rawValue) else { return }
    throw RavineError.failed(
        RavineErrorCode(rawCode: status.code),
        message: String(decoding: text, as: UTF8.self))
}

/// The header's own numbers for every named code, read from the C module, so a test holds the
/// Swift table against them.
func headerErrorCodes() -> [(name: String, raw: Int32)] {
    let codes: [(String, CRavineClient.RavineErrorCode)] = [
        ("engine_unreachable", RAVINE_ENGINE_UNREACHABLE),
        ("version_unsupported", RAVINE_VERSION_UNSUPPORTED),
        ("unauthenticated", RAVINE_UNAUTHENTICATED),
        ("invalid_input", RAVINE_INVALID_INPUT),
        ("session_evicted", RAVINE_SESSION_EVICTED),
        ("number_too_low", RAVINE_NUMBER_TOO_LOW),
        ("content_differs", RAVINE_CONTENT_DIFFERS),
        ("source_full", RAVINE_SOURCE_FULL),
        ("table_full", RAVINE_TABLE_FULL),
        ("record_behind", RAVINE_RECORD_BEHIND),
        ("outcome_unknown", RAVINE_OUTCOME_UNKNOWN),
        ("not_allowed", RAVINE_NOT_ALLOWED),
        ("disk_too_small", RAVINE_DISK_TOO_SMALL),
        ("unknown_computer", RAVINE_UNKNOWN_COMPUTER),
        ("invalid_state", RAVINE_INVALID_STATE),
        ("operation_under_way", RAVINE_OPERATION_UNDER_WAY),
        ("computer_running", RAVINE_COMPUTER_RUNNING),
        ("invalid_host", RAVINE_INVALID_HOST),
        ("duplicate_secret_name", RAVINE_DUPLICATE_SECRET_NAME),
        ("empty_hosts", RAVINE_EMPTY_HOSTS),
        ("unknown_secret", RAVINE_UNKNOWN_SECRET),
        ("unknown_checkpoint", RAVINE_UNKNOWN_CHECKPOINT),
        ("unknown_link", RAVINE_UNKNOWN_LINK),
        ("port_busy", RAVINE_PORT_BUSY),
        ("expired", RAVINE_EXPIRED),
        ("unknown_port", RAVINE_UNKNOWN_PORT),
        ("not_supported_in_mvp", RAVINE_NOT_SUPPORTED_IN_MVP),
        ("unknown_receipt", RAVINE_UNKNOWN_RECEIPT),
        ("write_failed", RAVINE_WRITE_FAILED),
        ("state_damaged", RAVINE_STATE_DAMAGED),
        ("log_damaged", RAVINE_LOG_DAMAGED),
        ("driver_failed", RAVINE_DRIVER_FAILED),
        ("changed_since_shown", RAVINE_CHANGED_SINCE_SHOWN),
        ("unknown_extension", RAVINE_UNKNOWN_EXTENSION),
        ("shipped_with_ravine", RAVINE_SHIPPED_WITH_RAVINE),
        ("extension_enabled", RAVINE_EXTENSION_ENABLED),
        ("manifest_refused", RAVINE_MANIFEST_REFUSED),
        ("already_imported", RAVINE_ALREADY_IMPORTED),
        ("extension_installed", RAVINE_EXTENSION_INSTALLED),
        ("extension_not_installed", RAVINE_EXTENSION_NOT_INSTALLED),
        ("unknown_panel", RAVINE_UNKNOWN_PANEL),
        ("panel_refused", RAVINE_PANEL_REFUSED),
        ("rule_id_taken", RAVINE_RULE_ID_TAKEN),
        ("source_unreadable", RAVINE_SOURCE_UNREADABLE),
        ("destination_exists", RAVINE_DESTINATION_EXISTS),
        ("import_too_large", RAVINE_IMPORT_TOO_LARGE),
        ("source_changed", RAVINE_SOURCE_CHANGED),
        ("guest_disk_full", RAVINE_GUEST_DISK_FULL),
        ("nothing_to_import", RAVINE_NOTHING_TO_IMPORT),
        ("invalid_port", RAVINE_INVALID_PORT),
        ("service_granted", RAVINE_SERVICE_GRANTED),
        ("unknown_service", RAVINE_UNKNOWN_SERVICE),
        ("once_only", RAVINE_ONCE_ONLY),
        ("port_grant_overlaps", RAVINE_PORT_GRANT_OVERLAPS),
        ("unknown_port_grant", RAVINE_UNKNOWN_PORT_GRANT),
        ("invalid_handle", RAVINE_INVALID_HANDLE),
        ("handle_closed", RAVINE_HANDLE_CLOSED),
        ("invalid_argument", RAVINE_INVALID_ARGUMENT),
        ("out_of_memory", RAVINE_OUT_OF_MEMORY),
        ("not_initialized", RAVINE_NOT_INITIALIZED),
        ("already_initialized", RAVINE_ALREADY_INITIALIZED),
        ("left_open", RAVINE_LEFT_OPEN),
        ("protocol_violation", RAVINE_PROTOCOL_VIOLATION),
        ("invalid_buffer", RAVINE_INVALID_BUFFER),
        ("socket_path_too_long", RAVINE_SOCKET_PATH_TOO_LONG),
        ("history_changed", RAVINE_HISTORY_CHANGED),
    ]
    return codes.map { ($0.0, Int32($0.1.rawValue)) }
}
