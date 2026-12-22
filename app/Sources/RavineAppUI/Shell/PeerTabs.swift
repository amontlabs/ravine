import RavineAppCore
import RavineClient
import SwiftUI

extension ComputerState {
    /// The workbench's wording for one computer state (`design/copy.json`).
    var workbenchTitle: String {
        switch self {
        case .running: DesignCopy.StateWord.running
        case .paused: DesignCopy.StateWord.paused
        case .stopped: DesignCopy.StateWord.stopped
        case .settingUp: DesignCopy.StateWord.settingUp
        case .starting: DesignCopy.StateWord.starting
        case .restoring: DesignCopy.StateWord.restoring
        case .stopping: DesignCopy.StateWord.stopping
        case .dropping: DesignCopy.StateWord.dropping
        case .pausing: DesignCopy.Progress.pause + "…"
        case .resuming: DesignCopy.Progress.resume + "…"
        case .notObserved: DesignCopy.StateWord.notObserved
        }
    }
}

struct ComputerSwitcher: View {
    let store: RavineStore
    let shell: ShellState
    let computer: FleetComputerSummary

    @Environment(\.palette) private var palette

    var body: some View {
        Button { shell.toggleSwitcher() } label: {
            HStack(spacing: 7) {
                ShellAperture(store: store, computer: computer)
                WidthCap(max: 180) {
                    Text(computer.name)
                        .font(.ravine(.body, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.ink3)
            }
        }
        .buttonStyle(TitlebarFlatButtonStyle(active: shell.showsSwitcher, leadingPadding: 5, trailingPadding: 6))
        .help("\(computer.name) · \(computer.state.workbenchTitle) · \(computer.networkMode.rawValue) · Switch computer")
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

/// What waits for the owner, in words: `1 held request, 2 links`.
enum WaitingWords {
    static func of(held: Int, links: Int) -> String {
        var parts: [String] = []
        if held > 0 { parts.append(held == 1 ? "1 held request" : "\(held) held requests") }
        if links > 0 { parts.append(links == 1 ? "1 link" : "\(links) links") }
        return parts.joined(separator: ", ")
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
    /// How many requests it holds for an answer.
    let held: Int

    var body: some View {
        HStack(spacing: 4) {
            if held > 0 { AlertChip(tone: .amber, text: "\(held) held") }
            if computer.waitingLinkCount > 0 {
                AlertChip(tone: .amber, text: computer.waitingLinkCount == 1 ? "1 link" : "\(computer.waitingLinkCount) links")
            }
            if computer.recentRefusedCount > 0 { AlertChip(tone: .carmine, text: "\(computer.recentRefusedCount) refused") }
            if computer.hasRecentGap { AlertChip(tone: .amber, text: "gap") }
            if computer.hasVerifyFailure { AlertChip(tone: .carmine, text: "verify") }
        }
    }
}

/// Compact mono flag badges matching `.flag.w`, `.flag.g`, `.flag.f` in `design/workbench/index.html`.
struct SwitcherFlagBadges: View {
    let computer: FleetComputerSummary
    /// How many requests it holds for an answer.
    let held: Int

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 4) {
            if held + computer.waitingLinkCount > 0 {
                Text(verbatim: "\(held + computer.waitingLinkCount)")
                    .font(RavineFonts.monoFont(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.amber)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 16, minHeight: 16)
                    .background(RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous).fill(palette.amberWash))
                    .help(WaitingWords.of(held: held, links: computer.waitingLinkCount))
            }
            if computer.hasRecentGap {
                Text("gap")
                    .font(RavineFonts.monoFont(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.amber)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 16, minHeight: 16)
                    .overlay(
                        RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                            .strokeBorder(palette.amber.opacity(0.5), lineWidth: 1)
                    )
                    .help("Record gap near the end")
            }
            if computer.hasVerifyFailure {
                Text("!")
                    .font(RavineFonts.monoFont(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.carmine)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 16, minHeight: 16)
                    .background(RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous).fill(palette.carmineWash))
                    .help("Verify record failed")
            }
        }
    }
}

// MARK: - List of every computer

/// Every computer, hung under the breadcrumb that opened it, matching `menuHTML('switcher')`:
/// 300pt wide machined `e3` menu, `"COMPUTERS N"` header, flagged computers sorted first, each
/// row showing `[18pt aperture] <name> <state · mode> <mini amber/carmine flags>`, plus any
/// in-flight setup/fork ghost rows and a New computer entry.
struct PeerSwitcherLayer: View {
    let store: RavineStore
    let shell: ShellState

    @State private var cursor: SwitcherCursor?
    @FocusState private var focused: Bool

    @Environment(\.palette) private var palette

    private static let width: CGFloat = 300
    private static let rowHeight: CGFloat = DesignTokens.Layout.rowHeight
    private static let visibleRows = 12

    /// Sorts computers needing attention (held requests, waiting links, recent end gap, failed verify) first
    /// while preserving relative order inside each group.
    static func orderedPeers(_ peers: [FleetComputerSummary], held: [UInt64: Int] = [:]) -> [FleetComputerSummary] {
        let flagged = peers.filter { isFlagged($0, held: held[$0.id, default: 0]) }
        let quiet = peers.filter { !isFlagged($0, held: held[$0.id, default: 0]) }
        return flagged + quiet
    }

    static func isFlagged(_ computer: FleetComputerSummary, held: Int = 0) -> Bool {
        held > 0 || computer.waitingLinkCount > 0 || computer.hasRecentGap || computer.hasVerifyFailure
    }

