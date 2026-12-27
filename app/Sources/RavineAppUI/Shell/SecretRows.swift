import Foundation
import RavineAppCore
import RavineClient

/// What the Secrets panel shows inline, one at a time: nothing, the form to add a secret, or the
/// confirmation of one secret's delete. Opening one closes the other.
enum SecretsInlineMode: Equatable {
    case none
    case adding
    case confirmingDelete(UInt64)

    /// What Escape did, as the trace names it.
    enum EscapeStep: String {
        case cancelDelete, cancelAdd, close
    }

    var isAdding: Bool { self == .adding }

    /// The secret whose delete waits for a confirmation.
    var confirmingDelete: UInt64? {
        if case .confirmingDelete(let id) = self { return id }
        return nil
    }

    mutating func closeAdd() {
        if isAdding { self = .none }
    }

    mutating func toggleDelete(_ id: UInt64) {
        self = confirmingDelete == id ? .none : .confirmingDelete(id)
    }

    /// Closes what is open; with nothing open, Escape closes the panel.
    mutating func escape() -> EscapeStep {
        switch self {
        case .confirmingDelete:
            self = .none
            return .cancelDelete
        case .adding:
            self = .none
            return .cancelAdd
        case .none:
            return .close
        }
    }

    /// A confirmation goes with its secret.
    mutating func keepOnly(secrets: Set<UInt64>) {
        if let id = confirmingDelete, !secrets.contains(id) { self = .none }
    }

    /// A confirmation asked in another history is for a secret that may no longer be the same.
    mutating func historyChanged() {
        if confirmingDelete != nil { self = .none }
    }
}

struct SecretDockPendingRow: Equatable, Identifiable {
    let id: ActionID
    let progress: String
    let subject: String

    init?(
        action: ActionUnderWay, secretName: (UInt64) -> String?, computerName: (UInt64) -> String?
    ) {
        id = action.id
        switch action.intent {
        case .addSecret(let name, _):
            progress = action.isUnknown ? "Outcome unknown" : DesignCopy.Progress.addSecret
            subject = name
        case .deleteSecret(let secret):
            progress = action.isUnknown ? "Outcome unknown" : DesignCopy.Progress.deleteSecret
            subject = secretName(secret) ?? "#\(secret)"
        case .attachSecret(let secret, let envVar):
            guard case .attachment(_, let computer) = action.key else { return nil }
            progress = action.isUnknown ? "Outcome unknown" : DesignCopy.Progress.attach
            subject = "\(secretName(secret) ?? "#\(secret)") · \(computerName(computer) ?? "#\(computer)") · \(envVar)"
        case .detachSecret(let secret):
            guard case .attachment(_, let computer) = action.key else { return nil }
            progress = action.isUnknown ? "Outcome unknown" : DesignCopy.Progress.detach
            subject = "\(secretName(secret) ?? "#\(secret)") · \(computerName(computer) ?? "#\(computer)")"
        default:
            return nil
        }
    }
}
