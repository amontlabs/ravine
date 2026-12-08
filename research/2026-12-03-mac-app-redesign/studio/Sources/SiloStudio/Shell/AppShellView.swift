import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Appearance Choice

public enum StudioAppearanceChoice: String, CaseIterable, Identifiable, Sendable {
    case system
    case dark
    case light

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: "System"
        case .dark: "Dark"
        case .light: "Light"
        }
    }

    public var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }

    public var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .dark: NSAppearance(named: .darkAqua)
        case .light: NSAppearance(named: .aqua)
        }
    }
}

// MARK: - Root Stage

/// Wraps `AppShellView` with resolved `StudioPalette`, `@Environment(\.pixel)`, and `.preferredColorScheme`.
public struct StudioRootStage: View {
    public let store: StudioStore
    public let coordinator: PresentationCoordinator
    @Binding public var appearanceOverride: StudioAppearanceChoice

    public init(
        store: StudioStore,
        coordinator: PresentationCoordinator,
        appearanceOverride: Binding<StudioAppearanceChoice>
    ) {
        self.store = store
        self.coordinator = coordinator
        self._appearanceOverride = appearanceOverride
    }

    public var body: some View {
        StudioResolvedCanvas(
            store: store,
            coordinator: coordinator,
            appearanceOverride: $appearanceOverride
        )
        .preferredColorScheme(appearanceOverride.preferredColorScheme)
    }
}

private struct StudioResolvedCanvas: View {
    let store: StudioStore
    let coordinator: PresentationCoordinator
    @Binding var appearanceOverride: StudioAppearanceChoice

    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    var body: some View {
        AppShellView(
            store: store,
            coordinator: coordinator,
            appearanceOverride: $appearanceOverride
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
        .accessibilityElement(children: .contain)
        .id(pixel > 0 ? "stage" : "stage")
    }
}

// MARK: - App Shell

public struct AppShellView: View {
    public let store: StudioStore
    public let coordinator: PresentationCoordinator
    @Binding public var appearanceOverride: StudioAppearanceChoice

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        store: StudioStore,
        coordinator: PresentationCoordinator,
        appearanceOverride: Binding<StudioAppearanceChoice>
    ) {
        self.store = store
        self.coordinator = coordinator
        self._appearanceOverride = appearanceOverride
    }

    public var body: some View {
        @Bindable var bindableCoordinator = coordinator

        ZStack {
            if store.hasProjection {
                SiloSplitPane(
                    secondaryWidth: $bindableCoordinator.sidebarWidth,
                    minWidth: StudioMetrics.sidebarMin,
                    maxWidth: StudioMetrics.sidebarMax,
                    secondaryEdge: .leading,
                    isSecondaryVisible: coordinator.sidebarVisible,
                    minPrimaryWidth: 540,
                    defaultWidth: StudioMetrics.sidebarDefault
                ) {
                    stageWithCollapsedControls
                } secondary: {
                    StudioSidebarView(
                        store: store,
                        coordinator: coordinator,
                        appearanceOverride: $appearanceOverride
                    )
                }
            } else {
                WaitingForEnginePage(store: store)
            }

            // Single modal host (S3 Command Palette OR S4 Dialog — never both)
            modalOverlay
        }
        .overlay(alignment: .bottomLeading) {
            if coordinator.awaitingGChord {
                GChordHudPill(hasActiveComputer: store.activeComputerId != nil)
                    .padding(Space.lg)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !store.toasts.isEmpty {
                ToastOverlayView(store: store)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
        .studioAnimation(.modalIn, value: coordinator.awaitingGChord)
        .studioAnimation(.modalIn, value: coordinator.modal)
        .onChange(of: store.route) { _, _ in
            coordinator.searchBarActive = false
        }
        .onChange(of: store.overviewMode) { _, _ in
            coordinator.searchBarActive = false
        }
    }

    private var stageWithCollapsedControls: some View {
        ZStack(alignment: .topLeading) {
            StageContentView(store: store, coordinator: coordinator)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !coordinator.sidebarVisible {
                CollapsedSidebarControlBar(
                    store: store,
                    coordinator: coordinator
                )
                .transition(.opacity)
            }
        }
        .studioAnimation(.move, value: coordinator.sidebarVisible)
    }

    @ViewBuilder
    private var modalOverlay: some View {
        switch coordinator.modal {
        case .none:
            EmptyView()
        case .palette(let mode):
            CommandPaletteView(
                mode: mode,
                store: store,
                coordinator: coordinator,
                appearanceOverride: $appearanceOverride,
                onExportReceipt: { computerId in
                    StudioReceiptExporter.exportMarkdown(
                        computerId: computerId,
                        store: store,
                        coordinator: coordinator
                    )
                }
            )
            .transition(paletteModalTransition)
            .zIndex(20)
        case .dialog(let route):
            StudioDialogHost(
                route: route,
                store: store,
                coordinator: coordinator
            )
            .transition(dialogModalTransition)
            .zIndex(20)
        }
    }

    private var paletteModalTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .opacity.combined(with: .scale(scale: 0.985, anchor: .top))
    }

    private var dialogModalTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .opacity.combined(with: .scale(scale: 0.98))
    }
}

// MARK: - Stage Router

private struct StageContentView: View {
    let store: StudioStore
    let coordinator: PresentationCoordinator

