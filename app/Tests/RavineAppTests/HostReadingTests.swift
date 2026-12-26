import Foundation
import Testing

@testable import RavineAppCore
@testable import RavineAppUI
@testable import RavineClient

// Explicit hosts and traffic reading (`explicit-hosts-and-reading`): reading is a setting of
// its own, nothing is turned on that the person did not tick, and attaching a secret sends what
// was ticked one step at a time, each once the one before it is done.

private func decodeEventRecord(_ seq: UInt64, _ kind: RavineEventKind, _ data: JSONValue) throws -> EventRecord {
    let raw = JSONValue.members([
        "seq": .uint(seq), "ends_input": .bool(true),
        "event": .members(["kind": .string(kind.rawValue), "data": data]),
    ])
    return try RavineJSON.decoder().decode(EventRecord.self, from: raw.json())
}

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
    @Test func historyRevertsReadingBothWays() throws {
        let h = PresenterTestWire.historyHex(1)
        let records = [
            try decodeEventRecord(1, .computerAdded, .members([
                "computer": .uint(1), "name": .string("dev-box"),
                "state": .string(ComputerState.stopped.rawValue), "network_mode": .string(NetworkMode.open.rawValue),
            ])),
            try decodeEventRecord(2, .hostRead, .members(["computer": .uint(1), "host": .string("a.example")])),
            try decodeEventRecord(3, .hostUnread, .members(["computer": .uint(1), "host": .string("b.example")])),
        ]
        let proj = try RavineJSON.decoder().decode(RavineProjection.self, from: PresenterTestWire.projection(
            history: h, seq: 3,
            computers: [PresenterTestWire.computerRow(id: 1, name: "dev-box", state: .stopped, networkMode: .open, readHosts: ["a.example"])]
        ).json())
        let entries = HistoryBuilder.build(recordItems: [], liveEvents: records, projection: proj, names: [:]).reversed()
        let list = Array(entries)
        #expect(list[1].title == "Turned reading on for a.example on dev-box")
        #expect(list[1].revert == HistoryRevertAction(history: h, call: .unreadHost(computer: 1, host: "a.example")))
        #expect(list[2].title == "Turned reading off for b.example on dev-box")
        #expect(list[2].revert == HistoryRevertAction(history: h, call: .readHost(computer: 1, host: "b.example")))
        #expect(list[1].revert?.action.kind == .unreadHost && list[2].revert?.action.kind == .readHost)

        // Once the state no longer has what an entry did, it offers nothing.
        let movedProj = try RavineJSON.decoder().decode(RavineProjection.self, from: PresenterTestWire.projection(
            history: h, seq: 4,
            computers: [PresenterTestWire.computerRow(id: 1, name: "dev-box", state: .stopped, networkMode: .open, readHosts: ["b.example"])]
        ).json())
        let moved = Array(HistoryBuilder.build(recordItems: [], liveEvents: records, projection: movedProj, names: [:]).reversed())
        #expect(moved[1].revert == nil && moved[2].revert == nil)
    }
}

/// The attach of a secret with what it needs, on `PresenterBridge`.
@Suite @MainActor struct AttachSequenceTests {
    private static let history = PresenterTestWire.historyHex(1)

    struct Setup {
        let h: PresenterHarness
        let computer: UInt64
        let secret: UInt64
    }

