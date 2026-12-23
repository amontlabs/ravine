import RavineAppCore
import RavineClient
import SwiftUI

// MARK: - Computer state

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

extension ComputerRow {
    /// Its state in the workbench's words, with why it is paused when nobody asked for it.
    var stateWord: String { state.workbenchWord(pauseCause) }
    var stateWordBesideMark: String { state.wordBesideMark(pauseCause) }
}

extension FleetComputerSummary {
    var stateWord: String { state.workbenchWord(pauseCause) }
    var stateWordBesideMark: String { state.wordBesideMark(pauseCause) }
}

/// A mark that tells the state by shape as well as by color: a filled dot runs, two bars are
/// paused, a hollow ring is stopped, a broken ring is not observed, and a ring with a pulsing
/// center is a change in progress.
/// Under Reduce Motion, and while the app does not follow the computer, the center stays lit and does
/// not pulse.
struct ComputerStatusMark: View {
    let state: ComputerState
    /// Why it is paused, when nobody asked for it.
    let cause: PauseCause?
    /// Writes the state's name beside the mark.
    var showsTitle: Bool = false
    /// Whether the app follows the computer. While its server is out of reach the state is the last one
    /// read, and the mark of a change stands still.
    var isFollowed: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette

    /// Whether the mark of a change in progress moves.
    static func pulses(followed: Bool, reduceMotion: Bool) -> Bool { followed && !reduceMotion }

    private let side: CGFloat = 8
    private let stroke: CGFloat = 1.5

    var body: some View {
        HStack(spacing: 6) {
            mark
                .frame(width: side, height: side)
            if showsTitle {
                Text(state.title(cause))
                    .font(.ravine(.small))
                    .foregroundStyle(state == .running ? palette.ink : palette.ink2)
                    .lineLimit(1)
            }
        }
        .help(state.title(cause))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.title(cause))
    }

    @ViewBuilder private var mark: some View {
        switch state {
        case .running:
            Circle().fill(palette.emerald)
        case .paused:
            HStack(spacing: 1.5) {
                Rectangle().fill(palette.ink2).frame(width: stroke)
                Rectangle().fill(palette.ink2).frame(width: stroke)
            }
            .padding(.horizontal, 1.5)
        case .stopped:
            Circle().strokeBorder(palette.ink2, lineWidth: stroke)
        // Whether it runs is not known: the ring of a stopped computer, broken.
        case .notObserved:
            Circle().strokeBorder(palette.ink2, style: StrokeStyle(lineWidth: stroke, dash: [2, 2]))
        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
            TransitionMark(moves: Self.pulses(followed: isFollowed, reduceMotion: reduceMotion))
        }
    }
}

/// The ring of a change in progress, with a center that pulses once every 1.4 seconds: it dims
/// to 55% and back. The pulse is one repeating animation that the render server plays, so the
/// view's body is not evaluated on every frame.
private struct TransitionMark: View {
    let moves: Bool

    @Environment(\.palette) private var palette
    @State private var pulsing = false

    var body: some View {
        ZStack {
            Circle().strokeBorder(palette.ink2, lineWidth: 1.5)
            Circle()
                .fill(palette.ink)
                .opacity(pulsing ? 0.55 : 1)
                // Turning the pulse off lights the center at once and ends the animation.
                .animation(pulsing ? .easeInOut(duration: 0.7).repeatForever(autoreverses: true) : nil, value: pulsing)
                .padding(2.25)
        }
        .onAppear { pulsing = moves }
        .onDisappear { pulsing = false }
        .onChange(of: moves) { _, moving in pulsing = moving }
    }
}

// MARK: - Network mode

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

// MARK: - Engine connection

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

/// A small mark for the engine's connection, told by shape as well as color: a filled dot is
/// connected, a dashed ring is connecting (it turns, and stands still under Reduce Motion), and a
/// ring with a slash is disconnected. Every phase keeps the same colors, so contrast never dips.
struct ConnectionDot: View {
    let connection: EngineConnection

    @Environment(\.palette) private var palette

    private let side: CGFloat = 8

    var body: some View {
        Group {
            switch connection {
            case .connected:
                Circle().fill(palette.emerald)
            case .connecting:
                TurningRing()
            case .disconnected:
                ZStack {
                    Circle().strokeBorder(palette.crimson, lineWidth: 1.5)
                    Capsule()
                        .fill(palette.crimson)
                        .frame(width: 1.5, height: side + 2)
                        .rotationEffect(.degrees(45))
                }
                .clipShape(Circle().inset(by: -1))
            }
        }
        .frame(width: side, height: side)
        .help(connection.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Engine \(connection.title.lowercased())")
    }
}

/// The dashed ring of `ConnectionDot` while connecting: one turn every two seconds, played by the
/// render server as one repeating animation. Under Reduce Motion it stands still.
private struct TurningRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette
    @State private var turning = false

    var body: some View {
        Circle()
            .strokeBorder(palette.ink2, style: StrokeStyle(lineWidth: 1.5, dash: [2, 1.6]))
            .rotationEffect(.degrees(turning ? 360 : 0))
            // Turning off sets the angle back at once and ends the animation.
            .animation(turning ? .linear(duration: 2).repeatForever(autoreverses: false) : nil, value: turning)
            .onAppear { turning = !reduceMotion }
            .onDisappear { turning = false }
            .onChange(of: reduceMotion) { _, reduce in turning = !reduce }
    }
}
