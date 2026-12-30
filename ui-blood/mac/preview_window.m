// The windows that preview a computer's ports, one a computer. Each web view keeps web data of its own
// and sends every request through the computer's preview proxy, so through the computer's rules. Its main
// frame loads only the computer's open forwards, `<guest port>.c<computer>.localhost:<port of this Mac>`.
// It opens no window and shows no dialog of the page, and uploads no file of the Mac: its WKUIDelegate
// methods refuse each explicitly. It downloads nothing: a download is cancelled.
#if !__has_feature(objc_arc)
#error "ui-blood/mac requires -fobjc-arc"
#endif
#define __STDC_WANT_LIB_EXT1__ 1
#include "ravine_mac.h"
#include <CommonCrypto/CommonDigest.h>
#import <Network/Network.h>
#import <WebKit/WebKit.h>
#include <string.h>

// MARK: What a page can load

// What the engine's client library says of `url` for a preview of `computer` in `history`: `data_store_id`,
// and whether it loads in the `main_frame`, as an open forward of the computer alone does, and in a `subframe`.
static NSDictionary *preview_check(NSString *history, uint64_t computer, NSURL *url, NSSet<NSNumber *> *ports) {
    NSMutableArray *addresses = [NSMutableArray new];
    for (NSNumber *open in ports) {
        [addresses addObject:@{ @"guest_port": @(open.unsignedIntValue >> 16), @"host_port": @(open.unsignedIntValue & 0xffff) }];
    }
    NSData *asked NS_VALID_UNTIL_END_OF_SCOPE = rv_json(@{ @"history": history, @"computer": @(computer), @"url": url.absoluteString ?: @"", @"addresses": addresses });
    RavineBuf out = { 0 };
    return rv_answer(ravine_preview_check(rv_str(asked), &out), &out);
}

static bool allows_main_frame(NSURL *url, uint64_t computer, NSSet<NSNumber *> *ports) {
    return [preview_check(@"", computer, url, ports)[@"main_frame"] boolValue];
}

// A frame inside the page loads what a web page can; any other scheme would hand the address to an app.
static bool allows_subframe(NSURL *url) { return [preview_check(@"", 0, url, nil)[@"subframe"] boolValue]; }

uint64_t ravine_mac_preview_store(const uint8_t *history, size_t history_len, uint64_t computer, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSString *store = preview_check(rv_text(history, history_len), computer, nil, nil)[@"data_store_id"];
        return rv_put(store, out, cap);
    }
}

