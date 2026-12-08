import AppKit
import SwiftUI

// MARK: - Workspace Container

/// The Level-2 workspace for a single peer computer: a 40pt context header, the 36pt machined
/// checkpoint spine, an on-demand 28pt filter/search strip, and the active lens stage.
public struct WorkspaceContainerView: View {
    private let computerId: UInt64
    private let store: StudioStore
    private let coordinator: PresentationCoordinator

    @State private var stageWidth: CGFloat = 1075
    @Environment(\.palette) private var palette

    public init(computerId: UInt64, store: StudioStore, coordinator: PresentationCoordinator) {
        self.computerId = computerId
        self.store = store
        self.coordinator = coordinator
    }

    public var body: some View {
        Group {
            if let peer = store.computer(computerId) {
                workspace(for: peer)
            } else {
                StatePlaceholder(
                    symbol: "desktopcomputer",
                    title: "Computer unavailable",
                    detail: "Choose another computer from the sidebar or return to Overview.",
                    actionTitle: "Open Overview"
                ) {
                    store.showOverview()
                }
                .background(palette.canvas)
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            stageWidth = newWidth
        }
    }

    private func workspace(for peer: PeerComputer) -> some View {
        let scope = store.scope(of: computerId)
        let activeLens = store.lens(of: computerId)
        let showsFilterStrip = shouldShowFilterStrip(for: activeLens)

        return VStack(spacing: Space.none) {
            WorkspaceHeaderView(
                peer: peer,
                scope: scope,
                activeLens: activeLens,
                stageWidth: stageWidth,
                store: store,
                coordinator: coordinator
            )

            CheckpointSpineView(
                computerId: computerId,
                store: store,
                coordinator: coordinator
            )

            if showsFilterStrip {
                WorkspaceActiveFilterStrip(
                    computerId: computerId,
                    activeLens: activeLens,
                    store: store,
                    coordinator: coordinator
                )
                .transition(.opacity)
            }

            lensStage(for: activeLens)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.canvas)
        }
        .studioAnimation(.tactile, value: showsFilterStrip)
    }

    @ViewBuilder
    private func lensStage(for activeLens: WorkspaceLens) -> some View {
        Group {
            switch activeLens {
            case .record:
                FlightRecorderView(computerId: computerId, store: store, coordinator: coordinator)
            case .diff:
                DiffLensView(computerId: computerId, store: store, coordinator: coordinator)
            case .network:
                NetworkLensView(computerId: computerId, store: store, coordinator: coordinator)
            case .traffic:
                TrafficLensView(computerId: computerId, store: store, coordinator: coordinator)
            case .audit:
                AuditExtensionLensView(computerId: computerId, store: store, coordinator: coordinator)
            }
        }
        .id(activeLens)
        .transition(.opacity)
        .studioAnimation(.stage, value: activeLens)
    }

    private func shouldShowFilterStrip(for activeLens: WorkspaceLens) -> Bool {
        if coordinator.searchBarActive { return true }
        switch activeLens {
        case .record:
            let hasSearch = !(store.recordSearchByComputer[computerId] ?? "").isEmpty
            let hasDomains = !(store.recordDomainsByComputer[computerId] ?? []).isEmpty
            let hasTrust = !(store.recordTrustByComputer[computerId] ?? []).isEmpty
            return hasSearch || hasDomains || hasTrust
        case .traffic:
            let hasSearch = !(store.lensSearchByComputer[computerId] ?? "").isEmpty
            let hasKind = !(store.trafficKindFilterByComputer[computerId] ?? []).isEmpty
            return hasSearch || hasKind
        case .diff, .network, .audit:
            return !(store.lensSearchByComputer[computerId] ?? "").isEmpty
        }
    }
}

// MARK: - 40pt Workspace Header

private struct WorkspaceHeaderView: View {
    let peer: PeerComputer
    let scope: ComputerScope
    let activeLens: WorkspaceLens
    let stageWidth: CGFloat
    let store: StudioStore
    let coordinator: PresentationCoordinator

    @Environment(\.palette) private var palette

    private var isReceipt: Bool { !scope.isLive }
    private var isMutatingBlocked: Bool {
        !store.connection.isLive || store.busyComputerIds.contains(peer.id) || peer.state.isTransitional
    }
    private var leadingPadding: CGFloat {
        if coordinator.sidebarVisible { return Space.md }
        return coordinator.isFullScreen ? Space.md : coordinator.trafficLightTrailingInset + 36
    }

