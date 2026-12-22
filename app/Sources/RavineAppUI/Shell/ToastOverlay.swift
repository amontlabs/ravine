import AppKit
import RavineAppCore
import SwiftUI

/// The general pasteboard, for text the person copies: a placeholder, a host, a command. Never
/// a secret's value.
enum Clipboard {
    @MainActor
    static func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
    }
}

extension View {
    /// Resets `flag` back to `false` after `delay` whenever it becomes `true` (or `token` bumps).
    func resetCopyFlash(_ flag: Binding<Bool>, token: UInt64 = 0, after delay: Duration = .seconds(1.4)) -> some View {
        task(id: CopyFlashKey(active: flag.wrappedValue, token: token)) {
            guard flag.wrappedValue else { return }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            flag.wrappedValue = false
        }
    }

    func resetCopyFlash<Value: Equatable>(_ value: Binding<Value?>, after delay: Duration = .seconds(1.2)) -> some View {
        task(id: value.wrappedValue) {
            guard let current = value.wrappedValue else { return }
            try? await Task.sleep(for: delay)
            if !Task.isCancelled, value.wrappedValue == current { value.wrappedValue = nil }
        }
    }
}

private struct CopyFlashKey: Equatable {
    let active: Bool
    let token: UInt64
}

/// The window's notices (`FleetStore.notices`), newest at the bottom, at the bottom-trailing corner of
/// the window. Each acts on the store that holds it.
struct ToastOverlay: View {
    let store: RavineStore

    @Environment(\.fleet) private var fleet

    var body: some View {
        let notices = fleet?.notices ?? store.toasts.items.map { FleetNotice(host: store.host, item: $0) }

        VStack(alignment: .trailing, spacing: 8) {
            ForEach(notices) { notice in
                ToastCard(store: fleet?.store(for: notice.host) ?? store, item: notice.item)
                    .transition(.opacity.combined(with: .offset(y: 6)))
            }
        }
        .padding(16)
        .ravineAnimation(Motion.select, value: notices.map(\.id))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.toastOverlay)
        .accessibilityLabel("Notices")
    }
}

/// One notice: its mark, its text, a text to copy or a button when it has one, and a close
/// button. A notice that only informs goes on its own after a while; one with something to
/// copy, a button or a failure stays until it is closed, and none goes while the pointer is on it.
private struct ToastCard: View {
    let store: RavineStore
    let item: ToastItem

    @State private var copied = false
    @State private var hovering = false
    @Environment(\.palette) private var palette

    private static let width: CGFloat = 360
    private static let lifetime: Duration = .seconds(6)

    private var goesOnItsOwn: Bool {
        (item.kind == .info || item.kind == .success) && item.detail == nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 16, height: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(item.message)
                    .font(.ravine(.body))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let detail = item.detail {
                    detailRow(detail)
                }
                if case .paused(let computer) = item.about {
                    resumeButton(computer)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            IconButton(symbol: "xmark", title: "Close", compact: true) {
                store.dismissToast(item.id)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 8)
        .frame(width: Self.width)
        .machinedPopover()
        .accessibilityElement(children: .contain)
        .onHover { hovering = $0 }
        // The wait starts again each time the pointer leaves.
        .task(id: hovering) {
            guard goesOnItsOwn, !hovering else { return }
            try? await Task.sleep(for: Self.lifetime)
            guard !Task.isCancelled else { return }
            store.dismissToast(item.id)
        }
        .resetCopyFlash($copied)
    }

    /// Resumes the computer the notice tells was paused. The notice goes once it runs.
    private func resumeButton(_ id: UInt64) -> some View {
        let history = store.projection?.history
        let computer = store.projection?.computer(id)
        let ready = computer?.state == .paused && computer?.op == nil && store.actions[.computer(id)] == nil
        return ActionButton(title: UserAction.Kind.resume.title, symbol: "play", size: .compact) {
            _ = store.submit(.resume(computer: id), history: history)
        }
        .disabled(!ready || !store.connectionState.isLive)
    }

    private func detailRow(_ detail: ToastItem.CopyableDetail) -> some View {
        HStack(spacing: 6) {
            Text(detail.text)
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 6)
            ActionButton(title: copied ? "Copied" : "Copy", symbol: copied ? "checkmark" : "doc.on.doc", size: .compact) {
                Clipboard.copy(detail.text)
                copied = true
            }
            .help("Copy \(detail.title.lowercased())")
            .accessibilityLabel("Copy \(detail.title.lowercased())")
        }
        .padding(.leading, 8)
        .padding(.trailing, 3)
        .frame(height: Metrics.regularHeight)
        .machinedRecess()
    }

    private var symbol: String {
        switch item.kind {
        case .info: "info.circle"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch item.kind {
        case .info, .warning: palette.ink2
        case .success: palette.emerald
        case .error: palette.crimson
        }
    }
}
