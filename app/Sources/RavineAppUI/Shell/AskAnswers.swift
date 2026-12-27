import Foundation
import RavineAppCore
import RavineClient

/// The answers a held line offers, in the order the row shows them, the narrowest first. A line a
/// rule holds offers no Allow & add: the engine refuses it there, since a hold beats an allow. On
/// a line a tool rule holds, Always deny refuses that tool on the host, not every request to it;
/// when the tool's kind is masked or one no rule can name, it refuses every tool on the host, and
/// says so (`AskDenyScope`).
enum AskAnswers {
    /// The whole of what is held on `host`, to read before it is allowed: the row cuts what does not
    /// fit its width.
    static func whole(_ row: AskLineRow, from host: String) -> String {
        // A path starts with a slash. What the request asks for besides comes before it, in brackets.
        let gap = row.path.hasPrefix("(") ? " " : ""
        return row.isConnection ? "\(host), \(DesignCopy.Asks.connection) :\(row.port)" : "\(row.method) \(host)\(gap)\(row.path)"
    }

    static func offered(for row: AskLineRow) -> [(action: AskAction, why: String)] {
        // A held call to a service, or to a host no rule can name, is answered once: Allow once or
        // Deny, never a rule.
        if row.isAnsweredOnce {
            return [(.deny, DesignCopy.Asks.denyWhy), (.allowOnce, DesignCopy.Asks.allowOnceWhy)]
        }
        var out: [(action: AskAction, why: String)] = [
            (.deny, DesignCopy.Asks.denyWhy),
            (.alwaysDeny, alwaysDenyWhy(row.tool)),
        ]
        if row.rule.isEmpty { out.append((.allowAndAdd, DesignCopy.Asks.allowAndAddWhy)) }
        out.append((.allowOnce, DesignCopy.Asks.allowOnceWhy))
        return out
    }
    /// What Always deny says it refuses, as the rule it adds matches.
    static func alwaysDenyWhy(_ tool: String) -> String {
        switch AskDenyScope.toolMatch(of: tool) {
        case .none: DesignCopy.Asks.alwaysDenyWhy
        case .equals, .versionedPrefix: DesignCopy.Asks.toolAlwaysDenyWhy
        case .any: DesignCopy.Asks.anyToolAlwaysDenyWhy
        }
    }
}
