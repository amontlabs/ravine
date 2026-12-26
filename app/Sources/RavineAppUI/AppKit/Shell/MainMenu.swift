import AppKit
import RavineAppCore

/// The app's menus. Each command that shows something brings the window forward, and makes it when it
/// was closed.
@MainActor
final class MainMenu: NSObject, NSMenuDelegate, NSMenuItemValidation {
    /// What an item does, whether it can now, and whether it is the one chosen.
    private final class Command {
        let run: @MainActor () -> Void
        let isOn: @MainActor () -> Bool
        let isChosen: @MainActor () -> Bool

        init(_ run: @escaping @MainActor () -> Void, isOn: @escaping @MainActor () -> Bool, isChosen: @escaping @MainActor () -> Bool) {
            self.run = run
            self.isOn = isOn
            self.isChosen = isChosen
        }
    }

    /// What the menus ask of the app.
    struct App {
        var showWindow: @MainActor () -> Void
        /// Quits as the override says, or as the saved setting says when nil.
        var quit: @MainActor (QuitBehavior?) -> Void
        var showSettings: @MainActor () -> Void
        /// The width of the window, which decides whether the dock and the inspector fit side by side.
        var windowWidth: @MainActor () -> CGFloat = { RavineMainWindow.current?.contentLayoutRect.width ?? 0 }
        var isWindowShown: @MainActor () -> Bool = { RavineMainWindow.current?.isVisible == true }
        /// Whether a menu, a card, a sheet or a popover has the keys of the window.
        var isWindowCovered: @MainActor () -> Bool = { RavineMainWindow.current?.isCovered == true }
    }

    let menu = NSMenu()
    private let model: ShellModel
    private let app: App
    private let go = NSMenu(title: "Go")
    private let appMenu = NSMenu(title: "Ravine")
    private let window = NSMenu(title: "Window"), services = NSMenu(title: "Services")
    /// Kept: a menu hangs from one item.
    private lazy var servicesItem = holder(services)
    private var follow: Task<Void, Never>?

    init(_ model: ShellModel, app: App) {
        self.model = model
        self.app = app
        super.init()
        for (title, items) in [("File", file), ("Edit", edit), ("View", view)] {
            let submenu = NSMenu(title: title)
            submenu.items = items
            add(submenu)
        }
        menu.insertItem(holder(appMenu), at: 0)
        add(go)
        add(window)
        window.items = windowItems
        for filled in [appMenu, go] {
            filled.delegate = self
            menuNeedsUpdate(filled)
        }
        // AppKit fills a menu before it opens, but not before it looks for a key in it: the key of a
        // computer made since would find nothing.
        follow = followValue { model.bridge.fleetSummary.computers.map { "\($0.id) \($0.name)" } } _: { [weak self] _, _ in
            self.map { $0.menuNeedsUpdate($0.go) }
        }
    }

    isolated deinit { follow?.cancel() }

    /// Makes these the menus of the app.
    func install() {
        NSApp.mainMenu = menu
        NSApp.windowsMenu = window
        NSApp.servicesMenu = services
    }

    private func add(_ submenu: NSMenu) { menu.addItem(holder(submenu)) }

