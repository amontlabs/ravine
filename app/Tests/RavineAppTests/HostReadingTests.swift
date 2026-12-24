import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// Explicit hosts and traffic reading (`explicit-hosts-and-reading`): reading is a setting of
// its own, nothing is turned on that the person did not tick, and attaching a secret sends what
// was ticked one step at a time, each once the one before it is done.

@Suite struct AttachNeedsTests {
    @Test func limitedNeedsAllowingAndReadingOfWhatIsMissing() {
        let needs = AttachNeeds(
            secretHosts: ["github.com", "api.github.com"], mode: .limited, allowed: ["github.com"],
            readHosts: ["api.github.com"])
        #expect(needs.allow == ["api.github.com"])
        #expect(needs.read == ["github.com"])
        #expect(!needs.closed && !needs.isEmpty)
    }

    @Test func openNeedsOnlyReadingAndAllowsNothing() {
        let needs = AttachNeeds(secretHosts: ["api.stripe.com"], mode: .open, allowed: [], readHosts: [])
        #expect(needs.allow.isEmpty)
        #expect(needs.read == ["api.stripe.com"])
        #expect(!needs.closed)
    }

    /// Closed: a warning, and still the box for reading; allowing is not offered, as closed
    /// reaches no host at all.
    @Test func closedWarnsAndOffersReadingOnly() {
        let needs = AttachNeeds(secretHosts: ["api.anthropic.com"], mode: .closed, allowed: [], readHosts: [])
        #expect(needs.closed)
        #expect(needs.allow.isEmpty)
        #expect(needs.read == ["api.anthropic.com"])
        let read = AttachNeeds(secretHosts: ["api.anthropic.com"], mode: .closed, allowed: [], readHosts: ["api.anthropic.com"])
        #expect(read.closed && !read.isEmpty, "the closed warning stays when nothing else is needed")
    }

    @Test func nothingIsNeededWhenEveryHostIsAllowedAndRead() {
        let needs = AttachNeeds(
            secretHosts: ["a.example", "a.example"], mode: .limited, allowed: ["a.example"], readHosts: ["a.example"])
        #expect(needs.isEmpty)
    }

    /// Allow, then read, then attach; a box left unticked adds no step.
    @Test func stepsAreAllowThenReadThenAttachAndOnlyWhatWasTicked() {
        let needs = AttachNeeds(
            secretHosts: ["github.com", "api.github.com"], mode: .limited, allowed: [], readHosts: [])
        let all = needs.steps(secret: 4, computer: 1, envVar: "GITHUB_TOKEN", allow: true, read: true)
        #expect(all.map(\.kind) == [.allowHost, .allowHost, .readHost, .readHost, .attachSecret])
        #expect(all.map(\.key).prefix(2) == [.host(computer: 1, host: "github.com"), .host(computer: 1, host: "api.github.com")])

        let none = needs.steps(secret: 4, computer: 1, envVar: "GITHUB_TOKEN", allow: false, read: false)
        #expect(none.map(\.kind) == [.attachSecret], "nothing is turned on without its box")

        let readOnly = needs.steps(secret: 4, computer: 1, envVar: "GITHUB_TOKEN", allow: false, read: true)
        #expect(readOnly.map(\.kind) == [.readHost, .readHost, .attachSecret])
    }
}

@Suite struct HostReadingActionTests {
    @Test func readAndUnreadShowAsTheirOwnGhosts() {
        #expect(UserAction.readHost(computer: 1, host: "a.example").ghostIntent == .readHost("a.example"))
        #expect(UserAction.unreadHost(computer: 1, host: "a.example").ghostIntent == .unreadHost("a.example"))
        let actions = [
            ActionUnderWay(
                id: ActionID(value: 1), key: .host(computer: 1, host: "a.example"), kind: .readHost, connectionId: 1,
                phase: .sending, intent: .readHost("a.example")),
            ActionUnderWay(
                id: ActionID(value: 2), key: .host(computer: 1, host: "b.example"), kind: .unreadHost, connectionId: 1,
                phase: .sending, intent: .unreadHost("b.example")),
            ActionUnderWay(
                id: ActionID(value: 3), key: .host(computer: 2, host: "c.example"), kind: .readHost, connectionId: 1,
                phase: .sending, intent: .readHost("c.example")),
        ]
        let ghosts = BoundaryGhosts(actions: actions, computer: 1, ports: [])
        #expect(ghosts.reading == ["a.example"])
        #expect(ghosts.unreading == ["b.example"])
        #expect(ghosts.allowing.isEmpty)
    }

    /// Turning reading on is reverted by turning it off, and the other way round, while the
    /// state shown still has what the entry did.
    @Test func historyRevertsReadingBothWays() {
        let h = HistoryTests.h
        let list: [(RavineEventKind, [String: Any])] = [
            HistoryTests.added(1, "dev-box", state: "stopped"),
            (.hostRead, ["computer": 1, "host": "a.example"]),
            (.hostUnread, ["computer": 1, "host": "b.example"]),
        ]
        var p = FakeState(history: h, seq: 3)
        p.computers = [.init(id: 1, name: "dev-box", state: .stopped, networkMode: .open, readHosts: ["a.example"])]
        let entries = HistoryTests.build(list, projection: p)
        #expect(entries[1].title == "Turned reading on for a.example on dev-box")
        #expect(entries[1].revert == HistoryRevertAction(history: h, call: .unreadHost(computer: 1, host: "a.example")))
        #expect(entries[2].title == "Turned reading off for b.example on dev-box")
        #expect(entries[2].revert == HistoryRevertAction(history: h, call: .readHost(computer: 1, host: "b.example")))
        #expect(entries[1].revert?.action.kind == .unreadHost && entries[2].revert?.action.kind == .readHost)

        // Once the state no longer has what an entry did, it offers nothing.
        p.computers[0].readHosts = ["b.example"]
        let moved = HistoryTests.build(list, projection: p)
        #expect(moved[1].revert == nil && moved[2].revert == nil)
    }
}

