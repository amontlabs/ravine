import RavineAppCore
import RavineClient
import SwiftUI

// MARK: - Formatting & shared onboarding helpers

enum OnboardingCopy {
    /// Said of a part of this Mac's setup that was not read yet.
    static let checkingThisMac = CopyTemplate.fill(DesignCopy.Onboarding.checkingHost, ["target": "this Mac"])

    static func cliText(_ template: String, linkPath: String) -> String {
        template.replacingOccurrences(of: "/opt/homebrew/bin/ravine", with: linkPath)
    }

    /// Said under a link in `~/.local/bin`, which macOS does not put in the PATH of Terminal. What Terminal
    /// has there is not known here, so it is said each time.
    static func pathHint(linkPath: String) -> String? {
        linkPath.hasSuffix("/.local/bin/ravine")
            ? "If Terminal does not find ravine, add ~/.local/bin to your PATH." : nil
    }

    static func reachabilityColor(_ reachability: HostReachability, palette: Palette) -> Color {
        switch reachability {
        case .live, .connecting: palette.ink3
        case .updating, .updateMacApp, .noSharedProtocol, .otherEngine: palette.amberText
        case .offline, .updateFailed: palette.crimsonText
        }
    }

    static func systemDisplay(os: String?, arch: String?) -> String? {
        let formattedOs: String? = os.flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            switch trimmed.lowercased() {
            case "linux": return "Linux"
            case "darwin", "mac", "macos": return "macOS"
            case "freebsd": return "FreeBSD"
            case "openbsd": return "OpenBSD"
            case "netbsd": return "NetBSD"
            default: return trimmed
            }
        }
        let formattedArch: String? = arch.flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let parts = [formattedOs, formattedArch].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static func updateMacAppNote(hostName: String, localVersion: String, remoteVersion: String?) -> String {
        if let remoteVersion, !remoteVersion.isEmpty, remoteVersion != localVersion {
            return CopyTemplate.fill(
                DesignCopy.Onboarding.hostNewer,
                ["host": hostName, "remoteVersion": remoteVersion, "localVersion": localVersion])
        }
        return "Update Ravine on this Mac (\(localVersion) → newer). ssh still works."
    }

    static func noSharedProtocolNote(hostName: String, localVersion: String) -> String {
        "The Ravine on \(hostName) and the one on this Mac (\(localVersion)) share no protocol, "
            + "and which release runs there could not be read. ssh still works."
    }

    static func otherEngineNote(hostName: String, version: String) -> String {
        "Ravine on \(hostName) is of this Mac's release (\(version)), but another engine answers there. "
            + "This Mac connects once the one of \(version) runs in its place. ssh still works."
    }

    /// Why an install failed, as Add server says it; nil when the server gave no reason.
    static func installFailure(_ result: ServerInstallResult, hostName: String) -> String? {
        switch result.outcome {
        case .hashMismatch:
            CopyTemplate.fill(DesignCopy.Onboarding.failHashDetail, ["file": result.failedFile ?? "unknown", "host": hostName])
        case .failed where result.reason == nil && result.detail == nil: nil
        case .serviceStartFailed where result.reason == nil && result.detail == nil: "\(DesignCopy.Onboarding.failStartTitle)."
        case .failed, .serviceStartFailed: FleetStore.installFailureCopy(hostName: hostName, result: result).detail
        case .ok, .unreachable: nil
        }
    }

    /// Which data folder the engine of a server keeps, or what giving it another one changes; nil for one
    /// that keeps the default folder.
    static func dataFolder(_ check: ServerCheckResult, hostName: String) -> String? {
        if let left = check.leftDataDir {
            return "The engine on \(hostName) uses \(left). After this it uses \(check.dataDir), "
                + "and the computers in \(left) stay on disk but are no longer listed."
        }
        return check.keptDataDir.map { "Its data is in \($0), as before." }
    }

    /// What Add server does on a server that has an engine already. One that gets another data folder is
    /// not updated in place: its computers are no longer listed.
    static func updatePlan(_ check: ServerCheckResult, hostName: String, version: String) -> [String] {
        let inPlace = CopyTemplate.fill(
            DesignCopy.Onboarding.planOtherVersionDetail, ["host": hostName, "localVersion": version])
        return [check.leftDataDir == nil ? inPlace : nil, dataFolder(check, hostName: hostName)].compactMap { $0 }
    }

    /// What a refused uninstall is said with: the server's sentence tells what to do about it.
    static func uninstallFailure(_ result: ServerUninstallResult, hostName: String) -> String {
        let failed = "Uninstall failed on \(hostName)."
        guard let detail = result.detail, let first = detail.first else { return failed }
        let said = (first.uppercased() + detail.dropFirst()).replacingOccurrences(of: "this server", with: hostName)
        return "\(failed) \(said)\(said.hasSuffix(".") ? "" : ".")"
    }

    /// The head of a plan that waits for a change on the server: what is missing, and the command when
    /// one does all of it. Without one, nobody is told to run something as root.
    static func rootStep(_ check: ServerCheckResult, hostName: String, version: String) -> (title: String, lines: [String], command: String?) {
        let need = ServerNeed(check, hostName: hostName, version: version, hasServerFiles: true)
        let missing = [need?.missing].compactMap { $0 }.filter { !$0.isEmpty }
        guard let command = need?.command else {
            return (
                CopyTemplate.fill(DesignCopy.Onboarding.changeStepTitle, ["host": hostName]),
                missing + [DesignCopy.Onboarding.changeStepThen], nil)
        }
        return (
            CopyTemplate.fill(DesignCopy.Onboarding.rootStepTitle, ["host": hostName]),
            missing + [CopyTemplate.fill(DesignCopy.Onboarding.rootStepWhy, ["host": hostName])], command)
    }

    /// `isLive`: the server goes on with the Ravine it has, and this Mac is connected to it.
    static func updateFailedNote(
        hostName: String, from: String?, to: String, needs: ServerNeed? = nil, why: ServerInstallResult? = nil, isLive: Bool = false
    ) -> String {
        let meanwhile = isLive ? "" : " ssh still works."
        if let needs {
            let versions = "Ravine on \(hostName) needs an update (\(from ?? "older") → \(to))."
            let missing = needs.missing.isEmpty ? "" : " \(needs.missing)"
            let next = needs.command == nil ? "" : " Run this in a terminal, and Ravine updates it."
            return versions + missing + next + meanwhile
        }
        let reason = why.flatMap { installFailure($0, hostName: hostName) }.map { " \($0)" } ?? ""
        return "Ravine on \(hostName) could not be updated (\(from ?? "older") → \(to)).\(reason) It is tried again when you open Ravine again.\(meanwhile)"
    }

    static func cutUpdateNote(hostName: String) -> String {
        "An update was cut on \(hostName). Finish it to run Ravine there again."
    }

    @MainActor
    static func versionDisplay(for host: HostEntry, fleet: FleetStore) -> (text: String, isAmber: Bool)? {
        switch fleet.reachability(of: host.id) {
        case .updating(let from, let to):
            return (from.map { "\($0) → \(to)" } ?? to, true)
        case .updateFailed(let from, let to, _, _):
            return (from.map { "\($0) → \(to)" } ?? to, true)
        case .noSharedProtocol: return nil
        case .updateMacApp(let local, let remote):
            if let text = remote, !text.isEmpty, text != local {
                return (text, true)
            }
            return nil
        case .live, .connecting, .offline, .otherEngine:
            if case .newer(let remote) = fleet.serverUpdateState[host.id],
               let text = remote, !text.isEmpty, text != fleet.localVersion
            {
                return (text, true)
            }
            if let version = fleet.remoteVersions[host.id] {
                return (version, false)
            }
            return nil
        }
    }
}

