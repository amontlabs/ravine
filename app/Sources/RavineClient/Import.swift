import Foundation

/// What to copy from your Mac into a computer, once (`files-imported-from-your-mac`): at setup,
/// as its copy-in, or later, as an import. Nothing stays shared after the copy.
public struct ImportSpec: Hashable, Sendable, Decodable {
    /// The file or folder on your Mac: an absolute path.
    public let source: String
    /// Where it lands in the computer, relative to its user's home: `app`, `work/app`.
    public let dest: String
    /// Send Git-ignored files too.
    public let includeIgnored: Bool
    /// Send env files too: `.env`, `.env.*` and `.envrc`.
    public let includeEnv: Bool
    /// Rewrite SSH Git remotes to HTTPS in the copy.
    public let httpsRemotes: Bool

    public init(source: String, dest: String, includeIgnored: Bool = false, includeEnv: Bool = false, httpsRemotes: Bool = false) {
        self.source = source
        self.dest = dest
        self.includeIgnored = includeIgnored
        self.includeEnv = includeEnv
        self.httpsRemotes = httpsRemotes
    }

    /// The most bytes the engine takes for each path (`api.Path`, `api.GuestPath`).
    public static let sourceMaxBytes = 1024
    public static let destMaxBytes = 255

    /// Why the engine would refuse `dest` with `invalid_input`, or nil when it takes it. The
    /// engine's rule (`api.GuestPath`): one or more names separated by `/`, none empty, `.` or
    /// `..`, none starting with `-`, no control byte, at most 255 bytes, and not under
    /// `.ravine`, the import's own working folder.
    public static func destProblem(_ dest: String) -> DestProblem? {
        if dest.isEmpty { return .empty }
        if dest.utf8.count > destMaxBytes { return .tooLong }
        if dest.hasPrefix("/") { return .absolute }
        if dest.utf8.contains(where: { $0 < 0x20 || $0 == 0x7f }) { return .badName }
        let names = dest.split(separator: "/", omittingEmptySubsequences: false)
        for name in names {
            if name.isEmpty || name == "." || name == ".." || name.hasPrefix("-") { return .badName }
        }
        if names.first == ".ravine" { return .reserved }
        return nil
    }

    /// Why a destination is refused before it is sent.
    public enum DestProblem: Hashable, Sendable {
        case empty, tooLong, absolute, badName, reserved
    }

    /// The destination for `source` when none is typed: the last name of the path, which is
    /// where the chosen item lands in the computer's home.
    public static func defaultDest(for source: String) -> String {
        let name = (source as NSString).lastPathComponent
        return name == "/" ? "" : name
    }
}

/// What an import sent from your Mac and what it left there, counted by the walk of the source:
/// facts of the Mac. Carried on every end of an import whose walk ran: done, failed, or not known.
public struct ImportSummary: Hashable, Sendable, Decodable {
    public let files: UInt32
    public let dirs: UInt32
    public let links: UInt32
    public let bytes: UInt64
    public let skippedIgnored: UInt32
    public let skippedEnv: UInt32
    /// Links whose target is outside what was copied: their text never leaves your Mac.
    public let skippedLinksOutside: UInt32
    /// Pipes, sockets, devices, and folders on another disk.
    public let skippedSpecial: UInt32
    public let skippedUnreadable: UInt32
    /// Git repositories sent: `.git` folders, and `.git` files of worktrees and submodules. Each
    /// comes with its whole history.
    public let repositories: UInt16
    /// Git remotes that use SSH, in the repositories copied.
    public let sshRemotes: UInt16
    /// Of those, the ones rewritten to HTTPS in the copy.
    public let remotesRewritten: UInt16
    /// Credentials taken out of the Git configs copied.
    public let credentialsRemoved: UInt16
    /// How many times the Mac started to send this import: more than one when a try was cut.
    public let attempts: UInt8

    public init(
        files: UInt32, dirs: UInt32, links: UInt32, bytes: UInt64,
        skippedIgnored: UInt32 = 0, skippedEnv: UInt32 = 0, skippedLinksOutside: UInt32 = 0,
        skippedSpecial: UInt32 = 0, skippedUnreadable: UInt32 = 0, repositories: UInt16 = 0,
        sshRemotes: UInt16 = 0, remotesRewritten: UInt16 = 0, credentialsRemoved: UInt16 = 0, attempts: UInt8 = 1
    ) {
        self.files = files
        self.dirs = dirs
        self.links = links
        self.bytes = bytes
        self.skippedIgnored = skippedIgnored
        self.skippedEnv = skippedEnv
        self.skippedLinksOutside = skippedLinksOutside
        self.skippedSpecial = skippedSpecial
        self.skippedUnreadable = skippedUnreadable
        self.repositories = repositories
        self.sshRemotes = sshRemotes
        self.remotesRewritten = remotesRewritten
        self.credentialsRemoved = credentialsRemoved
        self.attempts = attempts
    }
}

/// The record's line of one import: a fact written by the engine, outside the computer. The
/// `files_imported` event tells it just before the import's operation ends.
public struct FilesImported: Hashable, Sendable, Decodable {
    public let computer: UInt64
    public let op: UInt64
    public let spec: ImportSpec
    public let outcome: OperationOutcome
    /// What your Mac sent and left behind; nil when no walk ran.
    public let summary: ImportSummary?
    /// Whether Git ignores the folder that was copied: it was sent because it was chosen. The
    /// library says it beside the events (`FollowResult.decodeEvents`), and only of an engine on
    /// this Mac.
    public internal(set) var ignoredFolder = false
    /// Which file of your Mac stopped the import, or which folder it went on without, and why. Said as
    /// `ignoredFolder` is, and nil when the engine kept nothing.
    public internal(set) var words: String?

    private enum CodingKeys: String, CodingKey { case computer, op, spec, outcome, summary }

    public init(
        computer: UInt64, op: UInt64, spec: ImportSpec, outcome: OperationOutcome, summary: ImportSummary?, ignoredFolder: Bool = false,
        words: String? = nil
    ) {
        self.computer = computer
        self.op = op
        self.spec = spec
        self.outcome = outcome
        self.summary = summary
        self.ignoredFolder = ignoredFolder
        self.words = words
    }
}
