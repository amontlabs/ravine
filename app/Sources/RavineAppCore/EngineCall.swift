import RavineClient

// The calls of the engine as a presenter is asked for them and says them back: `{"kind":GROUP,"data":
// {"kind":CALL,"data":{...}}}`, with the names of `ravine_client.h`'s functions.

private struct EngineCall {
    let group: String
    let name: String
    let data: JSONValue

    init(_ group: String, _ name: String, _ data: [String: JSONValue?]) {
        (self.group, self.name, self.data) = (group, name, .members(data))
    }

    var json: JSONValue { .of(group, .of(name, data)) }
}

extension UserAction {
    /// The call that carries it out. The value of a secret is never in it: it is handed over beside.
    var engineCall: JSONValue {
        let call: EngineCall = switch self {
        case .setUpComputer(let name, let mode): EngineCall("computers", "setup", ["name": .string(name), "network_mode": .string(mode.rawValue)])
        case .setUpComputerWithCopyIn(let name, let mode, let copyIn):
            EngineCall("computers", "setup", ["name": .string(name), "network_mode": .string(mode.rawValue), "copy_in": copyIn.json])
        case .importFiles(let c, let spec): EngineCall("computers", "import", ["computer": .uint(c), "spec": spec.json])
        case .start(let c): EngineCall("computers", "start", ["computer": .uint(c)])
        case .stop(let c): EngineCall("computers", "stop", ["computer": .uint(c)])
        case .pause(let c): EngineCall("computers", "pause", ["computer": .uint(c)])
        case .resume(let c): EngineCall("computers", "resume", ["computer": .uint(c)])
        case .drop(let c): EngineCall("computers", "drop", ["computer": .uint(c)])
        case .setNetworkMode(let c, let mode): EngineCall("network", "set_mode", ["computer": .uint(c), "mode": .string(mode.rawValue)])
        case .allowHost(let c, let host): EngineCall("network", "allow_host", ["computer": .uint(c), "host": .string(host)])
        case .revokeHost(let c, let host): EngineCall("network", "revoke_host", ["computer": .uint(c), "host": .string(host)])
        case .readHost(let c, let host): EngineCall("network", "read_host", ["computer": .uint(c), "host": .string(host)])
        case .unreadHost(let c, let host): EngineCall("network", "unread_host", ["computer": .uint(c), "host": .string(host)])
        case .addSecret(let name, let hosts, _):
            EngineCall("secrets", "add", ["name": .string(name), "allowed_hosts": .array(hosts.map(JSONValue.string))])
        case .attachSecret(let s, let c, let env):
            EngineCall("secrets", "attach", ["secret": .uint(s), "computer": .uint(c), "env_var": .string(env)])
        case .detachSecret(let s, let c): EngineCall("secrets", "detach", ["secret": .uint(s), "computer": .uint(c)])
        case .deleteSecret(let s): EngineCall("secrets", "delete", ["secret": .uint(s)])
        case .createCheckpoint(let c, let label): EngineCall("checkpoints", "create", ["computer": .uint(c), "label": label.map(JSONValue.string)])
        case .restoreCheckpoint(let c, let cp): EngineCall("checkpoints", "restore", ["computer": .uint(c), "checkpoint": .uint(cp)])
        case .fork(let c, let cp, let name):
            EngineCall("checkpoints", "fork", ["computer": .uint(c), "checkpoint": .uint(cp), "name": .string(name)])
        case .approveLink(let l): EngineCall("links", "approve", ["link": .uint(l)])
        case .denyLink(let l): EngineCall("links", "deny", ["link": .uint(l)])
        case .openPort(let c, let port, let kind):
            EngineCall("ports", "open", ["computer": .uint(c), "guest_port": .uint(UInt64(port)), "kind": .string(kind.rawValue)])
        case .closePort(let p): EngineCall("ports", "close", ["port": .uint(p)])
        case .grantPorts(let c, let first, let last):
            EngineCall("ports", "grant", ["computer": .uint(c), "first": .uint(UInt64(first)), "last": .uint(UInt64(last))])
        case .revokePorts(let c, let first, let last):
            EngineCall("ports", "revoke", ["computer": .uint(c), "first": .uint(UInt64(first)), "last": .uint(UInt64(last))])
        case .setAskUnlisted(let c, let on): EngineCall("network", "ask_unlisted", ["computer": .uint(c), "on": .bool(on)])
        case .answerAsk(let c, let fingerprint, let line, let action, let revision):
            EngineCall("network", "answer_ask", [
                "computer": .uint(c), "fingerprint": .string(fingerprint), "line": .uint(UInt64(line)), "action": .string(action.rawValue),
                "revision": .uint(revision),
            ])
        case .dismissAsk(let c, let fingerprint, let line):
            EngineCall("network", "dismiss_ask", ["computer": .uint(c), "fingerprint": .string(fingerprint), "line": .uint(UInt64(line))])
        case .installExtension(let c, let id, let digest):
            EngineCall("extensions", "install", ["computer": .uint(c), "id": .string(id), "shown_digest": .string(digest)])
        case .enableExtension(let c, let id, let digest):
            EngineCall("extensions", "enable", ["computer": .uint(c), "id": .string(id), "shown_digest": .string(digest)])
        case .disableExtension(let c, let id): EngineCall("extensions", "disable", ["computer": .uint(c), "id": .string(id)])
        case .removeExtension(let id): EngineCall("extensions", "remove", ["id": .string(id)])
        case .grantService(let c, let port, let name):
            EngineCall("network", "grant_service", ["computer": .uint(c), "port": .uint(UInt64(port)), "name": .string(name)])
        case .revokeService(let c, let port): EngineCall("network", "revoke_service", ["computer": .uint(c), "port": .uint(UInt64(port))])
        case .addServiceRule(let c, let rule): EngineCall("network", "add_rule", ["computer": .uint(c), "rule": rule.json])
        case .removeServiceRule(let c, let id): EngineCall("network", "remove_rule", ["computer": .uint(c), "id": .string(id)])
        }
        return call.json
    }

