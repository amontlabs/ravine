import RavineAppCore
import RavineClient

// Every view reads the actions from `PresenterBridge.actions`: at most one under way per `ActionKey`,
// and how the last one on each key ended. Two views of the same key show the same, and a view
// drawn again shows what the presenter holds. A view keeps only what was typed, a confirmation it
// asks for, and, for a form that closes once its own action is done, that action's
// `Submission`.

/// What a form shows of the action it sent, read from the presenter by the action's id.
enum SentAction: Equatable {
    /// The presenter sent nothing.
    case notStarted(NotStarted)
    case underWay(ActionUnderWay)
    /// How it ended on the host, which `text` names.
    case ended(ActionEnd, on: HostID = .local)

    /// What a form says while the outcome of its action is not known.
    static let unknownText = "Outcome unknown until the engine's state shows it."

    var isBusy: Bool {
        if case .underWay = self { return true }
        return false
    }

    var isDone: Bool {
        if case .ended(.done, _) = self { return true }
        return false
    }

    /// What the form says under its buttons: why the action was not done, or that its outcome
    /// is not known yet. Nil while it is on its way, and once it is done.
    var text: String? {
        switch self {
        case .notStarted(let why): why.text
        case .underWay(let action): action.isUnknown ? Self.unknownText : nil
        case .ended(let end, let host): end.text.map(host.placed)
        }
    }
}

extension NotStarted {
    /// Why nothing was sent, as a form says it. Nil when another action is under way on the
    /// same key: the form shows that one as busy.
    var text: String? {
        switch self {
        case .notConnected: UserText.notConnectedForAction
        case .otherHistory: UserText.otherHistory
        case .alreadyUnderWay: nil
        case .secretValueInUse: UserText.secretValueInUse
        case .attachRefused(let why): why.text
        }
    }
}

extension Optional where Wrapped == Submission {
    /// Records what a form's submit did. A second activation that found the form's own action
    /// under way, before the form was drawn busy, leaves that action recorded: the form goes on
    /// following it.
    mutating func record(_ new: Submission) {
        if case .started(let own)? = self, new == .notStarted(.alreadyUnderWay(own)) { return }
        self = new
    }
}

extension PresenterBridge {
    /// How the action a form sent stands: nil when it sent none, or when its end is too old to
    /// be kept.
    func sent(_ submission: Submission?, on host: HostID? = nil) -> SentAction? {
        let target = host ?? shownHost ?? .local
        switch submission {
        case nil:
            return nil
        case .notStarted(let why):
            return .notStarted(why)
        case .started(let id):
            switch actions[id] {
            case nil: return nil
            case .underWay(let action): return .underWay(action)
            case .ended(let ended): return .ended(ended.end, on: target)
            }
        }
    }

    /// The presenter sequence with `id` on the shown host, if tracked in `activity.sequences`.
    func sequence(_ id: SequenceID?) -> PresenterSequence? {
        guard let id else { return nil }
        return activity.sequences.first { $0.id == id.value }
    }

    /// What a form says under its buttons of a presenter sequence: why a step stopped, or that
    /// the outcome of the step under way is not known yet.
    func text(of sequence: PresenterSequence?, on host: HostID? = nil) -> String? {
        let target = host ?? shownHost ?? .local
        guard let sequence else { return nil }
        switch sequence.state {
        case .done:
            return nil
        case .running:
            if let actionId = sequence.action,
               case .underWay(let action)? = actions[ActionID(value: actionId)],
               action.isUnknown
            {
                return SentAction.unknownText
            }
            return nil
        case .stopped:
            if let code = sequence.code {
                switch code {
                case .engineUnreachable, .handleClosed: return UserText.notConnectedForAction
                case .historyChanged: return UserText.otherHistory
                default: return target.placed(code.userMessage)
                }
            }
            if let actionId = sequence.action,
               case .ended(let ended)? = actions[ActionID(value: actionId)]
            {
                return text(of: ended).map(target.placed)
            }
            return nil
        }
    }

    /// What a form says under its buttons of a sequence submission.
    func text(of submission: SequenceSubmission?, on host: HostID? = nil) -> String? {
        switch submission {
        case nil: return nil
        case .notStarted(let why): return why.text
        case .started(let id): return text(of: sequence(id), on: host)
        }
    }

    /// What a form says under its buttons of the steps it sent in order: why one was not done,
    /// or that the outcome of the one under way is not known yet.
    func text(of sequence: ActionSequence?, on host: HostID? = nil) -> String? {
        let target = host ?? shownHost ?? .local
        switch sequence?.phase {
        case nil, .done?: return nil
        case .running(_, let id)?:
            if case .underWay(let action)? = actions[id], action.isUnknown { return SentAction.unknownText }
            return nil
        case .stopped(let step, .notStarted(.alreadyUnderWay))?:
            // The form shows its own action as busy, never the action of another control that a step of
            // it found under way: that one is said, as the engine would refuse the step.
            guard let kind = sequence?.kinds[step] else { return nil }
            return kind.words(for: .operationUnderWay) ?? RavineErrorCode.operationUnderWay.userMessage
        case .stopped(_, .notStarted(let why))?: return why.text
        case .stopped(_, .ended(let end))?: return end.text.map(target.placed)
        }
    }

    /// How many requests each computer on `host` (or the shown host) holds for an answer now;
    /// none for a computer that holds none.
    func heldRequests(on host: HostID? = nil) -> [UInt64: Int] {
        let resolved = host ?? shownHost
        if resolved == shownHost, let askLines = projection?.askLines {
            return askLines.heldByComputer
        }
        if let resolved, let hostState = self.host(resolved) {
            if !hostState.heldAsks.isEmpty {
                return hostState.heldAsks.heldByComputer
            }
            var counts: [UInt64: Int] = [:]
            for computer in hostState.computers ?? [] where computer.waitingAsks > 0 {
                counts[computer.id] = computer.waitingAsks
            }
            return counts
        }
        return [:]
    }

