import AppKit
import SwiftUI

// MARK: - Checkpoint Spine (36pt Machined Instrument)

/// The 36pt machined checkpoint spine spanning the workspace stage in both Live and Receipt modes.
/// Height is strictly constant so the track never shifts under the cursor on mode switch or drag.
public struct CheckpointSpineView: View {
    private let computerId: UInt64
    private let store: StudioStore
    private let coordinator: PresentationCoordinator

    @State private var viewport = SpineViewportState()
    @Environment(\.palette) private var palette

    public init(computerId: UInt64, store: StudioStore, coordinator: PresentationCoordinator) {
        self.computerId = computerId
        self.store = store
        self.coordinator = coordinator
    }

    public var body: some View {
        Group {
            if let peer = store.computer(computerId) {
                spineBand(for: peer)
            } else {
                Color.clear
                    .frame(height: StudioMetrics.spineHeight)
            }
        }
    }

    private func spineBand(for peer: PeerComputer) -> some View {
        let scope = store.scope(of: computerId)
        let isReceipt = !scope.isLive
        let allCheckpoints = store.checkpoints(of: computerId)
        let mainNodes = allCheckpoints.filter { !$0.isEarlierBranch }
        let branchNodes = allCheckpoints.filter { $0.isEarlierBranch }
        let isBusy = store.busyComputerIds.contains(computerId) || peer.state.isTransitional || !store.connection.isLive

        return VStack(spacing: Space.none) {
            Hairline()

            HStack(spacing: Space.sm) {
                if let parentCp = peer.parentCheckpoint {
                    forkOriginControl(peer: peer, parentCp: parentCp, scope: scope, mainNodes: mainNodes)
                }

                SpineTrackRepresentable(
                    computerId: computerId,
                    peer: peer,
                    scope: scope,
                    mainNodes: mainNodes,
                    branchNodes: branchNodes,
                    zoomScale: coordinator.spineZoomScale,
                    isBusy: store.busyComputerIds.contains(computerId),
                    isConnectionLive: store.connection.isLive,
                    isStageInteractive: coordinator.isStageInteractive,
                    palette: palette,
                    viewport: viewport,
                    onZoomChange: { newZoom in
                        coordinator.spineZoomScale = newZoom
                    },
                    onSelectSpan: { span in
                        store.openReceipt(computer: computerId, span: span)
                    },
                    onReturnToLive: {
                        store.returnToLive(computer: computerId)
                    },
                    onRegisterDragCancel: { cancel in
                        coordinator.activeDragCancel = cancel
                    }
                )
                .overlay {
                    RightClickMenuOverlay(
                        items: { point in
                            contextMenuItems(
                                at: point,
                                peer: peer,
                                scope: scope,
                                mainNodes: mainNodes,
                                branchNodes: branchNodes,
                                isMutatingBlocked: isBusy
                            )
                        },
                        onOpenChange: { point in
                            if let point {
                                let geometry = currentGeometry(
                                    mainNodes: mainNodes,
                                    branchNodes: branchNodes,
                                    parentCheckpoint: peer.parentCheckpoint
                                )
                                viewport.contextMenuNodeId = geometry.hitNode(at: point, radius: 14)?.id
                            } else {
                                viewport.contextMenuNodeId = nil
                            }
                            viewport.requestRedraw?()
                        }
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                trailingCluster(peer: peer, scope: scope, hasCheckpoints: !allCheckpoints.isEmpty)
            }
            .padding(.horizontal, Space.md)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Hairline()
        }
        .frame(height: StudioMetrics.spineHeight)
        .background(isReceipt ? palette.receiptChrome : palette.plane)
        .studioAnimation(.move, value: isReceipt)
    }

    // MARK: - Fork Origin Anchor

    private func forkOriginControl(
        peer: PeerComputer,
        parentCp: UInt64,
        scope: ComputerScope,
        mainNodes: [CheckpointNode]
    ) -> some View {
        let parentName = peer.parentComputer.map { store.computerName($0) }
        return SiloButton(
            title: "#\(parentCp)",
            symbol: "arrow.triangle.branch",
            role: .ghost,
            size: .compact
        ) {
            switch scope {
            case .receipt(let span):
                StudioHaptics.alignment()
                store.openReceipt(computer: computerId, span: ReceiptSpan(from: parentCp, to: span.to))
            case .live:
                if let parentId = peer.parentComputer, store.computer(parentId) != nil {
                    store.selectComputer(parentId)
                } else if let latest = mainNodes.last {
                    StudioHaptics.alignment()
                    store.openReceipt(computer: computerId, span: ReceiptSpan(from: parentCp, to: latest.id))
                }
            }
        }
        .help(parentName.map { "Forked from \($0) #\(parentCp)" } ?? "Forked from #\(parentCp)")
        .studioContextMenu {
            var items: [StudioMenuItem] = []
            if case .receipt(let span) = scope {
                items.append(.action(
                    title: "Set #\(parentCp) as Start",
                    symbol: "arrow.left.to.line",
                    disabled: span.from == parentCp
                ) {
                    StudioHaptics.alignment()
                    store.openReceipt(computer: computerId, span: ReceiptSpan(from: parentCp, to: span.to))
                })
            } else if let latest = mainNodes.last {
                items.append(.action(
                    title: "Open receipt #\(parentCp) → #\(latest.id)",
                    symbol: "arrow.left.and.right"
                ) {
                    StudioHaptics.alignment()
                    store.openReceipt(computer: computerId, span: ReceiptSpan(from: parentCp, to: latest.id))
                })
            }
            if let parentId = peer.parentComputer, let parent = store.computer(parentId) {
                items.append(.action(
                    title: "Open \(parent.name)",
                    symbol: "arrow.up.left"
                ) {
                    store.selectComputer(parentId)
                })
            }
            return items
        }
    }

    // MARK: - Trailing Spine Cluster

    private func trailingCluster(peer: PeerComputer, scope: ComputerScope, hasCheckpoints: Bool) -> some View {
        HStack(spacing: Space.sm) {
            if !hasCheckpoints && scope.isLive {
                SiloButton(
                    title: "Save",
                    role: .ghost,
                    size: .compact,
                    isBusy: store.busyComputerIds.contains(computerId)
                ) {
                    Task { _ = await store.saveCheckpoint(computer: computerId) }
                }
                .disabled(!store.connection.isLive || peer.state.isTransitional)
                .help("Save checkpoint")
            }

            if !scope.isLive {
                SiloButton(
                    title: store.receiptFactCountText(for: computerId),
                    role: .ghost,
                    size: .compact
                ) {
                    store.selectLens(.record, computer: computerId)
                    store.selectedRecordIdByComputer[computerId] = nil
                    if !coordinator.recordInspectorVisible {
                        coordinator.toggleRecordInspector()
                    }
                }
                .help("Show span summary")
            }

            SpanStatusControl(
                peer: peer,
                scope: scope,
                store: store
            )
        }
        .fixedSize()
    }

    // MARK: - Tick Right-Click Native NSMenu

    private func currentGeometry(
        mainNodes: [CheckpointNode],
        branchNodes: [CheckpointNode],
        parentCheckpoint: UInt64?
    ) -> SpineGeometry {
        SpineGeometry(
            width: viewport.width,
            height: StudioMetrics.spineHeight,
            mainNodes: mainNodes,
            branchNodes: branchNodes,
            parentCheckpoint: parentCheckpoint,
            zoomScale: coordinator.spineZoomScale,
            scrollOffset: viewport.scrollOffset
        )
    }

    private func contextMenuItems(
        at point: CGPoint,
        peer: PeerComputer,
        scope: ComputerScope,
        mainNodes: [CheckpointNode],
        branchNodes: [CheckpointNode],
        isMutatingBlocked: Bool
    ) -> [StudioMenuItem] {
        let geometry = currentGeometry(
            mainNodes: mainNodes,
            branchNodes: branchNodes,
            parentCheckpoint: peer.parentCheckpoint
        )

        guard let node = geometry.hitNode(at: point, radius: 14) else {
            var emptyItems: [StudioMenuItem] = []
            if scope.isLive {
                emptyItems.append(.action(
                    title: "Save checkpoint",
                    symbol: "smallcircle.filled.circle",
                    shortcut: "⌘S",
                    disabled: isMutatingBlocked
                ) {
                    Task { _ = await store.saveCheckpoint(computer: computerId) }
                })
            } else {
                emptyItems.append(.action(
                    title: "Return to Live",
                    symbol: "dot.radiowaves.left.and.right",
                    shortcut: "⌘L"
                ) {
                    store.returnToLive(computer: computerId)
                })
            }
            if coordinator.spineZoomScale > 1.01 {
                emptyItems.append(.separator)
                emptyItems.append(.action(
                    title: "Reset spine zoom",
                    symbol: "arrow.up.left.and.arrow.down.right",
                    shortcut: "⌘0"
                ) {
                    coordinator.spineZoomScale = 1.0
                    viewport.hasInitializedScroll = false
                    viewport.requestRedraw?()
                })
            }
            return emptyItems
        }

        var items: [StudioMenuItem] = []

        if let name = node.name {
            items.append(.header("#\(node.id) · \(name)"))
        } else if node.isEarlierBranch {
            items.append(.header("#\(node.id) · Earlier branch"))
        }

        items.append(.action(
            title: "Open receipt #\(node.id)",
            symbol: "doc.text"
        ) {
            StudioHaptics.alignment()
            store.openReceipt(computer: computerId, span: ReceiptSpan(endingAt: node.id))
        })

        switch scope {
        case .live:
            if let latest = mainNodes.last, !node.isEarlierBranch, latest.id != node.id {
                items.append(.action(
                    title: "Open receipt #\(node.id) → #\(latest.id)",
                    symbol: "arrow.left.and.right"
                ) {
                    StudioHaptics.alignment()
                    store.openReceipt(computer: computerId, span: ReceiptSpan(from: node.id, to: latest.id))
                })
            }

        case .receipt(let span):
            let toIdx = mainNodes.firstIndex { $0.id == span.to }
            let nodeIdx = mainNodes.firstIndex { $0.id == node.id }
            let canSetStart: Bool = {
                guard !node.isEarlierBranch, let toIdx, let nodeIdx else { return false }
                return nodeIdx < toIdx
            }()
            let fromIdx = span.from.flatMap { f in mainNodes.firstIndex { $0.id == f } }
            let canSetEnd: Bool = {
                guard node.id != span.to else { return false }
                if node.isEarlierBranch { return span.from == nil }
                guard let nodeIdx else { return false }
                if let fromIdx { return nodeIdx > fromIdx }
                return true
            }()

            items.append(.action(
                title: "Set as Start",
                symbol: "arrow.left.to.line",
                disabled: !canSetStart
            ) {
                StudioHaptics.alignment()
                store.openReceipt(computer: computerId, span: ReceiptSpan(from: node.id, to: span.to))
            })
            items.append(.action(
                title: "Set as End",
                symbol: "arrow.right.to.line",
                disabled: !canSetEnd
            ) {
                StudioHaptics.alignment()
                let nextSpan = span.from.map { ReceiptSpan(from: $0, to: node.id) } ?? ReceiptSpan(endingAt: node.id)
                store.openReceipt(computer: computerId, span: nextSpan)
            })
        }

        items.append(.separator)

        items.append(.action(
            title: "Fork from #\(node.id)…",
            symbol: "arrow.triangle.branch",
            disabled: isMutatingBlocked
        ) {
            coordinator.openDialog(.forkComputer(sourceId: computerId, initialCheckpoint: node.id))
        })

        items.append(.action(
            title: "Restore \(peer.name) to #\(node.id)…",
            symbol: "arrow.counterclockwise",
            destructive: true,
            disabled: isMutatingBlocked
        ) {
            coordinator.requestDestructive(
                .restoreCheckpoint(computerId: computerId, computerName: peer.name, checkpoint: node.id),
                store: store
            )
        })

        if !scope.isLive {
            items.append(.separator)
            items.append(.action(
                title: "Return to Live",
                symbol: "dot.radiowaves.left.and.right",
                shortcut: "⌘L"
            ) {
                store.returnToLive(computer: computerId)
            })
        }

        return items
    }
}

// MARK: - Span Status Control (Strict Severity Precedence; Absent When Clean)

private struct SpanStatusControl: View {
    let peer: PeerComputer
    let scope: ComputerScope
    let store: StudioStore

    @Environment(\.palette) private var palette

    private enum SeverityState {
        case integrityFailed(firstBadLine: UInt64)
        case staleError(message: String)
        case gapOrUnreadable(gaps: Int, unreadable: Int)
        case partial(truncated: Bool, omittedFacts: Int)
    }

    private var isVerifying: Bool { store.verifyingComputerIds.contains(peer.id) }

    private var severity: SeverityState? {
        // 1. Record integrity failed (crimson)
        if case .failed(let firstBadLine) = peer.verifyResult {
            return .integrityFailed(firstBadLine: firstBadLine)
        }
        // 2. Stale / error (crimson)
        if let err = store.recordStaleError[peer.id], !err.isEmpty {
            return .staleError(message: err)
        }
        // 3. Record gap (amber — strictly allowlisted) or unreadable line (neutral)
        let scoped = store.scopedRecords(for: peer.id)
        let gapCount = scoped.filter { $0.kind == .gap }.count
        let unreadableCount = scoped.filter { $0.kind == .unreadable }.count
        if gapCount > 0 || unreadableCount > 0 {
            return .gapOrUnreadable(gaps: gapCount, unreadable: unreadableCount)
        }
        // 4. Truncated / partial (neutral)
        let isTruncated = store.recordTruncated.contains(peer.id)
        let omitted = scope.isLive ? 0 : (store.receiptOmittedFacts[peer.id] ?? 0)
        if isTruncated || omitted > 0 {
            return .partial(truncated: isTruncated, omittedFacts: omitted)
        }
        // Clean span: absent (Verify record lives in the header … menu and RecordInspector).
        return nil
    }

    @ViewBuilder
    var body: some View {
        if let current = severity {
            SiloMenuButton(
                title: accessibilityTitle(for: current),
                chrome: .ghost,
                compact: true,
                alignment: .trailing,
                items: { menuItems(for: current) }
            ) {
                triggerContent(for: current)
            }
        } else if isVerifying {
            verifyingInline
        }
    }

    @ViewBuilder
    private func triggerContent(for state: SeverityState) -> some View {
        switch state {
        case .integrityFailed:
            SiloBadge(text: "Integrity failed", tone: .alert, mono: false)

        case .staleError:
            SiloBadge(text: "Read error", tone: .alert, mono: false)

        case .gapOrUnreadable(let gaps, let unreadable):
            let text: String = {
                if gaps > 0 && unreadable > 0 {
                    return "\(gaps) \(gaps == 1 ? "gap" : "gaps") · \(unreadable) unreadable"
                }
                if gaps > 0 {
                    return gaps == 1 ? "1 gap" : "\(gaps) gaps"
                }
                return unreadable == 1 ? "1 unreadable" : "\(unreadable) unreadable"
            }()
            SiloBadge(text: text, tone: gaps > 0 ? .attention : .neutral, mono: false)

        case .partial:
            if isVerifying {
                verifyingInline
            } else {
                SiloBadge(text: "Partial", tone: .neutral, mono: false)
            }
        }
    }

    private var verifyingInline: some View {
        HStack(spacing: Space.xs) {
            EngineBusyMark(connected: store.connection.isConnected, size: 11, color: palette.ink2)
            Text("Verifying")
                .studioFont(.meta, weight: .medium)
                .foregroundStyle(palette.ink2)
        }
    }

    private func accessibilityTitle(for state: SeverityState) -> String {
        switch state {
        case .integrityFailed:
            "Record integrity failed"
        case .staleError:
            "Record read error"
        case .gapOrUnreadable(let gaps, let unreadable):
            if gaps > 0 && unreadable > 0 {
                "Gaps and unreadable lines"
            } else if gaps > 0 {
                "Gaps in the record"
            } else {
                "Unreadable lines"
            }
        case .partial:
            "Partial record"
        }
    }

    private func menuItems(for state: SeverityState) -> [StudioMenuItem] {
        switch state {
        case .integrityFailed(let firstBadLine):
            return [
                .header("Record integrity failed"),
                .action(title: "Mismatch at line #\(firstBadLine)", disabled: true) {},
                .separator,
                .action(title: "Jump to line #\(firstBadLine)", symbol: "arrow.right.to.line") {
                    jumpToSequence(firstBadLine)
                },
                .action(
                    title: "Verify again",
                    symbol: "checkmark.shield",
                    disabled: isVerifying
                ) {
                    Task { await store.verifyRecord(computer: peer.id) }
                },
            ]

        case .staleError(let message):
            return [
                .header("Record read error"),
                .action(title: message, disabled: true) {},
                .separator,
                .action(
                    title: "Verify record",
                    symbol: "checkmark.shield",
                    disabled: isVerifying
                ) {
                    Task { await store.verifyRecord(computer: peer.id) }
                },
            ]

        case .gapOrUnreadable(let gaps, let unreadable):
            var items: [StudioMenuItem] = [.header("Span status")]
            if gaps > 0 {
                items.append(.action(
                    title: gaps == 1 ? "1 gap in the record" : "\(gaps) gaps in the record",
                    disabled: true
                ) {})
            }
            if unreadable > 0 {
                items.append(.action(
                    title: unreadable == 1 ? "1 line this app cannot read" : "\(unreadable) lines this app cannot read",
                    disabled: true
                ) {})
            }
            items.append(.separator)
            items.append(.action(
                title: gaps > 0 ? "Jump to next gap" : "Jump to next unreadable line",
                symbol: "arrow.down.to.line",
                shortcut: "⌘G"
            ) {
                store.jumpToNextGap(computer: peer.id, forward: true)
            })
            items.append(.action(
                title: "Verify record",
                symbol: "checkmark.shield",
                disabled: isVerifying
            ) {
                Task { await store.verifyRecord(computer: peer.id) }
            })
            return items

        case .partial(let truncated, let omittedFacts):
            var items: [StudioMenuItem] = [.header("Showing a slice of the record")]
            if truncated {
                items.append(.action(title: "Keeping newest lines in memory", disabled: true) {})
            }
            if omittedFacts > 0 {
                let omittedText = omittedFacts.formatted(.number.locale(Locale(identifier: "en_US_POSIX")))
                items.append(.action(
                    title: "\(omittedText) older facts outside this slice",
                    disabled: true
                ) {})
            }
            items.append(.separator)
            items.append(.action(
                title: "Verify record",
                symbol: "checkmark.shield",
                disabled: isVerifying
            ) {
                Task { await store.verifyRecord(computer: peer.id) }
            })
            return items
        }
    }

    private func jumpToSequence(_ seq: UInt64) {
        store.selectLens(.record, computer: peer.id)
        if let match = store.scopedRecords(for: peer.id).first(where: { $0.hasRecordedLineNumber && $0.seq == seq }) {
            store.selectedRecordIdByComputer[peer.id] = match.id
            store.scrollToRecordTrigger += 1
        } else {
            store.pushToast(.info, "Line #\(seq) is outside the currently loaded span.")
        }
    }
}

// MARK: - Shared Spine Layout Geometry

@MainActor
private final class SpineViewportState {
    var scrollOffset: CGFloat = 0
    var width: CGFloat = 480
    var hasInitializedScroll: Bool = false
    var contextMenuNodeId: UInt64?
    var requestRedraw: (@MainActor () -> Void)?
}

private struct SpineGeometry {
    struct PlacedNode {
        let node: CheckpointNode
        let slotIndex: Int?
        let point: CGPoint
        let parentPoint: CGPoint?
    }

    static let caliperOutset: CGFloat = 6
    static let caliperHalfHeight: CGFloat = 6.5

    let width: CGFloat
    let height: CGFloat
    let mainNodes: [CheckpointNode]
    let branchNodes: [CheckpointNode]
    let parentCheckpoint: UInt64?
    let zoomScale: CGFloat
    let scrollOffset: CGFloat

    let railY: CGFloat = 23
    let spurY: CGFloat = 10
    let leftPad: CGFloat = 14
    let rightPad: CGFloat = 54

    var usableWidth: CGFloat { max(width - leftPad - rightPad, 64) }

    var contentSpanWidth: CGFloat {
        let minStep: CGFloat = 44 * max(1.0, zoomScale)
        let slots = max(mainNodes.count + 2, 2)
        return max(usableWidth, CGFloat(slots) * minStep)
    }

    var maxScroll: CGFloat { max(0, contentSpanWidth - usableWidth) }
    var clampedScroll: CGFloat { min(max(scrollOffset, 0), maxScroll) }

    var originX: CGFloat { leftPad - clampedScroll }
    var nowX: CGFloat { leftPad + contentSpanWidth - clampedScroll }

    var averageStep: CGFloat {
        guard mainNodes.count > 1 else { return max((nowX - originX) * 0.4, 36) }
        let first = placedMainNodes.first?.point.x ?? originX
        let last = placedMainNodes.last?.point.x ?? nowX
        return max((last - first) / CGFloat(mainNodes.count - 1), 24)
    }

    var placedMainNodes: [PlacedNode] {
        guard !mainNodes.isEmpty else { return [] }
        let span = nowX - originX
        if mainNodes.count == 1 {
            let x = originX + span * 0.54
            return [PlacedNode(node: mainNodes[0], slotIndex: 1, point: CGPoint(x: x, y: railY), parentPoint: nil)]
        }
        let cpStart = originX + min(42, span * 0.14)
        let cpEnd = nowX - min(62, span * 0.18)
        let range = max(cpEnd - cpStart, 1)
        return mainNodes.enumerated().map { idx, node in
            let t = CGFloat(idx) / CGFloat(mainNodes.count - 1)
            let x = cpStart + t * range
            return PlacedNode(node: node, slotIndex: idx + 1, point: CGPoint(x: x, y: railY), parentPoint: nil)
        }
    }

    var placedBranchNodes: [PlacedNode] {
        guard !branchNodes.isEmpty else { return [] }
        let mains = placedMainNodes
        let step = averageStep
        return branchNodes.map { branch in
            let parentAnchor: CGPoint = {
                if let pid = branch.parentId, let found = mains.first(where: { $0.node.id == pid }) {
                    return found.point
                }
                if let prior = mains.last(where: { $0.node.createdAt <= branch.createdAt }) {
                    return prior.point
                }
                return CGPoint(x: originX, y: railY)
            }()
            let offset = min(30, max(20, step * 0.42))
            let spurX = min(parentAnchor.x + offset, nowX - 24)
            return PlacedNode(
                node: branch,
                slotIndex: nil,
                point: CGPoint(x: spurX, y: spurY),
                parentPoint: parentAnchor
            )
        }
    }

    func xForSlot(_ slotIndex: Int) -> CGFloat {
        if slotIndex <= 0 { return originX }
        let idx = slotIndex - 1
        let mains = placedMainNodes
        guard mains.indices.contains(idx) else { return mains.last?.point.x ?? originX }
        return mains[idx].point.x
    }

    func slotIndex(for checkpointId: UInt64?) -> Int {
        guard let checkpointId else { return 0 }
        if checkpointId == parentCheckpoint { return 0 }
        if let idx = mainNodes.firstIndex(where: { $0.id == checkpointId }) {
            return idx + 1
        }
        return 0
    }

    func nearestSlotIndex(to x: CGFloat) -> Int {
        var bestSlot = 0
        var bestDist = abs(x - originX)
        for placed in placedMainNodes {
            let d = abs(x - placed.point.x)
            if d < bestDist, let slot = placed.slotIndex {
                bestDist = d
                bestSlot = slot
            }
        }
        return bestSlot
    }

    func receiptSpan(between slotA: Int, and slotB: Int) -> ReceiptSpan? {
        guard !mainNodes.isEmpty else { return nil }
        let lo = min(slotA, slotB)
        let hi = max(slotA, slotB)
        guard hi >= 1, hi <= mainNodes.count else { return nil }
        let toId = mainNodes[hi - 1].id
        if lo == 0 {
            if let parentCheckpoint {
                return ReceiptSpan(from: parentCheckpoint, to: toId)
            }
            return ReceiptSpan(endingAt: toId)
        }
        if lo == hi {
            return ReceiptSpan(endingAt: toId)
        }
        return ReceiptSpan(from: mainNodes[lo - 1].id, to: toId)
    }

    func boundsForSpan(_ span: ReceiptSpan) -> (leftX: CGFloat, rightX: CGFloat, isBranchTarget: Bool, branchPoint: CGPoint?)? {
        if let branch = placedBranchNodes.first(where: { $0.node.id == span.to }) {
            let leftX: CGFloat
            if let from = span.from, from != parentCheckpoint,
               let mainFrom = placedMainNodes.first(where: { $0.node.id == from }) {
                leftX = mainFrom.point.x
            } else {
                leftX = originX
            }
            return (leftX, branch.parentPoint?.x ?? branch.point.x, true, branch.point)
        }

        guard let rightPlaced = placedMainNodes.first(where: { $0.node.id == span.to }) else {
            return nil
        }
        let leftX: CGFloat
        if let from = span.from {
            if from == parentCheckpoint {
                leftX = originX
            } else if let leftPlaced = placedMainNodes.first(where: { $0.node.id == from }) {
                leftX = leftPlaced.point.x
            } else {
                leftX = originX
            }
        } else {
            leftX = originX
        }
        return (min(leftX, rightPlaced.point.x), max(leftX, rightPlaced.point.x), false, nil)
    }

    func isNodeInSpan(_ node: CheckpointNode, span: ReceiptSpan) -> Bool {
        if node.id == span.to { return true }
        if node.isEarlierBranch { return false }
        if let from = span.from, node.id == from { return true }
        guard let nodeIdx = mainNodes.firstIndex(where: { $0.id == node.id }) else { return false }
        if let toIdx = mainNodes.firstIndex(where: { $0.id == span.to }) {
            if let from = span.from, let fromIdx = mainNodes.firstIndex(where: { $0.id == from }) {
                return nodeIdx >= fromIdx && nodeIdx <= toIdx
            }
            return nodeIdx <= toIdx
        }
        // If span ends on an earlier branch, highlight main nodes up to its parent.
        if let branch = branchNodes.first(where: { $0.id == span.to }),
           let pid = branch.parentId,
           let parentIdx = mainNodes.firstIndex(where: { $0.id == pid }) {
            return nodeIdx <= parentIdx
        }
        return false
    }

    func hitNode(at point: CGPoint, radius: CGFloat = 12) -> CheckpointNode? {
        for placed in placedBranchNodes {
            if hypot(point.x - placed.point.x, point.y - placed.point.y) <= radius {
                return placed.node
            }
        }
        var closest: (CheckpointNode, CGFloat)?
        for placed in placedMainNodes {
            let d = hypot(point.x - placed.point.x, point.y - placed.point.y)
            if d <= radius {
                if closest == nil || d < closest!.1 {
                    closest = (placed.node, d)
                }
            }
        }
        return closest?.0
    }

    func hitsNow(at point: CGPoint) -> Bool {
        point.x >= nowX - 10 && point.x <= nowX + 46 && abs(point.y - railY) <= 14
    }
}

// MARK: - AppKit 120fps Direct-Manipulation Spine Track

private struct SpineTrackRepresentable: NSViewRepresentable {
    let computerId: UInt64
    let peer: PeerComputer
    let scope: ComputerScope
    let mainNodes: [CheckpointNode]
    let branchNodes: [CheckpointNode]
    let zoomScale: CGFloat
    let isBusy: Bool
    let isConnectionLive: Bool
    let isStageInteractive: Bool
    let palette: StudioPalette
    let viewport: SpineViewportState
    let onZoomChange: @MainActor (CGFloat) -> Void
    let onSelectSpan: @MainActor (ReceiptSpan) -> Void
    let onReturnToLive: @MainActor () -> Void
    let onRegisterDragCancel: @MainActor ((() -> Void)?) -> Void

    func makeNSView(context: Context) -> SpineTrackNSView {
        let view = SpineTrackNSView()
        apply(to: view)
        return view
    }

    func updateNSView(_ view: SpineTrackNSView, context: Context) {
        apply(to: view)
    }

    static func dismantleNSView(_ view: SpineTrackNSView, coordinator: ()) {
        view.resetTransientState()
        NSCursor.arrow.set()
    }

    private func apply(to view: SpineTrackNSView) {
        let computerChanged = view.computerId != computerId
        let scopeChanged = view.scope != scope
        let nodesChanged = view.mainNodes.count != mainNodes.count
        let zoomChanged = abs(view.zoomScale - zoomScale) > 0.001
        let interactivityDropped = view.isStageInteractive && !isStageInteractive

        view.computerId = computerId
        view.peer = peer
        view.scope = scope
        view.mainNodes = mainNodes
        view.branchNodes = branchNodes
        view.zoomScale = zoomScale
        view.isBusy = isBusy
        view.isConnectionLive = isConnectionLive
        view.isStageInteractive = isStageInteractive
        view.palette = palette
        view.viewport = viewport
        view.onZoomChange = onZoomChange
        view.onSelectSpan = onSelectSpan
        view.onReturnToLive = onReturnToLive
        view.onRegisterDragCancel = onRegisterDragCancel
        viewport.requestRedraw = { [weak view] in view?.needsDisplay = true }

        if computerChanged {
            viewport.hasInitializedScroll = false
            view.resetTransientState()
            NSCursor.arrow.set()
        } else if interactivityDropped {
            view.handleStageBecameNonInteractive()
        }

        if !viewport.hasInitializedScroll {
            view.alignScrollIfReady(preferMaxScroll: true)
        } else if scopeChanged && !view.isDragging {
            view.ensureActiveScopeVisible()
        } else if nodesChanged || zoomChanged {
            view.clampScrollOffset()
        }

        view.updateAccessibility()
        view.needsDisplay = true
    }
}

private final class SpineTrackNSView: NSView {
    private enum DragSession {
        case sweep(anchorSlot: Int, startPoint: CGPoint, hasDragged: Bool)
        case trim(fixedSlot: Int, startPoint: CGPoint)
        case slide(initialFromSlot: Int, initialToSlot: Int, startPoint: CGPoint, lastDelta: Int)
        case clickNow
        case clickBranch(UInt64)
    }

    private enum HoverTarget: Equatable {
        case none
        case node(UInt64)
        case leftHandle
        case rightHandle
        case spanBody
        case nowHead
    }

    var computerId: UInt64 = 0
    var peer: PeerComputer?
    var scope: ComputerScope = .live
    var mainNodes: [CheckpointNode] = []
    var branchNodes: [CheckpointNode] = []
    var zoomScale: CGFloat = 1.0
    var isBusy: Bool = false
    var isConnectionLive: Bool = true
    var isStageInteractive: Bool = true
    var palette: StudioPalette = StudioPalette(scheme: .dark)
    var viewport: SpineViewportState?

    var onZoomChange: (@MainActor (CGFloat) -> Void)?
    var onSelectSpan: (@MainActor (ReceiptSpan) -> Void)?
    var onReturnToLive: (@MainActor () -> Void)?
    var onRegisterDragCancel: (@MainActor ((() -> Void)?) -> Void)?

    var isDragging: Bool { dragSession != nil }

    private var dragSession: DragSession?
    private var dragPreviewSpan: ReceiptSpan?
    private var verticallyCancelled = false
    private var cancelledByEscape = false
    private var hoverTarget: HoverTarget = .none
    private var trackingArea: NSTrackingArea?

    private static let verticalCancelThreshold: CGFloat = 36

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            resetTransientState()
            NSCursor.arrow.set()
        }
    }

