import AppKit
import SwiftUI

// The controls of Optical Hardware: surfaces cut from one block, with a hairline of light on
// their top edge, a one-pixel lip and a short contact shadow, or recessed into the surface
// around them. Every edge is one of `MachinedEdge`, read from `design/tokens.json`; nothing here
// is a soft drop shadow, and no control is a native pop-up button or picker.

// MARK: - Machined surfaces

/// The fill of a machined surface and the layers of its edges, drawn directly on the GPU via
/// native SwiftUI strokes, drop shadows and inner shadows without offscreen compositing passes.
struct MachinedBackground: View {
    let fill: Color
    let layers: [ShadowLayer]
    var radius: CGFloat = Metrics.Radius.control

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let outerLayers = layers.filter { !$0.inset }
        let innerLayers = layers.filter { $0.inset }

        ZStack {
            // Outer lip strokes (blur == 0) and drop shadows behind the fill.
            ForEach(Array(outerLayers.enumerated()), id: \.offset) { _, layer in
                if layer.blur == 0, layer.spread > 0, layer.x == 0, layer.y == 0 {
                    RoundedRectangle(cornerRadius: radius + layer.spread, style: .continuous)
                        .strokeBorder(layer.color.color, lineWidth: layer.spread)
                        .padding(-layer.spread)
                } else if layer.blur == 0, layer.spread == 0 {
                    shape
                        .fill(layer.color.color)
                        .offset(x: layer.x, y: layer.y)
                } else {
                    RoundedRectangle(cornerRadius: radius + max(0, layer.spread), style: .continuous)
                        .fill(fill)
                        .padding(-max(0, layer.spread))
                        .shadow(color: layer.color.color, radius: layer.blur / 2, x: layer.x, y: layer.y)
                }
            }

            // Base fill with GPU inner shadows (for blurred inner recesses / specular hairlines).
            baseShape(shape, innerLayers: innerLayers)

            // Crisp 0-blur inner border hairlines (`inset 0 0 0 1px var(--line)`).
            ForEach(Array(innerLayers.enumerated()), id: \.offset) { _, layer in
                if layer.blur == 0, layer.spread > 0, layer.x == 0, layer.y == 0 {
                    shape.strokeBorder(layer.color.color, lineWidth: layer.spread)
                }
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func baseShape(_ shape: RoundedRectangle, innerLayers: [ShadowLayer]) -> some View {
        let shadowInners = innerLayers.filter { !($0.blur == 0 && $0.spread > 0 && $0.x == 0 && $0.y == 0) }
        if shadowInners.isEmpty {
            shape.fill(fill)
        } else {
            ZStack {
                shape.fill(fill)
                ForEach(Array(shadowInners.enumerated()), id: \.offset) { _, layer in
                    if layer.blur == 0, layer.spread == 0, layer.x == 0, layer.y != 0 {
                        // Top or bottom 1px specular hairline clipped cleanly inside the rounded shape.
                        VStack(spacing: 0) {
                            if layer.y > 0 {
                                Rectangle().fill(layer.color.color).frame(height: abs(layer.y))
                                Spacer(minLength: 0)
                            } else {
                                Spacer(minLength: 0)
                                Rectangle().fill(layer.color.color).frame(height: abs(layer.y))
                            }
                        }
                        .clipShape(shape)
                    } else {
                        shape.fill(
                            .clear.shadow(
                                .inner(color: layer.color.color, radius: layer.blur / 2, x: layer.x, y: layer.y)
                            )
                        )
                    }
                }
            }
        }
    }
}

/// The four machined elevations.
enum MachinedStyle: Sendable {
    /// A raised button or the knob of a segmented control: `e3` with the specular hairline, the
    /// lip and the contact shadow.
    case button
    /// A field or a track sunk into its surface: `e0` with the recess.
    case recess
    /// A popover or a menu: `e3` with the hairline and the popover shadow.
    case popover
    /// The one primary action: the inverted surface with its own lip.
    case primary
    /// An action that cannot be undone, on the danger fill with the primary's lip.
    case danger
    /// A raised button held down, or a toggle that is on.
    case pressed
}

private struct MachinedModifier: ViewModifier {
    let style: MachinedStyle
    let radius: CGFloat

    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        content.background {
            MachinedBackground(fill: fill, layers: edges.flatMap { palette.shadow($0) }, radius: radius)
        }
    }

    private var fill: Color {
        switch style {
        case .button, .popover: palette.e3
        case .recess: palette.e0
        case .primary: palette.inv
        case .danger: palette.dangerBg
        case .pressed: palette.e4
        }
    }

    private var edges: [MachinedEdge] {
        switch style {
        case .button: [.spec, .lip, .contact]
        case .recess: [.recess]
        case .popover: [.spec, .pop]
        case .primary, .danger: [.primaryLip]
        case .pressed: [.pressed]
        }
    }
}

extension View {
    func machined(_ style: MachinedStyle, radius: CGFloat = Metrics.Radius.control) -> some View {
        modifier(MachinedModifier(style: style, radius: radius))
    }

