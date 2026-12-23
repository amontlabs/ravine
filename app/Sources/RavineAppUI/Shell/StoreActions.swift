import RavineAppCore
import RavineClient

// Every view reads the actions from `RavineStore.actions`: at most one under way per `ActionKey`,
// and how the last one on each key ended. Two views of the same key show the same, and a view
// drawn again shows what the store holds. A view keeps only what was typed, a confirmation it
// asks for, and, for a form that closes once its own action is done, that action's
// `Submission`.

/// What a form shows of the action it sent, read from the store by the action's id.
enum SentAction: Equatable {
    /// The store sent nothing.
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

extension RavineStore {
    /// How the action a form sent stands: nil when it sent none, or when its end is too old to
    /// be kept.
    func sent(_ submission: Submission?) -> SentAction? {
        switch submission {
        case nil:
            return nil
        case .notStarted(let why):
            return .notStarted(why)
        case .started(let id):
            switch actions[id] {
            case nil: return nil
            case .underWay(let action): return .underWay(action)
            case .ended(let ended): return .ended(ended.end, on: host)
            }
        }
    }

    /// What a form says under its buttons of the steps it sent in order: why one was not done,
    /// or that the outcome of the one under way is not known yet.
    func text(of sequence: ActionSequence?) -> String? {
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
        case .stopped(_, .ended(let end))?: return end.text.map(host.placed)
        }
    }

    /// How many requests each computer holds for an answer now; none for a computer that holds none.
    var heldRequests: [UInt64: Int] {
        (projection?.askLines ?? []).heldByComputer
    }

    /// Checks the record of `computer`, then reads its last line's hash, which the check's result shows.
    func checkRecord(computer: UInt64) async {
        await verifyRecord(computer: computer)
        await loadRecordHead(computer: computer)
    }

    /// What waits for the owner on each computer: the requests it holds and its links.
    var waitingByComputer: [UInt64: Int] {
        (projection?.links ?? []).reduce(into: heldRequests) { $0[$1.computer, default: 0] += 1 }
    }

    /// Why the last action on `key` was not done, while none is under way on it: what a control
    /// says beside itself, so a refusal inside a sheet is never only a notice behind it.
    func lastProblem(_ key: ActionKey) -> String? {
        guard actions[key] == nil else { return nil }
        return actions.lastEnd(key).flatMap(text(of:)).map(host.placed)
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

    /// Sends the action confirmed, in the history it was asked in: in another, the store sends
    /// nothing.
    @MainActor @discardableResult
    func send(in store: RavineStore) -> Submission {
        guard let action else { return .notStarted(.otherHistory) }
        return store.submit(action, history: history)
    }

    /// Whether it may still be confirmed: the engine is connected, the history it was asked in
    /// is shown, the computer is there and not held, and its state still offers the action.
    @MainActor
    func holds(in store: RavineStore) -> Bool {
        guard action != nil, store.connectionState.isLive, store.projection?.history == history,
              let row = store.projection?.computer(computer), !store.computerIsHeld(computer)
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
