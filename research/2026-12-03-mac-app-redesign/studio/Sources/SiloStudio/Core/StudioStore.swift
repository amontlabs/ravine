import AppKit
import Foundation
import Observation

/// Single source of truth for `SiloStudio`: pure in-process fixture state with honest async
/// latency (`sent ≠ done`), Back/Forward route stack, per-peer parked scopes, orthogonal filters,
/// history-pinned Undo toasts, and compile-time destructive action dispatch.
@MainActor @Observable
public final class StudioStore {
    // MARK: - Studio Controls
    public var preset: StudioPreset = .richFleet
    public var simulatedLatency: SimulatedLatency = .realistic
    public var historyEpoch: UInt64 = 1

    // MARK: - Engine Projection
    public var connection: EngineConnectionState = .live(eventSeq: 1842, recorderAcked: 1842)
    public var hasProjection: Bool = true
    public var computers: [PeerComputer] = []
    public var checkpoints: [UInt64: [CheckpointNode]] = [:]
    public var records: [UInt64: [RecordLineEntry]] = [:]
    public var diffs: [UInt64: [DiffFileEntry]] = [:]
    public var audits: [UInt64: [AuditOpinionEntry]] = [:]
    public var links: [WaitingLinkEntry] = []
    public var secrets: [SecretEntry] = []
    public var history: [HistoryEntry] = []
    public var droppedComputerNames: [UInt64: String] = [:]
    public var historyIsPartial: Bool = false
    public var recordTruncated: Set<UInt64> = []
    public var recordStaleError: [UInt64: String] = [:]
    public var receiptOmittedFacts: [UInt64: Int] = [:]

    // MARK: - Navigation & Per-View State
    public var route: StudioRoute = .overview
    public var overviewMode: OverviewMode = .timeline
    public var scopeByComputer: [UInt64: ComputerScope] = [:]
    public var lensByComputer: [UInt64: WorkspaceLens] = [:]
    public var liveDiffFromByComputer: [UInt64: UInt64] = [:]
    public var liveDiffToByComputer: [UInt64: UInt64] = [:]
    public var selectedSecretId: UInt64?

    // Back / Forward Navigation Stack (depth 32)
    public struct NavSnapshot: Equatable, Sendable {
        public let route: StudioRoute
        public let overviewMode: OverviewMode
        public let scope: ComputerScope?
        public let lens: WorkspaceLens?
    }
    private var backStack: [NavSnapshot] = []
    private var forwardStack: [NavSnapshot] = []
    public var canGoBack: Bool { !backStack.isEmpty }
    public var canGoForward: Bool { !forwardStack.isEmpty }

    // Persisted Filters & Search
    public var historyCategories: Set<HistoryCategory> = []
    public var historyComputers: Set<UInt64> = []
    public var historySearch: String = ""
    public var selectedHistoryId: String?
    public var overviewFlaggedOnly: Bool = false
    public var verifyCheckedAtByComputer: [UInt64: Date] = [:]

    public var recordDomainsByComputer: [UInt64: Set<RecordDomain>] = [:]
    public var recordTrustByComputer: [UInt64: Set<RecordTrustFilter>] = [:]
    public var recordSearchByComputer: [UInt64: String] = [:]
    public var selectedRecordIdByComputer: [UInt64: String] = [:]
    public var selectedDiffPathByComputer: [UInt64: String] = [:]
    public var selectedTrafficIdByComputer: [UInt64: String] = [:]
    public var highlightedHostByComputer: [UInt64: String] = [:]
    public var trafficKindFilterByComputer: [UInt64: Set<RecordDomain>] = [:]
    public var lensSearchByComputer: [UInt64: String] = [:]
    public var scrollToRecordTrigger: Int = 0

    // In-flight Actions (keyed like ActionKey for honest sent≠done UI)
    public var busyComputerIds: Set<UInt64> = []
    public var busyLinkIds: Set<UInt64> = []
    public var busyHostKeys: Set<String> = []
    public var busySecretIds: Set<UInt64> = []
    public var verifyingComputerIds: Set<UInt64> = []
    public var unresolvedComputerlessActions: [String] = []

    // Toasts (ToastQueue capacity 5; UI renders suffix(3) with sticky priority)
    public var toasts: [ToastMessage] = []
    private var nextToastId: UInt64 = 1
    private var nextId: UInt64 = 500

    public init(preset: StudioPreset = .richFleet, now: Date = Date()) {
        loadPreset(preset, now: now)
    }

    // MARK: - Preset Loading