// WebKit's content rules: every load of this Mac's own names and addresses is blocked but the open
// forwards, and every address with a user name. A load that ever skipped the proxy still reaches nothing
// of the Mac or of another computer. The rules have no alternation, so each forward has its own; the one
// on user names comes last, so none of them lifts it.
static NSString *content_rules(uint64_t computer, NSSet<NSNumber *> *ports) {
    NSMutableArray *rules = [NSMutableArray new];
    void (^rule)(NSString *, NSString *) = ^(NSString *filter, NSString *type) {
        [rules addObject:@{@"trigger": @{@"url-filter": filter}, @"action": @{@"type": type}}];
    };
    for (NSString *own in @[@"[^/:]*localhost\\.*[:/]", @"[^/:]*\\.local\\.*[:/]", @"127\\.", @"169\\.254\\.", @"0\\.0\\.0\\.0[:/]", @"\\["]) {
        rule([@"^[^:]+://" stringByAppendingString:own], @"block");
    }
    for (NSNumber *open in ports) {
        unsigned guest = open.unsignedIntValue >> 16, port = open.unsignedIntValue & 0xffff;
        if (guest == 0 || port == 0) continue;
        NSString *name = [NSString stringWithFormat:@"%u\\.c%llu\\.localhost\\.?", guest, computer];
        rule([NSString stringWithFormat:@"^[^:]+://%@:%u[/?#]", name, port], @"ignore-previous-rules");
        // WebKit leaves a scheme's own port out of the address it matches.
        for (NSString *scheme in port == 80 ? @[@"http", @"ws"] : port == 443 ? @[@"https", @"wss"] : @[]) {
            rule([NSString stringWithFormat:@"^%@://%@[/?#]", scheme, name], @"ignore-previous-rules");
        }
    }
    rule(@"^[^:]+://[^/?#]*@", @"block");
    NSData *json = [NSJSONSerialization dataWithJSONObject:rules options:0 error:nil];
    return [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
}

// Takes WebRTC away from every frame before its own scripts run, behind WebKit's own switch: its traffic
// would not go through the proxy. An empty frame runs no script, so the page reaching into one finds it
// taken away there too.
static NSString *const WITHOUT_WEBRTC =
    @"(() => { const names = ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel', 'RTCIceTransport',"
     "  'RTCRtpSender', 'RTCRtpReceiver', 'RTCIceCandidate', 'RTCSessionDescription'];"
     "const strip = (w) => { if (w) for (const name of names) {"
     "  try { Object.defineProperty(w, name, { value: undefined, writable: false, configurable: false }); } catch (e) {} } };"
     "strip(window);"
     "for (const type of [window.HTMLIFrameElement, window.HTMLFrameElement, window.HTMLObjectElement]) {"
     "  if (type) for (const [prop, toWindow] of [['contentWindow', (v) => v], ['contentDocument', (v) => v && v.defaultView]]) {"
     "    const d = Object.getOwnPropertyDescriptor(type.prototype, prop); if (!d || !d.get) continue;"
     "    Object.defineProperty(type.prototype, prop, { configurable: false, enumerable: d.enumerable,"
     "      get() { const v = d.get.call(this); try { strip(toWindow(v)); } catch (e) {} return v; } }); } } })();";

// Turns off a WebKit switch that is not public, and says whether it is off.
static bool switch_off(WKPreferences *preferences, NSString *setter, NSString *getter) {
    SEL set = NSSelectorFromString(setter), get = NSSelectorFromString(getter);
    if (![preferences respondsToSelector:set] || ![preferences respondsToSelector:get]) return false;
    ((void (*)(id, SEL, BOOL))[preferences methodForSelector:set])(preferences, set, NO);
    return !((BOOL (*)(id, SEL))[preferences methodForSelector:get])(preferences, get);
}

// Turns off WebTransport, which WebKit lists among its features by name, and says whether it is off. It runs over
// QUIC, which the proxy does not carry. A WebKit that does not list it is not known to have it off.
static bool switch_off_web_transport(WKPreferences *preferences) {
    SEL list = NSSelectorFromString(@"_features"), set = NSSelectorFromString(@"_setEnabled:forFeature:");
    SEL get = NSSelectorFromString(@"_isEnabledForFeature:"), named = NSSelectorFromString(@"key");
    if (![WKPreferences respondsToSelector:list] || ![preferences respondsToSelector:set] || ![preferences respondsToSelector:get]) return false;
    bool off = false;
    for (id feature in ((NSArray *(*)(id, SEL))[WKPreferences methodForSelector:list])(WKPreferences.class, list)) {
        if (![feature respondsToSelector:named]) return false;
        if (![((NSString *(*)(id, SEL))[feature methodForSelector:named])(feature, named) isEqual:@"WebTransportEnabled"]) continue;
        ((void (*)(id, SEL, BOOL, id))[preferences methodForSelector:set])(preferences, set, NO, feature);
        if (((BOOL (*)(id, SEL, id))[preferences methodForSelector:get])(preferences, get, feature)) return false;
        off = true;
    }
    return off;
}

// What a preview's page runs with: everything it loads goes through the proxy, which takes `key`, 64 digits.
// Nil unless macOS makes the proxy and each way WebKit has around it reads back as off: WebRTC, WebTransport and
// the DNS lookups of the names a page links to.
static WKWebViewConfiguration *web_configuration(NSUUID *store, uint16_t proxy_port, const uint8_t *key) {
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    if (!switch_off(config.preferences, @"_setPeerConnectionEnabled:", @"_peerConnectionEnabled")
        || !switch_off(config.preferences, @"_setDNSPrefetchingEnabled:", @"_dnsPrefetchingEnabled")
        || !switch_off_web_transport(config.preferences)) return nil;

    char port[6], password[65] = "";
    snprintf(port, sizeof port, "%u", proxy_port);
    nw_proxy_config_t proxy = nw_proxy_config_create_http_connect(nw_endpoint_create_host("127.0.0.1", port), NULL);
    if (!proxy) return nil;
    memcpy(password, key, sizeof password - 1);
    nw_proxy_config_set_username_and_password(proxy, "ravine", password);
    memset_s(password, sizeof password, 0, sizeof password);
    // Never around the proxy: a request it cannot carry fails.
    nw_proxy_config_set_failover_allowed(proxy, false);

    config.websiteDataStore = [WKWebsiteDataStore dataStoreForIdentifier:store];
    config.websiteDataStore.proxyConfigurations = @[proxy];
    if (config.websiteDataStore.proxyConfigurations.count != 1) return nil;
    config.preferences.javaScriptCanOpenWindowsAutomatically = NO;
    // Safe Browsing would look the page up from the Mac, outside the proxy.
    config.preferences.fraudulentWebsiteWarningEnabled = NO;
    [config.userContentController addUserScript:[[WKUserScript alloc]
        initWithSource:WITHOUT_WEBRTC injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO]];
    return config;
}

// MARK: One preview

@interface RavinePreview : NSObject <NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate>
@end

static NSMutableArray<RavinePreview *> *g_previews;

@implementation RavinePreview {
@public
    uint64_t _preview, _computer;
    NSUUID *_store;
    uint16_t _proxy_port;
    uint8_t _key_sha256[CC_SHA256_DIGEST_LENGTH];
    NSSet<NSNumber *> *_ports;
    NSWindow *_window;
    WKWebView *_web;
    NSURL *_asked;                 // where the main frame last went, or was to go when it shows no page
    NSURL *_pending;               // what Ravine asked for since, until the policy answers for it
    NSView *_failure;              // covers the web view when the page did not load
    uint32_t _compiles;            // a compile that ends after a newer one began is dropped
    bool _ready, _compiling;       // the rules of _ports are in place, or on their way
    bool _waits;                   // _pending, or _asked again, loads once they are
    bool _shows;                   // the main frame shows a page
    bool _blanking;                // internal about:blank navigation after content-rule failure
    bool _explained;               // the policy that ended the last load said why
    bool _closed_by_app;
}

- (void)dealloc {
    memset_s(_key_sha256, sizeof _key_sha256, 0, sizeof _key_sha256);
}

- (void)say:(NSString *)problem {
    _window.subtitle = problem ?: _asked.host ?: @"";
}

- (void)allow:(NSSet<NSNumber *> *)ports {
    if ([ports isEqualToSet:_ports] && (_ready || _compiling)) return;
    _ports = ports;
    _ready = NO;
    _compiling = YES;
    uint32_t asked = ++_compiles;
    __weak RavinePreview *weak = self;
    [WKContentRuleListStore.defaultStore
        compileContentRuleListForIdentifier:[@"ravine.preview." stringByAppendingString:_store.UUIDString]
        encodedContentRuleList:content_rules(_computer, ports)
        completionHandler:^(WKContentRuleList *list, NSError *error) {
            (void)error;
            RavinePreview *it = weak;
            if (it && it->_window && it->_compiles == asked) [it compiled:list];
        }];
}

// Nothing loads without the rules. The old ones give way to the new in one step.
- (void)compiled:(WKContentRuleList *)list {
    _compiling = NO;
    if (!list) {
        // Fail closed: remove stale (potentially broader) content rules and unload any running page
        // so active scripts/WebSockets cannot keep talking behind the failure overlay.
        _waits = YES;
        _shows = NO;
        _blanking = YES;
        [_web stopLoading];
        [_web.configuration.userContentController removeAllContentRuleLists];
        [_web loadHTMLString:@"" baseURL:nil];
        [self fail:@"Ravine couldn't set up the rules that keep this page inside the computer." short:@"Not loaded: content rules failed"];
        return;
    }
    WKUserContentController *controller = _web.configuration.userContentController;
    [controller removeAllContentRuleLists];
    [controller addContentRuleList:list];
    _ready = YES;
    if (_waits) [self load:_pending ?: _asked];
}

- (void)load:(NSURL *)url {
    _pending = url;
    _waits = !_ready;
    if (_ready) {
        _blanking = NO;
        [_web loadRequest:[NSURLRequest requestWithURL:url]];
    } else if (!_compiling) {
        [self allow:_ports];
    }
}

- (void)retry:(NSButton *)button {
    button.enabled = NO;
    [self load:_pending ?: _asked];
}

- (void)clear {
    [_failure removeFromSuperview];
    _failure = nil;
}

- (void)fail:(NSString *)reason short:(NSString *)problem {
    [self clear];
    [self say:problem];
    NSTextField *title = [NSTextField labelWithString:@"The page didn't load"], *why = [NSTextField wrappingLabelWithString:reason];
    title.font = rv_font(@"IBMPlexSans-Regular", 13);
    title.textColor = rv_color(0x111318, 0xf3f5f8);
    why.font = rv_font(@"IBMPlexSans-Regular", 12);
    why.textColor = rv_color(0x525965, 0xa1a8b5);
    why.alignment = NSTextAlignmentCenter;
    NSButton *retry = [NSButton buttonWithTitle:@"Try again" target:self action:@selector(retry:)];
    retry.accessibilityIdentifier = @"ravine.preview.retry";
    NSStackView *stack = [NSStackView stackViewWithViews:@[title, why, retry]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    NSBox *cover = [[NSBox alloc] initWithFrame:_window.contentView.bounds];
    cover.boxType = NSBoxCustom;
    cover.borderWidth = 0;
    cover.fillColor = rv_color(0xf5f5f3, 0x121418);
    cover.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    cover.accessibilityIdentifier = @"ravine.preview.failure";
    [cover addSubview:stack];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:cover.centerXAnchor], [stack.centerYAnchor constraintEqualToAnchor:cover.centerYAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:360],
    ]];
    [_window.contentView addSubview:_failure = cover];
}

