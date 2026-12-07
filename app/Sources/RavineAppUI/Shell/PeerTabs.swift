import RavineAppCore
import SwiftUI

struct ComputerSwitcher: View {
    let store: RavineStore
    let shell: ShellState
    let computer: FleetComputerSummary

    @Environment(\.palette) private var palette

    var body: some View {
        Button { shell.toggleSwitcher() } label: {
            HStack(spacing: 6) {
                ShellAperture(store: store, computer: computer)
                WidthCap(max: 180) {
                    Text(computer.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.ink3)
            }
        }
        .buttonStyle(ShellPillStyle(active: shell.showsSwitcher))
        .help("Switch computer")
        .accessibilityLabel("Switch computer")
        .accessibilityValue(computer.name)
        .accessibilityIdentifier(RavineAccessibilityID.topBarSwitcher)
        .tracedTopBarFrame(RavineAccessibilityID.topBarSwitcher)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(ShellSpace.name))
        } action: { frame in
            shell.switcherAnchor = frame
        }
    }
}

struct ShellAperture: View {
    let store: RavineStore
    let computer: FleetComputerSummary

    var body: some View {
        ContainmentApertureView(
            model: ApertureModel(summary: computer, profile: store.feed(computer.id).aperture,
                                 isObserved: computer.state != .notObserved),
            size: DesignGeometry.Aperture.titlebarSize
        )
        .allowsHitTesting(false)
    }
}

struct ShellComputerAlerts: View {
    let computer: FleetComputerSummary

    var body: some View {
        HStack(spacing: 3) {
            if computer.waitingLinkCount > 0 {
                AlertChip(tone: .amber, text: computer.waitingLinkCount == 1 ? "1 link" : "\(computer.waitingLinkCount) links")
            }
            if computer.recentRefusedCount > 0 { AlertChip(tone: .carmine, text: "\(computer.recentRefusedCount) refused") }
            if computer.hasRecentGap { AlertChip(tone: .amber, text: "gap") }
            if computer.hasVerifyFailure { AlertChip(tone: .carmine, text: "verify") }
        }
    }
}

// MARK: - List of every computer

/// Every computer, hung under the pill that opened it, with the way to make one more at its
/// end. A click outside or Escape closes it; the arrow keys and Return pick a row, and the list
/// scrolls to keep the picked row in view.
struct PeerSwitcherLayer: View {
    let store: RavineStore
    let shell: ShellState

    /// The row the arrow keys are on: a computer, or the row that makes one. `nil` until a row
    /// is picked.
    @State private var cursor: SwitcherCursor?
    @FocusState private var focused: Bool

    private static let width: CGFloat = 332
    private static let rowHeight: CGFloat = 28
    private static let visibleRows = 12

