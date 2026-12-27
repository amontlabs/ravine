import AppKit
import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The boundary dock, the secrets dock and the Settings window as AppKit has them: real views in a window
// far from every screen, over `PresenterBridge` + `TestPresenterBackend`, pressed as VoiceOver and LCU do.

/// A view in a window nobody sees. It is laid out only when a test asks for it, so a test can press what
/// was drawn before the engine changed.
@MainActor private final class Stage<Content: NSView> {
    let window: NSWindow
    let view: Content

    init(_ view: Content, height: CGFloat = 1_600) {
        _ = NSApplication.shared
        self.view = view
        window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: DesignTokens.Layout.dockWidth, height: height), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = Pane()
        content.pin(view)
        window.contentView = content
        draw()
    }

    func draw() {
        window.contentView?.needsLayout = true
        window.layoutIfNeeded()
    }

    /// Draws until `done` holds, as the frames after a change do.
    func shows(_ what: String, _ done: () -> Bool) async throws {
        try await waitUntil(what, timeout: .seconds(3)) {
            self.draw()
            return done()
        }
    }

    /// Every view on screen, those of an open menu among them.
    var views: [NSView] {
        func all(_ view: NSView) -> [NSView] { view.isHidden ? [] : [view] + view.subviews.flatMap(all) }
        return window.contentView.map(all) ?? []
    }

    var ids: [String] { views.map { $0.accessibilityIdentifier() }.filter { !$0.isEmpty } }
    func view(_ id: String) -> NSView? { views.first { $0.accessibilityIdentifier() == id } }
    func all<V: NSView>(_ type: V.Type) -> [V] { views.compactMap { $0 as? V } }
    var menu: MenuSurface? { all(MenuSurface.self).first }

    func button(_ label: String, in place: NSView? = nil) -> Pressable? {
        all(Pressable.self).first { $0.accessibilityLabel() == label && (place.map($0.isDescendant(of:)) ?? true) }
    }

    /// Every button that has a title shows it: one made without a title shows none given to it later.
    func expectEveryTitleToShow() {
        for button in all(OpticalButton.self) where !button.title.isEmpty {
            #expect(all(OpticalLabel.self).contains { $0.isDescendant(of: button) && $0.text == button.title }, "\(button.title)")
        }
    }

    func press(_ id: String) throws {
        let control = try #require((view(id) as? Pressable) ?? button(id), "no \(id) among \(ids)")
        #expect(control.accessibilityPerformPress(), "\(id) takes no press")
        draw()
    }

    func reads(_ words: String) -> Bool {
        views.contains { view in
            (view as? NSTextField)?.stringValue.contains(words) == true || view.accessibilityLabel()?.contains(words) == true
        }
    }

    /// The changes under way that show as dashed rows, as VoiceOver reads them.
    var ghosts: [String] { all(DockGhost.self).compactMap { $0.accessibilityLabel() } }

    /// Types `text` in the field `id` through its editor, as the keyboard does.
    func type(_ text: String, in id: String) throws {
        let field = try #require(view(id) as? NSTextField, "no field \(id)")
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        draw()
    }

    func close() {
        window.contentView = nil
        window.close()
    }
}

/// Self-contained in-memory presenter simulator for `AppKitDocksTests` supporting boundary & secrets actions.
private final class DocksSim: @unchecked Sendable {
    struct Comp {
        var id: UInt64
        var name: String
        var state: ComputerState
        var mode: NetworkMode
        var hosts: [String] = []
        var readHosts: [String] = []
        var askUnlisted = false
        var services: [ServiceGrant] = []
    }

    struct Secret {
        var id: UInt64
        var name: String
        var hosts: [String]
    }

    struct Attachment {
        var secret: UInt64
        var computer: UInt64
        var envVar: String
    }

    struct Port {
        var id: UInt64
        var computer: UInt64
        var guestPort: UInt16
        var hostPort: UInt16
        var kind: PortKind
        var state: PortState
        var grantedBy: PortGrantedBy
    }

    struct PendingOp {
        let id: UInt64
        let call: JSONValue
        let apply: @Sendable (DocksSim) -> Void
    }

    private let lock = NSLock()
    let backend: TestPresenterBackend
    let hostIndex: UInt32
    private var generation: UInt64 = 1
    private var seq: UInt64 = 1
    private var computers: [Comp] = []
    private var secrets: [Secret] = []
    private var attachments: [Attachment] = []
    private var ports: [Port] = []
    private var listeners: [(computer: UInt64, port: UInt16, loopbackOnly: Bool)] = []
    private var portGrants: [(computer: UInt64, first: UInt16, last: UInt16)] = []
    private var rules: [(computer: UInt64, rule: Rule)] = []
    private var operations: [(id: UInt64, computer: UInt64?, kind: OperationKind)] = []
    private var extensions: [(computer: UInt64, id: String, digest: String, enabled: Bool)] = []
    private var shippedExtensions: [[String: Any]] = []
    private var underWay: [JSONValue] = []
    private var ended: [JSONValue] = []
    private var sequences: [JSONValue] = []
    private var pendingOps: [PendingOp] = []
    private var heldActions: [(id: UInt64, call: JSONValue, action: UserAction)] = []
    private var nextComputerId: UInt64 = 1
    private var nextSecretId: UInt64 = 1
    private var nextPortId: UInt64 = 1
    private var nextGrantId: UInt64 = 1
    private var nextActionId: UInt64 = 1
    private var nextHostPort: UInt16 = 49152
    private var autoFinishStorage = false
    private var holdActionsStorage = false
    private var clientCallsStorage = 0
    private var crossHistoryCallsStorage = 0

    var autoFinish: Bool {
        get { lock.withLock { autoFinishStorage } }
        set { lock.withLock { autoFinishStorage = newValue } }
    }

    var holdActions: Bool {
        get { lock.withLock { holdActionsStorage } }
        set { lock.withLock { holdActionsStorage = newValue } }
    }

    var runningOpsCount: Int { lock.withLock { pendingOps.count + heldActions.count } }
    var clientCalls: Int { lock.withLock { clientCallsStorage } }
    var crossHistoryCalls: Int { lock.withLock { crossHistoryCallsStorage } }
    var history: String { lock.withLock { PresenterTestWire.historyHex(generation) } }

    init(backend: TestPresenterBackend, hostIndex: UInt32 = 0) {
        self.backend = backend
        self.hostIndex = hostIndex
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RavineClientTests/Fixtures/extensions_list.json")
        if let data = try? Data(contentsOf: url),
           let list = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rows = list["extensions"] as? [[String: Any]]
        {
            shippedExtensions = rows.filter { $0["origin"] as? String == "shipped" }.map { $0.filter { $0.key != "installations" } }
        }
        lock.withLock { stageLocked(notify: false) }
        backend.setActHandler { [weak self] recorded, _ throws(RavineError) in
            guard let self else { throw .failed(.handleClosed, message: "closed") }
            return try self.handle(recorded)
        }
    }

    func shippedDigest(_ id: String) -> String? {
        lock.withLock { shippedExtensions.first { $0["id"] as? String == id }?["digest"] as? String }
    }

    @discardableResult
    func addComputer(_ name: String, mode: NetworkMode = .limited, state: ComputerState = .stopped) -> UInt64 {
        lock.withLock {
            let id = nextComputerId
            nextComputerId += 1
            computers.append(Comp(id: id, name: name, state: state, mode: mode))
            seq += 1
            stageLocked(notify: true)
            return id
        }
    }

    @discardableResult
    func addSecret(_ name: String, hosts: [String] = ["api.github.com"]) -> UInt64 {
        lock.withLock {
            let id = nextSecretId
            nextSecretId += 1
            secrets.append(Secret(id: id, name: name, hosts: hosts))
            seq += 1
            stageLocked(notify: true)
            return id
        }
    }

    func setListeners(_ c: UInt64, _ list: [(UInt16, Bool)]) {
        lock.withLock {
            listeners.removeAll { $0.computer == c }
            for (port, loopback) in list { listeners.append((c, port, loopback)) }
            seq += 1
            stageLocked(notify: true)
        }
    }

