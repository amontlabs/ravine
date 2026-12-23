import RavineAppCore
import RavineClient
import SwiftUI

// MARK: - Environment

/// The host whose store the window shows, for the views that name computers or word secrets by
/// host (`multi-host-fleet`).
struct FleetHostContext: Equatable {
    var host: HostID = .local
    /// Root on the host can read the secrets its engine keeps.
    var secretsReadableByRoot = false
}

private struct FleetHostKey: EnvironmentKey {
    static let defaultValue = FleetHostContext()
}

private struct FleetKey: EnvironmentKey {
    static let defaultValue: FleetStore? = nil
}

extension EnvironmentValues {
    var fleetHost: FleetHostContext {
        get { self[FleetHostKey.self] }
        set { self[FleetHostKey.self] = newValue }
    }

    /// Every host the app follows; nil in views shown without one.
    var fleet: FleetStore? {
        get { self[FleetKey.self] }
        set { self[FleetKey.self] = newValue }
    }
}

extension HostReachability {
    var connectionMark: EngineConnection {
        switch self {
        case .live: .connected
        case .connecting, .updating, .updateMacApp, .noSharedProtocol, .otherEngine: .connecting
        case .offline, .updateFailed: .disconnected
        }
    }
}

// MARK: - Window

/// The window of the selected host: its own `RootShellView` over its own store, so every screen
/// of a computer reads and acts on that host's engine. A new host gets a new tree, so nothing a
/// view kept of one host's computers is shown for another's.
struct FleetWindowContent: View {
    let fleet: FleetStore
    let shell: ShellState

    var body: some View {
        let store = fleet.selectedStore
        let host = fleet.selectedHost
        RootShellView(store: store, shell: shell) { onOpenNewComputer in
            OverviewContainerView(store: store, onOpenNewComputer: onOpenNewComputer)
        } workspace: { computerId, onOpenSecrets in
            ComputerWorkspaceView(store: store, computerId: computerId, onOpenSecrets: onOpenSecrets)
        }
        .id(host)
        .environment(\.fleet, fleet)
        .environment(
            \.fleetHost,
            FleetHostContext(host: host, secretsReadableByRoot: fleet.secretsReadableByHostRoot(host)))
        .onChange(of: host, initial: true) { oldHost, newHost in
            AppKitTracerBridge.shared.setActiveStore(store)
            guard oldHost != newHost else { return }
            // Docks and confirmations name computers by number, which another host gives to others.
            shell.retainComputerDocks(in: [])
            shell.cancelConfirmation()
        }
    }
}

// MARK: - Server sidebar

/// The servers beside the stage, shown once a remote server is registered: This Mac first, then
/// each server by name, each with whether it is reached and the computers last seen on it. A
/// server not reached stays listed, its computers dimmed.
struct FleetHostSidebar: View {
    let fleet: FleetStore
    let shell: ShellState

    @Environment(\.palette) private var palette

    static let width: CGFloat = 208

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(fleet.groups) { group in
                        FleetHostGroupView(fleet: fleet, group: group)
                    }
                }
                .padding(.vertical, 10)
            }
            Hairline()
            HStack {
                ActionButton(
                    title: DesignCopy.Onboarding.hostsTitle,
                    symbol: "server.rack",
                    role: .ghost,
                    size: .compact
                ) {
                    shell.openServers(.list)
                }
                .accessibilityIdentifier(RavineAccessibilityID.hostSidebarManage)
                Spacer(minLength: 0)
                let asks = fleet.pendingAsks.count
                if asks > 0 {
                    StatusBadge(text: "\(asks) waiting", tone: .attention)
                        .help("Held requests across all servers")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
        }
        .frame(width: Self.width)
        .background(palette.e2)
        .overlay(alignment: .trailing) { Hairline(vertical: true) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.hostSidebar)
        .accessibilityLabel(DesignCopy.Onboarding.hostsTitle)
    }
}

private struct FleetHostGroupView: View {
    let fleet: FleetStore
    let group: FleetHostGroup

