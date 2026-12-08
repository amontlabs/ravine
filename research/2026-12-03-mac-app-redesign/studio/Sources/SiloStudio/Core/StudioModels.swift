import Foundation

extension String: @retroactive Error {}

// MARK: - Navigation & Scope

public enum StudioRoute: Hashable, Sendable {
    case overview
    case computer(UInt64)
    case computerSettings(UInt64)
    case secrets
}

public enum OverviewMode: String, Hashable, Sendable, CaseIterable, Identifiable {
    case timeline
    case history

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .timeline: "Timeline"
        case .history: "History"
        }
    }
}

public enum WorkspaceLens: String, Hashable, Sendable, CaseIterable, Identifiable {
    case record
    case diff
    case network
    case traffic
    case audit // Shipped extension lens (indigo)

    public var id: String { rawValue }
    public var isExtension: Bool { self == .audit }
    public var title: String {
        switch self {
        case .record: "Record"
        case .diff: "Diff"
        case .network: "Network"
        case .traffic: "Traffic"
        case .audit: "Audit"
        }
    }

    public static let core: [WorkspaceLens] = [.record, .diff, .network, .traffic]
    public static let extensions: [WorkspaceLens] = [.audit]
}

public struct ReceiptSpan: Hashable, Sendable {
    public let from: UInt64?
    public let to: UInt64

    public init(endingAt to: UInt64) {
        self.from = nil
        self.to = to
    }

    public init(from: UInt64, to: UInt64) {
        self.from = from
        self.to = to
    }

    public var spanText: String {
        if let from { return "#\(from) → #\(to)" }
        return "#\(to)"
    }
}

public enum ComputerScope: Hashable, Sendable {
    case live
    case receipt(ReceiptSpan)

    public var isLive: Bool { self == .live }
    public var receiptSpan: ReceiptSpan? {
        if case .receipt(let s) = self { return s }
        return nil
    }
}

// MARK: - Domain Entities

public enum ComputerState: String, Hashable, Sendable, CaseIterable {
    case settingUp, stopped, starting, running, stopping, pausing, paused, resuming, dropping, restoring, notObserved

    public var title: String {
        switch self {
        case .settingUp: "Setting up"
        case .stopped: "Stopped"
        case .starting: "Starting"
        case .running: "Running"
        case .stopping: "Stopping"
        case .pausing: "Pausing"
        case .paused: "Paused"
        case .resuming: "Resuming"
        case .dropping: "Dropping"
        case .restoring: "Restoring"
        case .notObserved: "Not observed"
        }
    }

    public var isTransitional: Bool {
        switch self {
        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring: true
        case .stopped, .running, .paused, .notObserved: false
        }
    }

    public var canStop: Bool {
        self == .running || self == .paused || self == .notObserved
    }
}

public enum NetworkMode: String, Hashable, Sendable, CaseIterable, Identifiable {
    case open, limited, closed

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .open: "Open"
        case .limited: "Limited"
        case .closed: "Closed"
        }
    }

    public var symbol: String {
        switch self {
        case .open: "globe"
        case .limited: "shield"
        case .closed: "wifi.slash"
        }
    }

    public var summary: String {
        switch self {
        case .open: "Public internet; no LAN or Mac"
        case .limited: "Only listed hosts; no LAN"
        case .closed: "No network access"
        }
    }
}

public struct PeerComputer: Identifiable, Hashable, Sendable {
    public let id: UInt64
    public var name: String
    public var state: ComputerState
    public var networkMode: NetworkMode
    public var parentComputer: UInt64?
    public var parentCheckpoint: UInt64?
    public var lastCheckpoint: UInt64?
    public var allowedHosts: [String]
    public var seenDeniedHosts: [SeenHostEntry]
    public var ports: [PortEntry]
    public var sshAlias: String
    public var sshUser: String
    public var sshConfigInstalled: Bool
    public var verifyResult: RecordVerifyOutcome?

    public var sshCommand: String { "ssh \(sshAlias)" }
}

public struct SeenHostEntry: Identifiable, Hashable, Sendable {
    public var id: String { host }
    public let host: String
    public let deniedCount: Int
    public let lastSeen: Date
}

public enum PortKind: String, Hashable, Sendable, CaseIterable, Identifiable {
    case forward
    case oneshotCallback

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .forward: "Forward"
        case .oneshotCallback: "One-shot callback"
        }
    }
}

public enum PortState: String, Hashable, Sendable {
    case opening, open, closing
    public var title: String { rawValue.capitalized }
}

