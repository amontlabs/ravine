import AppKit
import SwiftUI

// The controls of Optical Hardware: surfaces cut from one block, with a hairline of light on
// their top edge, a one-pixel lip and a short contact shadow, or recessed into the surface
// around them. Every edge is one of `MachinedEdge`, read from `design/tokens.json`; nothing here
// is a soft drop shadow, and no control is a native pop-up button or picker.

// MARK: - Machined surfaces

/// The fill of a machined surface and the layers of its edges, drawn as `design/tokens.json`
/// writes them in CSS: outer layers behind the fill, inner layers inside its shape.
struct MachinedBackground: View {
    let fill: Color
    let layers: [ShadowLayer]
    var radius: CGFloat = Metrics.Radius.control

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            ForEach(Array(layers.enumerated()), id: \.offset) { _, layer in
                if !layer.inset { outer(layer) }
            }
            shape.fill(fill)
            ForEach(Array(layers.enumerated()), id: \.offset) { _, layer in
                if layer.inset { inner(layer, shape: shape) }
            }
        }
        .accessibilityHidden(true)
    }

    /// An outer layer: the shape grown by its spread, moved by its offset and blurred, behind
    /// the fill so that only what passes the edge shows.
    private func outer(_ layer: ShadowLayer) -> some View {
        RoundedRectangle(cornerRadius: radius + max(0, layer.spread), style: .continuous)
            .fill(layer.color.color)
            .padding(-layer.spread)
            .offset(x: layer.x, y: layer.y)
            .blur(radius: layer.blur / 2)
    }

    /// An inner layer: the color everywhere inside the shape except where the shape, moved by
    /// the offset and shrunk by the spread, still covers it.
    private func inner(_ layer: ShadowLayer, shape: RoundedRectangle) -> some View {
        Rectangle()
            .fill(layer.color.color)
            .mask {
                ZStack {
                    Rectangle()
                    shape.inset(by: layer.spread)
                        .offset(x: layer.x, y: layer.y)
                        .blur(radius: layer.blur / 2)
                        .blendMode(.destinationOut)
                }
                .compositingGroup()
            }
            .clipShape(shape)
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

    func machinedPrimaryButton(radius: CGFloat = Metrics.Radius.control) -> some View {
        machined(.primary, radius: radius)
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
                items: items.map { MachinedMenuList<Value>.Row(value: $0.value, title: $0.title, detail: $0.detail) },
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

/// The opaque list a `MachinedMenuPicker` opens.
struct MachinedMenuList<Value: Hashable>: View {
    struct Row: Identifiable {
        let value: Value
        let title: String
        var detail: String?
        var id: Value { value }
    }

    let items: [Row]
    let selection: Value?
    let onPick: (Value) -> Void
    let onClose: () -> Void

    @State private var cursor: Int?
    @FocusState private var focused: Bool
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                row(item, index: index)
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
            if let cursor, items.indices.contains(cursor) { onPick(items[cursor].value) }
            return .handled
        }
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
    }

    private func row(_ item: Row, index: Int) -> some View {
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
                    .foregroundStyle(palette.ink)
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
        .onHover { inside in
            if inside { cursor = index }
        }
        .accessibilityAddTraits(item.value == selection ? .isSelected : [])
    }

    private func move(_ step: Int) {
        guard !items.isEmpty else { return }
        let start = cursor ?? (step > 0 ? -1 : items.count)
        cursor = min(max(start + step, 0), items.count - 1)
    }
}

// MARK: - Segmented control with a pending choice

/// A recessed segmented control, such as `closed | limited | open`. The knob sits on what the
/// engine says (`active`), never on what was asked: a choice that was sent and is not done yet
/// (`pending`) shows as a dashed ghost knob with a spinner, and the real knob moves only when
/// the engine confirms it.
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

    var body: some View {
        let height: CGFloat = compact ? 26 : 30
        let activeIndex = options.firstIndex(of: active)
        let pendingIndex = pending.flatMap { p in p == active ? nil : options.firstIndex(of: p) }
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

/// A host in a list of hosts, in mono, with a button to take it out when `onRemove` is set.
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
        .fixedSize()
    }
}

/// A key or a shortcut, written as the keys are named on the Mac: `⌘K`.
typealias KeyCap = Keycap
