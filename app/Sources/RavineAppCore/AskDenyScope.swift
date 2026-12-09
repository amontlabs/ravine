import RavineClient

/// What Always deny of a held line denies, as the core's `askRule` names the rule it adds: every
/// request to the host when no tool rule holds the line; that one tool on the host when its kind
/// is one a rule can name (`input.validToolKind`) and none of its bytes were replaced (`?`) or
/// masked of a secret (`*`); otherwise every tool on the host, so the deny never misses.
public enum AskDenyScope {
    /// The tools the rule Always deny adds for a line holding `tool` matches.
    public static func toolMatch(of tool: String) -> ToolMatch {
        if tool.isEmpty { return .none }
        return isNamedKind(tool) ? .equals(tool) : .any
    }

    /// A tool's kind as a rule names it: 1 to 64 bytes, each visible ASCII other than `"` and
    /// `\`, with no `?` or `*`.
    public static func isNamedKind(_ kind: String) -> Bool {
        let bytes = Array(kind.utf8)
        guard (1...64).contains(bytes.count) else { return false }
        return bytes.allSatisfy { b in
            (0x21...0x7e).contains(b) && b != UInt8(ascii: "\"") && b != UInt8(ascii: "\\") && b != UInt8(ascii: "?")
                && b != UInt8(ascii: "*")
        }
    }
}