    /// The action `call` carries out; nil for one the app never asks for. A secret it adds comes back with no
    /// value.
    init?(engineCall call: JSONValue) {
        guard let group = call["kind"]?.stringValue, let name = call["data"]?["kind"]?.stringValue, let data = call["data"]?["data"] else { return nil }
        func text(_ key: String) -> String? { data[key]?.stringValue }
        func id(_ key: String) -> UInt64? { data[key]?.uint64Value }
        func small<N: FixedWidthInteger>(_ key: String, _: N.Type) -> N? { id(key).flatMap(N.init(exactly:)) }
        let of: UserAction? = switch (group, name) {
        case ("computers", "setup"):
            if let name = text("name"), let mode = text("network_mode").flatMap(NetworkMode.init) {
                if let copyIn = data["copy_in"] {
                    ImportSpec(json: copyIn).map { .setUpComputerWithCopyIn(name: name, networkMode: mode, copyIn: $0) }
                } else { .setUpComputer(name: name, networkMode: mode) }
            } else { nil }
        case ("computers", "import"):
            if let c = id("computer"), let spec = data["spec"].flatMap(ImportSpec.init(json:)) { .importFiles(computer: c, spec: spec) } else { nil }
        case ("computers", "start"): id("computer").map { .start(computer: $0) }
        case ("computers", "stop"): id("computer").map { .stop(computer: $0) }
        case ("computers", "pause"): id("computer").map { .pause(computer: $0) }
        case ("computers", "resume"): id("computer").map { .resume(computer: $0) }
        case ("computers", "drop"): id("computer").map { .drop(computer: $0) }
        case ("network", "set_mode"):
            if let c = id("computer"), let mode = text("mode").flatMap(NetworkMode.init) { .setNetworkMode(computer: c, mode: mode) } else { nil }
        case ("network", "allow_host"): if let c = id("computer"), let host = text("host") { .allowHost(computer: c, host: host) } else { nil }
        case ("network", "revoke_host"): if let c = id("computer"), let host = text("host") { .revokeHost(computer: c, host: host) } else { nil }
        case ("network", "read_host"): if let c = id("computer"), let host = text("host") { .readHost(computer: c, host: host) } else { nil }
        case ("network", "unread_host"): if let c = id("computer"), let host = text("host") { .unreadHost(computer: c, host: host) } else { nil }
        case ("secrets", "add"):
            text("name").map { .addSecret(name: $0, allowedHosts: data["allowed_hosts"]?.items.compactMap(\.stringValue) ?? [], value: SecretBytes(count: 0)) }
        case ("secrets", "attach"):
            if let s = id("secret"), let c = id("computer"), let env = text("env_var") { .attachSecret(secret: s, computer: c, envVar: env) } else { nil }
        case ("secrets", "detach"): if let s = id("secret"), let c = id("computer") { .detachSecret(secret: s, computer: c) } else { nil }
        case ("secrets", "delete"): id("secret").map { .deleteSecret(secret: $0) }
        case ("checkpoints", "create"): id("computer").map { .createCheckpoint(computer: $0, name: text("label")) }
        case ("checkpoints", "restore"):
            if let c = id("computer"), let cp = id("checkpoint") { .restoreCheckpoint(computer: c, checkpoint: cp) } else { nil }
        case ("checkpoints", "fork"):
            if let c = id("computer"), let cp = id("checkpoint"), let name = text("name") { .fork(computer: c, checkpoint: cp, name: name) } else { nil }
        case ("links", "approve"): id("link").map { .approveLink(link: $0) }
        case ("links", "deny"): id("link").map { .denyLink(link: $0) }
        case ("ports", "open"):
            if let c = id("computer"), let port = small("guest_port", UInt16.self), let kind = text("kind").flatMap(PortKind.init) {
                .openPort(computer: c, guestPort: port, kind: kind)
            } else { nil }
        case ("ports", "close"): id("port").map { .closePort(port: $0) }
        case ("ports", "grant"), ("ports", "revoke"):
            if let c = id("computer"), let first = small("first", UInt16.self), let last = small("last", UInt16.self) {
                name == "grant" ? .grantPorts(computer: c, first: first, last: last) : .revokePorts(computer: c, first: first, last: last)
            } else { nil }
        case ("network", "ask_unlisted"): if let c = id("computer"), let on = data["on"]?.boolValue { .setAskUnlisted(computer: c, on: on) } else { nil }
        case ("network", "answer_ask"):
            if let c = id("computer"), let fingerprint = text("fingerprint"), let line = small("line", UInt32.self),
               let action = text("action").flatMap(AskAction.init), let revision = id("revision") {
                .answerAsk(computer: c, fingerprint: fingerprint, line: line, action: action, revision: revision)
            } else { nil }
        case ("network", "dismiss_ask"):
            if let c = id("computer"), let fingerprint = text("fingerprint"), let line = small("line", UInt32.self) {
                .dismissAsk(computer: c, fingerprint: fingerprint, line: line)
            } else { nil }
        case ("extensions", "install"), ("extensions", "enable"):
            if let c = id("computer"), let of = text("id"), let digest = text("shown_digest") {
                name == "install" ? .installExtension(computer: c, id: of, shownDigest: digest) : .enableExtension(computer: c, id: of, shownDigest: digest)
            } else { nil }
        case ("extensions", "disable"): if let c = id("computer"), let of = text("id") { .disableExtension(computer: c, id: of) } else { nil }
        case ("extensions", "remove"): text("id").map { .removeExtension(id: $0) }
        case ("network", "grant_service"):
            if let c = id("computer"), let port = small("port", UInt16.self), let name = text("name") {
                .grantService(computer: c, port: port, name: name)
            } else { nil }
        case ("network", "revoke_service"):
            if let c = id("computer"), let port = small("port", UInt16.self) { .revokeService(computer: c, port: port) } else { nil }
        case ("network", "add_rule"):
            if let c = id("computer"), let rule = data["rule"].flatMap(Rule.init(json:)) { .addServiceRule(computer: c, rule: rule) } else { nil }
        case ("network", "remove_rule"): if let c = id("computer"), let rule = text("id") { .removeServiceRule(computer: c, id: rule) } else { nil }
        default: nil
        }
        guard let of else { return nil }
        self = of
    }
}

