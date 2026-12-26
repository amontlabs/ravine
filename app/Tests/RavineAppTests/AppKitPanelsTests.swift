import AppKit
import Foundation
import QuartzCore
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The floating panels as AppKit has them: real views in a real window far from every screen, over
// `PresenterBridge` + `TestPresenterBackend`, pressed as VoiceOver and LCU press them and typed in
// with the keys AppKit would send.

/// The window of a test is not the key one of the Mac, and one that is not gets no keys.
private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

@MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

/// Local simulator backing `Desk` on `TestPresenterBackend`: handles setup/start/stop/checkpoint,
/// imports, shipped extensions & inspect, host unfollow, and history rebuilds.
private final class PanelsSim: @unchecked Sendable {
    struct Comp {
        var id: UInt64
        var name: String
        var state: ComputerState
        var mode: NetworkMode
    }

    struct PendingOp {
        let id: UInt64
        let call: JSONValue
        let apply: @Sendable (PanelsSim) -> Void
    }

    private let lock = NSLock()
    let backend: TestPresenterBackend
    private var generation: UInt64 = 1
    private var seq: UInt64 = 1
    private var computers: [Comp] = []
    private var installed: [(computer: UInt64, id: String, digest: String, enabled: Bool)] = []
    private var shipped: [[String: Any]] = []
    private var underWay: [JSONValue] = []
    private var ended: [JSONValue] = []
    private var imports: [JSONValue] = []
    private var pendingOps: [PendingOp] = []
    private var nextCompId: UInt64 = 1
    private var nextActionId: UInt64 = 1
    private var clientCallsStorage = 0
    private var extensionCallsStorage = 0

    var runningOpsCount: Int { lock.withLock { pendingOps.count } }
    var clientCalls: Int { lock.withLock { clientCallsStorage } }
    var extensionCalls: Int { lock.withLock { extensionCallsStorage } }
    var installedExtensionIds: [String] { lock.withLock { installed.map(\.id) } }

    init(backend: TestPresenterBackend, computers initialNames: [String], running: Bool) {
        self.backend = backend
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RavineClientTests/Fixtures/extensions_list.json")
        if let data = try? Data(contentsOf: url),
           let list = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rows = list["extensions"] as? [[String: Any]]
        {
            shipped = rows.filter { $0["origin"] as? String == "shipped" }.map { $0.filter { $0.key != "installations" } }
        }
        for name in initialNames {
            let id = nextCompId
            nextCompId += 1
            computers.append(Comp(id: id, name: name, state: running ? .running : .stopped, mode: .limited))
        }
        lock.withLock { stageLocked(notify: false) }
        backend.setActHandler { [weak self] recorded, backend throws(RavineError) in
            guard let self else { throw .failed(.handleClosed, message: "closed") }
            return try self.handle(recorded, on: backend)
        }
    }

    func finishAll() {
        lock.withLock {
            let pending = pendingOps
            pendingOps.removeAll()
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
            pendingOps.removeAll()
            stageLocked(notify: true)
        }
    }

    private func handle(_ recorded: TestPresenterBackend.RecordedAction, on backend: TestPresenterBackend) throws(RavineError) -> PresenterActed {
        if recorded.kind == "unfollow_host" {
            backend.modifyHost(recorded.host) { $0.isFollowed = false }
            backend.bump(.fleet, notify: true)
            return .queued(0)
        }
        if recorded.kind == "read_again" || recorded.kind == "reconnect" || recorded.kind == "dismiss_import" {
            return .queued(0)
        }
        lock.lock()
        defer { lock.unlock() }
        let current = PresenterTestWire.historyHex(generation)
        if let seen = recorded.history, seen != current {
            throw .failed(.historyChanged, message: "history_changed")
        }
        clientCallsStorage += 1
        let id = nextActionId
        nextActionId += 1
        guard recorded.kind == "call", let call = recorded.data, let action = UserAction(engineCall: call) else {
            return .queued(id)
        }
        switch action {
        case .setUpComputer(let name, let mode), .setUpComputerWithCopyIn(let name, let mode, _):
            let cid = nextCompId
            nextCompId += 1
            underWay.append(.members([
                "id": .uint(id), "call": call, "phase": .string("accepted"), "op": .uint(id),
                "accepted": .of("computer", .members(["computer": .uint(cid)])),
            ]))
            pendingOps.append(PendingOp(id: id, call: call) { sim in
                sim.computers.append(Comp(id: cid, name: name, state: .stopped, mode: mode))
            })
            stageLocked(notify: true)
            return .queued(id)

        case .stop(let c):
            underWay.append(.members(["id": .uint(id), "call": call, "phase": .string("accepted"), "op": .uint(id)]))
            pendingOps.append(PendingOp(id: id, call: call) { sim in
                if let i = sim.computers.firstIndex(where: { $0.id == c }) { sim.computers[i].state = .stopped }
            })
            stageLocked(notify: true)
            return .queued(id)

        case .importFiles(let c, _):
            underWay.append(.members(["id": .uint(id), "call": call, "phase": .string("accepted"), "op": .uint(id)]))
            imports.removeAll { $0["computer"]?.uint64Value == c }
            imports.append(.members(["computer": .uint(c), "op": .uint(id), "state": .string("copying")]))
            pendingOps.append(PendingOp(id: id, call: call) { _ in })
            stageLocked(notify: true)
            return .queued(id)

        case .installExtension(let c, let extId, let digest):
            extensionCallsStorage += 1
            underWay.append(.members(["id": .uint(id), "call": call, "phase": .string("accepted"), "op": .uint(id)]))
            pendingOps.append(PendingOp(id: id, call: call) { sim in
                sim.installed.append((c, extId, digest, true))
            })
            stageLocked(notify: true)
            return .queued(id)

        case .disableExtension(let c, let extId):
            extensionCallsStorage += 1
            if let i = installed.firstIndex(where: { $0.computer == c && $0.id == extId }) {
                installed[i].enabled = false
            }
            ended.append(.members(["id": .uint(id), "call": call, "phase": .string("accepted"), "end": .string("done"), "is_past": .bool(false)]))
            stageLocked(notify: true)
            return .queued(id)

        default:
            ended.append(.members(["id": .uint(id), "call": call, "phase": .string("accepted"), "end": .string("done"), "is_past": .bool(false)]))
            stageLocked(notify: true)
            return .queued(id)
        }
    }

