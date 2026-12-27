import Observation
import RavineClient

/// The windows previews are shown in, one per computer. A window is a preview's when it was made
/// for that opening of the computer's preview proxy (`PortPreview.Target.proxy`).
@MainActor
public protocol PreviewShowing: AnyObject {
    /// Shows `target` in the window its preview has; false when it has none.
    func showAgain(_ target: PortPreview.Target, computerName: String, bridge: PresenterBridge, host: HostID) -> Bool
    /// Shows `target` in a window of its own, which gives the proxy `key`: nil for a proxy that
    /// asks for none and serves any program of the Mac, which the window says.
    func show(
        _ target: PortPreview.Target, key: PreviewKeyText?, computerName: String,
        bridge: PresenterBridge, host: HostID, window: WindowState?
    )
}

/// The previews asked for on one computer, each kept from the click until its window shows or its
/// failure is said. They are carried out one at a time, in the order asked: a computer has one
/// preview proxy, and two of them at once would each open it, or close it under the other.
@MainActor @Observable
public final class PreviewRequests {
    private struct Request {
        let number: Int
        let computer: UInt64
        let guestPort: UInt16
        let history: String?
        var step = Step.waiting
        /// Its preview was closed and opened again for want of a key: never done twice.
        var reopened = false
    }

    private enum Step: Equatable {
        /// Behind another request, or while what it needs opens or closes.
        case waiting
        /// What it needs is being opened, as this sequence.
        case opening(SequenceID)
        /// The engine is asked for the key of its preview.
        case asking
    }

    private var requests: [Request] = []
    @ObservationIgnored private var lastNumber = 0
    @ObservationIgnored private let windows: any PreviewShowing

    public init(windows: any PreviewShowing) { self.windows = windows }

    /// Whether a preview of `guestPort` was asked for and does not show yet.
    public func isBusy(_ guestPort: UInt16) -> Bool { requests.contains { $0.guestPort == guestPort } }

    /// Forgets every request: what is under way for one goes on, and shows no window.
    public func removeAll() { requests.removeAll() }

    /// Asks for the preview of `guestPort` of `computer`. Nothing while one is under way for it, or
    /// while what it needs opens or closes.
    public func ask(
        _ guestPort: UInt16, of computer: UInt64, history: String?, in bridge: PresenterBridge, window: WindowState
    ) {
        guard !isBusy(guestPort), !bridge.previewIsBusy(computer: computer, guestPort: guestPort) else { return }
        lastNumber += 1
        requests.append(Request(number: lastNumber, computer: computer, guestPort: guestPort, history: history))
        advance(in: bridge, window: window)
    }

    /// What the first request waits on: `advance` is called each time it changes.
    public struct Awaited: Equatable {
        let number: Int?
        let sequence: SequenceID?
        let state: PresenterSequence.State?
        let busy: Bool
        let seq: UInt64?
        let isLive: Bool
    }

    public func awaited(in bridge: PresenterBridge, window: WindowState) -> Awaited {
        guard let first = requests.first else {
            return Awaited(number: nil, sequence: nil, state: nil, busy: false, seq: nil, isLive: false)
        }
        var sequence: SequenceID?
        var state: PresenterSequence.State?
        if case .opening(let id) = first.step {
            sequence = id
            state = bridge.activity.sequences.first(where: { $0.id == id.value })?.state
        }
        return Awaited(
            number: first.number, sequence: sequence, state: state,
            busy: bridge.previewIsBusy(computer: first.computer, guestPort: first.guestPort),
            seq: bridge.projection?.seq,
            isLive: bridge.connectionState(on: window.host).isLive)
    }

