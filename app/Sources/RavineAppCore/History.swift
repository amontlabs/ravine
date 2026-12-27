import Foundation
import RavineClient

extension RavineProjection {
    public func computer(_ id: UInt64) -> ComputerRow? {
        computers.first { $0.id == id }
    }

    public func operation(_ id: UInt64) -> OperationRow? {
        operations.first { $0.id == id }
    }
}

/// The kinds of change History lists (`first-screen-branching-timeline`).
public enum HistoryCategory: String, Hashable, Sendable, CaseIterable {
    case checkpoint
    case fork
    case restore
    /// A change of what can cross a computer's boundary: network mode, hosts, secrets, links,
    /// ports.
    case boundary
    /// A computer set up, started, stopped, paused or dropped.
    case lifecycle

    public var title: String {
        switch self {
        case .checkpoint: "Checkpoints"
        case .fork: "Forks"
        case .restore: "Restores"
        case .boundary: "Network and secrets"
        case .lifecycle: "Lifecycle"
        }
    }
}

/// A call that undoes or goes back past one entry of History. Each is a real call of the engine
/// that applies to the state shown now, in the history `history`; it is refused once the
/// engine has another.
public struct HistoryRevertAction: Hashable, Sendable {
    public enum Call: Hashable, Sendable {
        case restoreCheckpoint(computer: UInt64, checkpoint: UInt64)
        case revokeHost(computer: UInt64, host: String)
        case readHost(computer: UInt64, host: String)
        case unreadHost(computer: UInt64, host: String)
        case setNetworkMode(computer: UInt64, mode: NetworkMode)
        case detachSecret(secret: UInt64, computer: UInt64)
        case revokeService(computer: UInt64, port: UInt16)
    }

    public let history: String
    public let call: Call

    public init(history: String, call: Call) {
        self.history = history
        self.call = call
    }

    public var action: UserAction {
        switch call {
        case .restoreCheckpoint(let c, let cp): .restoreCheckpoint(computer: c, checkpoint: cp)
        case .revokeHost(let c, let host): .revokeHost(computer: c, host: host)
        case .readHost(let c, let host): .readHost(computer: c, host: host)
        case .unreadHost(let c, let host): .unreadHost(computer: c, host: host)
        case .setNetworkMode(let c, let mode): .setNetworkMode(computer: c, mode: mode)
        case .detachSecret(let s, let c): .detachSecret(secret: s, computer: c)
        case .revokeService(let c, let port): .revokeService(computer: c, port: port)
        }
    }

    public var title: String {
        switch call {
        case .restoreCheckpoint(_, let cp): "Restore #\(cp)"
        case .revokeHost: "Revoke"
        case .readHost: "Turn reading on"
        case .unreadHost: "Turn reading off"
        case .setNetworkMode(_, let mode): "Set back to \(mode.rawValue)"
        case .detachSecret: "Detach"
        case .revokeService: "Revoke"
        }
    }
}

/// Where an entry of History comes from.
public enum HistorySource: Hashable, Sendable {
    /// A line of the record of computer `of`, or of the engine's own when it is nil, which carries the time
    /// the recorder wrote it. Each record numbers its lines apart.
    case record(lineSeq: UInt64, of: UInt64?)
    /// An event `follow` delivered that no record line read yet holds. It has no time.
    case liveEvent
}

/// One entry of History: one event of the engine, as the record or `follow` gave it.
public struct HistoryEntry: Hashable, Sendable, Identifiable {
    /// The history and the event's number in it.
    public let id: String
    public let eventSeq: UInt64
    public let time: Date?
    public let computer: UInt64?
    public let category: HistoryCategory
    public let title: String
    public let kind: EpistemicKind
    public let source: HistorySource
    public let revert: HistoryRevertAction?
}
