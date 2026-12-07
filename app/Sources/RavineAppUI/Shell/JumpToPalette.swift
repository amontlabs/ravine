import RavineAppCore
import RavineClient
import SwiftUI

/// One place Jump to can go, or one thing it can do.
private struct JumpItem: Identifiable {
    enum Trailing {
        case none
        case shortcut(String)
    }

    enum Section: String {
        case navigation = "Navigation"
        case computers = "Computers"
        case checkpoints = "Checkpoints"
        case actions = "Actions"
    }

    /// Stays the same from one render to the next, so the list keeps its rows and the picked
    /// row stays picked while the engine's state changes under it.
    let id: String
    let title: String
    var section: Section = .actions
    var computer: FleetComputerSummary?
    var detail: String?
    let symbol: String
    var trailing: Trailing = .none
    /// Offered only once the person types: there can be many.
    var searchOnly = false
    /// A destructive action: picking it asks for a confirmation in the palette instead of
    /// running `run`.
    var confirm: DestructiveConfirmation?
    let run: @MainActor () -> Void
}

/// Jump to (⌘K): a field over everything the app can open or do, matched as the person types.
/// The arrow keys move through the list, Return runs the picked row, Escape closes. A
/// destructive action asks first, in the palette: Return or its button confirms, Escape goes
/// back to the list.
struct JumpToPalette: View {
    let store: RavineStore
    let shell: ShellState

    @State private var query = ""
    /// The picked row, by its id. `nil` picks the first.
    @State private var pickedId: String?
    /// Where the pointer last was. A row is picked only when the pointer itself moves, not when
    /// the list scrolls under it.
    @State private var pointer: CGPoint?
    /// The destructive action picked, waiting for its confirmation.
    @State private var confirming: DestructiveConfirmation?
    @FocusState private var fieldFocused: Bool

    @Environment(\.palette) private var palette

    private static let width: CGFloat = 540
    private static let rowHeight: CGFloat = 32
    private static let sectionHeight: CGFloat = 24
    private static let visibleRows = 9
    private static let listPadding: CGFloat = 6

