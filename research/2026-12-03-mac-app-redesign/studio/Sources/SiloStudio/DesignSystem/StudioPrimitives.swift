import AppKit
import SwiftUI

// One family: every control shares a height (28 or 24), a radius, one hover fill, one pressed
// fill, one focus ring and one disabled opacity. A surface is told from its neighbor by a step
// in tone first, and by a one-pixel line only where two equal tones meet.

extension EnvironmentValues {
    /// One device pixel in points, for hairlines and rims.
    public var pixel: CGFloat { 1 / max(displayScale, 1) }
}

// MARK: - Hairline

/// A divider exactly one device pixel thick. Without a color it takes the palette's `line`.
public struct Hairline: View {
    private let color: Color?
    private let vertical: Bool

    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    public init(color: Color? = nil, vertical: Bool = false) {
        self.color = color
        self.vertical = vertical
    }

    public var body: some View {
        Rectangle()
            .fill(color ?? palette.line)
            .frame(width: vertical ? pixel : nil, height: vertical ? nil : pixel)
            .accessibilityHidden(true)
    }
}

// MARK: - Logo

/// The Silo mark: three open rings, in ink. It carries no accent, since every color in the app
/// has a meaning of its own.
public struct SiloLogoMark: View {
    private let size: CGFloat
    private let color: Color?

    @Environment(\.palette) private var palette

    public init(size: CGFloat = 16, color: Color? = nil) {
        self.size = size
        self.color = color
    }

    /// One ring: its radius and stroke as fractions of the mark's side, where it starts
    /// (clockwise from 3 o'clock, y down) and how far it sweeps.
    private struct Ring {
        let radius: CGFloat
        let start: CGFloat
        let sweep: CGFloat
        let opacity: Double
    }

    private static let lineWidth: CGFloat = 0.096
    private static let rings: [Ring] = [
        Ring(radius: 0.452, start: -6, sweep: 288, opacity: 0.92),
        Ring(radius: 0.288, start: 92, sweep: 266, opacity: 0.56),
        Ring(radius: 0.124, start: 190, sweep: 245, opacity: 1),
    ]

