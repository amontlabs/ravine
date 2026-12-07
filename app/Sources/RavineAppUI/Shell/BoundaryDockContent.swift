import RavineAppCore
import RavineClient
import SwiftUI

/// The boundary of one computer in the 360pt right dock, as the engine has it now whatever span
/// the workspace shows: its network mode, the hosts it may reach, the hosts it was seen reaching
/// or refused, its ports and its attached secrets. A change sent and not done yet shows as a
/// dashed ghost knob or row; what the engine holds moves only when the engine says so.
struct BoundaryDockContent: View {
    let store: RavineStore
    let shell: ShellState
    let computer: ComputerRow

    @Environment(\.palette) private var palette

    var body: some View {
        // The row as the engine has it now: the dock stays open while the computer changes.
        let row = store.projection?.computer(computer.id) ?? computer
        let ports = (store.projection?.ports ?? []).filter { $0.computer == row.id }.sorted { $0.guestPort < $1.guestPort }
        let ghosts = BoundaryGhosts(actions: store.actions.underWay, computer: row.id, ports: ports)
        let freshness = SettingsFreshness(store.connectionState)
        let held = store.computerIsHeld(row.id)

        VStack(spacing: 0) {
            PanelHeader(title: "Boundary", closesOnEscape: false, onClose: { shell.closeDock(for: .computer(row.id)) }) {
                HStack(spacing: 6) {
                    StatusBadge(text: freshness.title, tone: freshness.tone, mono: false)
                        .help(freshness.help)
                    Text(row.name)
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .machinedRecess(radius: Metrics.Radius.badge)
                }
                .padding(.trailing, 4)
            }
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !store.connectionState.isLive {
                        WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
                    } else if held {
                        WorkspaceNotice(symbol: "hourglass", text: store.computerBusyTitle(row), tone: .attention)
                    }
                    BoundaryModeSection(store: store, computer: row, ghosts: ghosts, held: held)
                    BoundaryAllowedSection(store: store, computer: row, ghosts: ghosts)
                    BoundarySeenSection(store: store, computer: row)
                    BoundaryPortsSection(store: store, computer: row, ports: ports, ghosts: ghosts)
                    BoundarySecretsSection(store: store, computer: row, ghosts: ghosts) {
                        shell.openDock(.secrets(returnToBoundary: true), for: .computer(row.id))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .workspaceHardScrollTop()
        }
        .background(palette.e2)
        .task(id: WorkspaceReload(id: computer.id, store: store)) {
            guard store.connectionState.isLive else { return }
            await store.loadHosts(computer: computer.id)
        }
    }
}

// MARK: - What is under way

/// The changes of one computer's boundary that were sent and are not done, read from the
/// actions under way: what each asked, never what the engine holds. A secret shows by its
/// number and the variable it is to be read under, never by its value.
struct BoundaryGhosts: Equatable {
    struct OpenPort: Equatable {
        let guestPort: UInt16
        let kind: PortKind
    }

    struct Attach: Equatable {
        let secretId: UInt64
        let envVar: String
    }

    /// The mode asked, while it is under way.
    var mode: NetworkMode?
    /// The mode change may or may not have been carried out.
    var modeIsUnknown = false
    var allowing: [String] = []
    var revoking: [String] = []
    var opening: [OpenPort] = []
    var closing: [UInt16] = []
    var attaching: [Attach] = []
    var detaching: [UInt64] = []

    init() {}

