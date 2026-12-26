import Foundation
import Observation
import RavineTestSupport
import Testing

@testable import RavineAppCore
@testable import RavineClient

/// What the views are given by one presenter for every host, from a bridge that is told by the library alone:
/// with no engine where none is needed, and against engine programs on their own sockets where one is.
@Suite(.timeLimit(.minutes(2))) @MainActor struct PresenterBridgeTests {
    // -----------------------------------------------------------------------------------------
    // The words of the library
    // -----------------------------------------------------------------------------------------

    /// One action of each kind there is, and a rule and a setup of each shape.
    static func everyAction() -> [UserAction] {
        let print = String(repeating: "ab", count: 32)
        let copyIn = ImportSpec(source: "/Users/me/app", dest: "work/app", includeIgnored: true, includeEnv: false, httpsRemotes: true)
        return [
            .setUpComputer(name: "web", networkMode: .limited), .setUpComputerWithCopyIn(name: "web", networkMode: .open, copyIn: copyIn),
            .importFiles(computer: 3, spec: copyIn), .start(computer: 3), .stop(computer: 3), .pause(computer: 3), .resume(computer: 3),
            .drop(computer: .max), .setNetworkMode(computer: 3, mode: .closed), .allowHost(computer: 3, host: "pypi.org"),
            .revokeHost(computer: 3, host: "pypi.org"), .readHost(computer: 3, host: "pypi.org"), .unreadHost(computer: 3, host: "pypi.org"),
            .addSecret(name: "KEY", allowedHosts: ["a.dev", "b.dev"], value: SecretBytes(copying: [1, 2, 3])),
            .attachSecret(secret: 5, computer: 3, envVar: "TOKEN"), .detachSecret(secret: 5, computer: 3), .deleteSecret(secret: 5),
            .createCheckpoint(computer: 3), .createCheckpoint(computer: 3, name: #"before "it" \ é"#),
            .restoreCheckpoint(computer: 3, checkpoint: 8), .fork(computer: 3, checkpoint: 8, name: "try"), .approveLink(link: 6), .denyLink(link: 6),
            .openPort(computer: 3, guestPort: 3000, kind: .forward), .openPort(computer: 3, guestPort: 0, kind: .preview), .closePort(port: 9),
            .grantPorts(computer: 3, first: 3000, last: 3010), .revokePorts(computer: 3, first: 3000, last: 3010),
            .setAskUnlisted(computer: 3, on: true), .answerAsk(computer: 3, fingerprint: print, line: 2, action: .allowAndAdd, revision: 4),
            .dismissAsk(computer: 3, fingerprint: print, line: 2), .installExtension(computer: 3, id: "ollama", shownDigest: print),
            .enableExtension(computer: 3, id: "ollama", shownDigest: print), .disableExtension(computer: 3, id: "ollama"),
            .removeExtension(id: "ollama"), .grantService(computer: 3, port: 11434, name: "ollama"), .revokeService(computer: 3, port: 11434),
            .addServiceRule(computer: 3, rule: Rule(
                id: "no-cloud", action: .deny, host: "", method: "POST", path: "/api", reason: "No cloud.", service: 11434,
                field: FieldMatch(key: "model", op: .suffix, values: ["-cloud", ":cloud"]))),
            .addServiceRule(computer: 3, rule: Rule(id: "tools", action: .hold, host: "api.dev", tool: .versionedPrefix("web_"), extension: "x")),
            .removeServiceRule(computer: 3, id: "no-cloud"),
        ]
    }

    /// Every action the app has is a call the library reads whole, and comes back from it as the same action: what
    /// it acts on, what it is and what is shown of it while it is under way.
    @Test func everyActionIsACallTheLibraryReads() async throws {
        #expect(Set(Self.everyAction().map(\.kind)) == Set(UserAction.Kind.allCases), "a kind of action has no call here")
        // It has no engine: a call it reads is refused as unreachable, and one it does not as no call at all.
        let p = try PresenterHandle.open(hosts: [.server(name: "far", SSHEndpoint(sshTarget: "-refused"))])
        for action in Self.everyAction() {
            let call = action.engineCall
            do {
                _ = try p.act(history: String(repeating: "0", count: 32), "call", call, secret: action.secretValue)
                Issue.record("\(action.kind) was taken by no engine")
            } catch { #expect(error.code == .engineUnreachable, "\(action.kind): \(call)") }
            let back = try #require(UserAction(engineCall: call), "\(action.kind)")
            #expect(back.kind == action.kind && back.key == action.key && back.ghostIntent == action.ghostIntent)
            #expect(back.engineCall == call)
        }
        // The library does refuse what is none.
        #expect(throws: RavineError.failed(.invalidArgument, message: "invalid_argument")) {
            try p.act("call", .of("computers", .of("start", .members(["computer": .uint(1), "later": .bool(true)]))))
        }
        #expect(UserAction(engineCall: .of("computers", .of("later", .members([:])))) == nil)
        #expect(UserAction(engineCall: .null) == nil)
        try await p.close()
    }

    /// The ends and the phases the library says, as the views look them up.
    @Test func actionsAreShownAsTheStoreShowsThem() throws {
        func action(_ id: UInt64, _ of: UserAction, _ rest: [String: JSONValue]) -> JSONValue {
            .members(["id": .uint(id), "call": of.engineCall].merging(rest) { $1 })
        }
        func ended(_ how: String, _ code: Int64 = 0, isPast: Bool = false) -> [String: JSONValue] {
            ["phase": .string("sending"), "end": .string(how), "code": .int(code), "is_past": .bool(isPast)]
        }
        let accepted = JSONValue.of("computer", .members(["op": .uint(70), "computer": .uint(9)]))
        let said = PresenterActions(.members([
            "ended": .array([
                action(1, .start(computer: 1), ended("refused", 16)), action(2, .stop(computer: 1), ended("done")),
                action(3, .deleteSecret(secret: 4), ended("failed", 34, isPast: true)), action(4, .denyLink(link: 2), ended("unknown")),
                action(5, .setUpComputer(name: "b", networkMode: .open), ended("done").merging(["phase": .string("accepted"), "accepted": accepted]) { $1 }),
            ]),
            "under_way": .array([
                action(6, .pause(computer: 2), ["phase": .string("sending")]),
                action(7, .setUpComputer(name: "a", networkMode: .limited), ["phase": .string("accepted"), "op": .uint(70), "accepted": accepted]),
                action(8, .closePort(port: 5), ["phase": .string("accepted"), "op": .null, "accepted": .of("unchanged"), "guest_port": .uint(3000)]),
                action(9, .removeServiceRule(computer: 2, id: "r"), ["phase": .string("unknown_outcome"), "host": .string("pypi.org")]),
            ]),
        ]))
        let states = ActionStates(said)
        #expect(states.underWay.map(\.id.value) == [6, 7, 8, 9])
        #expect(states[.computer(2)]?.phase == .sending)
        #expect(states[.newComputer(name: "a")]?.waitingOp == 70)
        #expect(states[.port(5)]?.intent == .closePort(guestPort: 3000))
        #expect(states[.serviceRule(computer: 2, id: "r")]?.isUnknown == true)
        #expect(states[.serviceRule(computer: 2, id: "r")]?.intent == .removeServiceRule(id: "r", host: "pypi.org"))
        // The last end on a computer, not the one before it; and one that is past, by its number alone.
        #expect(states.lastEnd(.computer(1))?.id == ActionID(value: 2))
        #expect(states.lastEnd(.secret(4)) == nil)
        guard case .ended(let past)? = states[ActionID(value: 3)] else { throw E2EFailure("the end is not known") }
        #expect(past.end == .failed(.driverFailed))
        guard case .ended(let refused)? = states[ActionID(value: 1)] else { throw E2EFailure("the end is not known") }
        #expect(refused.end == .refused(.failed(.invalidState, message: "invalid_state")))
        #expect(states.lastEnd(.link(2))?.end == .unknown)
        guard case .done(let done)? = states.lastEnd(.newComputer(name: "b"))?.end else { throw E2EFailure("it is not done") }
        #expect(done == RavineAcceptedResult(op: 70, computer: 9))
    }

    @Test func aHostIsSaidToStandAsAStoreIs() throws {
        func host(_ rest: String) throws -> PresenterHost {
            try RavineJSON.decodeText(PresenterHost.self, from: Data(#"{"index":0,"is_followed":true,\#(rest)}"#.utf8))
        }
        #expect(try host(#""phase":"connecting","reason":"none","code":0"#).connectionState == .disconnected(lastError: nil))
        #expect(try host(#""phase":"disconnected","reason":"none","code":2"#).connectionState
            == .disconnected(lastError: .failed(.versionUnsupported, message: "version_unsupported")))
        #expect(try host(#""phase":"live","reason":"none","code":0"#).connectionState == .live)
        for (word, reason) in [
            ("reconnected", ResyncReason.reconnected), ("outcome_unknown", .outcomeUnknown), ("history_changed", .historyMismatch),
            ("session_evicted", .sessionEvicted),
        ] { #expect(try host(#""phase":"resyncing","reason":"\#(word)","code":0"#).connectionState == .resyncing(reason: reason)) }

        let shown = try host(#"""
            "phase":"live","reason":"none","code":0,"recorder_state":"running","recorder_lag":3,"history":"h","secrets":2,"computers":[
            {"id":1,"name":"a","state":"paused","network_mode":"limited","pause_cause":"disk_full","waiting_links":2,"refused":4,"has_gap":true,
             "record_code":0,"check":{"is_unchecked":false,"bad_seq":7,"checked_lines":9}},
            {"id":2,"name":"b","state":"running","network_mode":"open","waiting_links":0,"check":{"is_unchecked":true,"failure":"record_behind"}}]
            """#)
        let summary = shown.summary
        #expect(summary.totalWaitingLinks == 2 && summary.secretCount == 2 && summary.recorderLag == 3)
        #expect(summary.computers.map(\.hasVerifyFailure) == [true, false])
        #expect(summary.computers.first?.recentRefusedCount == 4 && summary.computers.first?.pauseCause == .diskFull)
        #expect(VerifyPin(try #require(shown.computers?[0].check)) == VerifyPin(seq: 7, message: "Failed at seq 7", checkedLines: 9))
        #expect(VerifyPin(try #require(shown.computers?[1].check))
            == VerifyPin(seq: nil, message: RavineErrorCode.recordBehind.userMessage, checkedLines: nil, couldNotCheck: true))
    }

    // -----------------------------------------------------------------------------------------
    // What moves on
    // -----------------------------------------------------------------------------------------

    /// A bridge that follows nothing it can reach, whose every read is listed.
    @MainActor private struct Alone {
        let bridge: PresenterBridge
        let reads = Reads()

        final class Reads { var all: [PresenterTopics] = [] }

        init() throws {
            bridge = try PresenterBridge(hosts: [(.local, .local(dataDirectory: "/nonexistent/ravine-bridge"))])
            bridge.readObserver = { [reads] in reads.all.append($0) }
        }
    }

    /// Only what moved on is read again: a view shown reads no fleet, and a host followed no record.
    @Test func onlyWhatMovedOnIsReadAgain() async throws {
        let alone = try Alone()
        let bridge = alone.bridge, reads = alone.reads
        try await waitUntil("the host is shown out of reach") { bridge.host(.local)?.phase == .disconnected }
        // It tries again by and by, and says each time how it went.
        #expect(Set(reads.all) == [.fleet])

        reads.all = []
        let before = bridge.recordVersion, content = bridge.recordContentVersion
        try bridge.show(PresenterView(computer: 1, lens: .network))
        try await waitUntil("the view moved the record on") { bridge.recordVersion > before }
        // By one, which is what a view shown counts for: nothing any record holds is another.
        #expect(bridge.recordVersion == before + 1 && bridge.recordContentVersion == content)
        #expect(reads.all.filter { $0 != .fleet } == [.record])
        #expect(bridge.view.computer == 1 && bridge.shownHost == .local)

        // The same view again is nothing new.
        reads.all = []
        try bridge.show(PresenterView(computer: 1, lens: .network))
        try await Task.sleep(for: .milliseconds(60))
        #expect(reads.all.allSatisfy { $0 == .fleet })

        // A job moves on what is under way, and nothing that is listed.
        reads.all = []
        let hosts = try await bridge.local("hosts_read", ["data_dir": .string("/nonexistent/ravine-bridge")], as: HostsList.self)
        #expect(hosts.hosts.isEmpty && hosts.whole)
        #expect(!reads.all.isEmpty && reads.all.allSatisfy { $0 == .actions || $0 == .fleet })
        #expect(bridge.readError == nil)
        try await bridge.close()
    }

    /// A view that read something is drawn again when that moved on, and not when something else did.
    @Test func aViewIsToldOfWhatItReadAlone() async throws {
        let bridge = try Alone().bridge
        try await waitUntil("the host is shown") { !bridge.fleet.hosts.isEmpty }
        func watched(_ read: () -> Void) -> () -> Bool {
            final class Told: @unchecked Sendable { var isTold = false }
            let told = Told()
            withObservationTracking(read) { told.isTold = true }
            return { told.isTold }
        }
        let ofRecord = watched { _ = try? bridge.feedMeta(computer: 1) }
        let ofHistory = watched { _ = try? bridge.historyRows(count: 5) }
        let ofAnswers = watched { _ = try? bridge.kept(.secrets) }
        let ofActions = watched { _ = bridge.actions[ActionKey.computer(1)] }
        // A line looked at is another view, and no other answer to any of these but the record's.
        try bridge.show(PresenterView(computer: 1, selected: 7))
        try await waitUntil("the view that read the record is told") { ofRecord() }
        #expect(!ofHistory() && !ofAnswers() && !ofActions())
        try await bridge.close()
    }

    @Test func aHostIsFollowedReachedOtherwiseAndLetGoOf() async throws {
        let bridge = try Alone().bridge
        let devbox = HostID.remote("devbox")
        try bridge.follow(devbox, .server(name: "devbox", SSHEndpoint(sshTarget: "-refused")))
        try await waitUntil("it is followed") { bridge.host(devbox)?.isFollowed == true }
        #expect(bridge.hosts == [.local, devbox] && bridge.host(devbox)?.name == "devbox")
        try bridge.show(PresenterView(computer: 4), on: devbox)
        #expect(bridge.shownHost == devbox)

        // Reached so already, nothing is done; reached otherwise, it is another connection, which shows on.
        let number = bridge.view.host
        try bridge.follow(devbox, .server(name: "devbox", SSHEndpoint(sshTarget: "-refused")))
        #expect(bridge.view.host == number)
        try bridge.follow(devbox, .server(name: "devbox", SSHEndpoint(sshTarget: "-refused", remoteRavinePath: "/opt/ravine")))
        #expect(bridge.view.host != number && bridge.view.computer == 4 && bridge.shownHost == devbox)
        try await waitUntil("the one before is let go of") { bridge.fleet.hosts.first { $0.index == number }?.isFollowed == false }

        try bridge.unfollow(devbox)
        #expect(bridge.hosts == [.local] && bridge.shownHost == .local && bridge.view.computer == nil)
        #expect(bridge.host(devbox) == nil)
        #expect(throws: RavineError.failed(.invalidArgument, message: "devbox is not followed")) { try bridge.show(PresenterView(), on: devbox) }
        try await bridge.close()
    }

    /// With no state shown there is no history to hold an action to: none is sent, and its secret is zeros.
    @Test func nothingIsAskedOfAStateNobodySaw() async throws {
        let bridge = try Alone().bridge
        let secret = SecretBytes(copying: Array("TOPSECRET_ALPHA_9999".utf8))
        #expect(try bridge.act(.addSecret(name: "KEY", allowedHosts: ["a.dev"], value: secret)) == .notStarted(.notConnected))
        #expect(secret.isWiped && secret.withUnsafeBytes { $0.allSatisfy { $0 == 0 } })
        #expect(try bridge.act(inOrder: [.start(computer: 1)]) == .notStarted(.notConnected))
        #expect(try bridge.preview(computer: 1, guestPort: 80) == .notStarted(.notConnected))
        await #expect(throws: RavineError.failed(.engineUnreachable, message: "preview_key")) { try await bridge.previewKey(port: 1) }
        // A step of a sequence hands over no value, and loses it all the same.
        let step = SecretBytes(copying: [1, 2, 3])
        #expect(throws: RavineError.self) { try bridge.act(inOrder: [.addSecret(name: "KEY", allowedHosts: ["a.dev"], value: step)]) }
        #expect(step.isWiped)
        try await bridge.close()
        let late = SecretBytes(copying: [1, 2, 3])
        #expect(try bridge.act(.addSecret(name: "KEY", allowedHosts: ["a.dev"], value: late), history: String(repeating: "0", count: 32)) == .notStarted(.notConnected))
        #expect(late.isWiped)
    }

    /// Whoever waits for a job is told as the bridge closes, before the job ends, and nobody waits after.
    @Test func aCloseAnswersWhoeverWaitsForAJob() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-bridge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // The job lasts until `goOn` is there: this stands in for `ssh`.
        let ssh = folder.appendingPathComponent("ssh"), goOn = folder.appendingPathComponent("go-on")
        try Data("#!/bin/sh\nwhile [ ! -e '\(goOn.path)' ]; do sleep 0.02; done\nexit 255\n".utf8).write(to: ssh)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
        defer { try? Data().write(to: goOn) }

        let bridge = try Alone().bridge
        var said: RavineError??
        let waits = Task {
            do {
                _ = try await bridge.local(
                    "server_check", ["ssh_target": .string("devbox"), "local_version": .string("1"), "ssh_path": .string(ssh.path)], as: PresenterNoAnswer.self)
                said = .some(nil)
            } catch { said = error as? RavineError }
        }
        try await waitUntil("the job is under way") { bridge.activity.jobs.contains { $0.state == .underWay } }
        #expect(said == nil)
        let closes = Task { try await bridge.close() }
        try await waitUntil("whoever waits is told") { said != nil }
        #expect(said == .some(.failed(.handleClosed, message: "the presenter is closed")))
        #expect(bridge.isClosed)
        try Data().write(to: goOn)
        await waits.value
        try await closes.value
        await #expect(throws: RavineError.failed(.handleClosed, message: "the presenter is closed")) {
            try await bridge.local("hosts_read", [:], as: PresenterNoAnswer.self)
        }
    }

    /// A job asked for as a close begins is refused: nothing would ever say that it ended. The close holds the main
    /// actor until it waits, and what is asked for has it right after.
    @Test func aJobAskedForAsTheBridgeClosesIsRefused() async throws {
        for round in 0..<40 {
            let bridge = try Alone().bridge
            var said: RavineError??
            var wasOpen: Bool?
            // Whatever of the close leaves the main actor comes late, behind all else.
            let closes = Task(priority: .background) { try await bridge.close() }
            Task {
                wasOpen = !bridge.handle.isClosed
                do {
                    _ = try await bridge.local("hosts_read", ["data_dir": .string("/nonexistent/ravine-bridge")], as: HostsList.self)
                    said = .some(nil)
                } catch { said = error as? RavineError }
            }
            try await waitUntil("round \(round) is answered", timeout: .seconds(3)) { said != nil }
            #expect(said == .some(.failed(.handleClosed, message: "the presenter is closed")))
            #expect(wasOpen == false, "the presenter still took jobs once its close began")
            try await closes.value
        }
    }

    /// Nothing is done by a bridge that closed, and each function says so: also one that would have nothing to do.
    @Test func aClosedBridgeRefusesWhateverItIsAsked() async throws {
        let bridge = try Alone().bridge
        let config = PresenterHostConfig.local(dataDirectory: "/nonexistent/ravine-bridge")
        try await bridge.close()
        let calls: [(String, () throws -> Void)] = [
            ("show", { try bridge.show(bridge.view) }), ("follow", { try bridge.follow(.local, config) }),
            ("unfollow", { try bridge.unfollow(.remote("nobody")) }), ("readOlder", { try bridge.readOlder(lines: 1) }),
            ("readAgain", { try bridge.readAgain() }), ("reconnect", { try bridge.reconnect() }),
            ("dismissImport", { try bridge.dismissImport(computer: 1) }),
        ]
        for (name, call) in calls {
            #expect(throws: RavineError.failed(.handleClosed, message: "the presenter is closed"), "\(name)") { try call() }
        }
        #expect(bridge.hosts == [.local])
    }

    /// A host listed twice is followed once, by the first way it is reached: nobody could let go of the other.
    @Test func aHostListedTwiceIsFollowedOnce() async throws {
        let devbox = HostID.remote("devbox")
        let bridge = try PresenterBridge(hosts: [
            (.local, .local(dataDirectory: "/nonexistent/ravine-bridge")), (.local, .local(dataDirectory: "/nonexistent/ravine-bridge-2")),
            (devbox, .server(name: "devbox", SSHEndpoint(sshTarget: "-refused"))),
        ])
        #expect(try bridge.handle.fleet().hosts.map(\.name) == [nil, "devbox"])
        try bridge.show(PresenterView(), on: devbox)
        #expect(bridge.view.host == 1 && bridge.shownHost == devbox)
        try await bridge.close()
    }

    /// A host that cannot be let go of is followed still, and can be let go of again.
    @Test func aHostNotLetGoOfIsFollowedStill() async throws {
        let bridge = try Alone().bridge
        // The presenter goes without the bridge: every call of it fails from here on.
        try await bridge.handle.close(quitMode: .detach, timeoutMs: 0)
        #expect(throws: RavineError.failed(.handleClosed, message: "the presenter is closed")) { try bridge.unfollow(.local) }
        #expect(bridge.hosts == [.local] && bridge.shownHost == .local)
        try await bridge.close()
    }

    /// A host reached otherwise that cannot be shown there is followed as before, by one connection alone.
    @Test func aHostThatCannotBeShownAnewIsFollowedAsBefore() async throws {
        let bridge = try Alone().bridge
        let devbox = HostID.remote("devbox")
        let otherwise = PresenterHostConfig.server(name: "devbox", SSHEndpoint(sshTarget: "-refused", remoteRavinePath: "/opt/ravine"))
        try bridge.follow(devbox, .server(name: "devbox", SSHEndpoint(sshTarget: "-refused")))
        try bridge.show(PresenterView(computer: 4), on: devbox)
        let number = bridge.view.host
        let failure = RavineError.failed(.invalidInput, message: "not shown")
        bridge.beforeShow = { () throws(RavineError) in throw failure }
        #expect(throws: failure) { try bridge.follow(devbox, otherwise) }
        #expect(try bridge.handle.fleet().hosts.filter(\.isFollowed).map(\.index) == [0, number])
        #expect(bridge.shownHost == devbox && bridge.view.host == number)

        // Asked for again, it is reached so.
        bridge.beforeShow = nil
        try bridge.follow(devbox, otherwise)
        #expect(bridge.shownHost == devbox && bridge.view.host != number && bridge.view.computer == 4)
        #expect(try bridge.handle.fleet().hosts.filter(\.isFollowed).map(\.index) == [0, bridge.view.host])
        try await bridge.close()
    }

    /// Why one thing could not be read stands until that one is read, whatever else is read meanwhile.
    @Test func aReadThatFailedIsSaidUntilItIsReadAgain() async throws {
        let far = HostID.remote("far")
        let bridge = try PresenterBridge(hosts: [
            (far, .server(name: String(repeating: "n", count: 100_000), SSHEndpoint(sshTarget: "-refused"))),
        ])
        var saidAt: [PresenterTopics: Int32?] = [:]
        bridge.readObserver = { [unowned bridge] topic in if saidAt[topic] == nil { saidAt[topic] = .some(bridge.readError?.code?.rawCode) } }
        // The fleet alone is longer than that, and moved on together with the jobs.
        let live = try #require(bridge.handle as? PresenterHandle)
        live.bufferMax = 70_000
        _ = try bridge.handle.act("local", .members(["op": .string("hosts_read"), "args": .members(["data_dir": .string("/nonexistent/ravine-bridge")])]))
        try await waitUntil("both are read") { saidAt[.fleet] != nil && saidAt[.actions] != nil }
        #expect(saidAt[.fleet] == .some(1012) && saidAt[.actions] == .some(1012))
        #expect(bridge.fleet.hosts.isEmpty)

        live.bufferMax = PresenterHandle.bufferMax
        try bridge.reconnect()
        try await waitUntil("the fleet is read") { !bridge.fleet.hosts.isEmpty }
        #expect(bridge.readError == nil)
        try await bridge.close()
    }

    // -----------------------------------------------------------------------------------------
    // The fleet's
    // -----------------------------------------------------------------------------------------

    /// The fleet keeps its presenter bridge in step with registered servers, reopens it via
    /// `bridgeFactory` after a failed stop-all quit, and closes it on quit.
    @Test func theFleetKeepsItsPresenterInStep() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-bridge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = HostRegistry(dataDirectory: folder.path)
        try registry.add(HostEntry(name: "devbox", sshTarget: "me@devbox.invalid"), nowNs: 1)
        var made: [[String]] = []
        let first = try PresenterBridge(hosts: [(.local, .local(dataDirectory: folder.path))])
        let fleet = FleetStore(
            bridge: first, registry: registry, cliLinkReader: FleetHarness.noCliLink,
            bridgeFactory: { servers throws(RavineError) in
                made.append(servers.map(\.name))
                return try PresenterBridge(
                    hosts: [(.local, .local(dataDirectory: folder.path))] + servers.map { ($0.id, .server(name: $0.name, SSHEndpoint(sshTarget: "-refused"))) })
            })
        #expect(made.isEmpty)
        #expect(fleet.bridge === first && fleet.bridge.hosts == [.local, .remote("devbox")])

        try await fleet.removeHost("devbox")
        #expect(fleet.bridge.hosts == [.local])
        #expect(fleet.presenterErrors.isEmpty)

        // A quit that could not stop the computers closed it, and the person stays: the fleet reopens another.
        #expect(await fleet.bridge.close(carryingOut: .stopComputersAndQuit, within: .milliseconds(50)) == .failed(UserText.notConnected))
        #expect(fleet.bridge.isClosed)
        try fleet.reopenBridge()
        let another = fleet.bridge
        #expect(another !== first && !another.isClosed && another.hosts == [.local])
        #expect(made == [[]])

        await QuitWork.leaveEngine(fleet: fleet)
        #expect(another.isClosed)

        // A fleet made with no bridgeFactory leaves a closed bridge closed on reopenBridge.
        let bare = try PresenterBridge(hosts: [(.local, .local(dataDirectory: folder.path))])
        let without = FleetStore(bridge: bare, registry: nil, cliLinkReader: FleetHarness.noCliLink)
        try await bare.close()
        try without.reopenBridge()
        #expect(without.bridge === bare && without.bridge.isClosed)
    }

    /// A presenter that is closed follows nobody, which is nothing to say of a server: the one reopened in its
    /// place follows it, and what was said of the one before goes with that one.
    @Test func theFleetSaysNothingOfAPresenterThatIsClosed() async throws {
        let first = try PresenterBridge(hosts: [(.local, .local(dataDirectory: "/nonexistent/ravine-bridge"))])
        let fleet = FleetStore(
            bridge: first, registry: nil, cliLinkReader: FleetHarness.noCliLink,
            bridgeFactory: { servers throws(RavineError) in
                try PresenterBridge(
                    hosts: [(.local, .local(dataDirectory: "/nonexistent/ravine-bridge"))]
                        + servers.map { ($0.id, .server(name: $0.name, SSHEndpoint(sshTarget: "-refused"))) })
            })
        try await first.close()
        try await fleet.addHost(HostEntry(name: "devbox", sshTarget: "me@devbox.invalid"))
        #expect(fleet.presenterErrors.isEmpty)
        try fleet.reopenBridge()
        let second = fleet.bridge
        #expect(second !== first && second.hosts == [.local, .remote("devbox")])

        // One that fails while it is open is said, until another takes its place.
        try await second.handle.close(quitMode: .detach, timeoutMs: 0)
        try await fleet.addHost(HostEntry(name: "far", sshTarget: "me@far.invalid"))
        #expect(fleet.presenterErrors.keys.sorted() == [.remote("far")])
        try await second.close()
        try fleet.reopenBridge()
        let third = fleet.bridge
        #expect(third.hosts == [.local, .remote("devbox"), .remote("far")])
        #expect(fleet.presenterErrors.isEmpty)
        await QuitWork.leaveEngine(fleet: fleet)
    }

    // -----------------------------------------------------------------------------------------
    // Quitting
    // -----------------------------------------------------------------------------------------

    /// What a quit does through a presenter follows `QuitPlan.decide`: computers that may run are stopped or
    /// said not to be, and an engine known to be idle is waited for by nobody.
    @Test func aQuitOutOfReachEndsAsTheStoresDoes() async throws {
        func projection(_ states: [ComputerState]) throws -> RavineProjection {
            try RavineJSON.decoder().decode(RavineProjection.self, from: PresenterTestWire.projection(
                history: PresenterTestWire.historyHex(1), seq: 1,
                computers: states.enumerated().map {
                    PresenterTestWire.computerRow(id: UInt64($0.offset + 1), name: "c\($0.offset)", state: $0.element, networkMode: .limited)
                }).json())
        }
        let cases: [(QuitPlan, PresenterQuitMode?)] = [
            (.decide(isLive: false, projection: nil, savedBehavior: .stopComputers), .stopAll),
            (try .decide(isLive: false, projection: projection([.running]), savedBehavior: .stopComputers), .stopAll),
            (try .decide(isLive: false, projection: projection([.stopped]), savedBehavior: .stopComputers), .stopIdle),
            (try .decide(isLive: false, projection: projection([.running]), savedBehavior: .keepRunning), .stopIdle),
            (try .decide(isLive: true, projection: projection([.running]), savedBehavior: .keepRunning), .detach),
            (try .decide(isLive: true, projection: projection([.stopped]), savedBehavior: .ask), .stopIdle),
            (try .decide(isLive: true, projection: projection([.running]), savedBehavior: .stopComputers), .stopAll),
            (try .decide(isLive: true, projection: projection([.running]), savedBehavior: .ask), nil),
        ]
        for (plan, mode) in cases { #expect(plan.presenterQuitMode == mode, "\(plan)") }

        // Waits for an engine that is away, for as long as given, and says it could not be reached.
        let limit = Duration.milliseconds(200)
        let began = ContinuousClock.now
        let ofBridge = try await Alone().bridge.close(carryingOut: .stopComputersAndQuit, within: limit)
        #expect(ContinuousClock.now - began >= .milliseconds(190))
        #expect(ofBridge == .failed(UserText.notConnected))

        // One known to be idle, or left running, is waited for by neither.
        for plan in [QuitPlan.quitUnconnected, .keepRunningAndQuit] {
            #expect(try await Alone().bridge.close(carryingOut: plan, within: .seconds(60)) == .allStopped)
        }
        let kept = try Alone().bridge, running = try projection([.running])
        #expect(await kept.close(carryingOut: .prompt(ActiveComputersSummary(projection: running)), within: .seconds(1)) == .cancelled)
        #expect(!kept.isClosed)
        try await kept.close()
    }

    /// An engine that answers no more is waited for until the time is over, and that is what is said.
    @Test func aQuitSaysThatTheTimeIsOver() async throws {
        try await Engines.run(["": .local]) { on in
            _ = try await on.done(.setUpComputer(name: "runs", networkMode: .limited))
            _ = try await on.done(.start(computer: 1))
            on.engines[""]?.pause()
            defer { on.engines[""]?.goOn() }
            #expect(await on.bridge.close(carryingOut: .stopComputersAndQuit, within: .milliseconds(300))
                == .failed("Timed out waiting for every computer to stop."))
        }
    }

    // -----------------------------------------------------------------------------------------
    // Against engines, on their sockets
    // -----------------------------------------------------------------------------------------

    /// Two engines followed by one bridge: what one shows, takes and says is of that one alone.
    @Test func twoEnginesAreDrivenThroughOnePresenter() async throws {
        try await Engines.run(["": .local, "devbox": .remote("devbox")]) { on in
            let bridge = on.bridge, devbox = HostID.remote("devbox")
            #expect(bridge.host(.local)?.history != bridge.host(devbox)?.history)
            let here = try await on.done(.setUpComputer(name: "here", networkMode: .limited))
            #expect(here.computer == 1)
            // An action of a host that is not the one shown is asked in that host's own history.
            guard case .started(let there) = try bridge.act(.setUpComputer(name: "there", networkMode: .open), on: devbox) else { throw E2EFailure("not started") }
            try await waitUntil("both computers are shown") {
                bridge.host(.local)?.computers?.map(\.name) == ["here"] && bridge.host(devbox)?.computers?.map(\.name) == ["there"]
                    && bridge.host(devbox)?.computers?.first?.state == .stopped
            }
            #expect(bridge.projection?.computers.map(\.name) == ["here"])
            #expect(bridge.actions[there] == nil, "an action of another host is shown for this one")

            try bridge.show(PresenterView(computer: 1, docks: [.checkpoints(computer: 1)], pollsFleet: true), on: devbox)
            #expect(bridge.projection?.computers.map(\.name) == ["there"])
            guard case .ended(let ended)? = bridge.actions[there] else { throw E2EFailure("the action is not shown") }
            #expect(ended.key == .newComputer(name: "there"))
            _ = try await on.done(.start(computer: 1))
            _ = try await on.done(.createCheckpoint(computer: 1, name: "first"))
            try await waitUntil("the checkpoint is listed") { (try? bridge.kept(.checkpoints(computer: 1)).value?.map(\.label)) == ["first"] }
            #expect(bridge.host(.local)?.computers?.map(\.state) == [.stopped])
            #expect(bridge.host(devbox)?.computers?.map(\.state) == [.running])

            // One engine goes, and the other is driven on; it comes back, and shows what it showed.
            on.engines["devbox"]?.terminate()
            try await waitUntil("the loss is shown") { if case .disconnected = bridge.host(devbox)?.connectionState { true } else { false } }
            #expect(try bridge.act(.stop(computer: 1)) == .notStarted(.notConnected))
            #expect(bridge.projection?.computers.map(\.name) == ["there"], "what was shown goes with the connection")
            guard case .started = try bridge.act(.start(computer: 1), on: .local) else { throw E2EFailure("not started") }
            try await waitUntil("the other goes on") { bridge.host(.local)?.computers?.first?.state == .running }
            try on.start("devbox")
            try await waitUntil("it is followed again") { bridge.host(devbox)?.connectionState == .live }
            #expect(bridge.readError == nil)
        }
    }

    /// Once the last host is let go of, nothing of it is shown, nor read again as its connection ends; one followed
    /// after it can be shown.
    @Test func nothingIsShownOnceTheLastHostIsLetGoOf() async throws {
        try await Engines.run(["": .local]) { on in
            let bridge = on.bridge
            _ = try await on.done(.setUpComputer(name: "last", networkMode: .limited))
            #expect(bridge.projection != nil && bridge.activity != .none && bridge.actions != ActionStates())
            try bridge.unfollow(.local)
            @MainActor func isNothingShown() -> Bool {
                bridge.projection == nil && bridge.activity == .none && bridge.actions == ActionStates() && bridge.readError == nil
            }
            #expect(isNothingShown())
            #expect(bridge.hosts.isEmpty && bridge.shownHost == nil && bridge.host(.local) == nil)
            try await waitUntil("its connection ended") { bridge.fleet.hosts.first?.isFollowed == false }
            // A job has the actions read again, and the state is as the presenter kept it.
            _ = try await bridge.local("hosts_read", ["data_dir": .string("/nonexistent/ravine-bridge")], as: HostsList.self)
            #expect(isNothingShown())

            try bridge.follow(.local, .local(dataDirectory: on.folders[""]!.data))
            try bridge.show(PresenterView(), on: .local)
            try await waitUntil("it is shown again") { bridge.projection?.computers.map(\.name) == ["last"] }
        }
    }

    /// Everything a window asks of one engine, through the bridge alone: actions, a sequence, a secret, a preview
    /// and its key, an export, the record, History and what is drawn of it.
    @Test func aWindowDrivesAnEngineThroughTheBridgeAlone() async throws {
        try await Engines.run(["": .local]) { on in
            let bridge = on.bridge
            let main = try #require(try await on.done(.setUpComputer(name: "main", networkMode: .limited)).computer)
            try bridge.show(PresenterView(computer: main, lens: .network, docks: [.secrets, .checkpoints(computer: main)], pollsFleet: true))
            _ = try await on.done(.start(computer: main))

            let value = SecretBytes(copying: Array("TOPSECRET_ALPHA_9999".utf8))
            let added = try await on.done(.addSecret(name: "KEY", allowedHosts: ["a.dev"], value: value))
            #expect(value.isWiped && value.withUnsafeBytes { $0.allSatisfy { $0 == 0 } })
            let secret = try #require(added.secret)

            // Three calls in order: the host is allowed, then read, then the secret attached.
            let attach = try bridge.attach(secret: secret, computer: main, envVar: "TOKEN", allow: true, read: true)
            guard case .started(let sequence) = attach else { throw E2EFailure("not started: \(attach)") }
            try await waitUntil("the secret is attached") { bridge.activity.sequences.first { $0.id == sequence.value }?.state == .done }
            #expect(bridge.activity.sequences.first { $0.id == sequence.value }?.steps == 3)
            #expect(bridge.projection?.attachments.map(\.envVar) == ["TOKEN"])
            #expect(bridge.projection?.computer(main)?.hosts == ["a.dev"] && bridge.projection?.computer(main)?.readHosts == ["a.dev"])

            // One action at a time on a computer: the second is told of the first.
            guard case .started(let pausing) = try bridge.act(.pause(computer: main)) else { throw E2EFailure("not started") }
            #expect(try bridge.act(.stop(computer: main)) == .notStarted(.alreadyUnderWay(pausing)))
            try await waitUntil("it is paused") { bridge.projection?.computer(main)?.state == .paused && bridge.actions[ActionKey.computer(main)] == nil }
            _ = try await on.done(.resume(computer: main))

            // The preview and its key, which leaves nothing where it was read.
            guard case .started = try bridge.preview(computer: main, guestPort: 3000) else { throw E2EFailure("not started") }
            try await waitUntil("the preview is open") { bridge.projection?.ports.contains { $0.kind == .preview && $0.state == .open } == true }
            let port = try #require(bridge.projection?.ports.first { $0.kind == .preview })
            #expect(try await bridge.previewKey(port: port.id) == .key(try #require(PreviewKeyText(String(repeating: "a", count: 64)))))
            let live = try #require(bridge.handle as? PresenterHandle)
            #expect(live.withReadBuffer { !$0.isEmpty && $0.allSatisfy { $0 == 0 } })
            #expect(!String(describing: bridge.activity).contains("aaaaaaaa"))
            await #expect(throws: RavineError.failed(.unknownPort, message: "unknown_port")) { try await bridge.previewKey(port: 999) }

            // The receipt that ends at a checkpoint with none before it, exported and drawn.
            for line in [#"fact model_call {"model":"claude"}"#, #"report agent_note {"text":"needle"}"#] {
                #expect(try on.engines[""]?.command("record \(main) \(line)") == "ok")
            }
            let cp = try #require(try await on.done(.createCheckpoint(computer: main, name: "one")).checkpoint)
            let export = try await bridge.exportReceipt(.receipt(cp), format: .markdown, includeRecord: true, includeDiffs: false)
            guard case .inlineText(let text) = export else { throw E2EFailure("the export was written") }
            #expect(text.contains("claude"))
            let folder = on.folders[""]!.exports
            let written = try await bridge.exportReceipt(.receipt(cp), format: .markdown, includeRecord: false, includeDiffs: false, destPath: folder + "/r.md")
            #expect(written == .written(path: folder + "/r.md") && FileManager.default.fileExists(atPath: folder + "/r.md"))
            let scope = PresenterView.Scope(ReceiptSpan(endingAt: cp))
            try bridge.show(PresenterView(computer: main, scope: scope, docks: [.receipt(computer: main, from: nil, to: cp)], pollsFleet: true))
            try await waitUntil("the receipt is read") { (try? bridge.kept(.receipt(computer: main, from: nil, to: cp)).value?.summary.id) == cp }
            try await waitUntil("its lines are held") { (try? bridge.receiptAperture(computer: main, scope: scope).counts[.model]) == 1 }

            // A manifest that is none is an answer, and so is one the engine takes.
            guard case .refused(let refusal) = try await bridge.importExtension(manifest: Data("{}".utf8)) else { throw E2EFailure("it was imported") }
            #expect(refusal.code == .manifestRefused && !refusal.reason.isEmpty)

            // The record, and History with what takes an entry of it back.
            let rows = try bridge.recordRows(PresenterRecordWindow(computer: main, filter: .init(search: "needle"), count: 5)).rows
            #expect(rows.count == 1)
            _ = try await on.done(.setNetworkMode(computer: main, mode: .open))
            @MainActor func newest() throws -> PresenterHistoryRow? { try bridge.historyRows(count: 1, computers: [main], categories: [.boundary]).rows.first }
            // Its time comes with the line of the record that holds it.
            try await waitUntil("History holds the change") {
                (try? newest()).flatMap { $0 }.map { $0.title.contains("open") && $0.time != nil } == true
            }
            let entry = try #require(try newest())
            let history = try #require(bridge.projection?.history)
            #expect(entry.historyCategory == .boundary)
            let revert = try #require(entry.revertAction(in: history))
            #expect(revert == HistoryRevertAction(history: history, call: .setNetworkMode(computer: main, mode: .limited)))
            _ = try await on.done(revert.action, history: revert.history)
            #expect(bridge.projection?.computer(main)?.networkMode == .limited)
        }
    }

    /// An engine rebuilt between what the person saw and what they ask: the numbers name other things there, and
    /// nothing is done by them.
    @Test func anActionIsHeldToTheHistoryItWasSeenIn() async throws {
        try await Engines.run(["": .local]) { on in
            let bridge = on.bridge
            _ = try await on.done(.setUpComputer(name: "seen", networkMode: .limited))
            let seen = try #require(bridge.projection?.history)
            // From here on the main actor is held: the bridge shows what it did, as a window does that is not drawn yet.
            on.engines[""]?.terminate()
            try on.folders[""]?.wipeData()
            try on.start("")
            _ = try bridge.handle.act("reconnect")
            let deadline = ContinuousClock.now + .seconds(20)
            while try bridge.handle.projection(host: 0)?.history == seen {
                guard ContinuousClock.now < deadline else { throw E2EFailure("the new history never came") }
                usleep(2_000)
            }
            guard case .queued = try bridge.handle.act("call", UserAction.setUpComputer(name: "other", networkMode: .open).engineCall) else { throw E2EFailure("not queued") }
            while try bridge.handle.projection(host: 0)?.computers.first?.state != .stopped {
                guard ContinuousClock.now < deadline else { throw E2EFailure("the other computer was never made") }
                usleep(2_000)
            }
            #expect(bridge.projection?.history == seen && bridge.projection?.computers.map(\.name) == ["seen"])
            // Computer 1 is another now.
            #expect(try bridge.act(.drop(computer: 1)) == .notStarted(.otherHistory))
            #expect(try bridge.act(inOrder: [.start(computer: 1), .drop(computer: 1)]) == .notStarted(.otherHistory))
            #expect(try bridge.preview(computer: 1, guestPort: 80) == .notStarted(.otherHistory))
            await #expect(throws: RavineError.failed(.historyChanged, message: "history_changed")) { try await bridge.previewKey(port: 1) }
            // Once it is shown, it is asked for in its own.
            try await waitUntil("the new state is shown") { bridge.projection?.computers.map(\.name) == ["other"] }
            _ = try await on.done(.start(computer: 1))
        }
    }

    /// What the presenter draws of a record is what the record holds: every line written counts once, in its
    /// own kind, on the bench, in the aperture and in the list.
    @Test func whatIsDrawnIsWhatTheRecordHolds() async throws {
        try await Engines.run(["": .local]) { on in
            let bridge = on.bridge
            let main = try #require(try await on.done(.setUpComputer(name: "drawn", networkMode: .limited)).computer)
            _ = try await on.done(.start(computer: main))
            let rounds = 9, refused = 5, reached = 4
            for i in 0..<rounds {
                for line in [
                    #"fact model_call {"model":"claude-\#(i)\u001b"}"#, #"fact tool_call {"tool":"bash"}"#, #"fact file_change {"path":"/a/\#(i)","op":"write"}"#,
                    #"fact host_reached {"host":"h\#(i).dev","way":"\#(i.isMultiple(of: 2) ? "refused" : "sni")"}"#, #"report agent_note {"text":"x"}"#,
                ] { #expect(try on.engines[""]?.command("record \(main) \(line)") == "ok") }
            }
            let cp = try #require(try await on.done(.createCheckpoint(computer: main)).checkpoint)
            let scope = PresenterView.Scope(from: nil, to: cp)
            try bridge.show(PresenterView(computer: main, scope: scope, pollsFleet: true))
            try await waitUntil("the receipt is cut") { (try? bridge.receiptAperture(computer: main, scope: scope).counts[.report]) == rounds }

            // The list: each line once, newest first, as the engine numbers them.
            let entries = try bridge.recordRows(PresenterRecordWindow(computer: main, count: 200)).rows.map(\.entry)
            let lines = entries.compactMap { if case .line(let line) = $0 { line } else { nil } }
            #expect(lines.count == entries.count, "a line does not read")
            #expect(zip(lines, lines.dropFirst()).allSatisfy { $0.seq == $1.seq + 1 }, "a line is missing or out of its place")
            func count(_ kind: ApertureKind) -> Int { lines.count { ApertureKind($0) == kind } }
            #expect(ApertureKind.allCases.map(count) == [rounds, rounds, rounds, reached, refused, rounds, 0, 0])

            let meta = try bridge.feedMeta(computer: main)
            #expect(meta.lastSeq == lines.first?.seq && meta.lines == lines.count && meta.reports == rounds)
            let t0 = try #require(lines.map(\.timeNs).min()), t1 = try #require(lines.map(\.timeNs).max())
            #expect(meta.firstNs == t0)

            // The bench: whatever its width, no line is lost or counted twice, and refusals are marked.
            for columns in [1, 7, 64, 320] {
                let drawn = try bridge.grainProject(computer: main, columnCount: columns, t0: t0, t1: t1)
                #expect(drawn.densities.map { $0.reduce(0, +) } == [rounds, rounds, rounds, reached, rounds].map(UInt64.init), "\(columns) columns")
                #expect(drawn.densities.allSatisfy { $0.count == columns } && drawn.denied.contains(true), "\(columns) columns")
                #expect(!drawn.gap.contains(true) && !drawn.unreadable.contains(true), "\(columns) columns")
            }
            // A window that ends before the first line is empty, and `keepsLater` puts what comes after in its last column.
            let before = (t0 - 2_000_000_000, t0 - 1_000_000_000)
            let empty = try bridge.grainProject(computer: main, columnCount: 4, t0: before.0, t1: before.1)
            #expect(empty == GrainProjection(columnCount: 4))
            let later = try bridge.grainProject(computer: main, columnCount: 4, t0: before.0, t1: before.1, keepsLater: true)
            #expect(later.densities[0] == [0, 0, 0, UInt64(rounds)] && later.denied == [false, false, false, true])

            // The aperture: what happened within its window, and still for two minutes after the last of it.
            let kinds = [rounds, rounds, rounds, reached, refused, rounds]
            for (seconds, isIdle, isPast) in [(0, false, false), (60, false, false), (121, true, false), (290, true, false), (4_000, true, true)] as [(Int64, Bool, Bool)] {
                let shown = try bridge.stratumCounts(computer: main, nowNs: t1 + seconds * 1_000_000_000)
                #expect([shown.modelCount, shown.toolCount, shown.fileCount, shown.hostCount, shown.refusedCount, shown.reportCount]
                    == (isPast ? kinds.map { _ in 0 } : kinds), "\(seconds) s later")
                #expect(shown.isIdle == isIdle && !shown.hasRecentGap && shown.gapCount == 0 && shown.unreadableCount == 0, "\(seconds) s later")
                // Its twelve places stay taken by the newest lines, two of them refusals while those are recent.
                #expect(shown.liveParticles.count == 12 && shown.liveParticles.count(where: \.isDenied) == (isPast ? 0 : 2), "\(seconds) s later")
                #expect(shown.overflowCount == (isPast ? 0 : kinds.reduce(0, +) - 12), "\(seconds) s later")
                #expect((shown.nextChangeNs == nil) == isPast, "\(seconds) s later")
            }
        }
    }

    /// Stop Computers and Quit, through the presenter: every computer stops, one that is paused too, and only then
    /// is the quit over.
    @Test func aQuitStopsEveryComputerFirst() async throws {
        try await Engines.run(["": .local]) { on in
            for name in ["runs", "paused", "stopped"] { _ = try await on.done(.setUpComputer(name: name, networkMode: .limited)) }
            for computer in [1, 2] as [UInt64] { _ = try await on.done(.start(computer: computer)) }
            _ = try await on.done(.pause(computer: 2))
            #expect(await on.bridge.close(carryingOut: .stopComputersAndQuit, within: .seconds(20)) == .allStopped)
            #expect(on.bridge.isClosed)
            // The engine says so to whoever asks it next.
            let next = try PresenterBridge(hosts: [(.local, .local(dataDirectory: on.folders[""]!.data))])
            try await waitUntil("the engine is followed again") { next.connectionState == .live && next.projection != nil }
            #expect(next.projection?.computers.map(\.state) == [.stopped, .stopped, .stopped])
            try await next.close()
        }
    }

    // -----------------------------------------------------------------------------------------
    // Wave 0B: PresenterClient seam, Wave 0A helpers, TestPresenterBackend & WindowState
    // -----------------------------------------------------------------------------------------

    /// Exercises all Wave 0A capabilities on `PresenterBridge` through `TestPresenterBackend` and `PresenterHarness`.
    @Test func bridgeWave0ACapabilitiesOverTestBackend() async throws {
        let h = try PresenterHarness(hosts: [.local, .remote("devbox")])
        let history = PresenterTestWire.historyHex(1)
        let proj = PresenterTestWire.projection(
            history: history, seq: 5,
            computers: [
                PresenterTestWire.computerRow(id: 1, name: "base", state: .running, networkMode: .limited, askRevision: 4),
                PresenterTestWire.computerRow(id: 2, name: "fork", state: .running, networkMode: .limited, parentComputer: 1, parentCheckpoint: 10, askRevision: 7),
                PresenterTestWire.computerRow(id: 3, name: "grandchild", state: .stopped, networkMode: .closed, parentComputer: 2, parentCheckpoint: 20),
            ],
            secrets: [PresenterTestWire.secretRow(id: 9, name: "OPENAI_KEY", hosts: ["api.openai.com"])],
            links: [PresenterTestWire.linkRow(id: 11, computer: 1, callbackPort: 8080)],
            askLines: [
                PresenterTestWire.askLine(computer: 1, line: 1, host: "api.example.com", status: .held, revision: 4),
                PresenterTestWire.askLine(computer: 2, line: 2, host: "db.example.com", status: .held, revision: 7),
                PresenterTestWire.askLine(computer: 2, line: 3, host: "done.example.com", status: .answered, revision: 7),
            ])
        h.stageProjection(proj, on: .local)

        // 1. Fleet summary wires waitingAsks, askRevision, heldAsks, totalWaitingAsks, totalWaitingLinks.
        let hostSummary = try #require(h.bridge.host(.local)).summary
        #expect(hostSummary.totalWaitingLinks == 1 && hostSummary.totalWaitingAsks == 2)
        #expect(hostSummary.heldAsks.count == 2)
        #expect(hostSummary.computers.first { $0.id == 1 }?.waitingAskCount == 1)
        #expect(hostSummary.computers.first { $0.id == 1 }?.askRevision == 4)
        #expect(hostSummary.computers.first { $0.id == 2 }?.waitingAskCount == 1)
        #expect(hostSummary.computers.first { $0.id == 2 }?.askRevision == 7)
        #expect(hostSummary.otherPeersWaitingCount(excluding: 1) == 1)

        // 2. forkAncestors, damagedAncestor (present AND dropped via damagedAbove + feedMeta), engineIntegrityFailure.
        #expect(h.bridge.forkAncestors(of: 3) == [2, 1])
        #expect(h.bridge.forkAncestors(of: 1).isEmpty)
        #expect(h.bridge.damagedAncestor(of: 3) == nil && h.bridge.engineIntegrityFailure() == nil)

        h.backend.stageCheck(host: 0, computer: nil, check: PresenterCheck(isUnchecked: false, badSeq: 12, checkedLines: 20))
        h.backend.stageCheck(host: 0, computer: 1, check: PresenterCheck(isUnchecked: false, badSeq: 55, checkedLines: 80))
        h.backend.stageCheck(host: 0, computer: 2, check: nil, damagedAbove: 1)
        h.sync()
        #expect(h.bridge.engineIntegrityFailure()?.seq == 12)
        let damaged = try #require(h.bridge.damagedAncestor(of: 2))
        #expect(damaged.computer == 1 && damaged.pin.seq == 55 && !damaged.pin.couldNotCheck)
        #expect(h.bridge.fleetSummary.computers.first { $0.id == 2 }?.hasVerifyFailure == true)

        // Dropped ancestor referenced by damagedAbove + feedMeta.
        h.backend.modifyRecord(host: 0, computer: 99) {
            $0.feedMeta = PresenterFeedMeta(logVersion: 1, grainVersion: 1, lastSeq: 100, badSeq: 77, lines: 100, isBad: true)
        }
        h.backend.stageCheck(host: 0, computer: 3, check: nil, damagedAbove: 99)
        h.sync()
        let droppedDamaged = try #require(h.bridge.damagedAncestor(of: 3))
        #expect(droppedDamaged.computer == 99 && droppedDamaged.pin.seq == 77 && !droppedDamaged.pin.couldNotCheck)

        // 3. verifyRecord & verifyEngineRecord record exact wire actions and respect history pinning.
        try h.bridge.verifyRecord(computer: 1)
        try h.bridge.verifyEngineRecord()
        #expect(h.backend.verifiedRecords.map(\.computer) == [1, 0])
        #expect(h.backend.recordedActions.last?.kind == "verify_record")
        #expect(h.backend.recordedActions.last?.history == history)

        // 4. sinceCheckpoint + mayHideFiles(otherCounts).
        let fileRow = PresenterTestWire.recordRow(seq: 10, computer: 1, kind: "file_change", fields: ["path": .string("/src/app.swift")], outside: "disk_tap")
        let gapRow = PresenterTestWire.recordRow(seq: 11, computer: 1, kind: "disk_gap", fields: ["reason": .string("overflow")], outside: "disk_tap")
        h.backend.stageSinceCheckpoint(.members([
            "v": .int(10), "checkpoint": .uint(10), "file_changes": .array([fileRow]), "file_gaps": .array([gapRow]),
            "file_gap_count": .uint(1), "unreadable_count": .uint(0), "is_cut": .bool(false), "other_counts": .array([.uint(42)]),
        ]), computer: 1)
        h.sync()
        let since = try h.bridge.sinceCheckpoint(computer: 1)
        #expect(since.checkpoint == 10 && since.fileChangeLines.count == 1 && since.fileGapLines.count == 1 && since.otherCounts == [42])
        #expect(since.mayHideFiles(["source": .object(["outside": .string("disk_tap")])]))
        #expect(!since.mayHideFiles(["source": .object(["outside": .string("boundary")])]))
        #expect(!since.mayHideFiles(["count": .object(["id": .uint(42)])]))
        #expect(since.mayHideFiles(["count": .object(["id": .uint(99)])]))

        // 5. grainGaps.
        h.backend.stageGrainGaps([1_000, 2_000, 3_000], computer: 1)
        h.sync()
        #expect(try h.bridge.grainGaps(computer: 1).gapTimes == [1_000, 2_000, 3_000])

        // 6. historyRows with lineSeq, recordOf, computerNames, historySource, historyEntry.
        h.backend.stageHistory(
            rows: [
                PresenterTestWire.historyRow(seq: 1, history: history, timeNs: 5_000_000_000, lineSeq: 19, recordOf: 1, computer: 1, category: .checkpoint, title: "Checkpoint #1"),
                PresenterTestWire.historyRow(seq: 2, history: history, timeNs: nil, lineSeq: nil, recordOf: nil, computer: 2, category: .lifecycle, title: "Started fork"),
            ],
            computerNames: [1: "base", 2: "fork", 99: "dropped-base"])
        h.sync()
        let histPage = try h.bridge.historyRows(count: 10)
        #expect(histPage.computerNames == [1: "base", 2: "fork", 99: "dropped-base"])
        #expect(histPage.rows[0].historySource == .record(lineSeq: 19, of: 1))
        #expect(histPage.rows[1].historySource == .liveEvent)
        let entry0 = try #require(histPage.rows[0].historyEntry(in: history))
        #expect(entry0.id == "\(history):1" && entry0.source == .record(lineSeq: 19, of: 1))

        // 7. readText names secrets with missing values on .notAllowed.
        h.backend.stageSecrets([PresenterTestWire.secretSummary(id: 9, name: "OPENAI_KEY", valueMissing: true)])
        h.sync()
        let notAllowedText = h.bridge.readText(.failed(.notAllowed, message: "not_allowed"))
        #expect(notAllowedText.contains("OPENAI_KEY"))
        #expect(h.bridge.readText(.failed(.logDamaged, message: "log_damaged")) == RavineError.failed(.logDamaged, message: "log_damaged").readMessage)

        // 8. Secret length & SHA-256 digest captured inside consumeAndWipe; bytes wiped immediately.
        let secret = SecretBytes(copying: Array("SECRET_PAYLOAD".utf8))
        guard case .started = try h.bridge.act(.addSecret(name: "NEW", allowedHosts: ["a.dev"], value: secret)) else {
            throw E2EFailure("addSecret not started")
        }
        #expect(secret.isWiped && secret.withUnsafeBytes { $0.allSatisfy { $0 == 0 } })
        #expect(h.backend.recordedActions.last?.secretLength == "SECRET_PAYLOAD".utf8.count)
        #expect(h.backend.recordedActions.last?.matchesSecret("SECRET_PAYLOAD".utf8) == true)
        #expect(h.backend.recordedActions.last?.matchesSecret("WRONG_PAYLOAD".utf8) == false)

        // 9. Async watcher wake via bump(notify: true).
        let beforeAux = h.bridge.auxVersion
        h.backend.bump(.aux, notify: true)
        try await waitUntil("watcher wakes bridge") { h.bridge.auxVersion > beforeAux }

        await h.close()
        #expect(h.bridge.isClosed && h.backend.isClosed)
    }

    /// Exercises `WindowState` navigation, peer tab persistence, history reset, pause toasts, and `syncView`.
    @Test func windowStateManagesNavigationTabsToastsAndViewSync() async throws {
        let suiteName = "dev.ravine.tests.windowstate.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let h = try PresenterHarness(hosts: [.local], defaults: defaults)
        let w = h.window
        let h1 = PresenterTestWire.historyHex(1)
        let h2 = PresenterTestWire.historyHex(2)

        #expect(w.activeView == .overview && w.activeComputerId == nil && w.visibleDockHost == nil)

        h.stageProjection(PresenterTestWire.projection(
            history: h1, seq: 1,
            computers: [
                PresenterTestWire.computerRow(id: 1, name: "alpha", state: .running),
                PresenterTestWire.computerRow(id: 2, name: "beta", state: .paused, pauseCause: .diskFull),
            ]))

        #expect(w.visibleDockHost == .overview)
        #expect(w.peerTabOrder == [1, 2])
        #expect(w.peerComputers(in: h.bridge.projection).map(\.name) == ["alpha", "beta"])
        // Pause toast emitted once for disk-paused computer.
        #expect(w.toasts.items.count == 1 && w.toasts.items[0].about == .paused(computer: 2))

        // Reorder peer tabs and verify persistence in UserDefaults.
        w.movePeerTab(id: 2, before: 1)
        #expect(w.peerTabOrder == [2, 1])
        #expect(w.peerComputers(in: h.bridge.projection).map(\.name) == ["beta", "alpha"])

        // Navigation, lens, receipt scope & syncView.
        w.openComputer(1, in: h.bridge.projection)
        #expect(w.activeComputerId == 1 && w.visibleDockHost == .computer(1) && w.scope(of: 1) == .live)
        w.selectLens(.diff, for: 1, in: h.bridge.projection)
        #expect(w.lens(of: 1) == .diff)
        #expect(!w.openReceipt(for: 1, from: 5, to: 5, in: h.bridge.projection), "same checkpoint span is invalid")
        #expect(!w.openReceipt(for: 99, to: 5, in: h.bridge.projection), "absent computer refused")
        #expect(w.openReceipt(for: 1, from: 2, to: 5, in: h.bridge.projection))
        #expect(w.scope(of: 1) == .receipt(ReceiptSpan(from: 2, to: 5)))

        let filter = PresenterRecordFilter(shows: .reports, search: "needle")
        h.bridge.readRecords(true, for: UUID())
        try w.syncView(to: h.bridge, record: filter, selected: .line(42), docks: [.secrets], visiblePanels: [.init(extension: "ext", panel: "p")])
        #expect(h.bridge.view.computer == 1 && h.bridge.view.lens == .diff)
        #expect(h.bridge.view.scope == PresenterView.Scope(from: 2, to: 5))
        #expect(h.bridge.view.record == filter && h.bridge.view.selected == 42)
        #expect(h.bridge.view.docks == [.secrets] && h.bridge.view.pollsFleet)
        #expect(h.backend.lastShownView?["computer"]?.uint64Value == 1)

        // RecordSelectionUpdate.unchanged preserves selection; .none clears it; selectRecordLine sets/clears it.
        try w.syncView(to: h.bridge, selected: .unchanged)
        #expect(w.selectedRecordSeq == 42 && h.bridge.view.selected == 42)
        try w.syncView(to: h.bridge, selected: .none)
        #expect(w.selectedRecordSeq == nil && h.bridge.view.selected == nil)
        w.selectRecordLine(77)
        #expect(w.selectedRecordSeq == 77 && w.presenterView().selected == 77)

        w.returnToLive(for: 1)
        #expect(w.scope(of: 1) == .live)

        // Switching computers clears selectedRecordSeq; Overview never passes selected.
        w.openComputer(2, in: h.bridge.projection)
        #expect(w.selectedRecordSeq == nil && w.presenterView().selected == nil)
        w.selectRecordLine(88)
        w.showOverview()
        #expect(w.selectedRecordSeq == nil && w.presenterView().selected == nil)
        w.selectRecordLine(99)
        #expect(w.presenterView().selected == nil, "Overview never sends a selected line")
        w.openComputer(1, in: h.bridge.projection)
        #expect(w.selectedRecordSeq == nil)

        // Retries, history filters & toast dismissal.
        let beforeTry = w.triesAgain
        w.tryAgain()
        #expect(w.triesAgain == beforeTry + 1)
        w.historyKinds = ["Network"]
        w.historyComputers = [1]
        w.historySearch = "api"
        let toastId = w.pushToast(.info, "Hello")
        w.dismissToast(toastId)
        #expect(!w.toasts.items.contains { $0.id == toastId })

        // Unpausing clears pause toast; dropping active computer returns to overview.
        h.stageProjection(PresenterTestWire.projection(
            history: h1, seq: 2,
            computers: [PresenterTestWire.computerRow(id: 2, name: "beta", state: .running)]))
        #expect(w.activeView == .overview && w.toasts.items.isEmpty)

        // History change resets history-scoped UI state and loads new history's tab order.
        w.openComputer(2, in: h.bridge.projection)
        h.stageProjection(PresenterTestWire.projection(
            history: h2, seq: 1,
            computers: [PresenterTestWire.computerRow(id: 1, name: "fresh", state: .stopped)]))
        #expect(w.activeView == .overview && w.historyComputers.isEmpty && w.peerTabOrder == [1])

        // Re-entering history 1 restores saved tab order [2, 1].
        let w2 = WindowState(host: .local, defaults: defaults)
        w2.reconcile(with: try RavineJSON.decode(RavineProjection.self, from: PresenterTestWire.projection(
            history: h1, seq: 1,
            computers: [
                PresenterTestWire.computerRow(id: 1, name: "alpha"),
                PresenterTestWire.computerRow(id: 2, name: "beta"),
            ]).json()))
        #expect(w2.peerTabOrder == [2, 1])

        await h.close()
    }

    /// What was said before the engine first answered is still to be read; what was said of an engine rebuilt since
    /// is about computers that are gone.
    @Test func whatIsSaidBeforeTheFirstStateStays() async throws {
        func state(_ history: UInt64) throws -> RavineProjection {
            try RavineJSON.decode(RavineProjection.self, from: PresenterTestWire.projection(
                history: PresenterTestWire.historyHex(history), computers: [PresenterTestWire.computerRow(id: 1, name: "web")]).json())
        }
        let window = WindowState(host: .local, defaults: nil)
        window.pushToast(.error, "The recipe failed.")
        window.reconcile(with: nil)
        window.reconcile(with: try state(1))
        #expect(window.toasts.items.map(\.message) == ["The recipe failed."])
        window.reconcile(with: try state(1))
        #expect(window.toasts.items.count == 1)
        window.reconcile(with: try state(2))
        #expect(window.toasts.items.isEmpty)
    }

    /// Covers Wave 0B judge fixes: camelCase baseImageStatus decoding, history reset of non-paused toasts/docks/panels/selection,
    /// dock pruning, direct pauseCause replacement, verifyRecord guards, secret guards, filterRecordRows parity, show notification,
    /// historyEntry revert history check, and damagedAncestor self-reference guard.
    @Test func wave0BJudgeFixesHold() async throws {
        let h = try PresenterHarness(hosts: [.local, .remote("devbox")])
        let w = h.window
        let h1 = PresenterTestWire.historyHex(1)
        let h2 = PresenterTestWire.historyHex(2)

        // HIGH #3: PresenterFleet.baseImageStatus reads camelCase keys produced by RavineJSON.decode AND snake_case keys.
        h.backend.setFleetImage(.members([
            "state": .string("downloading"),
            "downloaded_bytes": .uint(250_000_000),
            "total_bytes": .uint(500_000_000),
            "image": .string("Ubuntu 26.04 LTS arm64 cloud image"),
            "message": .string("Downloading"),
        ]))
        h.backend.bump(.fleet, notify: false)
        h.sync()
        let decodedImage = try #require(h.bridge.fleet.baseImageStatus)
        #expect(decodedImage.state == .downloading)
        #expect(decodedImage.downloadedBytes == 250_000_000 && decodedImage.totalBytes == 500_000_000)
        #expect(decodedImage.percent == 50 && decodedImage.image == "Ubuntu 26.04 LTS arm64 cloud image")
        let directSnake = PresenterFleet(hosts: [], image: .members([
            "state": .string("converting"),
            "downloaded_bytes": .uint(100),
            "total_bytes": .uint(400),
        ]))
        #expect(directSnake.baseImageStatus?.downloadedBytes == 100 && directSnake.baseImageStatus?.totalBytes == 400)

        // MEDIUM #6: verifyRecord requires a seen history (.engineUnreachable before first projection).
        #expect(throws: RavineError.failed(.engineUnreachable, message: "verify_record")) {
            try h.bridge.verifyRecord(computer: 1)
        }
        #expect(throws: RavineError.failed(.engineUnreachable, message: "engine_unreachable")) {
            try h.backend.verifyRecord(host: 0, history: h1, computer: 1)
        }

        h.stageProjection(PresenterTestWire.projection(
            history: h1, seq: 1,
            computers: [
                PresenterTestWire.computerRow(id: 1, name: "alpha", state: .running),
                PresenterTestWire.computerRow(id: 2, name: "beta", state: .paused, pauseCause: .diskFull),
            ]))
        // Unknown computer rejected with .unknownComputer in TestPresenterBackend.
        #expect(throws: RavineError.failed(.unknownComputer, message: "unknown_computer")) {
            try h.bridge.verifyRecord(computer: 999)
        }

        // LOW #8: direct pauseCause change (.diskFull -> .diskFailed) replaces the .paused toast in place.
        let initialPauseToast = try #require(w.toasts.items.first { $0.about == .paused(computer: 2) })
        #expect(initialPauseToast.message == UserText.paused("beta", for: .diskFull, on: .local))
        h.stageProjection(PresenterTestWire.projection(
            history: h1, seq: 2,
            computers: [
                PresenterTestWire.computerRow(id: 1, name: "alpha", state: .running),
                PresenterTestWire.computerRow(id: 2, name: "beta", state: .paused, pauseCause: .diskFailed),
            ]))
        let updatedPauseToasts = w.toasts.items.filter { $0.about == .paused(computer: 2) }
        #expect(updatedPauseToasts.count == 1)
        #expect(updatedPauseToasts[0].message == UserText.paused("beta", for: .diskFailed, on: .local))

        // HIGH #2: activeDocks prunes docks targeting dropped computers while retaining host-wide docks.
        w.openComputer(1, in: h.bridge.projection)
        w.selectRecordLine(12)
        w.activeDocks = [.checkpoints(computer: 1), .checkpoints(computer: 2), .secrets, .extension(id: "ext", computer: 1), .extension(id: "ext", computer: nil)]
        w.visiblePanels = [.init(extension: "ext", panel: "p")]
        h.stageProjection(PresenterTestWire.projection(
            history: h1, seq: 3,
            computers: [PresenterTestWire.computerRow(id: 2, name: "beta", state: .running)]))
        #expect(w.activeView == .overview && w.selectedRecordSeq == nil)
        #expect(w.activeDocks == [.checkpoints(computer: 2), .secrets, .extension(id: "ext", computer: nil)])

        // HIGH #1 & HIGH #2: history change clears ALL toasts (including non-.paused), selectedRecordSeq, activeDocks, visiblePanels.
        w.openComputer(2, in: h.bridge.projection)
        w.selectRecordLine(55)
        w.pushToast(.error, "Non-paused notice from h1")
        #expect(w.toasts.items.count == 1)
        h.stageProjection(PresenterTestWire.projection(
            history: h2, seq: 1,
            computers: [PresenterTestWire.computerRow(id: 1, name: "fresh", state: .running)]))
        #expect(w.toasts.items.isEmpty)
        #expect(w.selectedRecordSeq == nil && w.activeDocks.isEmpty && w.visiblePanels.isEmpty)

        // HIGH #4: adds_secret and 65_536-byte capacity guards in TestPresenterBackend.act (wiping secret on refusal).
        let wrongActionSecret = SecretBytes(copying: Array("SHOULD_NOT_PASS".utf8))
        #expect(throws: RavineError.failed(.invalidArgument, message: "invalid_argument")) {
            _ = try h.backend.act(host: 0, history: h2, "call", UserAction.start(computer: 1).engineCall, secret: wrongActionSecret)
        }
        #expect(wrongActionSecret.isWiped && wrongActionSecret.withUnsafeBytes { $0.allSatisfy { $0 == 0 } })
        let oversizedSecret = SecretBytes(copying: [UInt8](repeating: 0x41, count: 65_537))
        #expect(throws: RavineError.failed(.invalidInput, message: "invalid_input")) {
            _ = try h.backend.act(
                host: 0, history: h2, "call",
                UserAction.addSecret(name: "BIG", allowedHosts: ["a.dev"], value: SecretBytes(count: 0)).engineCall,
                secret: oversizedSecret)
        }
        #expect(oversizedSecret.isWiped && oversizedSecret.withUnsafeBytes { $0.allSatisfy { $0 == 0 } })

        // MEDIUM #7: show(viewJSON:) wakes watcher asynchronously & filterRecordRows matches Zig lists().
        let beforeRecord = h.bridge.recordVersion
        try h.bridge.show(PresenterView(computer: 1))
        try await waitUntil("show(viewJSON:) notifies watcher") { h.bridge.recordVersion > beforeRecord }

        h.backend.modifyRecord(host: 0, computer: 1) { rec in
            rec.rows = [
                PresenterTestWire.recordRow(seq: 1, computer: 1, timeNs: 1_000, kind: "model_call", fields: ["model": .string("m1")]),
                PresenterTestWire.recordRow(seq: 2, computer: 1, timeNs: 2_000, kind: "control", fields: ["control": .string("checkpoint_moment")], moment: true),
                PresenterTestWire.recordRow(seq: 3, computer: 1, timeNs: 3_000, kind: "agent_note", is: .report, fields: ["text": .string("note")]),
                PresenterTestWire.unreadableRow(seq: 4, computer: 1, raw: "corrupt-note"),
            ]
        }
        let allRows = try h.bridge.recordRows(PresenterRecordWindow(computer: 1, count: 10)).rows
        #expect(allRows.map(\.seq) == [1, 3, 4], "moment mark excluded even with unfiltered query")
        let boundedRows = try h.bridge.recordRows(
            PresenterRecordWindow(computer: 1, filter: .init(sinceNs: 1_500, untilNs: 3_500), count: 10)).rows
        #expect(boundedRows.map(\.seq) == [3, 4], "since_ns/until_ns filters readable rows while keeping unreadable when kinds==nil && shows==.all")
        let exclusiveUpperRows = try h.bridge.recordRows(
            PresenterRecordWindow(computer: 1, filter: .init(sinceNs: 1_500, untilNs: 3_000), count: 10)).rows
        #expect(exclusiveUpperRows.map(\.seq) == [4], "until_ns is an exclusive upper bound matching recorder and presenter_read")
        let factsOnly = try h.bridge.recordRows(
            PresenterRecordWindow(computer: 1, filter: .init(shows: .facts), count: 10)).rows
        #expect(factsOnly.map(\.seq) == [1], "unreadable rows excluded when shows != .all")
        let kindsOnly = try h.bridge.recordRows(
            PresenterRecordWindow(computer: 1, filter: .init(kinds: [.modelCall]), count: 10)).rows
        #expect(kindsOnly.map(\.seq) == [1], "unreadable rows excluded when kinds != nil")

        // LOW #9: historyEntry only populates revert when row.history == currentHistory (and non-nil).
        let revertCall = UserAction.setNetworkMode(computer: 1, mode: .limited).engineCall
        let sameHist = PresenterHistoryRow(seq: 1, history: h2, computer: 1, category: "boundary", title: "Opened", revert: revertCall)
        let otherHist = PresenterHistoryRow(seq: 2, history: h1, computer: 1, category: "boundary", title: "Old", revert: revertCall)
        let nilHist = PresenterHistoryRow(seq: 3, history: nil, computer: 1, category: "boundary", title: "V0", revert: revertCall)
        #expect(sameHist.historyEntry(in: h2)?.revert != nil)
        #expect(otherHist.historyEntry(in: h2)?.revert == nil)
        #expect(nilHist.historyEntry(in: h2)?.revert == nil)
        #expect(sameHist.historyEntry(in: nil)?.revert == nil)

        // LOW #9: damagedAncestor ignores self-referential damagedAbove == computer.
        h.backend.stageCheck(host: 0, computer: 1, check: nil, damagedAbove: 1)
        h.sync()
        #expect(h.bridge.damagedAncestor(of: 1) == nil)

        // LOW #9: non-shown-host forkAncestors and secretsWithoutValue track `fleet` for @Observable invalidation.
        let devbox = HostID.remote("devbox")
        h.stageProjection(PresenterTestWire.projection(
            history: h1, seq: 1,
            computers: [
                PresenterTestWire.computerRow(id: 1, name: "parent", state: .running),
                PresenterTestWire.computerRow(id: 2, name: "child", state: .running, parentComputer: 1, parentCheckpoint: 5),
            ],
            secrets: [PresenterTestWire.secretRow(id: 10, name: "REMOTE_KEY", hosts: ["api.example.com"])]),
            on: devbox)
        h.backend.stageSecrets([PresenterTestWire.secretSummary(id: 10, name: "REMOTE_KEY", valueMissing: true)], host: 1)
        h.sync()
        final class Invalidated: @unchecked Sendable { var count = 0 }
        let forkInv = Invalidated()
        let secInv = Invalidated()
        withObservationTracking { _ = h.bridge.forkAncestors(of: 2, on: devbox) } onChange: { forkInv.count += 1 }
        withObservationTracking { _ = h.bridge.secretsWithoutValue(on: devbox) } onChange: { secInv.count += 1 }
        h.stageProjection(PresenterTestWire.projection(
            history: h1, seq: 2,
            computers: [PresenterTestWire.computerRow(id: 1, name: "parent", state: .stopped)]),
            on: devbox)
        #expect(forkInv.count == 1 && secInv.count == 1)

        await h.close()
    }

    /// Verifies `PresenterBridge` Wave 0A methods end-to-end against a real engine process.
    @Test func aBridgeReadsWave0AFieldsFromAnEngine() async throws {
        try await Engines.run(["": .local]) { on in
            let bridge = on.bridge
            let main = try #require(try await on.done(.setUpComputer(name: "main", networkMode: .limited)).computer)
            _ = try await on.done(.start(computer: main))
            let cp1 = try #require(try await on.done(.createCheckpoint(computer: main, name: "one")).checkpoint)
            #expect(try on.engines[""]?.command(#"record \#(main) fact file_change {"path":"/work/a.txt","op":"write"}"#) == "ok")
            #expect(try on.engines[""]?.command(#"record \#(main) fact gap {"reason":"dropped"}"#) == "ok")
            let cp2 = try #require(try await on.done(.createCheckpoint(computer: main, name: "two")).checkpoint)
            #expect(try on.engines[""]?.command(#"record \#(main) fact file_change {"path":"/work/b.txt","op":"write"}"#) == "ok")

            let window = WindowState(host: .local)
            window.reconcile(with: bridge.projection)
            #expect(window.openReceipt(for: main, from: cp1, to: cp2, in: bridge.projection))
            bridge.readRecords(true, for: UUID())
            try window.syncView(to: bridge)

            try await waitUntil("sinceCheckpoint and grainGaps reflect recorded lines") {
                (try? bridge.sinceCheckpoint(computer: main).fileChangeLines.count) == 1
                    && (try? bridge.grainGaps(computer: main).gapTimes.count) == 1
            }
            let since = try bridge.sinceCheckpoint(computer: main)
            #expect(since.checkpoint == cp2 && since.fileChangeLines.first?.fields["path"]?.stringValue == "/work/b.txt")
            #expect(try bridge.grainGaps(computer: main).gapTimes.count == 1)

            let receiptPage = try bridge.recordRows(PresenterRecordWindow(computer: main, scope: .init(from: cp1, to: cp2), count: 50))
            #expect(receiptPage.receiptStatus == .cut && receiptPage.segments.count == 1 && receiptPage.segments[0].name == "main")

            try await waitUntil("history carries computer_names and record_of") {
                let h = try? bridge.historyRows(count: 20)
                return h?.computerNames[main] == "main" && h?.rows.contains { $0.recordOf == main && $0.lineSeq != nil } == true
            }

            try bridge.verifyRecord(computer: main)
            try bridge.verifyEngineRecord()
            #expect(bridge.engineIntegrityFailure() == nil && bridge.damagedAncestor(of: main) == nil)
        }
    }

    /// Raw presenter wire calls refuse `search` longer than 256 UTF-8 bytes in both `TestPresenterBackend`
    /// and the real Zig `PresenterHandle`, while `WindowState` clamps cleanly on UTF-8 boundaries,
    /// clears `recordFilter` on navigation and history changes, and never mutates state on a failed `show`.
    @Test func oversizedRecordSearchRefusedByWireAndClampedAndClearedByWindowState() async throws {
        let exact256 = String(repeating: "a", count: 256)
        let over257 = String(repeating: "a", count: 257)
        let emojiBoundary = String(repeating: "a", count: 254) + "🔥漢" + String(repeating: "z", count: 40)
        let cjkExact = String(repeating: "b", count: 253) + "漢🔥" + String(repeating: "q", count: 20)
        let remote = HostID.remote("studio")

        // 1. TestPresenterBackend enforces 256-byte cap on raw show and record_rows.
        let h = try PresenterHarness(hosts: [.local, remote])
        let h1 = PresenterTestWire.historyHex(1)
        let h2 = PresenterTestWire.historyHex(2)
        h.stageProjection(PresenterTestWire.projection(
            history: h1, seq: 1,
            computers: [
                PresenterTestWire.computerRow(id: 1, name: "alpha", state: .running),
                PresenterTestWire.computerRow(id: 2, name: "beta", state: .running),
            ]), on: .local)
        h.stageProjection(PresenterTestWire.projection(
            history: h1, seq: 1,
            computers: [PresenterTestWire.computerRow(id: 10, name: "remote-box", state: .running)]), on: remote)
        h.backend.modifyRecord(host: 0, computer: 1) { rec in
            rec.rows = [PresenterTestWire.recordRow(seq: 1, computer: 1, timeNs: 1_000, kind: "model_call", fields: ["model": .string("m1")])]
        }

        try h.bridge.show(PresenterView(computer: 1, record: PresenterRecordFilter(search: exact256)), on: .local)
        _ = try h.bridge.recordRows(PresenterRecordWindow(computer: 1, filter: PresenterRecordFilter(search: exact256), count: 10), on: .local)
        #expect(throws: RavineError.failed(.invalidArgument, message: "invalid_argument")) {
            try h.bridge.show(PresenterView(computer: 1, record: PresenterRecordFilter(search: over257)), on: .local)
        }
        #expect(throws: RavineError.failed(.invalidArgument, message: "invalid_argument")) {
            _ = try h.bridge.recordRows(PresenterRecordWindow(computer: 1, filter: PresenterRecordFilter(search: over257), count: 10), on: .local)
        }

        // 2. WindowState clamps multi-byte UTF-8 cleanly and never poisons host switching.
        let wLocal = h.window
        let wRemote = h.window(for: remote)
        wLocal.openComputer(1, in: h.bridge.projection(of: .local))
        try wLocal.syncView(to: h.bridge, host: .local, record: PresenterRecordFilter(search: emojiBoundary))
        #expect(wLocal.recordFilter.search == String(repeating: "a", count: 254))
        #expect(wLocal.recordFilter.search.utf8.count == 254)
        #expect(h.backend.lastShownView?["record"]?["search"]?.stringValue == String(repeating: "a", count: 254))

        try wLocal.syncView(to: h.bridge, host: .local, record: PresenterRecordFilter(search: cjkExact))
        #expect(wLocal.recordFilter.search == String(repeating: "b", count: 253) + "漢")
        #expect(wLocal.recordFilter.search.utf8.count == 256)

        // ZWJ grapheme cluster straddling 256 stays intact; pathological >256-byte single cluster falls back to scalars.
        let zwjStraddle = String(repeating: "x", count: 240) + "👨‍👩‍👧‍👦" + "tail"
        #expect(PresenterRecordFilter.clampedSearch(zwjStraddle) == String(repeating: "x", count: 240))
        let singleHugeCluster = "a" + String(repeating: "\u{0301}", count: 160)
        let clampedCluster = PresenterRecordFilter.clampedSearch(singleHugeCluster)
        #expect(!clampedCluster.isEmpty && clampedCluster.utf8.count <= 256 && singleHugeCluster.unicodeScalars.starts(with: clampedCluster.unicodeScalars))

        // Direct mutation with oversized search still clamps before wire show & multi-host round-trip.
        wLocal.recordFilter = PresenterRecordFilter(search: emojiBoundary)
        try wRemote.syncView(to: h.bridge, host: remote)
        try wLocal.syncView(to: h.bridge, host: .local)
        #expect((h.backend.lastShownView?["record"]?["search"]?.stringValue?.utf8.count ?? 999) <= 256)

        // Failed bridge.show does not poison WindowState properties.
        try wLocal.syncView(to: h.bridge, host: .local, record: PresenterRecordFilter(search: "clean"), selected: .line(7), docks: [PresenterAsk.secrets])
        h.backend.setShowHandler { _ throws(RavineError) in throw .failed(.invalidArgument, message: "injected") }
        #expect(throws: RavineError.failed(.invalidArgument, message: "injected")) {
            try wLocal.syncView(
                to: h.bridge, host: .local,
                record: PresenterRecordFilter(search: "rejected"), selected: .line(99), docks: [PresenterAsk.extensions])
        }
        h.backend.setShowHandler(nil)
        #expect(wLocal.recordFilter.search == "clean")
        #expect(wLocal.selectedRecordSeq == 7)
        #expect(wLocal.activeDocks == [PresenterAsk.secrets])

        // Leaving computer (switching computer, Overview, or history reset) clears recordFilter.
        wLocal.openComputer(2, in: h.bridge.projection(of: .local))
        #expect(wLocal.recordFilter == PresenterRecordFilter())
        try wLocal.syncView(to: h.bridge, host: .local, record: PresenterRecordFilter(search: "beta-needle"))
        #expect(wLocal.recordFilter.search == "beta-needle")
        wLocal.showOverview()
        #expect(wLocal.recordFilter == PresenterRecordFilter())
        #expect(wLocal.presenterView().record == PresenterRecordFilter())
        wLocal.recordFilter = PresenterRecordFilter(search: emojiBoundary)
        #expect(wLocal.presenterView().record == PresenterRecordFilter(), "Overview never embeds a record filter")
        try wLocal.syncView(to: h.bridge, host: .local)

        wLocal.openComputer(1, in: h.bridge.projection(of: .local))
        try wLocal.syncView(to: h.bridge, host: .local, record: PresenterRecordFilter(search: "old-history"))
        h.stageProjection(PresenterTestWire.projection(
            history: h2, seq: 1,
            computers: [PresenterTestWire.computerRow(id: 1, name: "alpha", state: .running)]), on: .local)
        #expect(wLocal.recordFilter == PresenterRecordFilter(), "history reset clears recordFilter")
        await h.close()

        // 3. Real Zig PresenterHandle + ravine-e2e-engine agrees 1:1 on raw 256 vs 257 bytes.
        try await Engines.run(["local": .local]) { on in
            let cid = try #require(try await on.done(.setUpComputer(name: "cap-box", networkMode: .limited)).computer)
            try on.bridge.show(PresenterView(computer: cid, record: PresenterRecordFilter(search: exact256)))
            _ = try on.bridge.recordRows(PresenterRecordWindow(computer: cid, filter: PresenterRecordFilter(search: exact256), count: 10))
            do {
                try on.bridge.show(PresenterView(computer: cid, record: PresenterRecordFilter(search: over257)))
                Issue.record("expected real PresenterHandle.show to refuse >256-byte search")
            } catch let error as RavineError {
                #expect(error.code == .invalidArgument)
            }
            do {
                _ = try on.bridge.recordRows(PresenterRecordWindow(computer: cid, filter: PresenterRecordFilter(search: over257), count: 10))
                Issue.record("expected real PresenterHandle.recordRows to refuse >256-byte search")
            } catch let error as RavineError {
                #expect(error.code == .invalidArgument)
            }
        }
    }
}

/// Engine programs, each on data of its own, followed by one bridge.
@MainActor private final class Engines {
    let bridge: PresenterBridge
    let folders: [String: E2EFolder]
    private(set) var engines: [String: EngineProcess] = [:]

    private init(_ hosts: [String: HostID]) throws {
        folders = try hosts.mapValues { _ in try E2EFolder() }
        for (name, folder) in folders { engines[name] = try EngineProcess(.mock, dataDirectory: folder.data) }
        let folders = folders
        bridge = try PresenterBridge(hosts: hosts.sorted { $0.key < $1.key }.map { ($0.value, .local(dataDirectory: folders[$0.key]!.data)) })
    }

    static func run(_ hosts: [String: HostID], _ body: (Engines) async throws -> Void) async throws {
        let on = try Engines(hosts)
        var failure: (any Error)?
        do {
            try await waitUntil("every engine is followed") { hosts.values.allSatisfy { on.bridge.host($0)?.connectionState == .live } && on.bridge.projection != nil }
            try await body(on)
        } catch { failure = error }
        try? await on.bridge.close()
        for engine in on.engines.values { engine.terminate() }
        for folder in on.folders.values { try folder.remove() }
        if let failure { throw failure }
    }

    func start(_ name: String) throws { engines[name] = try EngineProcess(.mock, dataDirectory: folders[name]!.data) }

    /// Asks the host shown for `action`, and waits until it is shown done.
    func done(_ action: UserAction, history: String? = nil) async throws -> RavineAcceptedResult {
        let asked = try bridge.act(action, history: history)
        guard case .started(let id) = asked else { throw E2EFailure("\(action.kind) was not started: \(asked)") }
        try await waitUntil("\(action.kind) ended") { if case .ended? = bridge.actions[id] { true } else { false } }
        guard case .ended(let ended)? = bridge.actions[id], case .done(let accepted) = ended.end else {
            throw E2EFailure("\(action.kind) ended \(String(describing: bridge.actions[id]))")
        }
        return accepted
    }
}
