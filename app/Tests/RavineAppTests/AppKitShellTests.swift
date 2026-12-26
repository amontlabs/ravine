import AppKit
import Foundation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The window of the app as AppKit has it: real views in real windows far from every screen, driven by
// the events AppKit would send.

/// The window of a test is not the key one of the Mac, and one that is not gets keys and first clicks
/// otherwise.
private final class KeyWindow: NSWindow {
    var isKey = true
    override var isKeyWindow: Bool { isKey }
}

/// A window over `TestPresenterBackend` + `PresenterBridge` + `FleetStore`, its stage, docks and
/// panels plain views that say which they are.
@MainActor
private final class Shell {
    struct ComputerEntry {
        var id: UInt64
        var name: String
        var state: ComputerState
        var pauseCause: PauseCause?
    }

    let folder: URL
    let registry: HostRegistry
    let harness: PresenterHarness
    let fleet: FleetStore
    let model: ShellModel
    let controller: MainWindowController
    var receipts: [ShellSlots.ReceiptCommand] = []

    private var computerRows: [ComputerEntry] = []
    private var linkRows: [(id: UInt64, json: JSONValue)] = []
    private var askRows: [JSONValue] = []
    private var nextComputerId: UInt64 = 1
    private var nextLinkId: UInt64 = 1
    private var nextAskLine: UInt32 = 1
    private var seq: UInt64 = 1

    /// A view of a slot with a field in it.
    final class Part: NSView {
        let name: String
        let field = NSTextField(string: "")

        init(_ name: String) {
            self.name = name
            super.init(frame: .zero)
            pin(field, x: 20, y: 60)
        }

        required init?(coder: NSCoder) { nil }
    }

    init(
        computers: [String] = [], remotes: [String: RemotePlatform?] = [:],
        bridgeFactory: FleetStore.BridgeFactory? = nil, tracer: AppKitTracer = .shared
    ) async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-shell-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        registry = HostRegistry(dataDirectory: folder.path)
        let remoteNames = remotes.keys.sorted()
        for name in remoteNames {
            let osWord: String? = switch remotes[name] ?? nil {
            case .linux: "linux"
            case .mac: "darwin"
            case .other, nil: nil
            }
            try registry.add(HostEntry(name: name, sshTarget: "me@\(name)", os: osWord), nowNs: 1)
        }
        harness = try PresenterHarness(hosts: [.local] + remoteNames.map(HostID.remote))
        fleet = FleetStore(
            bridge: harness.bridge,
            registry: registry,
            userSshConfig: folder.appendingPathComponent("user_ssh_config").path,
            defaults: nil,
            cliLinkReader: FleetHarness.noCliLink,
            bridgeFactory: bridgeFactory)
        model = ShellModel(fleet: fleet, shell: ShellState(), tracer: tracer)
        final class Late { weak var shell: Shell? }
        let late = Late()
        controller = MainWindowController(model, slots: ShellSlots(
            overview: { Part("overview") }, workspace: { Part("computer \($0)") },
            dock: { _, content in Part(content.traceName) },
            panel: { panel in
                let part = Part(panel.traceName)
                return OverlayPanel(
                    view: part, focus: part.field, title: panel.traceName, id: "ravine.panel.\(panel.traceName)", width: 400)
            },
            receipt: { command, _ in
                late.shell?.receipts.append(command)
                return true
            }), window: KeyWindow(), autosaveName: nil)
        late.shell = self

        for (idx, name) in remoteNames.enumerated() {
            harness.stageProjection(
                PresenterTestWire.projection(history: PresenterTestWire.historyHex(UInt64(idx + 2))),
                on: .remote(name))
        }
        stageProjection()
        for name in computers {
            addComputer(name)
        }
        fleet.start()
        window.setFrame(NSRect(x: -20_000, y: -20_000, width: 1260, height: 760), display: false)
        controller.fill(window)
        try await shows("the stage") { self.root.stage != nil && self.root.topBar.overview.frame.width > 0 }
    }

    var window: NSWindow { controller.window! }
    var root: RootView { controller.root! }
    var topBar: TopBar { root.topBar }
    var bridge: PresenterBridge { model.bridge }
    var windowState: WindowState { model.window }
    var shell: ShellState { model.shell }
    var backend: TestPresenterBackend { harness.backend }

    func id(_ name: String) -> UInt64 { bridge.projection!.computers.first { $0.name == name }!.id }

    @discardableResult
    func addComputer(_ name: String, state: ComputerState = .running) -> UInt64 {
        let id = nextComputerId
        nextComputerId += 1
        computerRows.append(ComputerEntry(id: id, name: name, state: state, pauseCause: nil))
        backend.stageAux(.sshInfo(computer: id), host: 0, value: .members([
            "ssh_alias": .string(name),
            "user": .string("agent"),
            "config_installed": .bool(true),
            "ssh_command": .string("ssh \(name)"),
        ]))
        stageProjection()
        return id
    }

    func setComputerState(_ id: UInt64, state: ComputerState, pauseCause: PauseCause? = nil) {
        if let idx = computerRows.firstIndex(where: { $0.id == id }) {
            computerRows[idx].state = state
            computerRows[idx].pauseCause = pauseCause
        }
        stageProjection()
    }

    @discardableResult
    func requestLink(_ computerId: UInt64) -> UInt64 {
        let id = nextLinkId
        nextLinkId += 1
        linkRows.append((id, PresenterTestWire.linkRow(id: id, computer: computerId)))
        stageProjection()
        return id
    }

    func removeLink(_ linkId: UInt64) {
        linkRows.removeAll { $0.id == linkId }
        stageProjection()
    }

    @discardableResult
    func holdRequest(_ computerId: UInt64, host: String, method: String = "GET", path: String = "/") -> UInt32 {
        let line = nextAskLine
        nextAskLine += 1
        askRows.append(PresenterTestWire.askLine(
            computer: computerId, line: line, host: host, method: method, path: path, status: .held))
        stageProjection()
        return line
    }

    func disconnectLocal() {
        stageProjection(phase: .disconnected)
    }

    func stageProjection(phase: PresenterHost.Phase = .live) {
        seq += 1
        let proj = PresenterTestWire.projection(
            seq: seq,
            computers: computerRows.map {
                PresenterTestWire.computerRow(
                    id: $0.id, name: $0.name, state: $0.state, networkMode: .limited, pauseCause: $0.pauseCause)
            },
            links: linkRows.map(\.json),
            askLines: askRows)
        harness.stageProjection(proj, on: .local, phase: phase)
        fleet.sync()
    }

    func openComputer(_ id: UInt64) {
        windowState.openComputer(id, in: bridge.projection)
        try? windowState.syncView(to: bridge, host: model.host)
    }

    func showOverview() {
        windowState.showOverview()
        try? windowState.syncView(to: bridge, host: model.host)
    }

    func recordedCalls() -> [UserAction] {
        backend.recordedActions
            .filter { $0.kind == "call" }
            .compactMap { $0.data.flatMap(UserAction.init(engineCall:)) }
    }

    /// Waits until the window, laid out as before each frame, shows what `condition` asks.
    func shows(_ what: String, _ condition: @escaping () -> Bool) async throws {
        try await waitUntil(what, timeout: .seconds(3)) {
            self.window.layoutIfNeeded()
            return condition()
        }
    }

    func views<View: NSView>(_ type: View.Type, in root: NSView? = nil) -> [View] {
        let root = root ?? self.root
        return ((root as? View).map { [$0] } ?? []) + root.subviews.flatMap { views(type, in: $0) }
    }

    func text(in view: NSView) -> String {
        views(NSTextField.self, in: view).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue).joined(separator: " ")
    }

    func button(_ words: String, in view: NSView? = nil) -> Pressable? {
        views(Pressable.self, in: view).first { $0.accessibilityLabel() == words && !$0.isHiddenOrHasHiddenAncestor }
    }

    /// The view a click at `point` of `view` is sent to.
    func hit(_ view: NSView, at point: NSPoint? = nil) -> NSView? {
        let point = point ?? NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        return root.superview?.hitTest(view.convert(point, to: nil))
    }

    func key(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], repeats: Bool = false) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeats, keyCode: code)!
    }

    func close() async {
        window.close()
        await fleet.stopRemoteHosts()
        await harness.close()
        try? FileManager.default.removeItem(at: folder)
    }
}

