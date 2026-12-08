import AppKit
import SwiftUI

// The structured lenses of a computer's workspace. Each one reads the scope the Record lens
// reads, Live or the Receipt span set on the checkpoint spine, and shows one side of it: the
// files that changed, the hosts reached, the model and tool calls, and what an extension
// thinks of them.

// MARK: - Shared pieces

/// Numbers and times as the lenses write them. The app's text is English on every Mac, so a
/// decimal point never follows the Mac's region.
private enum LensFormat {
    private static let english = Locale(identifier: "en_US")

    /// `512 B`, `4.2 KB`, `214.0 KB`: 1024 to a unit and one decimal, the way the record's own
    /// summaries count bytes, so a tally here reads the same as the line it came from.
    static func bytes(_ count: UInt64) -> String {
        guard count >= 1024 else { return "\(count) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(count) / 1024
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return String(format: "%.1f %@", locale: english, value, units[unit])
    }

    static func bytes(_ count: Int64) -> String {
        bytes(UInt64(max(count, 0)))
    }

    /// `642`, `18.4k`, `1.3M`.
    static func tokens(_ count: Int) -> String {
        if count < 1000 { return "\(count)" }
        if count < 1_000_000 { return String(format: "%.1fk", locale: english, Double(count) / 1000) }
        return String(format: "%.1fM", locale: english, Double(count) / 1_000_000)
    }

    /// `18,420`.
    static func count(_ value: Int) -> String {
        value.formatted(.number.locale(english))
    }

    /// `Just now`, `4m ago`, `2h ago`, `3d ago`.
    static func relative(_ date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date).rounded()))
        if seconds < 45 { return "Just now" }
        let minutes = max(1, seconds / 60)
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }

    /// `14:03:22`, on the Mac's own clock.
    static func clock(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }
}

@MainActor
private func lensCopy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

private extension StudioStore {
    /// What is typed in the lens search of a computer, ready to match against.
    func lensQuery(_ id: UInt64) -> String {
        (lensSearchByComputer[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Opens the Record lens on one line of the record.
    func showInRecord(_ line: RecordLineEntry, computer id: UInt64) {
        selectLens(.record, computer: id)
        selectedRecordIdByComputer[id] = line.id
        scrollToRecordTrigger += 1
    }
}

private extension RecordLineEntry {
    /// The value the record holds under one of its own keys.
    func field(_ key: String) -> String? {
        fields.first { $0.0 == key }?.1
    }
}

/// Moves the selection of a list with the up and down arrows, and with J and K. The list takes
/// the keys while it has focus, which a click on one of its rows gives it.
private struct LensKeyNavigation<ID: Hashable>: ViewModifier {
    let ids: [ID]
    let selection: ID?
    let focus: FocusState<Bool>.Binding
    let select: @MainActor (ID) -> Void

    func body(content: Content) -> some View {
        content
            .focusable()
            .focusEffectDisabled()
            .focused(focus)
            .onKeyPress(.upArrow) { move(by: -1) }
            .onKeyPress(.downArrow) { move(by: 1) }
            .onKeyPress(characters: CharacterSet(charactersIn: "jk")) { press in
                guard press.modifiers.isEmpty else { return .ignored }
                return move(by: press.characters == "j" ? 1 : -1)
            }
    }

    private func move(by step: Int) -> KeyPress.Result {
        guard !ids.isEmpty else { return .ignored }
        guard let selection, let index = ids.firstIndex(of: selection) else {
            select(step > 0 ? ids[0] : ids[ids.count - 1])
            return .handled
        }
        let next = index + step
        if ids.indices.contains(next) { select(ids[next]) }
        return .handled
    }
}

/// One quiet line in a list that a filter has emptied.
private struct LensQuietNote: View {
    let text: String

    @Environment(\.palette) private var palette

    var body: some View {
        Text(text)
            .studioFont(.meta)
            .foregroundStyle(palette.ink3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.md)
            .padding(.vertical, Space.md)
    }
}

// MARK: - Diff

/// The files that differ between two points of a computer's disk: the list of them on the
/// leading side, the lines of the chosen one on the canvas. In Live the two points are picked
/// here. In Receipt they are the span, which only the checkpoint spine changes.
public struct DiffLensView: View {
    private let computerId: UInt64
    private let store: StudioStore
    private let coordinator: PresentationCoordinator

    @AppStorage("studio.diff.listWidth") private var storedListWidth: Double = 308
    @FocusState private var listFocused: Bool
    @Environment(\.palette) private var palette

    public init(computerId: UInt64, store: StudioStore, coordinator: PresentationCoordinator) {
        self.computerId = computerId
        self.store = store
        self.coordinator = coordinator
    }

    public var body: some View {
        let files = store.diffs[computerId] ?? []
        let scope = store.scope(of: computerId)

        Group {
            if files.isEmpty, scope.isLive, !livePair.hasStart {
                StatePlaceholder(
                    symbol: "plusminus",
                    title: "Nothing to compare yet",
                    detail: "Save two checkpoints to compare their files.",
                    actionTitle: "Save checkpoint"
                ) {
                    saveCheckpoint()
                }
            } else {
                let query = store.lensQuery(computerId)
                let visible = query.isEmpty ? files : files.filter { $0.path.lowercased().contains(query) }
                let stored = store.selectedDiffPathByComputer[computerId]
                let selected = visible.first { $0.path == stored } ?? visible.first

                SiloSplitPane(
                    secondaryWidth: listWidth,
                    minWidth: 256,
                    maxWidth: 400,
                    secondaryEdge: .leading,
                    minPrimaryWidth: 320,
                    defaultWidth: 308
                ) {
                    detail(selected, files: files, scope: scope)
                } secondary: {
                    master(files: files, visible: visible, selected: selected, scope: scope)
                }
            }
        }
        .background(palette.canvas)
    }

    private var listWidth: Binding<CGFloat> {
        Binding(get: { CGFloat(storedListWidth) }, set: { storedListWidth = Double($0) })
    }

    // MARK: Master

    private func master(
        files: [DiffFileEntry],
        visible: [DiffFileEntry],
        selected: DiffFileEntry?,
        scope: ComputerScope
    ) -> some View {
        VStack(spacing: Space.none) {
            HStack(spacing: Space.xs) {
                scopeReadout(scope)
                Spacer(minLength: Space.sm)
                if !files.isEmpty {
                    DiffCounts(files: files)
                }
            }
            .padding(.horizontal, Space.sm)
            .frame(height: 36)

            Hairline()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: Space.xxs) {
                        if visible.isEmpty, !files.isEmpty {
                            LensQuietNote(text: "No matching files")
                        }
                        ForEach(visible) { file in
                            SiloListRow(
                                isSelected: file.path == selected?.path,
                                height: 46,
                                horizontalPadding: Space.sm
                            ) {
                                store.selectedDiffPathByComputer[computerId] = file.path
                                listFocused = true
                            } content: {
                                DiffFileRowContent(file: file)
                            }
                            .id(file.path)
                            .studioContextMenu {
                                [.action(title: "Copy path") { copyPath(file.path) }]
                            }
                        }
                    }
                    .padding(Space.xs)
                }
                .onAppear {
                    if let path = selected?.path { proxy.scrollTo(path, anchor: .center) }
                }
                .onChange(of: selected?.path) { _, path in
                    if let path { proxy.scrollTo(path) }
                }
            }
            .modifier(
                LensKeyNavigation(ids: visible.map(\.path), selection: selected?.path, focus: $listFocused) { path in
                    store.selectedDiffPathByComputer[computerId] = path
                }
            )
        }
        .background(palette.plane)
    }

    @ViewBuilder
    private func scopeReadout(_ scope: ComputerScope) -> some View {
        switch scope {
        case .receipt(let span):
            Text(span.spanText)
                .studioFont(.monoMeta)
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .padding(.leading, Space.xs)
                .help("Receipt scope")
                .accessibilityLabel("Receipt \(span.spanText)")
        case .live:
            let pair = livePair
            if pair.hasStart {
                SiloMenuButton(title: "Compare from", items: { fromItems() }) {
                    pairEnd(pair.from.map { "#\($0)" } ?? "Origin")
                }
                StudioIcon("arrow.right", size: .xs)
                    .foregroundStyle(palette.ink3)
                SiloMenuButton(title: "Compare to", items: { toItems() }) {
                    pairEnd(pair.to.map { "#\($0)" } ?? "Now")
                }
            } else {
                Text("Origin → Now")
                    .studioFont(.monoMeta)
                    .foregroundStyle(palette.ink2)
                    .padding(.leading, Space.xs)
            }
        }
    }

    private func pairEnd(_ text: String) -> some View {
        HStack(spacing: Space.xs) {
            Text(text)
                .studioFont(.monoMeta)
            StudioIcon("chevron.down", size: .xs)
                .foregroundStyle(palette.ink3)
        }
    }

    // MARK: Live pair

    /// The two ends of the Live comparison, as they stand now. With nothing picked it runs from
    /// the checkpoint before the far end to the computer as it is, so it moves on by itself as
    /// checkpoints are saved.
    private var livePair: DiffLivePair {
        let peer = store.computer(computerId)
        let nodes = store.checkpoints(of: computerId)
        let base = peer?.parentCheckpoint
        let known = Set(nodes.map(\.id))

        var to = store.liveDiffToByComputer[computerId]
        if let picked = to, !known.contains(picked) { to = nil }

        var from = store.liveDiffFromByComputer[computerId]
        if let picked = from, !(known.contains(picked) || picked == base) || picked == to { from = nil }

        if from == nil {
            if to == nil, let last = peer?.lastCheckpoint, known.contains(last) {
                from = last
            } else {
                let end = to.flatMap { picked in nodes.firstIndex { $0.id == picked } } ?? nodes.count
                let earlier = nodes[..<end]
                from = earlier.last { !$0.isEarlierBranch }?.id ?? earlier.last?.id ?? base
            }
        }
        return DiffLivePair(base: base, nodes: nodes, from: from, to: to)
    }

