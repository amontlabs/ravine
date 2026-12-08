import AppKit
import SwiftUI

/// Bottom-trailing toast stack (surface S5).
///
/// Renders up to 3 visible cards at `320pt` width, prioritizing sticky cards (errors, copyable
/// placeholders, and live Undo notices) over transient info/success cards. Never steals focus.
public struct ToastOverlayView: View {
    public let store: StudioStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(store: StudioStore) {
        self.store = store
    }

    private var visibleToasts: [ToastMessage] {
        let all = store.toasts
        guard all.count > 3 else { return all }
        let sticky = all.filter(\.isSticky)
        let transient = all.filter { !$0.isSticky }
        let pickedSticky = Array(sticky.suffix(3))
        let remaining = max(0, 3 - pickedSticky.count)
        let pickedTransient = Array(transient.suffix(remaining))
        let pickedIds = Set(pickedSticky.map(\.id)).union(pickedTransient.map(\.id))
        return all.filter { pickedIds.contains($0.id) }
    }

    private var topUndoToastId: UInt64? {
        store.toasts.reversed().first {
            $0.undoAction != nil && $0.historyEpoch == store.historyEpoch
        }?.id
    }

    public var body: some View {
        VStack(alignment: .trailing, spacing: Space.sm) {
            ForEach(visibleToasts) { toast in
                ToastCardView(
                    toast: toast,
                    store: store,
                    isTopUndo: toast.id == topUndoToastId
                )
                .transition(toastTransition)
            }
        }
        .frame(width: StudioMetrics.toastWidth, alignment: .trailing)
        .padding(Space.lg)
        .studioAnimation(.modalIn, value: visibleToasts.map(\.id))
    }

    private var toastTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .opacity.combined(with: .move(edge: .bottom)),
            removal: .opacity
        )
    }
}

private struct ToastCardView: View {
    let toast: ToastMessage
    let store: StudioStore
    let isTopUndo: Bool

    @State private var isHovered = false
    @State private var remainingSeconds: TimeInterval = 4.0
    @State private var copied = false
    @State private var isRunningUndo = false

    @Environment(\.palette) private var palette

    private var hasUndo: Bool {
        toast.undoAction != nil
    }

    private var isUndoCurrent: Bool {
        toast.historyEpoch == store.historyEpoch
    }

    private var hasActionRow: Bool {
        toast.copyableText != nil || hasUndo
    }

    var body: some View {
        HStack(alignment: .top, spacing: Space.sm) {
            StudioIcon(statusSymbol, size: .md)
                .foregroundStyle(statusColor)
                .frame(width: 16, height: 20, alignment: .center)

            VStack(alignment: .leading, spacing: Space.sm) {
                Text(toast.text)
                    .studioFont(.body)
                    .foregroundStyle(palette.ink)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if hasActionRow {
                    actionRow
                }
            }

            SiloIconButton(
                symbol: "xmark",
                title: "Dismiss",
                compact: true
            ) {
                withStudioAnimation(.modalOut) {
                    store.dismissToast(toast.id)
                }
            }
            .padding(.top, -Space.xxs)
            .padding(.trailing, -Space.xs)
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.md)
        .frame(width: StudioMetrics.toastWidth, alignment: .leading)
        .studioElevated(cornerRadius: Radius.card)
        .onHover { hovering in
            isHovered = hovering
        }
        .task(id: isHovered) {
            guard !toast.isSticky, !isHovered else { return }
            let started = Date()
            let waitSeconds = max(0.5, remainingSeconds)
            do {
                try await Task.sleep(for: .seconds(waitSeconds))
                guard !Task.isCancelled else { return }
                withStudioAnimation(.modalOut) {
                    store.dismissToast(toast.id)
                }
            } catch {
                let elapsed = Date().timeIntervalSince(started)
                remainingSeconds = max(0.5, remainingSeconds - elapsed)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityPrefix + toast.text)
    }

    @ViewBuilder
    private var actionRow: some View {
        HStack(spacing: Space.sm) {
            if let copyText = toast.copyableText {
                SiloButton(
                    title: copied ? "Copied" : copyButtonTitle(for: copyText),
                    symbol: copied ? "checkmark" : "doc.on.doc",
                    role: .secondary,
                    size: .compact
                ) {
                    copyPlaceholder(copyText)
                }
                .studioAnimation(.tactile, value: copied)
            }

            if let undoAction = toast.undoAction {
                HStack(spacing: Space.xs) {
                    SiloButton(
                        title: toast.undoTitle ?? "Undo",
                        role: .secondary,
                        size: .compact,
                        isBusy: isRunningUndo
                    ) {
                        runUndo(undoAction)
                    }
                    .disabled(!isUndoCurrent)

                    if isTopUndo && isUndoCurrent {
                        SiloKeycap(text: "⌘Z")
                    }
                }
            }
        }
    }

    private var statusSymbol: String {
        switch toast.kind {
        case .info: "info.circle"
        case .success: "checkmark.circle"
        case .error: "exclamationmark.circle"
        }
    }

    private var statusColor: Color {
        switch toast.kind {
        case .info: palette.ink2
        case .success: palette.emerald
        case .error: palette.crimson
        }
    }

    private var accessibilityPrefix: String {
        switch toast.kind {
        case .info: ""
        case .success: "Done: "
        case .error: "Error: "
        }
    }

    private func copyButtonTitle(for value: String) -> String {
        let preview = value.count > 16 ? String(value.prefix(15)) + "…" : value
        return "Copy \(preview)"
    }

    private func copyPlaceholder(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            copied = false
        }
    }

    private func runUndo(_ action: HistoryRevertCall) {
        guard isUndoCurrent, !isRunningUndo else { return }
        isRunningUndo = true
        Task {
            await store.runNonDestructiveRevert(action)
            withStudioAnimation(.modalOut) {
                store.dismissToast(toast.id)
            }
        }
    }
}
