import AppKit
import Carbon.HIToolbox
import Observation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

@Suite @MainActor struct Wave2ShellV3Tests {
    @Test(arguments: [DockContent.boundary, .secrets(returnToBoundary: true)])
    func overlaysOpenAndCloseWithoutChangingTheDock(content: DockContent) {
        let shell = ShellState()
        let host = DockHost.computer(17)
        shell.openDock(content, for: host)

        shell.toggle(.jumpTo)
        #expect(shell.panel == .jumpTo)
        #expect(shell.dock(for: host) == content)
        shell.toggle(.jumpTo)
        #expect(shell.overlay == .none)
        #expect(shell.dock(for: host) == content)
        shell.open(.newComputer)
        shell.close(.newComputer)
        #expect(shell.dock(for: host) == content)
    }

    @Test func secretsReturnsToBoundaryOnlyWhenOpenedFromThere() {
        let shell = ShellState()
        let host = DockHost.computer(17)
        shell.openBoundary(for: 17)
        shell.toggleSecrets(for: host)
        #expect(shell.dock(for: host) == .secrets(returnToBoundary: true))
        shell.toggleSecrets(for: host)
        #expect(shell.dock(for: host) == .boundary)
        shell.toggleBoundary(for: 17)
        #expect(shell.dock(for: host) == nil)

        shell.toggleSecrets(for: host)
        #expect(shell.dock(for: host) == .secrets(returnToBoundary: false))
        shell.toggleSecrets(for: host)
        #expect(shell.dock(for: host) == nil)

        shell.openBoundary(for: 17)
        shell.showSecrets(for: host)
        shell.showSecrets(for: host)
        #expect(shell.dock(for: host) == .secrets(returnToBoundary: true))
        shell.returnFromSecrets(for: host)
        #expect(shell.dock(for: host) == .boundary)
    }

    @Test func escapeUnwindsOnlyTheCurrentHostsDockBetweenOverlayAndReceipt() async throws {
        let harness = Harness()
        try await harness.start()
        let id = try await harness.setUpComputer()
        let store = harness.store
        let shell = ShellState()
        shell.toggleSecrets(for: shell.currentDockHost(for: store))
        #expect(store.openReceipt(computer: id, span: ReceiptSpan(endingAt: 4)))
        let host = shell.currentDockHost(for: store)
        #expect(host == .computer(id))
        shell.openDock(.secrets(returnToBoundary: true), for: host)
        store.showOverview()
        #expect(shell.dock(for: shell.currentDockHost(for: store)) == .secrets(returnToBoundary: false))
        #expect(store.openReceipt(computer: id, span: ReceiptSpan(endingAt: 4)))

        shell.open(.jumpTo)
        shell.unwindEscape(in: store)
        #expect(shell.overlay == .none)
        #expect(shell.dock(for: host) == .secrets(returnToBoundary: true))
        #expect(!store.scope(of: id).isLive)
        shell.unwindEscape(in: store)
        #expect(shell.dock(for: host) == .boundary)
        #expect(!store.scope(of: id).isLive)
        shell.unwindEscape(in: store)
        #expect(shell.dock(for: host) == nil)
        #expect(!store.scope(of: id).isLive)
        shell.unwindEscape(in: store)
        #expect(store.scope(of: id).isLive)
        #expect(shell.dock(for: .overview) == .secrets(returnToBoundary: false))
        await harness.stop()
    }