    /// `ports` are this computer's open ports: a close names its port by the engine's number,
    /// which only they tie to the computer.
    init(actions: [ActionUnderWay], computer: UInt64, ports: [PortRow]) {
        let portIds = Set(ports.filter { $0.computer == computer }.map(\.id))
        for action in actions {
            let ours: Bool = if case .port(let id) = action.key { portIds.contains(id) } else { action.key.computer == computer }
            guard ours, let intent = action.intent else { continue }
            switch intent {
            case .setNetworkMode(let mode):
                self.mode = mode
                modeIsUnknown = action.isUnknown
            case .allowHost(let host): allowing.append(host)
            case .revokeHost(let host): revoking.append(host)
            case .openPort(let port, let kind): opening.append(OpenPort(guestPort: port, kind: kind))
            case .closePort(let port): closing.append(port)
            case .attachSecret(let secret, let envVar): attaching.append(Attach(secretId: secret, envVar: envVar))
            case .detachSecret(let secret): detaching.append(secret)
            case .addSecret, .deleteSecret, .setUpComputer, .forkComputer, .createCheckpoint, .restoreCheckpoint, .lifecycle:
                continue
            }
        }
    }
}

// MARK: - Seen and refused

/// A host the computer was seen reaching or was refused, and that is not allowed now: from the
/// engine's lists and from the `host_reached` facts of the record held.
struct BoundarySeenHost: Equatable, Identifiable {
    let host: String
    /// How often the record says it was refused or reached.
    var refused = 0
    var reached = 0
    /// The engine lists it as refused.
    var listedRefused = false
    /// The time of its first line in the record held.
    var firstSeenNs: Int64?

    var id: String { host }

    var isRefused: Bool { refused > 0 || listedRefused }

    /// `refused 3×`, `reached 2×`, or `refused` or `seen` when the record held has no line of it.
    var summary: String {
        if refused > 0 { return "refused \(refused)×" }
        if reached > 0 { return "reached \(reached)×" }
        return listedRefused ? "refused" : "seen"
    }

    /// The hosts seen or refused and not in `allowed`, the one first seen last on top, then
    /// those the record held does not show, by name. A port written after the host is dropped:
    /// a host is allowed by its name.
    static func build(lists: HostLists?, lines: [RecordLine], allowed: [String]) -> [BoundarySeenHost] {
        let allowedSet = Set(allowed)
        var byHost: [String: BoundarySeenHost] = [:]
        for line in lines where line.kind == .hostReached && line.is == .fact {
            guard let raw = line.fields["host"]?.stringValue else { continue }
            let host = bare(raw)
            guard !allowedSet.contains(host) else { continue }
            var entry = byHost[host] ?? BoundarySeenHost(host: host)
            if line.fields["denied"]?.boolValue == true { entry.refused += 1 } else { entry.reached += 1 }
            entry.firstSeenNs = min(entry.firstSeenNs ?? line.timeNs, line.timeNs)
            byHost[host] = entry
        }
        for host in lists?.denied ?? [] where !allowedSet.contains(bare(host)) {
            byHost[bare(host), default: BoundarySeenHost(host: bare(host))].listedRefused = true
        }
        for host in lists?.seen ?? [] where !allowedSet.contains(bare(host)) && byHost[bare(host)] == nil {
            byHost[bare(host)] = BoundarySeenHost(host: bare(host))
        }
        return byHost.values.sorted { a, b in
            switch (a.firstSeenNs, b.firstSeenNs) {
            case (let x?, let y?) where x != y: x > y
            case (.some, nil): true
            case (nil, .some): false
            default: a.host < b.host
            }
        }
    }

    /// `api.example.com` of `api.example.com:443`.
    static func bare(_ host: String) -> String {
        guard let colon = host.lastIndex(of: ":"), !host[host.index(after: colon)...].isEmpty,
              host[host.index(after: colon)...].allSatisfy(\.isNumber),
              !host[..<colon].contains(":")
        else { return host }
        return String(host[..<colon])
    }
}

// MARK: - Sections

/// A section title with an optional count, as the dock writes them.
private struct BoundarySectionTitle<Trailing: View>: View {
    let title: String
    var count: Int?
    @ViewBuilder var trailing: Trailing

    @Environment(\.palette) private var palette

    var body: some View {
        SectionHeader(title: title) {
            HStack(spacing: 6) {
                if let count {
                    Text(verbatim: "\(count)")
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink3)
                }
                Spacer(minLength: 0)
                trailing
            }
        }
    }
}

extension BoundarySectionTitle where Trailing == EmptyView {
    init(_ title: String, count: Int? = nil) {
        self.init(title: title, count: count) { EmptyView() }
    }
}

