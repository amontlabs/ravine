import Foundation
import RavineClient
import Testing
import WebKit

@testable import RavineAppCore
@testable import RavineAppUI

// The preview's web view, as `PreviewWebConfiguration` sets it up, against WebKit on this Mac: a
// stub of the preview proxy on loopback records what reaches it, and listeners on the Mac ports
// the page names record any connection that went around it.

/// What the helper's preview proxy answers a request with, as `servePreview` and `refusal` of
/// `engine/src/helper/runner/managed_ports.zig` decide it with no boundary behind them. The cases of
/// `preview_corpus.json` beside that file hold both to the same answers.
struct PreviewProxyRules {
    let computer: UInt64
    /// The computer's open forwards: the Mac port of each guest port.
    let open: [UInt16: UInt16]

    enum Answer: Equatable {
        /// `200`, and what follows on the connection is held to the forward of this guest port.
        case tunnel(UInt16)
        case page
        case refused(String)
    }

    /// What a request that comes to the proxy itself gets.
    func proxied(_ head: [String]) -> Answer {
        let parts = head[0].split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return .refused("400 Bad Request") }
        let connect = parts[0] == "CONNECT"
        guard connect || parts[1].lowercased().hasPrefix("http://") else { return .refused("400 Bad Request") }
        let authority = connect ? parts[1] : String(parts[1].dropFirst(7).prefix { $0 != "/" })
        guard let named = guestPort(authority) else { return .refused("403 Forbidden") }
        guard let host = open[named.guest] else { return .refused("404 Not Found") }
        guard connect else { return forwarded(head, to: named.guest) }
        return named.host == host ? .tunnel(named.guest) : .refused("404 Not Found")
    }

    /// What a request to the forward of `guest` gets.
    func forwarded(_ head: [String], to guest: UInt16) -> Answer {
        let hosts = values("host", of: head), origins = values("origin", of: head)
        guard hosts.count == 1 else { return .refused("400 Bad Request") }
        guard let named = guestPort(hosts[0]), named.guest == guest, named.host == nil || named.host == open[guest] else {
            return .refused("421 Misdirected Request")
        }
        for origin in origins {
            guard origin.hasPrefix("http://"), let page = guestPort(String(origin.dropFirst(7))),
                  let host = page.host, open[page.guest] == host
            else { return .refused("403 Forbidden") }
        }
        return .page
    }

    /// The ports of `<guest>.c<computer>.localhost[:<host>]`; nil for any other name.
    private func guestPort(_ authority: String) -> (guest: UInt16, host: UInt16?)? {
        let halves = authority.lowercased().split(separator: ":", omittingEmptySubsequences: false)
        let suffix = ".c\(computer).localhost"
        guard halves.count <= 2, halves[0].hasSuffix(suffix), let guest = UInt16(halves[0].dropLast(suffix.count)) else { return nil }
        guard halves.count == 2 else { return (guest, nil) }
        return UInt16(halves[1]).map { (guest, $0) }
    }

    private func values(_ name: String, of head: [String]) -> [String] {
        head.dropFirst().compactMap { line in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == name else { return nil }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
    }
}

/// A loopback listener on 127.0.0.1 and ::1 at one port. With `proxy` it is the preview's proxy: it
/// answers as those rules say, and what they let through with `page`; else it answers any request
/// with `page` and only counts it.
final class LoopbackStub: @unchecked Sendable {
    let port: UInt16
    private let sockets: [Int32]
    private let lock = NSLock()
    private var _heads: [String] = []
    private var _connections = 0
    private var stopped = false
    private let proxy: PreviewProxyRules?
    private let page: String

    /// The first line of every request head received, `CONNECT` lines included.
    var heads: [String] { lock.withLock { _heads } }
    /// Every connection accepted, on either address.
    var connections: Int { lock.withLock { _connections } }

    struct Failed: Error, CustomStringConvertible { let description: String }

