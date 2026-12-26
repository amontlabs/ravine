import AppKit
import Carbon.HIToolbox
import RavineAppCore

// What `AppTracer` sees of the window: clicks and keys as the app receives them, where each click lands,
// what has the keyboard, and the whole state on `SIGUSR1`. It reads the views themselves, and only
// observes: every event goes on untouched. With tracing off, `install` returns before it adds anything.
//
// What is typed never reaches the trace. A key is named by its code, and only when it moves or edits.
// While a secret's field has the keyboard, only Escape, Return and Tab are named, without modifiers or
// repeats; any other key leaves one marker for the whole time, no modifier alone is recorded, and nothing
// inside the field is described: its editor is as wide as what is typed.

@MainActor
final class AppKitTracer {
    static var shared = AppKitTracer()

    /// Longer than a panel takes to come or go.
    static let settleDelay: Duration = .milliseconds(350)
    /// The most views a dump lists.
    static let dumpedViews = 80

    private(set) var tracer: AppTracer?
    private weak var window: NSWindow?
    private weak var root: RootView?
    private var model: ShellModel?
    private var monitor: Any?
    private var signal: (source: DispatchSourceSignal, before: sigaction)?
    private var lastSignalDump: ContinuousClock.Instant?
    private var tokens: [NSObjectProtocol] = []
    private var responder: NSKeyValueObservation?
    private var settle: Task<Void, Never>?
    private var settleGeneration: UInt64 = 0
    private var closedByEscape = false
    private var saidSecretInput = false
    /// The secret's field that says it has the keyboard, before AppKit says it of the window.
    private weak var secretField: NSView?

    /// What the checks ask of the system.
    var appIsActive: () -> Bool = { NSApp?.isActive ?? false }
    var windowIsShown: (NSWindow) -> Bool = { $0.isVisible }
    var secureInputIsOn: () -> Bool = { IsSecureEventInputEnabled() }

    // MARK: Install