/// The attach of a secret with what it needs, on the real store against `FakeEngine`.
@Suite @MainActor struct AttachSequenceTests {
    struct Setup {
        let h: Harness
        let computer: UInt64
        let secret: UInt64
    }

    /// A limited computer, and a secret for `hosts`.
    func setup(mode: NetworkMode = .limited, hosts: [String] = ["api.stripe.com"]) async throws -> Setup {
        let h = Harness()
        try await h.start()
        h.engine.autoFinish = true
        await h.store.submitAnswered(.setUpComputer(name: "dev-box", networkMode: mode))
        await h.store.submitAnswered(.addSecret(name: "stripe", allowedHosts: hosts, value: SecretBytes(copying: Array("v".utf8))))
        h.engine.autoFinish = false
        try await h.converge("set up")
        let c = try #require(h.store.projection?.computers.first { $0.name == "dev-box" }?.id)
        let s = try #require(h.store.projection?.secrets.first { $0.name == "stripe" }?.id)
        return Setup(h: h, computer: c, secret: s)
    }

    func steps(_ s: Setup, allow: Bool, read: Bool) throws -> [UserAction] {
        let p = try #require(s.h.store.projection)
        let row = try #require(p.computer(s.computer))
        let secret = try #require(p.secrets.first { $0.id == s.secret })
        return AttachNeeds(secret: secret, computer: row, rules: p.rules)
            .steps(secret: s.secret, computer: s.computer, envVar: "STRIPE_KEY", allow: allow, read: read)
    }

    /// Each step starts only once the one before it is done: never two at once.
    @Test func ticksAreSentOneAtATimeInOrderThenTheAttach() async throws {
        let s = try await setup()
        let h = s.h
        let before = h.engine.locked { h.engine.startedKinds.count }
        let id = h.store.submitInOrder(try steps(s, allow: true, read: true), history: h.store.projection?.history)
        let started = { h.engine.locked { Array(h.engine.startedKinds.dropFirst(before)) } }

        for (n, kind) in [OperationKind.allowHost, .readHost, .attachSecret].enumerated() {
            try await h.eventually("\(kind) started") { started().count == n + 1 }
            #expect(started() == Array([OperationKind.allowHost, .readHost, .attachSecret].prefix(n + 1)))
            #expect(h.engine.runningOps.count == 1, "one step at a time")
            // The next step waits while this one runs.
            try await Task.sleep(for: .milliseconds(30))
            #expect(started().count == n + 1)
            h.engine.finishAll()
        }
        try await h.eventually("sequence done") { h.store.sequences[id]?.isDone == true }
        try await h.converge("attached")
        let row = try #require(h.store.projection?.computer(s.computer))
        #expect(row.hosts.contains("api.stripe.com") && row.readHosts == ["api.stripe.com"])
        #expect(h.store.projection?.attachments.contains { $0.secret == s.secret && $0.computer == s.computer } == true)
        h.checkConverged()
        await h.stop()
    }

    /// Unticked, nothing is allowed or read: only the attach is sent.
    @Test func nothingUntickedIsTurnedOn() async throws {
        let s = try await setup()
        let h = s.h
        let before = h.engine.locked { h.engine.startedKinds.count }
        h.engine.autoFinish = true
        let id = h.store.submitInOrder(try steps(s, allow: false, read: false), history: h.store.projection?.history)
        try await h.eventually("sequence done") { h.store.sequences[id]?.isDone == true }
        try await h.converge("attached")
        #expect(h.engine.locked { Array(h.engine.startedKinds.dropFirst(before)) } == [.attachSecret])
        let row = try #require(h.store.projection?.computer(s.computer))
        #expect(row.hosts.isEmpty && row.readHosts.isEmpty)
        await h.stop()
    }

    /// A step that fails stops the rest: the attach is never sent.
    @Test func aFailedStepStopsEverythingAfterIt() async throws {
        let s = try await setup()
        let h = s.h
        let before = h.engine.locked { h.engine.startedKinds.count }
        let id = h.store.submitInOrder(try steps(s, allow: true, read: true), history: h.store.projection?.history)
        try await h.eventually("allow started") { h.engine.runningOps.count == 1 }
        h.engine.finishAll(outcome: .failed(.driverFailed))
        try await h.eventually("sequence stopped") {
            if case .stopped(0, .ended(.failed(.driverFailed)))? = h.store.sequences[id]?.phase { return true }
            return false
        }
        try await h.converge("after the failure")
        try await Task.sleep(for: .milliseconds(30))
        #expect(h.engine.locked { Array(h.engine.startedKinds.dropFirst(before)) } == [.allowHost])
        let row = try #require(h.store.projection?.computer(s.computer))
        #expect(row.readHosts.isEmpty)
        #expect(h.store.projection?.attachments.isEmpty == true)
        await h.stop()
    }

