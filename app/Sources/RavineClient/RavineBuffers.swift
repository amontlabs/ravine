package import CRavineClient
import Foundation
import Synchronization

// ---------------------------------------------------------------------------------------------
// Owned buffers, borrowed strings, statuses and header error codes
// ---------------------------------------------------------------------------------------------

package enum RavineBuffers {
    /// Frees of a buffer the library refused. Each is a bug of this module: tests check it
    /// stays 0.
    package static let refusedFrees = Atomic<Int>(0)
}

package var emptyBuf: RavineBuf { RavineBuf(ptr: nil, len: 0) }

/// Frees a buffer the library filled, once, and sets it to `{NULL, 0}`. A refused free returns
/// a status whose message is itself a buffer: that one is freed too.
package func freeBuffer(_ buf: inout RavineBuf) {
    guard buf.ptr != nil else { return }
    var status = ravine_buf_free(&buf)
    if status.code != Int32(RAVINE_OK.rawValue) {
        RavineBuffers.refusedFrees.add(1, ordering: .relaxed)
        // The library could not take the buffer back; it is not handed to it again.
        buf = emptyBuf
        if status.message.ptr != nil {
            let again = ravine_buf_free(&status.message)
            if again.code != Int32(RAVINE_OK.rawValue) { RavineBuffers.refusedFrees.add(1, ordering: .relaxed) }
        }
    }
}

/// Copies the bytes of a buffer the library filled, then frees it. `{NULL, 0}` is no bytes.
package func consumeBuffer(_ buf: inout RavineBuf) -> Data {
    defer { freeBuffer(&buf) }
    guard let ptr = buf.ptr, buf.len > 0 else { return Data() }
    return Data(bytes: ptr, count: buf.len)
}

/// Throws the failure a status names, after freeing its message, which it always frees, even on
/// success.
package func checkStatus(_ status: RavineStatus) throws(RavineError) {
    var message = status.message
    let text = consumeBuffer(&message)
    guard status.code != Int32(RAVINE_OK.rawValue) else { return }
    throw RavineError.failed(
        RavineErrorCode(rawCode: status.code),
        message: String(decoding: text, as: UTF8.self))
}

/// Calls `body` with `text` as a borrowed `RavineStr`, valid during the call only. Its pointer is
/// never NULL, even for empty text: `{NULL, 0}` means "none" to some calls.
package func withRavineStr<R>(_ text: String, _ body: (RavineStr) throws -> R) rethrows -> R {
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
package func withRavineStr<R>(_ bytes: Data, _ body: (RavineStr) -> R) -> R {
    bytes.withUnsafeBytes { raw in
        withUnsafePointer(to: CChar(0)) { none in
            body(RavineStr(ptr: raw.baseAddress?.assumingMemoryBound(to: CChar.self) ?? none, len: raw.count))
        }
    }
}

/// Calls `body` with `text` as `withRavineStr` does, or with `{NULL, 0}` when there is none.
package func withOptionalRavineStr<R>(_ text: String?, _ body: (RavineStr) throws -> R) rethrows -> R {
    if let text { return try withRavineStr(text, body) }
    return try body(RavineStr(ptr: nil, len: 0))
}

/// Calls `body` with `texts` as borrowed `RavineStr`s, all valid during the call only.
package func withRavineStrs<R>(_ texts: [String], _ body: (UnsafeBufferPointer<RavineStr>) throws -> R) rethrows -> R {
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
package func withImportSpec<R>(_ spec: ImportSpec, _ body: (UnsafePointer<RavineImportSpec>) throws -> R) rethrows -> R {
    try withRavineStrs([spec.source, spec.dest]) { s in
        var c = RavineImportSpec(
            source: s[0], dest: s[1],
            include_ignored: spec.includeIgnored, include_env: spec.includeEnv, https_remotes: spec.httpsRemotes)
        return try withUnsafePointer(to: &c) { try body($0) }
    }
}

/// The header's own numbers for every named code, read from the C module, so a test holds the
/// Swift table against them.
package func headerErrorCodes() -> [(name: String, raw: Int32)] {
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