    func setup(mode: NetworkMode = .limited, hosts: [String] = ["api.stripe.com"]) throws -> Setup {
        let h = try PresenterHarness()
        let c: UInt64 = 1, s: UInt64 = 2
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: mode)],
            secrets: [PresenterTestWire.secretRow(id: s, name: "stripe", hosts: hosts)]))
        return Setup(h: h, computer: c, secret: s)
    }

    func steps(_ s: Setup, allow: Bool, read: Bool) throws -> [UserAction] {
        let p = try #require(s.h.bridge.projection)
        let row = try #require(p.computer(s.computer))
        let secret = try #require(p.secrets.first { $0.id == s.secret })
        return AttachNeeds(secret: secret, computer: row, rules: p.rules)
            .steps(secret: s.secret, computer: s.computer, envVar: "STRIPE_KEY", allow: allow, read: read)
    }

    @Test func ticksAreSentInOrderThenTheAttach() async throws {
        let s = try setup()
        let h = s.h
        let ordered = try steps(s, allow: true, read: true)
        let sent = h.bridge.send(inOrder: ordered, window: h.window, history: Self.history)
        guard case .started = sent else {
            Issue.record("expected sequence, got \(sent)")
            await h.close()
            return
        }
        let recorded = try #require(h.backend.recordedActions.last)
        #expect(recorded.kind == "sequence")
        #expect(recorded.data?.items.compactMap(UserAction.init(engineCall:)).map(\.engineCall) == ordered.map(\.engineCall))
        #expect(ordered.map(\.kind) == [.allowHost, .readHost, .attachSecret])
        await h.close()
    }

    @Test func nothingUntickedIsTurnedOn() async throws {
        let s = try setup()
        let h = s.h
        let sent = h.bridge.sendAttach(
            secret: s.secret, computer: s.computer, envVar: "STRIPE_KEY", allow: false, read: false,
            window: h.window, history: Self.history)
        guard case .started = sent else {
            Issue.record("expected attach, got \(sent)")
            await h.close()
            return
        }
        let recorded = try #require(h.backend.recordedActions.last)
        #expect(recorded.kind == "attach")
        #expect(recorded.data?["allows_hosts"] == .bool(false) && recorded.data?["reads_hosts"] == .bool(false))
        await h.close()
    }

    @Test func aFailedStepStopsEverythingAfterIt() async throws {
        let s = try setup()
        let h = s.h
        let sent = h.bridge.sendAttach(
            secret: s.secret, computer: s.computer, envVar: "STRIPE_KEY", allow: true, read: true,
            window: h.window, history: Self.history)
        guard case .started(let seqId) = sent else {
            Issue.record("expected attach sequence, got \(sent)")
            await h.close()
            return
        }
        let allowCall = UserAction.allowHost(computer: s.computer, host: "api.stripe.com").engineCall
        h.backend.stageActions(.members([
            "v": .int(10), "under_way": .array([]),
            "ended": .array([.members([
                "id": .uint(10), "call": allowCall, "phase": .string("accepted"),
                "end": .string("failed"), "code": .int(Int64(RavineErrorCode.driverFailed.rawCode)), "is_past": .bool(false),
            ])]),
            "sequences": .array([.members([
                "id": .uint(seqId.value), "steps": .uint(3), "at": .uint(0), "action": .uint(10), "state": .string("stopped"),
            ])]),
            "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]))
        h.sync()
        #expect(h.bridge.sequence(seqId)?.state == .stopped)
        #expect(h.bridge.text(of: sent) == RavineErrorCode.driverFailed.userMessage)
        #expect(h.bridge.projection?.attachments.isEmpty == true)
        await h.close()
    }

    /// Why a host could not be read goes once another client turned its reading on (`is_past: true`).
    @Test func whyAHostWasNotReadGoesOnceItIsRead() async throws {
        let s = try setup(mode: .open)
        let h = s.h
        let key = ActionKey.host(computer: s.computer, host: "api.stripe.com")
        let readCall = UserAction.readHost(computer: s.computer, host: "api.stripe.com").engineCall
        h.backend.stageActions(.members([
            "v": .int(10), "under_way": .array([]),
            "ended": .array([.members([
                "id": .uint(1), "call": readCall, "phase": .string("accepted"),
                "end": .string("failed"), "code": .int(Int64(RavineErrorCode.driverFailed.rawCode)), "is_past": .bool(false),
            ])]),
            "sequences": .array([]), "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]))
        h.sync()
        #expect(h.bridge.lastProblem(key) != nil)

        // Another client turns reading on: the ended failure is now past and clears.
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history, seq: 2,
            computers: [PresenterTestWire.computerRow(id: s.computer, name: "dev-box", state: .running, networkMode: .open, readHosts: ["api.stripe.com"])]),
            sync: false)
        h.backend.stageActions(.members([
            "v": .int(10), "under_way": .array([]),
            "ended": .array([.members([
                "id": .uint(1), "call": readCall, "phase": .string("accepted"),
                "end": .string("failed"), "code": .int(Int64(RavineErrorCode.driverFailed.rawCode)), "is_past": .bool(true),
            ])]),
            "sequences": .array([]), "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]))
        h.sync()
        #expect(h.bridge.projection?.computer(s.computer)?.readHosts == ["api.stripe.com"])
        #expect(h.bridge.lastProblem(key) == nil)
        await h.close()
    }

    /// Reading is turned on and off by its own actions, and History reverts each.
    @Test func readingIsItsOwnSettingAndRevertsFromHistory() async throws {
        let s = try setup(mode: .open)
        let h = s.h
        _ = h.bridge.send(.readHost(computer: s.computer, host: "api.stripe.com"), window: h.window, history: Self.history)
        #expect(h.backend.recordedActions.last?.data.flatMap(UserAction.init(engineCall:))?.engineCall
            == UserAction.readHost(computer: s.computer, host: "api.stripe.com").engineCall)
        let revert = HistoryRevertAction(history: Self.history, call: .unreadHost(computer: s.computer, host: "api.stripe.com"))
        _ = try h.bridge.submitRevert(revert)
        #expect(h.backend.recordedActions.last?.data.flatMap(UserAction.init(engineCall:))?.engineCall
            == UserAction.unreadHost(computer: s.computer, host: "api.stripe.com").engineCall)
        await h.close()
    }

    /// The closed warning is shown for a closed computer, and the attach is still the person's
    /// to send: nothing opens the network.
    @Test func closedComputerKeepsItsModeWhenASecretIsAttached() async throws {
        let s = try setup(mode: .closed)
        let h = s.h
        let p = try #require(h.bridge.projection)
        let needs = AttachNeeds(secret: try #require(p.secrets.first), computer: try #require(p.computer(s.computer)), rules: p.rules)
        #expect(needs.closed && needs.allow.isEmpty)
        let ordered = needs.steps(secret: s.secret, computer: s.computer, envVar: "STRIPE_KEY", allow: true, read: true)
        #expect(ordered.map(\.kind) == [.readHost, .attachSecret])
        await h.close()
    }
}

/// An attach the engine would refuse is found before anything is sent: no host is allowed or
/// read for a secret that cannot be attached.
@Suite @MainActor struct AttachPreconditionTests {
    private static let history = PresenterTestWire.historyHex(1)

    @Test func variablesAreCheckedAsTheEngineChecksThem() {
        for good in ["STRIPE_KEY", "_X", "A1", String(repeating: "A", count: 63)] {
            #expect(TextKind.envVar.takes(good), "\(good)")
        }
        for bad in ["", "1KEY", "stripe_key", "STRIPE-KEY", "STRIPE KEY", "ÉKEY", String(repeating: "A", count: 64)] {
            #expect(!TextKind.envVar.takes(bad), "\(bad)")
        }
    }

    @Test func aComputerBeingMadeOrDroppedTakesNoAttach() throws {
        for state in ComputerState.allCases {
            let proj = PresenterTestWire.projection(
                history: Self.history,
                computers: [PresenterTestWire.computerRow(id: 1, name: "dev-box", state: state, networkMode: .limited)],
                secrets: [PresenterTestWire.secretRow(id: 2, name: "stripe", hosts: ["api.stripe.com"])])
            let projection = try RavineJSON.decoder().decode(RavineProjection.self, from: proj.json())
            let why = AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: projection)
            #expect(why == ((state == .settingUp || state == .dropping) ? .computerBusy : nil), "\(state)")
        }
    }

    /// A state with computers 1 and 3, secret 2, `attached` attachments and `attaching`
    /// attaches under way on computer 3, and the operations `others`.
    func projection(attached: Int = 0, attaching: Int = 0, others: [(id: UInt64, computer: UInt64?, kind: OperationKind)] = []) throws -> RavineProjection {
        let attachments = (0..<attached).map { i in
            PresenterTestWire.attachmentRow(secret: UInt64(1000 + i), computer: 3, envVar: "K\(i)")
        }
        let ops = (0..<attaching).map { PresenterTestWire.operationRow(id: 500 + UInt64($0), computer: 3, kind: .attachSecret) }
            + others.map { PresenterTestWire.operationRow(id: $0.id, computer: $0.computer, kind: $0.kind) }
        let proj = PresenterTestWire.projection(
            history: Self.history,
            computers: [
                PresenterTestWire.computerRow(id: 1, name: "dev-box", state: .running, networkMode: .limited),
                PresenterTestWire.computerRow(id: 3, name: "other", state: .running, networkMode: .limited),
            ],
            secrets: [PresenterTestWire.secretRow(id: 2, name: "stripe", hosts: ["api.stripe.com"])],
            attachments: attachments,
            operations: ops)
        return try RavineJSON.decoder().decode(RavineProjection.self, from: proj.json())
    }

    @Test func attachmentsAndAttachesUnderWayFillOneTable() throws {
        let max = 256
        let cases: [(attached: Int, attaching: Int, why: AttachRefusal?)] = [
            (max - 1, 0, nil), (max, 0, .attachmentsFull), (max - 1, 1, .attachmentsFull), (0, max, .attachmentsFull),
        ]
        for c in cases {
            let p = try projection(attached: c.attached, attaching: c.attaching)
            #expect(AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: p) == c.why, "\(c)")
        }
    }

    @Test func aComputerWith32SecretsTakesNoOther() throws {
        #expect(AttachNeeds.refusal(secret: 2, computer: 3, envVar: "STRIPE_KEY", in: try projection(attached: 31)) == nil)
        #expect(AttachNeeds.refusal(secret: 2, computer: 3, envVar: "STRIPE_KEY", in: try projection(attached: 32)) == .computerFull)
        #expect(AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: try projection(attached: 32)) == nil)
    }

    @Test func aFullTableOfOperationsRefusesTheAttach() throws {
        let max = 128
        let busy: (Int) -> [(id: UInt64, computer: UInt64?, kind: OperationKind)] = { n in
            (0..<n).map { (900 + UInt64($0), 3, .createCheckpoint) }
        }
        #expect(AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: try projection(others: busy(max - 1))) == nil)
        #expect(AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: try projection(others: busy(max))) == .operationsFull)
    }

    @Test func aSecretChangeUnderWayHoldsTheAttach() throws {
        let cases: [(op: (UInt64, UInt64?, OperationKind), why: AttachRefusal?)] = [
            ((9, 1, .attachSecret), .secretChangeUnderWay),
            ((9, 1, .detachSecret), .secretChangeUnderWay),
            ((9, nil, .deleteSecret), .secretChangeUnderWay),
            ((9, 3, .detachSecret), nil),
            ((9, 1, .readHost), nil),
        ]
        for c in cases {
            let p = try projection(others: [c.op])
            #expect(AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: p) == c.why, "\(c.op)")
        }
        #expect(AttachNeeds.refusal(secret: 2, computer: 1, envVar: "STRIPE_KEY", in: try projection(attaching: 1)) == nil)
    }

    /// With another attach under way on the computer, `sendAttach` refuses before sending anything.
    @Test func anAttachUnderWayOnTheComputerSendsNothing() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1, stripe: UInt64 = 2, gh: UInt64 = 3
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited)],
            secrets: [
                PresenterTestWire.secretRow(id: stripe, name: "stripe", hosts: ["api.stripe.com"]),
                PresenterTestWire.secretRow(id: gh, name: "gh", hosts: ["api.github.com"]),
            ],
            operations: [PresenterTestWire.operationRow(id: 9, computer: c, kind: .attachSecret)]))

        let before = h.backend.recordedActions.count
        let sent = h.bridge.sendAttach(
            secret: stripe, computer: c, envVar: "STRIPE_KEY", allow: true, read: true,
            window: h.window, history: Self.history)
        #expect(sent == .notStarted(.attachRefused(.secretChangeUnderWay)))
        #expect(h.bridge.text(of: sent) == AttachRefusal.secretChangeUnderWay.text)
        #expect(h.backend.recordedActions.count == before, "nothing was sent")
        await h.close()
    }

    /// Each refusal, with both boxes ticked: `sendAttach` refuses before sending anything, and says why.
    @Test func aRefusedAttachAllowsAndReadsNothing() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1, stripe: UInt64 = 2, gh: UInt64 = 3
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited)],
            secrets: [
                PresenterTestWire.secretRow(id: stripe, name: "stripe", hosts: ["api.stripe.com"]),
                PresenterTestWire.secretRow(id: gh, name: "gh", hosts: ["api.github.com"]),
            ],
            attachments: [PresenterTestWire.attachmentRow(secret: gh, computer: c, envVar: "TAKEN_KEY")]))

        let cases: [(secret: UInt64, computer: UInt64, env: String, why: AttachRefusal)] = [
            (stripe, c, "stripe-key", .invalidEnvVar),
            (stripe, c, "1KEY", .invalidEnvVar),
            (stripe, c, "TAKEN_KEY", .envVarTaken),
            (gh, c, "OTHER_KEY", .alreadyAttached),
            (stripe, 999, "STRIPE_KEY", .unknownComputer),
            (999, c, "STRIPE_KEY", .unknownSecret),
        ]
        for test in cases {
            let before = h.backend.recordedActions.count
            let sent = h.bridge.sendAttach(
                secret: test.secret, computer: test.computer, envVar: test.env, allow: true, read: true,
                window: h.window, history: Self.history)
            #expect(sent == .notStarted(.attachRefused(test.why)), "\(test.why)")
            #expect(h.bridge.text(of: sent) == test.why.text)
            #expect(h.backend.recordedActions.count == before, "\(test.why): something was sent")
        }

        // Once valid, `sendAttach` sends the attach request with both flags.
        let ok = h.bridge.sendAttach(
            secret: stripe, computer: c, envVar: "STRIPE_KEY", allow: true, read: true,
            window: h.window, history: Self.history)
        guard case .started = ok else {
            Issue.record("expected attach to start, got \(ok)")
            await h.close()
            return
        }
        let last = try #require(h.backend.recordedActions.last)
        #expect(last.kind == "attach" && last.data?["allows_hosts"] == .bool(true) && last.data?["reads_hosts"] == .bool(true))
        await h.close()
    }
}

