import RavineClient

/// Why the app is reading the whole state again.
public enum ResyncReason: Hashable, Sendable, CaseIterable {
    /// `follow` answered `RAVINE_FOLLOW_RESYNC`: the engine was rebuilt, or events could not be
    /// handed out.
    case followResync
    /// The engine closed this app's session.
    case sessionEvicted
    /// Events came for another history than the one shown.
    case historyMismatch
    /// Events did not directly follow the last one shown.
    case gap
    /// A call's outcome is unknown: the state may have changed without an event reaching the app.
    case outcomeUnknown
    /// The connection was made again after it dropped.
    case reconnected

    public var userMessage: String {
        switch self {
        case .followResync: "Ravine's engine has new state for this app. Reading it again."
        case .sessionEvicted: "Ravine's engine closed this app's connection. Reconnecting."
        case .historyMismatch: "Ravine's engine started a new history. Reading it again."
        case .gap: "Some events did not reach this app. Reading the state again."
        case .outcomeUnknown: "An action's outcome is unknown. Reading the state again."
        case .reconnected: "Connected to Ravine's engine again. Reading the state again."
        }
    }
}

/// Where the app's connection to the engine stands.
public enum ConnectionState: Equatable, Sendable {
    /// No connection; the app tries again on its own. `lastError` is why the last one ended.
    case disconnected(lastError: RavineError?)
    /// Connected, reading the whole state for the first time.
    case syncing
    /// Following the engine: what is shown is the engine's state.
    case live
    /// Connected, reading the whole state again.
    case resyncing(reason: ResyncReason)

    public var isLive: Bool { self == .live }

    /// Whether the app holds a connection, live or reading the state. Disconnected, nothing is
    /// being read, so nothing should turn as if it were.
    public var isConnected: Bool {
        if case .disconnected = self { return false }
        return true
    }

    public var userMessage: String {
        switch self {
        case .disconnected(let error): error?.userMessage ?? UserText.notConnected
        case .syncing: "Reading Ravine's state."
        case .live: "Connected to Ravine's engine."
        case .resyncing(let reason): reason.userMessage
        }
    }
}