    /// Takes the first request as far as it goes now, and the ones after it once it has ended.
    public func advance(in bridge: PresenterBridge, window: WindowState) {
        while let first = requests.first {
            switch first.step {
            case .asking:
                return
            case .waiting:
                guard !bridge.previewIsBusy(computer: first.computer, guestPort: first.guestPort) else { return }
                do throws(RavineError) {
                    switch try bridge.preview(
                        computer: first.computer, guestPort: first.guestPort, on: window.host, history: first.history
                    ) {
                    case .started(let id):
                        requests[0].step = .opening(id)
                        guard bridge.activity.sequences.contains(where: { $0.id == id.value }) else { return }
                    case .notStarted(let why):
                        noteNotStarted(why, window: window)
                        requests.removeFirst()
                    }
                } catch {
                    window.previewFailed(error)
                    requests.removeFirst()
                }
            case .opening(let id):
                guard let sequence = bridge.activity.sequences.first(where: { $0.id == id.value }) else {
                    if !bridge.connectionState(on: window.host).isLive
                        || (first.history != nil && bridge.projection?.history != first.history)
                    {
                        requests.removeFirst()
                        continue
                    }
                    return
                }
                if sequence.state == .running { return }
                // One that did not end done has its failure reported through the presenter's actions.
                guard sequence.state == .done, let shown = target(of: first, in: bridge, host: window.host) else {
                    requests.removeFirst()
                    continue
                }
                // A window that is there has the key it was made with.
                if windows.showAgain(shown.target, computerName: shown.name, bridge: bridge, host: window.host) {
                    requests.removeFirst()
                    continue
                }
                requests[0].step = .asking
                let host = window.host
                Task { [weak self] in
                    let answer: Result<PreviewKey, RavineError>
                    do throws(RavineError) {
                        answer = .success(try await bridge.previewKey(port: shown.target.proxy, on: host))
                    } catch {
                        answer = .failure(error)
                    }
                    self?.answered(first.number, proxy: shown.target.proxy, answer, in: bridge, window: window)
                }
                return
            }
        }
    }

    /// Takes the engine's answer about the preview `proxy` for request `number`. It is dropped when
    /// the request was forgotten, or when the preview or its port closed meanwhile.
    private func answered(
        _ number: Int, proxy: UInt64, _ answer: Result<PreviewKey, RavineError>,
        in bridge: PresenterBridge, window: WindowState
    ) {
        guard let first = requests.first, first.number == number else { return }
        guard let shown = target(of: first, in: bridge, host: window.host), shown.target.proxy == proxy else {
            return end(in: bridge, window: window)
        }
        switch answer {
        case .success(.key(let key)):
            windows.show(shown.target, key: key, computerName: shown.name, bridge: bridge, host: window.host, window: window)
        case .success(.none):
            // The computer's helper is of before keys, so any program of the Mac can use this
            // preview until the computer restarts: it is shown, and its window says so.
            windows.show(shown.target, key: nil, computerName: shown.name, bridge: bridge, host: window.host, window: window)
        case .failure(let error) where error.code == .invalidInput:
            // The engine is of before keys: none of its previews has one.
            windows.show(shown.target, key: nil, computerName: shown.name, bridge: bridge, host: window.host, window: window)
        case .success(.forgotten) where !first.reopened:
            requests[0].reopened = true
            do throws(RavineError) {
                switch try bridge.act(
                    inOrder: [.closePort(port: proxy), .openPort(computer: first.computer, guestPort: 0, kind: .preview)],
                    on: window.host, history: shown.target.history
                ) {
                case .started(let id):
                    requests[0].step = .opening(id)
                    if bridge.activity.sequences.contains(where: { $0.id == id.value }) {
                        advance(in: bridge, window: window)
                    }
                    return
                case .notStarted(let why):
                    noteNotStarted(why, window: window)
                }
            } catch {
                window.previewFailed(error)
            }
        case .success(.forgotten):
            window.previewFailed(.failed(.driverFailed, message: ""))
        case .failure(let error):
            window.previewFailed(error)
        }
        end(in: bridge, window: window)
    }

    private func noteNotStarted(_ why: NotStarted, window: WindowState) {
        switch why {
        case .notConnected:
            window.pushToast(.warning, UserText.notConnectedForAction)
        case .otherHistory:
            window.pushToast(.warning, UserText.otherHistory)
        case .refused(let error):
            window.previewFailed(error)
        case .alreadyUnderWay, .secretValueInUse, .attachRefused:
            break
        }
    }

    private func end(in bridge: PresenterBridge, window: WindowState) {
        requests.removeFirst()
        advance(in: bridge, window: window)
    }

    private func target(
        of request: Request, in bridge: PresenterBridge, host: HostID
    ) -> (target: PortPreview.Target, name: String)? {
        guard bridge.shownHost == host,
              let p = bridge.projection,
              request.history == nil || request.history == p.history,
              let name = p.computer(request.computer)?.name,
              let target = PortPreview.target(computer: request.computer, guestPort: request.guestPort, in: p)
        else { return nil }
        return (target, name)
    }
}