public struct PortEntry: Identifiable, Hashable, Sendable {
    public let id: UInt64
    public let computerId: UInt64
    public let guestPort: UInt16
    public let hostPort: UInt16
    public let kind: PortKind
    public var state: PortState
}

public enum CheckpointTrigger: String, Hashable, Sendable {
    case asked, scheduled, beforeRestore, beforeDrop

    public var title: String {
        switch self {
        case .asked: "Saved"
        case .scheduled: "Scheduled"
        case .beforeRestore: "Before restore"
        case .beforeDrop: "Before drop"
        }
    }
}

public struct CheckpointNode: Identifiable, Hashable, Sendable {
    public let id: UInt64
    public let computerId: UInt64
    public let parentId: UInt64?
    public let trigger: CheckpointTrigger
    public let name: String?
    public let createdAt: Date
    public let isEarlierBranch: Bool
    public let hasAlert: Bool
}

public enum EpistemicKind: String, Hashable, Sendable, CaseIterable {
    case fact
    case report
    case opinion
    case gap
    case unreadable

    public var tagText: String? {
        switch self {
        case .fact: nil
        case .report: "Unverified"
        case .opinion: "Opinion"
        case .gap: "Gap"
        case .unreadable: "Unreadable"
        }
    }

    public var accessibilityPrefix: String {
        switch self {
        case .fact: "Fact"
        case .report: "Unverified report"
        case .opinion: "Opinion"
        case .gap: "Gap in the record"
        case .unreadable: "A line this app cannot read"
        }
    }

    public var usesItalic: Bool { self == .report }
}

public enum RecordDomain: String, Hashable, Sendable, CaseIterable, Identifiable {
    case model, tool, files, network, control

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .model: "Model"
        case .tool: "Tool"
        case .files: "Files"
        case .network: "Network"
        case .control: "Control"
        }
    }
}

public enum RecordTrustFilter: String, Hashable, Sendable, CaseIterable, Identifiable {
    case facts, reports, gaps, unreadable

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .facts: "Facts"
        case .reports: "Unverified reports"
        case .gaps: "Gaps"
        case .unreadable: "Unreadable"
        }
    }
}

public struct RecordLineEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let seq: UInt64
    public let computerId: UInt64
    public let ancestorComputerId: UInt64?
    public let ancestorComputerName: String?
    public let checkpointId: UInt64?
    public let timestamp: Date
    public let kind: EpistemicKind
    public let domain: RecordDomain
    public let tag: String
    public let summary: String
    public let source: String
    public let host: String?
    public let path: String?
    public let conversationId: String?
    public let model: String?
    public let toolName: String?
    public let turn: Int?
    public let tokensIn: Int?
    public let tokensOut: Int?
    public let bytesOut: UInt64?
    public let bytesIn: UInt64?
    public let isAlert: Bool
    public let fields: [(String, String)]
    public let rawJSON: String

    public init(
        id: String,
        seq: UInt64,
        computerId: UInt64,
        ancestorComputerId: UInt64? = nil,
        ancestorComputerName: String?,
        checkpointId: UInt64?,
        timestamp: Date,
        kind: EpistemicKind,
        domain: RecordDomain,
        tag: String,
        summary: String,
        source: String,
        host: String?,
        path: String?,
        conversationId: String?,
        model: String?,
        toolName: String?,
        turn: Int?,
        tokensIn: Int?,
        tokensOut: Int?,
        bytesOut: UInt64?,
        bytesIn: UInt64?,
        isAlert: Bool,
        fields: [(String, String)],
        rawJSON: String
    ) {
        self.id = id
        self.seq = seq
        self.computerId = computerId
        self.ancestorComputerId = ancestorComputerId
        self.ancestorComputerName = ancestorComputerName
        self.checkpointId = checkpointId
        self.timestamp = timestamp
        self.kind = kind
        self.domain = domain
        self.tag = tag
        self.summary = summary
        self.source = source
        self.host = host
        self.path = path
        self.conversationId = conversationId
        self.model = model
        self.toolName = toolName
        self.turn = turn
        self.tokensIn = tokensIn
        self.tokensOut = tokensOut
        self.bytesOut = bytesOut
        self.bytesIn = bytesIn
        self.isAlert = isAlert
        self.fields = fields
        self.rawJSON = rawJSON
    }

    /// Gaps and unreadable lines do not have a recorded line number of their own.
    public var hasRecordedLineNumber: Bool {
        kind != .gap && kind != .unreadable
    }

    /// Honest sequence column text: `#107` for recorded lines, `After 109` for unreadable, `nil` for gap.
    public var displayLineColumn: String? {
        switch kind {
        case .gap:
            return nil
        case .unreadable:
            if let place = fields.first(where: { $0.0 == "place" })?.1 {
                return place.replacingOccurrences(of: "After line ", with: "After ")
            }
            return "After \(seq)"
        case .fact, .report, .opinion:
            return "#\(seq)"
        }
    }

    public var displayInspectorHeading: String {
        switch kind {
        case .gap:
            return "Gap in the record"
        case .unreadable:
            return fields.first(where: { $0.0 == "place" })?.1 ?? "Unreadable line"
        case .fact, .report, .opinion:
            return "Line #\(seq)"
        }
    }

    public static func == (lhs: RecordLineEntry, rhs: RecordLineEntry) -> Bool {
        lhs.id == rhs.id && lhs.seq == rhs.seq && lhs.summary == rhs.summary
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(seq)
    }
}