    public var body: some View {
        let ink = color ?? palette.ink
        Canvas { context, canvasSize in
            let side = min(canvasSize.width, canvasSize.height)
            let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
            let style = StrokeStyle(lineWidth: Self.lineWidth * side, lineCap: .round)
            for ring in Self.rings {
                var path = Path()
                path.addArc(
                    center: center,
                    radius: ring.radius * side,
                    startAngle: .degrees(ring.start),
                    endAngle: .degrees(ring.start + ring.sweep),
                    clockwise: false
                )
                context.stroke(path, with: .color(ink.opacity(ring.opacity)), style: style)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Focus ring

/// The keyboard focus ring of the family: 1.5pt, 1pt outside the control it rings. By default
/// it shows only while the person moves with the keyboard, never after a click; a text field
/// sets `keyboardOnly` to false so its ring shows while typing in it, however it got focus.
public struct FocusRing: View {
    private let visible: Bool
    private let radius: CGFloat
    private let keyboardOnly: Bool

    @Environment(\.palette) private var palette

    private static let outset: CGFloat = 2.5

    public init(visible: Bool, radius: CGFloat, keyboardOnly: Bool = true) {
        self.visible = visible
        self.radius = radius
        self.keyboardOnly = keyboardOnly
    }

    public var body: some View {
        let shown = visible && (!keyboardOnly || KeyboardFocusTracker.shared.isKeyboardNavigating)
        RoundedRectangle(cornerRadius: radius + Self.outset, style: .continuous)
            .strokeBorder(palette.focusRing, lineWidth: StudioMetrics.focusRingWidth)
            .padding(-Self.outset)
            .opacity(shown ? 1 : 0)
            .studioAnimation(.hover, value: shown)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - Busy marks

/// A thin arc that turns once a second. Under Reduce Motion it stands still: the arc is still
/// there to say that work is under way. The turn is one repeating animation that the render
/// server plays, so the view's body is not evaluated on every frame.
public struct BusySpinner: View {
    private let size: CGFloat
    private let color: Color?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinning = false

    /// Without a color the arc takes the foreground style it sits in.
    public init(size: CGFloat = 12, color: Color? = nil) {
        self.size = size
        self.color = color
    }

    public var body: some View {
        Circle()
            .trim(from: 0, to: 0.72)
            .stroke(
                color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.foreground),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
            )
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
public struct EngineBusyMark: View {
    private let connected: Bool
    private let size: CGFloat
    private let color: Color?

    public init(connected: Bool, size: CGFloat = 12, color: Color? = nil) {
        self.connected = connected
        self.size = size
        self.color = color
    }

    public var body: some View {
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

// MARK: - Buttons

/// The one button of the app.
///
/// - `primary`: the one confirming action of a surface. Solid ink.
/// - `secondary`: the default. A raised fill with a rim.
/// - `ghost`: no fill until hovered. Toolbars and rows.
/// - `destructive`: only for an action that ends or erases something.
///
/// No role is amber: amber marks what waits, never the button that answers it.
///
/// While `isBusy` the button shows a spinner over its own title, which keeps its width, and is
/// disabled for VoiceOver and the keyboard. The spinner means "sent", never "done": the caller
/// turns `isBusy` off when the engine's answer arrives, and only then shows the result.
public struct SiloButton: View {
    public enum Role: Sendable { case primary, secondary, ghost, destructive }
    public enum Size: Sendable { case regular, compact }

    private let title: String
    private let symbol: String?
    private let role: Role
    private let size: Size
    private let isBusy: Bool
    private let action: @MainActor () -> Void

    public init(
        title: String,
        symbol: String? = nil,
        role: Role = .secondary,
        size: Size = .regular,
        isBusy: Bool = false,
        action: @escaping @MainActor () -> Void
    ) {
        self.title = title
        self.symbol = symbol
        self.role = role
        self.size = size
        self.isBusy = isBusy
        self.action = action
    }

    public var body: some View {
        Button {
            guard !isBusy else { return }
            action()
        } label: {
            ZStack {
                HStack(spacing: 6) {
                    if let symbol {
                        StudioIcon(symbol, size: .sm)
                    }
                    Text(title)
                }
                .opacity(isBusy ? 0 : 1)
                if isBusy {
                    BusySpinner(size: IconSize.sm.points)
                }
            }
        }
        .buttonStyle(SiloButtonStyle(role: role, compact: size == .compact, isBusy: isBusy))
        .focusEffectDisabled()
        .disabled(isBusy)
        .accessibilityValue(isBusy ? "In progress" : "")
    }
}

/// A square button for one symbol, with a tooltip and a spoken title. `isOn` holds it down, for
/// a toggle that is on. `badgeCount` above zero puts a small count on its corner, like the
/// number of filters in force.
public struct SiloIconButton: View {
    private let symbol: String
    private let title: String
    private let compact: Bool
    private let isOn: Bool
    private let badgeCount: Int
    private let action: @MainActor () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    /// - Parameter title: Read by VoiceOver and shown as the tooltip. Six words or fewer.
    public init(
        symbol: String,
        title: String,
        compact: Bool = true,
        isOn: Bool = false,
        badgeCount: Int = 0,
        action: @escaping @MainActor () -> Void
    ) {
        self.symbol = symbol
        self.title = title
        self.compact = compact
        self.isOn = isOn
        self.badgeCount = badgeCount
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            StudioIcon(symbol, size: .sm)
        }
        .buttonStyle(SiloIconButtonStyle(compact: compact, isOn: isOn))
        .focusEffectDisabled()
        .overlay(alignment: .topTrailing) {
            if badgeCount > 0 {
                countBadge
                    .offset(x: Space.xs, y: -Space.xs)
                    .allowsHitTesting(false)
            }
        }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(badgeCount > 0 ? "\(badgeCount)" : "")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// Opaque, so it cuts cleanly over the corner of the button whatever is behind.
    private var countBadge: some View {
        let shape = Capsule(style: .continuous)
        return Text(badgeCount > 99 ? "99+" : "\(badgeCount)")
            .font(.system(size: 9, weight: .bold).monospacedDigit())
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 3.5)
            .frame(minWidth: 14, minHeight: 14)
            .background(shape.fill(palette.surfaceSubtle))
            .overlay(shape.strokeBorder(palette.lineStrong, lineWidth: pixel))
            .accessibilityHidden(true)
    }
}

/// Holds the hover state, which a `ButtonStyle` cannot hold itself.
struct SiloButtonStyle: ButtonStyle {
    let role: SiloButton.Role
    var compact: Bool = false
    var isBusy: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        SiloButtonBody(configuration: configuration, role: role, compact: compact, isBusy: isBusy)
    }
}

private struct SiloButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let role: SiloButton.Role
    let compact: Bool
    let isBusy: Bool

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    private var hovered: Bool { isEnabled && hovering }
    private var pressed: Bool { isEnabled && configuration.isPressed }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        configuration.label
            .font(.studio(compact ? .meta : .body, weight: .medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(foreground)
            .padding(.horizontal, compact ? Space.sm : Space.md)
            .frame(height: StudioMetrics.controlHeight(compact: compact))
            .background {
                shape
                    .fill(baseFill)
                    .shadow(color: seatShadow, radius: 1, y: 1)
                    .overlay(shape.fill(stateFill))
                    .overlay(shape.strokeBorder(rim, lineWidth: pixel))
                    .overlay(shape.strokeBorder(edgeLight, lineWidth: pixel))
            }
            .overlay {
                FocusRing(visible: isEnabled && isFocused, radius: Radius.control)
            }
            .contentShape(shape)
            // A busy button is disabled but not dimmed: it is working, not unavailable.
            .opacity(isEnabled || isBusy ? 1 : StudioMetrics.disabledOpacity)
            .scaleEffect(pressed ? StudioMetrics.pressScale : 1)
            .onHover { hovering = $0 }
            .studioAnimation(.hover, value: hovered)
            .studioAnimation(.tactile, value: pressed)
    }

    private var foreground: Color {
        switch role {
        case .primary: palette.canvas
        case .secondary: palette.ink
        case .ghost: (hovered || pressed) ? palette.ink : palette.ink2
        case .destructive: palette.crimsonText
        }
    }

    private var baseFill: Color {
        switch role {
        case .primary: palette.ink
        // Translucent in the dark, so the button sits on canvas, chrome and a dialog alike.
        case .secondary: palette.isDark ? Color.white.opacity(0.075) : Color.white
        case .ghost: .clear
        case .destructive: palette.crimsonWash
        }
    }

    /// Laid over the base fill while hovered or pressed. On the solid ink fill it moves toward
    /// the text color's opposite, so the title never loses contrast.
    private var stateFill: Color {
        guard hovered || pressed else { return .clear }
        switch role {
        case .primary:
            return palette.isDark
                ? .black.opacity(pressed ? 0.16 : 0.08)
                : .white.opacity(pressed ? 0.22 : 0.12)
        case .secondary, .ghost:
            return pressed ? palette.activeFill : palette.hover
        case .destructive:
            return pressed ? palette.crimsonStrongWash : palette.crimsonWash
        }
    }

    private var rim: Color {
        switch role {
        case .secondary: hovered ? palette.ink3.opacity(0.45) : palette.lineStrong
        case .destructive: palette.crimson.opacity(hovered ? 0.50 : 0.36)
        case .primary, .ghost: .clear
        }
    }

    /// The light a raised button catches along its top edge, fading out by its middle, and on
    /// the solid button the shade under its bottom edge.
    private var edgeLight: LinearGradient {
        let top: Color
        let bottom: Color
        switch role {
        case .primary:
            top = palette.isDark ? .white.opacity(0.95) : .white.opacity(0.20)
            bottom = palette.isDark ? .black.opacity(0.18) : .clear
        case .secondary:
            top = palette.isDark ? palette.topSpecular : .clear
            bottom = .clear
        case .destructive:
            top = palette.isDark ? palette.crimson.opacity(0.22) : .white.opacity(0.35)
            bottom = .clear
        case .ghost:
            top = .clear
            bottom = .clear
        }
        return LinearGradient(
            stops: [
                .init(color: top, location: 0),
                .init(color: top.opacity(0), location: 0.5),
                .init(color: bottom.opacity(0), location: 0.5),
                .init(color: bottom, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// The tight shadow that seats an opaque button on its surface.
    private var seatShadow: Color {
        switch role {
        case .primary: .black.opacity(palette.isDark ? 0.34 : 0.18)
        case .secondary: .black.opacity(palette.isDark ? 0.24 : 0.06)
        case .destructive: .black.opacity(palette.isDark ? 0.22 : 0.04)
        case .ghost: .clear
        }
    }
}

struct SiloIconButtonStyle: ButtonStyle {
    var compact: Bool = true
    var isOn: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        SiloIconButtonBody(configuration: configuration, compact: compact, isOn: isOn)
    }
}

private struct SiloIconButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let compact: Bool
    let isOn: Bool

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    private var hovered: Bool { isEnabled && hovering }
    private var pressed: Bool { isEnabled && configuration.isPressed }

    var body: some View {
        let side = StudioMetrics.controlHeight(compact: compact)
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        configuration.label
            .foregroundStyle(hovered || pressed || isOn ? palette.ink : palette.ink2)
            .frame(width: side, height: side)
            .background(shape.fill(fill))
            .overlay {
                FocusRing(visible: isEnabled && isFocused, radius: Radius.control)
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : StudioMetrics.disabledOpacity)
            .scaleEffect(pressed ? StudioMetrics.pressScale : 1)
            .onHover { hovering = $0 }
            .studioAnimation(.hover, value: hovered)
            .studioAnimation(.tactile, value: pressed)
    }

    private var fill: Color {
        if pressed || isOn { return palette.activeFill }
        return hovered ? palette.hover : .clear
    }
}

// MARK: - Segmented control

/// Lets a selection mark travel between options with `matchedGeometryEffect`. Under Reduce
/// Motion the mark does not travel: it fades out where it was and in where it is.
private struct GlideModifier: ViewModifier {
    let id: String
    let namespace: Namespace.ID

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion {
            content.transition(.opacity)
        } else {
            content.matchedGeometryEffect(id: id, in: namespace)
        }
    }
}

/// A segmented choice whose thumb slides. 24pt tall when compact, 28pt otherwise. The whole
/// surface is clickable and a segment keeps its width whether selected or not. It is one stop
/// of the Tab key: the arrow keys move the choice.
public struct SiloSegmentedControl<Option: Hashable & Identifiable>: View {
    private let options: [Option]
    @Binding private var selection: Option
    private let title: (Option) -> String
    private let compact: Bool

    @Namespace private var thumbSpace
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    public init(
        options: [Option],
        selection: Binding<Option>,
        title: @escaping (Option) -> String,
        compact: Bool = true
    ) {
        self.options = options
        self._selection = selection
        self.title = title
        self.compact = compact
    }

    public var body: some View {
        let track = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        HStack(spacing: Space.none) {
            ForEach(options) { option in
                Button {
                    selection = option
                } label: {
                    Text(title(option))
                }
                .buttonStyle(SegmentStyle(compact: compact, active: option == selection, thumbSpace: thumbSpace))
                .focusable(false)
                .accessibilityAddTraits(option == selection ? .isSelected : [])
            }
        }
        .frame(height: StudioMetrics.controlHeight(compact: compact))
        .background(track.fill(palette.surfaceSubtle))
        .overlay(track.strokeBorder(palette.line, lineWidth: pixel))
        .overlay {
            FocusRing(visible: isEnabled && focused, radius: Radius.control)
        }
        .fixedSize()
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        // The arrows follow the screen: in a right-to-left layout the left arrow goes forward.
        .onKeyPress(.leftArrow) { move(by: layoutDirection == .rightToLeft ? 1 : -1) }
        .onKeyPress(.rightArrow) { move(by: layoutDirection == .rightToLeft ? -1 : 1) }
        .studioAnimation(.move, value: selection)
        .accessibilityElement(children: .contain)
    }

    private func move(by step: Int) -> KeyPress.Result {
        guard !options.isEmpty else { return .ignored }
        // A selection that is not among the options goes to the end the arrow points at.
        guard let index = options.firstIndex(of: selection) else {
            selection = step > 0 ? options[options.startIndex] : options[options.index(before: options.endIndex)]
            return .handled
        }
        let next = index + step
        guard options.indices.contains(next) else { return .handled }
        selection = options[next]
        return .handled
    }
}

/// Nested radii: the thumb's radius is the track's radius minus the padding between them.
private enum SegmentMetrics {
    static let padding: CGFloat = Space.xxs
    static let thumbRadius: CGFloat = Radius.control - padding
}

private struct SegmentStyle: ButtonStyle {
    let compact: Bool
    let active: Bool
    let thumbSpace: Namespace.ID

    func makeBody(configuration: Configuration) -> some View {
        SegmentBody(configuration: configuration, compact: compact, active: active, thumbSpace: thumbSpace)
    }
}

private struct SegmentBody: View {
    let configuration: ButtonStyleConfiguration
    let compact: Bool
    let active: Bool
    let thumbSpace: Namespace.ID

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    private var hovered: Bool { isEnabled && hovering }
    private var pressed: Bool { isEnabled && configuration.isPressed }

    var body: some View {
        let thumb = RoundedRectangle(cornerRadius: SegmentMetrics.thumbRadius, style: .continuous)

        configuration.label
            .font(.studio(compact ? .meta : .body, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(active || hovered ? palette.ink : palette.ink2)
            .padding(.horizontal, compact ? 10 : Space.md)
            .frame(maxHeight: .infinity)
            .background {
                ZStack {
                    if active {
                        thumb
                            .fill(palette.thumb)
                            .shadow(color: .black.opacity(palette.isDark ? 0.32 : 0.10), radius: 1, y: 0.5)
                            .overlay(thumb.strokeBorder(palette.thumbEdge, lineWidth: pixel))
                            .overlay(thumb.strokeBorder(thumbLight, lineWidth: pixel))
                            .modifier(GlideModifier(id: "thumb", namespace: thumbSpace))
                    } else if pressed {
                        thumb.fill(palette.hover)
                    }
                }
                .padding(SegmentMetrics.padding)
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : StudioMetrics.disabledOpacity)
            .onHover { hovering = $0 }
            .studioAnimation(.hover, value: hovered)
    }

    /// The light along the top edge of the thumb, in the dark only.
    private var thumbLight: LinearGradient {
        let top = palette.isDark ? palette.topSpecular : Color.clear
        return LinearGradient(colors: [top, top.opacity(0)], startPoint: .top, endPoint: .center)
    }
}

// MARK: - Text tabs

/// Quiet horizontal text tabs with a 2pt underline that glides to the selected one. The strip
/// fills the height it is given, so the underline sits on the bottom edge of the header that
/// holds it. Tabs for which `isExtension` is true come after a short vertical hairline and take
/// indigo, the color of what an extension adds, instead of ink. The strip is one stop of the
/// Tab key: the arrow keys move the choice.
public struct SiloTextTabStrip<Option: Hashable & Identifiable>: View {
    private let options: [Option]
    @Binding private var selection: Option
    private let title: (Option) -> String
    private let isExtension: ((Option) -> Bool)?
    private let height: CGFloat

    @Namespace private var underlineSpace
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    public init(
        options: [Option],
        selection: Binding<Option>,
        title: @escaping (Option) -> String,
        isExtension: ((Option) -> Bool)? = nil,
        height: CGFloat = StudioMetrics.headerHeight
    ) {
        self.options = options
        self._selection = selection
        self.title = title
        self.isExtension = isExtension
        self.height = height
    }

    public var body: some View {
        let firstExtension = options.firstIndex { isExtension?($0) ?? false }

        HStack(spacing: Space.none) {
            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                if index == firstExtension, index > 0 {
                    Hairline(vertical: true)
                        .frame(height: 14)
                        .padding(.horizontal, Space.sm)
                }
                Button {
                    selection = option
                } label: {
                    Text(title(option))
                }
                .buttonStyle(
                    TextTabStyle(
                        active: option == selection,
                        isExtension: isExtension?(option) ?? false,
                        underlineSpace: underlineSpace
                    )
                )
                .focusable(false)
                .accessibilityAddTraits(option == selection ? .isSelected : [])
            }
        }
        .frame(height: height)
        .fixedSize(horizontal: true, vertical: false)
        .overlay {
            FocusRing(visible: isEnabled && focused, radius: Radius.control)
                .padding(.vertical, Space.sm)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.leftArrow) { move(by: layoutDirection == .rightToLeft ? 1 : -1) }
        .onKeyPress(.rightArrow) { move(by: layoutDirection == .rightToLeft ? -1 : 1) }
        .studioAnimation(.move, value: selection)
        .accessibilityElement(children: .contain)
    }

    private func move(by step: Int) -> KeyPress.Result {
        guard !options.isEmpty else { return .ignored }
        guard let index = options.firstIndex(of: selection) else {
            selection = step > 0 ? options[options.startIndex] : options[options.index(before: options.endIndex)]
            return .handled
        }
        let next = index + step
        guard options.indices.contains(next) else { return .handled }
        selection = options[next]
        return .handled
    }
}

private struct TextTabStyle: ButtonStyle {
    let active: Bool
    let isExtension: Bool
    let underlineSpace: Namespace.ID

    func makeBody(configuration: Configuration) -> some View {
        TextTabBody(
            configuration: configuration,
            active: active,
            isExtension: isExtension,
            underlineSpace: underlineSpace
        )
    }
}

private struct TextTabBody: View {
    let configuration: ButtonStyleConfiguration
    let active: Bool
    let isExtension: Bool
    let underlineSpace: Namespace.ID

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.palette) private var palette

    private var hovered: Bool { isEnabled && hovering }
    private var pressed: Bool { isEnabled && configuration.isPressed }

    var body: some View {
        configuration.label
            .font(.studio(.meta, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(foreground)
            .padding(.horizontal, Space.sm)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if active {
                    UnevenRoundedRectangle(topLeadingRadius: 1, topTrailingRadius: 1, style: .continuous)
                        .fill(isExtension ? palette.opinion : palette.ink)
                        .frame(height: 2)
                        .padding(.horizontal, Space.sm)
                        .modifier(GlideModifier(id: "underline", namespace: underlineSpace))
                }
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : StudioMetrics.disabledOpacity)
            .onHover { hovering = $0 }
            .studioAnimation(.hover, value: hovered)
    }

    private var foreground: Color {
        if active { return isExtension ? palette.opinionText : palette.ink }
        return hovered || pressed ? palette.ink : palette.ink2
    }
}

// MARK: - Text fields

/// The shell every field shares: height, well, rim and focus ring. The text itself is drawn by
/// whoever fills it, so a plain field and a secret field look the same.
public struct FieldShell<Content: View>: View {
    private let compact: Bool
    private let symbol: String?
    private let isFocused: Bool
    private let keyboardOnly: Bool
    private let content: Content

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    /// - Parameters:
    ///   - symbol: An SF Symbol shown before the text, like `magnifyingglass`.
    ///   - keyboardOnly: True for a shell that is a button, which rings only while the person
    ///     moves with the keyboard. A text field rings while it is typed in.
    public init(
        compact: Bool = false,
        symbol: String? = nil,
        isFocused: Bool,
        keyboardOnly: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.compact = compact
        self.symbol = symbol
        self.isFocused = isFocused
        self.keyboardOnly = keyboardOnly
        self.content = content()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
        let hovered = isEnabled && hovering
        let borderColor = isFocused
            ? palette.ink3.opacity(0.65)
            : (hovered ? palette.ink3.opacity(0.40) : palette.lineStrong)

        HStack(spacing: 6) {
            if let symbol {
                StudioIcon(symbol, size: .sm)
                    .foregroundStyle(isFocused ? palette.ink2 : palette.ink3)
            }
            content
        }
        .padding(.horizontal, Space.sm)
        .frame(height: StudioMetrics.controlHeight(compact: compact))
        .background(shape.fill(palette.field))
        .overlay(shape.strokeBorder(borderColor, lineWidth: pixel))
        .overlay {
            FocusRing(visible: isEnabled && isFocused, radius: Radius.control, keyboardOnly: keyboardOnly)
        }
        .contentShape(shape)
        .opacity(isEnabled ? 1 : StudioMetrics.disabledOpacity)
        .onHover { hovering = $0 }
        .studioAnimation(.hover, value: hovered)
    }
}

/// The one single-line text field of the app. 28pt tall, or 24pt when compact. The placeholder
/// is drawn here, not by the system, so its color is the same in every state. For a value that
/// must not be shown, use `SecureSecretField`, never this one.
public struct SiloTextField: View {
    private let placeholder: String
    @Binding private var text: String
    private let compact: Bool
    private let monospaced: Bool
    private let symbol: String?
    private let clearable: Bool
    private let focusOnAppear: Bool
    private let focusTrigger: Int
    private let onSubmit: (@MainActor () -> Void)?

    @FocusState private var focused: Bool
    @Environment(\.palette) private var palette

    /// - Parameters:
    ///   - clearable: Shows a button that empties the field while it has text.
    ///   - focusTrigger: Each change of this value puts the cursor in the field.
    public init(
        placeholder: String,
        text: Binding<String>,
        compact: Bool = false,
        monospaced: Bool = false,
        symbol: String? = nil,
        clearable: Bool = false,
        focusOnAppear: Bool = false,
        focusTrigger: Int = 0,
        onSubmit: (@MainActor () -> Void)? = nil
    ) {
        self.placeholder = placeholder
        self._text = text
        self.compact = compact
        self.monospaced = monospaced
        self.symbol = symbol
        self.clearable = clearable
        self.focusOnAppear = focusOnAppear
        self.focusTrigger = focusTrigger
        self.onSubmit = onSubmit
    }

    private var font: Font {
        switch (compact, monospaced) {
        case (false, false): .studio(.body)
        case (false, true): .studio(.mono)
        case (true, false): .studio(.meta)
        case (true, true): .studio(.monoMeta, weight: .regular)
        }
    }

    public var body: some View {
        FieldShell(compact: compact, symbol: symbol, isFocused: focused) {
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
                    .focused($focused)
                    .onSubmit { onSubmit?() }
                    .accessibilityLabel(placeholder)
            }
            .font(font)
            if clearable, !text.isEmpty {
                Button {
                    text = ""
                    focused = true
                } label: {
                    StudioIcon("xmark.circle.fill", size: .sm)
                }
                .buttonStyle(InlineGlyphButtonStyle())
                .focusable(false)
                .help("Clear")
                .accessibilityLabel("Clear")
            }
        }
        .onTapGesture { focused = true }
        .onAppear {
            if focusOnAppear { focused = true }
        }
        .onChange(of: focusTrigger) { _, _ in focused = true }
    }
}

/// A 16pt glyph button that sits inside a field or a chip: no fill of its own at rest, a small
/// rounded fill on hover.
private struct InlineGlyphButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        InlineGlyphButtonBody(configuration: configuration)
    }
}

private struct InlineGlyphButtonBody: View {
    let configuration: ButtonStyleConfiguration

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)
        let lit = isEnabled && (hovering || configuration.isPressed)

        configuration.label
            .foregroundStyle(lit ? palette.ink : palette.ink3)
            .frame(width: 16, height: 16)
            .background(shape.fill(configuration.isPressed ? palette.activeFill : (lit ? palette.hover : .clear)))
            .contentShape(shape)
            .onHover { hovering = $0 }
            .studioAnimation(.hover, value: lit)
    }
}

/// A single-line field for a secret, drawn like `SiloTextField`. The text is typed into a real
/// `NSSecureTextField`, which hides it, keeps it out of undo, spelling and substitutions, and
/// draws no focus ring of its own.
public struct SecureSecretField: View {
    @Binding private var text: String
    private let placeholder: String
    private let compact: Bool
    private let focusOnAppear: Bool
    private let onSubmit: (@MainActor () -> Void)?

    @State private var focused = false
    @State private var fieldBox = SecureFieldBox()
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.palette) private var palette

    public init(
        text: Binding<String>,
        placeholder: String,
        compact: Bool = false,
        focusOnAppear: Bool = false,
        onSubmit: (@MainActor () -> Void)? = nil
    ) {
        self._text = text
        self.placeholder = placeholder
        self.compact = compact
        self.focusOnAppear = focusOnAppear
        self.onSubmit = onSubmit
    }

    public var body: some View {
        FieldShell(compact: compact, symbol: nil, isFocused: focused) {
            SecureFieldRepresentable(
                text: $text,
                placeholder: placeholder,
                palette: palette,
                compact: compact,
                focusOnAppear: focusOnAppear,
                box: fieldBox,
                onSubmit: onSubmit,
                onFocusChange: { focused = $0 }
            )
            .frame(maxWidth: .infinity)
        }
        .onTapGesture { fieldBox.focus() }
        // AppKit drops the first responder of a field that is disabled without saying so.
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { focused = false }
        }
    }
}

/// Lets the shell put the cursor in the AppKit field when its padding is clicked.
@MainActor
private final class SecureFieldBox {
    weak var field: StudioSecureTextField?

    func focus() {
        guard let field, field.isEnabled else { return }
        field.window?.makeFirstResponder(field)
    }
}

/// The AppKit field. It turns off everything that would keep or change what is typed: undo,
/// spelling, substitutions and rich text.
final class StudioSecureTextField: NSSecureTextField {
    var onFocusChange: (@MainActor (Bool) -> Void)?
    var focusWhenAttached = false
    var insertionPointColor: NSColor = .textColor

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            hardenEditor()
            onFocusChange?(true)
        }
        return accepted
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard focusWhenAttached, window != nil else { return }
        focusWhenAttached = false
        // Focus moves after the view is in place: a responder change during layout is dropped.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    /// Settings of the field editor, which the window shares between its fields and which takes
    /// back its defaults each time it moves.
    func hardenEditor() {
        guard let editor = currentEditor() as? NSTextView else { return }
        editor.allowsUndo = false
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.insertionPointColor = insertionPointColor
    }
}

private struct SecureFieldRepresentable: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let palette: StudioPalette
    let compact: Bool
    let focusOnAppear: Bool
    let box: SecureFieldBox
    let onSubmit: (@MainActor () -> Void)?
    let onFocusChange: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onSubmit: onSubmit)
    }

    func makeNSView(context: Context) -> StudioSecureTextField {
        let field = StudioSecureTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.allowsEditingTextAttributes = false
        field.isAutomaticTextCompletionEnabled = false
        field.lineBreakMode = .byClipping
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.focusWhenAttached = focusOnAppear
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.stringValue = text
        box.field = field
        style(field, context: context)
        return field
    }

    func updateNSView(_ field: StudioSecureTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onSubmit = onSubmit
        box.field = field
        // Only a change from outside is written back, so typing never moves the cursor.
        if field.stringValue != text {
            field.stringValue = text
        }
        style(field, context: context)
    }

    static func dismantleNSView(_ field: StudioSecureTextField, coordinator: Coordinator) {
        field.delegate = nil
        field.onFocusChange = nil
        // The text does not outlive the field on screen.
        if let editor = field.currentEditor() as? NSTextView {
            editor.string = ""
        }
        field.stringValue = ""
    }

    private func style(_ field: StudioSecureTextField, context: Context) {
        let font = NSFont.studio(compact ? .meta : .body)
        field.font = font
        field.textColor = palette.nsInk
        field.insertionPointColor = palette.nsInk
        // The field editor outlives a change of color scheme, so its caret is set here too.
        (field.currentEditor() as? NSTextView)?.insertionPointColor = palette.nsInk
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: palette.nsInk3, .font: font]
        )
        field.isEnabled = context.environment.isEnabled
        field.setAccessibilityLabel(placeholder)
        field.onFocusChange = onFocusChange
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var onSubmit: (@MainActor () -> Void)?

        init(text: Binding<String>, onSubmit: (@MainActor () -> Void)?) {
            self.text = text
            self.onSubmit = onSubmit
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            (notification.object as? StudioSecureTextField)?.hardenEditor()
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            (notification.object as? StudioSecureTextField)?.onFocusChange?(false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // Without a submit action Return is left to the window, so a dialog can take it.
            guard commandSelector == #selector(NSResponder.insertNewline(_:)), let onSubmit else {
                return false
            }
            onSubmit()
            return true
        }
    }
}

