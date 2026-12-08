import AppKit
import SwiftUI

// Every menu of the app is a real `NSMenu`, built from one description: the system draws it,
// so type-ahead, the arrow keys, submenus and dismissal on click are the Mac's own. A menu runs
// one action or picks one value and closes; nothing waits or spins inside it.

// MARK: - Description

/// One entry of a menu.
public enum StudioMenuItem {
    /// - Parameters:
    ///   - subtitle: A second, quieter line under the title.
    ///   - symbol: An SF Symbol shown before the title.
    ///   - shortcut: The keys that do the same from the keyboard, written as on the Mac: `⌘K`,
    ///     `⇧⌘N`, `⌘↩`. It is shown beside the title. Keys held with a modifier also work while
    ///     the menu is open; a bare key or a chord like `G then O` is shown only, so typing still
    ///     selects by name.
    ///   - checked: Shows a checkmark: the value now in force.
    ///   - destructive: Draws the entry in red: it ends or erases something.
    ///   - run: Called once the menu has closed.
    case action(
        title: String,
        subtitle: String? = nil,
        symbol: String? = nil,
        shortcut: String? = nil,
        checked: Bool = false,
        destructive: Bool = false,
        disabled: Bool = false,
        run: @MainActor () -> Void
    )
    /// The title of the entries that follow it.
    case header(String)
    case separator
    case submenu(title: String, symbol: String? = nil, items: [StudioMenuItem])
}

// MARK: - Builder

/// Whether a menu built here is open. A menu owns the keyboard while it is, so whatever handles
/// keys for the window can stand down.
@MainActor
public enum StudioMenuTracking {
    public private(set) static var openCount = 0
    public static var isOpen: Bool { openCount > 0 }

    /// Called with true as the first menu opens and with false as the last one closes.
    public static var onChange: (@MainActor (Bool) -> Void)?

    fileprivate static func begin() {
        openCount += 1
        if openCount == 1 { onChange?(true) }
    }

    fileprivate static func end() {
        guard openCount > 0 else { return }
        openCount -= 1
        if openCount == 0 { onChange?(false) }
    }
}

@MainActor
public enum StudioMenuBuilder {
    /// Builds the native menu of a description. Separators that would open or close the menu,
    /// or follow one another, are dropped, so a caller can list its groups without counting
    /// which of them are empty.
    public static func build(_ items: [StudioMenuItem]) -> NSMenu {
        let menu = StudioMenu(title: "")
        menu.autoenablesItems = false
        menu.allowsContextMenuPlugIns = false
        menu.delegate = StudioMenuDelegate.shared
        for item in tidied(items) {
            menu.addItem(makeItem(item))
        }
        return menu
    }

    /// Opens a menu with its top-leading corner at `point`, in the coordinates of `view`. It
    /// returns once the menu has closed.
    public static func popUp(_ items: [StudioMenuItem], at point: NSPoint, in view: NSView) {
        let menu = build(items)
        guard menu.numberOfItems > 0 else { return }
        menu.popUp(positioning: nil, at: point, in: view)
    }