    private func jsonValue(_ object: Any) -> JSONValue {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let val = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return .null }
        return val
    }

    private func stageLocked(notify: Bool) {
        let proj = PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(generation),
            seq: seq,
            computers: computers.map {
                PresenterTestWire.computerRow(id: $0.id, name: $0.name, state: $0.state, networkMode: $0.mode)
            },
            extensions: installed.map {
                .members(["computer": .uint($0.computer), "id": .string($0.id), "digest": .string($0.digest), "enabled": .bool($0.enabled)])
            })
        backend.stageProjection(proj, host: 0, notify: notify)
        backend.stageActions(.members([
            "v": .int(10), "under_way": .array(underWay), "ended": .array(ended),
            "sequences": .array([]), "imports": .array(imports), "failed": .array([]), "jobs": .array([]),
        ]), host: 0, notify: notify)
        let extRows: [[String: Any]] = shipped.map { entry in
            var copy = entry
            let id = entry["id"] as? String ?? ""
            copy["installations"] = installed.filter { $0.id == id }.map {
                ["computer": $0.computer, "digest": $0.digest, "enabled": $0.enabled] as [String: Any]
            }
            return copy
        }
        backend.stageExtensions(jsonValue(["store": ["loaded": true, "refused": NSNull()], "extensions": extRows]), host: 0, notify: notify)
        for comp in computers {
            for entry in shipped {
                guard let id = entry["id"] as? String, let grants = entry["grants"] as? [String: Any] else { continue }
                let row = installed.first { $0.computer == comp.id && $0.id == id }
                let rules = ((grants["rules"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
                let obj: [String: Any] = [
                    "id": id, "origin": "shipped", "digest": entry["digest"] ?? "",
                    "manifest": ["id": id, "kind": "declarative"], "grants": grants,
                    "grants_text": "\(entry["name"] as? String ?? id) (\(id))",
                    "files": [["name": "manifest.json", "text": "{\n  \"id\": \"\(id)\"\n}\n"]],
                    "plan": [
                        "computer": comp.id, "installed": row != nil, "enabled": row?.enabled == true,
                        "hosts_to_allow": (grants["hosts_to_allow"] as? [String]) ?? [],
                        "hosts_to_read": (grants["hosts_to_read"] as? [String]) ?? [],
                        "rules_to_add": row?.enabled == true ? [] : rules.map {
                            ["id": $0["id"] ?? "", "action": $0["action"] ?? "", "host": $0["host"] ?? "", "service": $0["service"] ?? 0] as [String: Any]
                        },
                        "rules_replaced": [[String: Any]](),
                    ] as [String: Any],
                ]
                backend.stageAux(.extension(id: id, computer: comp.id), host: 0, value: jsonValue(obj), notify: notify)
            }
        }
    }
}

/// A window with the layer that holds a panel, as the app's window has it, and no stage under it.
@MainActor private final class Desk {
    let fleet: FleetHarness
    let sim: PanelsSim
    let model: ShellModel
    let overlay = OverlayHost()
    let window = KeyWindow(
        contentRect: NSRect(x: -20_000, y: -20_000, width: 1260, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)

    init(
        computers: [String] = [], running: Bool = false, remotes: [String: RemotePlatform?] = [:],
        serverChecker: FleetStore.ServerChecker? = nil
    ) async throws {
        _ = NSApplication.shared
        fleet = try FleetHarness(remotes: remotes, serverChecker: serverChecker)
        sim = PanelsSim(backend: fleet.backend, computers: computers, running: running)
        fleet.sync()
        model = ShellModel(fleet: fleet.fleet, shell: ShellState())
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        let content = NSView()
        content.wantsLayer = true
        window.contentView = content
        content.pin(overlay)
        window.orderFrontRegardless()
    }

    var bridge: PresenterBridge { model.bridge }
    var winState: WindowState { model.window }
    var shell: ShellState { model.shell }
    func id(_ name: String) -> UInt64 { bridge.projection?.computers.first { $0.name == name }?.id ?? 0 }

    /// Shows `made` as the window shows a panel the shell opened.
    func open<Panel: NSView>(_ panel: ShellPanel, _ made: OverlayPanel) throws -> Panel {
        shell.open(panel)
        overlay.show(.panel(panel), made)
        settle()
        return try #require(made.view as? Panel)
    }

    func settle() {
        fleet.sync()
        if shell.overlay == .none, overlay.plate != nil { overlay.hide() }
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    func shows(_ what: String, _ condition: @escaping () -> Bool) async throws {
        try await waitUntil(what, timeout: .seconds(5)) {
            self.settle()
            return condition()
        }
    }

    /// Escape, as the window sends it once nothing in it took the key.
    func escape() {
        shell.unwindEscape(bridge: bridge, window: winState)
        settle()
    }

    private func seen(in root: NSView?) -> [NSView] {
        descendants(root ?? window.contentView ?? overlay).filter { !$0.isHiddenOrHasHiddenAncestor }
    }

    func ids(in root: NSView? = nil) -> Set<String> { Set(seen(in: root).map { $0.accessibilityIdentifier() }.filter { !$0.isEmpty }) }
    func view(_ id: String) -> NSView? { seen(in: nil).first { $0.accessibilityIdentifier() == id } }
    func views<View: NSView>(_ type: View.Type, in root: NSView? = nil) -> [View] { seen(in: root).compactMap { $0 as? View } }
    func text(in root: NSView? = nil) -> String { views(NSTextField.self, in: root).map(\.stringValue).joined(separator: "\n") }
    func button(_ title: String) -> OpticalButton? { views(OpticalButton.self).first { $0.title == title } }

    func press(_ id: String) throws {
        let control = try #require(view(id) as? Pressable, "nothing to press at \(id)")
        #expect(control.accessibilityPerformPress(), "\(id) takes no press")
        settle()
    }

    func press(_ control: Pressable?) throws {
        #expect(try #require(control).accessibilityPerformPress())
        settle()
    }

    func key(_ code: UInt16, _ characters: String = "") throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code))
        window.take(event)
        settle()
    }

    func type(_ text: String) throws { for character in text { try key(0, String(character)) } }
    func down() throws { try key(125, "\u{F701}") }
    func up() throws { try key(126, "\u{F700}") }
    func enter() throws { try key(36, "\r") }

    func close() async {
        window.close()
        await fleet.cleanUp()
    }
}

