import Foundation
import RavineClient
import Testing

@testable import RavineAppCore

// Structural checks on user-facing texts and repository path helper for app tests.
// Word preferences in `plan/words.json` (`not`) and `guides/writing.md` are recommendations
// rather than hard test failures.

@Suite struct TerminologyTests {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Every text the store and the client can put in front of a person.
    @MainActor
    static func userFacingTexts() -> [String] {
        var texts: [String] = []
        texts += RavineErrorCode.allCases.map(\.userMessage) + [RavineErrorCode(rawCode: 77).userMessage]
        texts += [RavineError.decodingFailed("x").userMessage, RavineError.unsupportedVersion(9).userMessage]
        texts += ResyncReason.allCases.map(\.userMessage)
        texts += [ConnectionState.syncing, .live, .disconnected(lastError: nil)].map(\.userMessage)
        texts += UserText.all
        texts += UserAction.Kind.allCases.flatMap { [$0.title, $0.progressText] + [$0.consequence].compactMap { $0 } }
        texts += [ActionEnd.unknown, .refused(.failed(.handleClosed, message: "")), .failed(.driverFailed)].compactMap(\.text)
        texts += UserAction.Kind.allCases.compactMap { $0.words(ofFailure: .tableFull) }
        for kind in EpistemicKind.allCases {
            let spec = EpistemicVisualSpec.of(kind)
            texts += [spec.accessibilityPrefix, spec.badgeText].compactMap { $0 }
        }
        texts += ComputerLens.allCases.map(\.title) + OverviewMode.allCases.map(\.title)
        texts += HistoryCategory.allCases.map(\.title)
        texts += [ReceiptSpan(endingAt: 4).spanText, ReceiptSpan(from: 2, to: 4).spanText]
        let calls: [HistoryRevertAction.Call] = [
            .restoreCheckpoint(computer: 1, checkpoint: 2), .revokeHost(computer: 1, host: "a.example"),
            .setNetworkMode(computer: 1, mode: .open), .detachSecret(secret: 1, computer: 1),
        ]
        texts += calls.map { HistoryRevertAction(history: Wire.historyHex(1), call: $0).title }
        texts += sampleHistory().map(\.title)
        let baseStatuses = [
            BaseImageStatus(state: .downloading, downloadedBytes: 412_000_000, totalBytes: 928_380_928, image: "Ubuntu 26.04 LTS arm64", message: ""),
            BaseImageStatus(state: .converting, downloadedBytes: 1_200_000_000, totalBytes: 2_684_354_560, image: "Ubuntu 26.04 LTS arm64", message: ""),
            BaseImageStatus(state: .preparing, downloadedBytes: 1, totalBytes: 3, image: "Ubuntu 26.04 LTS arm64", message: "Starting offline Linux setup."),
            BaseImageStatus(state: .ready, downloadedBytes: 1, totalBytes: 1, image: "Ubuntu 26.04 LTS arm64", message: "Base Linux image is ready."),
            BaseImageStatus(state: .offline, downloadedBytes: 0, totalBytes: 928_380_928, image: "Ubuntu 26.04 LTS arm64", message: "No internet connection."),
            BaseImageStatus(state: .failed, downloadedBytes: 0, totalBytes: 928_380_928, image: "Ubuntu 26.04 LTS arm64", message: "Failed."),
        ]
        texts += baseStatuses.flatMap { [$0.phaseTitle, $0.detailText, $0.captionText] + [$0.compactSubtitle].compactMap { $0 } }
        return texts
    }

    /// One History entry for every engine event that makes one.
    static func sampleHistory() -> [HistoryEntry] {
        let h = Wire.historyHex(1)
        var seq: UInt64 = 0
        func r(_ kind: RavineEventKind, _ data: [String: Any]) -> EventRecord {
            seq += 1
            return Wire.record(seq, ends: true, kind, data)
        }
        let events = [
            r(.computerAdded, ["computer": 1, "name": "dev-box", "state": "setting_up", "network_mode": "open", "parent_computer": NSNull(), "parent_checkpoint": NSNull(), "op": NSNull()]),
            r(.computerState, ["computer": 1, "state": "stopped"]),
            r(.computerState, ["computer": 1, "state": "running"]),
            r(.computerState, ["computer": 1, "state": "paused"]),
            r(.computerState, ["computer": 1, "state": "resuming"]),
            r(.computerState, ["computer": 1, "state": "running"]),
            r(.computerState, ["computer": 1, "state": "stopped"]),
            r(.computerCheckpoint, ["computer": 1, "checkpoint": 3, "parent": NSNull(), "taken": true, "label": NSNull()]),
            r(.computerCheckpoint, ["computer": 1, "checkpoint": 2, "parent": 3, "taken": false, "label": NSNull()]),
            r(.computerAdded, ["computer": 2, "name": "try-bun", "state": "setting_up", "network_mode": "open", "parent_computer": 1, "parent_checkpoint": 3, "op": NSNull()]),
            r(.networkMode, ["computer": 1, "mode": "closed"]),
            r(.hostAllowed, ["computer": 1, "host": "api.github.com"]),
            r(.hostRevoked, ["computer": 1, "host": "api.github.com"]),
            r(.hostRead, ["computer": 1, "host": "api.github.com"]),
            r(.hostUnread, ["computer": 1, "host": "api.github.com"]),
            r(.secretAdded, ["secret": 4, "name": "github"]),
            r(.secretAttached, ["secret": 4, "computer": 1, "env_var": "GITHUB_TOKEN"]),
            r(.secretDetached, ["secret": 4, "computer": 1]),
            r(.secretDeleted, ["secret": 4]),
            r(.linkResolved, ["link": 5, "outcome": "approved", "computer": 1]),
            r(.linkResolved, ["link": 5, "outcome": "denied", "computer": 1]),
            r(.linkResolved, ["link": 5, "outcome": "expired", "computer": 1]),
            r(.portOpening, ["id": 6, "computer": 1, "guest_port": 3000, "host_port": 41000, "kind": "forward", "state": "opening"]),
            r(.portClosed, ["port": 6, "computer": 1]),
            r(.portClosed, ["port": 7, "computer": 1]),
            r(.computerDropped, ["computer": 2]),
        ]
        return HistoryBuilder.build(
            recordItems: [], liveEvents: events, projection: Wire.projection(FakeState(history: h, seq: seq)), names: [:])
    }

    @Test @MainActor func everyHistoryCategoryAndUserTextIsCovered() {
        let texts = Self.userFacingTexts()
        #expect(texts.count > 100)
        // Every kind of History entry the sample names is there.
        #expect(Set(Self.sampleHistory().map(\.category)) == Set(HistoryCategory.allCases))
    }
}