    public func loadPreset(_ newPreset: StudioPreset, now: Date = Date()) {
        preset = newPreset
        historyEpoch += 1
        let snap = StudioFixtures.make(newPreset, now: now)
        connection = snap.connection
        hasProjection = snap.hasProjection
        computers = snap.computers
        checkpoints = snap.checkpoints
        records = snap.records
        diffs = snap.diffs
        audits = snap.audits
        links = snap.links
        secrets = snap.secrets
        history = snap.history
        droppedComputerNames = snap.droppedComputerNames
        historyIsPartial = snap.historyIsPartial
        recordTruncated = snap.recordTruncated
        recordStaleError = snap.recordStaleError
        receiptOmittedFacts = snap.receiptOmittedFacts
        scopeByComputer = snap.initialScopes
        lensByComputer = [:]
        liveDiffFromByComputer = [:]
        liveDiffToByComputer = [:]
        selectedSecretId = secrets.first?.id
        busyComputerIds = []
        busyLinkIds = []
        busyHostKeys = []
        busySecretIds = []
        verifyingComputerIds = []
        unresolvedComputerlessActions = []
        toasts = []
        backStack = []
        forwardStack = []
        historyCategories = []
        historyComputers = []
        historySearch = ""
        selectedHistoryId = nil
        overviewFlaggedOnly = false
        verifyCheckedAtByComputer = [:]
        recordDomainsByComputer = [:]
        recordTrustByComputer = [:]
        recordSearchByComputer = [:]
        selectedRecordIdByComputer = [:]
        selectedDiffPathByComputer = [:]
        selectedTrafficIdByComputer = [:]
        highlightedHostByComputer = [:]
        trafficKindFilterByComputer = [:]
        lensSearchByComputer = [:]
        route = .overview
        overviewMode = .timeline
    }

    // MARK: - Queries

    public var activeComputerId: UInt64? {
        switch route {
        case .computer(let id), .computerSettings(let id): id
        case .overview, .secrets: nil
        }
    }

    public func computer(_ id: UInt64) -> PeerComputer? {
        computers.first { $0.id == id }
    }

    public func computerName(_ id: UInt64) -> String {
        computer(id)?.name ?? droppedComputerNames[id] ?? "Computer #\(id)"
    }

    public func scope(of id: UInt64) -> ComputerScope {
        scopeByComputer[id] ?? .live
    }

    public func lens(of id: UInt64) -> WorkspaceLens {
        lensByComputer[id] ?? .record
    }

    public func checkpoints(of id: UInt64) -> [CheckpointNode] {
        (checkpoints[id] ?? []).sorted { $0.createdAt < $1.createdAt }
    }

    public func pendingLinks(for id: UInt64) -> [WaitingLinkEntry] {
        links.filter { $0.computerId == id }
    }

    public func flaggedReason(for id: UInt64) -> String? {
        if !pendingLinks(for: id).isEmpty { return "Link waiting" }
        if case .failed = computer(id)?.verifyResult { return "Record integrity failed" }
        if (records[id] ?? []).contains(where: { $0.kind == .gap }) { return "Gap in the record" }
        return nil
    }

    public var flaggedComputerIds: Set<UInt64> {
        Set(computers.compactMap { flaggedReason(for: $0.id) != nil ? $0.id : nil })
    }

    public func scopedRecords(for id: UInt64) -> [RecordLineEntry] {
        let all = records[id] ?? []
        switch scope(of: id) {
        case .live:
            return all
        case .receipt(let span):
            let cps = checkpoints(of: id)
            let toIdx = cps.firstIndex { $0.id == span.to }
            let fromIdx = span.from.flatMap { f in cps.firstIndex { $0.id == f } }
            return all.filter { line in
                if line.ancestorComputerName != nil {
                    return span.from == computer(id)?.parentCheckpoint
                }
                guard let cp = line.checkpointId else { return false }
                if let toIdx, let lineIdx = cps.firstIndex(where: { $0.id == cp }) {
                    if let fromIdx { return lineIdx > fromIdx && lineIdx <= toIdx }
                    return lineIdx <= toIdx
                }
                return cp <= span.to
            }
        }
    }

    public func hostTallies(for id: UInt64) -> [HostTallyEntry] {
        let lines = scopedRecords(for: id)
        var map: [String: HostTallyEntry] = [:]
        let name = computerName(id)
        for line in lines where line.kind == .fact && line.domain == .network {
            guard let host = line.host else { continue }
            if let existing = map[host] {
                map[host] = HostTallyEntry(
                    host: host,
                    connections: existing.connections + 1,
                    bytesOut: existing.bytesOut + (line.bytesOut ?? 0),
                    bytesIn: existing.bytesIn + (line.bytesIn ?? 0),
                    lastSeen: max(existing.lastSeen, line.timestamp),
                    computerId: id,
                    computerName: line.ancestorComputerName ?? name
                )
            } else {
                map[host] = HostTallyEntry(
                    host: host, connections: 1,
                    bytesOut: line.bytesOut ?? 0, bytesIn: line.bytesIn ?? 0,
                    lastSeen: line.timestamp, computerId: id,
                    computerName: line.ancestorComputerName ?? name
                )
            }
        }
        return map.values.sorted { ($0.connections, $1.host) > ($1.connections, $0.host) }
    }

