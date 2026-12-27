import AppKit
import Observation
import RavineAppCore

/// The Settings window (`⌘,`): what quitting does while computers are active, and the appearance. What it
/// holds is made each time it opens and let go when it closes.
final class SettingsWindow: NSWindowController, NSWindowDelegate {
    private let defaults: UserDefaults
    private let apply: @MainActor (AppearanceChoice) -> Void

    /// `apply` gives the app the appearance chosen.
    init(defaults: UserDefaults = .standard, apply: @escaping @MainActor (AppearanceChoice) -> Void = { NSApp.appearance = $0.appearance }) {
        self.defaults = defaults
        self.apply = apply
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        super.init(window: window)
        window.title = "Ravine Settings"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenAuxiliary)
        window.delegate = self
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// The window made, with its content, and not on screen yet.
    @discardableResult
    func fill() -> NSWindow {
        let window = window!
        if !(window.contentView is SettingsPane) {
            let pane = SettingsPane(defaults: defaults, apply: apply)
            window.contentView = pane
            window.setContentSize(pane.fittingSize)
        }
        window.layoutIfNeeded()
        KeyViewLoop.refresh(in: window)
        return window
    }

    /// Brings the window forward, over the main window when it opens.
    func show() {
        let window = fill()
        if !window.isVisible, !RavineMainWindow.place(window) { window.center() }
        window.makeKeyAndOrderFront(nil)
        KeyViewLoop.refresh(in: window)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) { window?.contentView = NSView() }
}

/// The choices themselves, each in force as soon as it is pressed.
private final class SettingsPane: Pane {
    private let defaults: UserDefaults
    private let quits: [(QuitBehavior, DockChoice)]
    private let looks: OpticalSegments<AppearanceChoice>

    init(defaults: UserDefaults, apply: @escaping @MainActor (AppearanceChoice) -> Void) {
        self.defaults = defaults
        quits = QuitBehavior.allCases.map { behavior in
            (behavior, DockChoice(
                behavior.title, why: behavior.subtitle, id: "ravine.settings.quitBehavior.\(behavior.rawValue)", card: true
            ) { behavior.save(to: defaults) })
        }
        looks = OpticalSegments(AppearanceChoice.allCases, active: nil, label: "Appearance", title: \.title) { choice in
            defaults.set(choice.rawValue, forKey: AppearanceChoice.storageKey)
            apply(choice)
        }
        super.init(background: .e1)
        for (choice, segment) in zip(AppearanceChoice.allCases, looks.segments) {
            segment.setAccessibilityIdentifier("ravine.settings.appearance.\(choice.rawValue)")
        }
        setGroup(RavineAccessibilityID.settingsWindow, label: "Settings")
        pin(Stack.column([
            Stack.column([DockTitle("When quitting with active computers")] + quits.map(\.1) + [
                OpticalLabel("When no computers are active, quitting Ravine also stops its engine.", .ink2, size: Plex.Size.small, lines: 0),
            ]),
            OpticalDivider(),
            Stack.column([DockTitle("Appearance"), looks]),
        ], spacing: 20), x: 20, y: 20)
        fix(width: 440)
        // The menu bar and the question asked when quitting change the same choices.
        NotificationCenter.default.addObserver(self, selector: #selector(changed), name: UserDefaults.didChangeNotification, object: defaults)
    }

    override func update() {
        let behavior = QuitBehavior.load(from: defaults)
        for (choice, radio) in quits { radio.isOn = choice == behavior }
        looks.active = defaults.string(forKey: AppearanceChoice.storageKey).flatMap(AppearanceChoice.init) ?? .system
        KeyViewLoop.refresh(in: window)
    }

    /// Sent on the thread that changed the defaults.
    @objc private nonisolated func changed(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.needsUpdateConstraints = true }
    }
}

/// Live status model shown in the compact non-modal quit progress panel while stopping computers.
@MainActor
@Observable
final class QuitProgressModel {
    var status: String

    init(status: String = "Stopping computers…") {
        self.status = status
    }
}

/// What shows while Ravine stops the active computers before it quits, with the ways out.
final class QuitStopPane: Pane {
    private let model: QuitProgressModel
    private let status = OpticalLabel("", weight: .medium, lines: 2)

    init(_ model: QuitProgressModel, onCancel: @escaping @MainActor () -> Void, onKeepRunning: @escaping @MainActor () -> Void) {
        self.model = model
        super.init(background: .e2)
        pin(Stack.column([
            Stack.filled([Spinner(size: 14, .clay), status], spacing: 10),
            Stack.bar([], [
                OpticalButton("Cancel", style: .subtle, compact: true, onPress: onCancel),
                OpticalButton("Quit and Keep Running", compact: true, onPress: onKeepRunning),
            ]),
        ], spacing: 14), x: 16, y: 16)
        fix(width: 340)
    }

    override func update() { status.text = model.status }
}