    @Environment(\.palette) private var palette

    var body: some View {
        Group {
            switch store.route {
            case .overview:
                OverviewPageView(store: store, coordinator: coordinator)
            case .computer(let id):
                WorkspaceContainerView(computerId: id, store: store, coordinator: coordinator)
            case .computerSettings(let id):
                ComputerSettingsPageView(computerId: id, store: store, coordinator: coordinator)
            case .secrets:
                SecretsPageView(store: store, coordinator: coordinator)
            }
        }
        .id(store.route)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
        .transition(.opacity)
        .studioAnimation(.stage, value: store.route)
    }
}

// MARK: - Collapsed Sidebar Traffic-Light-Safe Control Slot

private struct CollapsedSidebarControlBar: View {
    let store: StudioStore
    let coordinator: PresentationCoordinator

    var body: some View {
        HStack(spacing: Space.xs) {
            if !coordinator.isFullScreen {
                WindowDragHandle()
                    .frame(width: max(0, coordinator.trafficLightTrailingInset), height: StudioMetrics.headerHeight)
            }

            SiloIconButton(
                symbol: "sidebar.leading",
                title: "Show sidebar (⌥⌘S)",
                compact: true
            ) {
                withStudioAnimation(.move) {
                    coordinator.toggleSidebar()
                }
            }
            .padding(.leading, coordinator.isFullScreen ? Space.sm : Space.xs)
        }
        .frame(height: StudioMetrics.headerHeight, alignment: .leading)
        .allowsHitTesting(true)
    }
}

// MARK: - Sidebar

private struct StudioSidebarView: View {
    let store: StudioStore
    let coordinator: PresentationCoordinator
    @Binding var appearanceOverride: StudioAppearanceChoice

