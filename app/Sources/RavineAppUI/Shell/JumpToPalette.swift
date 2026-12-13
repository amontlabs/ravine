import RavineAppCore
import RavineClient
import SwiftUI

/// One place Jump to can go, or one thing it can do.
private struct JumpItem: Identifiable {
    enum Section: String, CaseIterable {
        case receipt = "Receipt"
        case goTo = "Go to"
        case computers = "Computers"
        case checkpoints = "Checkpoints"
        case actions = "Actions"
    }

    let id: String
    let title: String
    var section: Section
    var computer: FleetComputerSummary?
    var detail: String?
    var shortcut: String?
    var isDisabled: Bool = false
    /// Offered only once the person types.
    var searchOnly: Bool = false
    /// A destructive action: picking it asks for confirmation before running.
    var confirm: DestructiveConfirmation?
    let run: @MainActor () -> Void
}

/// Jump to (`⌘K`): 560pt machined `e3` palette matching `palItems` / `renderPalette` in
/// `design/workbench/index.html`. Sections always appear in order: `Receipt` (when typing
/// `#12 #15`), `Go to`, `Computers`, `Checkpoints`, `Actions` — places to go first, mutating
/// actions last, so `⌘K` then `↩` never changes anything by itself.
struct JumpToPalette: View {
    let store: RavineStore
    let shell: ShellState
    var fleet: FleetStore? = nil

    @State private var query = ""
    @State private var pickedId: String?
    @State private var pointerTracker = JumpPointerTracker()
    @State private var confirming: DestructiveConfirmation?
    @FocusState private var fieldFocused: Bool

    @Environment(\.palette) private var palette
    @Environment(\.fleet) private var envFleet

    private var resolvedFleet: FleetStore? { fleet ?? envFleet }

    static let width: CGFloat = 560
    static let topInset: CGFloat = 64
    static let rowHeight: CGFloat = 32
    static let sectionHeight: CGFloat = 24
    static let listPadding: CGFloat = 5
    static let maxListHeight: CGFloat = 330