    @Test func escapeUnwindsInlineDockModeBeforeReturningToBoundaryClosingAndLive() async throws {
        let harness = Harness()
        try await harness.start()
        let id = try await harness.setUpComputer()
        let store = harness.store
        let shell = ShellState()
        #expect(store.openReceipt(computer: id, span: ReceiptSpan(endingAt: 4)))
        let host = DockHost.computer(id)
        shell.openBoundary(for: id)
        shell.openDock(.secrets(returnToBoundary: true), for: host)

        @MainActor final class InlineBox {
            var mode: SecretsInlineMode = .confirmingDelete(9)
        }
        let inlineBox = InlineBox()
        shell.registerInlineDockEscape(for: host) {
            inlineBox.mode.escape() != .close
        }

        // 1. Inline delete confirm cancelled first; dock stays on Secrets.
        shell.unwindEscape(in: store)
        #expect(inlineBox.mode == .none)
        #expect(shell.dock(for: host) == .secrets(returnToBoundary: true))

        // 2. Inline add form cancelled before Secrets closes.
        inlineBox.mode = .adding
        shell.unwindEscape(in: store)
        #expect(inlineBox.mode == .none)
        #expect(shell.dock(for: host) == .secrets(returnToBoundary: true))

        // 3. No inline mode -> returns from Secrets to Boundary.
        shell.unwindEscape(in: store)
        #expect(shell.dock(for: host) == .boundary)

        // 4. Boundary closes.
        shell.unwindEscape(in: store)
        #expect(shell.dock(for: host) == nil)
        #expect(!store.scope(of: id).isLive)

        // 5. Receipt returns to Live.
        shell.unwindEscape(in: store)
        #expect(store.scope(of: id).isLive)

        // 6. Open Record Inspector unwinds before Boundary dock on wide windows, and after on narrow windows.
        shell.setInspectorOpen(true, computer: id, lens: .record)
        shell.openBoundary(for: id)
        shell.isNarrowDock = false
        shell.unwindEscape(in: store)
        #expect(!shell.isInspectorOpen(computer: id, lens: .record))
        #expect(shell.dock(for: host) == .boundary)
        shell.unwindEscape(in: store)
        #expect(shell.dock(for: host) == nil)

        shell.setInspectorOpen(true, computer: id, lens: .record)
        shell.openBoundary(for: id)
        shell.isNarrowDock = true
        shell.unwindEscape(in: store)
        #expect(shell.dock(for: host) == nil)
        #expect(shell.isInspectorOpen(computer: id, lens: .record))
        shell.unwindEscape(in: store)
        #expect(!shell.isInspectorOpen(computer: id, lens: .record))
        await harness.stop()
    }

    @Test func recordNavigationHandoffTargetsOneComputerAndConsumesOnce() {
        let shell = ShellState()
        #expect(shell.pendingRecordNavigation == nil)

        shell.requestRecordNavigation(computer: 42, action: .jump(108))
        #expect(shell.consumeRecordNavigation(for: 99) == nil)
        let jump = shell.consumeRecordNavigation(for: 42)
        #expect(jump?.computer == 42 && jump?.action == .jump(108))
        #expect(shell.consumeRecordNavigation(for: 42) == nil)

        shell.requestRecordNavigation(computer: 42, action: .filter(.host))
        let filter = shell.consumeRecordNavigation(for: 42)
        #expect(filter?.action == .filter(.host))
        #expect(shell.pendingRecordNavigation == nil)

        shell.requestRecordNavigation(computer: 42, action: .jump(5))
        shell.retainComputerDocks(in: [1, 2])
        #expect(shell.pendingRecordNavigation == nil)
    }

    @Test func jumpToParsesTwoCheckpointNumbersIntoAReceiptSpan() {
        #expect(JumpToPalette.parseReceiptSpan("#2 #5") == ReceiptSpan(from: 2, to: 5))
        #expect(JumpToPalette.parseReceiptSpan("#7 -> #3") == ReceiptSpan(from: 7, to: 3))
        #expect(JumpToPalette.parseReceiptSpan("#1 → #9") == ReceiptSpan(from: 1, to: 9))
        #expect(JumpToPalette.parseReceiptSpan("#12-#15") == ReceiptSpan(from: 12, to: 15))
        #expect(JumpToPalette.parseReceiptSpan("#12..#15") == ReceiptSpan(from: 12, to: 15))
        #expect(JumpToPalette.parseReceiptSpan("#2 #2") == nil)
        #expect(JumpToPalette.parseReceiptSpan("#0 #2") == nil)
        #expect(JumpToPalette.parseReceiptSpan("2 5") == nil)
        #expect(JumpToPalette.parseReceiptSpan("#2") == nil)
    }

    /// The dock that shows is that of the stage, whatever docks other computers have open.
    @Test func theWindowShowsTheDockOfItsStageAlone() async throws {
        let h = Harness(), shell = ShellState()
        try await h.start()
        final class Dock: NSView {}
        let model = h.model(shell)
        let root = RootView(model, slots: ShellSlots(
            overview: { NSView() }, workspace: { _ in NSView() }, dock: { _, _ in Dock() }, panel: { _ in nil }, receipt: { _, _ in false }))
        let hosted = HostedView(root, width: 1_260, height: 760)
        defer { hosted.close() }
        root.showStage()
        shell.openBoundary(for: 17)
        await hosted.settle(for: 4)
        #expect(root.dock == nil && hosted.views(Dock.self).isEmpty)
        let content = DockContent.secrets(returnToBoundary: false)
        for _ in 0..<2 {
            shell.openDock(content, for: .overview)
            #expect(await hosted.settle { root.dock?.host == .overview && root.dock?.content == content })
            #expect(hosted.views(Dock.self).count == 1)
            shell.closeDock(for: .overview)
            #expect(await hosted.settle { root.dock == nil && hosted.views(Dock.self).isEmpty })
        }
        await h.stop()
    }