    @Environment(\.palette) private var palette

    private var hostSelected: Bool { fleet.selectedHost == group.host }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Button {
                fleet.select(host: group.host)
                fleet.store(for: group.host)?.showOverview()
            } label: {
                HStack(spacing: 7) {
                    ConnectionDot(connection: group.reachability.connectionMark)
                    Text(group.displayName)
                        .font(.ravine(.small, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(group.reachability.badge())
                        .font(.ravineMono(.caption))
                        .foregroundStyle(OnboardingCopy.reachabilityColor(group.reachability, palette: palette))
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                .padding(.horizontal, 10)
                .frame(height: 26)
                .contentShape(Rectangle())
                .background(
                    hostSelected && fleet.selectedStore.activeComputerId == nil ? palette.activeFill : .clear,
                    in: RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 6)
            .help(group.sshTarget.map { "ssh \($0)" } ?? group.displayName)
            .accessibilityLabel("\(group.displayName), \(group.reachability.badge())")

            ForEach(group.computers) { row in
                FleetComputerRowView(fleet: fleet, row: row)
            }
        }
    }
}

private struct FleetComputerRowView: View {
    let fleet: FleetStore
    let row: FleetComputerRow

    @Environment(\.palette) private var palette

    private var selected: Bool {
        fleet.selectedHost == row.ref.host && fleet.selectedStore.activeComputerId == row.ref.computer
    }

    var body: some View {
        Button { fleet.open(row.ref) } label: {
            HStack(spacing: 7) {
                ComputerStatusMark(state: row.state, cause: row.pauseCause, isFollowed: row.actionsEnabled)
                Text(verbatim: row.name)
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if row.waitingAsks > 0 {
                    StatusBadge(text: "\(row.waitingAsks)", tone: .attention)
                }
            }
            .padding(.leading, 26)
            .padding(.trailing, 10)
            .frame(height: 24)
            .contentShape(Rectangle())
            .background(
                selected ? palette.activeFill : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
            .opacity(row.actionsEnabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .help(row.qualifiedName)
        .accessibilityLabel(row.spokenLabel)
    }
}

extension FleetComputerRow {
    /// What VoiceOver reads for its row in the sidebar, whose own label takes the place of the
    /// mark's words.
    var spokenLabel: String {
        let state = state.workbenchWord(pauseCause)
        return actionsEnabled ? "\(qualifiedName), \(state)" : "\(qualifiedName), \(state), server offline"
    }
}

// MARK: - Servers panel

/// The floating Servers panel (`500`pt): navigates between the server list, one server's status
/// & maintenance, the 4-step Add server flow, and This Mac's SSH / CLI links.
struct HostsPanel: View {
    let fleet: FleetStore
    let shell: ShellState
    let onClose: @MainActor () -> Void

    @State private var growOpen = false
    @State private var removeAsk: String?
    @State private var uninstalling = false
    @State private var uninstallFeedback: String?
    @State private var isMounted = true

    @Environment(\.palette) private var palette

    private static let width: CGFloat = 500

    private var resolvedRoute: ServersPanelRoute {
        if case .server(let name) = shell.serversRoute,
           !fleet.remoteHosts.contains(where: { $0.name == name }) {
            return .list
        }
        return shell.serversRoute
    }

    private var headerTitle: String {
        switch resolvedRoute {
        case .list: DesignCopy.Onboarding.hostsTitle
        case .server(let name): name
        case .add: DesignCopy.Onboarding.addHost
        case .thisMac: DesignCopy.Onboarding.thisMac
        }
    }

    var body: some View {
        FloatingPanelLayer(
            width: Self.width,
            onDismiss: {
                if !uninstalling {
                    onClose()
                }
            },
            accessibilityIdentifier: RavineAccessibilityID.panelHosts,
            accessibilityTitle: DesignCopy.Onboarding.hostsTitle,
            topInset: 52,
            dimBackdrop: false
        ) {
            VStack(alignment: .leading, spacing: 0) {
                header
                Hairline()
                content
            }
            .background(palette.e3)
        }
        .onExitCommand {
            guard !uninstalling else { return }
            if !handleEscape() {
                onClose()
            }
        }
        .onAppear {
            isMounted = true
            if shell.serversRoute == .add, case .live = fleet.addServerStage {
                fleet.resetAddServer()
            }
            shell.registerInlineOverlayEscape(for: .panel(.hosts)) { handleEscape() }
            // The tracer checks the panels on screen against the one `ShellState` shows.
            AppKitTracerBridge.shared.notePanelMounted(.hosts, mounted: true)
        }
        .onDisappear {
            isMounted = false
            shell.clearInlineOverlayEscape(for: .panel(.hosts))
            ShellState.releaseOrphanedResponder()
            AppKitTracerBridge.shared.notePanelMounted(.hosts, mounted: false)
        }
        .onChange(of: shell.serversRoute) { previous, route in
            if previous == .add, route != .add {
                ShellState.releaseDismissedPanelFocus()
            }
            growOpen = false
            removeAsk = nil
            if route != .list {
                uninstallFeedback = nil
            }
            if route == .add, case .live = fleet.addServerStage {
                fleet.resetAddServer()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            if resolvedRoute != .list {
                ActionButton(
                    title: DesignCopy.Onboarding.back,
                    symbol: "chevron.left",
                    role: .ghost,
                    size: .compact
                ) {
                    guard !uninstalling else { return }
                    shell.serversRoute = .list
                }
                .disabled(uninstalling)
                .accessibilityIdentifier(RavineAccessibilityID.panelHostsBack)
            }
            Text(verbatim: headerTitle)
                .font(.ravine(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            IconButton(symbol: "xmark", title: "Close (esc)") {
                guard !uninstalling else { return }
                onClose()
            }
            .disabled(uninstalling)
            .accessibilityIdentifier(RavineAccessibilityID.panelHostsClose)
        }
        .padding(.leading, resolvedRoute == .list ? 14 : 6)
        .padding(.trailing, 8)
        .frame(height: 44)
    }

    @ViewBuilder
    private var content: some View {
        switch resolvedRoute {
        case .list:
            ServersListView(
                fleet: fleet,
                shell: shell,
                uninstallFeedback: uninstallFeedback,
                onDismissFeedback: { uninstallFeedback = nil })

        case .server(let name):
            if let host = fleet.remoteHosts.first(where: { $0.name == name }) {
                ServerDetailView(
                    fleet: fleet,
                    host: host,
                    growOpen: $growOpen,
                    removeAsk: $removeAsk,
                    uninstalling: $uninstalling
                ) { feedback in
                    guard isMounted, shell.panel == .hosts else { return }
                    uninstallFeedback = feedback
                    if shell.serversRoute == .server(name) {
                        shell.serversRoute = .list
                    }
                }
            }

        case .add:
            AddServerView(
                fleet: fleet,
                onOpenServer: { serverName in
                    fleet.select(host: .remote(serverName))
                    fleet.store(for: .remote(serverName))?.showOverview()
                    onClose()
                },
                onDone: {
                    shell.serversRoute = .list
                })

        case .thisMac:
            ThisMacView(fleet: fleet)
        }
    }

    @MainActor
    private func handleEscape() -> Bool {
        if uninstalling { return true }
        if removeAsk != nil {
            removeAsk = nil
            return true
        }
        if resolvedRoute != .list {
            shell.serversRoute = .list
            return true
        }
        return false
    }
}

// MARK: - Secrets

/// Said above a remote server's secrets: root on that server can read them.
struct FleetSecretsDisclosure: View {
    @Environment(\.fleetHost) private var fleetHost
    @Environment(\.palette) private var palette

    var body: some View {
        if fleetHost.secretsReadableByRoot {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.amberText)
                    .accessibilityHidden(true)
                Text("Root on \(fleetHost.host.displayName) can read these secrets.")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.amberWash)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(RavineAccessibilityID.secretsRootDisclosure)
        }
    }
}
