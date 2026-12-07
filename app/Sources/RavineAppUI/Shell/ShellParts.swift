import RavineAppCore
import SwiftUI

// MARK: - Window width environment

private struct ShellWindowWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1260
}

extension EnvironmentValues {
    /// The width of the Ravine window, measured once at the shell root so titlebar, strips and
    /// Overview share the `narrow` (1120pt) and `extraNarrow` (1024pt) breakpoints.
    var shellWindowWidth: CGFloat {
        get { self[ShellWindowWidthKey.self] }
        set { self[ShellWindowWidthKey.self] = newValue }
    }
}

// MARK: - Rows and floating panels

/// A row that is a button: a hover fill, a stronger fill while pressed or picked by the arrow
/// keys, and the family's focus ring. It never takes the keyboard, so typing stays in a field.
struct ShellRow<Label: View>: View {
    var highlighted: Bool = false
    var radius: CGFloat = Metrics.Radius.badge
    var horizontalPadding: CGFloat = 9
    let action: @MainActor () -> Void
    @ViewBuilder var label: Label

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            label
                .padding(.horizontal, horizontalPadding)
        }
        .buttonStyle(ShellRowStyle(hovered: hovering, selected: highlighted, radius: radius))
        .focusable(false)
        .onHover { hovering = $0 }
    }
}

struct ShellRowStyle: ButtonStyle {
    var hovered: Bool = false
    var selected: Bool = false
    var radius: CGFloat = Metrics.Radius.badge

    func makeBody(configuration: Configuration) -> some View {
        ShellRowBody(configuration: configuration, hovered: hovered, selected: selected, radius: radius)
    }
}

private struct ShellRowBody: View {
    let configuration: ButtonStyleConfiguration
    let hovered: Bool
    let selected: Bool
    let radius: CGFloat

    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        configuration.label
            .foregroundStyle(palette.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(fill))
            .contentShape(shape)
            .ravineAnimation(Motion.hover, value: hovered)
    }

    private var fill: Color {
        if configuration.isPressed || selected { return palette.e4 }
        return hovered ? palette.e4 : .clear
    }
}

/// Holds the keyboard for a layer that has no field to put it in, so that the key handlers of
/// the views around it run. It sits beside the layer's controls and never around them.
struct KeyFocusSink: View {
    let focus: FocusState<Bool>.Binding

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .focusable()
            .focusEffectDisabled()
            .focused(focus)
            .accessibilityHidden(true)
    }
}

/// How a panel or the list of computers comes and goes: it fades with a 3pt pop, and the copy
/// that is going takes no clicks. The phase belongs to that one view, so a view that is fading
/// out stays closed to clicks even when the same panel or another one opens before it has finished.
struct PanelFade: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .offset(y: phase.isIdentity ? 0 : -3)
            .allowsHitTesting(phase.isIdentity)
    }
}

/// A backdrop with one machined popover panel on it. The panel hangs near the top of the window,
/// so its top edge stays put while its height changes, and is never taller than three quarters of
/// the window: a scroll view inside it gives up height first. A click on the backdrop closes it.
struct FloatingPanelLayer<Panel: View>: View {
    let width: CGFloat
    let onDismiss: @MainActor () -> Void
    /// The panel's identifier, set on the panel as one element that contains its controls.
    var accessibilityIdentifier: String? = nil
    /// What VoiceOver calls the panel.
    var accessibilityTitle: String? = nil
    var topInset: CGFloat? = nil
    var dimBackdrop: Bool = true
    @ViewBuilder let panel: Panel

    @Environment(\.palette) private var palette

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                (dimBackdrop ? Color.black.opacity(palette.isDark ? 0.30 : 0.12) : Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        AppKitTracerBridge.shared.noteBackdropTap(panel: accessibilityIdentifier)
                        onDismiss()
                    }
                    .accessibilityHidden(true)
                    .background {
                        // Lets the tracer see the backdrop from AppKit while tracing is on.
                        if AppTracer.shared.isEnabled {
                            PanelBackdropMarker(id: accessibilityIdentifier ?? "panel")
                        }
                    }

                HeightCap(cap: max((proxy.size.height * 0.75).rounded(), 0)) {
                    panel
                }
                .frame(width: min(width, max(proxy.size.width - 40, 0)))
                .clipShape(RoundedRectangle(cornerRadius: Metrics.Radius.popover, style: .continuous))
                .machinedPopover()
                .modifier(PanelIdentifier(id: accessibilityIdentifier, title: accessibilityTitle))
                .padding(.top, topInset ?? 64)
                .accessibilityAddTraits(.isModal)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
    }
}

/// Makes a panel one accessibility element that contains its controls, so its identifier names
/// the panel and is not passed down to each control in it.
private struct PanelIdentifier: ViewModifier {
    let id: String?
    let title: String?

    func body(content: Content) -> some View {
        if let id {
            content
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(id)
                .accessibilityLabel(title.map { Text($0) } ?? Text(""))
        } else {
            content
        }
    }
}

