import AppKit
import SwiftUI

// MARK: - Overview Page View

/// Top-level Overview surface hosting the `40pt` context header, conditional `28pt`
/// `ActiveFilterStrip` (History mode), collapsible pure-amber `OverviewAsksStrip`
/// (waiting browser sign-in links), and the sculptural `OverviewTimelineView` /
/// `OverviewHistoryView` stage.
public struct OverviewPageView: View {
    private let store: StudioStore
    private let coordinator: PresentationCoordinator

    @Environment(\.palette) private var palette

    public init(store: StudioStore, coordinator: PresentationCoordinator) {
        self.store = store
        self.coordinator = coordinator
    }

    private var showHistoryFilterStrip: Bool {
        store.overviewMode == .history
            && (coordinator.searchBarActive
                || !store.historySearch.isEmpty
                || !store.historyCategories.isEmpty
                || !store.historyComputers.isEmpty)
    }

    public var body: some View {
        VStack(spacing: Space.none) {
            headerBar
            Hairline()

            if !store.links.isEmpty {
                OverviewAsksStrip(store: store)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if showHistoryFilterStrip {
                historyFilterStrip
                    .transition(.opacity)
            }

            stageContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(palette.canvas)
        .studioAnimation(.stage, value: store.links.isEmpty)
        .studioAnimation(.stage, value: showHistoryFilterStrip)
        .studioAnimation(.stage, value: store.overviewMode)
    }

    // MARK: - 40pt Context Header

    private var headerLeadingInset: CGFloat {
        if coordinator.sidebarVisible {
            return Space.lg
        }
        let base = coordinator.isFullScreen ? Space.md : coordinator.trafficLightTrailingInset
        return base + 36
    }

    private var overviewModeBinding: Binding<OverviewMode> {
        Binding(
            get: { store.overviewMode },
            set: { newMode in
                if newMode != store.overviewMode {
                    store.showOverview(newMode)
                }
            }
        )
    }

    private var headerBar: some View {
        HStack(spacing: Space.md) {
            HStack(spacing: Space.md) {
                Text("Overview")
                    .studioFont(.headerTitle)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)

                SiloSegmentedControl(
                    options: OverviewMode.allCases,
                    selection: overviewModeBinding,
                    title: \.title,
                    compact: true
                )
            }

            if !store.connection.isLive {
                connectionStamp
            }

            Spacer(minLength: Space.sm)

            switch store.overviewMode {
            case .timeline:
                timelineHeaderControls
            case .history:
                historyHeaderControls
            }
        }
        .padding(.leading, headerLeadingInset)
        .padding(.trailing, Space.lg)
        .frame(height: StudioMetrics.headerHeight)
        .background(palette.plane)
    }

    @ViewBuilder
    private var connectionStamp: some View {
        switch store.connection {
        case .live:
            EmptyView()
        case .syncing:
            HStack(spacing: 5) {
                BusySpinner(size: 10, color: palette.ink3)
                Text("Reading…")
                    .studioFont(.monoMeta, weight: .regular)
                    .foregroundStyle(palette.ink3)
            }
            .lineLimit(1)
        case .disconnected:
            Text("Not connected")
                .studioFont(.monoMeta, weight: .regular)
                .foregroundStyle(palette.ink3)
                .lineLimit(1)
                .help("Not connected to Silo's engine")
        }
    }

    @ViewBuilder
    private var timelineHeaderControls: some View {
        let flaggedCount = store.flaggedComputerIds.count

        HStack(spacing: Space.sm) {
            if flaggedCount > 0 {
                FlaggedFilterToggle(
                    count: flaggedCount,
                    isOn: store.overviewFlaggedOnly
                ) {
                    withStudioAnimation(.hover) {
                        store.overviewFlaggedOnly.toggle()
                    }
                }
            }

            TimelineZoomControl(
                zoomScale: Binding(
                    get: { coordinator.timelineZoomScale },
                    set: { coordinator.timelineZoomScale = $0 }
                )
            )
        }
    }

    private var historyHeaderControls: some View {
        let activeFilterCount = store.historyCategories.count + store.historyComputers.count
        let searchActive = coordinator.searchBarActive || !store.historySearch.isEmpty

        return HStack(spacing: Space.xs) {
            if store.historyIsPartial {
                SiloBadge(text: "Partial history", tone: .neutral, mono: false)
                    .help("Showing the recent slice of history")
                    .padding(.trailing, Space.xs)
            }

            SiloIconButton(
                symbol: "line.3.horizontal.decrease",
                title: "Filter history",
                compact: true,
                isOn: activeFilterCount > 0,
                badgeCount: activeFilterCount
            ) {
                coordinator.openPalette(.historyFilter)
            }

            SiloIconButton(
                symbol: "magnifyingglass",
                title: "Search history",
                compact: true,
                isOn: searchActive
            ) {
                if coordinator.searchBarActive && store.historySearch.isEmpty {
                    coordinator.searchBarActive = false
                } else {
                    coordinator.focusSearch()
                }
            }
        }
    }

    // MARK: - Conditional 28pt ActiveFilterStrip (History Mode)

    private var historyFilterStrip: some View {
        let sortedCategories = HistoryCategory.allCases.filter { store.historyCategories.contains($0) }
        let sortedComputerIds = store.historyComputers.sorted {
            store.computerName($0).localizedCaseInsensitiveCompare(store.computerName($1)) == .orderedAscending
        }

        return VStack(spacing: Space.none) {
            HStack(spacing: Space.sm) {
                SiloTextField(
                    placeholder: "Search history…",
                    text: Binding(
                        get: { store.historySearch },
                        set: { store.historySearch = $0 }
                    ),
                    compact: true,
                    symbol: "magnifyingglass",
                    clearable: true,
                    focusOnAppear: coordinator.searchBarActive,
                    focusTrigger: coordinator.searchFocusTrigger
                )
                .frame(minWidth: 168, idealWidth: 216, maxWidth: 248)

                if !sortedCategories.isEmpty || !sortedComputerIds.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Space.xs) {
                            ForEach(sortedCategories) { category in
                                SiloFilterChip(
                                    symbol: category.symbol,
                                    title: category.title
                                ) {
                                    store.historyCategories.remove(category)
                                }
                            }
                            ForEach(sortedComputerIds, id: \.self) { compId in
                                let isDropped = store.computer(compId) == nil
                                SiloFilterChip(
                                    title: store.computerName(compId),
                                    struck: isDropped
                                ) {
                                    store.historyComputers.remove(compId)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: Space.sm)
                }

                SiloButton(title: "Clear", role: .ghost, size: .compact) {
                    store.historySearch = ""
                    store.historyCategories.removeAll()
                    store.historyComputers.removeAll()
                    coordinator.searchBarActive = false
                }
            }
            .padding(.horizontal, Space.lg)
            .frame(height: StudioMetrics.filterStripHeight)
            .background(palette.plane)

            Hairline()
        }
    }

    // MARK: - Stage Content

    @ViewBuilder
    private var stageContent: some View {
        switch store.overviewMode {
        case .timeline:
            OverviewTimelineView(store: store, coordinator: coordinator)
        case .history:
            OverviewHistoryView(store: store, coordinator: coordinator)
        }
    }
}

// MARK: - Header Controls

private struct FlaggedFilterToggle: View {
    let count: Int
    let isOn: Bool
    let action: @MainActor () -> Void

    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        Button(action: action) {
            HStack(spacing: 6) {
                Circle()
                    .fill(isOn ? palette.ink : palette.ink2)
                    .frame(width: 6, height: 6)
                Text("Flagged (\(count))")
                    .font(.studio(.meta, weight: .medium))
                    .foregroundStyle(isOn || hovering ? palette.ink : palette.ink2)
            }
            .padding(.horizontal, Space.sm)
            .frame(height: StudioMetrics.compactControlHeight)
            .background(shape.fill(isOn ? palette.activeFill : (hovering ? palette.hover : .clear)))
            .overlay(shape.strokeBorder(isOn ? palette.lineStrong : palette.line, lineWidth: pixel))
            .overlay {
                FocusRing(visible: focused, radius: Radius.control)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($focused)
        .onHover { hovering = $0 }
        .studioAnimation(.hover, value: hovering)
        .studioAnimation(.tactile, value: isOn)
        .help("Show only flagged computers")
        .accessibilityLabel("Flagged computers, \(count)")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct TimelineZoomControl: View {
    @Binding var zoomScale: CGFloat

    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    private static let minZoom: CGFloat = 0.5
    private static let maxZoom: CGFloat = 3.0
    private static let step: CGFloat = 0.25

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
        let atMin = zoomScale <= Self.minZoom + 0.001
        let atMax = zoomScale >= Self.maxZoom - 0.001
        let isDefault = abs(zoomScale - 1.0) < 0.01

        HStack(spacing: Space.none) {
            ZoomClusterButton(
                title: "Zoom out timeline",
                disabled: atMin
            ) {
                StudioIcon("minus", size: .xs)
            } action: {
                let next = max(Self.minZoom, ((zoomScale - Self.step) * 4).rounded() / 4)
                if next <= Self.minZoom + 0.001 { StudioHaptics.levelChange() }
                withStudioAnimation(.tactile) { zoomScale = next }
            }

            Hairline(vertical: true)
                .frame(height: 12)

            ZoomClusterButton(
                title: "Reset zoom to fit",
                disabled: false,
                dimLabel: isDefault
            ) {
                Text("Fit")
                    .font(.studio(.meta, weight: .medium))
            } action: {
                if !isDefault { StudioHaptics.alignment() }
                withStudioAnimation(.move) { zoomScale = 1.0 }
            }

            Hairline(vertical: true)
                .frame(height: 12)

            ZoomClusterButton(
                title: "Zoom in timeline",
                disabled: atMax
            ) {
                StudioIcon("plus", size: .xs)
            } action: {
                let next = min(Self.maxZoom, ((zoomScale + Self.step) * 4).rounded() / 4)
                if next >= Self.maxZoom - 0.001 { StudioHaptics.levelChange() }
                withStudioAnimation(.tactile) { zoomScale = next }
            }
        }
        .frame(height: StudioMetrics.compactControlHeight)
        .background(shape.fill(palette.surfaceSubtle))
        .overlay(shape.strokeBorder(palette.line, lineWidth: pixel))
    }
}

private struct ZoomClusterButton<Label: View>: View {
    let title: String
    let disabled: Bool
    var dimLabel: Bool = false
    @ViewBuilder let label: Label
    let action: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button {
            guard !disabled else { return }
            action()
        } label: {
            label
                .foregroundStyle(foreground)
                .padding(.horizontal, Space.sm)
                .frame(minWidth: 24, maxHeight: .infinity)
                .background(hovering && !disabled ? palette.hover : .clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .studioAnimation(.hover, value: hovering)
        .help(title)
        .accessibilityLabel(title)
    }

    private var foreground: Color {
        if disabled { return palette.ink3.opacity(0.45) }
        if hovering { return palette.ink }
        return dimLabel ? palette.ink3 : palette.ink2
    }
}

// MARK: - Collapsible Pure-Amber OverviewAsksStrip

private struct OverviewAsksStrip: View {
    let store: StudioStore

    @State private var isExpanded = true
    @State private var resolvingApproveByLinkId: [UInt64: Bool] = [:]
    @State private var headerHovered = false

    @Environment(\.palette) private var palette

    private static let maxUnscrolledRows = 3
    private static let maxScrollHeight: CGFloat = 132

    var body: some View {
        let allLinks = store.links

        VStack(spacing: Space.none) {
            VStack(spacing: Space.none) {
                stripHeader(count: allLinks.count)

                if isExpanded {
                    Hairline(color: palette.line.opacity(0.65))

                    if allLinks.count > Self.maxUnscrolledRows {
                        ScrollView(.vertical) {
                            askRowsList(allLinks)
                        }
                        .frame(maxHeight: Self.maxScrollHeight)
                    } else {
                        askRowsList(allLinks)
                    }
                }
            }
            .background(palette.plane)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(palette.amber)
                    .frame(width: 2)
                    .accessibilityHidden(true)
            }

            Hairline()
        }
        .studioAnimation(.move, value: isExpanded)
        .studioAnimation(.move, value: allLinks.map(\.id))
    }

    private func askRowsList(_ links: [WaitingLinkEntry]) -> some View {
        VStack(spacing: Space.none) {
            ForEach(Array(links.enumerated()), id: \.element.id) { index, link in
                if index > 0 {
                    Hairline(color: palette.line.opacity(0.7))
                        .padding(.leading, Space.lg)
                }
                askRow(link)
            }
        }
    }

    private func stripHeader(count: Int) -> some View {
        Button {
            withStudioAnimation(.move) {
                isExpanded.toggle()
            }
        } label: {
            HStack(spacing: Space.sm) {
                WaitingDot()
                Text(count == 1 ? "1 link waiting" : "\(count) links waiting")
                    .font(.studio(.meta, weight: .semibold))
                    .foregroundStyle(palette.amberText)
                Spacer()
                StudioIcon(isExpanded ? "chevron.down" : "chevron.right", size: .xs)
                    .foregroundStyle(headerHovered ? palette.ink2 : palette.ink3)
            }
            .padding(.horizontal, Space.lg)
            .frame(height: 26)
            .background(headerHovered ? palette.hover : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { headerHovered = $0 }
        .studioAnimation(.hover, value: headerHovered)
        .help(isExpanded ? "Collapse waiting links" : "Expand waiting links")
    }

    private func askRow(_ link: WaitingLinkEntry) -> some View {
        let isBusy = store.busyLinkIds.contains(link.id)
        let approvingBusy = isBusy && resolvingApproveByLinkId[link.id] == true
        let denyingBusy = isBusy && resolvingApproveByLinkId[link.id] == false
        let connected = store.connection.isLive
        let computerName = store.computerName(link.computerId)

        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.sm) {
                Button {
                    store.selectComputer(link.computerId)
                } label: {
                    Text(computerName)
                        .studioFont(.mono, weight: .medium)
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Open \(computerName)")

                Text("·")
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)

                HStack(spacing: 6) {
                    Text(link.host)
                        .font(.studio(.body, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if let pathPart = formattedURLPath(link.url) {
                        Text(pathPart)
                            .studioFont(.monoMeta, weight: .regular)
                            .foregroundStyle(palette.ink2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .help(link.url)

                if let port = link.callbackPort {
                    SiloBadge(text: "localhost:\(port)", tone: .neutral, mono: true)
                }

                Spacer(minLength: Space.sm)

                HStack(spacing: Space.sm) {
                    SiloButton(
                        title: "Deny",
                        role: .secondary,
                        size: .compact,
                        isBusy: denyingBusy
                    ) {
                        resolve(link.id, approve: false)
                    }
                    .disabled(!connected || (isBusy && !denyingBusy))
                    .help(connected ? "Deny sign-in link" : "Not connected to Silo's engine")

                    SiloButton(
                        title: "Open in browser",
                        role: .primary,
                        size: .compact,
                        isBusy: approvingBusy
                    ) {
                        resolve(link.id, approve: true)
                    }
                    .disabled(!connected || (isBusy && !approvingBusy))
                    .help(connected ? "Open sign-in link in browser" : "Not connected to Silo's engine")
                }
            }

            if let error = link.lastError, !error.isEmpty {
                Text(error)
                    .studioFont(.meta)
                    .foregroundStyle(palette.crimsonText)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, Space.lg)
        .padding(.vertical, 6)
        .studioContextMenu {
            [
                .action(title: "Copy URL", symbol: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link.url, forType: .string)
                    store.pushToast(.info, "Copied link URL.")
                },
                .action(title: "Open \(computerName)", symbol: "macwindow") {
                    store.selectComputer(link.computerId)
                },
            ]
        }
    }

    private func resolve(_ linkId: UInt64, approve: Bool) {
        guard store.connection.isLive, !store.busyLinkIds.contains(linkId) else { return }
        resolvingApproveByLinkId[linkId] = approve
        Task {
            await store.resolveLink(linkId, approve: approve)
            resolvingApproveByLinkId.removeValue(forKey: linkId)
        }
    }

    private func formattedURLPath(_ raw: String) -> String? {
        guard let comps = URLComponents(string: raw) else { return raw }
        let noisyKeys: Set<String> = [
            "redirect_uri", "redirect_url", "callback", "callback_uri",
            "state", "nonce", "code_challenge", "code_challenge_method",
        ]
        let cleanItems = (comps.queryItems ?? []).compactMap { item -> String? in
            let key = item.name.lowercased()
            guard !noisyKeys.contains(key) else { return nil }
            if let value = item.value, !value.isEmpty {
                guard !value.contains("://"), value.count <= 36 else { return nil }
                return "\(item.name)=\(value)"
            }
            return item.name
        }

        let visiblePath = (comps.path.isEmpty || comps.path == "/") ? "" : comps.path
        if !cleanItems.isEmpty {
            let summary = cleanItems.prefix(2).joined(separator: "&")
            let base = visiblePath.isEmpty ? "/" : visiblePath
            return "\(base)?\(summary)"
        }
        return visiblePath.isEmpty ? nil : visiblePath
    }
}

// MARK: - Sculptural Overview Timeline View

private struct OverviewTimelineView: View {
    let store: StudioStore
    let coordinator: PresentationCoordinator

    @State private var referenceDate = Date()
    @State private var hoverPoint: CGPoint?
    @State private var hoveredLaneHeaderId: UInt64?
    @State private var contextMenuNodeId: UInt64?
    @State private var anchorNodeId: UInt64?
    @State private var focusedNodeId: UInt64?
    @State private var focusedLaneId: UInt64?
    @State private var dragSweep: DragSweepState?
    @State private var magnificationBase: CGFloat?

    @FocusState private var timelineFocused: Bool
    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    private var effectiveFlaggedFilter: Bool {
        store.overviewFlaggedOnly && !store.flaggedComputerIds.isEmpty
    }

    var body: some View {
        Group {
            if store.computers.isEmpty {
                StatePlaceholder(
                    symbol: "point.3.connected.trianglepath.dotted",
                    title: "No computers yet",
                    detail: "Create a computer to start recording work and checkpoints.",
                    actionTitle: "New computer"
                ) {
                    coordinator.openDialog(.newComputer)
                }
            } else {
                GeometryReader { geo in
                    let layout = TimelineLayout.build(
                        computers: store.computers,
                        checkpointsByComputer: store.checkpoints,
                        viewportWidth: max(geo.size.width, 640),
                        zoomScale: coordinator.timelineZoomScale,
                        referenceDate: referenceDate
                    )
                    timelineBody(layout: layout, viewportSize: geo.size)
                }
            }
        }
        .background(palette.canvas)
        .onAppear {
            syncReferenceDate()
            focusTimelineIfInteractive()
        }
        .onChange(of: coordinator.isStageInteractive) { _, interactive in
            if !interactive {
                hoverPoint = nil
                hoveredLaneHeaderId = nil
            }
        }
        .onChange(of: store.preset) { _, _ in
            clearAnchor()
            clearDragSweep()
            focusedNodeId = nil
            focusedLaneId = nil
            hoverPoint = nil
            syncReferenceDate()
            focusTimelineIfInteractive()
        }
        .onChange(of: totalCheckpointCount) { _, _ in
            syncReferenceDate()
        }
        .onDisappear {
            if anchorNodeId != nil {
                coordinator.timelineAnchorCancel = nil
            }
            if dragSweep != nil {
                coordinator.activeDragCancel = nil
            }
        }
    }

    private func focusTimelineIfInteractive() {
        guard coordinator.isStageInteractive else { return }
        timelineFocused = true
        Task { @MainActor in
            await Task.yield()
            guard coordinator.isStageInteractive else { return }
            timelineFocused = true
        }
    }

    private var totalCheckpointCount: Int {
        store.checkpoints.values.reduce(0) { $0 + $1.count }
    }

    private func syncReferenceDate() {
        let newest = store.checkpoints.values
            .flatMap { $0 }
            .map(\.createdAt)
            .max() ?? Date()
        referenceDate = max(newest, Date())
    }

    // MARK: - Scrollable Stage & Pinned Time Axis

    private func timelineBody(layout: TimelineLayout, viewportSize: CGSize) -> some View {
        VStack(spacing: Space.none) {
            ZStack(alignment: .bottom) {
                ScrollView(.horizontal) {
                    VStack(spacing: Space.none) {
                        TimelineRulerView(layout: layout)
                            .frame(width: layout.canvasWidth, height: TimelineLayout.rulerHeight)
                        Hairline()
                        ScrollView(.vertical) {
                            timelineCanvasStage(
                                layout: layout,
                                minHeight: max(
                                    viewportSize.height - TimelineLayout.rulerHeight - TimelineLayout.legendHeight - 2,
                                    layout.canvasHeight
                                )
                            )
                        }
                    }
                    .frame(width: layout.canvasWidth)
                }
                .simultaneousGesture(magnificationGesture)

                if let anchorId = anchorNodeId, let anchor = layout.node(byId: anchorId) {
                    anchorBanner(anchor: anchor)
                        .padding(.bottom, Space.lg)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .studioAnimation(.modalIn, value: anchorNodeId != nil)

            Hairline()
            TimelineLegendBar()
        }
    }

    private var magnificationGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let base = magnificationBase ?? coordinator.timelineZoomScale
                if magnificationBase == nil { magnificationBase = base }
                let clamped = min(max(base * value.magnification, 0.5), 3.0)
                coordinator.timelineZoomScale = clamped
            }
            .onEnded { _ in
                magnificationBase = nil
            }
    }

    private func timelineCanvasStage(layout: TimelineLayout, minHeight: CGFloat) -> some View {
        let interactive = coordinator.isStageInteractive
        let hoveredNode = interactive ? resolvedHoveredNode(in: layout) : nil
        let hoveredLiveLane = interactive ? resolvedHoveredLiveHead(in: layout, hoveredNode: hoveredNode) : nil
        let activeHoveredLaneId: UInt64? = interactive
            ? (hoveredLaneHeaderId
                ?? hoveredNode?.node.computerId
                ?? hoveredLiveLane?.peer.id
                ?? hoverPoint.flatMap { layout.hitTestLane(at: $0)?.peer.id })
            : nil

        let activeSpan = resolvedActiveSpan(in: layout)
        let flaggedIds = store.flaggedComputerIds
        let flaggedOnly = effectiveFlaggedFilter
        let keyboardNav = KeyboardFocusTracker.shared.isKeyboardNavigating && timelineFocused

        return ZStack(alignment: .topLeading) {
            Canvas { context, size in
                drawTimeline(
                    context: &context,
                    size: size,
                    layout: layout,
                    hoveredNodeId: hoveredNode?.node.id ?? contextMenuNodeId,
                    hoveredLaneId: activeHoveredLaneId,
                    hoveredLiveLaneId: hoveredLiveLane?.peer.id,
                    activeSpan: activeSpan,
                    flaggedIds: flaggedIds,
                    flaggedOnly: flaggedOnly,
                    showKeyboardFocus: keyboardNav
                )
            }
            .frame(width: layout.canvasWidth, height: max(layout.canvasHeight, minHeight))
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                guard coordinator.isStageInteractive else {
                    hoverPoint = nil
                    return
                }
                switch phase {
                case .active(let pt):
                    hoverPoint = pt
                case .ended:
                    hoverPoint = nil
                }
            }
            .gesture(pointerGesture(layout: layout))
            .overlay {
                RightClickMenuOverlay(
                    items: { point in
                        contextMenuItems(at: point, layout: layout)
                    },
                    onOpenChange: { point in
                        contextMenuNodeId = point.flatMap { layout.hitTestCheckpoint(at: $0)?.node.id }
                    }
                )
            }

            // Inline floating peer titles (zero separate sidebar column!)
            ForEach(layout.lanes) { lane in
                let dimmed = flaggedOnly && !flaggedIds.contains(lane.peer.id)
                inlineLaneHeader(lane: lane, dimmed: dimmed)
                    .position(x: lane.headerX, y: lane.headerY)
            }

            // Floating axis readout pill for hovered/focused checkpoint or live head
            floatingReadoutLayer(
                layout: layout,
                hoveredNode: hoveredNode,
                hoveredLiveLane: hoveredLiveLane,
                activeSpan: activeSpan,
                showKeyboardFocus: keyboardNav
            )
            .allowsHitTesting(false)
        }
        .frame(width: layout.canvasWidth, height: max(layout.canvasHeight, minHeight), alignment: .topLeading)
        .focusable()
        .focusEffectDisabled()
        .focused($timelineFocused)
        .onAppear {
            focusTimelineIfInteractive()
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .return], phases: .down) { press in
            handleKeyPress(press, layout: layout)
        }
    }

    // MARK: - Inline Floating Peer Lane Header

    private func inlineLaneHeader(lane: TimelineLaneLayout, dimmed: Bool) -> some View {
        let peer = lane.peer
        let parkedSpan = store.scope(of: peer.id).receiptSpan
        let orphanedParentCheckpoint: UInt64? = {
            guard let cp = peer.parentCheckpoint else { return nil }
            if let parentId = peer.parentComputer, store.computer(parentId) != nil {
                return nil
            }
            return cp
        }()

        return InlinePeerHeaderButton(
            peer: peer,
            parkedSpanText: parkedSpan?.spanText,
            orphanedParentCheckpoint: orphanedParentCheckpoint,
            dimmed: dimmed,
            isInteractive: coordinator.isStageInteractive,
            onHoverChange: { hovering in
                hoveredLaneHeaderId = hovering ? peer.id : (hoveredLaneHeaderId == peer.id ? nil : hoveredLaneHeaderId)
            },
            onOpenLive: {
                store.openComputerLive(peer.id)
            }
        )
        .frame(width: TimelineLayout.inlineHeaderWidth, alignment: .leading)
    }

    // MARK: - Floating Axis Readout & Caliper Pill

    @ViewBuilder
    private func floatingReadoutLayer(
        layout: TimelineLayout,
        hoveredNode: TimelineNodeLayout?,
        hoveredLiveLane: TimelineLaneLayout?,
        activeSpan: ActiveCaliperSpan?,
        showKeyboardFocus: Bool
    ) -> some View {
        if let span = activeSpan {
            let midX = clampedPillX((span.startPoint.x + span.endPoint.x) * 0.5, canvasWidth: layout.canvasWidth)
            let topY = min(span.startPoint.y, span.endPoint.y) - 28
            let pillY = topY < 16 ? max(span.startPoint.y, span.endPoint.y) + 28 : topY

            SiloBadge(
                text: span.labelText,
                tone: .neutral,
                mono: true,
                inverted: true
            )
            .shadow(color: palette.shadowContact.color.color, radius: palette.shadowContact.radius, y: palette.shadowContact.y)
            .position(x: midX, y: pillY)
        } else if let target = hoveredNode
            ?? (showKeyboardFocus ? focusedNodeId.flatMap { layout.node(byId: $0) } : nil) {
            let pillX = clampedPillX(target.point.x, canvasWidth: layout.canvasWidth)
            let aboveY = target.point.y - 24
            let pillY = aboveY < 16 ? target.point.y + 24 : aboveY

            CheckpointReadoutPill(
                node: target.node,
                relativeAge: formatAge(target.node.createdAt, relativeTo: referenceDate)
            )
            .position(x: pillX, y: pillY)
        } else if let liveLane = hoveredLiveLane {
            let pillX = clampedPillX(liveLane.nowX - 18, canvasWidth: layout.canvasWidth)
            let aboveY = liveLane.trackY - 24
            let pillY = aboveY < 16 ? liveLane.trackY + 24 : aboveY

            LiveHeadReadoutPill(peer: liveLane.peer)
                .position(x: pillX, y: pillY)
        }
    }

    private func clampedPillX(_ x: CGFloat, canvasWidth: CGFloat) -> CGFloat {
        min(max(x, 108), max(108, canvasWidth - 108))
    }

    private func anchorBanner(anchor: TimelineNodeLayout) -> some View {
        HStack(spacing: Space.sm) {
            Circle()
                .strokeBorder(palette.ink, lineWidth: 1.5)
                .frame(width: 8, height: 8)

            HStack(spacing: 4) {
                Text("Anchor #\(anchor.node.id)")
                    .studioFont(.monoMeta, weight: .semibold)
                    .foregroundStyle(palette.ink)
                Text("· click another checkpoint for receipt · Esc to cancel")
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink2)
            }
            .lineLimit(1)

            Button {
                clearAnchor()
            } label: {
                StudioIcon("xmark", size: .xs)
                    .foregroundStyle(palette.ink3)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("Cancel anchor")
            .accessibilityLabel("Cancel anchor")
        }
        .padding(.horizontal, Space.md)
        .frame(height: 28)
        .studioElevated(cornerRadius: Radius.control)
    }

    // MARK: - Canvas Drawing

    private func drawTimeline(
        context: inout GraphicsContext,
        size: CGSize,
        layout: TimelineLayout,
        hoveredNodeId: UInt64?,
        hoveredLaneId: UInt64?,
        hoveredLiveLaneId: UInt64?,
        activeSpan: ActiveCaliperSpan?,
        flaggedIds: Set<UInt64>,
        flaggedOnly: Bool,
        showKeyboardFocus: Bool
    ) {
        let px = pixel
        func snap(_ v: CGFloat) -> CGFloat { (v / px).rounded() * px }

        // 1. Subtle lane hover corridor
        if let hoveredLaneId, let lane = layout.lanes.first(where: { $0.peer.id == hoveredLaneId }) {
            let band = CGRect(x: 0, y: lane.topY, width: size.width, height: lane.height)
            context.fill(Path(band), with: .color(palette.hover.opacity(0.45)))
        }

        // 2. Whisper-quiet vertical time gridlines
        for tick in layout.ticks {
            let x = snap(tick.x)
            let lineRect = CGRect(x: x, y: 0, width: px, height: size.height)
            context.fill(Path(lineRect), with: .color(palette.line.opacity(0.65)))
        }

        // 3. Right-edge Now hairline
        let nowSnapX = snap(layout.nowX)
        context.fill(
            Path(CGRect(x: nowSnapX, y: 0, width: px, height: size.height)),
            with: .color(palette.lineStrong)
        )

        // 4. Sculptural S-curve cubic-Bezier fork connectors (behind tracks & nodes)
        for connector in layout.forkConnectors {
            let parentDimmed = flaggedOnly && !flaggedIds.contains(connector.parentComputerId)
            let childDimmed = flaggedOnly && !flaggedIds.contains(connector.childComputerId)
            let anchorDimmed = anchorNodeId != nil
                && !(layout.isLineageRelated(anchorNodeId!, connector.parentCheckpointId)
                    && layout.nodes(for: connector.childComputerId).contains { layout.isLineageRelated(anchorNodeId!, $0.node.id) })

            let isHighlighted = hoveredLaneId == connector.childComputerId
                || hoveredNodeId == connector.parentCheckpointId
            let opacity: Double = (parentDimmed && childDimmed) ? 0.16 : (anchorDimmed ? 0.22 : (isHighlighted ? 0.92 : 0.62))

            var path = Path()
            let p0 = connector.from
            let p3 = connector.to
            let dx = max(p3.x - p0.x, 12)
            let c1 = CGPoint(x: p0.x + dx * 0.56, y: p0.y)
            let c2 = CGPoint(x: p0.x + dx * 0.44, y: p3.y)
            path.move(to: p0)
            path.addCurve(to: p3, control1: c1, control2: c2)

            let color = isHighlighted ? palette.ink2 : palette.ink3
            context.stroke(
                path,
                with: .color(color.opacity(opacity)),
                style: StrokeStyle(lineWidth: isHighlighted ? 1.5 : 1.25, lineCap: .round)
            )
        }

        // 5. Primary tracks, parked receipt accents, earlier-branch spurs, and live heads
        for lane in layout.lanes {
            let isDimmed = flaggedOnly && !flaggedIds.contains(lane.peer.id)
            let laneOpacity: Double = isDimmed ? 0.22 : 1.0
            let isHovered = hoveredLaneId == lane.peer.id

            drawLaneTrack(
                context: &context,
                lane: lane,
                layout: layout,
                isHovered: isHovered,
                opacity: laneOpacity,
                px: px
            )

            drawEarlierBranchSpurs(
                context: &context,
                lane: lane,
                layout: layout,
                hoveredNodeId: hoveredNodeId,
                showKeyboardFocus: showKeyboardFocus,
                opacity: laneOpacity
            )

            drawLiveHead(
                context: &context,
                lane: lane,
                isHovered: hoveredLiveLaneId == lane.peer.id,
                opacity: laneOpacity
            )
        }

        // 6. Live caliper selection band (drag-sweep or Shift-arrow keyboard span)
        if let span = activeSpan {
            drawCaliperSelection(context: &context, span: span, layout: layout, px: px)
        }

        // 7. Checkpoint marks & quiet tabular #N indices
        for lane in layout.lanes {
            let laneFlagDimmed = flaggedOnly && !flaggedIds.contains(lane.peer.id)
            let laneNodes = lane.nodes
            var lastLabelX: CGFloat = -.infinity

            for item in laneNodes {
                let isAnchored = anchorNodeId == item.node.id
                let isCaliperEnd = activeSpan?.containsEndpoint(item.node.id) ?? false
                let isHovered = hoveredNodeId == item.node.id
                let isKeyFocused = showKeyboardFocus && focusedNodeId == item.node.id

                let anchorMismatch: Bool = {
                    guard let anchorId = anchorNodeId, anchorId != item.node.id else { return false }
                    return !layout.isLineageRelated(anchorId, item.node.id)
                }()

                let effectiveOpacity: Double
                if isAnchored || isCaliperEnd || isHovered || isKeyFocused {
                    effectiveOpacity = 1.0
                } else if anchorMismatch {
                    effectiveOpacity = 0.22
                } else if laneFlagDimmed {
                    effectiveOpacity = 0.22
                } else {
                    effectiveOpacity = 1.0
                }

                drawCheckpointMark(
                    context: &context,
                    item: item,
                    isHovered: isHovered,
                    isAnchored: isAnchored || isCaliperEnd,
                    isKeyFocused: isKeyFocused,
                    opacity: effectiveOpacity
                )

                // Crisp quiet #N index underneath main-branch nodes (skipping collisions when zoomed out)
                let forceShowIndex = isHovered || isAnchored || isCaliperEnd || isKeyFocused
                let minLabelSpacing: CGFloat = 28
                if !item.node.isEarlierBranch && (forceShowIndex || item.point.x - lastLabelX >= minLabelSpacing) {
                    let textColor: Color = (isHovered || isAnchored || isCaliperEnd || isKeyFocused)
                        ? palette.ink
                        : palette.ink3
                    let resolved = context.resolve(
                        Text("#\(item.node.id)")
                            .font(.system(size: 10.5, weight: forceShowIndex ? .semibold : .medium, design: .monospaced).monospacedDigit())
                            .foregroundStyle(textColor.opacity(effectiveOpacity))
                    )
                    context.draw(resolved, at: CGPoint(x: item.point.x, y: item.point.y + 15), anchor: .center)
                    lastLabelX = item.point.x
                }
            }
        }
    }

    private func drawLaneTrack(
        context: inout GraphicsContext,
        lane: TimelineLaneLayout,
        layout: TimelineLayout,
        isHovered: Bool,
        opacity: Double,
        px: CGFloat
    ) {
        let y = (lane.trackY / px).rounded() * px
        let startX = lane.trackStartX
        let nowX = lane.nowX
        let lastMainX = lane.mainNodes.last?.point.x

        let isRunning = lane.peer.state == .running || lane.peer.state.isTransitional
        let activeColor: Color = isRunning
            ? (isHovered ? palette.ink : palette.ink2)
            : (isHovered ? palette.ink2 : palette.ink3)

        // Root origin tick when not forked
        if lane.peer.parentCheckpoint == nil {
            let capRect = CGRect(x: startX - 1, y: y - 3.5, width: 2, height: 7)
            context.fill(
                Path(roundedRect: capRect, cornerRadius: 1),
                with: .color(activeColor.opacity(opacity * 0.7))
            )
        }

        // Parked receipt subtle span accent on the track
        if case .receipt(let span) = store.scope(of: lane.peer.id),
           let toNode = layout.node(byId: span.to) {
            let fromX: CGFloat = {
                if let fromId = span.from, let fromNode = layout.node(byId: fromId) {
                    return fromNode.node.computerId == lane.peer.id ? fromNode.point.x : startX
                }
                return startX
            }()
            let spanRect = CGRect(
                x: min(fromX, toNode.point.x),
                y: y - 3,
                width: max(0, abs(toNode.point.x - fromX)),
                height: 6
            )
            context.fill(
                Path(roundedRect: spanRect, cornerRadius: 3),
                with: .color(palette.ink.opacity(0.14 * opacity))
            )
        }

        if isRunning {
            var line = Path()
            line.move(to: CGPoint(x: startX, y: y))
            line.addLine(to: CGPoint(x: nowX, y: y))
            context.stroke(
                line,
                with: .color(activeColor.opacity(opacity)),
                style: StrokeStyle(lineWidth: isHovered ? 1.75 : 1.5, lineCap: .round)
            )
        } else {
            let solidEnd = lastMainX ?? startX
            if solidEnd > startX {
                var solid = Path()
                solid.move(to: CGPoint(x: startX, y: y))
                solid.addLine(to: CGPoint(x: solidEnd, y: y))
                context.stroke(
                    solid,
                    with: .color(activeColor.opacity(opacity * 0.85)),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
                )
            }
            if nowX > solidEnd {
                var tail = Path()
                tail.move(to: CGPoint(x: solidEnd, y: y))
                tail.addLine(to: CGPoint(x: nowX, y: y))
                context.stroke(
                    tail,
                    with: .color(palette.ink3.opacity(opacity * 0.45)),
                    style: StrokeStyle(lineWidth: 1.25, lineCap: .round, dash: [3, 4])
                )
            }
        }
    }

    private func drawEarlierBranchSpurs(
        context: inout GraphicsContext,
        lane: TimelineLaneLayout,
        layout: TimelineLayout,
        hoveredNodeId: UInt64?,
        showKeyboardFocus: Bool,
        opacity: Double
    ) {
        let earlierNodes = lane.earlierNodes
        guard !earlierNodes.isEmpty else { return }

        let spurColor = palette.ink3.opacity(0.85 * opacity)
        let dashStyle = StrokeStyle(lineWidth: 1.25, lineCap: .round, dash: [3.5, 3])

        for item in earlierNodes {
            let target = item.point
            if let parentId = item.node.parentId, let parent = layout.node(byId: parentId) {
                var path = Path()
                path.move(to: parent.point)
                if parent.node.isEarlierBranch {
                    path.addLine(to: target)
                } else {
                    let dx = max(target.x - parent.point.x, 14)
                    let curveEndX = min(parent.point.x + min(34, dx), target.x)
                    let c1 = CGPoint(x: parent.point.x + (curveEndX - parent.point.x) * 0.55, y: parent.point.y)
                    let c2 = CGPoint(x: parent.point.x + (curveEndX - parent.point.x) * 0.45, y: target.y)
                    path.addCurve(to: CGPoint(x: curveEndX, y: target.y), control1: c1, control2: c2)
                    if target.x > curveEndX {
                        path.addLine(to: target)
                    }
                }
                context.stroke(path, with: .color(spurColor), style: dashStyle)
            }
        }

        // Compact #N indices above non-terminal earlier-branch nodes when a spur holds multiple checkpoints
        if earlierNodes.count > 1 {
            var lastSpurLabelX: CGFloat = -.infinity
            for item in earlierNodes.dropLast() {
                let isActive = hoveredNodeId == item.node.id
                    || anchorNodeId == item.node.id
                    || (showKeyboardFocus && focusedNodeId == item.node.id)
                if isActive || item.point.x - lastSpurLabelX >= 28 {
                    let color: Color = isActive ? palette.ink : palette.ink3
                    let resolved = context.resolve(
                        Text("#\(item.node.id)")
                            .font(.system(size: 10.5, weight: isActive ? .semibold : .medium, design: .monospaced).monospacedDigit())
                            .foregroundStyle(color.opacity(opacity))
                    )
                    context.draw(resolved, at: CGPoint(x: item.point.x, y: item.point.y - 13), anchor: .center)
                    lastSpurLabelX = item.point.x
                }
            }
        }

        // Quiet "#N · Earlier branch" caption beside the rightmost earlier-branch node
        if let lastSpur = earlierNodes.last {
            let isActive = hoveredNodeId == lastSpur.node.id
                || anchorNodeId == lastSpur.node.id
                || (showKeyboardFocus && focusedNodeId == lastSpur.node.id)
            let captionColor = (isActive ? palette.ink2 : palette.ink3).opacity(opacity)
            let numberPart = Text("#\(lastSpur.node.id)")
                .font(.studio(.monoMeta, weight: isActive ? .semibold : .medium))
            let suffixPart = Text(" · Earlier branch")
                .font(.studio(.meta, weight: .regular))
            let caption = context.resolve(
                Text("\(numberPart)\(suffixPart)")
                    .foregroundStyle(captionColor)
            )
            let captionSize = caption.measure(in: CGSize(width: 220, height: 20))
            let fitsRight = lastSpur.point.x + 12 + captionSize.width < layout.nowX - 8
            if fitsRight {
                context.draw(
                    caption,
                    at: CGPoint(x: lastSpur.point.x + 12, y: lastSpur.point.y),
                    anchor: .leading
                )
            } else {
                context.draw(
                    caption,
                    at: CGPoint(x: lastSpur.point.x - 12, y: lastSpur.point.y),
                    anchor: .trailing
                )
            }
        }
    }

    private func drawLiveHead(
        context: inout GraphicsContext,
        lane: TimelineLaneLayout,
        isHovered: Bool,
        opacity: Double
    ) {
        let c = CGPoint(x: lane.nowX, y: lane.trackY)
        let scale: CGFloat = isHovered ? 1.2 : 1.0

        // Canvas knockout
        let koRadius: CGFloat = 6.5 * scale
        context.fill(
            Path(ellipseIn: CGRect(x: c.x - koRadius, y: c.y - koRadius, width: koRadius * 2, height: koRadius * 2)),
            with: .color(palette.canvas)
        )

        switch lane.peer.state {
        case .running:
            let haloR: CGFloat = (isHovered ? 9.5 : 7.5)
            context.fill(
                Path(ellipseIn: CGRect(x: c.x - haloR, y: c.y - haloR, width: haloR * 2, height: haloR * 2)),
                with: .color(palette.emerald.opacity((isHovered ? 0.28 : 0.18) * opacity))
            )
            let r: CGFloat = 4.0 * scale
            context.fill(
                Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                with: .color(palette.emerald.opacity(opacity))
            )

        case .paused:
            let barW: CGFloat = 2.0 * scale
            let barH: CGFloat = 7.5 * scale
            let gap: CGFloat = 2.0 * scale
            let color = (isHovered ? palette.ink : palette.ink2).opacity(opacity)
            let left = CGRect(x: c.x - gap * 0.5 - barW, y: c.y - barH * 0.5, width: barW, height: barH)
            let right = CGRect(x: c.x + gap * 0.5, y: c.y - barH * 0.5, width: barW, height: barH)
            context.fill(Path(roundedRect: left, cornerRadius: 0.75), with: .color(color))
            context.fill(Path(roundedRect: right, cornerRadius: 0.75), with: .color(color))

        case .stopped:
            let r: CGFloat = 3.75 * scale
            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            context.fill(Path(ellipseIn: rect), with: .color(palette.canvas))
            context.stroke(
                Path(ellipseIn: rect),
                with: .color((isHovered ? palette.ink : palette.ink2).opacity(opacity)),
                style: StrokeStyle(lineWidth: 1.5)
            )

        case .notObserved:
            let r: CGFloat = 3.75 * scale
            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            context.stroke(
                Path(ellipseIn: rect),
                with: .color((isHovered ? palette.ink : palette.ink2).opacity(opacity)),
                style: StrokeStyle(lineWidth: 1.5, dash: [2, 2])
            )

        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
            let r: CGFloat = 4.25 * scale
            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            context.stroke(
                Path(ellipseIn: rect),
                with: .color(palette.ink2.opacity(opacity)),
                style: StrokeStyle(lineWidth: 1.5)
            )
            let innerR: CGFloat = 1.75 * scale
            context.fill(
                Path(ellipseIn: CGRect(x: c.x - innerR, y: c.y - innerR, width: innerR * 2, height: innerR * 2)),
                with: .color(palette.ink.opacity(opacity))
            )
        }
    }

    private func drawCheckpointMark(
        context: inout GraphicsContext,
        item: TimelineNodeLayout,
        isHovered: Bool,
        isAnchored: Bool,
        isKeyFocused: Bool,
        opacity: Double
    ) {
        let c = item.point
        let scale: CGFloat = (isHovered || isAnchored) ? 1.22 : 1.0
        let node = item.node

        // Hover wash aura
        if isHovered {
            let auraR: CGFloat = 9.5
            context.fill(
                Path(ellipseIn: CGRect(x: c.x - auraR, y: c.y - auraR, width: auraR * 2, height: auraR * 2)),
                with: .color(palette.activeFill)
            )
        }

        // Alert crimson halo accent
        if node.hasAlert {
            let alertR: CGFloat = (isHovered ? 8.5 : 7.0)
            let alertRect = CGRect(x: c.x - alertR, y: c.y - alertR, width: alertR * 2, height: alertR * 2)
            context.fill(Path(ellipseIn: alertRect), with: .color(palette.crimsonWash.opacity(opacity)))
            context.stroke(
                Path(ellipseIn: alertRect),
                with: .color(palette.crimson.opacity(0.88 * opacity)),
                style: StrokeStyle(lineWidth: 1.25)
            )
        }

        // Anchor / caliper endpoint target ring
        if isAnchored {
            let ringR: CGFloat = 8.5
            let ringRect = CGRect(x: c.x - ringR, y: c.y - ringR, width: ringR * 2, height: ringR * 2)
            context.stroke(
                Path(ellipseIn: ringRect),
                with: .color(palette.ink),
                style: StrokeStyle(lineWidth: 1.5)
            )
        }

        // Keyboard focus ring
        if isKeyFocused {
            let ringR: CGFloat = 10.0
            let ringRect = CGRect(x: c.x - ringR, y: c.y - ringR, width: ringR * 2, height: ringR * 2)
            context.stroke(
                Path(ellipseIn: ringRect),
                with: .color(palette.focusRing),
                style: StrokeStyle(lineWidth: StudioMetrics.focusRingWidth)
            )
        }

        // Crisp mark by trigger kind
        let primaryColor: Color = (isHovered || isAnchored || !node.isEarlierBranch)
            ? palette.ink.opacity(opacity)
            : palette.ink2.opacity(opacity)

        switch node.trigger {
        case .asked:
            // Solid 8pt circle with crisp canvas knockout ring
            let koR: CGFloat = 5.75 * scale
            context.fill(
                Path(ellipseIn: CGRect(x: c.x - koR, y: c.y - koR, width: koR * 2, height: koR * 2)),
                with: .color(palette.canvas)
            )
            let r: CGFloat = 4.0 * scale
            context.fill(
                Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                with: .color(primaryColor)
            )

        case .scheduled:
            // Hollow 7pt circle, 1.5pt stroke, canvas fill
            let koR: CGFloat = 5.25 * scale
            context.fill(
                Path(ellipseIn: CGRect(x: c.x - koR, y: c.y - koR, width: koR * 2, height: koR * 2)),
                with: .color(palette.canvas)
            )
            let r: CGFloat = 3.5 * scale
            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            context.fill(Path(ellipseIn: rect), with: .color(palette.canvas))
            let strokeColor = (isHovered || isAnchored) ? palette.ink : palette.ink2
            context.stroke(
                Path(ellipseIn: rect),
                with: .color(strokeColor.opacity(opacity)),
                style: StrokeStyle(lineWidth: 1.5)
            )

        case .beforeRestore:
            // Split half-filled 8pt circle (left filled, right hollow canvas, 1.25pt ring)
            let koR: CGFloat = 5.75 * scale
            context.fill(
                Path(ellipseIn: CGRect(x: c.x - koR, y: c.y - koR, width: koR * 2, height: koR * 2)),
                with: .color(palette.canvas)
            )
            let r: CGFloat = 4.0 * scale
            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            context.fill(Path(ellipseIn: rect), with: .color(palette.canvas))

            var half = Path()
            half.addArc(center: c, radius: r, startAngle: .degrees(90), endAngle: .degrees(270), clockwise: false)
            half.closeSubpath()
            context.fill(half, with: .color(primaryColor))

            context.stroke(
                Path(ellipseIn: rect),
                with: .color(primaryColor),
                style: StrokeStyle(lineWidth: 1.25)
            )

        case .beforeDrop:
            // Crisp 8pt diamond mark with canvas knockout
            let koHalf: CGFloat = 6.2 * scale
            context.fill(diamondPath(center: c, half: koHalf), with: .color(palette.canvas))
            let half: CGFloat = 4.2 * scale
            context.fill(diamondPath(center: c, half: half), with: .color(primaryColor))
        }
    }

    private func diamondPath(center: CGPoint, half: CGFloat) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: center.x, y: center.y - half))
        path.addLine(to: CGPoint(x: center.x + half, y: center.y))
        path.addLine(to: CGPoint(x: center.x, y: center.y + half))
        path.addLine(to: CGPoint(x: center.x - half, y: center.y))
        path.closeSubpath()
        return path
    }

    private func drawCaliperSelection(
        context: inout GraphicsContext,
        span: ActiveCaliperSpan,
        layout: TimelineLayout,
        px: CGFloat
    ) {
        let minX = min(span.startPoint.x, span.endPoint.x)
        let maxX = max(span.startPoint.x, span.endPoint.x)
        let topY = min(span.startPoint.y, span.endPoint.y) - 16
        let bottomY = max(span.startPoint.y, span.endPoint.y) + 16
        let bandHeight = max(32, bottomY - topY)

        // Subtle selection band fill
        let bandRect = CGRect(x: minX, y: topY, width: max(2, maxX - minX), height: bandHeight)
        context.fill(
            Path(roundedRect: bandRect, cornerRadius: 3),
            with: .color(palette.activeFill)
        )

        // Machined vernier caliper brackets on both ends
        let serif: CGFloat = 4.5
        let bracketStyle = StrokeStyle(lineWidth: 1.5, lineCap: .square, lineJoin: .miter)
        let lx = (minX / px).rounded() * px
        let rx = (maxX / px).rounded() * px

        var leftBracket = Path()
        leftBracket.move(to: CGPoint(x: lx + serif, y: topY))
        leftBracket.addLine(to: CGPoint(x: lx, y: topY))
        leftBracket.addLine(to: CGPoint(x: lx, y: topY + bandHeight))
        leftBracket.addLine(to: CGPoint(x: lx + serif, y: topY + bandHeight))
        context.stroke(leftBracket, with: .color(palette.ink), style: bracketStyle)

        var rightBracket = Path()
        rightBracket.move(to: CGPoint(x: rx - serif, y: topY))
        rightBracket.addLine(to: CGPoint(x: rx, y: topY))
        rightBracket.addLine(to: CGPoint(x: rx, y: topY + bandHeight))
        rightBracket.addLine(to: CGPoint(x: rx - serif, y: topY + bandHeight))
        context.stroke(rightBracket, with: .color(palette.ink), style: bracketStyle)
    }

    // MARK: - Pointer & Drag-Sweep Interaction

    private func pointerGesture(layout: TimelineLayout) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard coordinator.isStageInteractive else { return }
                if dragSweep == nil {
                    let hitNode = layout.hitTestCheckpoint(at: value.startLocation, radius: 18)
                    let hitLane = hitNode.flatMap { n in layout.lanes.first { $0.peer.id == n.node.computerId } }
                        ?? layout.hitTestLane(at: value.startLocation)
                    dragSweep = DragSweepState(
                        startPoint: value.startLocation,
                        currentPoint: value.location,
                        isSweeping: false,
                        startNodeId: hitNode?.node.id,
                        endNodeId: hitNode?.node.id,
                        laneId: hitLane?.peer.id,
                        cancelled: false
                    )
                }

                guard var state = dragSweep, !state.cancelled else { return }
                state.currentPoint = value.location

                let dist = hypot(
                    value.location.x - state.startPoint.x,
                    value.location.y - state.startPoint.y
                )

                if !state.isSweeping && dist >= 6 {
                    // Begin live caliper sweep
                    if state.startNodeId == nil, let laneId = state.laneId {
                        state.startNodeId = layout.nearestCheckpoint(onLane: laneId, x: state.startPoint.x)?.node.id
                    }
                    if state.startNodeId != nil {
                        state.isSweeping = true
                        registerDragCancel()
                    }
                }

                if state.isSweeping, let startId = state.startNodeId {
                    let snapped = layout.snapDragTarget(from: startId, cursor: value.location)
                    if snapped?.node.id != state.endNodeId {
                        if snapped != nil {
                            StudioHaptics.alignment()
                        }
                        state.endNodeId = snapped?.node.id
                    }
                }

                dragSweep = state
            }
            .onEnded { value in
                let finished = dragSweep
                clearDragSweep()

                guard coordinator.isStageInteractive, let state = finished else { return }
                if state.cancelled { return }

                if state.isSweeping {
                    if let startId = state.startNodeId,
                       let endId = state.endNodeId,
                       startId != endId,
                       let pair = layout.orderedLineagePair(startId, endId) {
                        clearAnchor()
                        StudioHaptics.alignment()
                        store.openReceipt(
                            computer: pair.descendant.computerId,
                            span: ReceiptSpan(from: pair.ancestor.id, to: pair.descendant.id)
                        )
                    }
                    return
                }

                // Clean click (< 6pt travel)
                handleClick(at: value.location, layout: layout)
            }
    }

