import Foundation
import RavineAppCore
import RavineClient

enum ExtensionStatusWord {
    static func text(_ status: ExtensionStatus) -> String {
        switch status {
        case .installed: DesignCopy.Extensions.installed
        case .disabled: DesignCopy.Extensions.disabled
        case .notInstalled: DesignCopy.Extensions.notInstalled
        }
    }
}

/// What installing or enabling an extension would change on a computer, one line each, as the
/// engine's plan names it.
enum ExtensionPlanLines {
    static func lines(_ plan: ExtensionPlan, on host: HostID = .local) -> [String] {
        plan.hostsToAllow.map { "+ allow \($0)" } + plan.hostsToRead.map { "+ read \($0)" }
            + plan.servicesToReach.map { CopyTemplate.fill(ServiceCopy.on(host, DesignCopy.Extensions.servicePreset), ["port": String($0.port), "name": $0.name]) }
            + plan.rulesToAdd.map { "+ \($0.action.rawValue) \($0.id) \($0.service != 0 ? "on port \($0.service)" : "on \($0.host)")" }
            + plan.rulesReplaced.map { "~ \($0.id) \(DesignCopy.Extensions.replaces) its \($0.action.rawValue)" }
    }
}

/// The mark under a table or list the engine cut short: how many rows it left out, `+N+` once a
/// table reached the most groups the engine keeps (`spec.groups_max`), past which how many more
/// came is not known, and words alone when it is cut short with no count left over. Nil when
/// nothing was left out. Matches `panelMore` in the workbench.
enum PanelMore {
    /// The most groups the engine keeps for a table.
    static let groupsMax: UInt64 = 256

    static func text(truncated: Bool, total: UInt64, shown: Int, capped: Bool) -> String? {
        guard truncated else { return nil }
        let rows = UInt64(shown)
        let hidden = total > rows ? total - rows : 0
        guard hidden > 0 else { return DesignCopy.Panels.moreCapped }
        return "+\(hidden)\(capped && total >= groupsMax ? "+" : "") \(DesignCopy.Panels.more)"
    }
}

/// Where an extension comes from, in a word.
enum ExtensionOriginMark {
    static func word(_ origin: ExtensionOrigin) -> String {
        switch origin {
        case .shipped: DesignCopy.Extensions.shipped
        case .imported: DesignCopy.Extensions.importedOrigin
        case .missing: DesignCopy.Extensions.missing
        }
    }
}
