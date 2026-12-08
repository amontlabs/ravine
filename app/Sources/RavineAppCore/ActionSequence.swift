import RavineClient

/// The number of one sequence the store started. Given in order, and never twice while the app
/// runs.
public struct SequenceID: Hashable, Sendable, Comparable {
    public let value: UInt64

    public init(value: UInt64) {
        self.value = value
    }

    public static func < (a: SequenceID, b: SequenceID) -> Bool { a.value < b.value }
}

/// Several actions asked for at once that the store sends one at a time, each once the one
/// before it is done. Attaching a secret is one: allowing its hosts, then turning on reading of
/// them, then attaching it, as each of those calls writes the computer's whole policy to its
/// helper. A step that is not sent, or that does not end done, stops the sequence: no step after
/// it is ever sent.
public struct ActionSequence: Equatable, Sendable, Identifiable {
    public enum Phase: Equatable, Sendable {
        /// Step `step` is under way as action `action`.
        case running(step: Int, action: ActionID)
        /// Every step is done.
        case done
        /// Step `step` stopped the sequence.
        case stopped(step: Int, Stop)
    }

    /// Why a step stopped its sequence.
    public enum Stop: Equatable, Sendable {
        /// The store did not send it.
        case notStarted(NotStarted)
        /// It ended otherwise than done.
        case ended(ActionEnd)
    }

    public let id: SequenceID
    /// What each step does, in order.
    public let kinds: [UserAction.Kind]
    /// What each step acts on, in order.
    public let keys: [ActionKey]
    public internal(set) var phase: Phase

    public var isBusy: Bool {
        if case .running = phase { return true }
        return false
    }

    public var isDone: Bool { phase == .done }

    /// The step under way.
    public var current: (kind: UserAction.Kind, key: ActionKey)? {
        guard case .running(let step, _) = phase else { return nil }
        return (kinds[step], keys[step])
    }
}

/// The steps of each sequence that are not sent yet. Only the store reads them.
struct SequenceSteps {
    var history: String?
    /// The steps after the one under way, in order.
    var rest: [UserAction]
}
