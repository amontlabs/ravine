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

    public init(
        state: State,
        downloadedBytes: UInt64,
        totalBytes: UInt64,
        image: String,
        message: String
    ) {
        self.state = state
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.image = image
        self.message = message
    }

    enum CodingKeys: String, CodingKey {
        case state
        case downloadedBytes = "downloaded_bytes"
        case totalBytes = "total_bytes"
        case image
        case message
    }

    /// Reads `<dataDirectory>/base/status.json` when present and valid; returns `nil` otherwise, or
    /// when it was last written before `since`: the file stays after the setup that wrote it.
    public static func read(dataDirectory: String, since: Date? = nil) -> BaseImageStatus? {
        guard !dataDirectory.isEmpty else { return nil }
        let path = ((dataDirectory as NSString).appendingPathComponent("base") as NSString)
            .appendingPathComponent("status.json")
        if let since {
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            guard let written = attributes?[.modificationDate] as? Date, written >= since else { return nil }
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(BaseImageStatus.self, from: data)
    }

    /// Whether the engine is actively acquiring or preparing the base Linux image.
    public var isActive: Bool {
        switch state {
        case .downloading, .converting, .preparing: true
        case .ready, .offline, .failed: false
        }
    }

    /// Short display name of the image (e.g. `"Ubuntu 26.04"` from `"Ubuntu 26.04 LTS arm64 cloud image"`).
    public var shortImageName: String {
        var name = image.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" cloud image", " image", " LTS arm64", " arm64", " LTS"] {
            if name.hasSuffix(suffix) {
                name = String(name.dropLast(suffix.count))
            }
        }
        return name.isEmpty ? "Linux image" : name
    }

    /// Determinate progress fraction in `0...1` when the current stage has known byte totals.
    /// `nil` for indeterminate stages (offline Linux boot or conversion before total is known).
    public var fraction: Double? {
        switch state {
        case .downloading, .converting:
            guard totalBytes > 0 else { return nil }
            return min(1.0, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
        case .preparing, .ready, .offline, .failed:
            return nil
        }
    }

    /// Rounded whole-number percentage (`0...100`) when `fraction` is available.
    public var percent: Int? {
        fraction.map { Int(($0 * 100.0).rounded()) }
    }

    /// Concise title for the active stage shown in `NewComputerPanel`.
    public var phaseTitle: String {
        switch state {
        case .downloading: "Downloading \(shortImageName)"
        case .converting: "Converting disk image"
        case .preparing: "Preparing Linux image"
        case .ready: "Linux image ready"
        case .offline: "Internet connection needed"
        case .failed: "Linux image setup failed"
        }
    }

    /// Right-aligned tabular metric shown beside `phaseTitle` (bytes + percent, or step count).
    public var detailText: String {
        switch state {
        case .downloading, .converting:
            guard totalBytes > 0, let pct = percent else { return "Starting…" }
            return "\(Self.formatProgressBytes(downloadedBytes, total: totalBytes)) · \(pct)%"
        case .preparing:
            guard totalBytes > 0 else { return "Offline setup" }
            let step = min(totalBytes, downloadedBytes + 1)
            return "Step \(step) of \(totalBytes)"
        case .ready, .offline, .failed:
            return ""
        }
    }

    /// Secondary caption under the progress bar.
    public var captionText: String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        switch state {
        case .preparing:
            return trimmed.isEmpty ? "One-time setup for Linux computers." : trimmed
        case .downloading, .converting:
            return "One-time setup for Linux computers."
        case .ready, .offline, .failed:
            return trimmed
        }
    }

    /// Single-line summary for narrow surfaces such as Overview lane subtitles.
    public var compactSubtitle: String? {
        switch state {
        case .downloading:
            if let pct = percent { return "Downloading · \(pct)%" }
            return "Downloading…"
        case .converting:
            if let pct = percent { return "Converting · \(pct)%" }
            return "Converting…"
        case .preparing:
            if totalBytes > 0 {
                let step = min(totalBytes, downloadedBytes + 1)
                return "Preparing · \(step)/\(totalBytes)"
            }
            return "Preparing…"
        case .ready, .offline, .failed:
            return nil
        }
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

    private static func formatProgressBytes(_ done: UInt64, total: UInt64) -> String {
        if total >= 1_000_000_000 {
            let d = Double(min(done, total)) / 1_000_000_000.0
            let t = Double(total) / 1_000_000_000.0
            return String(format: "%.1f / %.1f GB", d, t)
        }
        if total >= 1_000_000 {
            let d = (min(done, total) + 500_000) / 1_000_000
            let t = (total + 500_000) / 1_000_000
            return "\(d) / \(t) MB"
        }
        let d = (min(done, total) + 500) / 1_000
        let t = max(1, (total + 500) / 1_000)
        return "\(d) / \(t) KB"
    }
}
