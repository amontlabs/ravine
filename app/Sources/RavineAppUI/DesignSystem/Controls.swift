import AppKit
import Observation
import SwiftUI

// MARK: - Hairline and surfaces

/// A divider exactly one device pixel thick. Without a color it takes the palette's `line`.
struct Hairline: View {
    var color: Color?
    var vertical: Bool = false

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let thickness = 1 / max(displayScale, 1)
        Rectangle()
            .fill(color ?? palette.line)
            .frame(width: vertical ? thickness : nil, height: vertical ? nil : thickness)
            .accessibilityHidden(true)
    }
}

/// A fill and its one-pixel border, drawn with the same continuous shape.
struct Surface<Content: View>: View {
    /// How far a surface sits from the window: `canvas` is the window itself, `plane` a region
    /// of it and `elevated` a card or a control on either.
    enum Level: Sendable { case canvas, plane, elevated }

    var level: Level = .elevated
    var radius: CGFloat = Metrics.Radius.inset
    /// A surface at `canvas` level has no border unless asked.
    var bordered: Bool = true
    @ViewBuilder var content: Content

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background {
            shape
                .fill(fill)
                .overlay(shape.strokeBorder(bordered ? stroke : .clear, lineWidth: 1 / max(displayScale, 1)))
        }
    }

    private var fill: Color {
        switch level {
        case .canvas: palette.canvas
        case .plane: palette.plane
        case .elevated: palette.elevated
        }
    }

    private var stroke: Color {
        level == .elevated ? palette.lineStrong : palette.line
    }
}

// MARK: - Focus ring

/// Whether the person is moving through the app with the keyboard. A click on a control gives it
/// focus as Tab does, but only Tab and the arrow keys should show where that focus is: a mouse
/// press turns the rings off and one of those keys turns them back on.
@MainActor @Observable
final class KeyboardFocusTracker {
    static let shared = KeyboardFocusTracker()

    private(set) var isKeyboardNavigating = false {
        didSet {
            // AppKit views that draw their own ring listen for this instead of observing.
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    /// Posted on the main thread whenever `isKeyboardNavigating` changes.
    static let didChangeNotification = Notification.Name("RavineKeyboardFocusTrackerDidChange")

    @ObservationIgnored private var monitor: Any?

    private init() {}

    /// Starts watching events, and drops every repeat of a held key that would act (`KeyRepeat`)
    /// before a button, a field or a menu sees it. The app calls it as it starts, so the first Tab of
    /// a fresh window already counts; calling it again does nothing.
    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { event in
            // Only plain values leave the event: it is not Sendable.
            let (type, keyCode) = Self.values(of: event)
            let press = type == .keyDown ? KeyRepeat.Press(event) : nil
            // A local monitor runs on the main thread, where AppKit delivers events.
            let dropped = MainActor.assumeIsolated {
                KeyboardFocusTracker.shared.note(type: type, keyCode: keyCode)
                return press.map { KeyRepeat.acts($0, in: NSApp.window(withWindowNumber: $0.windowNumber)) } ?? false
            }
            return dropped ? nil : event
        }
    }

    /// The type of an event and, for a key event only, its key. `keyCode` exists only on a key
    /// event: AppKit raises an exception when it is read on a mouse event.
    nonisolated static func values(of event: NSEvent) -> (NSEvent.EventType, UInt16?) {
        let type = event.type
        return (type, type == .keyDown ? event.keyCode : nil)
    }

    /// Takes one event: a mouse press turns the rings off, Tab or an arrow key turns them on.
    /// `keyCode` is the key of a key event and nil for any other event.
    func note(type: NSEvent.EventType, keyCode: UInt16?) {
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if isKeyboardNavigating { isKeyboardNavigating = false }
        case .keyDown:
            if let keyCode, Self.navigationKeys.contains(keyCode), !isKeyboardNavigating {
                isKeyboardNavigating = true
            }
        default:
            break
        }
    }

    /// Tab, and the left, right, down and up arrows.
    static let navigationKeys: Set<UInt16> = [48, 123, 124, 125, 126]
}

/// The keyboard focus ring of the family: 1.5pt, 1pt outside the control it rings. By default
/// it shows only while the person moves with the keyboard, never after a click; a text field
/// sets `keyboardOnly` to false so its ring shows while typing in it, however it got focus.
struct FocusRing: View {
    let visible: Bool
    let radius: CGFloat
    var keyboardOnly: Bool = true

    @Environment(\.palette) private var palette

    private let outset: CGFloat = 2.5