// MARK: - List row

private struct SiloRowHoveredKey: EnvironmentKey {
    static let defaultValue = false
}

private struct SiloRowSelectedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True inside a `SiloListRow` the pointer is over, so its content can reveal what it only
    /// shows on hover.
    public var isSiloRowHovered: Bool {
        get { self[SiloRowHoveredKey.self] }
        set { self[SiloRowHoveredKey.self] = newValue }
    }

    /// True inside a `SiloListRow` that is selected.
    public var isSiloRowSelected: Bool {
        get { self[SiloRowSelectedKey.self] }
        set { self[SiloRowSelectedKey.self] = newValue }
    }
}

/// The one selectable, hoverable row. Selection is `activeFill` in the key window and the
/// quieter `inactiveActiveFill` in a window that is not. The hover fill arrives at once and
/// fades out, so the pointer never trails a smear down a list. A row never scales on press.
///
/// With an `action` the row is a button. Without one it only shows hover and selection, for a
/// row whose clicks its container handles.
public struct SiloListRow<Content: View>: View {
    private let isSelected: Bool
    private let height: CGFloat
    private let horizontalPadding: CGFloat
    private let cornerRadius: CGFloat
    private let action: (@MainActor () -> Void)?
    private let content: Content

    public init(
        isSelected: Bool = false,
        height: CGFloat = StudioMetrics.structuredRowHeight,
        horizontalPadding: CGFloat = Space.sm,
        cornerRadius: CGFloat = Radius.control,
        action: (@MainActor () -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.isSelected = isSelected
        self.height = height
        self.horizontalPadding = horizontalPadding
        self.cornerRadius = cornerRadius
        self.action = action
        self.content = content()
    }

    public var body: some View {
        if let action {
            Button(action: action) {
                content
            }
            .buttonStyle(
                SiloRowButtonStyle(
                    isSelected: isSelected,
                    height: height,
                    horizontalPadding: horizontalPadding,
                    cornerRadius: cornerRadius
                )
            )
            .focusEffectDisabled()
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        } else {
            SiloRowChrome(
                isSelected: isSelected,
                isPressed: false,
                height: height,
                horizontalPadding: horizontalPadding,
                cornerRadius: cornerRadius
            ) {
                content
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }
}

private struct SiloRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    let height: CGFloat
    let horizontalPadding: CGFloat
    let cornerRadius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        SiloRowChrome(
            isSelected: isSelected,
            isPressed: configuration.isPressed,
            height: height,
            horizontalPadding: horizontalPadding,
            cornerRadius: cornerRadius
        ) {
            configuration.label
        }
    }
}

private struct SiloRowChrome<Label: View>: View {
    let isSelected: Bool
    let isPressed: Bool
    let height: CGFloat
    let horizontalPadding: CGFloat
    let cornerRadius: CGFloat
    @ViewBuilder var label: Label

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette

    private var hovered: Bool { isEnabled && hovering }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        label
            .environment(\.isSiloRowHovered, hovered)
            .environment(\.isSiloRowSelected, isSelected)
            .padding(.horizontal, horizontalPadding)
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
            .background(shape.fill(fill))
            .overlay {
                FocusRing(visible: isEnabled && isFocused, radius: cornerRadius)
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : StudioMetrics.disabledOpacity)
            .onHover { hovering = $0 }
            // In at once, out with a short fade.
            .animation(hovered || reduceMotion ? nil : StudioMotion.hover.animation, value: hovered)
    }

    private var fill: Color {
        if isSelected { return appearsActive ? palette.activeFill : palette.inactiveActiveFill }
        if isEnabled && isPressed { return palette.activeFill }
        return hovered ? palette.hover : .clear
    }
}

// MARK: - Split pane

/// Two panes side by side with a divider that resizes one of them. `secondary` is the pane
/// whose width the binding holds, on the edge `secondaryEdge` names; `primary` takes the rest.
/// The divider is a one-pixel hairline under an 8pt drag target with the resize cursor. The
/// width follows the pointer with no animation and stays within `minWidth...maxWidth`, and
/// never squeezes `primary` under `minPrimaryWidth`. A double click on the divider goes back to
/// `defaultWidth`. Hiding the secondary pane slides it out and gives its width to `primary`.
public struct SiloSplitPane<Primary: View, Secondary: View>: View {
    @Binding private var width: CGFloat
    private let minWidth: CGFloat
    private let maxWidth: CGFloat
    private let edge: HorizontalEdge
    private let isSecondaryVisible: Bool
    private let minPrimaryWidth: CGFloat
    private let defaultWidth: CGFloat?
    private let onDragChange: (@MainActor (Bool) -> Void)?
    private let primary: Primary
    private let secondary: Secondary