    func machinedButton(radius: CGFloat = Metrics.Radius.control) -> some View {
        machined(.button, radius: radius)
    }

    func machinedRecess(radius: CGFloat = Metrics.Radius.control) -> some View {
        machined(.recess, radius: radius)
    }

    func machinedPopover(radius: CGFloat = Metrics.Radius.popover) -> some View {
        machined(.popover, radius: radius)
    }
}

// MARK: - Menu picker

/// A machined button that opens an opaque menu of choices: no native pop-up button and no
/// `Picker`. The menu takes the keyboard when it opens: the arrows move, Return picks, Escape
/// closes. The current choice carries a check, and each choice may carry a second mono column.
struct MachinedMenuPicker<Value: Hashable>: View {
    struct Item: Identifiable {
        let value: Value
        let title: String
        /// A second column in mono, such as a count or a host.
        var detail: String?
        /// False for a row that is shown greyed and cannot be picked.
        var isEnabled = true

        var id: Value { value }
    }

    @Binding var selection: Value?
    let items: [Item]
    /// Shown while nothing is chosen.
    var placeholder: String = ""
    var compact: Bool = false
    var maxWidth: CGFloat?
    /// What VoiceOver reads for the control.
    var accessibilityTitle: String = ""

    @State private var isOpen = false
    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let chosen = items.first { $0.value == selection }
        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(chosen?.title ?? placeholder)
                    .font(.ravine(Metrics.controlTextSize(compact: compact), weight: chosen == nil ? .regular : .medium))
                    .foregroundStyle(chosen == nil ? palette.ink3 : palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: compact ? 8 : 9, weight: .semibold))
                    .foregroundStyle(palette.ink3)
            }
            .padding(.horizontal, compact ? 7 : 9)
            .frame(height: Metrics.controlHeight(compact: compact) - 2)
            .frame(maxWidth: maxWidth, alignment: .leading)
            .fixedSize(horizontal: maxWidth == nil, vertical: false)
            .contentShape(Rectangle())
            .machined(isOpen ? .pressed : .button, radius: compact ? Metrics.Radius.badge : Metrics.Radius.control)
            .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(chosen?.title ?? placeholder)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            MachinedMenuList(
                items: items,
                selection: selection,
                onPick: { value in
                    selection = value
                    isOpen = false
                },
                onClose: { isOpen = false }
            )
        }
    }
}

/// The opaque list a `MachinedMenuPicker` opens: as high as its rows up to `visibleRows`, and
/// scrolled past that, following the row the arrows are on.
struct MachinedMenuList<Value: Hashable>: View {
    static var visibleRows: Int { 12 }

    let items: [MachinedMenuPicker<Value>.Item]
    let selection: Value?
    let onPick: (Value) -> Void
    let onClose: () -> Void