/// Hugs compact content cleanly like `.hostsp` (`min-height: 220px`) while falling back to a
/// vertical `ScrollView` only when content exceeds the enclosing `HeightCap`.
struct FittingPanelScroll<Content: View>: View {
    var minHeight: CGFloat = 132
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            content()
                .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
            ScrollView {
                content()
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }
}

// MARK: - Shared onboarding controls

struct OnboardingCmdBox: View {
    let command: String
    var wrap: Bool = false

    @State private var copied = false
    @State private var copyToken: UInt64 = 0
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(alignment: wrap ? .top : .center, spacing: 8) {
            Group {
                if wrap {
                    Text(verbatim: command)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(verbatim: command)
                            .lineLimit(1)
                    }
                }
            }
            .font(RavineFonts.monoFont(size: 11.5))
            .foregroundStyle(palette.ink)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)

            ActionButton(
                title: copied ? DesignCopy.Onboarding.copied : DesignCopy.Onboarding.copy,
                symbol: copied ? "checkmark" : "doc.on.doc",
                role: .ghost,
                size: .compact
            ) {
                Clipboard.copy(command)
                copied = true
                copyToken &+= 1
            }
            .frame(minWidth: 68, alignment: .trailing)
        }
        .padding(.leading, 9)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .machinedRecess(radius: Metrics.Radius.control)
        .resetCopyFlash($copied, token: copyToken, after: .milliseconds(1300))
    }
}

struct OnboardingDisclosure<Content: View>: View {
    let title: String
    var meta: String? = nil
    var amberMeta: Bool = false
    @Binding var isOpen: Bool
    @ViewBuilder var content: () -> Content

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isOpen.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.ink3)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.ravine(.small))
                        .foregroundStyle(hovering ? palette.ink : palette.ink2)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let meta {
                        Text(verbatim: meta)
                            .font(RavineFonts.monoFont(size: 11))
                            .foregroundStyle(amberMeta ? palette.amberText : palette.ink3)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 6)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                        .fill(hovering ? palette.e4 : .clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .ravineAnimation(Motion.hover, value: hovering)
            .ravineAnimation(Motion.select, value: isOpen)
            .accessibilityValue(isOpen ? "expanded" : "collapsed")

            if isOpen {
                VStack(alignment: .leading, spacing: 6) {
                    content()
                }
                .padding(.leading, 18)
                .padding(.vertical, 5)
            }
        }
    }
}

struct OnboardingNoteBox: View {
    enum Tone { case neutral, busy, amber, ok }

    let tone: Tone
    let text: String
    var detail: String? = nil

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        HStack(alignment: .top, spacing: 8) {
            mark
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: text)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(verbatim: detail)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(shape.fill(fillColor))
        .overlay(shape.strokeBorder(borderColor, lineWidth: 1 / max(displayScale, 1)))
    }

    @ViewBuilder
    private var mark: some View {
        switch tone {
        case .neutral:
            EmptyView()
        case .busy:
            BusySpinner(size: 11, color: palette.ink2)
        case .amber:
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.amberText)
                .accessibilityHidden(true)
        case .ok:
            Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.emeraldText)
                .accessibilityHidden(true)
        }
    }

    private var fillColor: Color {
        switch tone {
        case .neutral, .busy: palette.e0
        case .amber: palette.amberWash
        case .ok: palette.emeraldWash
        }
    }

    private var borderColor: Color {
        switch tone {
        case .neutral, .busy: palette.line
        case .amber: palette.amber.opacity(0.35)
        case .ok: palette.emerald.opacity(0.35)
        }
    }
}

struct OnboardingStateRow<Trailing: View>: View {
    enum Tone { case neutral, ok, amber }

    let tone: Tone
    let text: String
    @ViewBuilder var trailing: () -> Trailing

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                if tone == .ok {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.emeraldText)
                        .accessibilityHidden(true)
                } else if tone == .amber {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.amberText)
                        .accessibilityHidden(true)
                }
                Text(verbatim: text)
                    .font(.ravine(.body))
                    .foregroundStyle(tone == .neutral ? palette.ink2 : palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing()
        }
        .frame(minHeight: 22)
    }
}

extension OnboardingStateRow where Trailing == EmptyView {
    init(tone: Tone, text: String) {
        self.init(tone: tone, text: text) { EmptyView() }
    }
}

/// Shared SSH enable / disable / manual-symlink Include control used by This Mac,
/// the TopBar SSH popover, and the Spine SSH details popover.
struct SshEnableSection: View {
    let fleet: FleetStore
    var showsTurnOffWhenEnabled: Bool = false
    var enabledCommand: String? = nil
    var fallbackCommand: String? = nil
    var includeAccessibilityIDs: Bool = false

    @State private var fallbackOpen = false
    @Environment(\.palette) private var palette

