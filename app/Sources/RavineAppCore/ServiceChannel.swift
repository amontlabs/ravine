import RavineClient

// What the app says and builds of the channel a computer is granted to a port of your Mac
// (`host-service-channel`): the name and the port you give, the rules of a service, the one
// rule that lets every call through, and the answers a held call takes.

/// The port numbers a service may have: from 1024, where only a program of yours listens.
public enum ServicePort {
    public static let lowest: UInt16 = 1024

    /// The port in `text`, or nil when it is not a whole number from 1024 to 65535.
    public static func parse(_ text: String) -> UInt16? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, t.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let n = UInt16(t), n >= lowest else { return nil }
        return n
    }
}

/// The name of a grant: 1 to 32 of `a-z`, `0-9` and `-`, starting with a letter.
public enum ServiceName {
    public static let maxLength = 32

    public static func isValid(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard (1...maxLength).contains(bytes.count), let first = bytes.first, (0x61...0x7a).contains(first) else { return false }
        return bytes.allSatisfy { ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2d }
    }

    /// A name made of what a person typed: lower case, spaces and other marks as `-`, cut to
    /// the length. Empty when nothing of it can start a name.
    public static func suggested(from text: String) -> String {
        var out = ""
        var pendingDash = false
        for scalar in text.lowercased().unicodeScalars {
            let ascii = scalar.value < 0x80 ? UInt8(scalar.value) : 0
            let letter = ascii >= 0x61 && ascii <= 0x7a
            let digit = ascii >= 0x30 && ascii <= 0x39
            if letter || digit {
                if out.isEmpty && digit { continue }
                if pendingDash && !out.isEmpty { out.append("-") }
                pendingDash = false
                out.unicodeScalars.append(scalar)
            } else {
                pendingDash = true
            }
            if out.utf8.count >= maxLength { break }
        }
        return out
    }
}

/// How a service's rules read and are made.
public enum ServiceRuleText {
    /// The id of the rule of "All calls" on `port`.
    public static func allCallsId(port: UInt16) -> String { "service-\(port)-all" }

    /// The calls a rule names, as a phrase: `all calls`, `GET /api/tags`, or
    /// `POST /api/chat when model starts with llama3:`.
    public static func callsPhrase(_ rule: Rule) -> String {
        callsPhrase(method: rule.method, path: rule.path, field: rule.field)
    }

    /// The same for the parts of a rule, as an extension's manifest has them.
    public static func callsPhrase(method: String, path: String, field: FieldMatch?) -> String {
        if method.isEmpty, path.isEmpty, field == nil { return "all calls" }
        let target = [method, path].filter { !$0.isEmpty }.joined(separator: " ")
        return (target.isEmpty ? "calls" : target) + (field.map { " when \($0.phrase)" } ?? "")
    }

    /// The rules of `computer` that decide calls to `port`, in the order they were added.
    public static func rules(of computer: UInt64, port: UInt16, in rows: [RuleRow]) -> [Rule] {
        rows.filter { $0.computer == computer && $0.rule.service == port }.map(\.rule)
    }

    /// Whether the rules hold an allow rule that lets every call through.
    public static func hasAllCalls(_ rules: [Rule]) -> Bool { rules.contains(where: \.isAllCalls) }

    /// The rule of "All calls" on `port`.
    public static func allCallsRule(port: UInt16) -> Rule {
        Rule(
            id: allCallsId(port: port), action: .allow, host: "",
            reason: "You let every call to this service through.", service: port)
    }
}

extension Rule {
    /// What it matches, on a computer of `host`: `GET /v1 on api.example.com`, the tools of a model
    /// call that the provider runs, or the calls to a port of the host.
    public func matched(on host: HostID) -> String {
        if isServiceRule { return "\(ServiceRuleText.callsPhrase(self)) of port \(service) on \(host.placed("this Mac"))" }
        switch tool {
        case .none:
            let what = [method, path].filter { !$0.isEmpty }.joined(separator: " ")
            return what.isEmpty ? self.host : "\(what) on \(self.host)"
        case .any: return "every tool \(self.host) runs itself"
        case .equals(let kind): return "the tool \(kind) \(self.host) runs itself"
        case .versionedPrefix(let prefix): return "the tool \(prefix)… \(self.host) runs itself"
        }
    }
}

extension PortRange {
    /// `port 3000` or `ports 5170–5180`.
    public var text: String { first == last ? "port \(first)" : "ports \(first)–\(last)" }
}