    /// How many requests each computer on the shown host holds for an answer now.
    var heldRequests: [UInt64: Int] { heldRequests(on: nil) }

    /// What waits for the owner on each computer of `host` (or the shown host): the requests it
    /// holds and its links.
    func waitingByComputer(on host: HostID? = nil) -> [UInt64: Int] {
        let resolved = host ?? shownHost
        if resolved == shownHost, let projection {
            return projection.links.reduce(into: projection.askLines.heldByComputer) {
                $0[$1.computer, default: 0] += 1
            }
        }
        var counts = heldRequests(on: resolved)
        if let resolved, let computers = self.host(resolved)?.computers {
            for computer in computers where computer.waitingLinks > 0 {
                counts[computer.id, default: 0] += computer.waitingLinks
            }
        }
        return counts
    }

    /// What waits for the owner on each computer of the shown host: the requests it holds and its links.
    var waitingByComputer: [UInt64: Int] { waitingByComputer(on: nil) }

    /// Why the last action on `key` was not done, while none is under way on it: what a control
    /// says beside itself, so a refusal inside a sheet is never only a notice behind it.
    func lastProblem(_ key: ActionKey, on host: HostID? = nil) -> String? {
        let target = host ?? shownHost ?? .local
        guard actions[key] == nil else { return nil }
        return actions.lastEnd(key).flatMap { self.text(of: $0) }.map(target.placed)
    }

    /// The action under way on `key` when it is of `kind`: the one a button of that kind shows
    /// as busy.
    func underWay(_ key: ActionKey, kind: UserAction.Kind) -> ActionUnderWay? {
        guard let action = actions[key], action.kind == kind else { return nil }
        return action
    }

    /// What holds `computer` right now, in words: the engine's operation (including one started
    /// by another client), an action this app sent, or the computer's own state.
    func computerBusyTitle(_ computer: ComputerRow) -> String {
        if let op = computer.op, let kind = projection?.operation(op)?.kind {
            return kind.workspaceBusyTitle
        }
        if let action = actions[.computer(computer.id)] {
            return action.isUnknown ? "Outcome unknown" : action.kind.progressText
        }
        return computer.state.title(computer.pauseCause)
    }
}

/// A destructive action asked for, that waits for the person to confirm it: in Jump to or the
/// menu bar's row, or in the workspace's sheet or popover. What it acts on and the history it
/// was asked in are taken when it is asked, so a confirmation is sent in that history only.
struct DestructiveConfirmation: Equatable, Identifiable {
    let kind: UserAction.Kind
    let computer: UInt64
    /// The history the list showed when it was picked.
    let history: String?
    /// The checkpoint a restore goes back to.
    var checkpoint: UInt64?

    var id: String { "\(kind.rawValue)-\(computer)-\(checkpoint ?? 0)-\(history ?? "")" }

    /// The action, for a kind that acts on the computer alone: nil for any other, which no list
    /// offers.
    var action: UserAction? {
        switch kind {
        case .stop: .stop(computer: computer)
        case .drop: .drop(computer: computer)
        case .restoreCheckpoint: checkpoint.map { .restoreCheckpoint(computer: computer, checkpoint: $0) }
        default: nil
        }
    }

    /// Sends the action confirmed, in the history it was asked in: in another, nothing is sent.
    @MainActor @discardableResult
    func send(in bridge: PresenterBridge, on host: HostID? = nil) -> Submission {
        guard let action else { return .notStarted(.otherHistory) }
        let resolved = host ?? bridge.shownHost
        guard bridge.connectionState(on: resolved).isLive else { return .notStarted(.notConnected) }
        let currentHistory = (resolved == bridge.shownHost ? bridge.projection?.history : nil)
            ?? resolved.flatMap { bridge.host($0)?.history }
        guard let currentHistory else { return .notStarted(.notConnected) }
        guard history == nil || currentHistory == history else { return .notStarted(.otherHistory) }
        do {
            return try bridge.act(action, on: host, history: history)
        } catch {
            if error.code == .historyChanged { return .notStarted(.otherHistory) }
            return .notStarted(.notConnected)
        }
    }

    /// Whether it may still be confirmed: the engine is connected, the history it was asked in
    /// is shown, the computer is there and not held, and its state still offers the action.
    @MainActor
    func holds(in bridge: PresenterBridge, on host: HostID? = nil) -> Bool {
        let resolved = host ?? bridge.shownHost
        guard action != nil, bridge.connectionState(on: resolved).isLive else { return false }
        if resolved == bridge.shownHost {
            guard bridge.projection?.history == history,
                  let row = bridge.projection?.computer(computer),
                  !bridge.computerIsHeld(computer)
            else { return false }
            switch kind {
            case .stop: return row.state.canStop
            default: return true
            }
        }
        guard let resolved,
              let hostState = bridge.host(resolved),
              hostState.history == history,
              let row = hostState.computers?.first(where: { $0.id == computer }),
              !row.state.isTransitional
        else { return false }
        switch kind {
        case .stop: return row.state.canStop
        default: return true
        }
    }
}

extension Sequence where Element == AskLineRow {
    /// How many requests each computer holds now: one that ended unanswered, or is answered,
    /// waits no more.
    var heldByComputer: [UInt64: Int] {
        reduce(into: [:]) { counts, line in
            if line.status == .held { counts[line.computer, default: 0] += 1 }
        }
    }
}