    @State private var targetedPeerId: UInt64?
    @State private var isTailTargeted = false

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: Space.none) {
            sidebarTopChrome

            primaryNavSection

            computersHeader

            peersList

            Hairline()

            engineFooter
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.plane)
    }

    // 40pt top chrome row respecting traffic lights + drag handle + collapse trigger
    private var sidebarTopChrome: some View {
        HStack(spacing: Space.xs) {
            if !coordinator.isFullScreen {
                Spacer()
                    .frame(width: max(0, coordinator.trafficLightTrailingInset - Space.sm))
            }

            Spacer(minLength: Space.xs)

            SiloIconButton(
                symbol: "magnifyingglass",
                title: "Command palette (⌘K)",
                compact: true
            ) {
                coordinator.openPalette(.command)
            }

            SiloIconButton(
                symbol: "sidebar.leading",
                title: "Hide sidebar (⌥⌘S)",
                compact: true
            ) {
                withStudioAnimation(.move) {
                    coordinator.toggleSidebar()
                }
            }
        }
        .padding(.horizontal, Space.sm)
        .frame(height: StudioMetrics.headerHeight)
        .background(WindowDragHandle())
    }

    private var primaryNavSection: some View {
        VStack(spacing: Space.xxs) {
            let overviewSelected = store.route == .overview
            SiloListRow(
                isSelected: overviewSelected,
                height: StudioMetrics.navRowHeight,
                horizontalPadding: Space.sm
            ) {
                store.showOverview()
            } content: {
                HStack(spacing: Space.sm) {
                    StudioIcon("square.grid.2x2", size: .sm)
                        .foregroundStyle(overviewSelected ? palette.ink : palette.ink2)
                        .frame(width: 14, alignment: .center)

                    Text("Overview")
                        .studioFont(.body, weight: overviewSelected ? .medium : .regular)
                        .foregroundStyle(overviewSelected ? palette.ink : palette.ink2)
                        .lineLimit(1)

                    Spacer(minLength: Space.xs)

                    if !store.links.isEmpty {
                        SiloBadge(
                            text: "\(store.links.count)",
                            tone: .attention,
                            mono: true
                        )
                        .fixedSize()
                        .help(store.links.count == 1 ? "1 link waiting" : "\(store.links.count) links waiting")
                    }
                }
            }

            let secretsSelected = store.route == .secrets
            SiloListRow(
                isSelected: secretsSelected,
                height: StudioMetrics.navRowHeight,
                horizontalPadding: Space.sm
            ) {
                store.showSecrets()
            } content: {
                HStack(spacing: Space.sm) {
                    StudioIcon("key", size: .sm)
                        .foregroundStyle(secretsSelected ? palette.ink : palette.ink2)
                        .frame(width: 14, alignment: .center)

                    Text("Secrets")
                        .studioFont(.body, weight: secretsSelected ? .medium : .regular)
                        .foregroundStyle(secretsSelected ? palette.ink : palette.ink2)
                        .lineLimit(1)

                    Spacer(minLength: Space.xs)

                    if !store.secrets.isEmpty {
                        Text("\(store.secrets.count)")
                            .studioFont(.monoMeta)
                            .foregroundStyle(palette.ink3)
                    }
                }
            }
        }
        .padding(.horizontal, Space.sm)
        .padding(.top, Space.xs)
    }

    private var computersHeader: some View {
        HStack(spacing: Space.xs) {
            Text("Computers")
                .studioFont(.section)
                .foregroundStyle(palette.ink3)

            Spacer(minLength: Space.xs)

            SiloIconButton(
                symbol: "plus",
                title: "New computer (⌘N)",
                compact: true
            ) {
                coordinator.openDialog(.newComputer)
            }
            .disabled(!store.connection.isLive)
        }
        .padding(.leading, Space.md)
        .padding(.trailing, Space.sm)
        .padding(.top, Space.lg)
        .padding(.bottom, Space.xs)
    }

    private var peersList: some View {
        ScrollView {
            if store.computers.isEmpty {
                Text("No computers yet")
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.md)
                    .padding(.vertical, Space.sm)
            } else {
                LazyVStack(spacing: Space.xxs) {
                    ForEach(store.computers) { peer in
                        SidebarPeerRow(
                            peer: peer,
                            store: store,
                            coordinator: coordinator,
                            isDropTargeted: targetedPeerId == peer.id
                        )
                        .draggable(String(peer.id))
                        .dropDestination(for: String.self) { items, _ in
                            guard let raw = items.first,
                                  let draggedId = UInt64(raw),
                                  draggedId != peer.id else {
                                return false
                            }
                            withStudioAnimation(.tactile) {
                                store.movePeer(id: draggedId, before: peer.id)
                            }
                            targetedPeerId = nil
                            return true
                        } isTargeted: { targeted in
                            targetedPeerId = targeted ? peer.id : (targetedPeerId == peer.id ? nil : targetedPeerId)
                        }
                    }

                    // Tail drop zone so a peer can be dragged to the bottom of the list
                    Color.clear
                        .frame(height: 18)
                        .overlay(alignment: .top) {
                            if isTailTargeted {
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(palette.ink)
                                    .frame(height: 1.5)
                                    .padding(.horizontal, Space.xs)
                            }
                        }
                        .dropDestination(for: String.self) { items, _ in
                            guard let raw = items.first, let draggedId = UInt64(raw) else {
                                return false
                            }
                            withStudioAnimation(.tactile) {
                                store.movePeer(id: draggedId, before: nil)
                            }
                            isTailTargeted = false
                            return true
                        } isTargeted: { targeted in
                            isTailTargeted = targeted
                        }
                }
                .padding(.horizontal, Space.sm)
                .padding(.bottom, Space.sm)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var engineFooter: some View {
        SiloMenuButton(
            title: engineTooltip,
            chrome: .plain,
            compact: false,
            alignment: .leading,
            items: engineMenuItems
        ) {
            HStack(spacing: Space.sm) {
                ConnectionMark(state: store.connection)

                Text(engineStatusTitle)
                    .studioFont(.meta, weight: .medium)
                    .foregroundStyle(engineStatusColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: Space.xs)

                StudioIcon("chevron.up.chevron.down", size: .xs)
                    .foregroundStyle(palette.ink3)
            }
            .padding(.horizontal, Space.sm)
            .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .leading)
        }
        .padding(.horizontal, Space.sm)
        .padding(.vertical, Space.xs)
    }

    private var engineStatusTitle: String {
        if case .disconnected = store.connection {
            return "Engine · Offline"
        }
        if !store.unresolvedComputerlessActions.isEmpty {
            let count = store.unresolvedComputerlessActions.count
            return count == 1 ? "1 action waiting" : "\(count) actions waiting"
        }
        switch store.connection {
        case .live: return "Engine · Live"
        case .syncing: return "Engine · Syncing"
        case .disconnected: return "Engine · Offline"
        }
    }

    private var engineStatusColor: Color {
        switch store.connection {
        case .live, .syncing: palette.ink2
        case .disconnected: palette.crimsonText
        }
    }

    private var engineTooltip: String {
        switch store.connection {
        case .live: "Engine status and presets"
        case .syncing: "Reading the engine's state"
        case .disconnected: "Not connected to Silo's engine"
        }
    }

    private func engineMenuItems() -> [StudioMenuItem] {
        var items: [StudioMenuItem] = []

        switch store.connection {
        case .live(let eventSeq, let recorderAcked):
            let syncLabel = recorderAcked >= eventSeq ? "Synced" : "Syncing"
            items.append(.header("Event #\(eventSeq) · \(syncLabel)"))
        case .syncing:
            items.append(.header("Engine · Syncing"))
        case .disconnected(let reason):
            items.append(.header("Engine · Offline"))
            items.append(.action(title: reason, disabled: true) {})
        }

        let peerCount = store.computers.count
        items.append(.action(
            title: peerCount == 1 ? "1 computer" : "\(peerCount) computers",
            disabled: true
        ) {})

        if !store.unresolvedComputerlessActions.isEmpty {
            items.append(.separator)
            for action in store.unresolvedComputerlessActions {
                items.append(.action(title: "No answer yet: \(action)", disabled: true) {})
            }
        }

        items.append(.separator)

        if store.connection.isLive {
            items.append(.action(title: "Simulate disconnect", symbol: "wifi.slash") {
                store.simulateDisconnect()
            })
        } else {
            items.append(.action(title: "Reconnect now", symbol: "arrow.clockwise", shortcut: "⌘R") {
                Task { await store.reconnectNow() }
            })
        }

        items.append(.separator)

        items.append(.submenu(
            title: "Switch Preset",
            symbol: "slider.horizontal.3",
            items: StudioPreset.allCases.map { preset in
                .action(title: preset.title, checked: store.preset == preset) {
                    store.loadPreset(preset)
                }
            }
        ))

        items.append(.submenu(
            title: "Simulated Latency",
            symbol: "timer",
            items: SimulatedLatency.allCases.map { latency in
                .action(title: latency.title, checked: store.simulatedLatency == latency) {
                    store.simulatedLatency = latency
                }
            }
        ))

        items.append(.submenu(
            title: "Appearance",
            symbol: "circle.lefthalf.filled",
            items: StudioAppearanceChoice.allCases.map { choice in
                .action(title: choice.title, checked: appearanceOverride == choice) {
                    appearanceOverride = choice
                }
            }
        ))

        return items
    }
}

