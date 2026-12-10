import Foundation
import RavineClient
import Testing
import WebKit

@testable import RavineAppCore
@testable import RavineAppUI

// `ports-reached-from-your-mac` in the app: listeners shown as reports, a port opened by you or
// by a pre-grant, the address of an open forward, and the preview that loads only its own
// computer's addresses through its own proxy and web data.

@Suite struct PortPreviewPolicyTests {
    // MARK: Names

    @Test func onlyTheComputersOwnPortNamesAreItsAddresses() {
        #expect(PortPreview.guestPort(ofHost: "3000.c7.localhost", computer: 7) == 3000)
        #expect(PortPreview.guestPort(ofHost: "3000.C7.LOCALHOST.", computer: 7) == 3000)
        #expect(PortPreview.guestPort(ofHost: "65535.c7.localhost", computer: 7) == 65535)
        for host in [
            "3000.c2.localhost", "3000.c77.localhost", "localhost", "c7.localhost", "x.c7.localhost",
            "0.c7.localhost", "03000.c7.localhost", "65536.c7.localhost", "123456.c7.localhost",
            "3000.c7.localhost.evil.example", "a.3000.c7.localhost", "3000.c7.localhostx", "-1.c7.localhost",
            "٣٠٠٠.c7.localhost", "", "127.0.0.1",
        ] {
            #expect(PortPreview.guestPort(ofHost: host, computer: 7) == nil, "\(host)")
        }
    }

    static let open: Set<PortPreview.Address> = [.init(guestPort: 3000, hostPort: 49152), .init(guestPort: 5173, hostPort: 80)]

    @Test func theMainFrameLoadsOnlyTheComputersOpenForwardsAtTheirOwnPort() throws {
        let allowed = ["http://3000.c7.localhost:49152/", "https://3000.c7.localhost:49152/app?x=1", "http://5173.c7.localhost/#h",
                       "http://3000.C7.LOCALHOST.:49152/"]
        for text in allowed {
            #expect(PortPreview.allowsMainFrame(try #require(URL(string: text)), computer: 7, addresses: Self.open), "\(text)")
        }
        let refused = [
            // A name of the computer at another Mac port: were it to skip the proxy, the Mac's own.
            "http://3000.c7.localhost:631/", "http://1.c7.localhost:631/", "http://5173.c7.localhost:49152/",
            "https://3000.c7.localhost/", "http://3000.c7.localhost:49153/",
            // A user name or password, empty or not, before an allowed name or the Mac's own.
            "http://a:b@127.0.0.1:8080/", "http://1.c7.localhost:x@127.0.0.1:631/", "http://u:p@3000.c7.localhost:49152/",
            "http://u@3000.c7.localhost:49152/", "http://@3000.c7.localhost:49152/", "http://:@3000.c7.localhost:49152/",
            "http://3000.c2.localhost:49152/", "http://localhost:3000/", "http://127.0.0.1:49152/",
            "http://[::1]:49152/", "file:///etc/passwd", "ravine://open", "javascript:alert(1)",
            "ws://3000.c7.localhost:49152/", "https://example.com/", "about:blank", "data:text/html,hi",
        ]
        for text in refused {
            #expect(!PortPreview.allowsMainFrame(try #require(URL(string: text)), computer: 7, addresses: Self.open), "\(text)")
        }
        #expect(!PortPreview.allowsMainFrame(try #require(URL(string: "http://3000.c7.localhost:49152/")), computer: 7, addresses: []))
    }

    @Test func anAddressWithAUserNameOrPasswordIsSeen() throws {
        for text in ["http://a:b@x/", "http://a@x/", "http://@x/", "http://:@x/", "http://x:1@127.0.0.1:631/", "ws://a@x:1/p"] {
            #expect(PortPreview.hasUserInfo(try #require(URL(string: text))), "\(text)")
        }
        for text in ["http://x/", "http://x:1/a@b", "http://x/?q=a@b", "http://x/#a@b", "data:text/html,a@b"] {
            #expect(!PortPreview.hasUserInfo(try #require(URL(string: text))), "\(text)")
        }
    }

