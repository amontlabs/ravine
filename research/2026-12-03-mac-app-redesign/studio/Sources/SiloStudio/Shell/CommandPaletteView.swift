import AppKit
import SwiftUI

/// Centered top-weighted Command Palette and Multi-Select Filter Mode (surface S3).
///
/// Uses an AppKit `NSTextField` + `NSTextFieldDelegate` so `Tab` pivots cleanly into a computer
/// target chip, `↑`/`↓` navigate rows without moving the text cursor, `Backspace` on an empty
/// query pops `.peerTarget`, and `Return`/`Space` toggle filters without closing.
public struct CommandPaletteView: View {
    public let mode: PaletteMode
    public let store: StudioStore
    public let coordinator: PresentationCoordinator
    @Binding public var appearanceOverride: StudioAppearanceChoice
    public let onExportReceipt: @MainActor (UInt64) -> Void

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var focusTrigger: Int = 0
    @State private var hoveredRowId: String?

    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    public init(
        mode: PaletteMode,
        store: StudioStore,
        coordinator: PresentationCoordinator,
        appearanceOverride: Binding<StudioAppearanceChoice>,
        onExportReceipt: @escaping @MainActor (UInt64) -> Void
    ) {
        self.mode = mode
        self.store = store
        self.coordinator = coordinator
        self._appearanceOverride = appearanceOverride
        self.onExportReceipt = onExportReceipt
    }

    private var isFilterMode: Bool {
        switch mode {
        case .historyFilter, .recordFilter: true
        case .command, .peerTarget: false
        }
    }

    private var entries: [PaletteEntry] {
        switch mode {
        case .command:
            return buildCommandEntries()
        case .peerTarget(let peerId):
            return buildPeerTargetEntries(peerId: peerId)
        case .historyFilter:
            return buildHistoryFilterEntries()
        case .recordFilter(let computerId):
            return buildRecordFilterEntries(computerId: computerId)
        }
    }

    private var groupedEntries: [PaletteGroup] {
        var order: [String] = []
        var bySection: [String: [PaletteEntry]] = [:]
        for entry in entries {
            if bySection[entry.section] == nil {
                order.append(entry.section)
            }
            bySection[entry.section, default: []].append(entry)
        }
        return order.map { section in
            PaletteGroup(title: section, items: bySection[section] ?? [])
        }
    }

    private var clampedSelectedIndex: Int {
        guard !entries.isEmpty else { return 0 }
        return min(max(0, selectedIndex), entries.count - 1)
    }

    private var selectedEntry: PaletteEntry? {
        guard entries.indices.contains(clampedSelectedIndex) else { return nil }
        return entries[clampedSelectedIndex]
    }

    public var body: some View {
        GeometryReader { proxy in
            let maxWidth = max(320, proxy.size.width - Space.xl * 2)
            let panelWidth = min(StudioMetrics.paletteWidth, maxWidth)
            let topOffset = max(48, min(116, proxy.size.height * 0.14))
            let maxPanelHeight = min(440, max(240, proxy.size.height - topOffset - Space.xl))

            ZStack(alignment: .top) {
                palette.scrim.opacity(0.42)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        coordinator.dismissModal()
                    }

                VStack(alignment: .leading, spacing: Space.none) {
                    headerBar
                    Hairline()
                    resultsList
                    Hairline()
                    footerBar
                }
                .frame(width: panelWidth)
                .frame(maxHeight: maxPanelHeight)
                .studioGlass(cornerRadius: Radius.modal)
                .padding(.top, topOffset)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onChange(of: mode) { _, _ in
            query = ""
            selectedIndex = 0
            focusTrigger += 1
        }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: Space.sm) {
            StudioIcon(isFilterMode ? "line.3.horizontal.decrease" : "magnifyingglass", size: .md)
                .foregroundStyle(palette.ink3)

            modeTokenChip

            PaletteInputField(
                text: $query,
                placeholder: placeholderText,
                palette: palette,
                isFilterMode: isFilterMode,
                focusTrigger: focusTrigger,
                onMove: { delta in moveSelection(by: delta) },
                onSubmit: { activateSelected() },
                onTab: { handleTab() },
                onBackspaceEmpty: { handleBackspaceEmpty() },
                onSpaceEmpty: {
                    if isFilterMode { activateSelected() }
                },
                onEscape: { handleEscape() }
            )
            .frame(maxWidth: .infinity)
            .frame(height: 22)

            if isFilterMode, hasActiveFilters {
                SiloButton(title: "Clear all", role: .ghost, size: .compact) {
                    clearActiveFilters()
                }
            } else if !query.isEmpty {
                SiloIconButton(symbol: "xmark.circle.fill", title: "Clear search", compact: true) {
                    query = ""
                    focusTrigger += 1
                }
            } else {
                SiloKeycap(text: "Esc")
            }
        }
        .padding(.horizontal, Space.md)
        .frame(height: 44)
    }