public enum DiffChangeKind: String, Hashable, Sendable {
    case added, modified, removed

    public var glyph: String {
        switch self {
        case .added: "+"
        case .modified: "~"
        case .removed: "−"
        }
    }
}

public struct DiffFileEntry: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let kind: DiffChangeKind
    public let sizeBefore: Int64
    public let sizeAfter: Int64
    public let linesAdded: Int
    public let linesRemoved: Int
    public let hunks: [DiffHunkLine]
    public let outsideRepo: Bool

    public var directoryPrefix: String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 1 else { return "" }
        return parts.dropLast().joined(separator: "/") + "/"
    }

    public var fileName: String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}

public struct DiffHunkLine: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable { case header, context, added, removed }
    public let id: Int
    public let kind: Kind
    public let oldLine: Int?
    public let newLine: Int?
    public let text: String
}

public struct HostTallyEntry: Identifiable, Hashable, Sendable {
    public var id: String { host }
    public let host: String
    public let connections: Int
    public let bytesOut: UInt64
    public let bytesIn: UInt64
    public let lastSeen: Date
    public let computerId: UInt64
    public let computerName: String
}

public struct AuditOpinionEntry: Identifiable, Hashable, Sendable {
    public enum Severity: String, Sendable { case high, medium, note }
    public let id: String
    public let computerId: UInt64
    public let classifier: String
    public let severity: Severity
    public let title: String
    public let detail: String
    public let citedLens: WorkspaceLens
    public let citedTarget: String
    public let citedSeq: UInt64?
    public let timestamp: Date
}

public struct WaitingLinkEntry: Identifiable, Hashable, Sendable {
    public let id: UInt64
    public let computerId: UInt64
    public let host: String
    public let url: String
    public let callbackPort: UInt16?
    public let createdAt: Date
    public var lastError: String?
}

public struct SecretEntry: Identifiable, Hashable, Sendable {
    public let id: UInt64
    public let name: String
    public var allowedHosts: [String]
    public var attachments: [SecretAttachmentEntry]

    public var placeholder: String { "silo-secret-\(id)" }
}

public struct SecretAttachmentEntry: Identifiable, Hashable, Sendable {
    public var id: String { "\(secretId)-\(computerId)-\(envVar)" }
    public let secretId: UInt64
    public let computerId: UInt64
    public let envVar: String
}

public enum HistoryCategory: String, Hashable, Sendable, CaseIterable, Identifiable {
    case checkpoint, fork, restore, boundary, lifecycle

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .checkpoint: "Checkpoints"
        case .fork: "Forks"
        case .restore: "Restores"
        case .boundary: "Network and secrets"
        case .lifecycle: "Lifecycle"
        }
    }

    public var symbol: String {
        switch self {
        case .checkpoint: "smallcircle.filled.circle"
        case .fork: "arrow.triangle.branch"
        case .restore: "arrow.counterclockwise"
        case .boundary: "network"
        case .lifecycle: "power"
        }
    }
}

public enum HistoryRevertCall: Hashable, Sendable {
    case restoreCheckpoint(computer: UInt64, checkpoint: UInt64)
    case revokeHost(computer: UInt64, host: String)
    case setNetworkMode(computer: UInt64, mode: NetworkMode)
    case detachSecret(secret: UInt64, computer: UInt64)

    public var title: String {
        switch self {
        case .restoreCheckpoint(_, let cp): "Restore #\(cp)"
        case .revokeHost: "Revoke"
        case .setNetworkMode(_, let mode): "Set back to \(mode.rawValue)"
        case .detachSecret: "Detach"
        }
    }