/// The texts of the store that are not an engine's failure, in one place so that
/// `TerminologyTests` reads them all.
public enum UserText {
    public static let notConnected = "Ravine's engine is not connected. The app connects again on its own."
    public static let notConnectedForAction = "Ravine's engine is not connected. Try again once the app is connected."
    public static let otherHistory = "Ravine's engine started a new history since this was shown. Nothing was changed."
    public static let connectionReplacedForAction = "The connection changed before this action was sent. Nothing was changed."
    /// An action ended without the app knowing whether the engine carried it out.
    public static let unknownActionOutcome = "The app could not tell whether this was done. The state shown is the engine's."
    /// The link is gone once approved, and the program that asked still waits.
    public static func linkNotOpened(in computer: String?) -> String {
        "The sign-in page did not open in your browser. Start the sign-in again in \(computer ?? "the computer")."
    }
    /// An answer given on an ask that changed since it was read.
    public static let askChanged = "The ask changed since you read it: read it again and answer."
    public static let askAnsweredOrBusy = "This request is already answered, or its computer is busy."
    public static let askWaitsForAnswer = "This request still waits for your answer, or its computer is being dropped."
    /// Why a call about a secret, a port or an extension was refused while something else is under way.
    public static let secretBusy = "The secret is being attached, detached or deleted. Wait until that ends."
    public static let secretOrComputerBusy =
        "The secret is being attached, detached or deleted, or the computer is busy. Wait until that ends."
    public static let portBusy = "The port is being opened or closed, or its computer is busy. Wait until that ends."
    /// A sign-in needs the very port its page answers on, so another one is no way out.
    public static func signInPortBusy(_ port: UInt16?) -> String {
        "\(port.map { "Port \($0)" } ?? "The port of this sign-in") is in use on your Mac. "
            + "Close the program that uses it, or paste the address the browser ends on."
    }
    public static let extensionAlreadyEnabled = "This extension is already enabled on this computer."
    /// `a`, `a and b`, `a, b and c`.
    static func listed(_ names: [String]) -> String {
        names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
    /// Recipes a Ravine before this one registered. The command says for each how it is registered again.
    public static func recipesOfEarlierRavine(_ names: [String]) -> String {
        names.count == 1
            ? "\(listed(names)) was registered by an earlier Ravine. Its text is kept: "
                + "run ravine recipe list in Terminal to see how to register it again."
            : "\(listed(names)) were registered by an earlier Ravine. Their text is kept: "
                + "run ravine recipe list in Terminal to see how to register them again."
    }
    /// The engine no longer has the values of the secrets `names`, as after a move to a new Mac.
    public static func secretValueLost(_ names: [String]) -> String {
        "Ravine no longer has the value of \(listed(names)). "
            + (names.count == 1 ? "Delete it and add it again." : "Delete them and add them again.")
    }
    /// A secret's value is already on its way with another secret.
    public static let secretValueInUse = "This value is already being sent with another secret. Nothing was changed."
    /// An export the engine does not write: where to, or what is in it.
    public static let exportNotAllowed =
        "Ravine does not write this: the place is in its own data or behind a link, or the text might show a secret's value."
    /// Why a secret could not be attached, found before anything was sent.
    public static let attachUnknownSecret = "This secret no longer exists. Nothing was changed."
    public static let attachUnknownComputer = "This computer no longer exists. Nothing was changed."
    public static let attachComputerBusy = "This computer is being set up or dropped. Nothing was changed."
    public static let attachAlreadyAttached = "This secret is already attached to this computer. Nothing was changed."
    public static let attachInvalidEnvVar =
        "Name the variable with capital letters, digits and _, not starting with a digit. Nothing was changed."
    public static let attachEnvVarTaken = "Another secret on this computer uses this variable. Nothing was changed."
    public static let attachSecretChangeUnderWay =
        "A secret is still being attached, detached or deleted. Wait for it to finish, then try again. Nothing was changed."
    public static let attachComputerFull =
        "This computer has as many secrets as it can hold. Detach one, then try again. Nothing was changed."
    public static let attachAttachmentsFull =
        "Ravine holds as many attached secrets as it can. Detach one, then try again. Nothing was changed."
    public static let attachOperationsFull =
        "Ravine is busy with as many changes as it can hold. Wait for one to finish, then try again. Nothing was changed."
    public static let exportWritten = "Receipt exported."
    public static let exportCopied = "Receipt copied."
    public static let exportPathNotAbsolute = "Choose a full path for the export, starting with /."
    public static let exportPathGoesUp = "Choose a path for the export without \"..\" in it."
    public static let exportFolderMissing = "The folder for the export does not exist. Choose another one."
    public static let exportFileIsLink = "The export would be written through a link. Choose another file name."

    public static let exportOnServer = "Only for computers on this Mac."

    /// A secret was added or attached: what the computer sees in its place.
    public static func placeholderReady(name: String?) -> String {
        if let name {
            return "Secret \(name) is ready. A computer sees only its placeholder, never its value."
        }
        return "The secret is ready. A computer sees only its placeholder, never its value."
    }

    /// Why a computer is paused that nobody asked to pause, in the words the state's own are made with.
    public static func why(_ cause: PauseCause) -> String {
        switch cause {
        case .diskFull: "disk full"
        case .diskFailed: "disk error"
        }
    }

    /// A computer paused by itself, for the disk of the machine that runs it. Nothing frees the disk
    /// or resumes it but the person.
    public static func paused(_ computer: String, for cause: PauseCause, on host: HostID) -> String {
        let disk = host.isRemote ? "the disk of \(host.displayName)" : "this Mac's disk"
        switch cause {
        case .diskFull: return "\(computer) was paused: \(disk) was full. Resume it once there is room."
        case .diskFailed: return "\(computer) was paused: \(disk) gave an error. Resume it to try again."
        }
    }

    /// Making a computer from a recipe failed for `why`, as `ravine` said it. The computer may be there, with
    /// less than its recipe has.
    public static func recipeFailed(_ computer: String, from recipe: String, _ why: String) -> String {
        "Making \(computer) from \(recipe) failed. \(why)"
    }

    public static func outcomeUnknown(_ error: RavineError) -> String {
        "\(error.userMessage) The app is reading the current state again."
    }

    public static func operationFailed(_ code: RavineErrorCode) -> String {
        code.userMessage
    }

    /// Every fixed text above, with a sample of each one that takes a value.
    public static var all: [String] {
        [
            notConnected, notConnectedForAction, otherHistory, connectionReplacedForAction, unknownActionOutcome,
            askChanged, askAnsweredOrBusy, askWaitsForAnswer, secretBusy, secretOrComputerBusy, portBusy, signInPortBusy(1455), signInPortBusy(nil),
            extensionAlreadyEnabled,
            secretValueInUse, secretValueLost(["github"]), secretValueLost(["github", "stripe"]),
            recipesOfEarlierRavine(["dev"]), recipesOfEarlierRavine(["dev", "api"]),
            attachUnknownSecret, attachUnknownComputer, attachComputerBusy, attachAlreadyAttached, attachInvalidEnvVar,
            attachEnvVarTaken, attachSecretChangeUnderWay, attachComputerFull, attachAttachmentsFull, attachOperationsFull,
            exportWritten, exportCopied, exportNotAllowed,
            exportPathNotAbsolute, exportPathGoesUp, exportFolderMissing, exportFileIsLink, exportOnServer,
            placeholderReady(name: "github"), placeholderReady(name: nil),
            why(.diskFull), why(.diskFailed),
            paused("web", for: .diskFull, on: .local), paused("web", for: .diskFailed, on: .local),
            recipeFailed("web", from: "dev", "The recipe's disk was not built."),
            outcomeUnknown(.failed(.outcomeUnknown, message: "outcome_unknown")),
        ]
    }
}

/// A short notice at the edge of the window.
public struct ToastItem: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case info
        case success
        case warning
        case error
    }

    /// A text the person can copy from the notice, such as a secret's placeholder. Never a
    /// secret's value.
    public struct CopyableDetail: Hashable, Sendable {
        public let title: String
        public let text: String
    }

    /// What a notice is about, when it stands for something that still holds: a newer one about the
    /// same thing takes its place, and it goes once the thing is over.
    public enum Subject: Hashable, Sendable {
        /// A computer paused for its disk. The notice offers to resume it.
        case paused(computer: UInt64)
    }

    public let id: UInt64
    public let kind: Kind
    public let message: String
    public let detail: CopyableDetail?
    public let about: Subject?
}

/// The notices shown, newest last, at most `capacity`. For a new one the oldest that only says what
/// happened goes; one that stands for something that still holds goes when there is no other.
public struct ToastQueue: Equatable, Sendable {
    public static let capacity = 5

    public private(set) var items: [ToastItem] = []
    private var nextId: UInt64 = 1

    public init() {}

    @discardableResult
    public mutating func push(
        _ kind: ToastItem.Kind, _ message: String, detail: ToastItem.CopyableDetail? = nil, about: ToastItem.Subject? = nil
    ) -> UInt64 {
        let id = nextId
        nextId += 1
        if let about { items.removeAll { $0.about == about } }
        items.append(ToastItem(id: id, kind: kind, message: message, detail: detail, about: about))
        if items.count > Self.capacity {
            items.remove(at: items.dropLast().firstIndex { $0.about == nil } ?? 0)
        }
        return id
    }

    public mutating func dismiss(_ id: UInt64) {
        items.removeAll { $0.id == id }
    }

    /// Takes away each notice about something that `holds` says is over.
    mutating func keep(_ holds: (ToastItem.Subject) -> Bool) {
        guard items.contains(where: { $0.about.map(holds) == false }) else { return }
        items.removeAll { $0.about.map(holds) == false }
    }
}
