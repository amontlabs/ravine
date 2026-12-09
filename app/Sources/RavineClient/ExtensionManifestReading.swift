internal import CRavineClient
import Foundation

/// What the engine's reader made of the bytes of a data-only extension's manifest
/// (`ravine_extension_manifest_read`, `engine/src/extensions/manifest.zig`).
public enum ExtensionManifestReading: Equatable, Sendable {
    /// The manifest read, as the library writes it: one JSON object with every field, in the
    /// order `ravine_client.h` gives, and the SHA-256 of the bytes in `digest`.
    case manifest(Data)
    /// The manifest refused: the engine's reason, such as `badHost`, and the path to the part
    /// refused, such as `presets.hosts[1]`, empty for the manifest as a whole.
    case refused(reason: String, field: String)
}

/// Reads `manifest` as the engine reads a data-only extension's manifest. It reaches no engine and
/// needs no handle and no started library, so it is called from any thread at any time, while
/// the library starts or stops too: the library holds its buffers apart from both.
///
/// Fails only when the library could not answer: it ran out of memory, or answered a refusal in
/// a form this build does not read.
public func readExtensionManifest(_ manifest: Data) throws(RavineError) -> ExtensionManifestReading {
    var out = emptyBuf
    let status = manifest.withUnsafeBytes { raw in
        // Never NULL, even for no bytes, which the library reads as text that is not JSON.
        withUnsafePointer(to: CChar(0)) { none in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self) ?? none
            return ravine_extension_manifest_read(RavineStr(ptr: ptr, len: raw.count), &out)
        }
    }
    let answer = consumeBuffer(&out)
    var message = status.message
    let text = consumeBuffer(&message)
    if status.code == Int32(RAVINE_OK.rawValue) { return .manifest(answer) }
    if status.code == Int32(RAVINE_INVALID_INPUT.rawValue),
        let refusal = try? JSONDecoder().decode(ManifestRefusal.self, from: text)
    {
        return .refused(reason: refusal.error, field: refusal.field)
    }
    throw RavineError.failed(RavineErrorCode(rawCode: status.code), message: String(decoding: text, as: UTF8.self))
}

/// A refusal as the library writes it: `{"error":"<reason>","field":"<path>"}`.
private struct ManifestRefusal: Decodable {
    let error: String
    let field: String
}
