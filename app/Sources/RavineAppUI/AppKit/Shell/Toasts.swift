import AppKit
import RavineAppCore

/// The window's notices, the newest at the bottom of its trailing corner. Only the notices take a
/// click: beside them the window is as if nothing were there.
final class Toasts: ShellPane {
    private let list = NSStackView(down: [], spacing: 8)
    private var cards = ShellRows<FleetNotice, ToastCardView>()

    override init(_ model: ShellModel, fill: Palette.Token? = nil) {
        super.init(model, fill: fill)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier(RavineAccessibilityID.toastOverlay)
        setAccessibilityLabel("Notices")
        list.pinShell(in: self, insets: NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16))
        list.widthAnchor.constraint(equalToConstant: 360).isActive = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self || hit === list ? nil : hit
    }

    override func refresh() {
        list.arrange(cards.keep(model.fleet.notices) { ToastCardView(model, $0) })
    }
}

/// One notice: its text, a text to copy or a button when it has one, and a close button. One that only
/// informs goes on its own, but not under the pointer.
private final class ToastCardView: ShellPane {
    private static let lifetime: Duration = .seconds(6)

    private let notice: FleetNotice
    private let store: RavineStore
    private let resume = ShellButton(.compact, UserAction.Kind.resume.title)
    private var leaves: Task<Void, Never>?

    init(_ model: ShellModel, _ notice: FleetNotice) {
        self.notice = notice
        store = model.fleet.store(for: notice.host) ?? model.store
        super.init(model)
        let item = notice.item
        let mark: (String, Palette.Token) = switch item.kind {
        case .info: ("info.circle", .ink2)
        case .success: ("checkmark.circle.fill", .emerald)
        case .warning: ("exclamationmark.triangle", .ink2)
        case .error: ("xmark.octagon.fill", .crimson)
        }
        let message = NSTextField.shell(.ravine(.body), lines: 0)
        message.isSelectable = true
        message.say(item.message)
        let said = NSStackView(down: [message], spacing: 8)
        if let detail = item.detail {
            let text = NSTextField.shell(.ravineMono(.small), cut: .byTruncatingMiddle)
            text.isSelectable = true
            text.say(detail.text)
            let copy = ShellButton(.compact, "Copy")
            copy.setAccessibilityLabel("Copy \(detail.title.lowercased())")
            copy.onPress = { [weak copy] in
                Clipboard.copy(detail.text)
                copy?.say("Copied", symbol: "checkmark")
            }
            said.addAcross(NSStackView(across: [text, copy], spacing: 6))
        }
        if case .paused(let computer) = item.about {
            let history = store.projection?.history
            resume.onPress = { [store] in store.submit(.resume(computer: computer), history: history) }
            said.addAcross(NSStackView(across: [resume, NSView()], spacing: 0))
        }
        let close = ShellButton(.small) { [store] in store.dismissToast(item.id) }
        close.show(symbol: "xmark", size: 10, words: "Close")
        let row = NSStackView(across: [ShellTag([.symbol(mark.0, 13, .shell(mark.1))]), said, close], spacing: 10, align: .top)
        ShellPlate(row, insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 6)).pinShell(in: self)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func refresh() {
        guard case .paused(let id) = notice.item.about else { return }
        let computer = store.projection?.computer(id)
        resume.isEnabled = computer?.state == .paused && computer?.op == nil && store.actions[.computer(id)] == nil
            && store.connectionState.isLive
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        leave(after: window == nil ? nil : Self.lifetime)
    }

    override func mouseEntered(with event: NSEvent) { leave(after: nil) }
    override func mouseExited(with event: NSEvent) { leave(after: Self.lifetime) }

    private func leave(after wait: Duration?) {
        leaves?.cancel()
        let item = notice.item
        guard let wait, item.kind == .info || item.kind == .success, item.detail == nil else { return }
        leaves = Task { [store] in
            do { try await Task.sleep(for: wait) } catch { return }
            store.dismissToast(item.id)
        }
    }
}
