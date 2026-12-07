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
        let id = try await StoreStateMachineTests().computer(harness)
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
        let id = try await StoreStateMachineTests().computer(harness)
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

    @Test func theBridgeChecksOnlyTheCurrentDockAndCatchesAnExtraMount() {
        let tracer = AppTracer(config: TracerConfig(enabled: true, categories: .all, enableValidation: true,
                                                    retainInMemory: true))
        let bridge = AppKitTracerBridge()
        let shell = ShellState()
        let content = DockContent.secrets(returnToBoundary: false)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { bridge.uninstall(); window.close() }

        bridge.bind(shell: shell, store: nil, tracer: tracer)
        bridge.windowIsShown = { _ in true }
        shell.openBoundary(for: 17)
        shell.openDock(content, for: .overview)

        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.count == 1)
        #expect(tracer.failures.first?.message.contains("dockLifecycleMismatch") == true)
        bridge.noteDockMounted(host: .overview, content: content, mounted: true)
        #expect(bridge.mountedDocks == [AppKitTracerBridge.DockMount(host: .overview, content: content)])
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.count == 1)

        bridge.noteDockMounted(host: .overview, content: content, mounted: true)
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.count == 2)
        bridge.noteDockMounted(host: .overview, content: content, mounted: false)
        #expect(bridge.mountedDocks.count == 1)
        bridge.noteDockMounted(host: .overview, content: content, mounted: false)
        #expect(bridge.mountedDocks.isEmpty)
    }

    @Test func aPeersRecordChangesNeitherTheFleetNorTheActiveApertureUntilAnAlertChanges() async throws {
        let harness = Harness()
        try await harness.start()
        let active = try await StoreStateMachineTests().computer(harness, "active")
        let peer = try await StoreStateMachineTests().computer(harness, "peer")
        let store = harness.store
        store.openComputer(active)
        let changes = Mutex(0)
        withObservationTracking {
            let fleet = store.fleetSummary
            if let computer = fleet.computers.first(where: { $0.id == store.activeComputerId }) {
                _ = ShellAperture(store: store, computer: computer).body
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
        let previousWindow = RavineMainWindow.current
        RavineMainWindow.current = window
        defer {
            RavineMainWindow.current = previousWindow
            window.close()
        }

        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 22))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        #expect(window.firstResponder !== window.contentView && window.firstResponder !== window)

        let shell = ShellState()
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

    @Test func shellEscapeMonitorClosesOverlayOverFocusedTextFieldAndUnwindsDockFromWindowFocus() throws {
        final class VisiblePopoverPanel: NSPanel {
            override var isVisible: Bool { true }
        }

        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 22))
        window.contentView?.addSubview(field)
        let harness = Harness()
        let store = harness.store
        let shell = ShellState()
        let escapeEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: UInt16(kVK_Escape)))

        // Overlay open + background text field focused -> Escape closes overlay and is consumed.
        shell.open(.jumpTo)
        #expect(window.makeFirstResponder(field))
        #expect(ShellEscapeMonitor.handle(event: escapeEvent, in: window, store: store, shell: shell))
        #expect(shell.overlay == .none)

        // Dock open + text field focused -> monitor leaves Escape for the text field / SwiftUI.
        shell.openDock(.secrets(returnToBoundary: false), for: .overview)
        #expect(window.makeFirstResponder(field))
        #expect(!ShellEscapeMonitor.handle(event: escapeEvent, in: window, store: store, shell: shell))
        #expect(shell.dock(for: .overview)?.isSecrets == true)

        // Dock open + window/contentView holds focus -> monitor unwinds dock and consumes Escape.
        #expect(window.makeFirstResponder(window.contentView))
        #expect(ShellEscapeMonitor.handle(event: escapeEvent, in: window, store: store, shell: shell))
        #expect(shell.dock(for: .overview) == nil)

        // Visible child popover -> monitor does not swallow Escape.
        let popover = VisiblePopoverPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
            styleMask: [.borderless], backing: .buffered, defer: false)
        popover.isReleasedWhenClosed = false
        window.addChildWindow(popover, ordered: .above)
        defer {
            window.removeChildWindow(popover)
            popover.close()
        }
        shell.open(.jumpTo)
        #expect(!ShellEscapeMonitor.handle(event: escapeEvent, in: window, store: store, shell: shell))
        #expect(shell.panel == .jumpTo)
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
        let ordered = PeerSwitcherLayer.orderedPeers(input)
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

    @Test func shellEscapeMonitorCancelsAndConfirmsPendingConfirmationStrip() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let harness = Harness()
        try await harness.start()
        let id = try await StoreStateMachineTests().computer(harness, "worker")
        harness.engine.autoFinish = true
        await harness.store.submitAnswered(.start(computer: id))
        try await harness.eventually("running") {
            harness.store.projection?.computer(id)?.state == .running && harness.store.actions.isEmpty
        }
        harness.engine.autoFinish = false

        let store = harness.store
        let shell = ShellState()
        let pinnedHistory = store.projection?.history
        let escapeEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: UInt16(kVK_Escape)))
        let cmdReturnEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: UInt16(kVK_Return)))

        // Escape cancels pending confirmation strip.
        shell.askConfirmation(DestructiveConfirmation(kind: .stop, computer: id, history: pinnedHistory))
        #expect(shell.pendingConfirmation != nil)
        #expect(ShellEscapeMonitor.handle(event: escapeEvent, in: window, store: store, shell: shell))
        #expect(shell.pendingConfirmation == nil)

        // ⌘↩ confirms pending confirmation strip with pinned history.
        shell.askConfirmation(DestructiveConfirmation(kind: .stop, computer: id, history: pinnedHistory))
        #expect(ShellEscapeMonitor.handle(event: cmdReturnEvent, in: window, store: store, shell: shell))
        #expect(shell.pendingConfirmation == nil)
        #expect(store.actions[.computer(id)]?.kind == .stop)
        await harness.stop()
    }
}
