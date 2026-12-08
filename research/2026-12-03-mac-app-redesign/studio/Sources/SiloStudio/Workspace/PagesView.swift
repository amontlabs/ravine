import AppKit
import SwiftUI

// The two pages that show what is in force now, not what was recorded: the settings of one
// computer, and the secrets Silo keeps for all of them. Neither is scoped in time, so neither
// shows the checkpoint spine.

// MARK: - Shared pieces

@MainActor
private func pageCopy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

/// `Just now`, `4m ago`, `2h ago`, `3d ago`.
private func pageRelativeTime(_ date: Date, now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date).rounded()))
    if seconds < 45 { return "Just now" }
    let minutes = max(1, seconds / 60)
    if minutes < 60 { return "\(minutes)m ago" }
    let hours = minutes / 60
    if hours < 24 { return "\(hours)h ago" }
    return "\(hours / 24)d ago"
}

/// `14:03:22`, on the Mac's own clock.
private func pageClockTime(_ date: Date) -> String {
    let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
    return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
}

/// The 40pt header of a page. While the sidebar is collapsed the window's own buttons and the
/// sidebar button sit over its leading edge, so its content starts after them.
private struct PageHeader<Leading: View, Trailing: View>: View {
    private let coordinator: PresentationCoordinator
    private let leading: Leading
    private let trailing: Trailing

    @Environment(\.palette) private var palette

    init(
        coordinator: PresentationCoordinator,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.coordinator = coordinator
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: Space.sm) {
            leading
            Spacer(minLength: Space.sm)
            trailing
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, Space.md)
        .frame(height: StudioMetrics.headerHeight)
        .background(palette.plane)
        .overlay(alignment: .bottom) { Hairline() }
        .studioAnimation(.move, value: coordinator.sidebarVisible)
    }

    private var leadingInset: CGFloat {
        if coordinator.sidebarVisible { return Space.lg }
        return coordinator.isFullScreen ? Space.md : coordinator.trafficLightTrailingInset + 36
    }
}

/// Says in a page's header that the app is not reading the engine live, which is why the
/// page's controls are off. It draws nothing while the connection is live.
private struct PageConnectionChip: View {
    let state: EngineConnectionState

    @Environment(\.palette) private var palette

    var body: some View {
        if let text {
            HStack(spacing: 6) {
                ConnectionMark(state: state)
                Text(text)
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
            .fixedSize()
        }
    }

    private var text: String? {
        switch state {
        case .live: nil
        case .syncing: "Reading…"
        case .disconnected: "Not connected"
        }
    }
}

/// Architectural section of a settings or secrets page: crisp semibold heading, optional quiet
/// tabular count and concise factual detail, optional trailing accessory, and its content.
private struct PageSection<Accessory: View, Content: View>: View {
    private let title: String
    private let count: Int?
    private let detail: String?
    private let accessory: Accessory
    private let content: Content

    @Environment(\.palette) private var palette

    init(
        title: String,
        count: Int? = nil,
        detail: String? = nil,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.count = count
        self.detail = detail
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                HStack(spacing: Space.sm) {
                    Text(title)
                        .studioFont(.body, weight: .semibold)
                        .foregroundStyle(palette.ink)
                        .accessibilityAddTraits(.isHeader)
                    if let count {
                        Text("\(count)")
                            .studioFont(.monoMeta, weight: .regular)
                            .foregroundStyle(palette.ink3)
                    }
                    Spacer(minLength: Space.sm)
                    accessory
                }
                .frame(minHeight: 20)

                if let detail {
                    Text(detail)
                        .studioFont(.meta)
                        .foregroundStyle(palette.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            content
        }
    }
}

extension PageSection where Accessory == EmptyView {
    fileprivate init(
        title: String,
        count: Int? = nil,
        detail: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.init(title: title, count: count, detail: detail, accessory: { EmptyView() }, content: content)
    }
}

/// Calm grouped hairline surface anchoring list rows so left-to-right scanning stays effortless
/// across wide columns without heavy card chrome.
private struct PageListGroup<Content: View>: View {
    private let content: Content

    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)

        VStack(spacing: Space.none) {
            content
        }
        .clipShape(shape)
        .background(shape.fill(palette.surfaceSubtle))
        .overlay(shape.strokeBorder(palette.line, lineWidth: pixel))
    }
}

/// One quiet line where a section has nothing to list.
private struct PageNote: View {
    let text: String

    @Environment(\.palette) private var palette

    var body: some View {
        Text(text)
            .studioFont(.meta)
            .foregroundStyle(palette.ink3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: StudioMetrics.compactControlHeight, alignment: .leading)
    }
}

/// Why what was typed in the field above was not sent.
private struct PageProblem: View {
    let text: String

    @Environment(\.palette) private var palette

