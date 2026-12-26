import AppKit
import Foundation
import Observation
import RavineAppCore
import RavineClient

extension ActiveView {
    var dockHost: DockHost {
        switch self {
        case .overview: .overview
        case .computer(let id): .computer(id)
        }
    }
}

extension WindowState {
    /// Which dock host is currently valid for `projection`, or `nil` before any projection.
    func dockHost(in projection: RavineProjection?) -> DockHost? {
        visibleDockHost(in: projection)?.dockHost
    }
}

extension ConnectionState {
    /// The mark of the connection to the engine.
    var connectionMark: EngineConnection {
        switch self {
        case .live: .connected
        case .syncing, .resyncing: .connecting
        case .disconnected: .disconnected
        }
    }
}

extension PresenterBridge {
    /// The mark of the connection to `host` (or the host shown).
    func connectionMark(on host: HostID? = nil) -> EngineConnection {
        connectionState(on: host).connectionMark
    }

    /// The mark of the connection to the host shown.
    var connectionMark: EngineConnection { connectionMark(on: nil) }

    /// The name of a computer the engine's state holds or held in this history, including one
    /// dropped before the app started (from `historyNames` when known).
    func computerName(_ id: UInt64, historyNames: [UInt64: String], on host: HostID? = nil) -> String? {
        computerName(id, on: host) ?? historyNames[id]
    }
}

/// Observable clock bumped whenever an aperture's `nextChangeNs` passes so aperture views redraw
/// without timer polling.
@MainActor @Observable
final class ApertureClock {
    private(set) var tick: UInt64 = 0

    func advance() { tick &+= 1 }
}

@MainActor
enum FleetFollow {
    static let pollSeconds: Double = 4
    static let clock = ApertureClock()

    /// Has the records of every running computer read on `bridge` while `isShown` holds and `host` is live, until
    /// cancelled. Each caller asks for itself: they are read for as long as one does.
    static func follow(bridge: PresenterBridge, host: HostID, while isShown: @MainActor () -> Bool) async {
        let reader = UUID()
        defer { bridge.readRecords(false, for: reader) }
        while !Task.isCancelled && bridge.connectionState(on: host).isLive {
            bridge.readRecords(isShown(), for: reader)
            do { try await Task.sleep(for: .seconds(pollSeconds)) } catch { return }
        }
    }

    struct ClockEntry: Equatable {
        let id: UInt64
        let nextChangeNs: Int64?
    }

    static var isVisible: Bool {
        (RavineMainWindow.current ?? NSApp.mainWindow)?.occlusionState.contains(.visible) ?? false
    }

    static func apertureClockKey(
        bridge: PresenterBridge,
        on host: HostID? = nil,
        nowNs: Int64 = GrainBenchClock.nowNs()
    ) -> [ClockEntry] {
        _ = clock.tick
        let resolved = host ?? bridge.shownHost
        let computers = resolved.flatMap { bridge.host($0)?.summary.computers } ?? bridge.fleetSummary.computers
        return computers.map { computer in
            let next = try? bridge.stratumCounts(computer: computer.id, nowNs: nowNs, on: resolved).nextChangeNs
            return ClockEntry(id: computer.id, nextChangeNs: next)
        }
    }

    static func nextApertureChange(
        bridge: PresenterBridge,
        on host: HostID? = nil,
        nowNs: Int64 = GrainBenchClock.nowNs()
    ) -> Int64? {
        let resolved = host ?? bridge.shownHost
        let computers = resolved.flatMap { bridge.host($0)?.summary.computers } ?? bridge.fleetSummary.computers
        return computers.compactMap { computer in
            try? bridge.stratumCounts(computer: computer.id, nowNs: nowNs, on: resolved).nextChangeNs
        }.min()
    }
}

/// Why there is no state of an engine to show yet.
enum EngineWait: Equatable {
    /// This Mac's engine is slow to start.
    case starting
    /// This Mac's engine does not run.
    case notRunning
    /// The server does not answer. Starting an engine on this Mac would change nothing.
    case outOfReach(String)
    case failed(String)

    static func of(_ error: RavineError?, on host: HostID) -> EngineWait {
        if error == .stillStarting { return .starting }
        switch error {
        case nil, .failed(.engineUnreachable, _)?: return host.isRemote ? .outOfReach(host.displayName) : .notRunning
        case let error?: return .failed(error.userMessage)
        }
    }
}