/// A rule of a service as a person writes it: a method and a path of the call and a field of its
/// body, any of them left out.
public struct ServiceRuleDraft: Hashable, Sendable {
    public var action: RuleAction = .allow
    public var method: String = ""
    public var path: String = ""
    public var fieldKey: String = ""
    public var fieldOp: FieldOp = .equals
    /// One value per entry, as typed.
    public var fieldValues: [String] = []

    public init() {}

    /// Why the draft cannot be sent, in words, or nil when it can.
    public var problem: String? {
        if fieldKey.isEmpty, !fieldValues.isEmpty { return "Name the field the values are for." }
        if method.isEmpty && path.isEmpty && fieldKey.isEmpty { return "Name a method, a path or a field. A rule that names none lets every call through: choose All calls for that." }
        if !method.isEmpty, !method.utf8.allSatisfy({ $0 >= 0x41 && $0 <= 0x5a }) { return "A method is written in capital letters, such as GET or POST." }
        if !path.isEmpty, !path.hasPrefix("/") { return "A path starts with /." }
        if !path.isEmpty, !path.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f }) { return "A path holds visible characters only." }
        if !fieldKey.isEmpty {
            guard Self.isFieldText(fieldKey) else { return "A field name is 1 to 64 visible characters, with no quote or backslash." }
            guard (1...8).contains(cleanedValues.count) else { return "Give 1 to 8 values for the field." }
            guard cleanedValues.allSatisfy(Self.isFieldText) else { return "A value is 1 to 64 visible characters, with no quote or backslash." }
        }
        return nil
    }

    var cleanedValues: [String] { fieldValues.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }

    static func isFieldText(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return (1...64).contains(bytes.count) && bytes.allSatisfy { $0 > 0x20 && $0 < 0x7f && $0 != 0x22 && $0 != 0x5c }
    }

    /// The rule for `port`, or nil while the draft has a problem. Its id comes from what it
    /// names, so the same rule added twice is refused as taken.
    public func rule(port: UInt16) -> Rule? {
        guard problem == nil else { return nil }
        let field = fieldKey.isEmpty ? nil : FieldMatch(key: fieldKey, op: fieldOp, values: cleanedValues)
        let named = "\(action.rawValue)|\(method)|\(path)|\(fieldKey)|\(fieldOp.rawValue)|\(cleanedValues.joined(separator: "\u{1f}"))"
        return Rule(
            id: "service-\(port)-\(Self.fingerprint(named))", action: action, host: "", method: method, path: path,
            service: port, field: field)
    }

    /// Eight hex digits of FNV-1a over `text`: stable, and short enough for a rule's id.
    static func fingerprint(_ text: String) -> String {
        var hash: UInt32 = 0x811c9dc5
        for byte in text.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 0x01000193
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: 8 - hex.count) + hex
    }
}

/// What a computer's row and rules say of the services it is granted.
public struct ServiceView: Hashable, Sendable {
    public let grant: ServiceGrant
    /// Every rule of this service, in the order they were added.
    public let rules: [Rule]

    public var rulesCount: Int { rules.count }
    public var allCalls: Bool { ServiceRuleText.hasAllCalls(rules) }
    /// The rules other than the one of "All calls".
    public var limitingRules: [Rule] { rules.filter { !$0.isAllCalls } }

    /// Whether a service with these rules refuses every call: none allows or holds one, so each
    /// call meets the default refusal or a deny.
    public static func refusesEveryCall(_ rules: [Rule]) -> Bool {
        !rules.contains { $0.action == .allow || $0.action == .hold }
    }

    /// The services of `computer` as its row and the rules show them, by port.
    public static func of(computer row: ComputerRow, rules rows: [RuleRow]) -> [ServiceView] {
        row.services.sorted { $0.port < $1.port }.map {
            ServiceView(grant: $0, rules: ServiceRuleText.rules(of: row.id, port: $0.port, in: rows))
        }
    }
}

extension AskAction {
    /// The answers a held call to a service takes: Allow once or Deny, never a rule
    /// (`once_only`).
    public static let serviceAnswers: [AskAction] = [.allowOnce, .deny]
}

/// What the record says of a computer's channel to a port of your Mac: your grant and your revoke,
/// and the boundary's lines (`engine/src/helper/boundary/service.zig`) as the record stores them:
/// `service` for a connection opened or refused, `service_call` for each call it decided, with
/// its port, label, method, path, verdict, why and rule, and `header_set` / `header_removed` for
/// what it changed in that call's headers (`Host` set, `Origin` removed).
public enum ServiceRecordText {
    private static func port(_ v: JSONValue?) -> String? {
        switch v {
        case .int(let i)?: String(i)
        case .uint(let u)?: String(u)
        case .string(let s)?: s
        default: nil
        }
    }

