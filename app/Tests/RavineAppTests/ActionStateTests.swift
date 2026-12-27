import RavineClient
import Testing

@testable import RavineAppCore

// The values of the store's actions, without a store: which key each action has, and the rules
// `ActionStates` keeps (`OneCallPerKey`, `EndIsFinal`, the last end of a key, the bound on ends).

@Suite struct ActionStateTests {
    /// No action removes a checkpoint: a computer that holds as many as Ravine keeps is told the way
    /// on, a fork, and never to remove one. The same code of a call refused keeps the engine's words.
    @Test func aCheckpointOrARestorePastTheMostSaysToForkAndNotToRemoveOne() {
        for (kind, words) in [
            (UserAction.Kind.createCheckpoint, "This computer holds 256 checkpoints, the most Ravine keeps of one. Fork a checkpoint to go on in a new computer."),
            (.restoreCheckpoint, "Ravine keeps at most 256 checkpoints and 128 restores of a computer, and this one is at that limit. Fork the checkpoint to go back to it in a new computer."),
        ] {
            let ended = ActionEnded(id: ActionID(value: 1), key: .computer(1), kind: kind, end: .failed(.tableFull))
            #expect(ended.text == words)
            #expect(kind.words(for: .tableFull) == nil)
        }
        #expect(UserAction.Kind.allCases.filter { $0.words(ofFailure: .tableFull) != nil } == [.createCheckpoint, .restoreCheckpoint])
        #expect(UserAction.Kind.allCases.allSatisfy { $0.words(ofFailure: .driverFailed) == nil })
    }

    /// One action of each kind.
    static let everyAction: [UserAction] = [
        .setUpComputer(name: "dev", networkMode: .open), .start(computer: 1), .stop(computer: 1), .pause(computer: 1),
        .resume(computer: 1), .drop(computer: 1), .setNetworkMode(computer: 1, mode: .closed),
        .allowHost(computer: 1, host: "a.example"), .revokeHost(computer: 1, host: "a.example"),
        .readHost(computer: 1, host: "a.example"), .unreadHost(computer: 1, host: "a.example"),
        .addSecret(name: "github", allowedHosts: ["a.example"], value: SecretBytes(copying: [1])),
        .attachSecret(secret: 2, computer: 1, envVar: "TOKEN"), .detachSecret(secret: 2, computer: 1),
        .deleteSecret(secret: 2), .createCheckpoint(computer: 1), .restoreCheckpoint(computer: 1, checkpoint: 3),
        .fork(computer: 1, checkpoint: 3, name: "dev"), .approveLink(link: 4), .denyLink(link: 4),
        .openPort(computer: 1, guestPort: 3000, kind: .forward), .closePort(port: 5),
        .grantPorts(computer: 1, first: 5170, last: 5180), .revokePorts(computer: 1, first: 5170, last: 5180),
        .setAskUnlisted(computer: 1, on: true),
        .answerAsk(computer: 1, fingerprint: String(repeating: "ab", count: 32), line: 6, action: .allowOnce, revision: 7),
        .dismissAsk(computer: 1, fingerprint: String(repeating: "ab", count: 32), line: 6),
        .installExtension(computer: 1, id: "anthropic", shownDigest: String(repeating: "cd", count: 32)),
        .enableExtension(computer: 1, id: "anthropic", shownDigest: String(repeating: "cd", count: 32)),
        .disableExtension(computer: 1, id: "anthropic"), .removeExtension(id: "acme"),
        .setUpComputerWithCopyIn(name: "dev", networkMode: .limited, copyIn: ImportSpec(source: "/Users/ana/app", dest: "app")),
        .importFiles(computer: 1, spec: ImportSpec(source: "/Users/ana/app", dest: "app")),
        .grantService(computer: 1, port: 11434, name: "ollama"), .revokeService(computer: 1, port: 11434),
        .addServiceRule(computer: 1, rule: ServiceRuleText.allCallsRule(port: 11434)),
        .removeServiceRule(computer: 1, id: "service-11434-all"),
    ]

