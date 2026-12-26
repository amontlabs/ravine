import AppKit
import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// Files imported from your Mac (`files-imported-from-your-mac`): the choices of the copy-in row
/// and of the import panel, the setup's copy-in step by step, each import's status from its
/// events, and the words of its result line.
@Suite @MainActor struct ImportFlowTests {
    static let summary = ImportSummary(
        files: 1204, dirs: 186, links: 3, bytes: 38_200_000, skippedIgnored: 311, skippedEnv: 2, skippedLinksOutside: 1,
        repositories: 1, sshRemotes: 1, credentialsRemoved: 1)

    static func ended(_ outcome: OperationOutcome, summary: ImportSummary? = summary, dest: String = "shop-api") -> FilesImported {
        FilesImported(
            computer: 1, op: 9, spec: ImportSpec(source: "/Users/ana/code/shop-api", dest: dest), outcome: outcome, summary: summary)
    }

    /// The narrow space `WorkbenchFormat` sets thousands apart with.
    static let thin = "\u{202F}"

    // -----------------------------------------------------------------------------------------
    // The choices
    // -----------------------------------------------------------------------------------------

    @Test func nothingIsChosenAndEverySwitchIsOffAtFirst() {
        let choice = ImportChoice()
        #expect(choice.source == nil && choice.dest.isEmpty)
        #expect(!choice.includeIgnored && !choice.includeEnv && !choice.httpsRemotes)
        #expect(choice.spec == nil && choice.destProblem == nil)
    }

    @Test func theDestinationFollowsTheChosenItemUntilOneIsTyped() {
        var choice = ImportChoice()
        choice.choose("/Users/ana/code/shop-api")
        #expect(choice.dest == "shop-api")
        #expect(choice.spec == ImportSpec(source: "/Users/ana/code/shop-api", dest: "shop-api"))
        choice.choose("/Users/ana/notes.md")
        #expect(choice.dest == "notes.md", "a new item renames an untyped destination")
        choice.setDest("work/notes.md")
        choice.choose("/Users/ana/code/shop-api")
        #expect(choice.dest == "work/notes.md", "a typed destination stays")
        choice.setDest("")
        #expect(choice.dest.isEmpty && choice.destProblem == .empty, "emptied, it stays empty and says why")
        #expect(choice.spec == nil)
        choice.choose("/Users/ana/code/shop-api")
        #expect(choice.dest == "shop-api" && !choice.destEdited, "a new item fills an emptied destination")
        choice.includeEnv = true
        choice.httpsRemotes = true
        #expect(choice.spec == ImportSpec(source: "/Users/ana/code/shop-api", dest: "shop-api", includeEnv: true, httpsRemotes: true))
        choice.clear()
        #expect(choice.source == nil && choice.spec == nil && choice.includeEnv, "removing the item keeps the switches")
    }

    @Test func aDestinationTheEngineRefusesIsNeverSent() {
        var choice = ImportChoice()
        choice.choose("/Users/ana/code/shop-api")
        for (dest, problem) in [("../x", ImportSpec.DestProblem.badName), ("/etc/x", .absolute), (".ravine/x", .reserved)] {
            choice.setDest(dest)
            #expect(choice.destProblem == problem, "\(dest)")
            #expect(choice.spec == nil, "\(dest)")
            #expect(!ImportWording.destProblem(problem).isEmpty)
        }
        // An item whose own name the engine refuses, such as one starting with `-`.
        var odd = ImportChoice()
        odd.choose("/Users/ana/-draft")
        #expect(odd.destProblem == .badName && odd.spec == nil)
    }

    // -----------------------------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------------------------