    var body: some View {
        let items = matches
        let picked = Self.picked(in: items, id: pickedId)

        FloatingPanelLayer(
            width: Self.width, onDismiss: close, accessibilityIdentifier: RavineAccessibilityID.panelJumpTo,
            accessibilityTitle: "Jump to", topInset: 72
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
        }
        // A confirmation goes once it no longer holds: the window shows another computer, the
        // computer is held or changed state, or the engine has another history.
        .onChange(of: asking == nil) { _, gone in
            if gone { confirming = nil }
        }
        .onAppear {
            fieldFocused = true
            loadCheckpoints()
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

    /// An implicit selection never asks for a destructive action.
    private static func picked(in items: [JumpItem], id: String?) -> String? {
        if let id, items.contains(where: { $0.id == id }) { return id }
        return items.first { $0.confirm == nil }?.id
    }

    // MARK: Parts

    private func field(_ items: [JumpItem], picked: String?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.ink2)
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if query.isEmpty {
                    Text("Jump to a computer, checkpoint or action")
                        .foregroundStyle(palette.ink2)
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
                    // The list is hidden behind a confirmation: the arrows move nothing there.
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
                    .accessibilityLabel("Jump to a computer, checkpoint or action")
                    .accessibilityIdentifier(RavineAccessibilityID.panelJumpToField)
            }
            .font(.ravine(.title))
            Keycap(text: "esc")
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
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
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func results(_ items: [JumpItem], picked: String?) -> some View {
        if items.isEmpty {
            let reads = checkpointReads
            Text(Self.nothingMatches(reading: reads.reading, failed: reads.failed))
                .font(.ravine(.body))
                .foregroundStyle(palette.ink2)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .frame(minHeight: Self.rowHeight + 2 * Self.listPadding)
        } else {
            let grouped = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let headers = grouped ? Set(items.map(\.section)).count : 0
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            if grouped && (index == 0 || items[index - 1].section != item.section) {
                                SectionHeader(item.section.rawValue)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8)
                                    .frame(height: Self.sectionHeight)
                            }
                            ShellRow(highlighted: item.id == picked) {
                                pick(item)
                            } label: {
                                JumpRow(store: store, item: item)
                                    .frame(height: Self.rowHeight)
                            }
                            .id(item.id)
                            .onContinuousHover(coordinateSpace: .global) { phase in
                                if case .active(let point) = phase { pointerMoved(to: point, over: item.id) }
                            }
                        }
                    }
                    .padding(Self.listPadding)
                }
                .scrollIndicators(.never)
                .frame(height: min(CGFloat(items.count) * Self.rowHeight + CGFloat(headers) * Self.sectionHeight,
                                   CGFloat(Self.visibleRows) * Self.rowHeight) + 2 * Self.listPadding)
                .onChange(of: picked) { _, id in
                    if let id { scroller.scrollTo(id) }
                }
            }
        }
    }

    // MARK: Matching

    private var matches: [JumpItem] {
        let all = items()
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return all.filter { !$0.searchOnly } }
        let spanItem = receiptSpanItem(for: needle)
        let scored = all
            .compactMap { item -> (JumpItem, Int)? in
                let haystack = [item.title, item.detail ?? ""].joined(separator: " ").lowercased()
                guard let score = Self.fuzzyScore(needle, in: haystack) else { return nil }
                return (item, score)
            }
            .enumerated()
            .sorted { a, b in a.element.1 != b.element.1 ? a.element.1 > b.element.1 : a.offset < b.offset }
            .map(\.element.0)
        if let spanItem { return [spanItem] + scored }
        return scored
    }

    /// Parses two positive checkpoint numbers written as `#A #B` (optionally separated by `->` or `→`)
    /// into a `ReceiptSpan(from: A, to: B)`.
    static func parseReceiptSpan(_ query: String) -> ReceiptSpan? {
        let cleaned = query
            .replacingOccurrences(of: "→", with: " ")
            .replacingOccurrences(of: "->", with: " ")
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
        guard let id = store.activeComputerId,
              let computer = store.projection?.computer(id),
              let span = Self.parseReceiptSpan(query)
        else { return nil }
        let store = store
        let shell = shell
        return JumpItem(
            id: "receipt-span-\(id)-\(span.from ?? 0)-\(span.to)",
            title: "Receipt \(span.spanText)",
            section: .checkpoints,
            detail: "Span on \(computer.name)",
            symbol: "smallcircle.filled.circle"
        ) {
            shell.close(.jumpTo)
            store.openReceipt(computer: id, span: span)
        }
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

    /// How many computers' checkpoints Jump to cannot search: still being read, or not read,
    /// because the read failed or the engine is not connected to read them.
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

    // MARK: What it offers

    private func items() -> [JumpItem] {
        let store = store
        let shell = shell
        let host = shell.currentDockHost(for: store)
        var out: [JumpItem] = [
            JumpItem(id: "overview", title: "Overview", section: .navigation, symbol: "square.grid.2x2",
                     trailing: .shortcut("⌘1")) {
                shell.close(.jumpTo)
                store.showOverview()
            },
            JumpItem(id: "dock-secrets", title: "Secrets", section: .navigation, symbol: "key.horizontal",
                     trailing: .shortcut("⌘5")) {
                shell.close(.jumpTo)
                shell.showSecrets(for: host)
            },
        ]

        if let id = store.activeComputerId {
            out.append(JumpItem(id: "dock-boundary", title: "Boundary", section: .navigation, symbol: "network",
                                trailing: .shortcut(DesignCopy.Shortcut.boundary)) {
                shell.close(.jumpTo)
                shell.openBoundary(for: id)
            })
            let lenses: [(ComputerLens, String, String)] = [
                (.record, "list.bullet", DesignCopy.Shortcut.recordLens),
                (.diff, "plus.forwardslash.minus", DesignCopy.Shortcut.diffLens),
                (.network, "network", DesignCopy.Shortcut.networkLens),
                (.traffic, "arrow.left.arrow.right", DesignCopy.Shortcut.trafficLens),
            ]
            for (lens, symbol, shortcut) in lenses {
                out.append(JumpItem(id: "lens-\(lens.rawValue)", title: lens.title, section: .navigation,
                                    symbol: symbol, trailing: .shortcut(shortcut)) {
                    shell.close(.jumpTo)
                    store.selectLens(lens, computer: id)
                })
            }
            if !store.scope(of: id).isLive {
                out.append(JumpItem(
                    id: "toggle-receipt", title: "Return to Live", section: .navigation,
                    detail: "Leave receipt", symbol: "dot.radiowaves.left.and.right",
                    trailing: .shortcut(DesignCopy.Shortcut.toggleReceipt)
                ) {
                    shell.close(.jumpTo)
                    store.returnToLive(computer: id)
                })
            } else if let head = WorkspaceScoping.sortedCheckpoints(store: store, computer: id).last?.id {
                out.append(JumpItem(
                    id: "toggle-receipt", title: "Open latest receipt", section: .navigation,
                    detail: "#\(head) · Live", symbol: "doc.text.magnifyingglass",
                    trailing: .shortcut(DesignCopy.Shortcut.toggleReceipt)
                ) {
                    shell.close(.jumpTo)
                    store.openReceipt(computer: id, span: ReceiptSpan(endingAt: head))
                })
            }
        }

        for computer in store.fleetSummary.computers {
            out.append(JumpItem(id: "computer-\(computer.id)", title: computer.name, section: .computers,
                                computer: computer, symbol: "desktopcomputer") {
                shell.close(.jumpTo)
                store.openComputer(computer.id)
            })
        }

        for computer in store.fleetSummary.computers {
            for checkpoint in store.checkpointsByComputer[computer.id]?.value ?? [] {
                let name = checkpoint.label.map { " \($0)" } ?? ""
                out.append(JumpItem(
                    id: "checkpoint-\(computer.id)-\(checkpoint.id)", title: "#\(checkpoint.id)\(name)",
                    section: .checkpoints, detail: "Receipt on \(computer.name)",
                    symbol: "smallcircle.filled.circle", searchOnly: true
                ) {
                    shell.close(.jumpTo)
                    store.openReceipt(computer: computer.id, span: ReceiptSpan(endingAt: checkpoint.id))
                })
            }
        }

        out.append(JumpItem(id: "panel-new", title: "New computer", symbol: "plus", trailing: .shortcut("⌘N")) {
            shell.open(.newComputer)
        })
        if let id = store.activeComputerId, let computer = store.projection?.computer(id), store.connectionState.isLive {
            out.append(JumpItem(id: "verify", title: "Verify record", detail: computer.name, symbol: "checkmark.shield",
                                trailing: .shortcut(DesignCopy.Shortcut.verifyRecord)) {
                shell.close(.jumpTo)
                Task { await store.verifyRecord(computer: id) }
            })
            out += actions(on: computer)
        }
        if !store.connectionState.isLive {
            out.append(JumpItem(id: "reconnect", title: "Reconnect now", symbol: "arrow.clockwise", trailing: .shortcut("⌘R")) {
                shell.close(.jumpTo)
                store.reconnectNow()
            })
        }
        return out
    }

    private func actions(on computer: ComputerRow) -> [JumpItem] {
        guard !store.computerIsHeld(computer.id) else { return [] }
        let store = store
        let shell = shell
        let id = computer.id
        let history = store.projection?.history
        var out: [JumpItem] = []

        func add(
            _ title: String, _ symbol: String, _ action: UserAction,
            trailing: JumpItem.Trailing = .none, searchOnly: Bool = false
        ) {
            let confirm = action.kind.isDestructive
                ? DestructiveConfirmation(kind: action.kind, computer: id, history: history) : nil
            out.append(JumpItem(
                id: "action-\(action.kind.rawValue)-\(id)", title: title, detail: computer.name,
                symbol: symbol, trailing: trailing, searchOnly: searchOnly, confirm: confirm
            ) {
                shell.close(.jumpTo)
                store.submit(action, history: history)
            })
        }

        if computer.state == .running || computer.state == .paused {
            add("New checkpoint", "plus.circle", .createCheckpoint(computer: id),
                trailing: .shortcut(DesignCopy.Shortcut.takeCheckpoint))
        }
        switch computer.state {
        case .stopped:
            add("Start", "play", .start(computer: id), searchOnly: true)
        case .running:
            add("Pause", "pause", .pause(computer: id), searchOnly: true)
        case .paused:
            add("Resume", "play", .resume(computer: id), searchOnly: true)
        case .notObserved, .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
            break
        }
        if computer.state.canStop { add("Stop", "stop", .stop(computer: id), searchOnly: true) }
        return out
    }

    // MARK: Actions

    private func run(_ id: String?) {
        guard let id, let item = matches.first(where: { $0.id == id }) else { return }
        pick(item)
    }

    /// Runs `item`, or asks to confirm it first when it is destructive.
    private func pick(_ item: JumpItem) {
        if let confirm = item.confirm {
            confirming = confirm
        } else {
            item.run()
        }
    }

    /// Sends the destructive action confirmed, if it still holds, and closes the palette.
    private func confirm(_ asking: DestructiveConfirmation) {
        confirming = nil
        guard asking.holds(in: store) else { return }
        shell.close(.jumpTo)
        asking.send(in: store)
    }

    private func move(_ step: Int, in items: [JumpItem], from id: String?) {
        guard !items.isEmpty else { return }
        let index = items.firstIndex { $0.id == id } ?? (step > 0 ? -1 : items.count)
        pickedId = items[min(max(index + step, 0), items.count - 1)].id
    }

    private func close() {
        shell.close(.jumpTo)
    }

    /// Cancels an active destructive confirmation and refocuses the field.
    private func cancelConfirmationIfNeeded() -> Bool {
        guard confirming != nil else { return false }
        confirming = nil
        fieldFocused = true
        AppKitTracerBridge.shared.noteEscape("panel.escape.jumpTo", fields: ["step": "cancelConfirm"])
        return true
    }

    /// Escape goes back from a confirmation to the list, and closes the palette otherwise.
    private func escape() {
        if cancelConfirmationIfNeeded() { return }
        AppKitTracerBridge.shared.noteEscape("panel.escape.jumpTo", fields: ["step": "close"])
        close()
    }

    private func pointerMoved(to point: CGPoint, over id: String) {
        guard let last = pointer else {
            pointer = point
            return
        }
        guard point != last else { return }
        pointer = point
        pickedId = id
    }

    /// Reads the checkpoints of the computers whose checkpoints are not read yet, so that
    /// typing reaches them.
    private func loadCheckpoints() {
        guard store.connectionState.isLive else { return }
        let store = store
        for computer in store.fleetSummary.computers where store.checkpointsByComputer[computer.id] == nil {
            Task { await store.loadCheckpoints(computer: computer.id) }
        }
    }
}

private struct JumpRow: View {
    let store: RavineStore
    let item: JumpItem

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            if let computer = item.computer {
                ShellAperture(store: store, computer: computer)
            } else {
                Image(systemName: item.symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .frame(width: 18)
                    .accessibilityHidden(true)
            }
            Text(item.title)
                .font(.ravine(.body, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            if let detail = item.detail {
                Text(detail)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let computer = item.computer {
                ShellComputerAlerts(computer: computer)
            }
            switch item.trailing {
            case .none:
                EmptyView()
            case .shortcut(let keys):
                Keycap(text: keys)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
