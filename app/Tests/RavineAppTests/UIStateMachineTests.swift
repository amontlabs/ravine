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
        case openSwitcher, toggleSwitcher, closeSwitcher, closeAll

        static let panels: [ShellPanel] = [.newComputer, .jumpTo]
        static var allCases: [Step] {
            panels.map(Step.open) + panels.map(Step.toggle) + panels.map(Step.close)
                + [.openSwitcher, .toggleSwitcher, .closeSwitcher, .closeAll]
        }

        @MainActor func apply(_ shell: ShellState) {
            switch self {
            case .open(let p): shell.open(p)
            case .toggle(let p): shell.toggle(p)
            case .close(let p): shell.close(p)
            case .openSwitcher: shell.openSwitcher()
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
            case .openSwitcher: .switcher
            case .toggleSwitcher: overlay == .switcher ? .none : .switcher
            case .closeSwitcher: overlay == .switcher ? .none : overlay
            case .closeAll: .none
            }
        }
    }

    /// Every sequence of three steps from every overlay: each step does what it says, and a
    /// panel and the list never show together.
    @Test func everyStepLeavesOneOverlayAtMost() {
        let starts: [Step?] = [nil, .openSwitcher] + Step.panels.map { Step.open($0) }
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
        shell.openSwitcher()
        shell.close()
        #expect(!shell.showsSwitcher)
        #expect(shell.overlay == .none)
    }

    @Test func openingThePanelOrTheListReplacesTheOther() {
        let shell = ShellState()
        shell.open(.newComputer)
        shell.openSwitcher()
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
// Actions, as the views read them from the store
// ---------------------------------------------------------------------------------------------

@MainActor
@Suite struct StoreActionViewTests {
    /// Sets up and starts one computer through the store.
    func runningComputer(_ h: Harness, _ name: String = "dev-box") async throws -> UInt64 {
        h.engine.autoFinish = true
        await h.store.submitAnswered(.setUpComputer(name: name, networkMode: .open))
        try await h.converge("setup of \(name)")
        let c = try #require(h.store.projection?.computers.first { $0.name == name }?.id)
        await h.store.submitAnswered(.start(computer: c))
        try await h.eventually("\(name) running") { h.store.projection?.computer(c)?.state == .running && h.store.actions.isEmpty }
        h.engine.autoFinish = false
        return c
    }

    /// Overview's row and the menu bar's row of one link read one answer from the
    /// store, so both show it under way, and both say why the last one was not done once it
    /// ends. Neither keeps it: a row drawn again reads the same.
    @Test func everyViewOfALinkShowsTheSameAnswer() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let link = try #require(h.engine.requestLink(c))
        try await h.converge("link asked")
        #expect(LinkAnswer(store: h.store, link: link) == LinkAnswer(store: h.store, link: link))
        #expect(LinkAnswer(store: h.store, link: link).underWay == nil)

        h.engine.locked { h.engine.holdActions = true }
        _ = try started(h.store.submit(.approveLink(link: link)))
        let overview = LinkAnswer(store: h.store, link: link)
        let menuBar = LinkAnswer(store: h.store, link: link)
        #expect(overview == menuBar)
        #expect(overview.underWay == .approveLink)
        #expect(overview.isDisabled(live: true), "a second answer could be sent")
        #expect(h.store.submit(.denyLink(link: link)) == .notStarted(.alreadyUnderWay(h.store.actions[.link(link)]!.id)))
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()

        let missing: UInt64 = 9_999
        let refused = try started(h.store.submit(.denyLink(link: missing)))
        try await h.eventually("refused") { endOf(h, refused) != nil }
        let answer = LinkAnswer(store: h.store, link: missing)
        #expect(answer.underWay == nil)
        #expect(answer.problem == endOf(h, refused)?.text)
        #expect(answer.problem != nil)
        #expect(!answer.isDisabled(live: true))
        await h.stop()
    }

    /// A sign-in answers on the port its page names. One another program holds is said with that port and
    /// what helps: there is no other port to choose.
    @Test func aSignInWhosePortIsTakenSaysWhatHelps() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let link = try #require(h.engine.requestLink(c))
        try await h.converge("link asked")
        h.engine.locked { h.engine.portsInUse = [8_400] }
        let refused = try started(h.store.submit(.approveLink(link: link)))
        try await h.eventually("refused") { endOf(h, refused) != nil }
        let said = "Port 8400 is in use on your Mac. Close the program that uses it, or paste the address the browser ends on."
        #expect(LinkAnswer(store: h.store, link: link).problem == said)
        #expect(h.store.toasts.items.map(\.message).contains(said))
        for text in [UserAction.Kind.approveLink.words(for: .portBusy), UserAction.Kind.approveLink.words(ofFailure: .portBusy)] {
            #expect(text?.hasPrefix("The port of this sign-in is in use on your Mac.") == true)
        }
        #expect(UserAction.Kind.openPort.words(for: .portBusy) == nil, "a forward may take another port")
        await h.stop()
    }

    /// A secret's attach, detach and delete are busy for as long as the store holds
    /// them under way, on the keys the rows read, whatever row or panel sent them.
    @Test func aSecretRowReadsItsBusyStateFromTheStore() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        await h.store.submitAnswered(.addSecret(name: "github", allowedHosts: ["a.example"], value: SecretBytes(copying: [1])))
        try await h.converge("secret added")
        let s = try #require(h.store.projection?.secrets.first { $0.name == "github" }?.id)

        h.engine.locked {
            h.engine.autoFinish = true
            h.engine.holdActions = true
        }
        let attach = try started(h.store.submit(.attachSecret(secret: s, computer: c, envVar: "TOKEN")))
        #expect(h.store.underWay(.attachment(secret: s, computer: c), kind: .attachSecret)?.id == attach)
        #expect(h.store.underWay(.attachment(secret: s, computer: c), kind: .detachSecret) == nil)
        let delete = try started(h.store.submit(.deleteSecret(secret: s)))
        #expect(h.store.actions[.secret(s)]?.id == delete)
        // A second attach from a row drawn again finds the first under way.
        #expect(h.store.blocked(.attachment(secret: s, computer: c)) == .alreadyUnderWay(attach))
        try await h.eventually("action held") { h.engine.locked { h.engine.actionsWaiting } >= 1 }
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        try await h.eventually("both ended") { endOf(h, attach) != nil && endOf(h, delete) != nil }
        #expect(h.store.actions[.attachment(secret: s, computer: c)] == nil)
        await h.stop()
    }

    /// Escape on `RecorderTableView` clears a visible selection first; with nothing selected (or
    /// while hidden behind another lens), it hands Escape to the shell.
    @Test func recorderTableEscapeClearsVisibleSelectionThenCallsShell() {
        final class OneRowSource: NSObject, NSTableViewDataSource {
            func numberOfRows(in tableView: NSTableView) -> Int { 1 }
        }
        let source = OneRowSource()
        let table = RecorderTableView()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("record")))
        table.allowsEmptySelection = true
        table.dataSource = source
        table.reloadData()

        var escapes = 0
        table.onEscape = { escapes += 1 }

        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        table.cancelOperation(nil)
        #expect(table.selectedRow == -1)
        #expect(escapes == 0)

        table.cancelOperation(nil)
        #expect(escapes == 1)

        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        table.isInteractive = false
        table.cancelOperation(nil)
        #expect(table.selectedRow == 0)
        #expect(escapes == 2)
    }

    /// A Stop picked in Jump to or the menu bar waits for its confirmation only while
    /// it can still be sent as it was asked: in the history it was picked in, while the computer
    /// is there, not held, and running or paused.
    @Test func aConfirmationHoldsOnlyWhileItsActionCanBeSentAsAsked() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let history = h.store.projection?.history
        let stop = DestructiveConfirmation(kind: .stop, computer: c, history: history)
        #expect(stop.holds(in: h.store))
        #expect(stop.action.map { $0.key == .computer(c) && $0.kind == .stop } == true)
        #expect(!DestructiveConfirmation(kind: .stop, computer: c, history: "another").holds(in: h.store))
        #expect(!DestructiveConfirmation(kind: .stop, computer: 9_999, history: history).holds(in: h.store))
        #expect(DestructiveConfirmation(kind: .start, computer: c, history: history).action == nil)
        #expect(!DestructiveConfirmation(kind: .start, computer: c, history: history).holds(in: h.store))

        // Held by a pause under way: the confirmation goes.
        h.engine.locked { h.engine.holdActions = true }
        let pause = try started(h.store.submit(.pause(computer: c)))
        #expect(!stop.holds(in: h.store))
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        _ = try await answered(h, pause)
        h.engine.finishAll()
        try await h.eventually("paused") { h.store.projection?.computer(c)?.state == .paused && h.store.actions.isEmpty }
        #expect(stop.holds(in: h.store), "a paused computer can be stopped")

        // Stopped: nothing to stop.
        h.engine.autoFinish = true
        await h.store.submitAnswered(.resume(computer: c))
        try await h.eventually("running") { h.store.projection?.computer(c)?.state == .running && h.store.actions.isEmpty }
        await h.store.submitAnswered(.stop(computer: c))
        try await h.eventually("stopped") { h.store.projection?.computer(c)?.state == .stopped && h.store.actions.isEmpty }
        #expect(!stop.holds(in: h.store))
        await h.stop()
    }

    /// What a form says of its own action is the store's end: an unknown outcome is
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

        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let refusedDrop = h.store.submit(.drop(computer: 9_999))
        let id = try started(refusedDrop)
        try await h.eventually("refused") { endOf(h, id) != nil }
        #expect(h.store.sent(refusedDrop) == .ended(.refused(refusal)))
        #expect(h.store.sent(nil) == nil)

        h.engine.locked { h.engine.holdActions = true }
        let stop = h.store.submit(.stop(computer: c))
        let stopId = try started(stop)
        #expect(h.store.sent(stop)?.isBusy == true)
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        _ = try await answered(h, stopId)
        // Accepted and waiting for its operation: busy, not done, nothing to say yet.
        #expect(h.store.sent(stop)?.isBusy == true)
        #expect(h.store.sent(stop)?.isDone == false)
        #expect(h.store.sent(stop)?.text == nil)
        h.engine.finishAll()
        try await h.eventually("stopped") { h.store.sent(stop)?.isDone == true }
        await h.stop()
    }

    /// Why the last change of a host, the mode or a port was not done is said beside
    /// its control, read from the store, and only while no other change of it is under way.
    @Test func aRefusalInTheSettingsSheetIsSaidBesideItsControl() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let port = try started(h.store.submit(.closePort(port: 9_999)))
        let mode = try started(h.store.submit(.setNetworkMode(computer: 9_999, mode: .limited)))
        try await h.eventually("refused") { endOf(h, port) != nil && endOf(h, mode) != nil }
        #expect(h.store.lastProblem(.port(9_999)) == endOf(h, port)?.text)
        #expect(h.store.lastProblem(.port(9_999)) != nil)
        #expect(h.store.lastProblem(.networkMode(computer: 9_999)) == endOf(h, mode)?.text)

        h.engine.locked { h.engine.holdActions = true }
        let changed = try started(h.store.submit(.setNetworkMode(computer: c, mode: .limited)))
        #expect(h.store.lastProblem(.networkMode(computer: c)) == nil)
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        _ = try await answered(h, changed)
        #expect(h.store.lastProblem(.networkMode(computer: c)) == nil, "a change under way or done says no problem")
        await h.stop()
    }

    /// A Stop, Drop or Restore asked in one history is sent in that history only.
    /// After a rebuild whose computer and checkpoint have the same numbers, confirming it
    /// sends nothing.
    @Test func aWorkspaceConfirmationIsSentOnlyInTheHistoryItWasAskedIn() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        h.engine.autoFinish = true
        await h.store.submitAnswered(.createCheckpoint(computer: c))
        try await h.eventually("checkpoint") { h.store.projection?.computer(c)?.lastCheckpoint != nil && h.store.actions.isEmpty }
        let cp = try #require(h.store.projection?.computer(c)?.lastCheckpoint)
        let asked = h.store.projection?.history
        let confirmations = [
            DestructiveConfirmation(kind: .stop, computer: c, history: asked),
            DestructiveConfirmation(kind: .drop, computer: c, history: asked),
            DestructiveConfirmation(kind: .restoreCheckpoint, computer: c, history: asked, checkpoint: cp),
        ]
        h.engine.autoFinish = false
        h.engine.rebuild()
        try await h.eventually("new history") { h.store.projection?.history != asked && h.converged }
        #expect(h.store.projection?.computer(c) != nil, "the new history has no computer \(c)")
        let calls = h.engine.locked { h.engine.clientCalls }
        for confirmation in confirmations {
            #expect(!confirmation.holds(in: h.store))
            #expect(confirmation.send(in: h.store) == .notStarted(.otherHistory), "\(confirmation.kind)")
        }
        #expect(h.engine.locked { h.engine.clientCalls } == calls, "a confirmation of the history before reached the engine")
        await h.stop()
    }

    /// A confirmation does not hold while the engine is not connected, so its button
    /// is off instead of sending into nothing.
    @Test func aConfirmationNeedsALiveConnection() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let stop = DestructiveConfirmation(kind: .stop, computer: c, history: h.store.projection?.history)
        #expect(stop.holds(in: h.store))
        h.engine.crash()
        try await h.eventually("disconnected") { h.disconnected }
        #expect(!stop.holds(in: h.store))
        h.engine.restart()
        await h.stop()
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
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let history = h.store.projection?.history
        let named = RavineAcceptedResult(op: nil, computer: c)
        #expect(NewComputerPanel.computerToOpen(after: named, name: "dev-box", askedIn: history, store: h.store) == c)
        #expect(NewComputerPanel.computerToOpen(after: named, name: "dev-box", askedIn: "another", store: h.store) == nil)
        #expect(NewComputerPanel.computerToOpen(after: RavineAcceptedResult(), name: "dev-box", askedIn: history, store: h.store) == c)
        #expect(NewComputerPanel.computerToOpen(after: RavineAcceptedResult(), name: "nowhere", askedIn: history, store: h.store) == nil)
        await h.stop()
    }

    /// Once a computer setup has been accepted and the real `.settingUp` computer row is present in
    /// the projection, Overview renders one lane for it rather than duplicating a ghost lane.
    @Test func overviewDeduplicatesGhostLaneOnceSettingUpComputerLands() async throws {
        let h = Harness()
        try await h.start()
        h.engine.autoFinish = false
        let setupId = try started(h.store.submit(.setUpComputer(name: "first-box", networkMode: .limited)))
        try await h.eventually("settingUp computer landed") {
            h.store.projection?.computers.contains { $0.name == "first-box" && $0.state == .settingUp } == true
                && underWayOf(h, setupId)?.phase != .sending
        }
        let model = OverviewWorkbenchModel.build(store: h.store, nowNs: 100_000_000_000)
        #expect(model.lanes.count == 1)
        #expect(model.lanes.first?.isGhost == false)
        #expect(model.lanes.first?.name == "first-box")
        #expect(model.lanes.first?.state == .settingUp)

        h.engine.finishAll()
        try await h.eventually("setup done") { endOf(h, setupId)?.isDone == true }
        await h.stop()
    }

    func started(_ submission: Submission) throws -> ActionID {
        guard case .started(let id) = submission else { throw TimedOut(description: "not started: \(submission)") }
        return id
    }

    /// Waits until the engine answered the call of action `id`.
    func answered(_ h: Harness, _ id: ActionID) async throws -> ActionID {
        try await h.eventually("answered") { underWayOf(h, id).map { $0.phase != .sending } ?? true }
        return id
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
        // The store closed, then the wait ran out: one answer.
        let storeClosed = phase.reply()
        let waitRanOut = phase.reply()
        #expect(storeClosed && !waitRanOut)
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
struct QuitStopCoordinatorTests {
    private func addAndStart(_ h: Harness, _ name: String) async throws -> UInt64 {
        h.engine.autoFinish = true
        h.engine.autoOutcome = .done
        await h.store.submitAnswered(.setUpComputer(name: name, networkMode: .closed))
        try await h.converge("setup of \(name)")
        let c = try #require(h.store.projection?.computers.first { $0.name == name }?.id)
        await h.store.submitAnswered(.start(computer: c))
        try await h.eventually("\(name) running") { h.store.projection?.computer(c)?.state == .running && h.store.actions.isEmpty }
        return c
    }

    @Test func stopsRunningAndPausedComputersThenStopsManagedEngine() async throws {
        let h = Harness()
        try await h.start()
        let main = try await addAndStart(h, "main")
        let fork = try await addAndStart(h, "fork")
        await h.store.submitAnswered(.pause(computer: fork))
        try await h.eventually("fork paused") { h.store.projection?.computer(fork)?.state == .paused && h.store.actions.isEmpty }

        let outcome = await QuitStopCoordinator.stopAllComputers(
            in: h.store,
            timeout: .seconds(20),
            pollInterval: .milliseconds(10)
        )
        #expect(outcome == .allStopped)
        #expect(h.store.projection?.computer(main)?.state == .stopped)
        #expect(h.store.projection?.computer(fork)?.state == .stopped)

        let stopErr = await h.store.requestEngineStop(force: false, appManagedOnly: true)
        #expect(stopErr == nil)
        #expect(h.engine.engineStopped)
        await h.stop()
    }

    @Test func unmanagedEngineRefusesAppManagedStop() async throws {
        let h = Harness()
        h.engine.managedByApp = false
        try await h.start()

        let stopErr = await h.store.requestEngineStop(force: false, appManagedOnly: true)
        #expect(stopErr?.code == .notAllowed)
        #expect(!h.engine.engineStopped)
        await h.stop()
    }

    @Test func failsFastWhenComputerIsSettingUp() async throws {
        let h = Harness()
        try await h.start()
        h.engine.autoFinish = false
        let submission = h.store.submit(.setUpComputer(name: "fresh", networkMode: .closed))
        guard case .started = submission else {
            Issue.record("expected setup action to start, got \(submission)")
            await h.stop()
            return
        }
        try await h.eventually("setting_up shown") {
            h.store.projection?.computers.first?.state == .settingUp
        }

        let outcome = await QuitStopCoordinator.stopAllComputers(
            in: h.store,
            timeout: .seconds(10),
            pollInterval: .milliseconds(10)
        )
        if case .failed(let reason) = outcome {
            #expect(reason.contains("fresh"))
            #expect(reason.contains("setting up"))
        } else {
            Issue.record("expected .failed for setting_up computer, got \(outcome)")
        }
        await h.stop()
    }

    /// A computer another client is stopping, or has stopped, before the app has heard of it: the
    /// engine refuses the app's own stop, and the quit goes on.
    @Test(arguments: [false, true])
    func aComputerStoppedElsewhereMeanwhileDoesNotFailTheQuit(ended: Bool) async throws {
        let h = Harness()
        try await h.start()
        let main = try await addAndStart(h, "main")
        h.engine.locked { h.engine.holdFollow = true }
        h.engine.autoFinish = false
        let ravine = try h.engine.connect()
        _ = try ravine.computersStop(computer: main)
        ravine.close()
        if ended { h.engine.finishAll() }
        #expect(h.store.projection?.computer(main)?.state == .running)
        let quitting = Task {
            await QuitStopCoordinator.stopAllComputers(in: h.store, timeout: .seconds(20), pollInterval: .milliseconds(2))
        }
        try await h.eventually("the app's stop was refused") { !h.store.toasts.items.isEmpty }
        h.engine.locked { h.engine.holdFollow = false }
        h.engine.finishAll()
        #expect(await quitting.value == .allStopped)
        await h.stop()
    }

    /// A computer another client holds as the app asks it to stop, and lets go of as it was: the stop
    /// is asked again at the engine's next state, though the computer looks the same in it.
    @Test func aComputerHeldElsewhereForAMomentIsStoppedOnceItIsFree() async throws {
        let h = Harness()
        try await h.start()
        let main = try await addAndStart(h, "main")
        let shown = h.store.projection?.computer(main)
        h.engine.locked { h.engine.holdFollow = true }
        h.engine.autoFinish = false
        let ravine = try h.engine.connect()
        _ = try ravine.checkpointsCreate(computer: main, label: nil)
        let quitting = Task {
            await QuitStopCoordinator.stopAllComputers(in: h.store, timeout: .seconds(3), pollInterval: .milliseconds(2))
        }
        try await h.eventually("the app's stop was refused") { !h.store.toasts.items.isEmpty }
        h.engine.finishAll(outcome: .failed(.driverFailed))
        #expect(h.engine.currentProjection.computer(main) == shown)
        h.engine.autoFinish = true
        h.engine.locked { h.engine.holdFollow = false }
        #expect(await quitting.value == .allStopped)
        ravine.close()
        await h.stop()
    }

    /// Asked while the engine is away, the stop waits for it, and stops the computers once it is back.
    @Test func aStopAskedWhileTheEngineIsAwayWaitsForIt() async throws {
        let h = Harness()
        try await h.start()
        let main = try await addAndStart(h, "main")
        h.engine.crash()
        try await h.eventually("lost") { h.disconnected }
        var said: [String] = []
        let quitting = Task {
            await QuitStopCoordinator.stopAllComputers(
                in: h.store, timeout: .seconds(20), pollInterval: .milliseconds(2), onProgress: { said.append($0) })
        }
        try await waitUntil("the wait is said", timeout: .seconds(2)) { !said.isEmpty }
        #expect(said.first == "Connecting to Ravine's engine…")
        h.engine.restart()
        #expect(await quitting.value == .allStopped)
        #expect(h.engine.currentProjection.computer(main)?.state == .stopped)
        await h.stop()
    }

    /// An engine that does not come back fails the stop, and says so.
    @Test func aStopAskedWhileTheEngineStaysAwayFails() async throws {
        let h = Harness()
        try await h.start()
        _ = try await addAndStart(h, "main")
        h.engine.crash()
        try await h.eventually("lost") { h.disconnected }
        let began = ContinuousClock.now
        let outcome = await QuitStopCoordinator.stopAllComputers(in: h.store, timeout: .milliseconds(50), pollInterval: .milliseconds(2))
        #expect(outcome == .failed(UserText.notConnected))
        #expect(ContinuousClock.now - began >= .milliseconds(50))
        await h.stop()
    }

    @Test func surfacesStopFailureInsteadOfSilentlyQuitting() async throws {
        let h = Harness()
        try await h.start()
        _ = try await addAndStart(h, "main")
        h.engine.autoFinish = true
        h.engine.autoOutcome = .failed(.driverFailed)

        let outcome = await QuitStopCoordinator.stopAllComputers(
            in: h.store,
            timeout: .seconds(20),
            pollInterval: .milliseconds(10)
        )
        if case .failed(let reason) = outcome {
            #expect(reason.contains("main"))
        } else {
            Issue.record("expected .failed when stop fails, got \(outcome)")
        }
        await h.stop()
    }
}
