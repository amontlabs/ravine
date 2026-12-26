import Foundation
import RavineAppCore
import RavineClient

/// The aperture the left cap shows: live from the presenter's stratum counts, or over a receipt.
@MainActor
enum SpineAperture {
    static func model(
        bridge: PresenterBridge,
        computer: ComputerRow,
        scope: ComputerScope,
        host: HostID? = nil,
        nowNs: Int64 = GrainBenchClock.nowNs(),
        wholenessText: String? = nil
    ) -> ApertureModel {
        _ = FleetFollow.clock.tick
        switch scope {
        case .live:
            let profile = (try? bridge.stratumCounts(computer: computer.id, nowNs: nowNs, on: host)) ?? .empty
            return ApertureModel(
                computer: computer,
                profile: profile,
                waiting: bridge.waitingByComputer(on: host)[computer.id, default: 0],
                connected: bridge.connectionState(on: host).isConnected)
        case .receipt(let span):
            let scopeWire = PresenterView.Scope(span)
            let slots: ReceiptApertureSlots
            let suffix: String
            if let computed = try? bridge.receiptAperture(computer: computer.id, scope: scopeWire, on: host) {
                slots = computed
                if let wholenessText {
                    suffix = wholenessText
                } else if computed.hasGap {
                    suffix = " · \(SpanWholenessBadge.gap.text)"
                } else if (try? bridge.feedMeta(computer: computer.id, on: host).mayLackLines) == true {
                    suffix = " · \(SpanWholenessBadge.partial.text)"
                } else {
                    suffix = ""
                }
            } else {
                slots = .empty
                suffix = wholenessText ?? " · \(SpanWholenessBadge.partial.text)"
            }
            return ApertureModel(computer: computer, receipt: slots, spanText: span.spanText + suffix)
        }
    }
}

extension SpineAperture {
    /// ` · partial` or ` · gap` after the ends of a receipt whose counts may be short: a count of none is
    /// then no word that nothing happened.
    static func wholenessText(of whole: SpanWholeness, isResolved: Bool = true) -> String {
        guard isResolved else { return " · \(SpanWholenessBadge.partial.text)" }
        return SpanWholenessBadge.of(whole).map { " · \($0.text)" } ?? ""
    }

    static func wholenessText(of span: WorkspaceSpan) -> String {
        guard span.isRead, span.window.isResolved else { return " · \(SpanWholenessBadge.partial.text)" }
        return SpanWholenessBadge.of(SpanWholeness(span)).map { " · \($0.text)" } ?? ""
    }
}

/// Where a line of the record falls on the spine: its moment, and the stratum it is drawn in.
enum SpineBench {
    /// Finds the timestamp of `seq` in `lines` (sorted oldest-first by `seq`) via binary search,
    /// anchoring to the nearest readable neighbor when `seq` itself is unreadable or evicted.
    nonisolated static func timeNs(forSeq seq: UInt64, in lines: [RecordLine]) -> Int64? {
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

    /// Finds the timestamp of `seq` in `computer`'s record through `bridge`, falling back to the
    /// nearest readable held line or `feedMeta.firstNs` when `seq` itself is unreadable or evicted.
    @MainActor
    static func timeNs(
        forSeq seq: UInt64,
        computer: UInt64,
        in bridge: PresenterBridge,
        on host: HostID? = nil
    ) -> Int64? {
        if let inspected = try? bridge.recordLine(computer: computer, seq: seq, on: host),
           case .line(let line) = inspected.row.entry
        {
            return line.timeNs
        }
        let meta = try? bridge.feedMeta(computer: computer, on: host)
        if let meta, meta.lines > 0,
           let page = try? bridge.recordRows(
               PresenterRecordWindow(computer: computer, count: UInt32(min(meta.lines, 10_000))),
               on: host)
        {
            let lines = page.rows.reversed().compactMap { row -> RecordLine? in
                if case .line(let line) = row.entry { return line }
                return nil
            }
            if let found = timeNs(forSeq: seq, in: lines) { return found }
        }
        return meta?.firstNs
    }

    /// Parses an RFC 3339 / ISO 8601 timestamp string into nanoseconds since 1970.
    nonisolated static func timeNs(iso8601 text: String) -> Int64? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return TimelineTime.ns(date) }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text).map(TimelineTime.ns)
    }

    /// The line of `lines` that says `checkpoint` was taken, and not gone back to.
    nonisolated static func taken(_ checkpoint: UInt64, in lines: [RecordLine]) -> RecordLine? {
        lines.first {
            $0.is == .fact && $0.kind == .event(.computerCheckpoint)
                && $0.taken != false && $0.fields["checkpoint"]?.uint64Value == checkpoint
        }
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
