import Foundation

/// A named failure of `ravine_client.h`: 1 to 57 are the engine's own, 1001 to 1011 the client's.
/// 13 and 18 name nothing since protocol v2, so no number ever names two failures.
public enum RavineErrorCode: Hashable, Sendable, CaseIterable {
    case engineUnreachable
    case versionUnsupported
    case unauthenticated
    case invalidInput
    case sessionEvicted
    case numberTooLow
    case contentDiffers
    case sourceFull
    case tableFull
    case recordBehind
    case outcomeUnknown
    case notAllowed
    case diskTooSmall
    case unknownComputer
    case invalidState
    case operationUnderWay
    case computerRunning
    case invalidHost
    case duplicateSecretName
    case emptyHosts
    case unknownSecret
    case unknownCheckpoint
    case unknownLink
    case portBusy
    case expired
    case unknownPort
    case notSupportedInMvp
    case unknownReceipt
    case writeFailed
    case stateDamaged
    case logDamaged
    case driverFailed
    case changedSinceShown
    case unknownExtension
    case shippedWithRavine
    case extensionEnabled
    case manifestRefused
    case alreadyImported
    case extensionInstalled
    case extensionNotInstalled
    case unknownPanel
    case panelRefused
    case ruleIdTaken
    case sourceUnreadable
    case destinationExists
    case importTooLarge
    case sourceChanged
    case guestDiskFull
    case nothingToImport
    case invalidPort
    case serviceGranted
    case unknownService
    case onceOnly
    case portGrantOverlaps
    case unknownPortGrant

    case invalidHandle
    case handleClosed
    case invalidArgument
    case outOfMemory
    case notInitialized
    case alreadyInitialized
    case leftOpen
    case protocolViolation
    case invalidBuffer
    case socketPathTooLong
    case historyChanged

    /// A number this build does not name. Only `init(rawCode:)` makes one, so a number this
    /// build names is always its own case, never `unknown`.
    case unknown(UnknownCode)

    /// A number no case of this build names.
    public struct UnknownCode: Hashable, Sendable {
        public let rawCode: Int32

        fileprivate init(_ rawCode: Int32) {
            self.rawCode = rawCode
        }
    }

    /// Every named code, without `unknown`.
    public static var allCases: [RavineErrorCode] {
        table.map(\.code)
    }

    /// Each named code, its number in the header and its name as the engine writes it.
    static let table: [(code: RavineErrorCode, raw: Int32, name: String)] = [
        (.engineUnreachable, 1, "engine_unreachable"),
        (.versionUnsupported, 2, "version_unsupported"),
        (.unauthenticated, 3, "unauthenticated"),
        (.invalidInput, 4, "invalid_input"),
        (.sessionEvicted, 5, "session_evicted"),
        (.numberTooLow, 6, "number_too_low"),
        (.contentDiffers, 7, "content_differs"),
        (.sourceFull, 8, "source_full"),
        (.tableFull, 9, "table_full"),
        (.recordBehind, 10, "record_behind"),
        (.outcomeUnknown, 11, "outcome_unknown"),
        (.notAllowed, 12, "not_allowed"),
        (.diskTooSmall, 14, "disk_too_small"),
        (.unknownComputer, 15, "unknown_computer"),
        (.invalidState, 16, "invalid_state"),
        (.operationUnderWay, 17, "operation_under_way"),
        (.computerRunning, 19, "computer_running"),
        (.invalidHost, 20, "invalid_host"),
        (.duplicateSecretName, 21, "duplicate_secret_name"),
        (.emptyHosts, 22, "empty_hosts"),
        (.unknownSecret, 23, "unknown_secret"),
        (.unknownCheckpoint, 24, "unknown_checkpoint"),
        (.unknownLink, 25, "unknown_link"),
        (.portBusy, 26, "port_busy"),
        (.expired, 27, "expired"),
        (.unknownPort, 28, "unknown_port"),
        (.notSupportedInMvp, 29, "not_supported_in_mvp"),
        (.unknownReceipt, 30, "unknown_receipt"),
        (.writeFailed, 31, "write_failed"),
        (.stateDamaged, 32, "state_damaged"),
        (.logDamaged, 33, "log_damaged"),
        (.driverFailed, 34, "driver_failed"),
        (.changedSinceShown, 35, "changed_since_shown"),
        (.unknownExtension, 36, "unknown_extension"),
        (.shippedWithRavine, 37, "shipped_with_ravine"),
        (.extensionEnabled, 38, "extension_enabled"),
        (.manifestRefused, 39, "manifest_refused"),
        (.alreadyImported, 40, "already_imported"),
        (.extensionInstalled, 41, "extension_installed"),
        (.extensionNotInstalled, 42, "extension_not_installed"),
        (.unknownPanel, 43, "unknown_panel"),
        (.panelRefused, 44, "panel_refused"),
        (.ruleIdTaken, 45, "rule_id_taken"),
        (.sourceUnreadable, 46, "source_unreadable"),
        (.destinationExists, 47, "destination_exists"),
        (.importTooLarge, 48, "import_too_large"),
        (.sourceChanged, 49, "source_changed"),
        (.guestDiskFull, 50, "guest_disk_full"),
        (.nothingToImport, 51, "nothing_to_import"),
        (.invalidPort, 52, "invalid_port"),
        (.serviceGranted, 53, "service_granted"),
        (.unknownService, 54, "unknown_service"),
        (.onceOnly, 55, "once_only"),
        (.portGrantOverlaps, 56, "port_grant_overlaps"),
        (.unknownPortGrant, 57, "unknown_port_grant"),
        (.invalidHandle, 1001, "invalid_handle"),
        (.handleClosed, 1002, "handle_closed"),
        (.invalidArgument, 1003, "invalid_argument"),
        (.outOfMemory, 1004, "out_of_memory"),
        (.notInitialized, 1005, "not_initialized"),
        (.alreadyInitialized, 1006, "already_initialized"),
        (.leftOpen, 1007, "left_open"),
        (.protocolViolation, 1008, "protocol_violation"),
        (.invalidBuffer, 1009, "invalid_buffer"),
        (.socketPathTooLong, 1010, "socket_path_too_long"),
        (.historyChanged, 1011, "history_changed"),
    ]

