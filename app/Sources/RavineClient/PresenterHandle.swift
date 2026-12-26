internal import CRavineClient
import Dispatch
import Foundation

// ---------------------------------------------------------------------------------------------
// What the presenter draws and counts, as Swift values
// ---------------------------------------------------------------------------------------------

/// What becomes of the engine of this Mac when a presenter closes (`RavineQuitMode`).
public enum PresenterQuitMode: Hashable, Sendable, CaseIterable {
    /// It goes on.
    case detach
    /// It stops when no computer runs.
    case stopIdle
    /// Every computer stops, and then it does.
    case stopAll

    var raw: Int32 {
        switch self {
        case .detach: Int32(RAVINE_QUIT_DETACH.rawValue)
        case .stopIdle: Int32(RAVINE_QUIT_STOP_IDLE.rawValue)
        case .stopAll: Int32(RAVINE_QUIT_STOP_ALL.rawValue)
        }
    }
}

/// What a window may show, each with a number that moves on when it is another (`RavineTopic`).
public struct PresenterTopics: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    private init(_ topic: RavineTopic) { rawValue = UInt64(topic.rawValue) }

    public static let fleet = PresenterTopics(RAVINE_TOPIC_FLEET)
    public static let projection = PresenterTopics(RAVINE_TOPIC_PROJECTION)
    public static let actions = PresenterTopics(RAVINE_TOPIC_ACTIONS)
    public static let record = PresenterTopics(RAVINE_TOPIC_RECORD)
    public static let history = PresenterTopics(RAVINE_TOPIC_HISTORY)
    public static let aux = PresenterTopics(RAVINE_TOPIC_AUX)
    public static let jobs = PresenterTopics(RAVINE_TOPIC_JOBS)
}

/// How many times each topic moved on, and which did since it was last asked (`RavineVersions`).
public struct PresenterVersions: Equatable, Sendable {
    public var total: UInt64 = 0
    public var dirty: PresenterTopics = []
    public var fleet: UInt64 = 0
    public var projection: UInt64 = 0
    public var actions: UInt64 = 0
    public var record: UInt64 = 0
    public var history: UInt64 = 0
    public var aux: UInt64 = 0
    public var jobs: UInt64 = 0

    public init(
        total: UInt64 = 0, dirty: PresenterTopics = [], fleet: UInt64 = 0, projection: UInt64 = 0,
        actions: UInt64 = 0, record: UInt64 = 0, history: UInt64 = 0, aux: UInt64 = 0, jobs: UInt64 = 0
    ) {
        self.total = total
        self.dirty = dirty
        self.fleet = fleet
        self.projection = projection
        self.actions = actions
        self.record = record
        self.history = history
        self.aux = aux
        self.jobs = jobs
    }

    init(_ c: RavineVersions) {
        total = c.total
        dirty = PresenterTopics(rawValue: c.dirty_mask)
        fleet = c.fleet
        projection = c.projection
        actions = c.actions
        record = c.record
        history = c.history
        aux = c.aux
        jobs = c.jobs
    }
}

/// The bench asked for (`RavineGrainReq`).
public struct PresenterGrainRequest: Equatable, Sendable {
    public var host: UInt32
    public var computer: UInt64
    /// The first moment drawn, and the last.
    public var fromNs: Int64
    public var toNs: Int64
    /// The receipt drawn: from this checkpoint, 0 for the one before, to the other; both 0 for the record.
    public var fromCheckpoint: UInt64
    public var toCheckpoint: UInt64
    /// The last column holds what came after `toNs` too.
    public var keepsLater: Bool

    public init(
        host: UInt32 = 0, computer: UInt64, fromNs: Int64, toNs: Int64, fromCheckpoint: UInt64 = 0,
        toCheckpoint: UInt64 = 0, keepsLater: Bool = false
    ) {
        self.host = host
        self.computer = computer
        self.fromNs = fromNs
        self.toNs = toNs
        self.fromCheckpoint = fromCheckpoint
        self.toCheckpoint = toCheckpoint
        self.keepsLater = keepsLater
    }
}