    init(proxy: PreviewProxyRules? = nil, page: String = "<!doctype html><title>stub</title>") throws {
        self.proxy = proxy
        self.page = page
        let v4 = try Self.listen(v6: false, port: 0)
        // Bound on ::1 too, at the same port: macOS answers a `.localhost` name with ::1 first.
        let port = Self.boundPort(v4)
        let v6: Int32
        do { v6 = try Self.listen(v6: true, port: port) } catch { close(v4); throw error }
        self.port = port
        sockets = [v4, v6]
        for fd in sockets {
            let thread = Thread { [weak self] in self?.acceptLoop(fd) }
            thread.start()
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        for fd in sockets { shutdown(fd, SHUT_RDWR); close(fd) }
    }

    private static func listen(v6: Bool, port: UInt16) throws -> Int32 {
        let fd = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failed(description: "socket: \(errno)") }
        var one: Int32 = 1
        if v6 { setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size)) }
        let bound: Int32
        if v6 {
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = port.bigEndian
            a.sin6_addr = in6addr_loopback
            bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        } else {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian
            a.sin_addr.s_addr = inet_addr("127.0.0.1")
            bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            let e = errno
            close(fd)
            throw Failed(description: "bind or listen: \(e)")
        }
        return fd
    }

    private static func boundPort(_ fd: Int32) -> UInt16 {
        var a = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return UInt16(bigEndian: a.sin_port)
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 { return }
            if lock.withLock({ stopped }) { close(c); return }
            lock.withLock { _connections += 1 }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var nosig: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
            Thread { [weak self] in
                self?.serve(c)
                close(c)
            }.start()
        }
    }

    private func serve(_ c: Int32) {
        var buffer = Data()
        var tunnel: UInt16?
        while true {
            guard let head = readHead(c, &buffer) else { return }
            lock.withLock { _heads.append(head[0]) }
            let answer = tunnel.flatMap { proxy?.forwarded(head, to: $0) } ?? proxy?.proxied(head) ?? .page
            switch answer {
            case .tunnel(let guest):
                guard write(c, Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8)) else { return }
                tunnel = guest
            case .page:
                return end(c, status: "200 OK", body: Data(page.utf8))
            case .refused(let status):
                return end(c, status: status, body: Data())
            }
        }
    }

    private func end(_ c: Int32, status: String, body: Data) {
        let reply = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        _ = write(c, Data(reply.utf8) + body)
    }

    /// The lines of the next request head, the head taken out of `buffer`.
    private func readHead(_ c: Int32, _ buffer: inout Data) -> [String]? {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = recv(c, &chunk, chunk.count, 0)
            if n <= 0 || buffer.count > 65_536 { return nil }
            buffer.append(contentsOf: chunk[..<n])
        }
        let end = buffer.range(of: Data("\r\n\r\n".utf8))!
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        buffer = Data(buffer[end.upperBound...])
        return head.components(separatedBy: "\r\n")
    }

    private func write(_ c: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(c, raw.baseAddress! + sent, raw.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}

/// Waits for the main frame's navigation to end.
@MainActor
final class NavigationWaiter: NSObject, WKNavigationDelegate {
    var finished = false
    var failure: (any Error)?

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { failure = error }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        failure = error
    }
}

@MainActor
@Suite(.serialized) struct PreviewWebKitTests {
    static let computer: UInt64 = 7

    struct Struck: Error, CustomStringConvertible { let description: String }