    override func layout() {
        super.layout()
        let widthChanged = abs((viewport?.width ?? 0) - bounds.width) > 0.5
        viewport?.width = bounds.width
        if bounds.width > 20 {
            if viewport?.hasInitializedScroll == false {
                alignScrollIfReady(preferMaxScroll: true)
            } else if widthChanged {
                clampScrollOffset()
            }
        }
    }

    func alignScrollIfReady(preferMaxScroll: Bool) {
        guard bounds.width > 20, let viewport else { return }
        viewport.width = bounds.width
        viewport.hasInitializedScroll = true
        let baseGeo = geometry(scrollOffset: 0)
        let maxScroll = baseGeo.maxScroll
        guard maxScroll > 0 else {
            viewport.scrollOffset = 0
            return
        }
        if preferMaxScroll {
            viewport.scrollOffset = maxScroll
        } else {
            viewport.scrollOffset = min(max(viewport.scrollOffset, 0), maxScroll)
        }
        if case .receipt = scope {
            ensureActiveScopeVisible()
        }
        needsDisplay = true
    }

    func ensureActiveScopeVisible() {
        guard bounds.width > 20, let viewport else { return }
        viewport.width = bounds.width
        let baseGeo = geometry(scrollOffset: viewport.scrollOffset)
        let maxScroll = baseGeo.maxScroll
        guard maxScroll > 0 else {
            viewport.scrollOffset = 0
            return
        }
        switch scope {
        case .live:
            viewport.scrollOffset = maxScroll
        case .receipt(let span):
            var candidate = baseGeo.clampedScroll
            let geo = geometry(scrollOffset: candidate)
            if let spanBounds = geo.boundsForSpan(span) {
                let spanLeft = spanBounds.leftX - SpineGeometry.caliperOutset - 8
                let spanRight = (spanBounds.branchPoint?.x ?? spanBounds.rightX) + SpineGeometry.caliperOutset + 8
                let visibleMin: CGFloat = 4
                let visibleMax = bounds.width - 4
                if spanRight > visibleMax {
                    candidate += (spanRight - visibleMax)
                } else if spanLeft < visibleMin {
                    let shiftLeft = visibleMin - spanLeft
                    candidate -= shiftLeft
                    // Keep the span's end (`span.to`) inside the viewport if the span is wider than the track.
                    let afterRight = spanRight + shiftLeft
                    if afterRight > visibleMax {
                        candidate += (afterRight - visibleMax)
                    }
                }
            }
            viewport.scrollOffset = min(max(candidate, 0), maxScroll)
        }
        needsDisplay = true
    }