    var body: some View {
        let items = matches
        let picked = Self.picked(in: items, id: pickedId)

        FloatingPanelLayer(
            width: Self.width, onDismiss: close, accessibilityIdentifier: RavineAccessibilityID.panelJumpTo,
            accessibilityTitle: "Jump to", topInset: Self.topInset, dimBackdrop: false
        ) {
            VStack(spacing: 0) {
                field(items, picked: picked)
                Hairline()
                if let asking {
                    confirmation(asking)
                } else {
                    results(items, picked: picked)
                }
            }
            .background(palette.e3)
        }
        .onChange(of: asking == nil) { _, gone in
            if gone { confirming = nil }
        }
        .onAppear {
            fieldFocused = true
            loadCheckpoints()
            resolvedFleet?.refreshLocalSshInclude()
            resolvedFleet?.refreshCliLinkState()
            shell.registerInlineOverlayEscape(for: .panel(.jumpTo)) { cancelConfirmationIfNeeded() }
            AppKitTracerBridge.shared.notePanelMounted(.jumpTo, mounted: true)
        }
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            fieldFocused = true
        }
        .onDisappear {
            shell.clearInlineOverlayEscape(for: .panel(.jumpTo))
            ShellState.releaseOrphanedResponder()
            AppKitTracerBridge.shared.notePanelMounted(.jumpTo, mounted: false)
        }
        .onChange(of: query) { _, _ in
            pickedId = nil
            confirming = nil
        }
        .onExitCommand { escape() }
    }

    /// An implicit selection never picks a disabled item or asks for a destructive action.
    private static func picked(in items: [JumpItem], id: String?) -> String? {
        if let id, items.contains(where: { $0.id == id }) { return id }
        return items.first { $0.confirm == nil && !$0.isDisabled }?.id ?? items.first?.id
    }

    /// Computes a list height that ends on a whole row (never cutting through row text and never
    /// ending on a section heading), bounded by `maxHeight`.
    static func snappedListHeight(sectionHeaders: [Bool], maxHeight: CGFloat = maxListHeight) -> CGFloat {
        guard !sectionHeaders.isEmpty else { return rowHeight + 2 * listPadding }
        var total: CGFloat = listPadding
        var lastFit: CGFloat = 0
        for hasHeader in sectionHeaders {
            if hasHeader { total += sectionHeight }
            total += rowHeight
            if total + listPadding <= maxHeight {
                lastFit = total + listPadding
            }
        }
        if total + listPadding <= maxHeight {
            return total + listPadding
        }
        return lastFit > 0 ? lastFit : maxHeight
    }

    // MARK: Parts

    private func field(_ items: [JumpItem], picked: String?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.ink3)
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if query.isEmpty {
                    Text("Computer, checkpoint or #12 #15")
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $query)
                    .textFieldStyle(.plain)
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .focused($fieldFocused)
                    .onSubmit {
                        if let asking { confirm(asking) } else { run(picked) }
                    }
                    .onKeyPress(.downArrow) {
                        if confirming == nil { move(1, in: items, from: picked) }
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        if confirming == nil { move(-1, in: items, from: picked) }
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        escape()
                        return .handled
                    }
                    .accessibilityLabel("Computer, checkpoint or #12 #15")
                    .accessibilityIdentifier(RavineAccessibilityID.panelJumpToField)
            }
            .font(RavineFonts.font(size: 14))
            Keycap(text: "esc")
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    /// The destructive action picked, while it still holds.
    private var asking: DestructiveConfirmation? {
        guard let confirming, store.activeComputerId == confirming.computer, confirming.holds(in: store) else { return nil }
        return confirming
    }

    private func confirmation(_ asking: DestructiveConfirmation) -> some View {
        let name = store.projection?.computer(asking.computer)?.name ?? "computer #\(asking.computer)"
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "\(asking.kind.title) \(name)?")
                .font(.ravine(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
            if let consequence = asking.kind.consequence {
                Text(consequence)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", size: .compact) {
                    confirming = nil
                    fieldFocused = true
                }
                ActionButton(title: asking.kind.title, role: .destructive, size: .compact) { confirm(asking) }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func results(_ items: [JumpItem], picked: String?) -> some View {
        if items.isEmpty {
            let reads = checkpointReads
            Text(Self.nothingMatches(reading: reads.reading, failed: reads.failed))
                .font(.ravine(.body))
                .foregroundStyle(palette.ink3)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .frame(minHeight: Self.rowHeight + 2 * Self.listPadding)
        } else {
            let headers: [Bool] = items.indices.map { i in i == 0 || items[i - 1].section != items[i].section }
            let listHeight = Self.snappedListHeight(sectionHeaders: headers)
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            if headers[index] {
                                Text(item.section.rawValue)
                                    .font(RavineFonts.font(size: 10, weight: .medium))
                                    .textCase(.uppercase)
                                    .tracking(0.9)
                                    .foregroundStyle(palette.ink3)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                                    .padding(.horizontal, 10)
                                    .padding(.bottom, 5)
                                    .frame(height: Self.sectionHeight)
                            }
                            ShellRow(
                                highlighted: item.id == picked && !item.isDisabled,
                                radius: Metrics.Radius.control,
                                horizontalPadding: 10
                            ) {
                                pick(item)
                            } label: {
                                JumpRow(store: store, item: item)
                                    .frame(height: Self.rowHeight)
                            }
                            .opacity(item.isDisabled ? 0.45 : 1)
                            .allowsHitTesting(!item.isDisabled)
                            .id(item.id)
                            .onContinuousHover(coordinateSpace: .global) { phase in
                                if case .active(let point) = phase, !item.isDisabled {
                                    pointerMoved(to: point, over: item.id)
                                }
                            }
                        }
                    }
                    .padding(Self.listPadding)
                }
                .scrollIndicators(.never)
                .frame(height: listHeight)
                .onChange(of: picked) { _, id in
                    if let id { scroller.scrollTo(id) }
                }
            }
        }
    }

    // MARK: Matching

    private var matches: [JumpItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let needle = trimmed.lowercased()
        var out: [JumpItem] = []

        if !needle.isEmpty, let spanItem = receiptSpanItem(for: trimmed) {
            out.append(spanItem)
        }

        let all = items(searching: !needle.isEmpty)
        if needle.isEmpty {
            return out + all.filter { !$0.searchOnly }
        }

        // Preserve workbench section order while scoring matches within each section so places
        // to go stay ahead of mutating actions even while filtering.
        for section in JumpItem.Section.allCases where section != .receipt {
            let sectionItems = all.filter { $0.section == section }
            let scored = sectionItems
                .compactMap { item -> (JumpItem, Int)? in
                    if section == .checkpoints, !out.isEmpty { return nil }
                    let haystack = [item.title, item.detail ?? ""].joined(separator: " ").lowercased()
                    guard let score = Self.fuzzyScore(needle, in: haystack) else { return nil }
                    return (item, score)
                }
                .enumerated()
                .sorted { a, b in a.element.1 != b.element.1 ? a.element.1 > b.element.1 : a.offset < b.offset }
                .map(\.element.0)
            if section == .checkpoints {
                out.append(contentsOf: scored.prefix(24))
            } else {
                out.append(contentsOf: scored)
            }
        }
        return out
    }

    /// Parses two positive checkpoint numbers written as `#A #B` (optionally separated by `->`, `→`, `-`, or `..`)
    /// into a `ReceiptSpan(from: A, to: B)`.
    static func parseReceiptSpan(_ query: String) -> ReceiptSpan? {
        let cleaned = query
            .replacingOccurrences(of: "→", with: " ")
            .replacingOccurrences(of: "->", with: " ")
            .replacingOccurrences(of: "..", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        let tokens = cleaned.split(whereSeparator: \.isWhitespace)
        guard tokens.count == 2 else { return nil }
        var numbers: [UInt64] = []
        for token in tokens {
            guard token.hasPrefix("#"),
                  let value = UInt64(token.dropFirst()),
                  value > 0
            else { return nil }
            numbers.append(value)
        }
        let span = ReceiptSpan(from: numbers[0], to: numbers[1])
        return span.isValid ? span : nil
    }

    private func receiptSpanItem(for query: String) -> JumpItem? {
        guard let parsed = Self.parseReceiptSpan(query), let rawFrom = parsed.from else { return nil }
        let from = min(rawFrom, parsed.to)
        let to = max(rawFrom, parsed.to)
        let span = ReceiptSpan(from: from, to: to)

        let store = self.store
        let shell = self.shell
        let computers = store.fleetSummary.computers
        // Find the computer whose loaded checkpoints own `to` (preferring active computer if multiple).
        let activeMatches = store.activeComputerId.flatMap { activeId -> FleetComputerSummary? in
            guard store.checkpointsByComputer[activeId]?.value?.contains(where: { $0.id == to }) == true else { return nil }
            return computers.first { $0.id == activeId }
        }
        let owner: FleetComputerSummary? = activeMatches ?? computers.first { computer in
            store.checkpointsByComputer[computer.id]?.value?.contains { $0.id == to } == true
        }
        guard let owner else {
            let loadingAny = computers.contains { store.checkpointsByComputer[$0.id]?.value == nil }
            return JumpItem(
                id: "receipt-span-missing-\(from)-\(to)",
                title: span.spanText,
                section: .receipt,
                detail: loadingAny ? "reading checkpoints…" : "no checkpoint #\(to)",
                isDisabled: true
            ) {}
        }
        guard isCausalAncestor(from: from, to: to, ownerId: owner.id) else {
            return JumpItem(
                id: "receipt-span-invalid-\(from)-\(to)",
                title: span.spanText,
                section: .receipt,
                detail: "#\(from) is not on the way to #\(to)",
                isDisabled: true
            ) {}
        }
        return JumpItem(
            id: "receipt-span-\(owner.id)-\(from)-\(to)",
            title: span.spanText,
            section: .receipt,
            detail: owner.name
        ) {
            shell.close(.jumpTo)
            _ = store.openReceipt(computer: owner.id, span: span)
        }
    }

    private func isCausalAncestor(from: UInt64, to: UInt64, ownerId: UInt64) -> Bool {
        var currentComp: UInt64? = ownerId
        var currentCp: UInt64? = to
        var steps = 0
        while let cid = currentComp, let cpId = currentCp, steps < 4096 {
            steps += 1
            if cpId == from { return true }
            let cps = store.checkpointsByComputer[cid]?.value ?? []
            if let cp = cps.first(where: { $0.id == cpId }) {
                if let parent = cp.parent {
                    if cps.contains(where: { $0.id == parent }) {
                        currentCp = parent
                        continue
                    }
                    if let parentComp = store.projection?.computer(cid)?.parentComputer {
                        currentComp = parentComp
                        currentCp = parent
                        continue
                    }
                } else if let comp = store.projection?.computer(cid),
                          let parentComp = comp.parentComputer,
                          let parentCp = comp.parentCheckpoint {
                    currentComp = parentComp
                    currentCp = parentCp
                    continue
                }
            }
            return false
        }
        return false
    }

    /// Whether every word of `needle` is found in `haystack` with its letters in order, and how
    /// well: letters that follow each other, and that start a word, count more. `nil` when a
    /// word is not found.
    static func fuzzyScore(_ needle: String, in haystack: String) -> Int? {
        var total = 0
        let text = Array(haystack)
        for word in needle.split(whereSeparator: \.isWhitespace) {
            var score = 0
            var at = text.startIndex
            var previous: Int?
            for letter in word {
                guard let found = text[at...].firstIndex(of: letter) else { return nil }
                score += 1
                if let previous, previous + 1 == found { score += 3 }
                if found == 0 || !(text[found - 1].isLetter || text[found - 1].isNumber) { score += 2 }
                previous = found
                at = found + 1
            }
            if haystack.contains(String(word)) { score += 10 }
            total += score
        }
        return total
    }

    /// What an empty list says. Checkpoints still being read, or that could not be read, may
    /// hold a match, so the list says so instead of that nothing matches.
    static func nothingMatches(reading: Int, failed: Int) -> String {
        func computers(_ n: Int) -> String { n == 1 ? "1 computer" : "\(n) computers" }
        var parts: [String] = []
        if reading > 0 { parts.append("Checkpoints of \(computers(reading)) are still being read.") }
        if failed > 0 { parts.append("Checkpoints of \(computers(failed)) could not be read.") }
        guard !parts.isEmpty else { return "Nothing matches." }
        let lead = reading > 0 ? "No match yet." : "Nothing matches."
        return ([lead] + parts).joined(separator: " ")
    }

    private var checkpointReads: (reading: Int, failed: Int) {
        var reading = 0
        var failed = 0
        for computer in store.peerComputers {
            let state = store.checkpointsByComputer[computer.id]
            if state?.isLoading == true {
                reading += 1
            } else if state?.error != nil || state?.unsupportedReason != nil {
                failed += 1
            } else if state?.value == nil, !store.connectionState.isConnected {
                failed += 1
            }
        }
        return (reading, failed)
    }

    // MARK: What it offers (places to go first, mutating actions last)

    private func items(searching: Bool) -> [JumpItem] {
        let store = store
        let shell = shell
        let host = shell.currentDockHost(for: store)
        var out: [JumpItem] = []

        // 1. Go to
        if let id = store.activeComputerId {
            out.append(JumpItem(id: "overview", title: "Overview", section: .goTo) {
                shell.close(.jumpTo)
                store.showOverview()
            })
            let activeLens = store.lens(of: id)
            let lenses: [(ComputerLens, String)] = [
                (.record, DesignCopy.Shortcut.recordLens),
                (.diff, DesignCopy.Shortcut.diffLens),
                (.network, DesignCopy.Shortcut.networkLens),
                (.traffic, DesignCopy.Shortcut.trafficLens),
            ]
            for (lens, shortcut) in lenses {
                out.append(JumpItem(
                    id: "lens-\(lens.rawValue)",
                    title: lens.title,
                    section: .goTo,
                    detail: activeLens == lens ? "shown" : nil,
                    shortcut: shortcut
                ) {
                    shell.close(.jumpTo)
                    store.selectLens(lens, computer: id)
                })
            }
            if !store.scope(of: id).isLive {
                out.append(JumpItem(
                    id: "toggle-receipt",
                    title: "Back to Live",
                    section: .goTo,
                    shortcut: DesignCopy.Shortcut.toggleReceipt
                ) {
                    shell.close(.jumpTo)
                    store.returnToLive(computer: id)
                })
            } else if let head = WorkspaceScoping.sortedCheckpoints(store: store, computer: id).last?.id {
                out.append(JumpItem(
                    id: "toggle-receipt",
                    title: "Receipt of the latest checkpoint",
                    section: .goTo,
                    shortcut: DesignCopy.Shortcut.toggleReceipt
                ) {
                    shell.close(.jumpTo)
                    _ = store.openReceipt(computer: id, span: ReceiptSpan(endingAt: head))
                })
            }
            out.append(JumpItem(
                id: "dock-boundary",
                title: "Boundary",
                section: .goTo,
                shortcut: DesignCopy.Shortcut.boundary
            ) {
                shell.close(.jumpTo)
                shell.openBoundary(for: id)
            })
        }
        out.append(JumpItem(
            id: "dock-secrets",
            title: "Secrets",
            section: .goTo,
            shortcut: DesignCopy.Shortcut.secrets
        ) {
            shell.close(.jumpTo)
            shell.showSecrets(for: host)
        })
        out.append(JumpItem(
            id: "panel-extensions",
            title: DesignCopy.Extensions.open,
            section: .goTo
        ) {
            shell.open(.extensions)
        })
        if let resolvedFleet {
            out += Self.serverGoToItems(fleet: resolvedFleet, shell: shell)
        }

        // 2. Computers
        for computer in store.fleetSummary.computers {
            out.append(JumpItem(
                id: "computer-\(computer.id)",
                title: computer.name,
                section: .computers,
                computer: computer,
                detail: "\(computer.state.workbenchTitle) · \(computer.networkMode.rawValue)"
            ) {
                shell.close(.jumpTo)
                store.openComputer(computer.id)
            })
        }

        // 3. Checkpoints (newest first across all computers; 6 at rest, 24 while searching)
        var allCheckpoints: [(computer: FleetComputerSummary, row: CheckpointRow)] = []
        for computer in store.fleetSummary.computers {
            for row in store.checkpointsByComputer[computer.id]?.value ?? [] {
                allCheckpoints.append((computer, row))
            }
        }
        allCheckpoints.sort { ($0.row.createdAtNs, $0.row.id) > ($1.row.createdAtNs, $1.row.id) }
        let limit = searching ? allCheckpoints.count : 6
        for entry in allCheckpoints.prefix(limit) {
            let named = entry.row.label.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
            let time = WorkbenchFormat.hourMinute(ns: entry.row.createdAtNs)
            out.append(JumpItem(
                id: "checkpoint-\(entry.computer.id)-\(entry.row.id)",
                title: "#\(entry.row.id)\(named)",
                section: .checkpoints,
                detail: "\(entry.computer.name) · \(time)"
            ) {
                shell.close(.jumpTo)
                _ = store.openReceipt(computer: entry.computer.id, span: ReceiptSpan(endingAt: entry.row.id))
            })
        }

        // 4. Actions (mutating actions LAST)
        if let id = store.activeComputerId, let computer = store.projection?.computer(id) {
            let live = store.connectionState.isLive
            out.append(JumpItem(
                id: "verify",
                title: "Verify record",
                section: .actions,
                shortcut: DesignCopy.Shortcut.verifyRecord,
                isDisabled: !live
            ) {
                shell.close(.jumpTo)
                Task { await store.verifyRecord(computer: id) }
            })
            out += actions(on: computer, live: live)
        }
        out.append(JumpItem(
            id: "panel-new",
            title: "New computer",
            section: .actions,
            shortcut: "⌘N"
        ) {
            shell.open(.newComputer)
        })
        if !store.connectionState.isLive {
            out.append(JumpItem(
                id: "reconnect",
                title: "Reconnect now",
                section: .actions,
                shortcut: "⌘R"
            ) {
                shell.close(.jumpTo)
                store.reconnectNow()
            })
        }
        return out
    }

    struct ServerGoToSpec: Equatable {
        let id: String
        let title: String
        let detail: String?
        let route: ServersPanelRoute
    }

    @MainActor
    static func serverGoToSpecs(fleet: FleetStore) -> [ServerGoToSpec] {
        var specs: [ServerGoToSpec] = [
            ServerGoToSpec(
                id: "servers-list",
                title: DesignCopy.Onboarding.hostsTitle,
                detail: nil,
                route: .list),
            ServerGoToSpec(
                id: "servers-add",
                title: DesignCopy.Onboarding.addHost,
                detail: nil,
                route: .add),
            ServerGoToSpec(
                id: "servers-this-mac",
                title: DesignCopy.Onboarding.thisMac,
                detail: nil,
                route: .thisMac),
        ]
        if !fleet.localSshInclude.isEnabled {
            specs.append(ServerGoToSpec(
                id: "servers-enable-ssh",
                title: DesignCopy.Onboarding.enableSsh,
                detail: DesignCopy.Onboarding.thisMac,
                route: .thisMac))
        }
        if fleet.cliLinkState.status != .linked {
            specs.append(ServerGoToSpec(
                id: "servers-install-cli",
                title: DesignCopy.Onboarding.installCli,
                detail: DesignCopy.Onboarding.thisMac,
                route: .thisMac))
        }
        return specs
    }

    @MainActor
    private static func serverGoToItems(fleet: FleetStore, shell: ShellState) -> [JumpItem] {
        serverGoToSpecs(fleet: fleet).map { spec in
            JumpItem(
                id: spec.id,
                title: spec.title,
                section: .goTo,
                detail: spec.detail
            ) {
                if spec.route == .add, case .live = fleet.addServerStage {
                    fleet.resetAddServer()
                }
                shell.openServers(spec.route)
            }
        }
    }

    private func actions(on computer: ComputerRow, live: Bool) -> [JumpItem] {
        let held = store.computerIsHeld(computer.id)
        let store = store
        let shell = shell
        let id = computer.id
        let history = store.projection?.history
        var out: [JumpItem] = []

        func add(
            _ title: String, _ action: UserAction,
            shortcut: String? = nil, searchOnly: Bool = false, disabled: Bool = false
        ) {
            let confirm = action.kind.isDestructive
                ? DestructiveConfirmation(kind: action.kind, computer: id, history: history) : nil
            out.append(JumpItem(
                id: "action-\(action.kind.rawValue)-\(id)",
                title: title,
                section: .actions,
                detail: computer.name,
                shortcut: shortcut,
                isDisabled: disabled,
                searchOnly: searchOnly,
                confirm: confirm
            ) {
                shell.close(.jumpTo)
                store.submit(action, history: history)
            })
        }

        let canCheckpoint = (computer.state == .running || computer.state == .paused) && live && !held
        add(
            "Take checkpoint",
            .createCheckpoint(computer: id),
            shortcut: DesignCopy.Shortcut.takeCheckpoint,
            disabled: !canCheckpoint
        )
        guard live, !held else { return out }
        switch computer.state {
        case .stopped:
            add("Start", .start(computer: id), searchOnly: true)
        case .running:
            add("Pause", .pause(computer: id), searchOnly: true)
        case .paused:
            add("Resume", .resume(computer: id), searchOnly: true)
        case .notObserved, .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
            break
        }
        if computer.state.canStop {
            add("Stop", .stop(computer: id), searchOnly: true)
        }
        return out
    }

    // MARK: Actions

    private func run(_ id: String?) {
        guard let id, let item = matches.first(where: { $0.id == id }), !item.isDisabled else { return }
        pick(item)
    }

    private func pick(_ item: JumpItem) {
        guard !item.isDisabled else { return }
        if let confirm = item.confirm {
            confirming = confirm
        } else {
            item.run()
        }
    }

    private func confirm(_ asking: DestructiveConfirmation) {
        confirming = nil
        guard asking.holds(in: store) else { return }
        shell.close(.jumpTo)
        asking.send(in: store)
    }

    private func move(_ step: Int, in items: [JumpItem], from id: String?) {
        let enabled = items.filter { !$0.isDisabled }
        guard !enabled.isEmpty else { return }
        let index = enabled.firstIndex { $0.id == id } ?? (step > 0 ? -1 : enabled.count)
        pickedId = enabled[min(max(index + step, 0), enabled.count - 1)].id
    }

    private func close() {
        shell.close(.jumpTo)
    }

    private func cancelConfirmationIfNeeded() -> Bool {
        guard confirming != nil else { return false }
        confirming = nil
        fieldFocused = true
        AppKitTracerBridge.shared.noteEscape("panel.escape.jumpTo", fields: ["step": "cancelConfirm"])
        return true
    }

    private func escape() {
        if cancelConfirmationIfNeeded() { return }
        AppKitTracerBridge.shared.noteEscape("panel.escape.jumpTo", fields: ["step": "close"])
        close()
    }

    private func pointerMoved(to point: CGPoint, over id: String) {
        guard let last = pointerTracker.last else {
            pointerTracker.last = point
            return
        }
        guard point != last else { return }
        pointerTracker.last = point
        if pickedId != id { pickedId = id }
    }

    private func loadCheckpoints() {
        guard store.connectionState.isLive else { return }
        let store = store
        for computer in store.fleetSummary.computers where store.checkpointsByComputer[computer.id] == nil {
            Task { await store.loadCheckpoints(computer: computer.id) }
        }
    }
}

private final class JumpPointerTracker {
    var last: CGPoint?
}

private struct JumpRow: View {
    let store: RavineStore
    let item: JumpItem

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            if let computer = item.computer {
                ShellAperture(store: store, computer: computer)
            }
            Text(item.title)
                .font(.ravine(.body, weight: .regular))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 10)
            if let detail = item.detail {
                Text(detail)
                    .font(RavineFonts.monoFont(size: 12))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
            }
            if let shortcut = item.shortcut {
                Keycap(text: shortcut)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
