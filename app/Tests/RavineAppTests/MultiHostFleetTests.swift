import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// `multi-host-fleet`: this Mac and registered remote hosts side by side, one independent store
// and engine each. Checked on the real `FleetStore` and `RavineStore` against two `FakeEngine`s,
// the remote one reached through a transport of the test's own in place of the SSH relay.

/// A remote host's transport: connects to a fake engine and counts its shutdowns.
final class FakeRemoteTransport: RemoteHostTransport, @unchecked Sendable {
    let endpoint: SSHEndpoint
    let engine: FakeEngine
    let remotePlatform: RemotePlatform?
    private let lock = NSLock()
    private var shutDowns = 0

    init(endpoint: SSHEndpoint, engine: FakeEngine, platform: RemotePlatform?) {
        self.endpoint = endpoint
        self.engine = engine
        remotePlatform = platform
    }

    var shutDownCount: Int { lock.withLock { shutDowns } }

    func open() throws(RavineError) -> any RavineClientProtocol { try engine.connect() }
    func shutDown() { lock.withLock { shutDowns += 1 } }
}

/// This Mac's engine and one engine per remote host, followed by one `FleetStore` whose
/// `hosts.json` is in a folder of its own.
@MainActor
final class FleetHarness {
    let localEngine = FakeEngine()
    let remoteEngines: [String: FakeEngine]
    let folder: URL
    let registry: HostRegistry
    let fleet: FleetStore
    private let transports: TransportBox

    final class TransportBox: @unchecked Sendable {
        let lock = NSLock()
        var made: [String: FakeRemoteTransport] = [:]
    }

    static let backoff = ReconnectPolicy(initial: .milliseconds(2), maximum: .milliseconds(20))