    @State private var cursor: Int?
    @State private var arrowMoves = 0
    @FocusState private var focused: Bool
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        row(item, index: index)
                            .id(index)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(onAppear: true)
            .frame(height: CGFloat(min(items.count, Self.visibleRows)) * DesignTokens.Layout.rowHeight)
            // The arrows alone reach a row that is not in view: one under the pointer is, and a list
            // that moved with the pointer would take it from under it.
            .onChange(of: arrowMoves) {
                if let cursor { scroller.scrollTo(cursor) }
            }
            .onAppear {
                if let at = items.firstIndex(where: { $0.value == selection }) { scroller.scrollTo(at) }
            }
        }
        .padding(5)
        .frame(minWidth: 220, alignment: .leading)
        .background(palette.e3)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear {
            cursor = items.firstIndex { $0.value == selection } ?? (items.isEmpty ? nil : 0)
            focused = true
        }
        .onKeyPress(.downArrow) {
            move(1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            move(-1)
            return .handled
        }
        .onKeyPress(.return) {
            if let cursor, items.indices.contains(cursor), items[cursor].isEnabled { onPick(items[cursor].value) }
            return .handled
        }
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
    }

    private func row(_ item: MachinedMenuPicker<Value>.Item, index: Int) -> some View {
        Button {
            onPick(item.value)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .opacity(item.value == selection ? 1 : 0)
                    .frame(width: 14)
                Text(item.title)
                    .font(.ravine(.small))
                    .foregroundStyle(item.isEnabled ? palette.ink : palette.ink3)
                    .lineLimit(1)
                Spacer(minLength: 16)
                if let detail = item.detail {
                    Text(detail)
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: DesignTokens.Layout.rowHeight)
            .background {
                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                    .fill(cursor == index ? palette.e4 : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .onHover { inside in
            if inside, item.isEnabled { cursor = index }
        }
        .accessibilityAddTraits(item.value == selection ? .isSelected : [])
    }

    private func move(_ step: Int) {
        guard !items.isEmpty else { return }
        let start = cursor ?? (step > 0 ? -1 : items.count)
        cursor = min(max(start + step, 0), items.count - 1)
        arrowMoves += 1
    }
}

// MARK: - Segmented control with a pending choice

/// A recessed segmented control, such as `closed | limited | open`. The knob sits on what the
/// engine says (`active`), never on what was asked. A choice that was sent and is not done yet
/// (`pending`) shows as a dashed ghost knob with a spinner, also on the knob itself: the engine
/// says a narrower choice at once, before it is in force.
struct SegmentedGhostControl<Option: Hashable>: View {
    let options: [Option]
    /// What the engine says now.
    let active: Option
    /// What was asked and is not done yet.
    var pending: Option?
    let title: (Option) -> String
    var compact: Bool = false
    /// What VoiceOver reads for a choice under way, such as `DesignCopy.Progress.mode`.
    var pendingText: String?
    let onSelect: (Option) -> Void

    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled

    private let padding: CGFloat = 2

    /// Where the knob is, and the dashes and the spinner of a choice under way.
    var places: (active: Int?, pending: Int?) {
        (options.firstIndex(of: active), pending.flatMap { options.firstIndex(of: $0) })
    }

    var body: some View {
        let height: CGFloat = compact ? 26 : 30
        let (activeIndex, pendingIndex) = places
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                segment(option, isActive: index == activeIndex, isPending: index == pendingIndex)
            }
        }
        .padding(padding)
        .frame(height: height)
        .background {
            GeometryReader { geo in
                let count = CGFloat(max(options.count, 1))
                let width = (geo.size.width - 2 * padding) / count
                let knobShape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                ZStack(alignment: .topLeading) {
                    Color.clear
                    if let activeIndex {
                        Color.clear
                            .frame(width: width, height: geo.size.height - 2 * padding)
                            .machinedButton(radius: Metrics.Radius.badge)
                            .offset(x: padding + CGFloat(activeIndex) * width, y: padding)
                    }
                    if let pendingIndex {
                        knobShape
                            .strokeBorder(palette.ink2, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                            .frame(width: width, height: geo.size.height - 2 * padding)
                            .offset(x: padding + CGFloat(pendingIndex) * width, y: padding)
                    }
                }
                .ravineAnimation(Motion.dock, value: activeIndex)
            }
            .machinedRecess()
        }
        .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
        .accessibilityElement(children: .contain)
    }

    private func segment(_ option: Option, isActive: Bool, isPending: Bool) -> some View {
        Button {
            // The choice the engine holds, or one already under way, is not asked again.
            guard !isActive, !isPending else { return }
            onSelect(option)
        } label: {
            HStack(spacing: 6) {
                if isPending {
                    BusySpinner(size: 10, color: palette.ink2)
                }
                Text(title(option))
                    .font(.ravine(compact ? .small : .body, weight: .medium))
                    .foregroundStyle(isActive ? palette.ink : palette.ink2)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityValue(isPending ? (pendingText ?? "") : "")
    }
}

// MARK: - Pending rows and chips

/// A row for a change that was sent and is not done yet, such as a host being allowed: a dashed
/// outline, a spinner and the change in words (`DesignCopy.Progress`). It never looks like a row
/// of what the engine holds.
struct GhostPendingRow: View {
    /// What is under way, such as `DesignCopy.Progress.allow`.
    let progress: String
    /// What it is done to, such as the host, in mono.
    var subject: String?
    var height: CGFloat = 30

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            BusySpinner(size: 11, color: palette.ink2)
            Text(progress)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
            if let subject {
                Text(subject)
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: height)
        .overlay {
            RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                .strokeBorder(palette.ink3, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
        }
        .accessibilityElement(children: .combine)
    }
}

/// A short alert beside a computer's name: a 5pt dot and a few words, such as `1 link`,
/// `2 refused`, `gap` or `verify`. Amber waits for the owner; carmine was refused or is wrong.
struct AlertChip: View {
    enum Tone: Sendable { case amber, carmine }

    let tone: Tone
    let text: String

    @Environment(\.palette) private var palette

    var body: some View {
        let ink = tone == .amber ? palette.amber : palette.carmine
        let wash = tone == .amber ? palette.amberWash : palette.carmineWash
        HStack(spacing: 4) {
            Circle().fill(ink).frame(width: 5, height: 5)
            Text(text)
                .font(.ravine(.micro, weight: .medium))
                .foregroundStyle(ink)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .frame(height: 17)
        .background(RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous).fill(wash))
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// A host in a list of hosts, in mono, with a button to take it out when `onRemove` is set. As wide
/// as its host, and no wider than its place: a longer host is cut in its middle, before the button.
struct MachinedHostChip: View {
    let host: String
    var onRemove: (() -> Void)?
    /// What VoiceOver reads for the remove button.
    var removeTitle: String = ""

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 3) {
            Text(host)
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .truncationMode(.middle)
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(palette.ink3)
                        .frame(width: 14, height: 14)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(removeTitle)
                .padding(.trailing, -4)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 20)
        .background {
            MachinedBackground(fill: palette.e3, layers: palette.shadow(.lip), radius: 10)
        }
        .help(host)
    }
}

/// A key or a shortcut, written as the keys are named on the Mac: `⌘K`.
typealias KeyCap = Keycap

// MARK: - Smooth motion containers & workbench chrome primitives

/// Holds `keepMounted` from the moment something opens until `margin` after its closing slide has
/// ended, so its content is there to the last frame. Under Reduce Motion nothing slides, and the
/// content goes at once.
private struct MountedWhileClosing: ViewModifier {
    let isOpen: Bool
    @Binding var keepMounted: Bool
    let margin: Duration

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .onChange(of: isOpen, initial: true) { _, open in
                if open {
                    keepMounted = true
                } else if reduceMotion {
                    keepMounted = false
                }
            }
            .task(id: isOpen) {
                guard !isOpen, !reduceMotion else { return }
                try? await Task.sleep(for: .milliseconds(Int(Metrics.dockDuration * 1000)) + margin)
                guard !Task.isCancelled else { return }
                keepMounted = false
            }
    }
}

/// A strip under the titlebar that slides smoothly from 0 to its intrinsic height on `Motion.dock`,
/// keeping its content mounted while folding shut so nothing ever blanks mid-transition.
struct CollapsibleStrip<Content: View>: View {
    let isOpen: Bool
    @ViewBuilder var content: () -> Content

    @State private var measuredHeight: CGFloat = 0
    @State private var keepMounted = false

    var body: some View {
        ZStack(alignment: .top) {
            if isOpen || keepMounted {
                content()
                    .background {
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { measuredHeight = geo.size.height }
                                .onChange(of: geo.size.height) { _, h in
                                    if h > 0 { measuredHeight = h }
                                }
                        }
                    }
            }
        }
        .frame(height: isOpen ? (measuredHeight > 0 ? measuredHeight : nil) : 0, alignment: .top)
        .clipped()
        .allowsHitTesting(isOpen)
        .accessibilityHidden(!isOpen)
        .ravineAnimation(Motion.dock, value: isOpen)
        .modifier(MountedWhileClosing(isOpen: isOpen, keepMounted: $keepMounted, margin: .milliseconds(30)))
    }
}

/// A right-side Inspector (`340pt`, `e1`) or Dock (`360pt`, `e2`) that slides horizontally on the
/// workbench curve while keeping its inner width constant so text never reflows mid-slide.
struct SlidingSidePanel<Content: View>: View {
    let isOpen: Bool
    let width: CGFloat
    let background: Color
    var animation: Animation = Motion.select
    @ViewBuilder var content: () -> Content

    @State private var keepMounted = false
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 0) {
            Hairline(color: isOpen ? palette.line : .clear, vertical: true)
            if isOpen || keepMounted {
                content()
                    .frame(width: width)
            } else {
                Color.clear.frame(width: width)
            }
        }
        .frame(width: isOpen ? width : 0, alignment: .leading)
        .background(background, ignoresSafeAreaEdges: [])
        .clipped()
        .allowsHitTesting(isOpen)
        .accessibilityHidden(!isOpen)
        .ravineAnimation(animation, value: isOpen)
        .modifier(MountedWhileClosing(isOpen: isOpen, keepMounted: $keepMounted, margin: .milliseconds(40)))
    }
}

