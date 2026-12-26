import Foundation
import RavineClient

// What a presenter says, as the types the views draw: a view shows the same whether a store or a presenter read
// it.

extension PresenterHost {
    public var connectionState: ConnectionState {
        switch phase {
        case .live: .live
        // Nothing was reached yet, and nothing failed.
        case .connecting: .disconnected(lastError: nil)
        case .disconnected: .disconnected(lastError: PresenterBridge.failure(code))
        case .resyncing:
            switch reason {
            case .none, .reconnected: .resyncing(reason: .reconnected)
            case .outcomeUnknown: .resyncing(reason: .outcomeUnknown)
            case .historyChanged: .resyncing(reason: .historyMismatch)
            case .sessionEvicted: .resyncing(reason: .sessionEvicted)
            }
        }
    }

    /// The computers of the state shown, as the lists of computers take them.
    public var summary: FleetSummary {
        let rows = (computers ?? []).map { computer in
            FleetComputerSummary(
                id: computer.id, name: computer.name, state: computer.state, networkMode: computer.networkMode, sshAlias: nil,
                waitingLinkCount: computer.waitingLinks, recentRefusedCount: computer.refused ?? 0, hasRecentGap: computer.hasGap ?? false,
                hasVerifyFailure: computer.check?.isUnchecked == false || computer.damagedAbove != nil, pauseCause: computer.pauseCause,
                waitingAskCount: computer.waitingAsks, askRevision: computer.askRevision)
        }
        return FleetSummary(
            computers: rows, totalWaitingLinks: rows.reduce(0) { $0 + $1.waitingLinkCount }, secretCount: secrets ?? 0,
            recorderState: recorderState, recorderLag: recorderLag,
            totalWaitingAsks: rows.reduce(0) { $0 + $1.waitingAskCount }, heldAsks: heldAsks)
    }
}

extension PresenterFleet {
    public var baseImageStatus: BaseImageStatus? {
        guard let image, let state = image["state"]?.stringValue.flatMap(BaseImageStatus.State.init) else { return nil }
        return BaseImageStatus(
            state: state,
            downloadedBytes: (image["downloaded_bytes"] ?? image["downloadedBytes"])?.uint64Value ?? 0,
            totalBytes: (image["total_bytes"] ?? image["totalBytes"])?.uint64Value ?? 0,
            image: image["image"]?.stringValue ?? "",
            message: image["message"]?.stringValue ?? "")
    }
}

extension VerifyPin {
    /// What the last check of a record found, in the words `ComputerFeed` says it.
    public init(_ check: PresenterCheck) {
        let failure = check.failure.flatMap(RavineErrorCode.init(engineName:))
        self.init(
            seq: check.badSeq, message: failure?.userMessage ?? check.badSeq.map { "Failed at seq \($0)" } ?? "Record failed verification",
            checkedLines: check.checkedLines, couldNotCheck: check.isUnchecked)
    }
}

extension ActionPhase {
    fileprivate init(_ action: PresenterAction) {
        self = switch action.phase {
        case .sending: .sending
        case .accepted(let op?): .waitingOp(op, accepted: action.accepted, reaching: nil)
        case .accepted(nil): .waitingState(accepted: action.accepted, reaching: nil)
        case .unknownOutcome: .unknownOutcome(lostAfter: 0)
        }
    }
}

extension ActionStates {
    /// What a presenter says is under way and how the last ones ended.
    public init(_ actions: PresenterActions) {
        var ended: [(ActionEnded, isPast: Bool)] = []
        for action in actions.ended {
            guard let of = UserAction(engineCall: action.call), let end = action.end else { continue }
            let how: ActionEnd = switch end {
            case .done: .done(action.accepted)
            case .refused(let code): .refused(.failed(code, message: code.engineName ?? ""))
            case .failed(let code): .failed(code)
            case .unknown: .unknown
            }
            ended.append((ActionEnded(id: ActionID(value: action.id), key: of.key, kind: of.kind, end: how), action.isPast))
        }
        let underWay = actions.underWay.compactMap { action -> ActionUnderWay? in
            guard let of = UserAction(engineCall: action.call) else { return nil }
            return ActionUnderWay(
                id: ActionID(value: action.id), key: of.key, kind: of.kind, connectionId: 0, phase: ActionPhase(action),
                intent: of.ghostIntent(closingGuestPort: action.guestPort, revokedHost: action.host))
        }
        self.init(ended: ended, underWay: underWay)
    }
}

extension ImportStatus {
    /// Nil for one that ended and does not say how.
    init?(_ said: PresenterImport) {
        switch said.state {
        case .copying: self = .copying(op: said.op)
        case .unseen: self = .unseen
        case .ended:
            guard let ended = said.ended else { return nil }
            self = .ended(ended)
        }
    }
}

extension LoadState {
    /// What was read last of what the window shows, which goes on being read while it is shown.
    init(_ kept: PresenterKept<Value>) {
        switch (kept.code, kept.value) {
        case (.notSupportedInMvp?, _): self.init(answer: .unsupported(reason: RavineErrorCode.notSupportedInMvp.userMessage))
        case (let code?, let value): self.init(answer: .failed(.failed(code, message: code.engineName ?? ""), kept: value))
        case (nil, let value?): self.init(value: value)
        case (nil, nil):
            self.init()
            // The first answer is on its way. No number is given to it: none is waited for here.
            if kept.isShown { _ = ask(full: false) { ReadNumber(value: 0) } }
        }
    }
}