    private var isCompactHeader: Bool { stageWidth < 710 }

    private var activeFilterCount: Int {
        switch activeLens {
        case .record:
            (store.recordDomainsByComputer[peer.id]?.count ?? 0)
                + (store.recordTrustByComputer[peer.id]?.count ?? 0)
        case .diff, .network, .traffic, .audit:
            0
        }
    }

    private var currentSearchText: String {
        activeLens == .record
            ? (store.recordSearchByComputer[peer.id] ?? "")
            : (store.lensSearchByComputer[peer.id] ?? "")
    }

    var body: some View {
        HStack(spacing: Space.sm) {
            // 1. Computer name
            Text(peer.name)
                .studioFont(.headerTitle)
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 48, alignment: .leading)
                .layoutPriority(0)

            // 2. Exclusive Mode Slot (Live status menu vs Receipt inverted scope pill)
            modeSlot
                .fixedSize()

            // 3. Left-aligned lens tabs immediately after Mode Slot
            SiloTextTabStrip(
                options: WorkspaceLens.allCases,
                selection: Binding(
                    get: { store.lens(of: peer.id) },
                    set: { store.selectLens($0, computer: peer.id) }
                ),
                title: { $0.title },
                isExtension: { $0.isExtension },
                height: StudioMetrics.headerHeight
            )
            .fixedSize()

            Spacer(minLength: Space.sm)

            // 4. Compact Trailing Cluster (fits comfortably in <= 260pt at 755pt stage)
            trailingCluster
                .fixedSize()
        }
        .padding(.leading, leadingPadding)
        .padding(.trailing, Space.md)
        .frame(height: StudioMetrics.headerHeight)
        .background(isReceipt ? palette.receiptChrome : palette.plane)
        .studioAnimation(.move, value: isReceipt)
        .studioAnimation(.move, value: coordinator.sidebarVisible)
    }

    @ViewBuilder
    private var modeSlot: some View {
        switch scope {
        case .live:
            SiloMenuButton(
                title: "Computer state",
                chrome: .ghost,
                compact: true,
                alignment: .leading,
                items: { lifecycleMenuItems() }
            ) {
                HStack(spacing: Space.xs) {
                    ComputerStatusMark(state: peer.state, showsTitle: true)
                    if store.busyComputerIds.contains(peer.id) && !peer.state.isTransitional {
                        EngineBusyMark(connected: store.connection.isConnected, size: 10, color: palette.ink3)
                    }
                    StudioIcon("chevron.down", size: .xs)
                        .foregroundStyle(palette.ink3)
                }
            }
        case .receipt(let span):
            SiloBadge(text: span.spanText, tone: .neutral, mono: true, inverted: true)
                .help("Receipt \(span.spanText)")
                .accessibilityLabel("Receipt \(span.spanText)")
        }
    }

    private var trailingCluster: some View {
        HStack(spacing: Space.xs) {
            if activeLens == .record {
                SiloIconButton(
                    symbol: "line.3.horizontal.decrease",
                    title: "Filter",
                    compact: true,
                    isOn: activeFilterCount > 0,
                    badgeCount: activeFilterCount
                ) {
                    coordinator.openPalette(.recordFilter(peer.id))
                }
            }

            SiloIconButton(
                symbol: "magnifyingglass",
                title: "Search",
                compact: true,
                isOn: coordinator.searchBarActive || !currentSearchText.isEmpty
            ) {
                if coordinator.searchBarActive && currentSearchText.isEmpty {
                    coordinator.searchBarActive = false
                } else {
                    coordinator.focusSearch()
                }
            }

            if activeLens == .record {
                SiloIconButton(
                    symbol: "sidebar.right",
                    title: coordinator.recordInspectorVisible ? "Hide Inspector" : "Show Inspector",
                    compact: true,
                    isOn: coordinator.recordInspectorVisible
                ) {
                    coordinator.toggleRecordInspector()
                }
            }

            switch scope {
            case .live:
                SiloMenuButton(
                    title: "Network mode",
                    chrome: .ghost,
                    compact: true,
                    alignment: .trailing,
                    items: { networkMenuItems() }
                ) {
                    NetworkModePill(mode: peer.networkMode, compact: true, showsTitle: !isCompactHeader)
                }

                SiloMenuButton(
                    title: "Computer actions",
                    chrome: .ghost,
                    compact: true,
                    alignment: .trailing,
                    items: { liveOverflowMenuItems() }
                ) {
                    StudioIcon("ellipsis", size: .sm)
                }

            case .receipt(let span):
                SiloMenuButton(
                    title: "Copy",
                    symbol: nil,
                    showsChevron: true,
                    chrome: .ghost,
                    compact: true,
                    alignment: .trailing,
                    items: { receiptCopyMenuItems() }
                )

                SiloButton(
                    title: isCompactHeader ? "Live" : "Return to Live",
                    role: .primary,
                    size: .compact
                ) {
                    store.returnToLive(computer: peer.id)
                }
                .help("Return to Live")

                SiloMenuButton(
                    title: "Receipt actions",
                    chrome: .ghost,
                    compact: true,
                    alignment: .trailing,
                    items: { receiptOverflowMenuItems(span: span) }
                ) {
                    StudioIcon("ellipsis", size: .sm)
                }
            }
        }
    }

    // MARK: - Native NSMenu Builders

    private func lifecycleMenuItems() -> [StudioMenuItem] {
        var items: [StudioMenuItem] = []
        let disabled = isMutatingBlocked

        if peer.state.isTransitional {
            items.append(.header("\(peer.state.title)…"))
        }

        switch peer.state {
        case .stopped:
            items.append(.action(
                title: "Start",
                symbol: "play.fill",
                disabled: disabled
            ) {
                Task { await store.startComputer(peer.id) }
            })
        case .running:
            items.append(.action(
                title: "Pause",
                symbol: "pause.fill",
                disabled: disabled
            ) {
                Task { await store.pauseComputer(peer.id) }
            })
        case .paused:
            items.append(.action(
                title: "Resume",
                symbol: "play.fill",
                disabled: disabled
            ) {
                Task { await store.resumeComputer(peer.id) }
            })
        case .notObserved:
            items.append(.header("State not observed"))
        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
            break
        }

        if peer.state.canStop {
            items.append(.action(
                title: "Stop…",
                symbol: "stop.fill",
                destructive: true,
                disabled: disabled
            ) {
                coordinator.requestDestructive(.stopComputer(id: peer.id, name: peer.name), store: store)
            })
        }

        items.append(.separator)
        items.append(.action(
            title: "Drop…",
            symbol: "trash",
            destructive: true,
            disabled: disabled
        ) {
            coordinator.requestDestructive(.dropComputer(id: peer.id, name: peer.name), store: store)
        })

        return items
    }

    private func networkMenuItems() -> [StudioMenuItem] {
        let disabled = isMutatingBlocked
        var items: [StudioMenuItem] = NetworkMode.allCases.map { mode in
            .action(
                title: mode.title,
                subtitle: mode.summary,
                symbol: mode.symbol,
                checked: peer.networkMode == mode,
                disabled: disabled
            ) {
                Task { await store.setNetworkMode(computer: peer.id, mode: mode) }
            }
        }
        items.append(.separator)
        items.append(.action(
            title: "Computer settings…",
            symbol: "slider.horizontal.3",
            shortcut: "⌘,"
        ) {
            store.openComputerSettings(peer.id)
        })
        return items
    }

    private func liveOverflowMenuItems() -> [StudioMenuItem] {
        let disabled = isMutatingBlocked
        let canFork = !disabled && peer.lastCheckpoint != nil
        return [
            .action(
                title: "Save checkpoint",
                symbol: "smallcircle.filled.circle",
                shortcut: "⌘S",
                disabled: disabled
            ) {
                Task { _ = await store.saveCheckpoint(computer: peer.id) }
            },
            .action(
                title: "Save named checkpoint…",
                symbol: "bookmark",
                shortcut: "⇧⌘S",
                disabled: disabled
            ) {
                coordinator.openDialog(.saveNamedCheckpoint(computerId: peer.id))
            },
            .action(
                title: "Fork from latest…",
                subtitle: peer.lastCheckpoint == nil ? "Save a checkpoint before forking" : nil,
                symbol: "arrow.triangle.branch",
                shortcut: "⇧⌘N",
                disabled: !canFork
            ) {
                coordinator.openDialog(.forkComputer(sourceId: peer.id, initialCheckpoint: peer.lastCheckpoint))
            },
            .separator,
            .action(
                title: "Copy SSH command",
                symbol: "terminal"
            ) {
                Task { await store.copySSH(computer: peer.id) }
            },
            .action(
                title: "Verify record",
                subtitle: verifySubtitle(),
                symbol: "checkmark.shield",
                disabled: store.verifyingComputerIds.contains(peer.id)
            ) {
                Task { await store.verifyRecord(computer: peer.id) }
            },
            .action(
                title: "Computer settings…",
                symbol: "slider.horizontal.3",
                shortcut: "⌘,"
            ) {
                store.openComputerSettings(peer.id)
            },
            .separator,
            .action(
                title: "Stop…",
                symbol: "stop.fill",
                destructive: true,
                disabled: disabled || !peer.state.canStop
            ) {
                coordinator.requestDestructive(.stopComputer(id: peer.id, name: peer.name), store: store)
            },
            .action(
                title: "Drop…",
                symbol: "trash",
                destructive: true,
                disabled: disabled
            ) {
                coordinator.requestDestructive(.dropComputer(id: peer.id, name: peer.name), store: store)
            },
        ]
    }

    private func receiptCopyMenuItems() -> [StudioMenuItem] {
        [
            .action(
                title: "Copy receipt Markdown",
                symbol: "doc.on.doc",
                shortcut: "⇧⌘C"
            ) {
                Task { await store.copyReceiptMarkdown(computer: peer.id) }
            },
            .action(
                title: "Copy receipt JSONL",
                symbol: "curlybraces"
            ) {
                // Omit gaps (no recorded JSON line) and compact each recorded line to one JSONL line.
                let recorded = store.scopedRecords(for: peer.id).filter { $0.kind != .gap }
                guard !recorded.isEmpty else {
                    store.pushToast(.info, "No recorded lines to copy in this span.")
                    return
                }
                let jsonl = recorded
                    .map { Self.compactJSONLine($0.rawJSON) }
                    .joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(jsonl, forType: .string)
                store.pushToast(.success, "Receipt JSONL copied.")
            },
            .separator,
            .action(
                title: "Export receipt…",
                symbol: "square.and.arrow.up",
                shortcut: "⇧⌘E"
            ) {
                StudioReceiptExporter.exportMarkdown(
                    computerId: peer.id,
                    store: store,
                    coordinator: coordinator
                )
            },
        ]
    }

    private static func compactJSONLine(_ raw: String) -> String {
        if let data = raw.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
           JSONSerialization.isValidJSONObject(object),
           let compact = try? JSONSerialization.data(
               withJSONObject: object,
               options: [.sortedKeys, .withoutEscapingSlashes]
           ),
           let singleLine = String(data: compact, encoding: .utf8) {
            return singleLine
        }
        return raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    private func receiptOverflowMenuItems(span: ReceiptSpan) -> [StudioMenuItem] {
        let disabled = isMutatingBlocked
        return [
            .action(
                title: "Fork from #\(span.to)…",
                symbol: "arrow.triangle.branch",
                shortcut: "⇧⌘N",
                disabled: disabled
            ) {
                coordinator.openDialog(.forkComputer(sourceId: peer.id, initialCheckpoint: span.to))
            },
            .action(
                title: "Restore \(peer.name) to #\(span.to)…",
                symbol: "arrow.counterclockwise",
                destructive: true,
                disabled: disabled
            ) {
                coordinator.requestDestructive(
                    .restoreCheckpoint(computerId: peer.id, computerName: peer.name, checkpoint: span.to),
                    store: store
                )
            },
            .separator,
            .action(
                title: "Copy SSH command",
                symbol: "terminal"
            ) {
                Task { await store.copySSH(computer: peer.id) }
            },
            .action(
                title: "Verify record",
                subtitle: verifySubtitle(),
                symbol: "checkmark.shield",
                disabled: store.verifyingComputerIds.contains(peer.id)
            ) {
                Task { await store.verifyRecord(computer: peer.id) }
            },
            .action(
                title: "Computer settings…",
                symbol: "slider.horizontal.3",
                shortcut: "⌘,"
            ) {
                store.openComputerSettings(peer.id)
            },
        ]
    }

    private func verifySubtitle() -> String? {
        if store.verifyingComputerIds.contains(peer.id) { return "Checking…" }
        switch peer.verifyResult {
        case .intact(let lines, _):
            let formatted = lines.formatted(.number.locale(Locale(identifier: "en_US_POSIX")))
            return "Last checked: intact (\(formatted) lines)"
        case .failed(let badLine):
            return "Last checked: failed at line #\(badLine)"
        case nil:
            return nil
        }
    }
}