/// Applies the workbench `.more-b` 22pt bottom alpha fade whenever more rows wait below.
struct ScrollBottomFadeModifier: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active {
            content.mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(
                        colors: [.black, .black.opacity(0.18)],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: 22)
                }
            }
        } else {
            content
        }
    }
}

extension View {
    func scrollBottomFade(_ active: Bool) -> some View {
        modifier(ScrollBottomFadeModifier(active: active))
    }
}

extension View {
    /// Keeps `width` at the view's own, except while `held`: a label that changes for a moment
    /// keeps the width it had.
    fileprivate func measuresWidth(into width: Binding<CGFloat?>, unless held: Bool) -> some View {
        background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { if !held, geo.size.width > 0 { width.wrappedValue = geo.size.width } }
                    .onChange(of: geo.size.width) { _, w in
                        if !held, w > 0 { width.wrappedValue = w }
                    }
            }
        }
    }
}

/// A machined copy button that locks its resting width while flashing `"Copied"` so nothing
/// beside it jumps or shifts.
struct WidthLockedCopyButton<IdleContent: View>: View {
    let copied: Bool
    let help: String
    var accessibilityTitle: String? = nil
    var accessibilityID: String? = nil
    var isDisabled: Bool = false
    var active: Bool = false
    var style: CopyStyle = .machined
    let action: @MainActor () -> Void
    @ViewBuilder var idleContent: () -> IdleContent