    @Test func aPeersRecordChangesNeitherTheFleetNorTheActiveApertureUntilAnAlertChanges() async throws {
        let harness = Harness()
        try await harness.start()
        let active = try await harness.setUpComputer("active")
        let peer = try await harness.setUpComputer("peer")
        let store = harness.store
        store.openComputer(active)
        let changes = Mutex(0)
        withObservationTracking {
            let fleet = store.fleetSummary
            if let computer = fleet.computers.first(where: { $0.id == store.activeComputerId }) {
                _ = ShellAperture.model(computer, waiting: nil, in: store)
            }
        } onChange: {
            changes.withLock { $0 += 1 }
        }

        let time = Int64(Date().timeIntervalSince1970) * 1_000_000_000
        let model = Wire.recordLine(seq: 10_000, history: Wire.historyHex(1), eventSeq: 10_000,
                                    computer: peer, timeNs: time, kind: "model_call", is: "fact", fields: [:], outside: "test")
        harness.engine.locked { harness.engine.extraRecordLines[peer] = [model] }
        #expect(await store.loadRecords(computer: peer))
        #expect(store.feed(peer).aperture.modelCount == 1)
        #expect(changes.withLock { $0 } == 0)

        let refusal = Wire.recordLine(seq: 10_001, history: Wire.historyHex(1), eventSeq: 10_001,
                                      computer: peer, timeNs: time, kind: "host_reached", is: "fact",
                                      fields: ["denied": true], outside: "test")
        harness.engine.locked { harness.engine.extraRecordLines[peer]?.append(refusal) }
        #expect(await store.loadRecords(computer: peer))
        #expect(store.fleetSummary.computers.first { $0.id == peer }?.recentRefusedCount == 1)
        #expect(changes.withLock { $0 } == 1)
        await harness.stop()
    }