    @State private var dragStartWidth: CGFloat?
    @State private var handleHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette

    /// - Parameter onDragChange: Called with true as a drag of the divider starts and false as
    ///   it ends, for whoever needs to know a drag is in flight.
    public init(
        secondaryWidth: Binding<CGFloat>,
        minWidth: CGFloat = StudioMetrics.splitPaneMin,
        maxWidth: CGFloat = StudioMetrics.inspectorMax,
        secondaryEdge: HorizontalEdge = .trailing,
        isSecondaryVisible: Bool = true,
        minPrimaryWidth: CGFloat = 0,
        defaultWidth: CGFloat? = nil,
        onDragChange: (@MainActor (Bool) -> Void)? = nil,
        @ViewBuilder primary: () -> Primary,
        @ViewBuilder secondary: () -> Secondary
    ) {
        self._width = secondaryWidth
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.edge = secondaryEdge
        self.isSecondaryVisible = isSecondaryVisible
        self.minPrimaryWidth = minPrimaryWidth
        self.defaultWidth = defaultWidth
        self.onDragChange = onDragChange
        self.primary = primary()
        self.secondary = secondary()
    }

    public var body: some View {
        GeometryReader { proxy in
            // The most the pane may take here: its own maximum, less whatever `primary` must keep.
            let limit = max(minWidth, min(maxWidth, proxy.size.width - minPrimaryWidth))
            let shown = min(max(width, minWidth), limit)

            HStack(spacing: Space.none) {
                if isSecondaryVisible, edge == .leading {
                    pane(width: shown)
                    divider(shown: shown, limit: limit)
                }
                primary
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if isSecondaryVisible, edge == .trailing {
                    divider(shown: shown, limit: limit)
                    pane(width: shown)
                }
            }
            .studioAnimation(.move, value: isSecondaryVisible)
        }
        .clipped()
    }

    private func pane(width: CGFloat) -> some View {
        let slide: AnyTransition = reduceMotion ? .opacity : .move(edge: edge == .leading ? .leading : .trailing)
        return secondary
            .frame(width: width)
            .frame(maxHeight: .infinity)
            .transition(slide)
    }

    private func divider(shown: CGFloat, limit: CGFloat) -> some View {
        let dragging = dragStartWidth != nil
        return Hairline(
            color: dragging ? palette.ink3 : (handleHovered ? palette.lineStrong : palette.line),
            vertical: true
        )
        .overlay {
            SplitHandle(
                onBegin: {
                    dragStartWidth = shown
                    onDragChange?(true)
                },
                onDrag: { translation in
                    guard let start = dragStartWidth else { return }
                    let delta = edge == .trailing ? -translation : translation
                    let next = min(max(start + delta, minWidth), limit)
                    guard next != width else { return }
                    // One tick as the pane reaches either end of its range.
                    if next == minWidth || next == limit { StudioHaptics.levelChange() }
                    width = next
                },
                onEnd: {
                    dragStartWidth = nil
                    onDragChange?(false)
                },
                onDoubleClick: {
                    guard let defaultWidth else { return }
                    withStudioAnimation(.move) {
                        width = min(max(defaultWidth, minWidth), limit)
                    }
                },
                onHover: { handleHovered = $0 }
            )
            .frame(width: Space.sm)
        }
        // Above both panes, so the whole 8pt target takes the pointer.
        .zIndex(1)
        .transition(.opacity)
        .studioAnimation(.hover, value: handleHovered)
    }
}

private struct SplitHandle: NSViewRepresentable {
    let onBegin: @MainActor () -> Void
    let onDrag: @MainActor (CGFloat) -> Void
    let onEnd: @MainActor () -> Void
    let onDoubleClick: @MainActor () -> Void
    let onHover: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> SplitHandleView {
        let view = SplitHandleView()
        apply(to: view)
        return view
    }

    func updateNSView(_ view: SplitHandleView, context: Context) {
        apply(to: view)
    }

    private func apply(to view: SplitHandleView) {
        view.onBegin = onBegin
        view.onDrag = onDrag
        view.onEnd = onEnd
        view.onDoubleClick = onDoubleClick
        view.onHover = onHover
    }
}

/// The drag target of a split. An AppKit view, so the drag tracks the pointer one to one, the
/// resize cursor comes from a cursor rect, and a press on it never drags the window.
final class SplitHandleView: NSView {
    var onBegin: (@MainActor () -> Void)?
    var onDrag: (@MainActor (CGFloat) -> Void)?
    var onEnd: (@MainActor () -> Void)?
    var onDoubleClick: (@MainActor () -> Void)?
    var onHover: (@MainActor (Bool) -> Void)?

    private var startX: CGFloat?
    private var hoverArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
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

    override func mouseExited(with event: NSEvent) {
        // The handle stays lit through a drag that leaves it.
        if startX == nil { onHover?(false) }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        startX = event.locationInWindow.x
        onBegin?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startX else { return }
        // The cursor rect ends at the handle's edge; the drag keeps its cursor past it.
        NSCursor.resizeLeftRight.set()
        onDrag?(event.locationInWindow.x - startX)
    }

    override func mouseUp(with event: NSEvent) {
        guard startX != nil else { return }
        startX = nil
        onEnd?()
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if !inside { onHover?(false) }
        window?.invalidateCursorRects(for: self)
    }
}

// MARK: - Badge, keycap, chip

/// A short tag: a checkpoint number, a state, a count. It has no border: its fill is enough.
///
/// - `attention` is amber, for a gap or a waiting ask and nothing else.
/// - `opinion` is indigo, for what an extension thinks and nothing Silo saw itself.
/// - `inverted` is the solid ink pill of the Receipt scope (`#12 → #15`). It is used for
///   nothing else, so Receipt mode reads at a glance; it ignores the tone.
public struct SiloBadge: View {
    public enum Tone: Sendable { case neutral, positive, alert, attention, opinion }

    private let text: String
    private let tone: Tone
    private let mono: Bool
    private let inverted: Bool

    @Environment(\.palette) private var palette

    public init(text: String, tone: Tone = .neutral, mono: Bool = true, inverted: Bool = false) {
        self.text = text
        self.tone = tone
        self.mono = mono
        self.inverted = inverted
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)
        Text(text)
            .font(font)
            .foregroundStyle(foreground)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, inverted ? 8 : (mono ? 5 : 6))
            .frame(minWidth: inverted ? 20 : 18, minHeight: inverted ? 21 : 18)
            .background {
                shape
                    .fill(fill)
                    .shadow(
                        color: inverted ? .black.opacity(palette.isDark ? 0.28 : 0.10) : .clear,
                        radius: inverted ? 1.5 : 0,
                        y: inverted ? 0.5 : 0
                    )
            }
    }

    private var font: Font {
        if mono { return .studio(.monoMeta, weight: inverted ? .semibold : .medium) }
        return .studio(.section, weight: .medium)
    }

    private var foreground: Color {
        if inverted { return palette.canvas }
        switch tone {
        case .neutral: return palette.ink2
        case .positive: return palette.emeraldText
        case .alert: return palette.crimsonText
        case .attention: return palette.amberText
        case .opinion: return palette.opinionText
        }
    }

    private var fill: Color {
        if inverted { return palette.ink }
        switch tone {
        case .neutral: return palette.badgeFill
        case .positive: return palette.emeraldWash
        case .alert: return palette.crimsonWash
        case .attention: return palette.amberWash
        case .opinion: return palette.opinionWash
        }
    }
}

/// A keyboard shortcut, written as the keys are named on the Mac: `⌘K`. Quiet on purpose: it
/// is a hint beside a command, never the command.
public struct SiloKeycap: View {
    private let text: String

    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    public init(text: String) {
        self.text = text
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)
        Text(text)
            .font(.studio(.section, weight: .medium))
            .foregroundStyle(palette.ink2)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, Space.xs + 1)
            .frame(minWidth: 18, minHeight: 18)
            .background(shape.fill(palette.surfaceSubtle.opacity(0.75)))
            .overlay(shape.strokeBorder(palette.lineStrong, lineWidth: pixel))
            .accessibilityLabel(text)
    }
}