@Suite(.serialized) @MainActor struct AppKitShellTests {
    // MARK: The overlay

    @Test func nothingOpenIsNotThereForAClickAndClosingGivesTheKeyboardBack() async throws {
        let s = try await Shell()
        let overlay = s.root.overlay, middle = NSPoint(x: 600, y: 300)
        #expect(overlay.hitTest(middle) == nil)
        #expect(s.hit(s.root, at: middle)?.isDescendant(of: overlay) == false)

        s.shell.open(.newComputer)
        try await s.shows("the panel") { overlay.shown == .panel(.newComputer) && overlay.plate?.frame.width == 400 }
        let field = try #require(s.views(Shell.Part.self, in: overlay).first).field
        #expect(field.currentEditor() != nil, "the panel's field has the keyboard")
        #expect(overlay.hitTest(NSPoint(x: 20, y: 700)) === overlay)
        #expect(overlay.plate?.accessibilityIdentifier() == "ravine.panel.newComputer")
        #expect(overlay.accessibilityIdentifier().isEmpty)

        s.shell.close()
        s.root.showOverlay()
        // At once, not after a fade: no view is left for a click, nor for the keyboard.
        #expect(overlay.hitTest(middle) == nil)
        #expect(overlay.subviews.isEmpty)
        #expect(s.window.firstResponder === s.window)
        #expect(field.window == nil)
        await s.close()
    }

    @Test func aClickBesideThePanelClosesItAndOneOnItDoesNot() async throws {
        let s = try await Shell()
        s.shell.open(.jumpTo)
        try await s.shows("the panel") { s.root.overlay.plate?.frame.width == 400 }
        let plate = try #require(s.root.overlay.plate)
        func click(_ point: NSPoint) {
            s.root.superview?.hitTest(point)?.mouseDown(with: NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: s.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
        click(plate.convert(NSPoint(x: 5, y: 5), to: nil))
        #expect(s.shell.panel == .jumpTo)
        click(NSPoint(x: 60, y: 300))
        #expect(s.shell.overlay == .none)
        await s.close()
    }

    @Test func onePanelTakesThePlaceOfAnother() async throws {
        let s = try await Shell()
        s.shell.open(.newComputer)
        try await s.shows("the first") { s.root.overlay.shown == .panel(.newComputer) }
        s.shell.open(.hosts)
        try await s.shows("the second") { s.root.overlay.shown == .panel(.hosts) }
        #expect(s.views(Shell.Part.self, in: s.root.overlay).map(\.name) == ["hosts"])
        #expect(s.root.overlay.subviews.count == 1)
        await s.close()
    }

    /// Other connections take the place of those that closed: what was made on the ones before is made again.
    @Test func theStageAndThePanelAreMadeAgainOnNewConnections() async throws {
        let next = TestPresenterBackend()
        next.stageProjection(PresenterTestWire.projection(), host: 0, phase: .live, notify: false)
        let s = try await Shell(bridgeFactory: { _ throws(RavineError) in
            let bridge = try PresenterBridge(client: next)
            bridge.sync()
            return bridge
        })
        s.shell.open(.hosts)
        s.shell.openDock(.secrets(returnToBoundary: false), for: .overview)
        try await s.shows("the panel and the dock") { s.root.overlay.shown == .panel(.hosts) && s.root.dock != nil }
        func parts() -> [NSView] { s.views(Shell.Part.self) }
        let before = parts()
        #expect(before.count == 3)
        try await s.bridge.close()
        try s.fleet.reopenBridge()
        try await s.shows("others") { parts().count == 3 && Set(parts().map(ObjectIdentifier.init)).isDisjoint(with: before.map(ObjectIdentifier.init)) }
        #expect(s.root.overlay.shown == .panel(.hosts) && s.shell.overlay == .panel(.hosts))
        await s.close()
    }

    // MARK: The top bar

    @Test(arguments: [1400.0, 1000])
    func everyControlOfTheTopBarTakesItsOwnClicks(width: CGFloat) async throws {
        let s = try await Shell(computers: ["api", "web"])
        s.window.setContentSize(NSSize(width: width, height: 700))
        _ = s.requestLink(s.id("web"))
        #expect(Set(s.topBar.controls.map { $0.accessibilityIdentifier() }) == [
            "ravine.topBar.overview", "ravine.topBar.switcher", "ravine.topBar.waiting", "ravine.topBar.sshCopy",
            "ravine.topBar.jumpTo", "ravine.topBar.secrets", "ravine.topBar.newComputer",
        ])
        #expect(s.topBar.accessibilityIdentifier() == "ravine.topBar")

        func shown() -> [String] { s.topBar.controls.filter { !$0.isHidden }.map { $0.accessibilityIdentifier() } }
        func place(_ control: NSView) -> NSRect { control.convert(control.bounds, to: s.topBar) }
        func checkClicks() {
            var last: CGFloat = 0
            for control in s.topBar.controls.filter({ !$0.isHidden }).sorted(by: { place($0).minX < place($1).minX }) {
                #expect(place(control).minX >= last, "\(control.accessibilityIdentifier()) covers the one before it")
                last = place(control).maxX
                for x in [2, control.bounds.midX, control.bounds.maxX - 2] {
                    #expect(s.hit(control, at: NSPoint(x: x, y: control.bounds.midY)) === control, "\(control.accessibilityIdentifier())")
                }
            }
            #expect(last <= s.topBar.bounds.maxX)
        }
        try await s.shows("Overview's controls") { shown().contains("ravine.topBar.newComputer") && s.topBar.bounds.width == width }
        #expect(Set(shown()) == ["ravine.topBar.overview", "ravine.topBar.newComputer", "ravine.topBar.jumpTo", "ravine.topBar.secrets"])
        checkClicks()

        s.openComputer(s.id("api"))
        try await s.shows("a computer's controls") { shown().contains("ravine.topBar.waiting") && shown().contains("ravine.topBar.sshCopy") }
        #expect(!shown().contains("ravine.topBar.newComputer"))
        #expect(s.topBar.switcher.accessibilityValue() as? String == "api")
        #expect(s.topBar.waiting.accessibilityLabel() == "1 other computer needs you")
        checkClicks()

        // Between two controls is the bar, which a drag moves the window by.
        let gap = NSPoint(x: (place(s.topBar.ssh).maxX + place(s.topBar.jumpTo).minX) / 2, y: 20)
        #expect(s.hit(s.topBar, at: gap) === s.topBar)
        await s.close()
    }

