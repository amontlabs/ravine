import AppKit
import RavineAppCore
import RavineClient
import SwiftUI

// MARK: - Measures

enum WorkspaceMetrics {
    static let barHeight: CGFloat = 36
    static let gutter: CGFloat = 16
    static let recordRefresh: Duration = .seconds(2)
}

// MARK: - Workspace

/// One computer's 58pt Optical Spine spans the single-bar 36pt workspace lenses and the smooth sliding Boundary / Secrets dock.
struct ComputerWorkspaceView: View {
    let store: RavineStore
    let computerId: UInt64
    let onOpenSecrets: () -> Void

    @State private var isNarrow = false
    @State private var isNarrowDock = false
    @State private var navigation: RecorderNavigation?
    @State private var lensStepEvent: LensStepEvent?
    @State private var lastReceipt: ReceiptSpan?
    @State private var takeCheckpointTrigger: UUID?
    @State private var verifyTrigger: UUID?
    @State private var copyReceiptTrigger: UUID?
    @State private var exportReceiptTrigger: UUID?
    @State private var filterFocusTrigger: UUID?
    @State private var filterText: String = ""
    @State private var selectedKinds: Set<RecordKindFilter> = RecordKindFilter.defaultKinds
    @State private var foldToggleTrigger: UUID?
    @State private var recordSelectedSpan: SelectedRecordTimeSpan?
    @State private var lensSelectedSpan: SelectedRecordTimeSpan?
    @State private var lensCounts = LensCounts()
    @State private var spanCache = WorkspaceSpanCache()
    @State private var fallbackCountCache = WorkspaceLensCountCache()
    @State private var hasRecordCount = false
    @State private var hasDiffCount = false
    @State private var hasNetworkCount = false
    @State private var hasTrafficCount = false
    @State private var diffPathRequest: String?
    @State private var networkHostRequest: String?
    @State private var trafficLineRequest: RecordLineID?
    @State private var renderedDock: DockContent?
    @State private var mountedTracerDock: DockContent?

    @Environment(\.palette) private var palette
    @Environment(\.shellState) private var shell

