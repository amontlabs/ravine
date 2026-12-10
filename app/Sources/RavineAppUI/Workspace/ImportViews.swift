import AppKit
import RavineAppCore
import RavineClient
import SwiftUI

// Files imported from your Mac (`files-imported-from-your-mac`): the copy-in row of the New
// computer panel, the import panel of a computer's More menu, and the one-line result of an
// import, as `design/workbench/index.html` draws them (scenario 10).

/// The words of an import's result, from `DesignCopy.Imports`. What was sent and left behind is
/// what the Mac counted; "in place" is what the computer reported.
enum ImportWording {
    /// A count with its thousands separated: `1,204`.
    static func count(_ n: some BinaryInteger) -> String {
        WorkbenchFormat.number(Int(n))
    }

    static func counted(_ n: some BinaryInteger, _ one: String, _ many: String) -> String {
        "\(count(n)) \(n == 1 ? one : many)"
    }

    /// `{n}` in `text` replaced by the count.
    static func filled(_ text: String, _ n: some BinaryInteger) -> String {
        text.replacingOccurrences(of: "{n}", with: count(n))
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

    /// What else the reader must not miss: Git repositories sent with their whole history, credentials
    /// taken out of copied Git configs, SSH remotes rewritten or kept, and a try that was cut.
    static func notes(_ report: ImportReport) -> [Chip] {
        typealias C = DesignCopy.Imports
        guard let s = report.summary else { return [] }
        var notes: [Chip] = []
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
        return template
            .replacingOccurrences(of: "{dest}", with: dest(spec))
            .replacingOccurrences(of: "{source}", with: source(spec.source, home: home))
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

/// A path cut in its middle: the start gives way first, and its last name always shows.
struct MiddleTruncatedPath: View {
    let path: String

    var body: some View {
        Text(verbatim: path)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(path)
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

/// The chosen source with its choose button, as `.imp .src` in the workbench: the path cut in
/// the middle and a remove mark, or a muted line saying what to choose.
struct ImportSourceRow: View {
    @Binding var choice: ImportChoice
    let ids: ImportFieldIDs
    var label: String?

    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 6) {
            if let label { ImportFieldLabel(text: label) }
            HStack(spacing: 6) {
                if let source = choice.source {
                    MiddleTruncatedPath(path: ImportWording.source(source))
                        .font(.ravineMono(Metrics.controlTextSize(compact: false)))
                        .foregroundStyle(palette.ink)
                    Spacer(minLength: 4)
                    if isEnabled {
                        Button { choice.clear() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.ink3)
                        .help(DesignCopy.Imports.removeWhy)
                        .accessibilityLabel(DesignCopy.Imports.remove)
                        .accessibilityIdentifier(ids.remove)
                    }
                } else {
                    Text(DesignCopy.Imports.chooseWhy)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 4)
            .frame(height: 26)
            .frame(maxWidth: .infinity)
            .background {
                MachinedBackground(fill: palette.e0, layers: palette.shadow(.recess), radius: Metrics.Radius.control)
            }
            ActionButton(title: choice.source == nil ? DesignCopy.Imports.choose : DesignCopy.Imports.change) {
                if let path = ImportSourcePicker.choose() { choice.choose(path) }
            }
            .help(DesignCopy.Imports.chooseWhy)
            .accessibilityIdentifier(ids.choose)
        }
    }
}

/// The three switches of an import, all off at first, as `.imp .opts` in the workbench.
struct ImportOptionSwitches: View {
    @Binding var choice: ImportChoice
    let ids: ImportFieldIDs

    var body: some View {
        typealias C = DesignCopy.Imports
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 14) {
                ImportOptionSwitch(isOn: $choice.includeIgnored, title: C.ignored, help: C.ignoredWhy, id: ids.ignored)
                ImportOptionSwitch(isOn: $choice.includeEnv, title: C.env, help: C.envWhy, id: ids.env)
            }
            ImportOptionSwitch(isOn: $choice.httpsRemotes, title: C.https, help: C.httpsWhy, id: ids.https)
        }
    }
}

private struct ImportOptionSwitch: View {
    @Binding var isOn: Bool
    let title: String
    let help: String
    let id: String

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 7) {
            BoundarySwitch(isOn: isOn, help: help, label: title) { isOn.toggle() }
                .accessibilityIdentifier(id)
            Text(title)
                .font(.ravine(.small))
                .foregroundStyle(isOn ? palette.ink : palette.ink2)
                .lineLimit(1)
                .accessibilityHidden(true)
                .onTapGesture { isOn.toggle() }
        }
        .frame(height: 24)
        .help(help)
    }
}