/// One filter in force, with a cross that removes it. `struck` strikes the title through, for
/// a filter that excludes what it names.
public struct SiloFilterChip: View {
    private let symbol: String?
    private let title: String
    private let struck: Bool
    private let onRemove: @MainActor () -> Void

    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    public init(
        symbol: String? = nil,
        title: String,
        struck: Bool = false,
        onRemove: @escaping @MainActor () -> Void
    ) {
        self.symbol = symbol
        self.title = title
        self.struck = struck
        self.onRemove = onRemove
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        HStack(spacing: Space.xs) {
            if let symbol {
                StudioIcon(symbol, size: .xs)
                    .foregroundStyle(palette.ink3)
            }
            Text(title)
                .font(.studio(.meta, weight: .medium))
                .strikethrough(struck)
                .foregroundStyle(struck ? palette.ink3 : palette.ink2)
                .lineLimit(1)
                .truncationMode(.middle)
            Button(action: onRemove) {
                StudioIcon("xmark", size: .xs)
            }
            .buttonStyle(InlineGlyphButtonStyle())
            .focusable(false)
            .help("Remove filter")
            .accessibilityLabel("Remove \(title)")
        }
        .padding(.leading, Space.sm)
        // The cross sits 2pt inside the chip, so its 4pt corner nests in the chip's 6pt one.
        .padding(.trailing, Space.xxs)
        .frame(height: 20)
        .background(shape.fill(palette.surfaceSubtle))
        .overlay(shape.strokeBorder(palette.line, lineWidth: pixel))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(struck ? "Excluding \(title)" : title)
    }
}

// MARK: - Status marks

/// The state of a computer, told by shape as well as by color: a filled emerald dot runs, two
/// bars are paused, a hollow ring is stopped, a broken ring is not observed, and a ring with a
/// softly pulsing center is a change in progress. Under Reduce Motion the center stays lit.
public struct ComputerStatusMark: View {
    private let state: ComputerState
    private let showsTitle: Bool

    @Environment(\.palette) private var palette

    private static let side: CGFloat = 8
    private static let stroke: CGFloat = 1.5

    public init(state: ComputerState, showsTitle: Bool = false) {
        self.state = state
        self.showsTitle = showsTitle
    }

    public var body: some View {
        HStack(spacing: 6) {
            mark
                .frame(width: Self.side, height: Self.side)
            if showsTitle {
                Text(state.title)
                    .font(.studio(.meta, weight: .medium))
                    .foregroundStyle(state == .running ? palette.ink : palette.ink2)
                    .lineLimit(1)
            }
        }
        .help(state.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.title)
    }

    @ViewBuilder private var mark: some View {
        switch state {
        case .running:
            Circle().fill(palette.emerald)
        case .paused:
            HStack(spacing: 2) {
                RoundedRectangle(cornerRadius: 0.5).fill(palette.ink2).frame(width: 2)
                RoundedRectangle(cornerRadius: 0.5).fill(palette.ink2).frame(width: 2)
            }
        case .stopped:
            Circle().strokeBorder(palette.ink2, lineWidth: Self.stroke)
        // Whether it runs is not known: the ring of a stopped computer, broken.
        case .notObserved:
            Circle().strokeBorder(palette.ink2, style: StrokeStyle(lineWidth: Self.stroke, dash: [2, 2]))
        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
            TransitionMark()
        }
    }
}

/// The ring of a change in progress, with a center that dims to 45% and back every 1.4
/// seconds. The pulse is one repeating animation that the render server plays.
private struct TransitionMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette
    @State private var pulsing = false

    var body: some View {
        ZStack {
            Circle().strokeBorder(palette.ink2, lineWidth: 1.5)
            Circle()
                .fill(palette.ink)
                .opacity(pulsing ? 0.45 : 1)
                // Turning the pulse off lights the center at once and ends the animation.
                .animation(pulsing ? .easeInOut(duration: 0.7).repeatForever(autoreverses: true) : nil, value: pulsing)
                .padding(2.5)
        }
        .onAppear { pulsing = !reduceMotion }
        .onDisappear { pulsing = false }
        .onChange(of: reduceMotion) { _, reduce in pulsing = !reduce }
    }
}

/// Whether the app is talking to Silo's engine, told by shape as well as color: a filled
/// emerald dot is live, a dashed ring that turns is syncing (it stands still under Reduce
/// Motion), and a crimson ring with a slash is not connected.
public struct ConnectionMark: View {
    private let state: EngineConnectionState

    @Environment(\.palette) private var palette

    private static let side: CGFloat = 8

    public init(state: EngineConnectionState) {
        self.state = state
    }

    /// The state in plain words: the tooltip and what VoiceOver reads. While syncing the app is
    /// already connected, so it never says it is connecting.
    private var title: String {
        switch state {
        case .live: "Engine connected"
        case .syncing: "Reading the engine's state"
        case .disconnected: "Not connected"
        }
    }

