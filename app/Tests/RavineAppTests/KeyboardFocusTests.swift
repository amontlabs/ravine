import AppKit
import Foundation
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// Where keyboard focus is shown: only while the person moves with the keyboard, and a mouse
/// press never reads what only a key event has.
@MainActor
@Suite(.serialized) struct KeyboardFocusTests {
    static func mouse(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// A key held down acts once: what repeats is moving, and typing.
    @Test func aHeldKeyMovesAndTypesButNeverActs() {
        func press(_ code: UInt16, _ text: String, _ modifiers: NSEvent.ModifierFlags = [], held: Bool = true) -> KeyRepeat.Press {
            Self.press(code, text, modifiers, held: held)
        }
        let everywhere: [KeyRepeat.Focus] = [.nothing, .field, .text, .page]
        // Command-Return answers, whatever has the focus; so do the shortcuts of the menus.
        for (code, text) in [(36, "\r"), (76, "\u{3}"), (45, "n"), (12, "q"), (40, "k")] as [(UInt16, String)] {
            for focus in everywhere where focus != .page {
                #expect(KeyRepeat.acts(press(code, text, .command), focus: focus), "\(text) \(focus)")
                #expect(!KeyRepeat.acts(press(code, text, .command, held: false), focus: focus), "pressed once")
            }
        }
        // Return, Space and Escape press what has the focus; Return submits a field.
        for focus in [KeyRepeat.Focus.nothing, .field] { #expect(KeyRepeat.acts(press(36, "\r"), focus: focus)) }
        #expect(!KeyRepeat.acts(press(36, "\r"), focus: .text) && !KeyRepeat.acts(press(36, "\r"), focus: .page))
        #expect(KeyRepeat.acts(press(49, " "), focus: .nothing) && !KeyRepeat.acts(press(49, " "), focus: .field))
        #expect(KeyRepeat.acts(press(53, "\u{1B}"), focus: .nothing) && KeyRepeat.acts(press(53, "\u{1B}"), focus: .field))
        // T takes a checkpoint, V verifies, Delete deletes: in a field they type.
        for (code, text) in [(17, "t"), (9, "v"), (15, "r"), (51, "\u{7F}")] as [(UInt16, String)] {
            #expect(KeyRepeat.acts(press(code, text), focus: .nothing))
            #expect(!KeyRepeat.acts(press(code, text), focus: .field))
        }
        for code: UInt16 in [123, 124, 125, 126, 116, 121, 48] {
            for focus in everywhere { #expect(!KeyRepeat.acts(press(code, ""), focus: focus)) }
        }
        for text in ["j", "k", "h", "l"] { #expect(!KeyRepeat.acts(press(38, text), focus: .nothing)) }
        #expect(!KeyRepeat.acts(press(51, "\u{7F}", .command), focus: .field) && !KeyRepeat.acts(press(6, "z", .command), focus: .field))
    }

    static func press(
        _ code: UInt16, _ text: String, _ modifiers: NSEvent.ModifierFlags = [], held: Bool = true, unmodified: String? = nil
    ) -> KeyRepeat.Press {
        KeyRepeat.Press(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: text, charactersIgnoringModifiers: unmodified ?? text, isARepeat: held, keyCode: code)!)
    }

    /// With Command down a keyboard that is not Latin gives the letter its menus have, which is not the
    /// one it types: Russian, Greek and Hebrew here, then Dvorak with QWERTY under Command.
    @Test func undoAndPasteRepeatOnEveryLayout() {
        for typed in ["я", "ζ", "ז", ";"] {
            #expect(!KeyRepeat.acts(Self.press(6, "z", .command, unmodified: typed), focus: .field), "\(typed)")
            #expect(!KeyRepeat.acts(Self.press(6, "Z", [.command, .shift], unmodified: typed.uppercased()), focus: .text), "redo, \(typed)")
        }
        #expect(!KeyRepeat.acts(Self.press(9, "v", .command, unmodified: "м"), focus: .field))
        #expect(KeyRepeat.acts(Self.press(45, "n", .command, unmodified: "z"), focus: .field), "New Computer, whatever it types")
    }

    /// A page gets the repeats of its own keys, Command ones too. Those of the app's menus act once.
    @Test func aPageGetsTheRepeatsOfItsOwnKeys() {
        final class Page: NSView { @objc func copy(_ sender: Any?) {} }
        let page = Page(), target = NSObject(), menu = NSMenu(), file = NSMenu(), top = NSMenuItem()
        menu.addItem(top)
        top.submenu = file
        func item(_ key: String, _ modifiers: NSEvent.ModifierFlags, _ action: Selector, to target: NSObject? = nil) {
            let item = NSMenuItem(title: key, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            file.addItem(item)
        }
        item("n", .command, #selector(NSObject.isProxy), to: target)
        item("q", [.command, .option], #selector(NSObject.isProxy), to: target)
        item("c", .command, #selector(NSText.copy(_:)))
        item("w", .command, #selector(NSWindow.performClose(_:)))
        func dropped(_ code: UInt16, _ text: String, _ modifiers: NSEvent.ModifierFlags = .command, held: Bool = true) -> Bool {
            KeyRepeat.acts(Self.press(code, text, modifiers, held: held), on: page, menu: menu)
        }
        #expect(!dropped(30, "]") && !dropped(36, "\r") && !dropped(40, "k") && !dropped(12, "q"), "keys of its own")
        #expect(dropped(45, "n") && dropped(12, "q", [.command, .option]) && dropped(13, "w"), "the app's")
        #expect(!dropped(8, "c"), "a command of the menus that is done to the page")
        #expect(!dropped(45, "n", held: false) && !dropped(45, "n", []))
        // A letter with Shift is another key, unless a menu asks for it so.
        item("P", .command, #selector(NSObject.isProxy), to: target)
        item("r", [.command, .shift], #selector(NSObject.isProxy), to: target)
        item("+", .command, #selector(NSObject.isProxy), to: target)
        #expect(!dropped(45, "n", [.command, .shift]) && !dropped(35, "p") && !dropped(15, "r"), "the page's")
        #expect(dropped(35, "p", [.command, .shift]) && dropped(15, "r", [.command, .shift]), "the app's")
        #expect(dropped(24, "+", [.command, .shift]) && dropped(24, "+"), "a sign some keyboards type with Shift")
        #expect(dropped(45, "n", [.command, .capsLock]))
    }

    /// A held key that acts is dropped before a button, a field or a menu of the window sees it.
    @Test func aHeldCommandReturnReachesNoShortcut() {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: .titled, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let tracker = KeyboardFocusTracker()
        func goesOn(held: Bool, _ code: UInt16 = 36, _ modifiers: NSEvent.ModifierFlags = .command) -> Bool {
            tracker.passes(Self.press(code, "", modifiers, held: held), in: window)
        }
        #expect(goesOn(held: false))
        #expect(!goesOn(held: true))
        #expect(goesOn(held: true, 125, []), "an arrow goes on moving")
        #expect(tracker.passes(nil, in: window), "a press of the mouse")
    }

    static func key(_ code: UInt16, _ text: String) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
    }

    /// `keyCode` raises an exception on a mouse event, which would end the app on a click.
    @Test func aMousePressIsReadWithoutItsKey() {
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
            #expect(KeyboardFocusTracker.press(of: Self.mouse(type)) == nil)
        }
        #expect(KeyboardFocusTracker.press(of: Self.key(48, "\t"))?.keyCode == 48)
    }

    @Test func tabAndArrowsTurnTheRingsOnAndAPressTurnsThemOff() {
        let tracker = KeyboardFocusTracker()
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(!tracker.isKeyboardNavigating)
        tracker.note(type: .keyDown, keyCode: 0)
        #expect(!tracker.isKeyboardNavigating, "a letter is not a move")
        tracker.note(type: .keyDown, keyCode: 48)
        #expect(tracker.isKeyboardNavigating, "Tab")
        tracker.note(type: .rightMouseDown, keyCode: nil)
        #expect(!tracker.isKeyboardNavigating)
        for arrow: UInt16 in [123, 124, 125, 126] {
            tracker.note(type: .otherMouseDown, keyCode: nil)
            tracker.note(type: .keyDown, keyCode: arrow)
            #expect(tracker.isKeyboardNavigating, "arrow \(arrow)")
        }
        tracker.note(type: .keyDown, keyCode: nil)
        #expect(tracker.isKeyboardNavigating, "a key without a code changes nothing")
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(!tracker.isKeyboardNavigating)
    }

    @Test func escapeFromAnOverlayKeepsKeyboardNavigationForTheDock() {
        let tracker = KeyboardFocusTracker()
        let shell = ShellState()
        shell.toggleSecrets(for: .overview)
        shell.open(.jumpTo)
        tracker.note(type: .keyDown, keyCode: 48)

        tracker.note(type: .keyDown, keyCode: 53)
        shell.close(.jumpTo)

        #expect(tracker.isKeyboardNavigating)
        #expect(shell.overlay == .none)
        #expect(shell.dock(for: .overview)?.isSecrets == true)
    }

    @Test func installingTwiceKeepsOneMonitor() throws {
        let tracker = KeyboardFocusTracker()
        // The tracker shows no one its monitor: it is read by its name.
        func monitor() throws -> AnyObject {
            try #require(Mirror(reflecting: tracker).descendant("monitor", "some")) as AnyObject
        }
        tracker.install()
        let first = try monitor()
        tracker.install()
        #expect(try monitor() === first)
    }

    /// A change is posted for the AppKit views that draw their own ring.
    @Test func aChangeIsPosted() {
        let tracker = KeyboardFocusTracker()
        tracker.note(type: .leftMouseDown, keyCode: nil)
        // Posted on this thread, so the observer runs before `note` returns.
        final class Count: @unchecked Sendable { var value = 0 }
        let posted = Count()
        let token = NotificationCenter.default.addObserver(
            forName: KeyboardFocusTracker.didChangeNotification, object: tracker, queue: nil) { _ in posted.value += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        tracker.note(type: .keyDown, keyCode: 48)
        tracker.note(type: .keyDown, keyCode: 48)
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(posted.value == 2)
    }

    /// The rows of a lens ring only with the focus, no line selected, and the keyboard moving.
    @Test func theRowsRingOnlyForTheKeyboardWithNothingSelected() throws {
        let tracker = KeyboardFocusTracker()
        tracker.note(type: .leftMouseDown, keyCode: nil)
        let table = RowTable(label: "Record", focusTracker: tracker), hosted = HostedView(table, width: 400, height: 200)
        defer { hosted.close() }
        table.show(LatestFirstPage(oldestFirst: (1...3).map { (id: RowID($0), row: RowContent(kind: .fact, spoken: "\($0)")) }))
        func ringed() -> Bool {
            #expect((table.layer?.borderWidth ?? 0 > 0) == table.isRinged)
            return table.isRinged
        }
        #expect(hosted.window.makeFirstResponder(table.table))
        #expect(!ringed(), "a click gave it the keyboard")
        tracker.note(type: .keyDown, keyCode: 48)
        #expect(ringed())
        table.select(RowID(2))
        #expect(!ringed(), "the row says it")
        table.select(nil)
        #expect(ringed())
        #expect(hosted.window.makeFirstResponder(nil))
        #expect(!ringed())
        #expect(hosted.window.makeFirstResponder(table.table))
        #expect(ringed())
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(!ringed())
    }

    // MARK: - KeyViewLoop (Polish #8)

    private func makeTestWindow(_ content: NSView) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 960, height: 640),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        content.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        window.contentView = content
        window.layoutIfNeeded()
        return window
    }

    @Test func keyViewLoopWiresVisibleEnabledControlsInClosedOrderAndSkipsHiddenOrDisabled() throws {
        let root = Pane()
        let b1 = OpticalButton("First")
        let disabledButton = OpticalButton("Disabled")
        disabledButton.isEnabled = false
        let hiddenButton = OpticalButton("Hidden")
        hiddenButton.isHidden = true
        let f1 = OpticalField("Name")
        let disabledField = OpticalField("Locked")
        disabledField.isEnabled = false
        let label = OpticalLabel("Read only").selectable()
        let b2 = OpticalButton("Last")
        root.pin(Stack.column([b1, disabledButton, hiddenButton, f1, disabledField, label, b2]))
        let window = makeTestWindow(root)
        defer { window.close() }

        KeyViewLoop.refresh(in: window)
        #expect(!window.autorecalculatesKeyViewLoop)
        #expect(window.initialFirstResponder === b1)
        #expect(b1.nextKeyView === f1.input)
        #expect(f1.input.nextKeyView === b2)
        #expect(b2.nextKeyView === b1)
        #expect(b1.previousKeyView === b2)
        #expect(disabledButton.nextKeyView == nil)
        #expect(hiddenButton.nextKeyView == nil)
        #expect(disabledField.input.nextKeyView == nil)
        #expect(label.nextKeyView == nil)
    }

    @Test func keyViewLoopTrapsTabInsideActiveOverlayAndRestoresWindowLoopOnHide() {
        let root = Pane()
        let bg1 = OpticalField("Background 1")
        let bg2 = OpticalField("Background 2")
        let overlay = OverlayHost()
        root.pin(Stack.column([bg1, bg2]))
        root.pin(overlay)
        let window = makeTestWindow(root)
        defer { window.close() }

        KeyViewLoop.refresh(in: window)
        #expect(bg1.input.nextKeyView === bg2.input)
        #expect(bg2.input.nextKeyView === bg1.input)

        let modal1 = OpticalField("Modal 1")
        let modal2 = OpticalButton("Confirm")
        let modalContent = Pane()
        modalContent.pin(Stack.column([modal1, modal2]))
        overlay.show(.panel(.newComputer), OverlayPanel(view: modalContent, focus: modal1.input, title: "Modal", id: "modal", width: 320))
        window.layoutIfNeeded()

        #expect(window.initialFirstResponder === modal1.input)
        #expect(modal1.input.nextKeyView === modal2)
        #expect(modal2.nextKeyView === modal1.input)
        #expect(modal1.input.previousKeyView === modal2)
        #expect(bg1.input.nextKeyView == nil && bg2.input.nextKeyView == nil)

        overlay.hide(animated: false)
        #expect(window.initialFirstResponder === bg1.input)
        #expect(bg1.input.nextKeyView === bg2.input)
        #expect(bg2.input.nextKeyView === bg1.input)
    }

    @Test func keyViewLoopTrapsTabInsideTopmostAnchoredSurfaceOverOverlay() throws {
        let root = Pane()
        let anchor = OpticalButton("Anchor")
        let bgField = OpticalField("Background")
        let overlay = OverlayHost()
        root.pin(Stack.column([anchor, bgField]))
        root.pin(overlay)
        let window = makeTestWindow(root)
        defer { window.close() }

        let modal1 = OpticalField("Modal 1")
        let modal2 = OpticalButton("Modal Action")
        let modalContent = Pane()
        modalContent.pin(Stack.column([modal1, modal2]))
        overlay.show(.panel(.jumpTo), OverlayPanel(view: modalContent, focus: modal1.input, title: "Modal", id: "modal", width: 320))
        window.layoutIfNeeded()

        let card1 = OpticalField("Popover Field")
        let card2 = OpticalButton("Popover Save")
        let cardContent = Pane()
        cardContent.pin(Stack.column([card1, card2]))
        let card = try #require(AnchoredCard.open(cardContent, from: modal2, id: "test.card", label: "Popover", focus: card1))

        #expect(window.initialFirstResponder === card1.input)
        #expect(card1.input.nextKeyView === card2)
        #expect(card2.nextKeyView === card1.input)
        #expect(modal1.input.nextKeyView == nil && bgField.input.nextKeyView == nil)

        card.close()
        #expect(window.initialFirstResponder === modal1.input)
        #expect(modal1.input.nextKeyView === modal2)
        #expect(modal2.nextKeyView === modal1.input)
    }

    @Test func keyViewLoopOrdersMainWindowRegionsTopBarStripsSidebarStageDock() async throws {
        let harness = try FleetHarness(remotes: ["devbox": .linux])
        var windowToClose: NSWindow?
        do {
            harness.fleet.start()
            try await harness.run(.setUpComputer(name: "api", networkMode: .limited), on: .local)
            let compId = try #require(harness.sim.computers(on: .local).first?.id)
            try await harness.run(.start(computer: compId), on: .local)

            let shell = ShellState()
            let model = ShellModel(fleet: harness.fleet, shell: shell)
            let stageField = OpticalField("Stage input")
            let dockField = OpticalField("Dock input")
            let stageView = Pane()
            stageView.pin(stageField, x: 12, y: 12)
            let dockView = Pane()
            dockView.pin(dockField, x: 12, y: 12)

            let controller = MainWindowController(model, slots: ShellSlots(
                overview: { stageView },
                workspace: { _ in stageView },
                dock: { _, _ in dockView },
                panel: { _ in nil },
                receipt: { _, _ in false }
            ), window: NSWindow(), autosaveName: nil)
            let window = try #require(controller.window)
            windowToClose = window
            window.setFrame(NSRect(x: -20_000, y: -20_000, width: 1260, height: 760), display: false)
            controller.fill(window)

            shell.askConfirmation(DestructiveConfirmation(kind: .stop, computer: compId, history: harness.bridge.projection?.history))
            shell.openDock(.secrets(returnToBoundary: false), for: .overview)
            try await waitUntil("dock, confirm strip, and sidebar mounted") {
                window.layoutIfNeeded()
                let views = KeyViewLoop.keyViews(in: window)
                return controller.root?.dock != nil
                    && views.contains { ($0 as? Pressable)?.accessibilityLabel() == "Cancel" }
                    && views.contains { $0.accessibilityIdentifier() == RavineAccessibilityID.hostSidebarManage }
            }
            var loop: [NSView] = []
            try await waitUntil("Tab goes through what is there", timeout: .seconds(3)) {
                window.layoutIfNeeded()
                loop = Self.loop(of: window)
                return loop.count == KeyViewLoop.keyViews(in: window).count
            }

            let root = try #require(controller.root)
            let topBarIndex = try #require(loop.firstIndex { $0 === root.topBar.overview })
            let confirmCancelIndex = try #require(loop.firstIndex { ($0 as? Pressable)?.accessibilityLabel() == "Cancel" })
            let sidebarIndex = try #require(loop.firstIndex { $0.accessibilityIdentifier() == RavineAccessibilityID.hostSidebarManage })
            let stageIndex = try #require(loop.firstIndex { $0 === stageField.input })
            let dockIndex = try #require(loop.firstIndex { $0 === dockField.input })

            #expect(topBarIndex < confirmCancelIndex)
            #expect(confirmCancelIndex < sidebarIndex)
            #expect(sidebarIndex < stageIndex)
            #expect(stageIndex < dockIndex)
        } catch {
            windowToClose?.close()
            await harness.cleanUp()
            throw error
        }
        windowToClose?.close()
        await harness.cleanUp()
    }

    /// What Tab goes through in `window`, from the first; nothing where the way does not come back to it.
    private static func loop(of window: NSWindow) -> [NSView] {
        guard let start = window.initialFirstResponder else { return [] }
        var loop = [start], cursor = start.nextKeyView
        while let view = cursor, view !== start, loop.count < 500 {
            loop.append(view)
            cursor = view.nextKeyView
        }
        return cursor === start ? loop : []
    }

    /// A card the spine opens, and a question that comes and goes over the stage, are in the way of Tab as they
    /// come, and out of it as they go.
    @Test func aCardOfTheSpineAndAQuestionAreReachedByTabAsTheyCome() async throws {
        let h = try PresenterHarness()
        let fleet = FleetStore(bridge: h.bridge, registry: nil, defaults: nil, cliLinkReader: FleetHarness.noCliLink)
        let shell = ShellState(), model = ShellModel(fleet: fleet, shell: shell)
        h.stageProjection(PresenterTestWire.projection(computers: [
            PresenterTestWire.computerRow(id: 1, name: "web", lastCheckpoint: 2),
        ]))
        h.backend.modifyRecord(computer: 1) { _ in }
        h.backend.stageCheckpoints([PresenterTestWire.checkpointRow(id: 2)], computer: 1)
        fleet.sync()
        model.window.openComputer(1, in: h.bridge.projection)
        try model.window.syncView(to: h.bridge, host: .local)
        let controller = MainWindowController(model, slots: .app(model) { nil }, window: NSWindow(), autosaveName: nil)
        let window = try #require(controller.window)
        window.setFrame(NSRect(x: -20_000, y: -20_000, width: 1400, height: 800), display: false)
        controller.fill(window)
        func isReached(_ what: String, _ condition: ([NSView]) -> Bool) async throws {
            try await waitUntil(what, timeout: .seconds(3)) {
                window.layoutIfNeeded()
                return condition(Self.loop(of: window))
            }
        }
        func answers(_ loop: [NSView]) -> [String] { loop.compactMap { ($0 as? Pressable)?.accessibilityLabel() } }
        try await isReached("the spine") { loop in
            (controller.root?.stage as? WorkspaceView).map { spine in loop.contains { $0 === spine.spine.more } } == true
        }
        // What the window does as it opens is behind it: nothing but the change itself has the way found again.
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(5)) }
        let spine = try #require(controller.root?.stage as? WorkspaceView).spine
        let row = try #require(h.bridge.projection?.computer(1))

        spine.openFork(row, at: 2, h.bridge.projection?.history, under: spine.more)
        let card = try #require(window.contentView?.subviews.compactMap { $0 as? AnchoredCard }.last)
        let inside = Self.loop(of: window)
        #expect(inside.count > 1 && inside.allSatisfy { $0.isDescendant(of: card) }, "Tab stays in the card at once")
        #expect(inside.contains { $0 === window.firstResponder || ($0 as? NSTextField)?.currentEditor() != nil })
        card.close()
        #expect(Self.loop(of: window).contains { $0 === spine.more }, "and goes through the window again once it closed")

        shell.askConfirmation(DestructiveConfirmation(kind: .stop, computer: 1, history: h.bridge.projection?.history))
        try await isReached("the question") { answers($0).contains("Cancel") && answers($0).contains("Stop") }
        let cancel = try #require(Self.loop(of: window).compactMap { $0 as? Pressable }.first { $0.accessibilityLabel() == "Cancel" })
        cancel.onPress?()
        try await isReached("the question is gone") { !$0.isEmpty && !answers($0).contains("Cancel") }
        #expect(shell.pendingConfirmation == nil && Self.loop(of: window).allSatisfy { !$0.isHiddenOrHasHiddenAncestor })
        window.close()
        await h.close()
    }

    @Test func keyViewLoopWiresButtonsEvenDuringLeftMouseDown() {
        let root = Pane()
        let first = OpticalButton("One")
        let second = OpticalButton("Two")
        root.pin(Stack.row([first, second]))
        let window = makeTestWindow(root)
        defer { window.close() }

        let previous = CurrentEvent.read
        CurrentEvent.read = { Self.mouse(.leftMouseDown) }
        defer { CurrentEvent.read = previous }

        KeyViewLoop.refresh(in: window)
        #expect(first.nextKeyView === second)
        #expect(second.nextKeyView === first)
    }
}