    private func fromItems() -> [StudioMenuItem] {
        let pair = livePair
        let end = pair.to.flatMap { picked in pair.nodes.firstIndex { $0.id == picked } } ?? pair.nodes.count
        var items: [StudioMenuItem] = []
        if let base = pair.base {
            let parent = store.computer(computerId)?.parentComputer.map { store.computerName($0) }
            items.append(
                .action(
                    title: "#\(base)",
                    subtitle: parent.map { "Fork base · \($0)" } ?? "Fork base",
                    checked: pair.from == base
                ) {
                    store.liveDiffFromByComputer[computerId] = base
                }
            )
            items.append(.separator)
        }
        for (index, node) in pair.nodes.enumerated() {
            items.append(
                .action(
                    title: Self.title(of: node),
                    subtitle: Self.subtitle(of: node),
                    checked: pair.from == node.id,
                    // A comparison runs forward: its start comes before its end.
                    disabled: index >= end
                ) {
                    store.liveDiffFromByComputer[computerId] = node.id
                }
            )
        }
        return items
    }

    private func toItems() -> [StudioMenuItem] {
        let pair = livePair
        let start = pair.from.flatMap { picked in pair.nodes.firstIndex { $0.id == picked } } ?? -1
        var items: [StudioMenuItem] = [
            .action(title: "Now", checked: pair.to == nil) {
                store.liveDiffToByComputer[computerId] = nil
            },
            .separator,
        ]
        for (index, node) in pair.nodes.enumerated() {
            items.append(
                .action(
                    title: Self.title(of: node),
                    subtitle: Self.subtitle(of: node),
                    checked: pair.to == node.id,
                    disabled: index <= start
                ) {
                    store.liveDiffToByComputer[computerId] = node.id
                }
            )
        }
        return items
    }

    private static func title(of node: CheckpointNode) -> String {
        if let name = node.name, !name.isEmpty { return "#\(node.id) · \(name)" }
        return "#\(node.id)"
    }

    private static func subtitle(of node: CheckpointNode) -> String {
        node.isEarlierBranch ? "Earlier branch · \(node.trigger.title)" : node.trigger.title
    }

    // MARK: Detail

    @ViewBuilder
    private func detail(_ file: DiffFileEntry?, files: [DiffFileEntry], scope: ComputerScope) -> some View {
        Group {
            if let file {
                DiffDetailView(
                    file: file,
                    facts: store.scopedRecords(for: computerId).filter {
                        $0.kind == .fact && $0.domain == .files && $0.path == file.path
                    },
                    onCopyPath: { copyPath(file.path) },
                    onOpenFact: { store.showInRecord($0, computer: computerId) }
                )
                .id(file.path)
            } else if files.isEmpty {
                StatePlaceholder(symbol: "plusminus", title: "No file changes", detail: emptyDetail(scope))
            } else {
                StatePlaceholder(symbol: "magnifyingglass", title: "No matching files")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    private func emptyDetail(_ scope: ComputerScope) -> String {
        if case .receipt(let span) = scope, span.from == nil,
           store.computer(computerId)?.parentCheckpoint == nil,
           store.checkpoints(of: computerId).first?.id == span.to {
            return "#\(span.to) is the first checkpoint, with nothing earlier to compare."
        }
        return "No recorded file changes in this span."
    }

    private func copyPath(_ path: String) {
        lensCopy(path)
        store.pushToast(.success, "Path copied.")
    }

    private func saveCheckpoint() {
        Task {
            if case .failure(let message) = await store.saveCheckpoint(computer: computerId) {
                store.pushToast(.error, message)
            }
        }
    }
}

/// `from` nil is the computer's origin, before its first checkpoint. `to` nil is the computer
/// as it is now. `base` is the checkpoint a forked computer started from.
private struct DiffLivePair {
    let base: UInt64?
    let nodes: [CheckpointNode]
    let from: UInt64?
    let to: UInt64?

    /// Whether there is a checkpoint a comparison can start from.
    var hasStart: Bool { base != nil || !nodes.isEmpty }
}

/// How many files were added, modified and removed. A count of zero stays neutral, so an
/// empty count is never read as an alert.
private struct DiffCounts: View {
    let files: [DiffFileEntry]

    var body: some View {
        let added = files.count { $0.kind == .added }
        let modified = files.count { $0.kind == .modified }
        let removed = files.count { $0.kind == .removed }

        HStack(spacing: Space.xs) {
            SiloBadge(text: "+\(added)", tone: added > 0 ? .positive : .neutral)
            SiloBadge(text: "~\(modified)", tone: .neutral)
            SiloBadge(text: "−\(removed)", tone: removed > 0 ? .alert : .neutral)
        }
        .help("Added, modified, removed")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(added) added, \(modified) modified, \(removed) removed")
    }
}

/// Compact square glyph for added, modified or removed files.
private struct DiffKindGlyph: View {
    let kind: DiffChangeKind

    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)
        Text(kind.glyph)
            .studioFont(.monoMeta, weight: .semibold)
            .foregroundStyle(foreground)
            .frame(width: 18, height: 18)
            .background(shape.fill(fill))
            .accessibilityLabel(kind.spoken)
    }

    private var foreground: Color {
        switch kind {
        case .added: palette.emeraldText
        case .modified: palette.ink2
        case .removed: palette.crimsonText
        }
    }

    private var fill: Color {
        switch kind {
        case .added: palette.emeraldWash
        case .modified: palette.badgeFill
        case .removed: palette.crimsonWash
        }
    }
}

private extension DiffChangeKind {
    var spoken: String {
        switch self {
        case .added: "Added"
        case .modified: "Modified"
        case .removed: "Removed"
        }
    }
}

private struct DiffOutsideRepoTag: View {
    var body: some View {
        SiloBadge(text: "Outside repo", tone: .neutral, mono: false)
            .help("Changed outside the repository")
    }
}

/// Two-line Zed-style file row: filename crisp in `ink` alongside tabular line counts, with
/// the muted directory path cleanly stacked underneath so filenames are never truncated.
private struct DiffFileRowContent: View {
    let file: DiffFileEntry

    @Environment(\.palette) private var palette
    @Environment(\.isSiloRowHovered) private var hovered
    @Environment(\.isSiloRowSelected) private var selected

    private var displayDirectory: String {
        let raw = file.directoryPrefix
        guard raw.count > 1, raw.hasSuffix("/") else { return raw }
        return String(raw.dropLast())
    }

    var body: some View {
        // `ink3` is too faint on a hovered or selected row.
        let quiet = hovered || selected ? palette.ink2 : palette.ink3
        let hasSubtitle = !displayDirectory.isEmpty || file.outsideRepo

        HStack(alignment: hasSubtitle ? .top : .center, spacing: Space.sm) {
            DiffKindGlyph(kind: file.kind)
                .padding(.top, hasSubtitle ? 1 : 0)

            VStack(alignment: .leading, spacing: Space.xxs) {
                HStack(spacing: Space.xs) {
                    Text(file.fileName)
                        .studioFont(.mono, weight: .medium)
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)

                    Spacer(minLength: Space.xs)

                    HStack(spacing: Space.xs) {
                        Text("+\(file.linesAdded)")
                            .foregroundStyle(file.linesAdded > 0 ? palette.emeraldText : quiet)
                        Text("−\(file.linesRemoved)")
                            .foregroundStyle(file.linesRemoved > 0 ? palette.crimsonText : quiet)
                    }
                    .studioFont(.monoMeta, weight: .regular)
                    .fixedSize()
                }

                if hasSubtitle {
                    HStack(spacing: Space.xs + Space.xxs) {
                        if !displayDirectory.isEmpty {
                            Text(displayDirectory)
                                .studioFont(.monoMeta, weight: .regular)
                                .foregroundStyle(quiet)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                        if file.outsideRepo {
                            DiffOutsideRepoTag()
                                .fixedSize()
                        }
                        Spacer(minLength: Space.none)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(file.kind.spoken) \(file.path), \(file.linesAdded) lines added, \(file.linesRemoved) removed"
        )
    }
}

/// One file of the diff: its path and sizes, its changed lines, and under them what the record
/// holds about it in the same scope.
private struct DiffDetailView: View {
    let file: DiffFileEntry
    let facts: [RecordLineEntry]
    let onCopyPath: @MainActor () -> Void
    let onOpenFact: @MainActor (RecordLineEntry) -> Void

    @State private var copiedPath = false
    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    var body: some View {
        VStack(spacing: Space.none) {
            HStack(spacing: Space.sm) {
                DiffKindGlyph(kind: file.kind)

                HStack(alignment: .firstTextBaseline, spacing: Space.none) {
                    if !file.directoryPrefix.isEmpty {
                        Text(file.directoryPrefix)
                            .studioFont(.mono, weight: .regular)
                            .foregroundStyle(palette.ink2)
                            .truncationMode(.head)
                    }
                    Text(file.fileName)
                        .studioFont(.mono, weight: .medium)
                        .foregroundStyle(palette.ink)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                }
                .lineLimit(1)
                .textSelection(.enabled)

                if file.outsideRepo {
                    DiffOutsideRepoTag()
                        .fixedSize()
                }

                Spacer(minLength: Space.sm)

                HStack(spacing: Space.xs) {
                    Text("+\(file.linesAdded)")
                        .foregroundStyle(file.linesAdded > 0 ? palette.emeraldText : palette.ink3)
                    Text("−\(file.linesRemoved)")
                        .foregroundStyle(file.linesRemoved > 0 ? palette.crimsonText : palette.ink3)
                }
                .studioFont(.monoMeta)
                .fixedSize()

                Text("·")
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)

                Text("\(LensFormat.bytes(file.sizeBefore)) → \(LensFormat.bytes(file.sizeAfter))")
                    .studioFont(.monoMeta, weight: .regular)
                    .foregroundStyle(palette.ink2)
                    .fixedSize()
                    .help("Size before and after")

                SiloButton(
                    title: copiedPath ? "Copied" : "Copy path",
                    symbol: copiedPath ? "checkmark" : nil,
                    role: .ghost,
                    size: .compact
                ) {
                    onCopyPath()
                    copiedPath = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedPath = false
                    }
                }
                .studioAnimation(.tactile, value: copiedPath)
            }
            .padding(.leading, Space.md)
            .padding(.trailing, Space.sm)
            .frame(height: 36)
            .background(palette.plane.opacity(0.45))

            Hairline()

            ScrollView {
                VStack(alignment: .leading, spacing: Space.none) {
                    if file.hunks.isEmpty {
                        LensQuietNote(text: "No text changes to show for this file.")
                    } else {
                        DiffHunksView(file: file)
                    }
                    if !facts.isEmpty {
                        recordedEvents
                    }
                }
            }
        }
    }

    private var recordedEvents: some View {
        let cardShape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)

        return VStack(alignment: .leading, spacing: Space.sm) {
            Hairline()
                .padding(.bottom, Space.sm)

            HStack(spacing: Space.sm) {
                Text("Recorded file events")
                    .studioFont(.section)
                    .foregroundStyle(palette.ink2)
                    .accessibilityAddTraits(.isHeader)
                Text("\(facts.count)")
                    .studioFont(.monoMeta, weight: .regular)
                    .foregroundStyle(palette.ink3)
                Spacer(minLength: Space.sm)
            }
            .padding(.horizontal, Space.lg)

            VStack(spacing: Space.none) {
                ForEach(Array(facts.enumerated()), id: \.element.id) { index, line in
                    if index > 0 {
                        Hairline()
                            .padding(.leading, EpistemicRailGeometry.width + Space.sm)
                    }
                    SiloListRow(horizontalPadding: Space.none, cornerRadius: 0) {
                        onOpenFact(line)
                    } content: {
                        EpistemicRow(
                            kind: line.kind,
                            alert: line.isAlert,
                            showsTag: false,
                            accessibilityText: "\(line.summary), line \(line.seq)"
                        ) {
                            DiffFactRowContent(line: line)
                        }
                        .padding(.trailing, Space.md)
                    }
                    .help("Show in Record")
                }
            }
            .clipShape(cardShape)
            .background(cardShape.fill(palette.plane))
            .overlay(cardShape.strokeBorder(palette.line, lineWidth: pixel))
            .padding(.horizontal, Space.lg)
        }
        .padding(.top, Space.md)
        .padding(.bottom, Space.xl)
    }
}

private struct DiffFactRowContent: View {
    let line: RecordLineEntry