    func addExternalOperation(computer: UInt64, kind: OperationKind) -> UInt64 {
        lock.withLock {
            let id = nextActionId
            nextActionId += 1
            operations.append((id, computer, kind))
            if kind == .revokeHost, let idx = computers.firstIndex(where: { $0.id == computer }) {
                computers[idx].hosts.removeAll()
            } else if kind == .setMode, let idx = computers.firstIndex(where: { $0.id == computer }) {
                computers[idx].mode = .closed
            }
            seq += 1
            stageLocked(notify: true)
            return id
        }
    }

    func addRule(computer: UInt64, _ rule: Rule) {
        lock.withLock {
            rules.append((computer, rule))
            seq += 1
            stageLocked(notify: true)
        }
    }

    func stageUnderWay(_ entries: [JSONValue]) {
        lock.withLock {
            underWay = entries
            stageLocked(notify: true)
        }
    }

    func runImmediate(_ actions: UserAction...) {
        lock.withLock {
            let prev = autoFinishStorage
            autoFinishStorage = true
            defer { autoFinishStorage = prev }
            for action in actions {
                let id = nextActionId
                nextActionId += 1
                _ = applyActionLocked(action, id: id, call: action.engineCall, recordEnd: false)
            }
            stageLocked(notify: true)
        }
    }

    func releaseActions() {
        lock.withLock {
            let held = heldActions
            heldActions.removeAll()
            for item in held {
                underWay.removeAll { $0["id"]?.uint64Value == item.id }
                _ = applyActionLocked(item.action, id: item.id, call: item.call, recordEnd: true)
            }
            stageLocked(notify: true)
        }
    }

    func finishAll() {
        lock.withLock {
            let pending = pendingOps
            pendingOps.removeAll()
            operations.removeAll()
            underWay.removeAll()
            for op in pending {
                op.apply(self)
                ended.append(.members([
                    "id": .uint(op.id), "call": op.call, "phase": .string("accepted"),
                    "end": .string("done"), "is_past": .bool(false),
                ]))
            }
            seq += 1
            stageLocked(notify: true)
        }
    }

    func rebuild() {
        lock.withLock {
            generation += 1
            seq = 1
            underWay.removeAll()
            ended.removeAll()
            sequences.removeAll()
            pendingOps.removeAll()
            heldActions.removeAll()
            operations.removeAll()
            stageLocked(notify: true)
        }
    }

    private func handle(_ recorded: TestPresenterBackend.RecordedAction) throws(RavineError) -> PresenterActed {
        lock.lock()
        defer { lock.unlock() }
        let current = PresenterTestWire.historyHex(generation)
        if let seen = recorded.history, seen != current {
            crossHistoryCallsStorage += 1
            throw .failed(.historyChanged, message: "history_changed")
        }
        clientCallsStorage += 1
        let id = nextActionId
        nextActionId += 1

        switch recorded.kind {
        case "call":
            guard let call = recorded.data, let action = UserAction(engineCall: call) else { return .queued(id) }
            if holdActionsStorage {
                heldActions.append((id, call, action))
                underWay.append(.members(["id": .uint(id), "call": call, "phase": .string("sending")]))
                stageLocked(notify: true)
                return .queued(id)
            }
            let result = applyActionLocked(action, id: id, call: call, recordEnd: true)
            stageLocked(notify: true)
            return result

        case "sequence":
            guard let steps = recorded.data?.items else { return .queued(id) }
            for step in steps {
                if let action = UserAction(engineCall: step) {
                    _ = applyActionLocked(action, id: nextActionId, call: step, recordEnd: false)
                    nextActionId += 1
                }
            }
            sequences.append(.members([
                "id": .uint(id), "steps": .uint(UInt64(steps.count)), "at": .uint(UInt64(steps.count)),
                "action": .uint(0), "state": .string("done"),
            ]))
            stageLocked(notify: true)
            return .queued(id)

        case "attach":
            guard let d = recorded.data,
                  let secretId = d["secret"]?.uint64Value,
                  let computerId = d["computer"]?.uint64Value,
                  let envVar = d["env_var"]?.stringValue
            else { return .queued(id) }
            let allow = d["allows_hosts"]?.boolValue ?? false
            let read = d["reads_hosts"]?.boolValue ?? false
            if let secret = secrets.first(where: { $0.id == secretId }),
               let idx = computers.firstIndex(where: { $0.id == computerId })
            {
                if allow {
                    for h in secret.hosts where !computers[idx].hosts.contains(h) { computers[idx].hosts.append(h) }
                }
                if read {
                    for h in secret.hosts where !computers[idx].readHosts.contains(h) { computers[idx].readHosts.append(h) }
                }
            }
            attachments.append(Attachment(secret: secretId, computer: computerId, envVar: envVar))
            sequences.append(.members([
                "id": .uint(id), "steps": .uint(1), "at": .uint(1), "action": .uint(0), "state": .string("done"),
            ]))
            seq += 1
            stageLocked(notify: true)
            return .queued(id)

        default:
            return .queued(id)
        }
    }

    private func applyActionLocked(_ action: UserAction, id: UInt64, call: JSONValue, recordEnd: Bool) -> PresenterActed {
        func completeNow() -> PresenterActed {
            if recordEnd {
                ended.append(.members(["id": .uint(id), "call": call, "phase": .string("accepted"), "end": .string("done"), "is_past": .bool(false)]))
            }
            seq += 1
            return .queued(id)
        }
        func queuePending(computer: UInt64?, kind: OperationKind, _ apply: @escaping @Sendable (DocksSim) -> Void) -> PresenterActed {
            if autoFinishStorage {
                apply(self)
                return completeNow()
            }
            operations.append((id, computer, kind))
            underWay.append(.members(["id": .uint(id), "call": call, "phase": .string("accepted"), "op": .uint(id)]))
            pendingOps.append(PendingOp(id: id, call: call, apply: apply))
            seq += 1
            return .queued(id)
        }

        switch action {
        case .start(let c):
            if let i = computers.firstIndex(where: { $0.id == c }) { computers[i].state = .running }
            return completeNow()

        case .setNetworkMode(let c, let mode):
            // Narrowings take effect in projection immediately; widenings apply when finished.
            let current = computers.first(where: { $0.id == c })?.mode ?? .closed
            let isNarrowing = (current == .open && mode != .open) || (current == .limited && mode == .closed)
            if isNarrowing, let i = computers.firstIndex(where: { $0.id == c }) { computers[i].mode = mode }
            return queuePending(computer: c, kind: .setMode) { sim in
                if let i = sim.computers.firstIndex(where: { $0.id == c }) { sim.computers[i].mode = mode }
            }

        case .setAskUnlisted(let c, let on):
            return queuePending(computer: c, kind: .setMode) { sim in
                if let i = sim.computers.firstIndex(where: { $0.id == c }) { sim.computers[i].askUnlisted = on }
            }

        case .allowHost(let c, let host):
            return queuePending(computer: c, kind: .allowHost) { sim in
                if let i = sim.computers.firstIndex(where: { $0.id == c }), !sim.computers[i].hosts.contains(host) {
                    sim.computers[i].hosts.append(host)
                }
            }

        case .revokeHost(let c, let host):
            if let i = computers.firstIndex(where: { $0.id == c }) { computers[i].hosts.removeAll { $0 == host } }
            return queuePending(computer: c, kind: .revokeHost) { _ in }

        case .readHost(let c, let host):
            return queuePending(computer: c, kind: .readHost) { sim in
                if let i = sim.computers.firstIndex(where: { $0.id == c }), !sim.computers[i].readHosts.contains(host) {
                    sim.computers[i].readHosts.append(host)
                }
            }

        case .unreadHost(let c, let host):
            if let i = computers.firstIndex(where: { $0.id == c }) { computers[i].readHosts.removeAll { $0 == host } }
            return queuePending(computer: c, kind: .unreadHost) { _ in }

        case .grantService(let c, let port, let name):
            let grantId = nextGrantId
            nextGrantId += 1
            return queuePending(computer: c, kind: .grantService) { sim in
                if let i = sim.computers.firstIndex(where: { $0.id == c }) {
                    sim.computers[i].services.append(ServiceGrant(port: port, name: name, grant: grantId))
                }
            }

        case .revokeService(let c, let port):
            if let i = computers.firstIndex(where: { $0.id == c }) {
                computers[i].services.removeAll { $0.port == port }
            }
            return queuePending(computer: c, kind: .revokeService) { _ in }

        case .addServiceRule(let c, let rule):
            rules.append((c, rule))
            return completeNow()

        case .removeServiceRule(let c, let rid):
            rules.removeAll { $0.computer == c && $0.rule.id == rid }
            return completeNow()

        case .openPort(let c, let guestPort, let kind):
            let pid = nextPortId
            nextPortId += 1
            let hp = nextHostPort
            nextHostPort &+= 1
            if autoFinishStorage {
                ports.append(Port(id: pid, computer: c, guestPort: guestPort, hostPort: hp, kind: kind, state: .open, grantedBy: .you))
                return completeNow()
            }
            ports.append(Port(id: pid, computer: c, guestPort: guestPort, hostPort: hp, kind: kind, state: .opening, grantedBy: .you))
            return queuePending(computer: c, kind: .openPort) { sim in
                if let i = sim.ports.firstIndex(where: { $0.id == pid }) { sim.ports[i].state = .open }
            }

        case .closePort(let pid):
            return queuePending(computer: nil, kind: .closePort) { sim in
                sim.ports.removeAll { $0.id == pid }
            }

        case .grantPorts(let c, let first, let last):
            portGrants.append((c, first, last))
            return completeNow()

        case .revokePorts(let c, let first, let last):
            portGrants.removeAll { $0.computer == c && $0.first == first && $0.last == last }
            return completeNow()

        case .addSecret(let name, let hosts, _):
            let sid = nextSecretId
            nextSecretId += 1
            secrets.append(Secret(id: sid, name: name, hosts: hosts))
            return completeNow()

        case .deleteSecret(let sid):
            return queuePending(computer: nil, kind: .deleteSecret) { sim in
                sim.secrets.removeAll { $0.id == sid }
                sim.attachments.removeAll { $0.secret == sid }
            }

        case .attachSecret(let sid, let c, let envVar):
            attachments.append(Attachment(secret: sid, computer: c, envVar: envVar))
            return completeNow()

        case .detachSecret(let sid, let c):
            attachments.removeAll { $0.secret == sid && $0.computer == c }
            return queuePending(computer: c, kind: .detachSecret) { _ in }

        case .installExtension(let c, let extId, let digest):
            extensions.append((c, extId, digest, true))
            return completeNow()

        default:
            return completeNow()
        }
    }

