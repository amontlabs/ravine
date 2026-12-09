import Foundation
@testable import RavineClient

@testable import RavineAppCore

/// The extensions a `FakeEngine` holds, as the engine's registry does: the shipped ones of a real
/// engine's list (`extensions_list.json`), and the ones imported since, each as the JSON of its
/// summary without its installations, which the state's rows say.
struct FakeExtensionStore: @unchecked Sendable {
    var shipped: [[String: Any]]
    var imported: [[String: Any]] = []
    /// Whether the store of imported extensions was read, and why not.
    var refused: String?
    /// Each panel's folded view, by `extension/panel`, in place of the fixture's.
    var panelOverrides: [String: [String: Any]] = [:]
    private var lastDigest = 0

    init() {
        let list = (try? JSONSerialization.jsonObject(with: Wire.fixture("extensions_list.json"))) as? [String: Any]
        shipped = ((list?["extensions"] as? [[String: Any]]) ?? []).filter { $0["origin"] as? String == "shipped" }
            .map { e in e.filter { $0.key != "installations" } }
    }

    var held: [[String: Any]] { shipped + imported }

    func summary(_ id: String) -> [String: Any]? { held.first { $0["id"] as? String == id } }

    func digest(_ id: String) -> String? { summary(id)?["digest"] as? String }

    mutating func nextDigest() -> String {
        lastDigest += 1
        return String(format: "%064x", lastDigest)
    }
}

extension FakeEngine {
    // -----------------------------------------------------------------------------------------
    // Reads
    // -----------------------------------------------------------------------------------------

    /// The engine's list: every extension held, with the computers each is installed on, and one
    /// `missing` row for each id computers have rows of that the store no longer holds.
    func extensionList() -> ExtensionList {
        func installations(_ id: String) -> [[String: Any]] {
            state.extensions.filter { $0.id == id }.map { ["computer": $0.computer, "digest": $0.digest, "enabled": $0.enabled] }
        }
        var rows = extensionStore.held.map { e -> [String: Any] in
            var e = e
            e["installations"] = installations(e["id"] as? String ?? "")
            return e
        }
        let held = Set(extensionStore.held.compactMap { $0["id"] as? String })
        for id in Set(state.extensions.map(\.id)).subtracting(held).sorted() {
            rows.append(["id": id, "origin": "missing", "installations": installations(id)])
        }
        let store: [String: Any] = ["loaded": extensionStore.refused == nil, "refused": extensionStore.refused ?? NSNull()]
        return Wire.decode(ExtensionList.self, ["store": store, "extensions": rows] as [String: Any])
    }