/// What a test answers the check of a server with.
private final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var held: ServerCheckResult
    init(_ check: ServerCheckResult) { held = check }
    var check: ServerCheckResult {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
}

@MainActor private let panels = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("Sources/RavineAppUI/AppKit/Panels")

@MainActor private func sources() throws -> [(name: String, text: String)] {
    try FileManager.default.contentsOfDirectory(at: panels, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        .map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
}

@Suite(.serialized) @MainActor struct AppKitPanelsTests {
    private let jumpTo = "ravine.panel.jumpTo", new = "ravine.panel.newComputer", hosts = "ravine.panel.hosts"
    private let extensions = "ravine.panel.extensions", imports = "ravine.panel.import"

    // MARK: No SwiftUI, every identifier, every history

    @Test func thePanelsNeedNoSwiftUIAndNoNativeMenu() throws {
        let files = try sources()
        #expect(files.count == 9)
        for file in files {
            for word in ["import SwiftUI", "NSHostingView", "NSHostingController", "NSMenu(", "NSPopUpButton", "NSComboBox", "NSPopover("] {
                #expect(!file.text.contains(word), "\(file.name) has \(word)")
            }
        }
    }

    /// Every identifier LCU drives the panels by is set on a view of the panels.
    @Test func everyIdentifierOfThePanelsIsSet() throws {
        let all = try sources().map(\.text).joined(separator: "\n")
        let names = [
            "panelJumpTo", "panelJumpToField", "panelNewComputer", "panelNewComputerClose", "panelNewComputerNameField",
            "panelNewComputerCancel", "panelNewComputerCreate", "panelNewComputerProgress", "panelNewComputerHostPicker",
            "panelNewComputerSource", "panelNewComputerRecipeSummary", "panelNewComputerRecipeFailure", "panelNewComputerCopyIn",
            "panelNewComputerCopyInProgress", "panelHosts", "panelHostsClose", "panelHostsBack", "panelHostsThisMac", "panelHostsAddServer",
            "panelHostsNameField", "panelHostsTargetField", "panelHostsDataDirField", "panelHostsAdd", "panelHostsInstallAndAdd",
            "panelHostsCheckAgain", "panelHostsOpenHost", "panelHostsRemove", "panelHostsRemoveFromMac", "panelHostsUninstall",
            "panelHostsGrowStore", "panelHostsGrowSize", "panelHostsEnableSsh", "panelHostsDisableSsh", "panelHostsInstallCli",
            "panelHostsRemoveCli", "panelExtensions", "panelExtensionsClose", "panelExtensionsImport", "panelExtensionsSignInWarning",
            "panelImport", "panelImportDestField", "panelImportSubmit", "importLine", "importLineHide",
        ]
        for name in names {
            #expect(all.range(of: "\\.\(name)\\b", options: .regularExpression) != nil, "no view has \(name)")
        }
        #expect(all.contains(".importPanel") && all.contains(".newComputer"), "the fields of an import have theirs")
        #expect(all.contains("\"\\(ID.panelExtensions).\\(offer.rawValue)\""))
    }

    /// Every action a panel sends names the history it was written in, read when the panel was written
    /// and never when it is pressed.
    @Test func everySubmitNamesTheHistoryThePanelWasWrittenIn() throws {
        var calls = 0
        for file in try sources() {
            var from = file.text.startIndex
            while let found = file.text.range(of: "bridge.send(", range: from..<file.text.endIndex) {
                var depth = 1, end = found.upperBound
                while end < file.text.endIndex, depth > 0 {
                    if file.text[end] == "(" { depth += 1 } else if file.text[end] == ")" { depth -= 1 }
                    end = file.text.index(after: end)
                }
                let call = file.text[found.lowerBound..<end].replacingOccurrences(of: " ", with: "")
                #expect(call.contains("history:history)"), "\(file.name): \(call)")
                calls += 1
                from = end
            }
            #expect(!file.text.contains("history: bridge.projection?.history") && !file.text.contains("history: model.bridge.projection?.history"))
        }
        #expect(calls >= 6, "the panels were not found: \(calls) calls")
    }

    // MARK: Jump to

    @Test func jumpToIsMovedInFilteredAndOpenedWithTheKeyboardAlone() async throws {
        let desk = try await Desk(computers: ["web", "db"], running: true)
        let db = desk.id("db")
        let panel: JumpToPanel = try desk.open(.jumpTo, JumpToPanel.panel(desk.model))
        #expect(desk.overlay.plate?.accessibilityIdentifier() == jumpTo && desk.overlay.plate?.frame.width == 560)
        #expect(desk.ids().contains("\(jumpTo).field") && panel.field.isEditing, "the keyboard is in the field")
        try await desk.shows("the places and the computers") { panel.items.contains { $0.id == "computer-\(db)" } }
        #expect(panel.items.first?.section == .goTo && panel.items.last?.section == .actions, "places first, actions last")

        let rows = panel.items.filter { !$0.isDisabled }.map(\.id)
        #expect(panel.picked == rows[0])
        try desk.down()
        #expect(panel.picked == rows[1] && panel.cursor == rows[1])
        #expect(desk.views(JumpToRow.self).first { $0.isAccessibilitySelected() }?.item?.id == rows[1], "the row picked is the one marked")
        try desk.up()
        try desk.up()
        #expect(panel.picked == rows[0])

        try desk.type("db")
        #expect(panel.items.contains { $0.id == "computer-\(db)" } && !panel.items.contains { $0.title == "web" })
        #expect(panel.picked == "computer-\(db)" && panel.cursor == nil)
        try desk.enter()
        #expect(desk.winState.activeComputerId == db && desk.shell.panel == nil)
        #expect(desk.overlay.plate == nil && desk.window.firstResponder === desk.window, "the keyboard is the window's again")
        #expect(desk.shell.inlineOverlayEscape == nil)

        let again: JumpToPanel = try desk.open(.jumpTo, JumpToPanel.panel(desk.model))
        try desk.type("stop")
        #expect(again.items.map(\.id) == ["action-stop-\(db)"])
        try desk.enter()
        #expect(again.confirming?.computer == db && desk.shell.panel == .jumpTo && desk.sim.runningOpsCount == 0)
        #expect(desk.text().contains("Stop db?"))
        try desk.key(53, "\u{1B}")
        #expect(again.confirming == nil && desk.shell.panel == .jumpTo && again.field.isEditing, "Escape closes the question first")
        try desk.enter()
        try desk.enter()
        #expect(desk.shell.panel == nil)
        try await desk.fleet.eventually("the stop reaches the engine") { desk.sim.runningOpsCount > 0 }
        desk.sim.finishAll()

        _ = try desk.open(.jumpTo, JumpToPanel.panel(desk.model)) as JumpToPanel
        try desk.key(53, "\u{1B}")
        #expect(desk.shell.panel == nil && desk.overlay.plate == nil)
        await desk.close()
    }

    @Test func anActionOfJumpToIsSentOnlyInTheHistoryItWasListedIn() async throws {
        let desk = try await Desk(computers: ["web"], running: true)
        let web = desk.id("web")
        desk.winState.openComputer(web)
        let panel: JumpToPanel = try desk.open(.jumpTo, JumpToPanel.panel(desk.model))
        let listed = try #require(panel.items.first { $0.id == "action-createCheckpoint-\(web)" })
        let before = try #require(desk.bridge.projection?.history)

        desk.sim.rebuild()
        desk.settle()
        #expect(desk.bridge.projection?.history != before)
        let calls = desk.sim.clientCalls
        listed.run()
        #expect(desk.sim.clientCalls == calls, "a call of the history before reached the engine")
        #expect(desk.winState.toasts.items.contains { $0.message == UserText.otherHistory })
        await desk.close()
    }

    @Test func jumpToShowsComputersAndCheckpointsAboveFoldAndModalsDimBackdrop() async throws {
        let desk = try await Desk(computers: ["api", "web", "api-fork"], running: true)
        let api = desk.id("api")
        let base: Int64 = 1_764_000_000_000_000_000
        desk.fleet.backend.stageCheckpoints([
            PresenterTestWire.checkpointRow(id: 1, createdAtNs: base + 10_000_000_000, parent: nil),
            PresenterTestWire.checkpointRow(id: 2, createdAtNs: base + 20_000_000_000, parent: 1),
            PresenterTestWire.checkpointRow(id: 3, createdAtNs: base + 30_000_000_000, parent: 2),
        ], computer: api)
        desk.winState.openComputer(api)
        desk.settle()

        let jumpOverlay = JumpToPanel.panel(desk.model)
        let newOverlay = NewComputerPanel.panel(desk.model, recipes: RecipeService(dataDirectory: desk.fleet.folder.path, run: nil))
        #expect(jumpOverlay.dims, "JumpToPanel must dim backdrop behind modal")
        #expect(newOverlay.dims, "NewComputerPanel must dim backdrop behind modal")

        let panel: JumpToPanel = try desk.open(.jumpTo, jumpOverlay)
        try await desk.shows("computers and checkpoints listed") {
            panel.items.contains { $0.section == .computers } && panel.items.contains { $0.section == .checkpoints }
        }
        let scroll = try #require(desk.views(OpticalScroll.self, in: panel).first)
        let visibleHeight = scroll.contentView.bounds.height
        let firstComputer = try #require(desk.views(JumpToRow.self, in: panel).first { $0.item?.section == .computers })
        let firstCheckpoint = try #require(desk.views(JumpToRow.self, in: panel).first { $0.item?.section == .checkpoints })
        let computerFrame = firstComputer.convert(firstComputer.bounds, to: scroll.contentView)
        let checkpointFrame = firstCheckpoint.convert(firstCheckpoint.bounds, to: scroll.contentView)
        #expect(computerFrame.maxY <= visibleHeight, "first computer must be visible above fold (\(computerFrame.maxY) <= \(visibleHeight))")
        #expect(checkpointFrame.maxY <= visibleHeight, "first checkpoint must be visible above fold (\(checkpointFrame.maxY) <= \(visibleHeight))")

        // Secondary Go To items remain searchable when typing.
        try desk.type("diff")
        #expect(panel.items.contains { $0.id == "lens-diff" })

        // Overflow count reports hidden rows cleanly when more rows exist than fit in the cap.
        let overflowHeaders: [Bool] = [true] + Array(repeating: false, count: 19)
        #expect(JumpToPalette.hiddenRowCount(sectionHeaders: overflowHeaders, maxHeight: JumpToPalette.panelMaxListHeight) > 0)
        #expect(JumpToPalette.hiddenRowCount(sectionHeaders: [true, false, false], maxHeight: JumpToPalette.panelMaxListHeight) == 0)
        await desk.close()
    }

    // MARK: New computer

    @Test func newComputerSendsTheSetUpWaitsOnItAndOpensTheComputer() async throws {
        let desk = try await Desk()
        let service = RecipeService(dataDirectory: desk.fleet.folder.path, run: nil)
        let panel: NewComputerPanel = try desk.open(.newComputer, NewComputerPanel.panel(desk.model, recipes: service))
        #expect(desk.overlay.plate?.accessibilityIdentifier() == new && desk.overlay.plate?.frame.width == 400)
        let ids = desk.ids()
        for id in ["close", "nameField", "cancel", "create", "copyIn", "copyIn.choose"] { #expect(ids.contains("\(new).\(id)"), "\(id)") }
        for id in ["hostPicker", "source", "progress", "copyIn.includeEnv"] { #expect(!ids.contains("\(new).\(id)"), "\(id)") }
        #expect(panel.name.isEditing && !panel.create.isEnabled, "nothing to set up without a name")

        try desk.type("box")
        #expect(panel.create.isEnabled && panel.network.active == .limited)
        try desk.press(panel.network.segments.last)
        #expect(panel.draft.mode == .open && panel.network.active == .open)
        panel.copyIn.chooser = { "/Users/me/code/site" }
        try desk.press("\(new).copyIn.choose")
        #expect(panel.copyIn.choice.dest == "site" && desk.ids().isSuperset(of: ["\(new).copyIn.includeEnv", "\(new).copyIn.remove"]))
        try desk.press("\(new).copyIn.remove")
        #expect(panel.copyIn.choice.source == nil)

        panel.name.focus()
        try desk.enter()
        try await desk.fleet.eventually("the set-up reaches the engine") { desk.sim.runningOpsCount > 0 }
        try await desk.shows("the dialog waits") { panel.create.isBusy && !panel.name.isEnabled }
        #expect(desk.shell.panel == .newComputer && panel.isBusy)
        desk.sim.finishAll()
        try await desk.shows("the computer opens") { desk.shell.panel == nil && desk.winState.activeComputerId != nil }
        let made = try #require(desk.bridge.projection?.computers.first)
        #expect(made.name == "box" && made.networkMode == .open && desk.winState.activeComputerId == made.id)
        #expect(desk.overlay.plate == nil && desk.window.firstResponder === desk.window)
        await desk.close()
    }

    @Test func newComputerOffersTheServerAndTheRecipeWithAllItNeeds() async throws {
        let desk = try await Desk(remotes: ["devbox": .linux])
        let recipe = RecipeEntry(
            name: "node-dev", system: "ubuntu-24.04", packages: [RecipeItem(name: "nodejs", version: "22.1")],
            allowedHosts: ["registry.npmjs.org"], requiredSecrets: [])
        let made = NewComputerPanel(
            desk.model, recipes: RecipeService(dataDirectory: desk.fleet.folder.path, run: nil),
            catalog: RecipeCatalog(recipes: [recipe], earlierRavine: ["old-one"]))
        let panel: NewComputerPanel = try desk.open(
            .newComputer, OverlayPanel(view: made, focus: made.name.input, title: "New computer", id: new, width: 400))
        #expect(desk.ids().isSuperset(of: ["\(new).hostPicker", "\(new).source", "\(new).copyIn.choose"]))

        try desk.press("\(new).hostPicker")
        let menu = try #require(panel.hosts.opened)
        #expect(menu.window === desk.window && desk.window.firstResponder === menu && menu.cursor == "This Mac")
        try desk.down()
        try desk.enter()
        #expect(panel.host == .remote("devbox") && panel.hosts.opened?.isOpen != true)
        #expect(!desk.ids().contains("\(new).copyIn.choose") && desk.text().contains(DesignCopy.Imports.onServer))

        try desk.press("\(new).source")
        #expect(panel.source.opened?.items.map(\.title) == ["Blank Ubuntu", "node-dev", "old-one"])
        #expect(panel.source.opened?.items.last?.isEnabled == false, "one of an earlier Ravine is shown and not offered")
        try desk.down()
        try desk.enter()
        #expect(panel.draft.source == .recipe("node-dev") && desk.ids().contains("\(new).recipeSummary"))
        let summary = desk.text(in: desk.view("\(new).recipeSummary"))
        for word in ["System", "ubuntu-24.04", "Packages", "nodejs 22.1", "Allowed hosts", "registry.npmjs.org", "Secrets needed", "None"] {
            #expect(summary.contains(word), "\(word)")
        }
        #expect(!desk.text().contains(DesignCopy.Imports.copyIn.uppercased()) && desk.text().contains("registered by an earlier Ravine"))

        panel.name.focus()
        try desk.type("made")
        try desk.press("\(new).create")
        #expect(desk.ids().contains("\(new).recipeFailure") && desk.text().contains(RecipeSetupRun.unavailableText))
        #expect(desk.sim.runningOpsCount == 0 && desk.shell.panel == .newComputer)
        try desk.press("\(new).cancel")
        #expect(desk.shell.panel == nil)
        await desk.close()
    }

    @Test func theBaseImageSetUpSaysItsStepAndHowFarItIs() {
        let status = BaseImageStatus(state: .downloading, downloadedBytes: 50, totalBytes: 200, image: "ubuntu-24.04", message: "")
        let card = BaseImageCard()
        card.show(status)
        #expect(card.accessibilityIdentifier() == "\(new).progress")
        #expect(card.accessibilityLabel() == status.phaseTitle && card.accessibilityValue() as? String == status.detailText)
        #expect(descendants(card).compactMap { $0 as? ProgressBar }.first?.fraction == status.fraction && status.fraction == 0.25)
        #expect(descendants(card).contains { ($0 as? NSTextField)?.stringValue == status.captionText })
    }

    // MARK: Servers

    @Test func theServersPanelGoesThroughItsPagesAndEscapeUnwindsThem() async throws {
        let ready = ServerCheckResult(outcome: .ready, platform: .linux, distro: "Ubuntu 26.04")
        let answer = Answer(ready)
        let desk = try await Desk(remotes: ["devbox": .linux], serverChecker: { _, _, _ throws(RavineError) in answer.check })
        let fleet = desk.fleet.fleet
        let panel: ServersPanel = try desk.open(.hosts, ServersPanel.panel(desk.model))
        #expect(desk.overlay.plate?.accessibilityIdentifier() == hosts && desk.overlay.plate?.frame.width == 500)
        #expect(desk.ids().isSuperset(of: ["\(hosts).close", "\(hosts).thisMac", "\(hosts).addServer"]) && !desk.ids().contains("\(hosts).back"))
        for word in ["Servers", "This Mac", "devbox", "me@devbox", "Live"] { #expect(desk.text().contains(word), "\(word)") }

        try desk.press("\(hosts).thisMac")
        try await desk.shows("this Mac's page") { desk.ids().isSuperset(of: ["\(self.hosts).disableSsh", "\(self.hosts).installCli"]) }
        #expect(desk.text().contains("Not linked") && !desk.ids().contains("\(hosts).removeCli"))
        #expect(desk.ids().contains("\(hosts).back") && desk.text().contains("Ravine \(fleet.localVersion)"))
        try desk.press("\(hosts).back")
        #expect(desk.shell.serversRoute == .list && desk.ids().contains("\(hosts).thisMac"))

        try desk.press("\(hosts).addServer")
        try await desk.shows("the address step") { desk.ids().isSuperset(of: ["\(self.hosts).targetField", "\(self.hosts).add"]) }
        #expect(desk.shell.serversRoute == .add)
        #expect(!desk.ids().contains("\(hosts).nameField") && (desk.view("\(hosts).add") as? OpticalButton)?.isEnabled == false)
        panel.add.target.focus()
        try desk.type("me@gpu-box")
        #expect(fleet.addServerTarget == "me@gpu-box" && (desk.view("\(hosts).add") as? OpticalButton)?.isEnabled == true)
        try desk.press(desk.button(DesignCopy.Onboarding.options))
        #expect(desk.ids().isSuperset(of: ["\(hosts).nameField", "\(hosts).dataDirField"]) && panel.add.target.isEditing)
        try desk.key(53, "\u{1B}")
        #expect(desk.shell.serversRoute == .list && desk.shell.panel == .hosts)
        try desk.press("\(hosts).addServer")
        #expect(fleet.addServerTarget == "me@gpu-box")
        panel.add.target.focus()
        try desk.enter()
        try await desk.shows("the plan") { fleet.addServerStage == .planReady(ready) && desk.ids().contains("\(self.hosts).installAndAdd") }
        #expect(desk.text().contains("gpu-box is ready") && desk.text().contains("4 of 4 ready"))
        #expect(!desk.ids().contains("\(hosts).targetField") && desk.window.firstResponder === desk.window, "no key goes to a field that left")
        try desk.press(desk.button(DesignCopy.Onboarding.planChecked))
        #expect(desk.text().contains("/dev/kvm readable") && desk.text().contains("Ubuntu 26.04"))

        answer.check = ServerCheckResult(outcome: .rootNeeded, kvmOk: false, kvmDetail: "/dev/kvm not found")
        try desk.press(desk.button(DesignCopy.Onboarding.editAddress))
        #expect(fleet.addServerStage == .target && fleet.addServerTarget == "me@gpu-box", "what was typed stays")
        try desk.press("\(hosts).add")
        try await desk.shows("what is missing") { desk.ids().contains("\(self.hosts).checkAgain") }
        #expect(desk.text().contains("3 of 4 ready") && !desk.ids().contains("\(hosts).installAndAdd"))

        desk.shell.serversRoute = .server("devbox")
        try await desk.shows("the server's page") { desk.ids().contains("\(self.hosts).remove") }
        #expect(fleet.addServerStage == .planRoot(answer.check), "a plan that waits is kept")
        for word in ["me@devbox", "Live", "Stored on devbox. Root there can read them."] { #expect(desk.text().contains(word), "\(word)") }
        try desk.press("\(hosts).remove")
        #expect(desk.ids().isSuperset(of: ["\(hosts).removeFromMac", "\(hosts).uninstall"]) && !desk.ids().contains("\(hosts).remove"))
        #expect(desk.text().contains("Remove devbox?"))
        desk.escape()
        #expect(panel.asks.remove == nil && desk.shell.serversRoute == .server("devbox") && desk.ids().contains("\(hosts).remove"))
        desk.escape()
        #expect(desk.shell.serversRoute == .list && desk.shell.panel == .hosts)

        desk.shell.serversRoute = .server("devbox")
        try await desk.shows("the server's page again") { desk.ids().contains("\(self.hosts).remove") }
        try desk.press("\(hosts).remove")

        var closes = 0
        desk.overlay.onBackdropClick = { closes += 1 }
        func clickBeside() throws {
            desk.overlay.mouseDown(with: try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: NSPoint(x: 5, y: 5), modifierFlags: [], timestamp: 0, windowNumber: desk.window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        panel.asks.isUninstalling = true
        desk.settle()
        try clickBeside()
        for id in ["close", "back"] {
            let way = try #require(desk.view("\(hosts).\(id)") as? Pressable)
            #expect(!way.accessibilityPerformPress(), "\(id) takes a press")
            way.onPress?()
        }
        desk.escape()
        #expect(closes == 0 && desk.shell.panel == .hosts && desk.shell.serversRoute == .server("devbox") && panel.asks.remove == "devbox")
        panel.asks.isUninstalling = false
        desk.settle()
        try clickBeside()
        #expect(closes == 1)

        try desk.press("\(hosts).removeFromMac")
        try await desk.shows("the server is off the list") { fleet.remoteHosts.isEmpty && desk.shell.serversRoute == .list }
        #expect(desk.text().contains(DesignCopy.Onboarding.hostsEmpty) && !desk.text().contains("me@devbox"))
        desk.escape()
        #expect(desk.shell.panel == nil && desk.overlay.plate == nil && desk.shell.inlineOverlayEscape == nil)
        await desk.close()
    }

    /// SSH turned on and the command linked each offer the way back, read from readers that touch nothing.
    @Test func thisMacSaysHowSshAndTheCommandStand() async throws {
        let bridge = try PresenterBridge(client: TestPresenterBackend(), hosts: [.local])
        let fleet = FleetStore(
            bridge: bridge, registry: nil,
            sshIncludeReader: {
                LocalSshIncludeState(local: .first, remote: .first, localConfigPath: "/tmp/none/config", remoteConfigPath: "/tmp/none/remote")
            },
            cliLinkReader: { LocalCliLinkState(status: .linked, linkPath: "/Users/me/.local/bin/ravine") })
        let page = ThisMacView(ShellModel(fleet: fleet, shell: ShellState()))
        let window = KeyWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 500, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.contentView = page
        window.orderFrontRegardless()
        func ids() -> Set<String> {
            page.layoutSubtreeIfNeeded()
            return Set(descendants(page).filter { !$0.isHiddenOrHasHiddenAncestor }.map { $0.accessibilityIdentifier() })
        }
        try await waitUntil("what this Mac has") { ids().isSuperset(of: ["\(hosts).disableSsh", "\(hosts).removeCli"]) }
        let text = descendants(page).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
        for word in ["SSH", "Enabled", "Linked at /Users/me/.local/bin/ravine", "add ~/.local/bin to your PATH", "Ravine \(fleet.localVersion)"] {
            #expect(text.contains(word), "\(word)")
        }
        #expect(!ids().contains("\(hosts).enableSsh") && !ids().contains("\(hosts).installCli"))
        window.close()
        await fleet.stopRemoteHosts()
        try? await fleet.bridge.close()
    }

    // MARK: Extensions

    @Test func extensionsAreListedInspectedAndInstalledInTheHistoryShown() async throws {
        let desk = try await Desk(computers: ["dev"])
        let dev = desk.id("dev"), install = "\(extensions).install"
        let panel: ExtensionsPanel = try desk.open(.extensions, ExtensionsPanel.panel(desk.model))
        #expect(desk.overlay.plate?.accessibilityIdentifier() == extensions)
        #expect(desk.ids().isSuperset(of: ["\(extensions).close", "\(extensions).import"]))
        try await desk.shows("the extensions the engine holds") { desk.views(ExtensionCatalogRowView.self).count == 7 }
        #expect(panel.computer == dev && desk.text().contains("7 shipped · 0 imported"))

        try desk.press(desk.views(ExtensionCatalogRowView.self).first { $0.accessibilityLabel()?.hasPrefix("Anthropic") == true })
        #expect(panel.shown?.id == "anthropic")
        try await desk.shows("its inspection") { (desk.view(install) as? OpticalButton)?.isEnabled == true }
        for word in ["Anthropic", "api.anthropic.com", "anthropic-api-key → ANTHROPIC_API_KEY · sk-ant-…", "Not installed", "+ allow api.anthropic.com"] {
            #expect(desk.text().contains(word), "\(word)")
        }
        #expect(desk.text().contains("Let Anthropic fetch web pages for this call?"), "a rule shows what it asks, whole")

        try desk.press(install)
        try await desk.shows("it is installed") {
            desk.sim.finishAll()
            return desk.ids().contains("\(self.extensions).disable")
        }
        #expect(desk.sim.installedExtensionIds == ["anthropic"] && desk.text().contains("Installed"))

        let disable = try #require(desk.view("\(extensions).disable") as? OpticalButton)
        let before = try #require(desk.bridge.projection?.history)
        desk.sim.rebuild()
        desk.bridge.sync()
        desk.winState.reconcile(with: desk.bridge.projection)
        #expect(desk.bridge.projection?.history != before)
        let calls = desk.sim.extensionCalls
        disable.onPress?()
        for _ in 0..<20 { await Task.yield() }
        #expect(desk.sim.extensionCalls == calls, "a call of the history before reached the engine")
        #expect(desk.winState.toasts.items.contains { $0.message == UserText.otherHistory })

        panel.chooseFile = { URL(fileURLWithPath: "/nonexistent/ravine-manifest.json") }
        try await desk.shows("the import") { (desk.view("\(self.extensions).import") as? Pressable)?.takesPresses == true }
        try desk.press("\(extensions).import")
        try await desk.shows("why it was not read") { desk.text().contains(DesignCopy.Extensions.unreadable) }
        try desk.press("\(extensions).close")
        #expect(desk.shell.panel == nil && desk.winState.extensionImport == .idle)
        await desk.close()
    }

    @Test func theStripTakesNoRoomWithNoPanelAndAPanelNotReadYetHoldsItsPlace() async throws {
        let desk = try await Desk(computers: ["dev"])
        let strip = ExtensionStrip(bridge: desk.bridge, window: desk.winState, computer: desk.id("dev"))
        desk.window.contentView?.pin(strip)
        desk.settle()
        #expect(strip.keys.isEmpty && strip.isHidden, "no extension is enabled on the computer")

        let card = Stack.column()
        card.show(ExtensionStrip.blocks(nil, title: "Traffic", badge: "Anthropic", readText: { _ in "" }) {})
        let words = descendants(card).compactMap { ($0 as? NSTextField)?.stringValue }
        #expect(words.contains("Traffic") && words.contains("ANTHROPIC"))
        #expect(descendants(card).contains { $0.accessibilityLabel() == DesignCopy.Panels.loading }, "bars where its values go")
        await desk.close()
    }

    // MARK: Import

    @Test func anImportIsChosenCheckedAndSentInTheHistoryItWasOpenedIn() async throws {
        let desk = try await Desk(computers: ["dev"], running: true)
        let computer = try #require(desk.bridge.projection?.computer(desk.id("dev")))
        let history = desk.bridge.projection?.history
        var closes = 0
        let panel = ImportPanel(bridge: desk.bridge, window: desk.winState, computer: computer, history: history) { closes += 1 }
        desk.window.contentView?.center(panel)
        desk.settle()
        #expect(desk.ids().isSuperset(of: [imports, "\(imports).choose", "\(imports).destField", "\(imports).submit"]))
        #expect(!panel.submit.isEnabled && !panel.dest.isEnabled && !desk.ids().contains("\(imports).includeEnv"), "nothing is chosen")

        panel.form.chooser = { "/Users/me/code/site" }
        try desk.press("\(imports).choose")
        #expect(panel.form.choice.dest == "site" && panel.dest.text == "site" && panel.submit.isEnabled)
        #expect(desk.ids().isSuperset(of: ["\(imports).includeIgnored", "\(imports).includeEnv", "\(imports).httpsRemotes", "\(imports).remove"]))
        try desk.press("\(imports).includeEnv")
        #expect(panel.form.choice.includeEnv && !panel.form.choice.includeIgnored)

        panel.dest.focus()
        try desk.type("/")
        #expect(panel.form.choice.dest == "/" && !panel.submit.isEnabled && desk.text().contains(DesignCopy.Imports.destAbsolute))
        try desk.key(51, "\u{7F}")
        try desk.type("work/site")
        #expect(panel.form.choice.dest == "work/site" && panel.submit.isEnabled && !desk.text().contains(DesignCopy.Imports.destAbsolute))

        // In another history the same number names another computer: nothing is sent there.
        let other = ImportPanel(bridge: desk.bridge, window: desk.winState, computer: computer, history: "another-history") {}
        other.form.choice.choose("/Users/me/code/site")
        desk.window.contentView?.addSubview(other)
        other.layoutSubtreeIfNeeded()
        #expect(!other.submit.isEnabled && !other.submit.accessibilityPerformPress() && desk.sim.runningOpsCount == 0)
        other.removeFromSuperview()

        try desk.press("\(imports).submit")
        try await desk.fleet.eventually("the import reaches the engine") { desk.sim.runningOpsCount > 0 }
        try await desk.shows("the panel closes once the copy shows") { closes == 1 }
        #expect(desk.bridge.importsByComputer[computer.id] != nil)
        desk.sim.finishAll()

        var hidden = 0
        let line = ImportLineView { hidden += 1 }
        desk.window.contentView?.addSubview(line)
        line.show(.copying(op: 1))
        #expect(line.accessibilityIdentifier() == "ravine.import.line" && desk.text(in: line).contains(DesignCopy.Imports.copying))
        #expect(!desk.ids(in: line).contains("ravine.import.line.hide"), "a copy under way is not set aside")
        line.show(.unseen)
        #expect(desk.text(in: line).contains(DesignCopy.Imports.unseen))
        try desk.press(descendants(line).compactMap { $0 as? OpticalButton }.first { $0.accessibilityIdentifier() == "ravine.import.line.hide" })
        #expect(hidden == 1)
        await desk.close()
    }

    /// Polish #6: clicking Choose or Remove while `dest` holds keyboard focus still updates and clears
    /// `dest.text` (and resigns focus before disabling `dest` when source is removed).
    @Test func importPanelUpdatesDestinationWhenChosenOrRemovedWhileFocused() async throws {
        let desk = try await Desk(computers: ["dev"], running: true)
        let computer = try #require(desk.bridge.projection?.computer(desk.id("dev")))
        let panel = ImportPanel(bridge: desk.bridge, window: desk.winState, computer: computer, history: desk.bridge.projection?.history) {}
        desk.window.contentView?.center(panel)
        desk.settle()

        panel.form.chooser = { "/Users/me/code/alpha" }
        try desk.press("\(imports).choose")
        #expect(panel.dest.text == "alpha")

        // Focus `dest` and clear it, then click Choose while `dest` still holds keyboard focus.
        panel.dest.focus()
        #expect(panel.dest.isEditing)
        (panel.dest.input.currentEditor() as? NSTextView)?.selectAll(nil)
        try desk.key(51, "\u{7F}")
        #expect(panel.form.choice.dest.isEmpty && panel.dest.isEditing)

        panel.form.chooser = { "/Users/me/code/beta" }
        try desk.press("\(imports).choose")
        #expect(panel.form.choice.dest == "beta" && panel.dest.text == "beta")

        // Click Remove while `dest` holds keyboard focus: blurs, clears, disables cleanly.
        panel.dest.focus()
        #expect(panel.dest.isEditing)
        try desk.press("\(imports).remove")
        #expect(panel.form.choice.source == nil && panel.dest.text.isEmpty && !panel.dest.isEditing && !panel.dest.isEnabled)
        await desk.close()
    }
}
