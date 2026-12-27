import RavineClient

/// Why an export did not happen.
public enum ExportFailure: Error, Equatable, Sendable {
    case engine(RavineError)
    /// The app is not following the engine now.
    case notConnected
    /// The engine has another history than the one the receipt was shown in.
    case otherHistory
    case pathNotAbsolute
    case pathGoesUp
    case folderMissing
    case fileIsLink
    /// The receipt is of a computer of a server, whose engine would write the file there.
    case onServer

    public var userMessage: String {
        switch self {
        case .engine(let e): e.code == .notAllowed ? UserText.exportNotAllowed : e.userMessage
        case .notConnected: UserText.notConnectedForAction
        case .otherHistory: UserText.otherHistory
        case .pathNotAbsolute: UserText.exportPathNotAbsolute
        case .pathGoesUp: UserText.exportPathGoesUp
        case .folderMissing: UserText.exportFolderMissing
        case .fileIsLink: UserText.exportFileIsLink
        case .onServer: UserText.exportOnServer
        }
    }
}

enum ExportPath {
    /// The path the engine writes to for a file at `path`, as `ravine_export_path` gives it. Touches the
    /// disk: call it off the main actor.
    static func resolve(_ path: String) -> Result<String, ExportFailure> {
        do { return .success(try exportPath(for: path)) } catch {
            return switch error {
            case .failed(.invalidInput, "goes_up"): .failure(.pathGoesUp)
            case .failed(.invalidInput, "no_folder"): .failure(.folderMissing)
            case .failed(.invalidInput, "is_link"): .failure(.fileIsLink)
            case .failed(.invalidInput, _): .failure(.pathNotAbsolute)
            default: .failure(.engine(error))
            }
        }
    }
}