    var body: some View {
        Text(text)
            .studioFont(.meta)
            .foregroundStyle(palette.crimsonText)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Machined inline copy-well: one hairline-bordered field holding a selectable mono command or
/// placeholder with an integrated trailing Copy button that morphs to a checkmark on copy.
private struct PageCopyWell: View {
    let text: String
    var symbol: String? = nil
    var isBusy: Bool = false
    let onCopy: @MainActor () -> Void

    @State private var copied = false
    @State private var hoveringButton = false
    @FocusState private var buttonFocused: Bool
    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        HStack(spacing: Space.none) {
            HStack(spacing: Space.sm) {
                if let symbol {
                    StudioIcon(symbol, size: .sm)
                        .foregroundStyle(palette.ink3)
                }
                Text(text)
                    .studioFont(.mono)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, Space.md)
            .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)

            Hairline(vertical: true)

            Button {
                guard !isBusy else { return }
                onCopy()
                copied = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
            } label: {
                ZStack {
                    HStack(spacing: Space.xs + Space.xxs) {
                        StudioIcon(copied ? "checkmark" : "doc.on.doc", size: .xs)
                            .foregroundStyle(copied ? palette.emeraldText : (hoveringButton ? palette.ink : palette.ink2))
                        Text(copied ? "Copied" : "Copy")
                            .studioFont(.meta, weight: .medium)
                            .foregroundStyle(copied ? palette.emeraldText : (hoveringButton ? palette.ink : palette.ink2))
                    }
                    .opacity(isBusy ? 0 : 1)

                    if isBusy {
                        BusySpinner(size: IconSize.sm.points, color: palette.ink2)
                    }
                }
                .padding(.horizontal, Space.md)
                .frame(minWidth: 78, minHeight: 32, maxHeight: 32)
                .background(hoveringButton && !isBusy ? palette.hover : palette.surfaceSubtle.opacity(0.65))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($buttonFocused)
            .disabled(isBusy)
            .onHover { hoveringButton = $0 }
            .studioAnimation(.hover, value: hoveringButton)
            .studioAnimation(.tactile, value: copied)
            .help("Copy \(text)")
            .accessibilityLabel(copied ? "Copied" : "Copy")
        }
        .clipShape(shape)
        .background(shape.fill(palette.field))
        .overlay(shape.strokeBorder(palette.lineStrong, lineWidth: pixel))
        .overlay {
            FocusRing(visible: buttonFocused, radius: Radius.control)
        }
    }
}

/// The hairline between two sections, with balanced architectural room around it.
private struct PageDivider: View {
    var body: some View {
        Hairline()
            .padding(.vertical, Space.xl)
    }
}

// MARK: - Computer settings

/// The settings of one computer: its network and the hosts it may reach, its ports, how to
/// reach it over SSH, the secrets it holds, and its lifecycle. Everything here is the state in
/// force, read live from the engine.
public struct ComputerSettingsPageView: View {
    private let computerId: UInt64
    private let store: StudioStore
    private let coordinator: PresentationCoordinator

    /// The mode that was sent and is not yet in force.
    @State private var pendingMode: NetworkMode?
    @State private var hostDraft = ""
    @State private var hostProblem: String?
    @State private var isAllowingDraft = false
    @State private var portDraft = ""
    @State private var portKind: PortKind = .forward
    @State private var portProblem: String?
    @State private var isOpeningPort = false
    @State private var closingPorts: Set<UInt64> = []
    @State private var detachingSecrets: Set<UInt64> = []
    @State private var isCopyingSSH = false
    @Environment(\.palette) private var palette

    public init(computerId: UInt64, store: StudioStore, coordinator: PresentationCoordinator) {
        self.computerId = computerId
        self.store = store
        self.coordinator = coordinator
    }

    /// Nothing is sent while the app is not reading the engine live.
    private var canEdit: Bool { store.connection.isLive }

