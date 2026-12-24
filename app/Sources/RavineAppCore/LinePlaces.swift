import Foundation
import RavineClient
import Synchronization

/// What the lines read of one computer's record say of where others belong, kept for the library, which
/// places them as the engine does (`engine/src/appcore/line_places.zig`). The lines of a computer's sources
/// come to its record by another road than the line of the checkpoint that holds them, so where a line
/// stands says nothing of it: it names the checkpoint it came after.
struct LinePlaces: Sendable {
    /// Which lines a stretch keeps where their places in the record do not say it.
    struct Kept: Sendable {
        /// The places its lines may name, and the first line from which they are kept.
        let places: [LinePlace: UInt64]
        /// The lines kept from outside the stretch's bounds, and those within them that are not.
        let with: Set<UInt64>
        let without: Set<UInt64>

        /// Whether the stretch keeps `line`, which stands within its bounds or not.
        func holds(_ line: RecordLine, isWithin: Bool) -> Bool {
            if line.isMomentMark { return false }
            if let place = line.reading.place { return places[place].map { line.seq >= $0 } ?? false }
            return with.contains(line.seq) || (isWithin && !without.contains(line.seq))
        }

        /// As an answer writes it: a place by its position among those asked with.
        struct Answer: Decodable {
            let places: [[UInt64]]
            let with: Set<UInt64>
            let without: Set<UInt64>

            func kept(_ asked: [LinePlace]) -> Kept {
                Kept(places: Dictionary(uniqueKeysWithValues: places.map { (asked[Int($0[0])], $0[1]) }), with: with, without: without)
            }
        }
    }

    /// What the lines say of the computer's files.
    struct Files: Sendable {
        /// The checkpoint the computer's disk was last at, taken or gone back to, and the line that says so.
        var at: (checkpoint: UInt64, seq: UInt64)?
        /// The lines since the last checkpoint taken, among those after the line of `at`.
        var since: Kept?
        /// The lines that say changes of files are missing.
        var gaps: Set<UInt64> = []
        /// The counts whose lines, when missing, hide no file.
        var otherCounts: Set<UInt64> = []
    }

    /// What the library is asked with: the lines that tell and the places named, as the members of a JSON
    /// object, and those places in their order.
    struct Asked: Sendable {
        let members: String
        let places: [LinePlace]
    }

    /// A line that tells where others belong, or that lines are missing.
    private struct Telling: Sendable {
        let seq: UInt64
        let raw: String
        let isFact: Bool
        let isGap: Bool
    }

    /// What was asked and answered of the lines, until another says more.
    private final class Known: Sendable {
        let asked = Mutex<Asked?>(nil)
        let files = Mutex<Files?>(nil)
    }

    /// Oldest first, those let go of since too.
    private var telling: [Telling] = []
    /// The places the lines read name, and the first and last line of each.
    private var spans: [LinePlace: ClosedRange<UInt64>] = [:]
    private var known = Known()

    init() {}

    init(_ lines: [RecordLine]) {
        for line in lines { take(line) }
    }

    mutating func take(_ line: RecordLine) {
        if line.reading.tells {
            telling.append(Telling(seq: line.seq, raw: line.raw, isFact: line.is == .fact, isGap: line.kind == .gap || line.kind == .diskGap))
            changed()
        }
        guard let place = line.reading.place else { return }
        if let span = spans[place] {
            spans[place] = min(span.lowerBound, line.seq)...max(span.upperBound, line.seq)
        } else {
            spans[place] = line.seq...line.seq
            changed()
        }
    }

    /// Lets go of the gaps whose lines the log let go of, up to `seq`: they say nothing of where another
    /// line belongs, and a computer can make any number of them.
    mutating func forgetGaps(through seq: UInt64) {
        telling.removeAll { $0.isGap && $0.seq <= seq }
        changed()
    }

    /// A copy of the log keeps what is known of its own lines.
    private mutating func changed() {
        guard isKnownUniquelyReferenced(&known) else { known = Known(); return }
        known.asked.withLock { $0 = nil }
        known.files.withLock { $0 = nil }
    }

    /// The line from which on every fact that tells is one `log` holds: a report goes before facts older than
    /// it do.
    func heldFrom(in log: RecordLog) -> UInt64 {
        telling.last { $0.isFact && !log.holds(seq: $0.seq) }.map { $0.seq + 1 } ?? 0
    }

    func span(of place: LinePlace) -> ClosedRange<UInt64>? { spans[place] }

    var asked: Asked {
        known.asked.withLock { asked in
            if let asked { return asked }
            let places = Array(spans.keys)
            let new = Asked(
                members: "\"lines\":[\(telling.map(\.raw).joined(separator: ","))],\"places\":[\(places.map(\.json).joined(separator: ","))]",
                places: places)
            asked = new
            return new
        }
    }

    var files: Files {
        struct Answer: Decodable {
            struct At: Decodable { let checkpoint, seq: UInt64 }
            let at: At?
            let since: Kept.Answer?
            let gaps, otherCounts: Set<UInt64>
        }
        return known.files.withLock { files in
            if let files { return files }
            let asked = asked
            let answer = try? askLinePlaces(Answer.self, request: Data("{\(asked.members)}".utf8))
            let new = answer.map {
                Files(
                    at: $0.at.map { ($0.checkpoint, $0.seq) }, since: $0.since?.kept(asked.places), gaps: $0.gaps, otherCounts: $0.otherCounts)
            } ?? Files()
            files = new
            return new
        }
    }

    private static let diskSource = JSONValue.object(["outside": .string("disk_tap")])
    /// The sources that report no file.
    private static let otherSources: [JSONValue] = [
        .object(["outside": .string("boundary")]), .object(["inside": .string("kernel_ring")]), .object(["inside": .string("cli_report")]),
    ]

    /// Whether what a gap with `fields` lacks may be a change of a file: it may unless it is of a source
    /// that reports none, by the source it names or by its count.
    func mayHideFiles(_ fields: [String: JSONValue]) -> Bool {
        if let source = fields["source"] {
            if source == Self.diskSource { return true }
            if Self.otherSources.contains(source) { return false }
        }
        guard case .object(let count)? = fields["count"], let id = count["id"]?.uint64Value else { return true }
        return !files.otherCounts.contains(id)
    }
}