    @ViewBuilder
    private var modeTokenChip: some View {
        switch mode {
        case .command:
            EmptyView()
        case .peerTarget(let peerId):
            let peer = store.computer(peerId)
            let name = peer?.name ?? store.computerName(peerId)
            let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            Button {
                coordinator.openPalette(.command)
            } label: {
                HStack(spacing: Space.xs) {
                    if let peer {
                        ComputerStatusMark(state: peer.state)
                    }
                    Text(name)
                        .studioFont(.monoMeta, weight: .semibold)
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                    StudioIcon("chevron.right", size: .xs)
                        .foregroundStyle(palette.ink3)
                }
                .padding(.horizontal, Space.sm)
                .frame(height: 22)
                .background(shape.fill(palette.surfaceSubtle))
                .overlay(shape.strokeBorder(palette.lineStrong, lineWidth: pixel))
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("Back to all commands")
        case .historyFilter:
            SiloBadge(text: "Filter · History", tone: .neutral, mono: false)
        case .recordFilter(let computerId):
            SiloBadge(text: "Filter · \(store.computerName(computerId))", tone: .neutral, mono: false)
        }
    }

    private var placeholderText: String {
        switch mode {
        case .command:
            return "Search computers, checkpoints, or commands…"
        case .peerTarget(let id):
            return "Actions for \(store.computerName(id))…"
        case .historyFilter:
            return "Filter history by category or computer…"
        case .recordFilter:
            return "Filter record by kind or trust…"
        }
    }

    // MARK: - Results List

    private var resultsList: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                if entries.isEmpty {
                    VStack(spacing: Space.xs) {
                        Text("No match yet.")
                            .studioFont(.body, weight: .medium)
                            .foregroundStyle(palette.ink2)
                        Text("Try another computer, checkpoint number, or command.")
                            .studioFont(.meta)
                            .foregroundStyle(palette.ink3)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Space.xxl)
                } else {
                    LazyVStack(alignment: .leading, spacing: Space.none) {
                        ForEach(groupedEntries) { group in
                            Text(group.title)
                                .studioFont(.section)
                                .foregroundStyle(palette.ink3)
                                .padding(.horizontal, Space.md)
                                .padding(.top, Space.md)
                                .padding(.bottom, Space.xs)

                            ForEach(group.items) { entry in
                                let isSelected = entry.id == selectedEntry?.id
                                PaletteRowView(
                                    entry: entry,
                                    isSelected: isSelected,
                                    isHovered: hoveredRowId == entry.id,
                                    onSelect: {
                                        if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
                                            selectedIndex = idx
                                        }
                                        runEntry(entry)
                                    },
                                    onHoverChange: { hovering in
                                        hoveredRowId = hovering ? entry.id : (hoveredRowId == entry.id ? nil : hoveredRowId)
                                    }
                                )
                                .id(entry.id)
                                .padding(.horizontal, Space.xs)
                            }
                        }
                    }
                    .padding(.bottom, Space.sm)
                }
            }
            .onChange(of: clampedSelectedIndex) { _, newIdx in
                guard entries.indices.contains(newIdx) else { return }
                scrollProxy.scrollTo(entries[newIdx].id, anchor: .center)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Footer Bar

    private var footerBar: some View {
        HStack(spacing: Space.md) {
            switch mode {
            case .command:
                footerHint("↑↓", "Move")
                if selectedEntry?.isDisabled != true {
                    footerHint("↩", "Run")
                }
                if selectedEntry?.pivotComputerId != nil {
                    footerHint("Tab", "Target computer")
                }
                Spacer()
                Text("\(entries.count) \(entries.count == 1 ? "item" : "items")")
                    .studioFont(.monoMeta)
                    .foregroundStyle(palette.ink3)
            case .peerTarget:
                footerHint("↑↓", "Move")
                if selectedEntry?.isDisabled != true {
                    footerHint("↩", "Run")
                }
                footerHint("⌫", "All commands")
                Spacer()
                Text("\(entries.count) \(entries.count == 1 ? "action" : "actions")")
                    .studioFont(.monoMeta)
                    .foregroundStyle(palette.ink3)
            case .historyFilter:
                let activeCount = store.historyCategories.count + store.historyComputers.count
                let matchCount = filteredHistoryCount()
                Text(
                    activeCount > 0
                        ? "\(activeCount) \(activeCount == 1 ? "filter" : "filters") · \(matchCount) matching"
                        : "All \(store.history.count) entries shown"
                )
                .studioFont(.meta)
                .foregroundStyle(palette.ink2)
                Spacer()
                footerHint("↩", "Toggle")
                footerHint("Esc", "Done")
            case .recordFilter(let computerId):
                let domainsCount = store.recordDomainsByComputer[computerId]?.count ?? 0
                let trustCount = store.recordTrustByComputer[computerId]?.count ?? 0
                let activeCount = domainsCount + trustCount
                let shown = store.filteredRecords(for: computerId).count
                let total = store.scopedRecords(for: computerId).count
                Text(
                    activeCount > 0
                        ? "\(activeCount) \(activeCount == 1 ? "filter" : "filters") · \(shown) of \(total) lines"
                        : "\(total) \(total == 1 ? "line" : "lines") in view"
                )
                .studioFont(.meta)
                .foregroundStyle(palette.ink2)
                Spacer()
                footerHint("↩", "Toggle")
                footerHint("Esc", "Done")
            }
        }
        .padding(.horizontal, Space.md)
        .frame(height: 30)
        .background(palette.surfaceSubtle.opacity(0.45))
    }

    private func footerHint(_ key: String, _ caption: String) -> some View {
        HStack(spacing: Space.xs) {
            SiloKeycap(text: key)
            Text(caption)
                .studioFont(.meta)
                .foregroundStyle(palette.ink3)
        }
    }

    // MARK: - Keyboard Actions

    private func moveSelection(by delta: Int) {
        guard !entries.isEmpty else { return }
        let count = entries.count
        selectedIndex = (clampedSelectedIndex + delta + count) % count
    }

    private func activateSelected() {
        guard let entry = selectedEntry else { return }
        runEntry(entry)
    }

    private func runEntry(_ entry: PaletteEntry) {
        guard !entry.isDisabled else { return }
        if entry.closesOnRun {
            coordinator.dismissModal()
        }
        entry.action()
    }

    private func handleTab() {
        guard case .command = mode, let targetId = selectedEntry?.pivotComputerId else { return }
        coordinator.openPalette(.peerTarget(targetId))
    }

    private func handleBackspaceEmpty() -> Bool {
        if case .peerTarget = mode {
            coordinator.openPalette(.command)
            return true
        }
        return false
    }

    private func handleEscape() {
        if isFilterMode {
            coordinator.dismissModal()
            return
        }
        if !query.isEmpty {
            query = ""
            focusTrigger += 1
            return
        }
        if case .peerTarget = mode {
            coordinator.openPalette(.command)
            return
        }
        coordinator.dismissModal()
    }

    private func saveCheckpointDisabledReason(for computerId: UInt64) -> String? {
        if !store.connection.isLive { return "Not connected" }
        if !store.scope(of: computerId).isLive { return "In receipt mode" }
        if store.busyComputerIds.contains(computerId) { return "Busy" }
        return nil
    }

    private var hasActiveFilters: Bool {
        switch mode {
        case .historyFilter:
            return !store.historyCategories.isEmpty || !store.historyComputers.isEmpty
        case .recordFilter(let id):
            let d = store.recordDomainsByComputer[id]?.isEmpty == false
            let t = store.recordTrustByComputer[id]?.isEmpty == false
            return d || t
        case .command, .peerTarget:
            return false
        }
    }

    private func clearActiveFilters() {
        switch mode {
        case .historyFilter:
            store.historyCategories = []
            store.historyComputers = []
        case .recordFilter(let id):
            store.recordDomainsByComputer[id] = []
            store.recordTrustByComputer[id] = []
        case .command, .peerTarget:
            break
        }
    }

    private func filteredHistoryCount() -> Int {
        store.history.filter { entry in
            let catOk = store.historyCategories.isEmpty || store.historyCategories.contains(entry.category)
            let compOk = store.historyComputers.isEmpty || (entry.computerId.map { store.historyComputers.contains($0) } ?? false)
            return catOk && compOk
        }.count
    }

    // MARK: - 1. Command Mode Builder

    private func buildCommandEntries() -> [PaletteEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var raw: [PaletteEntry] = []

        // Section 1: Current context
        if let activeId = store.activeComputerId, let peer = store.computer(activeId) {
            let scope = store.scope(of: activeId)
            let saveDisabledReason = saveCheckpointDisabledReason(for: activeId)

            if case .receipt(let span) = scope {
                raw.append(PaletteEntry(
                    id: "ctx-return-live",
                    section: "Current context",
                    title: "Return to Live",
                    subtitle: peer.name,
                    leading: .symbol("play.circle"),
                    shortcuts: ["⌘L"],
                    keywords: "live exit receipt \(peer.name)"
                ) {
                    store.returnToLive(computer: activeId)
                })

                raw.append(PaletteEntry(
                    id: "ctx-copy-md",
                    section: "Current context",
                    title: "Copy receipt Markdown",
                    subtitle: "\(peer.name) · \(span.spanText)",
                    leading: .symbol("doc.on.doc"),
                    shortcuts: ["⇧⌘C"],
                    keywords: "markdown copy receipt \(peer.name)"
                ) {
                    Task { await store.copyReceiptMarkdown(computer: activeId) }
                })

                raw.append(PaletteEntry(
                    id: "ctx-export-md",
                    section: "Current context",
                    title: "Export receipt…",
                    subtitle: "\(peer.name) · \(span.spanText)",
                    leading: .symbol("square.and.arrow.up"),
                    shortcuts: ["⇧⌘E"],
                    keywords: "export save file receipt \(peer.name)"
                ) {
                    onExportReceipt(activeId)
                })

                raw.append(PaletteEntry(
                    id: "ctx-fork-span",
                    section: "Current context",
                    title: "Fork #\(span.to)…",
                    subtitle: peer.name,
                    leading: .symbol("arrow.triangle.branch"),
                    shortcuts: ["⇧⌘N"],
                    keywords: "fork branch checkpoint \(peer.name)",
                    closesOnRun: false
                ) {
                    coordinator.openDialog(.forkComputer(sourceId: activeId, initialCheckpoint: span.to))
                })

                raw.append(PaletteEntry(
                    id: "ctx-restore-span",
                    section: "Current context",
                    title: "Restore \(peer.name) to #\(span.to)…",
                    subtitle: "Disk goes back to checkpoint #\(span.to)",
                    leading: .symbol("arrow.counterclockwise"),
                    isDestructive: true,
                    keywords: "restore rollback checkpoint \(peer.name)",
                    closesOnRun: false
                ) {
                    coordinator.requestDestructive(
                        .restoreCheckpoint(computerId: activeId, computerName: peer.name, checkpoint: span.to),
                        store: store
                    )
                })

                raw.append(PaletteEntry(
                    id: "ctx-save-cp",
                    section: "Current context",
                    title: "Save checkpoint",
                    subtitle: "\(peer.name) · \(saveDisabledReason ?? "In receipt mode")",
                    leading: .symbol("smallcircle.filled.circle"),
                    shortcuts: ["⌘S"],
                    isDisabled: true,
                    keywords: "checkpoint snapshot save \(peer.name)",
                    closesOnRun: false
                ) {})
            } else {
                raw.append(PaletteEntry(
                    id: "ctx-save-cp",
                    section: "Current context",
                    title: "Save checkpoint",
                    subtitle: saveDisabledReason.map { "\(peer.name) · \($0)" } ?? peer.name,
                    leading: .symbol("smallcircle.filled.circle"),
                    shortcuts: ["⌘S"],
                    isDisabled: saveDisabledReason != nil,
                    keywords: "checkpoint snapshot save \(peer.name)",
                    closesOnRun: saveDisabledReason == nil
                ) {
                    guard saveDisabledReason == nil else { return }
                    Task { _ = await store.saveCheckpoint(computer: activeId) }
                })

                raw.append(PaletteEntry(
                    id: "ctx-save-named-cp",
                    section: "Current context",
                    title: "Save named checkpoint…",
                    subtitle: saveDisabledReason.map { "\(peer.name) · \($0)" } ?? peer.name,
                    leading: .symbol("tag"),
                    shortcuts: ["⇧⌘S"],
                    isDisabled: saveDisabledReason != nil,
                    keywords: "checkpoint name save \(peer.name)",
                    closesOnRun: false
                ) {
                    guard saveDisabledReason == nil else { return }
                    coordinator.openDialog(.saveNamedCheckpoint(computerId: activeId))
                })

                if !store.checkpoints(of: activeId).isEmpty {
                    raw.append(PaletteEntry(
                        id: "ctx-fork",
                        section: "Current context",
                        title: "Fork \(peer.name)…",
                        subtitle: peer.lastCheckpoint.map { "From #\($0)" },
                        leading: .symbol("arrow.triangle.branch"),
                        shortcuts: ["⇧⌘N"],
                        keywords: "fork branch \(peer.name)",
                        closesOnRun: false
                    ) {
                        coordinator.openDialog(.forkComputer(sourceId: activeId, initialCheckpoint: peer.lastCheckpoint))
                    })
                }
            }

            // Network mode direct inline choices for current peer
            for netMode in NetworkMode.allCases where netMode != peer.networkMode {
                raw.append(PaletteEntry(
                    id: "ctx-net-\(netMode.rawValue)",
                    section: "Current context",
                    title: "Set network to \(netMode.title)",
                    subtitle: "\(peer.name) · \(netMode.summary)",
                    leading: .symbol(netMode.symbol),
                    keywords: "network mode \(netMode.rawValue) \(peer.name)"
                ) {
                    Task { await store.setNetworkMode(computer: activeId, mode: netMode) }
                })
            }

            raw.append(PaletteEntry(
                id: "ctx-verify",
                section: "Current context",
                title: "Verify record",
                subtitle: peer.name,
                leading: .symbol("checkmark.shield"),
                keywords: "verify integrity hash record \(peer.name)"
            ) {
                Task { await store.verifyRecord(computer: activeId) }
            })

            raw.append(PaletteEntry(
                id: "ctx-ssh",
                section: "Current context",
                title: "Copy SSH command",
                subtitle: peer.sshCommand,
                leading: .symbol("terminal"),
                keywords: "ssh terminal copy \(peer.name)"
            ) {
                Task { await store.copySSH(computer: activeId) }
            })

            // Lifecycle verb for current peer
            appendLifecycleEntries(for: peer, section: "Current context", into: &raw)
        }

        // Section 2: Waiting links (only when non-empty)
        for link in store.links {
            let peerName = store.computerName(link.computerId)
            raw.append(PaletteEntry(
                id: "link-approve-\(link.id)",
                section: "Waiting links",
                title: "Open in browser: \(link.host)",
                subtitle: peerName,
                leading: .waitingDot,
                keywords: "approve open link browser \(link.host) \(peerName)"
            ) {
                Task { await store.resolveLink(link.id, approve: true) }
            })
            raw.append(PaletteEntry(
                id: "link-deny-\(link.id)",
                section: "Waiting links",
                title: "Deny link: \(link.host)",
                subtitle: peerName,
                leading: .symbol("xmark.circle"),
                keywords: "deny reject link \(link.host) \(peerName)"
            ) {
                Task { await store.resolveLink(link.id, approve: false) }
            })
        }

        // Section 3: Computers (Tab pivots into .peerTarget)
        for (idx, peer) in store.computers.enumerated() {
            let shortcut: [String] = idx < 8 ? ["⌘\(idx + 2)"] : []
            let scopeSubtitle: String? = {
                if case .receipt(let span) = store.scope(of: peer.id) {
                    return "Receipt \(span.spanText) · \(peer.state.title)"
                }
                return "\(peer.state.title) · \(peer.networkMode.title)"
            }()
            raw.append(PaletteEntry(
                id: "peer-\(peer.id)",
                section: "Computers",
                title: peer.name,
                subtitle: scopeSubtitle,
                leading: .computerState(peer.state),
                shortcuts: shortcut,
                trailingHint: "Tab",
                isMonospacedTitle: true,
                pivotComputerId: peer.id,
                keywords: "computer peer \(peer.name) \(peer.state.rawValue)"
            ) {
                store.selectComputer(peer.id)
            })
        }

        // Section 4: Navigate
        raw.append(PaletteEntry(
            id: "nav-overview",
            section: "Navigate",
            title: "Overview",
            subtitle: "Branching timeline",
            leading: .symbol("square.grid.2x2"),
            shortcuts: ["G", "O"],
            keywords: "overview timeline home fleet"
        ) {
            store.showOverview(.timeline)
        })

        raw.append(PaletteEntry(
            id: "nav-history",
            section: "Navigate",
            title: "Overview: History",
            subtitle: "Fleet activity log",
            leading: .symbol("clock.arrow.circlepath"),
            shortcuts: ["G", "H"],
            keywords: "history events log overview"
        ) {
            store.showOverview(.history)
        })

        raw.append(PaletteEntry(
            id: "nav-secrets",
            section: "Navigate",
            title: "Secrets",
            subtitle: "\(store.secrets.count) \(store.secrets.count == 1 ? "secret" : "secrets")",
            leading: .symbol("key"),
            shortcuts: ["G", "S"],
            keywords: "secrets vault credentials tokens"
        ) {
            store.showSecrets()
        })

        if let targetPeerId = store.activeComputerId ?? store.computers.first?.id {
            let peerName = store.computerName(targetPeerId)
            raw.append(PaletteEntry(
                id: "nav-lens-record",
                section: "Navigate",
                title: "Record",
                subtitle: peerName,
                leading: .symbol("list.bullet.rectangle"),
                shortcuts: ["G", "R"],
                keywords: "record lens flight recorder lines \(peerName)"
            ) {
                store.selectLens(.record, computer: targetPeerId)
            })

            raw.append(PaletteEntry(
                id: "nav-lens-diff",
                section: "Navigate",
                title: "Diff",
                subtitle: peerName,
                leading: .symbol("doc.text.magnifyingglass"),
                shortcuts: ["G", "D"],
                keywords: "diff files changes \(peerName)"
            ) {
                store.selectLens(.diff, computer: targetPeerId)
            })

            raw.append(PaletteEntry(
                id: "nav-lens-network",
                section: "Navigate",
                title: "Network",
                subtitle: peerName,
                leading: .symbol("network"),
                shortcuts: ["G", "N"],
                keywords: "network hosts traffic \(peerName)"
            ) {
                store.selectLens(.network, computer: targetPeerId)
            })

            raw.append(PaletteEntry(
                id: "nav-lens-traffic",
                section: "Navigate",
                title: "Traffic",
                subtitle: peerName,
                leading: .symbol("arrow.left.arrow.right"),
                shortcuts: ["G", "M"],
                keywords: "traffic model tool calls \(peerName)"
            ) {
                store.selectLens(.traffic, computer: targetPeerId)
            })

            raw.append(PaletteEntry(
                id: "nav-lens-audit",
                section: "Navigate",
                title: "Audit",
                subtitle: "\(peerName) · Extension",
                leading: .opinionDot,
                keywords: "audit extension opinion classifier \(peerName)"
            ) {
                store.selectLens(.audit, computer: targetPeerId)
            })

            raw.append(PaletteEntry(
                id: "nav-settings",
                section: "Navigate",
                title: "Computer Settings",
                subtitle: peerName,
                leading: .symbol("gearshape"),
                shortcuts: ["G", "C"],
                keywords: "settings hosts ports ssh secrets \(peerName)"
            ) {
                store.openComputerSettings(targetPeerId)
            })
        }

        // Section 5: Actions
        raw.append(PaletteEntry(
            id: "act-new-computer",
            section: "Actions",
            title: "New computer…",
            leading: .symbol("plus.square"),
            shortcuts: ["⌘N"],
            keywords: "create new computer machine",
            closesOnRun: false
        ) {
            coordinator.openDialog(.newComputer)
        })

        raw.append(PaletteEntry(
            id: "act-add-secret",
            section: "Actions",
            title: "Add secret…",
            leading: .symbol("key.fill"),
            keywords: "add create secret token",
            closesOnRun: false
        ) {
            coordinator.openDialog(.addSecret)
        })

        raw.append(PaletteEntry(
            id: "act-toggle-sidebar",
            section: "Actions",
            title: coordinator.sidebarVisible ? "Hide sidebar" : "Show sidebar",
            leading: .symbol("sidebar.leading"),
            shortcuts: ["⌥⌘S"],
            keywords: "sidebar toggle collapse expand"
        ) {
            withStudioAnimation(.move) {
                coordinator.toggleSidebar()
            }
        })

        if let activeId = store.activeComputerId, store.lens(of: activeId) == .record {
            raw.append(PaletteEntry(
                id: "act-toggle-inspector",
                section: "Actions",
                title: coordinator.recordInspectorVisible ? "Hide inspector" : "Show inspector",
                leading: .symbol("sidebar.trailing"),
                shortcuts: ["⌘I"],
                keywords: "inspector toggle detail panel"
            ) {
                withStudioAnimation(.move) {
                    coordinator.toggleRecordInspector()
                }
            })

            raw.append(PaletteEntry(
                id: "act-record-filter",
                section: "Actions",
                title: "Filter record…",
                leading: .symbol("line.3.horizontal.decrease"),
                shortcuts: ["⇧⌘F"],
                keywords: "filter record domain trust",
                closesOnRun: false
            ) {
                coordinator.openPalette(.recordFilter(activeId))
            })
        } else if store.route == .overview && store.overviewMode == .history {
            raw.append(PaletteEntry(
                id: "act-history-filter",
                section: "Actions",
                title: "Filter history…",
                leading: .symbol("line.3.horizontal.decrease"),
                shortcuts: ["⇧⌘F"],
                keywords: "filter history category computer",
                closesOnRun: false
            ) {
                coordinator.openPalette(.historyFilter)
            })
        }

        if !store.connection.isLive {
            raw.append(PaletteEntry(
                id: "act-reconnect",
                section: "Actions",
                title: "Reconnect now",
                subtitle: "Reconnect to Silo's engine",
                leading: .symbol("arrow.clockwise"),
                shortcuts: ["⌘R"],
                keywords: "reconnect engine connect"
            ) {
                Task { await store.reconnectNow() }
            })
        }

        // Section 6: Studio presets & appearance
        for preset in StudioPreset.allCases {
            raw.append(PaletteEntry(
                id: "studio-preset-\(preset.rawValue)",
                section: "Studio",
                title: "Preset: \(preset.title)",
                leading: .symbol("slider.horizontal.3"),
                isChecked: store.preset == preset,
                keywords: "preset studio fixture \(preset.rawValue) \(preset.title)"
            ) {
                store.loadPreset(preset)
            })
        }

        for choice in StudioAppearanceChoice.allCases {
            raw.append(PaletteEntry(
                id: "studio-appearance-\(choice.rawValue)",
                section: "Studio",
                title: "Appearance: \(choice.title)",
                leading: .symbol("circle.lefthalf.filled"),
                isChecked: appearanceOverride == choice,
                keywords: "appearance theme dark light system \(choice.rawValue)"
            ) {
                appearanceOverride = choice
            })
        }

        // Search-only deep results (checkpoints, secrets, per-peer verbs)
        if !trimmed.isEmpty {
            for peer in store.computers {
                for cp in store.checkpoints(of: peer.id).reversed() {
                    let cpTitle = cp.name.map { "#\(cp.id) · \($0)" } ?? "#\(cp.id)"
                    raw.append(PaletteEntry(
                        id: "search-cp-\(peer.id)-\(cp.id)",
                        section: "Checkpoints",
                        title: cpTitle,
                        subtitle: "\(peer.name) · \(cp.trigger.title)",
                        leading: .symbol("smallcircle.filled.circle"),
                        isMonospacedTitle: true,
                        keywords: "checkpoint receipt #\(cp.id) \(cp.name ?? "") \(peer.name)"
                    ) {
                        store.openReceipt(computer: peer.id, span: ReceiptSpan(endingAt: cp.id))
                    })
                }

                if peer.id != store.activeComputerId {
                    appendLifecycleEntries(for: peer, section: "Computer actions", into: &raw)
                }
            }

            for secret in store.secrets {
                raw.append(PaletteEntry(
                    id: "search-sec-copy-\(secret.id)",
                    section: "Secrets",
                    title: "Copy placeholder: \(secret.name)",
                    subtitle: secret.placeholder,
                    leading: .symbol("doc.on.doc"),
                    keywords: "secret placeholder copy \(secret.name) \(secret.placeholder)"
                ) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(secret.placeholder, forType: .string)
                    store.pushToast(.success, "Copied placeholder for \(secret.name).")
                })

                raw.append(PaletteEntry(
                    id: "search-sec-open-\(secret.id)",
                    section: "Secrets",
                    title: "Open secret: \(secret.name)",
                    subtitle: secret.allowedHosts.joined(separator: ", "),
                    leading: .symbol("key"),
                    keywords: "secret open \(secret.name) \(secret.allowedHosts.joined(separator: " "))"
                ) {
                    store.selectedSecretId = secret.id
                    store.showSecrets()
                })
            }
        }

        return filterAndRank(raw, query: trimmed)
    }

    private func appendLifecycleEntries(for peer: PeerComputer, section: String, into list: inout [PaletteEntry]) {
        guard !peer.state.isTransitional else { return }
        switch peer.state {
        case .stopped:
            list.append(PaletteEntry(
                id: "life-start-\(peer.id)",
                section: section,
                title: "Start \(peer.name)",
                leading: .symbol("play"),
                keywords: "start run boot \(peer.name)"
            ) {
                Task { await store.startComputer(peer.id) }
            })
        case .running:
            list.append(PaletteEntry(
                id: "life-pause-\(peer.id)",
                section: section,
                title: "Pause \(peer.name)",
                leading: .symbol("pause"),
                keywords: "pause suspend \(peer.name)"
            ) {
                Task { await store.pauseComputer(peer.id) }
            })
        case .paused:
            list.append(PaletteEntry(
                id: "life-resume-\(peer.id)",
                section: section,
                title: "Resume \(peer.name)",
                leading: .symbol("play"),
                keywords: "resume unpause \(peer.name)"
            ) {
                Task { await store.resumeComputer(peer.id) }
            })
        default:
            break
        }

        if peer.state.canStop {
            list.append(PaletteEntry(
                id: "life-stop-\(peer.id)",
                section: section,
                title: "Stop \(peer.name)…",
                leading: .symbol("stop"),
                isDestructive: true,
                keywords: "stop shutdown \(peer.name)",
                closesOnRun: false
            ) {
                coordinator.requestDestructive(.stopComputer(id: peer.id, name: peer.name), store: store)
            })
        }

        list.append(PaletteEntry(
            id: "life-drop-\(peer.id)",
            section: section,
            title: "Drop \(peer.name)…",
            leading: .symbol("trash"),
            isDestructive: true,
            keywords: "drop delete remove \(peer.name)",
            closesOnRun: false
        ) {
            coordinator.requestDestructive(.dropComputer(id: peer.id, name: peer.name), store: store)
        })
    }

    // MARK: - 2. Peer Target Mode Builder

    private func buildPeerTargetEntries(peerId: UInt64) -> [PaletteEntry] {
        guard let peer = store.computer(peerId) else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = store.scope(of: peerId)
        let saveDisabledReason = saveCheckpointDisabledReason(for: peerId)
        var raw: [PaletteEntry] = []

        if case .receipt(let span) = scope {
            raw.append(PaletteEntry(
                id: "pt-open-live",
                section: "Scope",
                title: "Open Live",
                subtitle: "Leave receipt \(span.spanText)",
                leading: .symbol("play.circle"),
                shortcuts: ["⌘L"],
                keywords: "live open return"
            ) {
                store.openComputerLive(peerId)
            })

            raw.append(PaletteEntry(
                id: "pt-copy-md",
                section: "Scope",
                title: "Copy receipt Markdown",
                subtitle: span.spanText,
                leading: .symbol("doc.on.doc"),
                shortcuts: ["⇧⌘C"],
                keywords: "copy markdown receipt"
            ) {
                Task { await store.copyReceiptMarkdown(computer: peerId) }
            })

            raw.append(PaletteEntry(
                id: "pt-export-md",
                section: "Scope",
                title: "Export receipt…",
                subtitle: span.spanText,
                leading: .symbol("square.and.arrow.up"),
                shortcuts: ["⇧⌘E"],
                keywords: "export receipt file"
            ) {
                onExportReceipt(peerId)
            })

            raw.append(PaletteEntry(
                id: "pt-restore-span",
                section: "Scope",
                title: "Restore to #\(span.to)…",
                leading: .symbol("arrow.counterclockwise"),
                isDestructive: true,
                keywords: "restore checkpoint",
                closesOnRun: false
            ) {
                coordinator.requestDestructive(
                    .restoreCheckpoint(computerId: peerId, computerName: peer.name, checkpoint: span.to),
                    store: store
                )
            })

            raw.append(PaletteEntry(
                id: "pt-save-cp",
                section: "Checkpoints",
                title: "Save checkpoint",
                subtitle: saveDisabledReason ?? "In receipt mode",
                leading: .symbol("smallcircle.filled.circle"),
                shortcuts: ["⌘S"],
                isDisabled: true,
                keywords: "save checkpoint snapshot",
                closesOnRun: false
            ) {})
        } else {
            raw.append(PaletteEntry(
                id: "pt-open",
                section: "Navigate",
                title: "Open \(peer.name)",
                leading: .computerState(peer.state),
                keywords: "open select live"
            ) {
                store.selectComputer(peerId)
            })

            raw.append(PaletteEntry(
                id: "pt-save-cp",
                section: "Checkpoints",
                title: "Save checkpoint",
                subtitle: saveDisabledReason,
                leading: .symbol("smallcircle.filled.circle"),
                shortcuts: ["⌘S"],
                isDisabled: saveDisabledReason != nil,
                keywords: "save checkpoint snapshot",
                closesOnRun: saveDisabledReason == nil
            ) {
                guard saveDisabledReason == nil else { return }
                Task { _ = await store.saveCheckpoint(computer: peerId) }
            })

            raw.append(PaletteEntry(
                id: "pt-save-named",
                section: "Checkpoints",
                title: "Save named checkpoint…",
                subtitle: saveDisabledReason,
                leading: .symbol("tag"),
                shortcuts: ["⇧⌘S"],
                isDisabled: saveDisabledReason != nil,
                keywords: "save named checkpoint",
                closesOnRun: false
            ) {
                guard saveDisabledReason == nil else { return }
                coordinator.openDialog(.saveNamedCheckpoint(computerId: peerId))
            })
        }

        if !store.checkpoints(of: peerId).isEmpty {
            let defaultCp = scope.receiptSpan?.to ?? peer.lastCheckpoint
            raw.append(PaletteEntry(
                id: "pt-fork",
                section: "Checkpoints",
                title: defaultCp.map { "Fork from #\($0)…" } ?? "Fork…",
                leading: .symbol("arrow.triangle.branch"),
                shortcuts: ["⇧⌘N"],
                keywords: "fork branch",
                closesOnRun: false
            ) {
                coordinator.openDialog(.forkComputer(sourceId: peerId, initialCheckpoint: defaultCp))
            })
        }

        // Lenses + Settings
        for lens in WorkspaceLens.allCases {
            raw.append(PaletteEntry(
                id: "pt-lens-\(lens.rawValue)",
                section: "Lenses",
                title: lens.title,
                subtitle: lens.isExtension ? "Extension" : nil,
                leading: lens.isExtension ? .opinionDot : .symbol(symbolForLens(lens)),
                isChecked: store.activeComputerId == peerId && store.lens(of: peerId) == lens,
                keywords: "lens \(lens.rawValue) \(lens.title)"
            ) {
                store.selectLens(lens, computer: peerId)
            })
        }

        raw.append(PaletteEntry(
            id: "pt-settings",
            section: "Lenses",
            title: "Computer Settings…",
            leading: .symbol("gearshape"),
            shortcuts: ["⌘,"],
            keywords: "settings hosts ports ssh secrets"
        ) {
            store.openComputerSettings(peerId)
        })

        // Network mode
        for netMode in NetworkMode.allCases {
            raw.append(PaletteEntry(
                id: "pt-net-\(netMode.rawValue)",
                section: "Network mode",
                title: netMode.title,
                subtitle: netMode.summary,
                leading: .symbol(netMode.symbol),
                isChecked: peer.networkMode == netMode,
                keywords: "network mode \(netMode.rawValue)"
            ) {
                Task { await store.setNetworkMode(computer: peerId, mode: netMode) }
            })
        }

        // Actions & Lifecycle
        raw.append(PaletteEntry(
            id: "pt-ssh",
            section: "Lifecycle",
            title: "Copy SSH command",
            subtitle: peer.sshCommand,
            leading: .symbol("terminal"),
            keywords: "ssh copy terminal"
        ) {
            Task { await store.copySSH(computer: peerId) }
        })

        raw.append(PaletteEntry(
            id: "pt-verify",
            section: "Lifecycle",
            title: "Verify record",
            leading: .symbol("checkmark.shield"),
            keywords: "verify record integrity"
        ) {
            Task { await store.verifyRecord(computer: peerId) }
        })

        appendLifecycleEntries(for: peer, section: "Lifecycle", into: &raw)

        return filterAndRank(raw, query: trimmed)
    }

    // MARK: - 3. History Filter Mode Builder

    private func buildHistoryFilterEntries() -> [PaletteEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var raw: [PaletteEntry] = []

        for category in HistoryCategory.allCases {
            let count = store.history.filter { $0.category == category }.count
            let active = store.historyCategories.contains(category)
            raw.append(PaletteEntry(
                id: "hf-cat-\(category.rawValue)",
                section: "Categories",
                title: category.title,
                subtitle: nil,
                leading: .checkbox(checked: active, symbol: category.symbol),
                countText: "\(count)",
                keywords: "category \(category.rawValue) \(category.title)",
                closesOnRun: false
            ) {
                if store.historyCategories.contains(category) {
                    store.historyCategories.remove(category)
                } else {
                    store.historyCategories.insert(category)
                }
            })
        }

        // Active peers + dropped computers referenced in history
        var seenIds: Set<UInt64> = []
        for peer in store.computers {
            seenIds.insert(peer.id)
            let count = store.history.filter { $0.computerId == peer.id }.count
            let active = store.historyComputers.contains(peer.id)
            raw.append(PaletteEntry(
                id: "hf-comp-\(peer.id)",
                section: "Computers",
                title: peer.name,
                leading: .checkboxComputer(checked: active, state: peer.state),
                countText: "\(count)",
                isMonospacedTitle: true,
                keywords: "computer \(peer.name)",
                closesOnRun: false
            ) {
                if store.historyComputers.contains(peer.id) {
                    store.historyComputers.remove(peer.id)
                } else {
                    store.historyComputers.insert(peer.id)
                }
            })
        }

        for (droppedId, droppedName) in store.droppedComputerNames.sorted(by: { $0.value < $1.value }) where !seenIds.contains(droppedId) {
            let count = store.history.filter { $0.computerId == droppedId }.count
            guard count > 0 else { continue }
            let active = store.historyComputers.contains(droppedId)
            raw.append(PaletteEntry(
                id: "hf-comp-\(droppedId)",
                section: "Computers",
                title: droppedName,
                subtitle: "Dropped",
                leading: .checkbox(checked: active, symbol: nil),
                countText: "\(count)",
                isMonospacedTitle: true,
                isStruckTitle: true,
                keywords: "dropped computer \(droppedName)",
                closesOnRun: false
            ) {
                if store.historyComputers.contains(droppedId) {
                    store.historyComputers.remove(droppedId)
                } else {
                    store.historyComputers.insert(droppedId)
                }
            })
        }

        return filterAndRank(raw, query: trimmed)
    }

    // MARK: - 4. Record Filter Mode Builder

    private func buildRecordFilterEntries(computerId: UInt64) -> [PaletteEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped = store.scopedRecords(for: computerId)
        let activeDomains = store.recordDomainsByComputer[computerId] ?? []
        let activeTrusts = store.recordTrustByComputer[computerId] ?? []
        var raw: [PaletteEntry] = []

        for domain in RecordDomain.allCases {
            let count = scoped.filter { $0.domain == domain }.count
            let active = activeDomains.contains(domain)
            raw.append(PaletteEntry(
                id: "rf-dom-\(domain.rawValue)",
                section: "What",
                title: domain.title,
                leading: .checkbox(checked: active, symbol: symbolForDomain(domain)),
                countText: "\(count)",
                keywords: "what domain \(domain.rawValue) \(domain.title)",
                closesOnRun: false
            ) {
                var set = store.recordDomainsByComputer[computerId] ?? []
                if set.contains(domain) {
                    set.remove(domain)
                } else {
                    set.insert(domain)
                }
                store.recordDomainsByComputer[computerId] = set
            })
        }

        for trust in RecordTrustFilter.allCases {
            let count = scoped.filter { line in
                switch trust {
                case .facts: line.kind == .fact
                case .reports: line.kind == .report
                case .gaps: line.kind == .gap
                case .unreadable: line.kind == .unreadable
                }
            }.count
            let active = activeTrusts.contains(trust)
            raw.append(PaletteEntry(
                id: "rf-trust-\(trust.rawValue)",
                section: "Trust",
                title: trust.title,
                leading: .checkboxEpistemic(checked: active, kind: epistemicKind(for: trust)),
                countText: "\(count)",
                keywords: "trust \(trust.rawValue) \(trust.title)",
                closesOnRun: false
            ) {
                var set = store.recordTrustByComputer[computerId] ?? []
                if set.contains(trust) {
                    set.remove(trust)
                } else {
                    set.insert(trust)
                }
                store.recordTrustByComputer[computerId] = set
            })
        }

        return filterAndRank(raw, query: trimmed)
    }

    // MARK: - Helpers & Fuzzy Ranking

    private func symbolForLens(_ lens: WorkspaceLens) -> String {
        switch lens {
        case .record: "list.bullet.rectangle"
        case .diff: "doc.text.magnifyingglass"
        case .network: "network"
        case .traffic: "arrow.left.arrow.right"
        case .audit: "sparkles"
        }
    }

    private func symbolForDomain(_ domain: RecordDomain) -> String {
        switch domain {
        case .model: "cpu"
        case .tool: "wrench"
        case .files: "doc"
        case .network: "network"
        case .control: "slider.horizontal.3"
        }
    }

    private func epistemicKind(for trust: RecordTrustFilter) -> EpistemicKind {
        switch trust {
        case .facts: .fact
        case .reports: .report
        case .gaps: .gap
        case .unreadable: .unreadable
        }
    }

    private func filterAndRank(_ items: [PaletteEntry], query: String) -> [PaletteEntry] {
        guard !query.isEmpty else { return items }
        var scored: [(entry: PaletteEntry, score: Int, order: Int)] = []
        for (idx, item) in items.enumerated() {
            if let titleMatch = FuzzyMatcher.match(query: query, target: item.title) {
                var updated = item
                updated.matchedTitleIndices = titleMatch.positions
                scored.append((updated, titleMatch.score + 40, idx))
            } else {
                let haystack = [item.title, item.subtitle ?? "", item.keywords].joined(separator: " ")
                if let fallback = FuzzyMatcher.match(query: query, target: haystack) {
                    scored.append((item, fallback.score, idx))
                }
            }
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.order < rhs.order
            }
            .map(\.entry)
    }
}