    @Environment(\.palette) private var palette
    @Environment(\.isSiloRowHovered) private var hovered

    var body: some View {
        let quiet = hovered ? palette.ink2 : palette.ink3

        HStack(spacing: Space.md) {
            Text(LensFormat.clock(line.timestamp))
                .studioFont(.monoMeta, weight: .regular)
                .foregroundStyle(palette.ink2)
                .fixedSize()
            Text(line.summary)
                .studioFont(.mono)
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            if let ancestor = line.ancestorComputerName {
                SiloBadge(text: ancestor, tone: .neutral)
                    .help("Recorded on \(ancestor)")
            }
            Spacer(minLength: Space.sm)
            Text(line.source)
                .studioFont(.meta)
                .foregroundStyle(quiet)
                .lineLimit(1)
            HStack(spacing: Space.xs) {
                Text("Line \(line.seq)")
                    .studioFont(.monoMeta, weight: .regular)
                    .foregroundStyle(hovered ? palette.ink : palette.ink2)
                StudioIcon("arrow.up.right", size: .xs)
                    .foregroundStyle(hovered ? palette.ink : palette.ink3)
            }
            .fixedSize()
        }
    }
}

/// The changed lines of one file as a unified diff. Leading 2pt accent rails mark added and
/// removed lines, line numbers stay pinned behind a 1px gutter hairline, `+`/`−` markers stay
/// vertically aligned beside the code, and hunk headers run full width with crisp hairlines.
private struct DiffHunksView: View {
    let file: DiffFileEntry

    @Environment(\.palette) private var palette

    private static let codeRowHeight: CGFloat = 22
    private static let headerRowHeight: CGFloat = 26
    private static let barWidth: CGFloat = 2
    private static let numberWidth: CGFloat = 36
    private static let signWidth: CGFloat = 24

    private var gutterTotalWidth: CGFloat {
        Self.barWidth + Self.numberWidth * 2 + Space.sm
    }

    var body: some View {
        let indexed = Array(file.hunks.enumerated())

        ZStack(alignment: .topLeading) {
            // Layer 1: Full-width row washes, hunk header bands, and far-leading 2pt change bars
            VStack(spacing: Space.none) {
                ForEach(indexed, id: \.element.id) { index, line in
                    rowBackdrop(line, isFirst: index == 0)
                        .frame(height: rowHeight(for: line.kind))
                }
            }
            .accessibilityHidden(true)

            // Layer 2: Pinned numeric gutter | 1px hairline | pinned +/- sign | scrolling code
            HStack(alignment: .top, spacing: Space.none) {
                VStack(spacing: Space.none) {
                    ForEach(file.hunks) { line in
                        gutterCell(line)
                            .frame(width: gutterTotalWidth, height: rowHeight(for: line.kind))
                    }
                }
                .accessibilityHidden(true)

                Hairline(vertical: true)

                VStack(spacing: Space.none) {
                    ForEach(file.hunks) { line in
                        signCell(line)
                            .frame(width: Self.signWidth, height: rowHeight(for: line.kind))
                    }
                }
                .accessibilityHidden(true)

                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: Space.none) {
                        ForEach(file.hunks) { line in
                            codeCell(line)
                                .frame(height: rowHeight(for: line.kind), alignment: .leading)
                                .accessibilityLabel(spoken(line))
                        }
                    }
                    .padding(.trailing, Space.xl)
                }
                .scrollIndicators(.hidden, axes: .horizontal)
            }
        }
    }

    private func rowHeight(for kind: DiffHunkLine.Kind) -> CGFloat {
        kind == .header ? Self.headerRowHeight : Self.codeRowHeight
    }

    @ViewBuilder
    private func rowBackdrop(_ line: DiffHunkLine, isFirst: Bool) -> some View {
        switch line.kind {
        case .header:
            Rectangle()
                .fill(palette.surfaceSubtle)
                .overlay(alignment: .top) {
                    if !isFirst { Hairline() }
                }
                .overlay(alignment: .bottom) {
                    Hairline()
                }
        case .added:
            Rectangle()
                .fill(palette.emeraldWash)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(palette.emerald)
                        .frame(width: Self.barWidth)
                }
        case .removed:
            Rectangle()
                .fill(palette.crimsonWash)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(palette.crimson)
                        .frame(width: Self.barWidth)
                }
        case .context:
            Color.clear
        }
    }

    @ViewBuilder
    private func gutterCell(_ line: DiffHunkLine) -> some View {
        if line.kind == .header {
            StudioIcon("chevron.up.chevron.down", size: .xs)
                .foregroundStyle(palette.ink3)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let numberColor = line.kind == .context ? palette.ink3 : palette.ink2
            HStack(spacing: Space.none) {
                Color.clear
                    .frame(width: Self.barWidth)
                Text(line.oldLine.map(String.init) ?? "")
                    .frame(width: Self.numberWidth, alignment: .trailing)
                Text(line.newLine.map(String.init) ?? "")
                    .frame(width: Self.numberWidth, alignment: .trailing)
                Color.clear
                    .frame(width: Space.sm)
            }
            .studioFont(.monoMeta, weight: .regular)
            .foregroundStyle(numberColor)
            .frame(maxHeight: .infinity)
            .background(line.kind == .context ? palette.plane.opacity(0.35) : .clear)
        }
    }

    @ViewBuilder
    private func signCell(_ line: DiffHunkLine) -> some View {
        switch line.kind {
        case .added:
            Text("+")
                .studioFont(.mono, weight: .semibold)
                .foregroundStyle(palette.emeraldText)
        case .removed:
            Text("−")
                .studioFont(.mono, weight: .semibold)
                .foregroundStyle(palette.crimsonText)
        case .context, .header:
            Color.clear
        }
    }

    @ViewBuilder
    private func codeCell(_ line: DiffHunkLine) -> some View {
        if line.kind == .header {
            hunkHeaderText(line.text)
                .lineLimit(1)
                .fixedSize()
        } else {
            Text(StudioCodeSyntax.diffLine(line, path: file.path, palette: palette))
                .font(.studio(.mono))
                .lineLimit(1)
                .fixedSize()
        }
    }

    private func hunkHeaderText(_ raw: String) -> some View {
        let split = Self.splitHunkHeader(raw)
        return HStack(spacing: Space.sm) {
            Text(split.range)
                .studioFont(.monoMeta, weight: .medium)
                .foregroundStyle(palette.ink2)
            if let context = split.context, !context.isEmpty {
                Text(context)
                    .studioFont(.monoMeta, weight: .regular)
                    .foregroundStyle(palette.ink3)
            }
        }
    }

    private static func splitHunkHeader(_ raw: String) -> (range: String, context: String?) {
        guard raw.hasPrefix("@@") else { return (raw, nil) }
        let afterOpen = raw.index(raw.startIndex, offsetBy: 2)
        guard let closeRange = raw.range(of: "@@", range: afterOpen..<raw.endIndex) else {
            return (raw, nil)
        }
        let rangePart = String(raw[..<closeRange.upperBound])
        let rest = raw[closeRange.upperBound...].trimmingCharacters(in: .whitespaces)
        return (rangePart, rest.isEmpty ? nil : rest)
    }

    private func spoken(_ line: DiffHunkLine) -> String {
        switch line.kind {
        case .added: "Added line \(line.newLine.map(String.init) ?? ""): \(line.text)"
        case .removed: "Removed line \(line.oldLine.map(String.init) ?? ""): \(line.text)"
        case .context: "Line \(line.newLine.map(String.init) ?? ""): \(line.text)"
        case .header: line.text
        }
    }
}

// MARK: - Network

private enum NetworkColumn: String, CaseIterable, Identifiable {
    case host, connections, sent, received, lastSeen

    var id: String { rawValue }

