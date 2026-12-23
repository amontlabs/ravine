import AppKit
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

// MARK: - Copy with places in it

enum CopyTemplate {
    /// `fill("Let {computer} reach port {port}", ["computer": "dev-box", "port": "1"])`. A value is
    /// written as it is: one that holds `{port}`, as a file's name may, is not filled in turn.
    static func fill(_ template: String, _ values: [String: String]) -> String {
        var out = ""
        var rest = template[...]
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            rest = rest[open...]
            let inside = rest.dropFirst()
            if let close = inside.firstIndex(of: "}"), let value = values[String(inside[..<close])] {
                out += value
                rest = inside[inside.index(after: close)...]
            } else {
                out += "{"
                rest = inside
            }
        }
        return out + rest
    }
}

// MARK: - Answers that take no click while their row moves

/// When the answers of a row that waits for the owner take a click. Programs in a computer decide
/// when such rows come, go and change place, and a person needs longer than that to see it: a row
/// takes clicks once it has stood where it is for `wait`, so a click lands on the row it was
/// aimed at or on none.
struct RowStanding: Equatable {
    static let wait: Duration = .milliseconds(700)

    /// Where the row was last drawn; nil before it is drawn once.
    private var place: CGFloat?
    /// Since when it stands there: from its first moment, before it is drawn once.
    private(set) var since: ContinuousClock.Instant

    init(now: ContinuousClock.Instant = .now) {
        since = now
    }

    /// Takes where the row is drawn now. Whether it was not there before.
    @discardableResult
    mutating func drawn(at y: CGFloat, now: ContinuousClock.Instant = .now) -> Bool {
        if let place, abs(place - y) < 0.5 { return false }
        place = y
        since = now
        return true
    }

    func takesClicks(now: ContinuousClock.Instant = .now) -> Bool {
        since.duration(to: now) >= Self.wait
    }
}

/// Dims what it is on, and lets no click through, while its row has not stood still (`RowStanding`).
/// The keyboard and VoiceOver answer the row they are on, wherever it moved: they do not wait.
private struct ClicksOnceStanding: ViewModifier {
    @State private var standing = RowStanding()
    @State private var takesClicks = false

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(takesClicks)
            .opacity(takesClicks ? 1 : Metrics.disabledOpacity)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).midY } action: { y in
                if standing.drawn(at: y) { takesClicks = false }
            }
            .task(id: standing.since) {
                do { try await Task.sleep(until: standing.since + RowStanding.wait, clock: .continuous) } catch { return }
                if standing.takesClicks() { takesClicks = true }
            }
    }
}

extension View {
    func clicksOnceStanding() -> some View { modifier(ClicksOnceStanding()) }
}

// MARK: - Texts of any length

/// Its one view, a scroll view, as high as what it scrolls and never higher than it is offered: what
/// stands above and under it in a panel stays in view.
struct ScrollsWhenTall: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let whole = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? whole.width, height: min(whole.height, proposal.height ?? .infinity))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

/// The inside of a dialog under its title: a form that scrolls when the panel has no room for it, what the
/// dialog says of a try, and its buttons. The last two stay in view however long the form is.
struct PanelForm<Form: View, Said: View, Footer: View>: View {
    @ViewBuilder let form: Form
    /// Nothing while there is nothing to say.
    @ViewBuilder let said: Said
    @ViewBuilder let footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollsWhenTall {
                ScrollView { form }
                    .scrollBounceBehavior(.basedOnSize)
            }
            // Around what there is to say, so that nothing is drawn while there is nothing.
            Group { said }.modifier(PanelSaid())
            Hairline()
            footer
        }
    }
}

private struct PanelSaid: ViewModifier {
    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Hairline()
            content
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
    }
}

/// A text whose length a program or a file chose: as high as it is up to `maxHeight`, and scrolled
/// past that, so that all of it can be read and what stands under it stays in reach.
struct CappedScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView(.vertical) {
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicatorsFlash(onAppear: true)
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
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

/// Why something asked for was not done, said beside the control that asked. Nothing while there is
/// nothing to say.
struct ActionProblem: View {
    let text: String?
    let top: CGFloat

    init(_ text: String?, top: CGFloat = 0) {
        self.text = text
        self.top = top
    }

    var body: some View {
        if let text {
            WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
                .padding(.top, top)
        }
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
            .onAppear { report(mounted: isPresented) }
            .onDisappear {
                ShellState.releaseOrphanedResponder()
                report(mounted: false)
            }
            .onChange(of: isPresented) { _, presented in
                if !presented, reportedMounted { ShellState.releaseOrphanedResponder() }
                report(mounted: presented)
            }
            .onChange(of: content) { previous, next in
                guard reportedMounted else { return }
                AppKitTracerBridge.shared.noteDockMounted(host: host, content: previous, mounted: false)
                AppKitTracerBridge.shared.noteDockMounted(host: host, content: next, mounted: true)
            }
    }

    /// Tells the tracer once each time the dock comes or goes.
    private func report(mounted: Bool) {
        guard mounted != reportedMounted else { return }
        reportedMounted = mounted
        AppKitTracerBridge.shared.noteDockMounted(host: host, content: content, mounted: mounted)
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

// MARK: - Window key event monitor

/// Shared AppKit local `.keyDown` monitor tied to its enclosing `NSWindow`'s key lifecycle,
/// replacing per-screen `NSViewRepresentable` monitor boilerplate.
struct WindowKeyEventMonitor: NSViewRepresentable {
    var isEnabled: Bool = true
    let handle: @MainActor (NSEvent, NSWindow) -> Bool

    @MainActor
    static func hasVisiblePopoverOrSheet(on window: NSWindow) -> Bool {
        if window.attachedSheet != nil { return true }
        return window.childWindows?.contains { child in
            child.isVisible && (child is NSPanel || NSStringFromClass(type(of: child)).contains("Popover"))
        } == true
    }

    @MainActor
    static func isTypingInField(_ window: NSWindow) -> Bool {
        let responder = window.firstResponder
        return responder is NSText || responder is NSTextField
    }

    /// The event, for whoever comes after; nil when `handle` took it, or when it is a repeat of a held
    /// key that would act. AppKit can call this monitor before the one that drops those for the app.
    @MainActor
    static func take(_ event: NSEvent, in window: NSWindow, handle: @MainActor (NSEvent, NSWindow) -> Bool) -> NSEvent? {
        if KeyRepeat.acts(KeyRepeat.Press(event), in: window) { return nil }
        return handle(event, window) ? nil : event
    }

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView(frame: .zero)
        view.isActive = isEnabled
        view.handle = handle
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.isActive = isEnabled
        view.handle = handle
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.removeMonitor()
    }

    final class MonitorView: NSView {
        var isActive = true
        var handle: (@MainActor (NSEvent, NSWindow) -> Bool)?
        nonisolated(unsafe) private var monitor: Any?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isActive, let window = self.window, window.isKeyWindow, event.window === window,
                      let handle = self.handle
                else { return event }
                return WindowKeyEventMonitor.take(event, in: window, handle: handle)
            }
        }

        fileprivate func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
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