// MARK: - Models & Fuzzy Matcher

private struct PaletteGroup: Identifiable {
    var id: String { title }
    let title: String
    let items: [PaletteEntry]
}

private enum PaletteLeading {
    case symbol(String)
    case computerState(ComputerState)
    case waitingDot
    case opinionDot
    case checkbox(checked: Bool, symbol: String?)
    case checkboxComputer(checked: Bool, state: ComputerState)
    case checkboxEpistemic(checked: Bool, kind: EpistemicKind)
}

private struct PaletteEntry: Identifiable {
    let id: String
    let section: String
    let title: String
    var subtitle: String? = nil
    let leading: PaletteLeading
    var shortcuts: [String] = []
    var trailingHint: String? = nil
    var countText: String? = nil
    var isChecked: Bool = false
    var isDestructive: Bool = false
    var isDisabled: Bool = false
    var isMonospacedTitle: Bool = false
    var isStruckTitle: Bool = false
    var pivotComputerId: UInt64? = nil
    var keywords: String = ""
    var closesOnRun: Bool = true
    var matchedTitleIndices: Set<Int> = []
    let action: @MainActor () -> Void
}

private enum FuzzyMatcher {
    struct MatchResult {
        let score: Int
        let positions: Set<Int>
    }

    static func match(query: String, target: String) -> MatchResult? {
        let qChars = Array(query.lowercased())
        guard !qChars.isEmpty else { return MatchResult(score: 0, positions: []) }
        let tChars = Array(target)
        let tLower = Array(target.lowercased())

        var qIdx = 0
        var positions: Set<Int> = []
        var score = 0
        var lastMatch = -2

        for tIdx in tLower.indices {
            if tLower[tIdx] == qChars[qIdx] {
                positions.insert(tIdx)
                score += 10
                if tIdx == 0 {
                    score += 18
                } else if tIdx == lastMatch + 1 {
                    score += 14
                } else {
                    let prev = tChars[tIdx - 1]
                    if prev == " " || prev == "-" || prev == "_" || prev == ":" || prev == "/" || prev == "." {
                        score += 12
                    } else if tChars[tIdx].isUppercase && prev.isLowercase {
                        score += 8
                    }
                }
                lastMatch = tIdx
                qIdx += 1
                if qIdx == qChars.count {
                    break
                }
            }
        }

        guard qIdx == qChars.count else { return nil }
        if tLower.starts(with: qChars) {
            score += 24
        }
        // Slight preference for tighter titles.
        score -= min(tChars.count, 40) / 4
        return MatchResult(score: score, positions: positions)
    }
}