- (void)webView:(WKWebView *)web decidePolicyForNavigationAction:(WKNavigationAction *)action
    decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    (void)web;
    NSURL *url = action.request.URL;
    bool main = action.targetFrame.mainFrame;
    if (main && _blanking && [url.absoluteString isEqualToString:@"about:blank"]) {
        decide(WKNavigationActionPolicyAllow);
        return;
    }
    bool allowed = action.targetFrame && !action.shouldPerformDownload
        && (main ? allows_main_frame(url, _computer, _ports) : allows_subframe(url));
    // One that waits for the rules has not been asked of WebKit yet.
    if (main && !_waits) _pending = nil;
    if (main && allowed) {
        _asked = url;
        _explained = NO;
    } else if (main && !_shows) {
        _explained = YES;
        [self fail:[NSString stringWithFormat:@"The page goes to %@. Preview only opens ports of this computer.",
            url.host ?: url.absoluteString] short:@"Not loaded"];
    }
    decide(allowed ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

// An error with nothing in it, as the proxy answers one, would show as a blank page. What the view cannot
// show would be downloaded.
- (void)webView:(WKWebView *)web decidePolicyForNavigationResponse:(WKNavigationResponse *)answer
    decisionHandler:(void (^)(WKNavigationResponsePolicy))decide {
    (void)web;
    NSHTTPURLResponse *http = [answer.response isKindOfClass:NSHTTPURLResponse.class] ? (id)answer.response : nil;
    bool empty = answer.forMainFrame && http.statusCode >= 400 && http.expectedContentLength == 0;
    if (empty) {
        _explained = YES;
        [self fail:[NSString stringWithFormat:@"The server answered %ld with an empty page.", http.statusCode] short:@"Not loaded"];
    }
    decide(!empty && answer.canShowMIMEType ? WKNavigationResponsePolicyAllow : WKNavigationResponsePolicyCancel);
}

// The policies above refuse every download they are asked about. One that WebKit starts all the same ends
// here, and is given no place to write to.
- (void)webView:(WKWebView *)web navigationAction:(WKNavigationAction *)action didBecomeDownload:(WKDownload *)download {
    (void)web, (void)action;
    download.delegate = self;
    [download cancel:nil];
}

- (void)webView:(WKWebView *)web navigationResponse:(WKNavigationResponse *)answer didBecomeDownload:(WKDownload *)download {
    (void)web, (void)answer;
    download.delegate = self;
    [download cancel:nil];
}

- (void)download:(WKDownload *)download decideDestinationUsingResponse:(NSURLResponse *)response
    suggestedFilename:(NSString *)name completionHandler:(void (^)(NSURL *))answer {
    (void)download, (void)response, (void)name;
    answer(nil);
}

- (void)webView:(WKWebView *)web didCommitNavigation:(WKNavigation *)navigation {
    (void)web, (void)navigation;
    if (_blanking && [_web.URL.absoluteString isEqualToString:@"about:blank"]) {
        _blanking = NO;
        _shows = NO;
        return;
    }
    _shows = YES;
    [self clear];
    [self say:nil];
}

- (void)webView:(WKWebView *)web didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    (void)web, (void)navigation;
    bool from_net = [error.domain isEqualToString:NSURLErrorDomain];
    // Another load took its place, and says how it ends itself.
    if (from_net && error.code == NSURLErrorCancelled) return;
    // 102, which WebKit does not name: a policy above said no. A page that is there stays.
    if ([error.domain isEqualToString:@"WebKitErrorDomain"] && error.code == 102) {
        if (!_explained && (_failure || !_shows)) [self fail:@"The server sent a file Preview can't show." short:@"Not loaded"];
        return;
    }
    // The proxy ends the connection when nothing listens on the port, so WebKit says only that it was lost.
    if (from_net && (error.code == NSURLErrorNetworkConnectionLost || error.code == NSURLErrorCannotConnectToHost
                     || error.code == NSURLErrorTimedOut)) {
        [self fail:[NSString stringWithFormat:@"%@ didn't answer. Check that its server is still running in the computer.", _asked.host]
            short:[NSString stringWithFormat:@"Not loaded: nothing answers on port %d", _asked.host.intValue]];
    } else {
        [self fail:error.localizedDescription short:@"Not loaded"];
    }
}

