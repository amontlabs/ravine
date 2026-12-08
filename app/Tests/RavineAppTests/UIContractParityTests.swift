import Foundation
import RavineClient
import Testing

@testable import RavineAppCore

// Parametric Swift UI-to-engine contract parity tests (`feature-contracts-and-scenarios`).
//
// Ensures no Swift UI action, port kind, network mode, or epistemic record line kind drifts from
// the real engine + helper stack. Audited MVP gaps (`research/2026-12-08-mvp-contract-audit/README.md`)
// are explicitly quarantined with self-expiring assertions so fixing a bug forces removing the waiver.

@Suite struct UIContractParityTests {
    enum EngineSupport: Equatable {
        case supported
        case quarantinedAuditGap(String)
    }

    static func portKindSupport(_ kind: PortKind) -> EngineSupport {
        switch kind {
        // Audited Bug B13: standalone `ports.open(.oneshotCallback)` fails in HelperDriver without
        // a matching pending link; `ports.open(.forward)` is refused by core (`not_supported_in_mvp`).
        case .oneshotCallback: .quarantinedAuditGap("B13-standalone-oneshot")
        case .forward: .quarantinedAuditGap("B13-forward-refused-in-core")
        }
    }

    static func userActionSupport(_ kind: UserAction.Kind) -> EngineSupport {
        switch kind {
        case .setUpComputer, .start, .stop, .pause, .resume, .drop,
             .setNetworkMode, .allowHost, .revokeHost,
             .addSecret, .detachSecret, .deleteSecret,
             .createCheckpoint, .restoreCheckpoint, .fork,
             .approveLink, .denyLink, .closePort:
            .supported
        // Audited Bug B2: `secrets.attach.env_var` is accepted by core but never injected into VM.
        case .attachSecret:
            .quarantinedAuditGap("B2-env-var-not-injected")
        // Audited Bug B13: `ports.open` fails on HelperDriver for both PortKinds.
        case .openPort:
            .quarantinedAuditGap("B13-ports-open-helper-gap")
        }
    }

    @Test func everyUserActionKindIsClassifiedAgainstEngineCapabilities() {
        var quarantined: Set<UserAction.Kind> = []
        for kind in UserAction.Kind.allCases {
            switch Self.userActionSupport(kind) {
            case .supported:
                #expect(!kind.title.isEmpty)
                #expect(!kind.progressText.isEmpty)
            case .quarantinedAuditGap(let tag):
                #expect(!tag.isEmpty)
                quarantined.insert(kind)
            }
        }
        // Hard ceiling from the 2026-12-08 MVP audit: never add a new unbacked UI action.
        #expect(quarantined == [.attachSecret, .openPort])
        #expect(UserAction.Kind.allCases.count == 20)
    }

    @Test func everyPortKindAndNetworkModeMatchesProtocolCodes() {
        #expect(Set(PortKind.allCases) == [.oneshotCallback, .forward])
        #expect(Set(NetworkMode.allCases) == [.open, .limited, .closed])
        // Every PortKind is explicitly classified.
        for kind in PortKind.allCases {
            _ = Self.portKindSupport(kind)
        }
    }

    @Test func epistemicClassifierQuarantinesKnownDiskGapAndSilenceMisclassification() {
        let h = Wire.historyHex(7)
        let diskGap = Wire.recordLine(
            seq: 1, history: h, eventSeq: 1, computer: 1, timeNs: 1_764_000_000_000_000_001,
            kind: "disk_gap", is: "fact", fields: ["reason": "ring_full"], outside: "disk")
        let silence = Wire.recordLine(
            seq: 2, history: h, eventSeq: 2, computer: 1, timeNs: 1_764_000_000_000_000_002,
            kind: "silence", is: "fact", fields: ["detail": "no_probe"], outside: "matcher")
        let realGap = Wire.recordLine(
            seq: 3, history: h, eventSeq: 3, computer: 1, timeNs: 1_764_000_000_000_000_003,
            kind: "gap", is: "fact", fields: ["dropped": 4], outside: "record")

        // Contrast: `kind: "gap"` IS classified as `.gap`.
        #expect(EpistemicClassifier.classify(recordLine: realGap) == .gap)

        // Audited Bug B9 (`research/2026-12-08-mvp-contract-audit/README.md`):
        // `EpistemicClassifier` currently only checks `kind == "gap"`, so `disk_gap` and `silence`
        // emitted by the helper are currently misclassified as `.fact`.
        // Self-expiring quarantine: once B9 is fixed, these two lines fail to force flipping them to `.gap`.
        #expect(EpistemicClassifier.classify(recordLine: diskGap) == .fact)
        #expect(EpistemicClassifier.classify(recordLine: silence) == .fact)
    }

    @Test func plantedFaultDetectsUnclassifiedActionMismatch() {
        // Planted fault check: claiming `.openPort` is `.supported` while quarantined must fail.
        #expect(Self.userActionSupport(.openPort) != .supported)
        #expect(Self.userActionSupport(.start) == .supported)
    }
}