/// One column of a bench (`RavineGrainCol`).
public struct PresenterGrainColumn: Equatable, Sendable {
    /// Of models, tools, files, hosts and reports.
    public let counts: (model: UInt64, tool: UInt64, file: UInt64, host: UInt64, report: UInt64)
    public let isDenied: Bool
    public let isControl: Bool
    public let isUnreadable: Bool
    public let isGap: Bool

    public init(
        counts: (model: UInt64, tool: UInt64, file: UInt64, host: UInt64, report: UInt64) = (0, 0, 0, 0, 0),
        isDenied: Bool = false, isControl: Bool = false, isUnreadable: Bool = false, isGap: Bool = false
    ) {
        self.counts = counts
        self.isDenied = isDenied
        self.isControl = isControl
        self.isUnreadable = isUnreadable
        self.isGap = isGap
    }

    init(_ c: RavineGrainCol) {
        counts = (c.counts.0, c.counts.1, c.counts.2, c.counts.3, c.counts.4)
        func has(_ flag: RavineGrainFlag) -> Bool { UInt32(c.flags) & UInt32(flag.rawValue) != 0 }
        isDenied = has(RAVINE_GRAIN_DENIED)
        isControl = has(RAVINE_GRAIN_CONTROL)
        isUnreadable = has(RAVINE_GRAIN_UNREADABLE)
        isGap = has(RAVINE_GRAIN_GAP)
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.counts == b.counts && a.isDenied == b.isDenied && a.isControl == b.isControl
            && a.isUnreadable == b.isUnreadable && a.isGap == b.isGap
    }
}

/// What the aperture counts (`RavineStratumCounts`).
public struct PresenterStratumCounts: Equatable, Sendable {
    /// The lines of each kind, by the number of the kind (`RavineLineKind`).
    public let ofKind: [Int]
    public let total: Int
    /// The lines no particle stands for.
    public let overflow: Int
    /// When they are others with no line come; nil for never.
    public let nextChangeNs: Int64?
    public let isIdle: Bool
    public let hasGap: Bool

    public init(
        ofKind: [Int] = Array(repeating: 0, count: 8), total: Int = 0, overflow: Int = 0,
        nextChangeNs: Int64? = nil, isIdle: Bool = true, hasGap: Bool = false
    ) {
        self.ofKind = ofKind
        self.total = total
        self.overflow = overflow
        self.nextChangeNs = nextChangeNs
        self.isIdle = isIdle
        self.hasGap = hasGap
    }

    init(_ c: RavineStratumCounts) {
        ofKind = withUnsafeBytes(of: c.of_kind) { $0.bindMemory(to: UInt32.self).map(Int.init) }
        total = Int(c.total)
        overflow = Int(c.overflow)
        nextChangeNs = c.next_change_ns == .max ? nil : c.next_change_ns
        isIdle = c.is_idle
        hasGap = c.has_gap
    }
}

/// A line the aperture shows (`RavineApertureParticle`).
public struct PresenterParticle: Equatable, Sendable {
    /// Its line, or the one before a line that names no number.
    public let seq: UInt64
    public let computer: UInt64
    /// Its place, from -1 to 1.
    public let u: Double
    public let v: Double
    /// The number of its kind (`RavineLineKind`).
    public let kind: UInt32
    public let summary: String

    public init(seq: UInt64, computer: UInt64, u: Double, v: Double, kind: UInt32, summary: String) {
        self.seq = seq
        self.computer = computer
        self.u = u
        self.v = v
        self.kind = kind
        self.summary = summary
    }

    init(_ c: RavineApertureParticle) {
        seq = c.seq
        computer = c.computer
        u = c.u
        v = c.v
        kind = c.kind
        summary = withUnsafeBytes(of: c.summary) { String(decoding: $0.prefix(Int(c.summary_len)), as: UTF8.self) }
    }
}

/// A particle of a receipt (`RavineReceiptSlot`).
public struct PresenterReceiptSlot: Equatable, Sendable {
    public let u: Float
    public let v: Float
    /// The number of its kind (`RavineLineKind`).
    public let kind: UInt32