// MARK: - Conditional 28pt Active Filter / Search Strip

private struct WorkspaceActiveFilterStrip: View {
    let computerId: UInt64
    let activeLens: WorkspaceLens
    let store: StudioStore
    let coordinator: PresentationCoordinator

    @Environment(\.palette) private var palette

    private var searchBinding: Binding<String> {
        Binding(
            get: {
                activeLens == .record
                    ? (store.recordSearchByComputer[computerId] ?? "")
                    : (store.lensSearchByComputer[computerId] ?? "")
            },
            set: { newValue in
                if activeLens == .record {
                    store.recordSearchByComputer[computerId] = newValue
                } else {
                    store.lensSearchByComputer[computerId] = newValue
                }
            }
        )
    }

    private var searchPlaceholder: String {
        switch activeLens {
        case .record: "Search record…"
        case .diff: "Filter changed paths…"
        case .network: "Filter hosts…"
        case .traffic: "Filter model and tool calls…"
        case .audit: "Filter audit notes…"
        }
    }

    private var activeRecordDomains: [RecordDomain] {
        let selected = store.recordDomainsByComputer[computerId] ?? []
        return RecordDomain.allCases.filter { selected.contains($0) }
    }

    private var activeRecordTrust: [RecordTrustFilter] {
        let selected = store.recordTrustByComputer[computerId] ?? []
        return RecordTrustFilter.allCases.filter { selected.contains($0) }
    }