    /// The addresses are the computer's open forwards, at the Mac port each is open on.
    @Test func theAddressesAreTheComputersOpenForwards() {
        let rows = [
            PortRow(id: 1, computer: 7, guestPort: 3000, hostPort: 49152, kind: .forward, state: .open, grantedBy: .you),
            PortRow(id: 2, computer: 7, guestPort: 4000, hostPort: 49153, kind: .forward, state: .opening, grantedBy: .you),
            PortRow(id: 3, computer: 7, guestPort: 0, hostPort: 49154, kind: .preview, state: .open, grantedBy: .you),
            PortRow(id: 4, computer: 2, guestPort: 3000, hostPort: 49155, kind: .forward, state: .open, grantedBy: .you),
            PortRow(id: 5, computer: 7, guestPort: 41823, hostPort: 41823, kind: .oneshotCallback, state: .open, grantedBy: .link),
        ]
        var state = FakeState(history: HistoryTests.h, seq: 1)
        state.ports = rows.map {
            .init(id: $0.id, computer: $0.computer, guestPort: $0.guestPort, hostPort: $0.hostPort, kind: $0.kind,
                  state: $0.state, grantedBy: $0.grantedBy)
        }
        let p = Wire.decode(RavineProjection.self, Wire.json(state))
        #expect(PortPreview.addresses(computer: 7, in: p) == [.init(guestPort: 3000, hostPort: 49152)])
    }

    @Test func aFrameLoadsOnlyWhatAWebPageMayLoad() throws {
        for text in ["https://cdn.example/x.js", "http://3000.c7.localhost/", "about:blank", "data:text/html,x", "blob:http://a/1"] {
            #expect(PortPreview.allowsSubframe(try #require(URL(string: text))), "\(text)")
        }
        for text in ["file:///etc/hosts", "mailto:a@b.c", "vscode://open", "ssh://host"] {
            #expect(!PortPreview.allowsSubframe(try #require(URL(string: text))), "\(text)")
        }
    }

