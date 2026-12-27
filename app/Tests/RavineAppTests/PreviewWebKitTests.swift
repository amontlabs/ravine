import AppKit
import CryptoKit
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
    /// What it asks for before it serves anyone; nil for a preview without a key.
    var key: PreviewKeyText?

    enum Answer: Equatable {
        /// `200`, and what follows on the connection is held to the forward of this guest port.
        case tunnel(UInt16)
        case page
        case refused(String)
        /// `407`. The connection takes one more head when `stays`.
        case asksKey(stays: Bool)
    }

    /// The `Proxy-Authorization` line of who holds `key`.
    static func authorization(_ key: PreviewKeyText) -> String {
        "Proxy-Authorization: Basic \(Data("\(PreviewKeyText.user):\(key.text)".utf8).base64EncodedString())"
    }

    /// Whether `head` gives the key: in one line, with the scheme in any case.
    private func givesKey(_ head: [String], _ key: PreviewKeyText) -> Bool {
        let given = values("proxy-authorization", of: head)
        guard given.count == 1, let space = given[0].firstIndex(of: " ") else { return false }
        return given[0][..<space].lowercased() == "basic"
            && given[0][given[0].index(after: space)...] == Self.authorization(key).split(separator: " ")[2]
    }

    /// What a request that comes to the proxy itself gets. `asked`: its connection was answered
    /// `407` before.
    func proxied(_ head: [String], asked: Bool = false) -> Answer {
        if let key, !givesKey(head, key) { return .asksKey(stays: head[0].hasPrefix("CONNECT ") && !asked) }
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
    private var _served: [[String]] = []
    private var _keysAsked = 0
    private var stopped = false
    private let proxy: PreviewProxyRules?
    private let page: String
    /// What it answers a request for `/worker.js` with, as a script; nil answers it with `page`.
    private let worker: String?
    /// Nothing listens on the computer's port: the proxy closes the tunnel with no byte.
    private let noListener: Bool
    private let connectStatus: String
    private let status: String

    /// The first line of every request head received, `CONNECT` lines included.
    var heads: [String] { lock.withLock { _heads } }
    /// Every connection accepted, on either address.
    var connections: Int { lock.withLock { _connections } }

    /// The whole head of every request a page was the answer to, WebSockets included.
    var served: [[String]] { lock.withLock { _served } }
    /// How many heads were answered `407`.
    var keysAsked: Int { lock.withLock { _keysAsked } }

    struct Failed: Error, CustomStringConvertible { let description: String }

    /// `connectStatus` answers a `CONNECT` the rules let through, which opens a tunnel only when it is
    /// 200; `status` answers a request they let through.
    init(
        proxy: PreviewProxyRules? = nil, page: String = "<!doctype html><title>stub</title>", worker: String? = nil,
        noListener: Bool = false,
        connectStatus: String = "200 Connection established", status: String = "200 OK"
    ) throws {
        self.proxy = proxy
        self.page = page
        self.worker = worker
        self.noListener = noListener
        self.connectStatus = connectStatus
        self.status = status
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
        var asked = false
        while true {
            guard let head = readHead(c, &buffer) else { return }
            lock.withLock { _heads.append(head[0]) }
            let answer = tunnel.flatMap { proxy?.forwarded(head, to: $0) } ?? proxy?.proxied(head, asked: asked) ?? .page
            let upgrade = head.contains { $0.lowercased() == "upgrade: websocket" }
            lock.withLock {
                switch answer {
                case .tunnel, .refused: break
                case .page: _served.append(head)
                case .asksKey: _keysAsked += 1
                }
            }
            switch answer {
            case .asksKey(stays: true):
                guard write(c, Data("HTTP/1.1 \(Self.asksKey)\r\nContent-Length: 0\r\n\r\n".utf8)) else { return }
                asked = true
            case .asksKey(stays: false):
                return end(c, status: Self.asksKey, body: Data())
            case .page where upgrade:
                // Taken and left open: whether it opens is all a page here looks at.
                guard let nonce = head.first(where: { $0.lowercased().hasPrefix("sec-websocket-key:") }) else { return }
                let text = nonce.dropFirst("sec-websocket-key:".count).trimmingCharacters(in: .whitespaces)
                let digest = Insecure.SHA1.hash(data: Data((text + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
                let reply = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n"
                guard write(c, Data(reply.utf8)) else { return }
                var byte: UInt8 = 0
                _ = recv(c, &byte, 1, 0)
                return
            case .tunnel(let guest):
                guard connectStatus.hasPrefix("200 ") else { return end(c, status: connectStatus, body: Data()) }
                guard write(c, Data("HTTP/1.1 \(connectStatus)\r\n\r\n".utf8)), !noListener else { return }
                tunnel = guest
            case .page:
                if let worker, Self.path(of: head[0]) == "/worker.js" {
                    return end(c, status: status, body: Data(worker.utf8), type: "application/javascript")
                }
                return end(c, status: status, body: Data(page.utf8))
            case .refused(let status):
                return end(c, status: status, body: Data())
            }
        }
    }

    private static func path(of requestLine: String) -> String? {
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        let target = String(parts[1])
        if target.hasPrefix("/") { return target.split(separator: "?", maxSplits: 1).first.map(String.init) }
        return URL(string: target)?.path
    }

    /// The helper's own words for it (`asks_key` in `managed_ports.zig`).
    private static let asksKey = "407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Ravine preview\""

    private func end(_ c: Int32, status: String, body: Data, type: String = "text/html") {
        let reply = "HTTP/1.1 \(status)\r\nContent-Type: \(type); charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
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
    /// The load ended with an error, which is not the same as no end at all.
    struct LoadFailed: Error, Equatable { let code: Int }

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
    func previewView(
        proxyPort: UInt16, addresses: Set<PortPreview.Address>, history: String, key: PreviewKeyText? = nil
    ) async throws -> (WKWebView, String) {
        let config = PreviewWebConfiguration.make(history: history, computer: Self.computer, proxyPort: proxyPort, key: key)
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
        if let failure = waiter.failure { throw LoadFailed(code: (failure as NSError).code) }
        view.navigationDelegate = nil
    }

    func cleanUp(_ view: WKWebView, rules: String, history: String) async {
        // Its content rules stay, as those of a preview that closes do.
        view.stopLoading()
        try? await WKContentRuleListStore.default()?.removeContentRuleList(forIdentifier: rules)
        let id = PortPreview.dataStoreID(history: history, computer: Self.computer)
        try? await WKWebsiteDataStore.remove(forIdentifier: id)
    }

    static func rules(_ open: [UInt16: UInt16], key: PreviewKeyText? = nil) -> PreviewProxyRules {
        PreviewProxyRules(computer: computer, open: open, key: key)
    }

    /// A key as a helper makes one, another each time.
    static func key() throws -> PreviewKeyText {
        try #require(PreviewKeyText((0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()))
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
            let cases: [Case], keyed: [Case]
        }
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("engine/src/helper/runner/preview_corpus.json")
        let corpus = try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: url))
        #expect(corpus.cases.count >= 13 && corpus.keyed.count >= 10)
        let key = try Self.key()
        let given = PreviewProxyRules.authorization(key) + "\r\n"
        let wrong = PreviewProxyRules.authorization(try Self.key()) + "\r\n"
        for (c, rules) in corpus.cases.map({ ($0, Self.rules([3000: 20_000])) })
            + corpus.keyed.map({ ($0, Self.rules([3000: 20_000], key: key)) }) {
            var tunnel: UInt16?
            var got: [Int] = []
            for text in c.sent {
                let filled = text.replacingOccurrences(of: "{guest}", with: "3000").replacingOccurrences(of: "{host}", with: "20000")
                    .replacingOccurrences(of: "{key}", with: given).replacingOccurrences(of: "{wrong}", with: wrong)
                let head = filled.components(separatedBy: "\r\n\r\n")[0].components(separatedBy: "\r\n")
                switch tunnel.map({ rules.forwarded(head, to: $0) }) ?? rules.proxied(head, asked: got.last == 407) {
                case .asksKey: got.append(407)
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

    /// The page and its WebSocket load through a proxy that asks for the key, which goes to the proxy
    /// and to nothing the page asks for.
    @Test func thePageAndItsWebSocketLoadWithTheKey() async throws {
        let port = UInt16(49_152)
        let key = try Self.key()
        let page = """
        <!doctype html><body>keyed<script>
        window.socket = new Promise((done) => {
          const s = new WebSocket("ws://3000.c7.localhost:\(port)/hot");
          s.onopen = () => done("open");
          s.onerror = () => done("failed");
        });
        </script></body>
        """
        let proxy = try LoopbackStub(proxy: Self.rules([3000: port], key: key), page: page)
        defer { proxy.stop() }
        let history = Self.history()
        let (view, rules) = try await previewView(
            proxyPort: proxy.port, addresses: [.init(guestPort: 3000, hostPort: port)], history: history, key: key)
        try await load(view, try #require(URL(string: "http://3000.c7.localhost:\(port)/")))
        let text = try await view.evaluateJavaScript("document.body.firstChild.textContent") as? String
        let socket = try await view.callAsyncJavaScript("return await window.socket", arguments: [:], in: nil, contentWorld: .page) as? String
        await cleanUp(view, rules: rules, history: history)
        #expect(text == "keyed" && socket == "open")
        #expect(proxy.keysAsked > 0, "the proxy never asked for the key")
        #expect(proxy.served.contains { $0[0].hasPrefix("GET /hot ") })
        let encoded = PreviewProxyRules.authorization(key).split(separator: " ")[2]
        for head in proxy.served {
            #expect(!head.contains { $0.lowercased().hasPrefix("proxy-authorization") || $0.contains(key.text) || $0.contains(encoded) }, "\(head)")
        }
    }

    /// With another preview's key, or none, the proxy serves nothing and the load fails at once:
    /// macOS asks the person for no password.
    @Test(arguments: [true, false]) func aProxyServesNothingWithoutItsKey(wrong: Bool) async throws {
        let port = UInt16(49_152)
        let proxy = try LoopbackStub(proxy: Self.rules([3000: port], key: try Self.key()))
        defer { proxy.stop() }
        let history = Self.history()
        let (view, rules) = try await previewView(
            proxyPort: proxy.port, addresses: [.init(guestPort: 3000, hostPort: port)], history: history,
            key: wrong ? try Self.key() : nil)
        await #expect(throws: LoadFailed(code: URLError.userAuthenticationRequired.rawValue)) {
            try await load(view, try #require(URL(string: "http://3000.c7.localhost:\(port)/")))
        }
        await cleanUp(view, rules: rules, history: history)
        #expect(proxy.served.isEmpty && proxy.keysAsked > 0)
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
        await #expect(throws: LoadFailed.self) { try await load(view, try #require(URL(string: "http://3000.c7.localhost:\(port)/"))) }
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

    /// A preview's window that is never shown: loaded through `proxy`, on port 3000 of the computer.
    private func window(
        proxy: LoopbackStub, port: UInt16, history: String, compile: @escaping PreviewWindowController.Compile
    ) throws -> (PreviewWindowController, URL) {
        let url = try #require(URL(string: "http://3000.c7.localhost:\(port)/"))
        let target = PortPreview.Target(
            computer: Self.computer, history: history, url: url, proxy: 1, proxyPort: proxy.port,
            addresses: [.init(guestPort: 3000, hostPort: port)])
        return (PreviewWindowController(target: target, key: nil, title: "web", compile: compile, onClose: {}), url)
    }

    private func cleanUp(_ window: PreviewWindowController, history: String) async {
        window.closeWindow()
        let id = PortPreview.dataStoreID(history: history, computer: Self.computer)
        try? await WKContentRuleListStore.default()?.removeContentRuleList(forIdentifier: "ravine.preview.\(id.uuidString)")
        try? await WKWebsiteDataStore.remove(forIdentifier: id)
    }

    /// Link previews (Force Touch / long press) are disabled so WebKit never previews or prefetches
    /// a link outside the preview window's navigation policy.
    @Test func theWebViewDisablesLinkPreviews() async throws {
        let proxy = try LoopbackStub(proxy: Self.rules([3000: 49_152]))
        defer { proxy.stop() }
        let history = Self.history()
        let (controller, _) = try window(proxy: proxy, port: 49_152, history: history, compile: PreviewWindowController.webKitCompile)
        let view = try #require(controller.window.contentView?.subviews.compactMap { $0 as? WKWebView }.first)
        #expect(view.allowsLinkPreview == false)
        await cleanUp(controller, history: history)
    }

    /// WebKit holds the service workers of a computer's preview to the content rules of the one opened before,
    /// also while a worker keeps beating after that window closes and is released and when the preview is opened again:
    /// neither `127.0.0.1` nor `localhost` reaches anything of the Mac's loopback.
    @Test func aServiceWorkerOfAPreviewOpenedAgainReachesNothingOfTheMac() async throws {
        let port = UInt16(49_152)
        let mac = try LoopbackStub(page: "went around the proxy")
        let proxy = try LoopbackStub(
            proxy: Self.rules([3000: port]), page: "<!doctype html><body>p</body>",
            worker: """
            const targets = ["http://127.0.0.1:\(mac.port)/", "http://localhost:\(mac.port)/"];
            const probe = () => Promise.all(
              targets.map((url) => fetch(url, { mode: "no-cors" }).then(() => "reached", () => "blocked"))
            );
            self.onmessage = (e) => {
              if (e.data === "beat") {
                e.waitUntil(new Promise((done) => {
                  let ticks = 0;
                  const id = setInterval(() => {
                    probe();
                    fetch("/sw-beat?from=tick").catch(() => {});
                    ticks += 1;
                    if (ticks >= 50) { clearInterval(id); done(); }
                  }, 40);
                }));
                e.ports[0].postMessage("beating");
                return;
              }
              e.waitUntil(probe().then((results) => e.ports[0].postMessage(results.join(","))));
            };
            """)
        defer { mac.stop(); proxy.stop() }
        let history = Self.history()

        func beats(_ from: String) -> Int {
            proxy.served.filter { $0[0].contains("/sw-beat?from=\(from) ") }.count
        }

        // First opening: register the worker, verify both 127.0.0.1 and localhost are blocked,
        // start it beating, close and release the controller and its web view, and prove the worker
        // keeps beating after deallocation without reaching the Mac's loopback.
        weak var releasedFirst: PreviewWindowController?
        weak var releasedFirstView: WKWebView?
        let ticksBeforeClose: Int
        do {
            var first: PreviewWindowController? = try window(
                proxy: proxy, port: port, history: history, compile: PreviewWindowController.webKitCompile).0
            releasedFirst = first
            first?.allow([.init(guestPort: 3000, hostPort: port), .init(guestPort: 8000, hostPort: 49_153)])
            try await until("the page of opening 1") { first?.showsPage == true }
            do {
                let firstView = try #require(first?.window.contentView?.subviews.compactMap { $0 as? WKWebView }.first)
                releasedFirstView = firstView
                #expect(firstView.allowsLinkPreview == false, "opening 1")
                let firstSaid = try await firstView.callAsyncJavaScript(
                    """
                    const made = await navigator.serviceWorker.register("/worker.js");
                    const worker = made.installing || made.waiting || made.active;
                    return await new Promise((done) => {
                      const line = new MessageChannel();
                      line.port1.onmessage = (e) => done(e.data);
                      worker.postMessage("go", [line.port2]);
                    });
                    """, arguments: [:], in: nil, contentWorld: .page) as? String
                #expect(firstSaid == "blocked,blocked", "opening 1")
                let beating = try await firstView.callAsyncJavaScript(
                    """
                    const made = await navigator.serviceWorker.ready;
                    const worker = made.active || made.waiting || made.installing;
                    return await new Promise((done) => {
                      const line = new MessageChannel();
                      line.port1.onmessage = (e) => done(e.data);
                      worker.postMessage("beat", [line.port2]);
                    });
                    """, arguments: [:], in: nil, contentWorld: .page) as? String
                #expect(beating == "beating")
            }
            ticksBeforeClose = beats("tick")
            autoreleasepool {
                first?.closeWindow()
                first = nil
            }
        }
        try await until("first preview released and service worker kept beating after close") {
            releasedFirst == nil && releasedFirstView == nil && beats("tick") >= ticksBeforeClose + 3
        }
        #expect(mac.connections == 0, "a service worker still beating after close reached the Mac")

        // Second opening in the same app run: the running service worker stays walled off.
        let (second, _) = try window(proxy: proxy, port: port, history: history, compile: PreviewWindowController.webKitCompile)
        second.allow([.init(guestPort: 3000, hostPort: port), .init(guestPort: 8000, hostPort: 49_153)])
        try await until("the page of opening 2") { second.showsPage }
        let secondView = try #require(second.window.contentView?.subviews.compactMap { $0 as? WKWebView }.first)
        #expect(secondView.allowsLinkPreview == false, "opening 2")
        let secondSaid = try await secondView.callAsyncJavaScript(
            """
            const made = await navigator.serviceWorker.register("/worker.js");
            const worker = made.installing || made.waiting || made.active;
            return await new Promise((done) => {
              const line = new MessageChannel();
              line.port1.onmessage = (e) => done(e.data);
              worker.postMessage("go", [line.port2]);
            });
            """, arguments: [:], in: nil, contentWorld: .page) as? String
        #expect(secondSaid == "blocked,blocked", "opening 2")
        #expect(mac.connections == 0, "a service worker went around the proxy")
        await cleanUp(second, history: history)
    }

    /// WebKit could not compile the content rules once, as on a full disk: asked for again, the same
    /// window compiles them anew and loads, and no longer says that it did not.
    @Test func aPreviewWhoseRulesFailedOnceLoadsWhenAskedAgain() async throws {
        let port = UInt16(49_152)
        let proxy = try LoopbackStub(proxy: Self.rules([3000: port]))
        defer { proxy.stop() }
        let history = Self.history()
        var compiles = 0
        let (window, url) = try window(proxy: proxy, port: port, history: history) { id, rules, done in
            compiles += 1
            if compiles == 1 || compiles == 3 { done(nil) } else { PreviewWindowController.webKitCompile(id, rules, done) }
        }
        window.allow([.init(guestPort: 3000, hostPort: port), .init(guestPort: 8000, hostPort: 49_153)])
        #expect(window.subtitle.hasPrefix("Not loaded: content rules failed") && compiles == 1 && window.showsFailure)
        window.load(url, title: "web")
        try await until("the page is asked for") { !proxy.served.isEmpty }
        #expect(compiles == 2 && window.subtitle.hasPrefix("3000.c7.localhost"))

        // The same for a port opened while the page shows: the next change of the ports mends it, and the
        // page is there again.
        try await until("the page shows") { window.showsPage && !window.showsFailure }
        window.allow([.init(guestPort: 3000, hostPort: port)])
        #expect(compiles == 3 && window.subtitle.hasPrefix("Not loaded: content rules failed") && window.showsFailure)
        window.allow([.init(guestPort: 3000, hostPort: port), .init(guestPort: 9000, hostPort: 49_154)])
        try await until("the rules are in place") { window.subtitle.hasPrefix("3000.c7.localhost") }
        #expect(compiles == 4 && window.showsPage && !window.showsFailure)
        await cleanUp(window, history: history)
    }

    /// The development server on the port is not up: the window says that nothing answers there, and
    /// says its address again once a page came.
    @Test func aPreviewOfAPortWithNoListenerSaysSo() async throws {
        let port = UInt16(49_152)
        let proxy = try LoopbackStub(proxy: Self.rules([3000: port]), noListener: true)
        defer { proxy.stop() }
        let history = Self.history()
        let (window, url) = try window(proxy: proxy, port: port, history: history, compile: PreviewWindowController.webKitCompile)
        window.allow([.init(guestPort: 3000, hostPort: port), .init(guestPort: 8000, hostPort: 49_153)])
        window.load(url, title: "web")
        try await until("the load ended") { window.problem != nil }
        #expect(window.problem == "Not loaded: nothing answers on port 3000" && window.subtitle.hasPrefix(window.problem ?? "-"))
        await cleanUp(window, history: history)
    }

    /// A load that another one replaced, or that the window's own policy stopped, says nothing.
    @Test func aLoadStoppedOnPurposeIsNoFailure() {
        #expect(PreviewWindowController.notLoaded(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)) == nil)
        #expect(PreviewWindowController.notLoaded(NSError(domain: "WebKitErrorDomain", code: 102)) == nil)
        let refused = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        #expect(PreviewWindowController.notLoaded(refused) == "Not loaded: nothing answers")
        #expect(PreviewWindowController.notLoaded(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))?.hasPrefix("Not loaded: ") == true)
    }

    // MARK: The preview window

    /// A preview window on `proxy`, started; the caller closes it and removes its web data.
    func openWindow(proxyPort: UInt16, history: String, path: String = "/") throws -> PreviewWindowController {
        let port = UInt16(49_152)
        let controller = PreviewWindowController(
            target: .init(
                computer: Self.computer, history: history,
                url: try #require(URL(string: "http://3000.c7.localhost:\(port)\(path)")), proxy: 1, proxyPort: proxyPort,
                addresses: [.init(guestPort: 3000, hostPort: port)]),
            key: nil, title: "dev-box", onClose: {})
        controller.window.animationBehavior = .none
        controller.start()
        return controller
    }

    func close(_ controller: PreviewWindowController, history: String) async {
        controller.closeWindow()
        try? await WKWebsiteDataStore.remove(forIdentifier: PortPreview.dataStoreID(history: history, computer: Self.computer))
    }

    /// A page the proxy refuses, or that answers an error with nothing in it, is said in the
    /// window: neither leaves it blank.
    @Test(arguments: [("403 Forbidden", "200 OK"), ("200 Connection Established", "502 Bad Gateway")])
    func aPageThatDoesNotLoadIsSaidInTheWindow(connectStatus: String, status: String) async throws {
        let proxy = try LoopbackStub(proxy: Self.rules([3000: 49_152]), page: "", connectStatus: connectStatus, status: status)
        defer { proxy.stop() }
        let history = Self.history()
        let controller = try openWindow(proxyPort: proxy.port, history: history)
        defer { controller.closeWindow() }
        try await until("the failure") { controller.failure != nil }
        #expect(controller.showsFailure)
        #expect(controller.failure?.contains(status.hasPrefix("502") ? "502" : "3000.c7.localhost") == true)

        // Asked again, the page is asked of the proxy again.
        let asked = proxy.heads.count
        controller.retry()
        try await until("a second load") { proxy.heads.count > asked && !controller.isRetrying }
        #expect(controller.showsFailure)
        await close(controller, history: history)
    }

    /// A page that loads shows no failure.
    @Test func aPageThatLoadsShowsNoFailure() async throws {
        let proxy = try LoopbackStub(proxy: Self.rules([3000: 49_152]), page: "<!doctype html><body>p</body>")
        defer { proxy.stop() }
        let history = Self.history()
        let controller = try openWindow(proxyPort: proxy.port, history: history)
        try await until("the page") { controller.showsPage }
        #expect(controller.failure == nil)
        #expect(!controller.showsFailure)
        await close(controller, history: history)
    }

    /// The window opens over Ravine's main window, not in the middle of whichever screen has the
    /// keyboard.
    @Test func theWindowOpensOverTheMainWindow() async throws {
        let screen = try #require(NSScreen.screens.last).visibleFrame
        let main = NSWindow(
            contentRect: NSRect(x: screen.minX + 20, y: screen.minY + 20, width: 1120, height: 800),
            styleMask: [.borderless], backing: .buffered, defer: false)
        main.isReleasedWhenClosed = false
        main.animationBehavior = .none
        main.alphaValue = 0
        main.orderFrontRegardless()
        let previous = RavineMainWindow.current
        RavineMainWindow.current = main
        defer {
            RavineMainWindow.current = previous
            main.close()
        }
        let proxy = try LoopbackStub(proxy: Self.rules([3000: 49_152]))
        defer { proxy.stop() }
        let history = Self.history()
        let controller = try openWindow(proxyPort: proxy.port, history: history)
        let frame = controller.window.frame
        #expect(frame == RavineMainWindow.frame(of: frame.size, over: main.frame, in: screen))
        #expect(screen.contains(frame))
        await close(controller, history: history)
    }
}

/// Where a window that opens over the main one goes.
@MainActor
@Suite(.serialized) struct WindowPlacementTests {
    /// The Settings window comes to the main window's screen each time it opens, and stays where
    /// its owner puts it while it is open.
    @Test func settingsOpenOverTheMainWindow() throws {
        let defaults = try #require(UserDefaults(suiteName: "placement-\(UUID().uuidString)"))
        let settings = SettingsWindow(defaults: defaults) { _ in }, window = settings.fill()
        let previous = RavineMainWindow.current
        defer {
            RavineMainWindow.current = previous
            window.close()
        }
        window.animationBehavior = .none
        window.alphaValue = 0
        for screen in NSScreen.screens {
            let visible = screen.visibleFrame
            let main = NSWindow(
                contentRect: NSRect(x: visible.midX - 220, y: visible.midY - 180, width: 440, height: 360), styleMask: [.borderless],
                backing: .buffered, defer: false)
            main.isReleasedWhenClosed = false
            main.animationBehavior = .none
            main.alphaValue = 0
            main.orderFrontRegardless()
            defer { main.close() }
            RavineMainWindow.current = main
            // Wherever it was last, it opens over the main window.
            settings.fill().setFrameOrigin(NSScreen.screens[0].visibleFrame.origin)
            settings.show()
            #expect(window.screen == screen)
            #expect(window.frame == RavineMainWindow.frame(of: window.frame.size, over: main.frame, in: visible))
            // Moved by its owner while open, it stays when it is asked for again.
            window.setFrameOrigin(visible.origin)
            settings.show()
            #expect(window.frame.origin == visible.origin)
            window.close()
        }
    }

    /// Two screens side by side, the second left of the first and without a menu bar.
    static let primary = NSRect(x: 0, y: 0, width: 1920, height: 1050)
    static let left = NSRect(x: -1920, y: 37, width: 1920, height: 1050)

    @Test func itIsCenteredOverTheMainWindow() {
        let main = NSRect(x: 892, y: 100, width: 1000, height: 900)
        let frame = RavineMainWindow.frame(of: NSSize(width: 440, height: 368), over: main, in: Self.primary)
        #expect(frame == NSRect(x: 1172, y: 366, width: 440, height: 368))
    }

    @Test func itStaysWholeOnTheMainWindowsScreen() {
        for (main, screen) in [
            (NSRect(x: 1500, y: 0, width: 420, height: 300), Self.primary),
            (NSRect(x: -1920, y: 900, width: 420, height: 187), Self.left),
        ] {
            let frame = RavineMainWindow.frame(of: NSSize(width: 1100, height: 792), over: main, in: screen)
            #expect(screen.contains(frame), "\(frame)")
        }
    }

    /// A window larger than the screen keeps its title bar and its left edge in reach.
    @Test func oneLargerThanTheScreenKeepsItsTopLeftInReach() {
        let frame = RavineMainWindow.frame(of: NSSize(width: 2400, height: 1400), over: Self.primary, in: Self.primary)
        #expect(frame.minX == Self.primary.minX)
        #expect(frame.maxY == Self.primary.maxY)
    }
}
