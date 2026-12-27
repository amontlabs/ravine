import AppKit
import Foundation
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// What stands between AppKit and `AppTracer`: off it adds nothing, a key is never written as what it types, a
// view is described without its text, every rule of the window is caught when broken on a real window, and a
// snapshot holds the window and the shell.
//
// The windows are never shown and the app never runs: each test calls the tracer as AppKit would.
// `AppKitShellTests` follows it through a whole window over an engine.

/// A view that takes the keyboard, and can be made to look hidden, detached or inside another window, as the
/// view of an open popover is when macOS exposes it on the parent's `firstResponder`.
private final class PlantedResponder: NSView {
    var plantedHidden = false
    var plantedDetached = false
    var plantedWindow: NSWindow?
    override var acceptsFirstResponder: Bool { true }
    override var isHiddenOrHasHiddenAncestor: Bool { plantedHidden || super.isHiddenOrHasHiddenAncestor }
    override var window: NSWindow? {
        if plantedDetached { return nil }
        return plantedWindow ?? super.window
    }
}

/// An off-screen window that says it is visible, or not.
private final class PlantedWindow: NSWindow {
    var plantedVisible = true
    override var isVisible: Bool { plantedVisible }

    init(_ size: NSSize = NSSize(width: 960, height: 620)) {
        super.init(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size), styleMask: [.borderless], backing: .buffered,
            defer: false)
        isReleasedWhenClosed = false
    }
}

/// A view whose class name a description gives.
private final class ButtonLikeView: NSView {}

/// A view placed where no number is.
private final class NowhereView: NSView {
    override var frame: NSRect {
        get { NSRect(x: CGFloat.nan, y: .infinity, width: -.infinity, height: 1e300) }
        set {}
    }
}

@MainActor
private func keyEvent(
    _ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], repeats: Bool = false,
    type: NSEvent.EventType = .keyDown, window: NSWindow? = nil
) -> NSEvent {
    NSEvent.keyEvent(
        with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window?.windowNumber ?? 0, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeats, keyCode: code)!
}

/// What the process does on `SIGUSR1`, as the raw value of its handler.
private func sigusr1Disposition() -> Int {
    var current = sigaction()
    _ = sigaction(SIGUSR1, nil, &current)
    return unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self)
}

/// The app's root view in a window, followed by a tracer of its own that keeps every line it writes.
@MainActor
private final class Traced {
    let window = PlantedWindow()
    let root: RootView
    let tracer = AppKitTracer()
    let trace: AppTracer
    let lines = Lines()
    private let model: ShellModel
    private let fleet: FleetHarness

    init(validates: Bool = true) throws {
        _ = NSApplication.shared
        fleet = try FleetHarness()
        model = ShellModel(fleet: fleet.fleet, shell: ShellState())
        root = RootView(model, slots: ShellSlots(
            overview: { NSView() }, workspace: { _ in NSView() }, dock: { _, _ in nil }, panel: { _ in nil }, receipt: { _, _ in false }))
        trace = AppTracer(
            config: TracerConfig(
                enabled: true, categories: .all, enableValidation: validates, enableStepCapture: true, retainInMemory: true),
            sink: lines.sink)
        window.contentView = root
        window.layoutIfNeeded()
        tracer.install(tracer: trace, answersSignal: false)
        (tracer.appIsActive, tracer.secureInputIsOn) = ({ false }, { false })
        tracer.attach(window: window, root: root, model: model)
    }

    var shell: ShellState { model.shell }
    var kinds: [TraceFailureKind] { trace.failures.map(\.kind) }
    func events(_ name: String) -> [TraceEvent] { trace.capturedEvents.filter { $0.name == name } }
    var keyNames: [String] { events("input.keyDown").map { $0.fields["keyName"] ?? "" } }
    var holdsNoKeyboard: Bool { window.firstResponder === root || window.firstResponder === window }

    /// A view of the root with the keyboard.
    func plant() -> PlantedResponder {
        let responder = PlantedResponder(frame: NSRect(x: 0, y: 200, width: 50, height: 20))
        root.addSubview(responder)
        #expect(window.makeFirstResponder(responder))
        return responder
    }

    /// A secret's field of the root with the keyboard.
    func secret() -> NSSecureTextField {
        let field = NSSecureTextField(frame: NSRect(x: 10, y: 200, width: 200, height: 24))
        root.addSubview(field)
        #expect(window.makeFirstResponder(field))
        return field
    }

