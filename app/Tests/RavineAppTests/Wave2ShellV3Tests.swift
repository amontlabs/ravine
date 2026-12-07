import AppKit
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
        #expect(shell.dock(for: host) == nil)
        #expect(!store.scope(of: id).isLive)
        shell.unwindEscape(in: store)
        #expect(store.scope(of: id).isLive)
        #expect(shell.dock(for: .overview) == .secrets(returnToBoundary: false))
        await harness.stop()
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
}