    @Test func theImportActionsAreClassedAndKeyed() {
        let spec = ImportSpec(source: "/Users/ana/app", dest: "app")
        let importing = UserAction.importFiles(computer: 4, spec: spec)
        #expect(importing.kind == .importFiles)
        #expect(importing.key == .computer(4), "one import at a time, as it holds the computer")
        #expect(importing.namesByNumber)
        #expect(importing.ghostIntent == nil)
        let copyIn = UserAction.setUpComputerWithCopyIn(name: "shop", networkMode: .limited, copyIn: spec)
        #expect(copyIn.kind == .setUpComputerWithCopyIn)
        #expect(copyIn.key == .newComputer(name: "shop"), "the same key as a setup of that name")
        #expect(!copyIn.namesByNumber)
        #expect(copyIn.ghostIntent == .setUpComputer(name: "shop", mode: .limited))
        for kind in [UserAction.Kind.importFiles, .setUpComputerWithCopyIn] {
            #expect(!kind.isDestructive && kind.consequence == nil)
        }
        #expect(UserAction.Kind.importFiles.progressText == DesignCopy.Imports.copying)
        #expect(UserAction.Kind.importFiles.progressText == DesignCopy.Progress.importFiles)
        #expect(UserAction.Kind.importFiles.title == DesignCopy.Imports.submit)
        #expect(CopyInPhase.settingUp.progressText == DesignCopy.Progress.setUp)
    }

    // -----------------------------------------------------------------------------------------
    // PresenterBridge + CopyInPhase + ImportPanel
    // -----------------------------------------------------------------------------------------

    private static let history = PresenterTestWire.historyHex(1)

    private static func importEventJSON(
        computer: UInt64, op: UInt64, spec: ImportSpec, outcome: OperationOutcome, summary: ImportSummary?
    ) -> JSONValue {
        let outcomeJSON: JSONValue = switch outcome {
        case .done: .members(["kind": .string("done")])
        case .failed(let code): .members(["kind": .string("failed"), "data": .string(code.engineName ?? "driver_failed")])
        }
        let summaryJSON: JSONValue? = summary.map { s in
            .members([
                "files": .uint(UInt64(s.files)), "dirs": .uint(UInt64(s.dirs)), "links": .uint(UInt64(s.links)),
                "bytes": .uint(s.bytes), "skipped_ignored": .uint(UInt64(s.skippedIgnored)),
                "skipped_env": .uint(UInt64(s.skippedEnv)), "skipped_links_outside": .uint(UInt64(s.skippedLinksOutside)),
                "skipped_special": .uint(UInt64(s.skippedSpecial)), "skipped_unreadable": .uint(UInt64(s.skippedUnreadable)),
                "repositories": .uint(UInt64(s.repositories)), "ssh_remotes": .uint(UInt64(s.sshRemotes)),
                "remotes_rewritten": .uint(UInt64(s.remotesRewritten)), "credentials_removed": .uint(UInt64(s.credentialsRemoved)),
                "attempts": .uint(UInt64(s.attempts)),
            ])
        }
        return .members([
            "computer": .uint(computer), "op": .uint(op),
            "spec": .members([
                "source": .string(spec.source), "dest": .string(spec.dest),
                "include_ignored": .bool(spec.includeIgnored), "include_env": .bool(spec.includeEnv),
                "https_remotes": .bool(spec.httpsRemotes),
            ]),
            "outcome": outcomeJSON,
            "summary": summaryJSON,
        ])
    }

    private func stageImports(_ h: PresenterHarness, imports: [JSONValue]) {
        h.backend.stageActions(.members([
            "v": .int(10), "under_way": .array([]), "ended": .array([]), "sequences": .array([]),
            "imports": .array(imports), "failed": .array([]), "jobs": .array([]),
        ]))
        h.sync()
    }