    public init(u: Float, v: Float, kind: UInt32) {
        self.u = u
        self.v = v
        self.kind = kind
    }

    init(_ c: RavineReceiptSlot) { (u, v, kind) = (c.u, c.v, c.kind) }
}

/// What is held of a computer's record, by numbers that move on as it does (`RavineFeedMeta`).
public struct PresenterFeedMeta: Equatable, Sendable {
    public let logVersion: UInt64
    public let grainVersion: UInt64
    /// The highest line read; nil for none.
    public let lastSeq: UInt64?
    /// The first moment of every line read; nil for none.
    public let firstNs: Int64?
    /// The line the last check found wrong.
    public let badSeq: UInt64?
    /// The lines held, and the reports among them.
    public let lines: Int
    public let reports: Int
    /// Moves on when models, tools or files came, and which: 0, 1 or 2.
    public let pulses: UInt32
    public let pulseStratum: Int
    /// Moves on when a refusal came.
    public let denials: UInt32
    /// The last check found the record wrong, or could not run.
    public let isBad: Bool
    public let isUnchecked: Bool
    public let mayLackLines: Bool

    public init(
        logVersion: UInt64 = 0, grainVersion: UInt64 = 0, lastSeq: UInt64? = nil, firstNs: Int64? = nil,
        badSeq: UInt64? = nil, lines: Int = 0, reports: Int = 0, pulses: UInt32 = 0, pulseStratum: Int = 0,
        denials: UInt32 = 0, isBad: Bool = false, isUnchecked: Bool = false, mayLackLines: Bool = false
    ) {
        self.logVersion = logVersion
        self.grainVersion = grainVersion
        self.lastSeq = lastSeq
        self.firstNs = firstNs
        self.badSeq = badSeq
        self.lines = lines
        self.reports = reports
        self.pulses = pulses
        self.pulseStratum = pulseStratum
        self.denials = denials
        self.isBad = isBad
        self.isUnchecked = isUnchecked
        self.mayLackLines = mayLackLines
    }

    init(_ c: RavineFeedMeta) {
        logVersion = c.log_version
        grainVersion = c.grain_version
        lastSeq = c.last_seq == 0 ? nil : c.last_seq
        firstNs = c.first_ns == .min ? nil : c.first_ns
        badSeq = c.bad_seq == 0 ? nil : c.bad_seq
        lines = Int(c.lines)
        reports = Int(c.reports)
        pulses = c.pulses
        pulseStratum = Int(c.pulse_stratum)
        denials = c.denials
        isBad = c.is_bad
        isUnchecked = c.is_unchecked
        mayLackLines = c.may_lack_lines
    }
}

/// What `act` did.
public enum PresenterActed: Equatable, Sendable {
    /// Queued as this number: of the action, the sequence, the job or the host.
    case queued(UInt64)
    /// Nothing was sent: the action of this number is under way on the same thing.
    case underWay(UInt64)
}

// ---------------------------------------------------------------------------------------------
// The client seam & handle
// ---------------------------------------------------------------------------------------------

/// The 12-method interface of `PresenterHandle`, allowing `PresenterBridge` to run over either a live
/// Zig `RavinePresenter` or an in-memory test double.
public protocol PresenterClient: AnyObject, Sendable {
    var isClosed: Bool { get }
    func watch(on queue: DispatchQueue, _ onWake: @escaping @Sendable (PresenterVersions) -> Void) throws(RavineError)
    func show(viewJSON: Data) throws(RavineError)
    func act(actionJSON: Data, secret: SecretBytes?) throws(RavineError) -> PresenterActed
    func read<T>(queryJSON: Data, _ body: (UnsafeRawBufferPointer) throws(RavineError) -> T) throws(RavineError) -> T
    func grainProject(request: PresenterGrainRequest, capacity: Int) throws(RavineError) -> [PresenterGrainColumn]
    func stratumCounts(
        host: UInt32, computer: UInt64, nowNs: Int64
    ) throws(RavineError) -> (counts: PresenterStratumCounts, particles: [PresenterParticle])
    func receiptAperture(
        host: UInt32, computer: UInt64, from: UInt64, to: UInt64
    ) throws(RavineError) -> (counts: PresenterStratumCounts, slots: [PresenterReceiptSlot])
    func feedMeta(host: UInt32, computer: UInt64) throws(RavineError) -> PresenterFeedMeta
    func beginClose(quitMode: PresenterQuitMode, timeoutMs: UInt32)
    func close(quitMode: PresenterQuitMode, timeoutMs: UInt32) async throws(RavineError)
    func pollVersions() throws(RavineError) -> PresenterVersions
}

