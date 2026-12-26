import Foundation
import Testing
import WebKit

@testable import RavineAppCore
@testable import RavineAppUI
@testable import RavineClient

// `ports-reached-from-your-mac` in the app: listeners shown as reports, a port opened by you or
// by a pre-grant, the address of an open forward, and the preview that loads only its own
// computer's addresses through its own proxy and web data.

@Suite struct PortPreviewPolicyTests {
    // MARK: What it loads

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

    /// The addresses are the computer's open forwards, at the Mac port each is open on.
    @Test func theAddressesAreTheComputersOpenForwards() throws {
        let proj = PresenterTestWire.projection(ports: [
            PresenterTestWire.portRow(id: 1, computer: 7, guestPort: 3000, hostPort: 49152, kind: .forward, state: .open, grantedBy: .you),
            PresenterTestWire.portRow(id: 2, computer: 7, guestPort: 4000, hostPort: 49153, kind: .forward, state: .opening, grantedBy: .you),
            PresenterTestWire.portRow(id: 3, computer: 7, guestPort: 0, hostPort: 49154, kind: .preview, state: .open, grantedBy: .you),
            PresenterTestWire.portRow(id: 4, computer: 2, guestPort: 3000, hostPort: 49155, kind: .forward, state: .open, grantedBy: .you),
            PresenterTestWire.portRow(id: 5, computer: 7, guestPort: 41823, hostPort: 41823, kind: .oneshotCallback, state: .open, grantedBy: .link),
        ])
        let p = try RavineJSON.decoder().decode(RavineProjection.self, from: proj.json())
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
        let addresses = Set([3000, 65535].map { PortPreview.Address(guestPort: $0, hostPort: 49152) })
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<5_000 {
            let n = Int.random(in: 1...4, using: &rng)
            var host = (0..<n).map { _ in pieces.randomElement(using: &rng)! }.joined(separator: ".")
            if Bool.random(using: &rng) { host += "." }
            let range = NSRange(host.startIndex..., in: host)
            var want = reference.firstMatch(in: host, range: range) != nil
            if want, let port = Int(host.split(separator: ".").first ?? ""), port > 65535 { want = false }
            guard let url = URL(string: "http://\(host):49152/") else { continue }
            #expect(PortPreview.allowsMainFrame(url, computer: 7, addresses: addresses) == want, "\(host)")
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
        #expect(PortGrantInput.parse("\r\n5170-5180\n") == .success(5170...5180))
        #expect(PortGrantInput.parse("1024-65535") == .success(1024...65535))
        for text in ["", "80", "1023", "1023-2000", "65536", "5180-5170", "3000-", "-3000", "3000-4000-5000", "abc", "3e3", "३०००"] {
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
        #expect(BoundaryPorts.shortAddress(a) == "3000.c7.localhost:49152")
        let proxy = PortRow(id: 3, computer: 7, guestPort: 0, hostPort: 49200, kind: .preview, state: .open, grantedBy: .you)
        let callback = PortRow(id: 4, computer: 7, guestPort: 41823, hostPort: 41823, kind: .oneshotCallback, state: .open, grantedBy: .link)
        #expect(BoundaryPorts.order([callback, proxy, a]).map(\.id) == [1, 3, 4])
        #expect(BoundaryPorts.rangeText(3000, 3000) == "3000")
        #expect(BoundaryPorts.rangeText(5170, 5180) == "5170–5180")
    }
}

// MARK: - Ports & previews on PresenterBridge

@MainActor
@Suite struct PortsReachedStoreTests {
    private static let history = PresenterTestWire.historyHex(1)
    private static let computerId: UInt64 = 1

    private func stage(
        _ h: PresenterHarness,
        listeners: [(port: UInt16, loopbackOnly: Bool)] = [],
        ports: [JSONValue] = [],
        portGrants: [(first: UInt16, last: UInt16)] = [],
        underWay: [JSONValue] = [],
        ended: [JSONValue] = [],
        sequences: [JSONValue] = []
    ) {
        let listenerRows = listeners.map {
            JSONValue.members([
                "computer": .uint(Self.computerId), "port": .uint(UInt64($0.port)),
                "loopback_only": .bool($0.loopbackOnly), "passed": .bool(false),
            ])
        }
        let grantRows = portGrants.map {
            JSONValue.members([
                "computer": .uint(Self.computerId), "first": .uint(UInt64($0.first)), "last": .uint(UInt64($0.last)),
            ])
        }
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history,
            computers: [PresenterTestWire.computerRow(id: Self.computerId, name: "dev-box", state: .running, networkMode: .limited)],
            ports: ports,
            listeners: listenerRows,
            portGrants: grantRows),
            sync: false)
        h.backend.stageActions(.members([
            "v": .int(10),
            "under_way": .array(underWay),
            "ended": .array(ended),
            "sequences": .array(sequences),
            "imports": .array([]),
            "failed": .array([]),
            "jobs": .array([]),
        ]))
        h.sync()
    }

