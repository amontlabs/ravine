import AppKit
import RavineAppCore
import RavineClient

/// What this Mac offers to reach its computers from a terminal: one `Include` line in `~/.ssh/config`,
/// and the `ravine` command on the `PATH`. Each says how it stands, and what its button changes.
final class ThisMacView: PanelPane {
    private typealias Copy = DesignCopy.Onboarding
    private typealias ID = RavineAccessibilityID
    private let page = ServersPage()

    init(_ model: ShellModel) {
        super.init(model, background: nil)
        pin(page)
    }

    /// What is on this Mac is read again each time the page shows.
    override func mounted(_ isMounted: Bool) {
        guard isMounted else { return }
        model.fleet.refreshLocalSshInclude()
        model.fleet.refreshCliLinkState()
    }

    override func update() {
        let fleet = model.fleet
        page.body.show([.heading(Copy.sshTitle)] + Self.ssh(fleet) + [.line, .heading(Copy.cliTitle)] + Self.cli(fleet))
        page.foot.row.show([.text("Ravine \(fleet.localVersion)", .ink3, size: Plex.Size.caption, face: .mono, lines: 1), .gap])
    }

    private static func ssh(_ fleet: FleetStore) -> [PanelBlock] {
        let include = fleet.localSshInclude
        var blocks: [PanelBlock]
        if fleet.isCheckingLocalSsh {
            blocks = [.state(.neutral, OnboardingCopy.checkingThisMac)]
        } else if include.isEnabled, include.isSymlink {
            // Ravine does not write through a link: the line is taken out by hand.
            blocks = [.state(.ok, Copy.sshEnabled), .text("~/.ssh/config is a symlink. Edit it directly to remove Ravine's Include line.")]
        } else if include.isEnabled {
            blocks = [.state(.ok, Copy.sshEnabled, .button(Copy.sshTurnOff, .subtle, id: ID.panelHostsDisableSsh) { fleet.disableLocalSsh() })]
        } else {
            blocks = offer(fleet, id: ID.panelHostsEnableSsh)
        }
        if let error = ThisMacView.inlineErrorMessage(for: include) { blocks.append(.note(.attention, error)) }
        return blocks
    }

    /// What turns SSH on while it is off: a button, or the line to write by hand.
    static func offer(_ fleet: FleetStore, id: String) -> [PanelBlock] {
        let include = fleet.localSshInclude
        if fleet.isCheckingLocalSsh { return [.state(.neutral, OnboardingCopy.checkingThisMac)] }
        guard !include.needsManualEdit else {
            return [.state(.attention, Copy.sshManualTitle), .text(Copy.sshManualWhy), .command(include.includeLine)]
        }
        return [.state(.neutral, Copy.sshAbsent, .button(Copy.enableSsh, .primary, id: id) { fleet.enableLocalSsh() }), .text(Copy.enableSshWhy)]
    }

    private static func cli(_ fleet: FleetStore) -> [PanelBlock] {
        let link = fleet.cliLinkState
        var blocks: [PanelBlock]
        if fleet.isCheckingCliLink {
            blocks = [.state(.neutral, OnboardingCopy.checkingThisMac)]
        } else if link.status == .linked {
            let remove = PanelBlock.button(Copy.cliRemove, .subtle, id: ID.panelHostsRemoveCli) { fleet.removeCliLink() }
            blocks = [.state(.ok, OnboardingCopy.cliText(Copy.cliLinked, linkPath: link.linkPath), remove)]
            if let hint = OnboardingCopy.pathHint(linkPath: link.linkPath) { blocks.append(.text(hint)) }
        } else {
            // A file in the way is left alone; a link to another copy of the app leads to an older `ravine` or to none.
            let inWay = link.status == .fileInWay, warns = inWay || link.targetPath != nil
            let install = PanelBlock.button(Copy.installCli, id: ID.panelHostsInstallCli) { fleet.installCliLink() }
            blocks = [
                .state(warns ? .attention : .neutral, Copy.cliAbsent, install),
                .text(OnboardingCopy.cliText(inWay ? Copy.cliFileInWay : Copy.cliWhy, linkPath: link.linkPath)),
            ]
        }
        if let error = fleet.localSetupError { blocks.append(.note(.attention, error)) }
        return blocks
    }
}

// MARK: - Its words

extension ThisMacView {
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
