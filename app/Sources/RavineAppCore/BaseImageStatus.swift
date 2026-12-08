import Foundation

/// Progress and offline/failure diagnostics written atomically to `<data>/base/status.json` by
/// `ravine-engine` while downloading and preparing the base Linux image on first computer setup.
public struct BaseImageStatus: Sendable, Equatable, Decodable {
    public enum State: String, Sendable, Equatable, Decodable {
        case downloading
        case converting
        case preparing
        case ready
        case offline
        case failed
    }

    public let state: State
    public let downloadedBytes: UInt64
    public let totalBytes: UInt64
    public let image: String
    public let message: String

    enum CodingKeys: String, CodingKey {
        case state
        case downloadedBytes = "downloaded_bytes"
        case totalBytes = "total_bytes"
        case image
        case message
    }

    /// Reads `<dataDirectory>/base/status.json` when present and valid; returns `nil` otherwise.
    public static func read(dataDirectory: String) -> BaseImageStatus? {
        guard !dataDirectory.isEmpty else { return nil }
        let path = ((dataDirectory as NSString).appendingPathComponent("base") as NSString)
            .appendingPathComponent("status.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(BaseImageStatus.self, from: data)
    }

    /// Plain-English explanation surfaced when computer setup fails because the base image could
    /// not be downloaded or prepared.
    public var failureDiagnostic: String? {
        switch state {
        case .offline, .failed:
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .downloading, .converting, .preparing, .ready:
            return nil
        }
    }
}