    func until(_ what: String, timeout: Duration = .seconds(15), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        var delayMs = 1
        while !condition() {
            if ContinuousClock.now > deadline { throw Struck(description: "timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(delayMs))
            delayMs = min(delayMs * 2, 15)
        }
    }

    /// A web view set up as the preview's, with the content rules of `addresses`, on web data of
    /// its own that the caller removes.
    func previewView(proxyPort: UInt16, addresses: Set<PortPreview.Address>, history: String) async throws -> (WKWebView, String) {
        let config = PreviewWebConfiguration.make(history: history, computer: Self.computer, proxyPort: proxyPort, key: nil)
        let store = try #require(WKContentRuleListStore.default())
        let id = "ravine.preview.test.\(UUID().uuidString)"
        let list = try #require(try await store.compileContentRuleList(
            forIdentifier: id, encodedContentRuleList: PortPreview.contentRules(computer: Self.computer, addresses: addresses)))
        config.userContentController.add(list)
        return (WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: config), id)
    }

    func load(_ view: WKWebView, _ url: URL) async throws {
        let waiter = NavigationWaiter()
        view.navigationDelegate = waiter
        view.load(URLRequest(url: url))
        try await until("load of \(url)") { waiter.finished || waiter.failure != nil }
        if let failure = waiter.failure { throw Struck(description: "load of \(url) failed: \(failure)") }
        view.navigationDelegate = nil
    }

    func cleanUp(_ view: WKWebView, rules: String, history: String) async {
        view.stopLoading()
        view.configuration.userContentController.removeAllContentRuleLists()
        try? await WKContentRuleListStore.default()?.removeContentRuleList(forIdentifier: rules)
        let id = PortPreview.dataStoreID(history: history, computer: Self.computer)
        try? await WKWebsiteDataStore.remove(forIdentifier: id)
    }

    static func rules(_ open: [UInt16: UInt16]) -> PreviewProxyRules {
        PreviewProxyRules(computer: computer, open: open)
    }

    static func history() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// WebKit's own switches for WebRTC's peer connections and for DNS prefetching are there on
    /// this Mac, and the preview turns both off.
    @Test func theWebViewSwitchesOffPeerConnectionsAndDNSPrefetching() {
        let config = PreviewWebConfiguration.make(history: Self.history(), computer: Self.computer, proxyPort: 1, key: nil)
        let state = PreviewWebConfiguration.aroundProxy(config.preferences)
        #expect(state.peerConnections == false)
        #expect(state.dnsPrefetching == false)
        #expect(config.userContentController.userScripts.contains { !$0.isForMainFrameOnly && $0.source == PortPreview.withoutWebRTC })
    }

    /// The stub answers each case as the helper's own proxy does
    /// (`engine/src/helper/runner/managed_ports.zig` runs the same file).
    @Test func theStubAnswersAsTheHelpersProxyDoes() throws {
        struct Corpus: Decodable {
            struct Case: Decodable { let name: String, sent: [String], want: [Int] }
            let cases: [Case]
        }
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("engine/src/helper/runner/preview_corpus.json")
        let corpus = try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: url))
        #expect(corpus.cases.count >= 13)
        let rules = Self.rules([3000: 20_000])
        for c in corpus.cases {
            var tunnel: UInt16?
            var got: [Int] = []
            for text in c.sent {
                let filled = text.replacingOccurrences(of: "{guest}", with: "3000").replacingOccurrences(of: "{host}", with: "20000")
                let head = filled.components(separatedBy: "\r\n\r\n")[0].components(separatedBy: "\r\n")
                switch tunnel.map({ rules.forwarded(head, to: $0) }) ?? rules.proxied(head) {
                case .tunnel(let guest):
                    tunnel = guest
                    got.append(200)
                case .page: got.append(200)
                case .refused(let status): got.append(Int(status.prefix(3)) ?? 0)
                }
            }
            #expect(got == c.want, "\(c.name)")
        }
    }

    /// A page the proxy refuses is a failed load, not an empty page: the tests here see a proxy that
    /// serves nothing.
    @Test func aPortTheProxyDoesNotServeFailsToLoad() async throws {
        let proxy = try LoopbackStub(proxy: Self.rules([:]))
        defer { proxy.stop() }
        let history = Self.history()
        let port = UInt16(49_152)
        let (view, rules) = try await previewView(
            proxyPort: proxy.port, addresses: [.init(guestPort: 3000, hostPort: port)], history: history)
        await #expect(throws: Struck.self) { try await load(view, try #require(URL(string: "http://3000.c7.localhost:\(port)/"))) }
        await cleanUp(view, rules: rules, history: history)
        #expect(proxy.heads.contains("CONNECT 3000.c7.localhost:\(port) HTTP/1.1"), "\(proxy.heads)")
    }

    /// A `.localhost` name of the computer goes to the preview proxy, never straight to its Mac
    /// port. WebKit sends `localhost` and `127.0.0.1` straight to the Mac, around the proxy: the
    /// content rules are what stop the page's loads, sockets and preconnects to them.
    @Test func everyLoadGoesThroughTheProxyAndPreconnectsDoNotGoAround() async throws {
        let forward = try LoopbackStub(page: "went around the proxy")
        let other = try LoopbackStub(page: "went around the proxy")
        let page = """
        <!doctype html><html><head>
        <link rel="dns-prefetch" href="//ravine-prefetch-probe.invalid">
        <link rel="preconnect" href="http://127.0.0.1:\(other.port)/">
        <link rel="preconnect" href="http://localhost:\(other.port)/">
        <link rel="preconnect" href="http://3001.c7.localhost:\(other.port)/">
        <link rel="preconnect" href="http://3000.c7.localhost:\(forward.port)/">
        <link rel="dns-prefetch" href="http://3000.c7.localhost:\(forward.port)/">
        </head><body>through the proxy<img src="http://127.0.0.1:\(other.port)/img">
        <img src="http://a:b@127.0.0.1:\(other.port)/userinfo">
        <img src="http://1.c7.localhost:x@127.0.0.1:\(other.port)/userinfo">
        <img src="http://3000.c7.localhost:\(other.port)/other-port">
        <iframe src="http://localhost:\(other.port)/frame"></iframe>
        <script>
        fetch("http://localhost:\(other.port)/fetch").catch(() => {});
        try { new WebSocket("ws://127.0.0.1:\(other.port)/ws"); } catch (e) {}
        try { new WebSocket("ws://[::1]:\(other.port)/ws"); } catch (e) {}
        </script></body></html>
        """
        let proxy = try LoopbackStub(proxy: Self.rules([3000: forward.port]), page: page)
        defer { forward.stop(); other.stop(); proxy.stop() }
        let history = Self.history()
        let (view, rules) = try await previewView(
            proxyPort: proxy.port, addresses: [.init(guestPort: 3000, hostPort: forward.port)], history: history)
        try await load(view, try #require(URL(string: "http://3000.c7.localhost:\(forward.port)/")))
        let text = try await view.evaluateJavaScript("document.body.firstChild.textContent") as? String
        // Time for the preconnects the page asked for.
        try await Task.sleep(for: .milliseconds(1000))
        await cleanUp(view, rules: rules, history: history)

        print("preview proxy saw: \(proxy.heads)")
        #expect(text == "through the proxy")
        #expect(proxy.heads.contains { $0.contains("3000.c7.localhost:\(forward.port)") }, "\(proxy.heads)")
        #expect(forward.connections == 0, "the forward's Mac port was reached around the proxy")
        #expect(other.connections == 0, "a load or preconnect reached a Mac port around the proxy")
        // Only the computer's open forward reaches the proxy: no other port under its name.
        #expect(proxy.heads.allSatisfy { !$0.contains(":\(other.port)") }, "\(proxy.heads)")
    }

    /// The page reaches no peer connection: not in its own frame, nor in an empty frame it makes,
    /// whether through `contentWindow`, `contentDocument` or `frames`.
    @Test func noFrameOfThePageReachesWebRTC() async throws {
        let port = UInt16(49_152)
        let proxy = try LoopbackStub(proxy: Self.rules([3000: port]), page: "<!doctype html><body>p</body>")
        defer { proxy.stop() }
        let history = Self.history()
        let (view, rules) = try await previewView(
            proxyPort: proxy.port, addresses: [.init(guestPort: 3000, hostPort: port)], history: history)
        try await load(view, try #require(URL(string: "http://3000.c7.localhost:\(port)/")))
        let seen = try await view.callAsyncJavaScript(Self.probeWebRTC, arguments: [:], in: nil, contentWorld: .page) as? [String: String]
        await cleanUp(view, rules: rules, history: history)
        let names = try #require(seen)
        #expect(names.count == 6)
        for (route, type) in names {
            #expect(type == "undefined", "\(route) reaches RTCPeerConnection: \(type)")
        }
    }

    /// What `typeof RTCPeerConnection` is in the page and in an empty frame it makes, by each way
    /// into the frame.
    static let probeWebRTC = """
    const frame = (src) => {
      const f = document.createElement("iframe");
      if (src) f.src = src;
      document.body.appendChild(f);
      return f;
    };
    const a = frame(), b = frame(), c = frame(), d = frame("about:blank");
    // Each frame is reached one way only, so no way strips the window another reads.
    return {
      top: typeof window.RTCPeerConnection,
      contentWindow: typeof a.contentWindow.RTCPeerConnection,
      contentDocument: typeof b.contentDocument.defaultView.RTCPeerConnection,
      frames: typeof frames[2].RTCPeerConnection,
      framesDataChannel: typeof frames[2].RTCDataChannel,
      aboutBlank: typeof frames[3].RTCPeerConnection,
    };
    """
}
