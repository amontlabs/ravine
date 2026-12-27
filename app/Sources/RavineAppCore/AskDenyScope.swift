import RavineClient

/// What Always deny of a held line denies, as the core's `askRule` names the rule it adds: every
/// request to the host when no tool rule holds the line; that one tool on the host when a rule can
/// name it (`TextKind.namedTool`); otherwise every tool on the host, so the deny never misses.
public enum AskDenyScope {
    /// The tools the rule Always deny adds for a line holding `tool` matches.
    public static func toolMatch(of tool: String) -> ToolMatch {
        if tool.isEmpty { return .none }
        return TextKind.namedTool.takes(tool) ? .equals(tool) : .any
    }
}
