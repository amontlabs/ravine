import AppKit
import Network
import RavineAppCore
import RavineClient
import WebKit

/// The browser Ravine starts to preview a computer's ports: one window per computer, whose web
/// view keeps its web data apart from every other computer's and from the Mac's browsers, and
/// sends every request through that computer's preview proxy, so through the computer's rules.
/// Its main frame loads only that computer's `<port>.c<id>.localhost` addresses; it opens no
/// window, shows no dialog of the page, uploads no file of the Mac and downloads nothing.
@MainActor
final class PreviewWindows: PreviewShowing {
    static let shared = PreviewWindows()

    /// The web data stores of the app: their ids, and the removal of one, whose reply comes also
    /// when it failed.
    struct WebDataStores {
        var list: @MainActor (_ reply: @escaping @MainActor ([UUID]) -> Void) -> Void
        var remove: @MainActor (_ id: UUID, _ reply: @escaping @MainActor () -> Void) -> Void

        static let webKit = WebDataStores(
            list: { reply in
                // WebKit sets itself up on the main thread when its first object is made: listing
                // the data stores before that crashes in WebKit's run loop.
                _ = WKWebsiteDataStore.default()
                WKWebsiteDataStore.fetchAllDataStoreIdentifiers { existing in
                    MainActor.assumeIsolated { reply(existing) }
                }
            },
            remove: { id, reply in
                WKWebsiteDataStore.remove(forIdentifier: id) { _ in
                    MainActor.assumeIsolated { reply() }
                }
            })
    }

    private struct Key: Hashable {
        let bridgeId: ObjectIdentifier
        let host: HostID
        let history: String
        let computer: UInt64
    }

    private var open: [Key: any PreviewWindow] = [:]
    /// Web data is being listed or removed. What a web view still held is removed again at the
    /// next sync.
    private var sweeping = false
    /// The fleet changed while `sweeping`: its computers are looked at again after it.
    private var sweepAgain = false
    /// The list of servers could not be read at some time since the app started: one added since
    /// then does not show that the others are in the list, so no web data is removed.
    private var listWasUnreadable = false
    private let webData: WebDataStores
    private let makeWindow: MakeWindow

    /// Makes a preview's window: what it shows, the key of its proxy, its title, and what runs once
    /// the person closes it.
    typealias MakeWindow = @MainActor (PortPreview.Target, PreviewKeyText?, String, @escaping () -> Void) -> any PreviewWindow

    init(
        webData: WebDataStores = .webKit,
        makeWindow: @escaping MakeWindow = { PreviewWindowController(target: $0, key: $1, title: $2, onClose: $3) }
    ) {
        self.webData = webData
        self.makeWindow = makeWindow
    }

    private func key(_ target: PortPreview.Target, bridge: PresenterBridge, host: HostID) -> Key {
        Key(bridgeId: ObjectIdentifier(bridge), host: host, history: target.history, computer: target.computer)
    }

    func showAgain(_ target: PortPreview.Target, computerName: String, bridge: PresenterBridge, host: HostID) -> Bool {
        guard let window = open[key(target, bridge: bridge, host: host)], window.proxy == target.proxy else { return false }
        window.allow(target.addresses)
        window.load(target.url, title: computerName)
        window.bringForward()
        return true
    }

    /// Closes the window of another opening of the computer's preview, when there is one. When the
    /// new window closes, the computer's preview proxy is closed through `bridge`.
    func show(_ target: PortPreview.Target, key proxyKey: PreviewKeyText?, computerName: String, bridge: PresenterBridge, host: HostID) {
        let key = key(target, bridge: bridge, host: host)
        open[key]?.closeWindow()
        let window = makeWindow(target, proxyKey, computerName) { [weak self, weak bridge] in
            self?.open[key] = nil
            // A proxy nobody previews through is closed: no program of the Mac keeps a way into
            // the computer's ports and rules.
            guard let bridge, !bridge.isClosed else { return }
            if bridge.shownHost == host {
                guard let p = bridge.projection, p.history == key.history,
                      let row = p.previewPort(of: key.computer), row.state == .open, row.id == target.proxy
                else { return }
                _ = try? bridge.act(.closePort(port: row.id), on: host, history: key.history)
            } else {
                guard bridge.host(host)?.history == key.history else { return }
                _ = try? bridge.act(.closePort(port: target.proxy), on: host, history: key.history)
            }
        }
        open[key] = window
        window.start()
    }