    /// Why a host could not be read goes once another client turned its reading on.
    @Test func whyAHostWasNotReadGoesOnceItIsRead() async throws {
        let s = try await setup(mode: .open)
        let h = s.h
        let key = ActionKey.host(computer: s.computer, host: "api.stripe.com")
        h.engine.autoFinish = true
        h.engine.autoOutcome = .failed(.driverFailed)
        await h.store.submitAnswered(.readHost(computer: s.computer, host: "api.stripe.com"))
        try await h.eventually("failed") { h.store.lastProblem(key) != nil }
        h.engine.autoOutcome = .done
        _ = try h.engine.locked { try h.engine.readHost(s.computer, "api.stripe.com") }
        h.engine.finishAll()
        try await h.converge("read by another client")
        #expect(h.store.projection?.computer(s.computer)?.readHosts == ["api.stripe.com"])
        #expect(h.store.lastProblem(key) == nil)
        await h.stop()
    }

    /// Reading is turned on and off by its own actions, and History reverts each.
    @Test func readingIsItsOwnSettingAndRevertsFromHistory() async throws {
        let s = try await setup(mode: .open)
        let h = s.h
        h.engine.autoFinish = true
        let read = try #require(await h.store.submitAnswered(.readHost(computer: s.computer, host: "api.stripe.com")))
        try await h.eventually("read") { endOf(h, read)?.isDone == true }
        try await h.converge("read shown")
        var row = try #require(h.store.projection?.computer(s.computer))
        #expect(row.readHosts == ["api.stripe.com"])
        #expect(row.hosts.isEmpty, "reading allows nothing")

        let entry = try #require(h.store.historyEntries.first { $0.title.hasPrefix("Turned reading on") })
        let revert = try #require(entry.revert)
        #expect(revert.call == .unreadHost(computer: s.computer, host: "api.stripe.com"))
        let undone = try #require(await h.store.submitRevertAnswered(revert))
        try await h.eventually("unread") { endOf(h, undone)?.isDone == true }
        try await h.converge("unread shown")
        row = try #require(h.store.projection?.computer(s.computer))
        #expect(row.readHosts.isEmpty)
        await h.stop()
    }

    /// The closed warning is shown for a closed computer, and the attach is still the person's
    /// to send: nothing opens the network.
    @Test func closedComputerKeepsItsModeWhenASecretIsAttached() async throws {
        let s = try await setup(mode: .closed)
        let h = s.h
        let p = try #require(h.store.projection)
        let needs = AttachNeeds(secret: try #require(p.secrets.first), computer: try #require(p.computer(s.computer)), rules: p.rules)
        #expect(needs.closed && needs.allow.isEmpty)
        h.engine.autoFinish = true
        let id = h.store.submitInOrder(
            needs.steps(secret: s.secret, computer: s.computer, envVar: "STRIPE_KEY", allow: true, read: true),
            history: p.history)
        try await h.eventually("sequence done") { h.store.sequences[id]?.isDone == true }
        try await h.converge("attached")
        let row = try #require(h.store.projection?.computer(s.computer))
        #expect(row.networkMode == .closed)
        #expect(row.hosts.isEmpty && row.readHosts == ["api.stripe.com"])
        await h.stop()
    }
}

/// An attach the engine would refuse is found before anything is sent: no host is allowed or
/// read for a secret that cannot be attached.
@Suite @MainActor struct AttachPreconditionTests {
    @Test func variablesAreCheckedAsTheEngineChecksThem() {
        for good in ["STRIPE_KEY", "_X", "A1", String(repeating: "A", count: 63)] {
            #expect(TextKind.envVar.takes(good), "\(good)")
        }
        for bad in ["", "1KEY", "stripe_key", "STRIPE-KEY", "STRIPE KEY", "ÉKEY", String(repeating: "A", count: 64)] {
            #expect(!TextKind.envVar.takes(bad), "\(bad)")
        }
    }

    @Test func aComputerBeingMadeOrDroppedTakesNoAttach() {
        for state in ComputerState.allCases {
            var p = FakeState(history: HistoryTests.h, seq: 1)
            p.computers = [.init(id: 1, name: "dev-box", state: state, networkMode: .limited)]
            p.secrets = [.init(id: 2, name: "stripe", hosts: ["api.stripe.com"])]
            let projection = Wire.decode(RavineProjection.self, Wire.json(p))
            let why = AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: projection)
            #expect(why == ((state == .settingUp || state == .dropping) ? .computerBusy : nil), "\(state)")
        }
    }

    /// A state with computers 1 and 3, secret 2, `attached` attachments and `attaching`
    /// attaches under way on computer 3, and the operations `others`.
    func projection(attached: Int = 0, attaching: Int = 0, others: [FakeState.Operation] = []) -> RavineProjection {
        var p = FakeState(history: HistoryTests.h, seq: 1)
        p.computers = [
            .init(id: 1, name: "dev-box", state: .running, networkMode: .limited),
            .init(id: 3, name: "other", state: .running, networkMode: .limited),
        ]
        p.secrets = [.init(id: 2, name: "stripe", hosts: ["api.stripe.com"])]
        p.attachments = (0..<attached).map { i in
            Wire.decode(AttachmentRow.self, ["secret": 1000 + i, "computer": 3, "env_var": "K\(i)"] as [String: Any])
        }
        p.operations = (0..<attaching).map { .init(id: 500 + UInt64($0), computer: 3, kind: .attachSecret) } + others
        return Wire.decode(RavineProjection.self, Wire.json(p))
    }

