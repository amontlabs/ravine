import AppKit
import RavineAppCore
import RavineClient
import SwiftUI

// MARK: - Measures

enum WorkspaceMetrics {
    static let barHeight: CGFloat = 36
    /// The strip that names the receipt the computer is open on.
    static let stripHeight: CGFloat = 28
    static let gutter: CGFloat = 16
    /// The bar under the workspace bar that holds a lens's own controls.
    static let subBarHeight: CGFloat = 36
    static let popoverWidth: CGFloat = 280
    /// How often the live record is read again while a running computer is shown. Lines written
    /// from outside the engine (model calls, files, hosts) come with no event, so only a read
    /// finds them.
    static let recordRefresh: Duration = .seconds(2)
}

// MARK: - Workspace

/// One computer's 58pt Optical Spine spans the single-bar 36pt workspace lenses and the smooth
/// sliding Boundary / Secrets dock.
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
    @State private var focusFilterTarget: FocusFilterTarget?
    @State private var filterFocusTrigger: UUID?
    @State private var filterText: String = ""
    @State private var selectedKinds: Set<RecordKindFilter>? = nil
    @State private var foldToggleTrigger: UUID?
    @State private var recordSelectedSpan: SelectedRecordTimeSpan?
    @State private var lensSelectedSpan: SelectedRecordTimeSpan?
    @State private var lensCounts = LensCounts()
    @State private var fallbackCountCache = WorkspaceLensCountCache()
    @State private var hasRecordCount = false
    @State private var hasDiffCount = false
    @State private var hasNetworkCount = false
    @State private var hasTrafficCount = false
    @State private var diffPathRequest: String?
    @State private var networkHostRequest: String?
    @State private var trafficConvRequest: String?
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
        let displayCounts = resolvedLensCounts(scope: scope, lens: lens)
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
                onJumpToLine: { navigateRecord(.jump($0)) },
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
                            store: store, computerId: computerId, scope: scope, isActive: lens == .record,
                            navigation: navigation, focusFilterTrigger: focusFilterTarget?.trigger(for: .record),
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
                            onJumpToTraffic: { conv, _ in
                                filterText = ""
                                trafficConvRequest = conv
                                shell?.setInspectorOpen(true, computer: computerId, lens: .traffic, narrowDock: narrowDock)
                                store.selectLens(.traffic, computer: computerId)
                            },
                            onClearFilters: { filterText = ""; selectedKinds = nil }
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
                                focusFilterTrigger: focusFilterTarget?.trigger(for: .diff),
                                externalFilter: filterText, showsInspector: effectiveInspectorOpen,
                                selectedPathRequest: diffPathRequest,
                                stepEvent: lensStepEvent?.lens == .diff ? lensStepEvent : nil,
                                onCountChange: {
                                    lensCounts.diff = $0
                                    hasDiffCount = true
                                },
                                onSelectionSpanChange: { if lens == .diff { lensSelectedSpan = $0 } },
                                onOpenInspector: { shell?.setInspectorOpen(true, computer: computerId, lens: .diff, narrowDock: narrowDock) },
                                onCloseInspector: { shell?.setInspectorOpen(false, computer: computerId, lens: .diff, narrowDock: narrowDock) },
                                onJumpToLine: { navigateRecord(.jump($0)) },
                                onClearFilter: { filterText = "" }
                            )
                        case .network:
                            NetworkLensView(
                                store: store, computerId: computerId, scope: scope,
                                openBoundary: { shell?.openBoundary(for: computerId) },
                                focusFilterTrigger: focusFilterTarget?.trigger(for: .network),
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
                                onJumpToLine: { navigateRecord(.jump($0)) },
                                onClearFilter: { filterText = "" }
                            )
                        case .traffic:
                            TrafficLensView(
                                store: store, computerId: computerId, scope: scope,
                                externalFilter: filterText, showsInspector: effectiveInspectorOpen,
                                selectedConversationRequest: trafficConvRequest,
                                stepEvent: lensStepEvent?.lens == .traffic ? lensStepEvent : nil,
                                onCountChange: {
                                    lensCounts.traffic = $0
                                    hasTrafficCount = true
                                },
                                onSelectionSpanChange: { if lens == .traffic { lensSelectedSpan = $0 } },
                                onOpenInspector: { shell?.setInspectorOpen(true, computer: computerId, lens: .traffic, narrowDock: narrowDock) },
                                onCloseInspector: { shell?.setInspectorOpen(false, computer: computerId, lens: .traffic, narrowDock: narrowDock) },
                                onJumpToLine: { navigateRecord(.jump($0)) },
                                onClearFilter: { filterText = "" }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.workspaceSuppressesInspector, narrowDock && dock != nil)

                    WorkspaceLensBar(
                        lens: lens,
                        counts: displayCounts,
                        failure: failure,
                        narrow: narrow,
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
        .onChange(of: store.epoch) { lastReceipt = nil }
        .onChange(of: lens) { previous, _ in
            focusFilterTarget = nil
            lensSelectedSpan = nil
            if previous == .diff { diffPathRequest = nil }
            if previous == .network { networkHostRequest = nil }
            if previous == .traffic { trafficConvRequest = nil }
        }
        .task(id: WorkspaceReload(id: receiptKey, store: store)) {
            guard case .receipt(let span) = scope, let receiptKey, store.connectionState.isLive else { return }
            await store.loadReceipt(receiptKey)
            await WorkspaceScoping.loadRecordsOfCut(store: store, computer: computerId, span: span)
        }
        .task(id: RecordFollow(
            computer: computerId, isLive: scope.isLive, connected: store.connectionState.isLive,
            epoch: store.epoch, stopped: computer.state == .stopped
        )) {
            await followRecord(live: scope.isLive && computer.state != .stopped)
        }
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

    private func resolvedLensCounts(scope: ComputerScope, lens: ComputerLens) -> LensCounts {
        let fallback = fallbackCountCache.counts(store: store, computerId: computerId, scope: scope)
        var counts = lensCounts
        if !hasRecordCount { counts.record = fallback.record }
        if !(lens == .diff && hasDiffCount) { counts.diff = fallback.diff }
        if !(lens == .network && hasNetworkCount) { counts.network = fallback.network }
        if !(lens == .traffic && hasTrafficCount) { counts.traffic = fallback.traffic }
        return counts
    }

    private func navigateRecord(_ action: RecorderNavigation.Action) {
        store.selectLens(.record, computer: computerId)
        navigation = RecorderNavigation(action: action)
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
            focusFilterTarget = FocusFilterTarget(lens: lens)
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
        let ancestors = ReceiptCut.ancestors(of: computerId, store: store)
        let chain = Array(ancestors.reversed()) + [computerId]
        var marks: [(id: UInt64, isOwn: Bool, timeNs: Int64)] = []
        var seen = Set<UInt64>()
        for (idx, cid) in chain.enumerated() {
            let isOwn = cid == computerId
            let cps = WorkspaceScoping.sortedCheckpoints(store: store, computer: cid)
            let kept: [CheckpointRow]
            if isOwn {
                kept = cps
            } else if idx + 1 < chain.count,
                      let forkCp = store.projection?.computer(chain[idx + 1])?.parentCheckpoint,
                      let forkIdx = cps.firstIndex(where: { $0.id == forkCp }) {
                kept = Array(cps.prefix(through: forkIdx))
            } else {
                kept = cps
            }
            for cp in kept where seen.insert(cp.id).inserted {
                marks.append((cp.id, isOwn, cp.createdAtNs))
            }
        }
        marks.sort { ($0.timeNs, $0.id) < ($1.timeNs, $1.id) }
        guard let ib = marks.firstIndex(where: { $0.id == cur.to }) else { return }
        let effectiveFrom = cur.from ?? WorkspaceScoping.previousCheckpoint(before: cur.to, store: store, computer: computerId)
        let ia = effectiveFrom.flatMap { id in marks.firstIndex(where: { $0.id == id }) } ?? -1

        switch target {
        case .end:
            var j = ib + delta
            while j >= 0 && j < marks.count && !marks[j].isOwn { j += delta }
            guard j >= 0, j < marks.count, j > ia else { return }
            let next = effectiveFrom.map { ReceiptSpan(from: $0, to: marks[j].id) } ?? ReceiptSpan(endingAt: marks[j].id)
            _ = store.openReceipt(computer: computerId, span: next)
        case .start:
            let j = ia + delta
            guard j >= -1, j < ib else { return }
            let next = j < 0 ? ReceiptSpan(endingAt: cur.to) : ReceiptSpan(from: marks[j].id, to: cur.to)
            _ = store.openReceipt(computer: computerId, span: next)
        case .both:
            var jb = ib + delta
            while jb >= 0 && jb < marks.count && !marks[jb].isOwn { jb += delta }
            guard jb >= 0, jb < marks.count else { return }
            let ja = ia < 0 ? -1 : ia + (jb - ib)
            if ia >= 0 && (ja < 0 || ja >= jb) { return }
            let next = ja < 0 ? ReceiptSpan(endingAt: marks[jb].id) : ReceiptSpan(from: marks[ja].id, to: marks[jb].id)
            _ = store.openReceipt(computer: computerId, span: next)
        }
    }

    private struct RecordFollow: Hashable {
        let computer: UInt64
        let isLive: Bool
        let connected: Bool
        let epoch: UInt64
        let stopped: Bool
    }

    /// Reads the lines written since the last read: once on appear (and once for a receipt or a
    /// stopped computer), and every few seconds while a running computer is shown live in a visible
    /// window. Nothing is read while the engine is not connected; a new connection starts it again.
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

/// Memoizes single-pass fallback lens counts by `(computerId, scope, logVersion, diffCount)`
/// so filter keystrokes, row selections, and inspector toggles never rescan every span line.
@MainActor
private final class WorkspaceLensCountCache {
    private struct Key: Equatable {
        let computerId: UInt64
        let scope: ComputerScope
        let versions: [UInt64]
        let diffRowCount: Int?
        let unreadableCount: Int
    }

    private var cachedKey: Key?
    private var cachedCounts = LensCounts()

    func counts(store: RavineStore, computerId: UInt64, scope: ComputerScope) -> LensCounts {
        let span = WorkspaceScoping.span(store: store, computer: computerId, scope: scope, receiptShown: false)
        let pair: (from: UInt64, to: UInt64)? = {
            switch scope {
            case .receipt(let s):
                guard let from = s.from ?? WorkspaceScoping.previousCheckpoint(before: s.to, store: store, computer: computerId) else { return nil }
                return (from, s.to)
            case .live:
                let cps = WorkspaceScoping.sortedCheckpoints(store: store, computer: computerId)
                if cps.count >= 2 { return (cps[cps.count - 2].id, cps[cps.count - 1].id) }
                if cps.count == 1, let base = store.projection?.computer(computerId)?.parentCheckpoint { return (base, cps[0].id) }
                return nil
            }
        }()
        let diffRowCount = pair.flatMap { store.diffCache[DiffKey(computer: computerId, from: $0.from, to: $0.to)]?.value?.count }
        let key = Key(
            computerId: computerId,
            scope: scope,
            versions: WorkspaceScoping.recordVersions(store: store, computer: computerId, window: span.window),
            diffRowCount: diffRowCount,
            unreadableCount: span.unreadable.count)
        if cachedKey == key { return cachedCounts }

        let lines = span.receiptLines
        var paths = Set<String>()
        var hosts = Set<String>()
        var requestSideCount = 0
        var totalModelCount = 0
        for line in lines where line.is == .fact {
            switch line.kind {
            case .fileChange:
                if diffRowCount == nil, let path = line.fields["path"]?.stringValue, !path.isEmpty {
                    paths.insert(path)
                }
            case .hostReached:
                if let host = line.fields["host"]?.stringValue, !host.isEmpty {
                    hosts.insert(host)
                }
            case .modelCall:
                totalModelCount += 1
                if line.fields["side"]?.stringValue == "request" { requestSideCount += 1 }
            default:
                break
            }
        }
        let next = LensCounts(
            record: lines.count + span.unreadable.count,
            diff: diffRowCount ?? paths.count,
            network: hosts.count,
            traffic: requestSideCount > 0 ? requestSideCount : totalModelCount)
        cachedKey = key
        cachedCounts = next
        return next
    }
}

/// Tags a keyboard `F` filter-focus request with the lens that was active when it fired, so a
/// mounted background lens (`FlightRecorderView`) never steals focus later on a lens switch.
struct FocusFilterTarget: Equatable, Sendable {
    let id: UUID
    let lens: ComputerLens

    init(id: UUID = UUID(), lens: ComputerLens) {
        self.id = id
        self.lens = lens
    }

    func trigger(for targetLens: ComputerLens) -> UUID? {
        lens == targetLens ? id : nil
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
struct LensKeyMonitor: NSViewRepresentable {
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

    func makeNSView(context: Context) -> Host { Host(frame: .zero) }

    func updateNSView(_ host: Host, context: Context) {
        host.handle = { event, window in
            let responder = window.firstResponder
            let isTable = responder is NSTableView
            let isWindowOrContent = responder == nil || responder === window || responder === window.contentView
            let isInteractiveFocus = responder is NSButton
                || (KeyboardFocusTracker.shared.isKeyboardNavigating && !isTable && !isWindowOrContent)
            let shortcut = Self.resolve(
                keyCode: event.keyCode, characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags,
                isTextFocused: responder is NSText || responder is NSTextField,
                isOverlayOpen: isOverlayOpen(),
                hasPresentation: window.attachedSheet != nil || window.childWindows?.contains(where: \.isVisible) == true,
                isButtonFocused: isInteractiveFocus,
                isTableFocused: isTable)
            guard let shortcut else { return false }
            return perform(shortcut)
        }
    }

    static func dismantleNSView(_ host: Host, coordinator: ()) {
        host.removeMonitor()
    }

    final class Host: NSView {
        fileprivate var handle: ((NSEvent, NSWindow) -> Bool)?
        nonisolated(unsafe) private var monitor: Any?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, window.isKeyWindow, event.window === window,
                      self.handle?(event, window) == true else { return event }
                return nil
            }
        }

        fileprivate func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

/// What a one-shot read is keyed on: the thing read, and the connection it is read on. A read
/// the store dropped when the state was read again is asked again on the next connection.
struct WorkspaceReload<ID: Hashable>: Hashable {
    let id: ID
    let epoch: UInt64
    let isLive: Bool

    @MainActor
    init(id: ID, store: RavineStore) {
        self.id = id
        epoch = store.epoch
        isLive = store.connectionState.isLive
    }
}

// MARK: - Single 36pt Workspace Lens Bar

private struct WorkspaceLensBar: View {
    let lens: ComputerLens
    let counts: LensCounts
    let failure: VerifyPin?
    let narrow: Bool
    @Binding var filterText: String
    @Binding var selectedKinds: Set<RecordKindFilter>?
    let filterFocusTrigger: UUID?
    let effectiveInspectorOpen: Bool
    let onSelectLens: @MainActor (ComputerLens) -> Void
    let onToggleInspector: @MainActor () -> Void
    var onFocusList: (@MainActor () -> Void)? = nil

    @State private var showsKindsMenu = false
    @State private var hoveringKinds = false
    @State private var hoveringInspector = false
    @FocusState private var filterFocused: Bool
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(Array(ComputerLens.allCases.enumerated()), id: \.element) { index, option in
                    LensTabButton(
                        title: option.title,
                        count: count(for: option),
                        shortcutIndex: index + 1,
                        isSelected: lens == option,
                        showsVerifyDot: option == .record && failure != nil
                    ) {
                        onSelectLens(option)
                    }
                }
            }

            Spacer(minLength: 4)

            if lens == .record {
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

    private func count(for option: ComputerLens) -> Int {
        switch option {
        case .record: counts.record
        case .diff: counts.diff
        case .network: counts.network
        case .traffic: counts.traffic
        }
    }

    private var kindsTitle: String {
        guard let selectedKinds else { return "Kinds" }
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
            MachinedMenuSurface(minWidth: 200) {
                MachinedMenuRow(title: "All kinds", checked: selectedKinds == nil) {
                    selectedKinds = nil
                }
                MachinedMenuSeparator()
                ForEach(RecordKindFilter.allCases) { kind in
                    let isOn = selectedKinds == nil || selectedKinds!.contains(kind)
                    MachinedMenuRow(title: kind.title, checked: isOn, shortcut: kind.rawValue) {
                        toggleKind(kind)
                    }
                }
            }
            .presentationBackground(palette.e3)
        }
    }

    private func toggleKind(_ kind: RecordKindFilter) {
        var next = selectedKinds ?? Set(RecordKindFilter.allCases)
        if next.contains(kind) {
            next.remove(kind)
        } else {
            next.insert(kind)
        }
        if next.isEmpty || next.count == RecordKindFilter.allCases.count {
            selectedKinds = nil
        } else {
            selectedKinds = next
        }
    }

    private var filterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.ink3)
                .accessibilityHidden(true)

            ZStack(alignment: .leading) {
                if filterText.isEmpty {
                    Text("Filter…")
                        .font(RavineFonts.font(size: 12.5))
                        .foregroundStyle(palette.ink3)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $filterText)
                    .textFieldStyle(.plain)
                    .font(RavineFonts.font(size: 12.5))
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .focused($filterFocused)
                    .accessibilityLabel("Filter")
                    .onSubmit {
                        filterFocused = false
                        ShellState.releaseDismissedPanelFocus()
                        onFocusList?()
                    }
                    .onKeyPress(.downArrow) {
                        filterFocused = false
                        ShellState.releaseDismissedPanelFocus()
                        onFocusList?()
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        if showsKindsMenu {
                            showsKindsMenu = false
                            return .handled
                        }
                        filterFocused = false
                        ShellState.releaseDismissedPanelFocus()
                        return .handled
                    }
            }

            if !filterText.isEmpty {
                Button {
                    filterText = ""
                    filterFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.ink3)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, 8)
        .frame(width: narrow ? 140 : 180, height: 26)
        .background {
            MachinedBackground(fill: palette.e0, layers: palette.shadow(.recess), radius: Metrics.Radius.control)
        }
        .overlay {
            if filterFocused {
                RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                    .strokeBorder(palette.clay, lineWidth: Metrics.focusRingWidth)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
        .onTapGesture { filterFocused = true }
        .onChange(of: filterFocusTrigger) { _, trigger in
            if trigger != nil { filterFocused = true }
        }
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
    let count: Int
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
                Text(verbatim: WorkbenchFormat.number(count))
                    .font(.ravineMono(.body))
                    .foregroundStyle(palette.ink3)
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

/// What the last check of a record's chain of hashes says, as the workspace words it. A check
/// that failed to answer is said first: its state still holds the answer of an older check,
/// which no longer stands. The head read beside it is named only when it is the last line the
/// check covered.
enum RecordVerifyStatus: Equatable {
    case intact(text: String, help: String)
    case failed(text: String, help: String)
    /// The engine's reason is the text; the tooltip stays a short summary.
    case unsupported(text: String, help: String)
    case unreadable(text: String, help: String)

    /// Tooltips of a check that did not give an answer. Each is at most six words: the engine's
    /// own message, which can be long, is the line under the row.
    static let unsupportedHelp = "This engine cannot verify records"
    static let unreadableHelp = "The record could not be checked"

    static func of(_ verify: LoadState<RecordVerify>?, head: RecordHead?) -> RecordVerifyStatus? {
        guard let verify else { return nil }
        if let error = verify.error { return .unreadable(text: error.userMessage, help: unreadableHelp) }
        if let reason = verify.unsupportedReason { return .unsupported(text: reason, help: unsupportedHelp) }
        guard let result = verify.value else { return nil }
        if result.ok {
            let text = result.checkedLines == 1 ? "Intact · 1 line" : "Intact · \(result.checkedLines.formatted()) lines"
            let help = head.flatMap { $0.seq == result.checkedLines ? "Chain intact, head \($0.hash.prefix(12))…" : nil }
                ?? "Chain of hashes intact"
            return .intact(text: text, help: help)
        }
        return .failed(text: failureText(result), help: "Chain of hashes broken")
    }

    /// What a failed check says, in the menu and in the recorder alike.
    static func failureText(_ result: RecordVerify) -> String {
        result.firstBadSeq.map { "Failed at seq \($0)" } ?? "Record failed verification"
    }
}



// MARK: - The span a lens shows

/// The lines a lens shows: all of them live, or those of a receipt. A receipt holds the lines
/// after the line of its first checkpoint, up to and with the line of its last, as
/// `engine/src/receipts/export.zig` cuts them.
struct WorkspaceWindow: Hashable, Sendable {
    /// Exact bounds by line number, when the lines of both checkpoints are held.
    let afterSeq: UInt64?
    let throughSeq: UInt64?
    let bySeq: Bool
    /// Bounds by time otherwise: after `fromNs`, up to and with `toNs`.
    let fromNs: Int64?
    let toNs: Int64?
    /// False while the bounds of the receipt are not read yet: nothing is shown as in the
    /// receipt until they are.
    let isResolved: Bool
    /// For a receipt that starts on a computer this one was forked from: the lines of each
    /// computer on the way, oldest first, which come before this computer's own.
    var ancestors: [ReceiptCut.Segment] = []

    static let live = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: true)
    static let unresolved = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: false)

    static func seq(after: UInt64?, through: UInt64) -> WorkspaceWindow {
        WorkspaceWindow(afterSeq: after, throughSeq: through, bySeq: true, fromNs: nil, toNs: nil, isResolved: true)
    }

    /// The window of a receipt cut from the records held: this computer's segment, and those
    /// of the computers above it.
    static func cut(_ cut: ReceiptCut) -> WorkspaceWindow? {
        guard let own = cut.segments.last else { return nil }
        var window = seq(after: own.afterSeq, through: own.throughSeq)
        window.ancestors = Array(cut.segments.dropLast())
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

    /// Whether lines of the window may lie before the oldest line held.
    func startsBefore(_ first: RecordLine) -> Bool {
        if isLive { return true }
        if bySeq { return (afterSeq ?? 0) + 1 < first.seq }
        guard let fromNs else { return true }
        return fromNs < first.timeNs
    }
}

/// Everything a lens needs to say what it shows of a span: the lines in it, whether the record
/// is read, and whether Ravine knows it misses something there.
struct WorkspaceSpan {
    let window: WorkspaceWindow
    /// This computer's record lines in the window, oldest first.
    let lines: [RecordLine]
    /// Every line of the span, oldest first: for a receipt that starts on a computer this one
    /// was forked from, the lines of each computer on the way, then this computer's.
    let receiptLines: [RecordLine]
    let state: LoadState<RecordLog>?
    /// Lines of the span lie before the 10,000 the app holds.
    let isCut: Bool
    /// Gap lines in the window, and gaps of the receipt read.
    let gapCount: Int
    /// The lines in the span the app cannot read, oldest first: shown apart from every kind.
    var unreadable: [PresentedUnreadableLine] = []
    /// How many facts the receipt read left out, when it left any out: the record shown may then
    /// lack what the receipt holds, so an empty list says nothing about what the record holds.
    let receiptLeftOut: Int?
    let isConnected: Bool
    /// The receipt shown, when the lens shows one.
    let receiptKey: ReceiptKey?
    /// The computers whose checkpoints and records bound the receipt: this one, and those it was
    /// forked from that are still there.
    let boundsComputers: [UInt64]
    /// While the bounds are not known: why, once nothing that could find them is being read.
    let boundsProblem: String?

    var isRead: Bool { state?.value != nil }
    var error: RavineError? { isRead ? nil : state?.error }
    var unsupportedReason: String? { isRead ? nil : state?.unsupportedReason }
}

/// Reads what a scope covers from what the store holds. Nothing here is made up: a time not read
/// yet leaves the window unresolved.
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

    /// The checkpoint before `id` on this computer, or the checkpoint a fork was made from when
    /// `id` is its first.
    static func previousCheckpoint(before id: UInt64, store: RavineStore, computer: UInt64) -> UInt64? {
        let list = sortedCheckpoints(store: store, computer: computer)
        if let index = list.firstIndex(where: { $0.id == id }), index > 0 { return list[index - 1].id }
        return store.projection?.computer(computer)?.parentCheckpoint
    }

    /// The bounds of a receipt: from the lines of its checkpoints when they are held, as the
    /// engine cuts it, across the computers it was forked from; else from the engine's own times
    /// for it; else from its checkpoints' times.
    static func window(store: RavineStore, computer: UInt64, scope: ComputerScope) -> WorkspaceWindow {
        guard case .receipt(let span) = scope else { return .live }
        if case .cut(let cut) = ReceiptCut.of(span: span, computer: computer, store: store), let window = WorkspaceWindow.cut(cut) {
            return window
        }
        if let summary = store.receiptDetailCache[receiptKey(computer: computer, span: span)]?.value?.summary {
            return .time(from: summary.from == nil ? nil : summary.startedNs, to: summary.endedNs)
        }
        guard let to = checkpoint(span.to, store: store) else { return .unresolved }
        guard let fromId = span.from ?? previousCheckpoint(before: span.to, store: store, computer: computer) else {
            return .time(from: nil, to: to.createdAtNs)
        }
        guard let from = checkpoint(fromId, store: store) else { return .unresolved }
        return .time(from: from.createdAtNs, to: to.createdAtNs)
    }

    /// Reads the records a receipt's cut needs and does not hold: those of the computers it was
    /// forked from, for a span that starts on one of them, dropped ones too, whose records the
    /// engine keeps. Each is asked for once: one that fails leaves the cut to the receipt's times.
    static func loadRecordsOfCut(store: RavineStore, computer: UInt64, span: ReceiptSpan) async {
        var asked = Set<UInt64>()
        while !Task.isCancelled, store.connectionState.isLive,
              case .needsRecord(let c) = ReceiptCut.of(span: span, computer: computer, store: store),
              asked.insert(c).inserted {
            await store.loadRecords(computer: c)
        }
    }

    /// `receiptShown`: the receipt strip is on screen and reads the receipt of `scope`. The Diff
    /// lens in Live bounds its two checkpoints the same way without one.
    static func span(store: RavineStore, computer: UInt64, scope: ComputerScope, receiptShown: Bool = true) -> WorkspaceSpan {
        let state = store.recordsByComputer[computer]
        let window = window(store: store, computer: computer, scope: scope)
        let all = state?.value?.lines ?? []
        let own = window.isLive ? all : all.filter(window.contains)
        let receiptLines = lines(store: store, computer: computer, window: window)
        var gaps = receiptLines.reduce(0) { $0 + (EpistemicClassifier.classify(recordLine: $1) == .gap ? 1 : 0) }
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
        return span
    }

    /// The lines of the window the app cannot read, oldest first, those of the computers on the
    /// way first, as `lines` orders the lines read.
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

    /// Whether lines of the window may lie before the oldest line held, in this computer's
    /// record or in that of a computer on the way. A record cut to its bounds that holds no line
    /// the app can read, as when one line past 64 MiB took the place of all, may miss any line.
    static func isCut(
        own: RecordLog?, window: WorkspaceWindow, ancestors: [(segment: ReceiptCut.Segment, log: RecordLog?)]
    ) -> Bool {
        if let log = own, log.isTruncated, window.isResolved {
            guard let first = log.lines.first else { return true }
            if window.startsBefore(first) { return true }
        }
        for (segment, log) in ancestors {
            guard let log, log.isTruncated else { continue }
            guard let first = log.lines.first else { return true }
            if (segment.afterSeq ?? 0) + 1 < first.seq { return true }
        }
        return false
    }

    /// Why a receipt's bounds are not known, or nil while something that could give them is
    /// still being read: the receipt, the record, or the checkpoints of its computers.
    private static func boundsProblem(
        store: RavineStore, key: ReceiptKey, computers: [UInt64], record: LoadState<RecordLog>?, receiptShown: Bool
    ) -> String? {
        guard store.connectionState.isLive else { return store.connectionState.userMessage }
        let receipt = store.receiptDetailCache[key]
        if let error = receipt?.error { return receiptErrorText(error) }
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

    /// A read under way with no answer and no failure before it.
    private static func isFirstRead<Value>(_ state: LoadState<Value>) -> Bool {
        state.isLoading && state.value == nil && state.error == nil && state.unsupportedReason == nil
    }

    /// "From <computer>" for a line of another computer's record than `shown`, as a receipt that
    /// starts on a computer `shown` was forked from holds; nil for a line of `shown`'s own.
    static func otherComputer(_ line: RecordLine, shown: UInt64, store: RavineStore) -> String? {
        guard case .computer(let id) = line.computer, id != shown else { return nil }
        return "From \(store.observedComputerNames[id] ?? "computer \(id)")"
    }

    /// What the engine's refusal of a receipt means.
    static func receiptErrorText(_ error: RavineError) -> String {
        error.userMessage
    }

    /// The record lines the window holds, oldest first: for a receipt that starts on a computer
    /// this one was forked from, the lines of each computer on the way come first.
    static func lines(store: RavineStore, computer: UInt64, window: WorkspaceWindow) -> [RecordLine] {
        let all = store.recordsByComputer[computer]?.value?.lines ?? []
        if window.isLive { return all }
        let above = window.ancestors.flatMap { segment in
            (store.recordsByComputer[segment.computer]?.value?.lines ?? []).filter(segment.contains)
        }
        return above + all.filter(window.contains)
    }

    /// The versions of the records `lines` reads for the same window, in the same order: they
    /// change whenever those lines may, and reading them costs nothing per line.
    static func recordVersions(store: RavineStore, computer: UInt64, window: WorkspaceWindow) -> [UInt64] {
        let own = store.recordVersion(of: computer)
        if window.isLive { return [own] }
        return window.ancestors.map { store.recordVersion(of: $0.computer) } + [own]
    }
}

/// What a lens shows next to a span total when lines may be missing: `gap` only when Ravine
/// recorded a gap, and `partial` when lines are missing for another reason (older lines past the
/// app's limit, unreadable lines, or receipt facts left out).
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
            if parts.isEmpty { return "This total may be short" }
            return "Partial total: \(parts.joined(separator: "; "))"
        }
    }
}

