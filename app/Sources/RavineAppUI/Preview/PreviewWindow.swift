import AppKit
import Network
import RavineAppCore
import RavineClient
import SwiftUI
import WebKit

/// The browser Ravine starts to preview a computer's ports: one window per computer, whose web
/// view keeps its web data apart from every other computer's and from the Mac's browsers, and
/// sends every request through that computer's preview proxy, so through the computer's rules.
/// Its main frame loads only that computer's `<port>.c<id>.localhost` addresses; it opens no
/// window, shows no dialog of the page, uploads no file of the Mac and downloads nothing.
@MainActor
final class PreviewWindows {
    static let shared = PreviewWindows()

    private struct Key: Hashable {
        let storeId: ObjectIdentifier
        let history: String
        let computer: UInt64
    }

    private var open: [Key: PreviewWindowController] = [:]
    /// The web data removed while a web view still held it is removed again at the next sync.
    private var sweeping = false

    /// Shows `target` in its computer's preview window, opening the window when there is none.
    /// When the window closes, the computer's preview proxy is closed through `store`.
    func show(_ target: PortPreview.Target, computerName: String, store: RavineStore) {
        let key = Key(storeId: ObjectIdentifier(store), history: target.history, computer: target.computer)
        if let controller = open[key], controller.proxyPort == target.proxyPort {
            controller.allow(target.addresses)
            controller.load(target.url, title: computerName)
            controller.bringForward()
            return
        }
        open[key]?.closeWindow()
        let controller = PreviewWindowController(target: target, title: computerName) { [weak self, weak store] in
            self?.open[key] = nil
            // A proxy nobody previews through is closed: no program of the Mac keeps a way into
            // the computer's ports and rules.
            guard let store, let p = store.projection, p.history == key.history,
                  let row = p.previewPort(of: key.computer), row.state == .open, row.hostPort == target.proxyPort
            else { return }
            store.submit(.closePort(port: row.id), history: key.history)
        }
        open[key] = controller
        controller.start()
    }

    /// Follows every host's state in `fleet`: a window whose host, history, computer or preview
    /// proxy is gone closes; one still open loads only the forwards open now; the web data of
    /// every computer no host in `fleet` still holds is removed.
    func sync(fleet: FleetStore) {
        sync(stores: fleet.hosts.compactMap { fleet.store(for: $0) })
    }

    func sync(stores: [RavineStore]) {
        let byStore = Dictionary(uniqueKeysWithValues: stores.map { (ObjectIdentifier($0), $0) })
        for (key, controller) in open {
            guard let store = byStore[key.storeId], let p = store.projection else {
                controller.closeWindow()
                open[key] = nil
                continue
            }
            let proxy = key.history == p.history ? p.previewPort(of: key.computer) : nil
            if proxy == nil || proxy?.state != .open || proxy?.hostPort != controller.proxyPort {
                controller.closeWindow()
                open[key] = nil
            } else {
                controller.allow(PortPreview.addresses(computer: key.computer, in: p))
            }
        }
        let scopes: [(history: String, computers: [UInt64])] = stores.compactMap { store in
            store.projection.map { ($0.history, $0.computers.map(\.id)) }
        }
        guard !scopes.isEmpty else { return }
        sweep(scopes: scopes)
    }

    static func staleDataStores(_ existing: [UUID], scopes: [(history: String, computers: [UInt64])]) -> [UUID] {
        guard let first = scopes.first else { return [] }
        var stale = Set(PortPreview.staleDataStores(existing, history: first.history, computers: first.computers))
        for scope in scopes.dropFirst() {
            stale.formIntersection(PortPreview.staleDataStores(existing, history: scope.history, computers: scope.computers))
        }
        return existing.filter { stale.contains($0) }
    }

    private func sweep(scopes: [(history: String, computers: [UInt64])]) {
        guard !sweeping else { return }
        sweeping = true
        // WebKit sets itself up on the main thread when its first object is made: listing the
        // data stores before that crashes in WebKit's run loop.
        _ = WKWebsiteDataStore.default()
        WKWebsiteDataStore.fetchAllDataStoreIdentifiers { [weak self] existing in
            MainActor.assumeIsolated {
                let stale = Self.staleDataStores(existing, scopes: scopes)
                var left = stale.count
                guard left > 0 else {
                    self?.sweeping = false
                    return
                }
                for id in stale {
                    WKWebsiteDataStore.remove(forIdentifier: id) { _ in
                        MainActor.assumeIsolated {
                            left -= 1
                            if left == 0 { self?.sweeping = false }
                        }
                    }
                }
            }
        }
    }
}