- (void)webView:(WKWebView *)web didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self webView:web didFailProvisionalNavigation:navigation withError:error];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)web {
    (void)web;
    _shows = NO;
    [self fail:@"The page stopped unexpectedly." short:@"Not loaded"];
}

// MARK: WKUIDelegate — refuse popups, JavaScript dialogs, file uploads and media capture explicitly.

- (WKWebView *)webView:(WKWebView *)web createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
    forNavigationAction:(WKNavigationAction *)action windowFeatures:(WKWindowFeatures *)features {
    (void)web, (void)configuration, (void)action, (void)features;
    return nil;
}

- (void)webView:(WKWebView *)web runJavaScriptAlertPanelWithMessage:(NSString *)message
    initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(void))completionHandler {
    (void)web, (void)message, (void)frame;
    completionHandler();
}

- (void)webView:(WKWebView *)web runJavaScriptConfirmPanelWithMessage:(NSString *)message
    initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(BOOL))completionHandler {
    (void)web, (void)message, (void)frame;
    completionHandler(NO);
}

- (void)webView:(WKWebView *)web runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt
    defaultText:(NSString *)defaultText initiatedByFrame:(WKFrameInfo *)frame
    completionHandler:(void (^)(NSString *))completionHandler {
    (void)web, (void)prompt, (void)defaultText, (void)frame;
    completionHandler(nil);
}