    @Test func everyKindHasOneActionAndItsKey() {
        #expect(Set(Self.everyAction.map(\.kind)) == Set(UserAction.Kind.allCases))
        #expect(Self.everyAction.count == UserAction.Kind.allCases.count)
        let keys = Dictionary(grouping: Self.everyAction, by: \.key).mapValues { $0.map(\.kind) }
        #expect(keys[.computer(1)].map(Set.init) == [.start, .stop, .pause, .resume, .drop, .createCheckpoint, .restoreCheckpoint, .importFiles])
        #expect(keys[.newComputer(name: "dev")] == [.setUpComputer, .fork, .setUpComputerWithCopyIn])
        #expect(keys[.networkMode(computer: 1)] == [.setNetworkMode])
        // Allowing and reading one host share its key: each writes the computer's whole policy.
        #expect(keys[.host(computer: 1, host: "a.example")] == [.allowHost, .revokeHost, .readHost, .unreadHost])
        #expect(keys[.newSecret(name: "github")] == [.addSecret])
        #expect(keys[.attachment(secret: 2, computer: 1)] == [.attachSecret, .detachSecret])
        #expect(keys[.secret(2)] == [.deleteSecret])
        #expect(keys[.link(4)] == [.approveLink, .denyLink])
        #expect(keys[.newPort(computer: 1, guestPort: 3000)] == [.openPort])
        #expect(keys[.port(5)] == [.closePort])
        // Pre-granting and removing one range share its key.
        #expect(keys[.portGrant(computer: 1, first: 5170, last: 5180)] == [.grantPorts, .revokePorts])
        #expect(keys[.askUnlisted(computer: 1)] == [.setAskUnlisted])
        // One answer or setting aside at a time per line of an ask; another line is another key.
        #expect(keys[.askLine(computer: 1, line: 6)] == [.answerAsk, .dismissAsk])
        // Installing, enabling and disabling share the key of the extension on the computer.
        #expect(keys[.extensionOn(computer: 1, id: "anthropic")] == [.installExtension, .enableExtension, .disableExtension])
        #expect(keys[.extension(id: "acme")] == [.removeExtension])
        // A grant and a revoke of a port share its key; a rule is its own.
        #expect(keys[.service(computer: 1, port: 11434)] == [.grantService, .revokeService])
        #expect(keys[.serviceRule(computer: 1, id: "service-11434-all")] == [.addServiceRule, .removeServiceRule])
        #expect(keys.count == 17)
        // Each key is of what it names: another computer, host or name is another key.
        #expect(UserAction.start(computer: 1).key != UserAction.start(computer: 2).key)
        #expect(UserAction.allowHost(computer: 1, host: "a.example").key != UserAction.allowHost(computer: 1, host: "b.example").key)
        #expect(UserAction.setUpComputer(name: "a", networkMode: .open).key != UserAction.setUpComputer(name: "b", networkMode: .open).key)
    }

    /// `kinds-of-action-v2`: stop, restore, drop and delete secret, and nothing else, are
    /// destructive, and each says what it ends before it is confirmed.
    @Test func onlyStopRestoreDropAndDeleteSecretAreDestructive() {
        let destructive = Set(UserAction.Kind.allCases.filter(\.isDestructive))
        #expect(destructive == [.stop, .restoreCheckpoint, .drop, .deleteSecret])
        for kind in UserAction.Kind.allCases {
            #expect((kind.consequence != nil) == kind.isDestructive, "\(kind)")
        }
    }

    @Test func everyKindHasItsOwnTitleAndProgressText() {
        let kinds = UserAction.Kind.allCases
        #expect(Set(kinds.map(\.title)).count == kinds.count)
        #expect(Set(kinds.map(\.progressText)).count == kinds.count)
        #expect(kinds.allSatisfy { !$0.title.isEmpty && !$0.progressText.isEmpty })
        #expect(UserAction.Kind.createCheckpoint.title == "Take checkpoint")
        #expect(UserAction.Kind.attachSecret.title == "Attach secret" && UserAction.Kind.detachSecret.title == "Detach secret")
        #expect(UserAction.Kind.approveLink.title == "Open link in browser" && UserAction.Kind.denyLink.title == "Deny link")
    }

    @Test func anEndSaysWhyInTheStoresWords() {
        #expect(ActionEnd.done(RavineAcceptedResult()).text == nil)
        #expect(ActionEnd.refused(.failed(.handleClosed, message: "handle_closed")).text == UserText.connectionReplacedForAction)
        #expect(ActionEnd.refused(.failed(.historyChanged, message: "history_changed")).text == UserText.otherHistory)
        let refusal = RavineError.failed(.operationUnderWay, message: "operation_under_way")
        #expect(ActionEnd.refused(refusal).text == refusal.userMessage)
        #expect(ActionEnd.failed(.driverFailed).text == RavineErrorCode.driverFailed.userMessage)
        #expect(ActionEnd.unknown.text == UserText.unknownActionOutcome)
    }

    // -----------------------------------------------------------------------------------------
    // ActionStates
    // -----------------------------------------------------------------------------------------

    func action(_ id: UInt64, _ key: ActionKey = .computer(1), _ kind: UserAction.Kind = .start) -> ActionUnderWay {
        ActionUnderWay(id: ActionID(value: id), key: key, kind: kind, connectionId: 1, phase: .sending)
    }

    /// `OneCallPerKey`: a key holds one action at a time, and an id is never given twice.
    @Test func aKeyHoldsOneActionAtATime() {
        var states = ActionStates()
        let first = states.start(action(1))
        let sameKey = states.start(action(2))
        let sameId = states.start(action(1, .link(9)))
        let otherKey = states.start(action(3, .link(9), .denyLink))
        #expect(first && otherKey)
        #expect(!sameKey, "a second action started on a key under way")
        #expect(!sameId, "an id under way was given again")
        #expect(states[.computer(1)]?.id == ActionID(value: 1))
        #expect(states[ActionID(value: 2)] == nil)
        states.end(ActionID(value: 1), .unknown)
        let endedId = states.start(action(1, .port(4)))
        let keyFreed = states.start(action(4))
        #expect(!endedId, "an id that ended was given again")
        #expect(keyFreed)
    }