    public var isDestructive: Bool {
        if case .restoreCheckpoint = self { return true }
        return false
    }
}

public struct HistoryEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let timestamp: Date
    public let category: HistoryCategory
    public let computerId: UInt64?
    public let computerName: String?
    public let isDroppedComputer: Bool
    public let title: String
    public let shortTitle: String
    public let kind: EpistemicKind
    public let checkpointId: UInt64?
    public let revert: HistoryRevertCall?
}

public enum RecordVerifyOutcome: Hashable, Sendable {
    case intact(checkedLines: Int, headHash: String)
    case failed(firstBadLine: UInt64)
}

public enum EngineConnectionState: Hashable, Sendable {
    case live(eventSeq: UInt64, recorderAcked: UInt64)
    case syncing
    case disconnected(reason: String)

    public var isLive: Bool {
        if case .live = self { return true }
        return false
    }

    public var isConnected: Bool {
        if case .disconnected = self { return false }
        return true
    }
}

public struct ToastMessage: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable { case info, success, error }
    public let id: UInt64
    public let kind: Kind
    public let text: String
    public let copyableTitle: String?
    public let copyableText: String?
    public let undoTitle: String?
    public let undoAction: HistoryRevertCall?
    public let historyEpoch: UInt64

    public var isSticky: Bool {
        kind == .error || copyableText != nil || undoAction != nil
    }
}

// MARK: - Studio Presets & Latency

public enum StudioPreset: String, CaseIterable, Identifiable, Sendable {
    case richFleet
    case cleanDaily
    case empty
    case offline
    case denseScale

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .richFleet: "Rich Fleet (Forks, Restore, Asks, Gaps)"
        case .cleanDaily: "Clean Daily Flow"
        case .empty: "Empty Zero-State"
        case .offline: "Not Connected / Waiting for Engine"
        case .denseScale: "Dense Scale (12 Peers, 2,500 Lines)"
        }
    }
}

public enum SimulatedLatency: String, CaseIterable, Identifiable, Sendable {
    case snappy
    case realistic
    case slow

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .snappy: "Instant (60ms)"
        case .realistic: "Realistic (380ms)"
        case .slow: "Slow (1.4s — feel busy states)"
        }
    }

    public var duration: Duration {
        switch self {
        case .snappy: .milliseconds(60)
        case .realistic: .milliseconds(380)
        case .slow: .milliseconds(1400)
        }
    }
}

// MARK: - Compile-Time Destructive Confirmation Token

public enum DestructiveIntent: Hashable, Sendable {
    case stopComputer(id: UInt64, name: String)
    case restoreCheckpoint(computerId: UInt64, computerName: String, checkpoint: UInt64)
    case dropComputer(id: UInt64, name: String)
    case deleteSecret(id: UInt64, name: String, attachedCount: Int)

    public var title: String {
        switch self {
        case .stopComputer(_, let name): "Stop \(name)?"
        case .restoreCheckpoint(_, let name, let cp): "Restore \(name) to #\(cp)?"
        case .dropComputer(_, let name): "Drop \(name)?"
        case .deleteSecret(_, let name, _): "Delete secret \(name)?"
        }
    }

    public var verbTitle: String {
        switch self {
        case .stopComputer: "Stop"
        case .restoreCheckpoint: "Restore"
        case .dropComputer: "Drop"
        case .deleteSecret: "Delete"
        }
    }

    public var consequence: String {
        switch self {
        case .stopComputer:
            "Programs running in it end, and work held only in memory is lost."
        case .restoreCheckpoint:
            "Programs running in it end, and its disk goes back to the checkpoint."
        case .dropComputer:
            "The computer moves to the bin. Running programs end and this cannot be undone from here."
        case .deleteSecret(_, _, let count):
            count > 0
                ? "Attached to \(count == 1 ? "1 computer" : "\(count) computers"). This cannot be undone."
                : "This cannot be undone."
        }
    }

    public var computerId: UInt64? {
        switch self {
        case .stopComputer(let id, _), .restoreCheckpoint(let id, _, _), .dropComputer(let id, _): id
        case .deleteSecret: nil
        }
    }
}

/// Only `ConfirmDialog` constructs this token, enforcing destructive confirmation at compile time.
public struct ConfirmedDestructiveAction: Sendable {
    public let intent: DestructiveIntent
    public let historyEpoch: UInt64

    public init(confirmedByDialog intent: DestructiveIntent, historyEpoch: UInt64) {
        self.intent = intent
        self.historyEpoch = historyEpoch
    }
}
