/// What an open preview asks for before it serves anyone, as the engine says it: `{"kind":"key",
/// "data":"<key>"}`, `{"kind":"none"}` or `{"kind":"forgotten"}`.
public enum PreviewKey: Hashable, Sendable, Decodable {
    /// Its proxy serves only who gives this key.
    case key(PreviewKeyText)
    /// It asks for nothing and serves any program of the Mac: its computer's helper is of before keys.
    case none
    /// The engine started again since the preview opened and no longer has its key. Closed and
    /// opened again, the preview has a key the engine knows.
    case forgotten

    private enum Keys: String, CodingKey { case kind, data }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "key":
            guard let key = PreviewKeyText(try c.decode(String.self, forKey: .data)) else {
                throw DecodingError.dataCorruptedError(forKey: .data, in: c, debugDescription: "not a preview's key")
            }
            self = .key(key)
        case "none": self = .none
        case "forgotten": self = .forgotten
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown answer")
        }
    }
}

/// The key of a preview's proxy. Whoever holds it goes out as the computer, by its rules and with
/// its secrets, so it is given to the preview's web view and kept nowhere else, and it is never
/// printed: its description and its mirror show none of it.
public struct PreviewKeyText: Hashable, Sendable {
    /// The user name the proxy asks for beside the key.
    public static let user = "ravine"

    public let text: String

    /// Nil unless `text` is 64 lowercase hex digits, the one form a helper makes.
    public init?(_ text: String) {
        guard text.utf8.count == 64,
              text.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0) })
        else { return nil }
        self.text = text
    }
}

extension PreviewKeyText: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "…" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