/// The title row of a floating panel, with its close button.
struct PanelHeader<Trailing: View>: View {
    let title: String
    /// Escape presses the close button, even while an AppKit field holds the keyboard.
    var closesOnEscape: Bool = true
    /// The close button's accessibility identifier.
    var closeAccessibilityIdentifier: String? = nil
    let onClose: @MainActor () -> Void
    @ViewBuilder var trailing: Trailing

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 2) {
            Text(title)
                .font(.ravine(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            trailing
            IconButton(symbol: "xmark", title: "Close (esc)") { onClose() }
                .accessibilityIdentifier(ifSet: closeAccessibilityIdentifier)
                .keyboardShortcut(closesOnEscape ? .cancelAction : nil)
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 44)
    }
}

extension PanelHeader where Trailing == EmptyView {
    init(
        title: String, closesOnEscape: Bool = true, closeAccessibilityIdentifier: String? = nil,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.init(
            title: title, closesOnEscape: closesOnEscape, closeAccessibilityIdentifier: closeAccessibilityIdentifier,
            onClose: onClose
        ) { EmptyView() }
    }
}

// MARK: - Dock and titlebar controls

struct DockColumn<Content: View>: View {
    let host: DockHost
    let content: DockContent
    /// Set to `false` while sliding shut inside `SlidingSidePanel` so tracer mount counts
    /// match `ShellState.dock(for:)` immediately without waiting for the slide to finish.
    var isPresented: Bool = true
    var drawsLeadingHairline: Bool = true
    @ViewBuilder let bodyContent: Content

    @State private var reportedMounted = false
    @Environment(\.palette) private var palette

    var body: some View {
        bodyContent
            .frame(width: DesignTokens.Layout.dockWidth)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(palette.e2)
            .overlay(alignment: .leading) {
                if drawsLeadingHairline {
                    Hairline(vertical: true).allowsHitTesting(false)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(content.isSecrets ? RavineAccessibilityID.dockSecrets : RavineAccessibilityID.dockBoundary)
            .accessibilityLabel(content.isSecrets ? "Secrets" : "Boundary")
            .onAppear {
                if isPresented, !reportedMounted {
                    reportedMounted = true
                    AppKitTracerBridge.shared.noteDockMounted(host: host, content: content, mounted: true)
                }
            }
            .onDisappear {
                ShellState.releaseOrphanedResponder()
                if reportedMounted {
                    reportedMounted = false
                    AppKitTracerBridge.shared.noteDockMounted(host: host, content: content, mounted: false)
                }
            }
            .onChange(of: isPresented) { _, presented in
                if presented, !reportedMounted {
                    reportedMounted = true
                    AppKitTracerBridge.shared.noteDockMounted(host: host, content: content, mounted: true)
                } else if !presented, reportedMounted {
                    reportedMounted = false
                    ShellState.releaseOrphanedResponder()
                    AppKitTracerBridge.shared.noteDockMounted(host: host, content: content, mounted: false)
                }
            }
            .onChange(of: content) { previous, next in
                guard reportedMounted else { return }
                AppKitTracerBridge.shared.noteDockMounted(host: host, content: previous, mounted: false)
                AppKitTracerBridge.shared.noteDockMounted(host: host, content: next, mounted: true)
            }
    }
}

/// Flat 28pt titlebar trigger matching `.home` and `.sw` in `design/workbench/index.html`:
/// no border or fill at rest, `e3` fill on hover or while its menu is open, `6pt` radius.
struct TitlebarFlatButtonStyle: ButtonStyle {
    var active: Bool = false
    var leadingPadding: CGFloat = 5
    var trailingPadding: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        TitlebarFlatBody(
            configuration: configuration,
            active: active,
            leadingPadding: leadingPadding,
            trailingPadding: trailingPadding
        )
    }

    private struct TitlebarFlatBody: View {
        let configuration: Configuration
        let active: Bool
        let leadingPadding: CGFloat
        let trailingPadding: CGFloat

        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.isFocused) private var isFocused
        @Environment(\.palette) private var palette

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
            let lit = isEnabled && (active || hovering || configuration.isPressed)
            configuration.label
                .font(.ravine(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
                .frame(height: 28)
                .background(shape.fill(lit ? palette.e3 : .clear))
                .overlay { FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control) }
                .contentShape(shape)
                .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
                .onHover { hovering = $0 }
                .ravineAnimation(Motion.hover, value: lit)
        }
    }
}

