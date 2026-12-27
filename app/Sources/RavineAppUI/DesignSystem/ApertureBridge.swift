import RavineAppCore
import RavineClient

// Bridges `RavineAppCore`'s per-computer feed, fleet summary and receipt slots to the
// store-independent `ApertureModel` drawn by `ApertureRenderer`.

extension ApertureLifecycle {
    init(_ state: ComputerState) {
        switch state {
        case .running: self = .running
        case .paused: self = .paused
        case .stopped: self = .stopped
        case .notObserved: self = .notObserved
        case .starting, .stopping, .pausing, .resuming, .restoring, .settingUp, .dropping:
            self = .transitional
        }
    }
}

extension ApertureBoundaryMode {
    init(_ mode: NetworkMode) {
        switch mode {
        case .closed: self = .closed
        case .limited: self = .limited
        case .open: self = .open
        }
    }
}

extension ApertureParticleKind {
    init(_ kind: ApertureKind) {
        switch kind {
        case .model: self = .model
        case .tool: self = .tool
        case .file: self = .file
        case .host, .denied: self = .host
        case .report: self = .report
        case .gap: self = .gap
        case .unreadable: self = .unreadable
        }
    }
}

extension ApertureParticleItem {
    init(_ particle: ApertureParticle) {
        self.init(
            seq: particle.seq,
            kind: ApertureParticleKind(particle.kind),
            u: particle.u,
            v: particle.v,
            isDenied: particle.isDenied,
            isReport: particle.isReport,
            isGap: particle.isGap,
            isUnreadable: particle.isUnreadable,
            summary: particle.summary
        )
    }

    init(_ slot: ReceiptApertureSlots.Slot, index: Int = 0) {
        let kind = ApertureParticleKind(slot.kind)
        self.init(
            seq: nil,
            kind: kind,
            u: slot.u,
            v: slot.v,
            isDenied: slot.kind == .denied,
            isReport: slot.kind == .report,
            isGap: slot.kind == .gap,
            isUnreadable: slot.kind == .unreadable,
            summary: kind.title
        )
    }
}

extension ApertureModel {
    /// The aperture of a computer as it is now, or as it was last read while the app is not
    /// `connected` to its engine. `waiting` counts what waits for the owner: the requests it holds and
    /// its links.
    init(computer: ComputerRow, profile: StratumProfile, waiting: Int, connected: Bool = true) {
        self.init(
            live: computer.id, name: computer.name, state: computer.state, stateWord: computer.stateWord, mode: computer.networkMode,
            isWaiting: waiting > 0, profile: profile, connected: connected)
    }

    /// The same from the fleet's summary, for the lists of computers.
    init(summary: FleetComputerSummary, profile: StratumProfile, waiting: Int, connected: Bool = true) {
        self.init(
            live: summary.id, name: summary.name, state: summary.state, stateWord: summary.stateWord, mode: summary.networkMode,
            isWaiting: waiting > 0, profile: profile, connected: connected)
    }

    /// `StratumProfile.liveParticles` is stored newest-first; `ApertureRenderer` fades particles
    /// oldest-first so the newest sits at full contrast, hence the reversal here.
    private init(
        live id: UInt64, name: String, state: ComputerState, stateWord: String, mode: NetworkMode, isWaiting: Bool,
        profile: StratumProfile, connected: Bool
    ) {
        self.init(
            computerId: id,
            computerName: name,
            lifecycle: ApertureLifecycle(state),
            boundaryMode: ApertureBoundaryMode(mode),
            isConnected: connected,
            stateWord: stateWord,
            modelCount: profile.modelCount,
            toolCount: profile.toolCount,
            fileCount: profile.fileCount,
            hostCount: profile.hostCount + profile.refusedCount,
            refusedCount: profile.refusedCount,
            reportCount: profile.reportCount,
            gapCount: profile.gapCount,
            unreadableCount: profile.unreadableCount,
            isIdle: profile.isIdle,
            isWaiting: isWaiting,
            hasRecentGap: profile.hasRecentGap,
            particles: Self.orderedOldestFirst(profile.liveParticles),
            overflowCount: profile.overflowCount
        )
    }

    /// Frozen Receipt aperture from `ReceiptApertureSlots`.
    init(
        computer: ComputerRow,
        receipt: ReceiptApertureSlots,
        spanText: String
    ) {
        self.init(
            computerId: computer.id,
            computerName: computer.name,
            lifecycle: ApertureLifecycle(computer.state),
            boundaryMode: ApertureBoundaryMode(computer.networkMode),
            modelCount: receipt.counts[.model, default: 0],
            toolCount: receipt.counts[.tool, default: 0],
            fileCount: receipt.counts[.file, default: 0],
            hostCount: receipt.counts[.host, default: 0] + receipt.counts[.denied, default: 0],
            refusedCount: receipt.counts[.denied, default: 0],
            reportCount: receipt.counts[.report, default: 0],
            gapCount: receipt.counts[.gap, default: 0],
            unreadableCount: receipt.counts[.unreadable, default: 0],
            isIdle: receipt.total == 0,
            isWaiting: false,
            hasRecentGap: receipt.hasGap,
            isReceipt: true,
            receiptSpanText: spanText,
            particles: receipt.slots.enumerated().map { ApertureParticleItem($0.element, index: $0.offset) },
            overflowCount: receipt.overflowCount
        )
    }

    private static func orderedOldestFirst(_ particles: [ApertureParticle]) -> [ApertureParticleItem] {
        particles
            .sorted { $0.seq < $1.seq }
            .map(ApertureParticleItem.init)
    }
}

/// The aperture of a computer in the lists of the shell.
@MainActor
enum ShellAperture {
    static func model(
        _ computer: FleetComputerSummary,
        waiting: Int? = nil,
        in bridge: PresenterBridge,
        on host: HostID? = nil,
        nowNs: Int64 = GrainBenchClock.nowNs()
    ) -> ApertureModel {
        _ = FleetFollow.clock.tick
        let profile = (try? bridge.stratumCounts(computer: computer.id, nowNs: nowNs, on: host)) ?? .empty
        return ApertureModel(
            summary: computer,
            profile: profile,
            waiting: waiting ?? bridge.waitingByComputer(on: host)[computer.id, default: 0],
            connected: bridge.connectionState(on: host).isConnected)
    }
}
