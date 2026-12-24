import AppKit
import RavineAppCore

/// The window's notices, the newest at the bottom of its trailing corner. Only the notices take a
/// click: beside them the window is as if nothing were there.
final class Toasts: ModelPane {
    private let list = Stack.column(spacing: 8)

    private struct Shown: Identifiable {
        let notice: FleetNotice
        var id: FleetNotice { notice }
    }

    init(_ model: ShellModel) {
        super.init(model)
        setGroup(RavineAccessibilityID.toastOverlay, label: "Notices")
        pin(list, x: 16, y: 16)
        list.fix(width: 360)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self || hit === list ? nil : hit
    }

    override func update() {
        list.sync(model.fleet.notices.map(Shown.init), make: { [model] in NoticeCard(model, $0.notice) }, update: { _, _ in })
    }
}

/// One notice: its text, a text to copy or a button when it has one, and a close button. One that only
/// informs goes on its own, but not under the pointer.
final class NoticeCard: ModelPane {
    private static let lifetime: Duration = .seconds(6)

    private let notice: FleetNotice
    private let store: RavineStore
    private let resume = OpticalButton(UserAction.Kind.resume.title, compact: true)
    private var leaves: Task<Void, Never>?

    init(_ model: ShellModel, _ notice: FleetNotice) {
        self.notice = notice
        store = model.fleet.store(for: notice.host) ?? model.store
        super.init(model)
        let item = notice.item, store = store
        let mark: (String, Paint) = switch item.kind {
        case .info: ("info.circle", .ink2)
        case .success: ("checkmark.circle.fill", .emerald)
        case .warning: ("exclamationmark.triangle", .ink2)
        case .error: ("xmark.octagon.fill", .carmine)
        }
        let said = Stack.column([OpticalLabel(item.message, lines: 0).selectable()])
        if let detail = item.detail {
            let text = OpticalLabel(detail.text, face: .mono, size: Plex.Size.small - 1, cut: .byTruncatingMiddle).selectable()
            said.addArrangedSubview(Stack.filled([text, OpticalButton.copying("Copy \(detail.title.lowercased())") { detail.text }]))
        }
        if case .paused(let computer) = item.about {
            let history = store.projection?.history
            resume.onPress = { store.submit(.resume(computer: computer), history: history) }
            said.addArrangedSubview(Stack.bar([resume]))
        }
        let close = OpticalButton(symbol: "xmark", style: .subtle, compact: true, tip: "Close") { store.dismissToast(item.id) }
        let row = Stack.led(by: Glyph(mark.0, size: 13, mark.1), height: 18, [said, close], spacing: 10)
        pin(FloatingCard(row, insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 6)))
        setGroup(nil)
        followPointer(when: .activeAlways)
    }

    isolated deinit { leaves?.cancel() }

    override func update() {
        guard case .paused(let id) = notice.item.about else { return }
        let computer = store.projection?.computer(id)
        resume.isEnabled = computer?.state == .paused && computer?.op == nil && store.actions[.computer(id)] == nil
            && store.connectionState.isLive
    }

    override func mounted(_ isMounted: Bool) { leave(after: isMounted ? Self.lifetime : nil) }
    override func mouseEntered(with event: NSEvent) { leave(after: nil) }
    override func mouseExited(with event: NSEvent) { leave(after: Self.lifetime) }

    private func leave(after wait: Duration?) {
        leaves?.cancel()
        let item = notice.item
        guard let wait, item.kind == .info || item.kind == .success, item.detail == nil else { return }
        leaves = Task { [store] in if (try? await Task.sleep(for: wait)) != nil { store.dismissToast(item.id) } }
    }
}