    /// Opens a menu as the context menu of `view` for a mouse event, where AppKit puts one.
    public static func popUpContextMenu(_ items: [StudioMenuItem], with event: NSEvent, for view: NSView) {
        let menu = build(items)
        guard menu.numberOfItems > 0 else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    private static func tidied(_ items: [StudioMenuItem]) -> [StudioMenuItem] {
        var out: [StudioMenuItem] = []
        for item in items {
            if case .separator = item {
                guard let last = out.last else { continue }
                if case .separator = last { continue }
            }
            out.append(item)
        }
        if let last = out.last, case .separator = last { out.removeLast() }
        return out
    }

    private static func makeItem(_ item: StudioMenuItem) -> NSMenuItem {
        switch item {
        case .separator:
            return .separator()

        case .header(let title):
            return .sectionHeader(title: title)

        case let .submenu(title, symbol, items):
            let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            entry.image = image(symbol)
            entry.submenu = build(items)
            entry.isEnabled = !items.isEmpty
            return entry

        case let .action(title, subtitle, symbol, shortcut, checked, destructive, disabled, run):
            let trampoline = StudioMenuTrampoline(
                run: run,
                title: title,
                symbol: symbol,
                isDestructive: destructive && !disabled
            )
            let entry = NSMenuItem(title: title, action: #selector(StudioMenuTrampoline.fire(_:)), keyEquivalent: "")
            // The entry's target is weak: the represented object is what keeps the trampoline.
            entry.target = trampoline
            entry.representedObject = trampoline
            entry.subtitle = subtitle
            entry.state = checked ? .on : .off
            entry.isEnabled = !disabled
            entry.image = image(symbol)
            if let shortcut { apply(shortcut: shortcut, to: entry) }
            trampoline.style(entry, highlighted: false)
            return entry
        }
    }

    fileprivate static func image(_ symbol: String?, tint: NSColor? = nil) -> NSImage? {
        guard let symbol else { return nil }
        var configuration = NSImage.SymbolConfiguration.studio(.sm)
        if let tint {
            configuration = configuration.applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        }
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
    }

    /// Reads a shortcut as it is written, `⇧⌘N`, into the entry's key equivalent, which AppKit
    /// draws right-aligned in the system's own style. A shortcut with no modifier, or one that
    /// is not a single key, is shown as a quiet badge and binds nothing.
    private static func apply(shortcut: String, to entry: NSMenuItem) {
        var modifiers: NSEvent.ModifierFlags = []
        var rest = ""
        for character in shortcut where !character.isWhitespace {
            switch character {
            case "⌘": modifiers.insert(.command)
            case "⇧": modifiers.insert(.shift)
            case "⌥": modifiers.insert(.option)
            case "⌃": modifiers.insert(.control)
            default: rest.append(character)
            }
        }
        guard !modifiers.isEmpty, let key = keyEquivalent(for: rest) else {
            entry.badge = NSMenuItemBadge(string: shortcut)
            return
        }
        entry.keyEquivalent = key
        entry.keyEquivalentModifierMask = modifiers
    }

    private static func keyEquivalent(for key: String) -> String? {
        func functionKey(_ code: Int) -> String? {
            Unicode.Scalar(UInt32(code)).map { String(Character($0)) }
        }
        switch key {
        case "↩", "⏎", "Return": return "\r"
        case "⌫": return "\u{8}"
        case "⌦": return "\u{7F}"
        case "⎋", "Esc": return "\u{1B}"
        case "⇥", "Tab": return "\t"
        case "␣", "Space": return " "
        case "↑": return functionKey(NSUpArrowFunctionKey)
        case "↓": return functionKey(NSDownArrowFunctionKey)
        case "←": return functionKey(NSLeftArrowFunctionKey)
        case "→": return functionKey(NSRightArrowFunctionKey)
        default: return key.count == 1 ? key.lowercased() : nil
        }
    }
}

/// A menu that tells its owner when it opens and closes.
final class StudioMenu: NSMenu {
    var onOpen: (@MainActor () -> Void)?
    var onClose: (@MainActor () -> Void)?
}

/// The target of one entry. AppKit sends the entry's action here, and this runs the closure.
@MainActor
final class StudioMenuTrampoline: NSObject {
    private let run: @MainActor () -> Void
    private let title: String
    private let symbol: String?
    let isDestructive: Bool

    init(run: @escaping @MainActor () -> Void, title: String, symbol: String?, isDestructive: Bool) {
        self.run = run
        self.title = title
        self.symbol = symbol
        self.isDestructive = isDestructive
    }

    @objc func fire(_ sender: Any?) {
        let run = run
        // On the next turn of the main loop: the menu is gone and focus is back where it was
        // before whatever the action opens asks for it.
        Task { @MainActor in run() }
    }

    /// A destructive entry is red at rest. While highlighted it goes back to the system's own
    /// drawing, since red text on the highlight color cannot be read.
    func style(_ entry: NSMenuItem, highlighted: Bool) {
        guard isDestructive else { return }
        if highlighted {
            entry.attributedTitle = nil
            entry.image = StudioMenuBuilder.image(symbol)
        } else {
            entry.attributedTitle = NSAttributedString(
                string: title,
                attributes: [.foregroundColor: NSColor.systemRed, .font: NSFont.menuFont(ofSize: 0)]
            )
            entry.image = StudioMenuBuilder.image(symbol, tint: .systemRed)
        }
    }
}

/// The delegate of every menu built here. One shared object: a menu holds its delegate weakly.
@MainActor
final class StudioMenuDelegate: NSObject, NSMenuDelegate {
    static let shared = StudioMenuDelegate()

    func menuWillOpen(_ menu: NSMenu) {
        StudioMenuTracking.begin()
        (menu as? StudioMenu)?.onOpen?()
    }

    func menuDidClose(_ menu: NSMenu) {
        restyle(menu, highlighted: nil)
        StudioMenuTracking.end()
        (menu as? StudioMenu)?.onClose?()
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        restyle(menu, highlighted: item)
    }

    private func restyle(_ menu: NSMenu, highlighted: NSMenuItem?) {
        for entry in menu.items {
            guard let trampoline = entry.representedObject as? StudioMenuTrampoline else { continue }
            trampoline.style(entry, highlighted: entry === highlighted)
        }
    }
}

// MARK: - Menu button

/// How a `SiloMenuButton` is drawn at rest.
public enum SiloMenuChrome: Sendable {
    /// No fill until hovered. Headers and toolbars.
    case ghost
    /// A raised fill with a rim, like a secondary button. Forms.
    case bordered
    /// Nothing of its own but the hover fill, and no padding: the label is the whole button.
    case plain
}

/// Which edge of the button its menu lines up with.
public enum SiloMenuAlignment: Sendable {
    case leading
    /// For a button at the trailing edge of the window, so the menu opens inward.
    case trailing
}

/// A button that opens a native menu directly below itself. The menu opens on mouse down, as
/// the Mac's own pop-up buttons do, so press, drag and release picks an entry in one gesture.
/// The button stays lit while its menu is open. With the keyboard, Space, Return or the down
/// arrow opens it.
///
/// `items` is called each time the menu opens, so the menu always shows the state of that
/// moment.
public struct SiloMenuButton<Label: View>: View {
    private let title: String
    private let chrome: SiloMenuChrome
    private let compact: Bool
    private let alignment: SiloMenuAlignment
    private let items: @MainActor () -> [StudioMenuItem]
    private let label: Label

    @State private var hovering = false
    @State private var isOpen = false
    @State private var anchor = MenuAnchorBox()
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    /// - Parameter title: Read by VoiceOver and shown as the tooltip. Six words or fewer.
    public init(
        title: String,
        chrome: SiloMenuChrome = .ghost,
        compact: Bool = true,
        alignment: SiloMenuAlignment = .leading,
        items: @escaping @MainActor () -> [StudioMenuItem],
        @ViewBuilder label: () -> Label
    ) {
        self.title = title
        self.chrome = chrome
        self.compact = compact
        self.alignment = alignment
        self.items = items
        self.label = label()
    }

    private var lit: Bool { isEnabled && (hovering || isOpen) }

    public var body: some View {
        let height = StudioMetrics.controlHeight(compact: compact)
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        label
            .font(.studio(compact ? .meta : .body, weight: .medium))
            .foregroundStyle(lit || chrome == .bordered ? palette.ink : palette.ink2)
            .lineLimit(1)
            .padding(.horizontal, horizontalPadding)
            .frame(minWidth: chrome == .plain ? nil : height, minHeight: height, maxHeight: height)
            .background {
                shape
                    .fill(baseFill)
                    .overlay(shape.fill(stateFill))
                    .overlay(shape.strokeBorder(chrome == .bordered ? palette.lineStrong : .clear, lineWidth: pixel))
            }
            .overlay {
                FocusRing(visible: isEnabled && focused, radius: Radius.control)
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : StudioMetrics.disabledOpacity)
            .overlay {
                MenuTrigger(
                    box: anchor,
                    toolTip: title,
                    isEnabled: isEnabled,
                    onHover: { hovering = $0 },
                    onPress: { present() }
                )
            }
            .focusable(interactions: .activate)
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(.space) { presentFromKeyboard() }
            .onKeyPress(.return) { presentFromKeyboard() }
            .onKeyPress(.downArrow) { presentFromKeyboard() }
            .studioAnimation(.hover, value: lit)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { present() }
    }

    private var horizontalPadding: CGFloat {
        switch chrome {
        case .plain: Space.none
        case .ghost: 6
        case .bordered: compact ? Space.sm : Space.md
        }
    }

    private var baseFill: Color {
        guard chrome == .bordered else { return .clear }
        return palette.isDark ? Color.white.opacity(0.06) : Color.white
    }

    private var stateFill: Color {
        guard isEnabled else { return .clear }
        if isOpen { return palette.activeFill }
        return hovering ? palette.hover : .clear
    }

    private func presentFromKeyboard() -> KeyPress.Result {
        present()
        return .handled
    }

    private func present() {
        guard isEnabled, !isOpen, let view = anchor.view, view.window != nil else { return }
        let menu = StudioMenuBuilder.build(items())
        guard menu.numberOfItems > 0 else { return }
        // A form's menu is at least as wide as its button, as a pop-up button's is.
        if chrome == .bordered { menu.minimumWidth = view.bounds.width }
        let x: CGFloat = alignment == .leading ? 0 : view.bounds.width - menu.size.width
        isOpen = true
        // The anchor is flipped, so its bottom edge is at `bounds.height`: the menu's top-leading
        // corner sits 4pt under it. This returns when the menu closes.
        menu.popUp(positioning: nil, at: NSPoint(x: x, y: view.bounds.height + 4), in: view)
        isOpen = false
    }
}

/// The standard label of a menu button: an optional symbol, a title and a small chevron.
public struct SiloMenuLabel: View {
    private let title: String
    private let symbol: String?
    private let showsChevron: Bool

    @Environment(\.palette) private var palette

    public init(title: String, symbol: String? = nil, showsChevron: Bool = true) {
        self.title = title
        self.symbol = symbol
        self.showsChevron = showsChevron
    }

    public var body: some View {
        HStack(spacing: 6) {
            if let symbol {
                StudioIcon(symbol, size: .sm)
            }
            Text(title)
            if showsChevron {
                StudioIcon("chevron.down", size: .xs)
                    .foregroundStyle(palette.ink3)
            }
        }
    }
}

extension SiloMenuButton where Label == SiloMenuLabel {
    /// A menu button with the standard label: its title, an optional symbol and a chevron.
    public init(
        title: String,
        symbol: String? = nil,
        showsChevron: Bool = true,
        chrome: SiloMenuChrome = .ghost,
        compact: Bool = true,
        alignment: SiloMenuAlignment = .leading,
        items: @escaping @MainActor () -> [StudioMenuItem]
    ) {
        self.init(title: title, chrome: chrome, compact: compact, alignment: alignment, items: items) {
            SiloMenuLabel(title: title, symbol: symbol, showsChevron: showsChevron)
        }
    }
}

/// Holds the AppKit view a menu opens from.
@MainActor
private final class MenuAnchorBox {
    weak var view: NSView?
}

private struct MenuTrigger: NSViewRepresentable {
    let box: MenuAnchorBox
    let toolTip: String
    let isEnabled: Bool
    let onHover: @MainActor (Bool) -> Void
    let onPress: @MainActor () -> Void

    func makeNSView(context: Context) -> MenuTriggerView {
        let view = MenuTriggerView()
        // VoiceOver reads the SwiftUI button around this view, not the view itself.
        view.setAccessibilityElement(false)
        apply(to: view)
        return view
    }

    func updateNSView(_ view: MenuTriggerView, context: Context) {
        apply(to: view)
    }

    private func apply(to view: MenuTriggerView) {
        box.view = view
        view.toolTip = toolTip
        view.isEnabled = isEnabled
        view.onHover = onHover
        view.onPress = onPress
    }
}

/// The view over a menu button that takes its mouse down. It is flipped, so a point under its
/// bottom edge has a `y` larger than its height.
final class MenuTriggerView: NSView {
    var onHover: (@MainActor (Bool) -> Void)?
    var onPress: (@MainActor () -> Void)?
    var isEnabled = true

    private var hoverArea: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isEnabled ? super.hitTest(point) : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        onPress?()
        // The menu took the mouse while it was open, so no exit was delivered if the pointer
        // left the button meanwhile.
        refreshHover()
    }

    private func refreshHover() {
        guard let window else {
            onHover?(false)
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        onHover?(bounds.contains(point))
    }
}

// MARK: - Context menus

/// A clear layer that gives what is under it a native context menu, and nothing else: it takes
/// a right click or a Control-click and lets every other event through to the views below.
///
/// `items` is called with the point that was clicked, in the layer's own coordinates with the
/// origin at the top-leading corner, so a canvas can answer for the exact node or tick under
/// the pointer. An empty answer opens no menu.
public struct RightClickMenuOverlay: NSViewRepresentable {
    private let items: @MainActor (CGPoint) -> [StudioMenuItem]
    private let onOpenChange: (@MainActor (CGPoint?) -> Void)?

    /// - Parameter onOpenChange: Called with the clicked point as the menu opens and with nil
    ///   as it closes, so the caller can keep what was clicked lit while the menu is open.
    public init(
        items: @escaping @MainActor (CGPoint) -> [StudioMenuItem],
        onOpenChange: (@MainActor (CGPoint?) -> Void)? = nil
    ) {
        self.items = items
        self.onOpenChange = onOpenChange
    }

    public func makeNSView(context: Context) -> NSView {
        let view = RightClickMenuView()
        view.setAccessibilityElement(false)
        view.items = items
        view.onOpenChange = onOpenChange
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? RightClickMenuView else { return }
        view.items = items
        view.onOpenChange = onOpenChange
    }
}

/// The view behind `RightClickMenuOverlay`. It is flipped, so the point it reports has its
/// origin at the top-leading corner, as SwiftUI's own coordinates do.
final class RightClickMenuView: NSView {
    var items: (@MainActor (CGPoint) -> [StudioMenuItem])?
    var onOpenChange: (@MainActor (CGPoint?) -> Void)?

    override var isFlipped: Bool { true }

    /// The view exists for the hit test only while the event being routed asks for a context
    /// menu. For any other event it is not there, and the click goes to what is under it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent, Self.asksForContextMenu(event) else { return nil }
        return super.hitTest(point)
    }

    private static func asksForContextMenu(_ event: NSEvent) -> Bool {
        switch event.type {
        case .rightMouseDown: true
        case .leftMouseDown: event.modifierFlags.contains(.control)
        default: false
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        menu(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        // A Control-click AppKit did not already turn into a context menu.
        if event.modifierFlags.contains(.control), let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            super.mouseDown(with: event)
        }
    }

    /// Opens the menu for the middle of the view, for VoiceOver's "Show menu".
    func presentFromAccessibility() {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        menu(at: center)?.popUp(positioning: nil, at: center, in: self)
    }

    private func menu(at point: NSPoint) -> NSMenu? {
        guard let entries = items?(point), !entries.isEmpty else { return nil }
        let menu = StudioMenuBuilder.build(entries)
        guard menu.numberOfItems > 0 else { return nil }
        if let onOpenChange, let studioMenu = menu as? StudioMenu {
            studioMenu.onOpen = { onOpenChange(point) }
            studioMenu.onClose = { onOpenChange(nil) }
        }
        return menu
    }
}

private struct StudioContextMenuModifier: ViewModifier {
    let items: @MainActor () -> [StudioMenuItem]
    let onOpenChange: (@MainActor (Bool) -> Void)?

    @State private var anchor = MenuAnchorBox()

    func body(content: Content) -> some View {
        content
            .overlay {
                ContextMenuLayer(box: anchor, items: items, onOpenChange: onOpenChange)
            }
            .accessibilityAction(named: Text("Show menu")) {
                (anchor.view as? RightClickMenuView)?.presentFromAccessibility()
            }
    }
}

/// `RightClickMenuOverlay` for a whole view, which also hands its AppKit view to the modifier.
private struct ContextMenuLayer: NSViewRepresentable {
    let box: MenuAnchorBox
    let items: @MainActor () -> [StudioMenuItem]
    let onOpenChange: (@MainActor (Bool) -> Void)?

    func makeNSView(context: Context) -> RightClickMenuView {
        let view = RightClickMenuView()
        view.setAccessibilityElement(false)
        apply(to: view)
        return view
    }

    func updateNSView(_ view: RightClickMenuView, context: Context) {
        apply(to: view)
    }

    private func apply(to view: RightClickMenuView) {
        let items = items
        let onOpenChange = onOpenChange
        box.view = view
        view.items = { _ in items() }
        if let onOpenChange {
            view.onOpenChange = { point in onOpenChange(point != nil) }
        } else {
            view.onOpenChange = nil
        }
    }
}

extension View {
    /// Gives a view a native context menu on right click and Control-click. `items` is called
    /// as the menu opens, so it shows the state of that moment and costs nothing until then.
    ///
    /// - Parameter onOpenChange: Called with true as the menu opens and false as it closes, so
    ///   a row can stay lit while its menu is open.
    public func studioContextMenu(
        onOpenChange: (@MainActor (Bool) -> Void)? = nil,
        _ items: @escaping @MainActor () -> [StudioMenuItem]
    ) -> some View {
        modifier(StudioContextMenuModifier(items: items, onOpenChange: onOpenChange))
    }
}