    public var body: some View {
        Group {
            switch state {
            case .live:
                Circle().fill(palette.emerald)
            case .syncing:
                TurningRing()
            case .disconnected:
                ZStack {
                    Circle().strokeBorder(palette.crimson, lineWidth: 1.5)
                    Capsule()
                        .fill(palette.crimson)
                        .frame(width: 1.5, height: Self.side + 2)
                        .rotationEffect(.degrees(45))
                }
                .clipShape(Circle().inset(by: -1))
            }
        }
        .frame(width: Self.side, height: Self.side)
        .help(title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

/// The dashed ring of `ConnectionMark` while syncing: one turn every two seconds, played by the
/// render server as one repeating animation.
private struct TurningRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette
    @State private var turning = false

    var body: some View {
        Circle()
            .strokeBorder(palette.ink2, style: StrokeStyle(lineWidth: 1.5, dash: [2, 1.6]))
            .rotationEffect(.degrees(turning ? 360 : 0))
            // Turning off sets the angle back at once and ends the animation.
            .animation(turning ? .linear(duration: 2).repeatForever(autoreverses: false) : nil, value: turning)
            .onAppear { turning = !reduceMotion }
            .onDisappear { turning = false }
            .onChange(of: reduceMotion) { _, reduce in turning = !reduce }
    }
}

/// The network mode of a computer: its glyph and its name, with no box around them. The mode
/// is told by glyph and word, never by color. `showsTitle` false leaves the glyph alone, for a
/// header that has run out of room. Wrap it in a `SiloMenuButton` where it opens the mode menu.
public struct NetworkModePill: View {
    private let mode: NetworkMode
    private let compact: Bool
    private let showsTitle: Bool

    @Environment(\.palette) private var palette

    public init(mode: NetworkMode, compact: Bool = true, showsTitle: Bool = true) {
        self.mode = mode
        self.compact = compact
        self.showsTitle = showsTitle
    }

    public var body: some View {
        HStack(spacing: Space.xs) {
            StudioIcon(mode.symbol, size: .sm)
                .frame(width: 14)
            if showsTitle {
                Text(mode.title)
                    .font(.studio(.meta, weight: .medium))
            }
        }
        .foregroundStyle(palette.ink2)
        .lineLimit(1)
        .fixedSize()
        .frame(height: StudioMetrics.controlHeight(compact: compact))
        .help(mode.summary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Network \(mode.title.lowercased())")
        .accessibilityValue(mode.summary)
    }
}

/// The 6pt amber dot of a link that waits for the person's answer.
public struct WaitingDot: View {
    @Environment(\.palette) private var palette

    public init() {}

    public var body: some View {
        Circle()
            .fill(palette.amber)
            .frame(width: 6, height: 6)
            .accessibilityElement()
            .accessibilityLabel("Link waiting")
    }
}

// MARK: - Placeholders

/// What a region shows when it has nothing to list: empty, failed or offline. One mark, one
/// line, at most one sentence of detail and one button that recovers.
public struct StatePlaceholder: View {
    private let symbol: String
    private let title: String
    private let detail: String?
    private let actionTitle: String?
    private let action: (@MainActor () -> Void)?

    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    public init(
        symbol: String,
        title: String,
        detail: String? = nil,
        actionTitle: String? = nil,
        action: (@MainActor () -> Void)? = nil
    ) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        let tile = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)

        VStack(spacing: Space.md) {
            StudioIcon(symbol, size: .md)
                .foregroundStyle(palette.ink2)
                .frame(width: 36, height: 36)
                .background(tile.fill(palette.surfaceSubtle))
                .overlay(tile.strokeBorder(palette.line, lineWidth: pixel))
            VStack(spacing: Space.xs) {
                Text(title)
                    .font(.studio(.pageTitle))
                    .foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
                if let detail {
                    Text(detail)
                        .font(.studio(.body))
                        .foregroundStyle(palette.ink2)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 320)
            if let actionTitle, let action {
                SiloButton(title: actionTitle, action: action)
                    .padding(.top, Space.xs)
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Muted rows that hold the exact place of rows still loading, so nothing is blank and then
/// fills in. Their bars breathe slowly, fade toward the bottom, and stand still under Reduce
/// Motion.
public struct SkeletonRows: View {
    private let count: Int
    private let rowHeight: CGFloat

    @State private var breathing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette

    /// How wide each row's main bar is. The cycle is uneven, so the rows do not read as a grid.
    private static let widths: [CGFloat] = [312, 224, 368, 196, 284, 340, 248]

    public init(count: Int, rowHeight: CGFloat = StudioMetrics.structuredRowHeight) {
        self.count = count
        self.rowHeight = rowHeight
    }

    public var body: some View {
        VStack(spacing: Space.none) {
            ForEach(0..<max(count, 0), id: \.self) { index in
                HStack(spacing: Space.md) {
                    bar.frame(width: 44)
                    bar.frame(maxWidth: Self.widths[index % Self.widths.count])
                    Spacer(minLength: Space.md)
                    bar.frame(width: 36)
                }
                .padding(.horizontal, Space.md)
                .frame(height: rowHeight)
            }
        }
        .opacity(breathing ? 0.55 : 1)
        .animation(breathing ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : nil, value: breathing)
        .mask {
            LinearGradient(colors: [.black, .black.opacity(0.2)], startPoint: .top, endPoint: .bottom)
        }
        .onAppear { breathing = !reduceMotion }
        .onDisappear { breathing = false }
        .onChange(of: reduceMotion) { _, reduce in breathing = !reduce }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading")
    }

    private var bar: some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(palette.activeFill)
            .frame(height: 8)
    }
}

// MARK: - Code syntax

public enum StudioCodeLanguage: Sendable {
    /// JSON, and a JSONL payload line by line.
    case json
    case rust
    case swift
    case toml
    case plain

    public static func infer(fromPath path: String) -> StudioCodeLanguage {
        switch ((path as NSString).lastPathComponent.lowercased() as NSString).pathExtension {
        case "json", "jsonl", "ndjson": .json
        case "rs": .rust
        case "swift": .swift
        case "toml": .toml
        default: .plain
        }
    }
}

/// A small highlighter for record payloads and diff lines. It colors text one line at a time
/// and can lay a wash behind the part of a line that changed. It is pure: the same text always
/// gives the same result, and text longer than `maximumHighlightedLength` is not highlighted at
/// all, so a huge line costs one pass and never stalls the window.
///
/// No token is indigo, which is the color of an opinion, or amber, which is the color of what
/// waits.
public enum StudioCodeSyntax {
    /// Text longer than this, in UTF-8 bytes, comes back as plain mono text.
    public static let maximumHighlightedLength = 16 * 1024

    public enum TokenKind: Sendable { case plain, keyword, type, function, string, comment, number, punctuation }

    public struct Token: Equatable, Sendable {
        public let text: String
        public let kind: TokenKind
    }

    /// A run of one kind, and whether it lies in the changed part of the text.
    public struct Segment: Equatable, Sendable {
        public let text: String
        public let kind: TokenKind
        public let emphasized: Bool
    }

    /// For SwiftUI `Text`.
    /// - Parameters:
    ///   - emphasis: The changed part of the text, as character offsets into `code`.
    ///   - emphasisColor: The wash laid behind that part.
    public static func highlight(
        _ code: String,
        language: StudioCodeLanguage,
        palette: StudioPalette,
        emphasis: Range<Int>? = nil,
        emphasisColor: Color? = nil
    ) -> AttributedString {
        var out = AttributedString()
        for segment in segments(code, language: language, emphasis: emphasisColor == nil ? nil : emphasis) {
            // Set by attribute key, which needs no key path and so compiles cleanly under every
            // concurrency setting.
            var run = AttributedString(segment.text)
            run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] =
                palette.color(token(for: segment))
            if segment.emphasized {
                run[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = emphasisColor
            }
            out.append(run)
        }
        return out
    }

    /// For AppKit text and table cells. The same colors, from the same swatches.
    public static func highlightAppKit(
        _ code: String,
        language: StudioCodeLanguage,
        palette: StudioPalette,
        font: NSFont = .studio(.mono),
        emphasis: Range<Int>? = nil,
        emphasisColor: NSColor? = nil
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for segment in segments(code, language: language, emphasis: emphasisColor == nil ? nil : emphasis) {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: palette.nsColor(token(for: segment)),
            ]
            if segment.emphasized, let emphasisColor {
                attributes[.backgroundColor] = emphasisColor
            }
            out.append(NSAttributedString(string: segment.text, attributes: attributes))
        }
        return out
    }

    /// A JSON payload, whole.
    public static func json(_ code: String, palette: StudioPalette) -> AttributedString {
        highlight(code, language: .json, palette: palette)
    }

    /// One line of a diff, in the language of the file at `path`. A hunk header is not code and
    /// comes back in the comment color.
    public static func diffLine(_ line: DiffHunkLine, path: String, palette: StudioPalette) -> AttributedString {
        if line.kind == .header {
            var header = AttributedString(line.text)
            header[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = palette.synCmt
            return header
        }
        return highlight(line.text, language: .infer(fromPath: path), palette: palette)
    }

    /// Comments and punctuation are too faint on the stronger wash, so there they take full ink.
    private static func token(for segment: Segment) -> StudioPalette.Token {
        switch segment.kind {
        case .plain: .ink
        case .keyword: .synKw
        case .type: .synType
        case .function: .synFn
        case .string: .synStr
        case .number: .synNum
        case .comment: segment.emphasized ? .ink : .synCmt
        case .punctuation: segment.emphasized ? .ink : .ink2
        }
    }

    /// The text cut into runs of one kind, and again at the edges of the changed part.
    public static func segments(
        _ code: String,
        language: StudioCodeLanguage,
        emphasis: Range<Int>? = nil
    ) -> [Segment] {
        let all = tokens(code, language: language)
        // With no changed part there is nothing to cut: a huge line, which is one token, is
        // returned as it is, without being walked.
        guard let emphasis, !emphasis.isEmpty else {
            return all.map { Segment(text: $0.text, kind: $0.kind, emphasized: false) }
        }
        var out: [Segment] = []
        var offset = 0
        for token in all {
            let characters = Array(token.text)
            let span = offset..<(offset + characters.count)
            offset = span.upperBound
            guard emphasis.overlaps(span) else {
                out.append(Segment(text: token.text, kind: token.kind, emphasized: false))
                continue
            }
            let lower = max(emphasis.lowerBound, span.lowerBound) - span.lowerBound
            let upper = min(emphasis.upperBound, span.upperBound) - span.lowerBound
            let parts: [(Range<Int>, Bool)] = [
                (0..<lower, false), (lower..<upper, true), (upper..<characters.count, false),
            ]
            for (range, emphasized) in parts where !range.isEmpty {
                out.append(Segment(text: String(characters[range]), kind: token.kind, emphasized: emphasized))
            }
        }
        return out
    }

    /// The tokens of `code`. Text of several lines is cut at its line breaks first, so a
    /// comment ends with its line.
    public static func tokens(_ code: String, language: StudioCodeLanguage) -> [Token] {
        guard !code.isEmpty else { return [] }
        guard language != .plain, code.utf8.count <= maximumHighlightedLength else {
            return [Token(text: code, kind: .plain)]
        }
        var out: [Token] = []
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            if index > 0 { out.append(Token(text: "\n", kind: .plain)) }
            out.append(contentsOf: lineTokens(Array(line), language: language))
        }
        return out
    }

    private static func lineTokens(_ chars: [Character], language: StudioCodeLanguage) -> [Token] {
        guard !chars.isEmpty else { return [] }
        var runs: [(range: Range<Int>, kind: TokenKind)] = []

        func emit(_ range: Range<Int>, _ kind: TokenKind) {
            guard !range.isEmpty else { return }
            if let last = runs.last, last.kind == kind, last.range.upperBound == range.lowerBound,
               kind == .plain || kind == .punctuation {
                runs[runs.count - 1] = (last.range.lowerBound..<range.upperBound, kind)
            } else {
                runs.append((range, kind))
            }
        }

        func finish() -> [Token] {
            runs.map { Token(text: String(chars[$0.range]), kind: $0.kind) }
        }

        var index = 0

        if language == .toml, let first = chars.firstIndex(where: { !$0.isWhitespace }) {
            // A table header, `[name]` or `[[name]]`, up to a comment that may follow it.
            if chars[first] == "[" {
                let end = commentStart(chars, from: first, language: .toml) ?? chars.count
                emit(0..<first, .plain)
                emit(first..<end, .type)
                emit(end..<chars.count, .comment)
                return finish()
            }
            // The key of `key = value`.
            if let equals = chars.firstIndex(of: "="), chars[first] != "#",
               !chars[first..<equals].contains(where: { $0 == "\"" || $0 == "'" || $0 == "#" }) {
                var keyEnd = equals
                while keyEnd > first, chars[keyEnd - 1].isWhitespace { keyEnd -= 1 }
                emit(0..<first, .plain)
                emit(first..<keyEnd, .function)
                emit(keyEnd..<equals, .plain)
                index = equals
            }
        }

        let quotes = quoteCharacters(for: language)
        while index < chars.count {
            let char = chars[index]

            if startsLineComment(chars, at: index, language: language) {
                emit(index..<chars.count, .comment)
                break
            }

            if quotes.contains(char) {
                var end = index + 1
                while end < chars.count, chars[end] != char {
                    end += chars[end] == "\\" ? 2 : 1
                }
                end = min(end + 1, chars.count)
                emit(index..<end, language == .json && isFollowedByColon(chars, from: end) ? .function : .string)
                index = end
                continue
            }

            if isWordStart(char, language: language) {
                var end = index + 1
                while end < chars.count, isWordPart(chars[end]) { end += 1 }
                let word = String(chars[index..<end])
                emit(index..<end, kind(of: word, next: nextSignificant(chars, from: end), language: language))
                index = end
                continue
            }

            if char.isNumber {
                var end = index + 1
                while end < chars.count, chars[end].isNumber || chars[end].isLetter || chars[end] == "." || chars[end] == "_" {
                    end += 1
                }
                emit(index..<end, .number)
                index = end
                continue
            }

            emit(index..<(index + 1), char.isWhitespace ? .plain : .punctuation)
            index += 1
        }
        return finish()
    }

    private static let rustKeywords: Set<String> = [
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false",
        "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return",
        "self", "Self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while",
    ]
    private static let rustTypes: Set<String> = [
        "bool", "char", "str", "u8", "u16", "u32", "u64", "u128", "usize", "i8", "i16", "i32", "i64", "i128",
        "isize", "f32", "f64",
    ]
    private static let swiftKeywords: Set<String> = [
        "actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch", "class", "continue",
        "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate",
        "final", "for", "func", "guard", "if", "import", "in", "init", "inout", "internal", "is", "let", "nil",
        "nonisolated", "open", "operator", "override", "private", "protocol", "public", "repeat", "rethrows",
        "return", "self", "Self", "some", "static", "struct", "subscript", "super", "switch", "throw", "throws",
        "true", "try", "typealias", "var", "weak", "where", "while",
    ]
    private static let literalKeywords: Set<String> = ["true", "false", "null"]

    /// - Parameter next: The first character after the word that is not a space.
    private static func kind(of word: String, next: Character?, language: StudioCodeLanguage) -> TokenKind {
        let called = next == "("
        switch language {
        case .rust:
            if rustKeywords.contains(word) { return .keyword }
            if rustTypes.contains(word) { return .type }
            // A call, or a macro like `assert!`.
            if called || next == "!" { return .function }
            return word.first?.isUppercase == true ? .type : .plain
        case .swift:
            // An attribute like `@MainActor` or a directive like `#if`.
            if word.hasPrefix("@") || word.hasPrefix("#") { return .keyword }
            if swiftKeywords.contains(word) { return .keyword }
            if called { return .function }
            return word.first?.isUppercase == true ? .type : .plain
        case .json, .toml:
            return literalKeywords.contains(word) ? .keyword : .plain
        case .plain:
            return .plain
        }
    }

    /// Rust has no single-quoted strings worth coloring: a `'` there most often opens a lifetime.
    private static func quoteCharacters(for language: StudioCodeLanguage) -> Set<Character> {
        switch language {
        case .toml: ["\"", "'"]
        case .json, .rust, .swift: ["\""]
        case .plain: []
        }
    }

    private static func startsLineComment(_ chars: [Character], at index: Int, language: StudioCodeLanguage) -> Bool {
        switch language {
        case .rust, .swift:
            chars[index] == "/" && index + 1 < chars.count && chars[index + 1] == "/"
        case .toml:
            chars[index] == "#" && (index == 0 || chars[index - 1].isWhitespace)
        case .json, .plain:
            false
        }
    }

    private static func commentStart(_ chars: [Character], from start: Int, language: StudioCodeLanguage) -> Int? {
        (start..<chars.count).first { startsLineComment(chars, at: $0, language: language) }
    }

    private static func isFollowedByColon(_ chars: [Character], from index: Int) -> Bool {
        nextSignificant(chars, from: index) == ":"
    }

    private static func nextSignificant(_ chars: [Character], from index: Int) -> Character? {
        var cursor = index
        while cursor < chars.count, chars[cursor].isWhitespace { cursor += 1 }
        return cursor < chars.count ? chars[cursor] : nil
    }

    private static func isWordStart(_ char: Character, language: StudioCodeLanguage) -> Bool {
        char.isLetter || char == "_" || (language == .swift && (char == "@" || char == "#"))
    }

    private static func isWordPart(_ char: Character) -> Bool {
        char.isLetter || char.isNumber || char == "_"
    }
}

// MARK: - Floating surfaces

/// The opaque surface of what floats: a dialog, a toast, and the palette where glass is off.
/// An `elevated` fill, a one-pixel `lineStrong` rim, the light its top edge catches in the
/// dark, and a two-layer shadow: one wide and soft, one tight at the edge.
public struct StudioElevatedModifier: ViewModifier {
    private let cornerRadius: CGFloat

    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    public init(cornerRadius: CGFloat = Radius.modal) {
        self.cornerRadius = cornerRadius
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let ambient = palette.shadowAmbient
        let contact = palette.shadowContact
        let light = palette.isDark ? palette.topSpecular : Color.clear

        content
            .clipShape(shape)
            .background {
                shape
                    .fill(palette.elevated)
                    .shadow(color: contact.color.color, radius: contact.radius, y: contact.y)
                    .shadow(color: ambient.color.color, radius: ambient.radius, y: ambient.y)
            }
            .overlay {
                shape.strokeBorder(palette.lineStrong, lineWidth: pixel)
            }
            .overlay {
                shape
                    .inset(by: pixel)
                    .strokeBorder(
                        LinearGradient(
                            colors: [light, light.opacity(0)],
                            startPoint: .top,
                            endPoint: UnitPoint(x: 0.5, y: 0.3)
                        ),
                        lineWidth: pixel
                    )
                    .allowsHitTesting(false)
            }
            .containerShape(shape)
    }
}

/// The surface of the Command Palette, and of nothing else. Draws a luminous obsidian or
/// porcelain translucent glass veil with crisp specular rim light and layered depth shadow,
/// keeping text crisp both live and during offscreen display capture. Under Reduce Transparency
/// or Increase Contrast it falls back to the fully opaque `StudioElevatedModifier`.
public struct StudioGlassModifier: ViewModifier {
    private let cornerRadius: CGFloat

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.pixel) private var pixel
    @Environment(\.palette) private var palette

    public init(cornerRadius: CGFloat = Radius.modal) {
        self.cornerRadius = cornerRadius
    }

    /// Whether the glass is drawn, for a caller that lays its content out differently on it.
    public static func isGlass(reduceTransparency: Bool, highContrast: Bool) -> Bool {
        !reduceTransparency && !highContrast
    }

    @ViewBuilder
    public func body(content: Content) -> some View {
        if reduceTransparency || palette.highContrast {
            content.modifier(StudioElevatedModifier(cornerRadius: cornerRadius))
        } else {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let ambient = palette.shadowAmbient
            let contact = palette.shadowContact
            let topSheen = palette.isDark ? Color.white.opacity(0.055) : Color.white.opacity(0.55)
            let rimSpecular = palette.isDark ? Color.white.opacity(0.14) : Color.white.opacity(0.95)

            content
                .clipShape(shape)
                .background {
                    ZStack {
                        shape
                            .fill(palette.glassTint)
                            .shadow(color: contact.color.color, radius: contact.radius, y: contact.y)
                            .shadow(color: ambient.color.color, radius: ambient.radius + 6, y: ambient.y + 4)
                        shape
                            .fill(
                                LinearGradient(
                                    colors: [topSheen, topSheen.opacity(0)],
                                    startPoint: .top,
                                    endPoint: UnitPoint(x: 0.5, y: 0.38)
                                )
                            )
                    }
                }
                .overlay {
                    shape.strokeBorder(palette.lineStrong, lineWidth: pixel)
                }
                .overlay {
                    shape
                        .inset(by: pixel)
                        .strokeBorder(
                            LinearGradient(
                                colors: [rimSpecular, rimSpecular.opacity(0)],
                                startPoint: .top,
                                endPoint: UnitPoint(x: 0.5, y: 0.35)
                            ),
                            lineWidth: pixel
                        )
                        .allowsHitTesting(false)
                }
                .containerShape(shape)
        }
    }
}

extension View {
    /// The opaque floating surface of a dialog or a toast.
    public func studioElevated(cornerRadius: CGFloat = Radius.modal) -> some View {
        modifier(StudioElevatedModifier(cornerRadius: cornerRadius))
    }

    /// The Command Palette's surface: Liquid Glass where it is available and legible, opaque
    /// otherwise.
    public func studioGlass(cornerRadius: CGFloat = Radius.modal) -> some View {
        modifier(StudioGlassModifier(cornerRadius: cornerRadius))
    }
}