// MARK: - Sidebar Peer Row

private struct SidebarPeerRow: View {
    let peer: PeerComputer
    let store: StudioStore
    let coordinator: PresentationCoordinator
    let isDropTargeted: Bool

    @State private var isContextMenuOpen = false
    @Environment(\.palette) private var palette

    private var isSelected: Bool {
        switch store.route {
        case .computer(let id), .computerSettings(let id): id == peer.id
        case .overview, .secrets: false
        }
    }

    private var scope: ComputerScope {
        store.scope(of: peer.id)
    }

    private var hasWaitingLink: Bool {
        !store.pendingLinks(for: peer.id).isEmpty
    }

    private var isBusy: Bool {
        store.busyComputerIds.contains(peer.id)
    }

    var body: some View {
        SiloListRow(
            isSelected: isSelected || isContextMenuOpen,
            height: StudioMetrics.navRowHeight,
            horizontalPadding: Space.sm
        ) {
            store.selectComputer(peer.id)
        } content: {
            HStack(spacing: Space.sm) {
                ComputerStatusMark(state: peer.state)
                    .frame(width: 12, alignment: .center)

                Text(peer.name)
                    .studioFont(.body, weight: isSelected ? .medium : .regular)
                    .foregroundStyle(isSelected ? palette.ink : palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(minWidth: 44, maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)

                HStack(spacing: Space.xs) {
                    if case .receipt(let span) = scope {
                        SiloBadge(
                            text: span.spanText,
                            tone: .neutral,
                            mono: true,
                            inverted: false
                        )
                        .fixedSize()
                        .layoutPriority(2)
                        .help("Parked receipt \(span.spanText)")
                    } else if peer.parentComputer != nil {
                        StudioIcon("arrow.triangle.branch", size: .xs)
                            .foregroundStyle(palette.ink3)
                    }

                    if isBusy {
                        EngineBusyMark(
                            connected: store.connection.isConnected,
                            size: 10,
                            color: palette.ink2
                        )
                        .fixedSize()
                        .layoutPriority(3)
                    }

                    if hasWaitingLink {
                        WaitingDot()
                            .fixedSize()
                            .layoutPriority(3)
                    }
                }
            }
        }
        .overlay(alignment: .top) {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 1)
                    .fill(palette.ink)
                    .frame(height: 1.5)
                    .padding(.horizontal, Space.xs)
            }
        }
        .studioContextMenu(onOpenChange: { isContextMenuOpen = $0 }) {
            peerContextMenuItems()
        }
    }

    private func peerContextMenuItems() -> [StudioMenuItem] {
        var items: [StudioMenuItem] = []
        let canMutate = store.connection.isLive && !isBusy && !peer.state.isTransitional

        if !scope.isLive {
            items.append(.action(title: "Open Live", symbol: "play.circle") {
                store.openComputerLive(peer.id)
            })
        }

        items.append(.action(
            title: "Save Checkpoint",
            symbol: "smallcircle.filled.circle",
            disabled: !store.connection.isLive || isBusy
        ) {
            Task { _ = await store.saveCheckpoint(computer: peer.id) }
        })

        items.append(.action(
            title: "Fork…",
            symbol: "arrow.triangle.branch",
            disabled: !store.connection.isLive || store.checkpoints(of: peer.id).isEmpty
        ) {
            coordinator.openDialog(.forkComputer(sourceId: peer.id, initialCheckpoint: peer.lastCheckpoint))
        })

        items.append(.action(title: "Computer Settings…", symbol: "gearshape", shortcut: "⌘,") {
            store.openComputerSettings(peer.id)
        })

        items.append(.action(title: "Copy SSH Command", symbol: "terminal") {
            Task { await store.copySSH(computer: peer.id) }
        })

        items.append(.separator)

        items.append(.submenu(
            title: "Network Mode",
            symbol: peer.networkMode.symbol,
            items: NetworkMode.allCases.map { mode in
                .action(
                    title: mode.title,
                    subtitle: mode.summary,
                    symbol: mode.symbol,
                    checked: peer.networkMode == mode,
                    disabled: !store.connection.isLive || isBusy
                ) {
                    Task { await store.setNetworkMode(computer: peer.id, mode: mode) }
                }
            }
        ))

        items.append(.separator)

        switch peer.state {
        case .stopped:
            items.append(.action(title: "Start", symbol: "play", disabled: !canMutate) {
                Task { await store.startComputer(peer.id) }
            })
        case .running:
            items.append(.action(title: "Pause", symbol: "pause", disabled: !canMutate) {
                Task { await store.pauseComputer(peer.id) }
            })
        case .paused:
            items.append(.action(title: "Resume", symbol: "play", disabled: !canMutate) {
                Task { await store.resumeComputer(peer.id) }
            })
        default:
            break
        }

        if peer.state.canStop {
            items.append(.action(
                title: "Stop…",
                symbol: "stop",
                destructive: true,
                disabled: !canMutate
            ) {
                coordinator.requestDestructive(.stopComputer(id: peer.id, name: peer.name), store: store)
            })
        }

        items.append(.separator)

        items.append(.action(
            title: "Drop…",
            symbol: "trash",
            destructive: true,
            disabled: !store.connection.isLive || isBusy
        ) {
            coordinator.requestDestructive(.dropComputer(id: peer.id, name: peer.name), store: store)
        })

        return items
    }
}

