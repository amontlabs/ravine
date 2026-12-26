import AppKit
import Observation
import RavineAppCore
import RavineClient

// What the four lenses of a computer share: what they are read from, what they say around their rows, and
// rows that are made again only when what they are read from changed.

/// What narrows the lenses, as the lens bar has it.
@MainActor @Observable
final class LensFilter {
    var text = ""
    var kinds = RecordKindFilter.defaultKinds

    var search: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var presenterFilter: PresenterRecordFilter {
        let selected = kinds == RecordKindFilter.allKinds ? nil : kinds
        let (shows, queryKinds) = RecordKindFilter.diskFilter(for: selected)
        return PresenterRecordFilter(kinds: queryKinds, shows: shows, search: PresenterRecordFilter.clampedSearch(search))
    }

    func reset() {
        text = ""
        kinds = RecordKindFilter.defaultKinds
    }
}

/// What the workspace shows of its computer, read once for the lens on screen.
struct WorkspaceScene {
    let computer: ComputerRow
    /// The engine's history all of it is of.
    let history: String?
    let host: HostID
    let scope: ComputerScope
    let span: WorkspaceSpan
    let damage: RecordDamage

    var whole: SpanWholeness { SpanWholeness(span) }
}

/// From which line on each record shown is damaged: from there up, nothing in it can be relied on. The
/// records of the computers this one was forked from count too, each for its own lines.
struct RecordDamage: Equatable {
    /// The first line that does not hold, by record; nil inside when a check found damage and named no line,
    /// so none of the record holds.
    private var from: [RecordScope: UInt64?] = [:]

    init() {}

    /// The damage to `computer` and to those it was forked from. A check that could not run found none.
    @MainActor init(_ bridge: PresenterBridge, of computer: UInt64, on host: HostID? = nil) {
        for id in bridge.forkAncestors(of: computer, on: host) + [computer] {
            if let pin = bridge.verifyFailure(of: id, on: host), !pin.couldNotCheck {
                from[.computer(id)] = .some(pin.seq)
            }
        }
        if let ancestor = bridge.damagedAncestor(of: computer, on: host), !ancestor.pin.couldNotCheck,
           from[.computer(ancestor.computer)] == nil
        {
            from[.computer(ancestor.computer)] = .some(ancestor.pin.seq)
        }
    }

    func covers(_ line: RecordLineID) -> Bool {
        from[line.scope].map { RecordIntegrity.isTampered(seq: line.seq, failedFrom: $0 ?? 0) } ?? false
    }
    func covers(anyOf lines: [RecordLineID]) -> Bool { !from.isEmpty && lines.contains(where: covers) }
    func begins(at line: RecordLineID) -> Bool { from[line.scope] == .some(line.seq) }
}

/// What a link of the inspector leads to when it is no row of the lens shown. A line of a record is named by
/// its `RecordLineID`.
enum WorkspaceLink: Hashable, Sendable {
    case diff(path: String), network(host: String), boundary(host: String), traffic(RecordLineID)
    /// Folds the run of lines named `key` or opens it, with `line` selected after.
    case fold(key: String, line: RecordLineID)
    /// A line inside a folded run.
    case member(RecordLineID, ofFold: String)
    case copy(String)
    case raw
}

/// One of the four ways to read what a computer did. It is an adapter: `read` turns the scene into the rows,
/// the remarks and the counts that `WorkspaceView` puts on screen, and `inspect` says what is known of a row.
@MainActor @Observable
class WorkspaceLens {
    let kind: ComputerLens
    let bridge: PresenterBridge
    let windowState: WindowState
    let host: HostID
    let computer: UInt64
    let filter: LensFilter
    /// The row the person picked, also while the filter hides it.
    var picked: RowID?
    /// Whether the inspector shows the line as it is stored, and for a moment that it was copied.
    private(set) var showsRaw = false
    private(set) var saysCopied = false
    @ObservationIgnored private let copied = Moment()
    /// Set when the row picked is to be brought into view, until it is.
    @ObservationIgnored var reveals = false

    @ObservationIgnored fileprivate(set) var scene: WorkspaceScene?
    @ObservationIgnored var rows: any RowPage = ListPage()
    @ObservationIgnored var remarks: [LensRemark] = []
    /// What stands in the place of the rows when there are none.
    @ObservationIgnored var blank: LensBlank?
    /// How many the tab counts; nil while the lens cannot say.
    @ObservationIgnored var count: Int?

    init(
        _ kind: ComputerLens,
        _ bridge: PresenterBridge,
        _ windowState: WindowState,
        _ computer: UInt64,
        _ filter: LensFilter,
        host: HostID? = nil
    ) {
        self.kind = kind
        self.bridge = bridge
        self.windowState = windowState
        self.host = host ?? windowState.host
        self.computer = computer
        self.filter = filter
    }

    /// What stands between the remarks and the rows, such as the names of the columns.
    var head: NSView? { nil }
    var nothingPicked: String { "Nothing selected" }
    /// Whether the rows are those of the scene read last, and not still being worked out.
    var isCurrent: Bool { true }

    /// Reads `scene`. A lens overrides `read()`.
    final func read(_ scene: WorkspaceScene) {
        self.scene = scene
        read()
    }

    func read() {}