extension ImportSpec {
    fileprivate var json: JSONValue {
        .members([
            "source": .string(source), "dest": .string(dest), "include_ignored": .bool(includeIgnored), "include_env": .bool(includeEnv),
            "https_remotes": .bool(httpsRemotes),
        ])
    }

    fileprivate init?(json: JSONValue) {
        guard let source = json["source"]?.stringValue, let dest = json["dest"]?.stringValue else { return nil }
        func flag(_ key: String) -> Bool { json[key]?.boolValue ?? false }
        self.init(source: source, dest: dest, includeIgnored: flag("include_ignored"), includeEnv: flag("include_env"), httpsRemotes: flag("https_remotes"))
    }
}

extension Rule {
    fileprivate var json: JSONValue {
        let tool: JSONValue = switch tool {
        case .none: .of("none")
        case .any: .of("any")
        case .equals(let kind): .of("equals", .string(kind))
        case .versionedPrefix(let kind): .of("versioned_prefix", .string(kind))
        }
        return .members([
            "id": .string(id), "action": .string(action.rawValue), "host": .string(host), "method": .string(method), "path": .string(path),
            "reason": .string(reason), "tool": tool, "extension": .string(self.extension), "service": .uint(UInt64(service)),
            "field": field.map { .members(["key": .string($0.key), "op": .string($0.op.rawValue), "values": .array($0.values.map(JSONValue.string))]) },
        ])
    }