    /// Model-based: random hosts made of real and near-miss pieces, against the reference rule
    /// written as a regular expression.
    @Test func randomHostsAreJudgedAsTheReferenceRule() throws {
        let reference = try NSRegularExpression(pattern: #"^(?:[1-9][0-9]{0,4})\.c7\.localhost\.?$"#, options: [.caseInsensitive])
        let pieces = ["3000", "0", "65535", "65536", "c7", "C7", "c2", "c70", "localhost", "LOCALHOST", "evil", "", "x", "08080"]
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<5_000 {
            let n = Int.random(in: 1...4, using: &rng)
            var host = (0..<n).map { _ in pieces.randomElement(using: &rng)! }.joined(separator: ".")
            if Bool.random(using: &rng) { host += "." }
            let range = NSRange(host.startIndex..., in: host)
            var want = reference.firstMatch(in: host, range: range) != nil
            if want, let port = Int(host.split(separator: ".").first ?? ""), port > 65535 { want = false }
            #expect((PortPreview.guestPort(ofHost: host, computer: 7) != nil) == want, "\(host)")
        }
    }

    // MARK: Web data

    @Test func eachComputerOfEachHistoryHasWebDataOfItsOwn() {
        let a = PortPreview.dataStoreID(history: "0000000000000000000000000000abcd", computer: 7)
        #expect(a == PortPreview.dataStoreID(history: "0000000000000000000000000000abcd", computer: 7))
        #expect(a != PortPreview.dataStoreID(history: "0000000000000000000000000000abcd", computer: 8))
        // A rebuilt engine numbers its computers from 1 again: the same number is another computer.
        #expect(a != PortPreview.dataStoreID(history: "0000000000000000000000000000abce", computer: 7))
        let bytes = a.uuid
        #expect(bytes.6 >> 4 == 8)
        #expect(bytes.8 >> 6 == 2)
    }

    @Test func theWebDataOfComputersTheEngineNoLongerHasIsRemoved() {
        let h = "0000000000000000000000000000abcd"
        let kept = PortPreview.dataStoreID(history: h, computer: 1)
        let dropped = PortPreview.dataStoreID(history: h, computer: 2)
        let otherHistory = PortPreview.dataStoreID(history: "ffff000000000000000000000000abcd", computer: 1)
        #expect(Set(PortPreview.staleDataStores([kept, dropped, otherHistory], history: h, computers: [1, 3])) == [dropped, otherHistory])
        #expect(PortPreview.staleDataStores([kept], history: h, computers: [1]).isEmpty)
    }

    // MARK: Content rules

    /// The rules as WebKit applies them: in order, a block rule blocks and an
    /// `ignore-previous-rules` rule lifts every rule before it.
    static func blocked(_ json: String, _ url: String) throws -> Bool {
        let rules = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: [String: String]]])
        var blocked = false
        for rule in rules {
            let filter = try #require(rule["trigger"]?["url-filter"])
            let regex = try NSRegularExpression(pattern: filter, options: [.caseInsensitive])
            guard regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil else { continue }
            blocked = rule["action"]?["type"] == "block"
        }
        return blocked
    }

    @Test func theContentRulesBlockTheMacsLoopbackButTheOpenForwardsAtTheirPort() throws {
        let json = PortPreview.contentRules(computer: 7, addresses: Self.open)
        for url in [
            "http://localhost:5432/", "ws://localhost:8080/socket", "http://5173.c2.localhost:49153/",
            "http://127.0.0.1:631/", "http://127.1.2.3/", "http://0.0.0.0:3000/", "http://[::1]:3000/",
            "https://foo.localhost/", "http://localhost./",
            // Another Mac port under an allowed name, and another guest port at an allowed Mac port.
            "http://3000.c7.localhost:631/", "http://1.c7.localhost:631/", "http://5173.c7.localhost:49152/",
            "http://3000.c7.localhost:491520/", "https://5173.c7.localhost/",
            // A user name or password: before an allowed name, and anywhere else.
            "http://1.c7.localhost:x@127.0.0.1:631/", "http://3000.c7.localhost:49152@127.0.0.1:631/",
            "http://a:b@127.0.0.1:8080/", "http://u:p@3000.c7.localhost:49152/", "https://a@example.com/",
        ] {
            #expect(try Self.blocked(json, url), "\(url)")
        }
        for url in [
            "http://3000.c7.localhost:49152/", "ws://3000.c7.localhost:49152/hmr", "http://3000.c7.localhost.:49152/?a@b",
            "http://5173.c7.localhost/", "ws://5173.c7.localhost/", "https://example.com/", "http://10.0.0.1/",
        ] {
            #expect(try !Self.blocked(json, url), "\(url)")
        }
        // With no forward open, no name of the computer loads.
        #expect(try Self.blocked(PortPreview.contentRules(computer: 7, addresses: []), "http://3000.c7.localhost:49152/"))
    }

    /// The rules are in the form WebKit compiles: a rule it refused would leave the preview
    /// unloaded.
    @MainActor @Test func webKitCompilesTheContentRules() async throws {
        let store = try #require(WKContentRuleListStore.default())
        let id = "ravine.preview.test.\(UUID().uuidString)"
        let list = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: PortPreview.contentRules(computer: 7, addresses: Self.open))
        #expect(list != nil)
        try await store.removeContentRuleList(forIdentifier: id)
    }

    // MARK: Pre-grants typed

    @Test func aPreGrantIsOnePortOrARangeOfPortsFrom1024() {
        #expect(PortGrantInput.parse("3000") == .success(3000...3000))
        #expect(PortGrantInput.parse(" 5170–5180 ") == .success(5170...5180))
        #expect(PortGrantInput.parse("5170 - 5180") == .success(5170...5180))
        #expect(PortGrantInput.parse("1024-65535") == .success(1024...65535))
        #expect(PortGrantInput.lowestPort == 1024)
        #expect(PortGrantInput.isRange(first: 1024, last: 1024))
        #expect(!PortGrantInput.isRange(first: 1023, last: 2000))
        #expect(!PortGrantInput.isRange(first: 0, last: 0))
        #expect(!PortGrantInput.isRange(first: 3000, last: 2999))
        for text in ["", "80", "1023", "65536", "5180-5170", "3000-", "-3000", "3000-4000-5000", "abc", "3e3", "३०००"] {
            #expect(PortGrantInput.parse(text) == .failure(.notPorts), "\(text)")
        }
        let grants = [PortRange(computer: 1, first: 5170, last: 5180)]
        #expect(PortGrantInput.parse("5180", grants: grants) == .failure(.overlaps))
        #expect(PortGrantInput.parse("5100-5170", grants: grants) == .failure(.overlaps))
        #expect(PortGrantInput.parse("5181", grants: grants) == .success(5181...5181))
    }

    // MARK: Rows

    @Test func anOpenForwardIsReachedAtANameOfItsComputerAndPort() {
        let a = PortRow(id: 1, computer: 7, guestPort: 3000, hostPort: 49152, kind: .forward, state: .open, grantedBy: .you)
        let b = PortRow(id: 2, computer: 2, guestPort: 3000, hostPort: 49153, kind: .forward, state: .open, grantedBy: .preGrant)
        #expect(a.address == "http://3000.c7.localhost:49152")
        #expect(b.address == "http://3000.c2.localhost:49153")
        #expect(BoundaryPortsSection.shortAddress(a) == "3000.c7.localhost:49152")
        let proxy = PortRow(id: 3, computer: 7, guestPort: 0, hostPort: 49200, kind: .preview, state: .open, grantedBy: .you)
        let callback = PortRow(id: 4, computer: 7, guestPort: 41823, hostPort: 41823, kind: .oneshotCallback, state: .open, grantedBy: .link)
        #expect(BoundaryPortsSection.order([callback, proxy, a]).map(\.id) == [1, 3, 4])
        #expect(BoundaryPortsSection.rangeText(3000, 3000) == "3000")
        #expect(BoundaryPortsSection.rangeText(5170, 5180) == "5170–5180")
    }
}