    var title: String {
        switch self {
        case .host: "Host"
        case .connections: "Connections"
        case .sent: "Sent"
        case .received: "Received"
        case .lastSeen: "Last seen"
        }
    }

    var width: CGFloat {
        switch self {
        case .host: 180
        case .connections: 108
        case .sent: 156
        case .received: 162
        case .lastSeen: 104
        }
    }

    /// Numbers and times line up on their trailing edge.
    var isTrailing: Bool {
        switch self {
        case .host: false
        case .connections, .sent, .received, .lastSeen: true
        }
    }

    /// The direction a first click sorts in: names from A, numbers and times from the largest.
    var startsAscending: Bool { !isTrailing }
}

private extension View {
    /// The place of one column, the same in the header and in every row.
    @ViewBuilder
    func networkCell(_ column: NetworkColumn) -> some View {
        switch column {
        case .host:
            frame(minWidth: column.width, maxWidth: .infinity, alignment: .leading)
        case .connections, .sent, .received, .lastSeen:
            frame(width: column.width, alignment: .trailing)
        }
    }
}

/// The hosts the record says were reached in scope, one row a host, as a sortable table.
/// Recorded rows carry no live policy column so Receipt mode never misleads; Live mode reveals
/// a hover-only Allow action on unlisted hosts when the network is Limited, and native right-click
/// always offers Allow/Revoke from the rules in force.
public struct NetworkLensView: View {
    private let computerId: UInt64
    private let store: StudioStore
    private let coordinator: PresentationCoordinator

    @AppStorage("studio.network.sortColumn") private var sortColumnName = NetworkColumn.connections.rawValue
    @AppStorage("studio.network.sortAscending") private var sortAscending = false
    @FocusState private var tableFocused: Bool
    @Environment(\.palette) private var palette

    public init(computerId: UInt64, store: StudioStore, coordinator: PresentationCoordinator) {
        self.computerId = computerId
        self.store = store
        self.coordinator = coordinator
    }

    private var sortColumn: NetworkColumn { NetworkColumn(rawValue: sortColumnName) ?? .connections }

    public var body: some View {
        let tallies = store.hostTallies(for: computerId)
        let scope = store.scope(of: computerId)

        Group {
            if let peer = store.computer(computerId), !tallies.isEmpty {
                let query = store.lensQuery(computerId)
                let visible = sorted(
                    query.isEmpty ? tallies : tallies.filter { $0.host.lowercased().contains(query) }
                )
                let maxOut = max(UInt64(1), visible.map(\.bytesOut).max() ?? 1)
                let maxIn = max(UInt64(1), visible.map(\.bytesIn).max() ?? 1)

                VStack(spacing: Space.none) {
                    header
                    Hairline()
                    if let cited = store.highlightedHostByComputer[computerId],
                       !tallies.contains(where: { $0.host == cited }) {
                        notReachedNote(cited)
                        Hairline()
                    }
                    rows(visible, peer: peer, scope: scope, maxOut: maxOut, maxIn: maxIn)
                    Hairline()
                    footerSummary(visible: visible, totalCount: tallies.count, scope: scope)
                }
            } else {
                StatePlaceholder(
                    symbol: "network",
                    title: scope.isLive
                        ? "No hosts reached yet"
                        : "No hosts reached in this receipt"
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    private var header: some View {
        HStack(spacing: Space.none) {
            ForEach(NetworkColumn.allCases) { column in
                NetworkHeaderCell(column: column, isActive: column == sortColumn, ascending: sortAscending) {
                    if column == sortColumn {
                        sortAscending.toggle()
                    } else {
                        sortColumnName = column.rawValue
                        sortAscending = column.startsAscending
                    }
                }
                .networkCell(column)
            }
        }
        .padding(.leading, EpistemicRailGeometry.width + Space.sm)
        .padding(.trailing, Space.lg)
        .frame(height: 30)
        .background(palette.plane.opacity(0.65))
    }

    /// A host an opinion cites can be one the computer only tried to reach. The record holds no
    /// connection to it, so the table has no row to show, and this line says so in its place.
    private func notReachedNote(_ host: String) -> some View {
        HStack(spacing: Space.sm) {
            Text(host)
                .studioFont(.mono)
                .foregroundStyle(palette.ink)
                .truncationMode(.middle)
            Text("was not reached in this span.")
                .studioFont(.meta)
                .foregroundStyle(palette.ink2)
            Spacer(minLength: Space.sm)
            SiloButton(title: "Computer Settings…", role: .ghost, size: .compact) {
                store.openComputerSettings(computerId)
            }
        }
        .lineLimit(1)
        .padding(.leading, EpistemicRailGeometry.width + Space.sm)
        .padding(.trailing, Space.sm)
        .frame(height: StudioMetrics.structuredRowHeight)
        .background(palette.surfaceSubtle)
    }

    private func rows(
        _ visible: [HostTallyEntry],
        peer: PeerComputer,
        scope: ComputerScope,
        maxOut: UInt64,
        maxIn: UInt64
    ) -> some View {
        let selected = store.highlightedHostByComputer[computerId]

        return ScrollViewReader { proxy in
            ScrollView {
                // "Last seen" is told from now, so the rows are read again as time passes.
                TimelineView(.periodic(from: .now, by: 30)) { timeline in
                    LazyVStack(spacing: Space.none) {
                        if visible.isEmpty {
                            LensQuietNote(text: "No matching hosts")
                        }
                        ForEach(visible) { entry in
                            row(
                                entry,
                                peer: peer,
                                scope: scope,
                                isSelected: entry.host == selected,
                                maxOut: maxOut,
                                maxIn: maxIn,
                                now: timeline.date
                            )
                            .overlay(alignment: .bottom) {
                                Hairline(color: palette.line.opacity(0.65))
                                    .padding(.leading, EpistemicRailGeometry.width)
                            }
                        }
                    }
                }
            }
            .onAppear {
                if let selected { proxy.scrollTo(selected, anchor: .center) }
            }
            .onChange(of: selected) { _, host in
                if let host { proxy.scrollTo(host) }
            }
        }
        .modifier(
            LensKeyNavigation(ids: visible.map(\.host), selection: selected, focus: $tableFocused) { host in
                store.highlightedHostByComputer[computerId] = host
            }
        )
    }

    private func row(
        _ entry: HostTallyEntry,
        peer: PeerComputer,
        scope: ComputerScope,
        isSelected: Bool,
        maxOut: UInt64,
        maxIn: UInt64,
        now: Date
    ) -> some View {
        let lastSeen = LensFormat.relative(entry.lastSeen, now: now)
        let isAllowedNow = peer.allowedHosts.contains(entry.host.lowercased())
        let offersInlineAllow = scope.isLive && peer.networkMode == .limited && !isAllowedNow

        return SiloListRow(
            isSelected: isSelected,
            height: StudioMetrics.structuredRowHeight,
            horizontalPadding: Space.none,
            cornerRadius: 0
        ) {
            EpistemicRow(
                kind: .fact,
                showsTag: false,
                accessibilityText: "\(entry.host), \(entry.connections) connections, "
                    + "sent \(LensFormat.bytes(entry.bytesOut)), received \(LensFormat.bytes(entry.bytesIn)), "
                    + "last seen \(lastSeen)"
            ) {
                NetworkRowContent(
                    entry: entry,
                    ancestor: entry.computerName == peer.name ? nil : entry.computerName,
                    lastSeen: lastSeen,
                    sentFraction: Double(entry.bytesOut) / Double(maxOut),
                    receivedFraction: Double(entry.bytesIn) / Double(maxIn),
                    offersInlineAllow: offersInlineAllow,
                    isBusy: store.busyHostKeys.contains("\(computerId):\(entry.host.lowercased())"),
                    canAllow: store.connection.isLive,
                    onAllow: { allow(entry.host) }
                )
            }
            .padding(.trailing, Space.lg)
        }
        .onTapGesture {
            store.highlightedHostByComputer[computerId] = isSelected ? nil : entry.host
            tableFocused = true
        }
        .id(entry.host)
        .studioContextMenu { menu(for: entry.host) }
    }

    private func footerSummary(visible: [HostTallyEntry], totalCount: Int, scope: ComputerScope) -> some View {
        let totalConnections = visible.reduce(0) { $0 + $1.connections }
        let totalOut = visible.reduce(UInt64(0)) { $0 + $1.bytesOut }
        let totalIn = visible.reduce(UInt64(0)) { $0 + $1.bytesIn }
        let hostText = visible.count == totalCount
            ? (visible.count == 1 ? "1 host" : "\(LensFormat.count(visible.count)) hosts")
            : "\(LensFormat.count(visible.count)) of \(LensFormat.count(totalCount)) hosts"
        let connText = totalConnections == 1 ? "1 connection" : "\(LensFormat.count(totalConnections)) connections"

        return HStack(spacing: Space.sm) {
            Text(hostText)
                .foregroundStyle(palette.ink2)
            Text("·")
                .foregroundStyle(palette.ink3)
            Text(connText)
                .foregroundStyle(palette.ink2)
            Text("·")
                .foregroundStyle(palette.ink3)
            Text("↑ \(LensFormat.bytes(totalOut))  ↓ \(LensFormat.bytes(totalIn))")
                .foregroundStyle(palette.ink2)
            Spacer(minLength: Space.sm)
            Text(scope.receiptSpan.map { "Recorded in \($0.spanText)" } ?? "Recorded in Live")
                .studioFont(.monoMeta, weight: .regular)
                .foregroundStyle(palette.ink3)
        }
        .studioFont(.monoMeta, weight: .regular)
        .lineLimit(1)
        .padding(.leading, EpistemicRailGeometry.width + Space.sm)
        .padding(.trailing, Space.lg)
        .frame(height: 28)
        .background(palette.plane)
    }

    /// Built as the menu opens, from the rules in force at that moment.
    private func menu(for host: String) -> [StudioMenuItem] {
        guard let peer = store.computer(computerId) else { return [] }
        let live = store.connection.isLive
        let isAllowed = peer.networkMode == .limited && peer.allowedHosts.contains(host.lowercased())
        let change: StudioMenuItem
        if isAllowed {
            change = .action(title: "Revoke \(host) on \(peer.name)", disabled: !live) {
                Task { await store.revokeHost(computer: computerId, host: host.lowercased()) }
            }
        } else {
            // Only a Limited network has a list a host can be added to.
            change = .action(
                title: "Allow \(host) on \(peer.name) now",
                disabled: !live || peer.networkMode != .limited
            ) {
                allow(host)
            }
        }
        return [
            change,
            .separator,
            .action(title: "Copy host") {
                lensCopy(host)
                store.pushToast(.success, "Host copied.")
            },
            .action(title: "Filter Record to \(host)") {
                store.recordSearchByComputer[computerId] = host
                store.selectLens(.record, computer: computerId)
            },
            .separator,
            .action(title: "Computer Settings…") {
                store.openComputerSettings(computerId)
            },
        ]
    }

    private func allow(_ host: String) {
        Task { await store.allowHost(computer: computerId, host: host) }
    }

    private func sorted(_ entries: [HostTallyEntry]) -> [HostTallyEntry] {
        let column = sortColumn
        let ascending = sortAscending

        func order<Value: Comparable>(_ lhs: Value, _ rhs: Value) -> ComparisonResult {
            lhs < rhs ? .orderedAscending : (lhs > rhs ? .orderedDescending : .orderedSame)
        }

        return entries.sorted { lhs, rhs in
            let result: ComparisonResult
            switch column {
            case .host: result = order(lhs.host, rhs.host)
            case .connections: result = order(lhs.connections, rhs.connections)
            case .sent: result = order(lhs.bytesOut, rhs.bytesOut)
            case .received: result = order(lhs.bytesIn, rhs.bytesIn)
            case .lastSeen: result = order(lhs.lastSeen, rhs.lastSeen)
            }
            // Equal rows keep one order, by host, whichever way the column is sorted.
            if result == .orderedSame { return lhs.host < rhs.host }
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
    }
}

private struct NetworkHeaderCell: View {
    let column: NetworkColumn
    let isActive: Bool
    let ascending: Bool
    let action: @MainActor () -> Void

    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.xs) {
                if column.isTrailing { chevron }
                Text(column.title)
                    .studioFont(.section)
                if !column.isTrailing { chevron }
            }
            .foregroundStyle(hovering ? palette.ink : (isActive ? palette.ink2 : palette.ink3))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: column.isTrailing ? .trailing : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($focused)
        .overlay {
            FocusRing(visible: focused, radius: Radius.badge)
                .padding(.vertical, Space.xs)
        }
        .onHover { hovering = $0 }
        .studioAnimation(.hover, value: hovering)
        .help("Sort by \(column.title.lowercased())")
        .accessibilityLabel("Sort by \(column.title)")
        .accessibilityValue(isActive ? (ascending ? "Ascending" : "Descending") : "")
    }

    /// Its room is kept on every column, so a title does not move as the sort changes.
    private var chevron: some View {
        StudioIcon(ascending ? "chevron.up" : "chevron.down", size: .xs)
            .opacity(isActive ? 1 : 0)
    }
}

/// Subtle neutral proportional bar giving transfer volumes visual scale without using any
/// semantic color.
private struct NetworkTransferBar: View {
    let fraction: Double
    let lit: Bool

    @Environment(\.palette) private var palette

    private static let trackWidth: CGFloat = 44
    private static let trackHeight: CGFloat = 3

    var body: some View {
        let clamped = min(max(fraction, 0), 1)
        let fillWidth = clamped > 0 ? max(3, Self.trackWidth * clamped) : 0

        ZStack(alignment: .trailing) {
            Capsule(style: .continuous)
                .fill(palette.line)
            if fillWidth > 0 {
                Capsule(style: .continuous)
                    .fill(lit ? palette.ink : palette.ink2.opacity(0.75))
                    .frame(width: fillWidth)
            }
        }
        .frame(width: Self.trackWidth, height: Self.trackHeight)
        .accessibilityHidden(true)
    }
}

private struct NetworkRowContent: View {
    let entry: HostTallyEntry
    let ancestor: String?
    let lastSeen: String
    let sentFraction: Double
    let receivedFraction: Double
    let offersInlineAllow: Bool
    let isBusy: Bool
    let canAllow: Bool
    let onAllow: @MainActor () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.isSiloRowHovered) private var hovered
    @Environment(\.isSiloRowSelected) private var selected

    var body: some View {
        let lit = hovered || selected
        let quiet = lit ? palette.ink2 : palette.ink3

        HStack(spacing: Space.none) {
            HStack(spacing: Space.sm) {
                Text(entry.host)
                    .studioFont(.mono)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let ancestor {
                    SiloBadge(text: ancestor, tone: .neutral)
                        .help("Reached from \(ancestor)")
                }
                Spacer(minLength: Space.sm)
                if offersInlineAllow {
                    let shown = lit || isBusy
                    SiloButton(title: "Allow", size: .compact, isBusy: isBusy, action: onAllow)
                        .disabled(!canAllow)
                        .opacity(shown ? 1 : 0)
                        .allowsHitTesting(shown)
                        .help("Allow this host now")
                }
            }
            .networkCell(.host)

            Text(LensFormat.count(entry.connections))
                .foregroundStyle(palette.ink)
                .networkCell(.connections)

            HStack(spacing: Space.sm) {
                NetworkTransferBar(fraction: sentFraction, lit: lit)
                Text(LensFormat.bytes(entry.bytesOut))
                    .foregroundStyle(palette.ink2)
                    .frame(width: 72, alignment: .trailing)
            }
            .networkCell(.sent)

            HStack(spacing: Space.sm) {
                NetworkTransferBar(fraction: receivedFraction, lit: lit)
                Text(LensFormat.bytes(entry.bytesIn))
                    .foregroundStyle(palette.ink2)
                    .frame(width: 76, alignment: .trailing)
            }
            .networkCell(.received)

            Text(lastSeen)
                .foregroundStyle(quiet)
                .help(LensFormat.clock(entry.lastSeen))
                .networkCell(.lastSeen)
        }
        .studioFont(.monoMeta, weight: .regular)
        .lineLimit(1)
    }
}

// MARK: - Traffic

private enum TrafficKind: String, CaseIterable, Identifiable {
    case all, model, tool

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All"
        case .model: "Model"
        case .tool: "Tool"
        }
    }