    @Test func theTrafficLightsAreCenteredOnTheBarAndLeaveItsControlsAlone() async throws {
        let s = try await Shell()
        #expect(s.topBar.bounds.height == 40)
        #expect(s.window.titlebarAccessoryViewControllers.isEmpty)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let light = try #require(s.window.standardWindowButton(button))
            let frame = s.topBar.convert(light.bounds, from: light)
            #expect(frame.midY == 20)
            #expect(frame.maxX < s.topBar.overview.convert(NSPoint.zero, to: s.topBar).x)
        }
        await s.close()
    }

    @Test func theTopBarOpensWhatItsControlsName() async throws {
        let s = try await Shell(computers: ["api"])
        s.topBar.newComputer.onPress?()
        #expect(s.shell.panel == .newComputer)
        s.topBar.jumpTo.onPress?()
        #expect(s.shell.panel == .jumpTo)
        s.shell.close()
        s.topBar.secrets.onPress?()
        try await s.shows("the secrets") { s.root.dock?.content.isSecrets == true && s.topBar.secrets.isOn }
        s.openComputer(s.id("api"))
        s.topBar.switcher.onPress?()
        #expect(s.shell.showsSwitcher)
        s.topBar.overview.onPress?()
        #expect(s.shell.overlay == .none && s.windowState.activeView == .overview)
        await s.close()
    }

    @Test func topBarSecretsShowsTitleAndShortcutWhenWideAndCollapsesWhenNarrow() async throws {
        let s = try await Shell(computers: ["api"])
        s.window.setContentSize(NSSize(width: 1280, height: 760))
        try await s.shows("wide secrets button") { s.topBar.bounds.width == 1280 && s.topBar.secrets.title == "Secrets" }
        let keyCap = s.views(OpticalKeyCap.self, in: s.topBar.secrets).first
        #expect(keyCap != nil && keyCap?.isHidden == false)
        #expect(s.text(in: s.topBar.secrets).contains("Secrets") && s.text(in: s.topBar.secrets).contains(DesignCopy.Shortcut.secrets))

        s.window.setContentSize(NSSize(width: 1000, height: 760))
        try await s.shows("narrow secrets button") { s.topBar.bounds.width == 1000 && s.topBar.secrets.title.isEmpty }
        #expect(keyCap?.isHidden == true)
        await s.close()
    }

    // MARK: Keys

    @Test func escapeUnwindsOneThingAtATimeAlsoFromAField() async throws {
        let s = try await Shell(computers: ["api"])
        s.shell.toggleSecrets(for: .overview)
        s.shell.open(.jumpTo)
        try await s.shows("the panel over the dock") { s.root.overlay.plate != nil && s.root.dock != nil }
        #expect(s.window.firstResponder is NSTextView, "the panel's field has the keyboard")
        s.window.animationBehavior = .none
        s.window.orderFrontRegardless()
        s.window.sendEvent(s.key(53, "\u{1b}"))
        #expect(s.shell.overlay == .none)
        #expect(s.shell.dock(for: .overview) != nil)
        try await s.shows("no panel") { s.root.overlay.plate == nil }
        #expect(s.window.firstResponder === s.window)
        s.window.sendEvent(s.key(53, "\u{1b}"))
        #expect(s.shell.dock(for: .overview) == nil)
        try await s.shows("no dock") { s.root.dock == nil }
        await s.close()
    }

    /// The digits are signs on AZERTY: the place of the key counts, not what it types.
    @Test func theRowOfDigitsPicksALensOnAnyKeyboard() async throws {
        let s = try await Shell(computers: ["api"])
        let id = s.id("api")
        s.openComputer(id)
        try await s.shows("the computer") { s.views(Shell.Part.self).map(\.name) == ["computer \(id)"] }
        for (code, typed, lens) in [(19, "é", ComputerLens.diff), (20, "\"", .network), (21, "'", .traffic), (18, "&", .record)] {
            s.window.sendEvent(s.key(UInt16(code), typed))
            #expect(s.windowState.lens(of: id) == lens)
        }
        s.window.sendEvent(s.key(19, "2", .command))
        #expect(s.windowState.lens(of: id) == .record, "a digit with Command is a menu's")
        s.shell.open(.jumpTo)
        s.window.sendEvent(s.key(19, "2"))
        #expect(s.windowState.lens(of: id) == .record, "a panel is open")
        await s.close()
    }

    @Test func commandReturnConfirmsAndTheReceiptKeysReachTheStage() async throws {
        let s = try await Shell(computers: ["api"])
        let id = s.id("api")
        s.openComputer(id)
        s.shell.askConfirmation(DestructiveConfirmation(kind: .stop, computer: id, history: s.bridge.projection?.history))
        try await s.shows("the question") { s.button("Stop") != nil && s.text(in: s.root).contains("Stop api?") }
        #expect(s.root.performKeyEquivalent(with: s.key(36, "\r", .command)))
        #expect(s.shell.pendingConfirmation == nil)
        #expect(s.recordedCalls().map(\.engineCall).contains(UserAction.stop(computer: id).engineCall))
        try await s.shows("no question") { s.button("Stop") == nil }

        #expect(s.root.performKeyEquivalent(with: s.key(8, "C", [.command, .shift])))
        #expect(s.root.performKeyEquivalent(with: s.key(14, "E", [.command, .shift])))
        #expect(s.receipts == [.copy, .export])
        let field = try #require(s.views(Shell.Part.self).first).field
        s.window.makeFirstResponder(field)
        #expect(!s.root.performKeyEquivalent(with: s.key(8, "C", [.command, .shift])), "a field keeps its keys")
        await s.close()
    }

    @Test func aHeldKeyMovesAndTypesButActsOnce() async throws {
        let s = try await Shell()
        let keys = KeyboardFocusTracker()
        func passes(_ code: UInt16, _ typed: String, _ modifiers: NSEvent.ModifierFlags = [], repeats: Bool = true) -> Bool {
            keys.passes(KeyRepeat.Press(s.key(code, typed, modifiers, repeats: repeats)), in: s.window)
        }
        #expect(passes(15, "r", repeats: false) && !passes(15, "r"))
        #expect(!passes(36, "\r") && !passes(53, "\u{1b}") && !passes(40, "k", .command))
        #expect(passes(125, "\u{F701}"), "an arrow moves for as long as it is held")
        #expect(keys.isKeyboardNavigating)
        #expect(keys.passes(nil, in: s.window) && !keys.isKeyboardNavigating, "a press of the mouse")

        s.shell.open(.jumpTo)
        try await s.shows("the field") { s.window.firstResponder is NSTextView }
        #expect(passes(15, "r") && passes(51, "\u{7f}"))
        #expect(!passes(36, "\r"))
        await s.close()
    }

    // MARK: The window

    /// Without it macOS 15 tracks nothing a view reads, and no view would draw what changed.
    @Test func theAppAsksForObservationTracking() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any]
        #expect(plist?["NSObservationTrackingEnabled"] as? Bool == true)
    }

    @Test func aClosedWindowHoldsNothingAndOpensAgainAsItWas() async throws {
        let s = try await Shell(computers: ["api"])
        s.shell.toggleSecrets(for: .overview)
        s.shell.open(.jumpTo)
        try await s.shows("the panel and the dock") { s.root.overlay.plate != nil && s.root.dock != nil }
        weak let before = s.controller.root
        autoreleasepool { s.window.close() }
        try await waitUntil("the content is gone") { before == nil }
        #expect(s.controller.root == nil && RavineMainWindow.current !== s.window)
        #expect(s.shell.panel == .jumpTo && s.shell.dock(for: .overview) != nil)

        s.controller.fill(s.window)
        try await s.shows("both again") { s.root.overlay.shown == .panel(.jumpTo) && s.root.dock != nil && s.root.stage != nil }
        let panel = try #require(s.views(Shell.Part.self, in: s.root.overlay).first)
        #expect(panel.field.currentEditor() != nil, "the panel has the keyboard again")
        await s.close()
    }

    @Test func theDockSitsBesideOverviewAndUnderTheSpineOfAComputer() async throws {
        let s = try await Shell(computers: ["api"])
        let id = s.id("api")
        s.shell.toggleSecrets(for: .overview)
        try await s.shows("the secrets") { s.root.dock?.view.frame.width == 360 }
        var dock = try #require(s.root.dock?.view), stage = try #require(s.root.stage)
        #expect(dock.accessibilityIdentifier() == "ravine.dock.secrets")
        #expect(dock.frame.height == stage.frame.height && stage.frame.width == 1260)
        #expect(stage.additionalSafeAreaInsets.right == 360)

        s.openComputer(id)
        try await s.shows("no dock") { s.root.dock == nil && s.views(Shell.Part.self).map(\.name) == ["computer \(id)"] }
        #expect(s.root.stage?.additionalSafeAreaInsets.right == 0)
        s.shell.openBoundary(for: id)
        try await s.shows("the boundary") {
            s.root.dock?.view.accessibilityIdentifier() == "ravine.dock.boundary" && s.root.dock?.view.frame.width == 360
        }
        dock = try #require(s.root.dock?.view)
        stage = try #require(s.root.stage)
        #expect(stage.frame.height - dock.frame.height == 58)

        let field = try #require(dock as? Shell.Part).field
        s.window.makeFirstResponder(field)
        s.shell.closeDock(for: .computer(id))
        s.root.showDock()
        #expect(field.window == nil && field.currentEditor() == nil)
        #expect(s.window.firstResponder === s.window || s.window.firstResponder === s.root)
        await s.close()
    }

    // MARK: Strips

    @Test func damageToTheRecordKeepsACarmineRowThatLeadsToTheLine() async throws {
        let s = try await Shell(computers: ["api"])
        let id = s.id("api")
        s.openComputer(id)
        #expect(HealthRow.rows(s.model).isEmpty)
        s.backend.stageCheck(host: 0, computer: id, check: PresenterCheck(isUnchecked: false, badSeq: 9, checkedLines: 16))
        s.fleet.sync()
        try await s.shows("the strip") { s.text(in: s.root).contains("Record damaged at line 9") }
        #expect(HealthRow.rows(s.model).map(\.tone) == [.bad])
        s.windowState.selectLens(.traffic, computer: id)
        s.button("Show")?.onPress?()
        #expect(s.windowState.lens(of: id) == .record)
        #expect(s.shell.consumeRecordNavigation(for: id)?.action == .jump(9))

        s.setComputerState(id, state: .paused, pauseCause: .diskFull)
        try await s.shows("why it is paused") { s.text(in: s.root).contains("api was paused: this Mac's disk was full.") }
        s.views(Pressable.self, in: s.views(HealthStrip.self)[0]).first { $0.accessibilityLabel() == "Resume" }?.onPress?()
        #expect(s.recordedCalls().map(\.engineCall).contains(UserAction.resume(computer: id).engineCall))

        s.disconnectLocal()
        try await s.shows("the lost connection") { s.button("Reconnect now") != nil && HealthRow.rows(s.model).count > 1 }
        #expect(HealthRow.rows(s.model).first?.act == .reconnect)
        await s.close()
    }

    /// Every "Reconnect now" about this Mac also starts its engine, which may have ended.
    @Test func everyReconnectNowStartsThisMacsEngine() async throws {
        let s = try await Shell(computers: ["api"])
        let tries = Mutex(0)
        s.fleet.localEngineStarter = LocalEngineStarter(retryAfter: .seconds(600)) { _ throws(RavineError) in
            tries.withLock { $0 += 1 }
            throw .failed(.engineUnreachable, message: "down")
        }
        func isTriedAgain(_ what: String, _ press: () throws -> Void) async throws {
            try await s.shows("no try under way") { !s.fleet.isStartingLocalEngine }
            let before = tries.withLock { $0 }
            try press()
            try await s.shows("a try after \(what)") { tries.withLock { $0 } == before + 1 }
        }
        try await isTriedAgain("the engine was lost") { s.disconnectLocal() }
        try await s.shows("the strip") { s.button("Reconnect now", in: s.views(HealthStrip.self)[0]) != nil }
        try await isTriedAgain("the strip") { try #require(s.button("Reconnect now", in: s.views(HealthStrip.self)[0])).onPress?() }

        let menu = MainMenu(s.model, app: MainMenu.App(
            showWindow: {}, quit: { _ in }, showSettings: {}, windowWidth: { 1260 }, isWindowShown: { true }))
        try await isTriedAgain("the menu") { #expect(menu.menu.performKeyEquivalent(with: s.key(15, "r", .command))) }

        let deck = Deck(s.model, showWindow: {}, quit: {}), hosted = HostedView(deck, width: 340, fills: false)
        try await s.shows("the deck") {
            hosted.draw()
            return hosted.button("Reconnect now") != nil
        }
        try await isTriedAgain("the deck") { #expect(hosted.press("Reconnect now")) }
        hosted.close()

        let jump = JumpToPanel(s.model)
        let jumping = HostedView(jump, width: 560)
        try await s.shows("Jump to") {
            jumping.draw()
            return jump.items.contains { $0.id == "reconnect" }
        }
        try await isTriedAgain("Jump to") { try #require(jump.items.first { $0.id == "reconnect" }).run() }
        jumping.close()

        s.backend.modifyHost(0) { ($0.projection, $0.history, $0.computers) = (nil, nil, nil) }
        s.backend.bump([.fleet, .projection], notify: false)
        s.fleet.sync()
        try await s.shows("the stage that waits") { s.root.stage.map { s.button("Reconnect now", in: $0) != nil } == true }
        try await isTriedAgain("the stage that waits") { try #require(s.button("Reconnect now", in: s.root.stage)).onPress?() }
        await s.close()
    }

    /// An answer or an order that was not taken is said, wherever it was given: the state it was given on has moved
    /// on, or the app could not hand it over.
    @Test(arguments: [RavineErrorCode.historyChanged, .tableFull])
    func anAnswerThatWasNotTakenIsSaid(_ code: RavineErrorCode) async throws {
        let s = try await Shell(computers: ["api", "web"])
        let api = s.id("api")
        _ = s.requestLink(api)
        _ = s.holdRequest(api, host: "registry.npmjs.org", path: "/left-pad")
        s.setComputerState(api, state: .paused, pauseCause: .diskFull)
        s.openComputer(api)
        s.backend.setActHandler { _, _ throws(RavineError) in throw .failed(code, message: "") }
        let said = code == .historyChanged ? UserText.otherHistory : code.userMessage
        func isSaid(_ what: String, _ act: () throws -> Void) rethrows {
            for toast in s.windowState.toasts.items { s.windowState.dismissToast(toast.id) }
            try act()
            #expect(s.windowState.toasts.items.map(\.message) == [said], "\(what)")
        }
        let strip = try #require(s.views(WaitingStrip.self).first), health = try #require(s.views(HealthStrip.self).first)
        func answer(_ id: String) -> Pressable? { s.views(Pressable.self, in: strip).first { $0.accessibilityIdentifier() == id } }
        try await s.shows("what waits") {
            s.button("Deny", in: strip) != nil && answer("ask.1.deny") != nil && s.button("Resume", in: health) != nil
        }
        try isSaid("a link opened") { try #require(s.button("Open in browser", in: strip)).onPress?() }
        let link = try #require(s.views(Pressable.self, in: strip).first { $0.accessibilityLabel() == "Deny" && $0.accessibilityIdentifier() != "ask.1.deny" })
        isSaid("a link denied") { link.onPress?() }
        try isSaid("a request denied") { try #require(answer("ask.1.deny")).onPress?() }
        try isSaid("a request allowed") { try #require(answer("ask.1.allow_once")).onPress?() }
        try isSaid("a resume") { try #require(s.button("Resume", in: health)).onPress?() }

        // What is on screen is what Jump to offers to stop.
        func stop() -> DestructiveConfirmation { .init(kind: .stop, computer: api, history: s.bridge.projection?.history) }
        s.shell.askConfirmation(stop())
        isSaid("a stop confirmed in the strip") { #expect(ConfirmStrip.confirm(s.model)) }

        let jump = JumpToPanel(s.model), jumping = HostedView(jump, width: 560)
        jump.field.text = "stop"
        jump.field.onChange?("stop")
        try await s.shows("Jump to") {
            jumping.draw()
            return jump.items.contains { $0.confirm == stop() }
        }
        let row = try #require(jump.items.first { $0.confirm == stop() })
        for _ in jump.items where jump.picked != row.id { jump.move(1) }
        jump.submit()
        #expect(jump.asking != nil)
        isSaid("a stop confirmed in Jump to") { jump.submit() }
        jumping.close()

        let deck = HostedView(Deck(s.model, showWindow: {}, quit: {}), width: 340, fills: false)
        #expect(await deck.settle { deck.button("Pause web") != nil && deck.button("Open in browser") != nil })
        isSaid("a link opened in the menu bar") { #expect(deck.press("Open in browser")) }
        isSaid("a link denied in the menu bar") { #expect(deck.press("Deny")) }
        isSaid("a pause in the menu bar") { #expect(deck.press("Pause web")) }
        #expect(deck.press("Stop web"))
        #expect(await deck.settle { deck.button("Stop") != nil })
        isSaid("a stop confirmed in the menu bar") { #expect(deck.press("Stop")) }
        deck.close()
        await s.close()
    }

    @Test func whatWaitsTakesAClickOnceItStoodStill() async throws {
        let s = try await Shell(computers: ["api"])
        let id = s.id("api")
        let link = s.requestLink(id)
        _ = s.holdRequest(id, host: "registry.npmjs.org", path: "/left-pad")
        let strip = try #require(s.views(WaitingStrip.self).first)
        try await s.shows("both") {
            s.button("Deny", in: strip) != nil && s.views(Pressable.self, in: strip).contains { $0.accessibilityIdentifier() == "ask.1.deny" }
        }
        func deny() -> Pressable { s.views(Pressable.self, in: strip).first { $0.accessibilityIdentifier() == "ask.1.deny" }! }
        #expect(s.text(in: strip).contains("registry.npmjs.org"))
        #expect(s.hit(deny())?.isDescendant(of: deny()) != true, "it has only just come")
        try await s.shows("a click taken") { s.hit(deny()) === deny() }

        // The link above it goes: the row moves up, and what was aimed at the link lands on nothing.
        let before = deny().convert(NSPoint.zero, to: s.root).y
        s.removeLink(link)
        try await s.shows("the row moved") { deny().convert(NSPoint.zero, to: s.root).y < before }
        #expect(s.hit(deny())?.isDescendant(of: deny()) != true)
        // The keyboard and VoiceOver do not wait.
        deny().onPress?()
        #expect(s.recordedCalls().contains { if case .answerAsk(computer: id, _, line: 1, action: .deny, _) = $0 { true } else { false } })
        await s.close()
    }

    @Test func threeWaitUntilTheRestIsAskedFor() async throws {
        let s = try await Shell(computers: ["api"])
        for n in 0..<5 { _ = s.holdRequest(s.id("api"), host: "example.com", path: "/" + String(repeating: "x", count: n)) }
        let strip = try #require(s.views(WaitingStrip.self).first)
        try await s.shows("three and the rest") { s.button("2 more waiting", in: strip) != nil }
        #expect(s.views(StandingControls.self, in: strip).count == 3)
        s.button("2 more waiting", in: strip)?.onPress?()
        try await s.shows("all") { s.views(StandingControls.self, in: strip).count == 5 && s.button("Show fewer", in: strip) != nil }
        #expect(strip.frame.height <= (s.root.bounds.height / 3).rounded() + 28)
        await s.close()
    }

    /// Polish #4: A 120-character host name truncates cleanly and never pushes Allow/Deny answer
    /// buttons past the trailing edge of the waiting strip.
    @Test(arguments: [900.0, 680.0])
    func aLongHostNameInWaitingStripKeepsAnswerButtonsInsideTrailingEdge(width: CGFloat) async throws {
        let s = try await Shell(computers: ["api"])
        s.window.setContentSize(NSSize(width: width, height: 700))
        let longHost = String(repeating: "very-long-subdomain.", count: 6) + "example.com"
        #expect(longHost.count >= 120)
        _ = s.holdRequest(s.id("api"), host: longHost, method: "POST", path: "/v1/artifacts/upload")
        let strip = try #require(s.views(WaitingStrip.self).first)
        let ids = ["ask.1.deny", "ask.1.always_deny", "ask.1.allow_and_add", "ask.1.allow_once"]
        try await s.shows("held ask buttons") {
            ids.allSatisfy { id in s.views(OpticalButton.self, in: strip).contains { $0.accessibilityIdentifier() == id } }
        }
        var lastMaxX: CGFloat = 0
        for id in ids {
            let button = try #require(s.views(OpticalButton.self, in: strip).first { $0.accessibilityIdentifier() == id })
            let frame = button.convert(button.bounds, to: strip)
            #expect(frame.width >= button.intrinsicContentSize.width - 0.5, "\(id) squished at width \(width): \(frame.width) < \(button.intrinsicContentSize.width)")
            #expect(frame.minX >= lastMaxX - 0.5, "\(id) overlaps previous button")
            #expect(frame.maxX <= strip.bounds.maxX + 0.5, "\(id) clipped past trailing edge: \(frame.maxX) > \(strip.bounds.maxX)")
            lastMaxX = frame.maxX
        }
        await s.close()
    }

    // MARK: Notices, the switcher, the servers

    @Test func onlyTheNoticesTakeAClick() async throws {
        let s = try await Shell()
        let toasts = try #require(s.views(Toasts.self).first)
        #expect(toasts.accessibilityIdentifier() == "ravine.toast.overlay")
        s.windowState.recipeFailed(computer: "web", recipe: "dev", "No disk.")
        try await s.shows("the notice") { s.text(in: toasts).contains("No disk.") && toasts.frame.height > 40 }
        let message = try #require(s.views(NSTextField.self, in: toasts).first { $0.stringValue.contains("No disk.") })
        #expect(message.isSelectable)
        #expect(s.hit(toasts, at: NSPoint(x: 3, y: 3))?.isDescendant(of: toasts) == false, "beside it is the stage")
        let close = try #require(s.button("Close", in: toasts))
        #expect(s.hit(close) === close)
        close.onPress?()
        try await s.shows("no notice") { s.views(ToastCard.self, in: toasts).isEmpty }
        await s.close()
    }

    /// Polish #7a: Toasts float above the dimming overlay backdrop and stay clickable while empty
    /// clicks around them still reach the overlay backdrop.
    @Test func toastsFloatAboveDimmingOverlayBackdrop() async throws {
        let s = try await Shell()
        let toasts = try #require(s.views(Toasts.self).first)
        let overlayIndex = try #require(s.root.subviews.firstIndex(of: s.root.overlay))
        let toastsIndex = try #require(s.root.subviews.firstIndex(of: toasts))
        #expect(toastsIndex > overlayIndex, "toasts must be stacked above the dimming overlay")

        s.shell.open(.newComputer)
        s.windowState.recipeFailed(computer: "web", recipe: "dev", "No disk.")
        try await s.shows("panel and toast") {
            s.root.overlay.plate != nil && s.button("Close", in: toasts) != nil
        }
        let close = try #require(s.button("Close", in: toasts))
        #expect(s.hit(close) === close, "toast close button sits above the dimming backdrop")
        #expect(s.hit(s.root, at: NSPoint(x: 40, y: 400)) === s.root.overlay, "backdrop still receives clicks outside the toast")
        await s.close()
    }

    /// Polish #7b: Switcher overlay aligns with the switcher button in overlay coordinates (including
    /// the traffic-light inset on `TopBar.left`), not the switcher's local frame inside `left`.
    @Test func theSwitcherListsWhoNeedsYouFirstAndFollowsTheArrows() async throws {
        let s = try await Shell(computers: ["api", "web", "db"])
        s.openComputer(s.id("api"))
        _ = s.holdRequest(s.id("db"), host: "example.com")
        s.shell.toggleSwitcher()
        try await s.shows("the list") { (s.root.overlay.plate?.frame.height ?? 0) > 100 }
        let list = try #require(s.views(Switcher.self).first)
        #expect(s.root.overlay.plate?.accessibilityIdentifier() == "ravine.switcher.list")
        #expect(s.window.firstResponder === list)
        try await s.shows("the held request") { s.views(Pressable.self, in: list).first?.accessibilityLabel()?.hasPrefix("db") == true }
        #expect(s.views(Pressable.self, in: list).map { $0.accessibilityLabel()!.prefix(3) } == ["db,", "api", "web", "New"])
        #expect(s.views(Pressable.self, in: list)[0].accessibilityLabel()?.contains("1 held request") == true)
        let expectedX = s.topBar.switcher.convert(s.topBar.switcher.bounds, to: s.root.overlay).minX
        #expect(s.root.overlay.plate!.frame.minX == expectedX)
        #expect(expectedX > s.topBar.switcher.frame.minX + 50, "includes TopBar leading traffic-light inset")

        #expect(list.cursor == .computer(s.id("api")))
        s.window.sendEvent(s.key(125, "\u{F701}"))
        #expect(list.cursor == .computer(s.id("web")))
        s.window.sendEvent(s.key(36, "\r"))
        #expect(s.windowState.activeView == .computer(s.id("web")) && s.shell.overlay == .none)
        await s.close()
    }

    @Test func theServersShowOnceThereIsOne() async throws {
        let alone = try await Shell()
        #expect(alone.views(HostSidebar.self).first?.isHidden == true)
        await alone.close()

        let s = try await Shell(computers: ["api"], remotes: ["devbox": .linux])
        try await s.shows("the servers") { s.views(HostSidebar.self).first?.frame.width == 208 && s.button("This Mac, Live") != nil }
        let sidebar = try #require(s.views(HostSidebar.self).first)
        #expect(!sidebar.isHidden && sidebar.accessibilityIdentifier() == "ravine.hosts.sidebar")
        #expect(s.root.stage?.superview?.frame.minX == 208)
        let manage = try #require(s.views(Pressable.self, in: sidebar).first { $0.accessibilityIdentifier() == "ravine.hosts.sidebar.manage" })
        manage.onPress?()
        #expect(s.shell.panel == .hosts)
        s.views(Pressable.self, in: sidebar).first { $0.accessibilityLabel()?.hasPrefix("devbox") == true }?.onPress?()
        #expect(s.model.host == .remote("devbox"))
        await s.close()
    }

    // MARK: The menus

    @Test func theMenusHoldEveryCommandAndItsKey() async throws {
        let s = try await Shell(computers: ["api", "web", "db", "ci"])
        var quits: [QuitBehavior?] = [], shown = 0
        let menu = MainMenu(s.model, app: MainMenu.App(
            showWindow: { shown += 1 }, quit: { quits.append($0) }, showSettings: {}, windowWidth: { 1260 }, isWindowShown: { true }))
        #expect(menu.menu.items.map(\.title) == ["Ravine", "File", "Edit", "View", "Go", "Window"])
        func items(_ title: String) -> [NSMenuItem] {
            menu.menu.items.first { $0.title == title }!.submenu!.items.filter { !$0.isSeparatorItem }
        }
        func keys(_ title: String) -> [String: String] {
            Dictionary(uniqueKeysWithValues: items(title).filter { !$0.keyEquivalent.isEmpty }.map { item in
                let extra = item.keyEquivalentModifierMask.subtracting(.command)
                return (item.title, (extra.contains(.option) ? "⌥" : "") + (extra.contains(.shift) ? "⇧" : "") + item.keyEquivalent)
            })
        }
        #expect(keys("Ravine")["Quit Ravine"] == "q" && items("Ravine").last?.keyEquivalentModifierMask == [.command, .option])
        #expect(keys("File") == ["New Computer…": "n", "Close": "w"])
        #expect(items("File").contains { $0.title == "Servers…" })
        #expect(keys("Edit") == ["Undo": "z", "Redo": "⇧z", "Cut": "x", "Copy": "c", "Paste": "v", "Select All": "a"])
        #expect(items("Edit").allSatisfy { $0.target == nil }, "the field that has the keyboard answers them")
        #expect(keys("View")["Toggle Inspector"] == "i")
        #expect(items("View").first { $0.title == "Appearance" }?.submenu?.items.map(\.title) == ["System", "Dark", "Light"])
        #expect(keys("Go") == [
            "Overview": "1", "api": "2", "web": "3", "db": "4", "ci": "6", "Secrets": "5", "Jump To…": "k", "Reconnect Now": "r",
        ])

        // A computer made since the menu was opened last is found by its key.
        let newId = s.addComputer("new", state: .stopped)
        try await waitUntil("menu refreshed with new") { items("Go").contains { $0.title == "new" } }
        #expect(menu.menu.performKeyEquivalent(with: s.key(26, "7", .command)))
        #expect(s.windowState.activeView == .computer(newId))
        #expect(shown == 1)
        #expect(menu.menu.performKeyEquivalent(with: s.key(12, "q", [.command, .option])))
        #expect(quits.count == 1 && quits[0] != nil)
        let reconnect = try #require(items("Go").last)
        #expect(!menu.validateMenuItem(reconnect), "there is nothing to reconnect")
        await s.close()
    }

    // MARK: The menu bar

    @Test func theDeckHoldsNothingOnceItIsClosed() async throws {
        let s = try await Shell(computers: ["api"])
        weak var last: Deck?
        var opened = 0
        let panel = DeckPanel { close in
            opened += 1
            let deck = Deck(s.model, showWindow: { close() }, quit: {})
            last = deck
            return deck
        }
        #expect(panel.contentView == nil && opened == 0)
        let item = NSRect(x: -20_000, y: -20_000, width: 30, height: 24)
        autoreleasepool { panel.toggle(under: item) }
        try await waitUntil("the deck lists the computer") {
            panel.layoutIfNeeded()
            return last.map { s.text(in: $0).contains("Connected") && s.button("Pause api", in: $0) != nil } ?? false
        }
        #expect(last?.accessibilityIdentifier() == "ravine.menuBar.deck")
        #expect(panel.styleMask.contains(.nonactivatingPanel) && panel.frame.width == 340 && panel.frame.maxY == item.minY - 4)

        // It grows down with what it shows.
        let height = panel.frame.height
        _ = s.requestLink(s.id("api"))
        try await waitUntil("the link, by the panel's own frames") {
            panel.layoutIfNeeded()
            return last.map { s.button("Open in browser", in: $0) != nil } == true && panel.frame.height > height + 60
        }
        #expect(panel.frame.maxY == item.minY - 4)

        autoreleasepool { panel.toggle(under: item) }
        #expect(!panel.isVisible && panel.contentView == nil)
        try await waitUntil("nothing of it is left") { last == nil }
        autoreleasepool { panel.toggle(under: item) }
        #expect(opened == 2)
        panel.close()
        await s.close()
    }

    @Test func deckComputerActionButtonsUseRaisedHighContrastStyle() async throws {
        let s = try await Shell(computers: ["api"])
        let deck = HostedView(Deck(s.model, showWindow: {}, quit: {}), width: 340, fills: false)
        defer { deck.close() }
        #expect(await deck.settle { deck.button("Pause api") != nil && deck.button("Stop api") != nil && deck.button("Open in window") != nil })
        for label in ["Pause api", "Stop api", "Open in window"] {
            let button = try #require(deck.button(label) as? OpticalButton, "\(label)")
            #expect(button.style == .raised, "\(label) should use .raised plate for crisp contrast on e2")
        }
        await s.close()
    }

    // MARK: The tracer

    private func traced(_ body: @MainActor (Shell, AppKitTracer, AppTracer, _ lines: @MainActor () -> String) async throws -> Void) async throws {
        var lines: [String] = []
        let trace = AppTracer(
            config: TracerConfig(enabled: true, categories: .all, enableValidation: true, enableStepCapture: true, ringBufferCapacity: 512),
            sink: { lines.append($0) })
        let tracer = AppKitTracer()
        tracer.install(tracer: trace, answersSignal: false)
        // The window of a test is not on screen, nor its process the active one.
        (tracer.windowIsShown, tracer.appIsActive, tracer.secureInputIsOn) = ({ _ in true }, { false }, { false })
        defer { tracer.uninstall() }
        let s = try await Shell(computers: ["api", "web"], tracer: tracer)
        try await body(s, tracer, trace, { lines.joined() })
        await s.close()
    }

    private func settled(_ s: Shell) async throws {
        try await s.shows("the change rests") {
            let wantedDock = s.model.window.dockHost(in: s.model.bridge.projection).flatMap { s.shell.dock(for: $0) }
            return s.root.overlay.shown == s.shell.overlay && s.root.dock?.content == wantedDock
        }
        try await Task.sleep(for: AppKitTracer.settleDelay + .milliseconds(80))
    }

    @Test func aWholeVisitOfTheWindowBreaksNoRule() async throws {
        try await traced { s, tracer, trace, _ in
            @MainActor func clickEveryControl() {
                for control in s.topBar.controls where !control.isHidden {
                    tracer.check(trigger: "mouseDown", click: control.convert(NSPoint(x: control.bounds.midX, y: 13), to: nil))
                }
            }
            clickEveryControl()
            for panel in [ShellPanel.newComputer, .jumpTo, .hosts] {
                s.shell.open(panel)
                try await settled(s)
                s.window.sendEvent(s.key(53, "\u{1b}"))
                try await settled(s)
                clickEveryControl()
            }
            s.openComputer(s.id("api"))
            s.shell.toggleSwitcher()
            try await settled(s)
            s.shell.closeSwitcher()
            s.shell.openBoundary(for: s.id("api"))
            try await settled(s)
            s.shell.toggleSecrets(for: .computer(s.id("api")))
            try await settled(s)
            s.showOverview()
            try await settled(s)
            clickEveryControl()
            #expect(trace.eventCount > 20)
            #expect(trace.failures.isEmpty, "\(trace.failures)")
        }
    }

    /// A view that says it is hidden while it has the keyboard, as a broken window would have it.
    private final class Lost: NSView {
        override var acceptsFirstResponder: Bool { true }
        override var isHiddenOrHasHiddenAncestor: Bool { true }
    }

    @Test func eachBrokenRuleIsCaughtAndNamed() async throws {
        try await traced { s, tracer, trace, _ in
            @MainActor func caught(_ act: @MainActor () -> Void) -> [TraceFailureKind] {
                trace.reset()
                act()
                defer { trace.reset() }
                return trace.failures.map(\.kind)
            }
            let part = Shell.Part("left")
            s.root.overlay.show(.panel(.jumpTo), OverlayPanel(view: part, title: "left", id: "left", width: 400))
            #expect(caught { tracer.check(trigger: "settle") } == [.panelLifecycleMismatch])
            #expect(caught { tracer.check(trigger: "mouseDown", click: NSPoint(x: 60, y: 300)) } == [.staleOverlayHit])
            #expect(caught { tracer.noteBackdropClick() } == [.staleOverlayHit])
            s.root.overlay.hide()
            #expect(caught { tracer.check(trigger: "settle") } == [])

            let cover = NSView(frame: s.topBar.bounds)
            s.topBar.addSubview(cover)
            let secrets = s.topBar.secrets
            let point = secrets.convert(NSPoint(x: secrets.bounds.midX, y: secrets.bounds.midY), to: nil)
            #expect(caught { tracer.check(trigger: "mouseDown", click: point) } == [.topBarClickIntercepted])
            cover.removeFromSuperview()
            #expect(caught { tracer.check(trigger: "mouseDown", click: point) } == [])

            let lost = Lost()
            s.root.addSubview(lost)
            #expect(caught { s.window.makeFirstResponder(lost); tracer.check(trigger: "settle") } == [.orphanedFirstResponder])
            lost.leaveShell()

            tracer.appIsActive = { true }
            (s.window as? KeyWindow)?.isKey = false
            #expect(caught {
                tracer.noteEscape(before: .switcher, after: .none)
                tracer.check(trigger: "settle")
            } == [.keyWindowLost])
            tracer.appIsActive = { false }

            let secret = NSSecureTextField(string: "")
            secret.frame = NSRect(x: 0, y: 200, width: 100, height: 22)
            s.root.addSubview(secret)
            s.window.makeFirstResponder(secret)
            #expect(caught { tracer.check(trigger: "settle") } == [])
            #expect(caught { trace.setSecretFieldActive(false); tracer.check(trigger: "settle") } == [.secretRedactionViolation])
            secret.leaveShell()

            s.shell.toggleSecrets(for: .overview)
            try await s.shows("the dock") { s.root.dock != nil }
            s.shell.closeDock(for: .overview)
            #expect(caught { tracer.check(trigger: "settle") } == [.assertion])
        }
    }

    @Test func aSecretNeverReachesTheTrace() async throws {
        try await traced { s, tracer, trace, lines in
            let secret = NSSecureTextField(string: "")
            secret.frame = NSRect(x: 0, y: 200, width: 300, height: 22)
            s.root.addSubview(secret)
            s.window.makeFirstResponder(secret)
            #expect(trace.isSecretFieldActive)
            secret.currentEditor()?.insertText("hunter2-hunter2")
            for typed in ["h", "u", "n"] { tracer.observe(s.key(4, typed)) }
            tracer.observe(s.key(49, " ", .shift))
            tracer.observe(s.key(48, "\t", .shift))
            tracer.dumpOnSignal()
            let all = lines()
            #expect(!all.contains("hunter2"))
            #expect(all.components(separatedBy: "input.secretInput").count - 1 <= 2, "once as an event, once in the dump's ring")
            #expect(!all.contains("\"printable\"") && !all.contains("\"space\""))
            #expect(all.contains("\"keyName\":\"tab\"") && !all.contains("shift"))
            // The editor is as wide as what is typed: neither it nor its frame is told.
            let tree = AppKitTracer.tree(s.root, most: 10_000)
            let at = try #require(tree.firstIndex { $0.contains("NSSecureTextField ") })
            #expect(tree.count == at + 1 || !tree[at + 1].hasPrefix("\(Int(tree[at].prefix { $0 != " " })! + 1) "))
            #expect(AppKitTracer.describe(s.window.firstResponder).contains("frame=<redacted>"))

            secret.leaveShell()
            #expect(!trace.isSecretFieldActive)
            tracer.observe(s.key(4, "h"))
            #expect(lines().contains("\"keyName\":\"printable\""))
        }
    }

    @Test func aDumpHoldsTheWindowTheShellAndTheTopBar() async throws {
        try await traced { s, tracer, trace, lines in
            s.shell.open(.jumpTo)
            try await settled(s)
            let before = lines().count
            tracer.dumpOnSignal()
            let dump = String(lines().dropFirst(before))
            for part in ["sigusr1", "viewTree.00", "\"panel\":\"jumpTo\"", "\"mountedPanels\":\"jumpTo\"", "firstResponder"] {
                #expect(dump.contains(part), "\(part)")
            }
            for control in s.topBar.controls where !control.isHidden { #expect(dump.contains("\(control.accessibilityIdentifier()) ")) }
            let once = lines().count
            tracer.dumpOnSignal()
            #expect(lines().count == once, "at most one a second")
        }
    }

    @Test func offTheTracerAddsNothingAndOnItGivesTheSignalBack() {
        func handler() -> Int {
            var now = sigaction()
            sigaction(SIGUSR1, nil, &now)
            return unsafeBitCast(now.__sigaction_u.__sa_handler, to: Int.self)
        }
        let before = handler(), tracer = AppKitTracer()
        tracer.install(tracer: AppTracer(config: .disabled))
        #expect(!tracer.isInstalled && handler() == before)
        tracer.install(tracer: AppTracer(config: .debug))
        #expect(tracer.isInstalled && handler() == unsafeBitCast(SIG_IGN, to: Int.self))
        tracer.uninstall()
        #expect(!tracer.isInstalled && handler() == before)
    }
}