    enum CopyStyle: Sendable { case machined, recessedPlaceholder }

    @State private var lockedWidth: CGFloat?
    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            ZStack {
                idleContent()
                    .opacity(copied ? 0 : 1)
                if copied {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark")
                            .font(.system(size: style == .recessedPlaceholder ? 10 : 11, weight: .semibold))
                        Text("Copied")
                    }
                    .foregroundStyle(style == .recessedPlaceholder ? palette.emerald : palette.ink)
                }
            }
            .font(style == .recessedPlaceholder ? .ravineMono(.caption) : .ravine(.small, weight: .medium))
            .foregroundStyle(style == .recessedPlaceholder ? (hovering ? palette.ink : palette.ink2) : palette.ink)
            .padding(.horizontal, style == .recessedPlaceholder ? 6 : 9)
            .frame(minWidth: copied ? lockedWidth : nil, minHeight: style == .recessedPlaceholder ? 22 : 26)
            .frame(height: style == .recessedPlaceholder ? 22 : 26)
            .background {
                if style == .recessedPlaceholder {
                    MachinedBackground(fill: palette.e0, layers: palette.shadow(.recess), radius: Metrics.Radius.badge)
                } else {
                    let isDown = !isDisabled && active
                    MachinedBackground(
                        fill: (isDown || (!isDisabled && hovering)) ? palette.e4 : palette.e3,
                        layers: isDown
                            ? palette.shadow(.pressed)
                            : palette.shadow(.spec) + palette.shadow(.lip) + palette.shadow(.contact),
                        radius: Metrics.Radius.control
                    )
                }
            }
            .measuresWidth(into: $lockedWidth, unless: copied)
            .contentShape(RoundedRectangle(cornerRadius: style == .recessedPlaceholder ? Metrics.Radius.badge : Metrics.Radius.control, style: .continuous))
            .opacity(isDisabled ? Metrics.disabledOpacity : 1)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(help)
        .accessibilityLabel(accessibilityTitle ?? help)
        .accessibilityIdentifier(ifSet: accessibilityID)
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
    }
}

