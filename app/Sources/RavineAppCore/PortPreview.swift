import Foundation
import RavineClient

/// The preview of a computer's port in a browser Ravine starts: a web view of its own per
/// computer, whose every request goes through that computer's preview proxy and so through its
/// rules, and which loads only that computer's addresses in its main frame. What is decided here
/// is kept apart from WebKit so it can be checked without a window.
public enum PortPreview {
    /// What to send before `guestPort` of `computer` can be previewed: a forward of the port when
    /// none is open or opening, then the computer's preview proxy when it has none. Empty when
    /// both are there.
    public static func steps(computer: UInt64, guestPort: UInt16, in p: RavineProjection) -> [UserAction] {
        var steps: [UserAction] = []
        if forward(computer: computer, guestPort: guestPort, in: p) == nil {
            steps.append(.openPort(computer: computer, guestPort: guestPort, kind: .forward))
        }
        if p.previewPort(of: computer) == nil {
            steps.append(.openPort(computer: computer, guestPort: 0, kind: .preview))
        }
        return steps
    }

    /// The forward of `guestPort` of `computer`, whatever its state.
    public static func forward(computer: UInt64, guestPort: UInt16, in p: RavineProjection) -> PortRow? {
        p.ports.first { $0.computer == computer && $0.kind == .forward && $0.guestPort == guestPort }
    }

    /// What the preview loads for `guestPort`: the open forward's address, so the request reaches
    /// the port whether the proxy carries it or not. Nil until both the forward and the
    /// computer's preview proxy are open.
    public static func target(computer: UInt64, guestPort: UInt16, in p: RavineProjection) -> Target? {
        guard let row = forward(computer: computer, guestPort: guestPort, in: p), row.state == .open,
              let proxy = p.previewPort(of: computer), proxy.state == .open,
              let url = URL(string: row.address)
        else { return nil }
        return Target(
            computer: computer, history: p.history, url: url, proxy: proxy.id, proxyPort: proxy.hostPort,
            addresses: addresses(computer: computer, in: p))
    }

    /// Where a preview goes and through which proxy.
    public struct Target: Hashable, Sendable {
        public let computer: UInt64
        public let history: String
        public let url: URL
        /// The port row of the computer's preview proxy: what tells one opening of it from the
        /// next, which may have the same loopback port and has another key.
        public let proxy: UInt64
        /// The loopback port of the computer's preview proxy.
        public let proxyPort: UInt16
        /// Every address of the computer the preview may load now.
        public let addresses: Set<Address>
    }

    /// An open forward's address, `<guestPort>.c<computer>.localhost:<hostPort>`: the only kind of
    /// address the preview loads.
    public struct Address: Hashable, Sendable, Encodable {
        public let guestPort: UInt16
        public let hostPort: UInt16

        public init(guestPort: UInt16, hostPort: UInt16) {
            self.guestPort = guestPort
            self.hostPort = hostPort
        }
    }

    /// The addresses of `computer`'s open forwards. A name of the computer on any other Mac port
    /// is not one: were a load ever to skip the proxy, `1.c7.localhost:631` would reach the Mac's
    /// own port 631.
    public static func addresses(computer: UInt64, in p: RavineProjection) -> Set<Address> {
        Set(p.ports.lazy
            .filter { $0.computer == computer && $0.kind == .forward && $0.state == .open }
            .map { Address(guestPort: $0.guestPort, hostPort: $0.hostPort) })
    }

    /// Whether the preview is opening or closing what `guestPort` of `computer` needs: the
    /// port's forward or the computer's preview proxy is not open nor closed yet, or an action
    /// on either is under way. A preview asked for meanwhile would find nothing to show.
    public static func isBusy(
        computer: UInt64, guestPort: UInt16, in p: RavineProjection, actions: ActionStates
    ) -> Bool {
        if actions[.newPort(computer: computer, guestPort: guestPort)] != nil
            || actions[.newPort(computer: computer, guestPort: 0)] != nil {
            return true
        }
        for row in [forward(computer: computer, guestPort: guestPort, in: p), p.previewPort(of: computer)] {
            guard let row else { continue }
            if row.state != .open || actions[.port(row.id)] != nil { return true }
        }
        return false
    }

    // -----------------------------------------------------------------------------------------
    // What a preview is held to
    // -----------------------------------------------------------------------------------------

    /// What `ravine_preview_check` is asked.
    private struct Request: Encodable {
        var history = ""
        var computer: UInt64 = 0
        var url = ""
        var addresses: Set<Address> = []
    }

    /// What it answers.
    private struct Answer: Decodable {
        let dataStoreId: UUID
        let mainFrame: Bool
        let subframe: Bool
    }

    private static func check(_ request: Request) -> Answer? {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try? checkPreview(Answer.self, request: encoder.encode(request))
    }

    /// A navigation of the preview's main frame goes only to an open forward of its own
    /// computer, at the forward's own Mac port, with no user name or password in the address.
    public static func allowsMainFrame(_ url: URL, computer: UInt64, addresses: Set<Address>) -> Bool {
        check(Request(computer: computer, url: url.absoluteString, addresses: addresses))?.mainFrame == true
    }

    /// A frame inside the page loads what a web page may load; its requests still go through the
    /// proxy and the content rules. Any other scheme would hand the URL to another app.
    public static func allowsSubframe(_ url: URL) -> Bool {
        check(Request(url: url.absoluteString))?.subframe == true
    }