    init(remotes: [String: RemotePlatform?] = ["devbox": .linux], registered: [String]? = nil) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-fleet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        registry = HostRegistry(dataDirectory: folder.path)
        for name in (registered ?? remotes.keys.sorted()) {
            try registry.add(HostEntry(name: name, sshTarget: "me@\(name)"), nowNs: 1)
        }
        var engines: [String: FakeEngine] = [:]
        for name in remotes.keys { engines[name] = FakeEngine() }
        remoteEngines = engines
        let byName = engines
        let box = TransportBox()
        transports = box
        let local = localEngine
        let localStore = RavineStore(
            clientFactory: { () throws(RavineError) -> any RavineClientProtocol in try local.connect() },
            followTimeoutMs: 25, reconnectBackoff: Self.backoff)
        let platforms = remotes
        fleet = FleetStore(
            local: localStore, registry: registry,
            transportFactory: { entry in
                let t = FakeRemoteTransport(
                    endpoint: entry.endpoint, engine: byName[entry.name] ?? FakeEngine(),
                    platform: platforms[entry.name] ?? nil)
                box.lock.withLock { box.made[entry.name] = t }
                return t
            },
            storeFactory: { _, transport in
                RavineStore(
                    clientFactory: { () throws(RavineError) -> any RavineClientProtocol in try transport.open() },
                    followTimeoutMs: 25, reconnectBackoff: FleetHarness.backoff)
            },
            userSshConfig: folder.appendingPathComponent("user_ssh_config").path,
            nowNs: { Int64(Date().timeIntervalSince1970 * 1_000_000_000) })
    }

    func transport(_ name: String) -> FakeRemoteTransport? { transports.lock.withLock { transports.made[name] } }

    func remote(_ name: String = "devbox") -> FakeEngine { remoteEngines[name]! }

    func store(_ host: HostID) -> RavineStore { fleet.store(for: host)! }

    func cleanUp() async {
        await fleet.stopRemoteHosts()
        await fleet.local.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    func eventually(_ what: String, timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            if clock.now > deadline { throw TimedOut(description: what) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Waits until `host`'s store shows its engine's state and has nothing under way.
    func settle(_ host: HostID, _ engine: FakeEngine, _ what: String) async throws {
        let store = store(host)
        try await eventually(what) {
            store.connectionState == .live && store.projection == engine.currentProjection && store.actions.underWay.isEmpty
        }
    }

    /// Sends `action` to `host`, lets its engine finish it, and waits for the store to show it.
    func run(_ action: UserAction, on host: HostID, _ engine: FakeEngine) async throws {
        let sent = fleet.submit(action, on: host)
        guard case .submitted(host, .started) = sent else {
            Issue.record("\(action.kind) on \(host): \(sent)")
            return
        }
        try await eventually("\(action.kind) reaches \(host)") { !engine.runningOps.isEmpty }
        engine.finishAll()
        try await settle(host, engine, "\(action.kind) shown on \(host)")
    }
}

@Suite @MainActor struct MultiHostFleetTests {
    let devbox = HostID.remote("devbox")

    // -----------------------------------------------------------------------------------------
    // hosts.json
    // -----------------------------------------------------------------------------------------

    @Test func theRegistryKeepsHostsAcrossReadsAndWritesWholeFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-hosts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        #expect(try registry.load() == [])

        try registry.add(HostEntry(name: "devbox", sshTarget: "me@devbox"), nowNs: 10)
        try registry.add(HostEntry(name: "mini", sshTarget: "mini.tail", remoteDataDir: "/srv/ravine"), nowNs: 20)
        try registry.noteSeen(name: "devbox", nowNs: 30)

        let again = HostRegistry(dataDirectory: folder.path)
        #expect(try again.load() == [
            HostEntry(name: "devbox", sshTarget: "me@devbox", addedAtNs: 10, lastSeenNs: 30),
            HostEntry(name: "mini", sshTarget: "mini.tail", remoteDataDir: "/srv/ravine", addedAtNs: 20),
        ])
        // The keys `ravine` reads, and nothing left of a write.
        let text = try String(contentsOf: registry.fileURL, encoding: .utf8)
        for key in ["\"v\"", "\"hosts\"", "\"name\"", "\"ssh_target\"", "\"remote_data_dir\"", "\"added_at_ns\"", "\"last_seen_ns\""] {
            #expect(text.contains(key), "\(key)")
        }
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["hosts.json", ".hosts.json.lock"])
        let mode = try FileManager.default.attributesOfItem(atPath: registry.fileURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        #expect(throws: HostRegistryError.duplicate("devbox")) {
            try registry.add(HostEntry(name: "devbox", sshTarget: "other"), nowNs: 40)
        }
        try registry.remove(name: "devbox")
        #expect(try registry.load().map(\.name) == ["mini"])
        #expect(throws: HostRegistryError.unknown("devbox")) { try registry.remove(name: "devbox") }

        try Data("not json".utf8).write(to: registry.fileURL)
        #expect(throws: HostRegistryError.self) { try registry.load() }
    }

    @Test func aHostNameIsAnAliasThatNeverNamesThisMac() {
        for ok in ["devbox", "a", "box-2", "x-", String(repeating: "a", count: 32)] {
            #expect(HostRegistry.validName(ok), "\(ok)")
            #expect((try? HostRegistry.validate(HostEntry(name: ok, sshTarget: "devbox"))) != nil, "\(ok)")
        }
        for bad in ["", "dev.box", "dev box", "*", "dev*", "a?", "!a", "-x", "1box", "Devbox", "dévbox", "a/b", "a:b",
                    String(repeating: "a", count: 33)] {
            #expect(!HostRegistry.validName(bad), "\(bad)")
            #expect(throws: HostRegistryError.invalidName(bad)) {
                try HostRegistry.validate(HostEntry(name: bad, sshTarget: "devbox"))
            }
        }
        for reserved in ["local", "localhost"] {
            #expect(throws: HostRegistryError.reservedName(reserved)) {
                try HostRegistry.validate(HostEntry(name: reserved, sshTarget: "devbox"))
            }
        }
        #expect(throws: HostRegistryError.invalidSSHTarget("-oProxyCommand=x")) {
            try HostRegistry.validate(HostEntry(name: "devbox", sshTarget: "-oProxyCommand=x"))
        }
        #expect(throws: HostRegistryError.invalidSSHTarget("me@dev box")) {
            try HostRegistry.validate(HostEntry(name: "devbox", sshTarget: "me@dev box"))
        }
        #expect(throws: HostRegistryError.invalidRemoteDataDir("srv/ravine")) {
            try HostRegistry.validate(HostEntry(name: "devbox", sshTarget: "devbox", remoteDataDir: "srv/ravine"))
        }
        #expect(throws: HostRegistryError.invalidRemoteDataDir("/srv/a:b")) {
            try HostRegistry.validate(HostEntry(name: "devbox", sshTarget: "devbox", remoteDataDir: "/srv/a:b"))
        }
    }

    @Test func computersAreBareHereAndNameDotHostOnAHost() {
        #expect(HostID.local.displayName == "This Mac")
        #expect(devbox.displayName == "devbox")
        #expect(HostID.local.qualifiedName("api") == "api")
        #expect(devbox.qualifiedName("api") == "api.devbox")
        #expect([HostID.remote("zeta"), devbox, .local].sorted() == [.local, devbox, .remote("zeta")])
    }

    // -----------------------------------------------------------------------------------------
    // The SSH relay
    // -----------------------------------------------------------------------------------------

    @Test func theRelayForwardsOneSocketAndSshReadsTheTargetAsOneWord() {
        let args = SSHRelayCommand.relayArguments(
            target: "me@devbox", localSocket: "/d/r/devbox/run/engine.sock",
            remoteSocket: "/home/me/.local/share/ravine/run/engine.sock")
        #expect(Array(args.suffix(2)) == ["--", "me@devbox"])
        #expect(args.contains("BatchMode=yes"))
        #expect(args.contains("ExitOnForwardFailure=yes"))
        #expect(args.contains("-N"))
        let forward = args.firstIndex(of: "-L").map { args[$0 + 1] }
        #expect(forward == "/d/r/devbox/run/engine.sock:/home/me/.local/share/ravine/run/engine.sock")
        // No port is forwarded: only the engine's Unix socket (`reaching-a-host`).
        #expect(!args.contains("-R") && !args.contains("-D"))

        let probe = SSHRelayCommand.probeArguments(target: "devbox")
        #expect(probe[probe.count - 3] == "--" && probe[probe.count - 2] == "devbox")

        #expect(SSHRelayCommand.parseProbe("Linux\n/home/me/.local/share/ravine\n")! == (.linux, "/home/me/.local/share/ravine"))
        #expect(SSHRelayCommand.parseProbe("Darwin\n/Users/me/Library/Application Support/Ravine\n")?.platform == .mac)
        #expect(SSHRelayCommand.parseProbe("Linux\n~/x\n") == nil)
        #expect(SSHRelayCommand.parseProbe("Linux\n") == nil)
    }

    @Test func aRelayRefusesATargetSshWouldReadAsAnOption() {
        let transport = SSHRelayTransport(
            endpoint: SSHEndpoint(sshTarget: "-oProxyCommand=touch /tmp/x"), relayDirectory: "/nonexistent/r/x",
            sshPath: "/usr/bin/false")
        #expect(throws: RavineError.failed(.invalidArgument, message: "ssh target")) { _ = try transport.open() }
        #expect(SSHEndpoint.validTarget("user@devbox.tail1234.ts.net"))
        #expect(!SSHEndpoint.validTarget("fe80::1"))
        #expect(!SSHEndpoint.validTarget("a b") && !SSHEndpoint.validTarget("") && !SSHEndpoint.validTarget("a\nb"))
    }

    // -----------------------------------------------------------------------------------------
    // fleet-multiplexes-local-and-remote-hosts-by-name-dot-host
    // -----------------------------------------------------------------------------------------

    @Test func eachActionGoesToTheEngineOfItsHost() async throws {
        let h = try FleetHarness()
        let remote = h.remote()
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.settle(devbox, remote, "devbox live")

        // One computer `api` on each host: the same name, and, from two engines, the same number.
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local, h.localEngine)
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox, remote)
        let localId = try #require(h.localEngine.currentState.computers.first?.id)
        let remoteId = try #require(remote.currentState.computers.first?.id)
        #expect(localId == remoteId, "the host, not the number, tells the computers apart")

        let groups = h.fleet.groups
        #expect(groups.map(\.host) == [.local, devbox])
        #expect(groups.map(\.displayName) == ["This Mac", "devbox"])
        #expect(groups[0].computers.map(\.name) == ["api"] && groups[1].computers.map(\.name) == ["api"])
        #expect(groups[0].computers.map(\.qualifiedName) == ["api"])
        #expect(groups[1].computers.map(\.qualifiedName) == ["api.devbox"])
        #expect(h.fleet.sshCommand(FleetComputerRef(host: .local, computer: localId)) == "ssh api")
        #expect(h.fleet.sshCommand(FleetComputerRef(host: devbox, computer: remoteId)) == "ssh api.devbox")

        // Start, checkpoint, fork and stop on devbox: devbox's engine changes, this Mac's does not.
        try await h.run(.start(computer: remoteId), on: devbox, remote)
        try await h.run(.createCheckpoint(computer: remoteId), on: devbox, remote)
        let checkpoint = try #require(remote.currentState.computers.first { $0.id == remoteId }?.lastCheckpoint)
        try await h.run(.fork(computer: remoteId, checkpoint: checkpoint, name: "api-two"), on: devbox, remote)
        try await h.run(.stop(computer: remoteId), on: devbox, remote)

        #expect(remote.currentState.computers.map(\.name).sorted() == ["api", "api-two"])
        #expect(h.localEngine.currentState.computers.map(\.name) == ["api"])
        let localApi = try #require(h.localEngine.currentState.computers.first)
        #expect(localApi.state == .stopped && localApi.lastCheckpoint == nil)
        #expect(h.fleet.groups[1].computers.map(\.qualifiedName).sorted() == ["api-two.devbox", "api.devbox"])

        // Selecting a computer of devbox shows devbox's store, whose screens act on devbox.
        h.fleet.open(FleetComputerRef(host: devbox, computer: remoteId))
        #expect(h.fleet.selectedHost == devbox)
        #expect(h.fleet.selectedStore === h.store(devbox))
        #expect(h.store(devbox).activeComputerId == remoteId)
        #expect(h.store(.local).activeComputerId == nil)

        // A new computer may be set up on either host, and its secrets are worded by host.
        #expect(h.fleet.newComputerHosts == [.local, devbox])
        #expect(!h.fleet.secretsReadableByHostRoot(.local))
        #expect(h.fleet.secretsReadableByHostRoot(devbox))
        #expect(h.fleet.storeGrowCommand(for: devbox) == "ssh -t me@devbox ravine store grow")
        #expect(h.fleet.storeGrowCommand(for: .local) == nil)
        await h.cleanUp()
    }

    @Test func oneQueueHoldsTheAsksOfEveryReachedHostTaggedWithItsHost() async throws {
        let h = try FleetHarness()
        let remote = h.remote()
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.settle(devbox, remote, "devbox live")
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local, h.localEngine)
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox, remote)
        let localId = try #require(h.localEngine.currentState.computers.first?.id)
        let remoteId = try #require(remote.currentState.computers.first?.id)

        _ = h.localEngine.holdRequest(localId, host: "api.github.com")
        _ = remote.holdRequest(remoteId, host: "registry.npmjs.org", path: "/left-pad")
        try await h.eventually("asks of both hosts") { h.fleet.pendingAsks.count == 2 }
        let asks = h.fleet.pendingAsks
        #expect(asks.map(\.host) == [.local, devbox])
        #expect(asks.map(\.qualifiedComputerName) == ["api", "api.devbox"])
        #expect(asks.map(\.line.host) == ["api.github.com", "registry.npmjs.org"])
        #expect(h.fleet.groups.map { $0.computers.first?.waitingAsks } == [1, 1])

        // A host not reached has no ask answerable: its lines leave the queue.
        remote.crash()
        try await h.eventually("devbox offline") { !h.fleet.reachability(of: devbox).isLive }
        #expect(h.fleet.pendingAsks.map(\.host) == [.local])
        await h.cleanUp()
    }

    @Test func addingAndRemovingAHostChangesHostsJsonAndEndsItsRelay() async throws {
        let h = try FleetHarness(remotes: ["devbox": .linux, "mini": .mac], registered: ["devbox"])
        h.fleet.start()
        #expect(h.fleet.hosts == [.local, devbox])

        try h.fleet.addHost(HostEntry(name: "mini", sshTarget: "me@mini"))
        #expect(h.fleet.hosts == [.local, devbox, .remote("mini")])
        #expect(try h.registry.load().map(\.name) == ["devbox", "mini"])
        try await h.settle(.remote("mini"), h.remote("mini"), "mini live once added")
        #expect(!h.fleet.secretsReadableByHostRoot(.remote("mini")), "a remote Mac keeps secrets in its Keychain")
        #expect(throws: HostRegistryError.duplicate("mini")) { try h.fleet.addHost(HostEntry(name: "mini", sshTarget: "x")) }
        #expect(throws: HostRegistryError.reservedName("local")) { try h.fleet.addHost(HostEntry(name: "local", sshTarget: "x")) }

        h.fleet.select(host: .remote("mini"))
        try await h.fleet.removeHost("mini")
        #expect(h.fleet.hosts == [.local, devbox])
        #expect(h.fleet.selectedHost == .local)
        #expect(try h.registry.load().map(\.name) == ["devbox"])
        #expect(h.transport("mini")?.shutDownCount == 1)
        await h.cleanUp()
    }

    // -----------------------------------------------------------------------------------------
    // fleet-reports-unreachable-host-without-failing-local-host
    // -----------------------------------------------------------------------------------------

    @Test func anUnreachableHostIsListedOfflineWithActionsOffWhileThisMacWorks() async throws {
        let h = try FleetHarness()
        let remote = h.remote()
        remote.crash()
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.eventually("devbox offline") {
            if case .offline = h.fleet.reachability(of: devbox) { return true }
            return false
        }

        // Listed, named, offline, never seen, nothing to act on.
        let offline = try #require(h.fleet.groups.first { $0.host == devbox })
        #expect(offline.reachability == .offline(lastSeenNs: nil))
        #expect(offline.reachability.badge() == "Offline")
        #expect(!offline.actionsEnabled)
        #expect(!h.fleet.canAct(on: devbox))
        #expect(h.fleet.submit(.setUpComputer(name: "api", networkMode: .limited), on: devbox) == .hostUnreachable(devbox))
        #expect(remote.currentState.computers.isEmpty)

        // This Mac is fully usable meanwhile.
        #expect(h.fleet.canAct(on: .local))
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: .local, h.localEngine)
        #expect(h.fleet.groups[0].computers.map(\.actionsEnabled) == [true])

        // Contrast: devbox comes back, and its computers are live and actionable beside this Mac's.
        remote.restart()
        try await h.settle(devbox, remote, "devbox back")
        #expect(h.fleet.reachability(of: devbox) == .live)
        #expect(h.fleet.canAct(on: devbox))
        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox, remote)
        let back = try #require(h.fleet.groups.first { $0.host == devbox })
        #expect(back.computers.map(\.qualifiedName) == ["api.devbox"])
        #expect(back.computers.map(\.actionsEnabled) == [true])
        let seen = try #require(h.fleet.lastSeenNs[devbox])
        #expect(try h.registry.load().first?.lastSeenNs == seen, "kept in hosts.json for ravine")

        // Gone again after it was seen: still listed with the computers last seen, actions off,
        // and when it was last seen.
        remote.crash()
        try await h.eventually("devbox offline again") {
            if case .offline = h.fleet.reachability(of: devbox) { return true }
            return false
        }
        let gone = try #require(h.fleet.groups.first { $0.host == devbox })
        guard case .offline(let lastSeen?) = gone.reachability else {
            Issue.record("no last seen: \(gone.reachability)")
            await h.cleanUp()
            return
        }
        #expect(lastSeen >= seen)
        #expect(gone.reachability.badge().hasPrefix("Offline · last seen "))
        #expect(gone.computers.map(\.qualifiedName) == ["api.devbox"])
        #expect(gone.computers.map(\.actionsEnabled) == [false])
        let remoteId = try #require(remote.currentState.computers.first?.id)
        #expect(h.fleet.submit(.start(computer: remoteId), on: devbox) == .hostUnreachable(devbox))
        #expect(h.fleet.canAct(on: .local))
        await h.cleanUp()
    }

    @Test func theOfflineBadgeSaysWhenTheHostWasLastSeen() {
        // 2026-12-10 14:32:05 UTC.
        let ns: Int64 = 1_796_913_125 * 1_000_000_000
        let utc = TimeZone(identifier: "UTC")!
        #expect(HostReachability.offline(lastSeenNs: ns).badge(timeZone: utc) == "Offline · last seen 14:32")
        #expect(HostReachability.offline(lastSeenNs: nil).badge() == "Offline")
        #expect(HostReachability.live.badge() == "Live")
        #expect(HostReachability.connecting.badge() == "Connecting")
    }

    /// The `multi-host-fleet` scenario of `design/fixtures/scenarios.json`, which the HTML
    /// workbench shows as its scenario 12, words each host, badge and command as the app does.
    @Test func theFleetScenarioWordsHostsAsTheAppDoes() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("design/fixtures/scenarios.json")
        let all = try JSONDecoder().decode(FleetScenarios.self, from: Data(contentsOf: url)).scenarios
        let scenario = try #require(all.first { $0.id == "multi-host-fleet" })
        let remote = try #require(scenario.remote)
        let host = HostID.remote(remote.name)

        #expect(HostID.local.displayName == scenario.localName)
        let utc = TimeZone(identifier: "UTC")!
        for r in scenario.reachability ?? [] {
            let reach: HostReachability = switch r.state {
            case "live": .live
            case "connecting": .connecting
            default: .offline(lastSeenNs: r.lastSeenNs)
            }
            #expect(reach.badge(timeZone: utc) == r.badge, "\(r.id)")
        }
        let ssh = try #require(scenario.sshCopy)
        #expect("ssh \(host.qualifiedName(ssh.computer))" == ssh.command)

        // The harness registers `devbox` as `me@devbox`, a Linux host.
        let h = try FleetHarness()
        #expect(h.fleet.remoteHosts.map(\.sshTarget) == [remote.sshTarget])
        #expect(h.fleet.storeGrowCommand(for: host) == scenario.growStore)
        #expect(h.fleet.secretsReadableByHostRoot(host) == (scenario.rootDisclosure != nil))
        #expect(!h.fleet.secretsReadableByHostRoot(.local))
        await h.cleanUp()
    }

    @Test func remoteWorkspaceCopiesAndDisplaysThisMacsSshCommandNeverTheRemoteHosts() async throws {
        let h = try FleetHarness()
        let remote = h.remote()
        h.fleet.start()
        try await h.settle(.local, h.localEngine, "this Mac live")
        try await h.settle(devbox, remote, "devbox live")

        try await h.run(.setUpComputer(name: "api", networkMode: .limited), on: devbox, remote)
        let remoteId = try #require(remote.currentState.computers.first?.id)
        try await h.run(.start(computer: remoteId), on: devbox, remote)

        // The remote Linux host reports its own local fallback command (with a Linux path and no `.devbox`).
        remote.sshInfoByComputer[remoteId] = Wire.decode(SshInfo.self, [
            "ssh_alias": "api",
            "user": "ravine",
            "config_installed": false,
            "ssh_command": #"ssh -F "/home/u/.local/share/ravine/ssh/config" api"#,
        ])
        let remoteStore = h.store(devbox)
        _ = await remoteStore.loadSshInfo(computer: remoteId)
        let row = try #require(remoteStore.projection?.computer(remoteId))

        let presented = SpineSshPresentation.resolve(
            store: remoteStore, computer: row, fleet: h.fleet, host: devbox)
        #expect(presented.alias == "api.devbox")
        #expect(presented.copyCommand == "ssh api.devbox")
        #expect(presented.command == "ssh api.devbox")
        #expect(presented.configText == "installed in ~/.ssh/config")
        #expect(!presented.command.contains("/home/u/"))
        #expect(presented.user == "ravine")
        #expect(h.fleet.sshCommand(FleetComputerRef(host: devbox, computer: remoteId)) == "ssh api.devbox")
        await h.cleanUp()
    }

    @Test func sshCommandReflectsThisMacsIncludeStateViaLibRavineClient() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-sshinc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let dataDir = folder.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let realData = dataDir.path
        let userCfg = folder.appendingPathComponent("ssh_config")

        // 1. No ~/.ssh/config yet: both local and remote fall back to `ssh -F "<this Mac's file>"`.
        let localEngine = FakeEngine()
        let remoteEngine = FakeEngine()
        let registry = HostRegistry(dataDirectory: dataDir.path)
        try registry.add(HostEntry(name: "devbox", sshTarget: "me@devbox"), nowNs: 1)
        let localStore = RavineStore(
            clientFactory: { () throws(RavineError) -> any RavineClientProtocol in try localEngine.connect() },
            followTimeoutMs: 25, reconnectBackoff: FleetHarness.backoff)
        let fleet = FleetStore(
            local: localStore,
            registry: registry,
            transportFactory: { entry in
                FakeRemoteTransport(endpoint: entry.endpoint, engine: remoteEngine, platform: .linux)
            },
            storeFactory: { _, transport in
                RavineStore(
                    clientFactory: { () throws(RavineError) -> any RavineClientProtocol in try transport.open() },
                    followTimeoutMs: 25, reconnectBackoff: FleetHarness.backoff)
            },
            dataDirectory: dataDir.path,
            userSshConfig: userCfg.path,
            sshIncludeReader: {
                (try? readLocalSshIncludeState(dataDirectory: dataDir.path, userSshConfig: userCfg.path))
                    ?? .absent(dataDirectory: dataDir.path)
            },
            hostSshSyncer: { _ in HostSshSyncResult(ok: true) })
        fleet.start()
        defer { Task { await fleet.stopRemoteHosts(); await fleet.local.stop() } }

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while !(fleet.store(for: .local)?.connectionState == .live && fleet.store(for: devbox)?.connectionState == .live) {
            if clock.now > deadline { throw TimedOut(description: "stores live") }
            try await Task.sleep(for: .milliseconds(2))
        }
        _ = fleet.submit(.setUpComputer(name: "api", networkMode: .limited), on: .local)
        _ = fleet.submit(.setUpComputer(name: "api", networkMode: .limited), on: devbox)
        while localEngine.runningOps.isEmpty || remoteEngine.runningOps.isEmpty {
            try await Task.sleep(for: .milliseconds(2))
        }
        localEngine.finishAll()
        remoteEngine.finishAll()
        while fleet.store(for: .local)?.projection?.computers.isEmpty != false
            || fleet.store(for: devbox)?.projection?.computers.isEmpty != false
        {
            try await Task.sleep(for: .milliseconds(2))
        }
        let localId = try #require(localEngine.currentState.computers.first?.id)
        let remoteId = try #require(remoteEngine.currentState.computers.first?.id)
        remoteEngine.sshInfoByComputer[remoteId] = Wire.decode(SshInfo.self, [
            "ssh_alias": "api",
            "user": "ravine",
            "config_installed": true,
            "ssh_command": #"ssh -F "/home/polarzero/.local/share/ravine/ssh/config" api"#,
        ])
        let remoteStore = try #require(fleet.store(for: devbox))
        _ = await remoteStore.loadSshInfo(computer: remoteId)
        let remoteRow = try #require(remoteStore.projection?.computer(remoteId))

        // Absent in this Mac's ~/.ssh/config, even though remote engine says config_installed: true!
        let wantRemoteFallback = #"ssh -F "\#(realData)/ssh/remote.conf" api.devbox"#
        let wantLocalFallback = #"ssh -F "\#(realData)/ssh/config" api"#
        #expect(fleet.sshCommand(FleetComputerRef(host: devbox, computer: remoteId)) == wantRemoteFallback)
        #expect(fleet.sshCommand(FleetComputerRef(host: .local, computer: localId)) == wantLocalFallback)
        let absentPresented = SpineSshPresentation.resolve(
            store: remoteStore, computer: remoteRow, fleet: fleet, host: devbox)
        #expect(absentPresented.alias == "api.devbox")
        #expect(absentPresented.configText == "not installed")
        #expect(absentPresented.command == wantRemoteFallback)
        #expect(absentPresented.copyCommand == wantRemoteFallback)
        #expect(!absentPresented.command.contains("/home/polarzero/"))

        // 2. Install both Include lines at the top of this Mac's ssh_config: bare `ssh api.devbox`.
        let installedText = """
            Include "\(realData)/ssh/config"
            Include "\(realData)/ssh/remote.conf"
            Host prod
              User me
            """
        try Data(installedText.utf8).write(to: userCfg)
        fleet.refreshLocalSshInclude()
        #expect(fleet.sshCommand(FleetComputerRef(host: devbox, computer: remoteId)) == "ssh api.devbox")
        #expect(fleet.sshCommand(FleetComputerRef(host: .local, computer: localId)) == "ssh api")
        let installedPresented = SpineSshPresentation.resolve(
            store: remoteStore, computer: remoteRow, fleet: fleet, host: devbox)
        #expect(installedPresented.configText == "installed in ~/.ssh/config")
        #expect(installedPresented.command == "ssh api.devbox")
        #expect(installedPresented.copyCommand == "ssh api.devbox")

        // 3. Remote Include misplaced inside a Host block: falls back to -F and says misplaced.
        let misplacedText = """
            Include "\(realData)/ssh/config"
            Host prod
              Include "\(realData)/ssh/remote.conf"
            """
        try Data(misplacedText.utf8).write(to: userCfg)
        fleet.refreshLocalSshInclude()
        #expect(fleet.sshCommand(FleetComputerRef(host: devbox, computer: remoteId)) == wantRemoteFallback)
        let misplacedPresented = SpineSshPresentation.resolve(
            store: remoteStore, computer: remoteRow, fleet: fleet, host: devbox)
        #expect(misplacedPresented.configText == "misplaced in ~/.ssh/config")
        #expect(misplacedPresented.command == wantRemoteFallback)
    }

    @Test func removingAHostDropsItsBlocksFromRemoteConf() async throws {
        let h = try FleetHarness()
        let sshDir = h.folder.appendingPathComponent("ssh")
        let keptDir = sshDir.appendingPathComponent("remote/devbox")
        try FileManager.default.createDirectory(at: keptDir, withIntermediateDirectories: true)
        let remoteConf = sshDir.appendingPathComponent("remote.conf")
        try Data("ravine-ssh-entries 1\n3 api ravine AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n".utf8)
            .write(to: keptDir.appendingPathComponent("entries"))
        try Data("# Written by Ravine.\n\nHost api.devbox\n  User ravine\n".utf8).write(to: remoteConf)

        try await h.fleet.removeHost("devbox")

        let after = try String(contentsOf: remoteConf, encoding: .utf8)
        #expect(!after.contains("Host api.devbox"))
        #expect(!FileManager.default.fileExists(atPath: keptDir.path))
        await h.cleanUp()
    }

    @Test func nativeRelayTransportLearnsRemoteMacPlatformWhenLive() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-plat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A fake ssh script that answers `Darwin arm64` for `uname -sm`.
        let fakeSsh = folder.appendingPathComponent("fake-ssh")
        try Data("#!/bin/sh\necho 'Darwin arm64'\n".utf8).write(to: fakeSsh)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeSsh.path)

        let fakeEngine = FakeEngine()
        let transport = SSHRelayTransport(
            endpoint: SSHEndpoint(sshTarget: "me@mini"),
            relayDirectory: folder.appendingPathComponent("r/mini").path,
            native: { _ throws(RavineError) -> any RavineClientProtocol in try fakeEngine.connect() },
            sshPath: fakeSsh.path)
        _ = try transport.open()
        #expect(transport.remotePlatform == RemotePlatform.mac)
    }

    @Test func sshTargetValidationMatchesEngineHostsRuleWithoutColons() {
        #expect(SSHEndpoint.validTarget("devbox"))
        #expect(SSHEndpoint.validTarget("me@devbox.tail1234.ts.net"))
        #expect(!SSHEndpoint.validTarget("fe80::1"))
        #expect(!SSHEndpoint.validTarget("devbox:22"))
        #expect(!SSHEndpoint.validTarget("ssh://me@host:22"))
        #expect(!SSHEndpoint.validTarget(".hidden"))
        #expect(!SSHEndpoint.validTarget("me@.hidden"))
        #expect(!SSHEndpoint.validTarget("a@b@c"))
        #expect(!SSHEndpoint.validTarget("me@"))
        #expect(!SSHEndpoint.validTarget("@host"))
    }

    @Test func fleetAutoSyncsOnLiveAndComputerChangeAndSurfacesAliasCollision() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-autosync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let registry = HostRegistry(dataDirectory: folder.path)
        try registry.add(HostEntry(name: "devbox", sshTarget: "me@devbox", remoteRavinePath: "/home/u/.local/bin/ravine"), nowNs: 1)
        let loaded = try registry.load()
        #expect(loaded.first?.remoteRavinePath == "/home/u/.local/bin/ravine")

        let localEngine = FakeEngine()
        let remoteEngine = FakeEngine()
        final class SyncCounter: @unchecked Sendable {
            private let lock = NSLock()
            var calls: [String] = []
            var nextResult = HostSshSyncResult(ok: true, computers: 1, pinned: 1, entries: 1)
            func record(_ host: String) -> HostSshSyncResult {
                lock.withLock {
                    calls.append(host)
                    return nextResult
                }
            }
            func setResult(_ r: HostSshSyncResult) { lock.withLock { nextResult = r } }
            var count: Int { lock.withLock { calls.count } }
        }
        let counter = SyncCounter()
        let fleet = FleetStore(
            local: RavineStore(clientFactory: { () throws(RavineError) -> any RavineClientProtocol in try localEngine.connect() }),
            registry: registry,
            transportFactory: { entry in FakeRemoteTransport(endpoint: entry.endpoint, engine: remoteEngine, platform: .linux) },
            storeFactory: { _, transport in
                RavineStore(clientFactory: { () throws(RavineError) -> any RavineClientProtocol in try transport.open() })
            },
            hostSshSyncer: { host in counter.record(host) },
            hostSshDropper: { _ in HostSshDropResult(ok: true, entries: 0) })
        fleet.start()
        defer { Task { @MainActor in await fleet.stopRemoteHosts(); await fleet.local.stop() } }

        // Wait until devbox is live and initial SSH sync runs.
        let deadline1 = ContinuousClock.now + .seconds(5)
        while (!fleet.reachability(of: devbox).isLive || counter.count < 1), ContinuousClock.now < deadline1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(counter.count >= 1)
        #expect(fleet.sshSyncErrors[devbox] == nil)

        // When a computer is added on devbox, sync triggers again and surfaces AliasCollision.
        let before = counter.count
        counter.setResult(HostSshSyncResult(
            ok: false, error: "alias_collision",
            message: "A Host line of your SSH settings names one of these computers: the entries were not written."))
        _ = fleet.submit(.setUpComputer(name: "api", networkMode: .limited), on: devbox)
        let deadline2 = ContinuousClock.now + .seconds(5)
        while (counter.count <= before || fleet.sshSyncErrors[devbox] == nil), ContinuousClock.now < deadline2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(counter.count > before)
        #expect(fleet.sshSyncErrors[devbox]?.contains("Host line") == true)
    }

    @Test func hostRegistryFileLockSerializesConcurrentWriters() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ravine-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<12 {
                group.addTask {
                    try registry.add(HostEntry(name: "host-\(i)", sshTarget: "me@host-\(i)"), nowNs: Int64(i + 1))
                }
            }
            try await group.waitForAll()
        }
        let entries = try registry.load()
        #expect(entries.count == 12)
    }

    struct FleetScenarios: Decodable {
        struct Scenario: Decodable {
            struct Remote: Decodable {
                let name: String
                let sshTarget: String
            }
            struct Reach: Decodable {
                let id: String
                let state: String
                let lastSeenNs: Int64?
                let badge: String
            }
            struct SSHCopy: Decodable {
                let computer: String
                let command: String
            }
            let id: String
            let localName: String?
            let remote: Remote?
            let reachability: [Reach]?
            let sshCopy: SSHCopy?
            let growStore: String?
            let rootDisclosure: String?
        }
        let scenarios: [Scenario]
    }
}