    var body: some View {
        let shown = visible && (!keyboardOnly || KeyboardFocusTracker.shared.isKeyboardNavigating)
        RoundedRectangle(cornerRadius: radius + outset, style: .continuous)
            .strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
            .padding(-outset)
            .opacity(shown ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - Busy spinner

/// A thin arc that turns once a second. Under Reduce Motion it stands still: the arc is still
/// there to say that work is under way, it just does not move. The turn is one repeating
/// animation that the render server plays, so the view's body is not evaluated on every frame.
struct BusySpinner: View {
    var size: CGFloat = 12
    /// Without a color the arc takes the foreground style it sits in.
    var color: Color?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.72)
            .stroke(color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.foreground), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .rotationEffect(.degrees(spinning ? 360 : 0))
            // Scoped to the arc: turning the spin off sets the angle back at once, which ends
            // the repeating animation instead of letting it run on.
            .animation(spinning ? .linear(duration: 1).repeatForever(autoreverses: false) : nil, value: spinning)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
            .onAppear { spinning = !reduceMotion }
            .onDisappear { spinning = false }
            .onChange(of: reduceMotion) { _, reduce in spinning = !reduce }
    }
}

/// Something under way that waits on the engine: the spinner while the app is connected. While
/// it is not, nothing is being read, so the same place holds a still ellipsis instead of a
/// spinner that would turn until the app connects again.
struct EngineBusyMark: View {
    let connected: Bool
    var size: CGFloat = 12
    var color: Color?

    var body: some View {
        if connected {
            BusySpinner(size: size, color: color)
        } else {
            Image(systemName: "ellipsis")
                .font(.system(size: size * 0.9, weight: .semibold))
                .foregroundStyle(color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.foreground))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Double clicks

/// Which button each click of a quick series belongs to. A click may take its button away, as when a
/// row is removed, and bring another under the pointer: the next click of the series was meant for
/// the first, so the other does not take it. One button takes every click of a series on itself.
struct ClickSeries {
    /// The last click of the series, its place in it and when it was made, and the button that took the
    /// first of them.
    private var last: (owner: UUID, count: Int, at: TimeInterval)?

    /// Whether the button `owner` takes click `count` of a series, made at `at` in the time of events.
    mutating func takes(count: Int, at time: TimeInterval, interval: TimeInterval, by owner: UUID) -> Bool {
        if let last, last.owner != owner, count > last.count, time > last.at, time - last.at <= interval {
            self.last = (last.owner, count, time)
            return false
        }
        last = (owner, count, time)
        return true
    }

    @MainActor private static var shared = ClickSeries()

    /// `takes` for the event being handled. Anything but a click of the mouse, a key or VoiceOver among
    /// them, acts on what it is on.
    @MainActor static func takesEvent(by owner: UUID) -> Bool {
        guard let event = NSApp?.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown else { return true }
        // The next click of a series starts within the interval, and ends when the button is let go.
        return shared.takes(
            count: event.clickCount, at: event.timestamp, interval: 2 * NSEvent.doubleClickInterval, by: owner)
    }
}

// MARK: - Buttons

/// The one button of the app.
///
/// - `amber`: only for a decision that waits for the owner, like Allow.
/// - `primary`: an ordinary confirm, like Save, Fork or Export.
/// - `secondary`: the default, a bordered button on a surface.
/// - `destructive`: only for an action that cannot be undone: it ends or erases something.
/// - `ghost`: no fill until hovered. Toolbars and rows.
///
/// While `isBusy` the button shows a spinner over its own title, which keeps its width, and is
/// disabled for VoiceOver and the keyboard, so an action in flight is seen at once. The spinner
/// means "sent", never "done": the caller turns `isBusy` off when the
/// engine's answer arrives, and only then shows the result.
struct ActionButton: View {
    enum Role: Sendable { case primary, secondary, destructive, ghost, amber }
    enum Size: Sendable { case regular, compact }

    let title: String
    var symbol: String?
    var role: Role = .secondary
    var size: Size = .regular
    var isBusy: Bool = false
    let action: @MainActor () -> Void

    @State private var clicks = UUID()

    var body: some View {
        Button {
            guard !isBusy, ClickSeries.takesEvent(by: clicks) else { return }
            action()
        } label: {
            ZStack {
                HStack(spacing: 6) {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: size == .compact ? 10 : 11, weight: .medium))
                            .accessibilityHidden(true)
                    }
                    Text(title)
                }
                .opacity(isBusy ? 0 : 1)
                if isBusy {
                    BusySpinner(size: size == .compact ? 10 : 12)
                }
            }
        }
        .buttonStyle(ActionButtonStyle(role: role, compact: size == .compact, iconOnly: false, isBusy: isBusy))
        .focusEffectDisabled()
        .disabled(isBusy)
        .accessibilityValue(isBusy ? "In progress" : "")
    }
}

