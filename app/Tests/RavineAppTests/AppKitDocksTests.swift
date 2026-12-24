import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// The boundary dock, the secrets dock and the Settings window as AppKit has them: real views in a window
// far from every screen, over the fake engine, pressed as VoiceOver and the tools that drive the app do.

/// A view in a window nobody sees. It is laid out only when a test asks for it, so a test can press what
/// was drawn before the engine changed.
@MainActor private final class Stage<Content: NSView> {
    let window: NSWindow
    let view: Content

    init(_ view: Content, height: CGFloat = 1_600) {
        _ = NSApplication.shared
        self.view = view
        window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: DesignTokens.Layout.dockWidth, height: height), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = Pane()
        content.pin(view)
        window.contentView = content
        draw()
    }

    func draw() {
        window.contentView?.needsLayout = true
        window.layoutIfNeeded()
    }

    /// Draws until `done` holds, as the frames after a change do.
    func shows(_ what: String, _ done: () -> Bool) async throws {
        try await waitUntil(what, timeout: .seconds(3)) {
            self.draw()
            return done()
        }
    }

    /// Every view on screen, those of an open menu among them.
    var views: [NSView] {
        func all(_ view: NSView) -> [NSView] { view.isHidden ? [] : [view] + view.subviews.flatMap(all) }
        return window.contentView.map(all) ?? []
    }

    var ids: [String] { views.map { $0.accessibilityIdentifier() }.filter { !$0.isEmpty } }
    func view(_ id: String) -> NSView? { views.first { $0.accessibilityIdentifier() == id } }
    func all<V: NSView>(_ type: V.Type) -> [V] { views.compactMap { $0 as? V } }
    var menu: MenuSurface? { all(MenuSurface.self).first }

    func button(_ label: String, in place: NSView? = nil) -> Pressable? {
        all(Pressable.self).first { $0.accessibilityLabel() == label && (place.map($0.isDescendant(of:)) ?? true) }
    }

    /// Every button that has a title shows it: one made without a title shows none given to it later.
    func expectEveryTitleToShow() {
        for button in all(OpticalButton.self) where !button.title.isEmpty {
            #expect(all(OpticalLabel.self).contains { $0.isDescendant(of: button) && $0.text == button.title }, "\(button.title)")
        }
    }

    func press(_ id: String) throws {
        let control = try #require((view(id) as? Pressable) ?? button(id), "no \(id) among \(ids)")
        #expect(control.accessibilityPerformPress(), "\(id) takes no press")
        draw()
    }

    func reads(_ words: String) -> Bool {
        views.contains { view in
            (view as? NSTextField)?.stringValue.contains(words) == true || view.accessibilityLabel()?.contains(words) == true
        }
    }

    /// The changes under way that show as dashed rows, as VoiceOver reads them.
    var ghosts: [String] { all(DockGhost.self).compactMap { $0.accessibilityLabel() } }

    /// Types `text` in the field `id` through its editor, as the keyboard does.
    func type(_ text: String, in id: String) throws {
        let field = try #require(view(id) as? NSTextField, "no field \(id)")
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        draw()
    }

    func close() {
        window.contentView = nil
        window.close()
    }
}

@MainActor private func boundary(_ h: Harness, _ computer: UInt64, shell: ShellState = ShellState()) -> Stage<BoundaryDock> {
    Stage(BoundaryDock(store: h.store, shell: shell, computer: computer))
}

@MainActor private func secrets(
    _ h: Harness, shell: ShellState = ShellState(), host: DockHost = .overview, returns: Bool = false, root: Bool = false
) -> Stage<SecretsDock> {
    Stage(SecretsDock(store: h.store, shell: shell, host: host, returnsToBoundary: returns, isReadableByRoot: { root }))
}

extension Harness {
    /// Sends `actions` one after the other, and waits until the engine carried each out.
    fileprivate func done(_ actions: UserAction...) async throws {
        engine.autoFinish = true
        for action in actions {
            await store.submitAnswered(action)
            try await converge("\(action.kind)")
        }
        engine.autoFinish = false
    }

    fileprivate func addSecret(_ name: String, _ hosts: [String] = ["api.github.com"]) async throws -> UInt64 {
        try await done(.addSecret(name: name, allowedHosts: hosts, value: SecretBytes(copying: [1])))
        return try #require(store.projection?.secrets.first { $0.name == name }?.id)
    }
}

@Suite(.serialized) @MainActor struct AppKitDocksTests {
    // MARK: The source

    private static let docks = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/RavineAppUI/AppKit/Docks")

