import RavineAppCore
import RavineClient
import SwiftUI

/// The sleek machined `e3` dialog that sets up a computer: its name and starting network mode.
///
/// Nothing is shown before the engine has it (`app-shows-only-real-states`): the dialog waits
/// while setup is under way. Once done, it closes and opens the new computer.
struct NewComputerPanel: View {
    let store: RavineStore
    let onClose: @MainActor () -> Void

    @State private var name = ""
    @State private var choice = NetworkMode.limited
    @State private var mine: Submission?
    @State private var asked: (name: String, history: String?)?
    @FocusState private var nameFocused: Bool

    @Environment(\.palette) private var palette

    private static let width: CGFloat = 400

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var sendingOwn: Bool {
        store.sent(mine)?.isBusy == true
    }

    private var busy: Bool {
        sendingOwn || store.actions[.newComputer(name: trimmedName)] != nil
    }

    var body: some View {
        FloatingPanelLayer(
            width: Self.width, onDismiss: close, accessibilityIdentifier: RavineAccessibilityID.panelNewComputer,
            accessibilityTitle: "New computer", topInset: 64, dimBackdrop: false
        ) {
            VStack(alignment: .leading, spacing: 0) {
                PanelHeader(
                    title: "New computer", closeAccessibilityIdentifier: RavineAccessibilityID.panelNewComputerClose,
                    onClose: close)
                Hairline()
                form
                Hairline()
                footer
            }
            .background(palette.e3)
            .onKeyPress(.escape) {
                escape()
                return .handled
            }
        }
        .onExitCommand { escape() }
        .onAppear {
            nameFocused = true
            AppKitTracerBridge.shared.notePanelMounted(.newComputer, mounted: true)
        }
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            nameFocused = true
        }
        .onDisappear {
            mine = nil
            ShellState.releaseOrphanedResponder()
            AppKitTracerBridge.shared.notePanelMounted(.newComputer, mounted: false)
        }
        .onChange(of: store.sent(mine)?.isDone == true) { _, done in
            if done { openMade() }
        }
        .onChange(of: name) { if !sendingOwn { mine = nil } }
        .onChange(of: choice) { if !sendingOwn { mine = nil } }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Name")
                FieldShell(isFocused: nameFocused) {
                    ZStack(alignment: .leading) {
                        if name.isEmpty {
                            Text("name")
                                .foregroundStyle(palette.ink3)
                                .lineLimit(1)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        TextField("", text: $name)
                            .textFieldStyle(.plain)
                            .foregroundStyle(palette.ink)
                            .tint(palette.ink)
                            .focused($nameFocused)
                            .onSubmit { create() }
                            .accessibilityLabel("Name")
                            .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerNameField)
                    }
                    .font(.ravineMono(Metrics.controlTextSize(compact: false)))
                }
                .onTapGesture { nameFocused = true }
                .disabled(sendingOwn)
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Network")
                SegmentedGhostControl(options: [.closed, .limited, .open], active: choice, title: \.title) { choice = $0 }
                    .disabled(sendingOwn)
                HStack(spacing: 6) {
                    Image(systemName: choice.symbol)
                        .font(.system(size: 10, weight: .medium))
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    Text(choice.summary)
                        .font(.ravine(.small))
                        .lineLimit(1)
                }
                .foregroundStyle(palette.ink2)
            }
            if let text = store.sent(mine)?.text {
                Text(text)
                    .font(.ravine(.small))
                    .foregroundStyle(store.sent(mine)?.isBusy == true ? palette.ink2 : palette.carmine)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !store.connectionState.isLive && !busy {
                Text(store.connectionState.userMessage)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if busy, store.sent(mine)?.text == nil {
                HStack(spacing: 6) {
                    BusySpinner(size: 11, color: palette.ink2)
                    Text(UserAction.Kind.setUpComputer.progressText)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            ActionButton(title: "Cancel") { close() }
                .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerCancel)
            ActionButton(title: "Set up", role: .primary, isBusy: busy) { create() }
                .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerCreate)
                .disabled(!busy && (trimmedName.isEmpty || !store.connectionState.isLive))
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }

    private func escape() {
        AppKitTracerBridge.shared.noteEscape("panel.escape.newComputer", fields: ["step": "close"])
        close()
    }

    private func close() {
        mine = nil
        asked = nil
        onClose()
    }

    private func create() {
        let name = trimmedName
        guard !busy, !name.isEmpty else { return }
        let history = store.projection?.history
        asked = (name, history)
        mine.record(store.submit(.setUpComputer(name: name, networkMode: choice), history: history))
    }

    /// The computer to open once the setup named `name`, asked in `history`, is done: the one
    /// the engine said it made, or, when its answer named none, the one of that name. None in
    /// another history, where the same number names another computer.
    static func computerToOpen(
        after accepted: RavineAcceptedResult, name: String, askedIn history: String?, store: RavineStore
    ) -> UInt64? {
        guard let p = store.projection, p.history == history else { return nil }
        if let made = accepted.computer { return p.computer(made) != nil ? made : nil }
        return p.computers.first { $0.name == name }?.id
    }

    private func openMade() {
        guard case .started(let id)? = mine, case .ended(let ended)? = store.actions[id],
              case .done(let accepted) = ended.end
        else { return }
        let made = asked.flatMap { Self.computerToOpen(after: accepted, name: $0.name, askedIn: $0.history, store: store) }
        close()
        if let made { store.openComputer(made) }
    }
}
