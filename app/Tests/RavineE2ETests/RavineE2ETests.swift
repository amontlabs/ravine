import Foundation
import RavineClient
import RavineTestSupport
import Testing

@testable import RavineAppCore

/// The presenter bridge, window state and `libravine_client` against real engine programs over real
/// Unix sockets. Each test runs its own engine on a data directory of its own in a short temporary
/// folder, and names its computers `e2e-…`. Nothing here reads `$RAVINE_DATA` or the owner's data.
///
/// `libravine_client`'s legacy table is started and stopped once per process for raw fixture checks:
/// these tests run one at a time, and never beside another suite that does the same (`libraryGate`).
@Suite(.serialized, .libraryGate, .timeLimit(.minutes(2)))
struct RavineE2ETests {}

/// Every state the presenter bridge showed, in order, as it showed them.
@MainActor
final class ShownStates {
    private(set) var projections: [RavineProjection] = []
    private weak var bridge: PresenterBridge?

    init(_ bridge: PresenterBridge) {
        self.bridge = bridge
        let prior = bridge.readObserver
        bridge.readObserver = { [weak self, weak bridge] topic in
            prior?(topic)
            guard topic == .projection, let p = bridge?.projection else { return }
            if self?.projections.last != p { self?.projections.append(p) }
        }
        if let p = bridge.projection { projections.append(p) }
    }
}

// ---------------------------------------------------------------------------------------------
// The real engine: `ravine-engine` and its `LocalDriver`
// ---------------------------------------------------------------------------------------------

extension RavineE2ETests {
    @Suite struct RealEngine {
        /// A presenter bridge follows `ravine-engine` live; a secret's value reaches the engine and
        /// never its disk; a computer the driver cannot set up is shown only as it really was.
        @MainActor @Test func liveConnectionSecretsAndHonestFailure() async throws {
            try await E2EEnvironment.run(.local) { env in
                let bridge = env.bridge
                #expect(bridge.connectionState == .live)
                #expect(try env.projection.computers.isEmpty)
                let host = try #require(bridge.host(.local))
                #expect(host.engineVersion == 10)
                #expect(host.history == (try env.projection.history))
                #expect(host.computers?.count == 0)

                // A secret: its value is wiped once handed over, and the engine keeps it only in
                // memory.
                let secretValue = "ravine-e2e-top-secret-9911"
                let secretName = "e2e-local-secret"
                let bytes = SecretBytes(copying: Array(secretValue.utf8))
                try await env.act(
                    .addSecret(name: secretName, allowedHosts: ["api.example.com"], value: bytes), "add a secret"
                ) {
                    bridge.projection?.secrets.contains { $0.name == secretName } == true
                }
                #expect(bytes.isWiped)
                let secret = try #require(try env.projection.secrets.first { $0.name == secretName })
                #expect(secret.hosts == ["api.example.com"])
                try env.expectSecretNowhere(value: secretValue, name: secretName, "once added")

                try await env.act(.deleteSecret(secret: secret.id), "delete the secret") {
                    bridge.projection?.secrets.isEmpty == true
                }

                // This Mac has no helper: the driver fails the setup. The app says so, and shows
                // the computer only in the state the engine had it in, setting up, until it is
                // gone.
                let shown = ShownStates(bridge)
                try await env.actFails(.setUpComputer(name: "e2e-local", networkMode: .limited), with: .driverFailed, "set up e2e-local")
                try await env.waitUntil("e2e-local to be gone") { env.computer(named: "e2e-local") == nil }
                #expect(bridge.actions.isEmpty)
                let states = shown.projections.compactMap { p in p.computers.first { $0.name == "e2e-local" }?.state }
                #expect(states.allSatisfy { $0 == .settingUp }, "e2e-local was shown as \(states)")
                #expect(shown.projections.last?.computers.contains { $0.name == "e2e-local" } == false)
                for (earlier, later) in zip(shown.projections, shown.projections.dropFirst()) {
                    #expect(later.history == earlier.history && later.seq >= earlier.seq, "a state went back")
                }
                #expect(try env.withOwnClient { try $0.computersList() }.isEmpty)

                try env.expectSecretNowhere(value: secretValue, name: secretName, "at the end")
            }
        }

        /// `ravine-engine` stopped with SIGTERM: the presenter bridge shows it is gone, and once the
        /// engine runs again on the same data it is live on the same history.
        @MainActor @Test func cleanStopAndRestartKeepTheHistory() async throws {
            try await E2EEnvironment.run(.local) { env in
                let bridge = env.bridge
                let history = try env.projection.history
                try await env.act(
                    .addSecret(name: "e2e-kept", allowedHosts: ["api.example.com"], value: SecretBytes(copying: Array("e2e-kept-value".utf8))),
                    "add a secret"
                ) { bridge.projection?.secrets.contains { $0.name == "e2e-kept" } == true }

                env.stopEngine()
                try await env.waitUntil("the bridge to lose the engine") {
                    if case .disconnected = bridge.connectionState { return true }
                    return false
                }
                #expect(try bridge.act(.deleteSecret(secret: 1)) == .notStarted(.notConnected))

                try env.startEngine()
                try await env.waitLive()
                #expect(try env.projection.history == history)
                #expect(try env.projection.secrets.map(\.name) == ["e2e-kept"])
                #expect(bridge.actions.isEmpty)
                try env.expectSecretNowhere(value: "e2e-kept-value", name: "e2e-kept", "after the restart")
            }
        }
    }
}