/// A row of the dock: what the engine holds, in one line, with its action at the end.
private struct BoundaryRow<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 8) {
            leading
            Spacer(minLength: 6)
            trailing
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
    }
}

private struct BoundaryModeSection: View {
    let store: RavineStore
    let computer: ComputerRow
    let ghosts: BoundaryGhosts
    let held: Bool

    @Environment(\.palette) private var palette

    var body: some View {
        let key = ActionKey.networkMode(computer: computer.id)
        let change = store.actions[key]
        let history = store.projection?.history
        VStack(alignment: .leading, spacing: 8) {
            BoundarySectionTitle("Network mode")
            SegmentedGhostControl(
                options: [.closed, .limited, .open], active: computer.networkMode, pending: ghosts.mode,
                title: \.title, compact: true,
                pendingText: ghosts.modeIsUnknown ? "Outcome unknown" : DesignCopy.Progress.mode
            ) { mode in
                guard change == nil else { return }
                store.submit(.setNetworkMode(computer: computer.id, mode: mode), history: history)
            }
            .disabled(!store.connectionState.isLive || held)
            .accessibilityLabel("Network mode")
            Text(computer.networkMode.summary)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
                .lineLimit(2)
            if let problem = store.lastProblem(key) {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
            }
        }
    }
}

private struct BoundaryAllowedSection: View {
    let store: RavineStore
    let computer: ComputerRow
    let ghosts: BoundaryGhosts

    @State private var newHost = ""
    /// The host this form sent, until the field is edited again.
    @State private var mine: Submission?
    @Environment(\.palette) private var palette

    var body: some View {
        let allowed = computer.hosts.sorted()
        let history = store.projection?.history
        let sent = store.sent(mine)
        VStack(alignment: .leading, spacing: 6) {
            BoundarySectionTitle("Allowed hosts", count: allowed.count)
            if allowed.isEmpty && ghosts.allowing.isEmpty {
                Text(computer.networkMode == .limited ? "None: the computer reaches nothing" : "None")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
            }
            ForEach(allowed, id: \.self) { host in
                let key = ActionKey.host(computer: computer.id, host: host)
                BoundaryRow {
                    Text(host)
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                } trailing: {
                    ActionButton(title: "Revoke", role: .ghost, size: .compact, isBusy: store.actions[key] != nil) {
                        store.submit(.revokeHost(computer: computer.id, host: host), history: history)
                    }
                    .disabled(!store.connectionState.isLive)
                }
                if let problem = store.lastProblem(key) {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
                }
            }
            ForEach(ghosts.allowing.filter { !allowed.contains($0) }, id: \.self) { host in
                GhostPendingRow(progress: DesignCopy.Progress.allow, subject: host)
            }
            ForEach(ghosts.revoking.filter { allowed.contains($0) }, id: \.self) { host in
                GhostPendingRow(progress: DesignCopy.Progress.revoke, subject: host)
            }
            HStack(spacing: 6) {
                RavineTextField(placeholder: "host.example.com", text: $newHost, compact: true, monospaced: true) {
                    allow(history: history)
                }
                ActionButton(title: "Allow", role: .secondary, size: .compact, isBusy: busy) {
                    allow(history: history)
                }
                .disabled(trimmed.isEmpty || !store.connectionState.isLive)
            }
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            }
        }
        // The field is cleared once the host is allowed, and only if it still holds that host;
        // on a refusal it keeps the text.
        .onChange(of: sent?.isDone == true) { _, done in
            guard done, case .started(let id)? = mine, case .ended(let ended)? = store.actions[id],
                  case .host(_, let host) = ended.key
            else { return }
            if trimmed == host { newHost = "" }
            mine = nil
        }
        .onChange(of: newHost) { mine = nil }
    }

    private var trimmed: String { newHost.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Busy while this form's host is being allowed, or the host typed is being changed.
    private var busy: Bool {
        store.sent(mine)?.isBusy == true || store.actions[.host(computer: computer.id, host: trimmed)] != nil
    }

    private func allow(history: String?) {
        guard !busy, !trimmed.isEmpty else { return }
        mine.record(store.submit(.allowHost(computer: computer.id, host: trimmed), history: history))
    }
}