/// A square button for one symbol, with a tooltip and a spoken title.
struct IconButton: View {
    let symbol: String
    /// Read by VoiceOver and shown as the tooltip.
    let title: String
    var compact: Bool = false
    /// Held down: a toggle that is on.
    var isOn: Bool = false
    /// What it does is under way: a spinner in place of the symbol, and no click.
    var isBusy: Bool = false
    let action: @MainActor () -> Void

    @State private var clicks = UUID()

    var body: some View {
        Button {
            if ClickSeries.takesEvent(by: clicks) { action() }
        } label: {
            ZStack {
                Image(systemName: symbol)
                    .font(.system(size: compact ? 11 : 13, weight: .medium))
                    .opacity(isBusy ? 0 : 1)
                    .accessibilityHidden(true)
                if isBusy {
                    BusySpinner(size: compact ? 10 : 12)
                }
            }
        }
        .buttonStyle(ActionButtonStyle(role: .ghost, compact: compact, iconOnly: true, isBusy: isBusy, isOn: isOn))
        .focusEffectDisabled()
        .disabled(isBusy)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(isBusy ? "In progress" : "")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Holds the hover state, which a `ButtonStyle` cannot hold itself.
struct ActionButtonStyle: ButtonStyle {
    let role: ActionButton.Role
    var compact: Bool = false
    var iconOnly: Bool = false
    var isBusy: Bool = false
    var isOn: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        ActionButtonBody(
            configuration: configuration,
            role: role,
            compact: compact,
            iconOnly: iconOnly,
            isBusy: isBusy,
            isOn: isOn
        )
    }
}

private struct ActionButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let role: ActionButton.Role
    let compact: Bool
    let iconOnly: Bool
    let isBusy: Bool
    let isOn: Bool

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    private var hovered: Bool { isEnabled && hovering }
    private var pressed: Bool { isEnabled && configuration.isPressed }

    var body: some View {
        let height = Metrics.controlHeight(compact: compact)
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .font(.ravine(Metrics.controlTextSize(compact: compact), weight: .medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(foreground)
            .padding(.horizontal, iconOnly ? 0 : (compact ? 8 : 12))
            .frame(width: iconOnly ? height : nil, height: height)
            .background {
                MachinedBackground(fill: baseFill, layers: edges, radius: Metrics.Radius.control)
                    .overlay(shape.fill(stateFill))
            }
            .offset(y: pressed && role != .ghost ? 0.5 : 0)
            .overlay {
                FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control)
            }
            .contentShape(shape)
            // A busy button is disabled but not dimmed: it is working, not unavailable.
            .opacity(isEnabled || isBusy ? 1 : Metrics.disabledOpacity)
            .onHover { hovering = $0 }
            .ravineAnimation(Motion.hover, value: hovered)
    }

    private var foreground: Color {
        switch role {
        case .amber: palette.onAmber
        case .primary: palette.invInk
        case .secondary: palette.ink
        case .destructive: .white
        case .ghost: (hovered || pressed || isOn) ? palette.ink : palette.ink2
        }
    }

    /// The machined surface of each role: a raised `e3` button, the inverted primary, the danger
    /// fill, and a ghost that only takes a surface when hovered or held.
    private var baseFill: Color {
        switch role {
        case .amber: palette.amber
        case .primary: palette.inv
        case .secondary: (hovered && !pressed) ? palette.e4 : palette.e3
        case .destructive: palette.dangerBg
        case .ghost: isOn || pressed ? palette.e4 : (hovered ? palette.e3 : .clear)
        }
    }

    private var edges: [ShadowLayer] {
        switch role {
        case .secondary:
            pressed ? palette.shadow(.pressed) : palette.shadow(.spec) + palette.shadow(.lip) + palette.shadow(.contact)
        case .primary, .destructive, .amber: palette.shadow(.primaryLip)
        case .ghost: isOn || pressed ? palette.shadow(.pressed) : []
        }
    }

    /// Laid over the base fill while hovered or pressed. On the two solid fills the hover moves
    /// away from the text color, so the text never loses contrast.
    private var stateFill: Color {
        guard hovered || pressed else { return .clear }
        switch role {
        case .amber:
            if pressed { return .black.opacity(palette.isDark ? 0.16 : 0.20) }
            return palette.isDark ? .white.opacity(0.12) : .black.opacity(0.10)
        case .primary:
            return palette.isDark
                ? .black.opacity(pressed ? 0.20 : 0.10)
                : .white.opacity(pressed ? 0.24 : 0.14)
        case .secondary, .ghost:
            // Their surface itself changes with the state (`baseFill`).
            return .clear
        case .destructive:
            return .black.opacity(pressed ? 0.20 : 0.12)
        }
    }
}

// MARK: - Text field

/// The shell every field shares: height, fill, border and focus ring. The text itself is drawn
/// by whoever fills it, so a plain field and a secret field look the same.
struct FieldShell<Content: View>: View {
    var compact: Bool = false
    var height: CGFloat? = nil
    /// An SF Symbol shown before the text, like `magnifyingglass`.
    var symbol: String?
    var isFocused: Bool
    /// True for a shell that is a button, which rings only while the person moves with the
    /// keyboard; a text field's rings while it is typed in, however it got focus.
    var keyboardOnly: Bool = false
    @ViewBuilder var content: Content

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: compact ? 10 : 11, weight: .medium))
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)
            }
            content
        }
        .padding(.horizontal, compact ? 7 : 9)
        .frame(height: height ?? Metrics.controlHeight(compact: compact))
        .machinedRecess()
        .overlay(shape.strokeBorder(palette.highContrast ? palette.lineStrong : .clear, lineWidth: 1 / max(displayScale, 1)))
        .overlay {
            FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control, keyboardOnly: keyboardOnly)
        }
        .contentShape(shape)
        .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
        .ravineAnimation(Motion.hover, value: isFocused)
    }
}

