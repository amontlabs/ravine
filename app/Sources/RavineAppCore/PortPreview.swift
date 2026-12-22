import CryptoKit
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
    public struct Address: Hashable, Sendable {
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
    // Names
    // -----------------------------------------------------------------------------------------

    /// The guest port that `host` names when it is an address of `computer`:
    /// `<port>.c<computer>.localhost`, in any case, with or without a final dot.
    public static func guestPort(ofHost host: String, computer: UInt64) -> UInt16? {
        var name = host.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1] == "c\(computer)", parts[2] == "localhost",
              let first = parts.first, !first.isEmpty, first.count <= 5, first.allSatisfy(\.isASCII),
              first.allSatisfy(\.isNumber), first.first != "0",
              let port = UInt16(first), port > 0
        else { return nil }
        return port
    }

    /// A navigation of the preview's main frame goes only to an open forward of its own
    /// computer, at the forward's own Mac port, with no user name or password in the address.
    public static func allowsMainFrame(_ url: URL, computer: UInt64, addresses: Set<Address>) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              !hasUserInfo(url),
              let host = url.host(percentEncoded: false),
              let guest = guestPort(ofHost: host, computer: computer),
              let hostPort = UInt16(exactly: url.port ?? (scheme == "http" ? 80 : 443))
        else { return false }
        return addresses.contains(Address(guestPort: guest, hostPort: hostPort))
    }

    /// Whether `url` carries a user name or a password, even an empty one: `http://a:b@x/`,
    /// `http://@x/`. Such an address reads as one host and goes to another.
    public static func hasUserInfo(_ url: URL) -> Bool {
        if url.user(percentEncoded: true) != nil || url.password(percentEncoded: true) != nil { return true }
        let text = url.absoluteString
        guard let start = text.range(of: "://")?.upperBound else { return false }
        let authority = text[start...].prefix { $0 != "/" && $0 != "?" && $0 != "#" && $0 != "\\" }
        return authority.contains("@")
    }

    /// A frame inside the page loads what a web page may load; its requests still go through the
    /// proxy and the content rules. Any other scheme would hand the URL to another app.
    public static func allowsSubframe(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https", "about", "data", "blob": true
        default: false
        }
    }

    // -----------------------------------------------------------------------------------------
    // The preview's own data
    // -----------------------------------------------------------------------------------------

    /// The identifier of the web data (cookies, storage, service workers) of `computer`'s
    /// preview. It is derived from the history and the computer, so a computer of a rebuilt
    /// engine that gets the same number never finds another computer's data.
    public static func dataStoreID(history: String, computer: UInt64) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("ravine.preview\u{0}\(history)\u{0}\(computer)".utf8)).prefix(16))
        // RFC 9562 version 8 (custom), variant 10.
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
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
    /// The lowest port a pre-grant names, to grant or to revoke, as the engine holds it: a port
    /// below is one only the Mac's own services listen on.
    public static let lowestPort: UInt16 = 1024

    /// Whether `first` through `last` is a range a pre-grant may name.
    public static func isRange(first: UInt16, last: UInt16) -> Bool {
        first >= lowestPort && first <= last
    }

    public enum Refusal: Error, Equatable, Sendable {
        /// Not a port or a range of ports 1024–65535.
        case notPorts
        /// It overlaps a pre-grant the computer has.
        case overlaps
    }

    public static func parse(_ text: String, grants: [PortRange] = []) -> Result<ClosedRange<UInt16>, Refusal> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(whereSeparator: { $0 == "-" || $0 == "–" }).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard (1...2).contains(parts.count),
              trimmed.filter({ $0 == "-" || $0 == "–" }).count == parts.count - 1,
              parts.allSatisfy({ !$0.isEmpty && $0.count <= 5 && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let first = UInt16(parts[0]), let last = UInt16(parts[parts.count - 1]),
              isRange(first: first, last: last)
        else { return .failure(.notPorts) }
        if grants.contains(where: { $0.overlaps(first: first, last: last) }) { return .failure(.overlaps) }
        return .success(first...last)
    }
}
