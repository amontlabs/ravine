import Foundation
import RavineClient

/// What quitting `Ravine.app` does when one or more computers are active (`quitting-the-mac-app`).
///
/// Stopping running computers is destructive (`kind-before-design`), so `.ask` is the default.
/// When zero computers are active and no operations are under way, quitting always stops an
/// app-launched engine cleanly without prompting.
public enum QuitBehavior: String, CaseIterable, Identifiable, Sendable {
    case ask = "ask"
    case keepRunning = "keep_running"
    case stopComputers = "stop_computers"

    public static let storageKey = "ravine.quitBehavior"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ask: "Ask every time"
        case .keepRunning: "Keep running in background"
        case .stopComputers: "Stop computers and quit"
        }
    }

    public var subtitle: String {
        switch self {
        case .ask: "Prompt when computers are running or paused."
        case .keepRunning: "Close Ravine and leave active computers running."
        case .stopComputers: "Stop active computers and the engine before quitting."
        }
    }

    public static func load(from defaults: UserDefaults = .standard) -> QuitBehavior {
        guard let raw = defaults.string(forKey: storageKey),
              let value = QuitBehavior(rawValue: raw)
        else { return .ask }
        return value
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.storageKey)
    }
}

/// Snapshot of computers and operations that are not idle when the user asks to quit.
public struct ActiveComputersSummary: Equatable, Sendable {
    public let running: [ComputerRow]
    public let paused: [ComputerRow]
    public let notObserved: [ComputerRow]
    public let settingUp: [ComputerRow]
    public let transitioning: [ComputerRow]
    public let operationsCount: Int

    public init(projection: RavineProjection) {
        var running: [ComputerRow] = []
        var paused: [ComputerRow] = []
        var notObserved: [ComputerRow] = []
        var settingUp: [ComputerRow] = []
        var transitioning: [ComputerRow] = []
        for computer in projection.computers {
            switch computer.state {
            case .stopped:
                break
            case .running:
                running.append(computer)
            case .paused:
                paused.append(computer)
            case .notObserved:
                notObserved.append(computer)
            case .settingUp:
                settingUp.append(computer)
            case .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
                transitioning.append(computer)
            }
        }
        self.running = running
        self.paused = paused
        self.notObserved = notObserved
        self.settingUp = settingUp
        self.transitioning = transitioning
        self.operationsCount = projection.operations.count
    }

    /// Computers that can accept `computers.stop` right now.
    public var stoppable: [ComputerRow] { running + paused + notObserved }

    /// Every computer that is not `.stopped`.
    public var allActive: [ComputerRow] { running + paused + notObserved + settingUp + transitioning }

    public var activeCount: Int { allActive.count }

    /// True when no computer is active and no engine operation is in flight.
    public var isIdle: Bool { activeCount == 0 && operationsCount == 0 }

    /// Whether "Stop Computers and Quit" can proceed without immediately hitting a setup blocker.
    public var hasSetupBlocker: Bool { !settingUp.isEmpty }

    public var headline: String {
        if activeCount == 0, operationsCount > 0 {
            return operationsCount == 1 ? "An operation is under way." : "\(operationsCount) operations are under way."
        }
        if activeCount == running.count {
            return activeCount == 1 ? "1 computer is running." : "\(activeCount) computers are running."
        }
        if activeCount == paused.count {
            return activeCount == 1 ? "1 computer is paused." : "\(activeCount) computers are paused."
        }
        if activeCount == settingUp.count {
            return activeCount == 1 ? "1 computer is setting up." : "\(activeCount) computers are setting up."
        }
        return activeCount == 1 ? "1 computer is active." : "\(activeCount) computers are active."
    }

    public var detail: String {
        var parts: [String] = []
        if !allActive.isEmpty {
            let shown = allActive.prefix(3).map(\.name)
            let names: String
            if allActive.count > 3 {
                names = "\(shown.joined(separator: ", ")) and \(allActive.count - 3) more"
            } else {
                names = shown.joined(separator: ", ")
            }
            parts.append("\(names): keep them running in the background or stop them before quitting Ravine.")
        } else {
            parts.append("Keep the engine running in the background or wait for it to finish before quitting Ravine.")
        }
        if !settingUp.isEmpty {
            parts.append(StopAllWords.settingUp(settingUp.map(\.name)))
        }
        return parts.joined(separator: "\n\n")
    }
}