/// One computer's preview window.
@MainActor
final class PreviewWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let computer: UInt64
    let proxyPort: UInt16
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
    private var failureView: NSHostingView<PreviewFailureView>?
    /// The content rules of `addresses` are in place: a load waits for them until then.
    private var ready = false
    private var onClose: (() -> Void)?
    /// The open forwards the main frame and the content rules let the page load.
    private(set) var addresses: Set<PortPreview.Address>
    /// The content rules last asked for; a compile that ends after a newer one began is dropped.
    private var rulesAsked = 0
    private var closed = false
    /// This WebKit has no switch for WebRTC or for DNS prefetching: the window says so.
    private let unguarded: Bool

    init(target: PortPreview.Target, title: String, onClose: @escaping () -> Void) {
        computer = target.computer
        proxyPort = target.proxyPort
        addresses = target.addresses
        rulesID = "ravine.preview.\(PortPreview.dataStoreID(history: target.history, computer: target.computer).uuidString)"
        pending = target.url
        asked = target.url
        self.onClose = onClose
        let config = PreviewWebConfiguration.make(history: target.history, computer: target.computer, proxyPort: target.proxyPort)
        unguarded = !PreviewWebConfiguration.isGuarded(config.preferences)
        webView = WKWebView(frame: .zero, configuration: config)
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
        let asked = rulesAsked
        let rules = PortPreview.contentRules(computer: computer, addresses: addresses)
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: rulesID, encodedContentRuleList: rules) {
            [weak self] list, _ in
            MainActor.assumeIsolated {
                guard let self, asked == self.rulesAsked, !self.closed else { return }
                guard let list else {
                    self.webView.stopLoading()
                    self.show(failure: DesignCopy.Ports.previewRulesFailed)
                    return
                }
                // The old rules give way to the new ones in one step: no load sees neither.
                let controller = self.webView.configuration.userContentController
                controller.removeAllContentRuleLists()
                controller.add(list)
                self.ready = true
                if let url = self.pending {
                    self.pending = nil
                    self.webView.load(URLRequest(url: url))
                }
            }
        }
    }

    func load(_ url: URL, title: String) {
        setTitle(title, url: url)
        load(url)
    }

    private func load(_ url: URL) {
        asked = url
        if let failure { show(failure: failure, retrying: true) }
        guard ready else {
            pending = url
            return
        }
        webView.load(URLRequest(url: url))
    }

    // MARK: A page that does not load

    /// Loads the page that did not load again, and the content rules first when they failed.
    func retry() {
        load(asked)
        if !ready { compileRules() }
    }

    /// The failure covers the web view.
    var showsFailure: Bool { failureView?.superview != nil }

    /// Covers the web view with why its page did not load: WebKit leaves it blank.
    private func show(failure reason: String, retrying: Bool = false) {
        guard !closed else { return }
        failure = reason
        isRetrying = retrying
        let view = PreviewFailureView(reason: reason, isRetrying: retrying) { [weak self] in self?.retry() }
        if let failureView {
            failureView.rootView = view
        } else if let content = window.contentView {
            let hosting = NSHostingView(rootView: view)
            // The window keeps the size its owner gave it.
            hosting.sizingOptions = []
            hosting.frame = content.bounds
            hosting.autoresizingMask = [.width, .height]
            content.addSubview(hosting)
            failureView = hosting
        }
    }

    private func clearFailure() {
        failure = nil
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
        let unanswered = [NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut]
        if error.domain == NSURLErrorDomain, unanswered.contains(error.code) {
            show(failure: DesignCopy.Ports.previewNoAnswer
                .replacingOccurrences(of: "{host}", with: asked.host(percentEncoded: false) ?? asked.absoluteString))
        } else {
            show(failure: error.localizedDescription)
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
        let host = url.host(percentEncoded: false) ?? ""
        window.subtitle = unguarded ? "\(host) · \(DesignCopy.Ports.previewUnguarded)" : host
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        closed = true
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeAllContentRuleLists()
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
struct PreviewFailureView: View {
    let reason: String
    let isRetrying: Bool
    let retry: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 12) {
            VStack(spacing: 4) {
                Text(DesignCopy.Ports.previewFailedTitle)
                    .font(.ravine(.body))
                    .foregroundStyle(palette.ink)
                Text(reason)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
            ActionButton(title: DesignCopy.Ports.previewRetry, size: .compact, isBusy: isRetrying, action: retry)
                .accessibilityIdentifier(RavineAccessibilityID.previewRetry)
        }
        .frame(maxWidth: 360)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.e1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.previewFailure)
    }
}

/// The web view settings of a computer's preview: its own web data, every request through the
/// computer's preview proxy, and nothing of the page that reaches the network around it.
@MainActor
enum PreviewWebConfiguration {
    static func make(history: String, computer: UInt64, proxyPort: UInt16) -> WKWebViewConfiguration {
        let data = WKWebsiteDataStore(forIdentifier: PortPreview.dataStoreID(history: history, computer: computer))
        var proxy = ProxyConfiguration(
            httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: proxyPort) ?? .any))
        // Never around the proxy: a request it cannot carry fails.
        proxy.allowFailover = false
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