    private func handleClick(at point: CGPoint, layout: TimelineLayout) {
        let shiftHeld = NSEvent.modifierFlags.contains(.shift)
        timelineFocused = true

        if let hit = layout.hitTestCheckpoint(at: point) {
            focusedNodeId = hit.node.id
            focusedLaneId = hit.node.computerId

            if let existingAnchor = anchorNodeId {
                if existingAnchor == hit.node.id {
                    clearAnchor()
                } else if let pair = layout.orderedLineagePair(existingAnchor, hit.node.id) {
                    clearAnchor()
                    StudioHaptics.alignment()
                    store.openReceipt(
                        computer: pair.descendant.computerId,
                        span: ReceiptSpan(from: pair.ancestor.id, to: pair.descendant.id)
                    )
                } else if shiftHeld {
                    setAnchor(hit.node.id)
                    StudioHaptics.alignment()
                }
            } else if shiftHeld {
                setAnchor(hit.node.id)
                StudioHaptics.alignment()
            } else {
                StudioHaptics.alignment()
                store.openReceipt(
                    computer: hit.node.computerId,
                    span: ReceiptSpan(endingAt: hit.node.id)
                )
            }
            return
        }

        if let liveLane = layout.hitTestLiveHead(at: point) {
            clearAnchor()
            store.openComputerLive(liveLane.peer.id)
            return
        }

        if anchorNodeId != nil {
            clearAnchor()
        }
    }