    private var activeTrafficDomains: [RecordDomain] {
        let selected = store.trafficKindFilterByComputer[computerId] ?? []
        return RecordDomain.allCases.filter { selected.contains($0) }
    }

    var body: some View {
        VStack(spacing: Space.none) {
            HStack(spacing: Space.sm) {
                SiloTextField(
                    placeholder: searchPlaceholder,
                    text: searchBinding,
                    compact: true,
                    symbol: "magnifyingglass",
                    clearable: true,
                    focusOnAppear: coordinator.searchBarActive,
                    focusTrigger: coordinator.searchFocusTrigger
                )
                .frame(minWidth: 168, maxWidth: 248)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.xs) {
                        if activeLens == .record {
                            ForEach(activeRecordDomains) { domain in
                                SiloFilterChip(title: domain.title) {
                                    store.recordDomainsByComputer[computerId]?.remove(domain)
                                }
                            }
                            ForEach(activeRecordTrust) { trust in
                                SiloFilterChip(title: trust.title) {
                                    store.recordTrustByComputer[computerId]?.remove(trust)
                                }
                            }
                        } else if activeLens == .traffic {
                            ForEach(activeTrafficDomains) { domain in
                                SiloFilterChip(title: domain.title) {
                                    store.trafficKindFilterByComputer[computerId]?.remove(domain)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if activeLens == .record {
                    let filteredCount = store.filteredRecords(for: computerId).count
                    let scopedCount = store.scopedRecords(for: computerId).count
                    let posix = Locale(identifier: "en_US_POSIX")
                    Text("\(filteredCount.formatted(.number.locale(posix))) of \(scopedCount.formatted(.number.locale(posix)))")
                        .studioFont(.monoMeta)
                        .foregroundStyle(palette.ink3)
                        .fixedSize()
                }

                SiloButton(title: "Clear", role: .ghost, size: .compact) {
                    clearAll()
                }
            }
            .padding(.horizontal, Space.md)
            .frame(height: StudioMetrics.filterStripHeight)
            .background(palette.plane)

            Hairline()
        }
    }

    private func clearAll() {
        if activeLens == .record {
            store.recordSearchByComputer[computerId] = ""
            store.recordDomainsByComputer[computerId] = []
            store.recordTrustByComputer[computerId] = []
        } else {
            store.lensSearchByComputer[computerId] = ""
            if activeLens == .traffic {
                store.trafficKindFilterByComputer[computerId] = []
            }
        }
        coordinator.searchBarActive = false
    }
}