/// One presenter of `libravine_client`: its eleven functions, and nothing decided about what they say.
///
/// Every call but `close` returns at once and may come from any thread. It needs no `RavineLibrary`: a
/// presenter is no handle of that library's table.
///
/// `watch` is the one way to wait for what moved on. The presenter owns the descriptor it waits on and
/// closes it with itself, and a descriptor closed while a dispatch source still watches it is a crash, or
/// another file watched in its place: `close` ends the watch, waits until the source let go of the
/// descriptor, and only then closes the presenter.
public final class PresenterHandle: @unchecked Sendable {
    /// The most an answer may take, but for a test that has it take less.
    static let bufferMax = 64 * 1024 * 1024
    private static let bufferFirst = 64 * 1024
    /// How often one read is asked for: more than it takes to grow from nothing to `bufferMax`, twice as much each time.
    private static let readAttempts = 16
    /// Closes run here: one waits until the engine answered what it was asked, and joins the workers.
    private static let closing = DispatchQueue(label: "dev.ravine.presenter-close", qos: .userInitiated, attributes: .concurrent)

    // `lock` guards the four below it.
    private let lock = NSLock()
    /// Nil once a close began.
    private var raw: RavinePresenter?
    private var watching: Watch?
    private var ending: Task<Int32, Never>?
    private var toldBeforeClose: (@Sendable (_ isWatched: Bool) -> Void)?

    // `bufferLock` guards both below it, for a read and for what decodes it.
    private let bufferLock = NSLock()
    /// The memory every read is written in, which grows to the longest answer.
    private var buffer = UnsafeMutableRawBufferPointer(start: nil, count: 0)
    private var bufferLimit = PresenterHandle.bufferMax

    /// The most an answer of this one may take.
    var bufferMax: Int {
        get { bufferLock.withLock { bufferLimit } }
        set { bufferLock.withLock { bufferLimit = newValue } }
    }

    /// Called as the presenter is about to be closed, with whether its descriptor is still watched: for the
    /// test that it never is.
    var beforeClose: (@Sendable (_ isWatched: Bool) -> Void)? {
        get { lock.withLock { toldBeforeClose } }
        set { lock.withLock { toldBeforeClose = newValue } }
    }

    private init(raw: RavinePresenter) { self.raw = raw }

    /// Follows the hosts `configJSON` lists: `{"hosts":[HOST,...]}`.
    public static func open(_ configJSON: Data) throws(RavineError) -> PresenterHandle {
        precondition(PresenterLayout.isAsExpected, "ravine_client.h lays its structures out otherwise than this file reads them")
        var raw: RavinePresenter = 0
        try check(withBytes(configJSON) { ravine_presenter_open($0, $1, &raw) })
        return PresenterHandle(raw: raw)
    }

    deinit {
        // A presenter nobody closed is let go of all the same, without anyone waiting for it.
        if let raw { _ = Self.end(raw, watching, .detach, 0, toldBeforeClose) }
        Self.wipe(buffer, buffer.count)
        buffer.deallocate()
    }

    private func openRaw() throws(RavineError) -> RavinePresenter {
        lock.lock()
        defer { lock.unlock() }
        guard let raw else { throw Self.closed }
        return raw
    }

    public var isClosed: Bool { lock.withLock { raw == nil } }

    /// The number the library gave the presenter, for a test that calls it as it is.
    var rawForTests: UInt64? { lock.withLock { raw } }

    // -----------------------------------------------------------------------------------------
    // Waiting, and closing
    // -----------------------------------------------------------------------------------------