    // MARK: - Anchor & Drag Cancel Registration (Esc Unwind)

    private func setAnchor(_ nodeId: UInt64) {
        anchorNodeId = nodeId
        coordinator.timelineAnchorCancel = {
            MainActor.assumeIsolated {
                anchorNodeId = nil
            }
        }
    }

    private func clearAnchor() {
        anchorNodeId = nil
        coordinator.timelineAnchorCancel = nil
    }

    private func registerDragCancel() {
        coordinator.activeDragCancel = {
            MainActor.assumeIsolated {
                dragSweep?.cancelled = true
                dragSweep?.isSweeping = false
            }
        }
    }

    private func clearDragSweep() {
        dragSweep = nil
        coordinator.activeDragCancel = nil
    }

    // MARK: - Hover & Caliper Resolution

    private func resolvedHoveredNode(in layout: TimelineLayout) -> TimelineNodeLayout? {
        guard dragSweep?.isSweeping != true, hoveredLaneHeaderId == nil, let point = hoverPoint else {
            return nil
        }
        return layout.hitTestCheckpoint(at: point)
    }

    private func resolvedHoveredLiveHead(
        in layout: TimelineLayout,
        hoveredNode: TimelineNodeLayout?
    ) -> TimelineLaneLayout? {
        guard hoveredNode == nil, dragSweep?.isSweeping != true, hoveredLaneHeaderId == nil, let point = hoverPoint else {
            return nil
        }
        return layout.hitTestLiveHead(at: point)
    }