    /// The identifier of the web data (cookies, storage, service workers) of `computer`'s
    /// preview. It is derived from the history and the computer, so a computer of a rebuilt
    /// engine that gets the same number never finds another computer's data.
    public static func dataStoreID(history: String, computer: UInt64) -> UUID {
        guard let answer = check(Request(history: history, computer: computer)) else {
            preconditionFailure("a preview's web data has no identifier")
        }
        return answer.dataStoreId
    }

    /// The previews' web data to remove: every one but those of the computers the engine has
    /// now in `history`. Only previews keep web data of their own in the app.
    public static func staleDataStores(_ existing: [UUID], history: String, computers: [UInt64]) -> [UUID] {
        let keep = Set(computers.map { dataStoreID(history: history, computer: $0) })
        return existing.filter { !keep.contains($0) }
    }

    // -----------------------------------------------------------------------------------------
    // What the page may load
    // -----------------------------------------------------------------------------------------

    /// Content rules (WebKit's JSON) that block every load of the Mac's own loopback names and
    /// addresses but `addresses`, each at its own Mac port, and every load of an address with a
    /// user name or password: if a load to loopback ever skipped the proxy, it still reaches
    /// nothing of the Mac or of another computer. WebKit's rules have no alternation, so each
    /// address is a rule of its own; the rule on user names comes last, so none of them lifts it.
    public static func contentRules(computer: UInt64, addresses: Set<Address>) -> String {
        let blocked = [
            #"^[^:]+://[^/:]*localhost\.?[:/]"#,
            #"^[^:]+://127\."#,
            #"^[^:]+://0\.0\.0\.0[:/]"#,
            #"^[^:]+://\["#,
        ]
        func rule(_ filter: String, _ action: String) -> [String: Any] {
            ["trigger": ["url-filter": filter], "action": ["type": action]]
        }
        var rules = blocked.map { rule($0, "block") }
        for a in addresses.sorted(by: { ($0.guestPort, $0.hostPort) < ($1.guestPort, $1.hostPort) }) {
            let name = "\(a.guestPort)\\.c\(computer)\\.localhost\\.?"
            rules.append(rule("^[^:]+://\(name):\(a.hostPort)[/?#]", "ignore-previous-rules"))
            // A scheme's own port is left out of the address WebKit matches.
            switch a.hostPort {
            case 80: for scheme in ["http", "ws"] { rules.append(rule("^\(scheme)://\(name)[/?#]", "ignore-previous-rules")) }
            case 443: for scheme in ["https", "wss"] { rules.append(rule("^\(scheme)://\(name)[/?#]", "ignore-previous-rules")) }
            default: break
            }
        }
        rules.append(rule(#"^[^:]+://[^/?#]*@"#, "block"))
        let data = (try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys])) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// Runs first in every frame, as a second guard behind WebKit's own switch
    /// (`PreviewWebConfiguration`): takes WebRTC's peer connections away from the page, whose
    /// traffic would not go through the proxy. An empty frame gets no script of its own, so the
    /// page reaching into one through `contentWindow` or `contentDocument` finds them taken away
    /// too; `frames[0]` reaches it without either, which only WebKit's switch closes.
    public static let withoutWebRTC = """
    (() => {
      const names = ["RTCPeerConnection", "webkitRTCPeerConnection", "RTCDataChannel", "RTCIceTransport", "RTCRtpSender", "RTCRtpReceiver", "RTCIceCandidate", "RTCSessionDescription"];
      const strip = (w) => {
        if (!w) return;
        for (const name of names) {
          try { Object.defineProperty(w, name, { value: undefined, writable: false, configurable: false }); } catch (e) {}
        }
      };
      strip(window);
      for (const type of [window.HTMLIFrameElement, window.HTMLFrameElement, window.HTMLObjectElement]) {
        if (!type) continue;
        for (const [prop, toWindow] of [["contentWindow", (v) => v], ["contentDocument", (v) => v && v.defaultView]]) {
          const d = Object.getOwnPropertyDescriptor(type.prototype, prop);
          if (!d || !d.get) continue;
          const get = d.get;
          Object.defineProperty(type.prototype, prop, {
            configurable: false, enumerable: d.enumerable,
            get() { const v = get.call(this); try { strip(toWindow(v)); } catch (e) {} return v; },
          });
        }
      }
    })();
    """
}

/// What is typed to pre-grant ports: one port, `3000`, or a range, `5170–5180` (or `5170-5180`),
/// of ports 1024 and up.
public enum PortGrantInput {
    public enum Refusal: Error, Equatable, Sendable {
        /// Not a port or a range of ports 1024–65535.
        case notPorts
        /// It overlaps a pre-grant the computer has.
        case overlaps
    }

    public static func parse(_ text: String, grants: [PortRange] = []) -> Result<ClosedRange<UInt16>, Refusal> {
        guard TextKind.portRange.takes(text) else { return .failure(.notPorts) }
        let ports = text.split { !$0.isNumber }.compactMap { UInt16($0) }
        guard let first = ports.first, let last = ports.last else { return .failure(.notPorts) }
        if grants.contains(where: { $0.overlaps(first: first, last: last) }) { return .failure(.overlaps) }
        return .success(first...last)
    }
}