    public var body: some View {
        let peer = store.computer(computerId)

        VStack(spacing: Space.none) {
            PageHeader(coordinator: coordinator) {
                SiloButton(
                    title: peer?.name ?? store.computerName(computerId),
                    symbol: "arrow.left",
                    role: .ghost,
                    size: .compact
                ) {
                    store.closeComputerSettings()
                }
                .help("Back to the computer")
                SiloKeycap(text: "Esc")
                Hairline(vertical: true)
                    .frame(height: 14)
                    .padding(.horizontal, Space.xs)
                Text("Settings")
                    .studioFont(.headerTitle)
                    .foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
            } trailing: {
                PageConnectionChip(state: store.connection)
            }

            if let peer {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.none) {
                        networkSection(peer)
                        PageDivider()
                        allowedHostsSection(peer)
                        PageDivider()
                        seenHostsSection(peer)
                        PageDivider()
                        portsSection(peer)
                        PageDivider()
                        sshSection(peer)
                        PageDivider()
                        secretsSection(peer)
                        PageDivider()
                        lifecycleSection(peer)
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(.horizontal, Space.lg)
                    .padding(.vertical, Space.xxl)
                    .frame(maxWidth: .infinity)
                }
            } else {
                StatePlaceholder(
                    symbol: "desktopcomputer",
                    title: "Computer unavailable",
                    detail: "Choose another computer from the sidebar or return to Overview.",
                    actionTitle: "Open Overview"
                ) {
                    store.showOverview()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    // MARK: Network

    private func networkSection(_ peer: PeerComputer) -> some View {
        PageSection(title: "Network") {
            HStack(spacing: Space.md) {
                SiloSegmentedControl(
                    options: NetworkMode.allCases,
                    selection: Binding(
                        get: { pendingMode ?? peer.networkMode },
                        set: { setMode($0, from: peer.networkMode) }
                    ),
                    title: { $0.title },
                    compact: false
                )
                .disabled(!canEdit)
                if pendingMode != nil {
                    EngineBusyMark(connected: store.connection.isConnected, color: palette.ink3)
                }
                // The mode in force, which is not the one just sent until the engine says so.
                Text(peer.networkMode.summary)
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Space.none)
            }
        }
    }

    private func setMode(_ mode: NetworkMode, from current: NetworkMode) {
        guard mode != current, pendingMode == nil else { return }
        pendingMode = mode
        Task {
            await store.setNetworkMode(computer: computerId, mode: mode)
            pendingMode = nil
        }
    }

    // MARK: Allowed hosts

    private func allowedHostsSection(_ peer: PeerComputer) -> some View {
        let limited = peer.networkMode == .limited

        return PageSection(
            title: "Allowed hosts",
            count: peer.allowedHosts.isEmpty ? nil : peer.allowedHosts.count
        ) {
            if !limited {
                PageNote(text: "The network is \(peer.networkMode.title), so this list is not in use.")
            } else if peer.allowedHosts.isEmpty {
                PageNote(text: "No allowed hosts yet.")
            }

            if !peer.allowedHosts.isEmpty {
                PageListGroup {
                    ForEach(Array(peer.allowedHosts.enumerated()), id: \.element) { index, host in
                        if index > 0 {
                            Hairline()
                        }
                        SiloListRow(height: 36, horizontalPadding: Space.md, cornerRadius: 0) {
                            HStack(spacing: Space.sm) {
                                Text(host)
                                    .studioFont(.mono)
                                    .foregroundStyle(limited ? palette.ink : palette.ink2)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: Space.sm)
                                if limited {
                                    SiloButton(
                                        title: "Revoke",
                                        role: .ghost,
                                        size: .compact,
                                        isBusy: store.busyHostKeys.contains("\(computerId):\(host)")
                                    ) {
                                        Task { await store.revokeHost(computer: computerId, host: host) }
                                    }
                                    .disabled(!canEdit)
                                }
                            }
                        }
                    }
                }
            }

            if limited {
                HStack(spacing: Space.sm) {
                    SiloTextField(
                        placeholder: "host.example.com",
                        text: $hostDraft,
                        monospaced: true,
                        onSubmit: submitHost
                    )
                    .frame(maxWidth: 320)
                    SiloButton(title: "Allow", isBusy: isAllowingDraft, action: submitHost)
                        .disabled(hostDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Spacer(minLength: Space.none)
                }
                .disabled(!canEdit)
                .onChange(of: hostDraft) { _, _ in hostProblem = nil }

                if let hostProblem {
                    PageProblem(text: hostProblem)
                }
            }
        }
    }

    private func submitHost() {
        let host = hostDraft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty, !isAllowingDraft, canEdit, let peer = store.computer(computerId) else { return }
        guard Self.isHostName(host) else {
            hostProblem = "Enter a host name, like api.github.com."
            return
        }
        guard !peer.allowedHosts.contains(host) else {
            hostProblem = "\(host) is already allowed."
            return
        }
        hostProblem = nil
        isAllowingDraft = true
        Task {
            // The text stays in the field until the engine has answered.
            await store.allowHost(computer: computerId, host: host)
            isAllowingDraft = false
            hostDraft = ""
        }
    }

    /// A bare host name: no scheme, no path, no port.
    private static func isHostName(_ text: String) -> Bool {
        guard let first = text.first, let last = text.last, first != ".", last != ".", first != "-" else {
            return false
        }
        return text.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
    }

    // MARK: Seen and denied hosts

    private func seenHostsSection(_ peer: PeerComputer) -> some View {
        let limited = peer.networkMode == .limited

        return PageSection(
            title: "Seen and denied hosts",
            count: peer.seenDeniedHosts.isEmpty ? nil : peer.seenDeniedHosts.count
        ) {
            if peer.seenDeniedHosts.isEmpty {
                PageNote(text: "No other hosts seen.")
            } else {
                // The times are told from now, so the rows are read again as time passes.
                TimelineView(.periodic(from: .now, by: 30)) { timeline in
                    PageListGroup {
                        ForEach(Array(peer.seenDeniedHosts.enumerated()), id: \.element.id) { index, seen in
                            if index > 0 {
                                Hairline()
                            }
                            SiloListRow(height: 36, horizontalPadding: Space.md, cornerRadius: 0) {
                                SeenHostRowContent(
                                    seen: seen,
                                    lastSeen: pageRelativeTime(seen.lastSeen, now: timeline.date),
                                    isBusy: store.busyHostKeys.contains("\(computerId):\(seen.host)"),
                                    // Only a Limited network has a list a host can be added to.
                                    canAllow: canEdit && limited,
                                    needsLimited: !limited
                                ) {
                                    Task { await store.allowHost(computer: computerId, host: seen.host) }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Ports

    private func portsSection(_ peer: PeerComputer) -> some View {
        PageSection(
            title: "Ports",
            count: peer.ports.isEmpty ? nil : peer.ports.count
        ) {
            if peer.ports.isEmpty {
                PageNote(text: "No open ports.")
            } else {
                PageListGroup {
                    ForEach(Array(peer.ports.enumerated()), id: \.element.id) { index, port in
                        if index > 0 {
                            Hairline()
                        }
                        SiloListRow(height: 36, horizontalPadding: Space.md, cornerRadius: 0) {
                            HStack(spacing: Space.md) {
                                Text("localhost:\(String(port.hostPort)) → :\(String(port.guestPort))")
                                    .studioFont(.mono)
                                    .foregroundStyle(palette.ink)
                                    .lineLimit(1)
                                    .frame(width: 212, alignment: .leading)
                                SiloBadge(text: port.kind.title, tone: .neutral, mono: false)
                                    .fixedSize()
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(port.state == .open ? palette.emerald : palette.ink3)
                                        .frame(width: 6, height: 6)
                                    Text(port.state.title)
                                        .studioFont(.meta)
                                        .foregroundStyle(palette.ink2)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: Space.sm)
                                SiloButton(
                                    title: "Close",
                                    role: .ghost,
                                    size: .compact,
                                    isBusy: closingPorts.contains(port.id)
                                ) {
                                    closePort(port.id)
                                }
                                .disabled(!canEdit)
                            }
                            .accessibilityElement(children: .contain)
                        }
                    }
                }
            }

            HStack(spacing: Space.sm) {
                SiloTextField(
                    placeholder: "Guest port",
                    text: $portDraft,
                    monospaced: true,
                    onSubmit: submitPort
                )
                .frame(width: 120)
                SiloMenuButton(title: "Port kind", chrome: .bordered, compact: false, items: { portKindItems() }) {
                    SiloMenuLabel(title: portKind.title)
                }
                SiloButton(title: "Open port", isBusy: isOpeningPort, action: submitPort)
                    .disabled(portDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer(minLength: Space.none)
            }
            .disabled(!canEdit)
            .onChange(of: portDraft) { _, _ in portProblem = nil }

            if let portProblem {
                PageProblem(text: portProblem)
            }
        }
    }

    private func portKindItems() -> [StudioMenuItem] {
        PortKind.allCases.map { kind in
            .action(title: kind.title, checked: kind == portKind) {
                portKind = kind
            }
        }
    }

    private func submitPort() {
        let text = portDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isOpeningPort, canEdit, let peer = store.computer(computerId) else { return }
        guard let port = UInt16(text), port > 0 else {
            portProblem = "Enter a port from 1 to 65535."
            return
        }
        guard !peer.ports.contains(where: { $0.guestPort == port }) else {
            portProblem = "Port \(String(port)) is already open."
            return
        }
        portProblem = nil
        isOpeningPort = true
        let kind = portKind
        Task {
            await store.openPort(computer: computerId, guestPort: port, kind: kind)
            isOpeningPort = false
            portDraft = ""
        }
    }

    private func closePort(_ id: UInt64) {
        guard !closingPorts.contains(id) else { return }
        closingPorts.insert(id)
        Task {
            await store.closePort(computer: computerId, portId: id)
            closingPorts.remove(id)
        }
    }

    // MARK: SSH

    private func sshSection(_ peer: PeerComputer) -> some View {
        PageSection(title: "SSH") {
            VStack(alignment: .leading, spacing: Space.sm) {
                PageCopyWell(text: peer.sshCommand, symbol: "terminal", isBusy: isCopyingSSH) {
                    isCopyingSSH = true
                    Task {
                        await store.copySSH(computer: computerId)
                        isCopyingSSH = false
                    }
                }
                .frame(maxWidth: 420)

                HStack(spacing: Space.md) {
                    HStack(spacing: Space.xs + Space.xxs) {
                        StudioIcon(peer.sshConfigInstalled ? "checkmark" : "minus", size: .xs)
                            .foregroundStyle(peer.sshConfigInstalled ? palette.emerald : palette.ink3)
                        Text(peer.sshConfigInstalled ? "SSH config installed" : "SSH config not installed")
                    }
                    Text("·")
                        .foregroundStyle(palette.ink3)
                        .accessibilityHidden(true)
                    HStack(spacing: Space.xs) {
                        Text("User")
                            .foregroundStyle(palette.ink3)
                        Text(peer.sshUser)
                            .studioFont(.monoMeta, weight: .regular)
                            .foregroundStyle(palette.ink2)
                    }
                }
                .studioFont(.meta)
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
            }
        }
    }

    // MARK: Attached secrets

    private func secretsSection(_ peer: PeerComputer) -> some View {
        let attached = store.secrets.flatMap { secret in
            secret.attachments
                .filter { $0.computerId == computerId }
                .map { (secret: secret, attachment: $0) }
        }

        return PageSection(
            title: "Attached secrets",
            count: attached.isEmpty ? nil : attached.count
        ) {
            SiloButton(title: "Manage secrets", role: .ghost, size: .compact) {
                store.showSecrets()
            }
        } content: {
            if attached.isEmpty {
                PageNote(text: "No secrets attached.")
            } else {
                PageListGroup {
                    ForEach(Array(attached.enumerated()), id: \.element.attachment.id) { index, item in
                        if index > 0 {
                            Hairline()
                        }
                        SiloListRow(height: 36, horizontalPadding: Space.md, cornerRadius: 0) {
                            AttachedSecretRowContent(
                                secret: item.secret,
                                envVar: item.attachment.envVar,
                                isBusy: detachingSecrets.contains(item.secret.id),
                                canEdit: canEdit
                            ) {
                                detach(item.secret.id)
                            }
                        }
                    }
                }
            }
        }
    }

    private func detach(_ secretId: UInt64) {
        guard !detachingSecrets.contains(secretId) else { return }
        detachingSecrets.insert(secretId)
        Task {
            await store.detachSecret(secretId: secretId, computerId: computerId)
            detachingSecrets.remove(secretId)
        }
    }

    // MARK: Computer lifecycle

    private func lifecycleSection(_ peer: PeerComputer) -> some View {
        let busy = store.busyComputerIds.contains(computerId)
        let blocked = !canEdit || busy || peer.state.isTransitional
        let stop = DestructiveIntent.stopComputer(id: peer.id, name: peer.name)
        let drop = DestructiveIntent.dropComputer(id: peer.id, name: peer.name)

        return PageSection(title: "Computer lifecycle") {
            PageListGroup {
                LifecycleRow {
                    ComputerStatusMark(state: peer.state, showsTitle: true)
                } action: {
                    switch peer.state {
                    case .running:
                        SiloButton(title: "Pause", isBusy: busy) {
                            Task { await store.pauseComputer(computerId) }
                        }
                        .disabled(!canEdit)
                    case .paused:
                        SiloButton(title: "Resume", isBusy: busy) {
                            Task { await store.resumeComputer(computerId) }
                        }
                        .disabled(!canEdit)
                    case .stopped:
                        SiloButton(title: "Start", isBusy: busy) {
                            Task { await store.startComputer(computerId) }
                        }
                        .disabled(!canEdit)
                    case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .notObserved:
                        EmptyView()
                    }
                }
                Hairline()
                LifecycleRow {
                    consequence(stop.consequence)
                } action: {
                    SiloButton(title: "Stop computer…", role: .destructive) {
                        coordinator.requestDestructive(stop, store: store)
                    }
                    .disabled(blocked || !peer.state.canStop)
                }
                Hairline()
                LifecycleRow {
                    consequence(drop.consequence)
                } action: {
                    SiloButton(title: "Drop computer…", role: .destructive) {
                        coordinator.requestDestructive(drop, store: store)
                    }
                    .disabled(blocked)
                }
            }
        }
    }

    private func consequence(_ text: String) -> some View {
        Text(text)
            .studioFont(.meta)
            .foregroundStyle(palette.ink2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SeenHostRowContent: View {
    let seen: SeenHostEntry
    let lastSeen: String
    let isBusy: Bool
    let canAllow: Bool
    let needsLimited: Bool
    let onAllow: @MainActor () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.isSiloRowHovered) private var hovered

    var body: some View {
        HStack(spacing: Space.md) {
            Text(seen.host)
                .studioFont(.mono)
                .foregroundStyle(palette.ink)
                .truncationMode(.middle)
            Spacer(minLength: Space.sm)
            Text("\(seen.deniedCount) denied")
                .studioFont(.monoMeta, weight: .regular)
                .foregroundStyle(palette.ink2)
                .frame(width: 84, alignment: .trailing)
            Text(lastSeen)
                .studioFont(.monoMeta, weight: .regular)
                // `ink3` is too faint on a hovered row.
                .foregroundStyle(hovered ? palette.ink2 : palette.ink3)
                .frame(width: 68, alignment: .trailing)
                .help(pageClockTime(seen.lastSeen))
            SiloButton(title: "Allow", size: .compact, isBusy: isBusy, action: onAllow)
                .disabled(!canAllow)
                .help(needsLimited ? "Needs the Limited network mode" : "Allow this host now")
        }
        .lineLimit(1)
        .accessibilityElement(children: .contain)
    }
}

private struct AttachedSecretRowContent: View {
    let secret: SecretEntry
    let envVar: String
    let isBusy: Bool
    let canEdit: Bool
    let onDetach: @MainActor () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.isSiloRowHovered) private var hovered

    var body: some View {
        // `ink3` is too faint on a hovered row.
        let quiet = hovered ? palette.ink2 : palette.ink3

        HStack(spacing: Space.md) {
            HStack(spacing: Space.sm) {
                StudioIcon("key.horizontal", size: .sm)
                    .foregroundStyle(quiet)
                Text(secret.name)
                    .studioFont(.mono, weight: .medium)
                    .foregroundStyle(palette.ink)
            }
            .fixedSize()
            SiloBadge(text: envVar, tone: .neutral, mono: true)
                .fixedSize()
            Text("Sent only to \(secret.allowedHosts.joined(separator: ", "))")
                .studioFont(.meta)
                .foregroundStyle(quiet)
                .truncationMode(.tail)
            Spacer(minLength: Space.sm)
            SiloButton(title: "Detach", role: .ghost, size: .compact, isBusy: isBusy, action: onDetach)
                .disabled(!canEdit)
        }
        .lineLimit(1)
        .accessibilityElement(children: .contain)
    }
}

/// One row of a lifecycle group: what it is about on the leading side, and the one button
/// that acts on it on the trailing side.
private struct LifecycleRow<Subject: View, Action: View>: View {
    private let subject: Subject
    private let action: Action

    init(@ViewBuilder subject: () -> Subject, @ViewBuilder action: () -> Action) {
        self.subject = subject()
        self.action = action()
    }

    var body: some View {
        HStack(spacing: Space.lg) {
            subject
            Spacer(minLength: Space.sm)
            action
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm + Space.xxs)
        .frame(minHeight: 48)
    }
}

// MARK: - Secrets

/// The secrets Silo keeps: the list of them on the leading side, and on the canvas the hosts
/// the chosen one is sent to and the computers that hold its placeholder.
public struct SecretsPageView: View {
    private let store: StudioStore
    private let coordinator: PresentationCoordinator

    @AppStorage("studio.secrets.listWidth") private var storedListWidth: Double = 280
    @FocusState private var listFocused: Bool
    @Environment(\.palette) private var palette

    public init(store: StudioStore, coordinator: PresentationCoordinator) {
        self.store = store
        self.coordinator = coordinator
    }

    public var body: some View {
        let secrets = store.secrets
        // A choice that no longer exists falls back to the first secret.
        let selected = secrets.first { $0.id == store.selectedSecretId } ?? secrets.first

        VStack(spacing: Space.none) {
            PageHeader(coordinator: coordinator) {
                Text("Secrets")
                    .studioFont(.headerTitle)
                    .foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
                if !secrets.isEmpty {
                    Text("\(secrets.count)")
                        .studioFont(.monoMeta, weight: .regular)
                        .foregroundStyle(palette.ink3)
                        .accessibilityLabel(secrets.count == 1 ? "1 secret" : "\(secrets.count) secrets")
                }
            } trailing: {
                PageConnectionChip(state: store.connection)
                SiloButton(title: "Add secret", symbol: "plus", role: .primary, size: .compact) {
                    coordinator.openDialog(.addSecret)
                }
            }

            if let selected {
                SiloSplitPane(
                    secondaryWidth: Binding(
                        get: { CGFloat(storedListWidth) },
                        set: { storedListWidth = Double($0) }
                    ),
                    minWidth: 260,
                    maxWidth: 320,
                    secondaryEdge: .leading,
                    minPrimaryWidth: 360,
                    defaultWidth: 280
                ) {
                    SecretDetailView(secret: selected, store: store, coordinator: coordinator)
                        // What is typed for one secret is not carried over to the next.
                        .id(selected.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(palette.canvas)
                } secondary: {
                    list(secrets, selectedId: selected.id)
                }
            } else {
                // The header keeps the page's one primary button, so this one is the plain kind.
                StatePlaceholder(
                    symbol: "key.horizontal",
                    title: "No secrets yet",
                    detail: "Computers get a secret's placeholder, never its value.",
                    actionTitle: "Add secret"
                ) {
                    coordinator.openDialog(.addSecret)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    private func list(_ secrets: [SecretEntry], selectedId: UInt64) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: Space.xxs) {
                    ForEach(secrets) { secret in
                        SiloListRow(isSelected: secret.id == selectedId, height: 34) {
                            store.selectedSecretId = secret.id
                            listFocused = true
                        } content: {
                            SecretRowContent(secret: secret)
                        }
                        .id(secret.id)
                        .studioContextMenu {
                            [
                                .action(title: "Copy placeholder") {
                                    pageCopy(secret.placeholder)
                                    store.pushToast(.success, "Placeholder copied.")
                                },
                                .separator,
                                .action(title: "Delete secret…", destructive: true) {
                                    requestDelete(secret.id)
                                },
                            ]
                        }
                    }
                }
                .padding(Space.xs)
            }
            .onChange(of: selectedId) { _, id in
                proxy.scrollTo(id)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($listFocused)
        .onKeyPress(.upArrow) { move(by: -1, in: secrets, from: selectedId) }
        .onKeyPress(.downArrow) { move(by: 1, in: secrets, from: selectedId) }
        .background(palette.plane)
    }

    private func move(by step: Int, in secrets: [SecretEntry], from selectedId: UInt64) -> KeyPress.Result {
        guard let index = secrets.firstIndex(where: { $0.id == selectedId }) else { return .ignored }
        let next = index + step
        if secrets.indices.contains(next) { store.selectedSecretId = secrets[next].id }
        return .handled
    }

    /// Asked with the secret as it is when the menu's entry is picked, not as it was when the
    /// row was drawn.
    private func requestDelete(_ id: UInt64) {
        guard let secret = store.secrets.first(where: { $0.id == id }) else { return }
        coordinator.requestDestructive(secret.deleteIntent, store: store)
    }
}

private extension SecretEntry {
    /// How many computers hold this secret's placeholder, under any name.
    var attachedComputerCount: Int { Set(attachments.map(\.computerId)).count }

    var deleteIntent: DestructiveIntent {
        .deleteSecret(id: id, name: name, attachedCount: attachedComputerCount)
    }
}

private struct SecretRowContent: View {
    let secret: SecretEntry

    @Environment(\.palette) private var palette
    @Environment(\.isSiloRowHovered) private var hovered
    @Environment(\.isSiloRowSelected) private var selected

    var body: some View {
        // `ink3` is too faint on a hovered or selected row.
        let quiet = hovered || selected ? palette.ink2 : palette.ink3
        let count = secret.attachedComputerCount

        HStack(spacing: Space.sm) {
            StudioIcon("key.horizontal", size: .sm)
                .foregroundStyle(quiet)
            Text(secret.name)
                .studioFont(.mono, weight: .medium)
                .foregroundStyle(palette.ink)
                .truncationMode(.middle)
            Spacer(minLength: Space.sm)
            Text(count == 0 ? "Unused" : (count == 1 ? "1 computer" : "\(count) computers"))
                .studioFont(.meta)
                .foregroundStyle(quiet)
                .fixedSize()
        }
        .lineLimit(1)
    }
}

/// One secret: its placeholder, the hosts its value is sent to, and the computers that hold
/// the placeholder, with one row to attach it to another.
private struct SecretDetailView: View {
    let secret: SecretEntry
    let store: StudioStore
    let coordinator: PresentationCoordinator

    @State private var targetId: UInt64?
    @State private var envDraft = ""
    @State private var problem: String?
    @State private var isAttaching = false
    @State private var detaching: Set<UInt64> = []
    @Environment(\.palette) private var palette

    /// Nothing is sent while the app is not reading the engine live.
    private var canEdit: Bool { store.connection.isLive }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.none) {
                VStack(alignment: .leading, spacing: Space.md) {
                    Text(secret.name)
                        .studioFont(.pageTitle)
                        .foregroundStyle(palette.ink)
                        .textSelection(.enabled)
                        .accessibilityAddTraits(.isHeader)

                    VStack(alignment: .leading, spacing: Space.sm) {
                        PageCopyWell(text: secret.placeholder, symbol: "key.horizontal") {
                            pageCopy(secret.placeholder)
                            store.pushToast(.success, "Placeholder copied.")
                        }
                        .frame(maxWidth: 340)

                        Text("Computers receive this placeholder, never the secret value.")
                            .studioFont(.meta)
                            .foregroundStyle(palette.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                PageDivider()

                PageSection(
                    title: "Sent only to",
                    count: secret.allowedHosts.count
                ) {
                    PageListGroup {
                        ForEach(Array(secret.allowedHosts.enumerated()), id: \.element) { index, host in
                            if index > 0 {
                                Hairline()
                            }
                            SiloListRow(height: 36, horizontalPadding: Space.md, cornerRadius: 0) {
                                HStack(spacing: Space.sm) {
                                    Text(host)
                                        .studioFont(.mono)
                                        .foregroundStyle(palette.ink)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                    Spacer(minLength: Space.sm)
                                }
                            }
                        }
                    }
                }

                PageDivider()

                PageSection(
                    title: "Attached computers",
                    count: secret.attachments.isEmpty ? nil : secret.attachments.count
                ) {
                    if secret.attachments.isEmpty {
                        PageNote(text: "No computers attached.")
                    } else {
                        PageListGroup {
                            ForEach(Array(secret.attachments.enumerated()), id: \.element.id) { index, attachment in
                                if index > 0 {
                                    Hairline()
                                }
                                SiloListRow(height: 36, horizontalPadding: Space.md, cornerRadius: 0) {
                                    attachmentRow(attachment)
                                }
                            }
                        }
                    }
                    attachRow
                    if let problem {
                        PageProblem(text: problem)
                    }
                }

                PageDivider()

                PageListGroup {
                    LifecycleRow {
                        Text(secret.deleteIntent.consequence)
                            .studioFont(.meta)
                            .foregroundStyle(palette.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    } action: {
                        SiloButton(title: "Delete secret…", role: .destructive) {
                            coordinator.requestDestructive(secret.deleteIntent, store: store)
                        }
                        .disabled(!canEdit)
                    }
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(Space.xxl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func attachmentRow(_ attachment: SecretAttachmentEntry) -> some View {
        HStack(spacing: Space.md) {
            HStack(spacing: Space.sm) {
                if let state = store.computer(attachment.computerId)?.state {
                    ComputerStatusMark(state: state)
                }
                Text(store.computerName(attachment.computerId))
                    .studioFont(.body, weight: .medium)
                    .foregroundStyle(palette.ink)
                    .truncationMode(.middle)
            }
            SiloBadge(text: attachment.envVar, tone: .neutral, mono: true)
                .fixedSize()
            Spacer(minLength: Space.sm)
            SiloButton(
                title: "Detach",
                role: .ghost,
                size: .compact,
                isBusy: detaching.contains(attachment.computerId)
            ) {
                detach(attachment.computerId)
            }
            .disabled(!canEdit)
        }
        .lineLimit(1)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var attachRow: some View {
        if store.computers.isEmpty {
            PageNote(text: "No computers yet.")
        } else {
            HStack(spacing: Space.sm) {
                SiloMenuButton(
                    title: "Computer to attach to",
                    chrome: .bordered,
                    compact: false,
                    items: { computerItems() }
                ) {
                    SiloMenuLabel(
                        title: targetId.flatMap { store.computer($0)?.name } ?? "Attach to computer",
                        symbol: "desktopcomputer"
                    )
                }
                SiloTextField(placeholder: "ENV_VAR", text: $envDraft, monospaced: true, onSubmit: submit)
                    .frame(maxWidth: 220)
                SiloButton(title: "Attach", role: .secondary, isBusy: isAttaching, action: submit)
                    .disabled(targetId == nil || envDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer(minLength: Space.none)
            }
            .disabled(!canEdit)
            .onChange(of: envDraft) { _, _ in problem = nil }
        }
    }

    private func computerItems() -> [StudioMenuItem] {
        store.computers.map { peer in
            .action(title: peer.name, subtitle: peer.state.title, checked: peer.id == targetId) {
                targetId = peer.id
                problem = nil
            }
        }
    }

    private func submit() {
        let envVar = envDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let targetId, !envVar.isEmpty, !isAttaching, canEdit else { return }
        guard Self.isVariableName(envVar) else {
            problem = "Use letters, digits and underscores, like GITHUB_TOKEN."
            return
        }
        guard !secret.attachments.contains(where: { $0.computerId == targetId && $0.envVar == envVar }) else {
            problem = "Already attached to \(store.computerName(targetId)) as \(envVar)."
            return
        }
        problem = nil
        isAttaching = true
        Task {
            // The row keeps what was chosen until the engine has answered.
            await store.attachSecret(secretId: secret.id, computerId: targetId, envVar: envVar)
            isAttaching = false
            envDraft = ""
            self.targetId = nil
        }
    }

    private func detach(_ computerId: UInt64) {
        guard !detaching.contains(computerId) else { return }
        detaching.insert(computerId)
        Task {
            await store.detachSecret(secretId: secret.id, computerId: computerId)
            detaching.remove(computerId)
        }
    }

    /// A name a shell takes for a variable: letters, digits and underscores, not starting
    /// with a digit.
    private static func isVariableName(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, !CharacterSet.decimalDigits.contains(first) else {
            return false
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_")
        return text.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