    /// The filter the store holds for this choice. Nothing picked means everything.
    var domains: Set<RecordDomain> {
        switch self {
        case .all: []
        case .model: [.model]
        case .tool: [.tool]
        }
    }

    init(domains: Set<RecordDomain>) {
        switch domains {
        case [.model]: self = .model
        case [.tool]: self = .tool
        default: self = .all
        }
    }

    func includes(_ line: RecordLineEntry) -> Bool {
        switch self {
        case .all: true
        case .model: line.domain == .model
        case .tool: line.domain == .tool
        }
    }
}

/// The lines of one conversation, or the lines that name none.
private struct TrafficGroup: Identifiable {
    let id: String
    let conversationId: String?
    var lines: [RecordLineEntry]

    var totalTokensIn: Int {
        lines.compactMap(\.tokensIn).reduce(0, +)
    }

    var totalTokensOut: Int {
        lines.compactMap(\.tokensOut).reduce(0, +)
    }

    var hasTokens: Bool {
        lines.contains { $0.tokensIn != nil && $0.tokensOut != nil }
    }
}

private extension RecordLineEntry {
    /// The line in a few words: the model and its turn, or the tool and what it ran. A line
    /// that holds neither keeps the summary the record gave it.
    var trafficSummary: String {
        guard kind == .fact else { return summary }
        if domain == .model, let model {
            return turn.map { "\(model) · turn \($0)" } ?? model
        }
        if domain == .tool, let toolName, let argument = field("command") ?? field("path") ?? path {
            return "\(toolName)  \(argument)"
        }
        return summary
    }

    var toolArgument: String? {
        guard domain == .tool else { return nil }
        return field("command") ?? field("path") ?? path
    }

    var exitCode: Int? { field("exit_code").flatMap { Int($0) } }
}

/// The model and tool calls the record holds in scope, grouped by the conversation each one
/// names, with the chosen call set out on the canvas.
public struct TrafficLensView: View {
    private let computerId: UInt64
    private let store: StudioStore
    private let coordinator: PresentationCoordinator

    @AppStorage("studio.traffic.listWidth") private var storedListWidth: Double = 368
    @FocusState private var listFocused: Bool
    @Environment(\.palette) private var palette

    public init(computerId: UInt64, store: StudioStore, coordinator: PresentationCoordinator) {
        self.computerId = computerId
        self.store = store
        self.coordinator = coordinator
    }

