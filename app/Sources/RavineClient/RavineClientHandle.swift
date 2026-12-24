internal import CRavineClient
import Foundation

/// One `RavineClient` handle of `libravine_client`, closed at most once: by `close()`, by
/// `RavineLibrary.shutdown()`, or when the object goes away.
///
/// The lock guards only the handle's own state. No call to the library runs under it, so
/// `close()` returns at once even while another thread waits in `ravine_engine_follow`: the library
/// wakes that call, which then fails with `handleClosed`. A second `close()` waits for the first
/// to finish, so once any `close()` has returned the library refuses every call on the handle.
public final class RavineClientHandle: @unchecked Sendable {
    private enum State {
        case open(UInt64)
        case closing
        case closed
    }

    // `cond` guards every stored property below it.
    private let cond = NSCondition()
    private var state: State
    /// Events were applied by the library and not handed to the caller whole: the next
    /// `follow` says `resync`, until a `snapshot` succeeds. `resyncGeneration` moves on at every
    /// mark, so a snapshot clears only a mark made before it began.
    private var owesResync = false
    private var resyncMarks: UInt64 = 0
    /// Where the last `follow` found the state, for a `resync` that does not reach the library:
    /// nil until a `follow` reached it.
    private var lastPosition: FollowPosition?

    private init(raw: UInt64) {
        state = .open(raw)
    }

    /// The registered handle of a raw id: one the library issued, or in tests of its refusals one
    /// it never did.
    static func wrapping(raw: UInt64) -> RavineClientHandle {
        let handle = RavineClientHandle(raw: raw)
        RavineLibrary.register(handle, raw: raw)
        return handle
    }

    /// Connects to the engine whose data directory is `dataDirectory` and opens a session. The
    /// library must be started (`RavineLibrary`).
    public static func open(dataDirectory: String) throws(RavineError) -> RavineClientHandle {
        try opened { raw in withRavineStr(dataDirectory) { ravine_client_open($0, &raw) } }
    }

    /// Connects to a remote engine over an SSH stdio relay (`reaching-a-host`) and opens a session.
    /// `remoteDataDir` is nil for the remote engine's default data directory; `remoteRavinePath`
    /// is nil to run bare `ravine` on PATH.
    public static func openSSH(
        sshTarget: String,
        remoteDataDir: String?,
        remoteRavinePath: String? = nil
    ) throws(RavineError) -> RavineClientHandle {
        try opened { raw in
            withRavineStr(sshTarget) { target in
                withOptionalRavineStr(remoteDataDir) { dir in
                    withOptionalRavineStr(remoteRavinePath) { ravine in
                        ravine_client_open_ssh_at(target, dir, ravine, &raw)
                    }
                }
            }
        }
    }

    /// The handle `call` opens, registered so `RavineLibrary.shutdown()` closes it.
    private static func opened(_ call: (inout UInt64) -> RavineStatus) throws(RavineError) -> RavineClientHandle {
        try RavineLibrary.withActiveCall { () throws(RavineError) -> RavineClientHandle in
            var raw: UInt64 = 0
            let status = call(&raw)
            RavineLibrary.afterCall()
            try checkStatus(status)
            return wrapping(raw: raw)
        }
    }

    deinit {
        close()
    }

    /// The raw id to pass to the library, or `handleClosed` once the handle is closing.
    func openRaw() throws(RavineError) -> UInt64 {
        cond.lock()
        defer { cond.unlock() }
        guard case .open(let raw) = state else { throw .failed(.handleClosed, message: "handle_closed") }
        return raw
    }

    public var isClosed: Bool {
        cond.lock()
        defer { cond.unlock() }
        if case .open = state { return false }
        return true
    }

    /// The protocol version negotiated on this handle, or `0` if closed or uninitialized.
    public func protocolVersion() -> UInt16 {
        guard let raw = try? openRaw() else { return 0 }
        return (try? RavineLibrary.withActiveCall { ravine_client_protocol_version(raw) }) ?? 0
    }

    /// Closes the handle, once. A call while another close runs waits for it.
    public func close() {
        cond.lock()
        switch state {
        case .closed:
            cond.unlock()
            return
        case .closing:
            while case .closing = state { cond.wait() }
            cond.unlock()
            return
        case .open:
            state = .closing
            cond.unlock()
        }
        RavineLibrary.close(ObjectIdentifier(self))
        cond.lock()
        state = .closed
        cond.broadcast()
        cond.unlock()
    }