    /// Follows every host's state in `fleet`: a window whose host, history, computer or preview
    /// proxy is gone closes; one still open loads only the forwards open now; once every host in
    /// `fleet` has given its state, the web data of every computer none of them holds is removed.
    func sync(fleet: FleetStore) {
        let bridge = fleet.bridge
        let currentBridgeId = ObjectIdentifier(bridge)
        let knownHosts = Set(fleet.hosts)
        for (key, controller) in open {
            guard key.bridgeId == currentBridgeId, knownHosts.contains(key.host) else {
                controller.closeWindow()
                open[key] = nil
                continue
            }
            if bridge.shownHost == key.host {
                guard let p = bridge.projection else {
                    controller.closeWindow()
                    open[key] = nil
                    continue
                }
                let proxy = key.history == p.history ? p.previewPort(of: key.computer) : nil
                if proxy == nil || proxy?.state != .open || proxy?.id != controller.proxy {
                    controller.closeWindow()
                    open[key] = nil
                } else {
                    controller.allow(PortPreview.addresses(computer: key.computer, in: p))
                }
            } else {
                guard let hostState = bridge.host(key.host),
                      hostState.history == key.history,
                      hostState.computers?.contains(where: { $0.id == key.computer }) == true
                else {
                    controller.closeWindow()
                    open[key] = nil
                    continue
                }
            }
        }
        if fleet.registryError != nil { listWasUnreadable = true }
        sweep(fleet: fleet)
    }

    /// The history and computers of every host of `fleet`; nil while one has not given its state
    /// since the app started, or when the list of hosts could not be read, since web data of a
    /// host not known here cannot be told from data of a computer that is gone.
    private func scopes(of fleet: FleetStore) -> [(history: String, computers: [UInt64])]? {
        guard !listWasUnreadable else { return nil }
        var scopes: [(history: String, computers: [UInt64])] = []
        for host in fleet.hosts {
            guard let hostState = fleet.hostState(for: host),
                  let history = hostState.history,
                  let computers = hostState.computers
            else { return nil }
            scopes.append((history, computers.map(\.id)))
        }
        return scopes
    }

    static func staleDataStores(_ existing: [UUID], scopes: [(history: String, computers: [UInt64])]) -> [UUID] {
        guard let first = scopes.first else { return [] }
        var stale = Set(PortPreview.staleDataStores(existing, history: first.history, computers: first.computers))
        for scope in scopes.dropFirst() {
            stale.formIntersection(PortPreview.staleDataStores(existing, history: scope.history, computers: scope.computers))
        }
        return existing.filter { stale.contains($0) }
    }

    private func sweep(fleet: FleetStore) {
        guard scopes(of: fleet) != nil else { return }
        guard !sweeping else {
            sweepAgain = true
            return
        }
        sweeping = true
        webData.list { [weak self] existing in
            guard let self else { return }
            // The computers there are now, not when the listing was asked: one made since then may
            // have web data in it.
            let stale = scopes(of: fleet).map { Self.staleDataStores(existing, scopes: $0) } ?? []
            var left = stale.count
            guard left > 0 else {
                swept(fleet: fleet)
                return
            }
            for id in stale {
                webData.remove(id) { [weak self] in
                    left -= 1
                    if left == 0 { self?.swept(fleet: fleet) }
                }
            }
        }
    }

    private func swept(fleet: FleetStore) {
        sweeping = false
        guard sweepAgain else { return }
        sweepAgain = false
        sweep(fleet: fleet)
    }
}

/// What `PreviewWindows` does with one computer's preview window.
@MainActor
protocol PreviewWindow: AnyObject {
    /// The port row of the preview proxy it was made for.
    var proxy: UInt64 { get }
    /// Shows the window and loads its first address.
    func start()
    /// Lets the page load `addresses` and nothing else of the Mac's loopback.
    func allow(_ addresses: Set<PortPreview.Address>)
    func load(_ url: URL, title: String)
    func bringForward()
    /// Closes it as the app does, which closes no proxy.
    func closeWindow()
}