    public func receiptFactCountText(for id: UInt64) -> String {
        let lines = scopedRecords(for: id)
        let facts = lines.filter { $0.kind == .fact }.count
        let omitted = receiptOmittedFacts[id] ?? 0
        if omitted > 0 { return "\(facts)+ facts" }
        return facts == 1 ? "1 fact" : "\(facts) facts"
    }

    public func filteredRecords(for id: UInt64) -> [RecordLineEntry] {
        var rows = scopedRecords(for: id)
        if let domains = recordDomainsByComputer[id], !domains.isEmpty {
            rows = rows.filter { domains.contains($0.domain) }
        }
        if let trusts = recordTrustByComputer[id], !trusts.isEmpty {
            rows = rows.filter { line in
                switch line.kind {
                case .fact: trusts.contains(.facts)
                case .report: trusts.contains(.reports)
                case .gap: trusts.contains(.gaps)
                case .unreadable: trusts.contains(.unreadable)
                case .opinion: false
                }
            }
        }
        let q = (recordSearchByComputer[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            rows = rows.filter {
                $0.summary.lowercased().contains(q)
                    || $0.tag.lowercased().contains(q)
                    || ($0.host?.lowercased().contains(q) ?? false)
                    || ($0.path?.lowercased().contains(q) ?? false)
                    || ($0.toolName?.lowercased().contains(q) ?? false)
                    || $0.source.lowercased().contains(q)
            }
        }
        return rows
    }

    public func jumpToNextGap(computer id: UInt64, forward: Bool = true) {
        let rows = filteredRecords(for: id)
        let gapIndices = rows.indices.filter { rows[$0].kind == .gap || rows[$0].kind == .unreadable }
        guard !gapIndices.isEmpty else {
            pushToast(.info, "No gaps or unreadable lines in the current view.")
            return
        }
        let currentIdx = selectedRecordIdByComputer[id].flatMap { sel in rows.firstIndex { $0.id == sel } }
        let targetIdx: Int
        if let currentIdx {
            if forward {
                targetIdx = gapIndices.first(where: { $0 > currentIdx }) ?? gapIndices.first!
            } else {
                targetIdx = gapIndices.last(where: { $0 < currentIdx }) ?? gapIndices.last!
            }
        } else {
            targetIdx = forward ? gapIndices.first! : gapIndices.last!
        }
        selectLens(.record, computer: id)
        selectedRecordIdByComputer[id] = rows[targetIdx].id
        scrollToRecordTrigger += 1
    }

    public func jumpToCitation(_ opinion: AuditOpinionEntry) {
        let id = opinion.computerId
        selectLens(opinion.citedLens, computer: id)
        switch opinion.citedLens {
        case .record:
            if let seq = opinion.citedSeq, let match = scopedRecords(for: id).first(where: { $0.seq == seq }) {
                selectedRecordIdByComputer[id] = match.id
                scrollToRecordTrigger += 1
            }
        case .diff:
            selectedDiffPathByComputer[id] = opinion.citedTarget
        case .network:
            highlightedHostByComputer[id] = opinion.citedTarget
        case .traffic:
            if let seq = opinion.citedSeq, let match = scopedRecords(for: id).first(where: { $0.seq == seq }) {
                selectedTrafficIdByComputer[id] = match.id
            }
        case .audit:
            break
        }
    }

    // MARK: - Navigation

    private func currentSnapshot() -> NavSnapshot {
        let id = activeComputerId
        return NavSnapshot(
            route: route,
            overviewMode: overviewMode,
            scope: id.map { scope(of: $0) },
            lens: id.map { lens(of: $0) }
        )
    }

    private func pushHistory() {
        let snap = currentSnapshot()
        if backStack.last != snap {
            backStack.append(snap)
            if backStack.count > 32 { backStack.removeFirst() }
        }
        forwardStack = []
    }

    public func showOverview(_ mode: OverviewMode? = nil) {
        pushHistory()
        if let mode { overviewMode = mode }
        route = .overview
    }

    /// Selects a peer while PRESERVING any parked Receipt scope.
    public func selectComputer(_ id: UInt64) {
        guard computer(id) != nil else { return }
        if route == .computer(id) { return }
        pushHistory()
        route = .computer(id)
    }

    /// Explicitly opens a peer in Live mode (e.g., Timeline live tail or Sidebar "Open Live").
    public func openComputerLive(_ id: UInt64) {
        guard computer(id) != nil else { return }
        pushHistory()
        scopeByComputer[id] = .live
        route = .computer(id)
    }

    public func openReceipt(computer id: UInt64, span: ReceiptSpan) {
        guard computer(id) != nil else { return }
        pushHistory()
        scopeByComputer[id] = .receipt(span)
        route = .computer(id)
    }

    public func returnToLive(computer id: UInt64) {
        guard !scope(of: id).isLive else { return }
        pushHistory()
        scopeByComputer[id] = .live
    }

    public func selectLens(_ lens: WorkspaceLens, computer id: UInt64) {
        if self.lens(of: id) == lens && route == .computer(id) { return }
        pushHistory()
        lensByComputer[id] = lens
        route = .computer(id)
    }

    public func openComputerSettings(_ id: UInt64) {
        guard computer(id) != nil else { return }
        if route == .computerSettings(id) { return }
        pushHistory()
        route = .computerSettings(id)
    }

    public func closeComputerSettings() {
        guard case .computerSettings(let id) = route else { return }
        pushHistory()
        route = .computer(id)
    }

    public func showSecrets() {
        if route == .secrets { return }
        pushHistory()
        if selectedSecretId == nil { selectedSecretId = secrets.first?.id }
        route = .secrets
    }

    public func stepCheckpoint(computer id: UInt64, delta: Int) {
        let cps = checkpoints(of: id).filter { !$0.isEarlierBranch }
        guard !cps.isEmpty else { return }
        switch scope(of: id) {
        case .live:
            if delta < 0, let last = cps.last {
                openReceipt(computer: id, span: ReceiptSpan(endingAt: last.id))
            }
        case .receipt(let span):
            guard let toIdx = cps.firstIndex(where: { $0.id == span.to }) else { return }
            let nextToIdx = toIdx + delta
            guard cps.indices.contains(nextToIdx) else { return }
            if let fromId = span.from, let fromIdx = cps.firstIndex(where: { $0.id == fromId }) {
                let nextFromIdx = fromIdx + delta
                if cps.indices.contains(nextFromIdx), nextFromIdx < nextToIdx {
                    openReceipt(computer: id, span: ReceiptSpan(from: cps[nextFromIdx].id, to: cps[nextToIdx].id))
                } else {
                    openReceipt(computer: id, span: ReceiptSpan(endingAt: cps[nextToIdx].id))
                }
            } else {
                openReceipt(computer: id, span: ReceiptSpan(endingAt: cps[nextToIdx].id))
            }
        }
    }

    public func goBack() {
        guard let prev = backStack.popLast() else { return }
        forwardStack.append(currentSnapshot())
        applySnapshot(prev)
    }

    public func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(currentSnapshot())
        applySnapshot(next)
    }