/// Raised 26pt machined titlebar/strip button matching `.btn` and `.btn.icon` in
/// `design/workbench/index.html`: `e3` at rest with `spec + lip + contact`, `e4` on hover,
/// `e4` with `pressed` shadow while held or toggled on.
struct TitlebarMachinedButtonStyle: ButtonStyle {
    var active: Bool = false
    var iconOnly: Bool = false
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        TitlebarMachinedBody(configuration: configuration, active: active, iconOnly: iconOnly, compact: compact)
    }

    private struct TitlebarMachinedBody: View {
        let configuration: Configuration
        let active: Bool
        let iconOnly: Bool
        let compact: Bool

        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.isFocused) private var isFocused
        @Environment(\.palette) private var palette

        var body: some View {
            let height: CGFloat = compact ? 22 : 26
            let radius: CGFloat = compact ? Metrics.Radius.badge : Metrics.Radius.control
            let isDown = isEnabled && (active || configuration.isPressed)
            let isHover = isEnabled && hovering && !isDown
            let fill: Color = isDown || isHover ? palette.e4 : palette.e3
            let layers: [ShadowLayer] = isDown
                ? palette.shadow(.pressed)
                : palette.shadow(.spec) + palette.shadow(.lip) + palette.shadow(.contact)

            configuration.label
                .font(RavineFonts.font(size: compact ? 12 : 12.5, weight: .medium))
                .foregroundStyle(palette.ink)
                .padding(.horizontal, iconOnly ? 0 : (compact ? 7 : 9))
                .frame(width: iconOnly ? (compact ? 22 : 28) : nil, height: height)
                .background {
                    MachinedBackground(fill: fill, layers: layers, radius: radius)
                }
                .offset(y: configuration.isPressed && isEnabled ? 0.5 : 0)
                .overlay { FocusRing(visible: isEnabled && isFocused, radius: radius) }
                .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .onHover { hovering = $0 }
                .ravineAnimation(Motion.hover, value: isHover || isDown)
        }
    }
}

struct ShellPillStyle: ButtonStyle {
    var active = false
    var resting: MachinedStyle = .button

    func makeBody(configuration: Configuration) -> some View {
        Pill(configuration: configuration, active: active, resting: resting)
    }

    private struct Pill: View {
        let configuration: Configuration
        let active: Bool
        let resting: MachinedStyle

        @Environment(\.palette) private var palette
        @Environment(\.displayScale) private var displayScale
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.isFocused) private var isFocused
        @State private var hovering = false

        private var hovered: Bool { isEnabled && hovering && !active && !configuration.isPressed }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
            configuration.label
                .font(.ravine(.small, weight: .medium))
                .foregroundStyle(active || hovered ? palette.ink : palette.ink2)
                .padding(.horizontal, 8)
                .frame(minWidth: 26)
                .frame(height: 26)
                .machined(active || configuration.isPressed ? .pressed : resting)
                .overlay {
                    if hovered {
                        shape
                            .fill(palette.hover)
                            .overlay(shape.strokeBorder(palette.lineStrong, lineWidth: 1 / max(displayScale, 1)))
                            .allowsHitTesting(false)
                    }
                }
                .overlay { FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control) }
                .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .ravineAnimation(Motion.hover, value: hovered)
        }
    }
}

/// Keeps the button's width while it confirms the copy.
struct ShellCopyPill: View {
    let text: String
    let symbol: String
    let title: String
    var maxWidth: CGFloat = 216

    @State private var copiedAt: ContinuousClock.Instant?
    @Environment(\.palette) private var palette

    private var showsLeadingSymbol: Bool {
        !symbol.isEmpty && symbol != "doc.on.doc"
    }

    var body: some View {
        Button {
            Clipboard.copy(text)
            copiedAt = .now
        } label: {
            HStack(spacing: 5) {
                if showsLeadingSymbol {
                    Image(systemName: symbol)
                        .accessibilityHidden(true)
                }
                WidthCap(max: maxWidth) {
                    Text(text)
                        .font(.ravineMono(.small))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Image(systemName: copiedAt == nil ? "doc.on.doc" : "checkmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(copiedAt == nil ? palette.ink3 : palette.ink)
                    .accessibilityHidden(true)
            }
            .opacity(copiedAt == nil ? 1 : 0)
            .overlay {
                if copiedAt != nil {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark")
                        Text("Copied").lineLimit(1)
                    }
                }
            }
        }
        .buttonStyle(ShellPillStyle(active: copiedAt != nil))
        .help(title)
        .accessibilityLabel("\(title), \(text)")
        .accessibilityValue(copiedAt == nil ? "" : "Copied")
        .task(id: copiedAt) {
            guard copiedAt != nil else { return }
            do { try await Task.sleep(for: .seconds(1.2)) }
            catch { return }
            copiedAt = nil
        }
    }
}

// MARK: - Size caps

/// Proposes at most `cap` of height to its one view and is as tall as that view answers, so a
/// panel is as tall as its content up to the cap.
struct HeightCap: Layout {
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let height = min(proposal.height ?? cap, cap)
        let size = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: height))
        return CGSize(width: size.width, height: min(size.height, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin, anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// As wide as its one view wants, between `min` and `max`, and never wider than it is offered:
/// a text in it is truncated at that width instead of running past it, even inside a view that
/// asks for its ideal size.
struct WidthCap: Layout {
    var min: CGFloat = 0
    let max: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let width = self.width(for: proposal, view: view)
        let size = view.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
        return CGSize(width: width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        let size = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: bounds.height))
        view.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY - size.height / 2), anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }

    private func width(for proposal: ProposedViewSize, view: LayoutSubview) -> CGFloat {
        let ideal = view.sizeThatFits(.unspecified).width
        let offered = proposal.width ?? .infinity
        return Swift.max(Swift.min(ideal, max, offered), Swift.min(min, offered))
    }
}
