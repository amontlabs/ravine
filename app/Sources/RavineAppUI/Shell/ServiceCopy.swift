import Foundation
import RavineAppCore
import RavineClient

/// A grant the form asks you to confirm.
struct ServiceGrantDraft: Equatable {
    let port: UInt16
    let name: String
}

/// How a service of your Mac and its rules are said.
enum ServiceCopy {
    static let servicesMax = 8

    /// `text`, a sentence on a port of this Mac, for a computer of `host`: a server's computer
    /// reaches the ports of that server, so the sentence names it. Given before its places are
    /// filled, so that no name in them is changed.
    static func on(_ host: HostID, _ text: String) -> String {
        guard host.isRemote else { return text }
        return host.placed(text)
            .replacingOccurrences(of: "Mac service", with: "\(host.displayName) service")
            .replacingOccurrences(of: "LAN or Mac", with: "LAN or \(host.displayName)")
    }

    /// `1 rule`, `3 rules`.
    static func rulesCount(_ n: Int) -> String {
        n == 1 ? DesignCopy.Hosts.serviceRulesOne : CopyTemplate.fill(DesignCopy.Hosts.serviceRulesMany, ["n": String(n)])
    }

    static func actionWord(_ action: RuleAction) -> String {
        switch action {
        case .allow: DesignCopy.Hosts.serviceActionAllow
        case .hold: DesignCopy.Hosts.serviceActionHold
        case .deny: DesignCopy.Hosts.serviceActionDeny
        }
    }

    static func opWord(_ op: FieldOp) -> String {
        switch op {
        case .equals: DesignCopy.Hosts.serviceOpEquals
        case .prefix: DesignCopy.Hosts.serviceOpPrefix
        case .suffix: DesignCopy.Hosts.serviceOpSuffix
        }
    }
}

/// The rules a port has already when it is granted.
enum ServiceRulesKept {
    /// How many rules are there, and whether one lets every call through; nil when none is.
    static func kept(_ rules: [RuleRow], computer: UInt64, port: UInt16) -> (text: String, allCalls: Bool)? {
        let here = ServiceRuleText.rules(of: computer, port: port, in: rules)
        guard !here.isEmpty else { return nil }
        return (
            CopyTemplate.fill(DesignCopy.Hosts.serviceRulesKept, ["rules": ServiceCopy.rulesCount(here.count)]),
            ServiceRuleText.hasAllCalls(here))
    }
}

/// The service an extension asks for, as the port it is granted.
enum ServicePresetLines {
    /// The name the port is granted under: the service's id in the manifest when it is one, else the
    /// nearest to it. An id may start with a digit and be longer, and the engine takes no such name.
    nonisolated static func grantName(_ preset: ExtensionServicePreset) -> String {
        if ServiceName.isValid(preset.id) { return preset.id }
        return [preset.id, preset.name].lazy.map(ServiceName.suggested).first(where: ServiceName.isValid)
            ?? "service-\(preset.port)"
    }
}