/// The workbench `.split` machined button (`Copy receipt | ⌄`), keeping one outer lip and a
/// 1px divider between primary action and dropdown trigger.
struct MachinedSplitButton<LeadingContent: View>: View {
    let copied: Bool
    let primaryHelp: String
    let menuHelp: String
    let onPrimary: @MainActor () -> Void
    let onMenu: @MainActor () -> Void
    @ViewBuilder var leadingContent: () -> LeadingContent

    @State private var hoverLeft = false
    @State private var hoverRight = false
    @State private var lockedLeftWidth: CGFloat?
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        HStack(spacing: 0) {
            Button(action: onPrimary) {
                ZStack {
                    leadingContent().opacity(copied ? 0 : 1)
                    if copied {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold))
                            Text("Copied")
                        }
                    }
                }
                .font(.ravine(.small, weight: .medium))
                .foregroundStyle(palette.ink)
                .padding(.horizontal, 9)
                .frame(minWidth: lockedLeftWidth)
                .frame(height: 26)
                .background(hoverLeft ? palette.e4 : .clear)
                .measuresWidth(into: $lockedLeftWidth, unless: copied)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(primaryHelp)
            .onHover { hoverLeft = $0 }

            Hairline(vertical: true)
                .frame(height: 26)

            Button(action: onMenu) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.ink2)
                    .frame(width: 22, height: 26)
                    .background(hoverRight ? palette.e4 : .clear)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(menuHelp)
            .accessibilityLabel(menuHelp)
            .onHover { hoverRight = $0 }
        }
        .frame(height: 26)
        .clipShape(shape)
        .background {
            MachinedBackground(
                fill: palette.e3,
                layers: palette.shadow(.spec) + palette.shadow(.lip) + palette.shadow(.contact),
                radius: Metrics.Radius.control
            )
        }
        .ravineAnimation(Motion.hover, value: hoverLeft || hoverRight)
    }
}

/// Inline epistemic and boundary tags matching HTML `.tag.*`, `.nph`, and `.gb`.
struct WorkbenchInlineTag: View {
    enum Style: Sendable {
        case report
        case gap
        case unreadable
        case verifyFailed
        case noPlainHost
        case miniGap
    }

    let text: String
    let style: Style

    @Environment(\.palette) private var palette