/// The one single-line text field of the app. 28pt tall, or 22pt when compact. The placeholder
/// is drawn here, not by the system, so its color is the same in every state. For a value that
/// must not be shown, use `SecureSecretField`, never this one.
struct RavineTextField: View {
    let placeholder: String
    @Binding var text: String
    var compact: Bool = false
    var height: CGFloat? = nil
    var fontSize: CGFloat? = nil
    var monospaced: Bool = false
    var symbol: String?
    var leadingPrefix: String? = nil
    /// Shows a button that empties the field while it has text.
    var clearable: Bool = false
    var showsClearButton: Bool = false
    var clearAccessibilityLabel: String = "Clear"
    var trailingBadge: String? = nil
    var chromeless: Bool = false
    var focusOnAppear: Bool = false
    var externalFocus: FocusState<Bool>.Binding? = nil
    var focusTrigger: UUID? = nil
    /// When true, Escape blurs this field without closing the enclosing dock (`index.html:3705-3707`).
    var blurOnEscape: Bool = false
    var accessibilityLabel: String? = nil
    /// Set on the text field alone, not on its Clear button.
    var accessibilityIdentifier: String?
    var onDeleteWhenEmpty: (@MainActor () -> Void)? = nil
    var onArrowMove: (@MainActor (Int) -> Void)? = nil
    var onEscape: (@MainActor () -> Bool)? = nil
    var onSubmit: (@MainActor () -> Void)?

    @FocusState private var internalFocused: Bool
    @Environment(\.palette) private var palette

    private var focusBinding: FocusState<Bool>.Binding { externalFocus ?? $internalFocused }
    private var isFocused: Bool { focusBinding.wrappedValue }

    private func setFocused(_ value: Bool) {
        focusBinding.wrappedValue = value
    }

    private var resolvedFont: Font {
        if let fontSize {
            return monospaced ? RavineFonts.monoFont(size: fontSize) : RavineFonts.font(size: fontSize)
        }
        let size = Metrics.controlTextSize(compact: compact)
        return monospaced ? .ravineMono(size) : .ravine(size)
    }

    @ViewBuilder
    private var innerContent: some View {
        HStack(spacing: 0) {
            if let leadingPrefix {
                Text(leadingPrefix)
                    .foregroundStyle(palette.ink3)
            }
            ZStack(alignment: .leading) {
                if text.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .focused(focusBinding)
                    .onSubmit { onSubmit?() }
                    .onKeyPress(.delete, phases: .down) { _ in
                        guard text.isEmpty, let onDeleteWhenEmpty else { return .ignored }
                        onDeleteWhenEmpty()
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        guard let onArrowMove else { return .ignored }
                        onArrowMove(1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        guard let onArrowMove else { return .ignored }
                        onArrowMove(-1)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        if let onEscape, onEscape() { return .handled }
                        guard blurOnEscape else { return .ignored }
                        setFocused(false)
                        ShellState.releaseDismissedPanelFocus()
                        return .handled
                    }
                    .accessibilityLabel(accessibilityLabel ?? placeholder)
                    .accessibilityIdentifier(ifSet: accessibilityIdentifier)
            }
        }
        .font(resolvedFont)
        if (clearable || showsClearButton), !text.isEmpty {
            IconButton(symbol: "xmark.circle.fill", title: clearAccessibilityLabel, compact: true) {
                text = ""
                setFocused(true)
            }
        }
        if let trailingBadge {
            Keycap(text: trailingBadge)
        }
    }

    var body: some View {
        Group {
            if chromeless {
                HStack(spacing: 10) {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.ink3)
                            .accessibilityHidden(true)
                    }
                    innerContent
                }
            } else {
                FieldShell(compact: compact, height: height, symbol: symbol, isFocused: isFocused) {
                    innerContent
                }
            }
        }
        .onTapGesture { setFocused(true) }
        .onAppear {
            if focusOnAppear { setFocused(true) }
        }
        .onChange(of: focusTrigger) { _, trigger in
            if trigger != nil { setFocused(true) }
        }
    }
}

