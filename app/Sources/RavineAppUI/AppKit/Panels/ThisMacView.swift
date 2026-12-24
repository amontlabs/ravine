import AppKit
import RavineAppCore
import RavineClient

/// What this Mac offers to reach its computers from a terminal: one `Include` line in `~/.ssh/config`,
/// and the `ravine` command on the `PATH`. Each says how it stands, and what its button changes.
final class AppKitThisMacView: PanelPane {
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
        var blocks = [PanelBlock.heading(Copy.sshTitle)] + ssh(fleet)
        blocks += [.line, .heading(Copy.cliTitle)]
        page.body.show(blocks + cli(fleet))
        page.foot.row.show([.text("Ravine \(fleet.localVersion)", .ink3, size: Plex.Size.caption, face: .mono, lines: 1), .gap])
    }

    private func button(_ title: String, _ style: OpticalButton.Style, _ id: String, _ press: @escaping @MainActor () -> Void) -> OpticalButton {
        OpticalButton(title, style: style, compact: true, id: id, onPress: press)
    }

    private func ssh(_ fleet: FleetStore) -> [PanelBlock] {
        let include = fleet.localSshInclude
        var blocks: [PanelBlock]
        if fleet.isCheckingLocalSsh {
            blocks = [.state(.neutral, OnboardingCopy.checkingThisMac)]
        } else if include.isEnabled, include.isSymlink {
            // Ravine does not write through a link: the line is taken out by hand.
            blocks = [.state(.ok, Copy.sshEnabled), .text("~/.ssh/config is a symlink. Edit it directly to remove Ravine's Include line.")]
        } else if include.isEnabled {
            blocks = [.state(.ok, Copy.sshEnabled, button(Copy.sshTurnOff, .subtle, ID.panelHostsDisableSsh) { fleet.disableLocalSsh() })]
        } else if include.needsManualEdit {
            blocks = [.state(.amber, Copy.sshManualTitle), .text(Copy.sshManualWhy), .command(include.includeLine)]
        } else {
            let enable = button(Copy.enableSsh, .primary, ID.panelHostsEnableSsh) { fleet.enableLocalSsh() }
            blocks = [.state(.neutral, Copy.sshAbsent, enable), .text(Copy.enableSshWhy)]
        }
        if let error = SshEnableSection.inlineErrorMessage(for: include) { blocks.append(.note(.amber, error)) }
        return blocks
    }

    private func cli(_ fleet: FleetStore) -> [PanelBlock] {
        let link = fleet.cliLinkState
        var blocks: [PanelBlock]
        if fleet.isCheckingCliLink {
            blocks = [.state(.neutral, OnboardingCopy.checkingThisMac)]
        } else if link.status == .linked {
            let remove = button(Copy.cliRemove, .subtle, ID.panelHostsRemoveCli) { fleet.removeCliLink() }
            blocks = [.state(.ok, OnboardingCopy.cliText(Copy.cliLinked, linkPath: link.linkPath), remove)]
            if let hint = OnboardingCopy.pathHint(linkPath: link.linkPath) { blocks.append(.text(hint)) }
        } else {
            // A file in the way is left alone; a link to another copy of the app leads to an older `ravine` or to none.
            let inWay = link.status == .fileInWay, warns = inWay || link.targetPath != nil
            let install = button(Copy.installCli, .raised, ID.panelHostsInstallCli) { fleet.installCliLink() }
            blocks = [
                .state(warns ? .amber : .neutral, Copy.cliAbsent, install),
                .text(OnboardingCopy.cliText(inWay ? Copy.cliFileInWay : Copy.cliWhy, linkPath: link.linkPath)),
            ]
        }
        if let error = fleet.localSetupError { blocks.append(.note(.amber, error)) }
        return blocks
    }
}