    func clampScrollOffset() {
        guard bounds.width > 20, let viewport else { return }
        viewport.width = bounds.width
        let maxScroll = geometry(scrollOffset: viewport.scrollOffset).maxScroll
        viewport.scrollOffset = min(max(viewport.scrollOffset, 0), maxScroll)
        if case .receipt = scope, !isDragging {
            ensureActiveScopeVisible()
        }
    }

    func handleStageBecameNonInteractive() {
        if dragSession != nil || hoverTarget != .none {
            resetTransientState()
            NSCursor.arrow.set()
            needsDisplay = true
        }
    }

    private func clearHoverIfNeeded() {
        if hoverTarget != .none {
            hoverTarget = .none
            NSCursor.arrow.set()
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func resetTransientState() {
        dragSession = nil
        dragPreviewSpan = nil
        verticallyCancelled = false
        cancelledByEscape = false
        hoverTarget = .none
        onRegisterDragCancel?(nil)
    }

    func updateAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        let countText = mainNodes.count == 1 ? "1 checkpoint" : "\(mainNodes.count) checkpoints"
        switch effectiveScope {
        case .live:
            setAccessibilityLabel("Checkpoint spine, Live, \(countText)")
        case .receipt(let span):
            setAccessibilityLabel("Checkpoint spine, Receipt \(span.spanText), \(countText)")
        }
    }

    private var effectiveScope: ComputerScope {
        if let preview = dragPreviewSpan, !verticallyCancelled, !cancelledByEscape {
            return .receipt(preview)
        }
        return scope
    }

    private func geometry(scrollOffset: CGFloat? = nil) -> SpineGeometry {
        viewport?.width = bounds.width
        return SpineGeometry(
            width: bounds.width,
            height: bounds.height,
            mainNodes: mainNodes,
            branchNodes: branchNodes,
            parentCheckpoint: peer?.parentCheckpoint,
            zoomScale: zoomScale,
            scrollOffset: scrollOffset ?? viewport?.scrollOffset ?? 0
        )
    }

    // MARK: - Pointer Hover & Cursors

    override func mouseMoved(with event: NSEvent) {
        if dragSession != nil {
            resetTransientState()
            NSCursor.arrow.set()
            needsDisplay = true
        }
        guard isStageInteractive else {
            clearHoverIfNeeded()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        updateHover(at: point)
    }

    override func mouseExited(with event: NSEvent) {
        if dragSession == nil {
            hoverTarget = .none
            if isStageInteractive {
                NSCursor.arrow.set()
            }
            needsDisplay = true
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if dragSession != nil {
            resetTransientState()
            NSCursor.arrow.set()
            needsDisplay = true
        }
        super.rightMouseDown(with: event)
    }

    private func updateHover(at point: CGPoint) {
        guard isStageInteractive else {
            clearHoverIfNeeded()
            return
        }
        let geo = geometry()
        let next = hitHoverTarget(at: point, geo: geo)
        if next != hoverTarget {
            hoverTarget = next
            needsDisplay = true
        }
        applyCursor(for: next, dragging: dragSession != nil)
    }

    private func hitHoverTarget(at point: CGPoint, geo: SpineGeometry) -> HoverTarget {
        if case .receipt(let span) = effectiveScope {
            if geo.hitsNow(at: point) {
                return .nowHead
            }
            if let spanBounds = geo.boundsForSpan(span), !spanBounds.isBranchTarget {
                let caliperLeftX = spanBounds.leftX - SpineGeometry.caliperOutset
                let caliperRightX = spanBounds.rightX + SpineGeometry.caliperOutset
                if abs(point.x - caliperRightX) <= 8 { return .rightHandle }
                if abs(point.x - caliperLeftX) <= 8 { return .leftHandle }
                if let node = geo.hitNode(at: point, radius: 10) { return .node(node.id) }
                if point.x > caliperLeftX + 8 && point.x < caliperRightX - 8 && abs(point.y - geo.railY) <= 13 {
                    return .spanBody
                }
            }
        }
        if let node = geo.hitNode(at: point, radius: 12) {
            return .node(node.id)
        }
        return .none
    }

    private func applyCursor(for target: HoverTarget, dragging: Bool) {
        guard isStageInteractive else { return }
        switch target {
        case .leftHandle, .rightHandle:
            NSCursor.resizeLeftRight.set()
        case .spanBody:
            if dragging {
                NSCursor.closedHand.set()
            } else {
                NSCursor.openHand.set()
            }
        case .node, .nowHead:
            NSCursor.pointingHand.set()
        case .none:
            NSCursor.arrow.set()
        }
    }

    // MARK: - 1:1 Direct Manipulation (Click, Sweep, Trim + Auto-Swap, Slide, Vertical & Esc Cancel)

    override func mouseDown(with event: NSEvent) {
        guard isStageInteractive else { return }
        let point = convert(event.locationInWindow, from: nil)
        let geo = geometry()
        verticallyCancelled = false
        cancelledByEscape = false
        dragPreviewSpan = nil

        if case .receipt(let span) = scope {
            if geo.hitsNow(at: point) {
                dragSession = .clickNow
                needsDisplay = true
                return
            }

            if let spanBounds = geo.boundsForSpan(span), !spanBounds.isBranchTarget {
                let leftSlot = geo.slotIndex(for: span.from)
                let rightSlot = geo.slotIndex(for: span.to)
                let caliperLeftX = spanBounds.leftX - SpineGeometry.caliperOutset
                let caliperRightX = spanBounds.rightX + SpineGeometry.caliperOutset

                if abs(point.x - caliperRightX) <= 8 {
                    dragSession = .trim(fixedSlot: leftSlot, startPoint: point)
                    dragPreviewSpan = span
                    registerCancel()
                    NSCursor.resizeLeftRight.set()
                    needsDisplay = true
                    return
                }
                if abs(point.x - caliperLeftX) <= 8 {
                    dragSession = .trim(fixedSlot: rightSlot, startPoint: point)
                    dragPreviewSpan = span
                    registerCancel()
                    NSCursor.resizeLeftRight.set()
                    needsDisplay = true
                    return
                }
                if point.x > caliperLeftX + 8 && point.x < caliperRightX - 8 && abs(point.y - geo.railY) <= 13 {
                    // Check if user clicks without dragging on an interior tick vs sliding the span body.
                    dragSession = .slide(
                        initialFromSlot: leftSlot,
                        initialToSlot: rightSlot,
                        startPoint: point,
                        lastDelta: 0
                    )
                    dragPreviewSpan = span
                    registerCancel()
                    NSCursor.closedHand.set()
                    needsDisplay = true
                    return
                }
            }
        }

        if let branch = geo.placedBranchNodes.first(where: { hypot(point.x - $0.point.x, point.y - $0.point.y) <= 12 }) {
            dragSession = .clickBranch(branch.node.id)
            needsDisplay = true
            return
        }

        guard !mainNodes.isEmpty else { return }
        let anchorSlot = geo.nearestSlotIndex(to: point.x)
        dragSession = .sweep(anchorSlot: anchorSlot, startPoint: point, hasDragged: false)
        registerCancel()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        if NSEvent.pressedMouseButtons & 1 == 0 {
            resetTransientState()
            NSCursor.arrow.set()
            needsDisplay = true
            return
        }
        guard !cancelledByEscape, let session = dragSession else { return }
        let point = convert(event.locationInWindow, from: nil)
        let geo = geometry()

        switch session {
        case .clickNow, .clickBranch:
            return

        case .sweep(let anchorSlot, let startPoint, let hasDragged):
            if checkVerticalCancel(point: point, startPoint: startPoint) { return }
            let movedEnough = hasDragged || abs(point.x - startPoint.x) >= 5
            guard movedEnough else { return }
            dragSession = .sweep(anchorSlot: anchorSlot, startPoint: startPoint, hasDragged: true)

            let currentSlot = geo.nearestSlotIndex(to: point.x)
            if let candidate = geo.receiptSpan(between: anchorSlot, and: currentSlot) {
                applyPreviewSpan(candidate)
            }

        case .trim(let fixedSlot, let startPoint):
            NSCursor.resizeLeftRight.set()
            if checkVerticalCancel(point: point, startPoint: startPoint) { return }
            let draggedSlot = geo.nearestSlotIndex(to: point.x)
            // Keep the previous valid preview when trimming directly onto the fixed endpoint
            // so the left caliper never jumps to origin.
            guard draggedSlot != fixedSlot else { return }
            if let candidate = geo.receiptSpan(between: fixedSlot, and: draggedSlot) {
                applyPreviewSpan(candidate)
            }

        case .slide(let initialFromSlot, let initialToSlot, let startPoint, let lastDelta):
            NSCursor.closedHand.set()
            if checkVerticalCancel(point: point, startPoint: startPoint) { return }
            let dx = point.x - startPoint.x
            guard abs(dx) >= 4 || lastDelta != 0 else { return }
            let rawDelta = Int((dx / max(geo.averageStep, 24)).rounded())
            let minDelta = -initialFromSlot
            let maxDelta = mainNodes.count - initialToSlot
            let clampedDelta = min(max(rawDelta, minDelta), maxDelta)
            if clampedDelta != lastDelta {
                dragSession = .slide(
                    initialFromSlot: initialFromSlot,
                    initialToSlot: initialToSlot,
                    startPoint: startPoint,
                    lastDelta: clampedDelta
                )
                let nextFrom = initialFromSlot + clampedDelta
                let nextTo = max(1, initialToSlot + clampedDelta)
                if let candidate = geo.receiptSpan(between: nextFrom, and: nextTo) {
                    applyPreviewSpan(candidate)
                }
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let geo = geometry()
        let session = dragSession
        let preview = dragPreviewSpan
        let wasCancelled = verticallyCancelled || cancelledByEscape

        dragSession = nil
        dragPreviewSpan = nil
        verticallyCancelled = false
        cancelledByEscape = false
        onRegisterDragCancel?(nil)

        defer {
            if isStageInteractive {
                updateHover(at: point)
            } else {
                clearHoverIfNeeded()
            }
            needsDisplay = true
        }

        guard !wasCancelled, let session else { return }

        switch session {
        case .clickNow:
            if geo.hitsNow(at: point) {
                StudioHaptics.alignment()
                onReturnToLive?()
            }

        case .clickBranch(let branchId):
            if geo.hitNode(at: point, radius: 14)?.id == branchId {
                StudioHaptics.alignment()
                onSelectSpan?(ReceiptSpan(endingAt: branchId))
            }

        case .sweep(_, let startPoint, let hasDragged):
            if hasDragged, let preview {
                onSelectSpan?(preview)
            } else if let clicked = geo.hitNode(at: startPoint, radius: 14) {
                StudioHaptics.alignment()
                onSelectSpan?(ReceiptSpan(endingAt: clicked.id))
            }

        case .trim:
            if let preview, scope.receiptSpan != preview {
                onSelectSpan?(preview)
            }

        case .slide(_, _, let startPoint, let lastDelta):
            if lastDelta != 0, let preview {
                onSelectSpan?(preview)
            } else if abs(point.x - startPoint.x) < 4, let clicked = geo.hitNode(at: startPoint, radius: 12) {
                StudioHaptics.alignment()
                onSelectSpan?(ReceiptSpan(endingAt: clicked.id))
            }
        }
    }

    private func registerCancel() {
        onRegisterDragCancel? { [weak self] in
            self?.cancelActiveDrag()
        }
    }

    private func cancelActiveDrag() {
        guard dragSession != nil else { return }
        cancelledByEscape = true
        dragPreviewSpan = nil
        StudioHaptics.levelChange()
        NSCursor.arrow.set()
        needsDisplay = true
    }

    private func checkVerticalCancel(point: CGPoint, startPoint: CGPoint) -> Bool {
        let exceeded = abs(point.y - startPoint.y) > Self.verticalCancelThreshold
        if exceeded != verticallyCancelled {
            verticallyCancelled = exceeded
            if exceeded {
                StudioHaptics.levelChange()
            }
            needsDisplay = true
        }
        return exceeded
    }

    private func applyPreviewSpan(_ candidate: ReceiptSpan) {
        if dragPreviewSpan != candidate {
            dragPreviewSpan = candidate
            StudioHaptics.alignment()
            needsDisplay = true
        }
    }

    // MARK: - Trackpad Pinch Zoom & Horizontal Scroll

    override func magnify(with event: NSEvent) {
        let next = min(max(zoomScale + event.magnification, 1.0), 4.0)
        if abs(next - zoomScale) > 0.005 {
            onZoomChange?(next)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let geo = geometry()
        guard geo.maxScroll > 0 else {
            super.scrollWheel(with: event)
            return
        }
        let rawDelta = abs(event.scrollingDeltaX) > 0.1 ? event.scrollingDeltaX : event.scrollingDeltaY
        let next = min(max(geo.clampedScroll - rawDelta, 0), geo.maxScroll)
        viewport?.scrollOffset = next
        needsDisplay = true
    }

    // MARK: - CoreGraphics Machined Hardware Drawing

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width > 20, bounds.height > 10 else { return }

        let geo = geometry()
        let activeScope = effectiveScope
        let activeSpan = activeScope.receiptSpan
        let isReceipt = activeSpan != nil

        // 1. Base track & Receipt span wash / rail
        if let span = activeSpan, let spanBounds = geo.boundsForSpan(span) {
            drawReceiptTrack(geo: geo, spanBounds: spanBounds)
        } else {
            drawLiveTrack(geo: geo)
        }

        // 2. Earlier-branch spurs (restored-past checkpoints stay inspectable)
        drawBranchSpurs(geo: geo, activeSpan: activeSpan)

        // 3. Main checkpoint ticks
        drawMainTicks(geo: geo, activeSpan: activeSpan)

        // 4. Caliper handles (drawn above ticks so edges read razor-sharp)
        if let span = activeSpan, let spanBounds = geo.boundsForSpan(span) {
            if spanBounds.isBranchTarget, let branchPt = spanBounds.branchPoint {
                drawBranchCalipers(geo: geo, leftX: spanBounds.leftX, branchPoint: branchPt)
            } else {
                drawCalipers(geo: geo, leftX: spanBounds.leftX, rightX: spanBounds.rightX)
            }
        }

        // 5. Now end-head
        drawNowHead(geo: geo, isReceipt: isReceipt)

        // 6. Quiet #N captions & hover readout pill (zero layout shift)
        drawCaptionsAndHover(geo: geo, activeSpan: activeSpan)
    }

    private func drawLiveTrack(geo: SpineGeometry) {
        // Subtle origin stop cap
        let originCap = NSBezierPath()
        originCap.move(to: NSPoint(x: geo.originX, y: geo.railY - 4))
        originCap.line(to: NSPoint(x: geo.originX, y: geo.railY + 4))
        originCap.lineWidth = 1.5
        originCap.lineCapStyle = .round
        palette.nsLineStrong.setStroke()
        originCap.stroke()

        // Continuous machined track rail
        let rail = NSBezierPath()
        rail.move(to: NSPoint(x: geo.originX, y: geo.railY))
        rail.line(to: NSPoint(x: geo.nowX - 5, y: geo.railY))
        rail.lineWidth = 1.5
        palette.nsLineStrong.setStroke()
        rail.stroke()
    }

    private func drawReceiptTrack(
        geo: SpineGeometry,
        spanBounds: (leftX: CGFloat, rightX: CGFloat, isBranchTarget: Bool, branchPoint: CGPoint?)
    ) {
        let leftX = spanBounds.leftX
        let rightX = spanBounds.rightX
        let caliperLeftX = leftX - SpineGeometry.caliperOutset
        let caliperRightX = rightX + SpineGeometry.caliperOutset

        // Origin cap (dimmed unless left bound starts at origin)
        let originCap = NSBezierPath()
        originCap.move(to: NSPoint(x: geo.originX, y: geo.railY - 4))
        originCap.line(to: NSPoint(x: geo.originX, y: geo.railY + 4))
        originCap.lineWidth = 1.5
        originCap.lineCapStyle = .round
        palette.nsLineStrong.withAlphaComponent(abs(leftX - geo.originX) < 1 ? 0.9 : 0.35).setStroke()
        originCap.stroke()

        // Pre-span dimmed track
        if caliperLeftX - 1 > geo.originX {
            let pre = NSBezierPath()
            pre.move(to: NSPoint(x: geo.originX, y: geo.railY))
            pre.line(to: NSPoint(x: caliperLeftX - 1, y: geo.railY))
            pre.lineWidth = 1.5
            palette.nsLineStrong.withAlphaComponent(0.35).setStroke()
            pre.stroke()
        }

        // Elevated active span wash between outboard calipers (never amber; pure ink tonal lift)
        let isBodyLit = hoverTarget == .spanBody || {
            if case .slide = dragSession { return true }
            return false
        }()
        let washRightX = spanBounds.isBranchTarget ? rightX : caliperRightX
        let washRect = NSRect(
            x: caliperLeftX,
            y: geo.railY - SpineGeometry.caliperHalfHeight,
            width: max(washRightX - caliperLeftX, 2),
            height: SpineGeometry.caliperHalfHeight * 2
        )
        let washPath = NSBezierPath(roundedRect: washRect, xRadius: Radius.badge, yRadius: Radius.badge)
        let washAlpha: CGFloat = palette.isDark
            ? (isBodyLit ? 0.14 : 0.085)
            : (isBodyLit ? 0.10 : 0.06)
        palette.nsInk.withAlphaComponent(washAlpha).setFill()
        washPath.fill()

        // Active span rail (crisp 2pt solid ink)
        let activeRail = NSBezierPath()
        activeRail.move(to: NSPoint(x: leftX, y: geo.railY))
        activeRail.line(to: NSPoint(x: rightX, y: geo.railY))
        activeRail.lineWidth = 2.0
        palette.nsInk.setStroke()
        activeRail.stroke()

        // Dotted hairline tail from right caliper to hollow Now head
        let tailStartX = spanBounds.isBranchTarget ? (rightX + 4) : (caliperRightX + 2)
        if geo.nowX - 6 > tailStartX {
            let tail = NSBezierPath()
            tail.move(to: NSPoint(x: tailStartX, y: geo.railY))
            tail.line(to: NSPoint(x: geo.nowX - 6, y: geo.railY))
            tail.lineWidth = 1.5
            let pattern: [CGFloat] = [2.5, 3.5]
            tail.setLineDash(pattern, count: pattern.count, phase: 0)
            palette.nsInk3.withAlphaComponent(0.55).setStroke()
            tail.stroke()
        }
    }

    private func drawBranchSpurs(geo: SpineGeometry, activeSpan: ReceiptSpan?) {
        for placed in geo.placedBranchNodes {
            guard let parentPt = placed.parentPoint else { continue }
            let isSelected = activeSpan?.to == placed.node.id
            let isHovered = hoverTarget == .node(placed.node.id) || viewport?.contextMenuNodeId == placed.node.id
            let dimmed = activeSpan != nil && !isSelected
            let alpha: CGFloat = dimmed ? 0.28 : 1.0

            // Crisp angled spur leader from parent checkpoint up to offset branch rail
            let elbowX = min(parentPt.x + 7, placed.point.x - 4)
            let leader = NSBezierPath()
            leader.move(to: parentPt)
            leader.line(to: NSPoint(x: elbowX, y: placed.point.y))
            leader.line(to: placed.point)
            leader.lineWidth = isSelected ? 1.75 : 1.15
            leader.lineJoinStyle = .round
            let leaderColor = isSelected ? palette.nsInk : palette.nsInk3
            leaderColor.withAlphaComponent(alpha * (isSelected ? 1.0 : 0.7)).setStroke()
            leader.stroke()

            // Spur checkpoint ring/dot
            let radius: CGFloat = (isHovered || isSelected) ? 4.0 : 3.25
            let circleRect = NSRect(
                x: placed.point.x - radius,
                y: placed.point.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            let bgColor = activeSpan != nil ? palette.nsReceiptChrome : palette.nsPlane
            bgColor.setFill()
            NSBezierPath(ovalIn: circleRect).fill()

            let strokeColor: NSColor = placed.node.hasAlert && !dimmed
                ? palette.nsCrimson
                : (isSelected || isHovered ? palette.nsInk : palette.nsInk2)
            let ring = NSBezierPath(ovalIn: circleRect)
            ring.lineWidth = 1.5
            strokeColor.withAlphaComponent(alpha).setStroke()
            ring.stroke()
        }
    }

    private func drawMainTicks(geo: SpineGeometry, activeSpan: ReceiptSpan?) {
        let bgColor = activeSpan != nil ? palette.nsReceiptChrome : palette.nsPlane

        for placed in geo.placedMainNodes {
            let node = placed.node
            let inSpan = activeSpan.map { geo.isNodeInSpan(node, span: $0) } ?? true
            let isEndpoint = activeSpan.map { $0.to == node.id || $0.from == node.id } ?? false
            let isHovered = hoverTarget == .node(node.id) || viewport?.contextMenuNodeId == node.id
            let alpha: CGFloat = inSpan ? 1.0 : 0.28

            let baseColor: NSColor = (isHovered || isEndpoint)
                ? palette.nsInk
                : (node.trigger == .scheduled ? palette.nsInk2 : palette.nsInk)

            switch node.trigger {
            case .asked:
                let r: CGFloat = (isHovered || isEndpoint) ? 4.25 : 3.5
                let rect = NSRect(x: placed.point.x - r, y: placed.point.y - r, width: r * 2, height: r * 2)
                baseColor.withAlphaComponent(alpha).setFill()
                NSBezierPath(ovalIn: rect).fill()

            case .scheduled:
                let w: CGFloat = (isHovered || isEndpoint) ? 2.5 : 2.0
                let h: CGFloat = (isHovered || isEndpoint) ? 11.0 : 9.0
                let rect = NSRect(x: placed.point.x - w / 2, y: placed.point.y - h / 2, width: w, height: h)
                baseColor.withAlphaComponent(alpha).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()

            case .beforeRestore, .beforeDrop:
                let r: CGFloat = (isHovered || isEndpoint) ? 4.25 : 3.5
                let rect = NSRect(x: placed.point.x - r, y: placed.point.y - r, width: r * 2, height: r * 2)
                bgColor.setFill()
                NSBezierPath(ovalIn: rect).fill()
                let ring = NSBezierPath(ovalIn: rect)
                ring.lineWidth = 1.5
                baseColor.withAlphaComponent(alpha).setStroke()
                ring.stroke()
            }

            if node.hasAlert && inSpan {
                let haloR: CGFloat = 6.0
                let haloRect = NSRect(
                    x: placed.point.x - haloR,
                    y: placed.point.y - haloR,
                    width: haloR * 2,
                    height: haloR * 2
                )
                let halo = NSBezierPath(ovalIn: haloRect)
                halo.lineWidth = 1.25
                palette.nsCrimson.withAlphaComponent(0.85).setStroke()
                halo.stroke()
            }
        }
    }

    private func drawCalipers(geo: SpineGeometry, leftX: CGFloat, rightX: CGFloat) {
        let caliperLeftX = leftX - SpineGeometry.caliperOutset
        let caliperRightX = rightX + SpineGeometry.caliperOutset
        let topY = geo.railY - SpineGeometry.caliperHalfHeight
        let bottomY = geo.railY + SpineGeometry.caliperHalfHeight
        let serif: CGFloat = 3.5

        let leftLit = hoverTarget == .leftHandle
        let rightLit = hoverTarget == .rightHandle

        // Left caliper "[" outboard of left endpoint node
        let leftPath = NSBezierPath()
        leftPath.move(to: NSPoint(x: caliperLeftX + serif, y: topY))
        leftPath.line(to: NSPoint(x: caliperLeftX, y: topY))
        leftPath.line(to: NSPoint(x: caliperLeftX, y: bottomY))
        leftPath.line(to: NSPoint(x: caliperLeftX + serif, y: bottomY))
        leftPath.lineWidth = leftLit ? 2.5 : 2.0
        leftPath.lineCapStyle = .square
        leftPath.lineJoinStyle = .miter
        palette.nsInk.setStroke()
        leftPath.stroke()

        // Right caliper "]" outboard of right endpoint node
        let rightPath = NSBezierPath()
        rightPath.move(to: NSPoint(x: caliperRightX - serif, y: topY))
        rightPath.line(to: NSPoint(x: caliperRightX, y: topY))
        rightPath.line(to: NSPoint(x: caliperRightX, y: bottomY))
        rightPath.line(to: NSPoint(x: caliperRightX - serif, y: bottomY))
        rightPath.lineWidth = rightLit ? 2.5 : 2.0
        rightPath.lineCapStyle = .square
        rightPath.lineJoinStyle = .miter
        palette.nsInk.setStroke()
        rightPath.stroke()
    }

    private func drawBranchCalipers(geo: SpineGeometry, leftX: CGFloat, branchPoint: CGPoint) {
        let caliperLeftX = leftX - SpineGeometry.caliperOutset
        let topY = geo.railY - SpineGeometry.caliperHalfHeight
        let bottomY = geo.railY + SpineGeometry.caliperHalfHeight
        let serif: CGFloat = 3.5

        let leftPath = NSBezierPath()
        leftPath.move(to: NSPoint(x: caliperLeftX + serif, y: topY))
        leftPath.line(to: NSPoint(x: caliperLeftX, y: topY))
        leftPath.line(to: NSPoint(x: caliperLeftX, y: bottomY))
        leftPath.line(to: NSPoint(x: caliperLeftX + serif, y: bottomY))
        leftPath.lineWidth = 2.0
        leftPath.lineCapStyle = .square
        leftPath.lineJoinStyle = .miter
        palette.nsInk.setStroke()
        leftPath.stroke()

        // Crisp right caliper on the elevated spur node
        let spurTop = branchPoint.y - 6
        let spurBottom = branchPoint.y + 6
        let spurRight = NSBezierPath()
        spurRight.move(to: NSPoint(x: branchPoint.x + 5 - 2.5, y: spurTop))
        spurRight.line(to: NSPoint(x: branchPoint.x + 5, y: spurTop))
        spurRight.line(to: NSPoint(x: branchPoint.x + 5, y: spurBottom))
        spurRight.line(to: NSPoint(x: branchPoint.x + 5 - 2.5, y: spurBottom))
        spurRight.lineWidth = 2.0
        spurRight.lineCapStyle = .square
        spurRight.lineJoinStyle = .miter
        palette.nsInk.setStroke()
        spurRight.stroke()
    }

    private func drawNowHead(geo: SpineGeometry, isReceipt: Bool) {
        let r: CGFloat = 4.0
        let circleRect = NSRect(x: geo.nowX - r, y: geo.railY - r, width: r * 2, height: r * 2)
        let nowHovered = hoverTarget == .nowHead
        let isRunningLive = !isReceipt && peer?.state == .running && isConnectionLive

        if isRunningLive {
            let dotColor = isBusy ? palette.nsInk2 : palette.nsEmerald
            dotColor.setFill()
            NSBezierPath(ovalIn: circleRect).fill()
        } else {
            let bgColor = isReceipt ? palette.nsReceiptChrome : palette.nsPlane
            bgColor.setFill()
            NSBezierPath(ovalIn: circleRect).fill()
            let ring = NSBezierPath(ovalIn: circleRect)
            ring.lineWidth = 1.5
            let ringColor: NSColor = {
                if isReceipt {
                    return nowHovered ? palette.nsInk : palette.nsInk3
                }
                return isConnectionLive ? palette.nsInk2 : palette.nsInk3
            }()
            ringColor.setStroke()
            ring.stroke()
        }

        let textColor: NSColor = {
            if isReceipt {
                return nowHovered ? palette.nsInk : palette.nsInk3
            }
            return isRunningLive ? palette.nsInk2 : palette.nsInk3
        }()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.studio(.monoMeta),
            .foregroundColor: textColor,
        ]
        let nowText = NSAttributedString(string: "Now", attributes: attrs)
        let size = nowText.size()
        nowText.draw(at: NSPoint(x: geo.nowX + 8, y: geo.railY - size.height / 2 - 0.5))
    }

    private func drawCaptionsAndHover(geo: SpineGeometry, activeSpan: ReceiptSpan?) {
        // While actively scrubbing, draw a crisp live span readout pill above the active caliper midpoint.
        if let preview = dragPreviewSpan, !verticallyCancelled, !cancelledByEscape,
           let spanBounds = geo.boundsForSpan(preview) {
            let midX = (spanBounds.leftX + spanBounds.rightX) / 2
            drawReadoutPill(text: preview.spanText, centerX: midX, topY: 1.5)
            return
        }

        let hoveredNodeId: UInt64? = {
            if let ctxId = viewport?.contextMenuNodeId { return ctxId }
            if case .node(let id) = hoverTarget { return id }
            return nil
        }()

        // Quiet #N annotations above spaced main ticks at y = 2pt (clear air above calipers and dots).
        // Any node carrying an earlier-branch spur right-aligns to `x - 4` so the diagonal elbow never strikes it.
        let showAllCaptions = geo.averageStep >= 56
        let captionFont = NSFont.studio(.monoMeta)

        for placed in geo.placedMainNodes {
            let node = placed.node
            if node.id == hoveredNodeId { continue }
            let isEndpoint = activeSpan.map { $0.to == node.id || $0.from == node.id } ?? false
            guard showAllCaptions || isEndpoint else { continue }

            let inSpan = activeSpan.map { geo.isNodeInSpan(node, span: $0) } ?? true
            let textColor = isEndpoint
                ? palette.nsInk
                : palette.nsInk3.withAlphaComponent(inSpan ? 0.9 : 0.28)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: captionFont,
                .foregroundColor: textColor,
            ]
            let str = NSAttributedString(string: "#\(node.id)", attributes: attrs)
            let size = str.size()
            let hasBranchChild = branchNodes.contains { $0.parentId == node.id }
            let drawX = hasBranchChild
                ? (placed.point.x - 4 - size.width)
                : (placed.point.x - size.width / 2)

            let collidesWithOtherSpur = geo.placedBranchNodes.contains { spur in
                guard spur.node.parentId != node.id else { return false }
                let spurMinX = min(spur.parentPoint?.x ?? spur.point.x, spur.point.x) - 4
                let spurMaxX = max(spur.parentPoint?.x ?? spur.point.x, spur.point.x) + 5
                return (drawX - 2) < spurMaxX && (drawX + size.width + 2) > spurMinX
            }
            if collidesWithOtherSpur && !isEndpoint { continue }

            guard drawX >= 4, drawX + size.width <= geo.nowX - 10 else { continue }
            str.draw(at: NSPoint(x: drawX, y: 2.0))
        }

        // Hovered tick readout pill (drawn above or beside without shifting layout)
        if let hoveredNodeId {
            let allPlaced = geo.placedMainNodes + geo.placedBranchNodes
            if let placed = allPlaced.first(where: { $0.node.id == hoveredNodeId }) {
                let node = placed.node
                let caption: String = {
                    if let name = node.name, !name.isEmpty {
                        return "#\(node.id) · \(name)"
                    }
                    if node.isEarlierBranch {
                        return "#\(node.id) · Earlier branch"
                    }
                    return "#\(node.id) · \(node.trigger.title)"
                }()

                let pillY: CGFloat = node.isEarlierBranch ? 18 : 1.5
                drawReadoutPill(text: caption, centerX: placed.point.x, topY: pillY)
            }
        }
    }

    private func drawReadoutPill(text: String, centerX: CGFloat, topY: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.studio(.monoMeta),
            .foregroundColor: palette.nsInk,
        ]
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let textSize = attributed.size()
        let pillW = ceil(textSize.width) + 12
        let pillH: CGFloat = 16
        let rawX = centerX - pillW / 2
        let clampedX = min(max(rawX, 4), max(4, bounds.width - pillW - 4))
        let pillRect = NSRect(x: clampedX, y: topY, width: pillW, height: pillH)
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: Radius.badge, yRadius: Radius.badge)
        palette.nsElevated.setFill()
        pillPath.fill()
        palette.nsLineStrong.setStroke()
        pillPath.lineWidth = 1 / max(window?.backingScaleFactor ?? 2, 1)
        pillPath.stroke()

        attributed.draw(at: NSPoint(
            x: pillRect.minX + 6,
            y: pillRect.minY + (pillH - textSize.height) / 2 - 0.5
        ))
    }
}