// MARK: - Palette Row View

private struct PaletteRowView: View {
    let entry: PaletteEntry
    let isSelected: Bool
    let isHovered: Bool
    let onSelect: @MainActor () -> Void
    let onHoverChange: @MainActor (Bool) -> Void

    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        HStack(spacing: Space.sm) {
            leadingView

            HStack(spacing: Space.sm) {
                Text(attributedTitle)
                    .strikethrough(entry.isStruckTitle)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let subtitle = entry.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .studioFont(.meta)
                        .foregroundStyle(entry.isDisabled ? palette.ink3 : (isSelected ? palette.ink2 : palette.ink3))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailingView
        }
        .padding(.horizontal, Space.sm)
        .frame(height: StudioMetrics.navRowHeight)
        .background(shape.fill(rowFill))
        .contentShape(Rectangle())
        .onTapGesture {
            guard !entry.isDisabled else { return }
            onSelect()
        }
        .onHover { hovering in
            onHoverChange(hovering)
        }
        .accessibilityHint(entry.isDisabled ? (entry.subtitle ?? "Unavailable") : "")
    }

    private var rowFill: Color {
        if entry.isDisabled {
            return isSelected ? palette.activeFill.opacity(0.55) : .clear
        }
        if isSelected { return palette.activeFill }
        if isHovered { return palette.hover }
        return .clear
    }