private struct BoundarySeenSection: View {
    let store: RavineStore
    let computer: ComputerRow

    @Environment(\.palette) private var palette

    var body: some View {
        let lists = store.hostsByComputer[computer.id]
        let feed = store.feed(computer.id)
        let _ = feed.logVersion
        let seen = BoundarySeenHost.build(
            lists: lists?.value, lines: feed.log.lines, allowed: computer.hosts)
        let history = store.projection?.history
        VStack(alignment: .leading, spacing: 6) {
            BoundarySectionTitle(title: "Seen, not allowed") {
                if lists?.isLoading == true {
                    BusySpinner(size: 10, color: palette.ink3)
                } else if lists?.value != nil, lists?.error == nil {
                    IconButton(symbol: "arrow.clockwise", title: "Read again", compact: true) {
                        Task { await store.loadHosts(computer: computer.id) }
                    }
                    .disabled(!store.connectionState.isLive)
                }
            }
            // A read that failed is said, even over the lists an older read left: those may no
            // longer stand.
            if let error = lists?.error {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                ActionButton(title: "Try again", role: .secondary, size: .compact) {
                    Task { await store.loadHosts(computer: computer.id) }
                }
                .disabled(!store.connectionState.isLive || lists?.isLoading == true)
            }
            if let reason = lists?.unsupportedReason {
                WorkspaceNotice(symbol: "info.circle", text: reason)
            } else if lists?.value == nil, lists?.error == nil, seen.isEmpty {
                if store.connectionState.isLive {
                    WorkspaceLoadingLine(text: "Reading the hosts")
                } else {
                    Text("None read")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                }
            } else if seen.isEmpty {
                Text("None")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
            }
            ForEach(seen) { entry in
                let key = ActionKey.host(computer: computer.id, host: entry.host)
                BoundaryRow {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.host)
                            .font(.ravineMono(.small))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        HStack(spacing: 4) {
                            Text(entry.summary)
                                .foregroundStyle(entry.isRefused ? palette.carmine : palette.ink2)
                            if let first = entry.firstSeenNs {
                                Text(verbatim: "· first seen \(WorkspaceFormat.clock(WorkspaceFormat.date(ns: first)))")
                                    .foregroundStyle(palette.ink3)
                            }
                        }
                        .font(.ravine(.caption))
                        .lineLimit(1)
                    }
                } trailing: {
                    ActionButton(title: "Allow", role: .secondary, size: .compact, isBusy: store.actions[key] != nil) {
                        store.submit(.allowHost(computer: computer.id, host: entry.host), history: history)
                    }
                    .disabled(!store.connectionState.isLive)
                }
                .frame(height: 36)
                if let problem = store.lastProblem(key) {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
                }
            }
        }
    }
}

private struct BoundaryPortsSection: View {
    let store: RavineStore
    let computer: ComputerRow
    let ports: [PortRow]
    let ghosts: BoundaryGhosts

    @State private var guestPort = ""
    @State private var kind: PortKind = .forward
    /// The port this form opened, until the field is edited again.
    @State private var mine: Submission?
    @Environment(\.palette) private var palette