    /// Moves an open handle to `.closing` for `RavineLibrary.shutdown()`, which then closes it
    /// in the library and calls `finishClose()`. False when another thread is closing it, or
    /// it is closed.
    func claimClose() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        guard case .open = state else { return false }
        state = .closing
        return true
    }

    func finishClose() {
        cond.lock()
        defer { cond.unlock() }
        state = .closed
        cond.broadcast()
    }

    // -----------------------------------------------------------------------------------------
    // What `follow` owes the caller
    // -----------------------------------------------------------------------------------------

    /// Whether the next `follow` must say `resync`. `at` is where the state last was, if a
    /// `follow` ever said.
    var pendingResync: (owed: Bool, at: FollowPosition?) {
        cond.lock()
        defer { cond.unlock() }
        return (owesResync, lastPosition)
    }

    func noteFollow(_ position: FollowPosition) {
        cond.lock()
        defer { cond.unlock() }
        lastPosition = position
    }

    /// The caller does not hold the library's state: the next `follow` says `resync`.
    func markOwesResync() {
        cond.lock()
        defer { cond.unlock() }
        owesResync = true
        resyncMarks &+= 1
    }

    /// The marks made so far, read before a snapshot asks the library for the state.
    func resyncGeneration() -> UInt64 {
        cond.lock()
        defer { cond.unlock() }
        return resyncMarks
    }

    /// A snapshot begun at `generation` was handed out whole: the mark goes, unless another
    /// was made since.
    func clearResyncIfUnchanged(since generation: UInt64) {
        cond.lock()
        defer { cond.unlock() }
        if resyncMarks == generation { owesResync = false }
    }
}

/// Calls `body` with `text` as a borrowed `RavineStr`, valid during the call only. Its pointer is
/// never NULL, even for empty text: `{NULL, 0}` means "none" to some calls.
func withRavineStr<R>(_ text: String, _ body: (RavineStr) throws -> R) rethrows -> R {
    var copy = text
    return try copy.withUTF8 { buf in
        guard let base = buf.baseAddress else {
            var zero: CChar = 0
            return try withUnsafePointer(to: &zero) { try body(RavineStr(ptr: $0, len: 0)) }
        }
        return try base.withMemoryRebound(to: CChar.self, capacity: buf.count) { ptr in
            try body(RavineStr(ptr: ptr, len: buf.count))
        }
    }
}

/// Calls `body` with `bytes` as a borrowed `RavineStr`, as `withRavineStr` does with a text.
func withRavineStr<R>(_ bytes: Data, _ body: (RavineStr) -> R) -> R {
    bytes.withUnsafeBytes { raw in
        withUnsafePointer(to: CChar(0)) { none in
            body(RavineStr(ptr: raw.baseAddress?.assumingMemoryBound(to: CChar.self) ?? none, len: raw.count))
        }
    }
}

/// Calls `body` with `text` as `withRavineStr` does, or with `{NULL, 0}` when there is none.
func withOptionalRavineStr<R>(_ text: String?, _ body: (RavineStr) throws -> R) rethrows -> R {
    if let text { return try withRavineStr(text, body) }
    return try body(RavineStr(ptr: nil, len: 0))
}

/// Calls `body` with `texts` as borrowed `RavineStr`s, all valid during the call only.
func withRavineStrs<R>(_ texts: [String], _ body: (UnsafeBufferPointer<RavineStr>) throws -> R) rethrows -> R {
    let totalBytes = texts.reduce(1) { $0 + $1.utf8.count }
    var bytes: [CChar] = []
    bytes.reserveCapacity(totalBytes)
    var ranges: [Range<Int>] = []
    ranges.reserveCapacity(texts.count)
    for t in texts {
        let start = bytes.count
        var copy = t
        copy.withUTF8 { buf in
            if let base = buf.baseAddress, buf.count > 0 {
                base.withMemoryRebound(to: CChar.self, capacity: buf.count) { ptr in
                    bytes.append(contentsOf: UnsafeBufferPointer(start: ptr, count: buf.count))
                }
            }
        }
        ranges.append(start..<bytes.count)
    }
    // One byte more, so the pointer of every text, even an empty one, points into the buffer.
    bytes.append(0)
    return try bytes.withUnsafeBufferPointer { all in
        var strs: [RavineStr] = []
        strs.reserveCapacity(ranges.count)
        let base = all.baseAddress!
        for r in ranges {
            strs.append(RavineStr(ptr: base + r.lowerBound, len: r.count))
        }
        return try strs.withUnsafeBufferPointer { try body($0) }
    }
}

/// Calls `body` with `spec` as a borrowed `RavineImportSpec`, its paths valid during the call only.
func withImportSpec<R>(_ spec: ImportSpec, _ body: (UnsafePointer<RavineImportSpec>) throws -> R) rethrows -> R {
    try withRavineStrs([spec.source, spec.dest]) { s in
        var c = RavineImportSpec(
            source: s[0], dest: s[1],
            include_ignored: spec.includeIgnored, include_env: spec.includeEnv, https_remotes: spec.httpsRemotes)
        return try withUnsafePointer(to: &c) { try body($0) }
    }
}
