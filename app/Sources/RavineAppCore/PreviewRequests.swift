import Observation
import RavineClient

/// The windows previews are shown in, one per computer. A window is a preview's when it was made
/// for that opening of the computer's preview proxy (`PortPreview.Target.proxy`).
@MainActor
public protocol PreviewShowing: AnyObject {
    /// Shows `target` in the window its preview has; false when it has none.
    func showAgain(_ target: PortPreview.Target, computerName: String, store: RavineStore) -> Bool
    /// Shows `target` in a window of its own, which gives the proxy `key`: nil for a proxy that
    /// asks for none and serves any program of the Mac, which the window says.
    func show(_ target: PortPreview.Target, key: PreviewKeyText?, computerName: String, store: RavineStore)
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
    public func ask(_ guestPort: UInt16, of computer: UInt64, history: String?, in store: RavineStore) {
        guard !isBusy(guestPort), !store.previewIsBusy(computer: computer, guestPort: guestPort) else { return }
        lastNumber += 1
        requests.append(Request(number: lastNumber, computer: computer, guestPort: guestPort, history: history))
        advance(in: store)
    }

    /// What the first request waits on: `advance` is called each time it changes.
    public struct Awaited: Equatable {
        let number: Int?
        let phase: ActionSequence.Phase?
        let busy: Bool
        let seq: UInt64?
    }

    public func awaited(in store: RavineStore) -> Awaited {
        guard let first = requests.first else { return Awaited(number: nil, phase: nil, busy: false, seq: nil) }
        var phase: ActionSequence.Phase?
        if case .opening(let id) = first.step { phase = store.sequences[id]?.phase }
        return Awaited(
            number: first.number, phase: phase,
            busy: store.previewIsBusy(computer: first.computer, guestPort: first.guestPort), seq: store.projection?.seq)
    }

    /// Takes the first request as far as it goes now, and the ones after it once it has ended.
    public func advance(in store: RavineStore) {
        while let first = requests.first {
            switch first.step {
            case .asking:
                return
            case .waiting:
                guard !store.previewIsBusy(computer: first.computer, guestPort: first.guestPort) else { return }
                requests[0].step = .opening(
                    store.submitPreview(computer: first.computer, guestPort: first.guestPort, history: first.history))
            case .opening(let id):
                let sequence = store.sequences[id]
                if sequence?.isBusy == true { return }
                // One that did not end done has its failure said by the store.
                guard sequence?.isDone == true, let shown = target(of: first, in: store) else {
                    requests.removeFirst()
                    continue
                }
                // A window that is there has the key it was made with.
                if windows.showAgain(shown.target, computerName: shown.name, store: store) {
                    requests.removeFirst()
                    continue
                }
                requests[0].step = .asking
                Task { [weak self] in
                    let answer = await store.previewKey(port: shown.target.proxy)
                    self?.answered(first.number, proxy: shown.target.proxy, answer, in: store)
                }
                return
            }
        }
    }

    /// Takes the engine's answer about the preview `proxy` for request `number`. It is dropped when
    /// the request was forgotten, or when the preview or its port closed meanwhile.
    private func answered(_ number: Int, proxy: UInt64, _ answer: Result<PreviewKey, RavineError>, in store: RavineStore) {
        guard let first = requests.first, first.number == number else { return }
        guard let shown = target(of: first, in: store), shown.target.proxy == proxy else { return end(in: store) }
        switch answer {
        case .success(.key(let key)):
            windows.show(shown.target, key: key, computerName: shown.name, store: store)
        case .success(.none):
            // The computer's helper is of before keys, so any program of the Mac can use this
            // preview until the computer restarts: it is shown, and its window says so.
            windows.show(shown.target, key: nil, computerName: shown.name, store: store)
        case .failure(let error) where error.code == .invalidInput:
            // The engine is of before keys: none of its previews has one.
            windows.show(shown.target, key: nil, computerName: shown.name, store: store)
        case .success(.forgotten) where !first.reopened:
            requests[0].reopened = true
            requests[0].step = .opening(store.submitInOrder(
                [.closePort(port: proxy), .openPort(computer: first.computer, guestPort: 0, kind: .preview)],
                history: shown.target.history))
            return advance(in: store)
        case .success(.forgotten):
            store.previewFailed(.failed(.driverFailed, message: ""))
        case .failure(let error):
            store.previewFailed(error)
        }
        end(in: store)
    }

    private func end(in store: RavineStore) {
        requests.removeFirst()
        advance(in: store)
    }

    private func target(of request: Request, in store: RavineStore) -> (target: PortPreview.Target, name: String)? {
        guard let p = store.projection, request.history == nil || request.history == p.history,
              let name = p.computer(request.computer)?.name,
              let target = PortPreview.target(computer: request.computer, guestPort: request.guestPort, in: p)
        else { return nil }
        return (target, name)
    }
}
