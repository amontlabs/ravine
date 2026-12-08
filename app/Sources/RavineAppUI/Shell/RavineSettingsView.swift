import AppKit
import RavineAppCore
import SwiftUI

/// Native macOS Settings window (`⌘,`) styled with Ravine's optical hardware palette and
/// controls (`guides/interface.md`: no native dropdowns, single visual family).
struct RavineSettingsView: View {
    @Binding var appearance: AppearanceChoice
    @Binding var quitBehavior: QuitBehavior

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("When quitting with active computers")
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(QuitBehavior.allCases) { option in
                        SettingsChoiceRow(
                            title: option.title,
                            subtitle: option.subtitle,
                            selected: quitBehavior == option
                        ) {
                            quitBehavior = option
                        }
                        .accessibilityIdentifier("ravine.settings.quitBehavior.\(option.rawValue)")
                    }
                }
                Text("When no computers are active, quitting Ravine also stops its engine.")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }

            Hairline()

            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("Appearance")
                HStack(spacing: 6) {
                    ForEach(AppearanceChoice.allCases) { choice in
                        SettingsSegmentButton(
                            title: choice.title,
                            selected: appearance == choice
                        ) {
                            appearance = choice
                        }
                        .accessibilityIdentifier("ravine.settings.appearance.\(choice.rawValue)")
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(palette.e1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.settingsWindow)
    }
}

private struct SettingsChoiceRow: View {
    let title: String
    let subtitle: String
    let selected: Bool
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    Circle()
                        .strokeBorder(selected ? palette.clay : palette.lineStrong, lineWidth: selected ? 1.5 : 1)
                        .frame(width: 14, height: 14)
                    if selected {
                        Circle()
                            .fill(palette.clay)
                            .frame(width: 6, height: 6)
                    }
                }
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.ravine(.body, weight: .medium))
                        .foregroundStyle(palette.ink)
                    Text(subtitle)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background {
            shape
                .fill(selected ? palette.clayWash : (hovered ? palette.e3 : palette.e2))
                .overlay(
                    shape.strokeBorder(
                        selected ? palette.clay : palette.line,
                        lineWidth: 1
                    )
                )
        }
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct SettingsSegmentButton: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        Button(action: action) {
            Text(title)
                .font(.ravine(.body, weight: selected ? .medium : .regular))
                .foregroundStyle(selected ? palette.ink : palette.ink2)
                .frame(maxWidth: .infinity)
                .frame(height: Metrics.regularHeight)
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background {
            shape
                .fill(selected ? palette.e3 : (hovered ? palette.e3.opacity(0.6) : palette.e2))
                .overlay(
                    shape.strokeBorder(
                        selected ? palette.clay : palette.line,
                        lineWidth: 1
                    )
                )
        }
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// Live status model shown in the compact non-modal quit progress panel while stopping computers.
@MainActor
@Observable
final class QuitProgressModel {
    var status: String

    init(status: String = "Stopping computers…") {
        self.status = status
    }
}

/// Compact floating progress view shown while Ravine stops active computers on Quit.
struct QuitProgressView: View {
    let model: QuitProgressModel
    let onCancel: @MainActor () -> Void
    let onKeepRunning: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                BusySpinner(size: 14, color: palette.clay)
                Text(model.status)
                    .font(.ravine(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(2)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", role: .ghost, size: .compact) {
                    onCancel()
                }
                ActionButton(title: "Quit and Keep Running", role: .secondary, size: .compact) {
                    onKeepRunning()
                }
            }
        }
        .padding(16)
        .frame(width: 340)
        .background(palette.e2)
    }
}
