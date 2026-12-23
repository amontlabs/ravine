import Foundation
import RavineClient

/// What the person chose to copy from their Mac into a computer, in the New computer panel's
/// copy-in row or in the computer's import panel. Nothing is chosen at first, and every switch
/// is off: Git-ignored files and env files stay on the Mac, and SSH remotes stay as they are.
public struct ImportChoice: Hashable, Sendable {
    /// The file or folder on the Mac: an absolute path, or nil when none is chosen.
    public private(set) var source: String?
    /// Where it lands, relative to the computer's home. Follows the chosen item's name until the
    /// person types their own.
    public private(set) var dest = ""
    public private(set) var destEdited = false
    public var includeIgnored = false
    public var includeEnv = false
    public var httpsRemotes = false

    public init() {}

    /// Takes `path` as the source. The destination becomes its name unless one is typed; a
    /// destination the person emptied counts as not typed, so a new item fills it again.
    public mutating func choose(_ path: String) {
        source = path
        if !destEdited || dest.isEmpty {
            dest = ImportSpec.defaultDest(for: path)
            destEdited = false
        }
    }

    /// The destination as the person types it. Emptying it leaves it empty, so the field never
    /// refills under the cursor; the empty-destination problem shows until they type or choose.
    public mutating func setDest(_ text: String) {
        destEdited = true
        dest = text
    }

    /// Forgets the source and the typed destination; the switches stay as set.
    public mutating func clear() {
        source = nil
        dest = ""
        destEdited = false
    }

    /// Why the destination would be refused, or nil when it is taken or no source is chosen.
    public var destProblem: ImportSpec.DestProblem? {
        source == nil ? nil : ImportSpec.destProblem(dest)
    }

    /// What is sent: nil until a source is chosen and the destination is one the engine takes.
    public var spec: ImportSpec? {
        guard let source, source.hasPrefix("/"), source.utf8.count <= ImportSpec.sourceMaxBytes,
              destProblem == nil
        else { return nil }
        return ImportSpec(
            source: source, dest: dest, includeIgnored: includeIgnored, includeEnv: includeEnv,
            httpsRemotes: httpsRemotes)
    }
}

/// Where a computer's latest import is, as the events of this history told it.
public enum ImportStatus: Hashable, Sendable {
    /// Operation `op` copies into the computer.
    case copying(op: UInt64)
    /// It ended: what the Mac sent and left behind, or why nothing was placed.
    case ended(FilesImported)
    /// The operation is gone and no end was told (a resync or reconnect skipped its events), so
    /// whether the copy is in place is not known.
    case unseen

    public var ended: FilesImported? {
        if case .ended(let e) = self { return e }
        return nil
    }
}

/// Where a setup with a copy-in is, step by step: the setup, then the start, then the copy.
public enum CopyInPhase: Hashable, Sendable {
    case settingUp
    case starting
    case copying
    case ended(FilesImported)
    /// The copy's operation is gone with no end told: the chain is over, its result not known.
    case unseen

    /// Whether the chain is over, whatever its result.
    public var isOver: Bool {
        switch self {
        case .ended, .unseen: true
        default: false
        }
    }

    /// The phase for computer `computer` once its setup was accepted: the import's end when
    /// one was told, the copy while an import holds it, the start while one runs, and the setup
    /// otherwise.
    public static func of(computer: UInt64, in projection: RavineProjection?, imports: [UInt64: ImportStatus]) -> CopyInPhase {
        switch imports[computer] {
        case .ended(let e)?: return .ended(e)
        case .unseen?: return .unseen
        case .copying?: return .copying
        case nil: break
        }
        guard let row = projection?.computer(computer) else { return .settingUp }
        let kind = row.op.flatMap { op in projection?.operations.first { $0.id == op }?.kind }
        switch kind {
        case .importFiles?: return .copying
        case .start?: return .starting
        default: return row.state == .starting ? .starting : .settingUp
        }
    }

    /// How many steps the chain has: the setup, the start and the copy.
    public static let steps = 3

    /// The step under way, from 1; the last once it ended.
    public var step: Int {
        switch self {
        case .settingUp: 1
        case .starting: 2
        case .copying, .ended, .unseen: 3
        }
    }

    /// The words shown beside the spinner while the chain runs; nil once it ended.
    public var progressText: String? {
        switch self {
        case .settingUp: UserAction.Kind.setUpComputer.progressText
        case .starting: UserAction.Kind.start.progressText
        case .copying: UserAction.Kind.importFiles.progressText
        case .ended, .unseen: nil
        }
    }
}

/// Whether the import panel has done its work: the import it sent was accepted and the
/// computer shows it under way, ended or unseen. An import quick enough to start and end in
/// one batch shows no copying step, so any status counts.
public func importPanelCloses(status: ImportStatus?, sent: Bool) -> Bool {
    sent && status != nil
}

/// One import's result as facts to show: what the Mac counted it sent and left behind, and
/// whether the computer reports the copy in place.
public struct ImportReport: Hashable, Sendable {
    public enum Outcome: Hashable, Sendable {
        /// The computer reports the copy in place.
        case inPlace
        /// Nothing was placed, for this reason.
        case failed(RavineErrorCode)
        /// Whether the copy is in place is not known: the try was cut and gave up.
        case unknown
    }

    /// A kind of file the Mac kept, with how many.
    public enum Left: String, Hashable, Sendable, CaseIterable {
        case env, ignored, linksOutside, special, unreadable
    }

    public let outcome: Outcome
    public let spec: ImportSpec
    public let summary: ImportSummary?
    /// Git ignores the folder that was copied.
    public let ignoredFolder: Bool
    /// Why the import stopped over a file of the Mac, or what it went on without.
    public let words: String?

    public init(_ e: FilesImported) {
        spec = e.spec
        summary = e.summary
        ignoredFolder = e.ignoredFolder
        words = switch e.outcome {
        // A copy that ended any other way says all of it in its code.
        case .done, .failed(.sourceUnreadable): e.words
        case .failed: nil
        }
        switch e.outcome {
        case .done: outcome = .inPlace
        case .failed(.outcomeUnknown): outcome = .unknown
        case .failed(let code): outcome = .failed(code)
        }
    }

    /// The kinds the Mac left behind, in the order they are shown, none counted zero.
    public var left: [(kind: Left, count: UInt32)] {
        guard let s = summary else { return [] }
        let all: [(Left, UInt32)] = [
            (.env, s.skippedEnv), (.ignored, s.skippedIgnored), (.linksOutside, s.skippedLinksOutside),
            (.special, s.skippedSpecial), (.unreadable, s.skippedUnreadable),
        ]
        return all.filter { $0.1 > 0 }.map { (kind: $0.0, count: $0.1) }
    }

    /// Git repositories sent: each came with its whole history.
    public var repositories: UInt16 { summary?.repositories ?? 0 }

    /// SSH remotes the copy kept as SSH: the computer holds no key for them.
    public var sshRemotesKept: UInt16 {
        guard let s = summary, s.sshRemotes > s.remotesRewritten else { return 0 }
        return s.sshRemotes - s.remotesRewritten
    }
}
