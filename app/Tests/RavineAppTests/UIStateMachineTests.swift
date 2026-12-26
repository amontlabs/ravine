import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The states of the app's views that must never be held: a panel and the list of computers
// showing together, a panel closing another, two views of one action showing it differently, a
// destructive action sent without its confirmation, a copy written for a receipt no longer
// shown, and a quit answered twice.

// ---------------------------------------------------------------------------------------------
// The shell
// ---------------------------------------------------------------------------------------------

@MainActor
struct ShellStateTests {
    /// Every way the shell can change, as the views and menus call it.
    enum Step: CaseIterable {
        case open(ShellPanel), toggle(ShellPanel), close(ShellPanel)
        case toggleSwitcher, closeSwitcher, closeAll

        static let panels: [ShellPanel] = [.newComputer, .jumpTo]
        static var allCases: [Step] {
            panels.map(Step.open) + panels.map(Step.toggle) + panels.map(Step.close)
                + [.toggleSwitcher, .closeSwitcher, .closeAll]
        }

        @MainActor func apply(_ shell: ShellState) {
            switch self {
            case .open(let p): shell.open(p)
            case .toggle(let p): shell.toggle(p)
            case .close(let p): shell.close(p)
            case .toggleSwitcher: shell.toggleSwitcher()
            case .closeSwitcher: shell.closeSwitcher()
            case .closeAll: shell.close()
            }
        }

        /// What the step leaves, from `overlay`.
        func expected(from overlay: ShellOverlay) -> ShellOverlay {
            switch self {
            case .open(let p): .panel(p)
            case .toggle(let p): overlay == .panel(p) ? .none : .panel(p)
            case .close(let p): overlay == .panel(p) ? .none : overlay
            case .toggleSwitcher: overlay == .switcher ? .none : .switcher
            case .closeSwitcher: overlay == .switcher ? .none : overlay
            case .closeAll: .none
            }
        }
    }

    /// Every sequence of three steps from every overlay: each step does what it says, and a
    /// panel and the list never show together.
    @Test func everyStepLeavesOneOverlayAtMost() {
        let starts: [Step?] = [nil, .toggleSwitcher] + Step.panels.map { Step.open($0) }
        for start in starts {
            for a in Step.allCases {
                for b in Step.allCases {
                    for c in Step.allCases {
                        let shell = ShellState()
                        start?.apply(shell)
                        for step in [a, b, c] {
                            let before = shell.overlay
                            step.apply(shell)
                            #expect(shell.overlay == step.expected(from: before), "\(step) from \(before)")
                            #expect(!(shell.panel != nil && shell.showsSwitcher), "\(step) from \(before)")
                        }
                    }
                }
            }
        }
    }

    @Test func closingEverythingClosesTheList() {
        let shell = ShellState()
        shell.toggleSwitcher()
        shell.close()
        #expect(!shell.showsSwitcher)
        #expect(shell.overlay == .none)
    }

    @Test func openingThePanelOrTheListReplacesTheOther() {
        let shell = ShellState()
        shell.open(.newComputer)
        shell.toggleSwitcher()
        #expect(shell.panel == nil && shell.showsSwitcher)
        shell.toggle(.jumpTo)
        #expect(shell.panel == .jumpTo && !shell.showsSwitcher)
    }

    /// A setup that ends after Jump to opens cannot close Jump to or the dock.
    @Test func aPanelClosingLateLeavesAnotherOpen() {
        let shell = ShellState()
        shell.toggleSecrets(for: .overview)
        shell.open(.newComputer)
        shell.open(.jumpTo)
        shell.close(.newComputer)
        #expect(shell.panel == .jumpTo)
        #expect(shell.dock(for: .overview) == .secrets(returnToBoundary: false))
        shell.close(.jumpTo)
        #expect(shell.overlay == .none)
        #expect(shell.dock(for: .overview) == .secrets(returnToBoundary: false))
    }

    @Test func closingTheListLeavesAPanelOpen() {
        let shell = ShellState()
        shell.open(.newComputer)
        shell.closeSwitcher()
        #expect(shell.panel == .newComputer)
    }
}

// ---------------------------------------------------------------------------------------------
// Actions, as the views read them from the presenter
// ---------------------------------------------------------------------------------------------

@MainActor
@Suite struct StoreActionViewTests {
    private static func actionJSON(
        id: UInt64,
        action: UserAction,
        phase: String = "sending",
        op: UInt64? = nil,
        end: String? = nil,
        code: RavineErrorCode? = nil,
        isPast: Bool = false
    ) -> JSONValue {
        .members([
            "id": .uint(id),
            "call": action.engineCall,
            "phase": .string(phase),
            "op": op.map(JSONValue.uint),
            "end": end.map(JSONValue.string),
            "code": code.map { .int(Int64($0.rawCode)) },
            "is_past": .bool(isPast),
        ])
    }

    private static func actionsEnvelope(underWay: [JSONValue] = [], ended: [JSONValue] = []) -> JSONValue {
        .members([
            "v": .int(10),
            "under_way": .array(underWay),
            "ended": .array(ended),
            "sequences": .array([]),
            "imports": .array([]),
            "failed": .array([]),
            "jobs": .array([]),
        ])
    }