    private func applySnapshot(_ snap: NavSnapshot) {
        switch snap.route {
        case .computer(let id), .computerSettings(let id):
            guard computer(id) != nil else { route = .overview; return }
            if let s = snap.scope { scopeByComputer[id] = s }
            if let l = snap.lens { lensByComputer[id] = l }
            route = snap.route
        case .overview:
            overviewMode = snap.overviewMode
            route = .overview
        case .secrets:
            route = .secrets
        }
    }

    public func movePeer(id: UInt64, before targetId: UInt64?) {
        guard let fromIdx = computers.firstIndex(where: { $0.id == id }) else { return }
        let item = computers.remove(at: fromIdx)
        if let targetId, let toIdx = computers.firstIndex(where: { $0.id == targetId }) {
            computers.insert(item, at: toIdx)
        } else {
            computers.append(item)
        }
    }

    // MARK: - Toasts

    @discardableResult
    public func pushToast(
        _ kind: ToastMessage.Kind,
        _ text: String,
        copyableTitle: String? = nil,
        copyableText: String? = nil,
        undoTitle: String? = nil,
        undoAction: HistoryRevertCall? = nil
    ) -> UInt64 {
        let id = nextToastId
        nextToastId += 1
        let msg = ToastMessage(
            id: id, kind: kind, text: text,
            copyableTitle: copyableTitle, copyableText: copyableText,
            undoTitle: undoTitle, undoAction: undoAction, historyEpoch: historyEpoch
        )
        toasts.append(msg)
        if toasts.count > 5 {
            if let nonStickyIdx = toasts.firstIndex(where: { !$0.isSticky }) {
                toasts.remove(at: nonStickyIdx)
            } else {
                toasts.removeFirst()
            }
        }
        return id
    }

    public func dismissToast(_ id: UInt64) {
        toasts.removeAll { $0.id == id }
    }

    public func triggerTopUndo() -> Bool {
        guard let msg = toasts.reversed().first(where: { $0.undoAction != nil }),
              let action = msg.undoAction,
              msg.historyEpoch == historyEpoch else { return false }
        dismissToast(msg.id)
        Task { await runNonDestructiveRevert(action) }
        return true
    }

    // MARK: - Honest Async Mutations (`sent ≠ done`)

    private func waitLatency() async {
        try? await Task.sleep(for: simulatedLatency.duration)
    }

    public func reconnectNow() async {
        connection = .syncing
        await waitLatency()
        if !hasProjection {
            loadPreset(.richFleet)
            pushToast(.success, "Connected to Silo's engine.")
        } else {
            connection = .live(eventSeq: 1850, recorderAcked: 1850)
            pushToast(.success, "Reconnected to Silo's engine.")
        }
    }

