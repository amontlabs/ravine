import RavineClient

/// The number of one read asked of the engine. Numbers are given in order and never twice, not
/// even after a wipe, a drop or a new connection, so an answer is tied to the one read that
/// asked for it.
struct ReadNumber: Hashable, Sendable, Comparable {
    let value: UInt64

    static func < (a: ReadNumber, b: ReadNumber) -> Bool { a.value < b.value }
}

/// What asking for a read does.
enum ReadAsk: Equatable, Sendable {
    /// Read `number` now; `full` asks for the whole of a record.
    case start(ReadNumber, full: Bool)
    /// A read is under way: wait for `number`, which starts once it answered.
    case wait(ReadNumber)

    /// The read whose end answers this ask.
    var number: ReadNumber {
        switch self {
        case .start(let n, _), .wait(let n): n
        }
    }
}

/// What a read's answer that was kept leads to.
enum ReadSettled: Equatable, Sendable {
    /// Nothing more is under way.
    case done
    /// Read `number` now, as the next one asked.
    case startNext(ReadNumber, full: Bool)
}

/// Where one read of the engine stands: what the last read answered, and which read is under
/// way. A value once read is kept while it is read again and when a later read fails, so a
/// refresh never blanks what is shown. A read the engine cannot do yet shows as unsupported,
/// never as empty data.
///
/// At most one read of an entry is under way at a time; one asked meanwhile waits as the next,
/// and every ask made while that next waits joins it. Only the answer of the read under way is
/// kept (`OneLiveReadPerKey`, `NoOlderAnswerKept`), so an older answer never replaces a newer.
public struct LoadState<Value: Sendable & Equatable>: Equatable, Sendable {
    /// What the last read kept said.
    public enum Answer: Equatable, Sendable {
        case value(Value)
        /// The last read failed; `kept` is the value read before it, if any.
        case failed(RavineError, kept: Value?)
        /// The engine answered `not_supported_in_mvp`: the text says so to the person.
        case unsupported(reason: String)
    }

    /// The read under way, and the one asked to follow it.
    enum Reading: Equatable, Sendable {
        case one(ReadNumber)
        /// `next` starts once the first answered. `full` is whether any ask it holds asked for
        /// the whole of a record.
        case oneThenAgain(ReadNumber, next: ReadNumber, full: Bool)

        /// The read whose answer is kept.
        var current: ReadNumber {
            switch self {
            case .one(let n), .oneThenAgain(let n, _, _): n
            }
        }
    }

    public private(set) var answer: Answer?
    private(set) var reading: Reading?

    public init() {}

    /// An entry that holds `value` and reads nothing.
    public init(value: Value) {
        answer = .value(value)
    }

    /// An entry that holds `answer` and reads nothing.
    public init(answer: Answer) {
        self.answer = answer
    }

    public static var idle: LoadState { LoadState() }

    public var isLoading: Bool { reading != nil }

    /// The last value read, if any: kept when a later read failed.
    public var value: Value? {
        switch answer {
        case .value(let v): v
        case .failed(_, let kept): kept
        case .unsupported, nil: nil
        }
    }

    /// Why the last read failed, if it did.
    public var error: RavineError? {
        if case .failed(let e, _) = answer { return e }
        return nil
    }

    /// Set when the engine answered `not_supported_in_mvp`.
    public var unsupportedReason: String? {
        if case .unsupported(let reason) = answer { return reason }
        return nil
    }

    /// A read is asked. `number` gives a new read number, and is called only when one is needed.
    mutating func ask(full: Bool, number: () -> ReadNumber) -> ReadAsk {
        switch reading {
        case nil:
            let n = number()
            reading = .one(n)
            return .start(n, full: full)
        case .one(let n):
            let m = number()
            reading = .oneThenAgain(n, next: m, full: full)
            return .wait(m)
        case .oneThenAgain(let n, let m, let f):
            // A whole read asked once stays asked, whatever is asked after it.
            reading = .oneThenAgain(n, next: m, full: f || full)
            return .wait(m)
        }
    }

    /// Read `number` answered `result`. Kept only when `number` is the read under way; nil when
    /// the answer is dropped and nothing changed.
    mutating func settle(_ number: ReadNumber, _ result: Result<Value, RavineError>) -> ReadSettled? {
        guard let reading, reading.current == number else { return nil }
        switch result {
        case .success(let v):
            answer = .value(v)
        case .failure(let e) where e.code == .notSupportedInMvp:
            answer = .unsupported(reason: e.userMessage)
        case .failure(let e):
            answer = .failed(e, kept: value)
        }
        switch reading {
        case .one:
            self.reading = nil
            return .done
        case .oneThenAgain(_, let m, let f):
            self.reading = .one(m)
            return .startNext(m, full: f)
        }
    }

    /// Every read under way or asked is dropped: their answers are not kept. Returns their
    /// numbers, so whoever waits on them is told. What was read stays.
    mutating func abandon() -> [ReadNumber] {
        defer { reading = nil }
        switch reading {
        case nil: return []
        case .one(let n): return [n]
        case .oneThenAgain(let n, let m, _): return [n, m]
        }
    }
}

/// Which receipt a cached detail is.
public enum ReceiptKey: Hashable, Sendable {
    case receipt(UInt64)
    case between(computer: UInt64, from: UInt64, to: UInt64)
}

/// Which diff a cached list of changes is.
public struct DiffKey: Hashable, Sendable {
    public let computer: UInt64
    public let from: UInt64
    public let to: UInt64

    public init(computer: UInt64, from: UInt64, to: UInt64) {
        self.computer = computer
        self.from = from
        self.to = to
    }
}