    /// Overview's row and the menu bar's row of one link read one answer from the
    /// presenter, so both show it under way, and both say why the last one was not done once it
    /// ends. Neither keeps it: a row drawn again reads the same.
    @Test func everyViewOfALinkShowsTheSameAnswer() async throws {
        let h = try PresenterHarness()
        let link: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "dev-box", state: .running, networkMode: .open)],
            links: [PresenterTestWire.linkRow(id: link, computer: 1, callbackPort: 8400)]))
        #expect(LinkAnswer(bridge: h.bridge, link: link) == LinkAnswer(bridge: h.bridge, link: link))
        #expect(LinkAnswer(bridge: h.bridge, link: link).underWay == nil)

        h.backend.stageActions(Self.actionsEnvelope(underWay: [
            Self.actionJSON(id: 10, action: .approveLink(link: link), phase: "sending"),
        ]))
        h.sync()
        let overview = LinkAnswer(bridge: h.bridge, link: link)
        let menuBar = LinkAnswer(bridge: h.bridge, link: link)
        #expect(overview == menuBar)
        #expect(overview.underWay == .approveLink)
        #expect(overview.isDisabled(live: true), "a second answer could be sent")
        #expect(h.bridge.blocked(.link(link)) == .alreadyUnderWay(ActionID(value: 10)))

        let missing: UInt64 = 9_999
        h.backend.stageActions(Self.actionsEnvelope(ended: [
            Self.actionJSON(id: 11, action: .denyLink(link: missing), phase: "sending", end: "refused", code: .unknownLink),
        ]))
        h.sync()
        let answer = LinkAnswer(bridge: h.bridge, link: missing)
        #expect(answer.underWay == nil)
        #expect(answer.problem == RavineErrorCode.unknownLink.userMessage)
        #expect(answer.problem != nil)
        #expect(!answer.isDisabled(live: true))
        await h.close()
    }

    /// A sign-in answers on the port its page names. One another program holds is said with that port and
    /// what helps: there is no other port to choose.
    @Test func aSignInWhosePortIsTakenSaysWhatHelps() async throws {
        let h = try PresenterHarness()
        let fleet = FleetStore(bridge: h.bridge, registry: nil, cliLinkReader: EngineLauncherTests.noCliLink)
        let link: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "dev-box", state: .running, networkMode: .open)],
            links: [PresenterTestWire.linkRow(id: link, computer: 1, callbackPort: 8_400)]))
        fleet.sync()

        h.backend.stageActions(Self.actionsEnvelope(ended: [
            Self.actionJSON(id: 20, action: .approveLink(link: link), phase: "sending", end: "refused", code: .portBusy),
        ]))
        fleet.sync()

        let said = "Port 8400 is in use on your Mac. Close the program that uses it, or paste the address the browser ends on."
        #expect(LinkAnswer(bridge: h.bridge, link: link).problem == said)
        #expect(fleet.window(for: .local).toasts.items.map(\.message).contains(said))
        for text in [UserAction.Kind.approveLink.words(for: .portBusy), UserAction.Kind.approveLink.words(ofFailure: .portBusy)] {
            #expect(text?.hasPrefix("The port of this sign-in is in use on your Mac.") == true)
        }
        #expect(UserAction.Kind.openPort.words(for: .portBusy) == nil, "a forward may take another port")
        await fleet.stopRemoteHosts()
        await h.close()
    }

    /// A set-up the engine could not do says what the Linux image's own state says is wrong. An image that
    /// says nothing is wrong, another reason to fail and another action each leave the failure's own words.
    @Test func aSetUpThatFailedForWantOfTheImageSaysWhy() async throws {
        let h = try PresenterHarness()
        let fleet = FleetStore(bridge: h.bridge, registry: nil, cliLinkReader: EngineLauncherTests.noCliLink)
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "dev-box", state: .stopped)]))
        fleet.sync()

        let missing = "No internet connection. Ravine needs to download Ubuntu 26.04 LTS arm64."
        let setUp = UserAction.setUpComputer(name: "first", networkMode: .limited)
        let setUpWithCopyIn = UserAction.setUpComputerWithCopyIn(
            name: "copied", networkMode: .limited, copyIn: ImportSpec(source: "/tmp/app", dest: "app"))
        let cases: [(image: String, action: UserAction, code: RavineErrorCode, said: String)] = [
            ("offline", setUp, .driverFailed, missing),
            ("downloading", setUp, .driverFailed, RavineErrorCode.driverFailed.userMessage),
            ("failed", setUp, .driverFailed, missing),
            ("offline", setUp, .diskTooSmall, RavineErrorCode.diskTooSmall.userMessage),
            ("offline", setUpWithCopyIn, .driverFailed, missing),
            ("downloading", setUpWithCopyIn, .driverFailed, RavineErrorCode.driverFailed.userMessage),
            ("failed", setUpWithCopyIn, .driverFailed, missing),
            ("offline", setUpWithCopyIn, .diskTooSmall, RavineErrorCode.diskTooSmall.userMessage),
            ("offline", .start(computer: 1), .driverFailed, RavineErrorCode.driverFailed.userMessage),
        ]
        var ended: [JSONValue] = []
        for (i, c) in cases.enumerated() {
            h.backend.setFleetImage(.members([
                "state": .string(c.image), "downloaded_bytes": .uint(0), "total_bytes": .uint(943_232_000),
                "image": .string("Ubuntu 26.04 LTS arm64"), "message": .string(missing),
            ]))
            h.backend.bump(.fleet, notify: false)
            ended.append(Self.actionJSON(id: 30 + UInt64(i), action: c.action, end: "failed", code: c.code))
            h.backend.stageActions(Self.actionsEnvelope(ended: ended))
            fleet.sync()
            #expect(fleet.window(for: .local).toasts.items.last?.message == c.said, "\(c.image), \(c.action), \(c.code)")
        }
        await fleet.stopRemoteHosts()
        await h.close()
    }

    /// A secret's attach, detach and delete are busy for as long as the presenter holds
    /// them under way, on the keys the rows read, whatever row or panel sent them.
    @Test func aSecretRowReadsItsBusyStateFromTheStore() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1, s: UInt64 = 7
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .open)],
            secrets: [PresenterTestWire.secretRow(id: s, name: "github", hosts: ["a.example"])]))

        let attachId = ActionID(value: 30)
        let deleteId = ActionID(value: 31)
        h.backend.stageActions(Self.actionsEnvelope(underWay: [
            Self.actionJSON(id: attachId.value, action: .attachSecret(secret: s, computer: c, envVar: "TOKEN")),
            Self.actionJSON(id: deleteId.value, action: .deleteSecret(secret: s)),
        ]))
        h.sync()

        #expect(h.bridge.underWay(.attachment(secret: s, computer: c), kind: .attachSecret)?.id == attachId)
        #expect(h.bridge.underWay(.attachment(secret: s, computer: c), kind: .detachSecret) == nil)
        #expect(h.bridge.actions[.secret(s)]?.id == deleteId)
        // A second attach from a row drawn again finds the first under way.
        #expect(h.bridge.blocked(.attachment(secret: s, computer: c)) == .alreadyUnderWay(attachId))

        h.backend.stageActions(Self.actionsEnvelope(ended: [
            Self.actionJSON(id: attachId.value, action: .attachSecret(secret: s, computer: c, envVar: "TOKEN"), phase: "accepted", end: "done"),
            Self.actionJSON(id: deleteId.value, action: .deleteSecret(secret: s), phase: "accepted", end: "done"),
        ]))
        h.sync()
        #expect(h.bridge.actions[.attachment(secret: s, computer: c)] == nil)
        await h.close()
    }

    /// Escape in the rows is the workspace's to answer: the table leaves it alone, whatever is selected.
    @Test func escapeInTheRowsGoesOnToTheWorkspace() throws {
        final class Around: Pane {
            var escapes = 0
            override func takeEscape() -> Bool {
                escapes += 1
                return true
            }
        }
        let table = RowTable(label: "Record"), around = Around(), hosted = HostedView(around, width: 400, height: 200)
        defer { hosted.close() }
        around.pin(table)
        table.show(LatestFirstPage(oldestFirst: [(id: RowID(1), row: RowContent(kind: .fact, spoken: "one"))]))
        hosted.draw()
        #expect(hosted.window.makeFirstResponder(table.table))
        for picked in [RowID(1), nil] {
            table.select(picked)
            let before = around.escapes
            table.table.keyDown(with: KeyboardFocusTests.key(53, "\u{1b}"))
            #expect(around.escapes == before + 1 && table.selection == picked)
        }
    }

    /// A Stop picked in Jump to or the menu bar waits for its confirmation only while
    /// it can still be sent as it was asked: in the history it was picked in, while the computer
    /// is there, not held, and running or paused.
    @Test func aConfirmationHoldsOnlyWhileItsActionCanBeSentAsAsked() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let history = PresenterTestWire.historyHex(1)
        h.stageProjection(PresenterTestWire.projection(
            history: history,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .open)]))
        let stop = DestructiveConfirmation(kind: .stop, computer: c, history: history)
        #expect(stop.holds(in: h.bridge))
        #expect(stop.action.map { $0.key == .computer(c) && $0.kind == .stop } == true)
        #expect(!DestructiveConfirmation(kind: .stop, computer: c, history: "another").holds(in: h.bridge))
        #expect(!DestructiveConfirmation(kind: .stop, computer: 9_999, history: history).holds(in: h.bridge))
        #expect(DestructiveConfirmation(kind: .start, computer: c, history: history).action == nil)
        #expect(!DestructiveConfirmation(kind: .start, computer: c, history: history).holds(in: h.bridge))

        // Held by a pause under way: the confirmation goes.
        h.backend.stageActions(Self.actionsEnvelope(underWay: [
            Self.actionJSON(id: 40, action: .pause(computer: c)),
        ]))
        h.sync()
        #expect(!stop.holds(in: h.bridge))

        // Paused and not held: can still be stopped.
        h.backend.stageActions(Self.actionsEnvelope())
        h.stageProjection(PresenterTestWire.projection(
            history: history, seq: 2,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .paused, networkMode: .open)]))
        #expect(stop.holds(in: h.bridge), "a paused computer can be stopped")

        // Stopped: nothing to stop.
        h.stageProjection(PresenterTestWire.projection(
            history: history, seq: 3,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .stopped, networkMode: .open)]))
        #expect(!stop.holds(in: h.bridge))
        await h.close()
    }

    /// What a form says of its own action is the presenter's end: an unknown outcome is
    /// said to be unknown, never that the action was not done; a refusal says why; nothing is
    /// said of one done.
    @Test func aFormSaysTheEndTheStoreHolds() async throws {
        let refusal = RavineError.failed(.unknownComputer, message: "unknown_computer")
        #expect(SentAction.ended(.unknown).text == UserText.unknownActionOutcome)
        #expect(SentAction.ended(.refused(refusal)).text == refusal.userMessage)
        #expect(SentAction.ended(.failed(.driverFailed)).text == UserText.operationFailed(.driverFailed))
        #expect(SentAction.ended(.done(RavineAcceptedResult(link: 1))).text == nil)
        #expect(SentAction.ended(.done(RavineAcceptedResult(link: 1))).isDone)
        #expect(SentAction.notStarted(.notConnected).text == UserText.notConnectedForAction)
        #expect(SentAction.notStarted(.otherHistory).text == UserText.otherHistory)
        #expect(SentAction.notStarted(.alreadyUnderWay(ActionID(value: 1))).text == nil)
        for end in [ActionEnd.unknown, .refused(refusal), .failed(.driverFailed)] {
            #expect(SentAction.ended(end).text?.contains("not dropped") == false)
        }

        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .open)]))

        let refusedDrop = Submission.started(ActionID(value: 50))
        h.backend.stageActions(Self.actionsEnvelope(ended: [
            Self.actionJSON(id: 50, action: .drop(computer: 9_999), phase: "sending", end: "refused", code: .unknownComputer),
        ]))
        h.sync()
        #expect(h.bridge.sent(refusedDrop) == .ended(.refused(refusal)))
        #expect(h.bridge.sent(nil) == nil)

        let stop = Submission.started(ActionID(value: 51))
        h.backend.stageActions(Self.actionsEnvelope(underWay: [
            Self.actionJSON(id: 51, action: .stop(computer: c), phase: "sending"),
        ]))
        h.sync()
        #expect(h.bridge.sent(stop)?.isBusy == true)

        // Accepted and waiting for its operation: busy, not done, nothing to say yet.
        h.backend.stageActions(Self.actionsEnvelope(underWay: [
            Self.actionJSON(id: 51, action: .stop(computer: c), phase: "accepted", op: 7),
        ]))
        h.sync()
        #expect(h.bridge.sent(stop)?.isBusy == true)
        #expect(h.bridge.sent(stop)?.isDone == false)
        #expect(h.bridge.sent(stop)?.text == nil)

        h.backend.stageActions(Self.actionsEnvelope(ended: [
            Self.actionJSON(id: 51, action: .stop(computer: c), phase: "accepted", op: 7, end: "done"),
        ]))
        h.sync()
        #expect(h.bridge.sent(stop)?.isDone == true)
        await h.close()
    }

    /// Why the last change of a host, the mode or a port was not done is said beside
    /// its control, read from the presenter, and only while no other change of it is under way.
    @Test func aRefusalInTheSettingsSheetIsSaidBesideItsControl() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .open)]))

        h.backend.stageActions(Self.actionsEnvelope(ended: [
            Self.actionJSON(id: 60, action: .closePort(port: 9_999), phase: "sending", end: "refused", code: .unknownPort),
            Self.actionJSON(id: 61, action: .setNetworkMode(computer: 9_999, mode: .limited), phase: "sending", end: "refused", code: .unknownComputer),
        ]))
        h.sync()
        #expect(h.bridge.lastProblem(.port(9_999)) == RavineErrorCode.unknownPort.userMessage)
        #expect(h.bridge.lastProblem(.networkMode(computer: 9_999)) == RavineErrorCode.unknownComputer.userMessage)

        h.backend.stageActions(Self.actionsEnvelope(underWay: [
            Self.actionJSON(id: 62, action: .setNetworkMode(computer: c, mode: .limited), phase: "sending"),
        ]))
        h.sync()
        #expect(h.bridge.lastProblem(.networkMode(computer: c)) == nil)

        h.backend.stageActions(Self.actionsEnvelope(ended: [
            Self.actionJSON(id: 62, action: .setNetworkMode(computer: c, mode: .limited), phase: "accepted", end: "done"),
        ]))
        h.sync()
        #expect(h.bridge.lastProblem(.networkMode(computer: c)) == nil, "a change under way or done says no problem")
        await h.close()
    }

    /// A Stop, Drop or Restore asked in one history is sent in that history only.
    /// After a rebuild whose computer and checkpoint have the same numbers, confirming it
    /// sends nothing.
    @Test func aWorkspaceConfirmationIsSentOnlyInTheHistoryItWasAskedIn() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1, cp: UInt64 = 1
        let asked = PresenterTestWire.historyHex(1)
        h.stageProjection(PresenterTestWire.projection(
            history: asked,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .open, lastCheckpoint: cp)]))
        let confirmations = [
            DestructiveConfirmation(kind: .stop, computer: c, history: asked),
            DestructiveConfirmation(kind: .drop, computer: c, history: asked),
            DestructiveConfirmation(kind: .restoreCheckpoint, computer: c, history: asked, checkpoint: cp),
        ]

        // Rebuild with new history containing same computer ID and checkpoint ID.
        h.stageProjection(PresenterTestWire.projection(
            history: PresenterTestWire.historyHex(2), seq: 1,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .open, lastCheckpoint: cp)]))
        #expect(h.bridge.projection?.history != asked)
        #expect(h.bridge.projection?.computer(c) != nil)
        let callsBefore = h.backend.recordedActions.count
        for confirmation in confirmations {
            #expect(!confirmation.holds(in: h.bridge))
            #expect(confirmation.send(in: h.bridge) == .notStarted(.otherHistory), "\(confirmation.kind)")
        }
        #expect(h.backend.recordedActions.count == callsBefore, "a confirmation of the history before reached the engine")
        await h.close()
    }

    /// A confirmation does not hold while the engine is not connected, so its button
    /// is off instead of sending into nothing.
    @Test func aConfirmationNeedsALiveConnection() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let history = PresenterTestWire.historyHex(1)
        h.stageProjection(PresenterTestWire.projection(
            history: history,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .open)]))
        let stop = DestructiveConfirmation(kind: .stop, computer: c, history: history)
        #expect(stop.holds(in: h.bridge))
        h.backend.modifyHost(0) {
            $0.phase = .disconnected
            $0.code = RavineErrorCode.engineUnreachable.rawCode
        }
        h.backend.bump(.fleet, notify: false)
        h.sync()
        #expect(!stop.holds(in: h.bridge))
        await h.close()
    }

    /// A second activation of a form that finds its own action under way leaves that
    /// action recorded, so the form still follows it.
    @Test func aSecondActivationKeepsTheFormsOwnAction() {
        let own = ActionID(value: 7)
        var mine: Submission? = .started(own)
        mine.record(.notStarted(.alreadyUnderWay(own)))
        #expect(mine == .started(own))
        var other: Submission?
        other.record(.notStarted(.alreadyUnderWay(own)))
        #expect(other == .notStarted(.alreadyUnderWay(own)))
        other.record(.started(ActionID(value: 8)))
        #expect(other == .started(ActionID(value: 8)))
    }

    /// A secret's value held by another key's call is said as such.
    @Test func aSecretValueInUseIsSaid() {
        #expect(SentAction.notStarted(.secretValueInUse(ActionID(value: 1))).text != nil)
        #expect(SentAction.notStarted(.alreadyUnderWay(ActionID(value: 1))).text == nil)
    }

    /// The new computer panel opens the computer the engine said it made, in the
    /// history it was asked in only, and finds it by its name when the answer names none.
    @Test func theNewComputerPanelOpensOnlyWhatItMadeInItsHistory() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let history = PresenterTestWire.historyHex(1)
        h.stageProjection(PresenterTestWire.projection(
            history: history,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .open)]))
        let named = RavineAcceptedResult(op: nil, computer: c)
        #expect(NewComputerPanel.computerToOpen(after: named, name: "dev-box", askedIn: history, bridge: h.bridge) == c)
        #expect(NewComputerPanel.computerToOpen(after: named, name: "dev-box", askedIn: "another", bridge: h.bridge) == nil)
        #expect(NewComputerPanel.computerToOpen(after: RavineAcceptedResult(), name: "dev-box", askedIn: history, bridge: h.bridge) == c)
        #expect(NewComputerPanel.computerToOpen(after: RavineAcceptedResult(), name: "nowhere", askedIn: history, bridge: h.bridge) == nil)
        await h.close()
    }

    /// Once a computer setup has been accepted and the real `.settingUp` computer row is present in
    /// the projection, Overview renders one lane for it rather than duplicating a ghost lane.
    @Test func overviewDeduplicatesGhostLaneOnceSettingUpComputerLands() async throws {
        let h = try PresenterHarness()
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "first-box", state: .settingUp, networkMode: .limited, op: 1)],
            operations: [PresenterTestWire.operationRow(id: 1, computer: 1, kind: .setup)]))
        h.backend.stageActions(Self.actionsEnvelope(underWay: [
            Self.actionJSON(id: 1, action: .setUpComputer(name: "first-box", networkMode: .limited), phase: "accepted", op: 1),
        ]))
        h.sync()

        let model = OverviewWorkbenchModel.build(bridge: h.bridge, window: h.window, nowNs: 100_000_000_000)
        #expect(model.lanes.count == 1)
        #expect(model.lanes.first?.isGhost == false)
        #expect(model.lanes.first?.name == "first-box")
        #expect(model.lanes.first?.state == .settingUp)
        await h.close()
    }
}