/// The chip beside a span total: amber `gap` only for a recorded gap, neutral `partial` for any
/// other incompleteness.
struct SpanWholenessChip: View {
    let whole: SpanWholeness

    var body: some View {
        if let badge = SpanWholenessBadge.of(whole) {
            let help = SpanWholenessBadge.help(for: whole) ?? ""
            switch badge {
            case .gap:
                AlertChip(tone: .amber, text: badge.text)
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
    let span: WorkspaceSpan
    var unreadableReveal: RecordLineID?
    var unreadableAutoExpand: Bool = false
    var failure: VerifyPin?
    var computerId: UInt64?

    @Environment(\.palette) private var palette

    var body: some View {
        if span.gapCount > 0 || span.isCut || !span.unreadable.isEmpty {
            VStack(spacing: 0) {
                if !span.unreadable.isEmpty {
                    UnreadableLinesNotice(
                        lines: span.unreadable, reveal: unreadableReveal, autoExpand: unreadableAutoExpand,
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
                if span.isCut {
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

/// The lines of a span the app cannot read, apart from every kind: how many there are, and when
/// opened, each one's number and its bytes, escaped.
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

/// The record's own state, when it is not read: reading, not connected, unsupported, or failed
/// with a way to read it again. Nil when the record is read.
struct WorkspaceRecordState: View {
    let store: RavineStore
    let computerId: UInt64
    let span: WorkspaceSpan

    var body: some View {
        if let reason = span.unsupportedReason {
            WorkspaceNotice(symbol: "info.circle", text: reason)
        } else if let error = span.error {
            VStack(spacing: 8) {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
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
                                if let key = span.receiptKey { await store.loadReceipt(key) }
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

// MARK: - Actions

@MainActor
enum WorkspacePasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

@MainActor
enum WorkspaceFormat {
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("d MMM HH:mm")
        return f
    }()

    private static let dayOnlyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("d MMM")
        return f
    }()

    /// `14:02:11.204`, in the Mac's time zone.
    static func clock(_ date: Date) -> String { clockFormatter.string(from: date) }

    static func date(ns: Int64) -> Date { Date(timeIntervalSince1970: Double(ns) / 1_000_000_000) }

    static func day(ns: Int64) -> String { dayFormatter.string(from: date(ns: ns)) }

    /// Local date and wall-clock time to the millisecond (`7 Dec · 14:02:11.204`), matching the
    /// record list's local clock.
    static func localTimestamp(ns: Int64) -> String {
        "\(dayOnlyFormatter.string(from: date(ns: ns))) · \(RecorderModel.clock(ns: ns))"
    }

    static func bytes(_ n: UInt64) -> String { ByteText.of(n) }

    /// `#12 · before restore · 4 Dec 14:02`, with the checkpoint's name when it has one.
    static func checkpointLine(_ row: CheckpointRow) -> String {
        var parts = ["#\(row.id)"]
        if let name = row.label, !name.isEmpty { parts.append(name) }
        parts.append(row.trigger.workspaceTitle.lowercased())
        parts.append(day(ns: row.createdAtNs))
        return parts.joined(separator: " · ")
    }
}

// MARK: - Controls of the workspace

/// An opaque raised surface for the workspace's menus.
struct WorkspacePopover<Content: View>: View {
    var width: CGFloat = WorkspaceMetrics.popoverWidth
    @ViewBuilder var content: Content

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 2) { content }
            .padding(8)
            .frame(width: width, alignment: .leading)
            .machinedPopover()
            .presentationBackground(palette.e3)
    }
}

/// A compact filter field for the lenses that can be focused on demand when the `F` shortcut
/// fires. Shares `FieldShell` and visuals with `RavineTextField`.
struct WorkspaceFilterField: View {
    let placeholder: String
    @Binding var text: String
    var monospaced: Bool = false
    var symbol: String? = "magnifyingglass"
    var focusTrigger: UUID? = nil

    @FocusState private var focused: Bool
    @Environment(\.palette) private var palette

    private var font: Font {
        let size = Metrics.controlTextSize(compact: true)
        return monospaced ? .ravineMono(size) : .ravine(size)
    }

    var body: some View {
        FieldShell(compact: true, symbol: symbol, isFocused: focused) {
            ZStack(alignment: .leading) {
                if text.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .focused($focused)
                    .accessibilityLabel(placeholder)
            }
            .font(font)
            if !text.isEmpty {
                IconButton(symbol: "xmark.circle.fill", title: "Clear", compact: true) {
                    text = ""
                    focused = true
                }
            }
        }
        .onTapGesture { focused = true }
        .onChange(of: focusTrigger) { _, trigger in
            if trigger != nil { focused = true }
        }
    }
}

extension View {
    /// The same raised surface used by the workspace menus.
    func workspaceSheetSurface() -> some View {
        modifier(WorkspaceSheetSurface())
    }

    /// On macOS 26, a hard top edge for a scroll view that runs under an opaque bar or hairline,
    /// in place of the soft fade, which would blur rows into the bar.
    @ViewBuilder
    func workspaceHardScrollTop() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            self
        }
    }
}

private struct WorkspaceSheetSurface: ViewModifier {
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        content.presentationBackground(palette.e3)
    }
}

/// The title at the top of a workspace popover. It lines up with the text of the rows under it,
/// stands clear of the popover's top corners, and a long name loses its middle, never its ends.
struct WorkspacePopoverHeader: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        SectionHeader(title)
            .truncationMode(.middle)
            .padding(.horizontal, 6)
            .padding(.top, 4)
            .padding(.bottom, 2)
    }
}

extension View {
    /// A row of a workspace popover, with the family's hover, press and focus ring.
    func workspaceMenuRow(height: CGFloat = 26) -> some View {
        buttonStyle(WorkspaceMenuRowStyle(height: height)).focusEffectDisabled()
    }
}

/// A row of a workspace popover: full width, hover fill, one line.
struct WorkspaceMenuRowStyle: ButtonStyle {
    var height: CGFloat = 26

    func makeBody(configuration: Configuration) -> some View {
        WorkspaceMenuRowBody(configuration: configuration, height: height)
    }
}

private struct WorkspaceMenuRowBody: View {
    let configuration: ButtonStyleConfiguration
    let height: CGFloat

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    /// On macOS 26 the corners follow the popover's own, so a row at the top or the bottom keeps
    /// an even margin to the glass edge.
    private var rowShape: AnyShape {
        if #available(macOS 26, *) {
            return AnyShape(ConcentricRectangle(corners: .concentric(minimum: .fixed(Metrics.Radius.control)), isUniform: true))
        }
        return AnyShape(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
    }

    var body: some View {
        let shape = rowShape
        configuration.label
            .font(.ravine(.body))
            .foregroundStyle(palette.ink)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .frame(minHeight: height)
            .background(shape.fill(configuration.isPressed ? palette.activeFill : (hovering && isEnabled ? palette.hover : .clear)))
            .overlay { FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control) }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
            .onHover { hovering = $0 }
            .ravineAnimation(Motion.hover, value: hovering)
    }
}

struct WorkspaceMenuRowLabel: View {
    let title: String
    let symbol: String
    let busy: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(title)
            Spacer(minLength: 8)
            if busy { BusySpinner(size: 10) }
        }
    }
}

struct WorkspaceMenuDivider: View {
    var body: some View {
        Hairline().padding(.vertical, 3).padding(.horizontal, 6)
    }
}

/// One checkpoint on one line: number, name, how it was taken and when.
struct WorkspaceCheckpointLine: View {
    let row: CheckpointRow
    var selected: Bool = false
    var mark: String?
    var markTone: StatusBadge.Tone = .attention

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(selected ? palette.ink : palette.ink3)
                .accessibilityHidden(true)
            Text(verbatim: "#\(row.id)")
                .font(.ravineMono(.body, weight: .medium))
                .foregroundStyle(palette.ink)
            if let name = row.label, !name.isEmpty {
                Text(name)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Text(row.trigger.workspaceTitle)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
            Spacer(minLength: 8)
            if let mark {
                StatusBadge(text: mark, tone: markTone, mono: false)
            }
            Text(WorkspaceFormat.day(ns: row.createdAtNs))
                .font(.ravine(.small))
                .monospacedDigit()
                .foregroundStyle(palette.ink2)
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

/// Names and values in two aligned columns.
struct WorkspaceFactGrid: View {
    struct Row {
        let key: String
        let value: String
        var help: String? = nil
    }

    let items: [Row]

    init(rows: [(String, String)]) {
        self.items = rows.map { Row(key: $0.0, value: $0.1) }
    }

    init(items: [Row]) {
        self.items = items
    }

    @Environment(\.palette) private var palette

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.key)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                    if let help = row.help {
                        valueText(row.value).help(help)
                    } else {
                        valueText(row.value)
                    }
                }
            }
        }
    }

    private func valueText(_ value: String) -> some View {
        Text(value)
            .font(.ravineMono(.body))
            .foregroundStyle(palette.ink)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }
}