    public var body: some View {
        let scoped = store.scopedRecords(for: computerId)
        let traffic = scoped.filter {
            ($0.domain == .model || $0.domain == .tool) && ($0.kind == .fact || $0.kind == .report)
        }

        Group {
            if traffic.isEmpty {
                StatePlaceholder(
                    symbol: "arrow.left.arrow.right",
                    title: "No traffic in this span",
                    detail: "No model or tool calls in memory for this span."
                )
            } else {
                let visible = filtered(traffic)
                let selectedId = store.selectedTrafficIdByComputer[computerId]
                // A line cited from another lens is shown even when it is not a call listed here.
                let selected = selectedId.flatMap { id in
                    scoped.first { $0.id == id && ($0.kind == .fact || $0.kind == .report) }
                }

                SiloSplitPane(
                    secondaryWidth: listWidth,
                    minWidth: 320,
                    maxWidth: 440,
                    secondaryEdge: .leading,
                    minPrimaryWidth: 320,
                    defaultWidth: 368
                ) {
                    detail(selected)
                } secondary: {
                    master(visible, selectedId: selected?.id)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    private var listWidth: Binding<CGFloat> {
        Binding(get: { CGFloat(storedListWidth) }, set: { storedListWidth = Double($0) })
    }

    private var kind: Binding<TrafficKind> {
        Binding(
            get: { TrafficKind(domains: store.trafficKindFilterByComputer[computerId] ?? []) },
            set: { store.trafficKindFilterByComputer[computerId] = $0.domains }
        )
    }

    private func filtered(_ lines: [RecordLineEntry]) -> [RecordLineEntry] {
        let kind = kind.wrappedValue
        let query = store.lensQuery(computerId)
        return lines.filter { line in
            guard kind.includes(line) else { return false }
            guard !query.isEmpty else { return true }
            return line.summary.lowercased().contains(query)
                || (line.model?.lowercased().contains(query) ?? false)
                || (line.toolName?.lowercased().contains(query) ?? false)
                || (line.conversationId?.lowercased().contains(query) ?? false)
        }
    }

    /// The lines by conversation, each group where its first line falls in the record.
    private func groups(_ lines: [RecordLineEntry]) -> [TrafficGroup] {
        var out: [TrafficGroup] = []
        var places: [String: Int] = [:]
        for line in lines {
            let key = line.conversationId.map { "conversation \($0)" } ?? "none"
            if let place = places[key] {
                out[place].lines.append(line)
            } else {
                places[key] = out.count
                out.append(TrafficGroup(id: key, conversationId: line.conversationId, lines: [line]))
            }
        }
        return out
    }

    // MARK: Master

    private func master(_ visible: [RecordLineEntry], selectedId: String?) -> some View {
        VStack(spacing: Space.none) {
            HStack(spacing: Space.sm) {
                SiloSegmentedControl(options: TrafficKind.allCases, selection: kind, title: { $0.title })
                Spacer(minLength: Space.sm)
                Text(visible.count == 1 ? "1 line" : "\(LensFormat.count(visible.count)) lines")
                    .studioFont(.monoMeta, weight: .regular)
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
            }
            .padding(.horizontal, Space.sm)
            .frame(height: 36)

            Hairline()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: Space.none, pinnedViews: [.sectionHeaders]) {
                        if visible.isEmpty {
                            LensQuietNote(text: "No matching calls")
                        }
                        ForEach(groups(visible)) { group in
                            Section {
                                ForEach(group.lines) { line in
                                    row(line, isSelected: line.id == selectedId)
                                }
                            } header: {
                                TrafficGroupHeader(group: group)
                            }
                        }
                    }
                }
                .onAppear {
                    if let selectedId { proxy.scrollTo(selectedId, anchor: .center) }
                }
                .onChange(of: selectedId) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            .modifier(
                LensKeyNavigation(ids: visible.map(\.id), selection: selectedId, focus: $listFocused) { id in
                    store.selectedTrafficIdByComputer[computerId] = id
                }
            )
        }
        .background(palette.plane)
    }

    private func row(_ line: RecordLineEntry, isSelected: Bool) -> some View {
        SiloListRow(isSelected: isSelected, horizontalPadding: Space.none, cornerRadius: 0) {
            store.selectedTrafficIdByComputer[computerId] = line.id
            listFocused = true
        } content: {
            EpistemicRow(
                kind: line.kind,
                alert: line.isAlert,
                accessibilityText: "\(line.tag), \(line.trafficSummary)"
            ) {
                TrafficRowContent(line: line)
            }
            .padding(.trailing, Space.sm)
        }
        .id(line.id)
        .studioContextMenu {
            [
                .action(title: "Copy summary") {
                    lensCopy(line.summary)
                    store.pushToast(.success, "Summary copied.")
                },
                .action(title: "Copy line as recorded") {
                    lensCopy(line.rawJSON)
                    store.pushToast(.success, "Line copied.")
                },
                .separator,
                .action(title: "Jump to Record") {
                    store.showInRecord(line, computer: computerId)
                },
            ]
        }
    }

    // MARK: Detail

    @ViewBuilder
    private func detail(_ line: RecordLineEntry?) -> some View {
        Group {
            if let line {
                TrafficDetailView(
                    line: line,
                    onCopyLine: {
                        lensCopy(line.rawJSON)
                        store.pushToast(.success, "Line copied.")
                    },
                    onJump: { store.showInRecord(line, computer: computerId) }
                )
                .id(line.id)
            } else {
                StatePlaceholder(
                    symbol: "arrow.left.arrow.right",
                    title: "Select a model or tool call",
                    detail: "Silo records traffic crossing the computer boundary."
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }
}

/// The header of one conversation's lines, which stays at the top of the list while they
/// scroll under it. A line that names no conversation is said to name none, and nothing more.
private struct TrafficGroupHeader: View {
    let group: TrafficGroup

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: Space.sm) {
            if let conversationId = group.conversationId {
                Text(conversationId)
                    .studioFont(.monoMeta)
                    .foregroundStyle(palette.ink2)
                    .truncationMode(.middle)
            } else {
                Text("No conversation named")
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink3)
            }
            Spacer(minLength: Space.sm)
            if group.hasTokens {
                Text("\(LensFormat.tokens(group.totalTokensIn)) / \(LensFormat.tokens(group.totalTokensOut))")
                    .studioFont(.monoMeta, weight: .regular)
                    .foregroundStyle(palette.ink3)
                    .fixedSize()
                Text("·")
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)
            }
            Text("\(group.lines.count)")
                .studioFont(.monoMeta, weight: .regular)
                .foregroundStyle(palette.ink2)
                .fixedSize()
        }
        .lineLimit(1)
        .padding(.leading, EpistemicRailGeometry.width + Space.sm)
        .padding(.trailing, Space.md)
        .frame(height: 28)
        // Opaque, so the rows pass under it cleanly.
        .background(palette.surfaceSubtle)
        .overlay(alignment: .bottom) { Hairline() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(group.conversationId ?? "No conversation named"), "
                + (group.lines.count == 1 ? "1 line" : "\(group.lines.count) lines")
        )
        .accessibilityAddTraits(.isHeader)
    }
}

private struct TrafficRowContent: View {
    let line: RecordLineEntry

    @Environment(\.palette) private var palette
    @Environment(\.isSiloRowHovered) private var hovered
    @Environment(\.isSiloRowSelected) private var selected