struct ImportFieldLabel: View {
    let text: String
    @Environment(\.palette) private var palette

    var body: some View {
        Text(text)
            .font(.ravine(.small))
            .foregroundStyle(palette.ink3)
            .frame(width: 34, alignment: .leading)
    }
}

/// The import panel of a computer's More menu: what to copy, where it lands in the computer's
/// home, and the three switches. It closes once the import is sent; the computer's import line
/// then shows the copy and its result.
struct ImportPanel: View {
    let store: RavineStore
    let computer: ComputerRow
    let history: String?
    let onClose: @MainActor () -> Void

    @State private var choice = ImportChoice()
    @State private var mine: Submission?
    @FocusState private var destFocused: Bool
    @Environment(\.palette) private var palette

    private var canImport: Bool {
        choice.spec != nil && computer.state == .running && computer.op == nil && store.connectionState.isLive
            && store.projection?.history == history && store.sent(mine)?.isBusy != true
    }

    var body: some View {
        typealias C = DesignCopy.Imports
        let sent = store.sent(mine)
        return VStack(alignment: .leading, spacing: 6) {
            Text("\(C.title) · \(computer.name)")
                .font(RavineFonts.font(size: 10, weight: .medium))
                .textCase(.uppercase)
                .tracking(0.9)
                .foregroundStyle(palette.ink3)
                .padding(.bottom, 4)
            ImportSourceRow(choice: $choice, ids: .importPanel, label: C.from)
            HStack(spacing: 6) {
                ImportFieldLabel(text: C.to)
                HStack(spacing: 0) {
                    Text(C.home).foregroundStyle(palette.ink3)
                    TextField("", text: Binding(get: { choice.dest }, set: { choice.setDest($0) }))
                        .textFieldStyle(.plain)
                        .foregroundStyle(palette.ink)
                        .focused($destFocused)
                        .onSubmit(submit)
                        .accessibilityLabel(C.to)
                        .accessibilityIdentifier(RavineAccessibilityID.panelImportDestField)
                }
                .font(.ravineMono(Metrics.controlTextSize(compact: false)))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background {
                    MachinedBackground(fill: palette.e0, layers: palette.shadow(.recess), radius: Metrics.Radius.control)
                }
                .overlay {
                    if destFocused {
                        RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                            .strokeBorder(palette.clay, lineWidth: 1.5)
                    }
                }
                .disabled(choice.source == nil)
            }
            if let problem = choice.destProblem {
                Text(ImportWording.destProblem(problem))
                    .font(.ravine(.caption))
                    .foregroundStyle(palette.carmine)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let text = sent?.text, sent?.isBusy != true {
                Text(text)
                    .font(.ravine(.caption))
                    .foregroundStyle(palette.carmine)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ImportOptionSwitches(choice: $choice, ids: .importPanel)
            HStack {
                Spacer(minLength: 0)
                ActionButton(title: C.submit, role: .primary, isBusy: sent?.isBusy == true, action: submit)
                    .disabled(!canImport)
                    .accessibilityIdentifier(RavineAccessibilityID.panelImportSubmit)
            }
            .padding(.top, 4)
        }
        .padding(12)
        .frame(width: 380, alignment: .leading)
        .background(palette.e3)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.panelImport)
        .onChange(of: store.importsByComputer[computer.id]) { _, status in
            // Under way or already ended: the computer's import line shows the rest.
            if importPanelCloses(status: status, sent: store.sent(mine) != nil) { onClose() }
        }
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
    }

    private func submit() {
        guard canImport, let spec = choice.spec else { return }
        mine.record(store.submit(.importFiles(computer: computer.id, spec: spec), history: history))
    }
}

/// A computer's latest import in one line under its spine, as `.impline` in the workbench: the
/// copy under way, what the Mac sent and left behind once the computer reports it in place, or
/// why nothing was placed.
struct ImportResultLine: View {
    let status: ImportStatus
    let onHide: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            switch status {
            case .copying:
                BusySpinner(size: 11, color: palette.ink2)
                Text(DesignCopy.Imports.copying)
                    .lineLimit(1)
                    .foregroundStyle(palette.ink2)
                Spacer(minLength: 0)
            case .ended(let e):
                ended(ImportReport(e))
            case .unseen:
                Text(verbatim: "?")
                    .font(.ravineMono(.small, weight: .semibold))
                    .foregroundStyle(palette.amber)
                    .frame(width: 14)
                    .accessibilityHidden(true)
                Text(DesignCopy.Imports.unseen)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(DesignCopy.Imports.unseen)
                Spacer(minLength: 0)
                hide
            }
        }
        .font(.ravine(.small))
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(height: 32)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.e1)
        .overlay(alignment: .bottom) { Hairline() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.importLine)
    }

    @ViewBuilder
    private func ended(_ report: ImportReport) -> some View {
        if let failure = ImportWording.failure(report.outcome, spec: report.spec) {
            if case .unknown = report.outcome {
                Text(verbatim: "?")
                    .font(.ravineMono(.small, weight: .semibold))
                    .foregroundStyle(palette.amber)
                    .frame(width: 14)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.carmine)
                    .accessibilityHidden(true)
            }
            Text(failure)
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(failure)
            Spacer(minLength: 0)
            hide
        } else {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.emerald)
                .accessibilityHidden(true)
            Text(verbatim: ImportWording.dest(report.spec))
                .font(.ravineMono(Metrics.controlTextSize(compact: false)))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            Text(DesignCopy.Imports.inPlace)
                .foregroundStyle(palette.ink2)
                .underline(pattern: .dot, color: palette.ink3)
                .help(DesignCopy.Imports.inPlaceWhy)
                .fixedSize()
            if let s = report.summary {
                dot
                Text(ImportWording.sent(s))
                    .foregroundStyle(palette.ink2)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(DesignCopy.Imports.sentWhy)
            }
            let left = ImportWording.left(report)
            if !left.isEmpty {
                dot
                Text(DesignCopy.Imports.leftOnMac)
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
                    .fixedSize()
                ForEach(left, id: \.self) { ImportChipView(chip: $0) }
            }
            let notes = ImportWording.notes(report)
            if !notes.isEmpty {
                dot
                ForEach(notes, id: \.self) { ImportChipView(chip: $0) }
            }
            Spacer(minLength: 0)
            hide
        }
    }

    private var dot: some View {
        Circle()
            .fill(palette.ink3.opacity(0.7))
            .frame(width: 3, height: 3)
            .accessibilityHidden(true)
    }

    private var hide: some View {
        Button(action: onHide) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.ink3)
        .help(DesignCopy.Imports.dismissWhy)
        .accessibilityLabel(DesignCopy.Imports.dismiss)
        .accessibilityIdentifier(RavineAccessibilityID.importLineHide)
    }
}

private struct ImportChipView: View {
    let chip: ImportWording.Chip
    @Environment(\.palette) private var palette

    var body: some View {
        Text(chip.text)
            .font(.ravine(.caption))
            .monospacedDigit()
            .foregroundStyle(chip.warn ? palette.amber : palette.ink2)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(
                chip.warn ? palette.amberWash : palette.e2,
                in: RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                    .strokeBorder(chip.warn ? palette.amber.opacity(0.35) : palette.line, lineWidth: 1)
            }
            .help(chip.help)
            .accessibilityHint(chip.help)
    }
}
