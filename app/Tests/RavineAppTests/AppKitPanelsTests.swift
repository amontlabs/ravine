import AppKit
import QuartzCore
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The floating panels as AppKit has them: real views in a real window far from every screen, over a
// fake engine, pressed as VoiceOver and LCU press them and typed in with the keys AppKit would send.

/// The window of a test is not the key one of the Mac, and one that is not gets no keys.
private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

@MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

/// A window with the layer that holds a panel, as the app's window has it, and no stage under it.
@MainActor private final class Desk {
    let fleet: FleetHarness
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
        model = ShellModel(fleet: fleet.fleet, shell: ShellState())
        window.isReleasedWhenClosed = false
        let content = NSView()
        content.wantsLayer = true
        window.contentView = content
        content.pin(overlay)
        window.orderFrontRegardless()
        fleet.fleet.start()
        try await fleet.settle(.local, engine, "this Mac live")
        for name in remotes.keys.sorted() { try await fleet.settle(.remote(name), fleet.remote(name), "\(name) live") }
        for name in computers {
            try await fleet.run(.setUpComputer(name: name, networkMode: .limited), on: .local, engine)
            if running { try await fleet.run(.start(computer: id(name)), on: .local, engine) }
        }
    }

    var engine: FakeEngine { fleet.localEngine }
    var store: RavineStore { model.store }
    var shell: ShellState { model.shell }
    func id(_ name: String) -> UInt64 { store.projection?.computers.first { $0.name == name }?.id ?? 0 }

    /// Shows `made` as the window shows a panel the shell opened.
    func open<Panel: NSView>(_ panel: ShellPanel, _ made: OverlayPanel) throws -> Panel {
        shell.open(panel)
        overlay.show(.panel(panel), made)
        settle()
        return try #require(made.view as? Panel)
    }

    /// Takes away a panel the shell closed, then lays out and draws what changed, as a turn of the run
    /// loop does.
    func settle() {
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
        shell.unwindEscape(in: store)
        settle()
    }

    private func seen(in root: NSView?) -> [NSView] {
        descendants(root ?? window.contentView ?? overlay).filter { !$0.isHiddenOrHasHiddenAncestor }
    }

    /// The accessibility identifiers LCU finds on screen.
    func ids(in root: NSView? = nil) -> Set<String> { Set(seen(in: root).map { $0.accessibilityIdentifier() }.filter { !$0.isEmpty }) }
    func view(_ id: String) -> NSView? { seen(in: nil).first { $0.accessibilityIdentifier() == id } }
    func views<View: NSView>(_ type: View.Type, in root: NSView? = nil) -> [View] { seen(in: root).compactMap { $0 as? View } }
    func text(in root: NSView? = nil) -> String { views(NSTextField.self, in: root).map(\.stringValue).joined(separator: "\n") }
    func button(_ title: String) -> OpticalButton? { views(OpticalButton.self).first { $0.title == title } }

    /// Presses a control as VoiceOver and LCU do.
    func press(_ id: String) throws {
        let control = try #require(view(id) as? Pressable, "nothing to press at \(id)")
        #expect(control.accessibilityPerformPress(), "\(id) takes no press")
        settle()
    }

    func press(_ control: Pressable?) throws {
        #expect(try #require(control).accessibilityPerformPress())
        settle()
    }

    /// Gives one key to the window, as the app's current event, which the fields read.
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
        // One for each thing an extension offers: `ravine.panel.extensions.<offer>`.
        #expect(all.contains("\"\\(ID.panelExtensions).\\(offer.rawValue)\""))
    }

    /// Every action a panel sends names the history it was written in, read when the panel was written
    /// and never when it is pressed.
    @Test func everySubmitNamesTheHistoryThePanelWasWrittenIn() throws {
        var calls = 0
        for file in try sources() {
            var from = file.text.startIndex
            while let found = file.text.range(of: "store.submit(", range: from..<file.text.endIndex) {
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
            #expect(!file.text.contains("history: store.projection?.history") && !file.text.contains("history: model.store.projection?.history"))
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

        // Up and Down move along the rows, and stop at the ends.
        let rows = panel.items.filter { !$0.isDisabled }.map(\.id)
        #expect(panel.picked == rows[0])
        try desk.down()
        #expect(panel.picked == rows[1] && panel.cursor == rows[1])
        #expect(desk.views(JumpToRow.self).first { $0.isAccessibilitySelected() }?.item?.id == rows[1], "the row picked is the one marked")
        try desk.up()
        try desk.up()
        #expect(panel.picked == rows[0])

        // What is typed filters at once, and Return opens the best match.
        try desk.type("db")
        #expect(panel.items.contains { $0.id == "computer-\(db)" } && !panel.items.contains { $0.title == "web" })
        #expect(panel.picked == "computer-\(db)" && panel.cursor == nil)
        try desk.enter()
        #expect(desk.store.activeComputerId == db && desk.shell.panel == nil)
        #expect(desk.overlay.plate == nil && desk.window.firstResponder === desk.window, "the keyboard is the window's again")
        #expect(desk.shell.inlineOverlayEscape == nil)

        // An action that ends something asks first: Return asks, Escape takes it back, Return twice sends.
        let again: JumpToPanel = try desk.open(.jumpTo, JumpToPanel.panel(desk.model))
        try desk.type("stop")
        #expect(again.items.map(\.id) == ["action-stop-\(db)"])
        try desk.enter()
        #expect(again.confirming?.computer == db && desk.shell.panel == .jumpTo && desk.engine.runningOps.isEmpty)
        #expect(desk.text().contains("Stop db?"))
        try desk.key(53, "\u{1B}")
        #expect(again.confirming == nil && desk.shell.panel == .jumpTo && again.field.isEditing, "Escape closes the question first")
        try desk.enter()
        try desk.enter()
        #expect(desk.shell.panel == nil)
        try await desk.fleet.eventually("the stop reaches the engine") { !desk.engine.runningOps.isEmpty }
        desk.engine.finishAll()

        // With no question open, Escape closes the panel.
        _ = try desk.open(.jumpTo, JumpToPanel.panel(desk.model)) as JumpToPanel
        try desk.key(53, "\u{1B}")
        #expect(desk.shell.panel == nil && desk.overlay.plate == nil)
        await desk.close()
    }

    @Test func anActionOfJumpToIsSentOnlyInTheHistoryItWasListedIn() async throws {
        let desk = try await Desk(computers: ["web"], running: true)
        let web = desk.id("web")
        desk.store.openComputer(web)
        let panel: JumpToPanel = try desk.open(.jumpTo, JumpToPanel.panel(desk.model))
        let listed = try #require(panel.items.first { $0.id == "action-createCheckpoint-\(web)" })
        let before = try #require(desk.store.projection?.history)

        desk.engine.rebuild()
        try await desk.fleet.eventually("the new history") { desk.store.projection.map { $0.history != before } ?? false }
        let calls = desk.engine.locked { desk.engine.clientCalls }
        listed.run()
        #expect(desk.engine.locked { desk.engine.clientCalls } == calls, "a call of the history before reached the engine")
        #expect(desk.store.toasts.items.contains { $0.message == UserText.otherHistory })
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
        // No server to choose before one is added, no recipe registered, and nothing under way.
        for id in ["hostPicker", "source", "progress", "copyIn.includeEnv"] { #expect(!ids.contains("\(new).\(id)"), "\(id)") }
        #expect(panel.name.isEditing && !panel.create.isEnabled, "nothing to set up without a name")

        try desk.type("box")
        #expect(panel.create.isEnabled && panel.network.active == .limited)
        try desk.press(panel.network.segments.last)
        #expect(panel.draft.mode == .open && panel.network.active == .open)
        // A folder of the Mac is copied in once the computer runs: its switches show with it.
        panel.copyIn.chooser = { "/Users/me/code/site" }
        try desk.press("\(new).copyIn.choose")
        #expect(panel.copyIn.choice.dest == "site" && desk.ids().isSuperset(of: ["\(new).copyIn.includeEnv", "\(new).copyIn.remove"]))
        try desk.press("\(new).copyIn.remove")
        #expect(panel.copyIn.choice.source == nil)

        // Return in the name sends, and the dialog waits: nothing is shown before the engine has it.
        panel.name.focus()
        try desk.enter()
        try await desk.fleet.eventually("the set-up reaches the engine") { !desk.engine.runningOps.isEmpty }
        try await desk.shows("the dialog waits") { panel.create.isBusy && !panel.name.isEnabled }
        #expect(desk.shell.panel == .newComputer && panel.isBusy)
        desk.engine.finishAll()
        try await desk.shows("the computer opens") { desk.shell.panel == nil && desk.store.activeComputerId != nil }
        let made = try #require(desk.store.projection?.computers.first)
        #expect(made.name == "box" && made.networkMode == .open && desk.store.activeComputerId == made.id)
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

        // The server is chosen in a menu drawn in the window, with the keyboard.
        try desk.press("\(new).hostPicker")
        let menu = try #require(panel.hosts.opened)
        #expect(menu.window === desk.window && desk.window.firstResponder === menu && menu.cursor == "This Mac")
        try desk.down()
        try desk.enter()
        #expect(panel.host == .remote("devbox") && panel.hosts.opened?.isOpen != true)
        // A server copies in nothing of this Mac.
        #expect(!desk.ids().contains("\(new).copyIn.choose") && desk.text().contains(DesignCopy.Imports.onServer))

        // A recipe shows what it adds and needs before anything is made from it, and takes no copy-in.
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

        // This build of the test has no `ravine` to run: the dialog says so, and nothing is sent.
        panel.name.focus()
        try desk.type("made")
        try desk.press("\(new).create")
        #expect(desk.ids().contains("\(new).recipeFailure") && desk.text().contains(RecipeSetupRun.unavailableText))
        #expect(desk.engine.runningOps.isEmpty && desk.fleet.remote().runningOps.isEmpty && desk.shell.panel == .newComputer)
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

        // This Mac: what is on it is read, and each part offers its one change. With no data folder there
        // is no include to read, and the fleet of a test says it is there.
        try desk.press("\(hosts).thisMac")
        try await desk.shows("this Mac's page") { desk.ids().isSuperset(of: ["\(self.hosts).disableSsh", "\(self.hosts).installCli"]) }
        #expect(desk.text().contains("Not linked") && !desk.ids().contains("\(hosts).removeCli"))
        #expect(desk.ids().contains("\(hosts).back") && desk.text().contains("Ravine \(fleet.localVersion)"))
        try desk.press("\(hosts).back")
        #expect(desk.shell.serversRoute == .list && desk.ids().contains("\(hosts).thisMac"))

        // Add server: the address, then a check that changes nothing, then what it found.
        try desk.press("\(hosts).addServer")
        try await desk.shows("the address step") { desk.ids().isSuperset(of: ["\(self.hosts).targetField", "\(self.hosts).add"]) }
        #expect(desk.shell.serversRoute == .add)
        #expect(!desk.ids().contains("\(hosts).nameField") && (desk.view("\(hosts).add") as? OpticalButton)?.isEnabled == false)
        panel.add.target.focus()
        try desk.type("me@gpu-box")
        #expect(fleet.addServerTarget == "me@gpu-box" && (desk.view("\(hosts).add") as? OpticalButton)?.isEnabled == true)
        try desk.press(desk.button(DesignCopy.Onboarding.options))
        #expect(desk.ids().isSuperset(of: ["\(hosts).nameField", "\(hosts).dataDirField"]) && panel.add.target.isEditing)
        // Escape typed in a field of the panel is the panel's: it goes back, as Escape anywhere in it does.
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

        // What a server lacks is said with the way to check again.
        answer.check = ServerCheckResult(outcome: .rootNeeded, kvmOk: false, kvmDetail: "/dev/kvm not found")
        try desk.press(desk.button(DesignCopy.Onboarding.editAddress))
        #expect(fleet.addServerStage == .target && fleet.addServerTarget == "me@gpu-box", "what was typed stays")
        try desk.press("\(hosts).add")
        try await desk.shows("what is missing") { desk.ids().contains("\(self.hosts).checkAgain") }
        #expect(desk.text().contains("3 of 4 ready") && !desk.ids().contains("\(hosts).installAndAdd"))

        // One server: how it stands, then the question before it is taken off. Escape answers the
        // question, then goes back to the list.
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

        // While Ravine is being removed there, nothing closes the panel that will say how it ended.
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
        let fleet = FleetStore(
            local: FleetHarness.store(of: FakeEngine()), registry: nil, transportFactory: { _ in fatalError("no server here") },
            sshIncludeReader: {
                LocalSshIncludeState(local: .first, remote: .first, localConfigPath: "/tmp/none/config", remoteConfigPath: "/tmp/none/remote")
            },
            cliLinkReader: { LocalCliLinkState(status: .linked, linkPath: "/Users/me/.local/bin/ravine") })
        let page = ThisMacView(ShellModel(fleet: fleet, shell: ShellState()))
        let window = KeyWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 500, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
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
        await fleet.local.stop()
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

        // The one picked shows every grant, what installing it changes on the computer, and its files.
        try desk.press(desk.views(ExtensionCatalogRowView.self).first { $0.accessibilityLabel()?.hasPrefix("Anthropic") == true })
        #expect(panel.shown?.id == "anthropic")
        try await desk.shows("its inspection") { (desk.view(install) as? OpticalButton)?.isEnabled == true }
        for word in ["Anthropic", "api.anthropic.com", "anthropic-api-key → ANTHROPIC_API_KEY · sk-ant-…", "Not installed", "+ allow api.anthropic.com"] {
            #expect(desk.text().contains(word), "\(word)")
        }
        #expect(desk.text().contains("Let Anthropic fetch web pages for this call?"), "a rule shows what it asks, whole")

        // Installing confirms the digest shown, on the computer picked.
        try desk.press(install)
        try await desk.shows("it is installed") {
            desk.engine.finishAll()
            return desk.ids().contains("\(self.extensions).disable")
        }
        #expect(desk.engine.locked { desk.engine.state.extensions.map(\.id) } == ["anthropic"] && desk.text().contains("Installed"))

        // What it offers was written in the history shown then: in the next, the same press sends nothing.
        let disable = try #require(desk.view("\(extensions).disable") as? OpticalButton)
        let before = try #require(desk.store.projection?.history)
        desk.engine.rebuild()
        try await desk.fleet.eventually("the new history") { desk.store.projection.map { $0.history != before } ?? false }
        let calls = desk.engine.locked { desk.engine.extensionCalls }
        disable.onPress?()
        for _ in 0..<20 { await Task.yield() }
        #expect(desk.engine.locked { desk.engine.extensionCalls } == calls, "a call of the history before reached the engine")
        #expect(desk.store.toasts.items.contains { $0.message == UserText.otherHistory })

        // A file that cannot be read says why in the list, and changes nothing.
        panel.chooseFile = { URL(fileURLWithPath: "/nonexistent/ravine-manifest.json") }
        // Nothing is imported while the new history connects.
        try await desk.shows("the import") { (desk.view("\(self.extensions).import") as? Pressable)?.takesPresses == true }
        try desk.press("\(extensions).import")
        try await desk.shows("why it was not read") { desk.text().contains(DesignCopy.Extensions.unreadable) }
        try desk.press("\(extensions).close")
        #expect(desk.shell.panel == nil && desk.store.extensionImport == .idle)
        await desk.close()
    }

    @Test func theStripTakesNoRoomWithNoPanelAndAPanelNotReadYetHoldsItsPlace() async throws {
        let desk = try await Desk(computers: ["dev"])
        let strip = ExtensionStrip(store: desk.store, computer: desk.id("dev"))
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
        let computer = try #require(desk.store.projection?.computer(desk.id("dev")))
        let history = desk.store.projection?.history
        var closes = 0
        let panel = ImportPanel(store: desk.store, computer: computer, history: history) { closes += 1 }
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

        // Where it lands is checked as the engine checks it, as it is typed.
        panel.dest.focus()
        try desk.type("/")
        #expect(panel.form.choice.dest == "/" && !panel.submit.isEnabled && desk.text().contains(DesignCopy.Imports.destAbsolute))
        try desk.key(51, "\u{7F}")
        try desk.type("work/site")
        #expect(panel.form.choice.dest == "work/site" && panel.submit.isEnabled && !desk.text().contains(DesignCopy.Imports.destAbsolute))

        // In another history the same number names another computer: nothing is sent there.
        let other = ImportPanel(store: desk.store, computer: computer, history: "another-history") {}
        other.form.choice.choose("/Users/me/code/site")
        desk.window.contentView?.addSubview(other)
        other.layoutSubtreeIfNeeded()
        #expect(!other.submit.isEnabled && !other.submit.accessibilityPerformPress() && desk.engine.runningOps.isEmpty)
        other.removeFromSuperview()

        try desk.press("\(imports).submit")
        try await desk.fleet.eventually("the import reaches the engine") { !desk.engine.runningOps.isEmpty }
        try await desk.shows("the panel closes once the copy shows") { closes == 1 }
        #expect(desk.store.importsByComputer[computer.id] != nil)
        desk.engine.finishAll()

        // The line under the spine: the copy under way, then how it ended, with the way to hide it.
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
}