// ---------------------------------------------------------------------------------------------
// Copying a receipt
// ---------------------------------------------------------------------------------------------

struct ReceiptCopyTests {
    let first = ReceiptKey.receipt(1)
    let second = ReceiptKey.receipt(2)

    @Test func aCopyOfTheReceiptShownIsWritten() throws {
        var copy = ReceiptCopy()
        let roundBegun = copy.begin(first, format: .markdown)
        let round = try #require(roundBegun)
        #expect(copy.isCopying)
        let again = copy.begin(first, format: .markdown)
        #expect(again == nil)
        var written: [String] = []
        let wrote = copy.deliver("text", key: first, round: round, cancelled: false) { written.append($0) }
        #expect(wrote)
        #expect(written == ["text"])
        #expect(copy.showsCopied(.markdown))
        copy.settle(round: round)
        #expect(copy.phase == .idle)
    }

    /// The strip moved to another receipt, and copied it, before the first export ended.
    @Test func aStaleCopyNeverWritesTheClipboard() throws {
        var copy = ReceiptCopy()
        let oldBegun = copy.begin(first, format: .markdown)
        let old = try #require(oldBegun)
        copy.reset()
        let newBegun = copy.begin(second, format: .markdown)
        let new = try #require(newBegun)
        var written: [String] = []
        let wroteOld = copy.deliver("old text", key: first, round: old, cancelled: false) { written.append($0) }
        #expect(!wroteOld)
        #expect(written.isEmpty)
        #expect(copy.phase == .copying(second, format: .markdown, round: new))
        let wroteNew = copy.deliver("new text", key: second, round: new, cancelled: false) { written.append($0) }
        #expect(wroteNew)
        #expect(written == ["new text"])
        // The old copy's "Copied" mark does not clear the new one's.
        copy.settle(round: old)
        #expect(copy.showsCopied(.markdown))
    }

