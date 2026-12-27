import Foundation
import RavineClient

/// What the app says of a link a program inside a computer asked to open in the owner's
/// browser, beside the link itself.
public enum LinkHost {
    /// The host the link leads to, only when the link names it plainly (`TextKind.link`): a host no browser
    /// reads another way. Otherwise only the link itself is shown, exactly as the engine holds it.
    public static func plain(of url: String) -> String? {
        TextKind.link.takes(url) ? URLComponents(string: url)?.percentEncodedHost : nil
    }

    /// The decoded query string of a link and its UTF-8 byte length (`link-channel-rule`).
    public struct QuerySummary: Hashable, Sendable {
        /// The query as a person reads it (`ShownText.escaped`): the program that made the link chose
        /// it, and none of it is blank lines, invisible or turned around.
        public let decoded: String
        /// The length of the query itself, before what is unseen in it was written out.
        public let byteLength: Int

        public init(decoded: String, byteLength: Int) {
            self.decoded = decoded
            self.byteLength = byteLength
        }
    }

    /// Extracts the query component (before any `#` fragment), percent-decodes `%XX` sequences
    /// and `+` as space, and returns the decoded text with its UTF-8 byte length (`link-channel-rule`).
    /// Returns `nil` when the URL has no query component.
    public static func querySummary(of url: String) -> QuerySummary? {
        let beforeFragment: Substring
        if let hash = url.firstIndex(of: "#") {
            beforeFragment = url[..<hash]
        } else {
            beforeFragment = url[...]
        }
        guard let qIndex = beforeFragment.firstIndex(of: "?") else { return nil }
        let rawQuery = beforeFragment[beforeFragment.index(after: qIndex)...]
        let decoded = percentDecodeQuery(rawQuery)
        return QuerySummary(decoded: ShownText.escaped(decoded), byteLength: decoded.utf8.count)
    }

    private static func percentDecodeQuery(_ raw: Substring) -> String {
        let bytes = Array(raw.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%"), i + 2 < bytes.count,
               let hi = hexVal(bytes[i + 1]), let lo = hexVal(bytes[i + 2])
            {
                out.append((hi << 4) | lo)
                i += 3
            } else if bytes[i] == UInt8(ascii: "+") {
                out.append(UInt8(ascii: " "))
                i += 1
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexVal(_ b: UInt8) -> UInt8? {
        switch b {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): b - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): b - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): b - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