    var body: some View {
        let quiet = hovered || selected ? palette.ink2 : palette.ink3

        HStack(spacing: Space.sm) {
            Text(line.tag)
                .studioFont(.meta, weight: .medium)
                .foregroundStyle(line.isAlert ? palette.crimsonText : palette.ink2)
                .frame(width: 42, alignment: .leading)

            subject(quiet: quiet)

            Spacer(minLength: Space.xs)

            trailing(quiet: quiet)
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private func subject(quiet: Color) -> some View {
        if line.kind == .fact, line.domain == .model, let model = line.model {
            HStack(spacing: Space.xs + Space.xxs) {
                Text(model)
                    .studioFont(.mono)
                    .foregroundStyle(palette.ink)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                if let turn = line.turn {
                    Text("t\(turn)")
                        .studioFont(.monoMeta, weight: .regular)
                        .foregroundStyle(quiet)
                        .fixedSize()
                        .help("Turn \(turn)")
                }
            }
        } else if line.kind == .fact, line.domain == .tool, let toolName = line.toolName {
            HStack(spacing: Space.xs + Space.xxs) {
                Text(toolName)
                    .studioFont(.mono, weight: .medium)
                    .foregroundStyle(line.isAlert ? palette.crimsonText : palette.ink)
                    .fixedSize()
                if let arg = line.toolArgument {
                    Text(arg)
                        .studioFont(.mono)
                        .foregroundStyle(line.isAlert ? palette.crimsonText.opacity(0.85) : palette.ink2)
                        .truncationMode(.tail)
                }
            }
        } else {
            Text(line.trafficSummary)
                .studioFont(.mono)
                .foregroundStyle(line.kind == .report ? palette.ink2 : palette.ink)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private func trailing(quiet: Color) -> some View {
        if line.kind == .fact, line.domain == .model, let tokensIn = line.tokensIn, let tokensOut = line.tokensOut {
            Text("\(LensFormat.tokens(tokensIn)) / \(LensFormat.tokens(tokensOut))")
                .studioFont(.monoMeta, weight: .regular)
                .foregroundStyle(palette.ink2)
                .fixedSize()
                .help("Tokens in and out")
        } else if line.kind == .fact, line.domain == .tool, let exitCode = line.exitCode {
            if exitCode == 0 {
                Text("exit 0")
                    .studioFont(.monoMeta, weight: .regular)
                    .foregroundStyle(quiet)
                    .fixedSize()
            } else {
                SiloBadge(text: "exit \(exitCode)", tone: .alert)
                    .fixedSize()
            }
        }
    }
}

/// One line of traffic in words: structured telemetry strip at the top, hairline-ruled detail
/// and recorded-field cards matching `RecordInspector`, and collapsible JSON below.
private struct TrafficDetailView: View {
    let line: RecordLineEntry
    let onCopyLine: @MainActor () -> Void
    let onJump: @MainActor () -> Void

    @AppStorage("studio.traffic.showsRecordedLine") private var showsRecordedLine = true
    @State private var copiedRaw = false
    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    /// The record's keys this view already says in words, so they are not listed twice.
    private static let namedKeys: Set<String> = [
        "model", "tool", "conversation", "turn", "tokens_in", "tokens_out", "command", "exit_code",
    ]

    var body: some View {
        VStack(spacing: Space.none) {
            HStack(spacing: Space.sm) {
                EpistemicRail(kind: line.kind, alert: line.isAlert)
                Text(title)
                    .studioFont(.headerTitle)
                    .italic(line.kind.usesItalic)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                EpistemicTag(kind: line.kind)
                if line.isAlert {
                    SiloBadge(text: "Alert", tone: .alert, mono: false)
                }
                Spacer(minLength: Space.sm)
                SiloButton(title: "Jump to Record", symbol: "list.bullet.rectangle", role: .ghost, size: .compact, action: onJump)
            }
            .padding(.trailing, Space.sm)
            .frame(height: 36)
            .background(palette.plane.opacity(0.45))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(line.kind.accessibilityLabel(for: title))

            Hairline()

            ScrollView {
                VStack(alignment: .leading, spacing: Space.lg) {
                    telemetryHeaderBlock

                    provenanceCard

                    if !otherFields.isEmpty {
                        recordedFieldsCard
                    }

                    recordedLine
                }
                .padding(Space.xl)
                .frame(maxWidth: 740, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var title: String {
        switch (line.kind, line.domain) {
        case (.fact, .model): line.model.map { "Model call · \($0)" } ?? "Model call"
        case (.fact, .tool): line.toolName.map { "Tool call · \($0)" } ?? "Tool call"
        default: line.tag
        }
    }

    private var otherFields: [(String, String)] {
        line.fields.filter { !Self.namedKeys.contains($0.0) }
    }

    @ViewBuilder
    private var telemetryHeaderBlock: some View {
        let cardShape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)

        if line.kind == .fact, line.domain == .model {
            let cells: [(String, String, Color?)] = [
                ("Turn", line.turn.map { "#\($0)" } ?? "—", nil),
                ("Tokens in", line.tokensIn.map(LensFormat.count) ?? "—", nil),
                ("Tokens out", line.tokensOut.map(LensFormat.count) ?? "—", nil),
                ("Time", LensFormat.clock(line.timestamp), nil),
            ]
            HStack(spacing: Space.none) {
                ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
                    if index > 0 {
                        Hairline(vertical: true)
                    }
                    TrafficMetricCell(heading: cell.0, value: cell.1, valueColor: cell.2)
                }
            }
            .frame(maxWidth: .infinity)
            .background(cardShape.fill(palette.surfaceSubtle))
            .overlay(cardShape.strokeBorder(palette.line, lineWidth: pixel))
        } else if line.kind == .fact, line.domain == .tool {
            VStack(alignment: .leading, spacing: Space.sm) {
                if let command = line.toolArgument {
                    let fill = line.isAlert ? palette.crimsonWash : palette.surfaceSubtle
                    let rim = line.isAlert ? palette.crimson.opacity(0.32) : palette.line
                    let inkColor = line.isAlert ? palette.crimsonText : palette.ink

                    VStack(alignment: .leading, spacing: Space.xs) {
                        HStack(spacing: Space.sm) {
                            Text(line.toolName ?? "Tool")
                                .studioFont(.section)
                                .foregroundStyle(line.isAlert ? palette.crimsonText.opacity(0.85) : palette.ink3)
                            Spacer(minLength: Space.xs)
                            Text(LensFormat.clock(line.timestamp))
                                .studioFont(.monoMeta, weight: .regular)
                                .foregroundStyle(line.isAlert ? palette.crimsonText.opacity(0.85) : palette.ink3)
                        }
                        Text(command)
                            .studioFont(.mono)
                            .foregroundStyle(inkColor)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(Space.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardShape.fill(fill))
                    .overlay(cardShape.strokeBorder(rim, lineWidth: pixel))
                }

                let exitValue = line.exitCode.map(String.init) ?? "—"
                let exitColor: Color? = line.exitCode.map { $0 == 0 ? palette.emeraldText : palette.crimsonText }
                let cells: [(String, String, Color?)] = [
                    ("Tool", line.toolName ?? "—", nil),
                    ("Exit code", exitValue, exitColor),
                    ("Turn", line.turn.map { "#\($0)" } ?? "—", nil),
                    ("Line", "#\(line.seq)", nil),
                ]
                HStack(spacing: Space.none) {
                    ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
                        if index > 0 {
                            Hairline(vertical: true)
                        }
                        TrafficMetricCell(heading: cell.0, value: cell.1, valueColor: cell.2)
                    }
                }
                .frame(maxWidth: .infinity)
                .background(cardShape.fill(palette.surfaceSubtle))
                .overlay(cardShape.strokeBorder(palette.line, lineWidth: pixel))
            }
        } else {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.sm) {
                    Text(line.tag)
                        .studioFont(.section)
                        .foregroundStyle(palette.ink3)
                    Spacer(minLength: Space.xs)
                    Text(LensFormat.clock(line.timestamp))
                        .studioFont(.monoMeta, weight: .regular)
                        .foregroundStyle(palette.ink3)
                }
                Text(line.summary)
                    .studioFont(.mono)
                    .italic(line.kind.usesItalic)
                    .foregroundStyle(palette.ink2)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardShape.fill(palette.surfaceSubtle))
            .overlay(cardShape.strokeBorder(palette.line, lineWidth: pixel))
        }
    }

    private var provenanceCard: some View {
        let rows = provenanceItems
        return VStack(alignment: .leading, spacing: Space.sm) {
            Text("Summary")
                .studioFont(.section)
                .foregroundStyle(palette.ink3)
                .accessibilityAddTraits(.isHeader)

            TrafficKeyValueCard(rows: rows)
        }
    }

    private var provenanceItems: [TrafficKeyValueItem] {
        var out: [TrafficKeyValueItem] = []
        if let conversationId = line.conversationId {
            out.append(TrafficKeyValueItem(name: "Conversation", value: conversationId, mono: true))
        } else {
            out.append(TrafficKeyValueItem(name: "Conversation", value: "No conversation named", mono: false, muted: true))
        }
        if let model = line.model {
            out.append(TrafficKeyValueItem(name: "Model", value: model, mono: true))
        }
        out.append(TrafficKeyValueItem(name: "Source", value: line.source, mono: false))
        if let ancestor = line.ancestorComputerName {
            out.append(TrafficKeyValueItem(name: "Computer", value: ancestor, mono: true))
        }
        out.append(TrafficKeyValueItem(name: "Line", value: "#\(line.seq)", mono: true))
        return out
    }

    private var recordedFieldsCard: some View {
        let rows = otherFields.map { field in
            TrafficKeyValueItem(name: field.0, value: field.1, nameIsKey: true, mono: true)
        }
        return VStack(alignment: .leading, spacing: Space.sm) {
            Text("Recorded fields")
                .studioFont(.section)
                .foregroundStyle(palette.ink3)
                .accessibilityAddTraits(.isHeader)

            TrafficKeyValueCard(rows: rows)
        }
    }

    private var recordedLine: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)

        return VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: Space.sm) {
                SiloButton(
                    title: "Line as recorded",
                    symbol: showsRecordedLine ? "chevron.down" : "chevron.right",
                    role: .ghost,
                    size: .compact
                ) {
                    withStudioAnimation(.tactile) { showsRecordedLine.toggle() }
                }
                .accessibilityValue(showsRecordedLine ? "Expanded" : "Collapsed")
                Spacer(minLength: Space.sm)
                if showsRecordedLine {
                    SiloButton(
                        title: copiedRaw ? "Copied" : "Copy",
                        symbol: copiedRaw ? "checkmark" : "doc.on.doc",
                        role: .ghost,
                        size: .compact
                    ) {
                        onCopyLine()
                        copiedRaw = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedRaw = false
                        }
                    }
                    .studioAnimation(.tactile, value: copiedRaw)
                }
            }
            // The button's own padding is taken back, so its chevron lines up with the cards.
            .padding(.leading, -Space.sm)

            if showsRecordedLine {
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(StudioCodeSyntax.json(line.rawJSON, palette: palette))
                        .font(.studio(.mono))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(Space.md)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(shape.fill(palette.surfaceSubtle))
                .overlay(shape.strokeBorder(palette.line, lineWidth: pixel))
            }
        }
    }
}

private struct TrafficMetricCell: View {
    let heading: String
    let value: String
    let valueColor: Color?

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(heading)
                .studioFont(.section)
                .foregroundStyle(palette.ink3)
                .lineLimit(1)
            Text(value)
                .studioFont(.mono, weight: .medium)
                .foregroundStyle(valueColor ?? palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .textSelection(.enabled)
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm + Space.xxs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct TrafficKeyValueItem: Identifiable {
    let id: String
    let name: String
    let value: String
    let nameIsKey: Bool
    let mono: Bool
    let muted: Bool

    init(name: String, value: String, nameIsKey: Bool = false, mono: Bool = true, muted: Bool = false) {
        self.id = "\(name)::\(value)"
        self.name = name
        self.value = value
        self.nameIsKey = nameIsKey
        self.mono = mono
        self.muted = muted
    }
}

private struct TrafficKeyValueCard: View {
    let rows: [TrafficKeyValueItem]

    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)

        VStack(spacing: Space.none) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, item in
                if index > 0 {
                    Hairline()
                }
                HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                    Text(item.name)
                        .studioFont(item.nameIsKey ? .monoMeta : .meta, weight: .regular)
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: 118, alignment: .leading)
                    Text(item.value)
                        .studioFont(item.mono ? .mono : .body)
                        .foregroundStyle(item.muted ? palette.ink2 : palette.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, Space.md)
                .padding(.vertical, Space.sm)
                .accessibilityElement(children: .combine)
            }
        }
        .background(shape.fill(palette.surfaceSubtle))
        .overlay(shape.strokeBorder(palette.line, lineWidth: pixel))
    }
}

// MARK: - Audit

/// The lens of a shipped extension. Everything on it is an opinion the extension computed from
/// the record, so everything on it is indigo and tagged, and nothing is drawn as a fact. Each
/// opinion names the line, host or file it rests on, and a click goes there.
public struct AuditExtensionLensView: View {
    private let computerId: UInt64
    private let store: StudioStore
    private let coordinator: PresentationCoordinator

    @Environment(\.palette) private var palette

    public init(computerId: UInt64, store: StudioStore, coordinator: PresentationCoordinator) {
        self.computerId = computerId
        self.store = store
        self.coordinator = coordinator
    }