    /// An import is copying while its operation holds the computer, then ends with what its
    /// event told; its line can be put away, and History says what was copied where.
    @Test func anImportCopiesThenEndsWithItsEvent() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1, op: UInt64 = 9
        let spec = ImportSpec(source: "/Users/ana/code/shop-api", dest: "shop-api", includeEnv: true)
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited, op: op)],
            operations: [PresenterTestWire.operationRow(id: op, computer: c, kind: .importFiles)]))
        _ = h.bridge.send(.importFiles(computer: c, spec: spec), window: h.window, history: Self.history)
        #expect(h.backend.recordedActions.last?.data.flatMap(UserAction.init(engineCall:))?.engineCall
            == UserAction.importFiles(computer: c, spec: spec).engineCall)

        stageImports(h, imports: [.members(["computer": .uint(c), "op": .uint(op), "state": .string("copying")])])
        guard case .copying(let copyingOp)? = h.bridge.importsByComputer[c] else {
            Issue.record("no import under way: \(String(describing: h.bridge.importsByComputer[c]))")
            await h.close()
            return
        }
        #expect(copyingOp == op)
        #expect(CopyInPhase.of(computer: c, in: h.bridge.projection, imports: h.bridge.importsByComputer) == .copying)
        #expect(h.bridge.computerIsHeld(c))

        h.stageProjection(PresenterTestWire.projection(
            history: Self.history, seq: 2,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited)]))
        stageImports(h, imports: [.members([
            "computer": .uint(c), "op": .uint(op), "state": .string("ended"),
            "event": Self.importEventJSON(computer: c, op: op, spec: spec, outcome: .done, summary: Self.summary),
        ])])
        let e = try #require(h.bridge.importsByComputer[c]?.ended)
        #expect(e.spec == spec && e.outcome == .done && e.op == op)
        #expect(e.summary == Self.summary)
        try h.bridge.dismissImport(computer: c)
        #expect(h.backend.recordedActions.last?.kind == "dismiss_import")
        stageImports(h, imports: [])
        #expect(h.bridge.importsByComputer[c] == nil)
        await h.close()
    }

    /// A failed import keeps its summary when its walk ran and has none when it did not.
    @Test func aFailedImportEndsWithItsCode() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let spec = ImportSpec(source: "/Users/ana/app", dest: "app")
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .running, networkMode: .limited)]))
        for (i, pair) in [(RavineErrorCode.destinationExists, true), (.sourceUnreadable, false), (.outcomeUnknown, true)].enumerated() {
            let (code, walked) = pair
            let op = UInt64(10 + i)
            stageImports(h, imports: [.members([
                "computer": .uint(c), "op": .uint(op), "state": .string("ended"),
                "event": Self.importEventJSON(computer: c, op: op, spec: spec, outcome: .failed(code), summary: walked ? Self.summary : nil),
            ])])
            let e = try #require(h.bridge.importsByComputer[c]?.ended)
            #expect(e.outcome == .failed(code))
            #expect((e.summary != nil) == walked, "\(code)")
            #expect(h.bridge.projection?.computer(c)?.state == .running, "a failed import leaves the computer as it was")
        }
        // Stopped computer with dismissed import shows no import line.
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history, seq: 3,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev-box", state: .stopped, networkMode: .limited)]))
        stageImports(h, imports: [])
        #expect(h.bridge.importsByComputer[c] == nil)
        await h.close()
    }

    /// A setup with a copy-in runs as a setup, a start and an import, each the follow-up of the
    /// one before; the panel's phase follows them and ends with the import's event.
    @Test func aSetupWithACopyInGoesThroughItsThreeSteps() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let spec = ImportSpec(source: "/Users/ana/code/shop-api", dest: "shop-api")
        func phase() -> CopyInPhase { CopyInPhase.of(computer: c, in: h.bridge.projection, imports: h.bridge.importsByComputer) }

        // Step 1: setting up
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history, seq: 1,
            computers: [PresenterTestWire.computerRow(id: c, name: "shop", state: .settingUp, networkMode: .limited, op: 1)],
            operations: [PresenterTestWire.operationRow(id: 1, computer: c, kind: .setup)]))
        #expect(phase() == .settingUp && phase().progressText == DesignCopy.Progress.setUp && phase().step == 1)

        // Step 2: starting
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history, seq: 2,
            computers: [PresenterTestWire.computerRow(id: c, name: "shop", state: .starting, networkMode: .limited, op: 2)],
            operations: [PresenterTestWire.operationRow(id: 2, computer: c, kind: .start)]))
        #expect(phase() == .starting && phase().step == 2 && phase().progressText == DesignCopy.Progress.start)

        // Step 3: copying
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history, seq: 3,
            computers: [PresenterTestWire.computerRow(id: c, name: "shop", state: .running, networkMode: .limited, op: 3)],
            operations: [PresenterTestWire.operationRow(id: 3, computer: c, kind: .importFiles)]))
        stageImports(h, imports: [.members(["computer": .uint(c), "op": .uint(3), "state": .string("copying")])])
        #expect(phase() == .copying && phase().step == 3 && phase().progressText == DesignCopy.Progress.importFiles)

        // Ended
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history, seq: 4,
            computers: [PresenterTestWire.computerRow(id: c, name: "shop", state: .running, networkMode: .limited)]))
        stageImports(h, imports: [.members([
            "computer": .uint(c), "op": .uint(3), "state": .string("ended"),
            "event": Self.importEventJSON(computer: c, op: 3, spec: spec, outcome: .done, summary: Self.summary),
        ])])
        guard case .ended(let e) = phase() else {
            Issue.record("the copy-in did not end: \(phase())")
            await h.close()
            return
        }
        #expect(e.outcome == .done && e.spec == spec && phase().progressText == nil)
        await h.close()
    }

    /// A start that fails ends the copy-in with its own event: nothing was copied.
    @Test func aCopyInWhoseStartFailsEndsWithoutACopy() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        let spec = ImportSpec(source: "/Users/ana/code/shop-api", dest: "shop-api")
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history,
            computers: [PresenterTestWire.computerRow(id: c, name: "shop", state: .stopped, networkMode: .open)]))
        stageImports(h, imports: [.members([
            "computer": .uint(c), "op": .uint(2), "state": .string("ended"),
            "event": Self.importEventJSON(computer: c, op: 2, spec: spec, outcome: .failed(.driverFailed), summary: nil),
        ])])
        let phase = CopyInPhase.of(computer: c, in: h.bridge.projection, imports: h.bridge.importsByComputer)
        guard case .ended(let e) = phase else {
            Issue.record("the copy-in did not end: \(phase)")
            await h.close()
            return
        }
        #expect(e.outcome == .failed(.driverFailed) && e.summary == nil)
        let report = ImportReport(e)
        #expect(ImportWording.failure(report.outcome, spec: report.spec) == "The copy into ~/shop-api failed: nothing was placed.")
        await h.close()
    }

    /// A copy-in whose operation vanished without its end told (a resync skipped it) leaves the
    /// chain as over with an unknown result, not as the setup step for ever.
    @Test func aCopyInWhoseEndWasMissedIsOverWithItsResultUnknown() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history,
            computers: [PresenterTestWire.computerRow(id: c, name: "shop", state: .running, networkMode: .limited)]))
        stageImports(h, imports: [.members(["computer": .uint(c), "op": .uint(3), "state": .string("unseen")])])
        let phase = CopyInPhase.of(computer: c, in: h.bridge.projection, imports: h.bridge.importsByComputer)
        #expect(h.bridge.importsByComputer[c] == .unseen)
        #expect(phase == .unseen && phase.isOver && phase.progressText == nil)
        try h.bridge.dismissImport(computer: c)
        #expect(h.backend.recordedActions.last?.kind == "dismiss_import")
        stageImports(h, imports: [])
        #expect(h.bridge.importsByComputer[c] == nil)
        await h.close()
    }

    /// Polish #6: clicking Choose or Remove while the destination field holds keyboard focus
    /// updates/clears the destination field immediately and blurs it when cleared.
    @Test func importPanelSyncsDestinationWhenChooseOrRemoveRunsWhileFocused() async throws {
        let h = try PresenterHarness()
        let c: UInt64 = 1
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history,
            computers: [PresenterTestWire.computerRow(id: c, name: "dev", state: .running, networkMode: .limited)]))
        let computer = try #require(h.bridge.projection?.computer(c))
        let panel = ImportPanel(bridge: h.bridge, window: h.window, computer: computer, history: Self.history) {}
        let hosted = HostedView(panel, width: ImportPanel.width, height: 320, fills: false)
        defer { hosted.close() }

        panel.form.chooser = { "/Users/ana/code/shop-api" }
        #expect(panel.form.choose.accessibilityPerformPress())
        hosted.draw()
        #expect(panel.dest.text == "shop-api" && panel.dest.isEnabled)

        // Focus `dest` and clear what was typed, keeping focus inside `dest` (as when clicking an OpticalButton).
        let editor = try #require(hosted.edit(panel.dest.input))
        editor.string = ""
        panel.form.choice.setDest("")
        #expect(panel.dest.isEditing)

        // Choose another item while `dest` still has focus: both `dest.text` and its active editor sync.
        panel.form.chooser = { "/Users/ana/notes.md" }
        #expect(panel.form.choose.accessibilityPerformPress())
        hosted.draw()
        #expect(panel.form.choice.dest == "notes.md")
        #expect(panel.dest.text == "notes.md")
        if let active = panel.dest.input.currentEditor() as? NSTextView {
            #expect(active.string == "notes.md")
        }

        // Remove while `dest` still holds focus: `dest` blurs, clears, and disables cleanly.
        _ = hosted.edit(panel.dest.input)
        #expect(panel.dest.isEditing)
        #expect(panel.form.remove.accessibilityPerformPress())
        hosted.draw()
        #expect(panel.form.choice.source == nil)
        #expect(panel.dest.text.isEmpty)
        #expect(!panel.dest.isEditing)
        #expect(!panel.dest.isEnabled)
        await h.close()
    }

    /// The panel closes for an import that is under way, ended or unseen by the time it hears.
    @Test func theImportPanelClosesOnceItsImportShowsAnyStatus() {
        let e = Self.ended(.done)
        #expect(importPanelCloses(status: .copying(op: 9), sent: true))
        #expect(importPanelCloses(status: .ended(e), sent: true), "started and ended in one batch")
        #expect(importPanelCloses(status: .unseen, sent: true))
        #expect(!importPanelCloses(status: nil, sent: true))
        #expect(!importPanelCloses(status: .ended(e), sent: false), "an older import's line does not close it")
    }

    /// A copy-in whose setup or start gave up placed nothing, and says so definitely.
    @Test func aCopyInWhoseSetupGaveUpPlacedNothing() {
        let r = ImportReport(Self.ended(.failed(.invalidState), summary: nil))
        #expect(r.outcome == .failed(.invalidState))
        #expect(ImportWording.failure(r.outcome, spec: r.spec) == "The computer's setup or start did not leave it running, so nothing was copied.")
        #expect(DesignCopy.Imports.failUnknown != DesignCopy.Imports.failNotRunning)
    }

    // -----------------------------------------------------------------------------------------
    // The result line's words
    // -----------------------------------------------------------------------------------------

    @Test func aPlacedImportSaysWhatTheMacSentAndLeftBehind() {
        let report = ImportReport(Self.ended(.done))
        #expect(report.outcome == .inPlace)
        #expect(ImportWording.dest(report.spec) == "~/shop-api")
        #expect(ImportWording.sent(Self.summary) == "1\(Self.thin)204 files, 186 folders, 3 links · 38.2 MB")
        #expect(ImportWording.left(report).map(\.text) == ["2 env files", "311 Git-ignored", "1 link to outside"])
        #expect(ImportWording.left(report).map(\.help) == [
            DesignCopy.Imports.leftEnvWhy, DesignCopy.Imports.leftIgnoredWhy, DesignCopy.Imports.leftLinksWhy,
        ])
        let notes = ImportWording.notes(report)
        #expect(notes.map(\.text) == ["1 Git repository", "1 credential removed", "1 SSH remote"])
        #expect(notes.map(\.warn) == [false, false, true])
        #expect(ImportWording.failure(report.outcome, spec: report.spec) == nil)
    }

    /// A folder that Git ignores was sent because it was chosen: the line says so, first of its notes.
    @Test func aChosenFolderThatGitIgnoresIsNamed() {
        let spec = ImportSpec(source: "/Users/ana/code/shop-api/build", dest: "build")
        let e = FilesImported(computer: 1, op: 9, spec: spec, outcome: .done, summary: Self.summary, ignoredFolder: true)
        let notes = ImportWording.notes(ImportReport(e))
        #expect(notes.first?.text == "Git ignores this folder")
        #expect(notes.first?.help == "Copied because you chose it")
        #expect(notes.count == ImportWording.notes(ImportReport(Self.ended(.done))).count + 1)
    }

    /// An import that stops over one file of the Mac says which and why, as `ravine` does; one that went
    /// on without a folder says so. Nothing is said of an end the words are not about.
    @Test func anImportSaysWhichFileStoppedIt() {
        let spec = ImportSpec(source: "/Users/ana/code/shop-api", dest: "shop-api")
        func report(_ outcome: OperationOutcome, _ words: String?) -> ImportReport {
            ImportReport(FilesImported(computer: 1, op: 9, spec: spec, outcome: outcome, summary: nil, words: words))
        }
        let why = "/Users/ana/code/.gitignore says what Git ignores here, and it cannot be read."
        #expect(ImportWording.failure(report(.failed(.sourceUnreadable), why), home: "/Users/ana")
            == "~/code/shop-api cannot be read on your Mac: nothing was copied. \(why)")
        #expect(ImportWording.failure(report(.failed(.sourceUnreadable), nil), home: "/Users/ana")
            == "~/code/shop-api cannot be read on your Mac: nothing was copied.")
        #expect(ImportWording.failure(report(.failed(.guestDiskFull), why), home: "/Users/ana")?.contains(why) == false)
        let above = "Ravine could not open /Users/ana, a folder above what was copied."
        #expect(ImportWording.failure(report(.done, above)) == nil)
        #expect(ImportWording.notes(report(.done, above)).map(\.text) == ["A folder above could not be opened"])
        #expect(ImportWording.notes(report(.done, above)).map(\.help) == [above])
        #expect(ImportWording.notes(report(.done, nil)).isEmpty)
    }

    /// Never a claim that secrets were filtered: the words name env files and Git-ignored files,
    /// and Git history is said to be copied whole only when a repository was sent.
    @Test func theWordsNameWhatWasLeftNotWhatWasSafe() {
        let all = [
            DesignCopy.Imports.leftEnvOne, DesignCopy.Imports.leftIgnoredOne, DesignCopy.Imports.gitOne,
            DesignCopy.Imports.gitMany, DesignCopy.Imports.gitWhy, DesignCopy.Imports.inPlaceWhy, DesignCopy.Imports.sentWhy,
        ].joined(separator: " ").lowercased()
        for word in ["secret", "safe", "secure", "filtered", "sandbox"] { #expect(!all.contains(word), "\(word)") }
        #expect(DesignCopy.Imports.gitWhy == "Its history (.git) is copied whole")
        let file = ImportReport(Self.ended(.done, summary: ImportSummary(files: 1, dirs: 0, links: 0, bytes: 18_432)))
        #expect(ImportWording.notes(file).isEmpty, "no folder, no repository")
        // A folder with no repository says nothing of Git history; one with two says how many.
        func gitNotes(_ repositories: UInt16) -> [String] {
            let s = ImportSummary(files: 3, dirs: 2, links: 0, bytes: 10, repositories: repositories)
            return ImportWording.notes(ImportReport(Self.ended(.done, summary: s))).map(\.text)
        }
        #expect(gitNotes(0) == [], "a folder without a repository")
        #expect(gitNotes(1) == ["1 Git repository"])
        #expect(gitNotes(2) == ["2 Git repositories"])
        #expect(ImportWording.sent(file.summary!) == "1 file · 18.4 kB")
        // Every tooltip is six words or fewer.
        let helps = ImportWording.left(ImportReport(Self.ended(.done, summary: ImportSummary(
            files: 1, dirs: 1, links: 0, bytes: 1, skippedIgnored: 1, skippedEnv: 1, skippedLinksOutside: 1, skippedSpecial: 1,
            skippedUnreadable: 1, repositories: 1, sshRemotes: 2, remotesRewritten: 1, credentialsRemoved: 2, attempts: 3)))).map(\.help)
            + [DesignCopy.Imports.chooseWhy, DesignCopy.Imports.ignoredWhy, DesignCopy.Imports.envWhy, DesignCopy.Imports.httpsWhy,
               DesignCopy.Imports.openWhy, DesignCopy.Imports.inPlaceWhy, DesignCopy.Imports.sentWhy, DesignCopy.Imports.gitWhy,
               DesignCopy.Imports.credentialsWhy, DesignCopy.Imports.sshKeptWhy, DesignCopy.Imports.rewrittenWhy,
               DesignCopy.Imports.attemptsWhy, DesignCopy.Imports.removeWhy, DesignCopy.Imports.dismissWhy,
               DesignCopy.Imports.ignoredFolderWhy]
        for help in helps { #expect(help.split(separator: " ").count <= 6, "\(help)") }
    }

    @Test func aRetriedImportSaysSoAndCountsWhatWasRewritten() {
        let s = ImportSummary(
            files: 5, dirs: 2, links: 0, bytes: 999, skippedSpecial: 4, skippedUnreadable: 1, repositories: 2, sshRemotes: 3,
            remotesRewritten: 3, credentialsRemoved: 2, attempts: 2)
        let report = ImportReport(Self.ended(.done, summary: s))
        #expect(ImportWording.sent(s) == "5 files, 2 folders · 999 bytes")
        #expect(ImportWording.left(report).map(\.text) == ["4 special files", "1 unreadable"])
        #expect(ImportWording.notes(report).map(\.text) == [
            "2 Git repositories", "2 credentials removed", "3 remotes to HTTPS", "sent 2 times",
        ])
        #expect(report.sshRemotesKept == 0)
    }

    @Test func eachFailureSaysWhyNothingWasPlaced() {
        let home = "/Users/ana"
        func say(_ outcome: OperationOutcome) -> String? {
            let r = ImportReport(Self.ended(outcome, summary: nil))
            return ImportWording.failure(r.outcome, spec: r.spec, home: home)
        }
        #expect(say(.failed(.destinationExists)) == "~/shop-api already exists in the computer: nothing was replaced.")
        #expect(say(.failed(.sourceChanged)) == "A file changed on your Mac while it was copied: nothing was placed at ~/shop-api. Import again.")
        #expect(say(.failed(.sourceUnreadable)) == "~/code/shop-api cannot be read on your Mac: nothing was copied.")
        #expect(say(.failed(.importTooLarge)) == "~/code/shop-api holds too much to copy: an import takes at most 200,000 items and 16 GiB.")
        #expect(say(.failed(.guestDiskFull)) == "The computer's disk has too little room for ~/code/shop-api: nothing was placed.")
        #expect(say(.failed(.nothingToImport)) == "~/code/shop-api is itself an env file or Git-ignored: turn on Env files or Git-ignored files to send it.")
        #expect(say(.failed(.outcomeUnknown)) == "Whether the copy is in place at ~/shop-api is not known: look in the computer before you import again.")
        #expect(say(.failed(.invalidState)) == "The computer's setup or start did not leave it running, so nothing was copied.")
        #expect(say(.failed(.diskTooSmall)) == "Nothing was copied: the computer's setup or start failed.")
        #expect(ImportReport(Self.ended(.failed(.outcomeUnknown))).outcome == .unknown)
        // A path outside the home is shown whole.
        #expect(ImportWording.source("/Volumes/work/app", home: home) == "/Volumes/work/app")
        #expect(ImportWording.source("/Users/anabel/app", home: home) == "/Users/anabel/app")
    }

    @Test func sizesAreWrittenAsTheCommandLineWritesThem() {
        #expect(ImportWording.size(0) == "0 bytes")
        #expect(ImportWording.size(1) == "1 byte")
        #expect(ImportWording.size(999) == "999 bytes")
        #expect(ImportWording.size(1000) == "1.0 kB")
        #expect(ImportWording.size(123_456) == "123.4 kB")
        #expect(ImportWording.size(38_200_000) == "38.2 MB")
        #expect(ImportWording.size(16_000_000_000) == "16.0 GB")
    }
}
