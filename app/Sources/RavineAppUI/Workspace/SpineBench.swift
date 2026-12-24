import Foundation
import RavineAppCore
import RavineClient

/// The aperture the left cap shows: live from the computer's feed, or over the receipt's cut.
@MainActor
enum SpineAperture {
    static func model(store: RavineStore, computer: ComputerRow, scope: ComputerScope) -> ApertureModel {
        switch scope {
        case .live:
            return ApertureModel(
                computer: computer, profile: store.feed(computer.id).aperture,
                waiting: store.waitingByComputer[computer.id, default: 0], connected: store.connectionState.isConnected)
        case .receipt(let span):
            let shown = WorkspaceScoping.span(store: store, computer: computer.id, scope: scope)
            let slots: ReceiptApertureSlots
            if case .cut(let cut) = ReceiptCut.of(span: span, computer: computer.id, store: store) {
                slots = ReceiptApertureSlots.compute(
                    segments: cut.segments, computerId: computer.id, toCheckpoint: span.to,
                    log: { store.recordsByComputer[$0]?.value })
            } else {
                // Not cut by line, the receipt is the lines the lenses take by their time.
                let log = RecordLog(entries: shown.receiptLines.map(RecordEntry.line) + shown.unreadable.map { .unreadable($0.line) })
                slots = ReceiptApertureSlots.compute(
                    segments: [(ReceiptCut.Segment(computer: computer.id, afterSeq: nil, throughSeq: .max), log)],
                    computerId: computer.id, toCheckpoint: span.to)
            }
            return ApertureModel(computer: computer, receipt: slots, spanText: span.spanText + wholenessText(of: shown))
        }
    }
}

extension SpineAperture {
    /// ` · partial` or ` · gap` after the ends of a receipt whose counts may be short: a count of none is
    /// then no word that nothing happened.
    static func wholenessText(of span: WorkspaceSpan) -> String {
        guard span.isRead, span.window.isResolved else { return " · \(SpanWholenessBadge.partial.text)" }
        return SpanWholenessBadge.of(SpanWholeness(span)).map { " · \($0.text)" } ?? ""
    }
}

/// Where a line of the record falls on the spine: its moment, and the stratum it is drawn in.
enum SpineBench {
    /// Finds the timestamp of `seq` in `log` via binary search, anchoring to the nearest readable neighbor when `seq` itself is unreadable or evicted.
    nonisolated static func timeNs(forSeq seq: UInt64, in log: RecordLog) -> Int64? {
        let lines = log.lines
        guard !lines.isEmpty else { return nil }
        var low = 0
        var high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].seq < seq { low = mid + 1 } else { high = mid }
        }
        if low < lines.count, lines[low].seq == seq { return lines[low].timeNs }
        if low > 0 { return lines[low - 1].timeNs }
        return lines.first?.timeNs
    }

    /// The oldest of `lines` when they are what is left of a longer record and `timeNs` is before them all:
    /// the spine draws what every line read counted, and a click there is on lines that were let go.
    nonisolated static func oldestHeld(after timeNs: Int64, in lines: [RecordLine], isCut: Bool) -> RecordLine? {
        guard isCut, let first = lines.first, timeNs < first.timeNs else { return nil }
        return first
    }

    /// The stratum of a line, as the bench draws it: models, tools, files, hosts, reports.
    nonisolated static func stratum(of line: RecordLine) -> Int? {
        switch EpistemicClassifier.classify(recordLine: line) {
        case .report: return 4
        case .fact:
            switch line.kind {
            case .modelCall: return 0
            case .toolCall: return 1
            case .fileChange: return 2
            case .hostReached: return 3
            default: return nil
            }
        default: return nil
        }
    }
}