extension GrainProjection {
    init(_ columns: [PresenterGrainColumn]) {
        self.init(columnCount: columns.count)
        for (i, column) in columns.enumerated() {
            densities[0][i] = column.counts.model
            densities[1][i] = column.counts.tool
            densities[2][i] = column.counts.file
            densities[3][i] = column.counts.host
            densities[4][i] = column.counts.report
            denied[i] = column.isDenied
            control[i] = column.isControl
            unreadable[i] = column.isUnreadable
            gap[i] = column.isGap
        }
    }
}

extension ApertureKind {
    /// `RavineLineKind` numbers the kinds as this does.
    fileprivate init?(line kind: UInt32) {
        guard let of = UInt8(exactly: kind).flatMap(ApertureKind.init(rawValue:)) else { return nil }
        self = of
    }
}

extension ApertureParticle {
    fileprivate init?(_ of: PresenterParticle) {
        guard let kind = ApertureKind(line: of.kind) else { return nil }
        self.init(seq: of.seq, computerId: of.computer, kind: kind, u: of.u, v: of.v, summary: of.summary)
    }
}

extension StratumProfile {
    init(_ counts: PresenterStratumCounts, _ particles: [PresenterParticle]) {
        func count(_ kind: ApertureKind) -> Int {
            let idx = Int(kind.rawValue)
            return counts.ofKind.indices.contains(idx) ? counts.ofKind[idx] : 0
        }
        self.init(
            modelCount: count(.model), toolCount: count(.tool), fileCount: count(.file), hostCount: count(.host),
            refusedCount: count(.denied), reportCount: count(.report), gapCount: count(.gap),
            unreadableCount: count(.unreadable), isIdle: counts.isIdle, hasRecentGap: counts.hasGap,
            liveParticles: particles.compactMap(ApertureParticle.init), overflowCount: counts.overflow,
            nextChangeNs: counts.nextChangeNs)
    }
}

extension ReceiptApertureSlots {
    init(_ counts: PresenterStratumCounts, _ slots: [PresenterReceiptSlot]) {
        func count(_ kind: ApertureKind) -> Int {
            let idx = Int(kind.rawValue)
            return counts.ofKind.indices.contains(idx) ? counts.ofKind[idx] : 0
        }
        self.init(
            slots: slots.compactMap { slot in ApertureKind(line: slot.kind).map { Slot(kind: $0, u: Double(slot.u), v: Double(slot.v)) } },
            counts: Dictionary(uniqueKeysWithValues: ApertureKind.allCases.map { ($0, count($0)) }), total: counts.total)
    }
}

extension HostEntry {
    var presenterConfig: PresenterHostConfig { .server(name: name, endpoint) }
}

extension PresenterView.Scope {
    public init(_ span: ReceiptSpan) { self.init(from: span.from, to: span.to) }
}

extension PresenterView.Lens {
    public init(_ lens: ComputerLens) {
        switch lens {
        case .record: self = .record
        case .diff: self = .diff
        case .network: self = .network
        case .traffic: self = .traffic
        }
    }
}

extension PresenterHistoryRow {
    public var historyCategory: HistoryCategory? { HistoryCategory(rawValue: category) }

    public var time: Date? { timeNs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1_000_000_000) } }

    public var historySource: HistorySource {
        if let lineSeq { return .record(lineSeq: lineSeq, of: recordOf) }
        return .liveEvent
    }

    public var entryId: String {
        if let history { return "\(history):\(seq)" }
        if let lineSeq { return "line:\(recordOf.map { "c\($0)" } ?? "engine"):\(lineSeq)" }
        return "event:\(seq)"
    }

    /// What takes it back in `history`, that of the state shown; nil when nothing does.
    public func revertAction(in history: String) -> HistoryRevertAction? {
        revert.flatMap { HistoryRevertAction(engineCall: $0, history: history) }
    }

    /// Converts this wire row into a `HistoryEntry` matching `HistoryBuilder`'s shape.
    public func historyEntry(in currentHistory: String?) -> HistoryEntry? {
        guard let category = historyCategory else { return nil }
        let revert: HistoryRevertAction? = if let history, history == currentHistory {
            revertAction(in: history)
        } else {
            nil
        }
        return HistoryEntry(
            id: entryId, eventSeq: seq, time: time, computer: computer, category: category,
            title: title, kind: .fact, source: historySource,
            revert: revert)
    }
}

extension PresenterSinceCheckpoint {
    private static let diskSource = JSONValue.object(["outside": .string("disk_tap")])
    private static let otherSources: [JSONValue] = [
        .object(["outside": .string("boundary")]),
        .object(["inside": .string("kernel_ring")]),
        .object(["inside": .string("cli_report")]),
    ]

    /// Decoded `RecordLine`s for `fileChanges`, oldest first.
    public var fileChangeLines: [RecordLine] {
        fileChanges.compactMap { if case .line(let line) = $0.entry { line } else { nil } }
    }

    /// Decoded `RecordLine`s for `fileGaps`, oldest first.
    public var fileGapLines: [RecordLine] {
        fileGaps.compactMap { if case .line(let line) = $0.entry { line } else { nil } }
    }

    /// Whether what a gap with `fields` lacks may be a change of a file: false only when the record
    /// says it is of a source that reports none, by the source it names or by its count in `otherCounts`.
    public func mayHideFiles(_ fields: [String: JSONValue]) -> Bool {
        if let source = fields["source"] {
            if source == Self.diskSource { return true }
            if Self.otherSources.contains(source) { return false }
        }
        guard case .object(let count)? = fields["count"], let id = count["id"]?.uint64Value else { return true }
        return !otherCounts.contains(id)
    }
}