    /// As the core: the attachments and the attaches under way, on every computer, fill one
    /// table of `limits.secret_attachments` rows.
    @Test func attachmentsAndAttachesUnderWayFillOneTable() {
        let max = 256
        let cases: [(attached: Int, attaching: Int, why: AttachRefusal?)] = [
            (max - 1, 0, nil), (max, 0, .attachmentsFull), (max - 1, 1, .attachmentsFull), (0, max, .attachmentsFull),
        ]
        for c in cases {
            let p = projection(attached: c.attached, attaching: c.attaching)
            #expect(AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: p) == c.why, "\(c)")
        }
    }

    /// As the core: a computer holds 32 secrets at most, however much room the table has.
    @Test func aComputerWith32SecretsTakesNoOther() {
        #expect(AttachNeeds.refusal(secret: 2, computer: 3, envVar: "STRIPE_KEY", in: projection(attached: 31)) == nil)
        #expect(AttachNeeds.refusal(secret: 2, computer: 3, envVar: "STRIPE_KEY", in: projection(attached: 32)) == .computerFull)
        // Contrast: another computer takes it.
        #expect(AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: projection(attached: 32)) == nil)
    }

    /// As the core: an attach is one more operation, so a full table of them refuses it, whatever
    /// those operations are.
    @Test func aFullTableOfOperationsRefusesTheAttach() {
        let max = 128
        let busy = { (n: Int) in (0..<n).map { FakeState.Operation(id: 900 + UInt64($0), computer: 3, kind: .createCheckpoint) } }
        #expect(AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: projection(others: busy(max - 1))) == nil)
        #expect(
            AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: projection(others: busy(max))) == .operationsFull)
    }

    /// The projection shows an operation's computer and kind, not its secret or variable: an
    /// attach or detach under way on the computer, or a secret being deleted, may be one the
    /// core refuses this attach for, so nothing is sent until it ends.
    @Test func aSecretChangeUnderWayHoldsTheAttach() {
        let cases: [(op: FakeState.Operation, why: AttachRefusal?)] = [
            (.init(id: 9, computer: 1, kind: .attachSecret), .secretChangeUnderWay),
            (.init(id: 9, computer: 1, kind: .detachSecret), .secretChangeUnderWay),
            (.init(id: 9, computer: nil, kind: .deleteSecret), .secretChangeUnderWay),
            (.init(id: 9, computer: 3, kind: .detachSecret), nil),
            (.init(id: 9, computer: 1, kind: .readHost), nil),
        ]
        for c in cases {
            let p = projection(others: [c.op])
            #expect(AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: p) == c.why, "\(c.op)")
        }
        // An attach under way elsewhere counts against the table only.
        #expect(AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: projection(attaching: 1)) == nil)
    }

    /// With another attach under way on the computer, an attach with both boxes ticked stops
    /// at its first step and the engine starts nothing: no host is allowed or read for it.
    @Test func anAttachUnderWayOnTheComputerSendsNothing() async throws {
        let s = try await AttachSequenceTests().setup()
        let h = s.h
        h.engine.autoFinish = true
        await h.store.submitAnswered(.addSecret(name: "gh", allowedHosts: ["api.github.com"], value: SecretBytes(copying: Array("v".utf8))))
        try await h.converge("second secret")
        h.engine.autoFinish = false
        let gh = try #require(h.store.projection?.secrets.first { $0.name == "gh" }?.id)
        let other = try h.engine.connect()
        _ = try other.secretsAttach(secret: gh, computer: s.computer, envVar: "GH_TOKEN")
        try await h.eventually("attach under way") { h.store.projection?.operations.contains { $0.kind == .attachSecret } == true }

        let before = h.engine.locked { h.engine.startedKinds.count }
        let id = h.store.submitAttach(
            secret: s.secret, computer: s.computer, envVar: "STRIPE_KEY", allow: true, read: true,
            history: h.store.projection?.history)
        #expect(h.store.sequences[id]?.phase == .stopped(step: 0, .notStarted(.attachRefused(.secretChangeUnderWay))))
        #expect(h.store.text(of: h.store.sequences[id]) == AttachRefusal.secretChangeUnderWay.text)
        try await Task.sleep(for: .milliseconds(30))
        #expect(h.engine.locked { h.engine.startedKinds.count } == before, "something was sent")
        let row = try #require(h.engine.locked { h.engine.state.computers.first { $0.id == s.computer } })
        #expect(row.hosts.isEmpty && row.readHosts.isEmpty, "no host newly allowed or read")
        h.engine.finishAll()
        other.close()
        await h.stop()
    }

    /// Each refusal, with both boxes ticked: the sequence stops at its first step, says why,
    /// and the engine starts nothing.
    @Test func aRefusedAttachAllowsAndReadsNothing() async throws {
        let s = try await AttachSequenceTests().setup()
        let h = s.h
        h.engine.autoFinish = true
        await h.store.submitAnswered(.addSecret(name: "gh", allowedHosts: ["api.github.com"], value: SecretBytes(copying: Array("v".utf8))))
        try await h.converge("second secret")
        let gh = try #require(h.store.projection?.secrets.first { $0.name == "gh" }?.id)
        let taken = h.store.submitAttach(
            secret: gh, computer: s.computer, envVar: "TAKEN_KEY", allow: false, read: false, history: h.store.projection?.history)
        try await h.eventually("gh attached") { h.store.sequences[taken]?.isDone == true }
        try await h.converge("gh attached")
        h.engine.autoFinish = false

        let cases: [(secret: UInt64, computer: UInt64, env: String, why: AttachRefusal)] = [
            (s.secret, s.computer, "stripe-key", .invalidEnvVar),
            (s.secret, s.computer, "1KEY", .invalidEnvVar),
            (s.secret, s.computer, "TAKEN_KEY", .envVarTaken),
            (gh, s.computer, "OTHER_KEY", .alreadyAttached),
            (s.secret, 999, "STRIPE_KEY", .unknownComputer),
            (999, s.computer, "STRIPE_KEY", .unknownSecret),
        ]
        for c in cases {
            let before = h.engine.locked { h.engine.startedKinds.count }
            let id = h.store.submitAttach(
                secret: c.secret, computer: c.computer, envVar: c.env, allow: true, read: true,
                history: h.store.projection?.history)
            #expect(h.store.sequences[id]?.phase == .stopped(step: 0, .notStarted(.attachRefused(c.why))), "\(c.why)")
            #expect(h.store.text(of: h.store.sequences[id]) == c.why.text)
            try await Task.sleep(for: .milliseconds(30))
            #expect(h.engine.locked { h.engine.startedKinds.count } == before, "\(c.why): something was sent")
            #expect(h.store.actions.underWay.isEmpty)
        }
        let row = try #require(h.engine.locked { h.engine.state.computers.first { $0.id == s.computer } })
        #expect(row.hosts.isEmpty && row.readHosts.isEmpty, "no host newly allowed or read")

        // The same attach, once it can be made, sends what was ticked and then the attach.
        h.engine.autoFinish = true
        let ok = h.store.submitAttach(
            secret: s.secret, computer: s.computer, envVar: "STRIPE_KEY", allow: true, read: true,
            history: h.store.projection?.history)
        try await h.eventually("attached") { h.store.sequences[ok]?.isDone == true }
        try await h.converge("attached")
        let after = try #require(h.store.projection?.computer(s.computer))
        #expect(after.hosts == ["api.stripe.com"] && after.readHosts == ["api.stripe.com"])
        await h.stop()
    }
}