    private static let byRaw: [Int32: RavineErrorCode] = Dictionary(
        uniqueKeysWithValues: table.map { ($0.raw, $0.code) })
    private static let byName: [String: RavineErrorCode] = Dictionary(
        uniqueKeysWithValues: table.map { ($0.name, $0.code) })
    private static let rawByCode: [RavineErrorCode: Int32] = Dictionary(
        uniqueKeysWithValues: table.map { ($0.code, $0.raw) })
    private static let nameByCode: [RavineErrorCode: String] = Dictionary(
        uniqueKeysWithValues: table.map { ($0.code, $0.name) })

    /// The code of a failed status. 0 is success and is no failure: it maps to `unknown(0)`.
    public init(rawCode: Int32) {
        self = Self.byRaw[rawCode] ?? .unknown(UnknownCode(rawCode))
    }

    /// The code the engine names in its JSON (`"driver_failed"`), or nil for a name it does not
    /// use.
    public init?(engineName: String) {
        guard let code = Self.byName[engineName] else { return nil }
        self = code
    }

    public var rawCode: Int32 {
        if case .unknown(let unknown) = self { return unknown.rawCode }
        return Self.rawByCode[self] ?? 0
    }

    /// The name the header and the engine give this code, without `RAVINE_`, in lower case.
    public var engineName: String? {
        Self.nameByCode[self]
    }

    /// Whether the engine or the transport named it (1 to 57), rather than the client library.
    public var isEngineCode: Bool {
        (1...57).contains(rawCode)
    }

