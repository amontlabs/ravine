import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// Overview as AppKit has it: the real views over a fake engine, in a window far from every screen, driven
// by the events AppKit would send.

/// A window that is seen and has the keyboard, whatever the Mac shows.
private final class SeenWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

@MainActor
private final class Screen {
    let h: Harness
    let shell = ShellState()
    let defaults: UserDefaults
    let view: OverviewView
    let window: NSWindow
    private let suite = "AppKitOverviewTests.\(UUID().uuidString)"

    init(_ h: Harness = Harness(), width: CGFloat = 1260, height: CGFloat = 720, dark: Bool = true) async throws {
        _ = NSApplication.shared
        self.h = h
        defaults = UserDefaults(suiteName: suite)!
        try await h.start()
        view = OverviewView(store: h.store, shell: shell, defaults: defaults)
        window = SeenWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = view
        window.orderFrontRegardless()
        draw()
    }

    var store: RavineStore { h.store }
    var engine: FakeEngine { h.engine }
    var history: HistoryPane { view.history }

    func close() async {
        window.contentView = nil
        window.close()
        defaults.removePersistentDomain(forName: suite)
        await h.stop()
    }

    /// Lays out and draws what changed, as the end of a turn of the run loop does.
    func draw() {
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    /// Waits until the window, drawn as before each frame, shows what `condition` asks.
    func shows(_ what: String, _ condition: @escaping () -> Bool) async throws {
        try await waitUntil(what, timeout: .seconds(3)) {
            self.draw()
            return condition()
        }
    }

    /// Computers set up through the store, each with its record read.
    @discardableResult
    func computers(_ names: String...) async throws -> [UInt64] {
        var ids: [UInt64] = []
        for name in names { ids.append(try await h.setUpComputer(name, mode: .limited)) }
        try await shows("a card for each") { ids.allSatisfy { self.card($0) != nil } }
        return ids
    }

    /// Ends what the engine is doing, once it was asked to.
    func finish(_ outcome: OperationOutcome = .done) async throws {
        try await shows("the engine at work") { !self.engine.runningOps.isEmpty }
        engine.finishAll(outcome: outcome)
    }

    /// Does `action` to its end, and reads every record again.
    func does(_ action: UserAction) async throws {
        engine.locked { engine.autoFinish = true }
        await store.submitAnswered(action, history: store.projection?.history)
        engine.locked { engine.autoFinish = false }
        try await h.converge("\(action.kind)")
        try await read()
    }

    func read() async throws {
        #expect(await store.loadEngineRecord())
        for computer in store.projection?.computers ?? [] {
            #expect(await store.loadRecords(computer: computer.id))
            #expect(await store.loadCheckpoints(computer: computer.id))
        }
        await store.historySettled()
        draw()
    }

    func card(_ id: UInt64) -> OverviewCard? { view.cards.first { $0.lane?.computerId == id } }
    func offer(_ id: String, on computer: UInt64) -> MenuSurface.Item? { card(computer)?.offers.first { $0.id == id } }
    var titles: [String] { history.rows.compactMap { if case .entry(let entry) = $0 { entry.title } else { nil } } }

    func row(_ words: String) -> HistoryEntryRow? {
        draw()
        let at = history.rows.firstIndex { if case .entry(let entry) = $0 { entry.title.contains(words) } else { false } }
        return at.flatMap { history.table.rowView(atRow: $0, makeIfNecessary: true) as? HistoryEntryRow }
    }

    // MARK: Events

    /// Gives one event to the window, as the app's current one, which a click guard reads.
    private func send(_ event: NSEvent?) throws {
        let event = try #require(event)
        NSApp.setValue(event, forKey: "currentEvent")
        window.sendEvent(event)
        NSApp.setValue(nil, forKey: "currentEvent")
        draw()
    }

    func mouse(_ type: NSEvent.EventType, _ view: NSView, at point: NSPoint? = nil, count: Int = 1, _ flags: NSEvent.ModifierFlags = []) throws {
        let point = point ?? NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        try send(NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseDown ? 1 : 0))
    }