    /// The descriptor that is readable while something moved on that `pollVersions` was not asked of. It is
    /// the presenter's: nobody reads it or closes it.
    public func wakeFd() throws(RavineError) -> Int32 {
        let fd = ravine_presenter_wake_fd(try openRaw())
        guard fd >= 0 else { throw Self.closed }
        return fd
    }

    /// How many times each topic moved on, and which did since this was last asked. The descriptor is not
    /// readable until something else does.
    public func pollVersions() throws(RavineError) -> PresenterVersions { try Self.poll(openRaw()) }

    private static func poll(_ raw: RavinePresenter) throws(RavineError) -> PresenterVersions {
        var out = RavineVersions()
        try check(ravine_presenter_poll_versions(raw, &out))
        return PresenterVersions(out)
    }

    /// Calls `onWake` on `queue` each time something moved on, with what did, until `close`. The versions are
    /// asked before `onWake` runs: what moves on while it does wakes it again. Once for each presenter.
    public func watch(on queue: DispatchQueue, _ onWake: @escaping @Sendable (PresenterVersions) -> Void) throws(RavineError) {
        lock.lock()
        defer { lock.unlock() }
        guard let raw else { throw Self.closed }
        guard watching == nil else { throw .failed(.invalidArgument, message: "the presenter is watched already") }
        let fd = ravine_presenter_wake_fd(raw)
        guard fd >= 0 else { throw Self.closed }
        watching = Watch(fd, on: queue) {
            guard let versions = try? Self.poll(raw), !versions.dirty.isEmpty else { return }
            onWake(versions)
        }
    }

    /// Ends the watch, then closes the presenter, once: a second close waits for the first and ends as it did.
    /// Every call asked for is answered first, for at most `timeoutMs`; with another mode than `detach`, the
    /// engine of this Mac is stopped within it too. A failure says why that engine did not stop: the presenter
    /// is closed all the same. A job of this Mac under way is waited for past `timeoutMs`, however long it
    /// takes: a caller that quits bounds its own wait.
    public func close(quitMode: PresenterQuitMode = .detach, timeoutMs: UInt32 = 0) async throws(RavineError) {
        try Self.check(await ended(quitMode, timeoutMs).value)
    }

    /// Begins to close as `close` does, and waits for nothing: nothing is asked of the presenter from here on, whoever
    /// asks. A `close` after it waits for the end and says how it went.
    public func beginClose(quitMode: PresenterQuitMode = .detach, timeoutMs: UInt32 = 0) { _ = ended(quitMode, timeoutMs) }

    private func ended(_ mode: PresenterQuitMode, _ timeoutMs: UInt32) -> Task<Int32, Never> {
        lock.lock()
        defer { lock.unlock() }
        // `ending` is set as `raw` goes.
        guard let raw else { return ending! }
        let task = Self.end(raw, watching, mode, timeoutMs, toldBeforeClose)
        self.raw = nil
        watching = nil
        ending = task
        return task
    }