    var body: some View {
        let peers = store.fleetSummary.computers
        let ids = peers.map(\.id)
        let anchor = shell.switcherAnchor

        GeometryReader { proxy in
            let x = max(8, min(anchor.minX, proxy.size.width - Self.width - 8))

            ZStack(alignment: .topLeading) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { shell.closeSwitcher() }

                list(peers)
                    .frame(width: Self.width)
                    .machinedPopover()
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(RavineAccessibilityID.switcherList)
                    .accessibilityLabel("Computers")
                    .offset(x: x, y: max(anchor.maxY + 6, DesignTokens.Layout.titlebarHeight + 4))
            }
        }
        .background(alignment: .topLeading) {
            KeyFocusSink(focus: $focused)
        }
        .onKeyPress(.downArrow) {
            cursor = SwitcherCursor.move(cursor, delta: 1, in: ids)
            return .handled
        }
        .onKeyPress(.upArrow) {
            cursor = SwitcherCursor.move(cursor, delta: -1, in: ids)
            return .handled
        }
        .onKeyPress(.return) {
            switch cursor {
            case .computer(let id) where ids.contains(id):
                open(id)
            case .newComputer:
                shell.open(.newComputer)
            case .computer, nil:
                return .ignored
            }
            return .handled
        }
        .onKeyPress(.escape) {
            shell.closeSwitcher()
            AppKitTracerBridge.shared.noteEscape("panel.escape.switcher", fields: ["step": "close"])
            return .handled
        }
        // A computer added or dropped while the list is open leaves the cursor on the computer
        // it was on; when that computer is dropped, no row is picked.
        .onChange(of: ids) { _, ids in cursor = cursor?.reconciled(with: ids) }
        .onAppear {
            cursor = store.activeComputerId.flatMap { ids.contains($0) ? .computer($0) : nil }
            focused = true
            AppKitTracerBridge.shared.noteSwitcherMounted(true)
        }
        .onDisappear {
            ShellState.releaseOrphanedResponder()
            AppKitTracerBridge.shared.noteSwitcherMounted(false)
        }
    }

    private func list(_ peers: [FleetComputerSummary]) -> some View {
        let content = CGFloat(peers.count) * Self.rowHeight + 12

        return VStack(spacing: 0) {
            if !peers.isEmpty {
                ScrollViewReader { scroller in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(peers, id: \.id) { computer in
                                row(computer, highlighted: cursor == .computer(computer.id))
                                    .id(computer.id)
                            }
                        }
                        .padding(6)
                    }
                    .scrollIndicators(.never)
                    .frame(height: min(content, CGFloat(Self.visibleRows) * Self.rowHeight + 12))
                    .onChange(of: cursor) { _, cursor in
                        guard case .computer(let id) = cursor else { return }
                        scroller.scrollTo(id)
                    }
                    .onAppear {
                        if case .computer(let id) = cursor { scroller.scrollTo(id) }
                    }
                }
                Hairline()
            }
            ShellRow(highlighted: cursor == .newComputer) {
                shell.open(.newComputer)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 8)
                        .accessibilityHidden(true)
                    Text("New computer…")
                        .font(.ravine(.body, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Keycap(text: "⌘N")
                }
                .frame(height: Self.rowHeight)
            }
            .padding(6)
        }
    }

    private func row(_ computer: FleetComputerSummary, highlighted: Bool) -> some View {
        ShellRow(highlighted: highlighted) {
            open(computer.id)
        } label: {
            HStack(spacing: 8) {
                ShellAperture(store: store, computer: computer)
                Text(computer.name)
                    .font(.ravine(.body, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                ShellComputerAlerts(computer: computer)
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .opacity(computer.id == store.activeComputerId ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .frame(height: Self.rowHeight)
        }
        .accessibilityAddTraits(computer.id == store.activeComputerId ? .isSelected : [])
    }

    private func open(_ id: UInt64) {
        shell.closeSwitcher()
        store.openComputer(id)
    }
}

/// The row of the list of computers the arrow keys are on. It names a computer by its id, so a
/// computer added or dropped while the list is open never moves it onto another row.
enum SwitcherCursor: Equatable {
    case computer(UInt64)
    case newComputer

    /// The rows in the order shown: the computers, then the row that makes one.
    static func rows(_ ids: [UInt64]) -> [SwitcherCursor] {
        ids.map(SwitcherCursor.computer) + [.newComputer]
    }

    /// `delta` rows on from `cursor`, stopping at the first and last rows. With no cursor, or one
    /// on a computer no longer listed, down goes to the first row and up to the last.
    static func move(_ cursor: SwitcherCursor?, delta: Int, in ids: [UInt64]) -> SwitcherCursor {
        let rows = rows(ids)
        guard let cursor, let index = rows.firstIndex(of: cursor) else {
            return delta > 0 ? rows[0] : rows[rows.count - 1]
        }
        return rows[min(max(index + delta, 0), rows.count - 1)]
    }

    /// This cursor once the list shows `ids`: on its computer while that computer is listed,
    /// and `nil` once it was dropped, so Return opens nothing the person did not pick.
    func reconciled(with ids: [UInt64]) -> SwitcherCursor? {
        guard case .computer(let id) = self, !ids.contains(id) else { return self }
        return nil
    }
}