    private func holder(_ submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    // MARK: Items

    private func item(
        _ title: String, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command,
        isOn: @escaping @MainActor () -> Bool = { true }, isChosen: @escaping @MainActor () -> Bool = { false },
        _ run: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(run(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        item.representedObject = Command(run, isOn: isOn, isChosen: isChosen)
        return item
    }

    /// An item for whatever has the keyboard, or for the app itself.
    private func plain(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        return item
    }

    @objc private func run(_ item: NSMenuItem) { (item.representedObject as? Command)?.run() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let command = item.representedObject as? Command else { return true }
        item.state = command.isChosen() ? .on : .off
        return command.isOn()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.items = menu === go ? goItems : appItems
    }

    private var appItems: [NSMenuItem] {
        // The other of the two ways to quit than the one the setting picks, read again when it is
        // chosen: its key works without the menu being opened since.
        let other = { QuitBehavior.load() == .stopComputers ? QuitBehavior.keepRunning : .stopComputers }
        return [
            plain("About Ravine", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), .separator(),
            item("Settings…", ",") { [app] in app.showSettings() }, .separator(),
            servicesItem, .separator(),
            plain("Hide Ravine", #selector(NSApplication.hide(_:)), "h"),
            plain("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            plain("Show All", #selector(NSApplication.unhideAllApplications(_:))), .separator(),
            item("Quit Ravine", "q") { [app] in app.quit(nil) },
            item(other() == .keepRunning ? "Quit and Keep Running" : "Stop Computers and Quit", "q", [.command, .option]) { [app] in
                app.quit(other())
            },
        ]
    }

    private var file: [NSMenuItem] {
        [
            item("New Computer…", "n") { [weak self] in self?.toggle(.newComputer) },
            item("\(DesignCopy.Onboarding.hostsTitle)…") { [weak self] in
                guard let self else { return }
                if model.shell.panel == .hosts, model.shell.serversRoute == .list, app.isWindowShown() {
                    model.shell.close(.hosts)
                } else {
                    model.shell.openServers(.list)
                    app.showWindow()
                }
            },
            .separator(), plain("Close", #selector(NSWindow.performClose(_:)), "w"),
        ]
    }

    private var edit: [NSMenuItem] {
        [
            plain("Undo", Selector(("undo:")), "z"), plain("Redo", Selector(("redo:")), "z", [.command, .shift]), .separator(),
            plain("Cut", #selector(NSText.cut(_:)), "x"), plain("Copy", #selector(NSText.copy(_:)), "c"),
            plain("Paste", #selector(NSText.paste(_:)), "v"), plain("Delete", #selector(NSText.delete(_:))),
            plain("Select All", #selector(NSText.selectAll(_:)), "a"),
        ]
    }

    private var view: [NSMenuItem] {
        let looks = NSMenu(title: "Appearance")
        let saved = { UserDefaults.standard.string(forKey: AppearanceChoice.storageKey).flatMap(AppearanceChoice.init) ?? .system }
        looks.items = AppearanceChoice.allCases.map { choice in
            item(choice.title, isChosen: { saved() == choice }) {
                UserDefaults.standard.set(choice.rawValue, forKey: AppearanceChoice.storageKey)
                NSApp.appearance = choice.appearance
            }
        }
        return [
            // Behind a panel, a question or a menu there is no inspector to see.
            item("Toggle Inspector", "i", isOn: { [model, app] in
                model.window.activeComputerId != nil && model.shell.overlay == .none && model.shell.pendingConfirmation == nil && !app.isWindowCovered()
            }) { [model, app] in
                guard let id = model.window.activeComputerId else { return }
                let width = app.windowWidth()
                model.shell.toggleInspector(
                    computer: id, lens: model.window.lens(of: id),
                    narrowDock: width > 0 && width < DesignTokens.Layout.narrowBreakpoint)
                app.showWindow()
            },
            .separator(), holder(looks), .separator(),
            plain("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ]
    }

    private var windowItems: [NSMenuItem] {
        [
            plain("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), plain("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(), item("Ravine") { [app] in app.showWindow() },
            plain("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ]
    }

    /// ⌘2 to ⌘4 for the first three computers and ⌘6 to ⌘9 for the next four: ⌘5 is Secrets.
    static func key(ofComputer index: Int) -> String {
        switch index {
        case 0...2: "\(index + 2)"
        case 3...6: "\(index + 3)"
        default: ""
        }
    }

    private var goItems: [NSMenuItem] {
        let bridge = model.bridge
        let computers = bridge.fleetSummary.computers.enumerated().map { index, computer in
            item(computer.name, Self.key(ofComputer: index)) { [weak self] in
                self?.go { win, bridge in win.openComputer(computer.id, in: bridge.projection) }
            }
        }
        return [item("Overview", "1") { [weak self] in self?.go { win, _ in win.showOverview() } }, .separator()]
            + computers + (computers.isEmpty ? [] : [.separator()]) + [
                item("Jump To…", "k") { [weak self] in self?.toggle(.jumpTo) },
                item("Secrets", "5") { [model, app] in
                    model.shell.toggleSecrets(for: model.shell.currentDockHost(for: model.window))
                    app.showWindow()
                },
                item("Reconnect Now", "r", isOn: { [model] in !model.bridge.connectionState(on: model.host).isLive }) { [model] in
                    try? model.bridge.reconnect(model.host)
                },
            ]
    }

    /// Closes whatever floats, then goes.
    private func go(_ navigate: @MainActor (WindowState, PresenterBridge) -> Void) {
        model.shell.close()
        let win = model.window, bridge = model.bridge, host = model.host
        navigate(win, bridge)
        try? win.syncView(to: bridge, host: host)
        app.showWindow()
    }

    /// Shows `panel`, or closes it when it shows in a window on screen.
    private func toggle(_ panel: ShellPanel) {
        if model.shell.panel == panel, app.isWindowShown() { return model.shell.close(panel) }
        model.shell.open(panel)
        app.showWindow()
    }
}
