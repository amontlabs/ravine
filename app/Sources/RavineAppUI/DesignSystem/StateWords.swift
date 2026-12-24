import Foundation
import RavineAppCore
import RavineClient

extension ComputerState {
    /// The state in plain words, shown beside the mark and read by VoiceOver. `cause` is why it is
    /// paused, when nobody asked for it.
    func title(_ cause: PauseCause?) -> String {
        switch self {
        case .settingUp: "Setting up"
        case .stopped: "Stopped"
        case .starting: "Starting"
        case .running: "Running"
        case .stopping: "Stopping"
        case .pausing: "Pausing"
        case .paused: DesignCopy.StateWord.paused(cause)
        case .resuming: "Resuming"
        case .dropping: "Dropping"
        case .restoring: "Restoring"
        case .notObserved: "Not observed"
        }
    }
}

extension DesignCopy.StateWord {
    /// Paused, and why when nobody asked for it.
    static func paused(_ cause: PauseCause?) -> String {
        switch cause {
        case .diskFull: pausedDiskFull
        case .diskFailed: pausedDiskFailed
        case nil: paused
        }
    }
}

extension ComputerState {
    /// The state in few words, for a narrow place beside its mark: the mark's two bars say that it is
    /// paused, and the words why. What is written so gives `workbenchWord` as its tooltip and to
    /// VoiceOver.
    func wordBesideMark(_ cause: PauseCause?) -> String {
        guard self == .paused, let cause else { return workbenchWord(cause) }
        return switch cause {
        case .diskFull: DesignCopy.StateWord.diskFull
        case .diskFailed: DesignCopy.StateWord.diskFailed
        }
    }
}

extension ComputerState {
    /// Exact workbench state wording (`DesignCopy.StateWord.*`). `cause` is why it is paused, when
    /// nobody asked for it.
    func workbenchWord(_ cause: PauseCause?) -> String {
        switch self {
        case .running: DesignCopy.StateWord.running
        case .paused: DesignCopy.StateWord.paused(cause)
        case .stopped: DesignCopy.StateWord.stopped
        case .settingUp: DesignCopy.StateWord.settingUp
        case .starting: DesignCopy.StateWord.starting
        case .restoring: DesignCopy.StateWord.restoring
        case .stopping: DesignCopy.StateWord.stopping
        case .dropping: DesignCopy.StateWord.dropping
        case .pausing: DesignCopy.Progress.pause + "…"
        case .resuming: DesignCopy.Progress.resume + "…"
        case .notObserved: DesignCopy.StateWord.notObserved
        }
    }
}

extension ComputerRow {
    /// Its state in the workbench's words, with why it is paused when nobody asked for it.
    var stateWord: String { state.workbenchWord(pauseCause) }
    var stateWordBesideMark: String { state.wordBesideMark(pauseCause) }
}

extension FleetComputerSummary {
    var stateWord: String { state.workbenchWord(pauseCause) }
    var stateWordBesideMark: String { state.wordBesideMark(pauseCause) }
}

extension NetworkMode {
    var title: String {
        switch self {
        case .open: "Open"
        case .limited: "Limited"
        case .closed: "Closed"
        }
    }

    var symbol: String {
        switch self {
        case .open: "globe"
        case .limited: "shield"
        case .closed: "wifi.slash"
        }
    }

    /// What the mode lets the computer reach, in six words or fewer: the tooltip. Even an open
    /// computer never reaches the local network or the Mac.
    var summary: String { summary(services: 0) }

    /// The same for a computer granted `services` ports of your Mac, which it reaches in every
    /// mode: the line says so in place of claiming it reaches nothing of the Mac.
    func summary(services: Int) -> String {
        let granted = services == 1 ? DesignCopy.Hosts.modeServicesOne : DesignCopy.Hosts.modeServicesMany
        let tail = CopyTemplate.fill(granted, ["n": String(services)])
        switch self {
        case .open: return services == 0 ? "Public internet; no LAN or Mac" : "Public internet; no LAN; \(tail)"
        case .limited: return services == 0 ? "Only listed hosts; no LAN" : "Only listed hosts; no LAN; \(tail)"
        case .closed: return services == 0 ? "No network access" : "No internet; \(tail)"
        }
    }
}

/// Whether the app is talking to Ravine's engine.
enum EngineConnection: Sendable, CaseIterable {
    case connected, connecting, disconnected

    var title: String {
        switch self {
        case .connected: "Connected"
        case .connecting: "Connecting"
        case .disconnected: "Disconnected"
        }
    }
}