/// `FakeEngine` answers read, unread and the other policy changes as the core does, so the
/// store's tests run against the engine's rules.
@Suite @MainActor struct FakeEnginePolicyParityTests {
    func setup() async throws -> (Harness, UInt64, any RavineClientProtocol) {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer(mode: .limited)
        return (h, c, try h.engine.connect())
    }

    func row(_ h: Harness, _ c: UInt64) -> FakeState.Computer? {
        h.engine.locked { h.engine.state.computers.first { $0.id == c } }
    }

    func refused(_ call: () throws(RavineError) -> RavineAcceptedResult) -> Bool {
        do {
            _ = try call()
            return false
        } catch {
            if case .failed(.operationUnderWay, _) = error { return true }
            return false
        }
    }

    /// As the core: the host leaves the read list and `host_unread` is written when unread is
    /// called, before its operation starts; the operation's end adds nothing.
    @Test func unreadTakesTheHostOffAtCallTime() async throws {
        let (h, c, client) = try await setup()
        h.engine.autoFinish = true
        _ = try client.networkReadHost(computer: c, host: "a.example")
        h.engine.autoFinish = false
        #expect(row(h, c)?.readHosts == ["a.example"])

        let before = h.engine.locked { h.engine.eventKinds.count }
        let unread = try client.networkUnreadHost(computer: c, host: "a.example")
        #expect(unread.op != nil)
        #expect(h.engine.runningOps.count == 1, "the operation is still under way")
        #expect(row(h, c)?.readHosts == [], "off the list at call time")
        #expect(h.engine.locked { Array(h.engine.eventKinds.dropFirst(before)) } == [.hostUnread, .operationStarted])

        h.engine.finishAll()
        #expect(h.engine.locked { Array(h.engine.eventKinds.dropFirst(before)) } == [.hostUnread, .operationStarted, .operationFinished])
        // A second unread finds nothing to take off.
        #expect(try client.networkUnreadHost(computer: c, host: "a.example").op == nil)
        client.close()
        await h.stop()
    }

    /// As the core (`pendingReadHost`): while a host is being read or unread on a computer,
    /// reading or unreading that same host there is refused; another host is not held by it.
    @Test func aHostBeingReadOrUnreadTakesNoOtherReadingChange() async throws {
        let (h, c, client) = try await setup()
        h.engine.autoFinish = true
        _ = try client.networkReadHost(computer: c, host: "a.example")
        h.engine.autoFinish = false

        #expect(try client.networkUnreadHost(computer: c, host: "a.example").op != nil)
        #expect(refused { () throws(RavineError) in try client.networkReadHost(computer: c, host: "a.example") })
        #expect(try client.networkReadHost(computer: c, host: "b.example").op != nil)
        #expect(refused { () throws(RavineError) in try client.networkUnreadHost(computer: c, host: "b.example") })

        h.engine.finishAll()
        #expect(row(h, c)?.readHosts == ["b.example"])
        #expect(try client.networkReadHost(computer: c, host: "a.example").op != nil)
        h.engine.finishAll()
        #expect(try client.networkUnreadHost(computer: c, host: "b.example").op != nil)
        h.engine.finishAll()
        #expect(row(h, c)?.readHosts == ["a.example"])
        client.close()
        await h.stop()
    }