    func close() async {
        tracer.uninstall()
        window.contentView = nil
        window.close()
        await fleet.cleanUp()
    }
}

// ---------------------------------------------------------------------------------------------
// Off, on and off again
// ---------------------------------------------------------------------------------------------

@Suite(.serialized) @MainActor struct AppKitTracerInstallTests {
    @Test func aDisabledTracerRecordsNothing() {
        let tracer = AppKitTracer(), trace = AppTracer(config: .disabled)
        tracer.install(tracer: trace)
        #expect(!tracer.isInstalled)
        tracer.noteOverlayChange(from: .none, to: .switcher)
        tracer.noteDockChange()
        tracer.noteEscape(before: .switcher, after: .none)
        tracer.noteBackdropClick()
        tracer.noteSecret(NSView(), hasKeyboard: true)
        tracer.observe(keyEvent(0, "a"))
        tracer.check(trigger: "settle")
        #expect(trace.eventCount == 0 && trace.failedChecks == 0)
        #expect(!trace.isSecretFieldActive)
        #expect(trace.dumpSnapshot(reason: "sigusr1") == "")
    }

    /// The process ignores the signal, and the tracer that hears it writes the window and the shell.
    @Test func theSignalWritesASnapshotUntilTheTracerIsTakenAway() async throws {
        let t = try Traced()
        t.tracer.uninstall()
        t.tracer.install(tracer: t.trace)
        kill(getpid(), SIGUSR1)
        try await waitUntil("the snapshot") { t.lines.all.contains { $0.contains(#""reason":"sigusr1""#) } }
        let line = try #require(t.lines.all.first { $0.contains(#""reason":"sigusr1""#) })
        #expect(line.contains(#""window":{"#) && line.contains(#""shell":{"#))
        t.tracer.uninstall()
        #expect(!t.tracer.isInstalled)
        let after = t.trace.dumpSnapshot(reason: "after")
        #expect(!after.contains("[window]") && !after.contains("[shell]"))
        await t.close()
    }

    /// Runs in one turn of the main actor, so no other test sees what the signal does change.
    @Test func quittingKeepsTheSignalIgnored() {
        let before = sigusr1Disposition(), ignored = unsafeBitCast(SIG_IGN, to: Int.self)
        let tracer = AppKitTracer()
        tracer.install(tracer: AppTracer(config: .debug))
        #expect(sigusr1Disposition() == ignored)
        tracer.uninstall(restoreSignal: false)
        #expect(!tracer.isInstalled && sigusr1Disposition() == ignored, "a late signal does not end the app")

        var previous = sigaction()
        previous.__sigaction_u.__sa_handler = unsafeBitCast(before, to: sig_t?.self)
        sigemptyset(&previous.sa_mask)
        _ = sigaction(SIGUSR1, &previous, nil)
        #expect(sigusr1Disposition() == before)
    }

    @Test func aWindowThatClosedIsNoLongerFollowed() async throws {
        let t = try Traced()
        _ = t.plant()
        #expect(t.events("focus.windowAttached").count == 1 && !t.events("focus.firstResponder").isEmpty)
        t.tracer.detach()
        #expect(t.trace.capturedEvents.last?.name == "focus.windowDetached")
        let told = t.trace.eventCount
        #expect(t.window.makeFirstResponder(nil))
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: t.window)
        #expect(t.trace.eventCount == told)
        await t.close()
    }
}

// ---------------------------------------------------------------------------------------------
// Keys and secrets
// ---------------------------------------------------------------------------------------------

@Suite(.serialized) @MainActor struct AppKitTracerKeyTests {
    @Test func secretFieldsAndTheirEditorsTakeSecrets() throws {
        #expect(AppKitTracer.isSecret(NSSecureTextField()))
        #expect(AppKitTracer.isSecret(SecretField(placeholder: "Value", identifier: "secret.value")))

        let editor = NSTextView(), field = NSSecureTextField()
        editor.isFieldEditor = true
        // AppKit makes the field its editor's delegate, which Swift does not type as one.
        _ = editor.perform(#selector(setter: NSTextView.delegate), with: field)
        #expect(editor.delegate === field && AppKitTracer.isSecret(editor))

        // The editor AppKit gives a secure field, before editing gives it a delegate.
        let fresh = try #require(NSSecureTextFieldCell().fieldEditor(for: NSSecureTextField()))
        #expect(fresh.delegate == nil && AppKitTracer.isSecret(fresh))

        for open in [nil, NSTextField(), NSTextView(), NSView()] as [NSResponder?] { #expect(!AppKitTracer.isSecret(open)) }
    }

    @Test func theKeysThatMoveOrEditAreNamedAndOneThatTypesIsNot() async throws {
        let t = try Traced()
        let named: [(UInt16, String)] = [
            (53, "escape"), (36, "return"), (76, "return"), (48, "tab"), (51, "delete"), (117, "forwardDelete"),
            (123, "left"), (124, "right"), (125, "down"), (126, "up"), (49, "space"),
        ]
        for (code, _) in named { t.tracer.observe(keyEvent(code, "")) }
        #expect(t.keyNames == named.map(\.1))
        t.trace.reset()
        let printable: [UInt16] = [0, 1, 6, 12, 18, 29, 50]
        for code in printable { t.tracer.observe(keyEvent(code, "q", .shift)) }
        #expect(t.keyNames == printable.map { _ in "printable" })
        await t.close()
    }

    @Test func commandShortcutsAreNamedOnlyOutsideASecretsField() async throws {
        let t = try Traced()
        t.tracer.observe(keyEvent(40, "K", .command))
        t.tracer.observe(keyEvent(23, "5", [.command, .shift]))
        // More than one character, or none, is not a shortcut's name.
        t.tracer.observe(keyEvent(9, "ab", .command))
        t.tracer.observe(keyEvent(9, "", .command))
        #expect(t.keyNames == ["cmd+k", "cmd+5", "printable", "printable"])
        #expect(t.events("input.keyDown").map { $0.fields["modifiers"] } == ["cmd", "cmd+shift", "cmd", "cmd"])
        _ = t.secret()
        t.tracer.observe(keyEvent(9, "v", .command))
        #expect(t.keyNames.count == 4)
        await t.close()
    }

    /// Input that is secure anywhere on the Mac counts, whatever has the keyboard here.
    @Test func secureInputElsewhereHidesWhatIsTyped() async throws {
        let t = try Traced()
        t.tracer.secureInputIsOn = { true }
        t.tracer.observe(keyEvent(0, "a"))
        #expect(t.trace.isSecretFieldActive && t.keyNames.isEmpty && t.events("input.secretInput").count == 1)
        t.tracer.secureInputIsOn = { false }
        t.tracer.observe(keyEvent(0, "a"))
        #expect(!t.trace.isSecretFieldActive && t.keyNames == ["printable"])
        await t.close()
    }

    @Test func typingASecretLeavesNoCountTimingOrModifier() async throws {
        let t = try Traced()
        let field = t.secret()
        #expect(t.trace.isSecretFieldActive)

        for (code, text) in zip([0, 1, 2, 3, 4, 5, 6, 7, 8, 9] as [UInt16], "asdfhgzxcv") {
            t.tracer.observe(keyEvent(code, String(text), code.isMultiple(of: 2) ? .shift : []))
        }
        for code: UInt16 in [51, 117, 123, 124, 125, 126, 49] { t.tracer.observe(keyEvent(code, "")) }
        t.tracer.observe(keyEvent(56, "", .shift, type: .flagsChanged))
        t.tracer.observe(keyEvent(56, "", type: .flagsChanged))
        t.tracer.observe(keyEvent(9, "v", .command))

        // Eighteen keys and two modifier changes: one mark, with no count in it. An event made here belongs to
        // no window.
        let typed = t.trace.capturedEvents.filter { $0.category == "input" }
        #expect(typed.map(\.name) == ["input.secretInput"] && typed.first?.fields == ["window": "none"])

        // The keys that leave or confirm the field are still named, without modifiers or repeat.
        t.tracer.observe(keyEvent(53, "\u{1b}", .shift, repeats: true))
        t.tracer.observe(keyEvent(36, "\r", .option))
        t.tracer.observe(keyEvent(76, "\u{3}"))
        t.tracer.observe(keyEvent(48, "\t", .shift))
        #expect(t.keyNames == ["escape", "return", "return", "tab"])
        for event in t.events("input.keyDown") {
            #expect(event.fields["modifiers"] == TraceRedaction.redactedToken && event.fields["isRepeat"] == nil)
        }
        for event in t.trace.capturedEvents {
            for value in event.fields.values {
                #expect(!["a", "s", "z", "v", " ", "shift", "cmd"].contains(value), "\(event.name) carries \(value)")
            }
        }

        // The keyboard leaves the field and comes back: modifiers are told outside it, and one new mark in it.
        _ = t.window.makeFirstResponder(nil)
        t.tracer.observe(keyEvent(56, "", .shift, type: .flagsChanged))
        #expect(t.trace.capturedEvents.last?.name == "input.flagsChanged")
        #expect(t.window.makeFirstResponder(field))
        t.tracer.observe(keyEvent(0, "a"))
        t.tracer.observe(keyEvent(1, "s"))
        #expect(t.events("input.secretInput").count == 2)
        await t.close()
    }

    /// The field said that it has the keyboard, then was disabled and never said that it lost it.
    @Test func aSecretsFieldThatLosesTheKeyboardSilentlyStopsCountingAsOne() async throws {
        let t = try Traced()
        let field = NSView()
        t.root.addSubview(field)
        t.tracer.noteSecret(field, hasKeyboard: true)
        #expect(t.trace.isSecretFieldActive)
        _ = t.plant()
        #expect(!t.trace.isSecretFieldActive)
        t.tracer.observe(keyEvent(40, "k", .command))
        #expect(t.keyNames == ["cmd+k"])
        await t.close()
    }
}

// ---------------------------------------------------------------------------------------------
// Views
// ---------------------------------------------------------------------------------------------

@Suite(.serialized) @MainActor struct AppKitTracerViewTests {
    /// content (400×300) > box "ravine.test.box" (10,10,200,100) > [hidden, handle (alpha 0.5) > leaf]
    private func tree() -> (window: NSWindow, content: NSView, box: NSView, hidden: NSView, handle: NSView, leaf: NSView) {
        let window = PlantedWindow(NSSize(width: 400, height: 300)), content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = content
        let box = NSView(frame: NSRect(x: 10, y: 10, width: 200, height: 100))
        box.setAccessibilityIdentifier("ravine.test.box")
        let hidden = NSView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        hidden.isHidden = true
        let handle = PlantedResponder(frame: NSRect(x: 50, y: 20, width: 100, height: 40))
        handle.alphaValue = 0.5
        let leaf = ButtonLikeView(frame: NSRect(x: 5, y: 5, width: 10, height: 10))
        leaf.setAccessibilityIdentifier("ravine.test.leaf")
        content.addSubview(box)
        box.addSubview(hidden)
        box.addSubview(handle)
        handle.addSubview(leaf)
        return (window, content, box, hidden, handle, leaf)
    }

    @Test func aViewIsNamedByItsClassPlaceAlphaAndVisibility() {
        let t = tree()
        defer { t.window.close() }
        let leaf = AppKitTracer.describe(t.leaf)
        #expect(leaf.hasPrefix("ButtonLikeView id=ravine.test.leaf"))
        // In the window: 10 + 50 + 5, 10 + 20 + 5.
        #expect(leaf.contains("frame=65,35,10,10") && !leaf.contains("alpha") && !leaf.contains("hidden"))
        #expect(AppKitTracer.describe(t.handle).contains("alpha=0.50"))
        #expect(AppKitTracer.describe(t.box).contains("frame=10,10,200,100"))
        #expect(AppKitTracer.describe(t.hidden).hasSuffix(" hidden"))
        #expect(AppKitTracer.describe(nil) == "none")
        t.box.isHidden = true
        #expect(AppKitTracer.describe(t.leaf).hasSuffix(" hiddenAncestor"))
        #expect(AppKitTracer.describe(NowhereView()).contains("frame=0,0,0,0"), "a place that is no number is written as zero")
    }

    @Test func aTreeListsEveryViewUpToItsBound() {
        let t = tree()
        defer { t.window.close() }
        let all = AppKitTracer.tree(t.content)
        #expect(all.count == 5)
        for (line, start) in zip(all, [
            "0 NSView", "1 NSView id=ravine.test.box", "2 NSView", "2 PlantedResponder", "3 ButtonLikeView id=ravine.test.leaf",
        ]) { #expect(line.hasPrefix(start), "\(line)") }
        #expect(all[2].hasSuffix("hidden") && all[3].contains("alpha=0.50"))
        #expect(AppKitTracer.tree(t.content, most: 2) == Array(all.prefix(2)) + ["+3 more"])
    }

    /// The editor of a secret's field is as wide as what is typed: neither it nor its frame is told.
    @Test func theWidthOfASecretsEditorNeverReachesTheTrace() throws {
        let window = PlantedWindow(NSSize(width: 400, height: 300)), content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = content
        defer { window.close() }
        let field = NSSecureTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        content.addSubview(field)
        let grown = NSTextView(frame: NSRect(x: 0, y: 0, width: 1200, height: 20))
        field.addSubview(grown)
        #expect(AppKitTracer.describe(grown).contains("frame=" + TraceRedaction.redactedToken))
        #expect(!AppKitTracer.describe(grown).contains("1200"))
        #expect(AppKitTracer.describe(field).contains("frame=10,10,200,24"), "the field keeps the frame its layout gives it")

        // The tree lists the field and nothing inside it, not even in the count of what was cut.
        let lines = AppKitTracer.tree(content)
        #expect(lines.count == 2 && lines[1].hasPrefix("1 NSSecureTextField"))
        #expect(!lines.joined().contains("1200") && !lines.joined().contains("NSTextView"))
        #expect(AppKitTracer.tree(content, most: 1).last == "+1 more")

        // The real editor of a field with the keyboard.
        let secret = NSSecureTextField(frame: NSRect(x: 10, y: 60, width: 200, height: 24))
        content.addSubview(secret)
        #expect(window.makeFirstResponder(secret))
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.string = String(repeating: "x", count: 400)
        #expect(AppKitTracer.isSecret(editor))
        #expect(AppKitTracer.describe(editor).contains("frame=" + TraceRedaction.redactedToken))
        let all = AppKitTracer.tree(content)
        #expect(all.count == 3 && !all.contains { $0.contains(TraceRedaction.redactedToken) })
    }

    /// More views than are listed, and a secret in its field.
    @Test func aSnapshotStaysWithinTheTracersBoundsAndHoldsNoSecret() async throws {
        struct Snapshot: Decodable {
            let reason: String
            let state: [String: [String: String]]
            let ring: [TraceEvent]
        }
        let t = try Traced()
        for i in 0..<120 {
            let view = NSView(frame: NSRect(x: i, y: 0, width: 1, height: 1))
            view.setAccessibilityIdentifier("ravine.test.view\(i)")
            t.root.addSubview(view)
        }
        t.secret().stringValue = "hunter2-do-not-trace"
        t.tracer.observe(keyEvent(4, "h"))
        t.shell.openDock(.secrets(returnToBoundary: false), for: .overview)

        let text = t.trace.dumpSnapshot(reason: "asked")
        let line = try #require(t.lines.all.last { $0.contains(#""record":"snapshot""#) })
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(line.utf8))
        let window = try #require(snapshot.state["window"]), shell = try #require(snapshot.state["shell"])
        #expect(snapshot.reason == "asked" && window["attached"] == "true" && window["secretFieldActive"] == "true")
        #expect(window["viewTree.00"]?.hasPrefix("0 RootView") == true)
        #expect(window.filter { $0.key.hasPrefix("viewTree.") }.values.contains { $0.contains(" more") }, "what is cut is counted")
        #expect(window.count <= TraceText.maxFieldCount)
        #expect(window.values.allSatisfy { $0.utf8.count <= TraceText.maxFieldValueBytes })
        #expect(shell["panel"] == "none" && shell["mountedPanels"] == "none" && shell["mountedDocks"] == "none")
        #expect(shell.values.contains { $0.hasPrefix("ravine.topBar.secrets ") })
        #expect(snapshot.ring.contains { $0.name == "input.secretInput" && $0.fields.keys.sorted() == ["window"] })
        #expect(!snapshot.ring.contains { $0.name == "input.keyDown" })
        for written in t.lines.all + [text] { #expect(!written.contains("hunter2")) }
        await t.close()
    }
}

// ---------------------------------------------------------------------------------------------
// The window's rules
// ---------------------------------------------------------------------------------------------

@Suite(.serialized) @MainActor struct AppKitTracerRuleTests {
    @Test func aHiddenOrDetachedFirstResponderIsCaughtWithoutStopping() async throws {
        let t = try Traced()
        let responder = t.plant()
        t.tracer.check(trigger: "firstResponder")
        #expect(t.kinds.isEmpty)
        responder.plantedHidden = true
        t.tracer.check(trigger: "firstResponder")
        responder.plantedHidden = false
        responder.plantedDetached = true
        t.tracer.check(trigger: "firstResponder")
        responder.plantedDetached = false
        #expect(t.kinds == [.orphanedFirstResponder, .orphanedFirstResponder])
        // Each failure wrote a snapshot with the latest events.
        let dumps = t.lines.all.filter { $0.contains(#""reason":"failure:orphanedFirstResponder""#) }
        #expect(dumps.count == 2 && dumps.allSatisfy { $0.contains(#""ring":[{"#) })
        await t.close()
    }

    /// The keyboard may be in a popover of the window while the popover shows. Anywhere else it is caught, and
    /// a dock that closes takes it back.
    @Test func theKeyboardMayBeInAVisibleChildWindowAndNowhereElse() async throws {
        let t = try Traced()
        let window = t.window, responder = t.plant()
        @MainActor func plant(in other: NSWindow) {
            responder.plantedWindow = nil
            #expect(window.makeFirstResponder(responder))
            responder.plantedWindow = other
        }
        @MainActor func caught() -> Int {
            let before = t.trace.failures.count
            t.tracer.check(trigger: "firstResponder")
            #expect(t.kinds.dropFirst(before).allSatisfy { $0 == .orphanedFirstResponder })
            return t.trace.failures.count - before
        }
        @MainActor func release() { ShellState.releaseDismissedPanelFocus(in: window, preservingLiveResponder: true) }

        let popover = PlantedWindow(NSSize(width: 200, height: 100)), nested = PlantedWindow(NSSize(width: 120, height: 80))
        window.addChildWindow(popover, ordered: .above)
        plant(in: popover)
        #expect(caught() == 0)
        release()
        ShellState.releaseDismissedPanelFocus(in: window)
        #expect(window.firstResponder === responder, "a popover that shows keeps the keyboard")

        responder.plantedHidden = true
        #expect(caught() == 1, "a hidden view of it")
        release()
        #expect(t.holdsNoKeyboard)
        responder.plantedHidden = false

        plant(in: popover)
        popover.plantedVisible = false
        #expect(caught() == 1, "a popover that is hidden")
        release()
        #expect(t.holdsNoKeyboard)
        plant(in: popover)
        ShellState.releaseDismissedPanelFocus(in: window)
        #expect(t.holdsNoKeyboard)

        popover.addChildWindow(nested, ordered: .above)
        popover.plantedVisible = true
        plant(in: nested)
        #expect(caught() == 0)
        release()
        #expect(window.firstResponder === responder)
        popover.plantedVisible = false
        #expect(caught() == 1, "one inside a popover that is hidden")
        release()
        #expect(t.holdsNoKeyboard)
        popover.removeChildWindow(nested)

        popover.plantedVisible = true
        plant(in: popover)
        window.removeChildWindow(popover)
        #expect(caught() == 1, "a popover that closed")
        release()
        #expect(t.holdsNoKeyboard)

        let other = PlantedWindow()
        plant(in: other)
        #expect(caught() == 1, "a window of its own")
        release()
        #expect(t.holdsNoKeyboard)
        responder.plantedWindow = nil

        // A dock that closes under a panel leaves the panel's field alone. The panel that closes does not.
        let field = NSTextField(frame: NSRect(x: 10, y: 200, width: 120, height: 22))
        t.root.addSubview(field)
        #expect(window.makeFirstResponder(field))
        let editor = window.firstResponder
        release()
        #expect(window.firstResponder === editor)
        ShellState.releaseDismissedPanelFocus(in: window)
        #expect(t.holdsNoKeyboard)
        for extra in [nested, other, popover] { extra.close() }
        await t.close()
    }

    @Test func aPanelThatClosesGivesTheKeyboardOfItsFieldBack() async throws {
        let t = try Traced()
        t.shell.window = t.window
        let field = NSTextField(frame: NSRect(x: 20, y: 200, width: 200, height: 22))
        t.root.addSubview(field)
        t.shell.open(.newComputer)
        #expect(t.window.makeFirstResponder(field) && !t.holdsNoKeyboard)
        t.shell.close()
        #expect(t.holdsNoKeyboard)
        field.removeFromSuperview()
        t.tracer.check(trigger: "firstResponder")
        #expect(t.kinds.isEmpty)
        await t.close()
    }

    @Test func aClickOnABackdropIsCaughtOnlyWithNothingOpen() async throws {
        let t = try Traced()
        t.shell.open(.newComputer)
        t.tracer.noteBackdropClick()
        #expect(t.kinds.isEmpty)
        t.shell.close()
        t.tracer.noteBackdropClick()
        #expect(t.kinds == [.staleOverlayHit])
        await t.close()
    }

    @Test func theEmptyPartOfTheTopBarTakesItsOwnClicks() async throws {
        let t = try Traced()
        let bar = t.root.topBar, shown = bar.controls.filter { !$0.isHidden }
        let empty = try #require(stride(from: bar.bounds.maxX - 1, to: 0, by: -4).lazy.map { NSPoint(x: $0, y: bar.bounds.midY) }.first { point in
            !shown.contains { $0.convert($0.bounds, to: bar).insetBy(dx: -4, dy: -40).contains(point) }
        })
        t.tracer.check(trigger: "mouseDown", click: bar.convert(empty, to: nil))
        #expect(t.kinds.isEmpty)
        // Something over a control, 1 point inside it: the edge of a control is no one's to answer for.
        let cover = NSView(frame: bar.bounds)
        bar.addSubview(cover)
        let secrets = bar.secrets.convert(bar.secrets.bounds, to: nil)
        t.tracer.check(trigger: "mouseDown", click: NSPoint(x: secrets.minX + 1, y: secrets.midY))
        #expect(t.kinds.isEmpty)
        t.tracer.check(trigger: "mouseDown", click: NSPoint(x: secrets.midX, y: secrets.midY))
        #expect(t.kinds == [.topBarClickIntercepted])
        await t.close()
    }

    /// Before a change rests the views may still be coming or going, and a window off screen shows no panel
    /// whatever the shell says.
    @Test func thePanelOnScreenIsComparedOnceItRestsAndIsSeen() async throws {
        let t = try Traced()
        t.root.overlay.show(.switcher, OverlayPanel(view: NSView(), title: "left", id: "left", width: 300))
        t.tracer.check(trigger: "firstResponder")
        #expect(t.kinds.isEmpty)
        t.tracer.check(trigger: "settle")
        #expect(t.kinds == [.panelLifecycleMismatch])
        // The shell says another one.
        t.shell.open(.jumpTo)
        t.tracer.check(trigger: "settle")
        #expect(t.kinds.count == 2)
        t.window.plantedVisible = false
        t.tracer.check(trigger: "settle")
        #expect(t.kinds.count == 2)
        await t.close()
    }

    @Test func escapeThatLeavesTheWindowNotKeyIsCaughtOnlyWhileTheAppIsActive() async throws {
        let t = try Traced()
        #expect(!t.window.isKeyWindow)
        t.tracer.noteEscape(before: .switcher, after: .none)
        t.tracer.check(trigger: "settle")
        #expect(t.kinds.isEmpty)
        t.tracer.appIsActive = { true }
        t.tracer.check(trigger: "settle")
        #expect(t.kinds.isEmpty, "nothing was closed since")
        t.tracer.noteEscape(before: .switcher, after: .none)
        t.tracer.check(trigger: "settle")
        #expect(t.kinds == [.keyWindowLost])
        await t.close()
    }

    @Test func checksAreOffWithoutValidation() async throws {
        let t = try Traced(validates: false)
        t.root.overlay.show(.switcher, OverlayPanel(view: NSView(), title: "left", id: "left", width: 300))
        t.tracer.check(trigger: "settle")
        t.tracer.noteBackdropClick()
        #expect(t.trace.failedChecks == 0)
        await t.close()
    }

    /// A check asked while AppKit moves the keyboard would see the view still in place: it runs after, and one
    /// still waiting when the tracer is taken away reports nothing.
    @Test func aCheckAskedWhileTheKeyboardMovesRunsAfterIt() async throws {
        let t = try Traced()
        let responder = t.plant()
        responder.plantedDetached = true
        #expect(t.kinds.isEmpty)
        try await waitUntil("the check") { !t.kinds.isEmpty }
        #expect(Set(t.kinds) == [.orphanedFirstResponder])
        responder.plantedDetached = false
        #expect(t.window.makeFirstResponder(nil))
        #expect(t.window.makeFirstResponder(responder))
        responder.plantedDetached = true
        let told = t.trace.failures.count
        t.tracer.uninstall()
        for _ in 0..<20 { await Task.yield() }
        #expect(t.trace.failures.count == told)
        await t.close()
    }
}
