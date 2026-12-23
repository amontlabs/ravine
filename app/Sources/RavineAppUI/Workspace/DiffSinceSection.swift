import RavineAppCore
import RavineClient
import SwiftUI

/// The files the record says changed since the computer's disk was last at a checkpoint. The engine
/// diffs checkpoints alone and reads no disk that is still being written, so this list is the record's:
/// a file changed and changed back is on it.
struct DiffSince {
    let checkpoint: UInt64
    /// One line for each path, the newest, newest first.
    let files: [RecordLine]
    let whole: SpanWholeness

    init?(log: RecordLog, forkedAt: UInt64?, isStale: Bool) {
        guard let since = log.sinceCheckpoint(forkedAt: forkedAt) else { return nil }
        checkpoint = since.checkpoint
        var seen: Set<FilePath> = []
        files = since.fileChanges.reversed().filter { line in
            line.fields["path"]?.stringValue.map { seen.insert(FilePath($0)).inserted } ?? true
        }
        whole = SpanWholeness(
            gapCount: since.fileGapCount, isCut: since.isCut, unreadableCount: since.unreadableCount, isStale: isStale)
    }

    func shown(_ query: String) -> [RecordLine] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return files }
        return files.filter { RecordPhrase.finds(q, inName: $0.fields["path"]?.stringValue ?? "") }
    }

    /// What stands in place of the files when none is shown.
    func emptyText(filtered: Bool) -> String {
        if filtered, !files.isEmpty { return LensEmptyText.diff(filtered: true) }
        return "No file change recorded since #\(checkpoint)" + (whole.mayLackLines ? ", but lines may be missing." : ".")
    }
}

/// `DiffSince` above the diff of the last two checkpoints. A row opens its line in the Record.
struct DiffSinceSection: View {
    let store: RavineStore
    let computerId: UInt64
    let query: String
    let onJumpToLine: (@MainActor (RecordLineID) -> Void)?

    private struct Key: Equatable {
        let version: UInt64
        let history: String?
        let forkedAt: UInt64?
        let isStale: Bool
    }

    @State private var cache = LastValueCache<Key, DiffSince?>()
    @Environment(\.palette) private var palette

    /// The rows shown before the list scrolls, so that the diff under it stays in view.
    private static let rowsShown = 8

    private var since: DiffSince? {
        guard let state = store.recordsByComputer[computerId], let log = state.value else { return nil }
        let key = Key(
            version: store.recordVersion(of: computerId), history: store.projection?.history,
            forkedAt: store.projection?.computer(computerId)?.parentCheckpoint, isStale: state.error != nil)
        return cache.value(for: key) { DiffSince(log: log, forkedAt: key.forkedAt, isStale: key.isStale) }
    }

    var body: some View {
        if let since {
            let rows = since.shown(query)
            let pin = store.feed(computerId).verifyFailure
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(verbatim: "Since #\(since.checkpoint), from the record")
                        .font(.ravine(.small, weight: .medium))
                        .foregroundStyle(palette.ink2)
                        .accessibilityAddTraits(.isHeader)
                    SpanWholenessChip(whole: since.whole)
                    Spacer(minLength: 8)
                    Text(verbatim: since.whole.prefix(since.files.isEmpty) + (since.files.count == 1 ? "1 file" : "\(WorkbenchFormat.number(since.files.count)) files"))
                        .font(.ravineMono(.small))
                        .foregroundStyle(palette.ink3)
                }
                .padding(.leading, 14)
                .padding(.trailing, 24)
                .frame(height: Metrics.lensHeaderHeight)
                .background(palette.e1)
                Hairline()
                if rows.isEmpty {
                    Text(since.emptyText(filtered: !query.isEmpty))
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, WorkspaceMetrics.gutter)
                        .frame(height: DesignTokens.Layout.rowHeight)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows, id: \.lineID) { line in
                                DiffSinceRow(
                                    line: line, tampered: LensVerifyMark.isTampered(line, computer: computerId, pin: pin)
                                ) { onJumpToLine?(line.lineID) }
                            }
                        }
                    }
                    .frame(height: CGFloat(min(rows.count, Self.rowsShown)) * DesignTokens.Layout.rowHeight)
                }
                Hairline()
            }
        }
    }
}

private struct DiffSinceRow: View {
    let line: RecordLine
    let tampered: Bool
    let onOpen: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        let text = WorkspaceRecordText.summary(line)
        Button(action: onOpen) {
            HStack(spacing: 8) {
                EpistemicRail(kind: .fact, alert: false, tampered: tampered)
                Text(verbatim: text)
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(verbatim: WorkbenchFormat.moment(ns: line.timeNs))
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink3)
            }
            .padding(.leading, WorkspaceMetrics.gutter)
            .padding(.trailing, 14)
            .frame(height: DesignTokens.Layout.rowHeight)
            .background(hovering ? palette.e2 : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Show in the Record: \(text)")
        .accessibilityLabel(text)
    }
}