    fileprivate init?(json: JSONValue) {
        func text(_ key: String) -> String { json[key]?.stringValue ?? "" }
        guard let id = json["id"]?.stringValue, let action = json["action"]?.stringValue.flatMap(RuleAction.init) else { return nil }
        let kind = json["tool"]?["data"]?.stringValue ?? ""
        let tool: ToolMatch = switch json["tool"]?["kind"]?.stringValue {
        case "any": .any
        case "equals": .equals(kind)
        case "versioned_prefix": .versionedPrefix(kind)
        default: .none
        }
        let field = json["field"].flatMap { field in
            field["op"]?.stringValue.flatMap(FieldOp.init).map {
                FieldMatch(key: field["key"]?.stringValue ?? "", op: $0, values: field["values"]?.items.compactMap(\.stringValue) ?? [])
            }
        }
        self.init(
            id: id, action: action, host: text("host"), method: text("method"), path: text("path"), reason: text("reason"), tool: tool,
            extension: text("extension"), service: json["service"]?.uint64Value.flatMap(UInt16.init(exactly:)) ?? 0, field: field)
    }
}

extension HistoryRevertAction {
    /// The revert `call` is in the history `history`; nil for a call that is none.
    init?(engineCall call: JSONValue, history: String) {
        let of: Call? = switch UserAction(engineCall: call) {
        case .restoreCheckpoint(let c, let cp): .restoreCheckpoint(computer: c, checkpoint: cp)
        case .revokeHost(let c, let host): .revokeHost(computer: c, host: host)
        case .readHost(let c, let host): .readHost(computer: c, host: host)
        case .unreadHost(let c, let host): .unreadHost(computer: c, host: host)
        case .setNetworkMode(let c, let mode): .setNetworkMode(computer: c, mode: mode)
        case .detachSecret(let s, let c): .detachSecret(secret: s, computer: c)
        case .revokeService(let c, let port): .revokeService(computer: c, port: port)
        default: nil
        }
        guard let of else { return nil }
        self.init(history: history, call: of)
    }
}