    /// While one widening of a computer's policy is under way, another is refused; a narrowing
    /// never is.
    @Test func aSecondWideningWaitsAndNarrowingsNever() async throws {
        let (h, c, client) = try await setup()
        h.engine.autoFinish = true
        _ = try client.networkAllowHost(computer: c, host: "x.example")
        _ = try client.networkReadHost(computer: c, host: "x.example")
        _ = try client.networkReadHost(computer: c, host: "y.example")
        h.engine.autoFinish = false

        #expect(try client.networkAllowHost(computer: c, host: "a.example").op != nil)
        #expect(refused { () throws(RavineError) in try client.networkAllowHost(computer: c, host: "b.example") })
        #expect(refused { () throws(RavineError) in try client.networkReadHost(computer: c, host: "b.example") })
        #expect(refused { () throws(RavineError) in try client.networkSetMode(computer: c, mode: .open) })

        #expect(try client.networkUnreadHost(computer: c, host: "x.example").op != nil)
        #expect(try client.networkRevokeHost(computer: c, host: "x.example").op != nil)
        #expect(try client.networkUnreadHost(computer: c, host: "y.example").op != nil)
        #expect(try client.networkSetMode(computer: c, mode: .closed).op != nil)

        h.engine.finishAll()
        // With nothing under way, a widening is taken again.
        #expect(try client.networkReadHost(computer: c, host: "b.example").op != nil)
        h.engine.finishAll()
        client.close()
        await h.stop()
    }
}

/// The dock's host list while a host is being unread, and the `hosts-and-reading` scenario of
/// `Fixtures/scenarios.json` (`hosts-and-reading`).
@Suite @MainActor struct HostListDockTests {
    /// Unread takes a host off the read list when it is called. One that is not allowed either
    /// leaves the list at once; it shows as a pending row until the helper confirms.
    @Test func aHostBeingUnreadStaysPendingUntilConfirmed() async throws {
        let h = Harness()
        try await h.start()
        h.engine.autoFinish = true
        await h.store.submitAnswered(.setUpComputer(name: "dev-box", networkMode: .open))
        try await h.converge("set up")
        let c = try #require(h.store.projection?.computers.first { $0.name == "dev-box" }?.id)
        await h.store.submitAnswered(.readHost(computer: c, host: "api.stripe.com"))
        try await h.converge("read")
        h.engine.autoFinish = false

        let unread = try #require(await h.store.submitAnswered(.unreadHost(computer: c, host: "api.stripe.com")))
        try await h.converge("unread called")
        let row = try #require(h.store.projection?.computer(c))
        #expect(row.readHosts.isEmpty && row.hosts.isEmpty, "off the list at call time")
        let rows = { () -> [BoundaryGhosts.PendingHost] in
            let row = h.store.projection?.computer(c)
            let allowed = Set(row?.hosts ?? []), listed = allowed.union(row?.readHosts ?? [])
            return BoundaryGhosts(actions: h.store.actions.underWay, computer: c, ports: [])
                .pendingHostRows(listed: listed)
        }
        #expect(rows() == [.init(progress: DesignCopy.Progress.unread, host: "api.stripe.com")])

        h.engine.finishAll()
        try await h.eventually("unread done") { endOf(h, unread)?.isDone == true }
        #expect(rows().isEmpty)
        await h.stop()
    }

    /// A host being unread that is still allowed keeps its own row: no pending row is added.
    @Test func anAllowedHostBeingUnreadKeepsItsRow() {
        var ghosts = BoundaryGhosts()
        ghosts.unreading = ["a.example", "b.example"]
        let rows = ghosts.pendingHostRows(listed: ["a.example"])
        #expect(rows == [.init(progress: DesignCopy.Progress.unread, host: "b.example")])
    }