    @Test func aCancelledOrFailedCopyWritesNothing() throws {
        var copy = ReceiptCopy()
        let roundBegun = copy.begin(first, format: .markdown)
        let round = try #require(roundBegun)
        var written: [String] = []
        let wroteCancelled = copy.deliver("text", key: first, round: round, cancelled: true) { written.append($0) }
        #expect(!wroteCancelled)
        #expect(copy.isCopying)
        let wroteFailed = copy.deliver(nil, key: first, round: round, cancelled: false) { written.append($0) }
        #expect(!wroteFailed)
        #expect(written.isEmpty)
        #expect(copy.phase == .idle)
    }
}

// ---------------------------------------------------------------------------------------------
// Quitting
// ---------------------------------------------------------------------------------------------

struct TerminationPhaseTests {
    @Test func theFirstQuitWaitsAndAppKitIsAnsweredOnce() {
        var phase = TerminationPhase.running
        let first = phase.askToQuit()
        #expect(first == .beginQuit)
        #expect(phase == .quittingApp)
        // The presenter closed, then the wait ran out: one answer.
        let closed = phase.reply()
        let waitRanOut = phase.reply()
        #expect(closed && !waitRanOut)
        #expect(phase == .replied)
        let late = phase.askToQuit()
        #expect(late == .quitNow)
        #expect(phase == .replied)
    }

