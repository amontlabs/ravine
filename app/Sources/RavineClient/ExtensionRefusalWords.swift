internal import CRavineClient
import Foundation

/// What is refused among the files the manifest at `path` names, read from the folder it is in,
/// and the panels written in it (`ravine_extension_files_check`): nil when nothing is. The engine
/// is sent the manifest alone, so this runs before an import. `path` is empty for a manifest that
/// came from no file. It reads files: never on the main actor.
///
/// A check the library could not make, for want of memory, refuses nothing: the engine still
/// reads the manifest.
public func refusedExtensionFile(path: String, manifest: Data) -> ExtensionImportRefusal? {
    let status = withRavineStr(Data(path.utf8)) { path in
        withRavineStr(manifest) { ravine_extension_files_check(path, $0) }
    }
    var message = status.message
    let text = consumeBuffer(&message)
    guard status.code == Int32(RAVINE_INVALID_INPUT.rawValue),
          let refused = try? JSONDecoder().decode(FileRefusal.self, from: text)
    else { return nil }
    return ExtensionImportRefusal(code: .manifestRefused, reason: refused.error, field: refused.field, about: refused.about)
}

extension ExtensionImportRefusal {
    /// The same refusal with the file, the line and what is wrong there, in words
    /// (`ravine_extension_refusal_about`). Unchanged for a reason this build has no words for,
    /// such as an extension already imported.
    public func explained(path: String, manifest: Data) -> ExtensionImportRefusal {
        guard code == .manifestRefused else { return self }
        var out = emptyBuf
        let status = withRavineStr(Data(path.utf8)) { path in
            withRavineStr(manifest) { manifest in
                withRavineStr(Data(reason.utf8)) { reason in
                    withRavineStr(Data(field.utf8)) { ravine_extension_refusal_about(path, manifest, reason, $0, &out) }
                }
            }
        }
        let text = String(decoding: consumeBuffer(&out), as: UTF8.self)
        var message = status.message
        _ = consumeBuffer(&message)
        guard !text.isEmpty else { return self }
        return ExtensionImportRefusal(code: code, reason: reason, field: field, about: text)
    }
}

/// A refused file as the library writes it.
private struct FileRefusal: Decodable {
    let error: String
    let field: String
    let about: String
}

private func withRavineStr<R>(_ bytes: Data, _ body: (RavineStr) -> R) -> R {
    bytes.withUnsafeBytes { raw in
        // Never NULL, even for no bytes.
        withUnsafePointer(to: CChar(0)) { none in
            body(RavineStr(ptr: raw.baseAddress?.assumingMemoryBound(to: CChar.self) ?? none, len: raw.count))
        }
    }
}
