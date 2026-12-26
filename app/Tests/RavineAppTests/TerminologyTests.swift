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

    /// Every text the core and the client can put in front of a person.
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

    @Test @MainActor func everyHistoryCategoryAndUserTextIsCovered() {
        let texts = Self.userFacingTexts()
        #expect(texts.count > 100)
        #expect(HistoryCategory.allCases.allSatisfy { texts.contains($0.title) })
    }
}