    /// A second Quit while stopping quits at once, and no answer follows it.
    @Test func aSecondQuitWhileStoppingQuitsAtOnce() {
        var phase = TerminationPhase.running
        let first = phase.askToQuit()
        let entered = phase.enterStoppingComputers()
        let second = phase.askToQuit()
        let reply = phase.reply()
        #expect(first == .beginQuit && entered && second == .quitNow && !reply)
    }

    @Test func cancellingReturnsToRunningSoALaterQuitWorks() {
        var phase = TerminationPhase.running
        let first = phase.askToQuit()
        let enteredAsking = phase.enterAsking()
        let whileAsking = phase.askToQuit()
        let cancelled = phase.cancel()
        let afterCancel = phase
        let cancelAgain = phase.cancel()
        let second = phase.askToQuit()
        let replied = phase.reply()
        #expect(first == .beginQuit && enteredAsking && whileAsking == .alreadyAsking)
        #expect(cancelled && afterCancel == .running && !cancelAgain)
        #expect(second == .beginQuit && replied)
    }

    @Test func nothingAnswersAQuitNeverAsked() {
        var phase = TerminationPhase.running
        let reply = phase.reply()
        #expect(!reply)
        #expect(phase == .running)
    }
}

struct QuitPolicyTests {
    private static func projection(
        computers: [(UInt64, String, String)] = [],
        opsCount: Int = 0
    ) -> RavineProjection {
        let rows: [[String: Any]] = computers.map { id, name, state in
            [
                "id": id, "name": name, "state": state, "network_mode": "closed",
                "last_checkpoint": NSNull(), "parent_computer": NSNull(),
                "parent_checkpoint": NSNull(), "op": NSNull(), "hosts": [] as [String], "read_hosts": [] as [String],
                "ask_unlisted": false, "ask_revision": UInt64(0), "services": [Any](),
            ]
        }
        let ops: [[String: Any]] = (0..<opsCount).map { i in
            [
                "id": UInt64(i + 1), "kind": "start", "computer": UInt64(1),
                "secret": NSNull(), "checkpoint": NSNull(),
                "link": NSNull(), "port": NSNull(),
            ]
        }
        return Wire.decode(RavineProjection.self, [
            "v": 7, "history": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "seq": UInt64(1),
            "computers": rows, "secrets": [] as [Any], "attachments": [] as [Any],
            "links": [] as [Any], "ports": [] as [Any], "listeners": [] as [Any], "port_grants": [] as [Any], "operations": ops,
            "rules": [] as [Any], "ask_lines": [] as [Any], "extensions": [] as [Any],
        ] as [String: Any])
    }