    private func resolvedActiveSpan(in layout: TimelineLayout) -> ActiveCaliperSpan? {
        // 1. Live pointer drag-sweep caliper
        if let drag = dragSweep, drag.isSweeping, !drag.cancelled,
           let startId = drag.startNodeId,
           let startLayout = layout.node(byId: startId) {
            if let endId = drag.endNodeId,
               let endLayout = layout.node(byId: endId) {
                if let pair = layout.orderedLineagePair(startId, endId) {
                    return ActiveCaliperSpan(
                        startNodeId: pair.ancestor.id,
                        endNodeId: pair.descendant.id,
                        startPoint: startLayout.point,
                        endPoint: endLayout.point,
                        labelText: "#\(pair.ancestor.id) → #\(pair.descendant.id)"
                    )
                }
                return ActiveCaliperSpan(
                    startNodeId: startId,
                    endNodeId: nil,
                    startPoint: startLayout.point,
                    endPoint: CGPoint(x: drag.currentPoint.x, y: startLayout.point.y),
                    labelText: "#\(startId)"
                )
            }
            return ActiveCaliperSpan(
                startNodeId: startId,
                endNodeId: nil,
                startPoint: startLayout.point,
                endPoint: CGPoint(x: drag.currentPoint.x, y: startLayout.point.y),
                labelText: "#\(startId)"
            )
        }

        // 2. Shift-click anchor + hovered/keyboard-focused valid partner preview
        if let anchorId = anchorNodeId, let anchorLayout = layout.node(byId: anchorId) {
            let partner: TimelineNodeLayout? = {
                if let hovered = resolvedHoveredNode(in: layout),
                   hovered.node.id != anchorId,
                   layout.isLineageRelated(anchorId, hovered.node.id) {
                    return hovered
                }
                if KeyboardFocusTracker.shared.isKeyboardNavigating,
                   timelineFocused,
                   let focusedId = focusedNodeId,
                   focusedId != anchorId,
                   let focused = layout.node(byId: focusedId),
                   layout.isLineageRelated(anchorId, focusedId) {
                    return focused
                }
                return nil
            }()

            if let partner, let pair = layout.orderedLineagePair(anchorId, partner.node.id) {
                return ActiveCaliperSpan(
                    startNodeId: pair.ancestor.id,
                    endNodeId: pair.descendant.id,
                    startPoint: anchorLayout.point,
                    endPoint: partner.point,
                    labelText: "#\(pair.ancestor.id) → #\(pair.descendant.id)"
                )
            }
        }

        return nil
    }