    /// How many computers other than `computer` have something that needs the person.
    static func othersWaiting(in store: RavineStore, excluding computer: UInt64) -> Int {
        let held = store.heldRequests
        return store.fleetSummary.computers.count { $0.id != computer && isFlagged($0, held: held[$0.id, default: 0]) }
    }

    var body: some View {
        let peers = Self.orderedPeers(store.fleetSummary.computers, held: store.heldRequests)
        let ghosts = pendingGhosts
        let ids = peers.map(\.id)
        let anchor = shell.switcherAnchor

        GeometryReader { proxy in
            let x = max(8, min(anchor.minX, proxy.size.width - Self.width - 8))

            ZStack(alignment: .topLeading) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { shell.closeSwitcher() }

                menu(peers: peers, ghosts: ghosts)
                    .frame(width: Self.width)
                    .clipShape(RoundedRectangle(cornerRadius: Metrics.Radius.popover, style: .continuous))
                    .machinedPopover()
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(RavineAccessibilityID.switcherList)
                    .accessibilityLabel("Computers")
                    .offset(x: x, y: max(anchor.maxY + 4, DesignTokens.Layout.titlebarHeight + 4))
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

    private struct GhostEntry: Identifiable {
        let id: String
        let name: String
        let detail: String
        let progress: String
    }

    private var pendingGhosts: [GhostEntry] {
        store.actions.underWay.compactMap { action in
            guard let intent = action.intent else { return nil }
            switch intent {
            case .setUpComputer(let name, _):
                return GhostEntry(
                    id: "setup-\(action.id.value)",
                    name: name,
                    detail: "new",
                    progress: DesignCopy.Progress.setUp + "…"
                )
            case .forkComputer(let source, let cp, let name):
                let sourceName = store.computerName(source) ?? "#\(source)"
                return GhostEntry(
                    id: "fork-\(action.id.value)",
                    name: name,
                    detail: "fork of \(sourceName) #\(cp)",
                    progress: DesignCopy.Progress.fork + "…"
                )
            default:
                return nil
            }
        }
    }

    private func menu(peers: [FleetComputerSummary], ghosts: [GhostEntry]) -> some View {
        let totalRows = peers.count + ghosts.count
        let contentHeight = CGFloat(totalRows) * Self.rowHeight

        return MachinedMenuSurface(minWidth: Self.width) {
            MachinedMenuSectionHeader(title: "Computers", detail: "\(peers.count)")

            if totalRows > 0 {
                ScrollViewReader { scroller in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(peers, id: \.id) { computer in
                                row(computer, highlighted: cursor == .computer(computer.id))
                                    .id(computer.id)
                            }
                            ForEach(ghosts) { ghost in
                                ghostRow(ghost)
                            }
                        }
                    }
                    .scrollIndicators(.never)
                    .frame(height: min(contentHeight, CGFloat(Self.visibleRows) * Self.rowHeight))
                    .onChange(of: cursor) { _, cursor in
                        guard case .computer(let id) = cursor else { return }
                        scroller.scrollTo(id)
                    }
                    .onAppear {
                        if case .computer(let id) = cursor { scroller.scrollTo(id) }
                    }
                }
            }

            MachinedMenuSeparator()

            ShellRow(highlighted: cursor == .newComputer, radius: Metrics.Radius.badge, horizontalPadding: 9) {
                shell.open(.newComputer)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.ink2)
                        .frame(width: DesignGeometry.Aperture.titlebarSize)
                        .accessibilityHidden(true)
                    Text("New computer…")
                        .font(RavineFonts.font(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text("⌘N")
                        .font(RavineFonts.monoFont(size: 11, weight: .regular))
                        .foregroundStyle(palette.ink3)
                }
                .frame(height: Self.rowHeight)
            }
        }
    }

    private func row(_ computer: FleetComputerSummary, highlighted: Bool) -> some View {
        let isCurrent = computer.id == store.activeComputerId
        return ShellRow(highlighted: highlighted, radius: Metrics.Radius.badge, horizontalPadding: 9) {
            open(computer.id)
        } label: {
            HStack(spacing: 9) {
                ShellAperture(store: store, computer: computer)
                Text(computer.name)
                    .font(RavineFonts.font(size: 12.5, weight: isCurrent ? .semibold : .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(verbatim: "\(computer.state.workbenchTitle) · \(computer.networkMode.rawValue)")
                    .font(RavineFonts.monoFont(size: 11.5))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
                Spacer(minLength: 6)
                SwitcherFlagBadges(computer: computer, held: store.heldRequests[computer.id, default: 0])
            }
            .frame(height: Self.rowHeight)
        }
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func ghostRow(_ ghost: GhostEntry) -> some View {
        HStack(spacing: 9) {
            BusySpinner(size: 11, color: palette.ink2)
                .frame(width: DesignGeometry.Aperture.titlebarSize)
            Text(ghost.name)
                .font(RavineFonts.font(size: 12.5, weight: .medium))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
            Text(ghost.detail)
                .font(RavineFonts.monoFont(size: 11.5))
                .foregroundStyle(palette.ink3)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(ghost.progress)
                .font(RavineFonts.monoFont(size: 10.5))
                .foregroundStyle(palette.ink3)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .frame(height: Self.rowHeight)
        .overlay {
            RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                .strokeBorder(palette.ink3, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                .padding(.vertical, 2)
        }
        .accessibilityElement(children: .combine)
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