    /// `EndIsFinal`: an end once written is never written again, and an action that is not
    /// under way does not move.
    @Test func anEndIsWrittenOnce() {
        var states = ActionStates()
        states.start(action(1))
        let accepted = RavineAcceptedResult(op: 7)
        states.move(ActionID(value: 1), to: .waitingOp(7, accepted: accepted, reaching: 12))
        #expect(states[ActionID(value: 1)] == .underWay(
            ActionUnderWay(id: ActionID(value: 1), key: .computer(1), kind: .start, connectionId: 1,
                           phase: .waitingOp(7, accepted: accepted, reaching: 12))))
        let ended = states.end(ActionID(value: 1), .done(accepted))
        #expect(ended?.end == .done(accepted))
        #expect(states.end(ActionID(value: 1), .unknown) == nil)
        states.move(ActionID(value: 1), to: .sending)
        #expect(states[ActionID(value: 1)] == .ended(ActionEnded(id: ActionID(value: 1), key: .computer(1), kind: .start, end: .done(accepted))))
        #expect(states[.computer(1)] == nil)
        #expect(states.end(ActionID(value: 99), .unknown) == nil)
    }

    /// The last end of a key stays until another action starts on it, or the history changes.
    @Test func theLastEndOfAKeyGoesWithTheNextActionOrANewHistory() {
        var states = ActionStates()
        states.start(action(1))
        states.end(ActionID(value: 1), .failed(.driverFailed))
        #expect(states.lastEnd(.computer(1))?.end == .failed(.driverFailed))
        states.start(action(2))
        #expect(states.lastEnd(.computer(1)) == nil)
        states.end(ActionID(value: 2), .done(RavineAcceptedResult()))
        states.start(action(3, .link(4), .approveLink))
        states.start(action(4, .newSecret(name: "a"), .addSecret))
        let ended = states.newHistory()
        #expect(ended.map(\.id) == [ActionID(value: 3), ActionID(value: 4)])
        #expect(ended.allSatisfy { $0.end == .unknown })
        #expect(states.underWay.isEmpty && states.isEmpty)
        #expect(states.lastEnd(.computer(1)) == nil && states.lastEnd(.link(4)) == nil)
        guard case .ended(let kept) = states[ActionID(value: 2)] else {
            Issue.record("an end of the old history was dropped")
            return
        }
        #expect(kept.end == .done(RavineAcceptedResult()))
    }

    /// The last end is kept for the `endCapacity` keys that ended most recently.
    @Test func theLastEndsOfTheMostRecentKeysAreKept() {
        var states = ActionStates()
        let count = ActionStates.endCapacity + 10
        for n in 1...count {
            states.start(action(UInt64(n), .link(UInt64(n)), .denyLink))
            states.end(ActionID(value: UInt64(n)), .done(RavineAcceptedResult()))
        }
        // Key 11 ends again: it is the most recent now.
        states.start(action(UInt64(count + 1), .link(11), .denyLink))
        states.end(ActionID(value: UInt64(count + 1)), .unknown)
        states.start(action(UInt64(count + 2), .port(1), .closePort))
        states.end(ActionID(value: UInt64(count + 2)), .unknown)
        #expect(states.lastEnd(.link(10)) == nil)
        #expect(states.lastEnd(.link(12)) == nil)
        #expect(states.lastEnd(.link(11))?.end == .unknown)
        #expect(states.lastEnd(.link(13))?.end == .done(RavineAcceptedResult()))
        #expect(states.lastEnd(.port(1)) != nil)
        let kept = (1...count).filter { states.lastEnd(.link(UInt64($0))) != nil }.count + (states.lastEnd(.port(1)) == nil ? 0 : 1)
        #expect(kept == ActionStates.endCapacity)
    }

    @Test func underWayIsOldestFirst() {
        var states = ActionStates()
        states.start(action(5, .port(1), .closePort))
        states.start(action(2, .port(2), .closePort))
        states.start(action(9, .port(3), .closePort))
        #expect(states.underWay.map(\.id.value) == [2, 5, 9])
    }

    /// Ends are kept by id for the `endCapacity` most recent; an action under way is never
    /// dropped.
    @Test func theMostRecentEndsAreKept() {
        var states = ActionStates()
        states.start(action(1_000, .port(1_000), .closePort))
        let count = ActionStates.endCapacity + 44
        for n in 1...count {
            states.start(action(UInt64(n), .port(UInt64(n)), .closePort))
            states.end(ActionID(value: UInt64(n)), .unknown)
        }
        #expect(states[ActionID(value: 44)] == nil)
        #expect(states[ActionID(value: 45)] != nil)
        #expect(states[ActionID(value: UInt64(count))] != nil)
        #expect((1...count).filter { states[ActionID(value: UInt64($0))] != nil }.count == ActionStates.endCapacity)
        #expect(states[ActionID(value: 1_000)].map { if case .underWay = $0 { true } else { false } } == true)
    }
}