    // MARK: - Right-Click Context Menu

    private func contextMenuItems(at point: CGPoint, layout: TimelineLayout) -> [StudioMenuItem] {
        if let hit = layout.hitTestCheckpoint(at: point) {
            let node = hit.node
            let peer = store.computer(node.computerId)
            let peerName = peer?.name ?? store.computerName(node.computerId)
            let isMutatingBlocked = !store.connection.isLive
                || store.busyComputerIds.contains(node.computerId)
                || (peer?.state.isTransitional ?? true)

            var items: [StudioMenuItem] = []

            if let name = node.name, !name.isEmpty {
                items.append(.header("#\(node.id) · \(name)"))
            } else if node.isEarlierBranch {
                items.append(.header("#\(node.id) · Earlier branch"))
            }

            items.append(.action(
                title: "Open receipt #\(node.id)",
                symbol: "doc.text"
            ) {
                clearAnchor()
                StudioHaptics.alignment()
                store.openReceipt(
                    computer: node.computerId,
                    span: ReceiptSpan(endingAt: node.id)
                )
            })

            if let anchorId = anchorNodeId {
                if anchorId == node.id {
                    items.append(.action(
                        title: "Set as Start",
                        symbol: "arrow.left.to.line",
                        disabled: true
                    ) {})
                    items.append(.action(
                        title: "Clear anchor #\(anchorId)",
                        symbol: "xmark"
                    ) {
                        clearAnchor()
                    })
                } else if let pair = layout.orderedLineagePair(anchorId, node.id) {
                    if pair.descendant.id == node.id {
                        items.append(.action(
                            title: "Set as End",
                            subtitle: "#\(pair.ancestor.id) → #\(pair.descendant.id)",
                            symbol: "arrow.right.to.line"
                        ) {
                            clearAnchor()
                            StudioHaptics.alignment()
                            store.openReceipt(
                                computer: pair.descendant.computerId,
                                span: ReceiptSpan(from: pair.ancestor.id, to: pair.descendant.id)
                            )
                        })
                        items.append(.action(
                            title: "Set as Start",
                            symbol: "arrow.left.to.line"
                        ) {
                            setAnchor(node.id)
                        })
                    } else {
                        items.append(.action(
                            title: "Set as Start",
                            subtitle: "#\(pair.ancestor.id) → #\(pair.descendant.id)",
                            symbol: "arrow.left.to.line"
                        ) {
                            clearAnchor()
                            StudioHaptics.alignment()
                            store.openReceipt(
                                computer: pair.descendant.computerId,
                                span: ReceiptSpan(from: pair.ancestor.id, to: pair.descendant.id)
                            )
                        })
                        items.append(.action(
                            title: "Set as End",
                            symbol: "arrow.right.to.line",
                            disabled: true
                        ) {})
                    }
                    items.append(.action(
                        title: "Clear anchor #\(anchorId)",
                        symbol: "xmark"
                    ) {
                        clearAnchor()
                    })
                } else {
                    items.append(.action(
                        title: "Set as Start",
                        symbol: "arrow.left.to.line"
                    ) {
                        setAnchor(node.id)
                    })
                    items.append(.action(
                        title: "Set as End",
                        symbol: "arrow.right.to.line",
                        disabled: true
                    ) {})
                    items.append(.action(
                        title: "Clear anchor #\(anchorId)",
                        symbol: "xmark"
                    ) {
                        clearAnchor()
                    })
                }
            } else {
                items.append(.action(
                    title: "Set as Start",
                    symbol: "arrow.left.to.line"
                ) {
                    setAnchor(node.id)
                })

                if case .receipt(let span) = store.scope(of: node.computerId) {
                    let canSetEnd: Bool = {
                        guard node.id != span.to else { return false }
                        if let fromId = span.from {
                            return layout.isStrictAncestor(fromId, of: node.id)
                        }
                        return true
                    }()
                    items.append(.action(
                        title: "Set as End",
                        subtitle: canSetEnd ? (span.from.map { "#\($0) → #\(node.id)" } ?? "#\(node.id)") : nil,
                        symbol: "arrow.right.to.line",
                        disabled: !canSetEnd
                    ) {
                        StudioHaptics.alignment()
                        let nextSpan = span.from.map { ReceiptSpan(from: $0, to: node.id) } ?? ReceiptSpan(endingAt: node.id)
                        store.openReceipt(computer: node.computerId, span: nextSpan)
                    })
                }
            }

            items.append(.separator)
            items.append(.action(
                title: "Fork from #\(node.id)…",
                symbol: "arrow.triangle.branch",
                disabled: isMutatingBlocked
            ) {
                coordinator.openDialog(.forkComputer(sourceId: node.computerId, initialCheckpoint: node.id))
            })
            items.append(.action(
                title: "Restore \(peerName) to #\(node.id)…",
                symbol: "arrow.counterclockwise",
                destructive: true,
                disabled: isMutatingBlocked
            ) {
                coordinator.requestDestructive(
                    .restoreCheckpoint(computerId: node.computerId, computerName: peerName, checkpoint: node.id),
                    store: store
                )
            })

            items.append(.separator)
            items.append(.action(
                title: "Open \(peerName) Live",
                symbol: "play.circle"
            ) {
                store.openComputerLive(node.computerId)
            })

            return items
        }

        if let lane = layout.hitTestLane(at: point) {
            let peer = lane.peer
            let isMutatingBlocked = !store.connection.isLive
                || store.busyComputerIds.contains(peer.id)
                || peer.state.isTransitional
            var items: [StudioMenuItem] = [
                .action(title: "Open \(peer.name) Live", symbol: "play.circle") {
                    store.openComputerLive(peer.id)
                },
                .action(
                    title: "Save checkpoint",
                    symbol: "smallcircle.filled.circle",
                    disabled: isMutatingBlocked
                ) {
                    Task { _ = await store.saveCheckpoint(computer: peer.id) }
                },
            ]
            if let lastCp = peer.lastCheckpoint {
                items.append(.action(
                    title: "Fork from #\(lastCp)…",
                    symbol: "arrow.triangle.branch",
                    disabled: isMutatingBlocked
                ) {
                    coordinator.openDialog(.forkComputer(sourceId: peer.id, initialCheckpoint: lastCp))
                })
            }
            items.append(.separator)
            items.append(.action(title: "Computer settings…", symbol: "gearshape") {
                store.openComputerSettings(peer.id)
            })
            return items
        }

        return []
    }