    /// An extension as `ravine_extensions_inspect` shows it: its grants, its files, and, for a
    /// computer, everything its manifest brings that the computer lacks.
    func extensionInspect(id: String, computer c: UInt64?) throws(RavineError) -> ExtensionInspect {
        guard let summary = extensionStore.summary(id), let grants = summary["grants"] as? [String: Any] else {
            throw .failed(.unknownExtension, message: "unknown_extension")
        }
        var object: [String: Any] = [
            "id": id, "origin": summary["origin"] ?? "shipped", "digest": summary["digest"] ?? "",
            "manifest": ["id": id, "kind": "declarative"], "grants": grants,
            "grants_text": "\(summary["name"] as? String ?? id) (\(id)): data only, makes no computer",
            "files": [["name": "manifest.json", "text": "{\n  \"id\": \"\(id)\"\n}\n"]]
                + ((grants["decoders"] as? [String]) ?? []).map { ["name": $0, "text": "reading \(id)\n"] },
            "plan": NSNull(),
        ]
        if let c {
            guard let i = index(c) else { throw .failed(.unknownComputer, message: "") }
            let row = state.extensions.first { $0.computer == c && $0.id == id }
            let comp = state.computers[i]
            let rules = ((grants["rules"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
            let enabled = row?.enabled == true
            object["plan"] = [
                "computer": c, "installed": row != nil, "enabled": enabled,
                "hosts_to_allow": ((grants["hosts_to_allow"] as? [String]) ?? []).filter { !comp.hosts.contains($0) },
                "hosts_to_read": ((grants["hosts_to_read"] as? [String]) ?? []).filter { !comp.readHosts.contains($0) },
                "rules_to_add": enabled ? [] : rules.map { ["id": $0["id"] ?? "", "action": $0["action"] ?? "", "host": $0["host"] ?? ""] },
                "rules_replaced": [[String: Any]](),
            ] as [String: Any]
        }
        let data: Data
        do { data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) } catch {
            throw .decodingFailed("fake inspect")
        }
        return try ExtensionInspect.decode(data)
    }

    func panelList(where screen: PanelWhere?) -> PanelList {
        let list = Wire.decode(PanelList.self, (try? JSONSerialization.jsonObject(with: Wire.fixture("panels_list.json"))) ?? [:])
        let held = Set(extensionStore.held.compactMap { $0["id"] as? String })
        let rows = list.panels.filter { held.contains($0.extension) && (screen == nil || $0.where == screen) }
        return Wire.decode(PanelList.self, ["panels": rows.map {
            ["extension": $0.extension, "panel": $0.panel, "title": $0.title ?? NSNull(), "where": $0.where?.rawValue ?? NSNull(),
             "refused": $0.refused ?? NSNull()] as [String: Any]
        }] as [String: Any])
    }

    /// A panel over the record of computer `c`: the real engine's fold of the Anthropic panel,
    /// with `read` set to how many lines the computer's record holds now, so a fold of a record
    /// that grew differs. A test may put a view of its own in its place.
    func panelView(computer c: UInt64, extension ext: String, panel: String) throws(RavineError) -> PanelView {
        guard index(c) != nil else { throw .failed(.unknownComputer, message: "") }
        guard extensionStore.summary(ext) != nil else { throw .failed(.unknownExtension, message: "") }
        var object = extensionStore.panelOverrides["\(ext)/\(panel)"]
            ?? ((try? JSONSerialization.jsonObject(with: Wire.fixture("panels_show.json"))) as? [String: Any]) ?? [:]
        object["id"] = panel
        object["read"] = recordLines(c).count
        return Wire.decode(PanelView.self, object)
    }

    // -----------------------------------------------------------------------------------------
    // Calls
    // -----------------------------------------------------------------------------------------

    /// As the core: an import keeps the manifest and changes no computer. A manifest that asks
    /// for a tool, or is not JSON, is refused with the reason and the path to the part refused;
    /// an id already held is refused too.
    func importExtension(_ client: FakeClient, _ manifest: Data) throws(RavineError) -> ExtensionImportResult {
        if locked({ client.closed }) { throw .failed(.handleClosed, message: "handle_closed") }
        return locked { () -> ExtensionImportResult in
            extensionCalls.append("import")
            guard let object = (try? JSONSerialization.jsonObject(with: manifest)) as? [String: Any] else {
                return .refused(ExtensionImportRefusal(code: .manifestRefused, reason: "notJson", field: ""))
            }
            if let tools = object["tools"] as? [Any], !tools.isEmpty {
                return .refused(ExtensionImportRefusal(code: .manifestRefused, reason: "unknownTool", field: "tools[0]"))
            }
            guard let id = object["id"] as? String, !id.isEmpty else {
                return .refused(ExtensionImportRefusal(code: .manifestRefused, reason: "missingField", field: "id"))
            }
            if let held = extensionStore.summary(id) {
                let code: RavineErrorCode = held["origin"] as? String == "shipped" ? .shippedWithRavine : .alreadyImported
                return .refused(ExtensionImportRefusal(code: code, reason: code == .shippedWithRavine ? "shippedWithRavine" : "alreadyImported", field: "id"))
            }
            let presets = object["presets"] as? [String: Any] ?? [:]
            let digest = extensionStore.nextDigest()
            let name = object["name"] as? String ?? id
            let grants: [String: Any] = [
                "id": id, "name": name, "digest": digest, "kind": "declarative", "needs_computer": false,
                "hosts_to_allow": presets["hosts"] ?? [String](), "hosts_to_read": presets["read"] ?? [String](),
                "secret_templates": ((presets["secrets"] as? [[String: Any]]) ?? []).map { t in
                    ["template": t["template"] ?? "", "env_var": t["env_var"] ?? "", "hosts": t["hosts"] ?? [String](),
                     "places": t["places"] ?? [String](), "known_prefix": t["known_prefix"] ?? ""] as [String: Any]
                },
                "rules": ["allow": 0, "hold": 0, "deny": 0, "list": [[String: Any]]()],
                "decoders": [String](), "panels": [String](), "tools": [String](),
            ]
            extensionStore.imported.append([
                "id": id, "origin": "imported", "name": name, "about": object["about"] ?? NSNull(), "digest": digest, "grants": grants,
            ])
            return .imported(id: id, digest: digest)
        }
    }

    /// As the core: installs the extension the first time on the computer, confirming the digest
    /// shown, and applies its hosts and reading defaults once the operation ends.
    func installExtension(_ c: UInt64, _ id: String, _ shown: String) throws(RavineError) -> RavineAcceptedResult {
        guard index(c) != nil else { throw .failed(.unknownComputer, message: "") }
        guard let summary = extensionStore.summary(id), let digest = summary["digest"] as? String else {
            throw .failed(.unknownExtension, message: "")
        }
        guard shown == digest else { throw .failed(.changedSinceShown, message: "") }
        guard !state.extensions.contains(where: { $0.computer == c && $0.id == id }) else {
            throw .failed(.extensionInstalled, message: "")
        }
        let grants = summary["grants"] as? [String: Any] ?? [:]
        let allow = (grants["hosts_to_allow"] as? [String]) ?? []
        let read = (grants["hosts_to_read"] as? [String]) ?? []
        let op = start(.installExtension, computer: c, holds: false, widening: true) { e, outcome in
            guard outcome == .done, let i = e.index(c) else { return [] }
            var events: [(RavineEventKind, [String: Any])] = []
            for host in allow where !e.state.computers[i].hosts.contains(host) {
                e.state.computers[i].hosts.append(host)
                events.append((.hostAllowed, ["computer": c, "host": host]))
            }
            for host in read where !e.state.computers[i].readHosts.contains(host) {
                e.state.computers[i].readHosts.append(host)
                events.append((.hostRead, ["computer": c, "host": host]))
            }
            let row = FakeState.ExtensionInstall(computer: c, id: id, digest: digest, enabled: true)
            e.state.extensions.append(row)
            events.append((.extensionRow, ["computer": c, "id": id, "digest": digest, "enabled": true]))
            return events
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    func enableExtension(_ c: UInt64, _ id: String, _ shown: String) throws(RavineError) -> RavineAcceptedResult {
        guard let at = state.extensions.firstIndex(where: { $0.computer == c && $0.id == id }) else {
            throw .failed(.extensionNotInstalled, message: "")
        }
        guard let digest = extensionStore.digest(id) else { throw .failed(.unknownExtension, message: "") }
        guard shown == digest else { throw .failed(.changedSinceShown, message: "") }
        if state.extensions[at].enabled { return RavineAcceptedResult() }
        let op = start(.enableExtension, computer: c, holds: false, widening: true) { e, outcome in
            guard outcome == .done, let at = e.state.extensions.firstIndex(where: { $0.computer == c && $0.id == id }) else { return [] }
            e.state.extensions[at].enabled = true
            e.state.extensions[at].digest = digest
            return [(.extensionRow, ["computer": c, "id": id, "digest": digest, "enabled": true])]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    func disableExtension(_ c: UInt64, _ id: String) throws(RavineError) -> RavineAcceptedResult {
        guard let at = state.extensions.firstIndex(where: { $0.computer == c && $0.id == id }) else {
            throw .failed(.extensionNotInstalled, message: "")
        }
        if !state.extensions[at].enabled { return RavineAcceptedResult() }
        let op = start(.disableExtension, computer: c, holds: false) { e, outcome in
            guard outcome == .done, let at = e.state.extensions.firstIndex(where: { $0.computer == c && $0.id == id }) else { return [] }
            e.state.extensions[at].enabled = false
            let row = e.state.extensions[at]
            return [(.extensionRow, ["computer": c, "id": id, "digest": row.digest, "enabled": false])]
        }
        return RavineAcceptedResult(op: op, computer: c)
    }

    /// As the core: removes an imported extension, or the rows of a missing one, once no computer
    /// has it enabled. A shipped extension is never removed.
    func removeExtension(_ id: String) throws(RavineError) -> RavineAcceptedResult {
        let summary = extensionStore.summary(id)
        if summary?["origin"] as? String == "shipped" { throw .failed(.shippedWithRavine, message: "") }
        let rows = state.extensions.filter { $0.id == id }
        guard summary != nil || !rows.isEmpty else { throw .failed(.unknownExtension, message: "") }
        if rows.contains(where: \.enabled) { throw .failed(.extensionEnabled, message: "") }
        extensionStore.imported.removeAll { $0["id"] as? String == id }
        state.extensions.removeAll { $0.id == id }
        input(rows.map { (.extensionRowRemoved, ["computer": $0.computer, "id": id]) })
        return RavineAcceptedResult()
    }
}