/// One computer's preview window. It has the key of its proxy only to give it to its web view.
@MainActor
final class PreviewWindowController: NSObject, PreviewWindow, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let computer: UInt64
    let proxy: UInt64
    private let rulesID: String
    let window: NSWindow
    private let webView: WKWebView
    private var pending: URL?
    /// The address the main frame was last sent to: what "Try again" loads.
    private var asked: URL
    /// The main frame shows a page.
    private(set) var showsPage = false
    /// Why the last page did not load, shown over the web view until a page does.
    private(set) var failure: String?
    /// The page that did not load is asked for again.
    private(set) var isRetrying = false
    /// The policy that last ended a navigation showed why.
    private var policyGaveReason = false
    private var failureView: PreviewFailureView?
    /// The content rules of `addresses` are in place: a load waits for them until then.
    private var ready = false
    private var onClose: (() -> Void)?
    /// The open forwards the main frame and the content rules let the page load.
    private(set) var addresses: Set<PortPreview.Address>
    /// The content rules last asked for; a compile that ends after a newer one began is dropped.
    private var rulesAsked = 0
    /// The last compile ended with no rules: none is under way, and the next load asks for one.
    private var rulesFailed = false
    private let compile: Compile
    private var closed = false
    /// What the window says after its address: that this WebKit has no switch for WebRTC or for DNS
    /// prefetching, and that its proxy asks for no key.
    private let notices: [String]
    /// The address the window says it shows.
    private var address = ""
    /// Why nothing is loaded, said in place of the address.
    private(set) var problem: String? { didSet { sayAddress() } }
    /// What the window says under its title.
    var subtitle: String { window.subtitle }

    /// Compiles the content rules `rules` under `id`; gives nil when they could not be.
    typealias Compile = @MainActor (_ id: String, _ rules: String, _ done: @escaping @MainActor (WKContentRuleList?) -> Void) -> Void

    static let webKitCompile: Compile = { id, rules, done in
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: id, encodedContentRuleList: rules) { list, _ in
            MainActor.assumeIsolated { done(list) }
        }
    }

    init(
        target: PortPreview.Target, key: PreviewKeyText?, title: String, compile: @escaping Compile = PreviewWindowController.webKitCompile,
        onClose: @escaping () -> Void
    ) {
        self.compile = compile
        computer = target.computer
        proxy = target.proxy
        addresses = target.addresses
        rulesID = "ravine.preview.\(PortPreview.dataStoreID(history: target.history, computer: target.computer).uuidString)"
        pending = target.url
        asked = target.url
        self.onClose = onClose
        let config = PreviewWebConfiguration.make(history: target.history, computer: target.computer, proxyPort: target.proxyPort, key: key)
        notices = Self.notices(guarded: PreviewWebConfiguration.isGuarded(config.preferences), keyed: key != nil)
        webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsLinkPreview = false
        webView.setAccessibilityIdentifier("ravine.preview.webView")

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(RavineAccessibilityID.previewWindow)
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 1100, height: 760))
        webView.frame = content.bounds
        webView.autoresizingMask = [.width, .height]
        content.addSubview(webView)
        window.contentView = content
        super.init()
        if !RavineMainWindow.place(window) { window.center() }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        window.delegate = self
        setTitle(title, url: target.url)
    }

    /// Compiles the content rules, then loads the first address: nothing loads without them.
    func start() {
        bringForward()
        compileRules()
    }

    /// Lets the page load `addresses` and nothing else of the Mac's loopback: the main frame at
    /// once, and the page's own loads once the new content rules are compiled. An address loaded
    /// meanwhile waits for them, as the old rules would block a newly opened forward.
    func allow(_ addresses: Set<PortPreview.Address>) {
        guard addresses != self.addresses else { return }
        self.addresses = addresses
        ready = false
        compileRules()
    }

    private func compileRules() {
        rulesAsked += 1
        rulesFailed = false
        let asked = rulesAsked
        compile(rulesID, PortPreview.contentRules(computer: computer, addresses: addresses)) { [weak self] list in
            guard let self, asked == self.rulesAsked, !self.closed else { return }
            guard let list else {
                self.rulesFailed = true
                self.webView.stopLoading()
                self.show(failure: DesignCopy.Ports.previewRulesFailed, inShort: DesignCopy.Ports.previewRulesFailedShort)
                return
            }
            // The old rules give way to the new ones in one step: no load sees neither.
            let controller = self.webView.configuration.userContentController
            controller.removeAllContentRuleLists()
            controller.add(list)
            self.ready = true
            if self.failure == DesignCopy.Ports.previewRulesFailed {
                if self.showsPage, self.pending == nil {
                    self.clearFailure()
                } else {
                    // The load the missing rules stopped is asked for again.
                    self.problem = nil
                    self.pending = self.pending ?? self.asked
                }
            }
            if let url = self.pending {
                self.pending = nil
                self.load(url)
            }
        }
    }

    func load(_ url: URL, title: String) {
        setTitle(title, url: url)
        load(url)
    }

    private func load(_ url: URL) {
        asked = url
        if let failure { cover(failure, retrying: true) }
        guard ready else {
            pending = url
            if rulesFailed { compileRules() }
            return
        }
        webView.load(URLRequest(url: url))
    }

    // MARK: A page that does not load

    /// Loads the page that did not load again, and the content rules first when they failed.
    func retry() {
        load(asked)
    }

    /// The failure covers the web view.
    var showsFailure: Bool { failureView?.superview != nil }

    /// Says why the page did not load: over the web view, which WebKit leaves blank, and `inShort` in
    /// place of the address.
    private func show(failure reason: String, inShort: String = DesignCopy.Ports.previewNotLoaded) {
        guard !closed else { return }
        problem = inShort
        cover(reason, retrying: false)
    }

    private func cover(_ reason: String, retrying: Bool) {
        failure = reason
        isRetrying = retrying
        if failureView == nil, let content = window.contentView {
            let view = PreviewFailureView { [weak self] in self?.retry() }
            view.frame = content.bounds
            view.autoresizingMask = [.width, .height]
            content.addSubview(view)
            failureView = view
        }
        failureView?.show(reason, isRetrying: retrying)
    }

    private func clearFailure() {
        failure = nil
        problem = nil
        isRetrying = false
        failureView?.removeFromSuperview()
        failureView = nil
    }

    private func navigationFailed(_ error: any Error) {
        let error = error as NSError
        // Another load took its place, and says how it ends itself.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        // The navigation or response policy said no. A page already there stays; when there is
        // none and the policy gave no reason, the answer was nothing the view can show.
        if error.domain == "WebKitErrorDomain", error.code == Self.interruptedByPolicy {
            if !policyGaveReason, failure != nil || !showsPage {
                show(failure: DesignCopy.Ports.previewNotAPage)
            }
            return
        }
        // The proxy ends the connection when nothing listens on the port, so WebKit says only that
        // it was lost.
        let inShort = Self.notLoaded(error) ?? DesignCopy.Ports.previewNotLoaded
        let unanswered = [NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut]
        if error.domain == NSURLErrorDomain, unanswered.contains(error.code) {
            show(failure: DesignCopy.Ports.previewNoAnswer
                .replacingOccurrences(of: "{host}", with: asked.host(percentEncoded: false) ?? asked.absoluteString), inShort: inShort)
        } else {
            show(failure: error.localizedDescription, inShort: inShort)
        }
    }

    /// WebKit's `WebKitErrorFrameLoadInterruptedByPolicyChange`, which Swift does not name.
    private static let interruptedByPolicy = 102

    func bringForward() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func closeWindow() {
        // Closed by the app: the proxy is already gone or going.
        onClose = nil
        window.close()
    }

    private func setTitle(_ name: String, url: URL) {
        window.title = "\(name) · \(DesignCopy.Ports.preview)"
        address = url.host(percentEncoded: false) ?? ""
        problem = nil
    }

    private func sayAddress() {
        window.subtitle = ([problem ?? address] + notices).joined(separator: " · ")
    }

    static func notices(guarded: Bool, keyed: Bool) -> [String] {
        (keyed ? [] : [DesignCopy.Ports.previewShared]) + (guarded ? [] : [DesignCopy.Ports.previewUnguarded])
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        closed = true
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        // The content rules stay: WebKit holds the service workers of the computer's next preview to
        // them too, and without any a worker loads from the Mac's loopback around the proxy.
        webView.removeFromSuperview()
        clearFailure()
        let done = onClose
        onClose = nil
        done?()
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        let allowed = Self.allows(action, computer: computer, addresses: addresses)
        if action.targetFrame?.isMainFrame == true, let url = action.request.url {
            if allowed {
                asked = url
                policyGaveReason = false
            } else if !showsPage {
                policyGaveReason = true
                show(failure: DesignCopy.Ports.previewOutside
                    .replacingOccurrences(of: "{host}", with: url.host(percentEncoded: false) ?? url.absoluteString))
            }
        }
        decisionHandler(allowed ? .allow : .cancel, preferences)
    }

    /// The navigation policy: no download, no new window, a main frame only on this computer's
    /// open forwards, and a frame only on what a web page may load.
    static func allows(_ action: WKNavigationAction, computer: UInt64, addresses: Set<PortPreview.Address>) -> Bool {
        guard !action.shouldPerformDownload, let frame = action.targetFrame, let url = action.request.url else { return false }
        return frame.isMainFrame
            ? PortPreview.allowsMainFrame(url, computer: computer, addresses: addresses)
            : PortPreview.allowsSubframe(url)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        // An error with nothing in it, as the preview proxy answers one, would show as a blank page.
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse,
           http.statusCode >= 400, http.expectedContentLength == 0 {
            policyGaveReason = true
            show(failure: DesignCopy.Ports.previewEmptyAnswer
                .replacingOccurrences(of: "{status}", with: "\(http.statusCode)"))
            decisionHandler(.cancel)
            return
        }
        // What the view cannot show would be downloaded.
        decisionHandler(response.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        showsPage = true
        clearFailure()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        navigationFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        navigationFailed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        showsPage = false
        show(failure: DesignCopy.Ports.previewStopped)
    }

    /// Why a load of the main frame ended with nothing to show, in the few words the title bar has room
    /// for. Nil for one that another load took the place of, or that the policy here stopped: what was
    /// said before stays.
    static func notLoaded(_ error: NSError) -> String? {
        switch (error.domain, error.code) {
        case (NSURLErrorDomain, NSURLErrorCancelled), ("WebKitErrorDomain", interruptedByPolicy):
            return nil
        case (NSURLErrorDomain, NSURLErrorNetworkConnectionLost), (NSURLErrorDomain, NSURLErrorCannotConnectToHost):
            let url = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL
            let port = url?.host(percentEncoded: false)?.split(separator: ".").first.flatMap { UInt16($0) }
            return CopyTemplate.fill(
                port == nil ? DesignCopy.Ports.previewNoAnswerShort : DesignCopy.Ports.previewNoListener, ["port": port.map(String.init) ?? ""])
        default:
            return "\(DesignCopy.Ports.previewNotLoaded): \(error.localizedDescription)"
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
        download.cancel { _ in }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
        download.cancel { _ in }
    }

    // MARK: WKDownloadDelegate

    func download(
        _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
        completionHandler: @escaping @MainActor (URL?) -> Void
    ) {
        completionHandler(nil)
    }

    // MARK: WKUIDelegate

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        completionHandler()
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        completionHandler(false)
    }

    func webView(
        _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        completionHandler(nil)
    }

    /// No file of the Mac goes into the page.
    func webView(
        _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor ([URL]?) -> Void
    ) {
        completionHandler(nil)
    }

    func webView(
        _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }
}