    var body: some View {
        let include = fleet.localSshInclude
        VStack(alignment: .leading, spacing: 8) {
            if fleet.isCheckingLocalSsh {
                OnboardingStateRow(tone: .neutral, text: OnboardingCopy.checkingThisMac)
            } else if include.isEnabled {
                if showsTurnOffWhenEnabled && !include.isSymlink {
                    OnboardingStateRow(tone: .ok, text: DesignCopy.Onboarding.sshEnabled) {
                        ActionButton(title: DesignCopy.Onboarding.sshTurnOff, role: .ghost, size: .compact) {
                            fleet.disableLocalSsh()
                        }
                        .accessibilityIdentifier(ifSet: includeAccessibilityIDs ? RavineAccessibilityID.panelHostsDisableSsh : nil)
                    }
                } else if let enabledCommand {
                    OnboardingStateRow(tone: .ok, text: DesignCopy.Onboarding.sshEnabled)
                    OnboardingCmdBox(command: enabledCommand)
                } else {
                    OnboardingStateRow(tone: .ok, text: DesignCopy.Onboarding.sshEnabled)
                }
                if include.isSymlink {
                    Text(showsTurnOffWhenEnabled
                        ? "~/.ssh/config is a symlink. Edit it directly to remove Ravine's Include line."
                        : "~/.ssh/config is a symlink.")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if include.needsManualEdit {
                OnboardingStateRow(tone: .amber, text: DesignCopy.Onboarding.sshManualTitle)
                Text(DesignCopy.Onboarding.sshManualWhy)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                OnboardingCmdBox(command: include.includeLine, wrap: true)
            } else {
                OnboardingStateRow(tone: .neutral, text: DesignCopy.Onboarding.sshAbsent) {
                    ActionButton(title: DesignCopy.Onboarding.enableSsh, role: .primary, size: .compact) {
                        fleet.enableLocalSsh()
                    }
                    .accessibilityIdentifier(ifSet: includeAccessibilityIDs ? RavineAccessibilityID.panelHostsEnableSsh : nil)
                }
                Text(DesignCopy.Onboarding.enableSshWhy)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorText = Self.inlineErrorMessage(for: include) {
                OnboardingNoteBox(tone: .amber, text: errorText)
            } else if !showsTurnOffWhenEnabled, let setupError = fleet.localSetupError {
                OnboardingNoteBox(tone: .amber, text: setupError)
            }

            if !include.isEnabled, !fleet.isCheckingLocalSsh, let fallbackCommand {
                OnboardingDisclosure(title: DesignCopy.Onboarding.sshFallback, isOpen: $fallbackOpen) {
                    OnboardingCmdBox(command: fallbackCommand, wrap: true)
                }
            }
        }
    }

    static func inlineErrorMessage(for include: LocalSshIncludeState) -> String? {
        guard let err = include.error, !err.isEmpty, err != "symlink" else { return nil }
        switch err {
        case "not_regular": return "~/.ssh/config is not a regular file."
        case "not_yours": return "~/.ssh/config is owned by another user."
        case "writable_by_others": return "~/.ssh/config is writable by others."
        case "too_large": return "~/.ssh/config is too large to edit."
        case "busy": return "~/.ssh/config is busy. Try again."
        case "alias_collision": return "A Host line in ~/.ssh/config collides with a Ravine computer."
        case "read_failed": return "Could not read ~/.ssh/config."
        case "write_failed": return "Could not write ~/.ssh/config."
        case "bad_path", "name_too_long": return "SSH config path is not usable."
        default: return err
        }
    }
}

// MARK: - Subview: List

struct ServersListView: View {
    let fleet: FleetStore
    let shell: ShellState
    let uninstallFeedback: String?
    let onDismissFeedback: @MainActor () -> Void

    @Environment(\.palette) private var palette

    /// What is wrong with the list of servers itself, `hosts.json` at `path`.
    struct ListProblem: Equatable {
        let text: String
        let fix: String
    }

    /// What `error` keeps from being read or saved, and what the person can do about it.
    static func problem(_ error: HostRegistryError?, path: String) -> ListProblem? {
        guard let error else { return nil }
        let said = error.errorDescription ?? ""
        let why = said.hasSuffix(".") ? String(said.dropLast()) : said
        if case .unreadable = error {
            return ListProblem(
                text: DesignCopy.Onboarding.listUnread,
                fix: CopyTemplate.fill(DesignCopy.Onboarding.listUnreadFix, ["why": why, "path": path]))
        }
        return ListProblem(
            text: DesignCopy.Onboarding.listUnsaved,
            fix: CopyTemplate.fill(
                DesignCopy.Onboarding.listUnsavedFix, ["why": why, "folder": (path as NSString).deletingLastPathComponent]))
    }

    /// Whether the list is empty because no server was added: one that cannot be read may name some.
    static func saysNoServer(_ fleet: FleetStore) -> Bool {
        if case .unreadable = fleet.registryError { return false }
        return fleet.remoteHosts.isEmpty
    }

    /// The file the app and `ravine` keep the servers in.
    private static let listPath = (HostRegistry(dataDirectory: RavinePaths.defaultDataDirectory()).fileURL.path as NSString)
        .abbreviatingWithTildeInPath

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FittingPanelScroll(minHeight: 132) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(spacing: 1) {
                        ShellRow(radius: Metrics.Radius.control, horizontalPadding: 9) {
                            shell.serversRoute = .thisMac
                        } label: {
                            HStack(spacing: 9) {
                                ConnectionDot(connection: .connected)
                                Text(DesignCopy.Onboarding.thisMac)
                                    .font(.ravine(.body, weight: .semibold))
                                    .foregroundStyle(palette.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.ink3)
                                    .accessibilityHidden(true)
                            }
                            .frame(height: 36)
                        }
                        .accessibilityIdentifier(RavineAccessibilityID.panelHostsThisMac)

                        ForEach(fleet.remoteHosts, id: \.name) { host in
                            let reach = fleet.reachability(of: host.id)
                            let badge = fleet.badge(of: host.id)
                            let says = badge != reach.badge()
                            HStack(spacing: 6) { ShellRow(radius: Metrics.Radius.control, horizontalPadding: 9) {
                                shell.serversRoute = .server(host.name)
                            } label: {
                                HStack(spacing: 9) {
                                    ConnectionDot(connection: reach.connectionMark)
                                    Text(verbatim: host.name)
                                        .font(.ravine(.body, weight: .semibold))
                                        .foregroundStyle(palette.ink)
                                        .lineLimit(1)
                                    Text(verbatim: host.sshTarget)
                                        .font(RavineFonts.monoFont(size: 11.5))
                                        .foregroundStyle(palette.ink3)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 6)
                                    Text(verbatim: badge)
                                        .font(RavineFonts.monoFont(size: 11))
                                        .foregroundStyle(says ? palette.amberText : OnboardingCopy.reachabilityColor(reach, palette: palette))
                                        .lineLimit(1)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.ink3)
                                        .accessibilityHidden(true)
                                }
                                .frame(height: 36)
                            }
                            .accessibilityLabel("\(host.name), \(badge)")
                            if let title = UpdateServerButton.title(fleet, host.id) {
                                UpdateServerButton(fleet: fleet, name: host.name, title: title)
                                    .padding(.trailing, 6)
                            } }
                        }
                    }
                    .padding(5)

                    if let problem = Self.problem(fleet.registryError, path: Self.listPath) {
                        OnboardingNoteBox(tone: .amber, text: problem.text, detail: problem.fix)
                            .textSelection(.enabled)
                            .padding(.horizontal, 10)
                            .padding(.bottom, 10)
                    }

                    if let uninstallFeedback {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.emeraldText)
                                .padding(.top, 2)
                                .accessibilityHidden(true)
                            Text(verbatim: uninstallFeedback)
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            IconButton(symbol: "xmark", title: "Dismiss", compact: true) {
                                onDismissFeedback()
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(palette.e2)
                        .overlay(alignment: .top) { Hairline() }
                    }

                    if Self.saysNoServer(fleet) {
                        Text(DesignCopy.Onboarding.hostsEmpty)
                            .font(.ravine(.body))
                            .foregroundStyle(palette.ink3)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 36)
                    }
                }
            }

            Hairline()
            HStack(spacing: 8) {
                ActionButton(
                    title: DesignCopy.Onboarding.addHost,
                    symbol: "plus",
                    role: fleet.remoteHosts.isEmpty ? .primary : .secondary,
                    size: .compact
                ) {
                    if case .live = fleet.addServerStage {
                        fleet.resetAddServer()
                    }
                    shell.serversRoute = .add
                }
                .accessibilityIdentifier(RavineAccessibilityID.panelHostsAddServer)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(palette.e2)
        }
    }
}

/// Updates a server whose last update failed or was cut. It is busy from the click until the end is known,
/// as the server is asked for its version first.
private struct UpdateServerButton: View {
    let fleet: FleetStore
    let name: String
    let title: String

    @State private var isBusy = false

    /// Nil when there is no update to try, or none that this Mac can make.
    static func title(_ fleet: FleetStore, _ host: HostID) -> String? {
        let reach = fleet.reachability(of: host)
        if case .updating = reach { return nil }
        if !reach.isLive, fleet.cutUpdates.contains(host) { return "Finish" }
        if case .updateFailed(_, _, let needs, _) = reach { return needs.map { $0.command != nil } ?? true ? "Try again" : nil }
        return fleet.failedUpdates[host]?.canTryAgain == true ? "Try again" : nil
    }