    /// The row selected in the list: the one picked, or the first one when the list has it not.
    var selected: RowID? { picked.flatMap { rows.index(of: $0) == nil ? nil : $0 } ?? firstRow }
    /// The row the inspector is about.
    var subject: RowID? { selected }

    var firstRow: RowID? { (0..<rows.count).first { !rows.row(at: $0).isSection }.map(rows.id) }

    /// When what the row named `id` tells happened, for the needle of the spine.
    func moment(of id: RowID) -> SelectedRecordTimeSpan? { nil }
    func inspect(_ id: RowID) -> [InspectorBlock] { [] }
    /// Does what a link of the inspector asks of this lens.
    func open(_ link: WorkspaceLink) {
        switch link {
        case .raw: showsRaw.toggle()
        case .copy(let text):
            Clipboard.copy(text)
            copied.show { saysCopied = true } then: { [weak self] in self?.saysCopied = false }
        case .diff, .network, .boundary, .traffic, .fold, .member: break
        }
    }
    /// What the lens reads or keeps up while it is on screen.
    func follow() -> [Task<Void, Never>] { [] }
    /// Another history numbers its lines anew: nothing picked in the one before is picked in it.
    func forget() { picked = nil }

    // MARK: Shared words

    func moment(of line: RecordLine) -> SelectedRecordTimeSpan {
        let id: UInt64 = if case .computer(let id) = line.computer { id } else { computer }
        return SelectedRecordTimeSpan(computerId: id, startNs: line.timeNs, endNs: line.timeNs)
    }

    static func act(_ title: String, _ link: WorkspaceLink, key: String = "") -> InspectorBlock.Link {
        .init(id: RowID(link), lead: key, text: title)
    }

    /// The things to do with a line, `acts` first, and the line as it is stored once it is asked for: one can
    /// be long.
    func stored(_ line: RecordLine, acts: [InspectorBlock.Link] = []) -> [InspectorBlock] {
        let all = acts + [
            Self.act(saysCopied ? "Copied" : "Copy JSON", .copy(line.raw)), Self.act(showsRaw ? "Hide raw line" : "Show raw line", .raw),
        ]
        // The inspector lists the last one first.
        return [.rows("Actions", oldestFirst: all.reversed())]
            + (showsRaw ? [.section("Raw line"), .code(WorkspaceRecordText.prettyLines(line).joined(separator: "\n"))] : [])
    }

    /// Says that lines behind what is shown may be missing: with the rail of a gap when Ravine recorded one.
    static func lacking(_ whole: SpanWholeness, _ words: String? = nil) -> [InspectorBlock] {
        guard let badge = SpanWholenessBadge.of(whole), let words = words ?? SpanWholenessBadge.help(for: whole) else { return [] }
        return badge == .gap ? [.standing(.gap, words)] : [.fields([.init(name: badge.text, value: words, tone: .ink2, mono: false)])]
    }

    /// Says that what is told of `lines` together rests on one the record no longer vouches for.
    func broken(_ lines: [RecordLineID]) -> [InspectorBlock] {
        guard scene?.damage.covers(anyOf: lines) == true else { return [] }
        return [.standing(.fact, damaged: true, "Holds lines after the break; not verified")]
    }

    /// What is said while there are no rows: the record's own state first, then `empty`, and what the filter
    /// hides with a way to clear it.
    func blank(_ empty: @autoclosure () -> String?, filtered: String, isFiltered: Bool) -> LensBlank? {
        guard rows.count == 0, let scene else { return nil }
        if let state = LensBlank.of(scene.span, bridge, windowState, computer, on: host) { return state }
        if isFiltered { return LensBlank(filtered, acts: [.init("Clear filter") { [filter] in filter.text = "" }]) }
        return empty().map { LensBlank($0) }
    }
}

// MARK: - Rows

/// Rows in the order they are shown, all of them held.
struct ListPage: RowPage {
    let revision: RowRevision
    private let ids: [RowID]
    private let contents: [RowContent]
    private let places: [RowID: Int]

    init(generation: Int = 0, _ rows: [(id: RowID, row: RowContent)] = []) {
        revision = RowRevision(generation: generation, end: rows.count)
        ids = rows.map(\.id)
        contents = rows.map(\.row)
        places = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var count: Int { ids.count }
    func row(at index: Int) -> RowContent { contents[index] }
    func id(at index: Int) -> RowID { ids[index] }
    func index(of id: RowID) -> Int? { places[id] }
    func holds(_ rows: [(id: RowID, row: RowContent)]) -> Bool { ids == rows.map(\.id) && contents == rows.map(\.row) }
}

/// Makes the rows of a lens again when `Key`, what they are read from, changed. Rows that came out the same
/// are the same snapshot, so the table does not load them again.
@MainActor
final class ListPages<Key: Equatable> {
    private var last: (key: Key, page: ListPage)?

    func page(for key: Key, _ rows: () -> [(id: RowID, row: RowContent)]) -> ListPage {
        if let last, last.key == key { return last.page }
        let made = rows()
        let page = last.flatMap { $0.page.holds(made) ? $0.page : nil }
            ?? ListPage(generation: (last?.page.revision.generation ?? 0) + 1, made)
        last = (key, page)
        return page
    }
}