/// What the preview window shows in place of a page that did not load.
final class PreviewFailureView: Pane {
    private let reason = OpticalLabel("", .ink2, size: Plex.Size.small, lines: 0).selectable()
    private let again: OpticalButton

    init(retry: @escaping @MainActor () -> Void) {
        again = OpticalButton(DesignCopy.Ports.previewRetry, compact: true, id: RavineAccessibilityID.previewRetry, onPress: retry)
        super.init(background: .e1)
        setGroup(RavineAccessibilityID.previewFailure)
        let title = OpticalLabel(DesignCopy.Ports.previewFailedTitle, lines: 0)
        for words in [title, reason] { words.alignment = .center }
        let said = Stack.column([title, reason], spacing: 4)
        let column = Stack.column([said, again], spacing: 12, fills: false)
        column.alignment = .centerX
        center(column)
        column.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        column.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40).isActive = true
    }

    func show(_ reason: String, isRetrying: Bool) {
        self.reason.text = reason
        again.isBusy = isRetrying
    }
}

/// What the preview windows follow on one host: its computers, their preview proxies, and the
/// forwards a page in one of them may load.
struct PreviewKeep: Equatable {
    let host: HostID
    let history: String?
    let computers: [UInt64]
    let ports: [PortRow]

    @MainActor
    init(host: HostID, bridge: PresenterBridge) {
        self.host = host
        if bridge.shownHost == host, let p = bridge.projection {
            history = p.history
            computers = p.computers.map(\.id)
            ports = p.ports.filter { $0.kind == .preview || $0.kind == .forward }
        } else {
            let state = bridge.host(host)
            history = state?.history
            computers = state?.computers?.map(\.id) ?? []
            ports = []
        }
    }
}