    var body: some View {
        ActionButton(title: title, role: .secondary, size: .compact, isBusy: isBusy) {
            isBusy = true
            Task {
                await fleet.updateServer(name)
                isBusy = false
            }
        }
        .fixedSize()
        .accessibilityLabel("\(title): update Ravine on \(name)")
    }
}

// MARK: - Subview: Server detail

struct ServerDetailView: View {
    let fleet: FleetStore
    let host: HostEntry
    @Binding var growOpen: Bool
    @Binding var removeAsk: String?
    @Binding var uninstalling: Bool
    let onRemoved: @MainActor (_ feedback: String?) -> Void

    @State private var removeError: String?
    /// The new size of the store, as typed.
    @State private var growSize = ""
    @Environment(\.palette) private var palette

    private var isLinux: Bool { fleet.platform(of: host.id) != .mac }
    private var isConfirmingRemove: Bool { removeAsk == host.name }

    private var systemText: String? {
        OnboardingCopy.systemDisplay(os: host.os, arch: host.arch)
    }

    var body: some View {
        let reach = fleet.reachability(of: host.id)
        let version = OnboardingCopy.versionDisplay(for: host, fleet: fleet)

        VStack(alignment: .leading, spacing: 0) {
            FittingPanelScroll(minHeight: 132) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                            kvRow("Status") {
                                HStack(spacing: 7) {
                                    ConnectionDot(connection: reach.connectionMark)
                                    Text(verbatim: reach.badge())
                                        .font(.ravine(.small))
                                        .foregroundStyle(palette.ink)
                                }
                            }
                            kvRow(DesignCopy.Onboarding.rowAddress) {
                                Text(verbatim: host.sshTarget)
                                    .font(RavineFonts.monoFont(size: 11.5))
                                    .foregroundStyle(palette.ink)
                                    .textSelection(.enabled)
                            }
                            if let systemText {
                                kvRow(DesignCopy.Onboarding.rowSystem) {
                                    Text(verbatim: systemText)
                                        .font(.ravine(.small))
                                        .foregroundStyle(palette.ink)
                                }
                            }
                            if let version {
                                kvRow(DesignCopy.Onboarding.rowRavine) {
                                    Text(verbatim: version.text)
                                        .font(RavineFonts.monoFont(size: 11.5))
                                        .foregroundStyle(version.isAmber ? palette.amberText : palette.ink)
                                }
                            }
                            kvRow(DesignCopy.Onboarding.rowSecrets) {
                                Text(verbatim: CopyTemplate.fill(
                                    isLinux ? DesignCopy.Onboarding.secretsRoot : DesignCopy.Onboarding.secretsKeychain,
                                    ["host": host.name]))
                                    .font(.ravine(.small))
                                    .foregroundStyle(palette.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            kvRow(DesignCopy.Onboarding.rowAccess) {
                                Text(verbatim: CopyTemplate.fill(
                                    DesignCopy.Onboarding.accessNote,
                                    ["target": host.sshTarget]))
                                    .font(.ravine(.small))
                                    .foregroundStyle(palette.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        if case .offline = reach {
                            Text(verbatim: CopyTemplate.fill(
                                DesignCopy.Onboarding.outsideRavineHint,
                                ["target": host.sshTarget]))
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if case .updating(_, let targetVersion) = reach {
                            OnboardingNoteBox(
                                tone: .busy,
                                text: CopyTemplate.fill(
                                    DesignCopy.Onboarding.updatingNote,
                                    ["host": host.name, "version": targetVersion]))
                        } else if case .updateMacApp(let local, let remote) = reach {
                            OnboardingNoteBox(
                                tone: .amber,
                                text: OnboardingCopy.updateMacAppNote(
                                    hostName: host.name,
                                    localVersion: local,
                                    remoteVersion: remote))
                        } else if case .noSharedProtocol(let local) = reach {
                            OnboardingNoteBox(
                                tone: .amber, text: OnboardingCopy.noSharedProtocolNote(hostName: host.name, localVersion: local))
                        } else if case .otherEngine(let version) = reach {
                            OnboardingNoteBox(
                                tone: .amber, text: OnboardingCopy.otherEngineNote(hostName: host.name, version: version))
                        } else if case .updateFailed(let from, let to, let needs, let why) = reach {
                            OnboardingNoteBox(
                                tone: .amber,
                                text: OnboardingCopy.updateFailedNote(hostName: host.name, from: from, to: to, needs: needs, why: why))
                            if let command = needs?.command ?? why?.journalCommand {
                                OnboardingCmdBox(command: command, wrap: true)
                            }
                        } else if fleet.cutUpdates.contains(host.id) {
                            OnboardingNoteBox(tone: .amber, text: OnboardingCopy.cutUpdateNote(hostName: host.name))
                        } else if let failed = fleet.failedUpdates[host.id] {
                            OnboardingNoteBox(
                                tone: .amber,
                                text: OnboardingCopy.updateFailedNote(
                                    hostName: host.name, from: failed.from, to: failed.to, needs: failed.needs, why: failed.why,
                                    isLive: reach.isLive))
                            if let command = failed.needs?.command ?? failed.why?.journalCommand {
                                OnboardingCmdBox(command: command, wrap: true)
                            }
                        }
                        if let title = UpdateServerButton.title(fleet, host.id) {
                            UpdateServerButton(fleet: fleet, name: host.name, title: title)
                        }

                        if let syncError = fleet.sshSyncErrors[host.id] {
                            OnboardingNoteBox(tone: .amber, text: syncError)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)

                    if isLinux, growOpen, let growCommand = fleet.storeGrowCommand(for: host.id, size: growSize) {
                        Hairline()
                        VStack(alignment: .leading, spacing: 8) {
                            SectionHeader(DesignCopy.Onboarding.growStore)
                            HStack(spacing: 8) {
                                Text("New size in GiB")
                                    .font(.ravine(.small))
                                    .foregroundStyle(palette.ink2)
                                    .accessibilityHidden(true)
                                RavineTextField(
                                    placeholder: "200", text: $growSize, compact: true, monospaced: true,
                                    accessibilityLabel: "New size in GiB",
                                    accessibilityIdentifier: RavineAccessibilityID.panelHostsGrowSize)
                                    .frame(width: 88)
                            }
                            Text(DesignCopy.Onboarding.growStoreWhy)
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink2)
                            OnboardingCmdBox(command: growCommand)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    }

                    if isConfirmingRemove {
                        Hairline()
                        VStack(alignment: .leading, spacing: 8) {
                            if uninstalling {
                                HStack(spacing: 10) {
                                    BusySpinner(size: 13, color: palette.ink2)
                                    Text(verbatim: CopyTemplate.fill(
                                        DesignCopy.Onboarding.uninstalling,
                                        ["host": host.name]))
                                        .font(.ravine(.body, weight: .semibold))
                                        .foregroundStyle(palette.ink)
                                }
                            } else {
                                Text(verbatim: CopyTemplate.fill(
                                    DesignCopy.Onboarding.removeHostAsk,
                                    ["host": host.name]))
                                    .font(.ravine(.body, weight: .semibold))
                                    .foregroundStyle(palette.ink)
                                Text(verbatim: CopyTemplate.fill(
                                    DesignCopy.Onboarding.removeHostWhy,
                                    ["host": host.name]))
                                    .font(.ravine(.small))
                                    .foregroundStyle(palette.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let removeError {
                                Text(verbatim: removeError)
                                    .font(.ravine(.small))
                                    .foregroundStyle(palette.carmine)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.e2)
                    }
                }
            }

            Hairline()
            footer
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .background(palette.e2)
        }
        .onChange(of: host.name) { _, _ in
            removeError = nil
        }
    }

    @ViewBuilder
    private var footer: some View {
        HStack(spacing: 8) {
            if isConfirmingRemove {
                if uninstalling {
                    Spacer(minLength: 0)
                } else {
                    ActionButton(title: DesignCopy.Onboarding.cancel, role: .ghost, size: .compact) {
                        removeAsk = nil
                        removeError = nil
                    }
                    Spacer(minLength: 4)
                    ActionButton(title: DesignCopy.Onboarding.removeFromMac, role: .secondary, size: .compact) {
                        removeFromMacOnly()
                    }
                    .accessibilityIdentifier(RavineAccessibilityID.panelHostsRemoveFromMac)
                    if isLinux {
                        ActionButton(title: DesignCopy.Onboarding.removeAndUninstall, role: .destructive, size: .compact) {
                            uninstallAndRemove()
                        }
                        .accessibilityIdentifier(RavineAccessibilityID.panelHostsUninstall)
                    }
                }
            } else {
                if isLinux, fleet.storeGrowCommand(for: host.id) != nil {
                    ActionButton(title: DesignCopy.Onboarding.growStore, symbol: "externaldrive", role: .ghost, size: .compact) {
                        growOpen.toggle()
                    }
                    .accessibilityIdentifier(RavineAccessibilityID.panelHostsGrowStore)
                }
                Spacer(minLength: 4)
                ActionButton(title: DesignCopy.Onboarding.removeHost, role: .ghost, size: .compact) {
                    removeError = nil
                    removeAsk = host.name
                }
                .accessibilityIdentifier(RavineAccessibilityID.panelHostsRemove)
            }
        }
    }

    private func kvRow<Content: View>(_ key: String, @ViewBuilder value: () -> Content) -> some View {
        GridRow {
            Text(key)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink3)
                .frame(width: 72, alignment: .leading)
            value()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func removeFromMacOnly() {
        removeError = nil
        Task { @MainActor in
            do {
                try await fleet.removeHost(host.name)
                removeAsk = nil
                onRemoved(nil)
            } catch {
                removeError = error.localizedDescription
            }
        }
    }

    private func uninstallAndRemove() {
        guard !uninstalling else { return }
        let hostName = host.name
        let sshTarget = host.sshTarget
        removeError = nil
        uninstalling = true
        Task { @MainActor in
            defer { uninstalling = false }
            do {
                let result = try await fleet.uninstallAndRemoveHost(hostName)
                switch result.outcome {
                case .ok:
                    if removeAsk == hostName {
                        removeAsk = nil
                    }
                    let note: String? = if let kept = result.keptDataDir, !kept.isEmpty {
                        "Uninstalled Ravine on \(hostName). Data folder left untouched: \(kept)"
                    } else {
                        "Uninstalled Ravine on \(hostName)."
                    }
                    onRemoved(note)
                case .unreachable:
                    if removeAsk == hostName {
                        removeError = CopyTemplate.fill(
                            DesignCopy.Onboarding.hostUnreachable,
                            ["target": sshTarget])
                    }
                case .failed:
                    if removeAsk == hostName {
                        removeError = OnboardingCopy.uninstallFailure(result, hostName: hostName)
                    }
                }
            } catch let error as RavineError {
                if removeAsk == hostName {
                    removeError = error.userMessage
                }
            } catch {
                if removeAsk == hostName {
                    removeError = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Subview: Add server wizard

struct AddServerView: View {
    @Bindable var fleet: FleetStore
    let onOpenServer: @MainActor (String) -> Void
    let onDone: @MainActor () -> Void

    @State private var checkedOpen = false
    @State private var filesOpen = false
    @State private var activeTask: Task<Void, Never>?

    @Environment(\.palette) private var palette

    private var trimmedTarget: String { fleet.addServerTarget.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedName: String { fleet.addServerName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedDataDir: String { fleet.addServerDataDir.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var resolvedName: String {
        trimmedName.isEmpty ? HostRegistry.inferName(from: trimmedTarget) : trimmedName
    }

    /// The step of the bar `stage` stands on: Install only once something is sent to the server.
    static func step(of stage: AddServerStage) -> Int {
        switch stage {
        case .target: 0
        case .checking, .planReady, .planRoot, .planInstalled, .versionMismatch, .serverNewer,
             .unsupportedPlatform, .leftAsIs, .unreachable: 1
        case .sending, .failHash, .failStart, .failInstall, .installUnknown: 2
        case .live: 3
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepBar
            Hairline()
            FittingPanelScroll(minHeight: 100) {
                VStack(alignment: .leading, spacing: 12) {
                    stageBody
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Hairline()
            stageFooter
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .background(palette.e2)
        }
        .onChange(of: fleet.addServerError) { _, error in
            if fleet.addServerStage == .target,
               let error, !error.localizedCaseInsensitiveContains("SSH destination")
            {
                fleet.addServerShowOptions = true
            }
        }
        .onChange(of: fleet.addServerStage) { previous, stage in
            if previous == .target, stage != .target {
                ShellState.releaseDismissedPanelFocus()
            }
        }
        .onDisappear {
            activeTask?.cancel()
            activeTask = nil
            switch fleet.addServerStage {
            case .checking, .sending:
                fleet.resetAddServer(clearDraft: false)
            default:
                break
            }
            ShellState.releaseOrphanedResponder()
        }
    }

    private var stepBar: some View {
        let steps = [
            DesignCopy.Onboarding.stepAddress,
            DesignCopy.Onboarding.stepCheck,
            DesignCopy.Onboarding.stepInstall,
            DesignCopy.Onboarding.stepReady,
        ]
        return HStack(spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, title in
                if index > 0 {
                    Rectangle()
                        .fill(palette.line)
                        .frame(height: 1)
                        .frame(maxWidth: .infinity)
                }
                let isDone = index < Self.step(of: fleet.addServerStage)
                let isCurrent = index == Self.step(of: fleet.addServerStage)
                HStack(spacing: 6) {
                    ZStack {
                        if isCurrent {
                            Circle().fill(palette.inv)
                            Text(verbatim: "\(index + 1)")
                                .font(RavineFonts.monoFont(size: 9.5, weight: .medium))
                                .foregroundStyle(palette.invInk)
                        } else if isDone {
                            Circle().strokeBorder(palette.emerald.opacity(0.45), lineWidth: 1)
                            Image(systemName: "checkmark")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(palette.emeraldText)
                                .accessibilityHidden(true)
                        } else {
                            Circle().strokeBorder(palette.line2, lineWidth: 1)
                            Text(verbatim: "\(index + 1)")
                                .font(RavineFonts.monoFont(size: 9.5, weight: .medium))
                                .foregroundStyle(palette.ink3)
                        }
                    }
                    .frame(width: 16, height: 16)
                    Text(title)
                        .font(.ravine(.caption, weight: isCurrent ? .medium : .regular))
                        .foregroundStyle(isCurrent ? palette.ink : (isDone ? palette.ink2 : palette.ink3))
                        .lineLimit(1)
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 32)
    }

    @ViewBuilder
    private var stageBody: some View {
        switch fleet.addServerStage {
        case .target:
            VStack(alignment: .leading, spacing: 10) {
                targetFieldRow(
                    DesignCopy.Onboarding.targetField,
                    placeholder: DesignCopy.Onboarding.targetPlaceholder,
                    text: $fleet.addServerTarget,
                    id: RavineAccessibilityID.panelHostsTargetField,
                    focusOnAppear: true)

                HStack(spacing: 8) {
                    Button {
                        fleet.addServerShowOptions.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.ink3)
                                .rotationEffect(.degrees(fleet.addServerShowOptions ? 90 : 0))
                                .accessibilityHidden(true)
                            Text(DesignCopy.Onboarding.options)
                                .font(.ravine(.small, weight: .medium))
                                .foregroundStyle(palette.ink2)
                        }
                    }
                    .buttonStyle(.plain)
                    .ravineAnimation(Motion.select, value: fleet.addServerShowOptions)

                    Spacer(minLength: 8)

                    if !fleet.addServerShowOptions, !resolvedName.isEmpty {
                        Text(DesignCopy.Onboarding.nameField)
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink3)
                        Text(verbatim: resolvedName)
                            .font(RavineFonts.monoFont(size: 12))
                            .foregroundStyle(palette.ink2)
                    }
                }
                .frame(minHeight: 22)

                if fleet.addServerShowOptions {
                    let inferred = HostRegistry.inferName(from: trimmedTarget)
                    targetFieldRow(
                        DesignCopy.Onboarding.nameField,
                        placeholder: inferred.isEmpty ? "name" : inferred,
                        text: $fleet.addServerName,
                        id: RavineAccessibilityID.panelHostsNameField)
                    targetFieldRow(
                        DesignCopy.Onboarding.dataFolderField,
                        placeholder: DesignCopy.Onboarding.dataFolderPlaceholder,
                        text: $fleet.addServerDataDir,
                        id: RavineAccessibilityID.panelHostsDataDirField)
                }
            }

        case .checking(let checkingTarget):
            planHead(
                tone: .busy,
                title: CopyTemplate.fill(DesignCopy.Onboarding.checkingHost, ["target": checkingTarget]))

        case .planReady(let check):
            planHead(
                tone: .ok,
                title: CopyTemplate.fill(DesignCopy.Onboarding.planReadyTitle, ["host": resolvedName]),
                lines: [
                    CopyTemplate.fill(
                        DesignCopy.Onboarding.planReadyDetail,
                        ["host": resolvedName, "version": fleet.localVersion]),
                    OnboardingCopy.dataFolder(check, hostName: resolvedName),
                ].compactMap { $0 })
            VStack(alignment: .leading, spacing: 1) {
                checkedDisclosure(check: check, highlightFailures: false)
                filesDisclosure(check: check)
            }

        case .planRoot(let check):
            let step = OnboardingCopy.rootStep(check, hostName: resolvedName, version: fleet.localVersion)
            planHead(tone: .amber, title: step.title, lines: step.lines)
            if let command = step.command {
                OnboardingCmdBox(command: command, wrap: true)
            }
            checkedDisclosure(check: check, highlightFailures: true)

        case .planInstalled(let check):
            planHead(
                tone: .ok,
                title: CopyTemplate.fill(
                    DesignCopy.Onboarding.planInstalledTitle,
                    ["host": resolvedName, "version": check.installedVersion ?? fleet.localVersion]),
                lines: [
                    DesignCopy.Onboarding.planInstalledDetail,
                    OnboardingCopy.dataFolder(check, hostName: resolvedName),
                ].compactMap { $0 })

        case .versionMismatch(let check):
            planHead(
                tone: .amber,
                title: CopyTemplate.fill(
                    DesignCopy.Onboarding.planOtherVersionTitle,
                    ["host": resolvedName, "remoteVersion": check.installedVersion ?? "?"]),
                lines: OnboardingCopy.updatePlan(check, hostName: resolvedName, version: fleet.localVersion))

        case .serverNewer(let check):
            let remoteVer = check.installedVersion ?? "?"
            planHead(
                tone: .amber,
                title: CopyTemplate.fill(
                    DesignCopy.Onboarding.planNewerTitle,
                    ["host": resolvedName, "remoteVersion": remoteVer]),
                lines: [
                    CopyTemplate.fill(
                        DesignCopy.Onboarding.hostNewer,
                        ["host": resolvedName, "remoteVersion": remoteVer, "localVersion": fleet.localVersion])
                ])

        case .unsupportedPlatform(let os, let arch):
            let system = OnboardingCopy.systemDisplay(os: os, arch: arch) ?? "this system"
            let isMac = os.lowercased() == "darwin" || os.lowercased() == "mac"
            let title = isMac
                ? "Install Ravine on \(resolvedName) first"
                : "Unsupported system: \(system)"
            let detail = isMac
                ? "Automatic setup supports Linux x86_64 servers. Install Ravine on \(resolvedName) (\(system)), then check again."
                : "Automatic setup supports Linux x86_64 servers."
            planHead(tone: .amber, title: title, lines: [detail])

        case .unreachable(let failedTarget):
            planHead(
                tone: .bad,
                title: CopyTemplate.fill(DesignCopy.Onboarding.hostUnreachable, ["target": failedTarget]),
                lines: [
                    CopyTemplate.fill(DesignCopy.Onboarding.outsideRavineHint, ["target": failedTarget]),
                    fleet.addServerError,
                ].compactMap { $0 })

        case .sending(let progress):
            sendingBody(progress: progress)

        case .failHash(let file):
            planHead(
                tone: .bad,
                title: DesignCopy.Onboarding.failHashTitle,
                lines: [
                    CopyTemplate.fill(
                        DesignCopy.Onboarding.failHashDetail,
                        ["file": file, "host": resolvedName])
                ])

        case .failStart(let journalCmd, let said):
            planHead(
                tone: .bad,
                title: CopyTemplate.fill(DesignCopy.Onboarding.failStartTitle, ["host": resolvedName]),
                lines: [
                    said,
                    CopyTemplate.fill(DesignCopy.Onboarding.failStartDetail, ["host": resolvedName]),
                    journalCmd.isEmpty ? fleet.addServerError : nil,
                ].compactMap { $0 })
            if !journalCmd.isEmpty {
                OnboardingCmdBox(command: journalCmd, wrap: true)
            }

        case .leftAsIs(let title, let detail), .installUnknown(let title, let detail):
            planHead(tone: .amber, title: title, lines: detail.isEmpty ? [] : [detail])

        case .failInstall(let title, let detail):
            planHead(
                tone: .bad,
                title: title,
                lines: detail.isEmpty ? [] : [detail])

        case .live(let serverName):
            let isRemoteMac = fleet.addServerLastCheck?.platform == .mac
                || fleet.platform(of: .remote(serverName)) == .mac
            let detailTemplate = isRemoteMac
                ? DesignCopy.Onboarding.secretsKeychain
                : DesignCopy.Onboarding.hostLiveDetail
            planHead(
                tone: .ok,
                title: CopyTemplate.fill(DesignCopy.Onboarding.hostLiveTitle, ["host": serverName]),
                lines: [
                    CopyTemplate.fill(detailTemplate, ["host": serverName])
                ])
        }
    }

    @ViewBuilder
    private var stageFooter: some View {
        switch fleet.addServerStage {
        case .target:
            HStack(spacing: 8) {
                if let err = fleet.addServerError {
                    Text(verbatim: err)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.carmine)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(DesignCopy.Onboarding.checkChangesNothing)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                ActionButton(title: DesignCopy.Onboarding.checkHost, role: .primary, size: .compact) {
                    startCheck()
                }
                .disabled(trimmedTarget.isEmpty)
                .accessibilityIdentifier(RavineAccessibilityID.panelHostsAdd)
            }

        case .checking:
            HStack(spacing: 8) {
                Text(DesignCopy.Onboarding.checkChangesNothing)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
                Spacer(minLength: 4)
                ActionButton(title: DesignCopy.Onboarding.cancel, role: .secondary, size: .compact) {
                    cancelAddTask()
                }
            }

        case .planReady(let check):
            planFooter(
                title: DesignCopy.Onboarding.installAndAdd,
                disabled: fleet.addServerSubmitting,
                id: RavineAccessibilityID.panelHostsInstallAndAdd
            ) { startInstall(check: check) }

        case .planRoot, .unreachable, .failStart, .failInstall, .installUnknown:
            planFooter(
                title: DesignCopy.Onboarding.checkAgain,
                id: RavineAccessibilityID.panelHostsCheckAgain
            ) { startCheck() }

        case .planInstalled(let check):
            planFooter(
                title: DesignCopy.Onboarding.addHostOnly,
                disabled: fleet.addServerSubmitting,
                id: RavineAccessibilityID.panelHostsInstallAndAdd
            ) { startInstall(check: check) }

        case .versionMismatch(let check):
            planFooter(
                title: DesignCopy.Onboarding.updateAndAdd,
                disabled: fleet.addServerSubmitting,
                id: RavineAccessibilityID.panelHostsInstallAndAdd
            ) { startInstall(check: check) }

        case .serverNewer, .unsupportedPlatform, .leftAsIs:
            planFooter(
                title: DesignCopy.Onboarding.checkAgain,
                role: .secondary,
                id: RavineAccessibilityID.panelHostsCheckAgain
            ) { startCheck() }

        case .sending:
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ActionButton(title: DesignCopy.Onboarding.cancel, role: .secondary, size: .compact) {
                    cancelAddTask()
                }
            }

        case .failHash:
            planFooter(
                title: DesignCopy.Onboarding.tryAgain,
                backDisabled: false,
                disabled: fleet.addServerSubmitting
            ) {
                if let lastCheck = fleet.addServerLastCheck {
                    startInstall(check: lastCheck)
                } else {
                    fleet.resetAddServer(clearDraft: false)
                }
            }

        case .live(let serverName):
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ActionButton(title: DesignCopy.Onboarding.done, role: .secondary, size: .compact) {
                    clearInputsAndReset()
                    onDone()
                }
                ActionButton(
                    title: CopyTemplate.fill(DesignCopy.Onboarding.openHost, ["host": serverName]),
                    role: .primary,
                    size: .compact
                ) {
                    clearInputsAndReset()
                    onOpenServer(serverName)
                }
                .accessibilityIdentifier(RavineAccessibilityID.panelHostsOpenHost)
            }
        }
    }

    private func targetFieldRow(
        _ label: String, placeholder: String, text: Binding<String>, id: String, focusOnAppear: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.ravine(.caption)).foregroundStyle(palette.ink3)
            RavineTextField(
                placeholder: placeholder, text: text, monospaced: true,
                focusOnAppear: focusOnAppear, accessibilityIdentifier: id
            ) { startCheck() }
        }
    }

    private func planFooter(
        title: String, role: ActionButton.Role = .primary,
        backDisabled: Bool? = nil, disabled: Bool = false, id: String? = nil,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            ActionButton(title: DesignCopy.Onboarding.editAddress, role: .ghost, size: .compact) {
                fleet.resetAddServer(clearDraft: false)
            }
            .disabled(backDisabled ?? disabled)
            Spacer(minLength: 4)
            ActionButton(title: title, role: role, size: .compact, action: action)
                .disabled(disabled)
                .accessibilityIdentifier(ifSet: id)
        }
    }

    private enum HeadTone { case ok, amber, bad, busy }

    private func planHead(tone: HeadTone, title: String, lines: [String] = []) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                switch tone {
                case .busy:
                    BusySpinner(size: 13, color: palette.ink2)
                case .ok:
                    Circle().fill(palette.emerald.opacity(0.14))
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(palette.emeraldText)
                        .accessibilityHidden(true)
                case .amber:
                    Circle().fill(palette.amberWash)
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.amberText)
                        .accessibilityHidden(true)
                case .bad:
                    Circle().fill(palette.crimsonWash)
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.crimsonText)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title)
                    .font(.ravine(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 1)
            Spacer(minLength: 0)
        }
    }

    private func checkedDisclosure(check: ServerCheckResult, highlightFailures: Bool) -> some View {
        let rows: [(ok: Bool, what: String, detail: String)] = [
            (
                check.platform == .linux,
                [check.os, check.arch].filter { !$0.isEmpty }.joined(separator: " "),
                check.distro.isEmpty ? "Linux" : check.distro
            ),
            (
                check.kvmOk,
                "/dev/kvm readable",
                check.kvmDetail.isEmpty ? (check.kvmOk ? "ready" : "/dev/kvm missing") : check.kvmDetail
            ),
            (
                check.cowOk,
                "Copy-on-write storage",
                check.cowDetail.isEmpty ? (check.cowOk ? "ready" : "unsupported") : check.cowDetail
            ),
            (
                check.lingerOk,
                "User systemd linger",
                check.lingerDetail.isEmpty ? (check.lingerOk ? "on" : "off") : check.lingerDetail
            ),
        ]
        let readyCount = rows.filter(\.ok).count
        let hasFailure = highlightFailures && readyCount < rows.count
        return OnboardingDisclosure(
            title: DesignCopy.Onboarding.planChecked,
            meta: "\(readyCount) of \(rows.count) ready",
            amberMeta: hasFailure,
            isOpen: $checkedOpen
        ) {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    let showAmber = highlightFailures && !row.ok
                    HStack(spacing: 7) {
                        Image(systemName: row.ok ? "checkmark" : "exclamationmark.triangle")
                            .font(.system(size: 10.5, weight: row.ok ? .semibold : .medium))
                            .foregroundStyle(row.ok ? palette.emeraldText : (showAmber ? palette.amberText : palette.ink3))
                            .frame(width: 14)
                            .accessibilityHidden(true)
                        Text(verbatim: showAmber ? row.detail : row.what)
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if !showAmber, !row.detail.isEmpty {
                            Text(verbatim: row.detail)
                                .font(RavineFonts.monoFont(size: 11))
                                .foregroundStyle(palette.ink3)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    private func filesDisclosure(check: ServerCheckResult) -> some View {
        let items: [(path: String, kind: String)] = [
            (check.installPaths.libDir, "programs & VM runtime"),
            (check.installPaths.binLink, "link"),
            (check.installPaths.serviceUnit, "user service"),
        ]
        return OnboardingDisclosure(
            title: DesignCopy.Onboarding.planAdds,
            meta: "3 in your home folder",
            isOpen: $filesOpen
        ) {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 7) {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.ink3)
                            .frame(width: 14)
                            .accessibilityHidden(true)
                        Text(verbatim: item.path)
                            .font(RavineFonts.monoFont(size: 11.5))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(verbatim: item.kind)
                            .font(RavineFonts.monoFont(size: 11))
                            .foregroundStyle(palette.ink3)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func sendingBody(progress: ServerInstallProgress) -> some View {
        let fraction = Self.progressFraction(for: progress)
        let percent = Int((fraction * 100).rounded())
        let phaseOrder: [ServerInstallPhase] = [.programs, .runtime, .service]
        let currentIndex = phaseOrder.firstIndex(of: progress.phase) ?? 0

        HStack(alignment: .top, spacing: 10) {
            BusySpinner(size: 13, color: palette.ink2)
                .frame(width: 20, height: 20)
            Text(verbatim: CopyTemplate.fill(DesignCopy.Onboarding.sendingTitle, ["host": resolvedName]))
                .font(.ravine(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
                .padding(.top, 1)
            Spacer(minLength: 8)
            Text(verbatim: "\(percent)%")
                .font(RavineFonts.monoFont(size: 12))
                .monospacedDigit()
                .foregroundStyle(palette.ink3)
                .padding(.top, 2)
        }

        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(palette.e0)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(palette.clay)
                    .frame(width: max(4, geo.size.width * fraction))
            }
        }
        .frame(height: 4)
        .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Install progress")
        .accessibilityValue("\(percent)%")

        VStack(alignment: .leading, spacing: 5) {
            sendingRow(
                title: DesignCopy.Onboarding.sendingPrograms,
                index: 0,
                currentIndex: currentIndex,
                meta: "SHA-256")
            sendingRow(
                title: DesignCopy.Onboarding.sendingRuntime,
                index: 1,
                currentIndex: currentIndex,
                meta: progress.phase == .runtime && progress.bytesTotal > 0
                    ? Self.mbPair(sent: progress.bytesSent, total: progress.bytesTotal)
                    : nil)
            sendingRow(
                title: DesignCopy.Onboarding.sendingStart,
                index: 2,
                currentIndex: currentIndex,
                meta: nil)
        }
    }

    private func sendingRow(title: String, index: Int, currentIndex: Int, meta: String?) -> some View {
        let isDone = index < currentIndex
        let isActive = index == currentIndex
        return HStack(spacing: 7) {
            Group {
                if isDone {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.emeraldText)
                } else if isActive {
                    BusySpinner(size: 11, color: palette.ink2)
                } else {
                    Circle()
                        .fill(palette.ink3)
                        .frame(width: 4, height: 4)
                }
            }
            .frame(width: 14, height: 14)
            .accessibilityHidden(true)

            Text(title)
                .font(.ravine(.small))
                .foregroundStyle(isDone || isActive ? palette.ink : palette.ink3)
                .lineLimit(1)

            Spacer(minLength: 8)

            if let meta, isDone || isActive {
                Text(verbatim: meta)
                    .font(RavineFonts.monoFont(size: 11))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
            }
        }
    }

    static func progressFraction(for progress: ServerInstallProgress) -> Double {
        let ratio: Double = progress.bytesTotal > 0
            ? min(1, max(0, Double(progress.bytesSent) / Double(progress.bytesTotal)))
            : 0
        switch progress.phase {
        case .programs: return 0.30 * ratio
        case .runtime: return 0.30 + 0.60 * ratio
        case .service: return 0.95
        }
    }

    private static func mbPair(sent: UInt64, total: UInt64) -> String {
        let sentMB = Int((Double(sent) / 1_048_576).rounded())
        let totalMB = max(1, Int((Double(total) / 1_048_576).rounded()))
        return "\(sentMB) / \(totalMB) MB"
    }

    private func startCheck() {
        guard !trimmedTarget.isEmpty else { return }
        activeTask?.cancel()
        checkedOpen = false
        filesOpen = false
        let targetText = trimmedTarget
        let nameText = trimmedName
        let dirText = trimmedDataDir.isEmpty ? nil : trimmedDataDir
        activeTask = Task { @MainActor in
            _ = await fleet.checkServerForAdd(target: targetText, name: nameText, remoteDataDir: dirText)
        }
    }

    private func startInstall(check: ServerCheckResult) {
        guard !fleet.addServerSubmitting else { return }
        activeTask?.cancel()
        let targetText = trimmedTarget
        let nameText = trimmedName
        let dirText = trimmedDataDir.isEmpty ? nil : trimmedDataDir
        activeTask = Task { @MainActor in
            _ = await fleet.installAndAddServer(
                name: nameText,
                target: targetText,
                remoteDataDir: dirText,
                check: check)
        }
    }

    private func cancelAddTask() {
        activeTask?.cancel()
        activeTask = nil
        fleet.resetAddServer(clearDraft: false)
    }

    private func clearInputsAndReset() {
        checkedOpen = false
        filesOpen = false
        fleet.resetAddServer()
    }
}

// MARK: - Subview: This Mac

struct ThisMacView: View {
    let fleet: FleetStore

    @Environment(\.palette) private var palette

    var body: some View {
        let cli = fleet.cliLinkState

        VStack(alignment: .leading, spacing: 0) {
            FittingPanelScroll(minHeight: 132) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeader(DesignCopy.Onboarding.sshTitle)
                        SshEnableSection(
                            fleet: fleet,
                            showsTurnOffWhenEnabled: true,
                            includeAccessibilityIDs: true)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)

                    Hairline()

                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeader(DesignCopy.Onboarding.cliTitle)
                        switch cli.status {
                        case _ where fleet.isCheckingCliLink:
                            OnboardingStateRow(tone: .neutral, text: OnboardingCopy.checkingThisMac)
                        case .absent, .fileInWay:
                            let inWay = cli.status == .fileInWay
                            // A link to another copy of the app is there, and leads to an older `ravine` or to none.
                            let elsewhere = cli.targetPath != nil
                            OnboardingStateRow(tone: inWay || elsewhere ? .amber : .neutral, text: DesignCopy.Onboarding.cliAbsent) {
                                ActionButton(title: DesignCopy.Onboarding.installCli, role: .secondary, size: .compact) {
                                    fleet.installCliLink()
                                }
                                .accessibilityIdentifier(RavineAccessibilityID.panelHostsInstallCli)
                            }
                            Text(verbatim: OnboardingCopy.cliText(
                                inWay ? DesignCopy.Onboarding.cliFileInWay : DesignCopy.Onboarding.cliWhy,
                                linkPath: cli.linkPath))
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink2)
                                .fixedSize(horizontal: false, vertical: true)

                        case .linked:
                            OnboardingStateRow(
                                tone: .ok,
                                text: OnboardingCopy.cliText(DesignCopy.Onboarding.cliLinked, linkPath: cli.linkPath)
                            ) {
                                ActionButton(title: DesignCopy.Onboarding.cliRemove, role: .ghost, size: .compact) {
                                    fleet.removeCliLink()
                                }
                                .accessibilityIdentifier(RavineAccessibilityID.panelHostsRemoveCli)
                            }
                            if let hint = OnboardingCopy.pathHint(linkPath: cli.linkPath) {
                                Text(verbatim: hint)
                                    .font(.ravine(.small))
                                    .foregroundStyle(palette.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        if let setupError = fleet.localSetupError {
                            OnboardingNoteBox(tone: .amber, text: setupError)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
            }

            Hairline()
            HStack {
                Text(verbatim: "Ravine \(fleet.localVersion)")
                    .font(RavineFonts.monoFont(size: 11.5))
                    .foregroundStyle(palette.ink3)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(palette.e2)
        }
        .onAppear {
            fleet.refreshLocalSshInclude()
            fleet.refreshCliLinkState()
        }
    }
}