    private func stageLocked(notify: Bool) {
        let proj = PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(generation),
            seq: seq,
            computers: computers.map {
                PresenterTestWire.computerRow(
                    id: $0.id, name: $0.name, state: $0.state, networkMode: $0.mode,
                    hosts: $0.hosts, readHosts: $0.readHosts, askUnlisted: $0.askUnlisted, services: $0.services)
            },
            secrets: secrets.map { PresenterTestWire.secretRow(id: $0.id, name: $0.name, hosts: $0.hosts) },
            attachments: attachments.map { PresenterTestWire.attachmentRow(secret: $0.secret, computer: $0.computer, envVar: $0.envVar) },
            ports: ports.map {
                PresenterTestWire.portRow(
                    id: $0.id, computer: $0.computer, guestPort: $0.guestPort, hostPort: $0.hostPort,
                    kind: $0.kind, state: $0.state, grantedBy: $0.grantedBy)
            },
            listeners: listeners.map {
                .members(["computer": .uint($0.computer), "port": .uint(UInt64($0.port)), "loopback_only": .bool($0.loopbackOnly), "passed": .bool(false)])
            },
            portGrants: portGrants.map {
                .members(["computer": .uint($0.computer), "first": .uint(UInt64($0.first)), "last": .uint(UInt64($0.last))])
            },
            operations: operations.map { PresenterTestWire.operationRow(id: $0.id, computer: $0.computer, kind: $0.kind) },
            rules: rules.map { PresenterTestWire.ruleRow(computer: $0.computer, rule: $0.rule) },
            extensions: extensions.map {
                .members(["computer": .uint($0.computer), "id": .string($0.id), "digest": .string($0.digest), "enabled": .bool($0.enabled)])
            })
        backend.stageProjection(proj, host: hostIndex, notify: notify)
        backend.stageActions(.members([
            "v": .int(10), "under_way": .array(underWay), "ended": .array(ended),
            "sequences": .array(sequences), "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]), host: hostIndex, notify: notify)
        backend.stageSecrets(secrets.map { s in
            PresenterTestWire.secretSummary(
                id: s.id, name: s.name, allowedHosts: s.hosts,
                attachedComputers: attachments.filter { $0.secret == s.id }.map(\.computer))
        }, host: hostIndex, notify: notify)
        let extListRows: [[String: Any]] = shippedExtensions.map { entry in
            var copy = entry
            let id = entry["id"] as? String ?? ""
            copy["installations"] = extensions.filter { $0.id == id }.map {
                ["computer": $0.computer, "digest": $0.digest, "enabled": $0.enabled] as [String: Any]
            }
            return copy
        }
        if let data = try? JSONSerialization.data(withJSONObject: ["store": ["loaded": true, "refused": NSNull()], "extensions": extListRows]),
           let val = try? JSONDecoder().decode(JSONValue.self, from: data)
        {
            backend.stageExtensions(val, host: hostIndex, notify: notify)
        }
    }
}

@MainActor private struct DockFixture {
    let h: PresenterHarness
    let sim: DocksSim

    init(hosts: [HostID] = [.local], hostIndex: UInt32 = 0) throws {
        h = try PresenterHarness(hosts: hosts)
        sim = DocksSim(backend: h.backend, hostIndex: hostIndex)
        h.sync()
    }

    func boundary(_ computer: UInt64, shell: ShellState = ShellState(), host: HostID = .local, height: CGFloat = 1_600) -> Stage<BoundaryDock> {
        Stage(BoundaryDock(bridge: h.bridge, window: h.window(for: host), shell: shell, computer: computer, host: host), height: height)
    }

    func secrets(
        shell: ShellState = ShellState(), host: DockHost = .overview, returns: Bool = false, root: Bool = false
    ) -> Stage<SecretsDock> {
        Stage(SecretsDock(bridge: h.bridge, window: h.window, shell: shell, host: host, returnsToBoundary: returns, isReadableByRoot: { root }))
    }

    func sync() { h.sync() }
    func close() async { await h.close() }
}

@Suite(.serialized) @MainActor struct AppKitDocksTests {
    // MARK: The source

    private static let docks = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/RavineAppUI/AppKit/Docks")

    @Test func noFileNeedsSwiftUIOrANativeMenu() throws {
        let files = try FileManager.default.contentsOfDirectory(at: Self.docks, includingPropertiesForKeys: nil)
        #expect(files.count == 8)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for word in ["import SwiftUI", "NSHostingView", "NSMenu(", "NSMenuItem", "NSPopUpButton", "NSComboBox", "popUpContextMenu"] {
                #expect(!source.contains(word), "\(file.lastPathComponent) has \(word)")
            }
        }
    }

    /// Every call that sends something names the history its view was drawn in, never the live one.
    @Test func everyCallNamesThePinnedHistory() throws {
        var calls = 0
        for file in try FileManager.default.contentsOfDirectory(at: Self.docks, includingPropertiesForKeys: nil) {
            let source = try String(contentsOf: file, encoding: .utf8)
            for call in ["bridge.send(", "bridge.sendAttach(", "previews.ask("] {
                for piece in source.components(separatedBy: call).dropFirst() {
                    calls += 1
                    var depth = 1
                    let whole = piece.prefix { character in
                        if character == "(" { depth += 1 } else if character == ")" { depth -= 1 }
                        return depth > 0
                    }
                    #expect(whole.contains("history: history"), "\(file.lastPathComponent): \(call)\(whole))")
                }
            }
        }
        #expect(calls >= 25, "only \(calls) calls were found")
    }

    // MARK: The boundary dock

