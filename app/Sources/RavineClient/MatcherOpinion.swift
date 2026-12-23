import Foundation

/// One opinion written by the helper's identifier-keyed matcher into `opinions.jsonl`, stored
/// apart from the record (`opinion-stored-apart`, `reports-matched-to-facts`).
///
/// An opinion is never a fact (`never-shown-as-a-fact`): even a matched report remains unverified,
/// and a mismatch marks a report that disagreed with the outside facts Ravine observed.
public struct MatcherOpinion: Equatable, Hashable, Sendable {
    /// The line of the record an opinion is about. Each source numbers its own lines, from one in
    /// each of its counts, so only the three together name one.
    public enum Target: Equatable, Hashable, Sendable {
        case line(source: String, count: UInt64, number: UInt64)
        /// The opinion lacks one of the three, or its number is 0: nothing says which line it is about.
        case none
    }

    public enum Verdict: Equatable, Hashable, Sendable {
        /// Outside fact attributed to a registered run (`{"matched": run}`).
        case factMatched(run: UInt32)
        /// Outside fact could not be attributed (`{"unattributed": reason}`).
        case factUnattributed(reason: String)
        /// Outside fact touched by an unverified process (`"unverified_touched"`).
        case factUnverifiedTouched
        /// Inside report matched an outside fact (`"matched"` — still unverified).
        case reportMatched
        /// Inside report contradicted observed outside facts (`"mismatch"`).
        case reportMismatch
        /// Inside report could not be matched (`{"unverified": reason}`).
        case reportUnverified(reason: String)
        /// Forward-compatible unknown verdict value.
        case other(String)
    }

    public let classifier: String
    public let version: UInt32
    public let process: UInt64
    public let target: Target
    public let verdict: Verdict
    /// The line as stored.
    public let raw: String

    public init(
        classifier: String,
        version: UInt32,
        process: UInt64,
        target: Target,
        verdict: Verdict,
        raw: String
    ) {
        self.classifier = classifier
        self.version = version
        self.process = process
        self.target = target
        self.verdict = verdict
        self.raw = raw
    }

    /// The opinions in the lines `data` holds. A line of no known shape is left out
    /// (`OpinionPage` keeps it in its place).
    public static func decodeLines(_ data: Data) -> [MatcherOpinion] {
        OpinionPage(data).lines.compactMap(\.opinion)
    }

    /// Decodes one JSON line from `opinions.jsonl`. Returns nil if the line does not match a known
    /// opinion shape.
    public static func decodeLine(_ raw: String) -> MatcherOpinion? {
        guard let data = raw.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let classifier = object["classifier"] as? String,
              let version = uint32(object["version"]),
              let process = uint64(object["process"]),
              let opinionRaw = object["opinion"]
        else { return nil }

        let target: Target
        let verdict: Verdict
        if uint32(object["report_index"]) != nil {
            target = named(object["report_source"], object["report_count"], object["report_n"])
            verdict = decodeReportVerdict(opinionRaw)
        } else if uint32(object["fact_index"]) != nil {
            target = named(object["fact_source"], object["fact_count"], object["fact_line"])
            verdict = decodeFactVerdict(opinionRaw)
        } else {
            return nil
        }

        return MatcherOpinion(
            classifier: classifier,
            version: version,
            process: process,
            target: target,
            verdict: verdict,
            raw: raw
        )
    }

    private static func named(_ source: Any?, _ count: Any?, _ number: Any?) -> Target {
        guard let source = source as? String, let count = uint64(count), let number = uint64(number), number > 0 else { return .none }
        return .line(source: source, count: count, number: number)
    }

    private static func decodeFactVerdict(_ value: Any) -> Verdict {
        if let s = value as? String {
            if s == "unverified_touched" { return .factUnverifiedTouched }
            return .other(s)
        }
        if let dict = value as? [String: Any] {
            if let run = uint32(dict["matched"]) {
                return .factMatched(run: run)
            }
            if let why = dict["unattributed"] as? String {
                return .factUnattributed(reason: why)
            }
        }
        return .other(String(describing: value))
    }

    private static func decodeReportVerdict(_ value: Any) -> Verdict {
        if let s = value as? String {
            switch s {
            case "matched": return .reportMatched
            case "mismatch": return .reportMismatch
            default: return .other(s)
            }
        }
        if let dict = value as? [String: Any], let why = dict["unverified"] as? String {
            return .reportUnverified(reason: why)
        }
        return .other(String(describing: value))
    }

    private static func uint32(_ raw: Any?) -> UInt32? {
        guard let v = uint64(raw), v <= UInt64(UInt32.max) else { return nil }
        return UInt32(v)
    }

    private static func uint64(_ raw: Any?) -> UInt64? {
        guard let num = raw as? NSNumber,
              CFGetTypeID(num) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(num),
              num.doubleValue >= 0
        else { return nil }
        return num.uint64Value
    }
}

/// Lines of a computer's opinions, as one read answered them: every line, one this build cannot
/// read in its place, since a reader counts them to read on.
public struct OpinionPage: Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        /// The line as stored, without its newline.
        public let text: String
        /// Nil for a line of no shape this build knows.
        public let opinion: MatcherOpinion?

        public init(_ text: String) {
            self.text = text
            opinion = MatcherOpinion.decodeLine(text)
        }
    }

    public let lines: [Line]

    public init(lines: [Line]) {
        self.lines = lines
    }

    public init(_ data: Data) {
        lines = data.split(separator: UInt8(ascii: "\n")).map { Line(String(decoding: $0, as: UTF8.self)) }
    }
}