    public var body: some View {
        let opinions = store.audits[computerId] ?? []
        let query = store.lensQuery(computerId)
        let visible = query.isEmpty ? opinions : opinions.filter { opinion in
            opinion.title.lowercased().contains(query)
                || opinion.detail.lowercased().contains(query)
                || opinion.classifier.lowercased().contains(query)
                || opinion.citedTarget.lowercased().contains(query)
        }

        ScrollView {
            VStack(alignment: .leading, spacing: Space.none) {
                editorialHeader(totalCount: opinions.count, visibleCount: visible.count, filtered: !query.isEmpty)

                Hairline()
                    .padding(.top, Space.lg)

                if opinions.isEmpty {
                    StatePlaceholder(symbol: "diamond", title: "No opinions yet")
                        .frame(minHeight: 240)
                } else if visible.isEmpty {
                    LensQuietNote(text: "No matching opinions")
                } else {
                    TimelineView(.periodic(from: .now, by: 30)) { timeline in
                        VStack(spacing: Space.none) {
                            ForEach(Array(visible.enumerated()), id: \.element.id) { index, opinion in
                                let isFirst = index == 0
                                let isLast = index == visible.count - 1
                                AuditOpinionRow(
                                    opinion: opinion,
                                    now: timeline.date,
                                    isFirst: isFirst,
                                    isLast: isLast
                                ) {
                                    store.jumpToCitation(opinion)
                                }
                                .overlay(alignment: .bottom) {
                                    if !isLast {
                                        Hairline()
                                            .padding(.leading, EpistemicRailGeometry.width + Space.md)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.xxl)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    /// Understated editorial header: zero heavy alert box, aligned directly on the plumb line of
    /// the hollow indigo opinion rail below.
    private func editorialHeader(totalCount: Int, visibleCount: Int, filtered: Bool) -> some View {
        let tally: String = {
            if filtered {
                return "\(visibleCount) of \(totalCount)"
            }
            return totalCount == 1 ? "1 opinion" : "\(totalCount) opinions"
        }()

        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.md) {
                AuditDiamondMark()
                    .frame(width: EpistemicRailGeometry.width)

                HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                    Text("Audit")
                        .studioFont(.pageTitle)
                        .foregroundStyle(palette.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text("·")
                        .studioFont(.meta)
                        .foregroundStyle(palette.ink3)
                        .accessibilityHidden(true)
                    Text("Extension opinions")
                        .studioFont(.body, weight: .medium)
                        .foregroundStyle(palette.opinionText)
                }

                Spacer(minLength: Space.sm)

                if totalCount > 0 {
                    Text(tally)
                        .studioFont(.monoMeta, weight: .regular)
                        .foregroundStyle(palette.ink2)
                        .fixedSize()
                }
            }

            Text("Computed from Silo's record. Always opinions, never recorded facts.")
                .studioFont(.meta)
                .foregroundStyle(palette.ink3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, EpistemicRailGeometry.width + Space.md)
        }
    }
}

/// The hollow diamond emblem of an opinion extension, aligned to the 12pt epistemic rail column.
private struct AuditDiamondMark: View {
    @Environment(\.palette) private var palette

    var body: some View {
        Rectangle()
            .strokeBorder(palette.opinion, lineWidth: 1.5)
            .frame(width: 7.5, height: 7.5)
            .rotationEffect(.degrees(45))
            .frame(width: 12, height: 12)
            .accessibilityHidden(true)
    }
}

/// Top-anchored indigo epistemic rail for multi-line editorial opinion rows. Keeps the hollow
/// diamond optically locked to the top metadata/headline rhythm while preserving continuous
/// hairline stem continuity between rows.
private struct AuditOpinionRail: View {
    let diamondY: CGFloat
    let connectsUp: Bool
    let connectsDown: Bool

    @Environment(\.palette) private var palette

    var body: some View {
        let color = palette.railSwatch(.opinion).color
        let stemOpacity = EpistemicRailGeometry.stemOpacity(highContrast: palette.highContrast)

        Canvas { context, size in
            let xCenter = size.width / 2
            let half = EpistemicRailGeometry.diamondSize / 2
            let reach = half + EpistemicRailGeometry.stemGap
            let stemX = (size.width - EpistemicRailGeometry.stemWidth) / 2
            let y = min(max(diamondY, half + EpistemicRailGeometry.diamondStroke), size.height - half)

            if connectsUp, y - reach > 0 {
                let topRect = CGRect(x: stemX, y: 0, width: EpistemicRailGeometry.stemWidth, height: y - reach)
                context.fill(Path(topRect), with: .color(color.opacity(stemOpacity)))
            }

            let bottomEnd = connectsDown ? size.height : max(y + reach, size.height - Space.lg)
            if bottomEnd > y + reach {
                let bottomRect = CGRect(
                    x: stemX,
                    y: y + reach,
                    width: EpistemicRailGeometry.stemWidth,
                    height: bottomEnd - (y + reach)
                )
                context.fill(Path(bottomRect), with: .color(color.opacity(stemOpacity)))
            }

            var diamond = Path()
            diamond.move(to: CGPoint(x: xCenter, y: y - half))
            diamond.addLine(to: CGPoint(x: xCenter + half, y: y))
            diamond.addLine(to: CGPoint(x: xCenter, y: y + half))
            diamond.addLine(to: CGPoint(x: xCenter - half, y: y))
            diamond.closeSubpath()

            context.stroke(
                diamond,
                with: .color(color),
                style: StrokeStyle(lineWidth: EpistemicRailGeometry.diamondStroke, lineJoin: .miter)
            )
        }
        .frame(width: EpistemicRailGeometry.width)
        .help(EpistemicKind.opinion.accessibilityPrefix)
        .accessibilityHidden(true)
    }
}

private struct AuditOpinionRow: View {
    let opinion: AuditOpinionEntry
    let now: Date
    let isFirst: Bool
    let isLast: Bool
    let onOpenCitation: @MainActor () -> Void

    @Environment(\.palette) private var palette

    /// Vertical center of the top metadata row (`Space.lg` top padding + half of 18pt badge strip).
    private static let railDiamondY: CGFloat = Space.lg + 9

    var body: some View {
        HStack(alignment: .top, spacing: Space.md) {
            AuditOpinionRail(
                diamondY: Self.railDiamondY,
                connectsUp: !isFirst,
                connectsDown: !isLast
            )
            .frame(maxHeight: .infinity)

            VStack(alignment: .leading, spacing: Space.sm) {
                HStack(spacing: Space.sm) {
                    EpistemicTag(kind: .opinion)
                    SiloBadge(text: severityTitle, tone: opinion.severity == .high ? .alert : .neutral, mono: false)
                    Text(opinion.classifier)
                        .studioFont(.monoMeta, weight: .regular)
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                    Spacer(minLength: Space.sm)
                    Text(LensFormat.relative(opinion.timestamp, now: now))
                        .studioFont(.monoMeta, weight: .regular)
                        .foregroundStyle(palette.ink3)
                        .fixedSize()
                        .help(LensFormat.clock(opinion.timestamp))
                }
                .frame(minHeight: 18)

                Text(opinion.title)
                    .studioFont(.headerTitle)
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)

                Text(Self.prose(opinion.detail, palette: palette))
                    .studioFont(.body)
                    .foregroundStyle(palette.ink2)
                    .lineSpacing(3.5)
                    .fixedSize(horizontal: false, vertical: true)

                AuditCitationLink(
                    lens: opinion.citedLens,
                    target: opinion.citedTarget,
                    action: onOpenCitation
                )
                .padding(.top, Space.xs)
            }
            .padding(.vertical, Space.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The row is as tall as its text, and its rail runs that whole height.
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            EpistemicKind.opinion.accessibilityLabel(
                for: "\(severityTitle). \(opinion.title). \(opinion.detail) "
                    + "Cites \(opinion.citedLens.title), \(opinion.citedTarget)."
            )
        )
    }

    private var severityTitle: String {
        switch opinion.severity {
        case .high: "High"
        case .medium: "Medium"
        case .note: "Note"
        }
    }

    /// The text of an opinion, with what it sets between backticks in mono. Text whose
    /// backticks do not pair is left as it is.
    private static func prose(_ text: String, palette: StudioPalette) -> AttributedString {
        let parts = text.split(separator: "`", omittingEmptySubsequences: false)
        guard parts.count > 1, parts.count % 2 == 1 else { return AttributedString(text) }
        var out = AttributedString()
        for (index, part) in parts.enumerated() {
            var run = AttributedString(String(part))
            if index % 2 == 1 {
                run[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = Font.studio(.mono)
                run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = palette.ink
            }
            out.append(run)
        }
        return out
    }
}

/// Neutral machined reference link pointing to what Silo recorded.
private struct AuditCitationLink: View {
    let lens: WorkspaceLens
    let target: String
    let action: @MainActor () -> Void

    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    private var lensSymbol: String {
        switch lens {
        case .record: "list.bullet.rectangle"
        case .diff: "plusminus"
        case .network: "network"
        case .traffic: "arrow.left.arrow.right"
        case .audit: "diamond"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)

        Button(action: action) {
            HStack(spacing: Space.sm) {
                HStack(spacing: Space.xs + Space.xxs) {
                    StudioIcon(lensSymbol, size: .xs)
                        .foregroundStyle(hovering ? palette.ink2 : palette.ink3)
                    Text(lens.title)
                        .studioFont(.meta, weight: .medium)
                        .foregroundStyle(hovering ? palette.ink : palette.ink2)
                }

                Hairline(vertical: true)
                    .frame(height: 11)

                Text(target)
                    .studioFont(.monoMeta, weight: .regular)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)

                StudioIcon("arrow.up.right", size: .xs)
                    .foregroundStyle(hovering ? palette.ink : palette.ink3)
                    .offset(x: hovering ? 1 : 0, y: hovering ? -1 : 0)
            }
            .padding(.horizontal, Space.sm + Space.xxs)
            .frame(height: 26)
            .background {
                shape
                    .fill(palette.surfaceSubtle)
                    .overlay(shape.fill(hovering ? palette.hover : .clear))
            }
            .overlay(shape.strokeBorder(hovering ? palette.lineStrong : palette.line, lineWidth: pixel))
            .overlay {
                FocusRing(visible: focused, radius: Radius.control)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($focused)
        .onHover { hovering = $0 }
        .studioAnimation(.hover, value: hovering)
        .help("Show in \(lens.title)")
        .accessibilityLabel("Show \(target) in \(lens.title)")
    }
}
