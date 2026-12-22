import Foundation

/// Any JSON value, kept whole: for the fields of a record line this build does not name, so no
/// recorded fact or report is lost on its way to the screen.
public enum JSONValue: Hashable, Sendable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .int(i)
        } else if let u = try? c.decode(UInt64.self) {
            self = .uint(u)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .uint(let u): try c.encode(u)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// The value as JSON text. Written by hand: `JSONEncoder` builds a tree of its own for each
    /// value, and History reads thousands of record lines through this text.
    func json() -> Data {
        var out: [UInt8] = []
        write(to: &out)
        return Data(out)
    }

    private func write(to out: inout [UInt8]) {
        switch self {
        case .null: out += "null".utf8
        case .bool(let b): out += (b ? "true" : "false").utf8
        case .int(let i): out += String(i).utf8
        case .uint(let u): out += String(u).utf8
        case .double(let d): out += "\(d)".utf8
        case .string(let s): Self.write(s, to: &out)
        case .array(let items):
            var separator = UInt8(ascii: "[")
            for item in items {
                out.append(separator)
                item.write(to: &out)
                separator = UInt8(ascii: ",")
            }
            out += (items.isEmpty ? "[]" : "]").utf8
        case .object(let members):
            var separator = UInt8(ascii: "{")
            for (key, value) in members {
                out.append(separator)
                Self.write(key, to: &out)
                out.append(UInt8(ascii: ":"))
                value.write(to: &out)
                separator = UInt8(ascii: ",")
            }
            out += (members.isEmpty ? "{}" : "}").utf8
        }
    }

    private static func write(_ text: String, to out: inout [UInt8]) {
        out.append(0x22)
        for byte in text.utf8 {
            switch byte {
            case 0x22, 0x5C: out += [0x5C, byte]
            case ..<0x20: out += String(format: "\\u%04x", byte).utf8
            default: out.append(byte)
            }
        }
        out.append(0x22)
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var uint64Value: UInt64? {
        switch self {
        case .uint(let u): u
        case .int(let i): i >= 0 ? UInt64(i) : nil
        default: nil
        }
    }

    public var int64Value: Int64? {
        switch self {
        case .int(let i): i
        case .uint(let u): u <= UInt64(Int64.max) ? Int64(u) : nil
        default: nil
        }
    }
}

/// The JSON forms of `libravine_client`'s answers: snake_case keys, `"v"` first.
enum RavineJSON {
    /// Every answer of this build's form carries `"v": 7`, the protocol's version. Record lines
    /// carry the record's own version instead (`RecordLine.formatVersion`), and the JSON text of
    /// an extensions or a panels read, which the engine writes as its own form, carries none.
    static let version = 9

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    private struct VersionMismatch: Error {
        let v: Int
    }

    private struct Versioned<T: Decodable>: Decodable {
        let value: T

        private enum VersionKey: String, CodingKey { case v }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: VersionKey.self)
            let v = try c.decode(Int.self, forKey: .v)
            guard v == RavineJSON.version else { throw VersionMismatch(v: v) }
            value = try T(from: decoder)
        }
    }

    /// The deepest nesting of arrays and objects any answer or record line is read with. The
    /// engine's forms nest a few levels; anything deeper is refused before it is parsed, since
    /// parsing is recursive and a deep enough text would overflow a thread's stack.
    static let maxDepth = 64

    /// Refuses JSON nested deeper than `maxDepth`, in one pass that keeps no stack of its own.
    /// It reads UTF-8 only: a 0 byte anywhere, or a first byte that is not ASCII, is refused,
    /// since `JSONDecoder` would read such bytes as UTF-16 or UTF-32, whose quotes and brackets
    /// this pass does not see.
    static func checkDepth(_ data: Data) throws(RavineError) {
        let failure: RavineError? = data.withUnsafeBytes { raw in
            guard let first = raw.first else { return nil }
            if first >= 0x80 { return .decodingFailed("JSON is not UTF-8") }
            var depth = 0
            var inString = false
            var escaped = false
            for byte in raw {
                if byte == 0 { return .decodingFailed("JSON is not UTF-8") }
                if inString {
                    if escaped {
                        escaped = false
                    } else if byte == UInt8(ascii: "\\") {
                        escaped = true
                    } else if byte == UInt8(ascii: "\"") {
                        inString = false
                    }
                    continue
                }
                switch byte {
                case UInt8(ascii: "\""): inString = true
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                    if depth > maxDepth { return .decodingFailed("JSON nesting too deep") }
                case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
                default: break
                }
            }
            return nil
        }
        if let failure { throw failure }
    }

    /// Decodes an answer after checking its `"v"`. Any failure is `decodingFailed` or
    /// `unsupportedVersion`, never a crash.
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws(RavineError) -> T {
        try checkDepth(data)
        do {
            return try decoder().decode(Versioned<T>.self, from: data).value
        } catch let mismatch as VersionMismatch {
            throw .unsupportedVersion(mismatch.v)
        } catch {
            throw .decodingFailed("\(T.self): \(describe(error))")
        }
    }

    /// Decodes JSON text the engine writes in a form of its own, with no `"v"`: an extensions or
    /// a panels read (`engine/src/loop/server.zig`, `engine/src/loop/panels_read.zig`,
    /// `engine/src/panels/eval.zig`). Any failure is `decodingFailed`, never a crash.
    static func decodeText<T: Decodable>(_ type: T.Type, from data: Data) throws(RavineError) -> T {
        try checkDepth(data)
        do {
            return try decoder().decode(T.self, from: data)
        } catch {
            throw .decodingFailed("\(T.self): \(describe(error))")
        }
    }

    /// `{"v":9,"rows":[...]}`.
    static func rows<Row: Decodable>(_ type: Row.Type, from data: Data) throws(RavineError) -> [Row] {
        try decode(Rows<Row>.self, from: data).rows
    }

    private struct Rows<Row: Decodable>: Decodable {
        let rows: [Row]
    }

    /// Where a decoding failed, without the values it read: the path of keys, each key that is
    /// not a plain name of this build's forms shown as `?`, so no text the engine or a program
    /// inside a computer wrote is repeated.
    static func describe(_ error: any Error) -> String {
        guard let e = error as? DecodingError else { return "not JSON" }
        func path(_ c: DecodingError.Context) -> String {
            c.codingPath.map { key in
                if let i = key.intValue { return String(i) }
                let k = key.stringValue
                let plain = k.count <= 32 && k.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5f }
                return plain ? k : "?"
            }.joined(separator: ".")
        }
        switch e {
        case .typeMismatch(_, let c): return "type mismatch at \(path(c))"
        case .valueNotFound(_, let c): return "missing value at \(path(c))"
        case .keyNotFound(let k, let c): return "missing key \(k.stringValue) at \(path(c))"
        case .dataCorrupted(let c): return "invalid at \(path(c))"
        @unknown default: return "invalid"
        }
    }
}