// MARK: - Waiting For Engine Page (No Projection)

private struct WaitingForEnginePage: View {
    let store: StudioStore

    @State private var isReconnecting = false
    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    var body: some View {
        let tile = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)

        ZStack(alignment: .top) {
            palette.canvas.ignoresSafeArea()

            WindowDragHandle()
                .frame(height: StudioMetrics.headerHeight)
                .frame(maxWidth: .infinity)

            VStack(spacing: Space.lg) {
                SiloLogoMark(size: 32)
                    .frame(width: 56, height: 56)
                    .background(tile.fill(palette.surfaceSubtle))
                    .overlay(tile.strokeBorder(palette.line, lineWidth: pixel))

                switch store.connection {
                case .syncing:
                    VStack(spacing: Space.sm) {
                        HStack(spacing: Space.sm) {
                            BusySpinner(size: 14, color: palette.ink2)
                            Text("Reading the engine's state…")
                                .studioFont(.pageTitle)
                                .foregroundStyle(palette.ink)
                        }
                        Text("Connected to Silo's engine. Loading computers and checkpoints.")
                            .studioFont(.body)
                            .foregroundStyle(palette.ink2)
                            .multilineTextAlignment(.center)
                    }

                case .disconnected(let reason):
                    VStack(spacing: Space.sm) {
                        Text("Waiting for Silo's engine")
                            .studioFont(.pageTitle)
                            .foregroundStyle(palette.ink)
                            .accessibilityAddTraits(.isHeader)

                        Text(reason)
                            .studioFont(.body)
                            .foregroundStyle(palette.ink2)
                            .lineSpacing(2)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    EngineCommandCopyPill(command: "silo-engine")

                    SiloButton(
                        title: "Reconnect now",
                        symbol: "arrow.clockwise",
                        role: .primary,
                        isBusy: isReconnecting
                    ) {
                        guard !isReconnecting else { return }
                        isReconnecting = true
                        Task {
                            await store.reconnectNow()
                            isReconnecting = false
                        }
                    }

                case .live:
                    HStack(spacing: Space.sm) {
                        BusySpinner(size: 14, color: palette.ink2)
                        Text("Reading the engine's state…")
                            .studioFont(.pageTitle)
                            .foregroundStyle(palette.ink)
                    }
                }
            }
            .frame(maxWidth: 380)
            .padding(Space.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct EngineCommandCopyPill: View {
    let command: String

    @State private var copied = false
    @State private var isHovered = false
    @State private var resetTask: Task<Void, Never>?
    @FocusState private var isFocused: Bool

    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            copied = true
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                copied = false
            }
        } label: {
            HStack(spacing: Space.none) {
                HStack(spacing: Space.sm) {
                    StudioIcon("terminal", size: .xs)
                        .foregroundStyle(palette.ink3)

                    Text(command)
                        .studioFont(.mono)
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                }
                .padding(.horizontal, Space.md)
                .frame(height: 30)

                Hairline(vertical: true)
                    .frame(height: 30)

                HStack(spacing: Space.xs) {
                    StudioIcon(copied ? "checkmark" : "doc.on.doc", size: .xs)
                        .foregroundStyle(copied ? palette.emeraldText : (isHovered ? palette.ink : palette.ink2))

                    Text(copied ? "Copied" : "Copy")
                        .studioFont(.meta, weight: .medium)
                        .foregroundStyle(copied ? palette.emeraldText : (isHovered ? palette.ink : palette.ink2))
                }
                .padding(.horizontal, Space.md)
                .frame(minWidth: 74, minHeight: 30, maxHeight: 30)
                .background(isHovered ? palette.hover : palette.surfaceSubtle.opacity(0.65))
            }
            .clipShape(shape)
            .background(shape.fill(palette.field))
            .overlay(shape.strokeBorder(palette.lineStrong, lineWidth: pixel))
            .overlay {
                FocusRing(visible: isFocused, radius: Radius.control)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .studioAnimation(.hover, value: isHovered)
        .studioAnimation(.tactile, value: copied)
        .help("Copy \(command)")
        .accessibilityLabel(copied ? "Copied \(command)" : "Copy \(command)")
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }
}

// MARK: - G-Chord Floating HUD Pill

private struct GChordHudPill: View {
    let hasActiveComputer: Bool

    @Environment(\.palette) private var palette

    private struct Hint: Identifiable {
        let key: String
        let title: String
        let needsComputer: Bool
        var id: String { key }
    }

    private static let hints: [Hint] = [
        Hint(key: "O", title: "Timeline", needsComputer: false),
        Hint(key: "H", title: "History", needsComputer: false),
        Hint(key: "S", title: "Secrets", needsComputer: false),
        Hint(key: "R", title: "Record", needsComputer: true),
        Hint(key: "D", title: "Diff", needsComputer: true),
        Hint(key: "N", title: "Network", needsComputer: true),
        Hint(key: "M", title: "Traffic", needsComputer: true),
        Hint(key: "C", title: "Settings", needsComputer: true),
    ]

    var body: some View {
        HStack(spacing: Space.sm) {
            HStack(spacing: Space.xs) {
                SiloKeycap(text: "G")
                Text("…")
                    .studioFont(.monoMeta)
                    .foregroundStyle(palette.ink2)
            }

            Hairline(vertical: true)
                .frame(height: 14)

            HStack(spacing: Space.md) {
                ForEach(Self.hints) { hint in
                    let active = !hint.needsComputer || hasActiveComputer
                    HStack(spacing: Space.xs) {
                        SiloKeycap(text: hint.key)
                        Text(hint.title)
                            .studioFont(.meta)
                            .foregroundStyle(active ? palette.ink2 : palette.ink3)
                    }
                    .opacity(active ? 1 : 0.45)
                }
            }
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
        .studioElevated(cornerRadius: Radius.card)
    }
}

// MARK: - Native Window Drag Handle

/// Real AppKit drag surface for the 40pt chrome row. Calls `window?.performDrag(with:)` on mouse
/// down so dragging feels native without blocking buttons layered above it.
public struct WindowDragHandle: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> WindowDragNSView {
        let view = WindowDragNSView()
        view.setAccessibilityElement(false)
        return view
    }

    public func updateNSView(_ nsView: WindowDragNSView, context: Context) {}
}

public final class WindowDragNSView: NSView {
    public override var mouseDownCanMoveWindow: Bool { true }

    public override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.performZoom(nil)
            return
        }
        window?.performDrag(with: event)
    }
}

// MARK: - Native NSSavePanel Receipt Exporter

@MainActor
public enum StudioReceiptExporter {
    public static func suggestedFilename(computerName: String, span: ReceiptSpan) -> String {
        let sanitizedName = computerName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let spanSlug = span.from.map { "\($0)-to-\(span.to)" } ?? "\(span.to)"
        return "silo-receipt-\(sanitizedName)-\(spanSlug).md"
    }