    /// Starts to observe the app's events, and to answer `SIGUSR1` unless the process has another use for
    /// it, when `tracer` is on.
    func install(tracer: AppTracer = .shared, answersSignal: Bool = true) {
        guard tracer.isEnabled, self.tracer == nil else { return }
        self.tracer = tracer
        tracer.registerStateDumper(name: "window") { [weak self] in self?.windowState() }
        tracer.registerStateDumper(name: "shell") { [weak self] in self?.shellState() }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown, .flagsChanged]
        ) { [weak self] event in
            self?.observe(event)
            return event
        }
        if answersSignal { answerSignal() }
    }

    /// Takes away everything `install` added. While the app quits, `SIGUSR1` stays ignored: a late one
    /// must not end it before it has finished.
    func uninstall(restoreSignal: Bool = true) {
        detach()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        signal?.source.cancel()
        if restoreSignal, var before = signal?.before { sigaction(SIGUSR1, &before, nil) }
        signal = nil
        lastSignalDump = nil
        for name in ["window", "shell"] { tracer?.unregisterStateDumper(name: name) }
        tracer = nil
    }

    var isInstalled: Bool { tracer != nil }

    /// Ignores the signal, whose own action ends the process; the source hears it all the same.
    private func answerSignal() {
        var ignore = sigaction(), before = sigaction()
        ignore.__sigaction_u.__sa_handler = SIG_IGN
        guard sigaction(SIGUSR1, &ignore, &before) == 0 else { return }
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.dumpOnSignal() } }
        source.resume()
        signal = (source, before)
    }

    /// At most once a second, so that a flood of signals does not spend the trace's bytes.
    func dumpOnSignal() {
        let now = ContinuousClock.now
        if let lastSignalDump, now - lastSignalDump < .seconds(1) { return }
        lastSignalDump = now
        tracer?.dumpSnapshot(reason: "sigusr1")
        tracer?.flush()
    }

    /// Follows the window and what it holds until it closes.
    func attach(window: NSWindow, root: RootView, model: ShellModel) {
        guard tracer != nil else { return }
        detach()
        (self.window, self.root, self.model) = (window, root, model)
        let names: [(Notification.Name, String)] = [
            (NSWindow.didBecomeKeyNotification, "focus.windowDidBecomeKey"),
            (NSWindow.didResignKeyNotification, "focus.windowDidResignKey"),
            (NSWindow.didBecomeMainNotification, "focus.windowDidBecomeMain"),
            (NSWindow.willEnterFullScreenNotification, "focus.windowWillEnterFullScreen"),
            (NSWindow.didExitFullScreenNotification, "focus.windowDidExitFullScreen"),
        ]
        tokens = names.map { name, event in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.record(.focus, event, self?.windowFields ?? [:]) }
            }
        }
        responder = window.observe(\.firstResponder) { [weak self] _, _ in MainActor.assumeIsolated { self?.keyboardMoved() } }
        record(.focus, "focus.windowAttached", windowFields)
    }

    func detach() {
        if window != nil { record(.focus, "focus.windowDetached", windowFields) }
        settle?.cancel()
        settleGeneration &+= 1
        for token in tokens { NotificationCenter.default.removeObserver(token) }
        tokens = []
        responder?.invalidate()
        responder = nil
        (window, root, model) = (nil, nil, nil)
        closedByEscape = false
    }

    private func record(_ category: TraceCategory, _ name: String, _ fields: @autoclosure () -> [String: String] = [:]) {
        tracer?.record(category: category, name: name, fields: fields())
    }

    // MARK: What the window tells

    func noteOverlayChange(from before: ShellOverlay, to after: ShellOverlay) {
        record(.panel, "shell.overlay", ["before": before.traceName, "after": after.traceName])
        checkOnceSettled()
    }

    func noteDockChange() {
        record(.panel, "dock.change", ["shown": shownDock, "wanted": wantedDock])
        checkOnceSettled()
    }

    func noteEscape(before: ShellOverlay, after: ShellOverlay) {
        record(.panel, "panel.escape", ["before": before.traceName, "after": after.traceName])
        closedByEscape = true
        checkOnceSettled()
    }

    /// Before the panel closes, so the backdrop must be the one of a panel that is open.
    func noteBackdropClick() {
        record(.panel, "panel.backdropTap", ["open": model?.shell.overlay.traceName ?? "none"])
        tracer?.assert(
            model?.shell.overlay != ShellOverlay.none, kind: .staleOverlayHit, "a click landed on a backdrop with no panel open")
    }

    private func keyboardMoved() {
        // A field that was disabled or taken away may never say that it lost the keyboard.
        if secretField?.window === window, !Self.isSecret(window?.firstResponder) { secretField = nil }
        syncSecret()
        record(.focus, "focus.firstResponder", [
            "firstResponder": Self.describe(window?.firstResponder), "secretFieldActive": String(tracer?.isSecretFieldActive ?? false),
        ])
        // Not inside AppKit's own change of the responder.
        Task { [weak self] in self?.check(trigger: "firstResponder") }
    }

    /// A secret's field took or lost the keyboard, also in a window that is not followed.
    func noteSecret(_ field: NSView, hasKeyboard: Bool) {
        // One field takes the keyboard before the other has said that it lost it.
        if hasKeyboard { secretField = field } else if secretField === field { secretField = nil }
        syncSecret()
    }

    /// The one place that says whether what is typed is a secret.
    private func syncSecret() {
        let active = secretField != nil || secureInputIsOn() || Self.isSecret(window?.firstResponder)
        tracer?.setSecretFieldActive(active)
        if !active { saidSecretInput = false }
    }

    // MARK: Events

    func observe(_ event: NSEvent) {
        guard let tracer else { return }
        syncSecret()
        let place = event.window == nil ? "none" : event.window === window ? "main" : "other"
        switch event.type {
        case .keyDown where tracer.isSecretFieldActive:
            if let name = Self.leavingKeys[event.keyCode] {
                record(.input, "input.keyDown", ["keyName": name, "modifiers": TraceRedaction.redactedToken, "window": place])
            } else if !saidSecretInput {
                saidSecretInput = true
                record(.input, "input.secretInput", ["window": place])
            }
        case .keyDown:
            record(.input, "input.keyDown", [
                "keyName": Self.name(of: event), "modifiers": Self.names(of: event.modifierFlags),
                "isRepeat": String(event.isARepeat), "window": place,
            ])
        case .flagsChanged where !tracer.isSecretFieldActive:
            record(.input, "input.flagsChanged", ["modifiers": Self.names(of: event.modifierFlags), "window": place])
        case .leftMouseUp:
            record(.input, "input.mouseUp", ["point": Self.text(event.locationInWindow), "window": place])
        case .leftMouseDown, .rightMouseDown:
            let point = event.locationInWindow, name = event.type == .leftMouseDown ? "mouseDown" : "rightMouseDown"
            record(.input, "input.\(name)", [
                "point": Self.text(point), "clickCount": String(event.clickCount), "window": place,
                "isKeyWindow": String(event.window?.isKeyWindow ?? false), "appActive": String(appIsActive()),
            ])
            guard let clicked = event.window else { return }
            record(.hitTest, "hitTest.\(name)", [
                "point": Self.text(point), "window": place, "hitView": Self.describe(Self.hit(in: clicked, at: point)),
                "hitChain": Self.chain(Self.hit(in: clicked, at: point)),
                "topBarControl": control(at: point)?.accessibilityIdentifier() ?? "none",
                "firstResponder": Self.describe(clicked.firstResponder), "overlay": model?.shell.overlay.traceName ?? "none",
            ])
            if clicked === window { check(trigger: "mouseDown", click: point) }
        default: break
        }
    }

    // MARK: Checks

    /// Checks the window once what changed has come or gone. A change before then starts the wait again.
    private func checkOnceSettled() {
        guard tracer?.config.enableValidation == true else { return }
        settle?.cancel()
        settleGeneration &+= 1
        let generation = settleGeneration
        settle = Task { [weak self] in
            do { try await Task.sleep(for: Self.settleDelay) } catch { return }
            guard let self, !Task.isCancelled, self.settleGeneration == generation else { return }
            // `ShellState` updates synchronously while `RootView` follows one async turn later; if a
            // transition is in flight when this timer wakes, wait one more settle window before reporting.
            if self.hasSurfaceMismatch {
                do { try await Task.sleep(for: Self.settleDelay) } catch { return }
                guard !Task.isCancelled, self.settleGeneration == generation else { return }
            }
            self.check(trigger: "settle")
        }
    }

    private var hasSurfaceMismatch: Bool {
        guard let window, let root, let shell = model?.shell, windowIsShown(window) else { return false }
        let overlayMatches = root.overlay.shown == shell.overlay && (root.overlay.plate != nil) == (shell.overlay != .none)
        let dockMatches = root.dock == nil || shownDock == wantedDock
        return !overlayMatches || !dockMatches
    }

    /// Reports each rule of the window that does not hold; the app goes on. `click` is where one landed.
    func check(trigger: String, click: NSPoint? = nil) {
        guard let tracer, let window, let root, let shell = model?.shell else { return }
        let settled = trigger == "settle", isShown = windowIsShown(window)

        // The keyboard is on a view the person can see, here or in a popover of the window.
        if let view = window.firstResponder as? NSView {
            let status = ShellState.responderStatus(view, in: window, requireVisibleChild: isShown)
            tracer.assert(
                status.isLive, kind: .orphanedFirstResponder, "the keyboard is on a view that is hidden, detached or in a closed window",
                fields: ["trigger": trigger, "firstResponder": Self.describe(view)])
        }

        // Whoever has the keyboard, what is typed in a secret's field is never written.
        tracer.assert(
            tracer.isSecretFieldActive || !Self.isSecret(window.firstResponder), kind: .secretRedactionViolation,
            "a secret's field has the keyboard and the trace does not redact what is typed", fields: ["trigger": trigger])

        if shell.overlay == .none, let click {
            let hit = Self.hit(in: window, at: click)
            tracer.assert(
                hit?.isDescendant(of: root.overlay) != true, kind: .staleOverlayHit, "a click landed on an overlay with nothing open",
                fields: ["trigger": trigger, "point": Self.text(click), "hitView": Self.describe(hit)])
            // What lies over the window takes the clicks meant for what is under it.
            if let control = control(at: click), !window.isCovered {
                tracer.assert(
                    hit?.isDescendant(of: control) == true, kind: .topBarClickIntercepted,
                    "a click inside a top bar control went elsewhere",
                    fields: ["control": control.accessibilityIdentifier(), "point": Self.text(click), "hitView": Self.describe(hit)])
            }
        }
        guard settled else { return }

        // The views are the ones the shell says.
        if isShown {
            tracer.assert(
                root.overlay.shown == shell.overlay && (root.overlay.plate != nil) == (shell.overlay != .none),
                kind: .panelLifecycleMismatch, "the panel on screen is not the one the shell shows",
                fields: ["shown": root.overlay.shown.traceName, "wanted": shell.overlay.traceName])
            tracer.assert(
                root.dock == nil || shownDock == wantedDock, "dockLifecycleMismatch: the dock on screen is not the one of the stage",
                fields: ["shown": shownDock, "wanted": wantedDock])
        }
        // Escape that closed something leaves the window key.
        if closedByEscape, shell.panel == nil, appIsActive(), isShown {
            tracer.assert(window.isKeyWindow, kind: .keyWindowLost, "the window stopped being key after Escape closed a panel")
        }
        closedByEscape = false
    }

    /// The control of the top bar at `point` of the window, 2 points in from its edges.
    private func control(at point: NSPoint) -> NSView? {
        root?.topBar.controls.first { view in
            !view.isHiddenOrHasHiddenAncestor && view.convert(view.bounds, to: nil).insetBy(dx: 2, dy: 2).contains(point)
        }
    }

    /// The view the window sends a click at `point` to.
    private static func hit(in window: NSWindow, at point: NSPoint) -> NSView? {
        (window.contentView?.superview ?? window.contentView)?.hitTest(point)
    }

    // MARK: Secrets

    /// Whether `responder` takes a secret: such a field, or the editor of one.
    static func isSecret(_ responder: NSResponder?) -> Bool {
        if responder is NSSecureTextField || (responder as? NSTextView)?.delegate is NSSecureTextField { return true }
        // Before editing starts, the editor is only known by its class.
        return secureEditor.map { responder?.isKind(of: $0) == true } ?? false
    }

    private static let secureEditor: AnyClass? = NSSecureTextFieldCell().fieldEditor(for: NSSecureTextField()).map { type(of: $0) }

    private static func isInsideSecret(_ view: NSView) -> Bool {
        guard !(view is NSSecureTextField) else { return false }
        return isSecret(view) || sequence(first: view, next: \.superview).contains { $0 is NSSecureTextField }
    }

    // MARK: Names of keys

    /// The keys that leave or confirm a field, named in a secret's too.
    private static let leavingKeys: [UInt16: String] = [53: "escape", 36: "return", 76: "return", 48: "tab"]
    private static let editingKeys: [UInt16: String] = [
        51: "delete", 117: "forwardDelete", 123: "left", 124: "right", 125: "down", 126: "up", 49: "space",
    ]

    /// A key that types is `printable`, but for the one character of a Command shortcut.
    private static func name(of event: NSEvent) -> String {
        if let name = leavingKeys[event.keyCode] ?? editingKeys[event.keyCode] { return name }
        guard event.modifierFlags.contains(.command), let typed = event.charactersIgnoringModifiers?.lowercased(),
              typed.unicodeScalars.count == 1, typed.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) })
        else { return "printable" }
        return "cmd+" + typed
    }

    private static func names(of flags: NSEvent.ModifierFlags) -> String {
        let held: [(NSEvent.ModifierFlags, String)] = [
            (.command, "cmd"), (.shift, "shift"), (.option, "option"), (.control, "control"), (.function, "fn"), (.capsLock, "capsLock"),
        ]
        let names = held.filter { flags.contains($0.0) }.map(\.1)
        return names.isEmpty ? "none" : names.joined(separator: "+")
    }

    // MARK: Names of views

    /// A view by its class, identifier, place and visibility, never by its text.
    static func describe(_ object: NSResponder?) -> String {
        guard let object else { return "none" }
        guard let view = object as? NSView else { return name(of: object) }
        let id = view.accessibilityIdentifier(), frame = view.window == nil ? view.frame : view.convert(view.bounds, to: nil)
        return [
            name(of: view), id.isEmpty ? nil : "id=\(id)", view.accessibilityRole().map { "role=\($0.rawValue)" },
            "frame=" + (isInsideSecret(view) ? TraceRedaction.redactedToken : text(frame)),
            view.alphaValue < 1 ? "alpha=\(String(format: "%.2f", view.alphaValue))" : nil,
            view.isHidden ? "hidden" : view.isHiddenOrHasHiddenAncestor ? "hiddenAncestor" : nil,
        ].compactMap { $0 }.joined(separator: " ")
    }

    private static func chain(_ view: NSView?) -> String {
        view.map { sequence(first: $0, next: \.superview).prefix(8) }?.map { view in
            let id = view.accessibilityIdentifier()
            return name(of: view) + (id.isEmpty ? "" : "#\(id)")
        }.joined(separator: " < ") ?? "none"
    }

    /// The class without its module. The runtime's own name of a private class is not one to read.
    private static func name(of object: AnyObject) -> String { TraceText.bounded(String(describing: type(of: object)), maxBytes: 96) }

    /// The views under `root`, one line each, and how many were left out past `most`. What is inside a
    /// secret's field is not there.
    static func tree(_ root: NSView, most: Int = dumpedViews) -> [String] {
        var lines: [String] = [], left: [(NSView, Int)] = [(root, 0)], skipped = 0
        while let (view, depth) = left.popLast() {
            if lines.count < most { lines.append("\(depth) \(describe(view))") } else { skipped += 1 }
            if !(view is NSSecureTextField) { left += view.subviews.reversed().map { ($0, depth + 1) } }
        }
        return skipped == 0 ? lines : lines + ["+\(skipped) more"]
    }

    private static func text(_ point: NSPoint) -> String { "\(whole(point.x)),\(whole(point.y))" }
    private static func text(_ frame: NSRect) -> String {
        [frame.minX, frame.minY, frame.width, frame.height].map { "\(whole($0))" }.joined(separator: ",")
    }
    /// 0 for a value no whole number holds, which `Int` would end the app on.
    private static func whole(_ value: CGFloat) -> Int { Int(exactly: value.rounded()) ?? 0 }

    // MARK: Dumps

    private var windowFields: [String: String] {
        [
            "isKeyWindow": String(window?.isKeyWindow ?? false), "isMainWindow": String(window?.isMainWindow ?? false),
            "visible": String(window?.isVisible ?? false), "fullScreen": String(window?.styleMask.contains(.fullScreen) ?? false),
            "appActive": String(appIsActive()),
        ]
    }

    private func windowState() -> [String: String] {
        guard let window, let root else { return ["attached": "false"] }
        var state = windowFields.merging([
            "attached": "true", "frame": Self.text(window.frame), "firstResponder": Self.describe(window.firstResponder),
            "secretFieldActive": String(tracer?.isSecretFieldActive ?? false),
        ]) { $1 }
        // Packed into fields that each stay under the tracer's bound on one value.
        var packed: [String] = []
        for line in Self.tree(root) {
            if let last = packed.last, last.utf8.count + 3 + line.utf8.count <= TraceText.maxFieldValueBytes {
                packed[packed.count - 1] = last + " | " + line
            } else {
                packed.append(line)
            }
        }
        for (index, lines) in packed.enumerated() { state[String(format: "viewTree.%02d", index)] = lines }
        return state
    }

    private var shownDock: String { root?.dock.map { "\($0.host.traceName):\($0.content.traceName)" } ?? "none" }
    private var wantedDock: String {
        guard let model, let host = model.window.dockHost(in: model.bridge.projection),
              let content = model.shell.dock(for: host)
        else { return "none" }
        return "\(host.traceName):\(content.traceName)"
    }

    private func shellState() -> [String: String] {
        guard let root, let model else { return ["attached": "false"] }
        var state = [
            "mountedPanels": root.overlay.shown.traceName, "panel": model.shell.overlay.traceName,
            "mountedDocks": shownDock, "openDocks": wantedDock,
            "activeComputer": model.window.activeComputerId.map(String.init) ?? "none",
        ]
        // From the top left of the window. The name goes in the value: a field named after the Secrets
        // button would be redacted.
        for (index, view) in root.topBar.controls.filter({ !$0.isHidden }).enumerated() {
            state["topBarFrame.\(index)"] = "\(view.accessibilityIdentifier()) \(Self.text(view.convert(view.bounds, to: root)))"
        }
        return state
    }
}