// No file of the Mac goes into the page.
- (void)webView:(WKWebView *)web runOpenPanelWithParameters:(WKOpenPanelParameters *)parameters
    initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSArray<NSURL *> *))completionHandler {
    (void)web, (void)parameters, (void)frame;
    completionHandler(nil);
}

// Left unanswered, WebKit would ask the person for the camera or the microphone.
- (void)webView:(WKWebView *)web requestMediaCapturePermissionForOrigin:(WKSecurityOrigin *)origin
    initiatedByFrame:(WKFrameInfo *)frame type:(WKMediaCaptureType)type decisionHandler:(void (^)(WKPermissionDecision))decide {
    (void)web, (void)origin, (void)frame, (void)type;
    decide(WKPermissionDecisionDeny);
}

#if defined(__MAC_27_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_27_0
// Refuse geolocation permission explicitly on SDKs that expose the WKUIDelegate callback.
- (void)webView:(WKWebView *)web requestGeolocationPermissionForOrigin:(WKSecurityOrigin *)origin
    initiatedByFrame:(WKFrameInfo *)frame decisionHandler:(void (^)(WKPermissionDecision))decide
    API_AVAILABLE(macos(27.0)) {
    (void)web, (void)origin, (void)frame;
    decide(WKPermissionDecisionDeny);
}
#endif