    /// The engine's one code for a computer that is being set up and for a time that is over is told apart by whether
    /// the time is over: what was shown before the quit may be neither.
    @Test func aStopThatFailedSaysWhichWayItDid() {
        let busy = RavineError.failed(.operationUnderWay, message: "operation_under_way")
        let timedOut = "Timed out waiting for every computer to stop."
        func why(_ error: RavineError, _ settingUp: [String], _ isTimeOver: Bool) -> String {
            PresenterBridge.whyNotStopped(error, settingUp: settingUp, isTimeOver: isTimeOver)
        }
        #expect(why(busy, ["web"], false) == "web is still setting up and cannot be stopped until setup finishes.")
        #expect(why(busy, ["web"], true) == timedOut)
        #expect(why(busy, [], true) == timedOut)
        // One that began since is known by no name.
        #expect(why(busy, [], false) == busy.userMessage)
        #expect(why(.failed(.engineUnreachable, message: ""), ["web"], true) == UserText.notConnected)
    }

    @Test func anyTimeAQuitIsGivenIsOneThePresenterTakes() {
        for (limit, ms) in [
            (Duration.zero, 0), (.milliseconds(1_250), 1_250), (.microseconds(1_999), 1), (.seconds(20), 20_000), (.seconds(-3), 0),
            (.milliseconds(-1), 0), (.seconds(4_294_967), 4_294_967_000), (.seconds(4_294_968), .max), (.seconds(Int64.max), .max),
            (.seconds(Int64.min), 0),
        ] as [(Duration, UInt32)] {
            #expect(PresenterBridge.milliseconds(limit) == ms, "\(limit)")
        }
    }