/// Immediate plan computed when a quit is requested.
public enum QuitPlan: Equatable, Sendable {
    /// Not connected to a live engine: close the presenter, stop an app-launched engine that is still
    /// starting, then exit.
    case quitUnconnected
    /// Connected and completely idle: stop an app-launched engine cleanly, then exit.
    case stopIdleEngineAndQuit
    /// One or more computers are active and the preference is `.ask`.
    case prompt(ActiveComputersSummary)
    /// One or more computers are active and the effective preference is `.keepRunning`.
    case keepRunningAndQuit
    /// One or more computers are active, or may be for all the app knows, and the effective preference is
    /// `.stopComputers`.
    case stopComputersAndQuit
    /// Computers are being made from a recipe. Whatever the preference, no quit keeps that running: it is
    /// asked first, and `then` is what the quit does after a yes.
    indirect case confirmStopping([RecipeSetupRun.Making], then: QuitPlan)

    /// `making` are the computers being made from a recipe, which the engine does not know yet.
    public static func decide(
        isLive: Bool,
        projection: RavineProjection?,
        savedBehavior: QuitBehavior,
        override: QuitBehavior? = nil,
        making: [RecipeSetupRun.Making] = []
    ) -> QuitPlan {
        let plan = ofTheEngine(isLive: isLive, projection: projection, behavior: override ?? savedBehavior)
        return making.isEmpty ? plan : .confirmStopping(making, then: plan)
    }

    private static func ofTheEngine(isLive: Bool, projection: RavineProjection?, behavior: QuitBehavior) -> QuitPlan {
        let summary = projection.map(ActiveComputersSummary.init(projection:))
        guard isLive, let summary else {
            // An order to stop computers that may run is carried out, or said to fail: never let go in silence.
            return behavior == .stopComputers && summary?.isIdle != true ? .stopComputersAndQuit : .quitUnconnected
        }
        if summary.isIdle {
            return .stopIdleEngineAndQuit
        }
        switch behavior {
        case .ask: return .prompt(summary)
        case .keepRunning: return .keepRunningAndQuit
        case .stopComputers: return .stopComputersAndQuit
        }
    }
}

/// What a quit asks before it ends the making of computers from recipes.
public enum QuitMakingWords {
    public static func headline(_ making: [RecipeSetupRun.Making]) -> String {
        guard making.count == 1, let one = making.first else {
            return "\(making.count) computers are still being made from a recipe."
        }
        return "\(one.computer) is still being made from \(one.recipe)."
    }

    public static func detail(_ making: [RecipeSetupRun.Making]) -> String {
        making.count == 1 ? "Quitting now stops it." : "\(making.map(\.computer).joined(separator: ", ")): quitting now stops them."
    }
}

/// User's response to the quit confirmation dialog.
public enum QuitPromptChoice: Equatable, Sendable {
    case keepRunning(remember: Bool)
    case stopComputers(remember: Bool)
    case cancel
}

/// Outcome of resolving a `QuitPromptChoice`: the next step and any updated preference to persist.
/// Cancelling never writes a preference (`CancelNeverSavesPref`).
public struct QuitPromptResolution: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case cancel
        case keepRunningAndQuit
        case stopComputersAndQuit
    }

    public let action: Action
    public let newSavedBehavior: QuitBehavior?

    public static func resolve(_ choice: QuitPromptChoice) -> QuitPromptResolution {
        switch choice {
        case .cancel:
            return QuitPromptResolution(action: .cancel, newSavedBehavior: nil)
        case .keepRunning(let remember):
            return QuitPromptResolution(
                action: .keepRunningAndQuit,
                newSavedBehavior: remember ? .keepRunning : nil
            )
        case .stopComputers(let remember):
            return QuitPromptResolution(
                action: .stopComputersAndQuit,
                newSavedBehavior: remember ? .stopComputers : nil
            )
        }
    }
}

/// Termination state machine for `RavineAppDelegate`.
///
/// Tracks the full quit lifecycle (`.running` -> `.asking` / `.stoppingComputers` /
/// `.stoppingEngine` / `.quittingApp` -> `.replied`). Cancelling or recovering from a stop failure
/// returns cleanly to `.running` so a later Quit works again. A second Quit while stopping always
/// escapes immediately (`.quitNow`).
public enum TerminationPhase: Equatable, Sendable {
    case running
    /// Waiting on the user's answer in the quit prompt.
    case asking
    /// Submitting and waiting on `computers.stop` for active computers.
    case stoppingComputers
    /// Stopping an idle app-launched engine and waiting for it to release its lock.
    case stoppingEngine
    /// Closing the presenter's connections before replying `true` to AppKit.
    case quittingApp
    /// AppKit was told to quit (`true`). Terminal state.
    case replied