    @Test func theSecretsDockProjectsDisplayIntentsWithoutTheValue() throws {
        let secret = "sentinel-value-never-in-the-dock"
        let add = UserAction.addSecret(name: "github", allowedHosts: ["api.github.com"],
                                       value: SecretBytes(copying: Array(secret.utf8)))
        let actions: [UserAction] = [
            add, .attachSecret(secret: 9, computer: 7, envVar: "GITHUB_TOKEN"),
            .detachSecret(secret: 9, computer: 7), .deleteSecret(secret: 9),
        ]
        let rows = try actions.enumerated().map { index, action in
            let pending = ActionUnderWay(id: ActionID(value: UInt64(index + 1)), key: action.key, kind: action.kind,
                                         connectionId: 1, phase: .sending, intent: action.ghostIntent)
            return try #require(SecretDockPendingRow(action: pending, secretName: { _ in "github" },
                                                      computerName: { _ in "worker" }))
        }
        #expect(rows.map(\.progress) == [
            DesignCopy.Progress.addSecret, DesignCopy.Progress.attach, DesignCopy.Progress.detach, DesignCopy.Progress.deleteSecret,
        ])
        #expect(rows.map(\.subject) == ["github", "github · worker · GITHUB_TOKEN", "github · worker", "github"])
        #expect(!String(reflecting: rows).contains(secret))
    }

    @Test func openingPanelReleasesBackgroundTextFieldFocus() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 22))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        #expect(window.firstResponder !== window.contentView && window.firstResponder !== window)

        let shell = ShellState()
        shell.window = window
        shell.open(.jumpTo)
        #expect(shell.panel == .jumpTo)
        #expect(window.firstResponder === window.contentView || window.firstResponder === window)

        shell.close()
        #expect(window.makeFirstResponder(field))
        #expect(window.firstResponder !== window.contentView && window.firstResponder !== window)
        shell.open(.newComputer)
        #expect(shell.panel == .newComputer)
        #expect(window.firstResponder === window.contentView || window.firstResponder === window)
    }

    /// The window of the app over an engine: its stage has a field, and so has every panel.
    @MainActor private final class Window {
        private final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }
        let controller: MainWindowController
        let field = NSTextField(string: "")

        init(_ h: Harness, _ shell: ShellState) {
            let stage = Pane()
            stage.pin(field, x: 20, y: 200)
            controller = MainWindowController(h.model(shell), slots: ShellSlots(
                overview: { stage }, workspace: { _ in stage }, dock: { _, _ in NSView() },
                panel: { panel in
                    let view = Pane(), field = NSTextField(string: "")
                    view.pin(field, x: 20, y: 20)
                    return OverlayPanel(view: view, focus: field, title: panel.traceName, id: panel.traceName, width: 300)
                }, receipt: { _, _ in false }), window: KeyWindow(), autosaveName: nil)
            window.setFrame(NSRect(x: -20_000, y: -20_000, width: 1_260, height: 760), display: false)
            controller.fill(window)
            // A window that is not ordered in sends no key on. It is far from every screen: nothing shows.
            window.orderFrontRegardless()
        }

        var window: NSWindow { controller.window! }
        var root: RootView { controller.root! }

        func shows(_ what: String, _ done: @escaping () -> Bool) async throws {
            try await waitUntil(what, timeout: .seconds(3)) {
                self.window.layoutIfNeeded()
                return done()
            }
        }

        func press(_ code: Int, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) throws {
            window.take(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code))))
        }
    }

    @Test func escapeClosesTheOverlayFromItsFieldThenTheDockUnderIt() async throws {
        let h = Harness(), shell = ShellState()
        try await h.start()
        let w = Window(h, shell), root = w.root
        defer { w.window.close() }
        shell.openDock(.secrets(returnToBoundary: false), for: .overview)
        #expect(w.window.makeFirstResponder(w.field))
        shell.open(.jumpTo)
        try await w.shows("the panel") { root.overlay.shown == .panel(.jumpTo) }
        #expect((w.window.firstResponder as? NSView)?.isDescendant(of: root.overlay) == true, "the panel took the keyboard")

        try w.press(kVK_Escape, "\u{1b}")
        #expect(shell.overlay == .none && shell.dock(for: .overview)?.isSecrets == true, "one thing at a time")
        try await w.shows("no panel") { root.overlay.plate == nil }
        try w.press(kVK_Escape, "\u{1b}")
        #expect(shell.dock(for: .overview) == nil)
        // With nothing left to close the key goes on.
        #expect(!root.takeEscape())
        await h.stop()
    }

    @Test func switcherOrdersFlaggedComputersFirstPreservingRelativeOrder() {
        func peer(_ id: UInt64, _ name: String, links: Int = 0, gap: Bool = false, verify: Bool = false) -> FleetComputerSummary {
            FleetComputerSummary(
                id: id, name: name, state: .running, networkMode: .limited, sshAlias: nil,
                waitingLinkCount: links, recentRefusedCount: 0, hasRecentGap: gap, hasVerifyFailure: verify
            )
        }
        let input = [
            peer(1, "quiet-a"),
            peer(2, "gap-box", gap: true),
            peer(3, "quiet-b"),
            peer(4, "link-box", links: 1),
            peer(5, "verify-box", verify: true),
        ]
        let ordered = Switcher.orderedPeers(input)
        #expect(ordered.map(\.name) == ["gap-box", "link-box", "verify-box", "quiet-a", "quiet-b"])
    }

    @Test func jumpToSnapsListHeightToWholeRowsWithinMaxHeight() {
        // 3 rows under 1 header: 5 + 24 + 3*32 + 5 = 130 <= 330
        #expect(JumpToPalette.snappedListHeight(sectionHeaders: [true, false, false]) == 130)
        // 12 rows across 2 headers exceeds 330; snapped height must never cut a row or end on a header.
        let many: [Bool] = [true] + Array(repeating: false, count: 5) + [true] + Array(repeating: false, count: 5)
        let snapped = JumpToPalette.snappedListHeight(sectionHeaders: many)
        #expect(snapped <= JumpToPalette.maxListHeight)
        // Header1 (24) + 6 rows (192) + Header2 (24) + 2 rows (64) + padding (10) = 314
        #expect(snapped == 314)
    }

    @Test func escapeCancelsTheQuestionAndCommandReturnAnswersIt() async throws {
        let harness = Harness()
        try await harness.start()
        let id = try await harness.setUpComputer("worker")
        harness.engine.autoFinish = true
        await harness.store.submitAnswered(.start(computer: id))
        try await harness.eventually("running") {
            harness.store.projection?.computer(id)?.state == .running && harness.store.actions.isEmpty
        }
        harness.engine.autoFinish = false

        let store = harness.store, shell = ShellState(), w = Window(harness, shell)
        defer { w.window.close() }
        func ask() { shell.askConfirmation(DestructiveConfirmation(kind: .stop, computer: id, history: store.projection?.history)) }
        ask()
        #expect(shell.pendingConfirmation != nil)
        try w.press(kVK_Escape, "\u{1b}")
        #expect(shell.pendingConfirmation == nil && store.actions.isEmpty)

        // Under a panel the question has no keys.
        ask()
        shell.open(.jumpTo)
        try await w.shows("the panel") { w.root.overlay.plate != nil }
        try w.press(kVK_Return, "\r", .command)
        #expect(store.actions.isEmpty)
        shell.close()
        try await w.shows("no panel") { w.root.overlay.plate == nil }
        ask()

        try w.press(kVK_Return, "\r", .command)
        #expect(shell.pendingConfirmation == nil)
        #expect(store.actions[.computer(id)]?.kind == .stop)
        await harness.stop()
    }
}
