import RavineClient

public struct FleetComputerSummary: Equatable, Sendable, Identifiable {
    public let id: UInt64
    public let name: String
    public let state: ComputerState
    public let networkMode: NetworkMode
    public let sshAlias: String?
    public let waitingLinkCount: Int
    public let recentRefusedCount: Int
    public let hasRecentGap: Bool
    public let hasVerifyFailure: Bool
    /// Why it is paused, when nobody asked for it.
    public var pauseCause: PauseCause?
    /// Requests currently held waiting for an answer.
    public var waitingAskCount: Int
    /// Current ask revision for answering a held request.
    public var askRevision: UInt64

    public init(
        id: UInt64, name: String, state: ComputerState, networkMode: NetworkMode, sshAlias: String?,
        waitingLinkCount: Int, recentRefusedCount: Int, hasRecentGap: Bool, hasVerifyFailure: Bool,
        pauseCause: PauseCause? = nil, waitingAskCount: Int = 0, askRevision: UInt64 = 0
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.networkMode = networkMode
        self.sshAlias = sshAlias
        self.waitingLinkCount = waitingLinkCount
        self.recentRefusedCount = recentRefusedCount
        self.hasRecentGap = hasRecentGap
        self.hasVerifyFailure = hasVerifyFailure
        self.pauseCause = pauseCause
        self.waitingAskCount = waitingAskCount
        self.askRevision = askRevision
    }
}

public struct FleetSummary: Equatable, Sendable {
    public static let empty = FleetSummary(
        computers: [], totalWaitingLinks: 0, secretCount: 0, recorderState: nil, recorderLag: nil)

    public let computers: [FleetComputerSummary]
    public let totalWaitingLinks: Int
    public let totalWaitingAsks: Int
    public let heldAsks: [AskLineRow]
    public let secretCount: Int
    public let recorderState: RecorderState?
    public let recorderLag: UInt64?

    public init(
        computers: [FleetComputerSummary],
        totalWaitingLinks: Int,
        secretCount: Int = 0,
        recorderState: RecorderState?,
        recorderLag: UInt64?,
        totalWaitingAsks: Int = 0,
        heldAsks: [AskLineRow] = []
    ) {
        self.computers = computers
        self.totalWaitingLinks = totalWaitingLinks
        self.totalWaitingAsks = totalWaitingAsks
        self.heldAsks = heldAsks
        self.secretCount = secretCount
        self.recorderState = recorderState
        self.recorderLag = recorderLag
    }

    /// Counts computers with something that needs the person's attention.
    public func otherPeersWaitingCount(excluding computer: UInt64) -> Int {
        computers.count {
            $0.id != computer && ($0.waitingLinkCount > 0 || $0.waitingAskCount > 0 || $0.hasRecentGap || $0.hasVerifyFailure)
        }
    }
}

@MainActor
struct FleetRecordFollower {
    private(set) var isPolling = false

    mutating func begin() -> Bool {
        guard !isPolling else { return false }
        isPolling = true
        return true
    }

    mutating func end() { isPolling = false }

    /// The client uses one queue for reads. Spacing starts leaves room for other work between
    /// computers, and a caller cancelling its view task ends the pass.
    static func poll(_ computers: [UInt64], read: (UInt64) async -> Bool) async {
        for (index, computer) in computers.enumerated() {
            if index > 0 {
                do { try await Task.sleep(for: .milliseconds(30)) }
                catch { return }
            }
            guard !Task.isCancelled, await read(computer) else { return }
        }
    }
}