// MARK: - The store against the fake engine

@MainActor
@Suite(.serialized) struct PortsReachedStoreTests {
    func computer(_ h: Harness, _ name: String = "dev-box") async throws -> UInt64 {
        h.engine.autoFinish = true
        await h.store.submitAnswered(.setUpComputer(name: name, networkMode: .open))
        try await h.converge("setup of \(name)")
        guard let c = h.store.projection?.computers.first(where: { $0.name == name })?.id else {
            throw TimedOut(description: "no computer \(name)")
        }
        return c
    }

    /// A listener is shown as the computer reports it and opens only when you open it.
    @Test func aListenerOpensOnlyWhenYouOpenIt() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        try h.engine.locked { try h.engine.reportListeners(c, [(3000, false), (5173, true)]) }
        try await h.converge("listeners reported")
        let p = try #require(h.store.projection)
        #expect(p.listeners(of: c).map(\.port) == [3000, 5173])
        #expect(p.listeners(of: c).map(\.loopbackOnly) == [false, true])
        #expect(p.ports(of: c).isEmpty, "a report opened a port")

        await h.store.submitAnswered(.openPort(computer: c, guestPort: 5173, kind: .forward))
        try await h.eventually("forward open") {
            h.store.projection?.ports(of: c).contains { $0.guestPort == 5173 && $0.state == .open } == true
        }
        let row = try #require(h.store.projection?.ports(of: c).first)
        #expect(row.grantedBy == .you && row.kind == .forward)
        #expect(row.address == "http://5173.c\(c).localhost:\(row.hostPort)")
        await h.stop()
    }

    /// A pre-grant opens a covered listener with no click; a removed one opens nothing more, and
    /// an overlapping one is refused.
    @Test func aPreGrantOpensACoveredListenerWithNoClick() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let grant = await h.store.submitAnswered(.grantPorts(computer: c, first: 5170, last: 5180))
        try await h.eventually("granted") { grant.flatMap { endOf(h, $0) } != nil }
        #expect(grant.flatMap { endOf(h, $0) }.map { if case .done = $0 { true } else { false } } == true)
        #expect(h.store.projection?.portGrants(of: c) == [PortRange(computer: c, first: 5170, last: 5180)])

        try h.engine.locked { try h.engine.reportListeners(c, [(3000, false), (5173, false)]) }
        h.engine.finishAll()
        try await h.eventually("pre-granted forward open") {
            h.store.projection?.ports(of: c).contains { $0.guestPort == 5173 && $0.state == .open } == true
        }
        let ports = h.store.projection?.ports(of: c) ?? []
        #expect(ports.map(\.guestPort) == [5173], "a listener outside the pre-grant opened")
        #expect(ports.first?.grantedBy == .preGrant)

        let overlap = await h.store.submitAnswered(.grantPorts(computer: c, first: 5180, last: 5190))
        try await h.eventually("overlap refused") { overlap.flatMap { endOf(h, $0) } != nil }
        #expect(overlap.flatMap { endOf(h, $0) } == .refused(.failed(.portGrantOverlaps, message: "port_grant_overlaps")))

        let revoke = await h.store.submitAnswered(.revokePorts(computer: c, first: 5170, last: 5180))
        try await h.eventually("revoked") { revoke.flatMap { endOf(h, $0) } != nil }
        #expect(h.store.projection?.portGrants(of: c).isEmpty == true)
        // The forward the pre-grant opened closes with it.
        try await h.eventually("pre-granted forward closed") { h.store.projection?.ports(of: c).isEmpty == true }
        try await h.eventually("history") {
            let names = h.store.historyEntries.map(\.title)
            return names.contains("Pre-granted ports 5170–5180 of dev-box")
                && names.contains("Removed the pre-grant of ports 5170–5180 of dev-box")
        }
        await h.stop()
    }

    /// Revoking a pre-grant closes the ports it opened, open or still opening, and no port you
    /// opened yourself, nor one outside the range.
    @Test func revokingAPreGrantClosesThePortsItOpened() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        await h.store.submitAnswered(.openPort(computer: c, guestPort: 5175, kind: .forward))
        await h.store.submitAnswered(.openPort(computer: c, guestPort: 6000, kind: .forward))
        await h.store.submitAnswered(.grantPorts(computer: c, first: 5170, last: 5180))
        // 5171 opens at once; 5172 is still opening when the pre-grant goes.
        try h.engine.locked { try h.engine.reportListeners(c, [(5171, false), (5175, false), (6000, false)]) }
        h.engine.finishAll()
        try await h.eventually("5171 open") {
            h.store.projection?.ports(of: c).contains { $0.guestPort == 5171 && $0.state == .open } == true
        }
        try h.engine.locked { try h.engine.reportListeners(c, [(5171, false), (5172, false), (5175, false), (6000, false)]) }
        try await h.eventually("5172 opening") {
            h.store.projection?.ports(of: c).contains { $0.guestPort == 5172 && $0.state == .opening } == true
        }
        let revoke = await h.store.submitAnswered(.revokePorts(computer: c, first: 5170, last: 5180))
        try await h.eventually("revoked") { revoke.flatMap { endOf(h, $0) } != nil }
        h.engine.finishAll()
        try await h.eventually("pre-granted forwards closed") {
            let open = h.store.projection?.ports(of: c).map(\.guestPort).sorted() ?? []
            return open == [5175, 6000]
        }
        try await h.converge("settled")
        #expect(h.store.projection?.ports(of: c).allSatisfy { $0.grantedBy == .you && $0.state == .open } == true)
        await h.stop()
    }

    /// A pre-grant below port 1024 is refused, to grant and to revoke, as the engine refuses it.
    @Test func aPreGrantBelow1024IsRefused() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        for action in [UserAction.grantPorts(computer: c, first: 80, last: 2000), .grantPorts(computer: c, first: 1023, last: 1023),
                       .revokePorts(computer: c, first: 80, last: 80), .grantPorts(computer: c, first: 3000, last: 2000)] {
            let id = await h.store.submitAnswered(action)
            try await h.eventually("refused") { id.flatMap { endOf(h, $0) } != nil }
            #expect(id.flatMap { endOf(h, $0) } == .refused(.failed(.invalidInput, message: "invalid_input")), "\(action.key)")
        }
        #expect(h.store.projection?.portGrants(of: c).isEmpty == true)
        let ok = await h.store.submitAnswered(.grantPorts(computer: c, first: 1024, last: 1024))
        try await h.eventually("granted") { ok.flatMap { endOf(h, $0) } != nil }
        #expect(h.store.projection?.portGrants(of: c) == [PortRange(computer: c, first: 1024, last: 1024)])
        await h.stop()
    }

    /// While what a preview needs opens or closes, the preview shows it under way: a click then
    /// would find nothing to show.
    @Test func aPreviewIsBusyWhileItsForwardOrProxyOpensOrCloses() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let history = try #require(h.store.projection?.history)
        #expect(!h.store.previewIsBusy(computer: c, guestPort: 3000))
        h.engine.autoFinish = false
        let id = h.store.submitPreview(computer: c, guestPort: 3000, history: history)
        #expect(h.store.previewIsBusy(computer: c, guestPort: 3000), "the forward's open is under way")
        // Another port of the same computer waits too: the proxy is the computer's.
        try await h.eventually("forward opening") {
            h.store.projection?.ports(of: c).contains { $0.guestPort == 3000 && $0.state == .opening } == true
        }
        #expect(h.store.previewIsBusy(computer: c, guestPort: 3000))
        try await h.eventually("preview ready") {
            h.engine.finishAll()
            return h.store.sequences[id]?.isDone == true
        }
        try await h.converge("ports open")
        let p = try #require(h.store.projection)
        #expect(PortPreview.target(computer: c, guestPort: 3000, in: p) != nil)
        #expect(!h.store.previewIsBusy(computer: c, guestPort: 3000))
        #expect(!h.store.previewIsBusy(computer: c, guestPort: 4000))

        // Closing the preview's proxy, as closing its window does.
        let proxy = try #require(p.previewPort(of: c))
        _ = h.store.submit(.closePort(port: proxy.id), history: history)
        #expect(h.store.previewIsBusy(computer: c, guestPort: 3000))
        #expect(h.store.previewIsBusy(computer: c, guestPort: 4000))
        try await h.eventually("proxy closing") { h.store.projection?.previewPort(of: c)?.state == .closing }
        #expect(h.store.previewIsBusy(computer: c, guestPort: 3000))
        try await h.eventually("proxy closed") {
            h.engine.finishAll()
            return h.store.projection?.previewPort(of: c) == nil && h.store.actions[.port(proxy.id)] == nil
        }
        #expect(!h.store.previewIsBusy(computer: c, guestPort: 3000))
        await h.stop()
    }

    /// A preview opens the port's forward and the computer's preview proxy, one at a time, and
    /// then has where to go and through which proxy.
    @Test func aPreviewOpensItsForwardThenItsProxy() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let p0 = try #require(h.store.projection)
        #expect(PortPreview.steps(computer: c, guestPort: 3000, in: p0).map(\.key)
            == [.newPort(computer: c, guestPort: 3000), .newPort(computer: c, guestPort: 0)])
        #expect(PortPreview.target(computer: c, guestPort: 3000, in: p0) == nil)

        let id = h.store.submitPreview(computer: c, guestPort: 3000, history: p0.history)
        try await h.eventually("preview ready") { h.store.sequences[id]?.isDone == true }
        try await h.converge("ports open")
        let p = try #require(h.store.projection)
        let target = try #require(PortPreview.target(computer: c, guestPort: 3000, in: p))
        let forward = try #require(PortPreview.forward(computer: c, guestPort: 3000, in: p))
        let proxy = try #require(p.previewPort(of: c))
        #expect(proxy.guestPort == 0 && proxy.kind == .preview)
        #expect(target.url.absoluteString == forward.address)
        #expect(target.proxyPort == proxy.hostPort)
        #expect(PortPreview.steps(computer: c, guestPort: 3000, in: p).isEmpty)
        // A second port of the same computer needs only its forward: the proxy is the computer's.
        #expect(PortPreview.steps(computer: c, guestPort: 4000, in: p).map(\.key) == [.newPort(computer: c, guestPort: 4000)])
        try await h.eventually("history") { h.store.historyEntries.map(\.title).contains("Opened the preview of dev-box") }
        await h.stop()
    }
}
