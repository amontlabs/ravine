import AppKit
import Foundation
import RavineClient
import Testing
import WebKit

@testable import RavineAppCore
@testable import RavineAppUI

// The preview's web view, as `PreviewWebConfiguration` sets it up, against WebKit on this Mac: a
// stub of the preview proxy on loopback records what reaches it, and listeners on the Mac ports
// the page names record any connection that went around it.

/// A loopback listener on 127.0.0.1 and ::1 at one port. As a proxy it answers `CONNECT` and then
/// the request inside the tunnel, or a request with a whole URL, with `page`; else it answers
/// any request with `page` and only counts it.
final class LoopbackStub: @unchecked Sendable {
    let port: UInt16
    private let sockets: [Int32]
    private let lock = NSLock()
    private var _heads: [String] = []
    private var _connections = 0
    private var stopped = false
    private let proxy: Bool
    private let page: String
    private let connectStatus: String
    private let status: String

    /// The first line of every request head received, `CONNECT` lines included.
    var heads: [String] { lock.withLock { _heads } }
    /// Every connection accepted, on either address.
    var connections: Int { lock.withLock { _connections } }

    struct Failed: Error, CustomStringConvertible { let description: String }

    /// `connectStatus` answers a `CONNECT`, which opens a tunnel only when it is 200; `status`
    /// answers any other request.
    init(
        proxy: Bool, page: String = "<!doctype html><title>stub</title>",
        connectStatus: String = "200 Connection Established", status: String = "200 OK"
    ) throws {
        self.proxy = proxy
        self.page = page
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
        while true {
            guard let line = readHead(c, &buffer) else { return }
            lock.withLock { _heads.append(line) }
            if proxy, line.hasPrefix("CONNECT ") {
                let refused = !connectStatus.hasPrefix("200 ")
                let end = refused ? "Content-Length: 0\r\nConnection: close\r\n\r\n" : "\r\n"
                guard write(c, Data("HTTP/1.1 \(connectStatus)\r\n\(end)".utf8)), !refused else { return }
                continue
            }
            let body = Data(page.utf8)
            let reply = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
            _ = write(c, Data(reply.utf8) + body)
            return
        }
    }

    /// The first line of the next request head, the head taken out of `buffer`.
    private func readHead(_ c: Int32, _ buffer: inout Data) -> String? {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = recv(c, &chunk, chunk.count, 0)
            if n <= 0 || buffer.count > 65_536 { return nil }
            buffer.append(contentsOf: chunk[..<n])
        }
        let end = buffer.range(of: Data("\r\n\r\n".utf8))!
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        buffer = Data(buffer[end.upperBound...])
        return String(head.split(separator: "\r\n", maxSplits: 1).first ?? "")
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
        let config = PreviewWebConfiguration.make(history: history, computer: Self.computer, proxyPort: proxyPort)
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

    static func history() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// WebKit's own switches for WebRTC's peer connections and for DNS prefetching are there on
    /// this Mac, and the preview turns both off.
    @Test func theWebViewSwitchesOffPeerConnectionsAndDNSPrefetching() {
        let config = PreviewWebConfiguration.make(history: Self.history(), computer: Self.computer, proxyPort: 1)
        let state = PreviewWebConfiguration.aroundProxy(config.preferences)
        #expect(state.peerConnections == false)
        #expect(state.dnsPrefetching == false)
        #expect(config.userContentController.userScripts.contains { !$0.isForMainFrameOnly && $0.source == PortPreview.withoutWebRTC })
    }

    /// A `.localhost` name of the computer goes to the preview proxy, never straight to its Mac
    /// port. WebKit sends `localhost` and `127.0.0.1` straight to the Mac, around the proxy: the
    /// content rules are what stop the page's loads, sockets and preconnects to them.
    @Test func everyLoadGoesThroughTheProxyAndPreconnectsDoNotGoAround() async throws {
        let forward = try LoopbackStub(proxy: false, page: "went around the proxy")
        let other = try LoopbackStub(proxy: false, page: "went around the proxy")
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
        let proxy = try LoopbackStub(proxy: true, page: page)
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
        let proxy = try LoopbackStub(proxy: true, page: "<!doctype html><body>p</body>")
        defer { proxy.stop() }
        let history = Self.history()
        let port = UInt16(49_152)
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

    // MARK: The preview window

    /// A preview window on `proxy`, started; the caller closes it and removes its web data.
    func openWindow(proxyPort: UInt16, history: String, path: String = "/") throws -> PreviewWindowController {
        let port = UInt16(49_152)
        let controller = PreviewWindowController(
            target: .init(
                computer: Self.computer, history: history,
                url: try #require(URL(string: "http://3000.c7.localhost:\(port)\(path)")), proxyPort: proxyPort,
                addresses: [.init(guestPort: 3000, hostPort: port)]),
            title: "dev-box", onClose: {})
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
        let proxy = try LoopbackStub(proxy: true, page: "", connectStatus: connectStatus, status: status)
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
        let proxy = try LoopbackStub(proxy: true, page: "<!doctype html><body>p</body>")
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
        main.alphaValue = 0
        main.orderFrontRegardless()
        let previous = RavineMainWindow.current
        RavineMainWindow.current = main
        defer {
            RavineMainWindow.current = previous
            main.close()
        }
        let proxy = try LoopbackStub(proxy: true)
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
    /// its owner puts it while it is open. Seen only on a Mac with two screens.
    @Test(.enabled(if: NSScreen.screens.count > 1)) func settingsOpenOnTheMainWindowsScreen() throws {
        let screens = NSScreen.screens
        func window(on screen: NSScreen) -> NSWindow {
            let visible = screen.visibleFrame
            let window = NSWindow(
                contentRect: NSRect(x: visible.midX - 220, y: visible.midY - 180, width: 440, height: 360),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.orderFrontRegardless()
            return window
        }
        let main = window(on: screens[1])
        let settings = window(on: screens[0])
        let previous = RavineMainWindow.current
        RavineMainWindow.current = main
        defer {
            RavineMainWindow.current = previous
            main.close()
            settings.close()
        }
        settings.contentView?.addSubview(OpensOnMainWindowsScreen.AnchorView())
        let center = NotificationCenter.default
        center.post(name: NSWindow.didBecomeKeyNotification, object: settings)
        #expect(settings.screen == screens[1])

        // Moved by its owner while open, it stays when it gets the keyboard again.
        settings.setFrameOrigin(screens[0].visibleFrame.origin)
        center.post(name: NSWindow.didBecomeKeyNotification, object: settings)
        #expect(settings.screen == screens[0])

        // Closed and opened again while another app has the keyboard, it comes back to the main
        // window's screen.
        center.post(name: NSWindow.willCloseNotification, object: settings)
        center.post(name: NSWindow.didChangeOcclusionStateNotification, object: settings)
        #expect(settings.screen == screens[1])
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