    @Test func disconnectedQuitsAppOnlyWithoutPrompting() {
        let p = Self.projection(computers: [(1, "main", "running")])
        #expect(QuitPlan.decide(isLive: false, projection: p, savedBehavior: .ask) == .quitUnconnected)
        #expect(QuitPlan.decide(isLive: true, projection: nil, savedBehavior: .ask) == .quitUnconnected)
    }

    /// Told to stop the computers, a quit never leaves in silence computers that may run: not while the
    /// engine is away, nor before it was reached. Where the last state seen shows none active, it does.
    @Test func anOrderToStopComputersHoldsWhileTheEngineIsAway() {
        let active = Self.projection(computers: [(1, "main", "running")])
        let idle = Self.projection(computers: [(1, "main", "stopped")])
        for (saved, override) in [(QuitBehavior.stopComputers, nil), (.ask, QuitBehavior.stopComputers), (.keepRunning, .stopComputers)] {
            func plan(_ p: RavineProjection?) -> QuitPlan {
                QuitPlan.decide(isLive: false, projection: p, savedBehavior: saved, override: override)
            }
            #expect(plan(active) == .stopComputersAndQuit)
            #expect(plan(nil) == .stopComputersAndQuit)
            #expect(plan(idle) == .quitUnconnected)
        }
        #expect(QuitPlan.decide(isLive: false, projection: active, savedBehavior: .stopComputers, override: .keepRunning) == .quitUnconnected)
    }

    /// A computer being made from a recipe is not in the engine's state, and ends with the app: whatever the
    /// setting, the quit asks before anything else.
    @Test func aComputerBeingMadeFromARecipeIsAskedAbout() {
        let idle = Self.projection(computers: [(1, "main", "stopped")]), active = Self.projection(computers: [(1, "main", "running")])
        let web = RecipeSetupRun.Making(computer: "web", recipe: "dev"), api = RecipeSetupRun.Making(computer: "api", recipe: "dev")
        for behavior in QuitBehavior.allCases {
            for (isLive, p) in [(true, idle), (true, active), (false, active)] {
                let plan = QuitPlan.decide(isLive: isLive, projection: p, savedBehavior: behavior)
                #expect(QuitPlan.decide(isLive: isLive, projection: p, savedBehavior: behavior, making: [web]) == .confirmStopping([web], then: plan))
            }
        }
        #expect(QuitMakingWords.headline([web]) == "web is still being made from dev.")
        #expect(QuitMakingWords.detail([web]) == "Quitting now stops it.")
        #expect(QuitMakingWords.headline([web, api]) == "2 computers are still being made from a recipe.")
        #expect(QuitMakingWords.detail([web, api]) == "web, api: quitting now stops them.")
    }

    @Test func idleStopsAppEngineDirectlyWhateverTheSetting() {
        let idle = Self.projection(computers: [(1, "main", "stopped")])
        for behavior in QuitBehavior.allCases {
            #expect(QuitPlan.decide(isLive: true, projection: idle, savedBehavior: behavior) == .stopIdleEngineAndQuit)
        }
    }

    @Test func activeComputersFollowSavedBehaviorAndOneOffOverride() {
        let active = Self.projection(computers: [(1, "main", "running"), (2, "fork", "paused")])
        let summary = ActiveComputersSummary(projection: active)
        #expect(summary.activeCount == 2)
        #expect(summary.stoppable.count == 2)
        #expect(summary.headline == "2 computers are active.")

        #expect(QuitPlan.decide(isLive: true, projection: active, savedBehavior: .ask) == .prompt(summary))
        #expect(QuitPlan.decide(isLive: true, projection: active, savedBehavior: .keepRunning) == .keepRunningAndQuit)
        #expect(QuitPlan.decide(isLive: true, projection: active, savedBehavior: .stopComputers) == .stopComputersAndQuit)
        #expect(QuitPlan.decide(isLive: true, projection: active, savedBehavior: .keepRunning, override: .stopComputers) == .stopComputersAndQuit)
        #expect(QuitPlan.decide(isLive: true, projection: active, savedBehavior: .stopComputers, override: .keepRunning) == .keepRunningAndQuit)
    }

    @Test func promptCancelNeverPersistsPreference() {
        let cancelled = QuitPromptResolution.resolve(.cancel)
        #expect(cancelled.action == .cancel)
        #expect(cancelled.newSavedBehavior == nil)

        let keepOnce = QuitPromptResolution.resolve(.keepRunning(remember: false))
        #expect(keepOnce.action == .keepRunningAndQuit)
        #expect(keepOnce.newSavedBehavior == nil)

        let keepAlways = QuitPromptResolution.resolve(.keepRunning(remember: true))
        #expect(keepAlways.action == .keepRunningAndQuit)
        #expect(keepAlways.newSavedBehavior == .keepRunning)

        let stopAlways = QuitPromptResolution.resolve(.stopComputers(remember: true))
        #expect(stopAlways.action == .stopComputersAndQuit)
        #expect(stopAlways.newSavedBehavior == .stopComputers)
    }

