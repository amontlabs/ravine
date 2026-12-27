import AppKit
import RavineAppCore
import RavineClient

/// The words of an import's result, from `DesignCopy.Imports`. What was sent and left behind is
/// what the Mac counted; "in place" is what the computer reported.
enum ImportWording {
    /// A count with its thousands set apart by a narrow space: `1 204`.
    static func count(_ n: some BinaryInteger) -> String {
        WorkbenchFormat.number(Int(n))
    }

    static func counted(_ n: some BinaryInteger, _ one: String, _ many: String) -> String {
        "\(count(n)) \(n == 1 ? one : many)"
    }

    /// `{n}` in `text` replaced by the count.
    static func filled(_ text: String, _ n: some BinaryInteger) -> String {
        CopyTemplate.fill(text, ["n": count(n)])
    }

    /// A size in decimal units, one decimal past bytes, as the command line writes it: `38.2 MB`.
    static func size(_ bytes: UInt64) -> String {
        if bytes < 1000 { return "\(bytes) \(bytes == 1 ? "byte" : "bytes")" }
        let units = ["kB", "MB", "GB", "TB", "PB", "EB"]
        var tenths = bytes / 100
        var unit = 0
        while tenths >= 10_000, unit + 1 < units.count {
            tenths /= 1000
            unit += 1
        }
        return "\(tenths / 10).\(tenths % 10) \(units[unit])"
    }

    /// What the Mac sent: its files, folders and links, none counted zero, and their size.
    static func sent(_ s: ImportSummary) -> String {
        typealias C = DesignCopy.Imports
        let parts = [
            (UInt64(s.files), C.fileOne, C.fileMany), (UInt64(s.dirs), C.folderOne, C.folderMany),
            (UInt64(s.links), C.linkOne, C.linkMany),
        ].filter { $0.0 > 0 }.map { counted($0.0, $0.1, $0.2) }
        return "\(parts.isEmpty ? C.nothingSent : parts.joined(separator: ", ")) · \(size(s.bytes))"
    }

    struct Chip: Hashable {
        let text: String
        /// Six words or fewer, shown on hover and focus and read as the chip's hint.
        let help: String
        var warn = false
    }

    /// What the Mac left behind, each kind once, in the order the line shows them.
    static func left(_ report: ImportReport) -> [Chip] {
        typealias C = DesignCopy.Imports
        return report.left.map { item in
            switch item.kind {
            case .env: Chip(text: counted(item.count, C.leftEnvOne, C.leftEnvMany), help: C.leftEnvWhy)
            case .ignored: Chip(text: counted(item.count, C.leftIgnoredOne, C.leftIgnoredMany), help: C.leftIgnoredWhy)
            case .linksOutside: Chip(text: counted(item.count, C.leftLinksOne, C.leftLinksMany), help: C.leftLinksWhy)
            case .special: Chip(text: counted(item.count, C.leftSpecialOne, C.leftSpecialMany), help: C.leftSpecialWhy)
            case .unreadable: Chip(text: counted(item.count, C.leftUnreadableOne, C.leftUnreadableMany), help: C.leftUnreadableWhy)
            }
        }
    }

    /// What else the reader must not miss: a folder Git ignores that was sent, a folder above it that
    /// could not be opened, Git repositories sent
    /// with their whole history, credentials taken out of copied Git configs, SSH remotes rewritten or
    /// kept, and a try that was cut.
    static func notes(_ report: ImportReport) -> [Chip] {
        typealias C = DesignCopy.Imports
        var notes: [Chip] = []
        if report.ignoredFolder { notes.append(Chip(text: C.ignoredFolder, help: C.ignoredFolderWhy)) }
        if let words = report.words { notes.append(Chip(text: C.folderNotOpened, help: words, warn: true)) }
        guard let s = report.summary else { return notes }
        if s.repositories > 0 {
            notes.append(Chip(text: filled(s.repositories == 1 ? C.gitOne : C.gitMany, s.repositories), help: C.gitWhy))
        }
        if s.credentialsRemoved > 0 {
            let text = s.credentialsRemoved == 1 ? C.credentialsOne : C.credentialsMany
            notes.append(Chip(text: filled(text, s.credentialsRemoved), help: C.credentialsWhy))
        }
        if s.remotesRewritten > 0 {
            let text = s.remotesRewritten == 1 ? C.rewrittenOne : C.rewrittenMany
            notes.append(Chip(text: filled(text, s.remotesRewritten), help: C.rewrittenWhy))
        }
        let kept = report.sshRemotesKept
        if kept > 0 {
            notes.append(Chip(text: filled(kept == 1 ? C.sshKeptOne : C.sshKeptMany, kept), help: C.sshKeptWhy, warn: true))
        }
        if s.attempts > 1 { notes.append(Chip(text: filled(C.attempts, s.attempts), help: C.attemptsWhy, warn: true)) }
        return notes
    }