// The content rules stay: a service worker outlives the window, and WebKit gives the workers of the
// computer's next preview the rules of this one. Without them a worker would reach the ports of the Mac.
- (void)windowWillClose:(NSNotification *)note {
    (void)note;
    [_web stopLoading];
    _web.navigationDelegate = nil;
    _web.UIDelegate = nil;
    [_web removeFromSuperview];
    [self clear];
    _web = nil;
    _window.delegate = nil;
    _window = nil;
    memset_s(_key_sha256, sizeof _key_sha256, 0, sizeof _key_sha256);
    if (!_closed_by_app) rv_push(RAVINE_MAC_PREVIEW_CLOSED, _preview);
    [g_previews removeObjectIdenticalTo:self];
}

- (void)close {
    _closed_by_app = YES;
    [_window close];
}
@end

// MARK: The previews that are open

NSUInteger rv_preview_count(void) { return g_previews.count; }

static RavinePreview *find(uint64_t preview) {
    for (RavinePreview *it in g_previews) if (it->_preview == preview) return it;
    return nil;
}

static NSSet<NSNumber *> *set_of(const uint32_t *ports, size_t count) {
    if (!ports) return [NSSet set];
    NSMutableSet *set = [NSMutableSet new];
    for (size_t i = 0; i < count; i++) [set addObject:@(ports[i])];
    return set;
}

static bool is_key(const uint8_t *key, size_t len) {
    if (len != 64 || !key) return false;
    for (size_t i = 0; i < len; i++) if (!(key[i] >= '0' && key[i] <= '9') && !(key[i] >= 'a' && key[i] <= 'f')) return false;
    return true;
}

static bool digest_eq(const uint8_t a[CC_SHA256_DIGEST_LENGTH], const uint8_t b[CC_SHA256_DIGEST_LENGTH]) {
    uint8_t diff = 0;
    for (size_t i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) diff |= (uint8_t)(a[i] ^ b[i]);
    return diff == 0;
}