/// The dock's host list while a host is being unread, and the `hosts-and-reading` scenario of
/// `Fixtures/scenarios.json` (`hosts-and-reading`).
@Suite @MainActor struct HostListDockTests {
    private static let history = PresenterTestWire.historyHex(1)

    private func views(_ h: PresenterHarness, _ computer: UInt64) -> (dock: HostedView, spine: HostedView) {
        (
            HostedView(BoundaryDock(bridge: h.bridge, window: h.window, shell: ShellState(), computer: computer), width: DesignTokens.Layout.dockWidth, height: 900),
            HostedView(SpineView(h.bridge, h.window, ShellState(), computer), width: 1_260, height: DesignTokens.Layout.spineHeight)
        )
    }

    private func stage(
        _ h: PresenterHarness,
        computers: [JSONValue],
        operations: [JSONValue] = [],
        rules: [JSONValue] = [],
        underWay: [JSONValue] = []
    ) {
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history, computers: computers, operations: operations, rules: rules), sync: false)
        h.backend.stageActions(.members([
            "v": .int(10), "under_way": .array(underWay), "ended": .array([]), "sequences": .array([]),
            "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]))
        h.sync()
    }

    /// Unread takes a host off the read list when it is called. One that is not allowed either
    /// leaves the list at once; it shows as a pending row until the helper confirms.
    @Test func aHostBeingUnreadStaysPendingUntilConfirmed() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let unreadCall = UserAction.unreadHost(computer: c, host: "api.stripe.com").engineCall
        stage(
            h,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .open)],
            operations: [PresenterTestWire.operationRow(id: 1, computer: c, kind: .unreadHost)],
            underWay: [.members(["id": .uint(1), "call": unreadCall, "phase": .string("accepted"), "op": .uint(1)])])
        let row = try #require(h.bridge.projection?.computer(c))
        #expect(row.readHosts.isEmpty && row.hosts.isEmpty, "off the list at call time")
        let rows = { () -> [BoundaryGhosts.PendingHost] in
            let row = h.bridge.projection?.computer(c)
            let allowed = Set(row?.hosts ?? []), listed = allowed.union(row?.readHosts ?? [])
            return BoundaryGhosts(actions: h.bridge.actions.underWay, computer: c, ports: [])
                .pendingHostRows(listed: listed)
        }
        #expect(rows() == [.init(progress: DesignCopy.Progress.unread, host: "api.stripe.com")])

        stage(h, computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .open)])
        #expect(rows().isEmpty)
        await h.close()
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
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let revokeCall = UserAction.revokeHost(computer: c, host: "api.stripe.com").engineCall
        let modeCall = UserAction.setNetworkMode(computer: c, mode: .closed).engineCall
        func ghosts() -> BoundaryGhosts { BoundaryGhosts(actions: h.bridge.actions.underWay, computer: c, ports: []) }
        func pending() -> [BoundaryGhosts.PendingHost] { ghosts().pendingHostRows(listed: Set(h.bridge.projection?.computer(c)?.hosts ?? [])) }

        stage(h, computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .open, hosts: ["api.stripe.com"])])
        #expect(pending().isEmpty)

        stage(
            h,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .closed)],
            operations: [
                PresenterTestWire.operationRow(id: 1, computer: c, kind: .revokeHost),
                PresenterTestWire.operationRow(id: 2, computer: c, kind: .setMode),
            ],
            underWay: [
                .members(["id": .uint(1), "call": revokeCall, "phase": .string("accepted"), "op": .uint(1)]),
                .members(["id": .uint(2), "call": modeCall, "phase": .string("accepted"), "op": .uint(2)]),
            ])
        #expect(h.bridge.projection?.computer(c)?.hosts.isEmpty == true, "off the list at call time")
        #expect(pending() == [.init(progress: DesignCopy.Progress.revoke, host: "api.stripe.com")])

        let dock = views(h, c).dock
        defer { dock.close() }
        let modes = try #require(dock.views(OpticalSegments<NetworkMode>.self).first)
        #expect(await dock.settle { modes.active == .closed && modes.pending == .closed }, "on Closed, and on its way")

        stage(h, computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .closed)])
        #expect(pending().isEmpty)
        #expect(await dock.settle { modes.active == .closed && modes.pending == nil })
        var detaching = BoundaryGhosts()
        detaching.detaching = [3, 4]
        #expect(detaching.pendingDetaches(attached: [4]) == [3])
        await h.close()
    }

    /// The last host taken off the list is still reached until the helper confirms: the list does not say
    /// that the computer reaches none, and the button of the spine does not say its mode alone.
    @Test func aNarrowingAskedHereIsNotSaidToBeInForce() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let revokeCall = UserAction.revokeHost(computer: c, host: "api.stripe.com").engineCall
        let modeCall = UserAction.setNetworkMode(computer: c, mode: .closed).engineCall
        stage(h, computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited, hosts: ["api.stripe.com"])])

        let (dock, spine) = views(h, c)
        defer { dock.close(); spine.close() }
        stage(
            h,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited)],
            operations: [PresenterTestWire.operationRow(id: 1, computer: c, kind: .revokeHost)],
            underWay: [.members(["id": .uint(1), "call": revokeCall, "phase": .string("accepted"), "op": .uint(1)])])
        #expect(await dock.settle { dock.reads(DesignCopy.Progress.revoke) })
        #expect(!dock.reads(DesignCopy.Hosts.emptyLimited))
        #expect(!spine.reads(DesignCopy.Progress.mode))

        stage(
            h,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .closed)],
            operations: [
                PresenterTestWire.operationRow(id: 1, computer: c, kind: .revokeHost),
                PresenterTestWire.operationRow(id: 2, computer: c, kind: .setMode),
            ],
            underWay: [
                .members(["id": .uint(1), "call": revokeCall, "phase": .string("accepted"), "op": .uint(1)]),
                .members(["id": .uint(2), "call": modeCall, "phase": .string("accepted"), "op": .uint(2)]),
            ])
        #expect(await spine.settle { spine.reads(DesignCopy.Progress.mode) })

        stage(h, computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .closed)])
        #expect(await dock.settle { !dock.reads(DesignCopy.Progress.revoke) })
        #expect(await spine.settle { !spine.reads(DesignCopy.Progress.mode) })
        await h.close()
    }

    /// A host let in by Allow & add is revoked by taking its rule back, and the engine drops the rule at the
    /// call: the host shows as being revoked until the helper confirms. So does one whose row stays because
    /// it is read.
    @Test func aHostRevokedByItsRuleOrStillReadShowsItsRevoke() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let rule = Rule(id: "ask-1", action: .allow, host: "api.stripe.com")
        stage(
            h,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited)],
            rules: [PresenterTestWire.ruleRow(computer: c, rule: rule)])
        let (dock, spine) = views(h, c)
        defer { dock.close(); spine.close() }

        // Revoking a rule-allowed host: action carries `host: "api.stripe.com"` while rule is removed.
        #expect(await dock.settle { dock.reads("api.stripe.com") })
        #expect(!dock.reads(DesignCopy.Progress.revoke))
        #expect(dock.press("Revoke api.stripe.com"))
        stage(
            h,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited)],
            underWay: [.members([
                "id": .uint(1), "call": UserAction.removeServiceRule(computer: c, id: "ask-1").engineCall,
                "phase": .string("accepted"), "op": .uint(1), "host": .string("api.stripe.com"),
            ])])
        #expect(await dock.settle { dock.reads(DesignCopy.Progress.revoke) })
        #expect(dock.reads("api.stripe.com") && !dock.reads(DesignCopy.Hosts.emptyLimited))
        stage(h, computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited)])
        #expect(await dock.settle { !dock.reads(DesignCopy.Progress.revoke) })

        // Host that is both allowed and read: revoking keeps its row and shows revoking progress.
        stage(h, computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited, hosts: ["b.example"], readHosts: ["b.example"])])
        #expect(await dock.settle { dock.reads("b.example") })
        #expect(dock.press("Revoke b.example"))
        stage(
            h,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited, readHosts: ["b.example"])],
            underWay: [.members([
                "id": .uint(2), "call": UserAction.revokeHost(computer: c, host: "b.example").engineCall,
                "phase": .string("accepted"), "op": .uint(2),
            ])])
        #expect(await dock.settle { dock.reads(DesignCopy.Progress.revoke) })
        #expect(dock.reads("b.example") && !dock.reads(DesignCopy.Hosts.emptyLimited))
        stage(h, computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited, readHosts: ["b.example"])])
        #expect(await dock.settle { !dock.reads(DesignCopy.Progress.revoke) })
        await h.close()
    }

    /// The same narrowings made by another client, such as the command: they show as under way until they end.
    /// The engine does not say of an operation which host or secret it is about.
    @Test func aNarrowingAskedElsewhereShowsUntilItEnds() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1, other: UInt64 = 2
        let compC = PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .closed)
        let compOther = PresenterTestWire.computerRow(id: other, name: "other", state: .running, networkMode: .open)
        stage(h, computers: [compC, compOther], operations: [
            PresenterTestWire.operationRow(id: 1, computer: c, kind: .revokeHost),
            PresenterTestWire.operationRow(id: 2, computer: c, kind: .unreadHost),
            PresenterTestWire.operationRow(id: 3, computer: c, kind: .setMode),
        ])
        let (dock, spine) = views(h, c)
        let (otherDock, otherSpine) = views(h, other)
        defer { for v in [dock, spine, otherDock, otherSpine] { v.close() } }
        #expect(await dock.settle {
            dock.reads(DesignCopy.Progress.revoke) && dock.reads(DesignCopy.Progress.unread) && dock.reads(DesignCopy.Progress.mode)
        })
        #expect(await spine.settle { spine.reads(DesignCopy.Progress.mode) })
        #expect(!otherDock.reads(DesignCopy.Progress.revoke) && !otherDock.reads(DesignCopy.Progress.mode))
        #expect(!otherSpine.reads(DesignCopy.Progress.mode))

        stage(h, computers: [compC, compOther])
        #expect(await dock.settle {
            !dock.reads(DesignCopy.Progress.revoke) && !dock.reads(DesignCopy.Progress.unread) && !dock.reads(DesignCopy.Progress.mode)
        })
        #expect(await spine.settle { !spine.reads(DesignCopy.Progress.mode) })
        await h.close()
    }

    /// A computer that reached more hosts than the engine lists: the dock says how many more there are.
    @Test func boundarySaysHowManyHostsAreNotListed() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        stage(h, computers: [PresenterTestWire.computerRow(id: c, name: "dev", state: .running, networkMode: .limited)])
        h.backend.stageHostLists(
            PresenterTestWire.hostLists(seen: ["cdn.example"], seenLeftOut: 210, deniedLeftOut: 3),
            computer: c)
        h.sync()
        let (dock, spine) = views(h, c)
        let said = await dock.settle { dock.reads("and 210 more reached, 3 more refused, in the record") }
        #expect(said)
        dock.close()
        spine.close()
        await h.close()
    }

    struct Scenarios: Decodable {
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
        let h = try PresenterHarness()
        let c: UInt64 = 1
        stage(h, computers: [PresenterTestWire.computerRow(
            id: c, name: "dev-box", state: .running, networkMode: .limited,
            hosts: ["pypi.org", "npmjs.org"], readHosts: ["pypi.org"])])
        let dock = views(h, c).dock
        defer { dock.close() }
        func toggle(_ host: String) -> OpticalSwitch? { dock.button("\(DesignCopy.Hosts.readToggle) \(host)") as? OpticalSwitch }
        for mode in [NetworkMode.limited, .closed, .limited] {
            stage(h, computers: [PresenterTestWire.computerRow(
                id: c, name: "dev-box", state: .running, networkMode: mode,
                hosts: ["pypi.org", "npmjs.org"], readHosts: ["pypi.org"])])
            #expect(h.bridge.projection?.computer(c)?.readHosts == ["pypi.org"], "what is stored does not change")
            #expect(await dock.settle { toggle("pypi.org")?.isOn == (mode != .closed) && toggle("pypi.org")?.isEnabled == (mode != .closed) }, "\(mode)")
            #expect(toggle("npmjs.org")?.isOn == false)
            #expect(toggle("pypi.org")?.toolTip == (mode == .closed ? DesignCopy.Hosts.readClosed : DesignCopy.Hosts.readColumn))
        }
        await h.close()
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
        #expect((scenario.computers ?? []).contains { $0.networkMode == .closed && !$0.readHosts.isEmpty })
    }
}