/// The history a state and its events belong to: 128 bits, written as 32 lowercase hex digits.
public struct HistoryId: Hashable, Sendable, CustomStringConvertible {
    public let hi: UInt64
    public let lo: UInt64

    public init(hi: UInt64, lo: UInt64) {
        self.hi = hi
        self.lo = lo
    }

    /// Reads the 32 hex digits the engine writes; nil for anything else.
    public init?(hex: String) {
        let parsed: (UInt64, UInt64)? = hex.utf8.withContiguousStorageIfAvailable { Self.parseHex($0) }
            ?? Self.parseHex(hex.utf8)
        guard let (hi, lo) = parsed else { return nil }
        self.init(hi: hi, lo: lo)
    }

    @inline(__always)
    private static func parseHex<C: Collection>(_ bytes: C) -> (UInt64, UInt64)? where C.Element == UInt8 {
        guard bytes.count == 32 else { return nil }
        var hi: UInt64 = 0
        var lo: UInt64 = 0
        var idx = 0
        for b in bytes {
            let d: UInt64
            if b >= 0x30 && b <= 0x39 { d = UInt64(b - 0x30) }
            else if b >= 0x61 && b <= 0x66 { d = UInt64(b - 0x57) }
            else { return nil }
            if idx < 16 { hi = (hi << 4) | d } else { lo = (lo << 4) | d }
            idx += 1
        }
        return (hi, lo)
    }

    /// As the engine writes it in `Projection.history`.
    public var hex: String { Self.hex(hi: hi, lo: lo) }

    public static func hex(hi: UInt64, lo: UInt64) -> String {
        String(format: "%016llx%016llx", hi, lo)
    }

    public var description: String { hex }
}