uint32_t ravine_mac_preview_open(
    uint64_t preview, uint64_t computer, const uint8_t *store, size_t store_len,
    uint16_t proxy_port, const uint8_t *key, size_t key_len,
    const uint32_t *ports, size_t port_count,
    const uint8_t *name, size_t name_len, const uint8_t *url, size_t url_len) {
    @autoreleasepool {
        NSUUID *data = [[NSUUID alloc] initWithUUIDString:rv_text(store, store_len)];
        NSURL *address = [NSURL URLWithString:rv_text(url, url_len)];
        if (!data || !address || !is_key(key, key_len) || proxy_port == 0) return 0;
        uint8_t key_digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(key, (CC_LONG)key_len, key_digest);
        RavinePreview *it = find(preview);
        if (it) {
            bool same = (it->_computer == computer)
                && [it->_store isEqual:data]
                && (it->_proxy_port == proxy_port)
                && digest_eq(it->_key_sha256, key_digest);
            memset_s(key_digest, sizeof key_digest, 0, sizeof key_digest);
            if (!same) return 0;
        }
        if (!it) {
            // The computer's proxy was opened again: the window of the last opening has a key that is gone.
            for (RavinePreview *old in g_previews.copy) if ([old->_store isEqual:data]) [old close];
            WKWebViewConfiguration *config = web_configuration(data, proxy_port, key);
            if (!config) {
                memset_s(key_digest, sizeof key_digest, 0, sizeof key_digest);
                return 0;
            }
            if (!g_previews) g_previews = [NSMutableArray new];
            [g_previews addObject:it = [RavinePreview new]];
            it->_preview = preview;
            it->_computer = computer;
            it->_store = data;
            it->_proxy_port = proxy_port;
            memcpy(it->_key_sha256, key_digest, sizeof key_digest);
            memset_s(key_digest, sizeof key_digest, 0, sizeof key_digest);
            NSRect frame = NSMakeRect(0, 0, 1100, 760);
            it->_web = [[WKWebView alloc] initWithFrame:frame configuration:config];
            // A firm press on a link would open what it leads to in a panel of macOS's own, outside the rules.
            it->_web.allowsLinkPreview = NO;
            it->_web.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            it->_web.accessibilityIdentifier = @"ravine.preview.webView";
            it->_web.navigationDelegate = it;
            it->_web.UIDelegate = it;
            it->_window = [[NSWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
            it->_window.releasedWhenClosed = NO;
            it->_window.identifier = @"ravine.preview.window";
            it->_window.delegate = it;
            [it->_window.contentView addSubview:it->_web];
            // Over the window Ravine shows now, on its screen.
            NSWindow *over = NSApp.mainWindow;
            NSRect at = [it->_window frameRectForContentRect:frame], on = over.frame;
            at.origin = NSMakePoint(round(NSMidX(on) - NSWidth(at) / 2), round(NSMidY(on) - NSHeight(at) / 2));
            if (over.visible && over.screen) [it->_window setFrame:[it->_window constrainFrameRect:at toScreen:over.screen] display:NO];
            else [it->_window center];
        }
        it->_window.title = [rv_text(name, name_len) stringByAppendingString:@" · Preview in Ravine"];
        // A page that is there keeps its address until another takes its place: this one may be refused.
        if (!it->_shows) {
            it->_asked = address;
            [it say:nil];
        }
        [it allow:set_of(ports, port_count)];
        [it load:address];
        [it->_window makeKeyAndOrderFront:nil];
        [NSApp activate];
        return 1;
    }
}

void ravine_mac_preview_allow(uint64_t preview, const uint32_t *ports, size_t port_count) {
    @autoreleasepool {
        [find(preview) allow:set_of(ports, port_count)];
    }
}

void ravine_mac_preview_close(uint64_t preview) {
    @autoreleasepool {
        [find(preview) close];
    }
}

void ravine_mac_preview_close_all(void) {
    @autoreleasepool {
        for (RavinePreview *it in g_previews.copy) [it close];
    }
}

static NSArray<NSString *> *g_keep;
static bool g_sweeping, g_sweep_again;

// The stores to keep are read once WebKit has answered: a computer made meanwhile may have web data. The
// sweep ends once WebKit has answered for each store it was to remove, so no store is removed twice at once.
static void sweep(void) {
    g_sweeping = true;
    g_sweep_again = false;
    [WKWebsiteDataStore fetchAllDataStoreIdentifiers:^(NSArray<NSUUID *> *all) {
        NSMutableSet<NSString *> *active = [NSMutableSet new];
        for (RavinePreview *open in g_previews) {
            if (open->_store) [active addObject:open->_store.UUIDString.uppercaseString];
        }
        dispatch_group_t removals = dispatch_group_create();
        for (NSUUID *store in all) {
            NSString *upper = store.UUIDString.uppercaseString;
            if ([g_keep containsObject:upper] || [active containsObject:upper]) continue;
            dispatch_group_enter(removals);
            [WKWebsiteDataStore removeDataStoreForIdentifier:store completionHandler:^(NSError *error) {
                (void)error;
                dispatch_group_leave(removals);
            }];
            dispatch_group_enter(removals);
            [WKContentRuleListStore.defaultStore
                removeContentRuleListForIdentifier:[@"ravine.preview." stringByAppendingString:store.UUIDString]
                completionHandler:^(NSError *error) {
                    (void)error;
                    dispatch_group_leave(removals);
                }];
        }
        dispatch_group_notify(removals, dispatch_get_main_queue(), ^{
            g_sweeping = false;
            if (g_sweep_again) sweep();
        });
    }];
}

void ravine_mac_preview_sweep(const uint8_t *stores, size_t stores_len) {
    @autoreleasepool {
        g_keep = [rv_text(stores, stores_len).uppercaseString componentsSeparatedByString:@"\n"];
        g_sweep_again = g_sweeping;
        if (g_sweeping) return;
        // Making a data store sets WebKit up; listing them before that crashes in its run loop.
        (void)WKWebsiteDataStore.defaultDataStore;
        sweep();
    }
}