    /// A listener is shown as the computer reports it and opens only when you open it.
    @Test func aListenerOpensOnlyWhenYouOpenIt() async throws {
        let h = try PresenterHarness()
        let c = Self.computerId
        stage(h, listeners: [(3000, false), (5173, true)])
        let p = try #require(h.bridge.projection)
        #expect(p.listeners(of: c).map(\.port) == [3000, 5173])
        #expect(p.listeners(of: c).map(\.loopbackOnly) == [false, true])
        #expect(p.ports(of: c).isEmpty, "a report opened a port")

        _ = h.bridge.send(.openPort(computer: c, guestPort: 5173, kind: .forward), window: h.window, history: Self.history)
        #expect(h.backend.recordedActions.last?.data.flatMap(UserAction.init(engineCall:))?.engineCall
            == UserAction.openPort(computer: c, guestPort: 5173, kind: .forward).engineCall)

        stage(h, listeners: [(3000, false), (5173, true)], ports: [
            PresenterTestWire.portRow(id: 1, computer: c, guestPort: 5173, hostPort: 49152, kind: .forward, state: .open, grantedBy: .you),
        ])
        let row = try #require(h.bridge.projection?.ports(of: c).first)
        #expect(row.grantedBy == .you && row.kind == .forward)
        #expect(row.address == "http://5173.c\(c).localhost:\(row.hostPort)")
        await h.close()
    }

    /// A pre-grant opens a covered listener with no click; a removed one opens nothing more, and
    /// an overlapping one is refused.
    @Test func aPreGrantOpensACoveredListenerWithNoClick() async throws {
        let h = try PresenterHarness()
        let c = Self.computerId
        stage(h)

        _ = h.bridge.send(.grantPorts(computer: c, first: 5170, last: 5180), window: h.window, history: Self.history)
        #expect(h.backend.recordedActions.last?.data.flatMap(UserAction.init(engineCall:))?.engineCall
            == UserAction.grantPorts(computer: c, first: 5170, last: 5180).engineCall)
        stage(h, listeners: [(3000, false), (5173, false)], ports: [
            PresenterTestWire.portRow(id: 2, computer: c, guestPort: 5173, hostPort: 49153, kind: .forward, state: .open, grantedBy: .preGrant),
        ], portGrants: [(5170, 5180)])
        #expect(h.bridge.projection?.portGrants(of: c) == [PortRange(computer: c, first: 5170, last: 5180)])
        let ports = h.bridge.projection?.ports(of: c) ?? []
        #expect(ports.map(\.guestPort) == [5173], "a listener outside the pre-grant opened")
        #expect(ports.first?.grantedBy == .preGrant)

        // Overlapping pre-grant refusal propagates through `actions.lastEnd`.
        let overlapCall = UserAction.grantPorts(computer: c, first: 5180, last: 5190)
        _ = h.bridge.send(overlapCall, window: h.window, history: Self.history)
        stage(h, listeners: [(3000, false), (5173, false)], ports: [
            PresenterTestWire.portRow(id: 2, computer: c, guestPort: 5173, hostPort: 49153, kind: .forward, state: .open, grantedBy: .preGrant),
        ], portGrants: [(5170, 5180)], ended: [.members([
            "id": .uint(2), "call": overlapCall.engineCall, "phase": .string("accepted"),
            "end": .string("refused"), "code": .int(Int64(RavineErrorCode.portGrantOverlaps.rawCode)), "is_past": .bool(false),
        ])])
        #expect(h.bridge.lastProblem(overlapCall.key) == RavineErrorCode.portGrantOverlaps.userMessage)

        _ = h.bridge.send(.revokePorts(computer: c, first: 5170, last: 5180), window: h.window, history: Self.history)
        #expect(h.backend.recordedActions.last?.data.flatMap(UserAction.init(engineCall:))?.engineCall
            == UserAction.revokePorts(computer: c, first: 5170, last: 5180).engineCall)
        stage(h, listeners: [(3000, false), (5173, false)], ports: [], portGrants: [])
        #expect(h.bridge.projection?.portGrants(of: c).isEmpty == true)
        #expect(h.bridge.projection?.ports(of: c).isEmpty == true)
        await h.close()
    }

    /// While what a preview needs opens or closes, the preview shows it under way: a click then
    /// would find nothing to show.
    @Test func aPreviewIsBusyWhileItsForwardOrProxyOpensOrCloses() async throws {
        let h = try PresenterHarness()
        let c = Self.computerId
        stage(h)
        #expect(!h.bridge.previewIsBusy(computer: c, guestPort: 3000))

        let openForward = UserAction.openPort(computer: c, guestPort: 3000, kind: .forward)
        stage(h, underWay: [.members(["id": .uint(1), "call": openForward.engineCall, "phase": .string("sending")])])
        #expect(h.bridge.previewIsBusy(computer: c, guestPort: 3000), "the forward's open is under way")

        // Forward opening in projection holds preview busy too.
        stage(h, ports: [
            PresenterTestWire.portRow(id: 10, computer: c, guestPort: 3000, hostPort: 49152, kind: .forward, state: .opening, grantedBy: .you),
        ])
        #expect(h.bridge.previewIsBusy(computer: c, guestPort: 3000))

        // Both forward and proxy open: ready and not busy.
        let forwardRow = PresenterTestWire.portRow(id: 10, computer: c, guestPort: 3000, hostPort: 49152, kind: .forward, state: .open, grantedBy: .you)
        let proxyRow = PresenterTestWire.portRow(id: 11, computer: c, guestPort: 0, hostPort: 49200, kind: .preview, state: .open, grantedBy: .you)
        stage(h, ports: [forwardRow, proxyRow])
        let p = try #require(h.bridge.projection)
        #expect(PortPreview.target(computer: c, guestPort: 3000, in: p) != nil)
        #expect(!h.bridge.previewIsBusy(computer: c, guestPort: 3000))
        #expect(!h.bridge.previewIsBusy(computer: c, guestPort: 4000))

        // Closing the preview's proxy holds every port on the computer busy.
        let closeProxy = UserAction.closePort(port: 11)
        stage(h, ports: [forwardRow, proxyRow], underWay: [.members(["id": .uint(2), "call": closeProxy.engineCall, "phase": .string("sending")])])
        #expect(h.bridge.previewIsBusy(computer: c, guestPort: 3000))
        #expect(h.bridge.previewIsBusy(computer: c, guestPort: 4000))

        // Proxy closing in projection keeps preview busy until gone.
        let proxyClosing = PresenterTestWire.portRow(id: 11, computer: c, guestPort: 0, hostPort: 49200, kind: .preview, state: .closing, grantedBy: .you)
        stage(h, ports: [forwardRow, proxyClosing])
        #expect(h.bridge.previewIsBusy(computer: c, guestPort: 3000))

        stage(h, ports: [forwardRow])
        #expect(!h.bridge.previewIsBusy(computer: c, guestPort: 3000))
        await h.close()
    }

    /// A preview opens the port's forward and the computer's preview proxy, one at a time, and
    /// then has where to go and through which proxy.
    @Test func aPreviewOpensItsForwardThenItsProxy() async throws {
        let h = try PresenterHarness()
        let c = Self.computerId
        stage(h)
        let p0 = try #require(h.bridge.projection)
        #expect(PortPreview.steps(computer: c, guestPort: 3000, in: p0).map(\.key)
            == [.newPort(computer: c, guestPort: 3000), .newPort(computer: c, guestPort: 0)])
        #expect(PortPreview.target(computer: c, guestPort: 3000, in: p0) == nil)

        let sent = try h.bridge.preview(computer: c, guestPort: 3000, history: p0.history)
        guard case .started(let seqId) = sent else {
            Issue.record("expected preview sequence, got \(sent)")
            await h.close()
            return
        }
        let recorded = try #require(h.backend.recordedActions.last)
        #expect(recorded.kind == "preview" && recorded.data?["computer"]?.uint64Value == c && recorded.data?["guest_port"]?.uint64Value == 3000)

        stage(h, ports: [
            PresenterTestWire.portRow(id: 10, computer: c, guestPort: 3000, hostPort: 49152, kind: .forward, state: .open, grantedBy: .you),
            PresenterTestWire.portRow(id: 11, computer: c, guestPort: 0, hostPort: 49200, kind: .preview, state: .open, grantedBy: .you),
        ], sequences: [.members([
            "id": .uint(seqId.value), "steps": .uint(2), "at": .uint(2), "action": .uint(0), "state": .string("done"),
        ])])
        let p = try #require(h.bridge.projection)
        let target = try #require(PortPreview.target(computer: c, guestPort: 3000, in: p))
        let forward = try #require(PortPreview.forward(computer: c, guestPort: 3000, in: p))
        let proxy = try #require(p.previewPort(of: c))
        #expect(proxy.guestPort == 0 && proxy.kind == .preview)
        #expect(target.url.absoluteString == forward.address)
        #expect(target.proxyPort == proxy.hostPort)
        #expect(PortPreview.steps(computer: c, guestPort: 3000, in: p).isEmpty)
        // A second port of the same computer needs only its forward: the proxy is the computer's.
        #expect(PortPreview.steps(computer: c, guestPort: 4000, in: p).map(\.key) == [.newPort(computer: c, guestPort: 4000)])
        await h.close()
    }
}