    /// What a Quit request should do next.
    public enum QuitStep: Equatable, Sendable {
        /// First Quit from `.running`: inspect engine state and run the quit flow (`.terminateLater`).
        case beginQuit
        /// Second Quit while stopping (or already replied): quit immediately (`.terminateNow`).
        case quitNow
        /// A Quit arrived while the prompt is already open: keep waiting (`.terminateLater`).
        case alreadyAsking
    }

    public mutating func askToQuit() -> QuitStep {
        switch self {
        case .running:
            self = .quittingApp
            return .beginQuit
        case .asking:
            return .alreadyAsking
        case .stoppingComputers, .stoppingEngine, .quittingApp, .replied:
            self = .replied
            return .quitNow
        }
    }

    public mutating func enterAsking() -> Bool {
        guard self == .quittingApp else { return false }
        self = .asking
        return true
    }

    public mutating func enterStoppingComputers() -> Bool {
        guard self == .quittingApp || self == .asking else { return false }
        self = .stoppingComputers
        return true
    }

    public mutating func enterStoppingEngine() -> Bool {
        guard self == .quittingApp || self == .stoppingComputers else { return false }
        self = .stoppingEngine
        return true
    }

    public mutating func enterQuittingApp() -> Bool {
        guard self == .asking || self == .stoppingComputers || self == .stoppingEngine || self == .quittingApp else {
            return false
        }
        self = .quittingApp
        return true
    }

    /// Cancels an active quit (user clicked Cancel or stop failed -> Stay Open), returning to
    /// `.running` so AppKit is answered `false` once.
    public mutating func cancel() -> Bool {
        switch self {
        case .asking, .stoppingComputers, .stoppingEngine, .quittingApp:
            self = .running
            return true
        case .running, .replied:
            return false
        }
    }

    /// Finishes quitting: returns `true` only once while quitting/stopping so AppKit is answered
    /// `true` exactly once.
    public mutating func reply() -> Bool {
        switch self {
        case .asking, .stoppingComputers, .stoppingEngine, .quittingApp:
            self = .replied
            return true
        case .running, .replied:
            return false
        }
    }
}

/// Outcome of stopping all active computers before quitting Ravine.
public enum StopAllOutcome: Equatable, Sendable {
    /// Every computer reached `.stopped` and no operations remain in flight.
    case allStopped
    /// Cancelled by the caller (e.g. Cancel button or a second `⌘Q`).
    case cancelled
    /// Stopping could not finish cleanly; `reason` names the computer and cause.
    case failed(String)
}

/// Why computers could not all be stopped, whoever stops them.
private enum StopAllWords {
    static let lostConnection = "Lost connection to Ravine's engine."
    static let otherHistory = "Ravine's engine switched to a different history while stopping computers."

    static func settingUp(_ names: [String]) -> String {
        "\(names.joined(separator: ", ")) \(names.count == 1 ? "is" : "are") still setting up and cannot be stopped until setup finishes."
    }
}

extension QuitPlan {
    /// How a presenter closes to carry this out; nil while something is still to be asked. An engine out of reach
    /// is waited for only to stop computers that may run: `stopAll` reaches for it until the time is over, where
    /// `stopIdle` lets it be.
    public var presenterQuitMode: PresenterQuitMode? {
        switch self {
        case .quitUnconnected, .stopIdleEngineAndQuit: .stopIdle
        case .keepRunningAndQuit: .detach
        case .stopComputersAndQuit: .stopAll
        case .prompt, .confirmStopping: nil
        }
    }
}