// MARK: - Small texts

/// A workbench `.sh` uppercase tracked section title (`10.5pt medium, 0.95 tracking`) shared
/// across inspectors, docks, and panels, with optional mono count/detail and trailing controls.
struct WorkbenchSectionTitle<Trailing: View>: View {
    let title: String
    var count: Int? = nil
    var detail: String? = nil
    @ViewBuilder var trailing: Trailing

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(RavineFonts.font(size: 10.5, weight: .medium))
                .textCase(.uppercase)
                .tracking(0.95)
                .foregroundStyle(palette.ink3)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            if let count {
                Text(verbatim: WorkbenchFormat.number(count))
                    .font(RavineFonts.monoFont(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
            }
            if let detail {
                Text(detail)
                    .font(.ravineMono(.caption))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if Trailing.self != EmptyView.self {
                Spacer(minLength: 0)
                trailing
            }
        }
    }
}

extension WorkbenchSectionTitle where Trailing == EmptyView {
    init(_ title: String, count: Int? = nil, detail: String? = nil) {
        self.init(title: title, count: count, detail: detail) { EmptyView() }
    }

    init(title: String, count: Int? = nil, detail: String? = nil) {
        self.init(title: title, count: count, detail: detail) { EmptyView() }
    }
}

/// A section title in capitals. Write the text in sentence case; it is set in capitals and
/// VoiceOver reads the original. It is a heading for VoiceOver.
struct SectionHeader<Trailing: View>: View {
    let title: String
    var color: Color?
    @ViewBuilder var trailing: Trailing

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.ravine(.caption, weight: .semibold))
                .textCase(.uppercase)
                .tracking(Metrics.capsTracking)
                .foregroundStyle(color ?? palette.ink3)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            trailing
        }
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(_ title: String, color: Color? = nil) {
        self.init(title: title, color: color) { EmptyView() }
    }
}

/// A keyboard shortcut, written as the keys are named on the Mac: `⌘K`.
struct Keycap: View {
    let text: String

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        Text(text)
            .font(RavineFonts.monoFont(size: DesignTokens.FontSize.micro, weight: .medium))
            .foregroundStyle(palette.ink3)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 4)
            .frame(minWidth: 16, minHeight: 16)
            .overlay(shape.strokeBorder(palette.line2, lineWidth: 1 / max(displayScale, 1)))
    }
}

/// A short tag: a record line's number, a state, a count.
struct StatusBadge: View {
    /// `opinion` is for what an extension thinks, and for nothing Ravine saw itself.
    enum Tone: Sendable { case neutral, alert, attention, positive, opinion }

    let text: String
    var tone: Tone = .neutral
    var mono: Bool = true
    /// A solid fill, for the one badge among several that is lit.
    var filled: Bool = false

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        Text(text)
            .font(mono ? .ravineMono(.small, weight: .medium) : .ravine(.caption, weight: .medium))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .frame(minWidth: 16, minHeight: 16)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(stroke, lineWidth: 1 / max(displayScale, 1)))
    }

    private var foreground: Color {
        switch tone {
        case .neutral: filled ? palette.canvas : palette.ink2
        case .alert: filled ? palette.onCrimson : palette.crimsonText
        case .attention: filled ? palette.onAmber : palette.amberText
        case .positive: filled ? palette.canvas : palette.emeraldText
        case .opinion: filled ? palette.onOpinion : palette.opinionText
        }
    }

    private var fill: Color {
        switch tone {
        case .neutral: filled ? palette.ink : palette.hover
        case .alert: filled ? palette.crimson : palette.crimsonWash
        case .attention: filled ? palette.amber : palette.amberWash
        case .positive: filled ? palette.emerald : palette.emeraldWash
        case .opinion: filled ? palette.opinion : palette.opinionWash
        }
    }

    private var stroke: Color {
        tone == .neutral && !filled ? palette.line : .clear
    }
}