    @Test func theBoundaryDockHasEveryIdentifier() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .limited, state: .running)
        f.sim.runImmediate(
            .allowHost(computer: c, host: "api.example.com"),
            .grantService(computer: c, port: 1234, name: "lm-studio"),
            .openPort(computer: c, guestPort: 3000, kind: .forward),
            .openPort(computer: c, guestPort: 0, kind: .preview))
        f.sim.setListeners(c, [(3000, false), (5173, true)] + (6001...6007).map { ($0, false) })
        let digest = try #require(f.sim.shippedDigest("local-model"))
        f.sim.runImmediate(.installExtension(computer: c, id: "local-model", shownDigest: digest))
        f.sync()

        let s = f.boundary(c)
        defer { s.close() }
        try await s.shows("the preset's step") { s.view("service.preset.11434") != nil }
        try s.press("service.1234")
        let first = [
            "ravine.dock.boundary", "boundary.askUnlisted", "ravine.dock.boundary.port.3000", "ravine.dock.boundary.port.0",
            "ravine.dock.boundary.listener.5173", "ravine.dock.boundary.ports.grantField", "ravine.dock.boundary.service.port",
            "ravine.dock.boundary.service.name", "ravine.dock.boundary.service.add", "ravine.dock.boundary.extensions",
            "service.1234", "service.1234.menu", "service.1234.all", "service.1234.rules", "service.1234.addRule", "service.preset.11434",
        ]
        for id in first { #expect(s.ids.filter { $0 == id }.count == 1, "\(id)") }
        #expect(s.view("ravine.dock.boundary.listener.3000") == nil, "a port that is open is listed once")
        s.expectEveryTitleToShow()

        #expect(s.view("ravine.dock.boundary.listener.6007") == nil)
        try s.press("3 more")
        #expect(s.view("ravine.dock.boundary.listener.6007") != nil && s.button(DesignCopy.Ports.fewer) != nil)

        try s.press("service.1234.all")
        for id in ["service.1234.warning", "service.1234.all.confirm"] { #expect(s.view(id) != nil, "\(id)") }
        try s.press("service.preset.11434")
        #expect(s.view("service.preset.11434.grant") != nil && s.view("service.preset.11434") == nil)
        try s.type("8080", in: "ravine.dock.boundary.service.port")
        try s.type("web", in: "ravine.dock.boundary.service.name")
        try s.press("ravine.dock.boundary.service.add")
        for id in ["ravine.dock.boundary.service.confirm", "ravine.dock.boundary.service.grant"] { #expect(s.view(id) != nil, "\(id)") }
        #expect(s.reads("Let dev-box reach port 8080 on this Mac (web)"))
        #expect(s.window.firstResponder === s.window, "the keyboard is not left in the form that closed")
        #expect(f.sim.runningOpsCount == 0, "nothing is sent before it is confirmed")
        await f.close()
    }

    /// Polish #3a: always-denied hosts show "Remove always-deny" tooltip and gate on `.serviceRule`
    /// busy key (not `.host`), removing the always-deny rule on press.
    @Test func anAlwaysDeniedHostSaysRemoveAlwaysDenyAndGatesOnServiceRuleBusy() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .limited, state: .running)
        f.sim.runImmediate(.allowHost(computer: c, host: "ok.example"))
        f.sim.addRule(computer: c, Rule(id: "deny-evil", action: .deny, host: "evil.example"))
        f.sync()

        let s = f.boundary(c)
        defer { s.close() }
        let evilLabel = CopyTemplate.fill(DesignCopy.Hosts.removeDeny, ["what": "evil.example"])
        try await s.shows("both rows") { s.button(evilLabel) != nil && s.button("Revoke ok.example") != nil }
        #expect(s.reads(DesignCopy.Hosts.alwaysDenied))

        let evilRemove = try #require(s.button(evilLabel) as? OpticalButton)
        let okRemove = try #require(s.button("Revoke ok.example") as? OpticalButton)
        #expect(evilRemove.toolTip == "Remove always-deny")
        #expect(okRemove.toolTip == "Revoke")
        #expect(evilRemove.isEnabled && !evilRemove.isBusy)

        // An unrelated `.host` action on `evil.example` does NOT block or busy removing the always-deny rule.
        f.sim.stageUnderWay([.members([
            "id": .uint(10), "call": UserAction.allowHost(computer: c, host: "evil.example").engineCall, "phase": .string("sending"),
        ])])
        f.sync()
        s.draw()
        #expect(evilRemove.isEnabled && !evilRemove.isBusy, "always-deny removal gates on .serviceRule, not .host")

        // A `.serviceRule` action on `"deny-evil"` DOES mark the button busy.
        f.sim.stageUnderWay([.members([
            "id": .uint(11), "call": UserAction.removeServiceRule(computer: c, id: "deny-evil").engineCall, "phase": .string("sending"),
        ])])
        f.sync()
        s.draw()
        #expect(evilRemove.isBusy)

        // Idle again: pressing removes the always-deny rule cleanly.
        f.sim.stageUnderWay([])
        f.sim.autoFinish = true
        f.sync()
        s.draw()
        try s.press(evilLabel)
        f.sync()
        try await s.shows("deny rule removed") { s.button(evilLabel) == nil && !s.reads(DesignCopy.Hosts.alwaysDenied) }
        await f.close()
    }

    /// Polish #3b: `BoundarySeen` caps displayed seen hosts at `BoundarySeen.shown` (10) with an
    /// `"N more"` / `"Show fewer"` toggle so unbounded seen hosts never blow up the stack view.
    @Test func seenHostsCapAtTenAndExpandWithShowFewer() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .limited, state: .running)
        let total = BoundarySeen.shown + 5
        let seenHosts = (1...total).map { String(format: "h%02d.example", $0) }
        f.h.backend.stageHostLists(PresenterTestWire.hostLists(seen: seenHosts), computer: c)
        f.sync()

        let s = f.boundary(c)
        defer { s.close() }
        #expect(BoundarySeen.shown == 10)
        try await s.shows("capped seen hosts") { s.reads("h01.example") && s.button("5 more") != nil }
        #expect(!s.reads("h15.example"), "hosts past the cap stay hidden until expanded")

        try s.press("5 more")
        try await s.shows("expanded seen hosts") { s.reads("h15.example") && s.button("Show fewer") != nil }

        try s.press("Show fewer")
        try await s.shows("collapsed again") { !s.reads("h15.example") && s.button("5 more") != nil }
        await f.close()
    }

    /// A host pointed at past the cap opens the list once: "Show fewer" closes it though that host is still the
    /// one pointed at, and another one opens it again.
    @Test func aHostPointedAtOpensTheSeenHostsOnce() async throws {
        let f = try DockFixture(), shell = ShellState()
        let c = f.sim.addComputer("dev-box", mode: .limited, state: .running)
        shell.highlightBoundaryHost("h14.example", for: c)
        let s = f.boundary(c, shell: shell)
        defer { s.close() }
        // The hosts are read after the dock opened.
        f.h.backend.stageHostLists(PresenterTestWire.hostLists(seen: (1...15).map { String(format: "h%02d.example", $0) }), computer: c)
        f.sync()
        try await s.shows("the host pointed at") { s.reads("h14.example") && s.button("Show fewer") != nil }

        try s.press("Show fewer")
        f.sync()
        try await s.shows("the first ten") { !s.reads("h14.example") && s.button("5 more") != nil }

        shell.highlightBoundaryHost("h12.example", for: c)
        try await s.shows("the other host pointed at") { s.reads("h12.example") && s.button("Show fewer") != nil }
        await f.close()
    }

    @Test func theModeAskedIsAGhostUntilItIsInForce() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .closed)
        f.sync()
        let s = f.boundary(c)
        defer { s.close() }
        let modes = try #require(s.all(OpticalSegments<NetworkMode>.self).first), knob = try #require(s.all(GhostKnob.self).first)
        #expect(modes.active == .closed && modes.pending == nil && knob.ghost.isHidden)
        #expect(s.view("boundary.askUnlisted") == nil, "only a limited computer asks")

        try s.press("open")
        f.sync()
        try await s.shows("the dashed knob") { modes.pending == .open }
        #expect(modes.active == .closed, "the knob stays where the engine says")
        #expect(!knob.ghost.isHidden && knob.ghost.style == .ghost && knob.ghost.frame.minX > knob.solid.frame.minX)
        #expect(modes.segments[2].accessibilityValueDescription() == DesignCopy.Progress.mode)

        f.sim.finishAll()
        f.sync()
        try await s.shows("the mode in force") { modes.active == .open && modes.pending == nil }
        #expect(knob.ghost.isHidden)
        await f.close()
    }

    @Test func everySwitchThatWasPressedIsAGhostUntilItIsDone() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .limited)
        f.sim.runImmediate(.allowHost(computer: c, host: "api.example.com"))
        f.sync()
        let s = f.boundary(c)
        defer { s.close() }
        let read = try #require(s.button("Read traffic for api.example.com") as? OpticalSwitch)
        let ask = try #require(s.view("boundary.askUnlisted") as? OpticalSwitch)
        f.sim.holdActions = true
        #expect(ask.accessibilityPerformPress())
        f.sync()
        try await s.shows("asking under way") { ask.pending == true }
        #expect(!ask.isOn && !ask.accessibilityPerformPress(), "it takes no second press")
        f.sim.holdActions = false
        f.sim.releaseActions()
        f.sim.finishAll()
        f.sync()
        try await s.shows("asking") { ask.isOn && ask.pending == nil }

        #expect(read.accessibilityPerformPress())
        f.sync()
        try await s.shows("reading under way") { read.pending == true }
        #expect(!read.isOn)
        f.sim.finishAll()
        f.sync()
        try await s.shows("reading") { read.isOn && read.pending == nil }
        await f.close()
    }

    @Test func hostsBeingAllowedAndRevokedAreDashedRows() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .limited)
        f.sync()
        let s = f.boundary(c)
        defer { s.close() }
        #expect(s.reads(DesignCopy.Hosts.emptyLimited))
        let field = try #require(s.all(OpticalField.self).first { $0.placeholder == "host.example.com" })
        field.input.setAccessibilityIdentifier("the host field")
        try s.type("api.example.com", in: "the host field")
        try s.press(DesignCopy.Hosts.allowHost)
        f.sync()
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.allow), api.example.com"] }
        #expect(field.text == "api.example.com", "the field keeps its text until the host is listed")
        #expect(!s.reads(DesignCopy.Hosts.emptyLimited))
        f.sim.finishAll()
        f.sync()
        try await s.shows("the row") { s.button("Revoke api.example.com") != nil && s.ghosts.isEmpty && field.text.isEmpty }

        try s.press("Revoke api.example.com")
        f.sync()
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.revoke), api.example.com"] }
        f.sim.finishAll()
        f.sync()
        try await s.shows("nothing") { s.ghosts.isEmpty && s.reads(DesignCopy.Hosts.emptyLimited) }
        await f.close()
    }

    /// A narrowing asked with the command, whose host the engine does not tell.
    @Test func aChangeAskedElsewhereIsAGhostToo() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .open)
        f.sim.runImmediate(.allowHost(computer: c, host: "a.example"))
        f.sync()
        let s = f.boundary(c)
        defer { s.close() }
        _ = f.sim.addExternalOperation(computer: c, kind: .revokeHost)
        _ = f.sim.addExternalOperation(computer: c, kind: .setMode)
        f.sync()
        let modes = try #require(s.all(OpticalSegments<NetworkMode>.self).first)
        try await s.shows("both") { s.ghosts == [DesignCopy.Progress.revoke] && modes.pending == .closed && modes.active == .closed }
        f.sim.finishAll()
        f.sync()
        try await s.shows("neither") { s.ghosts.isEmpty && modes.pending == nil }
        await f.close()
    }

    @Test func aSignInHostIsReadOnlyOnceItsWarningIsConfirmed() async throws {
        let host = try #require(SubscriptionSignIn.hosts.first)
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .limited)
        f.sim.runImmediate(.allowHost(computer: c, host: host))
        f.sync()
        let s = f.boundary(c)
        defer { s.close() }
        let calls = f.sim.clientCalls
        for way in [DesignCopy.Presets.keepUnread, DesignCopy.Presets.readAnyway] {
            #expect(!s.reads(DesignCopy.Presets.signInWarning))
            try s.press("Read traffic for \(host)")
            #expect(s.reads(DesignCopy.Presets.signInWarning) && f.sim.clientCalls == calls)
            try s.press(way)
        }
        #expect(f.sim.clientCalls == calls + 1)
        await f.close()
    }

    @Test func aPresetFillsAFormAndSendsNothingUntilItIsAdded() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .limited)
        f.sync()
        let s = f.boundary(c)
        defer { s.close() }
        let calls = f.sim.clientCalls
        try s.press(DesignCopy.Presets.pick)
        #expect(s.menu?.window === s.window, "the menu is drawn in the window")
        try s.press("preset.github")
        #expect(s.menu == nil && s.button(DesignCopy.Presets.addHosts) != nil)
        #expect(f.sim.clientCalls == calls)
        let extList = try f.h.bridge.kept(.extensions).value
        let host = try #require(ExtensionPresets.hostOptions(extList).first { $0.id == "github" }?.hosts.first)
        f.sim.autoFinish = true
        try s.press(DesignCopy.Presets.addHosts)
        f.sync()
        try await s.shows("its hosts") { s.button("Revoke \(host)") != nil && s.button(DesignCopy.Presets.addHosts) == nil }
        await f.close()
    }

    @Test func emptyPresetsPickersAreHiddenAndBoundaryDockFitsPortsAndSecretsAt800pt() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("api", mode: .limited, state: .running)
        let gh = f.sim.addSecret("github-pat", hosts: ["api.github.com"])
        f.sim.runImmediate(
            .allowHost(computer: c, host: "api.anthropic.com"),
            .allowHost(computer: c, host: "api.github.com"),
            .allowHost(computer: c, host: "pypi.org"),
            .openPort(computer: c, guestPort: 8080, kind: .forward),
            .openPort(computer: c, guestPort: 54321, kind: .oneshotCallback),
            .attachSecret(secret: gh, computer: c, envVar: "GITHUB_TOKEN"))
        f.h.backend.stageHostLists(PresenterTestWire.hostLists(denied: ["telemetry.example.com", "analytics.vendor.io"]), computer: c)
        // Clear extensions so zero presets exist.
        f.h.backend.stageExtensions(.members(["store": .members(["loaded": .bool(true), "refused": .null]), "extensions": .array([])]), host: 0)
        f.sync()

        // 656pt is BoundaryDock's height in a 1280x800 window with TopBar (40) + WaitingStrip (46) + Spine (58).
        let boundary = f.boundary(c, height: 656)
        defer { boundary.close() }
        try await boundary.shows("boundary settled") { boundary.reads("54321") && boundary.reads("GITHUB_TOKEN") }
        #expect(boundary.button(DesignCopy.Presets.pick) == nil, "empty Boundary Presets picker must be hidden")
        let scroll = try #require(boundary.all(OpticalScroll.self).first)
        let visibleHeight = scroll.contentView.bounds.height
        let callback = try #require(boundary.view("ravine.dock.boundary.port.54321"))
        let callbackFrame = callback.convert(callback.bounds, to: scroll.contentView)
        #expect(callbackFrame.maxY <= visibleHeight, "callback port must not clip at 800pt window (\(callbackFrame.maxY) <= \(visibleHeight))")
        let secretsTitle = try #require(boundary.all(OpticalLabel.self).first { $0.text == "Secrets attached" })
        let secretsFrame = secretsTitle.convert(secretsTitle.bounds, to: scroll.contentView)
        #expect(secretsFrame.maxY <= visibleHeight, "Secrets section must be visible above fold at 800pt (\(secretsFrame.maxY) <= \(visibleHeight))")

        let secrets = f.secrets()
        defer { secrets.close() }
        try secrets.press("ravine.panel.secrets.add")
        #expect(secrets.button(DesignCopy.Presets.pick) == nil, "empty Secrets Presets picker must be hidden")
        await f.close()
    }

    @Test func aServiceIsRevokedFromAMenuDrawnInTheWindow() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .closed)
        f.sim.runImmediate(.grantService(computer: c, port: 11434, name: "ollama"))
        f.sync()
        let s = f.boundary(c)
        defer { s.close() }
        try s.press("service.11434.menu")
        let menu = try #require(s.menu)
        #expect(menu.window === s.window && s.window.firstResponder === menu)
        #expect(menu.items.map(\.title) == [DesignCopy.Hosts.serviceRevoke])
        #expect(s.views.allSatisfy { $0.menu == nil && !($0 is NSPopUpButton) })
        #expect(f.sim.runningOpsCount == 0)
        menu.close()

        try s.press("service.11434")
        let method = try #require(s.all(OpticalField.self).first { $0.placeholder.hasSuffix("GET") })
        method.focus()
        #expect(method.isEditing)
        try s.press("service.11434.menu")
        try s.press("service.11434.revoke")
        f.sync()
        #expect(s.menu == nil)
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.revokeService), 127.0.0.1:11434"] }
        #expect(s.view("service.11434") == nil)
        let holder = s.window.firstResponder as? NSView
        #expect(holder == nil || holder?.window === s.window, "the keyboard is not left in the form that went")
        f.sim.finishAll()
        f.sync()
        try await s.shows("nothing") { s.ghosts.isEmpty }
        await f.close()
    }

    @Test func aServiceTakesRulesAndAllCallsOnlyOnceConfirmed() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .closed)
        f.sim.runImmediate(.grantService(computer: c, port: 11434, name: "ollama"))
        f.sim.autoFinish = true
        f.sync()
        let s = f.boundary(c)
        defer { s.close() }
        try s.press("service.11434")
        #expect(s.reads(DesignCopy.Hosts.serviceNoRules))
        try s.press("service.11434.addRule")
        #expect(s.reads("Refused: name a method"), "a rule that names nothing is refused in words")

        let method = try #require(s.all(OpticalField.self).first { $0.placeholder.hasSuffix("GET") })
        method.input.setAccessibilityIdentifier("the method")
        try s.type("GET", in: "the method")
        try s.press("Action")
        #expect(s.menu?.items.map(\.id) == ["rule.allow", "rule.hold", "rule.deny"])
        try s.press("rule.hold")
        try s.press("service.11434.addRule")
        f.sync()
        try await s.shows("the rule") { s.button("Remove rule GET") != nil && s.reads("HOLD") && method.text.isEmpty }

        try s.press("service.11434.all")
        #expect(f.h.bridge.projection?.rules.count == 1, "nothing is sent before it is confirmed")
        try s.press("service.11434.all.confirm")
        f.sync()
        let all = try #require(s.view("service.11434.all") as? DockChoice)
        let only = try #require(s.view("service.11434.rules") as? DockChoice)
        try await s.shows("all calls") { all.isOn && s.view("service.11434.addRule") == nil && only.takesPresses }
        try s.press("service.11434.rules")
        f.sync()
        try await s.shows("only its rules") { !all.isOn && s.view("service.11434.addRule") != nil }
        #expect(f.h.bridge.projection?.rules.count == 1)
        await f.close()
    }

    @Test func portsOpenAndCloseAsGhosts() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .open, state: .running)
        f.sim.setListeners(c, [(3000, false)])
        f.sync()
        let s = f.boundary(c)
        defer { s.close() }
        let line = try #require(s.view("ravine.dock.boundary.listener.3000"))
        #expect(s.button(DesignCopy.Ports.open, in: line)?.accessibilityPerformPress() == true)
        f.sync()
        try await s.shows("it opening") {
            s.ghosts == ["\(DesignCopy.Progress.openPort), 3000"]
                || s.view("ravine.dock.boundary.port.3000") != nil && s.reads(DesignCopy.Progress.openPort)
        }
        f.sim.finishAll()
        f.sync()
        try await s.shows("the address") { s.reads("3000.c\(c).localhost") && s.button("Close port 3000")?.takesPresses == true }

        try s.type("80", in: "ravine.dock.boundary.ports.grantField")
        try s.press(DesignCopy.Ports.preGrant)
        #expect(s.reads(DesignCopy.Ports.refused))
        try s.type("5170-5180", in: "ravine.dock.boundary.ports.grantField")
        #expect(!s.reads(DesignCopy.Ports.refused))
        f.sim.holdActions = true
        try s.press(DesignCopy.Ports.preGrant)
        f.sync()
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.grantPorts), 5170–5180"] }
        f.sim.holdActions = false
        f.sim.releaseActions()
        f.sync()
        try await s.shows("the pre-grant") { s.button("Remove pre-grant 5170–5180") != nil && s.ghosts.isEmpty }
        await f.close()
    }

    /// A port of a server's computer is open on that server: it offers nothing of this Mac.
    @Test func aPortOfAServerOffersNothingOfThisMac() async throws {
        let studio = HostID.remote("studio")
        let f = try DockFixture(hosts: [.local, studio], hostIndex: 1)
        let c = f.sim.addComputer("dev-box", mode: .open, state: .running)
        f.sim.setListeners(c, [(3000, false)])
        f.sim.runImmediate(.openPort(computer: c, guestPort: 3000, kind: .forward))
        try f.h.window(for: studio).syncView(to: f.h.bridge, host: studio)
        f.sync()
        let s = f.boundary(c, host: studio)
        defer { s.close() }
        #expect(s.reads("Open on studio") && s.button("Close port 3000") != nil)
        for offer in [DesignCopy.Ports.copy, DesignCopy.Ports.browser, DesignCopy.Ports.preview] { #expect(s.button("\(offer) 3000") == nil) }
        #expect(s.reads("Services on studio") || s.reads("SERVICES ON STUDIO"))
        await f.close()
    }

    @Test func theHostPickedInTheNetworkLensIsLitAndScrolledTo() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .limited)
        for index in 10..<50 { f.sim.runImmediate(.allowHost(computer: c, host: "h\(index).example")) }
        f.sync()
        let shell = ShellState(), s = f.boundary(c, shell: shell, height: 400)
        defer { s.close() }
        let last = try #require(s.button("Revoke h49.example"))
        func isSeen() -> Bool { last.visibleRect.intersects(last.bounds) }
        #expect(!isSeen())
        shell.openBoundary(for: c, highlightingHost: "h49.example:443")
        try await s.shows("the row") { isSeen() }
        #expect(s.all(DockRow.self).filter(\.isLit).count == 1)

        let scroll = try #require(s.all(OpticalScroll.self).first)
        scroll.scrollerStyle = .legacy
        s.draw()
        #expect(scroll.contentView.frame.width == DesignTokens.Layout.dockWidth && s.view.frame.width == DesignTokens.Layout.dockWidth)
        await f.close()
    }

    // MARK: Pinned history

    /// A rebuilt engine numbers its computers and secrets from 1 again. What a dock drew before is never
    /// carried out on what has the same number after.
    @Test func whatWasDrawnBeforeARebuildSendsNothingAfterIt() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .limited)
        _ = f.sim.addComputer("other", mode: .limited)
        let github = f.sim.addSecret("github"), _ = f.sim.addSecret("stripe", hosts: ["api.stripe.com"])
        f.sim.runImmediate(
            .allowHost(computer: c, host: "api.example.com"),
            .attachSecret(secret: github, computer: c, envVar: "GITHUB_TOKEN"),
            .grantService(computer: c, port: 11434, name: "ollama"),
            .grantPorts(computer: c, first: 5170, last: 5180))
        f.h.backend.stageHostLists(PresenterTestWire.hostLists(denied: ["evil.example"]), computer: c)
        f.sync()

        let s = f.boundary(c), t = f.secrets()
        defer { s.close(); t.close() }
        try await s.shows("the refused host") { s.button("Allow") != nil }
        try s.press("service.11434")
        var presses: [String: @MainActor () -> Void] = [:]
        func keep(_ name: String, _ control: Pressable?) throws {
            presses[name] = try #require(control, "\(name)").onPress
        }
        let modes = try #require(s.all(OpticalSegments<NetworkMode>.self).first), select = try #require(modes.onSelect)
        presses["mode"] = { select(.open) }
        try keep("ask", s.view("boundary.askUnlisted") as? Pressable)
        try keep("read", s.button("Read traffic for api.example.com"))
        try keep("revoke", s.button("Revoke api.example.com"))
        try keep("allow", s.button("Allow"))
        try keep("pre-grant", s.button("Remove pre-grant 5170–5180"))
        try keep("detach", s.button("Detach"))
        try keep("detach in secrets", t.button("Detach"))
        try s.press("service.11434.menu")
        presses["service"] = try #require(s.menu?.items.first?.onPick)
        try t.press("Delete github")
        try keep("delete", t.button("Delete"))
        try s.type("STRIPE_KEY", in: try field(s, "ENV_VAR"))
        s.menu?.close()
        try s.press("Secret")
        let stripe = try #require(s.menu?.items.first)
        try s.press(stripe.id)
        try s.type("STRIPE_KEY", in: "field.ENV_VAR")
        try keep("attach", s.button("Attach"))

        f.sim.rebuild()
        f.sync()
        let calls = f.sim.clientCalls
        for (name, press) in presses {
            press()
            #expect(f.h.bridge.actions.isEmpty, "\(name) was sent")
        }
        #expect(f.sim.clientCalls == calls, "a call of the history before reached the engine")
        #expect(presses.count == 11 && f.sim.crossHistoryCalls == 0)

        // Drawn again, the same button is of the history shown.
        s.draw()
        try s.press("Revoke api.example.com")
        #expect(f.sim.clientCalls == calls + 1)
        await f.close()
    }

    private func field<V: NSView>(_ stage: Stage<V>, _ placeholder: String) throws -> String {
        let field = try #require(stage.all(OpticalField.self).first { $0.placeholder == placeholder }, "\(placeholder)")
        field.input.setAccessibilityIdentifier("field.\(placeholder)")
        return "field.\(placeholder)"
    }

    // MARK: The secrets dock

    @Test func theSecretsDockHasEveryIdentifier() async throws {
        let f = try DockFixture()
        let s = f.secrets(root: true)
        defer { s.close() }
        let form = ["nameField", "valueField", "hostsField", "cancelAdd", "submitAdd"].map { "ravine.panel.secrets.\($0)" }
        for id in ["ravine.dock.secrets", "ravine.dock.secrets.rootDisclosure", "ravine.panel.secrets.add", "ravine.panel.secrets.close"] {
            #expect(s.ids.filter { $0 == id }.count == 1, "\(id)")
        }
        #expect(form.allSatisfy { s.view($0) == nil } && s.reads("No secrets yet."))
        try s.press("ravine.panel.secrets.add")
        for id in form { #expect(s.ids.filter { $0 == id }.count == 1, "\(id)") }
        #expect(s.view("ravine.panel.secrets.valueField") is NSSecureTextField)
        #expect((s.window.firstResponder as? NSTextView)?.delegate === s.view("ravine.panel.secrets.nameField"), "the name takes the keyboard")
        let list = try #require(s.all(OpticalScroll.self).first), name = try #require(s.view("ravine.panel.secrets.nameField"))
        #expect(!name.isDescendant(of: list), "the form does not scroll with the list")
        try s.press("ravine.panel.secrets.cancelAdd")
        #expect(form.allSatisfy { s.view($0) == nil } && s.window.firstResponder === s.window)

        let own = f.secrets()
        defer { own.close() }
        #expect(own.view("ravine.dock.secrets.rootDisclosure") == nil, "root of this Mac is its owner")
        await f.close()
    }

    @Test func aSecretBeingAddedIsAGhostAndItsFormClosesOnceItIsThere() async throws {
        let f = try DockFixture()
        let s = f.secrets()
        defer { s.close() }
        try s.press("ravine.panel.secrets.add")
        let submit = try #require(s.view("ravine.panel.secrets.submitAdd") as? OpticalButton)
        let value = try #require(s.view("ravine.panel.secrets.valueField") as? SecretField)
        #expect(!submit.takesPresses)
        try s.type("github", in: "ravine.panel.secrets.nameField")
        try s.type("api.github.com, uploads.github.com ", in: "ravine.panel.secrets.hostsField")
        #expect(s.all(DockPills.self).first?.hosts == ["api.github.com", "uploads.github.com"])
        #expect(!submit.takesPresses, "it has no value yet")
        try s.type("example-value", in: "ravine.panel.secrets.valueField")
        #expect(submit.takesPresses)

        f.sim.holdActions = true
        try s.press("ravine.panel.secrets.submitAdd")
        f.sync()
        #expect(value.isEmpty && value.stringValue.isEmpty, "the value leaves its field as it is sent")
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.addSecret), github"] && submit.isBusy }
        #expect(f.h.bridge.projection?.secrets.isEmpty == true && !s.reads("No secrets yet."))
        f.sim.holdActions = false
        f.sim.releaseActions()
        f.sync()
        try await s.shows("the secret") {
            s.button("Delete github") != nil && s.ghosts.isEmpty && s.view("ravine.panel.secrets.nameField") == nil
        }
        #expect(f.h.backend.recordedActions.contains { $0.matchesSecret(Array("example-value".utf8)) })
        #expect(f.h.bridge.projection?.secrets.first?.hosts == ["api.github.com", "uploads.github.com"])
        await f.close()
    }

    @Test func aFormOfTheHistoryBeforeSendsNothingAndIsWiped() async throws {
        let f = try DockFixture()
        let s = f.secrets()
        defer { s.close() }
        try s.press("ravine.panel.secrets.add")
        try s.type("github", in: "ravine.panel.secrets.nameField")
        try s.type("api.github.com ", in: "ravine.panel.secrets.hostsField")
        try s.type("example-value", in: "ravine.panel.secrets.valueField")
        let submit = try #require((s.view("ravine.panel.secrets.submitAdd") as? Pressable)?.onPress)
        let value = try #require(s.view("ravine.panel.secrets.valueField") as? SecretField)
        f.sim.rebuild()
        f.sync()
        let calls = f.sim.clientCalls
        submit()
        #expect(f.sim.clientCalls == calls && f.h.backend.recordedActions.allSatisfy { $0.secretLength == nil })
        s.draw()
        #expect(s.view("ravine.panel.secrets.nameField") == nil && value.isEmpty, "the form of another history closes, wiped")
        await f.close()
    }

    @Test func aTemplateFillsTheNameAndTheHostsAndNoValue() async throws {
        let f = try DockFixture()
        let s = f.secrets()
        defer { s.close() }
        try s.press("ravine.panel.secrets.add")
        try s.press(DesignCopy.Presets.pick)
        try s.press("preset.anthropic/anthropic-api-key")
        let name = try #require(s.view("ravine.panel.secrets.nameField") as? NSTextField)
        let value = try #require(s.view("ravine.panel.secrets.valueField") as? SecretField)
        #expect(name.stringValue == "anthropic-api-key" && value.isEmpty)
        #expect(s.all(DockPills.self).first?.hosts.isEmpty == false && s.reads("ANTHROPIC_API_KEY"))
        try s.type("mine", in: "ravine.panel.secrets.nameField")
        #expect(!s.reads("ANTHROPIC_API_KEY"), "a name edited away is no longer the template's")
        await f.close()
    }

    @Test func aDeleteIsConfirmedByCommandReturnAndIsAGhostUntilDone() async throws {
        let f = try DockFixture()
        _ = f.sim.addSecret("github")
        f.sync()
        let shell = ShellState(), s = f.secrets(shell: shell)
        defer { s.close() }
        func commandReturn(repeats: Bool = false) throws -> Bool {
            s.window.performKeyEquivalent(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: s.window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: repeats, keyCode: 36)))
        }
        #expect(try !commandReturn(), "there is nothing to confirm")
        try s.press("Delete github")
        #expect(s.reads("Delete secret github?"))
        #expect(try !commandReturn(repeats: true), "a key held down confirms nothing")
        shell.open(.jumpTo)
        #expect(try !commandReturn())
        shell.close()
        shell.askConfirmation(DestructiveConfirmation(kind: .stop, computer: 1, history: f.sim.history))
        #expect(try !commandReturn())
        shell.cancelConfirmation()
        let menu = try #require(MenuSurface.open([.init(id: "one", title: "One")], from: s.view, label: "Menu"))
        _ = try commandReturn()
        menu.close()
        #expect(f.h.bridge.actions.isEmpty, "a secret was deleted behind what lay over it")
        #expect(try commandReturn())
        f.sync()
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.deleteSecret), github"] }
        f.sim.finishAll()
        f.sync()
        try await s.shows("nothing") { s.ghosts.isEmpty && s.reads("No secrets yet.") }
        await f.close()
    }

    @Test func escapeClosesTheFormThenTheDock() async throws {
        let f = try DockFixture()
        _ = f.sim.addSecret("github")
        f.sync()
        let shell = ShellState()
        shell.openDock(.secrets(returnToBoundary: false), for: .overview)
        let s = f.secrets(shell: shell)
        defer { s.close() }
        for id in ["valueField", "nameField", "hostsField"] {
            try s.press("ravine.panel.secrets.add")
            try s.type("example-value", in: "ravine.panel.secrets.valueField")
            let value = try #require(s.view("ravine.panel.secrets.valueField") as? SecretField)
            #expect(!value.isEmpty)
            let field = try #require(s.view("ravine.panel.secrets.\(id)") as? NSTextField, "no \(id) among \(s.ids)")
            #expect(s.window.makeFirstResponder(field))
            (field.currentEditor() as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            s.draw()
            #expect(s.view("ravine.panel.secrets.valueField") == nil && value.isEmpty && shell.dock(for: .overview) != nil, "\(id)")
        }
        try s.press("Delete github")
        shell.unwindEscape(bridge: f.h.bridge, window: f.h.window)
        s.draw()
        #expect(!s.reads("Delete secret github?") && shell.dock(for: .overview) != nil)
        shell.unwindEscape(bridge: f.h.bridge, window: f.h.window)
        #expect(shell.dock(for: .overview) == nil)
        s.view.removeFromSuperview()
        #expect(shell.inlineDockEscape == nil, "a dock that left answers no key")
        await f.close()
    }

    @Test func aSecretIsAttachedWithWhatWasTickedAndDetached() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .limited)
        _ = f.sim.addSecret("github")
        f.sync()
        let shell = ShellState(), s = f.secrets(shell: shell, host: .computer(c), returns: true)
        defer { s.close() }
        #expect((s.button("Back to dev-box Boundary") as? OpticalButton)?.title == "dev-box")
        s.expectEveryTitleToShow()
        let attach = try #require(s.button("Attach"))
        #expect(!attach.takesPresses)
        try s.press("Attach to computer")
        try s.press("attach.\(c)")
        #expect(!attach.takesPresses, "it has no variable yet")
        try s.type("GITHUB_TOKEN", in: try field(s, "GITHUB_KEY"))
        let boxes = s.all(OpticalCheck.self)
        #expect(boxes.map(\.isOn) == [false, false], "nothing is ticked for the person")
        #expect(boxes[0].accessibilityPerformPress())
        s.draw()
        f.sim.autoFinish = true
        try s.press("Attach")
        f.sync()
        try await s.shows("the attachment") { s.button("Detach")?.takesPresses == true && s.reads("GITHUB_TOKEN") }
        let row = try #require(f.h.bridge.projection?.computer(c))
        #expect(row.hosts == ["api.github.com"] && row.readHosts.isEmpty, "only what was ticked is turned on")

        f.sim.autoFinish = false
        try s.press("Detach")
        f.sync()
        try await s.shows("the dashed row") { s.ghosts.contains { $0.hasPrefix(DesignCopy.Progress.detach) } }
        f.sim.finishAll()
        f.sync()
        try await s.shows("nothing") { s.button("Detach") == nil && s.ghosts.isEmpty }
        await f.close()
    }

    @Test func secretPlaceholderFitsFullWidthWithoutTruncation() async throws {
        let f = try DockFixture()
        let id = f.sim.addSecret("anthropic-key", hosts: ["api.anthropic.com"])
        f.sync()
        let s = f.secrets()
        defer { s.close() }
        let written = String(format: "ravine-secret-%016llx", id)
        try await s.shows("placeholder shown") { s.reads(written) }
        let label = try #require(s.all(OpticalLabel.self).first { $0.text == written })
        #expect(
            label.frame.width >= label.intrinsicContentSize.width - 0.5,
            "30-char placeholder must fit untruncated (frame=\(label.frame.width) < intrinsic=\(label.intrinsicContentSize.width))")
        await f.close()
    }

    @Test func aDockThatClosedIsLetGo() async throws {
        let f = try DockFixture()
        let c = f.sim.addComputer("dev-box", mode: .limited)
        _ = f.sim.addSecret("github")
        f.sim.runImmediate(.allowHost(computer: c, host: "api.example.com"), .grantService(computer: c, port: 11434, name: "ollama"))
        f.sync()
        final class Gone { weak var dock: NSView? }
        let gone = [Gone(), Gone()]
        func open() throws {
            let s = f.boundary(c), t = f.secrets()
            (gone[0].dock, gone[1].dock) = (s.view, t.view)
            try s.press("service.11434")
            try s.press("service.11434.all")
            try t.press("ravine.panel.secrets.add")
            try t.press("Delete github")
            s.close()
            t.close()
            s.view.removeFromSuperview()
            t.view.removeFromSuperview()
        }
        try open()
        try await waitUntil("both are let go", timeout: .seconds(3)) { gone.allSatisfy { $0.dock == nil } }
        await f.close()
    }

    // MARK: Settings

    @Test func theSettingsWindowWritesEachChoiceAndDropsItsContentWhenItCloses() async throws {
        let name = "docks-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var applied: [AppearanceChoice] = []
        let controller = SettingsWindow(defaults: defaults) { applied.append($0) }
        let window = controller.fill()
        func views(_ view: NSView? = window.contentView) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(views) } ?? [] }
        func control(_ id: String) -> Pressable? { views().first { $0.accessibilityIdentifier() == id } as? Pressable }
        func isOn(_ id: String) -> Bool { control(id)?.accessibilityValue() as? Int == 1 }
        window.layoutIfNeeded()
        #expect(window.contentView?.accessibilityIdentifier() == "ravine.settings" && window.contentView?.frame.width == 440)
        #expect(isOn("ravine.settings.quitBehavior.ask") && isOn("ravine.settings.appearance.system"))

        for behavior in QuitBehavior.allCases {
            #expect(control("ravine.settings.quitBehavior.\(behavior.rawValue)")?.accessibilityPerformPress() == true)
            #expect(QuitBehavior.load(from: defaults) == behavior)
            try await waitUntil("\(behavior)", timeout: .seconds(3)) {
                window.layoutIfNeeded()
                return QuitBehavior.allCases.allSatisfy { isOn("ravine.settings.quitBehavior.\($0.rawValue)") == ($0 == behavior) }
            }
        }
        #expect(control("ravine.settings.appearance.dark")?.accessibilityPerformPress() == true)
        #expect(applied == [.dark] && defaults.string(forKey: AppearanceChoice.storageKey) == "dark")
        defaults.set("light", forKey: AppearanceChoice.storageKey)
        try await waitUntil("light", timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return isOn("ravine.settings.appearance.light") && !isOn("ravine.settings.appearance.dark")
        }

        weak let content = window.contentView
        window.close()
        #expect(control("ravine.settings.quitBehavior.ask") == nil)
        try await waitUntil("the content is let go", timeout: .seconds(3)) { content == nil }
        #expect(controller.fill() === window && control("ravine.settings.quitBehavior.ask") != nil)
        window.close()
    }

    /// Polish #8: `SettingsWindow` wires a closed `KeyViewLoop` across its controls so Tab navigation
    /// cycles cleanly inside Settings.
    @Test func settingsWindowBuildsAKeyViewLoop() throws {
        let name = "settings-loop-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let controller = SettingsWindow(defaults: defaults) { _ in }
        let window = controller.fill()
        defer { window.close() }

        #expect(!window.autorecalculatesKeyViewLoop)
        let first = try #require(window.initialFirstResponder)
        var visited: [ObjectIdentifier] = []
        var cursor: NSView? = first
        while let current = cursor, !visited.contains(ObjectIdentifier(current)), visited.count < 32 {
            visited.append(ObjectIdentifier(current))
            cursor = current.nextKeyView
        }
        #expect(visited.count >= 4, "expected QuitBehavior + Appearance controls in key view loop, got \(visited.count)")
        #expect(cursor === first, "key view loop must close cleanly back to initialFirstResponder")
    }

    @Test func stoppingBeforeQuittingSaysHowFarItIsAndOffersTheWaysOut() async throws {
        var pressed: [String] = []
        let model = QuitProgressModel()
        let s = Stage(QuitStopPane(model, onCancel: { pressed.append("cancel") }, onKeepRunning: { pressed.append("keep") }), height: 120)
        defer { s.close() }
        #expect(s.reads("Stopping computers…") && s.all(Spinner.self).count == 1)
        model.status = "Stopping dev-box…"
        try await s.shows("the status") { s.reads("Stopping dev-box…") }
        try s.press("Cancel")
        try s.press("Quit and Keep Running")
        #expect(pressed == ["cancel", "keep"])
    }
}
