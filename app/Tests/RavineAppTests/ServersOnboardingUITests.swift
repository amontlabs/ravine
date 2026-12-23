import AppKit
import Foundation
import RavineClient
import SwiftUI
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// Scenario 12 (`word-server`, `server-ssh-certificate-authority`, `server-set-up-from-add-server`,
/// `server-updated-and-uninstalled`, `ravine-command-installed-from-the-app`):
/// tests `ShellState` routing, `OnboardingCopy` formatting, `JumpToPalette.serverGoToSpecs`,
/// `HostsPanel` and `FleetHostSidebar` view rendering, and `SpineSshPresentation` across states.
@Suite @MainActor struct ServersOnboardingUITests {
    private func makeFleet(
        sshEnabled: Bool = false,
        sshSymlink: Bool = false,
        cliState: LocalCliLinkState = LocalCliLinkState(
            status: .absent,
            linkPath: "/opt/homebrew/bin/ravine",
            targetPath: nil,
            dirOnPath: true),
        hosts: [HostEntry] = [],
        localVersion: String = "0.2.0"
    ) async throws -> (fleet: FleetStore, cleanup: () -> Void) {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-onb-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let registry = HostRegistry(dataDirectory: root.path)
        for host in hosts {
            try registry.add(host, nowNs: 1)
        }
        let dataDir = root.path
        let initialSsh = LocalSshIncludeState(
            state: sshEnabled ? .first : .absent,
            isSymlink: sshSymlink,
            local: sshEnabled ? .first : .absent,
            remote: sshEnabled ? .first : .absent,
            error: sshSymlink ? "symlink" : nil,
            localConfigPath: (dataDir as NSString).appendingPathComponent("ssh/config"),
            remoteConfigPath: (dataDir as NSString).appendingPathComponent("ssh/remote.conf"))

        final class Box: @unchecked Sendable {
            var ssh: LocalSshIncludeState
            var cli: LocalCliLinkState
            init(ssh: LocalSshIncludeState, cli: LocalCliLinkState) {
                self.ssh = ssh
                self.cli = cli
            }
        }
        let box = Box(ssh: initialSsh, cli: cliState)

        let localEngine = FakeEngine()
        let fleet = FleetStore(
            local: FleetHarness.store(of: localEngine),
            registry: registry,
            transportFactory: { entry in
                FakeRemoteTransport(endpoint: entry.endpoint, engine: FakeEngine(), platform: entry.cachedPlatform ?? .linux)
            },
            dataDirectory: dataDir,
            sshIncludeReader: { box.ssh },
            sshIncludeInstaller: {
                if !box.ssh.isSymlink {
                    box.ssh = LocalSshIncludeState.installed(dataDirectory: dataDir)
                }
                return box.ssh
            },
            sshIncludeUninstaller: {
                if !box.ssh.isSymlink {
                    box.ssh = LocalSshIncludeState.absent(dataDirectory: dataDir)
                }
                return box.ssh
            },
            cliLinkReader: { box.cli },
            cliLinkInstaller: {
                if box.cli.status != .fileInWay {
                    box.cli = LocalCliLinkState(
                        status: .linked,
                        linkPath: box.cli.linkPath,
                        targetPath: "/Applications/Ravine.app/Contents/Helpers/ravine",
                        dirOnPath: true)
                }
                return box.cli
            },
            cliLinkRemover: {
                if box.cli.status == .linked {
                    box.cli = LocalCliLinkState(
                        status: .absent,
                        linkPath: box.cli.linkPath,
                        targetPath: nil,
                        dirOnPath: true)
                }
                return box.cli
            },
            ravineProgramPath: "/Applications/Ravine.app/Contents/Helpers/ravine",
            localVersion: localVersion)
        await fleet.firstLocalSetupRead.value
        return (fleet, { try? FileManager.default.removeItem(at: root) })
    }

