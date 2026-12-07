import RavineAppCore
import RavineClient

/// The copies of the receipt strip: idle, copying one receipt in one format, or showing that it
/// copied one. Each copy has its own round, so an export that ends after the strip moved to
/// another receipt, or after a newer copy started, writes nothing to the clipboard. The format
/// says which control shows "Copied": the Copy button for Markdown, the Export menu for JSONL.
struct ReceiptCopy: Equatable {
    enum Phase: Equatable {
        case idle
        case copying(ReceiptKey, format: ExportFormat, round: UInt64)
        case copied(ReceiptKey, format: ExportFormat, round: UInt64)
    }

    private(set) var phase: Phase = .idle
    private var lastRound: UInt64 = 0

    /// Whether any copy is under way.
    var isCopying: Bool {
        if case .copying = phase { return true }
        return false
    }

    func isCopying(_ format: ExportFormat) -> Bool {
        if case .copying(_, let copying, _) = phase { return copying == format }
        return false
    }

    func showsCopied(_ format: ExportFormat) -> Bool {
        if case .copied(_, let copied, _) = phase { return copied == format }
        return false
    }

    /// Starts a copy of `key` in `format`, unless one is under way. Returns its round.
    mutating func begin(_ key: ReceiptKey, format: ExportFormat) -> UInt64? {
        guard !isCopying else { return nil }
        lastRound += 1
        phase = .copying(key, format: format, round: lastRound)
        return lastRound
    }

    /// The strip moved to another receipt or went away: a copy under way is forgotten.
    mutating func reset() {
        phase = .idle
    }

    /// The export of copy `round` of `key` ended with `text`, nil when it failed. The text goes
    /// to `write` only while that copy is still the one under way and its task was not
    /// cancelled. True when it was written.
    @discardableResult
    mutating func deliver(
        _ text: String?, key: ReceiptKey, round: UInt64, cancelled: Bool, write: (String) -> Void
    ) -> Bool {
        guard !cancelled, case .copying(key, let format, round) = phase else { return false }
        guard let text else {
            phase = .idle
            return false
        }
        write(text)
        phase = .copied(key, format: format, round: round)
        return true
    }

    /// The "Copied" mark of copy `round` has shown long enough.
    mutating func settle(round: UInt64) {
        if case .copied(_, _, let shown) = phase, shown == round { phase = .idle }
    }
}

/// The receipt strip's export to a file: idle, a file being chosen in the save panel, or the
/// engine writing it. One at a time, so a second export cannot start while the first is under
/// way. Each has its own round: the strip moving to another receipt or another history resets
/// it, and the old round then neither starts a write nor ends the new one.
struct ReceiptExport: Equatable {
    enum Phase: Equatable {
        case idle
        case choosing(ReceiptKey, round: UInt64)
        case exporting(ReceiptKey, round: UInt64)
    }

    private(set) var phase: Phase = .idle
    private var lastRound: UInt64 = 0

    /// Whether an export is being chosen or written: the Export controls show it and start none.
    var isBusy: Bool { phase != .idle }

    var isExporting: Bool {
        if case .exporting = phase { return true }
        return false
    }

    /// Opens the save panel for `key`, unless an export is under way. Returns its round.
    mutating func choose(_ key: ReceiptKey) -> UInt64? {
        guard !isBusy else { return nil }
        lastRound += 1
        phase = .choosing(key, round: lastRound)
        return lastRound
    }

    /// The save panel of `round` closed without a file.
    mutating func dismiss(round: UInt64) {
        if case .choosing(_, round) = phase { phase = .idle }
    }

    /// A file was chosen for `round` of `key`: true when that export is still the one under way,
    /// and the write may start.
    mutating func begin(_ key: ReceiptKey, round: UInt64) -> Bool {
        guard phase == .choosing(key, round: round) else { return false }
        phase = .exporting(key, round: round)
        return true
    }

    /// The write of `round` of `key` ended. True when it was still the one under way.
    @discardableResult
    mutating func finish(_ key: ReceiptKey, round: UInt64) -> Bool {
        guard phase == .exporting(key, round: round) else { return false }
        phase = .idle
        return true
    }

    /// The strip moved to another receipt, another history, or went away.
    mutating func reset() {
        phase = .idle
    }
}

// MARK: - Totals over a span

/// Whether a total over a span holds every line of it. A span with a gap, lines before the ones
/// the app holds, lines the app cannot read, or facts the receipt read left out may lack lines,
/// and a total over it is only a lower bound: written `≥3`, never `3`. A zero stays a plain zero.
///
/// The text the receipt strip copies and exports is the engine's own bytes, written whole by the
/// engine with its gaps; the app never rewrites a count in it. This is for the counts the app
/// itself adds up from the lines it holds.
struct SpanWholeness: Equatable {
    var gapCount: Int = 0
    var isCut: Bool = false
    var unreadableCount: Int = 0
    var receiptLeftOut: Int?

    init(gapCount: Int = 0, isCut: Bool = false, unreadableCount: Int = 0, receiptLeftOut: Int? = nil) {
        self.gapCount = gapCount
        self.isCut = isCut
        self.unreadableCount = unreadableCount
        self.receiptLeftOut = receiptLeftOut
    }

    init(_ span: WorkspaceSpan) {
        self.init(
            gapCount: span.gapCount, isCut: span.isCut, unreadableCount: span.unreadable.count,
            receiptLeftOut: span.receiptLeftOut)
    }

    /// The span may hold lines its totals do not count.
    var mayLackLines: Bool { gapCount > 0 || isCut || unreadableCount > 0 || receiptLeftOut != nil }

    /// `≥` before a total that may be short, else nothing.
    func prefix(_ isZero: Bool) -> String { mayLackLines && !isZero ? "≥" : "" }

    /// `12`, or `≥12` when the span may lack lines.
    func count(_ n: Int) -> String { prefix(n == 0) + "\(n)" }

    /// `1.2 KB`, or `≥1.2 KB` when the span may lack lines.
    func bytes(_ n: UInt64) -> String { prefix(n == 0) + ByteText.of(n) }

    /// `3 calls`, `1 call`, or `≥3 calls` when the span may lack lines.
    func count(_ n: Int, one: String, many: String) -> String { "\(count(n)) \(n == 1 ? one : many)" }
}

/// Byte sizes as the lenses write them, in steps of 1000 as Finder counts: `0 B`, `420 B`,
/// `1.2 KB`, `48 KB`, `3.4 MB`.
enum ByteText {
    static func of(_ n: UInt64) -> String {
        guard n >= 1000 else { return "\(n) B" }
        let units = ["KB", "MB", "GB", "TB", "PB", "EB"]
        var value = Double(n) / 1000
        var unit = 0
        while value >= 999.95, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        let digits = value < 99.95 ? String(format: "%.1f", value) : String(format: "%.0f", value)
        let trimmed = digits.hasSuffix(".0") ? String(digits.dropLast(2)) : digits
        return "\(trimmed) \(units[unit])"
    }

    /// The change from `before` to `after`: `+1.2 KB`, `−420 B`, or `0 B` when it is none.
    static func delta(from before: UInt64, to after: UInt64) -> String {
        if after == before { return "0 B" }
        return after > before ? "+" + of(after - before) : "−" + of(before - after)
    }
}