    public static func renderMarkdown(computerId: UInt64, store: StudioStore) -> String? {
        guard let peer = store.computer(computerId),
              let span = store.scope(of: computerId).receiptSpan else {
            return nil
        }
        let lines = store.scopedRecords(for: computerId)
        let bodyLines = lines.map { line in
            let prefix = line.kind.tagText.map { " (\($0))" } ?? ""
            return "- `#\(line.seq)` [\(line.tag)]\(prefix) \(line.summary)"
        }
        return "# Silo Receipt · \(peer.name) · \(span.spanText)\n\n"
            + bodyLines.joined(separator: "\n")
            + "\n"
    }

    public static func exportMarkdown(
        computerId: UInt64,
        store: StudioStore,
        coordinator: PresentationCoordinator
    ) {
        guard !coordinator.isSystemPanelActive,
              let peer = store.computer(computerId),
              let span = store.scope(of: computerId).receiptSpan,
              let markdown = renderMarkdown(computerId: computerId, store: store) else {
            return
        }

        let panel = NSSavePanel()
        panel.title = "Export Receipt"
        panel.prompt = "Export"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = suggestedFilename(computerName: peer.name, span: span)

        let historyEpoch = store.historyEpoch
        coordinator.isSystemPanelActive = true

        let handleCompletion: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            coordinator.isSystemPanelActive = false
            guard response == .OK, let url = panel.url else { return }
            guard store.historyEpoch == historyEpoch else {
                store.pushToast(.error, "The engine's state changed while exporting. Nothing was written.")
                return
            }
            do {
                try markdown.write(to: url, atomically: true, encoding: .utf8)
                store.pushToast(.success, "Receipt exported to \(url.lastPathComponent).")
            } catch {
                store.pushToast(.error, "Could not export receipt: \(error.localizedDescription)")
            }
        }

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window) { response in
                Task { @MainActor in handleCompletion(response) }
            }
        } else {
            panel.begin { response in
                Task { @MainActor in handleCompletion(response) }
            }
        }
    }
}