    var body: some View {
        let history = store.projection?.history
        let sent = store.sent(mine)
        VStack(alignment: .leading, spacing: 6) {
            BoundarySectionTitle("Ports", count: ports.count)
            if ports.isEmpty && ghosts.opening.isEmpty {
                Text("None open")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
            }
            ForEach(ports, id: \.id) { port in
                let key = ActionKey.port(port.id)
                BoundaryRow {
                    HStack(spacing: 6) {
                        Text(verbatim: "\(port.guestPort) → localhost:\(port.hostPort)")
                            .font(.ravineMono(.small))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .textSelection(.enabled)
                        StatusBadge(text: port.kind.boundaryTitle, mono: false)
                        if port.state != .open {
                            StatusBadge(text: port.state.workspaceTitle, mono: false)
                        }
                    }
                } trailing: {
                    ActionButton(
                        title: "Close", role: .ghost, size: .compact,
                        isBusy: store.actions[key] != nil || port.state == .closing
                    ) {
                        store.submit(.closePort(port: port.id), history: history)
                    }
                    .disabled(!store.connectionState.isLive)
                }
                if let problem = store.lastProblem(key) {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
                }
            }
            ForEach(ghosts.opening.filter { open in !ports.contains { $0.guestPort == open.guestPort } }, id: \.guestPort) { open in
                GhostPendingRow(progress: DesignCopy.Progress.openPort, subject: "\(open.guestPort) · \(open.kind.boundaryTitle)")
            }
            ForEach(ghosts.closing, id: \.self) { port in
                GhostPendingRow(progress: DesignCopy.Progress.closePort, subject: "\(port)")
            }
            HStack(spacing: 6) {
                RavineTextField(placeholder: "port", text: $guestPort, compact: true, monospaced: true) {
                    open(history: history)
                }
                .frame(width: 76)
                SegmentedGhostControl(
                    options: [PortKind.forward, .oneshotCallback], active: kind, title: \.boundaryTitle, compact: true
                ) { kind = $0 }
                .accessibilityLabel("Port kind")
                ActionButton(title: "Open", role: .secondary, size: .compact, isBusy: busy) {
                    open(history: history)
                }
                .disabled(port == nil || !store.connectionState.isLive)
            }
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            }
        }
        // The field is cleared once the port is open, and only if it still holds that port and
        // kind; on a refusal it keeps the number.
        .onChange(of: sent?.isDone == true) { _, done in
            guard done, case .started(let id)? = mine, case .ended(let ended)? = store.actions[id],
                  case .newPort(let c, let sentPort) = ended.key
            else { return }
            let opened = store.projection?.ports.first { $0.computer == c && $0.guestPort == sentPort }
            if port == sentPort, opened?.kind == kind { guestPort = "" }
            mine = nil
        }
        .onChange(of: guestPort) { mine = nil }
        .onChange(of: kind) { mine = nil }
    }

    private var port: UInt16? {
        guard let value = UInt16(guestPort.trimmingCharacters(in: .whitespaces)), value > 0 else { return nil }
        return value
    }

    /// Busy while this form's port is being opened, or the port typed is.
    private var busy: Bool {
        store.sent(mine)?.isBusy == true || port.map { store.actions[.newPort(computer: computer.id, guestPort: $0)] != nil } == true
    }

    private func open(history: String?) {
        guard !busy, let port else { return }
        mine.record(store.submit(
            .openPort(computer: computer.id, guestPort: port, kind: kind), history: history))
    }
}

private struct BoundarySecretsSection: View {
    let store: RavineStore
    let computer: ComputerRow
    let ghosts: BoundaryGhosts
    let onAllSecrets: @MainActor () -> Void

    @State private var picked = HistoryPick<UInt64>()
    @State private var envVar = ""
    /// The attachment this form sent, until the form is edited again.
    @State private var mine: Submission?
    @Environment(\.palette) private var palette