    /// The source as the person knows it on their Mac: their home written `~`.
    static func source(_ path: String, home: String = NSHomeDirectory()) -> String {
        guard !home.isEmpty, path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    static func dest(_ spec: ImportSpec) -> String { DesignCopy.Imports.home + spec.dest }

    /// Why nothing was placed, or that it is not known, in one sentence naming the place.
    static func failure(_ report: ImportReport, home: String = NSHomeDirectory()) -> String? {
        failure(report.outcome, spec: report.spec, home: home).map { said in report.words.map { "\(said) \($0)" } ?? said }
    }

    static func failure(_ outcome: ImportReport.Outcome, spec: ImportSpec, home: String = NSHomeDirectory()) -> String? {
        typealias C = DesignCopy.Imports
        let template: String
        switch outcome {
        case .inPlace: return nil
        case .unknown: template = C.failUnknown
        case .failed(let code):
            switch code {
            case .destinationExists: template = C.failDestinationExists
            case .sourceChanged: template = C.failSourceChanged
            case .sourceUnreadable: template = C.failSourceUnreadable
            case .importTooLarge: template = C.failTooLarge
            case .guestDiskFull: template = C.failDiskFull
            case .nothingToImport: template = C.failNothingToImport
            case .invalidState: template = C.failNotRunning
            case .driverFailed: template = C.failCopy
            default: template = C.failSetup
            }
        }
        return CopyTemplate.fill(template, ["dest": dest(spec), "source": source(spec.source, home: home)])
    }

    /// Why a typed destination is refused, under its field.
    static func destProblem(_ problem: ImportSpec.DestProblem) -> String {
        typealias C = DesignCopy.Imports
        return switch problem {
        case .empty: C.destEmpty
        case .tooLong: C.destTooLong
        case .absolute: C.destAbsolute
        case .badName: C.destBadName
        case .reserved: C.destReserved
        }
    }
}

/// Asks the person for one file or folder on their Mac.
@MainActor
enum ImportSourcePicker {
    /// The chosen item's path, its links resolved as the command line resolves them, or nil
    /// when the panel was cancelled.
    static func choose() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = true
        panel.prompt = DesignCopy.Imports.choose.replacingOccurrences(of: "…", with: "")
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.resolvingSymlinksInPath().path
    }
}

/// The identifiers of one form's controls, so the copy-in row and the import panel each have
/// their own.
struct ImportFieldIDs {
    let choose: String
    let remove: String
    let ignored: String
    let env: String
    let https: String

    static let newComputer = ImportFieldIDs(
        choose: RavineAccessibilityID.panelNewComputerCopyInChoose, remove: RavineAccessibilityID.panelNewComputerCopyInRemove,
        ignored: RavineAccessibilityID.panelNewComputerCopyInIgnored, env: RavineAccessibilityID.panelNewComputerCopyInEnv,
        https: RavineAccessibilityID.panelNewComputerCopyInHttps)
    static let importPanel = ImportFieldIDs(
        choose: RavineAccessibilityID.panelImportChoose, remove: RavineAccessibilityID.panelImportRemove,
        ignored: RavineAccessibilityID.panelImportIgnored, env: RavineAccessibilityID.panelImportEnv,
        https: RavineAccessibilityID.panelImportHttps)
}