    /// Never on a row of a table: it asks the app for the next event, which ends the process of the tests.
    func click(_ view: NSView, at point: NSPoint? = nil, count: Int = 1, _ flags: NSEvent.ModifierFlags = []) throws {
        try mouse(.leftMouseDown, view, at: point, count: count, flags)
        try mouse(.leftMouseUp, view, at: point, count: count, flags)
    }

    func key(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = []) throws {
        try send(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code))
    }

    /// The color of `view` at `point`, as it is drawn.
    func color(of view: NSView, at point: NSPoint) throws -> [Double] {
        draw()
        let bitmap = try #require(self.view.bitmapImageRepForCachingDisplay(in: self.view.bounds))
        self.view.cacheDisplay(in: self.view.bounds, to: bitmap)
        let place = view.convert(point, to: self.view), scale = CGFloat(bitmap.pixelsHigh) / self.view.bounds.height
        let pixel = CGRect(x: (place.x * scale).rounded(), y: (place.y * scale).rounded(), width: 1, height: 1)
        let image = try #require(bitmap.cgImage?.cropping(to: pixel)), space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return bytes.prefix(3).map { Double($0) / 255 }
    }
}

private func isNear(_ color: [Double], _ swatch: Swatch) -> Bool {
    zip(color, [swatch.red, swatch.green, swatch.blue]).allSatisfy { abs($0 - $1) < 0.02 }
}

@MainActor private func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }

@Suite(.serialized) @MainActor struct AppKitOverviewTests {
    @Test func overviewNeedsNoSwiftUIAndNoNativeMenu() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RavineAppUI/AppKit/Overview")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(Set(files.map(\.lastPathComponent)) == ["OverviewView.swift", "HistoryPane.swift"])
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for word in ["import SwiftUI", "NSHosting", "NSMenu(", "NSPopUpButton"] {
                #expect(!source.contains(word), "\(file.lastPathComponent) has \(word)")
            }
        }
    }

    // MARK: Computers

    @Test func anEmptyFleetOffersOneThingAndGivesWayToTheFirstComputer() async throws {
        let s = try await Screen()
        let button = s.view.newComputer
        #expect(!button.isHiddenOrHasHiddenAncestor && s.view.modes.isHidden && s.history.isHidden && s.view.cards.isEmpty)
        #expect(descendants(s.view).contains { $0 is BrandMarkView && !$0.isHiddenOrHasHiddenAncestor })
        try s.click(button)
        #expect(s.shell.panel == .newComputer)

        s.shell.close()
        let id = try await s.computers("web")[0]
        #expect(button.isHiddenOrHasHiddenAncestor && !s.view.modes.isHidden && !s.history.isHidden)
        #expect(s.card(id)?.face.accessibilityLabel() == "web, Stopped")
        await s.close()
    }

    @Test func eachComputerHasACardBesideItsLaneThatOpensIt() async throws {
        let s = try await Screen()
        let ids = try await s.computers("web", "api", "db")
        try await s.does(.start(computer: ids[0]))
        #expect(s.view.canvas.model.lanes.map(\.name) == ["web", "api", "db"])
        for (index, id) in ids.enumerated() {
            let card = try #require(s.card(id))
            #expect(card.convert(card.bounds, to: s.view.canvas).minY == CGFloat(index) * 48 && card.bounds.height == 48)
            #expect(card.aperture.bounds.size == NSSize(width: 32, height: 32) && card.aperture.model?.computerId == id)
            // The aperture tells running from stopped, and no word repeats it.
            #expect(card.marks.isEmpty)
        }
        #expect(s.view.canvas.strips.count == 3)

        let api = try #require(s.card(ids[1]))
        try s.click(api, at: NSPoint(x: 90, y: 24))
        #expect(s.store.activeView == .computer(ids[1]))
        s.store.showOverview()
        try s.click(s.view.canvas, at: NSPoint(x: 300, y: 48 * 2 + 10))
        #expect(s.store.activeView == .computer(ids[2]))
        await s.close()
    }

    @Test func manyLanesScrollUnderTheirClock() async throws {
        let s = try await Screen(height: 480)
        let ids = try await s.computers("a", "b", "c", "d", "e", "f", "g", "h", "i", "j")
        try await s.read()
        let canvas = s.view.canvas, clip = try #require(canvas.enclosingScrollView).contentView
        #expect(clip.bounds.height < canvas.bounds.height && clip.bounds.width == canvas.frame.maxX)
        #expect(canvas.convert(canvas.bounds, to: s.view).minX == s.view.axis.frame.minX && canvas.bounds.width == s.view.axis.bounds.width)
        // What is picked in History comes into view above it.
        let last = try #require(s.card(ids[9]))
        #expect(!clip.documentVisibleRect.contains(last.convert(last.bounds, to: clip.documentView)))
        s.history.select(s.store.visibleHistory.first { $0.computer == ids[9] }?.id)
        #expect(clip.documentVisibleRect.contains(last.convert(last.bounds, to: clip.documentView)))
        await s.close()
    }

    @Test func aCardSaysWhatWaitsAndWhatMoves() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        s.engine.holdRequest(id, host: "registry.npmjs.org", path: "/left-pad")
        _ = s.engine.requestLink(id)
        try await s.shows("both") { s.card(id)?.marks.map(\.text) == ["1 held", "1 link"] }
        #expect(s.card(id)?.marks.allSatisfy { $0.tone == .attention } == true)
        #expect(s.card(id)?.aperture.model?.isWaiting == true)

        // A stop that is not done yet is said, before what waits.
        s.store.submit(.stop(computer: id), history: s.store.projection?.history)
        try await s.shows("the stop") { s.card(id)?.marks.first == .init(text: UserAction.Kind.stop.progressText, tone: .neutral) }
        #expect(s.offer("stop", on: id)?.isEnabled == false)
        await s.close()
    }

    @Test func damageFoundWhileReadingShowsWithoutBeingAskedFor() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        #expect(s.offer("damage", on: id) == nil && s.history.damaged.isHidden)
        s.engine.locked {
            s.engine.verifyReplyByComputer[id] = Wire.decode(RecordVerify.self, ["ok": false, "checked_lines": 1, "first_bad_seq": 2])
            s.engine.failNextRead["records:\(id)"] = .failed(.logDamaged, message: "log_damaged")
        }
        _ = await s.store.loadRecords(computer: id)
        try await s.shows("the damage") { s.card(id)?.marks.first == .init(text: "damaged", tone: .alert) && s.offer("damage", on: id) != nil }

        s.offer("damage", on: id)?.onPick?()
        #expect(s.store.activeView == .computer(id) && s.store.lens(of: id) == .record)
        #expect(s.shell.consumeRecordNavigation(for: id)?.action == .jump(2))
        await s.close()
    }

    // MARK: Actions

    @Test func theMenuStartsStopsAndAnswers() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try s.click(try #require(s.card(id)).more)
        let menu = try #require(descendants(s.view).compactMap { $0 as? MenuSurface }.first)
        #expect(menu.items.map(\.title) == ["Start", "Fork…"] && menu.items.map(\.isEnabled) == [true, false])
        try s.key(36, "\r")
        #expect(!menu.isOpen && s.store.actions[.computer(id)]?.kind == .start)
        try await s.finish()
        try await s.h.converge("started")

        s.engine.holdRequest(id, host: "registry.npmjs.org", path: "/left-pad")
        try await s.shows("the request") { s.offer("ask.1.allow_once", on: id) != nil }
        #expect(s.offer("ask.1.allow_once", on: id)?.detail == "GET registry.npmjs.org/left-pad")
        s.offer("ask.1.deny", on: id)?.onPick?()
        #expect(s.store.actions[.askLine(computer: id, line: 1)]?.kind == .answerAsk)
        // One too long to read in the menu is not allowed from it.
        s.engine.holdRequest(id, host: "example.com", path: "/" + String(repeating: "x", count: 200))
        try await s.shows("the long one") { s.offer("ask.2.deny", on: id) != nil }
        #expect(s.offer("ask.2.allow_once", on: id) == nil)

        // A stop ends programs: it is asked again before it is sent.
        s.offer("stop", on: id)?.onPick?()
        #expect(s.store.actions[.computer(id)] == nil)
        #expect(s.shell.pendingConfirmation == DestructiveConfirmation(kind: .stop, computer: id, history: s.store.projection?.history))
        await s.close()
    }

    @Test func aForkIsNamedInItsCard() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        let card = try #require(s.card(id)), checkpoint = try #require(s.store.checkpointsByComputer[id]?.value?.last?.id)
        try await s.shows("the offer") { s.offer("fork", on: id)?.title == "Fork from #\(checkpoint)…" }

        s.offer("fork", on: id)?.onPick?()
        s.draw()
        #expect(card.forkName.isEditing && !card.forkName.isHiddenOrHasHiddenAncestor)
        try s.key(53, "\u{1b}")
        #expect(card.forkName.isHiddenOrHasHiddenAncestor && s.store.actions.isEmpty)

        s.offer("fork", on: id)?.onPick?()
        s.draw()
        card.forkName.text = " web-2 "
        card.forkName.onSubmit?()
        #expect(s.store.actions[.newComputer(name: "web-2")]?.intent == .forkComputer(sourceComputer: id, checkpoint: checkpoint, name: "web-2"))
        // Its lane is there at once, and becomes the computer's.
        try await s.shows("the lane") { s.view.cards.contains { $0.lane?.name == "web-2" } && card.forkName.isHiddenOrHasHiddenAncestor }
        try await s.finish()
        try await s.shows("the fork") { s.view.cards.last?.lane?.parentComputerId == id && s.view.cards.last?.lane?.isGhost == false }
        await s.close()
    }

    /// Numbers start again when the engine is rebuilt: what was offered before names another computer after.
    @Test func whatACardOfferedIsNotSentInAnotherHistory() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        s.engine.holdRequest(id, host: "example.com")
        try await s.shows("the offers") { s.offer("ask.1.allow_once", on: id) != nil && s.offer("fork", on: id)?.isEnabled == true }
        let before = s.store.projection?.history, old = try #require(s.card(id)).offers
        old.first { $0.id == "fork" }?.onPick?()
        s.draw()
        let name = try #require(s.card(id)).forkName, submit = try #require(name.onSubmit)
        name.text = "web-2"

        s.engine.rebuild()
        try await s.h.converge("a new history")
        let calls = s.engine.locked { s.engine.clientCalls }
        submit()
        for offer in old where ["pause", "ask.1.allow_once", "ask.1.deny"].contains(offer.id) { offer.onPick?() }
        #expect(s.engine.locked { s.engine.clientCalls } == calls && s.store.actions.isEmpty)
        #expect(s.store.toasts.items.contains { $0.message == UserText.otherHistory })
        old.first { $0.id == "stop" }?.onPick?()
        #expect(s.shell.pendingConfirmation?.history == before && s.shell.pendingConfirmation?.holds(in: s.store) == false)
        try await s.shows("no name asked for") { name.isHiddenOrHasHiddenAncestor }
        await s.close()
    }

    // MARK: Checkpoints and keys

    @Test func checkpointsOpenReceiptsAndShiftJoinsTwo() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        let rows = try #require(s.store.checkpointsByComputer[id]?.value), canvas = s.view.canvas
        canvas.onPickCheckpoint?(id, rows[0], true)
        #expect(s.view.note.text == "#\(rows[0].id) picked" && canvas.anchor?.checkpoint == rows[0].id)
        s.draw()
        #expect(!s.view.note.isHiddenOrHasHiddenAncestor && s.store.activeView == .overview)
        canvas.onPickCheckpoint?(id, rows[1], true)
        #expect(s.store.scope(of: id) == .receipt(ReceiptSpan(from: rows[0].id, to: rows[1].id)) && canvas.anchor == nil)
        canvas.onPickCheckpoint?(id, rows[1], false)
        #expect(s.store.scope(of: id) == .receipt(ReceiptSpan(endingAt: rows[1].id)))
        await s.close()
    }

    @Test func theKeysGoThroughHistoryAndTheCheckpointsWithACrosshair() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        let table = s.history.table, canvas = s.view.canvas
        // The window itself has the keyboard, as after a panel closed.
        s.window.makeFirstResponder(nil)
        #expect(s.window.firstResponder === s.window)
        try s.key(125)
        #expect(table.selectedRow == 0)
        try s.key(125)
        #expect(table.selectedRow == 1)
        #expect(canvas.crosshair?.computer == id)
        #expect(s.view.axis.crosshair == canvas.crosshair)
        try s.key(126)
        #expect(table.selectedRow == 0)
        // To the checkpoint by the arrows, and to its entry with it.
        try s.key(125)
        try s.key(124)
        let title = s.history.selectedEntry?.title
        #expect(title?.hasPrefix("Checkpoint #") == true, "\(title ?? "nothing")")

        s.shell.open(.jumpTo)
        let row = table.selectedRow
        try s.key(125)
        #expect(table.selectedRow == row, "a panel has the keys")
        s.shell.close()
        try s.key(53, "\u{1b}")
        #expect(table.selectedRow == -1)
        #expect(canvas.crosshair == nil)

        // A row clicked is picked too. Return opens what is picked, also from the list itself.
        table.selectRowIndexes([1], byExtendingSelection: false)
        #expect(canvas.crosshair?.computer == id)
        s.window.makeFirstResponder(table)
        try s.key(36, "\r")
        #expect(s.store.activeView == .computer(id))
        await s.close()
    }

    // MARK: Places

    @Test func historyIsUnderTheTimelineUntilItIsGivenTheWholeScreen() async throws {
        let s = try await Screen()
        try await s.computers("web", "api")
        let timeline = try #require(s.view.canvas.enclosingScrollView)
        #expect(s.store.overviewMode == .timeline && s.view.modes.active == .timeline)
        #expect(timeline.frame.maxY <= s.view.divider.frame.minY && s.view.divider.frame.maxY == s.history.frame.minY)
        #expect(s.history.frame.maxY == s.view.bounds.maxY && timeline.frame.height >= 96)

        try s.click(s.view.modes.segments[1])
        #expect(s.store.overviewMode == .history && s.history.frame == s.view.bounds)
        // The switch stays where it was, and nothing of the bar is under it.
        let bar = try #require(s.history.search.superview)
        #expect(bar.convert(bar.bounds, to: s.view).minX >= s.view.modes.frame.maxX)
        let timelineSegment = s.view.modes.segments[0]
        #expect(s.view.hitTest(timelineSegment.convert(NSPoint(x: 20, y: 10), to: s.view.superview)) === timelineSegment)
        try s.click(s.view.modes.segments[0])
        #expect(s.store.overviewMode == .timeline && s.history.frame.minY > 0)
        await s.close()
    }

    @Test func historyFoldsAndTakesTheHeightItIsDraggedTo() async throws {
        let s = try await Screen()
        try await s.computers("web")
        let divider = s.view.divider, height = s.history.frame.height
        try s.mouse(.leftMouseDown, divider)
        let from = NSPoint(x: divider.bounds.midX, y: divider.bounds.midY - 60)
        try s.mouse(.leftMouseDragged, divider, at: from)
        #expect(abs(s.history.frame.height - min(height + 60, 720 - 7 - 160)) < 1)
        try s.mouse(.leftMouseUp, divider)
        let dragged = s.history.frame.height

        try s.click(divider, count: 2)
        #expect(s.history.frame.height == 32 && s.history.search.isHidden)
        let again = OverviewView(store: s.store, shell: s.shell, defaults: s.defaults)
        again.frame = s.view.frame
        again.layoutSubtreeIfNeeded()
        #expect(again.history.isFolded, "it stays folded in the next window")
        try s.click(divider, count: 2)
        #expect(s.history.frame.height == dragged && !s.history.search.isHidden)
        await s.close()
    }

    @Test(arguments: [960.0, 1600])
    func nothingIsCutAtAnyWidthNorUnderADock(width: CGFloat) async throws {
        let s = try await Screen(width: width)
        let id = try await s.computers("a-computer-with-a-rather-long-name", "web")[0]
        s.engine.holdRequest(id, host: "example.com")
        s.store.historyDisplayKinds = Set(HistoryDisplayKind.allCases)
        try await s.shows("the request") { s.card(id)?.marks.isEmpty == false && s.history.pills.arrangedSubviews.count == 5 }
        let card = try #require(s.card(id))
        #expect(card.bounds.width == (width < 1120 ? TimelineLayout.narrowRail : TimelineLayout.wideRail))

        for dock in [0.0, 360] {
            s.view.additionalSafeAreaInsets.right = dock
            s.view.needsLayout = true
            s.draw()
            #expect(s.history.frame.maxX == width - dock && s.view.canvas.enclosingScrollView?.frame.maxX == width - dock)
            let shown = [s.history.search, s.history.filter] + s.history.pills.arrangedSubviews.filter { $0.window != nil && !$0.isHidden }
            for view in shown { #expect(s.history.bounds.contains(view.convert(view.bounds, to: s.history)), "\(view) at \(width) - \(dock)") }
            #expect(s.history.search.bounds.width >= 120 && !s.history.pills.arrangedSubviews.isEmpty)
            // A pill or a word of the bar is whole, or not there.
            for label in descendants(s.history.search.superview!).compactMap({ $0 as? OpticalLabel }) {
                if label.window != nil, !label.isHiddenOrHasHiddenAncestor {
                    #expect(label.bounds.width >= label.intrinsicContentSize.width - 1, "\(label.text) at \(width) - \(dock)")
                }
            }
            for view in descendants(card) where view is OpticalLabel || view is OpticalButton {
                if !view.isHiddenOrHasHiddenAncestor { #expect(card.bounds.contains(view.convert(view.bounds, to: card)), "\(view)") }
            }
        }
        await s.close()
    }

    @Test(arguments: [true, false])
    func itIsDrawnInBothThemesAndChangesWithTheMac(dark: Bool) async throws {
        let s = try await Screen(dark: dark)
        let id = try await s.computers("web")[0]
        for isDark in [dark, !dark] {
            s.window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            let ground = Paint.e1.swatch(Look(isDark: isDark))
            let card = try #require(s.card(id))
            for view in [s.view.canvas, card, s.history] as [NSView] {
                let color = try s.color(of: view, at: NSPoint(x: 3, y: 4))
                #expect(isNear(color, ground), "\(type(of: view)), dark: \(isDark), \(color)")
            }
            s.history.select(nil)
            let row = try #require(s.row("web"))
            let rest = try s.color(of: row, at: NSPoint(x: 4, y: 6))
            s.history.move(by: 1)
            let picked = try s.color(of: row, at: NSPoint(x: 4, y: 6))
            #expect(isNear(rest, ground) && isNear(picked, Paint.e3.swatch(Look(isDark: isDark))), "\(rest), \(picked)")
        }
        await s.close()
    }

    // MARK: History

    @Test func historyIsNarrowedByKindComputerAndText() async throws {
        let s = try await Screen()
        let ids = try await s.computers("web", "api")
        try await s.does(.start(computer: ids[0]))
        try await s.does(.createCheckpoint(computer: ids[0]))
        try await s.does(.allowHost(computer: ids[1], host: "example.com"))
        let all = s.titles
        #expect(all.first == "Allowed example.com on api" && all.count == s.store.visibleHistory.count, "the newest first")

        // The menu checks a kind, and its pill takes it off again.
        try s.click(s.history.filter)
        let menu = try #require(descendants(s.view).compactMap { $0 as? MenuSurface }.first)
        #expect(menu.items.filter { $0.kind == .choice }.map(\.title) == ["Checkpoint", "Network", "Secret", "Link", "Lifecycle", "web", "api"])
        menu.items.first { $0.id == "kind.Network" }?.onPick?()
        menu.close()
        s.draw()
        #expect(s.titles == ["Allowed example.com on api"] && s.history.filter.title == "Filter · 1")
        try s.click(try #require(descendants(s.history.pills).first { $0.accessibilityLabel() == "Remove Network" }))
        #expect(s.titles == all && s.history.pills.arrangedSubviews.isEmpty)

        s.store.historyComputers = [ids[0]]
        s.history.search.onChange?("checkpoint")
        s.draw()
        #expect(s.titles.count == 1 && s.titles[0].hasPrefix("Checkpoint #"))
        // With nothing left to erase, Backspace takes off the last filter.
        s.history.search.onDeleteWhenEmpty?()
        #expect(s.store.historyComputers.isEmpty)

        s.history.search.onChange?("nothing like this")
        try await s.shows("no match") { s.history.empty?.state == .noMatch }
        try s.click(try #require(descendants(s.history).first { $0.accessibilityLabel() == "Clear filters" }))
        #expect(s.titles == all && s.history.empty == nil && s.history.search.text.isEmpty)
        await s.close()
    }

    @Test func historySaysWhenItMayLackEntries() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.read()
        #expect(!s.store.historyIsPartial && s.history.partial.isHidden)
        s.engine.locked { s.engine.failNextRead["records:\(id)"] = .failed(.recordBehind, message: "") }
        _ = await s.store.loadRecords(computer: id)
        try await s.shows("the notice") { s.store.historyIsPartial && !s.history.partial.isHidden }
        await s.close()
    }

    @Test func aChangeIsUndoneFromItsRow() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.allowHost(computer: id, host: "example.com"))
        let row = try #require(s.row("Allowed example.com"))
        #expect(row.undo.title == "Revoke" && row.undo.isEnabled)
        try s.click(row.undo)
        #expect(s.store.actions.isEmpty, "the row has only just come: the click was aimed at what stood there")
        try await Task.sleep(for: RowStanding.wait + .milliseconds(50))
        try s.click(row.undo)
        #expect(s.store.actions[.host(computer: id, host: "example.com")]?.kind == .revokeHost)
        try await s.shows("the spinner") { row.undo.isBusy }
        await s.close()
    }

    @Test func aRestoreIsAskedInItsRowAndCommandReturnAnswersIt() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        #expect(s.row("Checkpoint #")?.undo.isHidden == true, "its disk is what the newest holds")
        try await s.does(.createCheckpoint(computer: id))
        try await s.does(.stop(computer: id))
        let first = "Checkpoint #\(try #require(s.store.checkpointsByComputer[id]?.value?.first?.id))"
        let row = try #require(s.row(first)), key = ActionKey.computer(id)
        #expect(row.undo.title.hasPrefix("Restore #") && row.bounds.height == 30)
        func press(_ button: KeyPath<HistoryEntryRow, OpticalButton>) throws -> Bool {
            try #require(s.row(first))[keyPath: button].accessibilityPerformPress()
        }
        #expect(try press(\.undo))
        let asked = try #require(s.row(first))
        #expect(s.store.actions.isEmpty && s.history.asking != nil)
        #expect(asked.bounds.height == 76)
        #expect(!asked.restore.isHiddenOrHasHiddenAncestor && asked.undo.isHiddenOrHasHiddenAncestor)
        try s.key(53, "\u{1b}")
        #expect(s.history.asking == nil && s.row(first)?.bounds.height == 30)

        #expect(try press(\.undo))
        try s.key(36, "\r", .command)
        #expect(s.store.actions[key]?.kind == .restoreCheckpoint)
        try await s.shows("the restore under way") { s.row(first)?.restore.isBusy == true && s.history.asking != nil }
        // It failed: the question stays, with why. Done, it goes.
        try await s.finish(.failed(.driverFailed))
        try await s.shows("the question again") { s.row(first).map { $0.restore.isEnabled && !$0.restore.isBusy } == true }
        #expect(s.history.asking != nil && s.store.sent(s.history.sent)?.text != nil)
        #expect(try press(\.restore))
        try await s.finish()
        try await s.shows("the answer") { s.history.asking == nil }

        // A question out of sight is brought back before it is answered.
        let other = "Checkpoint #\(try #require(s.store.checkpointsByComputer[id]?.value?.last { !first.hasSuffix("#\($0.id)") }?.id))"
        try await s.shows("the other's offer") { s.row(other).map { !$0.undo.isHidden && $0.undo.isEnabled } == true }
        #expect(s.row(other)?.undo.accessibilityPerformPress() == true)
        s.store.historySearch = "nothing like this"
        s.draw()
        try s.key(36, "\r", .command)
        #expect(s.store.actions[key] == nil && s.store.historySearch.isEmpty)
        await s.close()
    }

    @Test func whatARowOfferedIsNotSentInAnotherHistory() async throws {
        let s = try await Screen()
        let id = try await s.computers("web")[0]
        try await s.does(.start(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        try await s.does(.createCheckpoint(computer: id))
        try await s.does(.allowHost(computer: id, host: "example.com"))
        let first = try #require(s.store.checkpointsByComputer[id]?.value?.first?.id), restore = try #require(s.row("Checkpoint #\(first)"))
        #expect(restore.undo.accessibilityPerformPress())
        s.draw()
        let revoke = try #require(s.row("Allowed example.com"))
        let old = [try #require(revoke.undo.onPress), try #require(restore.restore.onPress)]

        s.engine.rebuild()
        try await s.h.converge("a new history")
        let calls = s.engine.locked { s.engine.clientCalls }
        for press in old { press() }
        #expect(s.engine.locked { s.engine.clientCalls } == calls && s.store.actions.isEmpty)
        #expect(s.store.toasts.items.filter { $0.message == UserText.otherHistory }.count == 2)
        await s.close()
    }

    @Test func earlierHistoriesStandUnderAHeadingOfTheirOwn() {
        func entry(_ id: String, _ source: HistorySource = .record(lineSeq: 1, of: nil)) -> HistoryEntry {
            HistoryEntry(id: id, eventSeq: 1, time: .now, computer: 2, category: .lifecycle, title: id, kind: .fact, source: source, revert: nil)
        }
        let now = [entry("b:9"), entry("event:8", .liveEvent), entry("b:7")], earlier = [entry("a:9"), entry("line:engine:3")]
        #expect(HistoryPane.rows(now + earlier, in: "b") == now.map { .entry($0) } + [.earlier] + earlier.map { .entry($0) })
        #expect(HistoryPane.rows(now, in: "b") == now.map { .entry($0) })
        #expect(HistoryPane.rows([], in: "b").isEmpty)
        // Computer 2 was another one then: its entry marks the moment, and no lane.
        #expect(OverviewView.crosshair(at: now[0], in: "b")?.computer == 2)
        #expect(OverviewView.crosshair(at: earlier[0], in: "b").map { $0.computer == nil } == true)
    }

    @Test func theRowsInViewStayWhileNewOnesArriveAbove() async throws {
        let s = try await Screen(height: 480)
        let id = try await s.computers("web")[0]
        for n in 0..<14 { try await s.does(.allowHost(computer: id, host: "h\(n).example.com")) }
        let table = s.history.table, clip = try #require(table.enclosingScrollView).contentView
        try await s.does(.allowHost(computer: id, host: "new.example.com"))
        #expect(clip.bounds.minY == 0 && s.titles[0].contains("new.example.com"), "the newest stays in view")

        #expect(table.rect(ofRow: 0).width == clip.bounds.width, "whether or not the Mac shows its scroll bars")

        clip.scroll(to: NSPoint(x: 0, y: 95))
        let top = s.titles[table.row(at: NSPoint(x: 0, y: 95))]
        try await s.does(.allowHost(computer: id, host: "newer.example.com"))
        #expect(s.titles[0].contains("newer.example.com") && clip.bounds.minY == 125)
        #expect(s.titles[table.row(at: NSPoint(x: 0, y: clip.bounds.minY))] == top)
        await s.close()
    }
}
