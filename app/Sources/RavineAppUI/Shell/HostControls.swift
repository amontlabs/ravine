import RavineAppCore
import SwiftUI

/// The 26×16pt switch of a host's `Read traffic`, matching `.tg` in the HTML workbench: a
/// recessed track, Clay when on. On a closed computer it is shown off and disabled, and says
/// why: no traffic leaves it to be read, whatever reading is stored for the host.
struct ReadTrafficSwitch: View {
    let isOn: Bool
    let host: String
    var closed = false
    let action: @MainActor () -> Void

    /// Whether the switch shows reading on: never on a closed computer.
    var shownOn: Bool { isOn && !closed }

    var body: some View {
        BoundarySwitch(
            isOn: shownOn, help: closed ? DesignCopy.Hosts.readClosed : DesignCopy.Hosts.readColumn,
            label: "\(DesignCopy.Hosts.readToggle) \(host)", action: action)
    }
}

/// A 26×16pt switch matching `.tg` in the HTML workbench: Clay with its knob at the end when
/// on, a machined recess when off.
struct BoundarySwitch: View {
    let isOn: Bool
    let help: String
    let label: String
    let action: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? palette.clay : .clear)
                    .background { if !isOn { Color.clear.machinedRecess(radius: 8) } }
                Circle()
                    .fill(isOn ? palette.invInk : (hovering && isEnabled ? palette.e4 : palette.e3))
                    .frame(width: 12, height: 12)
                    .padding(2)
            }
            .frame(width: 26, height: 16)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
        .help(help)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "on" : "off")
        .accessibilityAddTraits(.isToggle)
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.select, value: isOn)
    }
}

/// A 14pt opt-in box with its label and one muted line under it, matching `.ck` in the HTML
/// workbench.
struct OptInBox: View {
    let isOn: Bool
    let title: String
    let hosts: [String]
    let why: String
    let action: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                        .fill(isOn ? palette.clay : (hovering ? palette.e3 : .clear))
                        .background {
                            if !isOn { Color.clear.machinedRecess(radius: Metrics.Radius.badge) }
                        }
                    if isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(palette.invInk)
                    }
                }
                .frame(width: 14, height: 14)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                VStack(alignment: .leading, spacing: 2) {
                    (Text(title + " ")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink)
                        + Text(hosts.joined(separator: ", "))
                        .font(RavineFonts.monoFont(size: 12))
                        .foregroundStyle(palette.ink))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(why)
                        .font(RavineFonts.font(size: 11.5))
                        .foregroundStyle(palette.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) \(hosts.joined(separator: ", "))")
        .accessibilityValue(isOn ? "on" : "off")
        .accessibilityAddTraits(.isToggle)
        .onHover { hovering = $0 }
    }
}

/// What attaching a secret here needs, under an attach form: a box for allowing its hosts in
/// limited mode, a box for reading them, and a note when the network is closed. Both boxes
/// start unticked, and what is unticked is not turned on.
struct AttachNeedsBlock: View {
    let needs: AttachNeeds
    @Binding var allow: Bool
    @Binding var read: Bool

    @Environment(\.palette) private var palette

    var body: some View {
        if !needs.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if !needs.allow.isEmpty {
                    OptInBox(
                        isOn: allow, title: DesignCopy.Hosts.attachAllow, hosts: needs.allow,
                        why: DesignCopy.Hosts.attachAllowWhy) { allow.toggle() }
                }
                if !needs.read.isEmpty {
                    OptInBox(
                        isOn: read, title: DesignCopy.Hosts.attachRead, hosts: needs.read,
                        why: DesignCopy.Hosts.attachReadWhy) { read.toggle() }
                }
                if needs.closed {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "lock")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.amberText)
                            .accessibilityHidden(true)
                        Text(DesignCopy.Hosts.attachClosed)
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                            .fill(palette.amberWash))
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.top, 2)
        }
    }
}
