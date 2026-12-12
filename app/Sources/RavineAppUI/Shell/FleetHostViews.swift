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
        case .connecting: .connecting
        case .offline: .disconnected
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
        .onChange(of: host) { _, _ in
            // Docks and confirmations name computers by number, which another host gives to others.
            shell.retainComputerDocks(in: [])
            shell.cancelConfirmation()
        }
    }
}

// MARK: - Host list

/// The hosts beside the stage, shown once a remote host is registered: This Mac first, then each
/// host by name, each with whether it is reached and the computers last seen on it. A host not
/// reached stays listed, its computers dimmed.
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
                ActionButton(title: "Hosts", symbol: "server.rack", role: .ghost, size: .compact) {
                    shell.open(.hosts)
                }
                .accessibilityIdentifier(RavineAccessibilityID.hostSidebarManage)
                Spacer(minLength: 0)
                let asks = fleet.pendingAsks.count
                if asks > 0 {
                    StatusBadge(text: "\(asks) waiting", tone: .attention)
                        .help("Held requests on every host")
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
        .accessibilityLabel("Hosts")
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
                        .foregroundStyle(group.reachability.isLive ? palette.ink3 : palette.crimsonText)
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
                ComputerStatusMark(state: row.state)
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
        .accessibilityLabel(row.actionsEnabled ? row.qualifiedName : "\(row.qualifiedName), host offline")
    }
}

// MARK: - Hosts panel

/// The remote hosts: each with its SSH destination and whether it is reached, the command that
/// grows its XFS store, and its removal; and the form that adds one.
struct HostsPanel: View {
    let fleet: FleetStore
    let onClose: @MainActor () -> Void

    @State private var name = ""
    @State private var target = ""
    @State private var dataDir = ""
    @State private var problem: String?
    @State private var confirmingRemoval: String?
    @State private var removing: String?
    @State private var copiedGrow: String?

    @Environment(\.palette) private var palette

    private static let width: CGFloat = 440

    private var entry: HostEntry {
        let dir = dataDir.trimmingCharacters(in: .whitespaces)
        return HostEntry(
            name: name.trimmingCharacters(in: .whitespaces),
            sshTarget: target.trimmingCharacters(in: .whitespaces),
            remoteDataDir: dir.isEmpty ? nil : dir)
    }

    var body: some View {
        FloatingPanelLayer(
            width: Self.width, onDismiss: onClose, accessibilityIdentifier: RavineAccessibilityID.panelHosts,
            accessibilityTitle: "Hosts", topInset: 64, dimBackdrop: false
        ) {
            VStack(alignment: .leading, spacing: 0) {
                PanelHeader(title: "Hosts", closeAccessibilityIdentifier: RavineAccessibilityID.panelHostsClose, onClose: onClose) {
                    EmptyView()
                }
                Hairline()
                if !fleet.remoteHosts.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(fleet.remoteHosts, id: \.name) { host in
                            hostRow(host)
                            Hairline()
                        }
                    }
                }
                addForm
            }
            .background(palette.e3)
        }
        // The tracer checks the panels on screen against the one `ShellState` shows.
        .onAppear { AppKitTracerBridge.shared.notePanelMounted(.hosts, mounted: true) }
        .onDisappear { AppKitTracerBridge.shared.notePanelMounted(.hosts, mounted: false) }
    }

    private func hostRow(_ host: HostEntry) -> some View {
        let reach = fleet.reachability(of: host.id)
        let syncError = fleet.sshSyncErrors[host.id]
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ConnectionDot(connection: reach.connectionMark)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: host.name)
                        .font(.ravine(.small, weight: .semibold))
                        .foregroundStyle(palette.ink)
                    Text(verbatim: host.sshTarget)
                        .font(.ravineMono(.caption))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                Text(reach.badge())
                    .font(.ravineMono(.caption))
                    .foregroundStyle(reach.isLive ? palette.ink3 : palette.crimsonText)
                    .lineLimit(1)
                if fleet.platform(of: host.id) != .mac, let grow = fleet.storeGrowCommand(for: host.id) {
                    IconButton(
                        symbol: copiedGrow == host.name ? "checkmark" : "externaldrive.badge.plus",
                        title: "Copy: \(grow)", compact: true
                    ) {
                        Clipboard.copy(grow)
                        copiedGrow = host.name
                    }
                    .accessibilityIdentifier(RavineAccessibilityID.panelHostsGrowStore)
                }
                if confirmingRemoval == host.name {
                    ActionButton(title: "Remove", role: .destructive, size: .compact, isBusy: removing == host.name) {
                        remove(host.name)
                    }
                } else {
                    IconButton(symbol: "minus.circle", title: "Remove \(host.name)", compact: true) {
                        confirmingRemoval = host.name
                    }
                    .accessibilityIdentifier(RavineAccessibilityID.panelHostsRemove)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            if let syncError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.amberText)
                        .accessibilityHidden(true)
                    Text(verbatim: syncError)
                        .font(.ravine(.caption))
                        .foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.amberWash)
            }
        }
    }

    private var addForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader("Add host")
            HStack(spacing: 8) {
                RavineTextField(
                    placeholder: "name", text: $name, compact: true, monospaced: true,
                    accessibilityIdentifier: RavineAccessibilityID.panelHostsNameField, onSubmit: add)
                    .frame(width: 120)
                RavineTextField(
                    placeholder: "user@devbox", text: $target, compact: true, monospaced: true,
                    accessibilityIdentifier: RavineAccessibilityID.panelHostsTargetField, onSubmit: add)
            }
            RavineTextField(
                placeholder: "Data folder on the host (optional)", text: $dataDir, compact: true, monospaced: true,
                accessibilityIdentifier: RavineAccessibilityID.panelHostsDataDirField, onSubmit: add)
            HStack {
                if let problem {
                    Text(problem)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.carmine)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                ActionButton(title: "Add", role: .primary, size: .compact) { add() }
                    .disabled(entry.name.isEmpty || entry.sshTarget.isEmpty)
                    .accessibilityIdentifier(RavineAccessibilityID.panelHostsAdd)
            }
        }
        .padding(14)
        .onChange(of: name) { problem = nil }
        .onChange(of: target) { problem = nil }
        .onChange(of: dataDir) { problem = nil }
    }

    private func add() {
        do {
            try fleet.addHost(entry)
            name = ""
            target = ""
            dataDir = ""
        } catch {
            problem = error.errorDescription
        }
    }

    private func remove(_ host: String) {
        removing = host
        Task { @MainActor in
            do {
                try await fleet.removeHost(host)
            } catch {
                problem = error.localizedDescription
            }
            removing = nil
            confirmingRemoval = nil
        }
    }
}

// MARK: - Secrets

/// Said above a remote host's secrets: root on that host can read them.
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