    @Test func quitBehaviorRoundTripsInUserDefaults() {
        let suiteName = "ravine.tests.quitBehavior.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(QuitBehavior.load(from: defaults) == .ask)
        QuitBehavior.stopComputers.save(to: defaults)
        #expect(QuitBehavior.load(from: defaults) == .stopComputers)
        QuitBehavior.keepRunning.save(to: defaults)
        #expect(QuitBehavior.load(from: defaults) == .keepRunning)
    }
}

@MainActor
@Suite
struct QuitBridgeCloseTests {
    @Test func stopsRunningAndPausedComputersThenStopsManagedEngine() async throws {
        let h = try PresenterHarness()
        func stage(_ seq: UInt64, _ main: ComputerState, _ fork: ComputerState) {
            h.stageProjection(PresenterTestWire.projection(seq: seq, computers: [
                PresenterTestWire.computerRow(id: 1, name: "main", state: main, networkMode: .closed),
                PresenterTestWire.computerRow(id: 2, name: "fork", state: fork, networkMode: .closed),
            ]))
        }
        stage(1, .running, .paused)
        let fleet = FleetStore(bridge: h.bridge, registry: nil, cliLinkReader: EngineLauncherTests.noCliLink)
        func stops() -> [UInt64] {
            h.backend.recordedActions.compactMap { action in
                guard case .stop(let id)? = action.data.flatMap(UserAction.init(engineCall:)) else { return nil }
                return id
            }
        }

        async let stopping = QuitWork.stopComputers(fleet: fleet, within: .seconds(20))
        try await waitUntil("both are asked") { stops() == [1, 2] }
        #expect(!h.bridge.isClosed)
        stage(2, .stopped, .stopped)
        #expect(await stopping == .allStopped)
        #expect(!h.bridge.isClosed && h.backend.closeCalls.isEmpty)

        var hasWaited = false
        await QuitWork.stopEngine(fleet: fleet) { hasWaited = true }
        #expect(h.bridge.isClosed && hasWaited)
        #expect(h.backend.closeCalls.map(\.quitMode) == [.stopIdle])
    }

    @Test func unmanagedEngineRefusesAppManagedStop() async throws {
        let h = try PresenterHarness()
        h.stageProjection(PresenterTestWire.projection())
        h.backend.setActHandler { recorded, backend throws(RavineError) in
            if recorded.kind == "stop_engine" {
                backend.stageJobResult(
                    id: 1,
                    PresenterTestWire.jobAnswer(
                        id: 1, host: 0, what: "stop_engine", state: .ended,
                        code: RavineErrorCode.notAllowed.rawCode,
                        result: .string("not_allowed")),
                    notify: true)
                return .queued(1)
            }
            return .queued(0)
        }

        do {
            try await h.bridge.stopEngine(force: false, appManagedOnly: true)
            Issue.record("expected .notAllowed for unmanaged engine stop")
        } catch {
            #expect(error.code == .notAllowed)
        }
        await h.close()
    }

    @Test func failsFastWhenComputerIsSettingUp() async throws {
        let h = try PresenterHarness()
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "fresh", state: .settingUp, networkMode: .closed, op: 1)],
            operations: [PresenterTestWire.operationRow(id: 1, computer: 1, kind: .setup)]))
        h.backend.setCloseError(.failed(.operationUnderWay, message: "operation_under_way"))

        let outcome = await h.bridge.close(carryingOut: .stopComputersAndQuit, within: .seconds(10))
        if case .failed(let reason) = outcome {
            #expect(reason.contains("fresh"))
            #expect(reason.contains("setting up"))
        } else {
            Issue.record("expected .failed for setting_up computer, got \(outcome)")
        }
    }

    /// A computer that would not stop is named with the reason, and the app goes on with the connections it has.
    @Test func surfacesStopFailureAndKeepsTheConnectionsWhenStayingOpen() async throws {
        let h = try PresenterHarness()
        h.stageProjection(PresenterTestWire.projection(
            computers: [PresenterTestWire.computerRow(id: 1, name: "main", state: .running, networkMode: .closed)]))
        h.backend.setActHandler { _, _ throws(RavineError) in throw .failed(.driverFailed, message: "driver_failed") }
        let fleet = FleetStore(bridge: h.bridge, registry: nil, cliLinkReader: EngineLauncherTests.noCliLink)

        let outcome = await QuitWork.stopComputers(fleet: fleet, within: .seconds(10))
        if case .failed(let reason) = outcome {
            #expect(reason.contains("main") && reason.contains(RavineErrorCode.driverFailed.userMessage))
        } else {
            Issue.record("expected .failed when stop fails, got \(outcome)")
        }
        #expect(fleet.bridge === h.bridge && !h.bridge.isClosed && h.bridge.connectionState.isLive)
        #expect(h.backend.closeCalls.isEmpty)
        await QuitWork.leaveEngine(fleet: fleet)
        #expect(h.bridge.isClosed && h.backend.closeCalls.map(\.quitMode) == [.detach])
    }
}