    var body: some View {
        Group {
            if let computer = store.projection?.computer(computerId) {
                workspace(computer)
                    .id(computerId)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(palette.ink3)
                        .accessibilityHidden(true)
                    Text(store.projection == nil ? "Reading Ravine's state." : "This computer no longer exists.")
                        .font(.ravine(.body))
                        .foregroundStyle(palette.ink2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            let nextNarrow = size.width > 0 && size.width < Metrics.narrowBreakpoint
            let nextNarrowDock = size.width > 0 && size.width < Metrics.narrowDockBreakpoint
            if isNarrow != nextNarrow { isNarrow = nextNarrow }
            if isNarrowDock != nextNarrowDock { isNarrowDock = nextNarrowDock }
            shell?.isNarrowDock = nextNarrowDock
        }
        .task(id: WorkspaceReload(id: computerId, store: store)) {
            guard store.connectionState.isLive else { return }
            await store.loadCheckpoints(computer: computerId)
            // Load ancestor checkpoints and records so forked timelines and receipt cuts populate cleanly.
            let ancestors = ReceiptCut.ancestors(of: computerId, store: store)
            for ancestor in ancestors {
                guard !Task.isCancelled, store.connectionState.isLive else { return }
                if store.projection?.computer(ancestor) != nil, store.checkpointsByComputer[ancestor]?.value == nil {
                    await store.loadCheckpoints(computer: ancestor)
                }
                if store.recordsByComputer[ancestor]?.value == nil {
                    await store.loadRecords(computer: ancestor)
                }
            }
        }
    }

    private func workspace(_ computer: ComputerRow) -> some View {
        let scope = store.scope(of: computerId)
        let lens = store.lens(of: computerId)
        let failure = store.feed(computerId).verifyFailure
        let host = DockHost.computer(computerId)
        let dock = shell?.dock(for: host)
        let narrow = isNarrow
        let narrowDock = isNarrowDock
        let effectiveInspectorOpen = (shell?.isInspectorOpen(computer: computerId, lens: lens) ?? (lens != .record))
            && !(narrowDock && dock != nil)
        let activeSelectedSpan = lens == .record ? recordSelectedSpan : lensSelectedSpan
        let workspaceSpan = spanCache.resolve(store: store, computerId: computerId, scope: scope)
        let displayCounts = resolvedLensCounts(scope: scope, lens: lens, span: workspaceSpan, includeReports: selectedKinds.contains(.report))
        let reportInfo = resolvedReportCount(scope: scope, span: workspaceSpan)
        let exactReportCount = reportInfo.count
        let receiptKey: ReceiptKey? = if case .receipt(let span) = scope {
            WorkspaceScoping.receiptKey(computer: computerId, span: span)
        } else {
            nil
        }

        return VStack(spacing: 0) {
            CheckpointSpineView(
                store: store,
                computer: computer,
                scope: scope,
                activeLens: lens,
                selectedLineSpan: activeSelectedSpan,
                boundaryOpen: dock == .boundary,
                onToggleBoundary: { shell?.toggleBoundary(for: computerId) },
                onJumpToLine: { navigateRecord(.jump($0, of: $1)) },
                onFilterKind: { kind in
                    selectedKinds = [RecordKindFilter(particle: kind)]
                    store.selectLens(.record, computer: computerId)
                },
                takeCheckpointTrigger: takeCheckpointTrigger,
                verifyTrigger: verifyTrigger,
                copyReceiptTrigger: copyReceiptTrigger,
                exportReceiptTrigger: exportReceiptTrigger)

            if let status = store.importsByComputer[computerId] {
                ImportResultLine(status: status) { store.dismissImport(computer: computerId) }
            }

            HStack(spacing: 0) {
                // Full-height 3-column workbench layout (`listcol(lensbar + list) | 340pt insp | 360pt dock`):
                // each lens renders its own full-height 340pt Inspector beside its top-padded list column,
                // while one persistent WorkspaceLensBar spans ONLY the list column and narrows smoothly
                // with `Motion.select` so LensBar, Inspector header, and Dock header align on one 36pt line.
                ZStack(alignment: .topLeading) {
                    ZStack {
                        FlightRecorderView(
                            store: store, computerId: computerId, scope: scope,
                            sharedSpan: lens == .record ? workspaceSpan : nil,
                            isActive: lens == .record,
                            navigation: navigation,
                            externalSearch: filterText, allowedKinds: selectedKinds,
                            showsInspector: effectiveInspectorOpen, foldToggleTrigger: foldToggleTrigger,
                            onSelectionSpanChange: { recordSelectedSpan = $0 },
                            onRecordCountChange: {
                                lensCounts.record = $0
                                hasRecordCount = true
                            },
                            onOpenInspector: { shell?.setInspectorOpen(true, computer: computerId, lens: .record, narrowDock: narrowDock) },
                            onCloseInspector: { shell?.setInspectorOpen(false, computer: computerId, lens: .record, narrowDock: narrowDock) },
                            onJumpToDiff: { path in
                                filterText = ""
                                diffPathRequest = path
                                shell?.setInspectorOpen(true, computer: computerId, lens: .diff, narrowDock: narrowDock)
                                store.selectLens(.diff, computer: computerId)
                            },
                            onJumpToNetwork: { host in
                                filterText = ""
                                networkHostRequest = host
                                shell?.setInspectorOpen(true, computer: computerId, lens: .network, narrowDock: narrowDock)
                                store.selectLens(.network, computer: computerId)
                            },
                            onJumpToTraffic: { line in
                                filterText = ""
                                trafficLineRequest = line
                                shell?.setInspectorOpen(true, computer: computerId, lens: .traffic, narrowDock: narrowDock)
                                store.selectLens(.traffic, computer: computerId)
                            },
                            onClearFilters: { filterText = ""; selectedKinds = RecordKindFilter.defaultKinds },
                            onShowReports: { selectedKinds.insert(.report) },
                            reportCount: exactReportCount
                        )
                        .opacity(lens == .record ? 1 : 0)
                        .allowsHitTesting(lens == .record)
                        .disabled(lens != .record)
                        .accessibilityHidden(lens != .record)

                        switch lens {
                        case .record:
                            EmptyView()
                        case .diff:
                            DiffPaneView(
                                store: store, computerId: computerId, scope: scope,
                                sharedSpan: scope.isLive ? nil : workspaceSpan,
                                externalFilter: filterText, showsInspector: effectiveInspectorOpen,
                                selectedPathRequest: diffPathRequest,
                                stepEvent: lensStepEvent?.lens == .diff ? lensStepEvent : nil,
                                onCountChange: {
                                    lensCounts.diff = $0
                                    hasDiffCount = $0 != nil
                                },
                                onSelectionSpanChange: { if lens == .diff { lensSelectedSpan = $0 } },
                                onOpenInspector: { shell?.setInspectorOpen(true, computer: computerId, lens: .diff, narrowDock: narrowDock) },
                                onCloseInspector: { shell?.setInspectorOpen(false, computer: computerId, lens: .diff, narrowDock: narrowDock) },
                                onJumpToLine: { navigateRecord(to: $0) },
                                onClearFilter: { filterText = "" }
                            )
                        case .network:
                            NetworkLensView(
                                store: store, computerId: computerId, scope: scope,
                                sharedSpan: workspaceSpan,
                                externalFilter: filterText, showsInspector: effectiveInspectorOpen,
                                selectedHostRequest: networkHostRequest,
                                stepEvent: lensStepEvent?.lens == .network ? lensStepEvent : nil,
                                onCountChange: {
                                    lensCounts.network = $0
                                    hasNetworkCount = true
                                },
                                onSelectionSpanChange: { if lens == .network { lensSelectedSpan = $0 } },
                                onOpenInspector: { shell?.setInspectorOpen(true, computer: computerId, lens: .network, narrowDock: narrowDock) },
                                onCloseInspector: { shell?.setInspectorOpen(false, computer: computerId, lens: .network, narrowDock: narrowDock) },
                                onJumpToLine: { navigateRecord(to: $0) },
                                onClearFilter: { filterText = "" }
                            )
                        case .traffic:
                            TrafficLensView(
                                store: store, computerId: computerId, scope: scope,
                                sharedSpan: workspaceSpan,
                                externalFilter: filterText, showsInspector: effectiveInspectorOpen,
                                selectedLineRequest: trafficLineRequest,
                                stepEvent: lensStepEvent?.lens == .traffic ? lensStepEvent : nil,
                                onCountChange: {
                                    lensCounts.traffic = $0
                                    hasTrafficCount = true
                                },
                                onSelectionSpanChange: { if lens == .traffic { lensSelectedSpan = $0 } },
                                onOpenInspector: { shell?.setInspectorOpen(true, computer: computerId, lens: .traffic, narrowDock: narrowDock) },
                                onCloseInspector: { shell?.setInspectorOpen(false, computer: computerId, lens: .traffic, narrowDock: narrowDock) },
                                onJumpToLine: { navigateRecord(to: $0) },
                                onClearFilter: { filterText = "" }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.workspaceSuppressesInspector, narrowDock && dock != nil)

                    WorkspaceLensBar(
                        lens: lens,
                        counts: displayCounts,
                        whole: SpanWholeness(workspaceSpan),
                        failure: failure,
                        narrow: narrow,
                        reportCount: exactReportCount,
                        reportCountApproximate: reportInfo.approximate,
                        filterText: $filterText,
                        selectedKinds: $selectedKinds,
                        filterFocusTrigger: filterFocusTrigger,
                        effectiveInspectorOpen: effectiveInspectorOpen,
                        onSelectLens: { next in store.selectLens(next, computer: computerId) },
                        onToggleInspector: {
                            shell?.toggleInspector(computer: computerId, lens: lens, narrowDock: narrowDock)
                        },
                        onFocusList: {
                            if lens == .record {
                                navigateRecord(.step(0))
                            } else {
                                lensStepEvent = LensStepEvent(lens: lens, action: .step(0))
                            }
                        })
                    .padding(.trailing, effectiveInspectorOpen ? Metrics.inspectorWidth : 0)
                    .ravineAnimation(Motion.select, value: effectiveInspectorOpen)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let shell {
                    SlidingSidePanel(
                        isOpen: dock != nil,
                        width: Metrics.dockWidth,
                        background: palette.e2,
                        animation: Motion.dock
                    ) {
                        if let activeDock = dock ?? renderedDock {
                            Group {
                                switch activeDock {
                                case .boundary:
                                    BoundaryDockContent(store: store, shell: shell, computer: computer)
                                case .secrets(let returns):
                                    SecretsDockContent(
                                        store: store, shell: shell, host: host,
                                        backToComputer: returns ? computer.name : nil)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier(activeDock.isSecrets ? RavineAccessibilityID.dockSecrets : RavineAccessibilityID.dockBoundary)
                            .accessibilityLabel(activeDock.isSecrets ? "Secrets" : "Boundary")
                        }
                    }
                }
            }
        }
        .background {
            LensKeyMonitor(
                isOverlayOpen: { (shell?.overlay ?? .none) != .none || shell?.pendingConfirmation != nil },
                perform: { shortcut in perform(shortcut, narrowDock: narrowDock) })
        }
        .onChange(of: dock, initial: true) { _, next in
            if let next { renderedDock = next }
            if mountedTracerDock != next {
                if let prev = mountedTracerDock {
                    AppKitTracerBridge.shared.noteDockMounted(host: host, content: prev, mounted: false)
                }
                if let next {
                    AppKitTracerBridge.shared.noteDockMounted(host: host, content: next, mounted: true)
                } else {
                    ShellState.releaseOrphanedResponder()
                }
                mountedTracerDock = next
            }
        }
        .onDisappear {
            if let prev = mountedTracerDock {
                AppKitTracerBridge.shared.noteDockMounted(host: host, content: prev, mounted: false)
                mountedTracerDock = nil
            }
        }
        .onChange(of: shell?.pendingRecordNavigation?.id, initial: true) {
            guard let nav = shell?.consumeRecordNavigation(for: computerId) else { return }
            store.selectLens(.record, computer: computerId)
            switch nav.action {
            case .jump(let seq):
                navigation = RecorderNavigation(id: nav.id, action: .jump(seq))
            case .filter(let kind):
                selectedKinds = [RecordKindFilter(particle: kind)]
                navigation = RecorderNavigation(id: nav.id, action: .filter(kind))
            }
        }
        .onChange(of: scope, initial: true) {
            if case .receipt(let span) = scope { lastReceipt = span }
            hasDiffCount = false
            hasNetworkCount = false
            hasTrafficCount = false
        }
        .onChange(of: store.projection?.history) { lastReceipt = nil }
        .onChange(of: lens) { previous, _ in
            lensSelectedSpan = nil
            if previous == .diff { diffPathRequest = nil }
            if previous == .network { networkHostRequest = nil }
            if previous == .traffic { trafficLineRequest = nil }
        }
        .task(id: WorkspaceReload(id: receiptKey, store: store)) {
            guard case .receipt(let span) = scope, let receiptKey, store.connectionState.isLive else { return }
            await WorkspaceScoping.readReceipt(receiptKey, store: store, computer: computerId, span: span)
        }
        .task(id: RecordFollow(
            computer: computerId, isLive: scope.isLive, connected: store.connectionState.isLive,
            epoch: store.epoch, stopped: computer.state == .stopped
        )) {
            await followRecord(live: scope.isLive && computer.state != .stopped)
        }
        .task(id: RecordStatsTrigger(
            computer: computerId,
            truncated: workspaceSpan.state?.value?.isTruncated == true,
            lastSeq: workspaceSpan.state?.value?.lastSeq,
            connected: store.connectionState.isLive,
            epoch: store.epoch
        )) {
            guard store.connectionState.isLive,
                  let log = workspaceSpan.state?.value, log.isTruncated,
                  store.recordStatsByComputer[computerId]?.totalLines != log.lastSeq
            else { return }
            await store.loadRecordStats(computer: computerId)
        }
    }

    private struct RecordStatsTrigger: Hashable {
        let computer: UInt64
        let truncated: Bool
        let lastSeq: UInt64?
        let connected: Bool
        let epoch: UInt64
    }

    private func resolvedReportCount(scope: ComputerScope, span: WorkspaceSpan) -> (count: UInt64, approximate: Bool) {
        if scope.isLive, let log = span.state?.value {
            if log.reportsLeftOut != nil {
                if let stats = store.recordStatsByComputer[computerId] {
                    return (stats.reportCount, false)
                }
                return (UInt64(log.visibleReportCount), true)
            }
            return (UInt64(log.visibleReportCount), false)
        }
        let count = UInt64(span.receiptLines.reduce(0) { $0 + (EpistemicClassifier.classify(recordLine: $1) == .report ? 1 : 0) })
        return (count, span.isCut)
    }

    static func suppressesInspector(width: CGFloat, dockOpen: Bool) -> Bool {
        width > 0 && width < Metrics.narrowDockBreakpoint && dockOpen
    }

    static func receiptShortcutSpan(ownCheckpoints: [CheckpointRow], lastReceipt: ReceiptSpan?) -> ReceiptSpan? {
        if let lastReceipt { return lastReceipt }
        return ownCheckpoints.last.map { ReceiptSpan(endingAt: $0.id) }
    }

    static func receiptShortcutSpan(store: RavineStore, computerId: UInt64, lastReceipt: ReceiptSpan?) -> ReceiptSpan? {
        receiptShortcutSpan(
            ownCheckpoints: WorkspaceScoping.sortedCheckpoints(store: store, computer: computerId),
            lastReceipt: lastReceipt)
    }

    private func resolvedLensCounts(scope: ComputerScope, lens: ComputerLens, span: WorkspaceSpan, includeReports: Bool) -> LensCounts {
        let fallback = fallbackCountCache.counts(store: store, computerId: computerId, scope: scope, span: span, includeReports: includeReports)
        var counts = lensCounts
        if lens != .record || !hasRecordCount { counts.record = fallback.record }
        if !(lens == .diff && hasDiffCount) { counts.diff = fallback.diff }
        if !(lens == .network && hasNetworkCount) { counts.network = fallback.network }
        if !(lens == .traffic && hasTrafficCount) { counts.traffic = fallback.traffic }
        return counts
    }

    private func navigateRecord(_ action: RecorderNavigation.Action) {
        store.selectLens(.record, computer: computerId)
        navigation = RecorderNavigation(action: action)
    }

    private func navigateRecord(to line: RecordLineID) {
        let computer: UInt64? = if case .computer(let id) = line.scope { id } else { nil }
        navigateRecord(.jump(line.seq, of: computer))
    }

    private func perform(_ shortcut: WorkspaceShortcut, narrowDock: Bool) -> Bool {
        let lens = store.lens(of: computerId)
        switch shortcut {
        case .lens(let target):
            store.selectLens(target, computer: computerId)
        case .boundary:
            guard let shell else { return false }
            shell.toggleBoundary(for: computerId)
        case .verify:
            verifyTrigger = UUID()
        case .receipt:
            toggleReceipt()
        case .takeCheckpoint:
            takeCheckpointTrigger = UUID()
        case .focusFilter:
            filterFocusTrigger = UUID()
        case .newest:
            if lens == .record {
                navigateRecord(.newest)
            } else {
                lensStepEvent = LensStepEvent(lens: lens, action: .newest)
            }
        case .step(let direction):
            if lens == .record {
                navigateRecord(.step(direction))
            } else {
                lensStepEvent = LensStepEvent(lens: lens, action: .step(direction))
            }
        case .peer(let delta):
            stepPeerComputer(delta)
        case .nudge(let target, let delta):
            nudgeReceipt(target, delta: delta)
        case .toggleFold:
            guard lens == .record else { return false }
            foldToggleTrigger = UUID()
        case .openInspector:
            shell?.setInspectorOpen(true, computer: computerId, lens: lens, narrowDock: narrowDock)
        case .copyReceipt:
            guard !store.scope(of: computerId).isLive else { return false }
            copyReceiptTrigger = UUID()
        case .exportReceipt:
            guard !store.scope(of: computerId).isLive else { return false }
            exportReceiptTrigger = UUID()
        }
        return true
    }

    private func toggleReceipt() {
        if !store.scope(of: computerId).isLive {
            store.returnToLive(computer: computerId)
        } else if let span = Self.receiptShortcutSpan(store: store, computerId: computerId, lastReceipt: lastReceipt) {
            _ = store.openReceipt(computer: computerId, span: span)
        }
    }

    private func stepPeerComputer(_ delta: Int) {
        let peers = store.peerComputers
        guard peers.count > 1, let idx = peers.firstIndex(where: { $0.id == computerId }) else { return }
        let next = (idx + delta + peers.count) % peers.count
        store.openComputer(peers[next].id)
    }

    private func nudgeReceipt(_ target: WorkspaceShortcut.NudgeTarget, delta: Int) {
        guard case .receipt(let cur) = store.scope(of: computerId) else {
            if delta < 0 { toggleReceipt() }
            return
        }
        guard let next = ReceiptWay(store: store, computer: computerId).nudged(cur, target, by: delta) else { return }
        _ = store.openReceipt(computer: computerId, span: next)
    }

    private struct RecordFollow: Hashable {
        let computer: UInt64
        let isLive: Bool
        let connected: Bool
        let epoch: UInt64
        let stopped: Bool
    }

    /// Reads the lines written since the last read: once on appear (and once for a receipt or a stopped computer), and every few seconds while a running computer is shown live in a visible window.
    private func followRecord(live: Bool) async {
        guard store.connectionState.isLive else { return }
        await store.loadRecords(computer: computerId)
        guard live else { return }
        while !Task.isCancelled && store.connectionState.isLive {
            do { try await Task.sleep(for: WorkspaceMetrics.recordRefresh) } catch { return }
            guard !Task.isCancelled && store.connectionState.isLive else { return }
            let visible = (RavineMainWindow.current ?? NSApp.mainWindow)?.occlusionState.contains(.visible) ?? false
            if visible {
                await store.loadRecords(computer: computerId)
            }
        }
    }
}

/// Memoizes one shared `WorkspaceSpan` per `(computerId, scope, logVersions, checkpoints, receipt)` so `ComputerWorkspaceView`, `WorkspaceLensCountCache`, and the active lens share a single slice.
@MainActor
final class WorkspaceSpanCache {
    struct StateStamp: Equatable {
        let isLoading: Bool
        let hasValue: Bool
        let errorMessage: String?
        let unsupportedReason: String?
    }

    struct Key: Equatable {
        let computerId: UInt64
        let scope: ComputerScope
        let epoch: UInt64
        let isConnected: Bool
        let chainIds: [UInt64]
        let recordVersions: [UInt64]
        let grainVersion: UInt64
        let unreadableCounts: [Int]
        let checkpoints: [[CheckpointRow]]
        let recordStamps: [StateStamp]
        let checkpointStamps: [StateStamp]
        let receiptStamp: StateStamp?
        let receipt: ReceiptDetail?
    }

    private let cache = LastValueCache<Key, WorkspaceSpan>()

    static func stamp<T>(_ state: LoadState<T>?) -> StateStamp {
        StateStamp(
            isLoading: state?.isLoading == true,
            hasValue: state?.value != nil,
            errorMessage: state?.error?.readMessage,
            unsupportedReason: state?.unsupportedReason)
    }

    static func makeKey(store: RavineStore, computerId: UInt64, scope: ComputerScope) -> Key {
        let chain = scope.isLive
            ? [computerId]
            : (ReceiptCut.ancestors(of: computerId, store: store) + [computerId])
        let rKey: ReceiptKey? = if case .receipt(let s) = scope {
            WorkspaceScoping.receiptKey(computer: computerId, span: s)
        } else {
            nil
        }
        return Key(
            computerId: computerId,
            scope: scope,
            epoch: store.epoch,
            isConnected: store.connectionState.isLive,
            chainIds: chain,
            recordVersions: chain.map { store.recordVersion(of: $0) },
            grainVersion: store.feed(computerId).grainVersion,
            unreadableCounts: chain.map { store.recordsByComputer[$0]?.value?.unreadable.count ?? 0 },
            checkpoints: chain.map { store.checkpointsByComputer[$0]?.value ?? [] },
            recordStamps: chain.map { stamp(store.recordsByComputer[$0]) },
            checkpointStamps: chain.map { stamp(store.checkpointsByComputer[$0]) },
            receiptStamp: rKey.map { stamp(store.receiptDetailCache[$0]) },
            receipt: rKey.flatMap { store.receiptDetailCache[$0]?.value })
    }

    func resolve(store: RavineStore, computerId: UInt64, scope: ComputerScope, receiptShown: Bool = true) -> WorkspaceSpan {
        cache.value(for: Self.makeKey(store: store, computerId: computerId, scope: scope)) {
            WorkspaceScoping.span(store: store, computer: computerId, scope: scope, receiptShown: receiptShown)
        }
    }
}

/// The counts of the lenses not on screen, read from the lines of the span in one pass and kept until those lines, or the diff counted, may have changed. Reading a record again without finding a new line, as the live poll does every two seconds, keeps them.
@MainActor
final class WorkspaceLensCountCache {
    private struct Key: Equatable {
        let window: WorkspaceWindow
        let recordVersions: [UInt64]
        let unreadableCount: Int
        let includeReports: Bool
        let diffRowCount: Int?
        /// The checkpoints Diff compares live, and the versions of the records their span is read from,
        /// while their diff is not read.
        let compared: ReceiptSpan?
        let comparedVersions: [UInt64]
    }

    private var cachedKey: Key?
    private var cachedCounts = LensCounts()

    func counts(store: RavineStore, computerId: UInt64, scope: ComputerScope, span: WorkspaceSpan, includeReports: Bool = false) -> LensCounts {
        let pair = ReceiptWay(store: store, computer: computerId).compared(scope)
        // Live with no two checkpoints to compare, the Diff lens lists nothing.
        let diffRowCount = pair == nil && scope.isLive
            ? 0 : pair.flatMap { store.diffCache[DiffKey(computer: computerId, from: $0.from, to: $0.to)]?.value?.rows.count }
        let compared = scope.isLive && diffRowCount == nil ? pair.map { ReceiptSpan(from: $0.from, to: $0.to) } : nil
        let key = Key(
            window: span.window,
            recordVersions: WorkspaceScoping.recordVersions(store: store, computer: computerId, window: span.window),
            unreadableCount: span.unreadable.count,
            includeReports: includeReports,
            diffRowCount: diffRowCount,
            compared: compared,
            comparedVersions: compared == nil ? [] : (ReceiptCut.ancestors(of: computerId, store: store) + [computerId]).map(store.recordVersion))
        if cachedKey == key { return cachedCounts }

        let lines = span.receiptLines
        var hosts = Set<String>()
        var visibleRecordCount = 0
        for line in lines {
            if includeReports || line.is != .report { visibleRecordCount += 1 }
            guard line.is == .fact else { continue }
            switch line.kind {
            case .hostReached:
                if let host = line.reachedHost {
                    hosts.insert(host)
                }
            default:
                break
            }
        }
        let next = LensCounts(
            record: visibleRecordCount + span.unreadable.count,
            diff: diffRowCount ?? Self.filesChanged(in: compared.map {
                WorkspaceScoping.span(store: store, computer: computerId, scope: .receipt($0), receiptShown: false)
            } ?? span),
            network: hosts.count,
            traffic: TrafficConversation.callCount(lines))
        cachedKey = key
        cachedCounts = next
        return next
    }

    /// How many files the record says changed in `span`, for a diff that is not read; nil when lines of
    /// the span are not held.
    private static func filesChanged(in span: WorkspaceSpan) -> Int? {
        guard span.isRead, span.window.isResolved, !span.isCut else { return nil }
        let paths = span.receiptLines.lazy.filter { $0.is == .fact && $0.kind == .fileChange }
            .compactMap { $0.fields["path"]?.stringValue }.filter { !$0.isEmpty }
        return Set(paths.map(FilePath.init)).count
    }
}

extension EnvironmentValues {
    @Entry var workspaceSuppressesInspector: Bool = false
}

enum WorkspaceShortcut: Equatable {
    enum NudgeTarget: Equatable { case start, end, both }

    case lens(ComputerLens)
    case boundary, verify, receipt, takeCheckpoint, focusFilter, newest
    case step(Int)
    case peer(Int)
    case nudge(NudgeTarget, Int)
    case toggleFold
    case openInspector
    case copyReceipt
    case exportReceipt
}

/// A local monitor whose host view ties its lifetime and event routing to this workspace.
struct LensKeyMonitor: View {
    let isOverlayOpen: @MainActor () -> Bool
    let perform: @MainActor (WorkspaceShortcut) -> Bool

    static func resolve(
        keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags,
        isTextFocused: Bool = false, isOverlayOpen: Bool = false, hasPresentation: Bool = false,
        isButtonFocused: Bool = false, isTableFocused: Bool = false
    ) -> WorkspaceShortcut? {
        guard !isOverlayOpen, !hasPresentation else { return nil }
        let significant = modifiers.intersection([.command, .control, .option, .shift])
        let lower = characters?.lowercased()

        // ⌘⇧C copy receipt / ⌘⇧E export receipt
        if !isTextFocused, significant == [.command, .shift] {
            if lower == "c" { return .copyReceipt }
            if lower == "e" { return .exportReceipt }
        }

        guard !isTextFocused, modifiers.intersection([.command, .control]).isEmpty else { return nil }

        // ⌥↑ / ⌥↓ step peer computer
        if modifiers.contains(.option), !modifiers.contains(.shift) {
            if keyCode == 126 { return .peer(-1) }
            if keyCode == 125 { return .peer(1) }
        }

        // ←/→ or h/l nudge receipt (Shift=end, Option=start, plain=both)
        if keyCode == 123 || keyCode == 124 || lower == "h" || lower == "l" {
            let delta = (keyCode == 123 || lower == "h") ? -1 : 1
            let target: WorkspaceShortcut.NudgeTarget = modifiers.contains(.shift)
                ? .end : (modifiers.contains(.option) ? .start : .both)
            return .nudge(target, delta)
        }

        guard !modifiers.contains(.option) else { return nil }

        // Physical 1–4 switch lens (works on AZERTY too, with or without Shift)
        switch keyCode {
        case 18: return .lens(.record)
        case 19: return .lens(.diff)
        case 20: return .lens(.network)
        case 21: return .lens(.traffic)
        default: break
        }

        guard !modifiers.contains(.shift) else { return nil }

        if !isTableFocused && !isButtonFocused {
            if keyCode == 125 { return .step(1) }
            if keyCode == 126 { return .step(-1) }
        }

        if keyCode == 49, !isButtonFocused { return .toggleFold }
        if keyCode == 36, !isButtonFocused { return .openInspector }

        switch lower {
        case "b": return .boundary
        case "v": return .verify
        case "r": return .receipt
        case "t": return .takeCheckpoint
        case "f": return .focusFilter
        case "g": return .newest
        case "j": return .step(1)
        case "k": return .step(-1)
        default: return nil
        }
    }

    var body: some View {
        WindowKeyEventMonitor { event, window in
            let responder = window.firstResponder
            let isTable = responder is NSTableView
            let isWindowOrContent = responder == nil || responder === window || responder === window.contentView
            let isInteractiveFocus = responder is NSButton
                || (KeyboardFocusTracker.shared.isKeyboardNavigating && !isTable && !isWindowOrContent)
            let shortcut = Self.resolve(
                keyCode: event.keyCode, characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags,
                isTextFocused: WindowKeyEventMonitor.isTypingInField(window),
                isOverlayOpen: isOverlayOpen(),
                hasPresentation: WindowKeyEventMonitor.hasVisiblePopoverOrSheet(on: window),
                isButtonFocused: isInteractiveFocus,
                isTableFocused: isTable)
            guard let shortcut else { return false }
            return perform(shortcut)
        }
    }
}

/// What a one-shot read is keyed on: the thing read, the connection it is read on, and the person's
/// asking to try again.
struct WorkspaceReload<ID: Hashable>: Hashable {
    let id: ID
    let epoch: UInt64
    let isLive: Bool
    let triesAgain: UInt64

    @MainActor
    init(id: ID, store: RavineStore) {
        self.id = id
        triesAgain = store.triesAgain
        epoch = store.epoch
        isLive = store.connectionState.isLive
    }
}

// MARK: - Single 36pt Workspace Lens Bar

struct WorkspaceLensBar: View {
    let lens: ComputerLens
    let counts: LensCounts
    let whole: SpanWholeness
    let failure: VerifyPin?
    let narrow: Bool
    let reportCount: UInt64
    var reportCountApproximate: Bool = false
    @Binding var filterText: String
    @Binding var selectedKinds: Set<RecordKindFilter>
    let filterFocusTrigger: UUID?
    let effectiveInspectorOpen: Bool
    let onSelectLens: @MainActor (ComputerLens) -> Void
    let onToggleInspector: @MainActor () -> Void
    var onFocusList: (@MainActor () -> Void)? = nil

    @State private var showsKindsMenu = false
    @State private var hoveringKinds = false
    @State private var hoveringReports = false
    @State private var hoveringInspector = false
    @FocusState private var filterFocused: Bool
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(Array(ComputerLens.allCases.enumerated()), id: \.element) { index, option in
                    LensTabButton(
                        title: option.title,
                        count: Self.count(option, of: counts, whole: whole),
                        shortcutIndex: index + 1,
                        isSelected: lens == option,
                        showsVerifyDot: option == .record && failure?.couldNotCheck == false
                    ) {
                        onSelectLens(option)
                    }
                }
            }

            Spacer(minLength: 4)

            if lens == .record {
                reportsToggleButton
                kindsToolButton
            }

            filterField

            inspectorToggleButton
        }
        .padding(.horizontal, 8)
        .frame(height: Metrics.lensbarHeight)
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
    }

    /// What a tab counts, a lower bound when the span may lack lines, as the lens itself writes it. The
    /// files of a diff are the engine's to count.
    static func count(_ option: ComputerLens, of counts: LensCounts, whole: SpanWholeness) -> String? {
        func atLeast(_ n: Int) -> String { whole.prefix(n == 0) + WorkbenchFormat.number(n) }
        return switch option {
        case .record: atLeast(counts.record)
        case .diff: counts.diff.map(WorkbenchFormat.number)
        case .network: atLeast(counts.network)
        case .traffic: atLeast(counts.traffic)
        }
    }

    private var reportsIncluded: Bool {
        selectedKinds.contains(.report)
    }

    private var reportsToggleButton: some View {
        Button {
            toggleReports()
        } label: {
            HStack(spacing: 5) {
                EpistemicRail(kind: .report, alert: false)
                    .frame(height: 12)
                if !narrow {
                    Text("Reports")
                        .font(RavineFonts.font(size: 12.5, weight: reportsIncluded ? .medium : .regular))
                }
                if reportCount > 0 {
                    let countText = narrow ? WorkbenchFormat.tokens(reportCount) : WorkbenchFormat.number(reportCount)
                    Text(verbatim: reportCountApproximate ? "≥\(countText)" : countText)
                        .font(.ravineMono(.small))
                        .foregroundStyle(reportsIncluded ? palette.ink2 : palette.ink3)
                }
            }
            .foregroundStyle(reportsIncluded || hoveringReports ? palette.ink : palette.ink2)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background {
                if reportsIncluded {
                    MachinedBackground(
                        fill: palette.e3,
                        layers: palette.shadow(.spec) + palette.shadow(.lip),
                        radius: Metrics.Radius.control)
                } else {
                    RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                        .fill(hoveringReports ? palette.e2 : .clear)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(reportsIncluded ? "Hide unverified inside reports" : "Show unverified inside reports")
        .accessibilityLabel(reportCount > 0 ? "Reports, \(reportCount)" : "Reports")
        .accessibilityAddTraits(reportsIncluded ? .isSelected : [])
        .onHover { hoveringReports = $0 }
        .ravineAnimation(Motion.hover, value: hoveringReports || reportsIncluded)
    }

    private func toggleReports() {
        if selectedKinds.contains(.report) {
            var next = selectedKinds
            next.remove(.report)
            selectedKinds = next.isEmpty ? RecordKindFilter.defaultKinds : next
        } else {
            selectedKinds.insert(.report)
        }
    }

    private var kindsTitle: String {
        if selectedKinds == RecordKindFilter.defaultKinds || selectedKinds == RecordKindFilter.allKinds {
            return "Kinds"
        }
        return selectedKinds.count == 1 ? "1 kind" : "\(selectedKinds.count) kinds"
    }

    private var kindsToolButton: some View {
        Button {
            showsKindsMenu.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 11, weight: .regular))
                if !narrow {
                    Text(kindsTitle)
                        .font(RavineFonts.font(size: 12.5, weight: .regular))
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .foregroundStyle(hoveringKinds || showsKindsMenu ? palette.ink : palette.ink2)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background {
                RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                    .fill(hoveringKinds || showsKindsMenu ? palette.e2 : .clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hoveringKinds = $0 }
        .ravineAnimation(Motion.hover, value: hoveringKinds || showsKindsMenu)
        .accessibilityLabel("Kinds")
        .popover(isPresented: $showsKindsMenu, arrowEdge: .bottom) {
            MachinedMenuSurface(minWidth: 220) {
                MachinedMenuRow(title: "Facts (default)", checked: selectedKinds == RecordKindFilter.defaultKinds) {
                    selectedKinds = RecordKindFilter.defaultKinds
                }
                MachinedMenuRow(title: "All kinds (with reports)", checked: selectedKinds == RecordKindFilter.allKinds) {
                    selectedKinds = RecordKindFilter.allKinds
                }
                MachinedMenuSeparator()
                ForEach(RecordKindFilter.allCases) { kind in
                    let isOn = selectedKinds.contains(kind)
                    MachinedMenuRow(title: kind.title, checked: isOn, shortcut: kind.rawValue) {
                        toggleKind(kind)
                    }
                }
            }
            .presentationBackground(palette.e3)
        }
    }

    private func toggleKind(_ kind: RecordKindFilter) {
        var next = selectedKinds
        if next.contains(kind) {
            next.remove(kind)
        } else {
            next.insert(kind)
        }
        selectedKinds = next.isEmpty ? RecordKindFilter.defaultKinds : next
    }

    private var filterField: some View {
        RavineTextField(
            placeholder: "Filter…",
            text: $filterText,
            compact: true,
            height: 26,
            fontSize: 12.5,
            symbol: "line.3.horizontal.decrease",
            showsClearButton: true,
            clearAccessibilityLabel: "Clear filter",
            externalFocus: $filterFocused,
            focusTrigger: filterFocusTrigger,
            accessibilityLabel: "Filter",
            onArrowMove: { delta in
                guard delta > 0 else { return }
                filterFocused = false
                ShellState.releaseDismissedPanelFocus()
                onFocusList?()
            },
            onEscape: {
                if showsKindsMenu {
                    showsKindsMenu = false
                    return true
                }
                filterFocused = false
                ShellState.releaseDismissedPanelFocus()
                return true
            },
            onSubmit: {
                filterFocused = false
                ShellState.releaseDismissedPanelFocus()
                onFocusList?()
            }
        )
        .frame(width: narrow ? 140 : 180)
    }

    private var inspectorToggleButton: some View {
        Button(action: onToggleInspector) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(effectiveInspectorOpen || hoveringInspector ? palette.ink : palette.ink2)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background {
                    if effectiveInspectorOpen {
                        MachinedBackground(
                            fill: palette.e3,
                            layers: palette.shadow(.spec) + palette.shadow(.lip),
                            radius: Metrics.Radius.control)
                    } else {
                        RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                            .fill(hoveringInspector ? palette.e2 : .clear)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help("Inspector (⌘I)")
        .accessibilityLabel("Inspector")
        .accessibilityAddTraits(effectiveInspectorOpen ? .isSelected : [])
        .onHover { hoveringInspector = $0 }
        .ravineAnimation(Motion.hover, value: hoveringInspector || effectiveInspectorOpen)
    }
}

private struct LensTabButton: View {
    let title: String
    let count: String?
    let shortcutIndex: Int
    let isSelected: Bool
    let showsVerifyDot: Bool
    let action: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.ravine(.body, weight: .medium))
                    .foregroundStyle(isSelected || hovering ? palette.ink : palette.ink2)
                if let count {
                    Text(verbatim: count)
                        .font(.ravineMono(.body))
                        .foregroundStyle(palette.ink3)
                }
                if showsVerifyDot {
                    Circle()
                        .fill(palette.carmine)
                        .frame(width: 6, height: 6)
                        .help("Verify record failed")
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background {
                if isSelected {
                    MachinedBackground(
                        fill: palette.e3,
                        layers: palette.shadow(.spec) + palette.shadow(.lip),
                        radius: Metrics.Radius.control)
                } else {
                    RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                        .fill(hovering ? palette.e2 : .clear)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help("\(title) (\(shortcutIndex))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering || isSelected)
    }
}

/// What the last check of a record's chain of hashes says, as the More menu words it.
enum RecordVerifyStatus: Equatable {
    /// `head` is how the hash of the last line begins, when the check ended at that line.
    case intact(text: String, head: String?)
    /// The line it failed at, or why there is none.
    case failed(text: String, seq: UInt64?)
    /// The check could not run, so it says nothing of the record.
    case notChecked

    /// Nil for a record not checked, and while its first check runs.
    static func of(_ verify: LoadState<RecordVerify>?, head: RecordHead?, pin: VerifyPin?) -> RecordVerifyStatus? {
        if pin?.couldNotCheck == true { return .notChecked }
        if let pin {
            return .failed(text: pin.seq.map { "Failed at line \(WorkbenchFormat.number($0))" } ?? pin.message, seq: pin.seq)
        }
        guard verify?.error == nil, let result = verify?.value, result.ok else { return nil }
        let lines = "\(WorkbenchFormat.number(result.checkedLines)) \(result.checkedLines == 1 ? "line" : "lines")"
        // The head is read after the check: lines written in between make it another line's.
        return .intact(text: "Intact · \(lines)", head: head.flatMap { $0.seq == result.checkedLines ? "\($0.hash.prefix(8))…" : nil })
    }
}

// MARK: - The span a lens shows

/// The lines a lens shows: all of them live, or those of a receipt.
struct WorkspaceWindow: Hashable, Sendable {
    /// Exact bounds by line number, when the lines of both checkpoints are held.
    let afterSeq: UInt64?
    let throughSeq: UInt64?
    let bySeq: Bool
    /// Bounds by time otherwise: after `fromNs`, up to and with `toNs`.
    let fromNs: Int64?
    let toNs: Int64?
    /// False while the bounds of the receipt are not read yet: nothing is shown as in the receipt until they are.
    let isResolved: Bool
    /// For a receipt that starts on a computer this one was forked from: the lines of each computer on the way, oldest first, which come before this computer's own.
    var ancestors: [ReceiptCut.Segment] = []
    /// This computer's own lines of a receipt cut from its record.
    var own: ReceiptCut.Segment?

    static let live = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: true)
    static let unresolved = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: false)

    static func seq(after: UInt64?, through: UInt64) -> WorkspaceWindow {
        WorkspaceWindow(afterSeq: after, throughSeq: through, bySeq: true, fromNs: nil, toNs: nil, isResolved: true)
    }

    /// The window of a receipt cut from the records held: this computer's segment, and those of the computers above it.
    static func cut(_ cut: ReceiptCut) -> WorkspaceWindow? {
        guard let own = cut.segments.last else { return nil }
        var window = seq(after: own.afterSeq, through: own.throughSeq)
        window.ancestors = Array(cut.segments.dropLast())
        window.own = own
        return window
    }

    static func time(from: Int64?, to: Int64) -> WorkspaceWindow {
        WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: from, toNs: to, isResolved: true)
    }

    var isLive: Bool { self == .live }

    func contains(_ line: RecordLine) -> Bool {
        guard isResolved else { return false }
        if bySeq {
            if let afterSeq, line.seq <= afterSeq { return false }
            if let throughSeq, line.seq > throughSeq { return false }
            return true
        }
        if let fromNs, line.timeNs <= fromNs { return false }
        if let toNs, line.timeNs > toNs { return false }
        return true
    }

    /// Whether lines left out of a record may lie in the window.
    func reaches(_ leftOut: RecordLog.LeftOut) -> Bool {
        if isLive { return true }
        if bySeq {
            return (afterSeq ?? 0) < leftOut.seqs.upperBound && (throughSeq.map { leftOut.seqs.lowerBound <= $0 } ?? true)
        }
        return (fromNs.map { $0 < leftOut.times.upperBound } ?? true) && (toNs.map { leftOut.times.lowerBound <= $0 } ?? true)
    }
}

/// Everything a lens needs to say what it shows of a span: the lines in it, whether the record is read, and whether Ravine knows it misses something there.
struct WorkspaceSpan {
    let window: WorkspaceWindow
    /// This computer's record lines in the window, oldest first.
    let lines: [RecordLine]
    /// Every line of the span, oldest first: for a receipt that starts on a computer this one was forked from, the lines of each computer on the way, then this computer's.
    let receiptLines: [RecordLine]
    let state: LoadState<RecordLog>?
    /// Lines of the span are among those left out of the 10,000 the app holds.
    let isCut: Bool
    /// Gap lines in the window, and gaps of the receipt read.
    var gapCount: Int
    /// The lines in the span the app cannot read, oldest first: shown apart from every kind.
    var unreadable: [PresentedUnreadableLine] = []
    /// A computer this one was forked from whose lines the receipt holds, and whose record is not read.
    var notRead: UInt64?
    /// How many facts the receipt read left out, when it left any out: the record shown may then lack what the receipt holds, so an empty list says nothing about what the record holds.
    let receiptLeftOut: Int?
    let isConnected: Bool
    /// The receipt shown, when the lens shows one.
    let receiptKey: ReceiptKey?
    /// The computers whose checkpoints and records bound the receipt: this one, and those it was forked from that are still there.
    let boundsComputers: [UInt64]
    /// While the bounds are not known: why, once nothing that could find them is being read.
    let boundsProblem: String?

    var isRead: Bool { state?.value != nil }
    /// Why the record could not be read again: its lines are those of the last read that worked.
    var staleError: RavineError? { isRead ? state?.error : nil }
    var error: RavineError? { isRead ? nil : state?.error }
    var unsupportedReason: String? { isRead ? nil : state?.unsupportedReason }
}

/// Reads what a scope covers from what the store holds.
@MainActor
enum WorkspaceScoping {
    static func receiptKey(computer: UInt64, span: ReceiptSpan) -> ReceiptKey {
        if let from = span.from { return .between(computer: computer, from: from, to: span.to) }
        return .receipt(span.to)
    }

    /// A computer's checkpoints, oldest first.
    static func sortedCheckpoints(store: RavineStore, computer: UInt64) -> [CheckpointRow] {
        (store.checkpointsByComputer[computer]?.value ?? []).sorted { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }
    }

    /// A checkpoint of any computer read, such as the base checkpoint of a fork.
    static func checkpoint(_ id: UInt64, store: RavineStore) -> CheckpointRow? {
        for state in store.checkpointsByComputer.values {
            if let row = state.value?.first(where: { $0.id == id }) { return row }
        }
        return nil
    }

    /// The bounds of a receipt: from the lines of its checkpoints when they are held, as the engine cuts it, across the computers it was forked from; else from the engine's own times for it; else from its checkpoints' times.
    static func window(store: RavineStore, computer: UInt64, scope: ComputerScope) -> WorkspaceWindow {
        guard case .receipt(let span) = scope else { return .live }
        if case .cut(let cut) = ReceiptCut.of(span: span, computer: computer, store: store), let window = WorkspaceWindow.cut(cut) {
            return window
        }
        if let summary = store.receiptDetailCache[receiptKey(computer: computer, span: span)]?.value?.summary {
            return .time(from: summary.from == nil ? nil : summary.startedNs, to: summary.endedNs)
        }
        guard let to = checkpoint(span.to, store: store) else { return .unresolved }
        guard let fromId = span.from ?? ReceiptWay(store: store, computer: computer).start(of: span.to) else {
            return .time(from: nil, to: to.createdAtNs)
        }
        guard let from = checkpoint(fromId, store: store) else { return .unresolved }
        return .time(from: from.createdAtNs, to: to.createdAtNs)
    }

    /// Reads the records a receipt's cut needs and does not hold: those of the computers it was forked from, for a span that starts on one of them, dropped ones too, whose records the engine keeps.
    static func loadRecordsOfCut(store: RavineStore, computer: UInt64, span: ReceiptSpan) async {
        var asked = Set<UInt64>()
        while !Task.isCancelled, store.connectionState.isLive,
              case .needsRecord(let c) = ReceiptCut.of(span: span, computer: computer, store: store),
              asked.insert(c).inserted {
            await store.loadRecords(computer: c)
        }
    }

    /// Reads a receipt, and after it the records its lines are in: what the receipt no longer waits for
    /// is then among the lines held.
    static func readReceipt(_ key: ReceiptKey, store: RavineStore, computer: UInt64, span: ReceiptSpan) async {
        await store.readReceiptUntilWhole(key) {
            await loadRecordsOfCut(store: store, computer: computer, span: span)
            await readRecordsOfCutOn(store: store, computer: computer, span: span)
        }
    }

    /// Reads on the record of each computer whose lines the receipt holds.
    static func readRecordsOfCutOn(store: RavineStore, computer: UInt64, span: ReceiptSpan) async {
        var computers = [computer]
        if case .cut(let cut) = ReceiptCut.of(span: span, computer: computer, store: store) {
            for segment in cut.segments where !computers.contains(segment.computer) { computers.append(segment.computer) }
        }
        for c in computers {
            guard !Task.isCancelled, store.connectionState.isLive else { return }
            await store.loadRecords(computer: c)
        }
    }

    /// `receiptShown`: the receipt strip is on screen and reads the receipt of `scope`.
    static func span(store: RavineStore, computer: UInt64, scope: ComputerScope, receiptShown: Bool = true) -> WorkspaceSpan {
        let state = store.recordsByComputer[computer]
        let window = window(store: store, computer: computer, scope: scope)
        let own = withoutMarks(slice(state?.value, window: window))
        let receiptLines: [RecordLine]
        if window.isLive {
            receiptLines = own
        } else if let segment = window.own, !window.ancestors.isEmpty {
            receiptLines = withoutMarks(ReceiptCut.lines(of: window.ancestors + [segment]) { store.recordsByComputer[$0]?.value })
        } else {
            receiptLines = own
        }
        let feed = store.feed(computer)
        var gaps: Int
        if window.isLive, feed.grainVersion > 0 {
            gaps = feed.grain.gapTimes.count
        } else {
            gaps = receiptLines.reduce(0) { $0 + (EpistemicClassifier.classify(recordLine: $1) == .gap ? 1 : 0) }
        }
        var leftOut: Int?
        if case .receipt(let span) = scope,
           let presentation = store.receiptPresentation(receiptKey(computer: computer, span: span)) {
            let facts = WorkspaceReceiptFacts(presentation)
            // The receipt's gaps cover lines the app may not hold; the larger count stands.
            gaps = max(gaps, facts.gapCount)
            leftOut = facts.leftOut
        }
        let cut = isCut(
            own: state?.value, window: window,
            ancestors: window.ancestors.map { ($0, store.recordsByComputer[$0.computer]?.value) })
        var key: ReceiptKey?
        var boundsComputers = [computer]
        var problem: String?
        if case .receipt(let receiptSpan) = scope {
            let receiptKey = receiptKey(computer: computer, span: receiptSpan)
            key = receiptKey
            boundsComputers += ReceiptCut.ancestors(of: computer, store: store).filter { store.projection?.computer($0) != nil }
            if !window.isResolved {
                problem = boundsProblem(
                    store: store, key: receiptKey, computers: boundsComputers, record: state, receiptShown: receiptShown)
            }
        }
        var span = WorkspaceSpan(
            window: window, lines: own, receiptLines: receiptLines, state: state, isCut: cut, gapCount: gaps,
            receiptLeftOut: leftOut, isConnected: store.connectionState.isLive,
            receiptKey: key, boundsComputers: boundsComputers, boundsProblem: problem)
        span.unreadable = unreadable(store: store, computer: computer, window: window)
        // Until it is read, the lines shown are this computer's alone.
        if case .receipt(let receiptSpan) = scope, !window.bySeq,
           case .needsRecord(let above) = ReceiptCut.of(span: receiptSpan, computer: computer, store: store), above != computer {
            span.notRead = above
        }
        return span
    }

    /// The lines of the window the app cannot read, oldest first, those of the computers on the way first, as `lines` orders the lines read.
    static func unreadable(store: RavineStore, computer: UInt64, window: WorkspaceWindow) -> [PresentedUnreadableLine] {
        guard window.isResolved else { return [] }
        func held(_ c: UInt64) -> RecordLog? { store.recordsByComputer[c]?.value }
        func shown(_ lines: [UnreadableRecordLine], _ c: UInt64) -> [PresentedUnreadableLine] {
            lines.map { PresentedUnreadableLine($0, scope: .computer(c)) }
        }
        guard let own = held(computer) else { return [] }
        if window.isLive { return shown(own.unreadable, computer) }
        let above = window.ancestors.flatMap { segment in
            shown(held(segment.computer)?.unreadable(after: segment.afterSeq, through: segment.throughSeq) ?? [], segment.computer)
        }
        let mine = window.bySeq
            ? own.unreadable(after: window.afterSeq, through: window.throughSeq)
            : own.unreadable(fromNs: window.fromNs, toNs: window.toNs)
        return above + shown(mine, computer)
    }

    /// Whether lines of the window may be among those left out, of this computer's record or of that of a computer on the way.
    static func isCut(
        own: RecordLog?, window: WorkspaceWindow, ancestors: [(segment: ReceiptCut.Segment, log: RecordLog?)]
    ) -> Bool {
        if let log = own, let leftOut = log.leftOut, window.isResolved {
            if log.lines.isEmpty || window.reaches(leftOut) { return true }
        }
        for (segment, log) in ancestors {
            guard let log, let leftOut = log.leftOut else { continue }
            if log.lines.isEmpty { return true }
            if WorkspaceWindow.seq(after: segment.afterSeq, through: segment.throughSeq).reaches(leftOut) { return true }
        }
        return false
    }

    /// Why a receipt's bounds are not known, or nil while something that could give them is still being read: the receipt, the record, or the checkpoints of its computers.
    private static func boundsProblem(
        store: RavineStore, key: ReceiptKey, computers: [UInt64], record: LoadState<RecordLog>?, receiptShown: Bool
    ) -> String? {
        guard store.connectionState.isLive else { return store.connectionState.userMessage }
        let receipt = store.receiptDetailCache[key]
        if let error = receipt?.error { return store.readText(error) }
        if let reason = receipt?.unsupportedReason { return reason }
        // Not asked yet counts as being read only when the strip is there to ask for it. Only a
        // first read counts: one read again after an answer or a failure is the live poll, every
        // two seconds, and counting it would make the alert come and go.
        let reading = (receipt == nil && receiptShown) || receipt?.isLoading == true
            || record.map(Self.isFirstRead) == true
            || computers.contains { store.checkpointsByComputer[$0].map(Self.isFirstRead) == true }
            || computers.contains { store.recordsByComputer[$0].map(Self.isFirstRead) == true }
        if reading { return nil }
        return "The bounds of this receipt are not known: Ravine has not read the checkpoints it names."
    }

    private static func isFirstRead<Value>(_ state: LoadState<Value>) -> Bool {
        state.isLoading && state.value == nil && state.error == nil && state.unsupportedReason == nil
    }

    /// `lines` without the marks Ravine writes to itself (`RecordLine.isMomentMark`).
    static func withoutMarks(_ lines: [RecordLine]) -> [RecordLine] {
        lines.contains(where: \.isMomentMark) ? lines.filter { !$0.isMomentMark } : lines
    }

    /// The lines of `log` in `window`, oldest first. Lines are held in `seq` order, so bounds by `seq` are searched for; the clock can go back between two lines, so bounds by time are checked line by line.
    static func slice(_ log: RecordLog?, window: WorkspaceWindow) -> [RecordLine] {
        guard let log else { return [] }
        let lines = log.lines
        if window.isLive { return lines }
        guard window.isResolved, !lines.isEmpty else { return [] }
        if let own = window.own { return Array(log.lines(in: own)) }
        if window.bySeq {
            let lo = window.afterSeq.map { upperBoundSeq(lines, after: $0) } ?? 0
            let hi = window.throughSeq.map { upperBoundSeq(lines, after: $0) } ?? lines.count
            return lo < hi ? Array(lines[lo..<hi]) : []
        }
        return lines.filter(window.contains)
    }

    private static func upperBoundSeq(_ lines: [RecordLine], after target: UInt64) -> Int {
        var lo = 0
        var hi = lines.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if lines[mid].seq <= target { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// The versions of the records the lines of `window` are read from, in the order of those lines: they change whenever those lines may, and reading them costs nothing per line.
    static func recordVersions(store: RavineStore, computer: UInt64, window: WorkspaceWindow) -> [UInt64] {
        let own = store.recordVersion(of: computer)
        if window.isLive { return [own] }
        return window.ancestors.map { store.recordVersion(of: $0.computer) } + [own]
    }
}

/// What a lens shows next to a span total when lines may be missing: `gap` only when Ravine recorded a gap, and `partial` when lines are missing for another reason (older lines past the app's limit, unreadable lines, or receipt facts left out).
enum SpanWholenessBadge: Equatable, Sendable {
    case gap
    case partial

    static func of(_ whole: SpanWholeness) -> SpanWholenessBadge? {
        if whole.gapCount > 0 { return .gap }
        if whole.mayLackLines { return .partial }
        return nil
    }

    var text: String {
        switch self {
        case .gap: "gap"
        case .partial: "partial"
        }
    }

    static func help(for whole: SpanWholeness) -> String? {
        switch of(whole) {
        case nil:
            return nil
        case .gap:
            return "Ravine missed part of this span, so this total may be short"
        case .partial:
            var parts: [String] = []
            if whole.isCut { parts.append("older lines are past what the app holds") }
            if whole.unreadableCount > 0 {
                parts.append(whole.unreadableCount == 1 ? "1 line is unreadable" : "\(whole.unreadableCount) lines are unreadable")
            }
            if whole.receiptLeftOut != nil { parts.append("some receipt facts were left out") }
            if whole.isStale { parts.append("the record could not be read again") }
            if whole.lacksRecord { parts.append("the record of a computer it was forked from is not read") }
            if parts.isEmpty { return "This total may be short" }
            return "Partial total: \(parts.joined(separator: "; "))"
        }
    }
}

/// The chip beside a span total: amber `gap` only for a recorded gap, neutral `partial` for any other incompleteness.
struct SpanWholenessChip: View {
    let whole: SpanWholeness

    var body: some View {
        if let badge = SpanWholenessBadge.of(whole) {
            let help = SpanWholenessBadge.help(for: whole) ?? ""
            switch badge {
            case .gap:
                WorkbenchInlineTag(text: badge.text, style: .miniGap)
                    .help(help)
            case .partial:
                StatusBadge(text: badge.text, tone: .neutral, mono: false)
                    .help(help)
            }
        }
    }
}

/// Says what may be missing from a span: a gap Ravine recorded, or lines older than those held.
struct WorkspaceSpanNotices: View {
    let store: RavineStore
    let span: WorkspaceSpan
    var unreadableReveal: RecordLineID?
    var unreadableAutoExpand: Bool = false
    var failure: VerifyPin?
    let computerId: UInt64
    var diskBrowser: RecordDiskBrowser? = nil
    var showsStaticCutNotice: Bool? = nil
    var unreadableOverride: [PresentedUnreadableLine]? = nil

    @Environment(\.palette) private var palette

    var body: some View {
        // One being read for the first time says so by its totals alone.
        let missing = span.notRead.flatMap { above in store.recordsByComputer[above]?.error.map { (above, $0) } }
        let unreadable = unreadableOverride ?? span.unreadable
        let showStaticCut = showsStaticCutNotice ?? span.isCut
        let showDiskBar = diskBrowser.map { $0.isSearchingDisk || $0.isLoadingOlder || $0.canLoadMore || $0.atCap || $0.error != nil } ?? false
        if span.gapCount > 0 || showStaticCut || showDiskBar || !unreadable.isEmpty || span.staleError != nil || missing != nil {
            VStack(spacing: 0) {
                if let error = span.staleError {
                    RecordStaleBand(reason: store.readText(error), isReading: span.state?.isLoading == true, canRetry: span.isConnected) {
                        Task { await store.loadRecords(computer: computerId, full: true) }
                    }
                }
                if !unreadable.isEmpty {
                    UnreadableLinesNotice(
                        lines: unreadable, reveal: unreadableReveal, autoExpand: unreadableAutoExpand,
                        failedFrom: failure?.seq, computerId: computerId)
                }
                if span.gapCount > 0 {
                    HStack(spacing: 8) {
                        EpistemicRail(kind: .gap, alert: false)
                            .frame(height: 18)
                        StatusBadge(text: "RECORD GAP", tone: .attention, mono: false)
                        Text("Ravine missed part of this span, so this list may be incomplete.")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .frame(minHeight: Metrics.rowHeight + 4)
                    .background(palette.amberWash)
                    .accessibilityElement(children: .combine)
                }
                if let (above, error) = missing {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.crimsonText)
                            .frame(width: EpistemicRailGeometry.width)
                            .accessibilityHidden(true)
                        Text(verbatim: "The lines of \(store.recordName(.computer(above))) are not read. \(store.readText(error))")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .frame(minHeight: Metrics.rowHeight + 4)
                    .background(palette.crimsonWash)
                    .accessibilityElement(children: .combine)
                }
                if let browser = diskBrowser, showDiskBar {
                    HStack(spacing: 8) {
                        if browser.isSearchingDisk || browser.isLoadingOlder {
                            BusySpinner(size: 10, color: palette.ink2)
                            Text(browser.isSearchingDisk ? "Searching full record on disk…" : "Loading older lines from disk…")
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink2)
                        } else if let error = browser.error {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.crimsonText)
                                .accessibilityHidden(true)
                            Text(error)
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink2)
                                .lineLimit(2)
                            Spacer(minLength: 8)
                            if browser.canLoadMore && span.isConnected {
                                ActionButton(title: "Try again", role: .secondary, size: .compact) {
                                    browser.loadOlder(using: store)
                                }
                            }
                        } else if browser.atCap {
                            Image(systemName: "internaldrive")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.ink3)
                                .frame(width: EpistemicRailGeometry.width)
                                .accessibilityHidden(true)
                            Text("Showing \(WorkbenchFormat.number(browser.extraLines.count + browser.extraUnreadable.count)) older lines from disk. Narrow the search or kind filter to load more.")
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink2)
                        } else if browser.canLoadMore {
                            Image(systemName: "internaldrive")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.ink3)
                                .frame(width: EpistemicRailGeometry.width)
                                .accessibilityHidden(true)
                            Text(browser.context?.search.isEmpty == false
                                ? "More matching lines exist earlier on disk."
                                : "Older lines stay on disk. Scroll down or load them here.")
                                .font(.ravine(.small))
                                .foregroundStyle(palette.ink2)
                            Spacer(minLength: 8)
                            if span.isConnected {
                                ActionButton(title: "Load older", role: .secondary, size: .compact) {
                                    browser.loadOlder(using: store)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .frame(minHeight: Metrics.rowHeight + 4)
                    .background(palette.plane)
                }
                if showStaticCut {
                    HStack(spacing: 8) {
                        Image(systemName: "scissors")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.ink3)
                            .frame(width: EpistemicRailGeometry.width)
                            .accessibilityHidden(true)
                        Text("Older lines are past what the app holds: \(RecordLog.limitText).")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .frame(minHeight: Metrics.rowHeight + 4)
                    .background(palette.plane)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

/// The lines of a span the app cannot read, apart from every kind: how many there are, and when opened, each one's number and its bytes, escaped.
struct UnreadableLinesNotice: View {
    let lines: [PresentedUnreadableLine]
    var reveal: RecordLineID?
    var autoExpand: Bool = false
    var failedFrom: UInt64?
    var computerId: UInt64?

    @State private var isOpen = false
    @Environment(\.palette) private var palette

    private var expanded: Bool { autoExpand || isOpen }

    var body: some View {
        let spec = EpistemicVisualSpec.of(.unreadable)
        VStack(alignment: .leading, spacing: 0) {
            if autoExpand {
                headerRow(spec: spec, showChevron: false)
                    .frame(minHeight: Metrics.rowHeight + 4)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(spec.accessibilityText(summary))
            } else {
                Button {
                    isOpen.toggle()
                } label: {
                    headerRow(spec: spec, showChevron: true)
                }
                .buttonStyle(.plain)
                .frame(minHeight: Metrics.rowHeight + 4)
                .accessibilityLabel(spec.accessibilityText(summary))
                .accessibilityHint(expanded ? "Hides the lines" : "Shows each line as stored")
            }
            if expanded {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(lines.reversed()) { line in
                                unreadableRow(line, spec: spec)
                                    .id(line.id)
                            }
                        }
                        .padding(.bottom, autoExpand ? 10 : 4)
                    }
                    .frame(maxHeight: autoExpand ? .infinity : 160)
                    .onChange(of: reveal, initial: true) {
                        guard let reveal, let line = lines.first(where: { $0.scope == reveal.scope && $0.line.seq == reveal.seq })
                        else { return }
                        reader.scrollTo(line.id)
                    }
                }
            }
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(maxHeight: autoExpand ? .infinity : nil, alignment: .top)
        .background(palette.plane)
        .onChange(of: reveal, initial: true) {
            if reveal != nil { isOpen = true }
        }
    }

    private func headerRow(spec: EpistemicVisualSpec, showChevron: Bool) -> some View {
        HStack(spacing: 8) {
            EpistemicRail(kind: .unreadable, alert: false)
                .frame(height: 18)
            if let badge = spec.badgeText {
                StatusBadge(text: badge, tone: .neutral, mono: false)
            }
            Text(summary)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink)
                .lineLimit(2)
            Spacer(minLength: 0)
            if showChevron {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }

    private func unreadableRow(_ line: PresentedUnreadableLine, spec: EpistemicVisualSpec) -> some View {
        let tampered = computerId.map { line.scope == .computer($0) } == true &&
            line.line.seq.map { RecordIntegrity.isTampered(seq: $0, failedFrom: failedFrom) } == true
        return HStack(spacing: 8) {
            EpistemicRail(kind: .unreadable, tampered: tampered)
            VStack(alignment: .leading, spacing: 2) {
                Text(line.place)
                    .font(.ravine(.small))
                    .foregroundStyle(tampered ? palette.carmine : palette.ink2)
                Text(line.text)
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink)
                    .lineLimit(6)
                    .textSelection(.enabled)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spec.accessibilityText("\(line.place), \(line.spokenText)"))
    }

    private var summary: String {
        lines.count == 1 ? "\(PresentedUnreadableLine.title)." : "\(lines.count) lines this app cannot read."
    }
}

/// The record's own state, when it is not read: reading, not connected, unsupported, or failed with a way to read it again.
struct WorkspaceRecordState: View {
    let store: RavineStore
    let computerId: UInt64
    let span: WorkspaceSpan

    var body: some View {
        if let reason = span.unsupportedReason {
            WorkspaceNotice(symbol: "info.circle", text: reason)
        } else if let error = span.error {
            VStack(spacing: 8) {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: store.readText(error), tone: .alert)
                ActionButton(title: "Try again", role: .secondary, size: .compact) {
                    Task { await store.loadRecords(computer: computerId, full: true) }
                }
            }
        } else if !span.isRead && !span.isConnected {
            WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
        } else if !span.isRead {
            WorkspaceLoadingLine(text: "Reading the record")
        } else if !span.window.isResolved {
            if let problem = span.boundsProblem {
                VStack(spacing: 8) {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
                    if span.isConnected {
                        ActionButton(title: "Try again", role: .secondary, size: .compact) {
                            Task {
                                store.tryAgain()
                                for computer in span.boundsComputers { await store.loadCheckpoints(computer: computer) }
                            }
                        }
                    }
                }
            } else {
                WorkspaceLoadingLine(text: "Reading the bounds of this receipt")
            }
        }
    }

    /// Whether this view shows anything: the record is not read or the receipt not bounded.
    static func blocks(_ span: WorkspaceSpan) -> Bool {
        !span.isRead || !span.window.isResolved
    }
}

// MARK: - Controls of the workspace

extension View {
    /// On macOS 26, a hard top edge for a scroll view that runs under an opaque bar or hairline, in place of the soft fade, which would blur rows into the bar.
    @ViewBuilder
    func workspaceHardScrollTop() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            self
        }
    }
}

/// A short notice in a lens or a popover: a symbol and one or two lines of text.
struct WorkspaceNotice: View {
    enum Tone { case neutral, alert, attention }

    let symbol: String
    let text: String
    var tone: Tone = .neutral

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(text)
                .font(.ravine(.small))
                .foregroundStyle(tone == .neutral ? palette.ink2 : color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var color: Color {
        switch tone {
        case .neutral: palette.ink3
        case .alert: palette.crimsonText
        case .attention: palette.amberText
        }
    }
}

/// A spinner and what is being read, in the place the answer will take.
struct WorkspaceLoadingLine: View {
    let text: String

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            BusySpinner(size: 10, color: palette.ink2)
            Text(text)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A record line as stored, pretty-printed and lazily colored as JSON.
struct WorkspaceRecordedJSON: View {
    let line: RecordLine
    var font: Font = .ravineMono(.body)
    var scrollable: Bool = false

    @State private var cache = WorkspaceJSONCache()
    @Environment(\.palette) private var palette

    var body: some View {
        let count = cache.prepare(line, palette: palette)
        if scrollable || count > 40 {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(0..<count, id: \.self) { index in
                    Text(cache.highlighted(index, palette: palette))
                        .font(font)
                        .fixedSize(horizontal: scrollable, vertical: true)
                        .frame(minHeight: scrollable ? 17 : nil, alignment: .leading)
                }
            }
            .frame(minWidth: scrollable ? cache.contentWidth : nil, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(0..<count, id: \.self) { index in
                    Text(cache.highlighted(index, palette: palette))
                        .font(font)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

final class WorkspaceJSONCache {
    private static let advance: CGFloat = ("0" as NSString).size(withAttributes: [.font: NSFont.ravineMono(.caption)]).width
    private var id: RecordLineID?
    private var raw: String?
    private var palette: Palette?
    private var rawLines: [String] = []
    private var rendered: [AttributedString?] = []
    private(set) var contentWidth: CGFloat = 0

    @MainActor
    func prepare(_ line: RecordLine, palette: Palette) -> Int {
        let lineID = RecordLineID(scope: line.computer, seq: line.seq)
        if id != lineID || self.palette != palette || raw.map({ !RecordLog.sameBytes($0, line.raw) }) ?? true {
            rawLines = WorkspaceRecordText.prettyLines(line)
            rendered = Array(repeating: nil, count: rawLines.count)
            contentWidth = WorkspaceRecordText.width(of: rawLines, advance: Self.advance)
            id = lineID
            raw = line.raw
            self.palette = palette
        }
        return rawLines.count
    }

    @MainActor
    func highlighted(_ index: Int, palette: Palette) -> AttributedString {
        if let cached = rendered[index] { return cached }
        let value = CodeSyntax.render(rawLines[index], language: .json, palette: palette)
        rendered[index] = value
        return value
    }
}

// MARK: - Words

extension OperationKind {
    var workspaceBusyTitle: String {
        switch self {
        case .setup: "Setting up"
        case .start: "Starting"
        case .stop: "Stopping"
        case .pause: "Pausing"
        case .resume: "Resuming"
        case .drop: "Dropping"
        case .setMode: "Changing network mode"
        case .allowHost: "Allowing host"
        case .revokeHost: "Revoking host"
        case .readHost: DesignCopy.Progress.read
        case .unreadHost: DesignCopy.Progress.unread
        case .attachSecret: "Attaching secret"
        case .detachSecret: "Detaching secret"
        case .deleteSecret: "Deleting secret"
        case .createCheckpoint: "Taking checkpoint"
        case .restoreCheckpoint: "Restoring checkpoint"
        case .fork: "Forking"
        case .openLink: "Opening link"
        case .openPort: "Opening port"
        case .closePort: "Closing port"
        case .changeRules: "Changing rules"
        case .answerAsk: DesignCopy.Progress.answerAsk
        case .installExtension: "Installing extension"
        case .disableExtension: "Disabling extension"
        case .enableExtension: "Enabling extension"
        case .importFiles: DesignCopy.Progress.importFiles
        case .grantService: DesignCopy.Progress.grantService
        case .revokeService: DesignCopy.Progress.revokeService
        }
    }
}