    var body: some View {
        let secrets = store.projection?.secrets ?? []
        let attachments = (store.projection?.attachments ?? []).filter { $0.computer == computer.id }
        let attachedIds = Set(attachments.map(\.secret))
        let pendingIds = Set(ghosts.attaching.map(\.secretId))
        let free = secrets.filter { !attachedIds.contains($0.id) && !pendingIds.contains($0.id) }.sorted { $0.name < $1.name }
        let history = store.projection?.history
        let chosen = pick(in: free, history: history)
        let sent = store.sent(mine)
        let name: (UInt64) -> String = { id in secrets.first { $0.id == id }?.name ?? "#\(id)" }
        VStack(alignment: .leading, spacing: 6) {
            BoundarySectionTitle(title: "Secrets attached", count: attachments.count) {
                Button(action: onAllSecrets) {
                    HStack(spacing: 4) {
                        Text("All secrets")
                        KeyCap(text: "⌘5")
                    }
                }
                .buttonStyle(ActionButtonStyle(role: .ghost, compact: true))
                .focusEffectDisabled()
            }
            if attachments.isEmpty && ghosts.attaching.isEmpty {
                Text("None")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
            }
            ForEach(attachments, id: \.secret) { attachment in
                let key = ActionKey.attachment(secret: attachment.secret, computer: computer.id)
                VStack(alignment: .leading, spacing: 4) {
                    BoundaryRow {
                        HStack(spacing: 5) {
                            Text(name(attachment.secret))
                                .font(.ravine(.small, weight: .medium))
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(verbatim: "→")
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink3)
                            Text(attachment.envVar)
                                .font(.ravineMono(.small))
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    } trailing: {
                        ActionButton(title: "Detach", role: .ghost, size: .compact, isBusy: store.actions[key] != nil) {
                            store.submit(.detachSecret(secret: attachment.secret, computer: computer.id), history: history)
                        }
                        .disabled(!store.connectionState.isLive)
                    }
                    ShellCopyPill(
                        text: "ravine-secret-\(attachment.secret)", symbol: "doc.on.doc", title: "Copy placeholder")
                        .padding(.horizontal, 8)
                }
                .padding(.bottom, 4)
                if let problem = store.lastProblem(key) {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
                }
            }
            ForEach(ghosts.attaching.filter { !attachedIds.contains($0.secretId) }, id: \.secretId) { attach in
                GhostPendingRow(progress: DesignCopy.Progress.attach, subject: "\(name(attach.secretId)) → \(attach.envVar)")
            }
            ForEach(ghosts.detaching.filter { attachedIds.contains($0) }, id: \.self) { secret in
                GhostPendingRow(progress: DesignCopy.Progress.detach, subject: name(secret))
            }
            if !free.isEmpty {
                HStack(spacing: 6) {
                    MachinedMenuPicker(
                        selection: Binding(
                            get: { picked.value(in: history) },
                            set: { picked.set($0, in: history) }
                        ),
                        items: free.map { .init(value: $0.id, title: $0.name) },
                        placeholder: "Secret", compact: true, maxWidth: 120, accessibilityTitle: "Secret")
                    RavineTextField(placeholder: "ENV_VAR", text: $envVar, compact: true, monospaced: true) {
                        attach(free: free, history: history)
                    }
                    ActionButton(title: "Attach", role: .secondary, size: .compact, isBusy: store.sent(mine)?.isBusy == true) {
                        attach(free: free, history: history)
                    }
                    .disabled(chosen == nil || trimmed.isEmpty || !store.connectionState.isLive)
                }
            }
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            }
        }
        // The form is cleared once the secret is attached; on a refusal it keeps what it holds.
        .onChange(of: sent?.isDone == true) { _, done in
            guard done else { return }
            picked.set(nil, in: history)
            envVar = ""
            mine = nil
        }
        .onChange(of: history) {
            picked.set(nil, in: history)
            envVar = ""
            mine = nil
        }
        .onChange(of: picked.value(in: history)) { mine = nil }
        .onChange(of: envVar) { mine = nil }
    }

    private var trimmed: String { envVar.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The secret picked, while it can still be attached here.
    private func pick(in free: [SecretRow], history: String?) -> UInt64? {
        picked.value(in: history).flatMap { id in free.contains { $0.id == id } ? id : nil }
    }

    private func attach(free: [SecretRow], history: String?) {
        guard store.sent(mine)?.isBusy != true, let secret = pick(in: free, history: history), !trimmed.isEmpty else { return }
        mine.record(store.submit(
            .attachSecret(secret: secret, computer: computer.id, envVar: trimmed), history: history))
    }
}

extension PortKind {
    /// The kind as the dock writes it: `Forward` or `Callback`.
    var boundaryTitle: String {
        switch self {
        case .forward: "Forward"
        case .oneshotCallback: "Callback"
        }
    }
}