    @ViewBuilder
    private var leadingView: some View {
        switch entry.leading {
        case .symbol(let name):
            StudioIcon(name, size: .sm)
                .foregroundStyle(
                    entry.isDisabled
                        ? palette.ink3
                        : (entry.isDestructive ? palette.crimsonText : (isSelected ? palette.ink : palette.ink2))
                )
                .frame(width: 16, alignment: .center)
        case .computerState(let state):
            ComputerStatusMark(state: state)
                .frame(width: 16, alignment: .center)
        case .waitingDot:
            WaitingDot()
                .frame(width: 16, alignment: .center)
        case .opinionDot:
            Circle()
                .fill(palette.opinion)
                .frame(width: 6, height: 6)
                .frame(width: 16, alignment: .center)
        case .checkbox(let checked, let symbol):
            HStack(spacing: Space.sm) {
                checkboxMark(checked: checked)
                if let symbol {
                    StudioIcon(symbol, size: .sm)
                        .foregroundStyle(isSelected ? palette.ink : palette.ink2)
                        .frame(width: 14, alignment: .center)
                }
            }
        case .checkboxComputer(let checked, let state):
            HStack(spacing: Space.sm) {
                checkboxMark(checked: checked)
                ComputerStatusMark(state: state)
                    .frame(width: 14, alignment: .center)
            }
        case .checkboxEpistemic(let checked, let kind):
            HStack(spacing: Space.sm) {
                checkboxMark(checked: checked)
                EpistemicRail(kind: kind)
                    .frame(height: 16)
            }
        }
    }

