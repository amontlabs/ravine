import RavineAppCore
import RavineClient
import SwiftUI

struct BoundaryDockContent: View {
    let store: RavineStore
    let shell: ShellState
    let computer: ComputerRow

    @Environment(\.palette) private var palette
    @State private var showsSettings = false

    var body: some View {
        let host = DockHost.computer(computer.id)
        let history = store.projection?.history
        let change = store.actions[.networkMode(computer: computer.id)]
        let pending: NetworkMode? = if case .setNetworkMode(let mode)? = change?.intent { mode } else { nil }

        VStack(spacing: 0) {
            PanelHeader(title: "Boundary", closesOnEscape: false, onClose: { shell.closeDock(for: host) }) {
                Text(computer.name)
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    SectionHeader("Network")
                    SegmentedGhostControl(
                        options: [.closed, .limited, .open], active: computer.networkMode, pending: pending,
                        title: \.title, pendingText: change?.isUnknown == true ? "Outcome unknown" : DesignCopy.Progress.mode
                    ) { mode in
                        guard change == nil else { return }
                        store.submit(.setNetworkMode(computer: computer.id, mode: mode), history: history)
                    }
                    .disabled(!store.connectionState.isLive || store.computerIsHeld(computer.id))
                    SectionHeader("Allowed hosts")
                    if computer.hosts.isEmpty {
                        Text("No hosts allowed")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink2)
                    } else {
                        FlowLayout {
                            ForEach(computer.hosts, id: \.self) { host in MachinedHostChip(host: host) }
                        }
                    }
                    HStack(spacing: 8) {
                        ActionButton(title: "Network settings", size: .compact) { showsSettings = true }
                        Spacer(minLength: 0)
                        ActionButton(title: "All secrets", symbol: "key.horizontal", size: .compact) {
                            shell.openDock(.secrets(returnToBoundary: true), for: host)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
        }
        .sheet(isPresented: $showsSettings) {
            ComputerSettingsSheet(store: store, computer: computer) { showsSettings = false }
        }
    }
}