    /// The words for a line of a computer of `host` that is about a service, or nil when it is not.
    public static func text(of line: RecordLine, on host: HostID = .local) -> String? {
        let f = line.fields
        let place = host.placed("this Mac")
        if let action = f["action"]?.stringValue {
            switch action {
            case "grant_service":
                return "Let this computer reach port \(port(f["port"]) ?? "") on \(place)" + (f["name"]?.stringValue.map { ", as \($0)" } ?? "")
            case "revoke_service":
                return "Took back port \(port(f["port"]) ?? "") of \(place)" + (f["name"]?.stringValue.map { " (\($0))" } ?? "")
            default: break
            }
        }
        switch line.kind {
        case .event(.serviceGranted):
            var p = port(f["port"])
            var name = f["name"]?.stringValue
            if case .object(let grant)? = f["grant"] {
                p = port(grant["port"]) ?? p
                name = grant["name"]?.stringValue ?? name
            }
            return "Let this computer reach port \(p ?? "") on \(place)" + (name.map { ", as \($0)" } ?? "")
        case .event(.serviceRevoked):
            return "Took back port \(port(f["port"]) ?? "") of \(place)"
        case .service:
            return channel(f, name: line.label)
        case .serviceCall:
            return call(f, name: line.label)
        case .headerSet:
            let name = f["name"]?.stringValue ?? "header"
            return "\(name.capitalized) set on call \(port(f["call"]) ?? "") to port \(port(f["port"]) ?? "")"
                + (f["was"]?.stringValue.map { " (was \($0))" } ?? "")
        case .headerRemoved:
            let name = f["name"]?.stringValue ?? "header"
            let count: String = switch f["count"] {
            case .int(let n)? where n > 1: " (\(n))"
            case .uint(let n)? where n > 1: " (\(n))"
            default: ""
            }
            return "\(name.capitalized) removed from call \(port(f["call"]) ?? "") to port \(port(f["port"]) ?? "")\(count)"
        default:
            return nil
        }
    }

    /// The boundary's word for why, in plain words: `not-granted` reads `not granted`.
    private static func words(_ why: String) -> String { why.replacingOccurrences(of: "-", with: " ") }

    /// `Channel to port 11434 (ollama) opened`, or `Channel to port 9999 refused: not granted`.
    private static func channel(_ f: [String: JSONValue], name: String?) -> String {
        let named = name.map { " (\($0))" } ?? ""
        let out = "Channel to port \(port(f["port"]) ?? "")\(named)"
        if f["way"]?.stringValue == "opened" { return out + " opened" }
        let why = f["why"]?.stringValue ?? ""
        return out + " refused" + (why.isEmpty ? "" : ": \(words(why))")
    }

    /// The verdict as said: the boundary writes `allow`, `deny`, `refused` (whatever the rules
    /// say, or by Ravine's limit) and `cut` (its grant taken back before it was forwarded).
    static func verdict(_ v: String) -> String {
        switch v {
        case "allow": "allowed"
        case "deny": "denied"
        default: v
        }
    }

    /// `Call to port 11434 (ollama): POST /api/chat, allowed by chat (model llama3.2)`.
    private static func call(_ f: [String: JSONValue], name: String?) -> String {
        let named = name.map { " (\($0))" } ?? ""
        let what = [f["method"]?.stringValue, f["path"]?.stringValue].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        var out = "Call to port \(port(f["port"]) ?? "")\(named)"
        if !what.isEmpty { out += ": \(what)" }
        if let v = f["verdict"]?.stringValue { out += ", \(verdict(v))" }
        if f["by"]?.stringValue == "you" {
            out += " by you"
        } else if let rule = f["rule"]?.stringValue, !rule.isEmpty {
            out += " by \(rule)"
        } else if let why = f["why"]?.stringValue, !why.isEmpty {
            out += ": \(words(why))"
        }
        if let key = f["field"]?.stringValue, !key.isEmpty {
            out += " (\(key) " + (f["value"]?.stringValue ?? "unclear") + ")"
        }
        return out
    }
}

extension ExtensionList {
    /// The ports of your Mac the presets of extension `id` name; none for one that names none or
    /// that the list does not hold.
    public func servicePresets(of id: String) -> [ExtensionServicePreset] {
        extensions.first { $0.id == id }?.grants?.servicePresets ?? []
    }
}
