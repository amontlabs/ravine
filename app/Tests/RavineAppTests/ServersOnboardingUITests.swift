import AppKit
import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// Scenario 12 (`word-server`, `server-ssh-certificate-authority`, `server-set-up-from-add-server`,
/// `server-updated-and-uninstalled`, `ravine-command-installed-from-the-app`):
/// tests `ShellState` routing, `OnboardingCopy` formatting, `JumpToPalette.serverGoToSpecs`,
/// `ServersPanel` and `HostSidebar` on screen, and `SpineSshPresentation` across states.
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
    ) async throws -> (fleet: FleetStore, cleanup: () async -> Void) {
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

        let initialHosts: [HostID] = [.local] + hosts.map(\.id)
        let sim = FleetSim(initialHosts: initialHosts)
        let hostConfigs: [(id: HostID, config: PresenterHostConfig)] =
            [(.local, .local(dataDirectory: dataDir))] + hosts.map { ($0.id, $0.presenterConfig) }
        let bridge = try PresenterBridge(client: sim.backend, hosts: hostConfigs)
        bridge.sync()
        let fleet = FleetStore(
            bridge: bridge,
            registry: registry,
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
        fleet.sync()
        await fleet.firstLocalSetupRead.value
        return (fleet, {
            await fleet.stopRemoteHosts()
            try? await fleet.bridge.close()
            try? FileManager.default.removeItem(at: root)
        })
    }

    /// Terminal does not look in `~/.local/bin` on its own, so a link there comes with what to do. Homebrew's
    /// folder needs nothing.
    @Test func aLinkInTheHomeFolderSaysWhatTerminalNeeds() async throws {
        for (path, isSaid) in [("~/.local/bin/ravine", true), ("/Users/me/.local/bin/ravine", true), ("/opt/homebrew/bin/ravine", false)] {
            let setup = try await makeFleet(cliState: LocalCliLinkState(
                status: .linked, linkPath: path, targetPath: "/Applications/Ravine.app/Contents/Helpers/ravine", dirOnPath: true))
            let hosted = HostedView(ThisMacView(ShellModel(fleet: setup.fleet, shell: ShellState())), width: 540, height: 600)
            let linked = await hosted.settle { hosted.reads("Linked at") }
            #expect(linked)
            #expect(hosted.reads("If Terminal does not find ravine, add ~/.local/bin to your PATH.") == isSaid, "\(path)")
            hosted.close()
            await setup.cleanup()
        }
    }

    /// The server the window shows is uninstalled from the Servers panel: the window goes to another
    /// host and makes its panel anew, so what was said is kept by the shell, for the panel that shows.
    @Test func whatAnUninstallSaidOutlivesTheWindowOfItsServer() async throws {
        let setup = try await makeFleet(hosts: [HostEntry(name: "devbox", sshTarget: "me@devbox")])
        let fleet = setup.fleet
        fleet.select(host: .remote("devbox"))
        let shell = ShellState()
        shell.openServers(.server("devbox"))
        /// Whether the panel, made anew as the window makes it, says what the uninstall left.
        func says(_ words: String) async -> Bool {
            let hosted = HostedView(ServersPanel(ShellModel(fleet: fleet, shell: shell)), width: 500, height: 480)
            defer { hosted.close() }
            await hosted.settle(for: 5)
            #expect(hosted.reads(DesignCopy.Onboarding.thisMac), "the list shows")
            return hosted.reads(words)
        }
        try await fleet.removeHost("devbox")
        #expect(fleet.selectedHost == .local, "another window, with a panel of its own")
        shell.serverRemoved("devbox", feedback: nil)
        #expect(await !says("Uninstalled Ravine"))
        shell.openServers(.server("devbox"))
        shell.serverRemoved("devbox", feedback: "Uninstalled Ravine on devbox. Data folder left untouched: /home/me/.local/share/ravine")
        #expect(await says("Uninstalled Ravine on devbox. Data folder left untouched: /home/me/.local/share/ravine"))
        #expect(shell.serversRoute == .list)

        // The panel closed since says nothing of it, now or when it opens again.
        shell.close(.hosts)
        #expect(shell.serversFeedback == nil)
        shell.serverRemoved("devbox", feedback: "late")
        shell.openServers(.list)
        #expect(shell.serversFeedback == nil)
        await setup.cleanup()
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
        #expect(ThisMacView.inlineErrorMessage(for: symlinkState) == nil)
        let permState = LocalSshIncludeState(
            state: .absent, isSymlink: false, local: .absent, remote: .absent, error: "writable_by_others",
            localConfigPath: "/tmp/config", remoteConfigPath: "/tmp/remote.conf")
        #expect(ThisMacView.inlineErrorMessage(for: permState) == "~/.ssh/config is writable by others.")
    }

    @Test func reachabilityBadgeColorsFollowUpdatingNewerAndOfflineStates() {
        #expect(ServersPanel.paint(.live) == .ink3)
        #expect(ServersPanel.paint(.connecting) == .ink3)
        #expect(ServersPanel.paint(.updating(from: "0.1.4", to: "0.2.0")) == .amberText)
        #expect(ServersPanel.paint(.updateMacApp(localVersion: "0.2.0", remoteVersion: "0.3.0")) == .amberText)
        #expect(ServersPanel.paint(.offline(lastSeenNs: nil)) == .carmine)
    }

    @Test func jumpToPaletteOffersServerOnboardingDestinationsByState() async throws {
        let setupOff = try await makeFleet(
            sshEnabled: false,
            cliState: LocalCliLinkState(status: .absent, linkPath: "/opt/homebrew/bin/ravine", dirOnPath: true))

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
        await setupOff.cleanup()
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

    @Test func theServersPanelAndTheSidebarShowEveryPageAndState() async throws {
        let host = HostEntry(name: "devbox", sshTarget: "me@devbox", arch: "x86_64", os: "Linux")
        let setup = try await makeFleet(sshEnabled: false, hosts: [host])
        let shell = ShellState(), model = ShellModel(fleet: setup.fleet, shell: shell)

        let sidebar = HostedView(HostSidebar(model), width: HostSidebar.width, height: 420)
        await sidebar.settle { sidebar.reads("devbox") }
        #expect(sidebar.reads("This Mac") && sidebar.reads("devbox") && sidebar.button(DesignCopy.Onboarding.hostsTitle) != nil)
        sidebar.close()

        let panel = HostedView(ServersPanel(model), width: ServersPanel.width, height: 460)
        for (route, id) in [
            (ServersPanelRoute.list, RavineAccessibilityID.panelHostsAddServer), (.server("devbox"), RavineAccessibilityID.panelHostsRemove),
            (.add, RavineAccessibilityID.panelHostsTargetField), (.thisMac, RavineAccessibilityID.panelHostsEnableSsh),
        ] {
            shell.openServers(route)
            #expect(await panel.settle { panel.seen.contains { $0.accessibilityIdentifier() == id } }, "\(route) has \(id)")
            let back = panel.seen.contains { $0.accessibilityIdentifier() == RavineAccessibilityID.panelHostsBack }
            #expect(back == (route != .list), "\(route)")
        }
        panel.close()

        /// The page of this Mac with SSH read through a link to a config of the person's own.
        func thisMac(sshEnabled: Bool, _ cli: LocalCliLinkState) async throws -> (hosted: HostedView, cleanup: () async -> Void) {
            let made = try await makeFleet(sshEnabled: sshEnabled, sshSymlink: true, cliState: cli)
            let hosted = HostedView(ThisMacView(ShellModel(fleet: made.fleet, shell: ShellState())), width: 500, height: 460)
            return (hosted, made.cleanup)
        }
        let inWay = try await thisMac(sshEnabled: false, LocalCliLinkState(status: .fileInWay, linkPath: "/usr/local/bin/ravine", dirOnPath: true))
        #expect(await inWay.hosted.settle { inWay.hosted.reads("/usr/local/bin/ravine already exists. Left untouched.") })
        #expect(inWay.hosted.reads(DesignCopy.Onboarding.sshManualWhy) && inWay.hosted.button(DesignCopy.Onboarding.enableSsh) == nil)
        inWay.hosted.close()
        await inWay.cleanup()
        let linked = try await thisMac(sshEnabled: true, LocalCliLinkState(
            status: .linked, linkPath: "/opt/homebrew/bin/ravine", targetPath: "/Applications/Ravine.app/Contents/Helpers/ravine", dirOnPath: true))
        #expect(await linked.hosted.settle { linked.hosted.reads("Linked at /opt/homebrew/bin/ravine") })
        #expect(linked.hosted.reads("Edit it directly to remove") && linked.hosted.button(DesignCopy.Onboarding.sshTurnOff) == nil)
        #expect(linked.hosted.seen.contains { $0.accessibilityIdentifier() == RavineAccessibilityID.panelHostsRemoveCli })
        linked.hosted.close()
        await linked.cleanup()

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
        await setup.cleanup()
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