    var body: some View {
        let radius = Metrics.Radius.badge
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Text(text)
            .font(RavineFonts.monoFont(size: 9.5, weight: .medium))
            .tracking(style == .miniGap ? 0.5 : 0.7)
            .foregroundStyle(foreground)
            .padding(.horizontal, style == .miniGap ? 4 : 5)
            .padding(.vertical, style == .miniGap ? 2 : 3)
            .overlay {
                switch style {
                case .report:
                    shape.strokeBorder(palette.ink3, style: StrokeStyle(lineWidth: 1, dash: [1.5, 2]))
                case .gap, .noPlainHost:
                    shape.strokeBorder(palette.amber, lineWidth: 1)
                case .miniGap:
                    shape.strokeBorder(palette.amber.opacity(0.55), lineWidth: 1)
                case .unreadable:
                    ZStack {
                        shape.strokeBorder(palette.ink3, lineWidth: 1)
                        shape.inset(by: 2).strokeBorder(palette.ink3, lineWidth: 1)
                    }
                case .verifyFailed:
                    shape.strokeBorder(palette.carmine, lineWidth: 1)
                }
            }
            .fixedSize()
    }

    private var foreground: Color {
        switch style {
        case .report, .unreadable: palette.ink2
        case .gap, .noPlainHost, .miniGap: palette.amber
        case .verifyFailed: palette.carmine
        }
    }
}

/// Opaque machined menu container matching HTML `.menu` (`e3`, 10pt radius, 5pt padding, spec+pop).
struct MachinedMenuSurface<Content: View>: View {
    var minWidth: CGFloat = 220
    @ViewBuilder var content: () -> Content

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(5)
        .frame(minWidth: minWidth, alignment: .leading)
        .background(palette.e3)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
    }
}

/// One 28pt row inside a `MachinedMenuSurface`, matching HTML `.mi`.
struct MachinedMenuRow: View {
    let title: String
    var symbol: String? = nil
    var checked: Bool? = nil
    var detail: String? = nil
    var shortcut: String? = nil
    var tone: Tone = .normal
    var isDisabled: Bool = false
    var isActive: Bool = false
    let action: @MainActor () -> Void

    enum Tone: Sendable { case normal, danger, ok, bad, attention }

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                if let checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .opacity(checked ? 1 : 0)
                        .frame(width: 14)
                }
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(symbolColor)
                        .frame(width: 14)
                }
                Text(title)
                    .font(.ravine(.small, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.ravineMono(.caption))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                }
                Spacer(minLength: 14)
                if let shortcut {
                    Text(shortcut)
                        .font(.ravineMono(.micro))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 9)
            .frame(minHeight: DesignTokens.Layout.rowHeight)
            .background {
                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                    .fill((hovering && !isDisabled) || isActive ? palette.e4 : .clear)
            }
            .contentShape(Rectangle())
            .opacity(isDisabled ? Metrics.disabledOpacity : 1)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering = $0 }
    }

    private var titleColor: Color {
        switch tone {
        case .normal: palette.ink
        case .danger, .bad: palette.carmine
        case .ok: palette.emerald
        case .attention: palette.amberText
        }
    }

    private var symbolColor: Color {
        switch tone {
        case .normal: palette.ink2
        case .danger, .bad: palette.carmine
        case .ok: palette.emerald
        case .attention: palette.amberText
        }
    }
}

struct MachinedMenuSectionHeader: View {
    let title: String
    var detail: String? = nil

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(RavineFonts.font(size: 10, weight: .medium))
                .textCase(.uppercase)
                .tracking(0.9)
                .foregroundStyle(palette.ink3)
            if let detail {
                Text(detail)
                    .font(.ravineMono(.caption))
                    .foregroundStyle(palette.ink3)
            }
        }
        .padding(.horizontal, 9)
        .padding(.top, 8)
        .padding(.bottom, 5)
    }
}

struct MachinedMenuSeparator: View {
    var body: some View {
        Hairline()
            .padding(.vertical, 5)
            .padding(.horizontal, 4)
    }
}
