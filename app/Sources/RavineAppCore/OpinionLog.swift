import RavineClient
import Synchronization

/// What the app holds of the matcher's opinions of one computer's lines: the verdict on each line
/// the opinions name, and how far their file was read. The file grows as the record does, and is
/// read on from here, never again from its start.
public struct OpinionLog: Equatable, Sendable {
    /// The verdicts held of one source at least, once it has more: as many as the app holds lines of
    /// a record.
    public static let capacity = RecordLog.capacity

    /// A line of one source, in the order its lines were numbered.
    private struct Place: Hashable, Comparable {
        let count: UInt64
        let number: UInt64

        static func < (a: Place, b: Place) -> Bool { (a.count, a.number) < (b.count, b.number) }
    }

    private var verdicts: [String: [Place: MatcherOpinion.Verdict]] = [:]
    /// The lines of the file up to where it was read, those the app cannot read among them.
    public private(set) var lines: UInt64
    /// The last line read, as stored. The file still ends where it was read, or goes on from there,
    /// only while that line is in its place: what the helper could not write whole is taken off.
    private(set) var last: String?
    /// Another number for each content, so that two logs are compared without their verdicts.
    private var version: UInt64 = 0
    private static let versions = Atomic<UInt64>(0)

    /// Opinions to be read from the line after `lines`.
    init(after lines: UInt64 = 0) {
        self.lines = lines
    }

    public static func == (a: OpinionLog, b: OpinionLog) -> Bool {
        a.lines == b.lines && a.version == b.version
    }

    /// Whether the matcher gives lines like `line` an opinion: changes on the disk, connections, and
    /// what the kernel in the computer reports.
    static func mayBeAbout(_ line: RecordLine) -> Bool {
        guard line.fields["count"] != nil else { return false }
        return switch (line.source, line.is) {
        case (.outside("disk_tap"), .fact): line.kind == .fileChange
        // One refused, and the end of one, are held against no report.
        case (.outside("boundary"), .fact): line.kind == .hostReached && !["refused", "closed"].contains(line.fields["way"]?.stringValue)
        case (.inside("kernel_ring"), .report): true
        default: false
        }
    }

    /// The matcher's verdict on `line`, a line of the computer whose opinions these are.
    public func about(_ line: RecordLine) -> MatcherOpinion.Verdict? {
        let source: String
        switch line.source {
        case .outside(let name), .inside(let name): source = name
        case .engineEvent: return nil
        }
        guard case .object(let count)? = line.fields["count"], let id = count["id"]?.uint64Value, let n = count["n"]?.uint64Value
        else { return nil }
        return verdicts[source]?[Place(count: id, number: n)]
    }

    /// Adds the lines that follow those read. A later opinion of a line replaces the one before.
    mutating func append(_ new: ArraySlice<OpinionPage.Line>) {
        guard let end = new.last else { return }
        for line in new {
            guard case .line(let source, let count, let number)? = line.opinion?.target, let verdict = line.opinion?.verdict else { continue }
            verdicts[source, default: [:]][Place(count: count, number: number)] = verdict
            // The oldest go once twice as many are held as are kept, so that each is sorted few times.
            if verdicts[source]!.count >= 2 * Self.capacity { keepNewest(of: source) }
        }
        lines += UInt64(new.count)
        last = end.text
        version = Self.versions.add(1, ordering: .relaxed).newValue
    }

    private mutating func keepNewest(of source: String) {
        guard let held = verdicts[source] else { return }
        let oldestKept = held.keys.sorted()[held.count - Self.capacity]
        verdicts[source] = held.filter { $0.key >= oldestKept }
    }
}

/// One reading of a computer's opinions, from what the app holds of them to the end of their file,
/// some lines at a time so that other reads go in between. A file read for the first time is read
/// from near its end: the app holds the record's newest lines alone.
struct OpinionReading: Sendable {
    /// The lines of one ask.
    let pageLines: UInt32
    /// About how many lines before the file's end a first reading starts.
    let firstLines: UInt64
    /// How near the end is found.
    let endWithin: UInt64
    /// A file that is another one each time it is looked at is let go of after so many times.
    static let startsMax = 4

    struct Ask: Equatable, Sendable {
        let afterLine: UInt64?
        let limit: UInt32
    }

    private enum Step: Sendable {
        /// The file has a line after line `has`, and none after line `lacks`, when that was seen.
        case findEnd(has: UInt64, lacks: UInt64?)
        case read
        case ended
    }

    private var step: Step
    private var starts = 1
    private(set) var log: OpinionLog

    init(from held: OpinionLog?, pageLines: UInt32 = 4_096, firstLines: UInt64 = 32_768, endWithin: UInt64 = 1_024) {
        (self.pageLines, self.firstLines, self.endWithin) = (pageLines, firstLines, endWithin)
        log = held ?? OpinionLog()
        step = log.last == nil ? .findEnd(has: 0, lacks: nil) : .read
    }

    /// What to ask next; nil once the file was read to its end.
    var ask: Ask? {
        switch step {
        case .findEnd: Ask(afterLine: probed, limit: 1)
        // The last line held comes first in the answer, which shows that the file is still the same.
        case .read: Ask(afterLine: after(log.last == nil ? log.lines : log.lines - 1), limit: pageLines)
        case .ended: nil
        }
    }

    private func after(_ line: UInt64) -> UInt64? { line == 0 ? nil : line }

    /// The line to look past for the file's end: twice as far until there is none, then half way
    /// between the two.
    private var probed: UInt64 {
        guard case .findEnd(let has, let lacks) = step else { return 0 }
        guard let lacks else { return max(has * 2, firstLines) }
        return has + (lacks - has) / 2
    }

    /// Takes the answer to `ask`.
    mutating func take(_ page: OpinionPage) {
        switch step {
        case .ended: break
        case .findEnd(var has, var lacks):
            if page.lines.isEmpty { lacks = probed } else { has = probed }
            guard let end = lacks, has == 0 || end - has <= endWithin else {
                step = .findEnd(has: has, lacks: lacks)
                return
            }
            log = OpinionLog(after: has > firstLines ? has - firstLines : 0)
            step = .read
        case .read:
            var new = page.lines[...]
            if let last = log.last {
                // The engine numbers an empty line and leaves it out, so lines before it can come first.
                guard let at = page.lines.firstIndex(where: { RecordLog.sameBytes($0.text, last) }) else { return startOver() }
                new = page.lines[(at + 1)...]
            }
            log.append(new)
            step = page.lines.count < Int(pageLines) || new.isEmpty ? .ended : .read
        }
    }

    /// The file no longer holds the line read last: the end of it was taken off, and others may have
    /// been written since. What was read of it says nothing now.
    private mutating func startOver() {
        log = OpinionLog()
        step = starts == Self.startsMax ? .ended : .findEnd(has: 0, lacks: nil)
        starts += 1
    }
}