    // MARK: - Keyboard Navigation

    private func handleKeyPress(_ press: KeyPress, layout: TimelineLayout) -> KeyPress.Result {
        guard coordinator.isStageInteractive, !layout.lanes.isEmpty else { return .ignored }
        let mods = press.modifiers.intersection([.command, .option, .control])
        guard mods.isEmpty else { return .ignored }
        let shift = press.modifiers.contains(.shift)

        switch press.key {
        case .leftArrow, .rightArrow:
            let delta = press.key == .rightArrow ? 1 : -1
            stepAlongLane(delta: delta, extendSpan: shift, layout: layout)
            return .handled

        case .upArrow, .downArrow:
            let delta = press.key == .downArrow ? 1 : -1
            stepLane(delta: delta, layout: layout)
            return .handled

        case .return:
            if let anchorId = anchorNodeId,
               let focusedId = focusedNodeId,
               anchorId != focusedId,
               let pair = layout.orderedLineagePair(anchorId, focusedId) {
                clearAnchor()
                store.openReceipt(
                    computer: pair.descendant.computerId,
                    span: ReceiptSpan(from: pair.ancestor.id, to: pair.descendant.id)
                )
                return .handled
            }
            if let focusedId = focusedNodeId, let target = layout.node(byId: focusedId) {
                store.openReceipt(
                    computer: target.node.computerId,
                    span: ReceiptSpan(endingAt: target.node.id)
                )
                return .handled
            }
            if let laneId = focusedLaneId {
                store.openComputerLive(laneId)
                return .handled
            }
            return .ignored

        default:
            return .ignored
        }
    }

    private func stepAlongLane(delta: Int, extendSpan: Bool, layout: TimelineLayout) {
        let currentLane: TimelineLaneLayout? = {
            if let focusedId = focusedNodeId, let node = layout.node(byId: focusedId) {
                return layout.lanes.first { $0.peer.id == node.node.computerId }
            }
            if let laneId = focusedLaneId {
                return layout.lanes.first { $0.peer.id == laneId }
            }
            return layout.lanes.first { !$0.nodes.isEmpty } ?? layout.lanes.first
        }()

        guard let lane = currentLane else { return }
        let ordered = lane.nodes.sorted { $0.node.createdAt < $1.node.createdAt }
        guard !ordered.isEmpty else {
            focusedLaneId = lane.peer.id
            focusedNodeId = nil
            return
        }

        if let currentId = focusedNodeId, let idx = ordered.firstIndex(where: { $0.node.id == currentId }) {
            let nextIdx = min(max(idx + delta, 0), ordered.count - 1)
            if extendSpan {
                if anchorNodeId == nil {
                    setAnchor(currentId)
                }
            } else if anchorNodeId != nil {
                clearAnchor()
            }
            let nextId = ordered[nextIdx].node.id
            if nextId != currentId { StudioHaptics.alignment() }
            focusedNodeId = nextId
            focusedLaneId = lane.peer.id
        } else {
            let initial = delta < 0 ? ordered.last! : ordered.first!
            focusedNodeId = initial.node.id
            focusedLaneId = lane.peer.id
            StudioHaptics.alignment()
        }
    }

    private func stepLane(delta: Int, layout: TimelineLayout) {
        let currentIndex: Int = {
            if let laneId = focusedLaneId, let idx = layout.lanes.firstIndex(where: { $0.peer.id == laneId }) {
                return idx
            }
            return delta > 0 ? -1 : layout.lanes.count
        }()

        let nextIndex = min(max(currentIndex + delta, 0), layout.lanes.count - 1)
        let targetLane = layout.lanes[nextIndex]
        focusedLaneId = targetLane.peer.id

        let refTime = focusedNodeId.flatMap { layout.node(byId: $0)?.node.createdAt }
        if let refTime, let nearest = targetLane.nodes.min(by: {
            abs($0.node.createdAt.timeIntervalSince(refTime)) < abs($1.node.createdAt.timeIntervalSince(refTime))
        }) {
            focusedNodeId = nearest.node.id
        } else {
            focusedNodeId = targetLane.nodes.last?.node.id
        }
        StudioHaptics.alignment()
    }