    /// The engine says a narrower boundary at the call, before the helper cut a connection: a host revoked,
    /// a mode narrowed and a secret detached stay on their way until it confirms.
    @Test func aNarrowingStaysPendingUntilConfirmed() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .open)
        h.engine.autoFinish = true
        await h.store.submitAnswered(.allowHost(computer: c, host: "api.stripe.com"))
        try await h.converge("allowed")
        h.engine.autoFinish = false
        func ghosts() -> BoundaryGhosts { BoundaryGhosts(actions: h.store.actions.underWay, computer: c, ports: []) }
        func pending() -> [BoundaryGhosts.PendingHost] { ghosts().pendingHostRows(listed: Set(h.store.projection?.computer(c)?.hosts ?? [])) }
        #expect(pending().isEmpty)
        let revoked = try #require(await h.store.submitAnswered(.revokeHost(computer: c, host: "api.stripe.com")))
        try await h.converge("revoke called")
        #expect(h.store.projection?.computer(c)?.hosts.isEmpty == true, "off the list at call time")
        #expect(pending() == [.init(progress: DesignCopy.Progress.revoke, host: "api.stripe.com")])
        let closed = try #require(await h.store.submitAnswered(.setNetworkMode(computer: c, mode: .closed)))
        try await h.converge("closed called")
        let mode = try #require(h.store.projection?.computer(c)?.networkMode)
        #expect(mode == .closed)
        let dock = views(h, c).dock
        defer { dock.close() }
        let modes = try #require(dock.views(OpticalSegments<NetworkMode>.self).first)
        #expect(await dock.settle { modes.active == .closed && modes.pending == .closed }, "on Closed, and on its way")
        h.engine.finishAll()
        try await h.eventually("done") { endOf(h, revoked)?.isDone == true && endOf(h, closed)?.isDone == true }
        #expect(pending().isEmpty)
        #expect(await dock.settle { modes.active == .closed && modes.pending == nil })
        var detaching = BoundaryGhosts()
        detaching.detaching = [3, 4]
        #expect(detaching.pendingDetaches(attached: [4]) == [3])
        await h.stop()
    }

    /// The last host taken off the list is still reached until the helper confirms: the list does not say
    /// that the computer reaches none, and the button of the spine does not say its mode alone.
    @Test func aNarrowingAskedHereIsNotSaidToBeInForce() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        h.engine.autoFinish = true
        await h.store.submitAnswered(.allowHost(computer: c, host: "api.stripe.com"))
        try await h.converge("allowed")
        h.engine.autoFinish = false
        let (dock, spine) = views(h, c)
        defer { dock.close(); spine.close() }
        await h.store.submitAnswered(.revokeHost(computer: c, host: "api.stripe.com"))
        try await h.converge("revoke called")
        #expect(await dock.settle { dock.reads(DesignCopy.Progress.revoke) })
        #expect(!dock.reads(DesignCopy.Hosts.emptyLimited))
        #expect(!spine.reads(DesignCopy.Progress.mode))
        await h.store.submitAnswered(.setNetworkMode(computer: c, mode: .closed))
        try await h.converge("closed called")
        #expect(await spine.settle { spine.reads(DesignCopy.Progress.mode) })
        h.engine.finishAll()
        try await h.converge("done")
        #expect(await dock.settle { !dock.reads(DesignCopy.Progress.revoke) })
        #expect(await spine.settle { !spine.reads(DesignCopy.Progress.mode) })
        await h.stop()
    }

    /// A host let in by Allow & add is revoked by taking its rule back, and the engine drops the rule at the
    /// call: the host shows as being revoked until the helper confirms. So does one whose row stays because
    /// it is read.
    @Test func aHostRevokedByItsRuleOrStillReadShowsItsRevoke() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        h.engine.autoFinish = true
        let rule = Rule(
            id: "ask-1", action: .allow, host: "api.stripe.com", method: "", path: "", reason: "", tool: .none, extension: "", service: 0, field: nil)
        await h.store.submitAnswered(.addServiceRule(computer: c, rule: rule))
        try await h.converge("let in")
        let (dock, spine) = views(h, c)
        defer { dock.close(); spine.close() }
        for read in [false, true] {
            if read {
                h.engine.autoFinish = true
                for ask in [UserAction.allowHost(computer: c, host: "b.example"), .readHost(computer: c, host: "b.example")] {
                    await h.store.submitAnswered(ask)
                    try await h.converge("listed")
                }
            }
            let host = read ? "b.example" : "api.stripe.com"
            #expect(await dock.settle { dock.reads(host) })
            #expect(!dock.reads(DesignCopy.Progress.revoke))
            h.engine.autoFinish = false
            #expect(dock.press("Revoke \(host)"))
            try await h.eventually("revoke called") { !h.engine.runningOps.isEmpty }
            try await h.converge("revoke called")
            #expect(await dock.settle { dock.reads(DesignCopy.Progress.revoke) }, "\(host)")
            #expect(dock.reads(host) && !dock.reads(DesignCopy.Hosts.emptyLimited))
            h.engine.finishAll()
            try await h.converge("revoked")
            #expect(await dock.settle { !dock.reads(DesignCopy.Progress.revoke) })
        }
        await h.stop()
    }

    /// The same narrowings made by another client, such as the command: they show as under way until they end.
    /// The engine does not say of an operation which host or secret it is about.
    @Test func aNarrowingAskedElsewhereShowsUntilItEnds() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .open), other = try await h.setUpComputer("other", mode: .open)
        let command = try h.engine.connect()
        h.engine.autoFinish = true
        for host in ["a.example", "b.example"] { _ = try command.networkAllowHost(computer: c, host: host) }
        _ = try command.networkReadHost(computer: c, host: "b.example")
        h.engine.autoFinish = false
        try await h.converge("two hosts")
        let (dock, spine) = views(h, c)
        let (otherDock, otherSpine) = views(h, other)
        defer { for v in [dock, spine, otherDock, otherSpine] { v.close() } }
        _ = try command.networkRevokeHost(computer: c, host: "a.example")
        _ = try command.networkUnreadHost(computer: c, host: "b.example")
        _ = try command.networkSetMode(computer: c, mode: .closed)
        try await h.converge("called")
        #expect(h.store.projection?.computer(c)?.networkMode == .closed)
        #expect(await dock.settle {
            dock.reads(DesignCopy.Progress.revoke) && dock.reads(DesignCopy.Progress.unread) && dock.reads(DesignCopy.Progress.mode)
        })
        #expect(await spine.settle { spine.reads(DesignCopy.Progress.mode) })
        #expect(!otherDock.reads(DesignCopy.Progress.revoke) && !otherDock.reads(DesignCopy.Progress.mode))
        #expect(!otherSpine.reads(DesignCopy.Progress.mode))
        h.engine.finishAll()
        try await h.converge("done")
        #expect(await dock.settle {
            !dock.reads(DesignCopy.Progress.revoke) && !dock.reads(DesignCopy.Progress.unread) && !dock.reads(DesignCopy.Progress.mode)
        })
        #expect(await spine.settle { !spine.reads(DesignCopy.Progress.mode) })
        command.close()
        await h.stop()
    }

    /// A computer that reached more hosts than the engine lists: the dock says how many more there are.
    @Test func boundarySaysHowManyHostsAreNotListed() async throws {
        let h = Harness()
        try await h.start()
        await h.store.submitAnswered(.setUpComputer(name: "dev", networkMode: .limited))
        h.engine.finishAll()
        try await h.converge("dev set up")
        let c = try #require(h.store.projection?.computers.first?.id)
        h.engine.locked {
            h.engine.hostsSeen = ["cdn.example"]
            h.engine.hostsLeftOut = (210, 3)
        }
        await h.store.loadHosts(computer: c)
        let (dock, spine) = views(h, c)
        let said = await dock.settle { dock.reads("and 210 more reached, 3 more refused, in the record") }
        #expect(said)
        dock.close()
        spine.close()
        await h.stop()
    }

    /// The Boundary dock and the spine of `computer`, as a window shows them.
    private func views(_ h: Harness, _ computer: UInt64) -> (dock: HostedView, spine: HostedView) {
        return (
            HostedView(BoundaryDock(store: h.store, shell: ShellState(), computer: computer), width: DesignTokens.Layout.dockWidth, height: 900),
            HostedView(SpineView(h.store, ShellState(), computer), width: 1_260, height: DesignTokens.Layout.spineHeight)
        )
    }

    struct Scenarios: Decodable {
        /// Only the fields these tests read; other scenarios give `computers` another shape.
        struct Scenario: Decodable {
            let id: String
            let computers: [Computer]?
            let attach: [Attach]?
            let secrets: [Secret]?

            enum CodingKeys: String, CodingKey { case id, computers, attach, secrets }

            init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                id = try c.decode(String.self, forKey: .id)
                computers = try? c.decodeIfPresent([Computer].self, forKey: .computers)
                attach = try? c.decodeIfPresent([Attach].self, forKey: .attach)
                secrets = try? c.decodeIfPresent([Secret].self, forKey: .secrets)
            }
        }

        struct Computer: Decodable {
            let computer: String
            let networkMode: NetworkMode
            let allowedHosts: [String]
            let readHosts: [String]
        }

        struct Attach: Decodable {
            let secret: String
            let computer: String
            let needsRead: [String]
            let needsAllow: [String]
            let closed: Bool
        }

        struct Secret: Decodable {
            let name: String
            let hosts: [String]
        }

        let scenarios: [Scenario]
    }

    /// A closed computer reads no traffic, so a host whose reading is stored on shows its switch
    /// off, and disabled, until the computer's network is opened again.
    @Test func aClosedComputerShowsEveryReadSwitchOff() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        h.engine.autoFinish = true
        for ask in [UserAction.allowHost(computer: c, host: "pypi.org"), .readHost(computer: c, host: "pypi.org"), .allowHost(computer: c, host: "npmjs.org")] {
            await h.store.submitAnswered(ask)
            try await h.converge("listed")
        }
        let dock = views(h, c).dock
        defer { dock.close() }
        func toggle(_ host: String) -> OpticalSwitch? { dock.button("\(DesignCopy.Hosts.readToggle) \(host)") as? OpticalSwitch }
        for mode in [NetworkMode.limited, .closed, .limited] {
            await h.store.submitAnswered(.setNetworkMode(computer: c, mode: mode))
            try await h.converge("\(mode)")
            #expect(h.store.projection?.computer(c)?.readHosts == ["pypi.org"], "what is stored does not change")
            #expect(await dock.settle { toggle("pypi.org")?.isOn == (mode != .closed) && toggle("pypi.org")?.isEnabled == (mode != .closed) }, "\(mode)")
            #expect(toggle("npmjs.org")?.isOn == false)
            #expect(toggle("pypi.org")?.toolTip == (mode == .closed ? DesignCopy.Hosts.readClosed : DesignCopy.Hosts.readColumn))
        }
        await h.stop()
    }

    /// What attaching each secret of the scenario needs is what `AttachNeeds` asks for, from the
    /// computers' modes and host lists there and the secrets' hosts of `boundary-secrets`.
    @Test func hostsAndReadingScenarioNeedsWhatTheFixtureSays() throws {
        let url = try #require(Bundle.module.url(forResource: "scenarios", withExtension: "json", subdirectory: "Fixtures"))
        let all = try JSONDecoder().decode(Scenarios.self, from: Data(contentsOf: url)).scenarios
        let scenario = try #require(all.first { $0.id == "hosts-and-reading" })
        let secrets = try #require(all.first { $0.id == "boundary-secrets" }?.secrets)
        let attaches = try #require(scenario.attach)
        #expect(attaches.count == 3)
        for a in attaches {
            let computer = try #require(scenario.computers?.first { $0.computer == a.computer })
            let secret = try #require(secrets.first { $0.name == a.secret })
            let needs = AttachNeeds(
                secretHosts: secret.hosts, mode: computer.networkMode, allowed: computer.allowedHosts,
                readHosts: computer.readHosts)
            #expect(needs.read == a.needsRead, "\(a.secret) → \(a.computer)")
            #expect(needs.allow == a.needsAllow, "\(a.secret) → \(a.computer)")
            #expect(needs.closed == a.closed, "\(a.secret) → \(a.computer)")
        }
        // A closed computer keeps a host marked read, whose switch the dock then shows off.
        #expect((scenario.computers ?? []).contains { $0.networkMode == .closed && !$0.readHosts.isEmpty })
    }
}