    @Test func noFileNeedsSwiftUIOrANativeMenu() throws {
        let files = try FileManager.default.contentsOfDirectory(at: Self.docks, includingPropertiesForKeys: nil)
        #expect(files.count == 8)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for word in ["import SwiftUI", "NSHostingView", "NSMenu(", "NSMenuItem", "NSPopUpButton", "NSComboBox", "popUpContextMenu"] {
                #expect(!source.contains(word), "\(file.lastPathComponent) has \(word)")
            }
        }
    }

    /// Every call that sends something names the history its view was drawn in, never the live one.
    @Test func everyCallNamesThePinnedHistory() throws {
        var calls = 0
        for file in try FileManager.default.contentsOfDirectory(at: Self.docks, includingPropertiesForKeys: nil) {
            let source = try String(contentsOf: file, encoding: .utf8)
            for call in ["store.submit(", "store.submitInOrder(", "store.submitAttach(", "previews.ask("] {
                for piece in source.components(separatedBy: call).dropFirst() {
                    calls += 1
                    var depth = 1
                    let whole = piece.prefix { character in
                        if character == "(" { depth += 1 } else if character == ")" { depth -= 1 }
                        return depth > 0
                    }
                    #expect(whole.contains("history: history"), "\(file.lastPathComponent): \(call)\(whole))")
                }
            }
        }
        #expect(calls >= 25, "only \(calls) calls were found")
    }

    // MARK: The boundary dock

    @Test func theBoundaryDockHasEveryIdentifier() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        try await h.done(
            .start(computer: c), .allowHost(computer: c, host: "api.example.com"), .grantService(computer: c, port: 1234, name: "lm-studio"))
        try h.engine.locked { try h.engine.reportListeners(c, [(3000, false), (5173, true)] + (6001...6007).map { ($0, false) }) }
        try await h.converge("listeners")
        try await h.done(.openPort(computer: c, guestPort: 3000, kind: .forward), .openPort(computer: c, guestPort: 0, kind: .preview))
        await h.store.loadExtensions()
        let digest = try #require(h.engine.extensionStore.digest("local-model"))
        try await h.done(.installExtension(computer: c, id: "local-model", shownDigest: digest))

        let s = boundary(h, c)
        defer { s.close() }
        try await s.shows("the preset's step") { s.view("service.preset.11434") != nil }
        try s.press("service.1234")
        let first = [
            "ravine.dock.boundary", "boundary.askUnlisted", "ravine.dock.boundary.port.3000", "ravine.dock.boundary.port.0",
            "ravine.dock.boundary.listener.5173", "ravine.dock.boundary.ports.grantField", "ravine.dock.boundary.service.port",
            "ravine.dock.boundary.service.name", "ravine.dock.boundary.service.add", "ravine.dock.boundary.extensions",
            "service.1234", "service.1234.menu", "service.1234.all", "service.1234.rules", "service.1234.addRule", "service.preset.11434",
        ]
        for id in first { #expect(s.ids.filter { $0 == id }.count == 1, "\(id)") }
        #expect(s.view("ravine.dock.boundary.listener.3000") == nil, "a port that is open is listed once")
        s.expectEveryTitleToShow()

        #expect(s.view("ravine.dock.boundary.listener.6007") == nil)
        try s.press("3 more")
        #expect(s.view("ravine.dock.boundary.listener.6007") != nil && s.button(DesignCopy.Ports.fewer) != nil)

        // The parts that show once something is asked for.
        try s.press("service.1234.all")
        for id in ["service.1234.warning", "service.1234.all.confirm"] { #expect(s.view(id) != nil, "\(id)") }
        try s.press("service.preset.11434")
        #expect(s.view("service.preset.11434.grant") != nil && s.view("service.preset.11434") == nil)
        try s.type("8080", in: "ravine.dock.boundary.service.port")
        try s.type("web", in: "ravine.dock.boundary.service.name")
        try s.press("ravine.dock.boundary.service.add")
        for id in ["ravine.dock.boundary.service.confirm", "ravine.dock.boundary.service.grant"] { #expect(s.view(id) != nil, "\(id)") }
        #expect(s.reads("Let dev-box reach port 8080 on this Mac (web)"))
        #expect(s.window.firstResponder === s.window, "the keyboard is not left in the form that closed")
        #expect(h.engine.runningOps.isEmpty, "nothing is sent before it is confirmed")
        await h.stop()
    }

    @Test func theModeAskedIsAGhostUntilItIsInForce() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .closed)
        let s = boundary(h, c)
        defer { s.close() }
        let modes = try #require(s.all(OpticalSegments<NetworkMode>.self).first), knob = try #require(s.all(GhostKnob.self).first)
        #expect(modes.active == .closed && modes.pending == nil && knob.ghost.isHidden)
        #expect(s.view("boundary.askUnlisted") == nil, "only a limited computer asks")

        try s.press("open")
        try await h.eventually("sent") { h.engine.runningOps.count == 1 }
        try await s.shows("the dashed knob") { modes.pending == .open }
        #expect(modes.active == .closed, "the knob stays where the engine says")
        #expect(!knob.ghost.isHidden && knob.ghost.style == .ghost && knob.ghost.frame.minX > knob.solid.frame.minX)
        #expect(modes.segments[2].accessibilityValueDescription() == DesignCopy.Progress.mode)

        h.engine.finishAll()
        try await h.converge("open")
        try await s.shows("the mode in force") { modes.active == .open && modes.pending == nil }
        #expect(knob.ghost.isHidden)
        await h.stop()
    }

    @Test func everySwitchThatWasPressedIsAGhostUntilItIsDone() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        try await h.done(.allowHost(computer: c, host: "api.example.com"))
        let s = boundary(h, c)
        defer { s.close() }
        let read = try #require(s.button("Read traffic for api.example.com") as? OpticalSwitch)
        let ask = try #require(s.view("boundary.askUnlisted") as? OpticalSwitch)
        h.engine.locked { h.engine.holdActions = true }
        #expect(ask.accessibilityPerformPress())
        try await s.shows("asking under way") { ask.pending == true }
        #expect(!ask.isOn && !ask.accessibilityPerformPress(), "it takes no second press")
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        try await h.eventually("asked") { !h.engine.runningOps.isEmpty || h.store.actions.isEmpty }
        h.engine.finishAll()
        try await s.shows("asking") { ask.isOn && ask.pending == nil }

        #expect(read.accessibilityPerformPress())
        try await s.shows("reading under way") { read.pending == true }
        #expect(!read.isOn)
        try await h.eventually("sent") { !h.engine.runningOps.isEmpty }
        h.engine.finishAll()
        try await s.shows("reading") { read.isOn && read.pending == nil }
        await h.stop()
    }

    @Test func hostsBeingAllowedAndRevokedAreDashedRows() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        let s = boundary(h, c)
        defer { s.close() }
        #expect(s.reads(DesignCopy.Hosts.emptyLimited))
        let field = try #require(s.all(OpticalField.self).first { $0.placeholder == "host.example.com" })
        field.input.setAccessibilityIdentifier("the host field")
        try s.type("api.example.com", in: "the host field")
        try s.press(DesignCopy.Hosts.allowHost)
        try await h.eventually("sent") { h.engine.runningOps.count == 1 }
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.allow), api.example.com"] }
        #expect(field.text == "api.example.com", "the field keeps its text until the host is listed")
        #expect(!s.reads(DesignCopy.Hosts.emptyLimited))
        h.engine.finishAll()
        try await h.converge("allowed")
        try await s.shows("the row") { s.button("Revoke api.example.com") != nil && s.ghosts.isEmpty && field.text.isEmpty }

        // A revoke leaves the engine's list at the call, and shows until the helper confirms it.
        try s.press("Revoke api.example.com")
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.revoke), api.example.com"] }
        h.engine.finishAll()
        try await s.shows("nothing") { s.ghosts.isEmpty && s.reads(DesignCopy.Hosts.emptyLimited) }
        await h.stop()
    }

    /// A narrowing asked with the command, whose host the engine does not tell.
    @Test func aChangeAskedElsewhereIsAGhostToo() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .open)
        try await h.done(.allowHost(computer: c, host: "a.example"))
        let command = try h.engine.connect()
        let s = boundary(h, c)
        defer { s.close() }
        _ = try command.networkRevokeHost(computer: c, host: "a.example")
        _ = try command.networkSetMode(computer: c, mode: .closed)
        try await h.converge("called")
        let modes = try #require(s.all(OpticalSegments<NetworkMode>.self).first)
        try await s.shows("both") { s.ghosts == [DesignCopy.Progress.revoke] && modes.pending == .closed && modes.active == .closed }
        h.engine.finishAll()
        try await h.converge("done")
        try await s.shows("neither") { s.ghosts.isEmpty && modes.pending == nil }
        command.close()
        await h.stop()
    }

    @Test func aSignInHostIsReadOnlyOnceItsWarningIsConfirmed() async throws {
        let host = try #require(SubscriptionSignIn.hosts.first)
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        try await h.done(.allowHost(computer: c, host: host))
        let s = boundary(h, c)
        defer { s.close() }
        let calls = h.engine.locked { h.engine.clientCalls }
        for way in [DesignCopy.Presets.keepUnread, DesignCopy.Presets.readAnyway] {
            #expect(!s.reads(DesignCopy.Presets.signInWarning))
            try s.press("Read traffic for \(host)")
            #expect(s.reads(DesignCopy.Presets.signInWarning) && h.engine.locked { h.engine.clientCalls } == calls)
            try s.press(way)
        }
        try await h.eventually("sent") { h.engine.locked { h.engine.clientCalls } == calls + 1 }
        await h.stop()
    }

    @Test func aPresetFillsAFormAndSendsNothingUntilItIsAdded() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        await h.store.loadExtensions()
        let s = boundary(h, c)
        defer { s.close() }
        let calls = h.engine.locked { h.engine.clientCalls }
        try s.press(DesignCopy.Presets.pick)
        #expect(s.menu?.window === s.window, "the menu is drawn in the window")
        try s.press("preset.github")
        #expect(s.menu == nil && s.button(DesignCopy.Presets.addHosts) != nil)
        #expect(h.engine.locked { h.engine.clientCalls } == calls)
        let host = try #require(ExtensionPresets.hostOptions(h.store.extensionList.value).first { $0.id == "github" }?.hosts.first)
        h.engine.autoFinish = true
        try s.press(DesignCopy.Presets.addHosts)
        try await s.shows("its hosts") { s.button("Revoke \(host)") != nil && s.button(DesignCopy.Presets.addHosts) == nil }
        await h.stop()
    }

    @Test func aServiceIsRevokedFromAMenuDrawnInTheWindow() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .closed)
        try await h.done(.grantService(computer: c, port: 11434, name: "ollama"))
        let s = boundary(h, c)
        defer { s.close() }
        try s.press("service.11434.menu")
        let menu = try #require(s.menu)
        #expect(menu.window === s.window && s.window.firstResponder === menu)
        #expect(menu.items.map(\.title) == [DesignCopy.Hosts.serviceRevoke])
        #expect(s.views.allSatisfy { $0.menu == nil && !($0 is NSPopUpButton) })
        #expect(h.engine.runningOps.isEmpty)
        menu.close()
        // The service goes while a rule of it is typed.
        try s.press("service.11434")
        let method = try #require(s.all(OpticalField.self).first { $0.placeholder.hasSuffix("GET") })
        method.focus()
        #expect(method.isEditing)
        try s.press("service.11434.menu")
        try s.press("service.11434.revoke")
        #expect(s.menu == nil)
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.revokeService), 127.0.0.1:11434"] }
        #expect(s.view("service.11434") == nil)
        let holder = s.window.firstResponder as? NSView
        #expect(holder == nil || holder?.window === s.window, "the keyboard is not left in the form that went")
        h.engine.finishAll()
        try await s.shows("nothing") { s.ghosts.isEmpty }
        await h.stop()
    }

    @Test func aServiceTakesRulesAndAllCallsOnlyOnceConfirmed() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .closed)
        try await h.done(.grantService(computer: c, port: 11434, name: "ollama"))
        h.engine.autoFinish = true
        let s = boundary(h, c)
        defer { s.close() }
        try s.press("service.11434")
        #expect(s.reads(DesignCopy.Hosts.serviceNoRules))
        try s.press("service.11434.addRule")
        #expect(s.reads("Refused: name a method"), "a rule that names nothing is refused in words")

        let method = try #require(s.all(OpticalField.self).first { $0.placeholder.hasSuffix("GET") })
        method.input.setAccessibilityIdentifier("the method")
        try s.type("GET", in: "the method")
        try s.press("Action")
        #expect(s.menu?.items.map(\.id) == ["rule.allow", "rule.hold", "rule.deny"])
        try s.press("rule.hold")
        try s.press("service.11434.addRule")
        try await s.shows("the rule") { s.button("Remove rule GET") != nil && s.reads("HOLD") && method.text.isEmpty }

        try s.press("service.11434.all")
        #expect(h.store.projection?.rules.count == 1, "nothing is sent before it is confirmed")
        try s.press("service.11434.all.confirm")
        let all = try #require(s.view("service.11434.all") as? DockChoice)
        let only = try #require(s.view("service.11434.rules") as? DockChoice)
        // The rule is in the engine's state before the answer to it comes, and until then the choice is busy.
        try await s.shows("all calls") { all.isOn && s.view("service.11434.addRule") == nil && only.takesPresses }
        try s.press("service.11434.rules")
        try await s.shows("only its rules") { !all.isOn && s.view("service.11434.addRule") != nil }
        #expect(h.store.projection?.rules.count == 1)
        await h.stop()
    }

    @Test func portsOpenAndCloseAsGhosts() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .open)
        try await h.done(.start(computer: c))
        try h.engine.locked { try h.engine.reportListeners(c, [(3000, false)]) }
        try await h.converge("listening")
        let s = boundary(h, c)
        defer { s.close() }
        let line = try #require(s.view("ravine.dock.boundary.listener.3000"))
        #expect(s.button(DesignCopy.Ports.open, in: line)?.accessibilityPerformPress() == true)
        try await h.eventually("sent") { !h.engine.runningOps.isEmpty }
        try await s.shows("it opening") {
            s.ghosts == ["\(DesignCopy.Progress.openPort), 3000"]
                || s.view("ravine.dock.boundary.port.3000") != nil && s.reads(DesignCopy.Progress.openPort)
        }
        h.engine.finishAll()
        try await h.converge("open")
        try await s.shows("the address") { s.reads("3000.c\(c).localhost") && s.button("Close port 3000")?.takesPresses == true }

        try s.type("80", in: "ravine.dock.boundary.ports.grantField")
        try s.press(DesignCopy.Ports.preGrant)
        #expect(s.reads(DesignCopy.Ports.refused))
        try s.type("5170-5180", in: "ravine.dock.boundary.ports.grantField")
        #expect(!s.reads(DesignCopy.Ports.refused))
        // The engine has a pre-grant as soon as it answers, so its answer is held back.
        h.engine.locked { h.engine.holdActions = true }
        try s.press(DesignCopy.Ports.preGrant)
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.grantPorts), 5170–5180"] }
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        try await s.shows("the pre-grant") { s.button("Remove pre-grant 5170–5180") != nil && s.ghosts.isEmpty }
        await h.stop()
    }

    /// A port of a server's computer is open on that server: it offers nothing of this Mac.
    @Test func aPortOfAServerOffersNothingOfThisMac() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .open)
        try await h.done(.start(computer: c))
        try h.engine.locked { try h.engine.reportListeners(c, [(3000, false)]) }
        try await h.converge("listening")
        try await h.done(.openPort(computer: c, guestPort: 3000, kind: .forward))
        h.store.host = .remote("studio")
        let s = boundary(h, c)
        defer { s.close() }
        #expect(s.reads("Open on studio") && s.button("Close port 3000") != nil)
        for offer in [DesignCopy.Ports.copy, DesignCopy.Ports.browser, DesignCopy.Ports.preview] { #expect(s.button("\(offer) 3000") == nil) }
        #expect(s.reads("Services on studio") || s.reads("SERVICES ON STUDIO"))
        await h.stop()
    }

    @Test func theHostPickedInTheNetworkLensIsLitAndScrolledTo() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        h.engine.autoFinish = true
        for index in 10..<50 { await h.store.submitAnswered(.allowHost(computer: c, host: "h\(index).example")) }
        try await h.converge("allowed")
        let shell = ShellState(), s = Stage(BoundaryDock(store: h.store, shell: shell, computer: c), height: 400)
        defer { s.close() }
        let last = try #require(s.button("Revoke h49.example"))
        /// `visibleRect` is not cut to the view itself.
        func isSeen() -> Bool { last.visibleRect.intersects(last.bounds) }
        #expect(!isSeen())
        shell.openBoundary(for: c, highlightingHost: "h49.example:443")
        try await s.shows("the row") { isSeen() }
        #expect(s.all(DockRow.self).filter(\.isLit).count == 1)

        // What macOS does when a mouse is plugged in, or scroll bars are always shown.
        let scroll = try #require(s.all(OpticalScroll.self).first)
        scroll.scrollerStyle = .legacy
        s.draw()
        #expect(scroll.contentView.frame.width == DesignTokens.Layout.dockWidth && s.view.frame.width == DesignTokens.Layout.dockWidth)
        await h.stop()
    }

    // MARK: Pinned history

    /// A rebuilt engine numbers its computers and secrets from 1 again. What a dock drew before is never
    /// carried out on what has the same number after.
    @Test func whatWasDrawnBeforeARebuildSendsNothingAfterIt() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        _ = try await h.setUpComputer("other", mode: .limited)
        let github = try await h.addSecret("github"), _ = try await h.addSecret("stripe", ["api.stripe.com"])
        try await h.done(
            .allowHost(computer: c, host: "api.example.com"), .attachSecret(secret: github, computer: c, envVar: "GITHUB_TOKEN"),
            .grantService(computer: c, port: 11434, name: "ollama"), .grantPorts(computer: c, first: 5170, last: 5180))
        h.engine.locked { h.engine.hostsDenied = ["evil.example"] }
        await h.store.loadHosts(computer: c)

        let s = boundary(h, c), t = secrets(h)
        defer { s.close(); t.close() }
        try await s.shows("the refused host") { s.button("Allow") != nil }
        try s.press("service.11434")
        // One of each kind of thing the docks send, as it was drawn.
        var presses: [String: @MainActor () -> Void] = [:]
        func keep(_ name: String, _ control: Pressable?) throws {
            presses[name] = try #require(control, "\(name)").onPress
        }
        let modes = try #require(s.all(OpticalSegments<NetworkMode>.self).first), select = try #require(modes.onSelect)
        presses["mode"] = { select(.open) }
        try keep("ask", s.view("boundary.askUnlisted") as? Pressable)
        try keep("read", s.button("Read traffic for api.example.com"))
        try keep("revoke", s.button("Revoke api.example.com"))
        try keep("allow", s.button("Allow"))
        try keep("pre-grant", s.button("Remove pre-grant 5170–5180"))
        try keep("detach", s.button("Detach"))
        try keep("detach in secrets", t.button("Detach"))
        try s.press("service.11434.menu")
        presses["service"] = try #require(s.menu?.items.first?.onPick)
        try t.press("Delete github")
        try keep("delete", t.button("Delete"))
        try s.type("STRIPE_KEY", in: try field(s, "ENV_VAR"))
        s.menu?.close()
        try s.press("Secret")
        let stripe = try #require(s.menu?.items.first)
        try s.press(stripe.id)
        try s.type("STRIPE_KEY", in: "field.ENV_VAR")
        try keep("attach", s.button("Attach"))

        h.engine.rebuild()
        try await h.converge("another history")
        let calls = h.engine.locked { h.engine.clientCalls }
        for (name, press) in presses {
            press()
            #expect(h.store.actions.isEmpty, "\(name) was sent")
        }
        #expect(h.engine.locked { h.engine.clientCalls } == calls, "a call of the history before reached the engine")
        #expect(presses.count == 11 && h.engine.crossHistoryCalls == 0)

        // Drawn again, the same button is of the history shown.
        s.draw()
        try s.press("Revoke api.example.com")
        try await h.eventually("sent") { h.engine.locked { h.engine.clientCalls } == calls + 1 }
        await h.stop()
    }

    /// Gives the field of `placeholder` an identifier, for it has none of its own.
    private func field<V: NSView>(_ stage: Stage<V>, _ placeholder: String) throws -> String {
        let field = try #require(stage.all(OpticalField.self).first { $0.placeholder == placeholder }, "\(placeholder)")
        field.input.setAccessibilityIdentifier("field.\(placeholder)")
        return "field.\(placeholder)"
    }

    // MARK: The secrets dock

    @Test func theSecretsDockHasEveryIdentifier() async throws {
        let h = Harness()
        try await h.start()
        let s = secrets(h, root: true)
        defer { s.close() }
        let form = ["nameField", "valueField", "hostsField", "cancelAdd", "submitAdd"].map { "ravine.panel.secrets.\($0)" }
        for id in ["ravine.dock.secrets", "ravine.dock.secrets.rootDisclosure", "ravine.panel.secrets.add", "ravine.panel.secrets.close"] {
            #expect(s.ids.filter { $0 == id }.count == 1, "\(id)")
        }
        #expect(form.allSatisfy { s.view($0) == nil } && s.reads("No secrets yet."))
        try s.press("ravine.panel.secrets.add")
        for id in form { #expect(s.ids.filter { $0 == id }.count == 1, "\(id)") }
        #expect(s.view("ravine.panel.secrets.valueField") is NSSecureTextField)
        #expect((s.window.firstResponder as? NSTextView)?.delegate === s.view("ravine.panel.secrets.nameField"), "the name takes the keyboard")
        let list = try #require(s.all(OpticalScroll.self).first), name = try #require(s.view("ravine.panel.secrets.nameField"))
        #expect(!name.isDescendant(of: list), "the form does not scroll with the list")
        try s.press("ravine.panel.secrets.cancelAdd")
        #expect(form.allSatisfy { s.view($0) == nil } && s.window.firstResponder === s.window)

        let own = secrets(h)
        defer { own.close() }
        #expect(own.view("ravine.dock.secrets.rootDisclosure") == nil, "root of this Mac is its owner")
        await h.stop()
    }

    @Test func aSecretBeingAddedIsAGhostAndItsFormClosesOnceItIsThere() async throws {
        let h = Harness()
        try await h.start()
        let s = secrets(h)
        defer { s.close() }
        try s.press("ravine.panel.secrets.add")
        let submit = try #require(s.view("ravine.panel.secrets.submitAdd") as? OpticalButton)
        let value = try #require(s.view("ravine.panel.secrets.valueField") as? SecretField)
        #expect(!submit.takesPresses)
        try s.type("github", in: "ravine.panel.secrets.nameField")
        try s.type("api.github.com, uploads.github.com ", in: "ravine.panel.secrets.hostsField")
        #expect(s.all(DockPills.self).first?.hosts == ["api.github.com", "uploads.github.com"])
        #expect(!submit.takesPresses, "it has no value yet")
        try s.type("example-value", in: "ravine.panel.secrets.valueField")
        #expect(submit.takesPresses)

        h.engine.locked { h.engine.holdActions = true }
        try s.press("ravine.panel.secrets.submitAdd")
        #expect(value.isEmpty && value.stringValue.isEmpty, "the value leaves its field as it is sent")
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.addSecret), github"] && submit.isBusy }
        #expect(h.store.projection?.secrets.isEmpty == true && !s.reads("No secrets yet."))
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        try await s.shows("the secret") {
            s.button("Delete github") != nil && s.ghosts.isEmpty && s.view("ravine.panel.secrets.nameField") == nil
        }
        #expect(h.engine.secretValuesReceived == ["example-value"])
        #expect(h.store.projection?.secrets.first?.hosts == ["api.github.com", "uploads.github.com"])
        await h.stop()
    }

    @Test func aFormOfTheHistoryBeforeSendsNothingAndIsWiped() async throws {
        let h = Harness()
        try await h.start()
        let s = secrets(h)
        defer { s.close() }
        try s.press("ravine.panel.secrets.add")
        try s.type("github", in: "ravine.panel.secrets.nameField")
        try s.type("api.github.com ", in: "ravine.panel.secrets.hostsField")
        try s.type("example-value", in: "ravine.panel.secrets.valueField")
        let submit = try #require((s.view("ravine.panel.secrets.submitAdd") as? Pressable)?.onPress)
        let value = try #require(s.view("ravine.panel.secrets.valueField") as? SecretField)
        h.engine.rebuild()
        try await h.converge("another history")
        let calls = h.engine.locked { h.engine.clientCalls }
        submit()
        #expect(h.engine.locked { h.engine.clientCalls } == calls && h.engine.secretValuesReceived.isEmpty)
        s.draw()
        #expect(s.view("ravine.panel.secrets.nameField") == nil && value.isEmpty, "the form of another history closes, wiped")
        await h.stop()
    }

    @Test func aTemplateFillsTheNameAndTheHostsAndNoValue() async throws {
        let h = Harness()
        try await h.start()
        await h.store.loadExtensions()
        let s = secrets(h)
        defer { s.close() }
        try s.press("ravine.panel.secrets.add")
        try s.press(DesignCopy.Presets.pick)
        try s.press("preset.anthropic/anthropic-api-key")
        let name = try #require(s.view("ravine.panel.secrets.nameField") as? NSTextField)
        let value = try #require(s.view("ravine.panel.secrets.valueField") as? SecretField)
        #expect(name.stringValue == "anthropic-api-key" && value.isEmpty)
        #expect(s.all(DockPills.self).first?.hosts.isEmpty == false && s.reads("ANTHROPIC_API_KEY"))
        try s.type("mine", in: "ravine.panel.secrets.nameField")
        #expect(!s.reads("ANTHROPIC_API_KEY"), "a name edited away is no longer the template's")
        await h.stop()
    }

    @Test func aDeleteIsConfirmedByCommandReturnAndIsAGhostUntilDone() async throws {
        let h = Harness()
        try await h.start()
        _ = try await h.addSecret("github")
        let shell = ShellState(), s = secrets(h, shell: shell)
        defer { s.close() }
        func commandReturn(repeats: Bool = false) throws -> Bool {
            s.window.performKeyEquivalent(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: s.window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: repeats, keyCode: 36)))
        }
        #expect(try !commandReturn(), "there is nothing to confirm")
        try s.press("Delete github")
        #expect(s.reads("Delete secret github?"))
        #expect(try !commandReturn(repeats: true), "a key held down confirms nothing")
        // Under a panel, a question or a menu the key is not the dock's.
        shell.open(.jumpTo)
        #expect(try !commandReturn())
        shell.close()
        shell.askConfirmation(DestructiveConfirmation(kind: .stop, computer: 1, history: h.store.projection?.history))
        #expect(try !commandReturn())
        shell.cancelConfirmation()
        let menu = try #require(MenuSurface.open([.init(id: "one", title: "One")], from: s.view, label: "Menu"))
        _ = try commandReturn()
        menu.close()
        #expect(h.store.actions.isEmpty, "a secret was deleted behind what lay over it")
        #expect(try commandReturn())
        try await s.shows("the dashed row") { s.ghosts == ["\(DesignCopy.Progress.deleteSecret), github"] }
        h.engine.finishAll()
        try await s.shows("nothing") { s.ghosts.isEmpty && s.reads("No secrets yet.") }
        await h.stop()
    }

    @Test func escapeClosesTheFormThenTheDock() async throws {
        let h = Harness()
        try await h.start()
        _ = try await h.addSecret("github")
        let shell = ShellState()
        shell.openDock(.secrets(returnToBoundary: false), for: .overview)
        let s = secrets(h, shell: shell)
        defer { s.close() }
        // As Escape typed in each of its fields comes: the form closes, and the value typed is gone.
        for id in ["valueField", "nameField", "hostsField"] {
            try s.press("ravine.panel.secrets.add")
            try s.type("example-value", in: "ravine.panel.secrets.valueField")
            let value = try #require(s.view("ravine.panel.secrets.valueField") as? SecretField)
            #expect(!value.isEmpty)
            let field = try #require(s.view("ravine.panel.secrets.\(id)") as? NSTextField, "no \(id) among \(s.ids)")
            #expect(s.window.makeFirstResponder(field))
            (field.currentEditor() as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            s.draw()
            #expect(s.view("ravine.panel.secrets.valueField") == nil && value.isEmpty && shell.dock(for: .overview) != nil, "\(id)")
        }
        try s.press("Delete github")
        shell.unwindEscape(in: h.store)
        s.draw()
        #expect(!s.reads("Delete secret github?") && shell.dock(for: .overview) != nil)
        shell.unwindEscape(in: h.store)
        #expect(shell.dock(for: .overview) == nil)
        s.view.removeFromSuperview()
        #expect(shell.inlineDockEscape == nil, "a dock that left answers no key")
        await h.stop()
    }

    @Test func aSecretIsAttachedWithWhatWasTickedAndDetached() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        _ = try await h.addSecret("github")
        let shell = ShellState(), s = secrets(h, shell: shell, host: .computer(c), returns: true)
        defer { s.close() }
        #expect((s.button("Back to dev-box Boundary") as? OpticalButton)?.title == "dev-box")
        s.expectEveryTitleToShow()
        let attach = try #require(s.button("Attach"))
        #expect(!attach.takesPresses)
        try s.press("Attach to computer")
        try s.press("attach.\(c)")
        #expect(!attach.takesPresses, "it has no variable yet")
        try s.type("GITHUB_TOKEN", in: try field(s, "GITHUB_KEY"))
        let boxes = s.all(OpticalCheck.self)
        #expect(boxes.map(\.isOn) == [false, false], "nothing is ticked for the person")
        #expect(boxes[0].accessibilityPerformPress())
        s.draw()
        h.engine.autoFinish = true
        try s.press("Attach")
        // The attachment is in the engine's state before the answer to it comes, and until then its line is busy.
        try await s.shows("the attachment") { s.button("Detach")?.takesPresses == true && s.reads("GITHUB_TOKEN") }
        let row = try #require(h.store.projection?.computer(c))
        #expect(row.hosts == ["api.github.com"] && row.readHosts.isEmpty, "only what was ticked is turned on")

        h.engine.autoFinish = false
        try s.press("Detach")
        try await s.shows("the dashed row") { s.ghosts.contains { $0.hasPrefix(DesignCopy.Progress.detach) } }
        h.engine.finishAll()
        try await s.shows("nothing") { s.button("Detach") == nil && s.ghosts.isEmpty }
        await h.stop()
    }

    @Test func aDockThatClosedIsLetGo() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("dev-box", mode: .limited)
        _ = try await h.addSecret("github")
        try await h.done(.allowHost(computer: c, host: "api.example.com"), .grantService(computer: c, port: 11434, name: "ollama"))
        final class Gone { weak var dock: NSView? }
        let gone = [Gone(), Gone()]
        func open() throws {
            let s = boundary(h, c), t = secrets(h)
            (gone[0].dock, gone[1].dock) = (s.view, t.view)
            try s.press("service.11434")
            try s.press("service.11434.all")
            try t.press("ravine.panel.secrets.add")
            try t.press("Delete github")
            s.close()
            t.close()
            s.view.removeFromSuperview()
            t.view.removeFromSuperview()
        }
        try open()
        try await waitUntil("both are let go", timeout: .seconds(3)) { gone.allSatisfy { $0.dock == nil } }
        await h.stop()
    }

    // MARK: Settings

    @Test func theSettingsWindowWritesEachChoiceAndDropsItsContentWhenItCloses() async throws {
        let name = "docks-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var applied: [AppearanceChoice] = []
        let controller = SettingsWindow(defaults: defaults) { applied.append($0) }
        let window = controller.fill()
        func views(_ view: NSView? = window.contentView) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(views) } ?? [] }
        func control(_ id: String) -> Pressable? { views().first { $0.accessibilityIdentifier() == id } as? Pressable }
        func isOn(_ id: String) -> Bool { control(id)?.accessibilityValue() as? Int == 1 }
        window.layoutIfNeeded()
        #expect(window.contentView?.accessibilityIdentifier() == "ravine.settings" && window.contentView?.frame.width == 440)
        #expect(isOn("ravine.settings.quitBehavior.ask") && isOn("ravine.settings.appearance.system"))

        for behavior in QuitBehavior.allCases {
            #expect(control("ravine.settings.quitBehavior.\(behavior.rawValue)")?.accessibilityPerformPress() == true)
            #expect(QuitBehavior.load(from: defaults) == behavior)
            try await waitUntil("\(behavior)", timeout: .seconds(3)) {
                window.layoutIfNeeded()
                return QuitBehavior.allCases.allSatisfy { isOn("ravine.settings.quitBehavior.\($0.rawValue)") == ($0 == behavior) }
            }
        }
        #expect(control("ravine.settings.appearance.dark")?.accessibilityPerformPress() == true)
        #expect(applied == [.dark] && defaults.string(forKey: AppearanceChoice.storageKey) == "dark")
        // Changed elsewhere, as the menu bar does.
        defaults.set("light", forKey: AppearanceChoice.storageKey)
        try await waitUntil("light", timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return isOn("ravine.settings.appearance.light") && !isOn("ravine.settings.appearance.dark")
        }

        weak let content = window.contentView
        window.close()
        #expect(control("ravine.settings.quitBehavior.ask") == nil)
        try await waitUntil("the content is let go", timeout: .seconds(3)) { content == nil }
        #expect(controller.fill() === window && control("ravine.settings.quitBehavior.ask") != nil)
        window.close()
    }

    @Test func stoppingBeforeQuittingSaysHowFarItIsAndOffersTheWaysOut() async throws {
        var pressed: [String] = []
        let model = QuitProgressModel()
        let s = Stage(QuitStopPane(model, onCancel: { pressed.append("cancel") }, onKeepRunning: { pressed.append("keep") }), height: 120)
        defer { s.close() }
        #expect(s.reads("Stopping computers…") && s.all(Spinner.self).count == 1)
        model.status = "Stopping dev-box…"
        try await s.shows("the status") { s.reads("Stopping dev-box…") }
        try s.press("Cancel")
        try s.press("Quit and Keep Running")
        #expect(pressed == ["cancel", "keep"])
    }
}