/// The web view settings of a computer's preview: its own web data, every request through the
/// computer's preview proxy, and nothing of the page that reaches the network around it.
@MainActor
enum PreviewWebConfiguration {
    /// WebKit gives `key` to the proxy, and to nothing else, when the proxy asks for it: the page
    /// never sees it, and no code of the app is asked for it again. Nil for a proxy that asks for none:
    /// one that asks all the same, as another preview's at the same port, serves it nothing.
    static func make(history: String, computer: UInt64, proxyPort: UInt16, key: PreviewKeyText?) -> WKWebViewConfiguration {
        let data = WKWebsiteDataStore(forIdentifier: PortPreview.dataStoreID(history: history, computer: computer))
        var proxy = ProxyConfiguration(
            httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: proxyPort) ?? .any))
        // Never around the proxy: a request it cannot carry fails.
        proxy.allowFailover = false
        // With no credential, or an empty one, a proxy that asks for one has macOS ask the person for
        // its password, and the load waits for that answer. A text that is no key is refused at once.
        proxy.applyCredential(username: PreviewKeyText.user, password: key?.text ?? "none")
        data.proxyConfigurations = [proxy]

        let config = WKWebViewConfiguration()
        config.websiteDataStore = data
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Safe Browsing would look the page up from the Mac, outside the proxy.
        config.preferences.isFraudulentWebsiteWarningEnabled = false
        switchOffAroundProxy(config.preferences)
        config.userContentController.addUserScript(
            WKUserScript(source: PortPreview.withoutWebRTC, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        return config
    }

    /// What of WebKit reaches the network outside the proxy, switched off where this WebKit has
    /// the switch (they are not public): WebRTC's peer connections, in every frame including an
    /// empty one no script runs in, and the DNS lookups of the names a page links to. Returns
    /// which were switched off.
    @discardableResult
    static func switchOffAroundProxy(_ preferences: WKPreferences) -> (peerConnections: Bool, dnsPrefetching: Bool) {
        (set(preferences, "_setPeerConnectionEnabled:", read: "_peerConnectionEnabled", false),
         set(preferences, "_setDNSPrefetchingEnabled:", read: "_dnsPrefetchingEnabled", false))
    }

    /// Whether both switches are off in `preferences`.
    static func isGuarded(_ preferences: WKPreferences) -> Bool {
        let state = aroundProxy(preferences)
        return state.peerConnections == false && state.dnsPrefetching == false
    }

    /// Whether `preferences` has peer connections and DNS prefetching on; nil where this WebKit
    /// does not say.
    static func aroundProxy(_ preferences: WKPreferences) -> (peerConnections: Bool?, dnsPrefetching: Bool?) {
        (get(preferences, "_peerConnectionEnabled"), get(preferences, "_dnsPrefetchingEnabled"))
    }

    private static func set(_ preferences: WKPreferences, _ name: String, read: String, _ value: Bool) -> Bool {
        let selector = NSSelectorFromString(name)
        guard preferences.responds(to: selector) else { return false }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(preferences.method(for: selector), to: Setter.self)(preferences, selector, value)
        return get(preferences, read) == value
    }

    private static func get(_ preferences: WKPreferences, _ name: String) -> Bool? {
        let selector = NSSelectorFromString(name)
        guard preferences.responds(to: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(preferences.method(for: selector), to: Getter.self)(preferences, selector)
    }
}