    public func simulateDisconnect() {
        connection = .disconnected(reason: "Not connected to Silo's engine. Silo reconnects on its own.")
    }

    public func createComputer(name: String, networkMode: NetworkMode) async -> Result<PeerComputer, String> {
        guard connection.isLive else { return .failure("Not connected to Silo's engine. Try again once connected.") }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure("Enter a name for the computer.") }
        if computers.contains(where: { $0.name.lowercased() == trimmed.lowercased() }) {
            return .failure("A computer named \(trimmed) already exists.")
        }
        await waitLatency()
        nextId += 1
        let id = nextId
        let peer = PeerComputer(
            id: id, name: trimmed, state: .running, networkMode: networkMode,
            parentComputer: nil, parentCheckpoint: nil, lastCheckpoint: nil,
            allowedHosts: networkMode == .limited ? ["api.anthropic.com"] : [],
            seenDeniedHosts: [], ports: [],
            sshAlias: "silo-\(trimmed)", sshUser: "silo", sshConfigInstalled: true, verifyResult: nil
        )
        computers.append(peer)
        checkpoints[id] = []
        records[id] = []
        diffs[id] = []
        history.insert(HistoryEntry(
            id: "h-new-\(id)", timestamp: Date(), category: .lifecycle, computerId: id, computerName: trimmed,
            isDroppedComputer: false, title: "Set up \(trimmed)", shortTitle: "Created computer",
            kind: .fact, checkpointId: nil, revert: nil
        ), at: 0)
        return .success(peer)
    }

    public func forkComputer(sourceId: UInt64, checkpointId: UInt64, name: String) async -> Result<PeerComputer, String> {
        guard connection.isLive else { return .failure("Not connected to Silo's engine. Try again once connected.") }
        guard let src = computer(sourceId) else { return .failure("The source computer no longer exists.") }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure("Enter a name for the forked computer.") }
        if computers.contains(where: { $0.name.lowercased() == trimmed.lowercased() }) {
            return .failure("A computer named \(trimmed) already exists.")
        }
        await waitLatency()
        nextId += 1
        let id = nextId
        let peer = PeerComputer(
            id: id, name: trimmed, state: .running, networkMode: src.networkMode,
            parentComputer: sourceId, parentCheckpoint: checkpointId, lastCheckpoint: nil,
            allowedHosts: src.allowedHosts, seenDeniedHosts: [], ports: [],
            sshAlias: "silo-\(trimmed)", sshUser: "silo", sshConfigInstalled: true, verifyResult: nil
        )
        computers.append(peer)
        checkpoints[id] = []
        records[id] = []
        diffs[id] = []
        history.insert(HistoryEntry(
            id: "h-fork-\(id)", timestamp: Date(), category: .fork, computerId: id, computerName: trimmed,
            isDroppedComputer: false, title: "Forked \(trimmed) from checkpoint #\(checkpointId)",
            shortTitle: "Forked from #\(checkpointId)", kind: .fact, checkpointId: checkpointId, revert: nil
        ), at: 0)
        return .success(peer)
    }

    public func startComputer(_ id: UInt64) async {
        guard let idx = computers.firstIndex(where: { $0.id == id }), !busyComputerIds.contains(id) else { return }
        busyComputerIds.insert(id)
        computers[idx].state = .starting
        await waitLatency()
        if let i = computers.firstIndex(where: { $0.id == id }) {
            computers[i].state = .running
            let name = computers[i].name
            history.insert(HistoryEntry(
                id: "h-start-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .lifecycle,
                computerId: id, computerName: name, isDroppedComputer: false,
                title: "Started \(name)", shortTitle: "Started", kind: .fact, checkpointId: nil, revert: nil
            ), at: 0)
        }
        busyComputerIds.remove(id)
    }

    public func pauseComputer(_ id: UInt64) async {
        guard let idx = computers.firstIndex(where: { $0.id == id }), !busyComputerIds.contains(id) else { return }
        busyComputerIds.insert(id)
        computers[idx].state = .pausing
        await waitLatency()
        if let i = computers.firstIndex(where: { $0.id == id }) {
            computers[i].state = .paused
            let name = computers[i].name
            history.insert(HistoryEntry(
                id: "h-pause-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .lifecycle,
                computerId: id, computerName: name, isDroppedComputer: false,
                title: "Paused \(name)", shortTitle: "Paused", kind: .fact, checkpointId: nil, revert: nil
            ), at: 0)
            if activeComputerId != id { pushToast(.info, "Paused \(name).") }
        }
        busyComputerIds.remove(id)
    }

    public func resumeComputer(_ id: UInt64) async {
        guard let idx = computers.firstIndex(where: { $0.id == id }), !busyComputerIds.contains(id) else { return }
        busyComputerIds.insert(id)
        computers[idx].state = .resuming
        await waitLatency()
        if let i = computers.firstIndex(where: { $0.id == id }) {
            computers[i].state = .running
            let name = computers[i].name
            history.insert(HistoryEntry(
                id: "h-res-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .lifecycle,
                computerId: id, computerName: name, isDroppedComputer: false,
                title: "Resumed \(name)", shortTitle: "Resumed", kind: .fact, checkpointId: nil, revert: nil
            ), at: 0)
        }
        busyComputerIds.remove(id)
    }

    public func saveCheckpoint(computer id: UInt64, name: String? = nil) async -> Result<CheckpointNode, String> {
        guard connection.isLive else { return .failure("Not connected to Silo's engine.") }
        guard let idx = computers.firstIndex(where: { $0.id == id }) else { return .failure("Computer not found.") }
        guard !busyComputerIds.contains(id) else { return .failure("Another action is still running on this computer.") }
        busyComputerIds.insert(id)
        await waitLatency()
        defer { busyComputerIds.remove(id) }

        let existing = checkpoints[id] ?? []
        let nextCpId = (existing.map(\.id).max() ?? (id * 10)) + 1
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = (trimmed?.isEmpty == false) ? trimmed : nil
        let node = CheckpointNode(
            id: nextCpId, computerId: id, parentId: computers[idx].lastCheckpoint,
            trigger: .asked, name: cleanName, createdAt: Date(), isEarlierBranch: false, hasAlert: false
        )
        checkpoints[id, default: []].append(node)
        computers[idx].lastCheckpoint = nextCpId
        computers[idx].verifyResult = nil
        verifyCheckedAtByComputer.removeValue(forKey: id)
        let peerName = computers[idx].name
        let suffix = cleanName.map { " (\($0))" } ?? ""
        history.insert(HistoryEntry(
            id: "h-cp-\(nextCpId)", timestamp: Date(), category: .checkpoint,
            computerId: id, computerName: peerName, isDroppedComputer: false,
            title: "Checkpoint #\(nextCpId) of \(peerName)\(suffix)",
            shortTitle: "Checkpoint #\(nextCpId)\(suffix)", kind: .fact, checkpointId: nextCpId, revert: nil
        ), at: 0)
        if activeComputerId != id {
            pushToast(.success, "Checkpoint #\(nextCpId) saved on \(peerName).")
        }
        return .success(node)
    }

    public func setNetworkMode(computer id: UInt64, mode: NetworkMode) async {
        guard let idx = computers.firstIndex(where: { $0.id == id }) else { return }
        let previous = computers[idx].networkMode
        guard previous != mode else { return }
        busyComputerIds.insert(id)
        await waitLatency()
        if let i = computers.firstIndex(where: { $0.id == id }) {
            computers[i].networkMode = mode
            let name = computers[i].name
            history.insert(HistoryEntry(
                id: "h-net-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .boundary,
                computerId: id, computerName: name, isDroppedComputer: false,
                title: "Set the network of \(name) to \(mode.rawValue)",
                shortTitle: "Network set to \(mode.rawValue)", kind: .fact, checkpointId: nil,
                revert: .setNetworkMode(computer: id, mode: previous)
            ), at: 0)
        }
        busyComputerIds.remove(id)
    }

    public func allowHost(computer id: UInt64, host: String, showUndoToast: Bool = true) async {
        let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty, let idx = computers.firstIndex(where: { $0.id == id }) else { return }
        let alreadyAllowed = computers[idx].allowedHosts.contains(clean)
        let key = "\(id):\(clean)"
        busyHostKeys.insert(key)
        await waitLatency()
        defer { busyHostKeys.remove(key) }
        guard let i = computers.firstIndex(where: { $0.id == id }) else { return }
        if !alreadyAllowed {
            computers[i].allowedHosts.append(clean)
            computers[i].seenDeniedHosts.removeAll { $0.host == clean }
            let name = computers[i].name
            history.insert(HistoryEntry(
                id: "h-allow-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .boundary,
                computerId: id, computerName: name, isDroppedComputer: false,
                title: "Allowed \(clean) on \(name)", shortTitle: "Allowed \(clean)",
                kind: .fact, checkpointId: nil, revert: .revokeHost(computer: id, host: clean)
            ), at: 0)
            if showUndoToast {
                pushToast(
                    .success, "Allowed \(clean) on \(name).",
                    undoTitle: "Undo", undoAction: .revokeHost(computer: id, host: clean)
                )
            }
        }
    }

    public func revokeHost(computer id: UInt64, host: String) async {
        let key = "\(id):\(host)"
        busyHostKeys.insert(key)
        await waitLatency()
        defer { busyHostKeys.remove(key) }
        guard let i = computers.firstIndex(where: { $0.id == id }) else { return }
        computers[i].allowedHosts.removeAll { $0 == host }
        let name = computers[i].name
        history.insert(HistoryEntry(
            id: "h-rev-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .boundary,
            computerId: id, computerName: name, isDroppedComputer: false,
            title: "Revoked \(host) on \(name)", shortTitle: "Revoked \(host)",
            kind: .fact, checkpointId: nil, revert: nil
        ), at: 0)
    }

    public func openPort(computer id: UInt64, guestPort: UInt16, kind: PortKind) async {
        guard let idx = computers.firstIndex(where: { $0.id == id }) else { return }
        await waitLatency()
        nextId += 1
        let port = PortEntry(
            id: nextId, computerId: id, guestPort: guestPort,
            hostPort: 40000 + guestPort % 9000, kind: kind, state: .open
        )
        computers[idx].ports.append(port)
        let name = computers[idx].name
        history.insert(HistoryEntry(
            id: "h-port-\(port.id)", timestamp: Date(), category: .boundary,
            computerId: id, computerName: name, isDroppedComputer: false,
            title: "Opened port \(guestPort) of \(name)", shortTitle: "Opened port \(guestPort)",
            kind: .fact, checkpointId: nil, revert: nil
        ), at: 0)
    }

    public func closePort(computer id: UInt64, portId: UInt64) async {
        guard let idx = computers.firstIndex(where: { $0.id == id }) else { return }
        await waitLatency()
        guard let p = computers[idx].ports.first(where: { $0.id == portId }) else { return }
        computers[idx].ports.removeAll { $0.id == portId }
        let name = computers[idx].name
        history.insert(HistoryEntry(
            id: "h-cport-\(portId)", timestamp: Date(), category: .boundary,
            computerId: id, computerName: name, isDroppedComputer: false,
            title: "Closed port \(p.guestPort) of \(name)", shortTitle: "Closed port \(p.guestPort)",
            kind: .fact, checkpointId: nil, revert: nil
        ), at: 0)
    }

    public func resolveLink(_ linkId: UInt64, approve: Bool) async {
        guard !busyLinkIds.contains(linkId), let link = links.first(where: { $0.id == linkId }) else { return }
        busyLinkIds.insert(linkId)
        await waitLatency()
        busyLinkIds.remove(linkId)
        links.removeAll { $0.id == linkId }
        let name = computerName(link.computerId)
        history.insert(HistoryEntry(
            id: "h-link-\(linkId)", timestamp: Date(), category: .boundary,
            computerId: link.computerId, computerName: name, isDroppedComputer: false,
            title: approve ? "Approved a browser sign-in link" : "Denied a browser sign-in link",
            shortTitle: approve ? "Approved sign-in link" : "Denied sign-in link",
            kind: .fact, checkpointId: nil, revert: nil
        ), at: 0)
    }

    public func addSecret(name: String, hosts: [String]) async -> Result<SecretEntry, String> {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure("Enter a name for the secret.") }
        guard !hosts.isEmpty else { return .failure("A secret needs at least one host under Sent only to.") }
        if secrets.contains(where: { $0.name.lowercased() == trimmed.lowercased() }) {
            return .failure("A secret with this name already exists. Choose another name.")
        }
        await waitLatency()
        nextId += 1
        let secret = SecretEntry(id: nextId, name: trimmed, allowedHosts: hosts, attachments: [])
        secrets.append(secret)
        selectedSecretId = secret.id
        history.insert(HistoryEntry(
            id: "h-sec-\(secret.id)", timestamp: Date(), category: .boundary,
            computerId: nil, computerName: nil, isDroppedComputer: false,
            title: "Added secret \(trimmed)", shortTitle: "Added secret \(trimmed)",
            kind: .fact, checkpointId: nil, revert: nil
        ), at: 0)
        pushToast(
            .success,
            "Secret \(trimmed) is ready. Computers get its placeholder, never its value.",
            copyableTitle: "Placeholder", copyableText: secret.placeholder
        )
        return .success(secret)
    }

    public func attachSecret(secretId: UInt64, computerId: UInt64, envVar: String) async {
        let clean = envVar.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let idx = secrets.firstIndex(where: { $0.id == secretId }) else { return }
        await waitLatency()
        let entry = SecretAttachmentEntry(secretId: secretId, computerId: computerId, envVar: clean)
        if !secrets[idx].attachments.contains(entry) {
            secrets[idx].attachments.append(entry)
            let sName = secrets[idx].name
            let cName = computerName(computerId)
            history.insert(HistoryEntry(
                id: "h-att-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .boundary,
                computerId: computerId, computerName: cName, isDroppedComputer: false,
                title: "Gave secret \(sName) to \(cName) as \(clean)",
                shortTitle: "Attached \(sName) as \(clean)", kind: .fact, checkpointId: nil,
                revert: .detachSecret(secret: secretId, computer: computerId)
            ), at: 0)
        }
    }

    public func detachSecret(secretId: UInt64, computerId: UInt64) async {
        guard let idx = secrets.firstIndex(where: { $0.id == secretId }) else { return }
        await waitLatency()
        secrets[idx].attachments.removeAll { $0.computerId == computerId }
        let sName = secrets[idx].name
        let cName = computerName(computerId)
        history.insert(HistoryEntry(
            id: "h-det-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .boundary,
            computerId: computerId, computerName: cName, isDroppedComputer: false,
            title: "Took secret \(sName) back from \(cName)",
            shortTitle: "Detached \(sName)", kind: .fact, checkpointId: nil, revert: nil
        ), at: 0)
    }

    public func verifyRecord(computer id: UInt64) async {
        guard let idx = computers.firstIndex(where: { $0.id == id }), !verifyingComputerIds.contains(id) else { return }
        verifyingComputerIds.insert(id)
        await waitLatency()
        verifyingComputerIds.remove(id)
        let count = (records[id] ?? []).count
        let checked = max(count, 1420)
        computers[idx].verifyResult = .intact(checkedLines: checked, headHash: "e7a9c41b8d02f431")
        verifyCheckedAtByComputer[id] = Date()
        let formatted = checked.formatted(.number.locale(Locale(identifier: "en_US_POSIX")))
        pushToast(.success, "Record intact · \(formatted) lines checked.")
    }

    public func copySSH(computer id: UInt64) async {
        guard let peer = computer(id) else { return }
        await waitLatency()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(peer.sshCommand, forType: .string)
        pushToast(.success, "Copied SSH command for \(peer.name).")
    }

    public func copyReceiptMarkdown(computer id: UInt64) async {
        guard let peer = computer(id), let span = scope(of: id).receiptSpan else { return }
        await waitLatency()
        let lines = scopedRecords(for: id)
        let md = "# Silo Receipt · \(peer.name) · \(span.spanText)\n\n" +
            lines.map { "- [\($0.tag)] \($0.summary)" }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        pushToast(.success, "Receipt copied.")
    }

    public func runNonDestructiveRevert(_ call: HistoryRevertCall) async {
        switch call {
        case .revokeHost(let c, let h): await revokeHost(computer: c, host: h)
        case .setNetworkMode(let c, let m): await setNetworkMode(computer: c, mode: m)
        case .detachSecret(let s, let c): await detachSecret(secretId: s, computerId: c)
        case .restoreCheckpoint: break // Must go through ConfirmedDestructiveAction
        }
    }

    // MARK: - Compile-Time Enforced Destructive Execution

    public func executeDestructive(_ confirmed: ConfirmedDestructiveAction) async -> Result<Void, String> {
        guard confirmed.historyEpoch == historyEpoch else {
            return .failure("The engine's state was rebuilt since this opened. Nothing changed.")
        }
        guard connection.isLive else {
            return .failure("Not connected to Silo's engine. Try again once connected.")
        }
        await waitLatency()
        switch confirmed.intent {
        case .stopComputer(let id, let name):
            if let i = computers.firstIndex(where: { $0.id == id }) {
                computers[i].state = .stopped
                history.insert(HistoryEntry(
                    id: "h-stop-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .lifecycle,
                    computerId: id, computerName: name, isDroppedComputer: false,
                    title: "Stopped \(name)", shortTitle: "Stopped", kind: .fact, checkpointId: nil, revert: nil
                ), at: 0)
            }
            return .success(())

        case .restoreCheckpoint(let id, let name, let cp):
            if let i = computers.firstIndex(where: { $0.id == id }) {
                computers[i].lastCheckpoint = cp
                scopeByComputer[id] = .live
                history.insert(HistoryEntry(
                    id: "h-rest-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .restore,
                    computerId: id, computerName: name, isDroppedComputer: false,
                    title: "Restored \(name) to checkpoint #\(cp)",
                    shortTitle: "Restored to #\(cp)", kind: .fact, checkpointId: cp, revert: nil
                ), at: 0)
            }
            return .success(())

        case .dropComputer(let id, let name):
            computers.removeAll { $0.id == id }
            droppedComputerNames[id] = name
            links.removeAll { $0.computerId == id }
            for i in secrets.indices {
                secrets[i].attachments.removeAll { $0.computerId == id }
            }
            if activeComputerId == id { route = .overview }
            history.insert(HistoryEntry(
                id: "h-drop-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .lifecycle,
                computerId: id, computerName: name, isDroppedComputer: true,
                title: "Dropped \(name)", shortTitle: "Dropped computer", kind: .fact, checkpointId: nil, revert: nil
            ), at: 0)
            return .success(())

        case .deleteSecret(let id, let name, _):
            secrets.removeAll { $0.id == id }
            if selectedSecretId == id { selectedSecretId = secrets.first?.id }
            history.insert(HistoryEntry(
                id: "h-dsec-\(Date().timeIntervalSince1970)", timestamp: Date(), category: .boundary,
                computerId: nil, computerName: nil, isDroppedComputer: false,
                title: "Deleted secret \(name)", shortTitle: "Deleted secret \(name)",
                kind: .fact, checkpointId: nil, revert: nil
            ), at: 0)
            return .success(())
        }
    }
}