    /// What the person reads: what happened, and what to do next.
    public var userMessage: String {
        switch self {
        case .engineUnreachable: "Ravine's engine is not running. Start it, then try again."
        case .versionUnsupported: "This app and Ravine's engine are different versions. Install the same release of both."
        case .unauthenticated: "Ravine's engine did not accept this app. Restart the engine, then try again."
        case .invalidInput: "Ravine's engine refused one of the values. Check them, then try again."
        case .sessionEvicted: "Ravine's engine closed this app's connection. Reconnect, then try again."
        case .numberTooLow: "Ravine's engine already handled a call with this number. Check the current state before trying again."
        case .contentDiffers: "Ravine's engine already handled a different call with this number. Reconnect, then try again."
        case .sourceFull: "Ravine's engine has too much to send at once. Narrow what you asked for, then try again."
        case .tableFull: "Ravine holds as many of these as it can. Remove one, then try again."
        case .recordBehind: "The record has not caught up with the engine yet. Try again in a moment."
        case .outcomeUnknown: "The connection dropped before Ravine's engine answered. Check the current state before trying again."
        case .notAllowed: "This action is not allowed from here."
        case .diskTooSmall: "There is not enough disk space. Free some space, then try again."
        case .unknownComputer: "No computer matches this ID."
        case .invalidState: "The computer cannot do this in its current state. Wait for it to settle, then try again."
        case .operationUnderWay: "Another action is still running on this computer. Wait for it to finish, then try again."
        case .computerRunning: "Stop the computer first, then try again."
        case .invalidHost: "This host name is not valid. Use a name such as api.example.com."
        case .duplicateSecretName: "A secret with this name already exists. Choose another name."
        case .emptyHosts: "A secret needs at least one allowed host. Add one, then try again."
        case .unknownSecret: "No secret matches this ID."
        case .unknownCheckpoint: "No checkpoint of this computer matches this ID."
        case .unknownLink: "No link with this ID is waiting."
        case .portBusy: "This port is already in use on your Mac. Choose another port."
        case .expired: "This link waited too long and expired. Ask for it again from the computer."
        case .unknownPort: "No open port matches this ID."
        case .notSupportedInMvp: "This version of Ravine cannot do this yet."
        case .unknownReceipt: "No receipt matches this ID."
        case .writeFailed: "Ravine could not write to disk. Check free space, then try again."
        case .stateDamaged: "Ravine's saved state could not be read. Restart the engine."
        case .logDamaged: "Ravine's log could not be read. Restart the engine."
        case .driverFailed: "Ravine could not carry out this action on the computer."
        case .changedSinceShown: "This extension changed since its grants were shown. Read what it grants again, then confirm."
        case .unknownExtension: "No extension has this ID."
        case .shippedWithRavine: "This extension ships with Ravine. It cannot be removed, and its ID cannot be used by another."
        case .extensionEnabled: "This extension is enabled on a computer, or being changed there. Disable it there first."
        case .manifestRefused: "Ravine refused this extension's manifest. Fix what it names, then import it again."
        case .alreadyImported: "An extension with this ID is already imported."
        case .extensionInstalled: "This extension is already installed on the computer. Enable it instead."
        case .extensionNotInstalled: "This extension is not installed on the computer in a state that allows this."
        case .unknownPanel: "No panel of this extension has this ID."
        case .panelRefused: "Ravine cannot show this panel: its layout is refused."
        case .ruleIdTaken: "A rule this extension brings has the ID of a rule the computer already has. Remove that rule first."
        case .sourceUnreadable: "The file or folder on your Mac cannot be read. Nothing was copied."
        case .destinationExists: "Something is already at that place in the computer. Nothing was replaced: choose another destination."
        case .importTooLarge: "There is too much to copy. An import takes at most 200,000 items and 16 GiB."
        case .sourceChanged: "A file changed on your Mac while it was copied. Nothing was placed: import again."
        case .guestDiskFull: "The computer's disk has too little room for the copy. Nothing was placed."
        case .nothingToImport: "What you chose is itself an env file or Git-ignored. Turn on Env files or Git-ignored files to send it."
        case .invalidPort: "A service needs a port from 1024 to 65535. Choose another port."
        case .serviceGranted: "This computer can already reach that port on your Mac. Revoke it first to grant it again."
        case .unknownService: "This computer is not granted that port on your Mac."
        case .onceOnly: "A call to a service on your Mac is answered once: Allow once or Deny. To decide more than one call, add a rule for the service."
        case .portGrantOverlaps: "These ports overlap a pre-grant the computer already has."
        case .unknownPortGrant: "The computer has no pre-grant of these ports. Remove the pre-grant as it is listed."
        case .invalidHandle: "This connection to Ravine's engine is not valid. Reconnect, then try again."
        case .handleClosed: "This connection to Ravine's engine is closed. Reconnect, then try again."
        case .invalidArgument: "The app passed a value Ravine cannot use. This is a bug in the app."
        case .outOfMemory: "Ravine ran out of memory. Quit other apps, then try again."
        case .notInitialized: "Ravine's client is not started. Quit and reopen the app."
        case .alreadyInitialized: "Ravine's client is already started."
        case .leftOpen: "Ravine's client closed connections that were still open."
        case .protocolViolation: "Ravine's engine sent an answer this app cannot read. Install the same release of both."
        case .invalidBuffer: "The app gave back memory Ravine did not hand out. This is a bug in the app."
        case .socketPathTooLong: "The path to Ravine's data folder is too long. Choose a shorter folder."
        case .historyChanged: "Ravine's engine started a new history. Reconnecting to read the new state."
        case .unknown(let unknown): "Ravine failed with code \(unknown.rawCode)."
        }
    }
}

/// Every way a call of the client fails.
public enum RavineError: Error, LocalizedError, Sendable, Equatable {
    /// The library returned a failed status: its code, and the short text it came with (the
    /// code's name, or what argument was wrong). The text never holds a secret's value.
    case failed(RavineErrorCode, message: String)
    /// An answer was not the JSON its call promises.
    case decodingFailed(String)
    /// An answer of a version of its form this build does not read.
    case unsupportedVersion(Int)
    /// The engine this app started runs and does not answer yet: a kind of `engineUnreachable`.
    case stillStarting

    /// The library's code, when the library returned one.
    public var code: RavineErrorCode? {
        switch self {
        case .failed(let code, _): code
        case .stillStarting: .engineUnreachable
        case .decodingFailed, .unsupportedVersion: nil
        }
    }

    public var userMessage: String {
        switch self {
        case .failed(let code, _): code.userMessage
        case .decodingFailed: "Ravine's engine sent an answer this app cannot read. Install the same release of both."
        case .unsupportedVersion(let v): "Ravine's engine answered in form \(v), which this app cannot read. Install the same release of both."
        case .stillStarting: "Ravine's engine is starting. The first start after an update can take longer."
        }
    }

    /// `userMessage`, of a read. The engine hands out no text that might show a secret's value, nor
    /// any while it does not know the value of each secret, and has one code for that and for a call
    /// that is not the person's to make.
    public var readMessage: String {
        code == .notAllowed ? "Ravine does not show this: it might show a secret's value." : userMessage
    }

    public var errorDescription: String? { userMessage }
}