extension PresenterBridge {
    /// Closes as `plan` says, and says what a stop came to. The bridge is closed whatever it says: a
    /// person who stays has the fleet reopen another. `cancelled`, with nothing closed, for a plan
    /// that is still to be asked about.
    public func close(carryingOut plan: QuitPlan, within limit: Duration) async -> StopAllOutcome {
        guard let mode = plan.presenterQuitMode else { return .cancelled }
        let settingUp = computersNow(of: .local).filter { $0.state == .settingUp }.map(\.name)
        let ms = Self.milliseconds(limit)
        // The clock the presenter measures its time by, begun before it does.
        let began = SuspendingClock.now
        do throws(RavineError) {
            try await close(quitMode: mode, timeoutMs: ms)
            return .allStopped
        } catch {
            return .failed(Self.whyNotStopped(error, settingUp: settingUp, isTimeOver: SuspendingClock.now - began >= .milliseconds(Int64(ms))))
        }
    }

    /// `limit` as the presenter takes it: none for less than none, and the most it takes for more.
    nonisolated static func milliseconds(_ limit: Duration) -> UInt32 {
        // No more seconds than that are looked at, whose milliseconds an `Int64` holds.
        let seconds = min(max(limit.components.seconds, -1), Int64(UInt32.max))
        return UInt32(clamping: seconds * 1_000 + limit.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Why a close stopped not everything. The presenter has one code for a computer that is being set up, which it
    /// finds at once and waits for no longer, and for a time that is over: whether it is tells them apart.
    /// `settingUp` names those that were being set up as the close began: one that began since is not among them.
    nonisolated static func whyNotStopped(_ error: RavineError, settingUp: [String], isTimeOver: Bool) -> String {
        switch error.code {
        case .engineUnreachable: UserText.notConnected
        case .historyChanged: StopAllWords.otherHistory
        case .outcomeUnknown: StopAllWords.lostConnection
        case .operationUnderWay where isTimeOver: "Timed out waiting for every computer to stop."
        case .operationUnderWay where !settingUp.isEmpty: StopAllWords.settingUp(settingUp)
        default: error.userMessage
        }
    }
}

/// What a quit does once nothing is left to ask. This Mac's engine and the remote hosts end side by
/// side: either can wait on another process for as long as the caller lets the quit last, and
/// neither may take the other's time. Remote engines are their hosts' own and go on running. A computer
/// being made from a recipe is not: nothing is left to hear the program that makes it.
@MainActor
public enum QuitWork {
    /// Stops an engine this app launched if it is idle, waits for its exit, and closes every
    /// connection (`PresenterBridge`, remote host tasks/registry writes, and recipe runs).
    public static func stopEngine(
        fleet: FleetStore,
        within limit: Duration = .seconds(2),
        waitForEngineExit: @MainActor () async -> Void
    ) async {
        async let remoteHosts: Void = fleet.stopRemoteHosts()
        async let recipes: Void = fleet.stopRecipeRuns()
        let outcome = await fleet.bridge.close(carryingOut: .stopIdleEngineAndQuit, within: limit)
        if outcome == .allStopped { await waitForEngineExit() }
        await remoteHosts
        await recipes
    }

    /// Stops every active computer on this Mac's engine (and then the app-launched engine if idle)
    /// by closing `fleet.bridge` with `.stopAll`, after cancelling in-flight recipe runs. Does not
    /// tear down `fleet`'s remote tasks unless the caller finishes quitting, so a user who chooses
    /// "Stay Open" after a failure can call `fleet.reopenBridge()` and keep working.
    public static func stopComputers(
        fleet: FleetStore,
        within limit: Duration = .seconds(20)
    ) async -> StopAllOutcome {
        await fleet.stopRecipeRuns()
        return await fleet.bridge.close(carryingOut: .stopComputersAndQuit, within: limit)
    }

    /// Quits while not connected to this Mac's engine: an engine of this app may still be starting.
    /// Stops it if it is idle (or ends a starting child that never answered), waits for its exit,
    /// and closes every connection.
    public static func stopUnconnectedEngine(
        fleet: FleetStore,
        launcher: EngineLauncher,
        within limit: Duration
    ) async {
        async let engine: Void = launcher.stopIdleEngine(within: limit)
        await leaveEngine(fleet: fleet, within: limit)
        await engine
    }

    /// Closes every connection and leaves every engine running.
    public static func leaveEngine(
        fleet: FleetStore,
        within limit: Duration = .seconds(2)
    ) async {
        async let remoteHosts: Void = fleet.stopRemoteHosts()
        async let recipes: Void = fleet.stopRecipeRuns()
        _ = await fleet.bridge.close(carryingOut: .keepRunningAndQuit, within: limit)
        await remoteHosts
        await recipes
    }
}