    private func renderHosted<V: View>(_ view: V, width: CGFloat = 540, height: CGFloat = 460) {
        let host = NSHostingView(
            rootView: view.frame(width: width, height: height))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width > 0)
    }

    /// Terminal does not look in `~/.local/bin` on its own, so a link there comes with what to do. Homebrew's
    /// folder needs nothing.
    @Test func aLinkInTheHomeFolderSaysWhatTerminalNeeds() async throws {
        for (path, isSaid) in [("~/.local/bin/ravine", true), ("/Users/me/.local/bin/ravine", true), ("/opt/homebrew/bin/ravine", false)] {
            let setup = try await makeFleet(cliState: LocalCliLinkState(
                status: .linked, linkPath: path, targetPath: "/Applications/Ravine.app/Contents/Helpers/ravine", dirOnPath: true))
            let hosted = HostedView(ThisMacView(fleet: setup.fleet), width: 540, height: 600)
            let linked = await hosted.settle { hosted.reads("Linked at") }
            #expect(linked)
            #expect(hosted.reads("If Terminal does not find ravine, add ~/.local/bin to your PATH.") == isSaid, "\(path)")
            hosted.close()
            setup.cleanup()
        }
    }

    /// The server the window shows is uninstalled from the Servers panel: the window goes to another
    /// host and makes its panel anew, so what was said is kept by the shell, for the panel that shows.
    @Test func whatAnUninstallSaidOutlivesTheWindowOfItsServer() async throws {
        let setup = try await makeFleet(hosts: [HostEntry(name: "devbox", sshTarget: "me@devbox")])
        defer { setup.cleanup() }
        let fleet = setup.fleet
        fleet.select(host: .remote("devbox"))
        let shell = ShellState()
        shell.openServers(.server("devbox"))
        /// The panel as the window makes it now.
        func picture() async -> Data? {
            let hosted = HostedView(HostsPanel(fleet: fleet, shell: shell) {}.id(fleet.selectedHost), width: 640, height: 480)
            defer { hosted.close() }
            await hosted.settle()
            guard let view = hosted.window.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: image)
            return image.tiffRepresentation
        }
        try await fleet.removeHost("devbox")
        #expect(fleet.selectedHost == .local, "another window, with a panel of its own")
        shell.serverRemoved("devbox", feedback: nil)
        let without = await picture()
        let again = await picture()
        #expect(without != nil && without == again, "the same panel, drawn twice")
        shell.openServers(.server("devbox"))
        shell.serverRemoved("devbox", feedback: "Uninstalled Ravine on devbox. Data folder left untouched: /home/me/.local/share/ravine")
        let with = await picture()
        #expect(shell.serversRoute == .list && with != without, "the note shows")

        // The panel closed since says nothing of it, now or when it opens again.
        shell.close(.hosts)
        #expect(shell.serversFeedback == nil)
        shell.serverRemoved("devbox", feedback: "late")
        shell.openServers(.list)
        #expect(shell.serversFeedback == nil)
    }

    @Test func shellStateRoutesAndResetsServersPanel() {
        let shell = ShellState()
        #expect(shell.serversRoute == .list)

        shell.openServers(.add)
        #expect(shell.panel == .hosts)
        #expect(shell.serversRoute == .add)

        shell.openServers(.server("devbox"))
        #expect(shell.panel == .hosts)
        #expect(shell.serversRoute == .server("devbox"))

        shell.openServers(.thisMac)
        #expect(shell.panel == .hosts)
        #expect(shell.serversRoute == .thisMac)

        shell.close(.hosts)
        #expect(shell.panel == nil)
        #expect(shell.serversRoute == .list)

        shell.openServers(.add)
        shell.open(.jumpTo)
        #expect(shell.panel == .jumpTo)
        #expect(shell.serversRoute == .list, "leaving Servers for another panel resets serversRoute")
    }

    @Test func onboardingCopyFormatsAndSubstitutesCliLinkPath() {
        #expect(CopyTemplate.fill(DesignCopy.Onboarding.planReadyTitle, ["host": "gpu-box"]) == "gpu-box is ready")
        #expect(
            CopyTemplate.fill(
                DesignCopy.Onboarding.hostNewer,
                ["localVersion": "0.2.0", "remoteVersion": "0.3.0"])
                == "Update Ravine on this Mac (0.2.0 → 0.3.0). ssh still works.")

        #expect(
            OnboardingCopy.cliText(DesignCopy.Onboarding.cliWhy, linkPath: "/opt/homebrew/bin/ravine")
                == DesignCopy.Onboarding.cliWhy)
        #expect(
            OnboardingCopy.cliText(DesignCopy.Onboarding.cliLinked, linkPath: "/usr/local/bin/ravine")
                == "Linked at /usr/local/bin/ravine")
        #expect(
            OnboardingCopy.cliText(DesignCopy.Onboarding.cliFileInWay, linkPath: "/Users/me/.local/bin/ravine")
                == "/Users/me/.local/bin/ravine already exists. Left untouched.")

        // L2: systemDisplay normalizes OS casing across ServerCheckResult and noteSeen.
        #expect(OnboardingCopy.systemDisplay(os: "linux", arch: "x86_64") == "Linux x86_64")
        #expect(OnboardingCopy.systemDisplay(os: "Linux", arch: "x86_64") == "Linux x86_64")
        #expect(OnboardingCopy.systemDisplay(os: "darwin", arch: "arm64") == "macOS arm64")
        #expect(OnboardingCopy.systemDisplay(os: "Darwin", arch: "arm64") == "macOS arm64")
        #expect(OnboardingCopy.systemDisplay(os: nil, arch: nil) == nil)

        // H2: updateMacAppNote handles both unknown (nil) and known newer remote versions.
        #expect(
            OnboardingCopy.updateMacAppNote(hostName: "devbox", localVersion: "0.2.0", remoteVersion: nil)
                == "Update Ravine on this Mac (0.2.0 → newer). ssh still works.")
        #expect(
            OnboardingCopy.updateMacAppNote(hostName: "devbox", localVersion: "0.2.0", remoteVersion: "0.2.0")
                == "Update Ravine on this Mac (0.2.0 → newer). ssh still works.")
        #expect(
            OnboardingCopy.updateMacAppNote(hostName: "devbox", localVersion: "0.2.0", remoteVersion: "0.3.0")
                == "Update Ravine on this Mac (0.2.0 → 0.3.0). ssh still works.")

        // L1: progressFraction reports 0 (not 15%) when bytesTotal == 0.
        #expect(AddServerView.progressFraction(for: ServerInstallProgress(phase: .programs, bytesSent: 0, bytesTotal: 0)) == 0)
        #expect(AddServerView.progressFraction(for: ServerInstallProgress(phase: .programs, bytesSent: 50, bytesTotal: 100)) == 0.15)
        #expect(AddServerView.progressFraction(for: ServerInstallProgress(phase: .runtime, bytesSent: 0, bytesTotal: 0)) == 0.30)
        #expect(AddServerView.progressFraction(for: ServerInstallProgress(phase: .service, bytesSent: 0, bytesTotal: 0)) == 0.95)

        // M1: inlineErrorMessage ignores "symlink" and maps real errors to readable copy.
        let symlinkState = LocalSshIncludeState(
            state: .absent, isSymlink: true, local: .absent, remote: .absent, error: "symlink",
            localConfigPath: "/tmp/config", remoteConfigPath: "/tmp/remote.conf")
        #expect(SshEnableSection.inlineErrorMessage(for: symlinkState) == nil)
        let permState = LocalSshIncludeState(
            state: .absent, isSymlink: false, local: .absent, remote: .absent, error: "writable_by_others",
            localConfigPath: "/tmp/config", remoteConfigPath: "/tmp/remote.conf")
        #expect(SshEnableSection.inlineErrorMessage(for: permState) == "~/.ssh/config is writable by others.")
    }

    @Test func reachabilityBadgeColorsFollowUpdatingNewerAndOfflineStates() {
        for scheme in [ColorScheme.dark, .light] {
            let palette = Palette(scheme: scheme)
            #expect(OnboardingCopy.reachabilityColor(.live, palette: palette) == palette.ink3)
            #expect(OnboardingCopy.reachabilityColor(.connecting, palette: palette) == palette.ink3)
            #expect(OnboardingCopy.reachabilityColor(.updating(from: "0.1.4", to: "0.2.0"), palette: palette) == palette.amberText)
            #expect(OnboardingCopy.reachabilityColor(.updateMacApp(localVersion: "0.2.0", remoteVersion: "0.3.0"), palette: palette) == palette.amberText)
            #expect(OnboardingCopy.reachabilityColor(.offline(lastSeenNs: nil), palette: palette) == palette.crimsonText)
        }
    }

    @Test func jumpToPaletteOffersServerOnboardingDestinationsByState() async throws {
        let setupOff = try await makeFleet(
            sshEnabled: false,
            cliState: LocalCliLinkState(status: .absent, linkPath: "/opt/homebrew/bin/ravine", dirOnPath: true))
        defer { setupOff.cleanup() }

        let specsOff = JumpToPalette.serverGoToSpecs(fleet: setupOff.fleet)
        #expect(specsOff.map(\.title) == [
            DesignCopy.Onboarding.hostsTitle,
            DesignCopy.Onboarding.addHost,
            DesignCopy.Onboarding.thisMac,
            DesignCopy.Onboarding.enableSsh,
            DesignCopy.Onboarding.installCli,
        ])
        #expect(specsOff.last?.detail == DesignCopy.Onboarding.thisMac)

        _ = await setupOff.fleet.enableLocalSsh().value
        _ = await setupOff.fleet.installCliLink().value
        let specsOn = JumpToPalette.serverGoToSpecs(fleet: setupOff.fleet)
        #expect(specsOn.map(\.title) == [
            DesignCopy.Onboarding.hostsTitle,
            DesignCopy.Onboarding.addHost,
            DesignCopy.Onboarding.thisMac,
        ])
    }

    /// A server that needs a change says what is missing, and gives a command only when it does all of
    /// that; a refused uninstall says why.
    @Test func aServerThatNeedsAChangeOrRefusesOneSaysWhatToDo() {
        let command = "ssh -t me@devbox 'sudo usermod -aG kvm $USER && sudo loginctl enable-linger $USER'"
        let noKvm = OnboardingCopy.rootStep(
            ServerCheckResult(outcome: .rootNeeded, kvmOk: false, kvmDetail: "/dev/kvm not found: this server cannot run computers"),
            hostName: "devbox", version: "0.2.0")
        #expect(noKvm.title == "devbox needs a change first" && noKvm.command == nil)
        #expect(noKvm.lines == ["Virtualization must be turned on for this server: it has no /dev/kvm.", "Then check again."])
        let ext4 = OnboardingCopy.rootStep(
            ServerCheckResult(outcome: .rootNeeded, cowOk: false, cowDetail: "ext4 (no reflink)", rootCommand: command),
            hostName: "devbox", version: "0.2.0")
        #expect(ext4.command == nil && ext4.lines.first?.contains("XFS or Btrfs") == true)
        let root = OnboardingCopy.rootStep(
            ServerCheckResult(outcome: .rootNeeded, kvmOk: false, kvmDetail: "/dev/kvm permission denied", lingerOk: false, rootCommand: command),
            hostName: "devbox", version: "0.2.0")
        #expect(root.title == "Root needed on devbox" && root.command == command)
        #expect(root.lines.count == 2 && root.lines.last == "Run as root on devbox, then check again.")

        #expect(OnboardingCopy.uninstallFailure(ServerUninstallResult(outcome: .failed), hostName: "devbox") == "Uninstall failed on devbox.")
        #expect(OnboardingCopy.uninstallFailure(
            ServerUninstallResult(
                outcome: .failed, detail: "An install is still finishing on this server, so nothing was removed. Try again in a few minutes."),
            hostName: "devbox")
            == "Uninstall failed on devbox. An install is still finishing on devbox, so nothing was removed. Try again in a few minutes.")
        #expect(OnboardingCopy.uninstallFailure(
            ServerUninstallResult(outcome: .failed, detail: "the engine is still running, so nothing was removed"), hostName: "devbox")
            == "Uninstall failed on devbox. The engine is still running, so nothing was removed.")
    }

    @Test func hostsPanelAndSidebarRenderAcrossAllRoutesAndStates() async throws {
        let host = HostEntry(name: "devbox", sshTarget: "me@devbox", arch: "x86_64", os: "Linux")
        let setup = try await makeFleet(sshEnabled: false, hosts: [host])
        defer { setup.cleanup() }
        let shell = ShellState()

        renderHosted(FleetHostSidebar(fleet: setup.fleet, shell: shell), width: 208, height: 420)

        shell.openServers(.list)
        renderHosted(HostsPanel(fleet: setup.fleet, shell: shell) { shell.close(.hosts) })

        shell.openServers(.server("devbox"))
        renderHosted(HostsPanel(fleet: setup.fleet, shell: shell) { shell.close(.hosts) })

        shell.openServers(.add)
        renderHosted(HostsPanel(fleet: setup.fleet, shell: shell) { shell.close(.hosts) })

        shell.openServers(.thisMac)
        renderHosted(HostsPanel(fleet: setup.fleet, shell: shell) { shell.close(.hosts) })

        // Verify symlink manual state, enabled+symlink state, and file-in-way CLI state render cleanly.
        let symSetup = try await makeFleet(
            sshEnabled: false,
            sshSymlink: true,
            cliState: LocalCliLinkState(status: .fileInWay, linkPath: "/usr/local/bin/ravine", dirOnPath: true))
        defer { symSetup.cleanup() }
        renderHosted(ThisMacView(fleet: symSetup.fleet))

        let symEnabledSetup = try await makeFleet(
            sshEnabled: true,
            sshSymlink: true,
            cliState: LocalCliLinkState(status: .linked, linkPath: "/opt/homebrew/bin/ravine", targetPath: "/Applications/Ravine.app/Contents/Helpers/ravine", dirOnPath: true))
        defer { symEnabledSetup.cleanup() }
        renderHosted(ThisMacView(fleet: symEnabledSetup.fleet))

        // H5: draft inputs persist on FleetStore across navigating away from Add server.
        setup.fleet.addServerTarget = "me@gpu-box"
        setup.fleet.addServerName = "gpu"
        setup.fleet.addServerShowOptions = true
        shell.openServers(.list)
        shell.openServers(.add)
        #expect(setup.fleet.addServerTarget == "me@gpu-box")
        #expect(setup.fleet.addServerName == "gpu")
        #expect(setup.fleet.addServerShowOptions)
        setup.fleet.resetAddServer(clearDraft: false)
        #expect(setup.fleet.addServerTarget == "me@gpu-box")
        setup.fleet.resetAddServer()
        #expect(setup.fleet.addServerTarget.isEmpty)
        #expect(setup.fleet.addServerName.isEmpty)
        #expect(!setup.fleet.addServerShowOptions)
    }

    @Test func everyServerAccessibilityIdIsInAllStaticAndDocumentedInReadme() throws {
        let staticIds = Set(RavineAccessibilityID.allStatic)
        let requiredIds = [
            RavineAccessibilityID.topBarSshPopover,
            RavineAccessibilityID.panelHosts,
            RavineAccessibilityID.panelHostsClose,
            RavineAccessibilityID.panelHostsBack,
            RavineAccessibilityID.panelHostsThisMac,
            RavineAccessibilityID.panelHostsAddServer,
            RavineAccessibilityID.panelHostsNameField,
            RavineAccessibilityID.panelHostsTargetField,
            RavineAccessibilityID.panelHostsDataDirField,
            RavineAccessibilityID.panelHostsAdd,
            RavineAccessibilityID.panelHostsRemove,
            RavineAccessibilityID.panelHostsRemoveFromMac,
            RavineAccessibilityID.panelHostsUninstall,
            RavineAccessibilityID.panelHostsGrowStore,
            RavineAccessibilityID.panelHostsInstallAndAdd,
            RavineAccessibilityID.panelHostsCheckAgain,
            RavineAccessibilityID.panelHostsOpenHost,
            RavineAccessibilityID.panelHostsEnableSsh,
            RavineAccessibilityID.panelHostsDisableSsh,
            RavineAccessibilityID.panelHostsInstallCli,
            RavineAccessibilityID.panelHostsRemoveCli,
            RavineAccessibilityID.hostSidebar,
            RavineAccessibilityID.hostSidebarManage,
        ]
        for id in requiredIds {
            #expect(staticIds.contains(id), "\(id) missing from allStatic")
        }
        let readme = try String(
            contentsOf: TerminologyTests.repository.appendingPathComponent("app/README.md"),
            encoding: .utf8)
        for id in requiredIds {
            #expect(readme.contains("`\(id)`"), "\(id) missing from app/README.md")
        }
    }
}