/// A record line as stored, pretty-printed and colored as JSON. The colored lines are made once
/// for each line and palette and kept, so a redraw of the view around it, such as a Copy button
/// turning to Copied, never parses or colors the JSON again.
struct WorkspaceRecordedJSON: View {
    let line: RecordLine
    var font: Font = .ravineMono(.body)

    @State private var cache = WorkspaceJSONCache()
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(cache.lines(of: line, palette: palette).enumerated()), id: \.offset) { _, text in
                Text(text)
                    .font(font)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The colored lines of the last record line shown. A class, so that filling it while the body
/// is read changes no state of the view.
final class WorkspaceJSONCache {
    private var raw: String?
    private var palette: Palette?
    private var rendered: [AttributedString] = []

    @MainActor
    func lines(of line: RecordLine, palette: Palette) -> [AttributedString] {
        if raw != line.raw || self.palette != palette {
            rendered = WorkspaceRecordText.prettyLines(line).map { CodeSyntax.render($0, language: .json, palette: palette) }
            raw = line.raw
            self.palette = palette
        }
        return rendered
    }
}

// MARK: - Words

extension CheckpointTrigger {
    var workspaceTitle: String {
        switch self {
        case .asked: "Asked"
        case .scheduled: "Scheduled"
        case .beforeRestore: "Before restore"
        case .beforeDrop: "Before drop"
        }
    }
}

extension ReceiptFactKind {
    var workspaceTitle: String {
        switch self {
        case .modelCall: "Model"
        case .toolCall: "Tool"
        case .fileChange: "File"
        case .hostReached: "Host"
        case .gap: "Gap"
        }
    }
}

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