    private func checkboxMark(checked: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)
        return ZStack {
            shape.fill(checked ? palette.ink : Color.clear)
            shape.strokeBorder(checked ? palette.ink : palette.lineStrong, lineWidth: pixel)
            if checked {
                StudioIcon("checkmark", size: .xs)
                    .foregroundStyle(palette.canvas)
            }
        }
        .frame(width: 14, height: 14)
    }

    @ViewBuilder
    private var trailingView: some View {
        HStack(spacing: Space.xs) {
            if let countText = entry.countText {
                Text(countText)
                    .studioFont(.monoMeta)
                    .foregroundStyle(isSelected ? palette.ink2 : palette.ink3)
            }

            if entry.isChecked {
                StudioIcon("checkmark", size: .xs)
                    .foregroundStyle(palette.ink)
            }

            if let hint = entry.trailingHint, isSelected {
                HStack(spacing: Space.xxs) {
                    Text("Actions")
                        .studioFont(.section)
                        .foregroundStyle(palette.ink3)
                    SiloKeycap(text: hint)
                }
            }

            if !entry.shortcuts.isEmpty {
                HStack(spacing: Space.xxs) {
                    ForEach(Array(entry.shortcuts.enumerated()), id: \.offset) { _, key in
                        SiloKeycap(text: key)
                    }
                }
                .opacity(entry.isDisabled ? StudioMetrics.disabledOpacity : 1.0)
            }
        }
    }

    private var attributedTitle: AttributedString {
        let role: StudioType = entry.isMonospacedTitle ? .mono : .body
        let baseColor: Color = {
            if entry.isDisabled { return palette.ink3 }
            if entry.isDestructive { return palette.crimsonText }
            if entry.isStruckTitle { return palette.ink3 }
            return isSelected ? palette.ink : palette.ink2
        }()
        let highlightColor: Color = {
            if entry.isDisabled { return palette.ink2 }
            return entry.isDestructive ? palette.crimsonText : palette.ink
        }()

        if entry.matchedTitleIndices.isEmpty {
            var out = AttributedString(entry.title)
            let weight: Font.Weight = (!entry.isDisabled && isSelected) ? .medium : .regular
            out[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = .studio(role, weight: weight)
            out[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = baseColor
            return out
        }

        var out = AttributedString()
        for (index, ch) in entry.title.enumerated() {
            var run = AttributedString(String(ch))
            let matched = entry.matchedTitleIndices.contains(index)
            run[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = .studio(role, weight: matched ? .semibold : .regular)
            run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = matched ? highlightColor : baseColor
            out.append(run)
        }
        return out
    }
}

// MARK: - AppKit NSTextField Wrapper for Palette Keyboard Control

private struct PaletteInputField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let palette: StudioPalette
    let isFilterMode: Bool
    let focusTrigger: Int
    let onMove: @MainActor (Int) -> Void
    let onSubmit: @MainActor () -> Void
    let onTab: @MainActor () -> Void
    let onBackspaceEmpty: @MainActor () -> Bool
    let onSpaceEmpty: @MainActor () -> Void
    let onEscape: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            isFilterMode: isFilterMode,
            onMove: onMove,
            onSubmit: onSubmit,
            onTab: onTab,
            onBackspaceEmpty: onBackspaceEmpty,
            onSpaceEmpty: onSpaceEmpty,
            onEscape: onEscape
        )
    }

    func makeNSView(context: Context) -> PaletteNSTextField {
        let field = PaletteNSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.allowsEditingTextAttributes = false
        field.isAutomaticTextCompletionEnabled = false
        field.lineBreakMode = .byClipping
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.stringValue = text
        field.lastFocusTrigger = focusTrigger
        style(field)
        return field
    }

    func updateNSView(_ field: PaletteNSTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.isFilterMode = isFilterMode
        context.coordinator.onMove = onMove
        context.coordinator.onSubmit = onSubmit
        context.coordinator.onTab = onTab
        context.coordinator.onBackspaceEmpty = onBackspaceEmpty
        context.coordinator.onSpaceEmpty = onSpaceEmpty
        context.coordinator.onEscape = onEscape

        if field.stringValue != text {
            field.stringValue = text
            context.coordinator.previousValue = text
        }
        style(field)

        if field.lastFocusTrigger != focusTrigger {
            field.lastFocusTrigger = focusTrigger
            field.focusNow()
        }
    }

    private func style(_ field: PaletteNSTextField) {
        let font = NSFont.studio(.body)
        field.font = font
        field.textColor = palette.nsInk
        field.insertionPointColor = palette.nsInk
        (field.currentEditor() as? NSTextView)?.insertionPointColor = palette.nsInk
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: palette.nsInk3, .font: font]
        )
        field.setAccessibilityLabel(placeholder)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var isFilterMode: Bool
        var onMove: @MainActor (Int) -> Void
        var onSubmit: @MainActor () -> Void
        var onTab: @MainActor () -> Void
        var onBackspaceEmpty: @MainActor () -> Bool
        var onSpaceEmpty: @MainActor () -> Void
        var onEscape: @MainActor () -> Void
        var previousValue: String

        init(
            text: Binding<String>,
            isFilterMode: Bool,
            onMove: @escaping @MainActor (Int) -> Void,
            onSubmit: @escaping @MainActor () -> Void,
            onTab: @escaping @MainActor () -> Void,
            onBackspaceEmpty: @escaping @MainActor () -> Bool,
            onSpaceEmpty: @escaping @MainActor () -> Void,
            onEscape: @escaping @MainActor () -> Void
        ) {
            self.text = text
            self.isFilterMode = isFilterMode
            self.onMove = onMove
            self.onSubmit = onSubmit
            self.onTab = onTab
            self.onBackspaceEmpty = onBackspaceEmpty
            self.onSpaceEmpty = onSpaceEmpty
            self.onEscape = onEscape
            self.previousValue = text.wrappedValue
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let current = field.stringValue
            // In Filter Mode, Space on an empty input toggles the highlighted filter item.
            if isFilterMode, previousValue.isEmpty, current == " " {
                field.stringValue = ""
                text.wrappedValue = ""
                previousValue = ""
                onSpaceEmpty()
                return
            }
            previousValue = current
            text.wrappedValue = current
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                onMove(-1)
                return true
            case #selector(NSResponder.moveDown(_:)):
                onMove(1)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                onSubmit()
                return true
            case #selector(NSResponder.insertTab(_:)):
                onTab()
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                return true
            case #selector(NSResponder.deleteBackward(_:)):
                if let field = control as? NSTextField, field.stringValue.isEmpty {
                    return onBackspaceEmpty()
                }
                return false
            case #selector(NSResponder.cancelOperation(_:)):
                onEscape()
                return true
            default:
                return false
            }
        }
    }
}

final class PaletteNSTextField: NSTextField {
    var insertionPointColor: NSColor = .textColor
    var lastFocusTrigger: Int = 0

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        focusNow()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted, let editor = currentEditor() as? NSTextView {
            editor.insertionPointColor = insertionPointColor
        }
        return accepted
    }

    func focusNow() {
        Task { @MainActor [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
            if let editor = self.currentEditor() as? NSTextView {
                editor.insertionPointColor = self.insertionPointColor
                editor.selectedRange = NSRange(location: editor.string.utf16.count, length: 0)
            }
        }
    }
}