    private static func end(
        _ raw: RavinePresenter, _ watching: Watch?, _ mode: PresenterQuitMode, _ timeoutMs: UInt32,
        _ beforeClose: (@Sendable (Bool) -> Void)?
    ) -> Task<Int32, Never> {
        Task.detached {
            await watching?.end()
            return await withCheckedContinuation { continuation in
                closing.async {
                    beforeClose?(watching.map { !$0.isOver } ?? false)
                    continuation.resume(returning: ravine_presenter_close(raw, mode.raw, timeoutMs))
                }
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Showing, asking and reading
    // -----------------------------------------------------------------------------------------

    /// Says what the window shows from now on: all of it is read, and kept up to date while it is shown.
    public func show(viewJSON: Data) throws(RavineError) {
        let raw = try openRaw()
        try Self.check(Self.withBytes(viewJSON) { ravine_presenter_show(raw, $0, $1) })
    }

    /// Asks for `actionJSON`. `secret` is the value of the secret it adds, and of nothing else: it is spent and
    /// its bytes are zeros once this returns or throws, whatever came of it. The library is given the one copy
    /// there is, and never a text.
    public func act(actionJSON: Data, secret: SecretBytes? = nil) throws(RavineError) -> PresenterActed {
        defer { secret?.wipe() }
        let raw = try openRaw()
        var id: UInt64 = 0
        func ask(_ value: UnsafeMutableRawBufferPointer) -> Int32 {
            Self.withBytes(actionJSON) {
                ravine_presenter_act(raw, $0, $1, value.baseAddress?.assumingMemoryBound(to: UInt8.self), value.count, &id)
            }
        }
        let code = if let secret {
            try secret.consumeAndWipe { (value) throws(RavineError) -> Int32 in ask(value) }
        } else {
            ask(UnsafeMutableRawBufferPointer(start: nil, count: 0))
        }
        if code == Int32(RAVINE_OPERATION_UNDER_WAY.rawValue), id != 0 { return .underWay(id) }
        try Self.check(code)
        return .queued(id)
    }

    /// Hands `body` the answer to `queryJSON`, and wipes it as `body` returns or throws: it may hold the key of
    /// a preview, and `body` keeps no pointer to it. One read at a time: `body` asks for no other.
    public func read<T>(queryJSON: Data, _ body: (UnsafeRawBufferPointer) throws(RavineError) -> T) throws(RavineError) -> T {
        let raw = try openRaw()
        return try read(
            asking: { memory, length in
                Self.withBytes(queryJSON) {
                    ravine_presenter_read(raw, $0, $1, memory.baseAddress?.assumingMemoryBound(to: UInt8.self), memory.count, &length)
                }
            }, body)
    }

    /// Hands `body` what `ask` writes into the memory it is given, and says the length of. Apart from the above for
    /// the tests of answers the library never gives.
    func read<T>(
        asking ask: (_ memory: UnsafeMutableRawBufferPointer, _ length: inout Int) -> Int32, _ body: (UnsafeRawBufferPointer) throws(RavineError) -> T
    ) throws(RavineError) -> T {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        // How much was written is known of an answer alone: of anything else, all the memory is wiped.
        var written: Int?
        defer { Self.wipe(buffer, written ?? buffer.count) }
        let tooSmall = Int32(RAVINE_BUFFER_TOO_SMALL.rawValue)
        var length = 0
        for _ in 0..<Self.readAttempts {
            length = 0
            let code = ask(buffer, &length)
            guard code == tooSmall else {
                try Self.check(code)
                written = length
                return try body(UnsafeRawBufferPointer(rebasing: buffer[..<length]))
            }
            // Nothing was taken of a job, and the answer may be longer still when it is asked again. One that has room
            // already would be asked for for ever.
            guard length > buffer.count, length <= bufferLimit else { break }
            grow(to: length)
        }
        throw .failed(RavineErrorCode(rawCode: tooSmall), message: "an answer of \(length) bytes")
    }

    /// Takes memory for `length` bytes, which is no more than `bufferLimit`. With `bufferLock` held.
    private func grow(to length: Int) {
        var count = min(max(buffer.count, Self.bufferFirst), bufferLimit)
        while count < length { count = count > bufferLimit / 2 ? bufferLimit : count * 2 }
        Self.wipe(buffer, buffer.count)
        buffer.deallocate()
        buffer = .allocate(byteCount: count, alignment: 16)
        buffer.initializeMemory(as: UInt8.self, repeating: 0)
    }

    /// The bytes reads are written in, as the last one left them: for the test that it left none.
    func withReadBuffer<R>(_ body: (UnsafeRawBufferPointer) -> R) -> R {
        bufferLock.withLock { body(UnsafeRawBufferPointer(buffer)) }
    }

    // -----------------------------------------------------------------------------------------
    // What is drawn at the pace of the screen
    // -----------------------------------------------------------------------------------------

    /// The bench asked for, in `capacity` columns.
    public func grainProject(request: PresenterGrainRequest, capacity: Int) throws(RavineError) -> [PresenterGrainColumn] {
        let raw = try openRaw()
        var asked = RavineGrainReq()
        asked.computer = request.computer
        asked.t0_ns = request.fromNs
        asked.t1_ns = request.toNs
        asked.from_checkpoint = request.fromCheckpoint
        asked.to_checkpoint = request.toCheckpoint
        asked.host = request.host
        asked.keeps_later = request.keepsLater
        return try Self.filled(RavineGrainCol(), capacity) { ravine_presenter_grain_project(raw, &asked, $0, $1, $2) }
            .map(PresenterGrainColumn.init)
    }

    /// What the aperture shows of a computer at `nowNs`, with its particles.
    public func stratumCounts(
        host: UInt32, computer: UInt64, nowNs: Int64
    ) throws(RavineError) -> (counts: PresenterStratumCounts, particles: [PresenterParticle]) {
        let raw = try openRaw()
        var counts = RavineStratumCounts()
        let shown = try Self.filled(RavineApertureParticle(), Int(RAVINE_APERTURE_SLOTS)) {
            ravine_presenter_stratum_counts(raw, host, computer, nowNs, &counts, $0, $1, $2)
        }
        return (PresenterStratumCounts(counts), shown.map(PresenterParticle.init))
    }

    /// What the aperture shows of the receipt from checkpoint `from`, 0 for the one before, to `to`.
    public func receiptAperture(
        host: UInt32, computer: UInt64, from: UInt64, to: UInt64
    ) throws(RavineError) -> (counts: PresenterStratumCounts, slots: [PresenterReceiptSlot]) {
        let raw = try openRaw()
        var counts = RavineStratumCounts()
        let shown = try Self.filled(RavineReceiptSlot(), Int(RAVINE_APERTURE_SLOTS)) {
            ravine_presenter_receipt_aperture(raw, host, computer, from, to, &counts, $0, $1, $2)
        }
        return (PresenterStratumCounts(counts), shown.map(PresenterReceiptSlot.init))
    }

    /// What is held of a computer's record.
    public func feedMeta(host: UInt32, computer: UInt64) throws(RavineError) -> PresenterFeedMeta {
        var out = RavineFeedMeta()
        try Self.check(ravine_presenter_feed_meta(openRaw(), host, computer, &out))
        return PresenterFeedMeta(out)
    }

    /// The first of what `call` writes into memory for `capacity` of `empty`.
    private static func filled<C>(
        _ empty: C, _ capacity: Int, _ call: (UnsafeMutablePointer<C>?, Int, UnsafeMutablePointer<Int>) -> Int32
    ) throws(RavineError) -> [C] {
        guard capacity >= 0 else { throw .failed(.invalidArgument, message: "room for \(capacity)") }
        var code: Int32 = 0
        let all = [C](unsafeUninitializedCapacity: capacity) { room, count in
            room.initialize(repeating: empty)
            var length = 0
            code = call(room.baseAddress, room.count, &length)
            count = code == 0 ? min(length, room.count) : 0
        }
        try check(code)
        return all
    }

    // -----------------------------------------------------------------------------------------

    private static let closed = RavineError.failed(.handleClosed, message: "the presenter is closed")

    private static func check(_ code: Int32) throws(RavineError) {
        if code == 0 { return }
        // A number is never given twice: one the library does not hold was closed meanwhile.
        if code == Int32(RAVINE_INVALID_HANDLE.rawValue) { throw closed }
        let of = RavineErrorCode(rawCode: code)
        throw .failed(of, message: of.engineName ?? "code \(code)")
    }

    private static func withBytes<R>(_ data: Data, _ body: (UnsafePointer<UInt8>?, Int) -> R) -> R {
        data.withUnsafeBytes { body($0.baseAddress?.assumingMemoryBound(to: UInt8.self), $0.count) }
    }

    /// Zeros the first `count` bytes, in a way the compiler cannot leave out.
    private static func wipe(_ memory: UnsafeMutableRawBufferPointer, _ count: Int) {
        guard let base = memory.baseAddress, count > 0 else { return }
        _ = memset_s(base, memory.count, 0, min(count, memory.count))
    }
}

extension PresenterHandle: PresenterClient {}

/// A dispatch source that reads one descriptor, and says when it let go of it.
private final class Watch: @unchecked Sendable {
    private let source: any DispatchSourceRead
    private let over = Over()

    /// Whether the source let go of the descriptor, which only then may be closed.
    var isOver: Bool { over.isOver }

    init(_ fd: Int32, on queue: DispatchQueue, _ onReadable: @escaping @Sendable () -> Void) {
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler(handler: onReadable)
        source.setCancelHandler { [over] in over.end() }
        source.activate()
    }

    /// Cancels the source and returns once its cancel handler ran, which comes after its last event.
    func end() async {
        source.cancel()
        await over.wait()
    }

    /// Kept by the source itself until it is over.
    private final class Over: @unchecked Sendable {
        // `lock` guards both.
        private let lock = NSLock()
        private var ended = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        var isOver: Bool { lock.withLock { ended } }

        func end() {
            let waiting = lock.withLock {
                ended = true
                defer { self.waiting = [] }
                return self.waiting
            }
            for one in waiting { one.resume() }
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                let isOver = lock.withLock {
                    if !ended { waiting.append(continuation) }
                    return ended
                }
                if isOver { continuation.resume() }
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------
// How the header lays its structures out
// ---------------------------------------------------------------------------------------------

/// The layout this file reads the header's structures by, held against the one the compiler gives them: a
/// field moved, added or widened is found before the first presenter opens.
enum PresenterLayout {
    struct Of: Equatable {
        let name: String
        let size: Int
        let stride: Int
        let alignment: Int
        /// Where fields lie, in the header's order.
        let offsets: [Int?]
    }

    private static func of<C>(_ type: C.Type, _ fields: PartialKeyPath<C>...) -> Of {
        Of(name: "\(type)", size: MemoryLayout<C>.size, stride: MemoryLayout<C>.stride, alignment: MemoryLayout<C>.alignment,
           offsets: fields.map { MemoryLayout<C>.offset(of: $0) })
    }

    static let found = [
        of(RavineVersions.self, \.total, \.dirty_mask, \.fleet, \.projection, \.actions, \.record, \.history, \.aux, \.jobs, \.reserved),
        of(RavineGrainReq.self, \.computer, \.t0_ns, \.t1_ns, \.from_checkpoint, \.to_checkpoint, \.host, \.keeps_later),
        of(RavineGrainCol.self, \.counts, \.flags),
        of(RavineStratumCounts.self, \.of_kind, \.total, \.overflow, \.next_change_ns, \.is_idle, \.has_gap),
        of(RavineApertureParticle.self, \.seq, \.computer, \.u, \.v, \.kind, \.summary_len, \.summary),
        of(RavineReceiptSlot.self, \.u, \.v, \.kind, \.reserved),
        of(RavineFeedMeta.self, \.log_version, \.grain_version, \.last_seq, \.first_ns, \.bad_seq, \.lines, \.reports, \.pulses,
           \.pulse_stratum, \.denials, \.is_bad, \.is_unchecked, \.may_lack_lines),
    ]

    static let expected = [
        Of(name: "RavineVersions", size: 128, stride: 128, alignment: 8, offsets: [0, 8, 16, 24, 32, 40, 48, 56, 64, 72]),
        Of(name: "RavineGrainReq", size: 48, stride: 48, alignment: 8, offsets: [0, 8, 16, 24, 32, 40, 44]),
        Of(name: "RavineGrainCol", size: 48, stride: 48, alignment: 8, offsets: [0, 40]),
        Of(name: "RavineStratumCounts", size: 64, stride: 64, alignment: 8, offsets: [0, 32, 40, 48, 56, 57]),
        Of(name: "RavineApertureParticle", size: 224, stride: 224, alignment: 8, offsets: [0, 8, 16, 24, 32, 36, 40]),
        Of(name: "RavineReceiptSlot", size: 16, stride: 16, alignment: 4, offsets: [0, 4, 8, 12]),
        Of(name: "RavineFeedMeta", size: 64, stride: 64, alignment: 8, offsets: [0, 8, 16, 24, 32, 40, 44, 48, 52, 56, 60, 61, 62]),
    ]

    static let isAsExpected = found == expected
}