    private func formatAge(_ date: Date, relativeTo now: Date) -> String {
        let secs = max(0, Int(now.timeIntervalSince(date).rounded()))
        if secs < 45 { return "just now" }
        let mins = secs / 60
        if mins < 60 { return "\(mins)m ago" }
        let hours = mins / 60
        if hours < 24 { return "\(hours)h ago" }
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }
}

// MARK: - Inline Peer Header & Readout Pills

private struct InlinePeerHeaderButton: View {
    let peer: PeerComputer
    let parkedSpanText: String?
    let orphanedParentCheckpoint: UInt64?
    let dimmed: Bool
    let isInteractive: Bool
    let onHoverChange: @MainActor (Bool) -> Void
    let onOpenLive: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        Button(action: onOpenLive) {
            HStack(spacing: 6) {
                ComputerStatusMark(state: peer.state)

                Text(peer.name)
                    .studioFont(.mono, weight: .medium)
                    .foregroundStyle(nameColor)
                    .lineLimit(1)
                    .truncationMode(.middle)

                StudioIcon(peer.networkMode.symbol, size: .xs)
                    .foregroundStyle(palette.ink3)
                    .help(peer.networkMode.summary)

                if let spanText = parkedSpanText {
                    SiloBadge(text: spanText, tone: .neutral, mono: true)
                        .help("Parked receipt \(spanText)")
                }

                if let cp = orphanedParentCheckpoint {
                    HStack(spacing: 2) {
                        StudioIcon("arrow.triangle.branch", size: .xs)
                        Text("from #\(cp)")
                            .studioFont(.monoMeta, weight: .regular)
                    }
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(shape.fill(hovering && isInteractive ? palette.hover : .clear))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .opacity(dimmed ? 0.28 : 1.0)
        .onHover { isOver in
            guard isInteractive else {
                hovering = false
                onHoverChange(false)
                return
            }
            hovering = isOver
            onHoverChange(isOver)
        }
        .onChange(of: isInteractive) { _, interactive in
            if !interactive {
                hovering = false
                onHoverChange(false)
            }
        }
        .studioAnimation(.hover, value: hovering)
        .studioAnimation(.hover, value: dimmed)
        .help("Open \(peer.name) live")
        .accessibilityLabel("\(peer.name), \(peer.state.title)")
    }

    private var nameColor: Color {
        if hovering && isInteractive { return palette.ink }
        return peer.state == .stopped ? palette.ink2 : palette.ink
    }
}

private struct CheckpointReadoutPill: View {
    let node: CheckpointNode
    let relativeAge: String

    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        HStack(spacing: 5) {
            if node.hasAlert {
                Circle()
                    .fill(palette.crimson)
                    .frame(width: 5, height: 5)
            }
            Text("#\(node.id)")
                .studioFont(.monoMeta, weight: .semibold)
                .foregroundStyle(palette.ink)

            Text("·")
                .studioFont(.meta)
                .foregroundStyle(palette.ink3)

            if let name = node.name, !name.isEmpty {
                Text(name)
                    .font(.studio(.meta, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
            } else {
                Text(node.trigger.title)
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }

            Text("·")
                .studioFont(.meta)
                .foregroundStyle(palette.ink3)

            Text(relativeAge)
                .studioFont(.monoMeta, weight: .regular)
                .foregroundStyle(palette.ink3)
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, Space.sm)
        .frame(height: 22)
        .background(
            shape
                .fill(palette.elevated)
                .shadow(
                    color: palette.shadowContact.color.color,
                    radius: palette.shadowContact.radius,
                    y: palette.shadowContact.y
                )
        )
        .overlay(shape.strokeBorder(palette.lineStrong, lineWidth: pixel))
    }
}

private struct LiveHeadReadoutPill: View {
    let peer: PeerComputer

    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        HStack(spacing: 5) {
            ComputerStatusMark(state: peer.state)
            Text(peer.name)
                .studioFont(.monoMeta, weight: .semibold)
                .foregroundStyle(palette.ink)
            Text("·")
                .studioFont(.meta)
                .foregroundStyle(palette.ink3)
            Text("Live")
                .studioFont(.meta)
                .foregroundStyle(palette.ink2)
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, Space.sm)
        .frame(height: 22)
        .background(
            shape
                .fill(palette.elevated)
                .shadow(
                    color: palette.shadowContact.color.color,
                    radius: palette.shadowContact.radius,
                    y: palette.shadowContact.y
                )
        )
        .overlay(shape.strokeBorder(palette.lineStrong, lineWidth: pixel))
    }
}

// MARK: - Bottom Instrument Legend Margin

private struct TimelineLegendBar: View {
    @Environment(\.palette) private var palette

    private static let triggers: [CheckpointTrigger] = [
        .asked, .scheduled, .beforeRestore, .beforeDrop,
    ]

    var body: some View {
        HStack(spacing: Space.md) {
            HStack(spacing: Space.md) {
                ForEach(Self.triggers, id: \.self) { trigger in
                    HStack(spacing: 5) {
                        TimelineLegendMark(trigger: trigger)
                        Text(trigger.title)
                            .studioFont(.meta, weight: .regular)
                            .foregroundStyle(palette.ink3)
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .layoutPriority(1)

            Spacer(minLength: Space.sm)

            ViewThatFits(in: .horizontal) {
                Text("Click for receipt · Shift-click or drag for span · Right-click for actions")
                    .studioFont(.meta, weight: .regular)
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Text("Click for receipt · Shift-click or drag for span")
                    .studioFont(.meta, weight: .regular)
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Text("Click for receipt")
                    .studioFont(.meta, weight: .regular)
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, Space.lg)
        .frame(height: TimelineLayout.legendHeight)
        .background(palette.canvas)
    }
}

private struct TimelineLegendMark: View {
    let trigger: CheckpointTrigger

    @Environment(\.palette) private var palette

    var body: some View {
        Canvas { context, size in
            let c = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            let color = palette.ink3

            switch trigger {
            case .asked:
                let r: CGFloat = 3.25
                context.fill(
                    Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                    with: .color(color)
                )

            case .scheduled:
                let r: CGFloat = 3.0
                let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
                context.fill(Path(ellipseIn: rect), with: .color(palette.canvas))
                context.stroke(Path(ellipseIn: rect), with: .color(color), style: StrokeStyle(lineWidth: 1.25))

            case .beforeRestore:
                let r: CGFloat = 3.25
                let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
                context.fill(Path(ellipseIn: rect), with: .color(palette.canvas))
                var half = Path()
                half.addArc(center: c, radius: r, startAngle: .degrees(90), endAngle: .degrees(270), clockwise: false)
                half.closeSubpath()
                context.fill(half, with: .color(color))
                context.stroke(Path(ellipseIn: rect), with: .color(color), style: StrokeStyle(lineWidth: 1.15))

            case .beforeDrop:
                let half: CGFloat = 3.6
                var path = Path()
                path.move(to: CGPoint(x: c.x, y: c.y - half))
                path.addLine(to: CGPoint(x: c.x + half, y: c.y))
                path.addLine(to: CGPoint(x: c.x, y: c.y + half))
                path.addLine(to: CGPoint(x: c.x - half, y: c.y))
                path.closeSubpath()
                context.fill(path, with: .color(color))
            }
        }
        .frame(width: 9, height: 9)
        .accessibilityHidden(true)
    }
}

// MARK: - Top Machined Time Ruler

private struct TimelineRulerView: View {
    let layout: TimelineLayout

    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    var body: some View {
        Canvas { context, size in
            let px = pixel
            func snap(_ v: CGFloat) -> CGFloat { (v / px).rounded() * px }

            // Minor ticks halfway between major intervals
            for minorX in layout.minorTickXs {
                let x = snap(minorX)
                context.fill(
                    Path(CGRect(x: x, y: size.height - 3.5, width: px, height: 3.5)),
                    with: .color(palette.line)
                )
            }

            // Major ticks and tabular clock labels
            for tick in layout.ticks {
                let x = snap(tick.x)
                context.fill(
                    Path(CGRect(x: x, y: size.height - 5.5, width: px, height: 5.5)),
                    with: .color(palette.lineStrong)
                )

                // Avoid colliding with the right-edge "Now" label
                if layout.nowX - tick.x > 46 {
                    let text = context.resolve(
                        Text(tick.caption)
                            .font(.studio(.monoMeta, weight: .regular))
                            .foregroundStyle(palette.ink3)
                    )
                    context.draw(text, at: CGPoint(x: x, y: size.height * 0.44), anchor: .center)
                }
            }

            // Crisp right-edge "Now" indicator
            let nowSnapX = snap(layout.nowX)
            context.fill(
                Path(CGRect(x: nowSnapX, y: size.height - 6.5, width: px, height: 6.5)),
                with: .color(palette.ink2)
            )
            let nowText = context.resolve(
                Text("Now")
                    .font(.studio(.monoMeta, weight: .semibold))
                    .foregroundStyle(palette.ink2)
            )
            context.draw(nowText, at: CGPoint(x: nowSnapX, y: size.height * 0.44), anchor: .center)
        }
        .background(palette.canvas)
        .accessibilityHidden(true)
    }
}

// MARK: - Timeline Geometry & Lineage Layout Engine

private struct DragSweepState: Equatable, Sendable {
    let startPoint: CGPoint
    var currentPoint: CGPoint
    var isSweeping: Bool
    var startNodeId: UInt64?
    var endNodeId: UInt64?
    var laneId: UInt64?
    var cancelled: Bool
}

private struct ActiveCaliperSpan: Sendable {
    let startNodeId: UInt64
    let endNodeId: UInt64?
    let startPoint: CGPoint
    let endPoint: CGPoint
    let labelText: String

    func containsEndpoint(_ id: UInt64) -> Bool {
        startNodeId == id || endNodeId == id
    }
}

private struct TimelineTick: Sendable {
    let date: Date
    let x: CGFloat
    let caption: String
}

private struct TimelineNodeLayout: Identifiable, Sendable {
    var id: UInt64 { node.id }
    let node: CheckpointNode
    let point: CGPoint
}

private struct TimelineForkConnector: Identifiable, Sendable {
    var id: String { "\(parentComputerId)-\(parentCheckpointId)-\(childComputerId)" }
    let parentComputerId: UInt64
    let parentCheckpointId: UInt64
    let childComputerId: UInt64
    let from: CGPoint
    let to: CGPoint
}

private struct TimelineLaneLayout: Identifiable, Sendable {
    var id: UInt64 { peer.id }
    let peer: PeerComputer
    let topY: CGFloat
    let height: CGFloat
    let trackY: CGFloat
    let trackStartX: CGFloat
    let nowX: CGFloat
    let headerX: CGFloat
    let headerY: CGFloat
    let nodes: [TimelineNodeLayout]

    var mainNodes: [TimelineNodeLayout] { nodes.filter { !$0.node.isEarlierBranch } }
    var earlierNodes: [TimelineNodeLayout] { nodes.filter { $0.node.isEarlierBranch } }
}

private struct TimelineLayout: Sendable {
    static let rulerHeight: CGFloat = 26
    static let legendHeight: CGFloat = 28
    static let baseLaneHeight: CGFloat = 64
    static let earlierBranchExtraHeight: CGFloat = 28
    static let earlierBranchLift: CGFloat = 26
    static let topCanvasInset: CGFloat = 14
    static let bottomCanvasInset: CGFloat = 32
    static let leftTrackPadding: CGFloat = 44
    static let rightTrackPadding: CGFloat = 44
    static let inlineHeaderWidth: CGFloat = 240

    let canvasWidth: CGFloat
    let canvasHeight: CGFloat
    let trackLeftX: CGFloat
    let nowX: CGFloat
    let ticks: [TimelineTick]
    let minorTickXs: [CGFloat]
    let lanes: [TimelineLaneLayout]
    let forkConnectors: [TimelineForkConnector]
    private let nodesById: [UInt64: TimelineNodeLayout]

    static func build(
        computers: [PeerComputer],
        checkpointsByComputer: [UInt64: [CheckpointNode]],
        viewportWidth: CGFloat,
        zoomScale: CGFloat,
        referenceDate: Date
    ) -> TimelineLayout {
        let clampedZoom = min(max(zoomScale, 0.5), 3.0)
        let canvasWidth = max(viewportWidth, (viewportWidth * clampedZoom).rounded())
        let trackLeftX = leftTrackPadding
        let nowX = max(trackLeftX + 200, canvasWidth - rightTrackPadding)
        let trackSpan = nowX - trackLeftX

        // Compute time domain (zoom < 1.0 expands the visible time horizon anchored at Now)
        let allCheckpoints = computers.flatMap { checkpointsByComputer[$0.id] ?? [] }
        let earliestDate = allCheckpoints.map(\.createdAt).min()
        let rawDuration: TimeInterval = {
            guard let earliestDate else { return 30 * 60 }
            return max(referenceDate.timeIntervalSince(earliestDate), 10 * 60)
        }()
        let leadingBuffer = max(rawDuration * 0.12, 4 * 60)
        let baseDuration = max(rawDuration + leadingBuffer, 60)
        let totalDuration = clampedZoom < 1.0 ? baseDuration / Double(clampedZoom) : baseDuration
        let minDate = referenceDate.addingTimeInterval(-totalDuration)

        func xForDate(_ date: Date) -> CGFloat {
            let fraction = date.timeIntervalSince(minDate) / totalDuration
            let clamped = min(max(fraction, 0.0), 1.0)
            return trackLeftX + CGFloat(clamped) * trackSpan
        }

        // First pass: lane vertical geometry and node coordinates (with local overlap de-crowding)
        var cursorY = topCanvasInset
        var laneYByComputer: [UInt64: (topY: CGFloat, height: CGFloat, trackY: CGFloat)] = [:]
        var nodePosById: [UInt64: TimelineNodeLayout] = [:]
        var nodesPerComputer: [UInt64: [TimelineNodeLayout]] = [:]

        for peer in computers {
            let sorted = (checkpointsByComputer[peer.id] ?? []).sorted { $0.createdAt < $1.createdAt }
            let hasEarlier = sorted.contains { $0.isEarlierBranch }
            let height = baseLaneHeight + (hasEarlier ? earlierBranchExtraHeight : 0)
            let trackY = cursorY + (hasEarlier ? 64 : 38)

            laneYByComputer[peer.id] = (cursorY, height, trackY)

            // Separate main vs earlier branch for gentle overlap resolution
            let mainCps = sorted.filter { !$0.isEarlierBranch }
            let earlierCps = sorted.filter { $0.isEarlierBranch }

            var placed: [TimelineNodeLayout] = []

            var prevMainX: CGFloat = -.infinity
            for cp in mainCps {
                var x = xForDate(cp.createdAt)
                if x - prevMainX < 18 {
                    x = min(nowX - 16, prevMainX + 18)
                }
                prevMainX = x
                let layoutNode = TimelineNodeLayout(node: cp, point: CGPoint(x: x, y: trackY))
                placed.append(layoutNode)
                nodePosById[cp.id] = layoutNode
            }

            var prevEarlierX: CGFloat = -.infinity
            for cp in earlierCps {
                var x = xForDate(cp.createdAt)
                if x - prevEarlierX < 18 {
                    x = min(nowX - 16, prevEarlierX + 18)
                }
                prevEarlierX = x
                let layoutNode = TimelineNodeLayout(node: cp, point: CGPoint(x: x, y: trackY - earlierBranchLift))
                placed.append(layoutNode)
                nodePosById[cp.id] = layoutNode
            }

            nodesPerComputer[peer.id] = placed.sorted { $0.node.createdAt < $1.node.createdAt }
            cursorY += height
        }

        // Second pass: fork connectors and lane start / inline header anchors
        var lanes: [TimelineLaneLayout] = []
        var forkConnectors: [TimelineForkConnector] = []

        for peer in computers {
            guard let geom = laneYByComputer[peer.id] else { continue }
            let placed = nodesPerComputer[peer.id] ?? []
            let firstMainX = placed.first(where: { !$0.node.isEarlierBranch })?.point.x

            let trackStartX: CGFloat
            if let parentCompId = peer.parentComputer,
               let parentCpId = peer.parentCheckpoint,
               let parentNode = nodePosById[parentCpId],
               laneYByComputer[parentCompId] != nil {
                let desiredCurveWidth: CGFloat = 34
                let joinX: CGFloat
                if let firstMainX {
                    let gap = firstMainX - parentNode.point.x
                    if gap >= desiredCurveWidth + 10 {
                        joinX = parentNode.point.x + desiredCurveWidth
                    } else if gap > 14 {
                        joinX = firstMainX - 8
                    } else {
                        joinX = min(nowX - 24, parentNode.point.x + 14)
                    }
                } else {
                    joinX = min(nowX - 28, parentNode.point.x + desiredCurveWidth)
                }

                trackStartX = joinX
                forkConnectors.append(TimelineForkConnector(
                    parentComputerId: parentCompId,
                    parentCheckpointId: parentCpId,
                    childComputerId: peer.id,
                    from: parentNode.point,
                    to: CGPoint(x: joinX, y: geom.trackY)
                ))
            } else if let firstMainX {
                trackStartX = max(trackLeftX, firstMainX - 20)
            } else {
                trackStartX = trackLeftX
            }

            // Inline peer title floats cleanly above the start of its track
            let headerLeading = min(max(trackStartX - 4, trackLeftX - 4), max(trackLeftX, nowX - inlineHeaderWidth))
            let headerCenterX = headerLeading + inlineHeaderWidth * 0.5
            let headerCenterY = geom.topY + 13

            lanes.append(TimelineLaneLayout(
                peer: peer,
                topY: geom.topY,
                height: geom.height,
                trackY: geom.trackY,
                trackStartX: trackStartX,
                nowX: nowX,
                headerX: headerCenterX,
                headerY: headerCenterY,
                nodes: placed
            ))
        }

        // Compute clean clock-aligned ticks
        let (ticks, minorTickXs) = buildTicks(
            minDate: minDate,
            maxDate: referenceDate,
            trackLeftX: trackLeftX,
            nowX: nowX,
            xForDate: xForDate
        )

        let canvasHeight = max(cursorY + bottomCanvasInset, 220)

        return TimelineLayout(
            canvasWidth: canvasWidth,
            canvasHeight: canvasHeight,
            trackLeftX: trackLeftX,
            nowX: nowX,
            ticks: ticks,
            minorTickXs: minorTickXs,
            lanes: lanes,
            forkConnectors: forkConnectors,
            nodesById: nodePosById
        )
    }

    private static func buildTicks(
        minDate: Date,
        maxDate: Date,
        trackLeftX: CGFloat,
        nowX: CGFloat,
        xForDate: (Date) -> CGFloat
    ) -> ([TimelineTick], [CGFloat]) {
        let totalDuration = max(maxDate.timeIntervalSince(minDate), 60)
        let trackWidth = max(nowX - trackLeftX, 1)
        let pxPerSecond = trackWidth / CGFloat(totalDuration)

        let candidates: [TimeInterval] = [
            60, 2 * 60, 5 * 60, 10 * 60, 15 * 60, 30 * 60, 60 * 60, 2 * 60 * 60, 6 * 60 * 60,
        ]
        let step = candidates.first { CGFloat($0) * pxPerSecond >= 92 } ?? (6 * 60 * 60)

        let startSec = ceil(minDate.timeIntervalSince1970 / step) * step
        let endSec = maxDate.timeIntervalSince1970

        var major: [TimelineTick] = []
        var minor: [CGFloat] = []

        // Leading minor tick before first major tick if in bounds
        let preMinor = startSec - step * 0.5
        if preMinor > minDate.timeIntervalSince1970 {
            let mx = xForDate(Date(timeIntervalSince1970: preMinor))
            if mx > trackLeftX + 4 && mx < nowX - 4 {
                minor.append(mx)
            }
        }

        var t = startSec
        while t < endSec {
            let date = Date(timeIntervalSince1970: t)
            let x = xForDate(date)
            if x >= trackLeftX + 4 && x < nowX - 6 {
                let caption = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                major.append(TimelineTick(date: date, x: x, caption: caption))
            }
            let mid = t + step * 0.5
            if mid < endSec {
                let mx = xForDate(Date(timeIntervalSince1970: mid))
                if mx > trackLeftX + 4 && mx < nowX - 6 {
                    minor.append(mx)
                }
            }
            t += step
        }

        return (major, minor)
    }

    // MARK: - Queries & Lineage Math

    func node(byId id: UInt64) -> TimelineNodeLayout? {
        nodesById[id]
    }

    func nodes(for computerId: UInt64) -> [TimelineNodeLayout] {
        lanes.first(where: { $0.peer.id == computerId })?.nodes ?? []
    }

    /// True if `ancestorId` lies strictly above `descendantId` along `parentId` links
    /// (including across computer fork boundaries).
    func isStrictAncestor(_ ancestorId: UInt64, of descendantId: UInt64) -> Bool {
        var cursor = nodesById[descendantId]?.node.parentId
        var guardSteps = 0
        while let current = cursor, guardSteps < 256 {
            if current == ancestorId { return true }
            cursor = nodesById[current]?.node.parentId
            guardSteps += 1
        }
        return false
    }

    func isLineageRelated(_ a: UInt64, _ b: UInt64) -> Bool {
        a == b || isStrictAncestor(a, of: b) || isStrictAncestor(b, of: a)
    }

    func orderedLineagePair(_ a: UInt64, _ b: UInt64) -> (ancestor: CheckpointNode, descendant: CheckpointNode)? {
        guard a != b, let na = nodesById[a]?.node, let nb = nodesById[b]?.node else { return nil }
        if isStrictAncestor(a, of: b) { return (na, nb) }
        if isStrictAncestor(b, of: a) { return (nb, na) }
        return nil
    }

    // MARK: - Hit Testing

    func hitTestCheckpoint(at point: CGPoint, radius: CGFloat = 15) -> TimelineNodeLayout? {
        var best: (node: TimelineNodeLayout, dist: CGFloat)?
        for lane in lanes {
            for item in lane.nodes {
                let d = hypot(item.point.x - point.x, item.point.y - point.y)
                if d <= radius, best == nil || d < best!.dist {
                    best = (item, d)
                }
            }
        }
        return best?.node
    }

    func hitTestLiveHead(at point: CGPoint, radius: CGFloat = 16) -> TimelineLaneLayout? {
        var best: (lane: TimelineLaneLayout, dist: CGFloat)?
        for lane in lanes {
            let d = hypot(lane.nowX - point.x, lane.trackY - point.y)
            if d <= radius, best == nil || d < best!.dist {
                best = (lane, d)
            }
        }
        return best?.lane
    }

    func hitTestLane(at point: CGPoint) -> TimelineLaneLayout? {
        lanes.first { point.y >= $0.topY && point.y <= $0.topY + $0.height }
    }

    func nearestCheckpoint(onLane computerId: UInt64, x: CGFloat) -> TimelineNodeLayout? {
        guard let lane = lanes.first(where: { $0.peer.id == computerId }) else { return nil }
        return lane.nodes.min { abs($0.point.x - x) < abs($1.point.x - x) }
    }

    /// Snaps a drag-sweep cursor to the nearest lineage-valid checkpoint near the pointer.
    /// Moving far vertically away from any valid lineage lane returns `nil` so the user
    /// can visually cancel a drag-sweep cleanly.
    func snapDragTarget(from startId: UInt64, cursor: CGPoint) -> TimelineNodeLayout? {
        let related = nodesById.values.filter { isLineageRelated(startId, $0.node.id) }
        let verticalTolerance: CGFloat = 46

        let candidates = related.filter { abs($0.point.y - cursor.y) <= verticalTolerance }
        guard !candidates.isEmpty else { return nil }

        return candidates.min { lhs, rhs in
            let dl = abs(lhs.point.x - cursor.x) + abs(lhs.point.y - cursor.y) * 0.35
            let dr = abs(rhs.point.x - cursor.x) + abs(rhs.point.y - cursor.y) * 0.35
            return dl < dr
        }
    }
}
