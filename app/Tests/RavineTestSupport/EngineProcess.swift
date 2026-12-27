import Darwin
import Foundation
import Testing

/// A failure of the end-to-end harness itself, with what to do about it.
public struct E2EFailure: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

// ---------------------------------------------------------------------------------------------
// The engine programs
// ---------------------------------------------------------------------------------------------

/// Which engine a test runs: the real one, whose driver fails every effect on a Mac with no
/// helper, or the test-only one, whose mock driver completes every effect.
public enum EngineKind: Sendable, CustomStringConvertible {
    /// `ravine-engine`, with its `LocalDriver`.
    case local
    /// `ravine-e2e-engine`, the real loop with a `MockDriver`, driven on standard input.
    case mock

    public var program: String {
        switch self {
        case .local: "ravine-engine"
        case .mock: "ravine-e2e-engine"
        }
    }

    /// What the program prints on standard error once its socket listens.
    var readyMarker: String {
        switch self {
        case .local: "ravine-engine: running, data at "
        case .mock: "ravine-e2e-engine: ready "
        }
    }

    /// The commands that build the program, from the repository's root.
    var buildCommand: String {
        switch self {
        case .local: "app/Scripts/build-engine-lib.sh"
        case .mock: "(cd engine && ${ZIG:-zig} build e2e-engine --prefix ../app/.zig-out)"
        }
    }

    public var description: String { program }

    /// The program's path: the one built beside the app's library, else the one of the engine's
    /// own build. A missing program fails the test and names the command that builds it: these
    /// tests never pass by not running.
    public func path() throws -> String {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // RavineE2ETests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // app
        let candidates = [
            app.appendingPathComponent(".zig-out/bin/\(program)").path,
            app.deletingLastPathComponent().appendingPathComponent("engine/zig-out/bin/\(program)").path,
        ]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return found }
        throw E2EFailure(
            "\(program) is not built: looked at \(candidates.joined(separator: " and ")). Build it with \(buildCommand).")
    }
}

// ---------------------------------------------------------------------------------------------
// The folder of one test
// ---------------------------------------------------------------------------------------------

/// A new private folder, its links resolved, removed at the end: in `$ATELIER_TMP` when the run
/// has one whose real path is short, else in `/private/tmp`. Its path is short, so the engine's
/// socket under it stays within the 104 bytes macOS allows, and the engine is never handed a link
/// such as `/tmp`. It holds the engine's data in `d` and the exports in `out`, apart from the
/// data, as the engine requires.
public final class E2EFolder: Sendable {
    /// Where the engine listens, under its data directory (`engine/src/client/client.zig`).
    static let socketName = "/run/engine.sock"
    /// The longest socket path macOS takes, without its ending zero.
    static let socketPathMax = 103

    public let root: String
    public let data: String
    public let exports: String
    /// Data an engine makes apart, to take `data`'s place.
    public let staging: String

    public init() throws {
        let base = Self.base()
        var template = Array("\(base)/ravine-e2e-XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress) }
        guard made != nil else { throw E2EFailure("mkdtemp failed under \(base): errno \(errno)") }
        let madePath = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard let resolved = realpath(madePath, nil) else {
            let failure = E2EFailure("realpath failed for \(madePath): errno \(errno)")
            try FileManager.default.removeItem(atPath: madePath)
            throw failure
        }
        root = String(cString: resolved)
        free(resolved)
        data = root + "/d"
        exports = root + "/out"
        staging = root + "/s"
        do {
            let socket = data + Self.socketName
            guard socket.utf8.count <= Self.socketPathMax else {
                throw E2EFailure("the engine's socket \(socket) would be longer than \(Self.socketPathMax) bytes")
            }
            guard root.hasPrefix(base + "/ravine-e2e-") else {
                throw E2EFailure("the test folder \(root) is not under \(base)")
            }
            try FileManager.default.createDirectory(atPath: exports, withIntermediateDirectories: false)
        } catch {
            try FileManager.default.removeItem(atPath: root)
            throw error
        }
    }

    /// `$ATELIER_TMP`'s real path when it is set and shorter than 64 bytes, else `/private/tmp`.
    private static func base() -> String {
        guard let tmp = ProcessInfo.processInfo.environment["ATELIER_TMP"], !tmp.isEmpty,
              let resolved = realpath(tmp, nil)
        else { return "/private/tmp" }
        defer { free(resolved) }
        let path = String(cString: resolved)
        return path.utf8.count < 64 ? path : "/private/tmp"
    }

    /// Removes the engine's data, for an engine that starts a new history in the same place.
    public func wipeData() throws {
        if FileManager.default.fileExists(atPath: data) { try FileManager.default.removeItem(atPath: data) }
    }

    public func remove() throws {
        try FileManager.default.removeItem(atPath: root)
        guard !FileManager.default.fileExists(atPath: root) else { throw E2EFailure("\(root) is still there") }
    }

    // -----------------------------------------------------------------------------------------
    // Looking for a secret's value
    // -----------------------------------------------------------------------------------------

    /// The forms a value can be written in: as it is, as hex in either case, in UTF-16, and in
    /// base64 and base64url, alone or inside a longer encoded text.
    public static func encodings(of text: String) -> [(name: String, bytes: Data)] {
        let utf8 = Data(text.utf8)
        let hex = utf8.map { String(format: "%02x", $0) }.joined()
        var utf16 = Data()
        for unit in text.utf16 { utf16.append(contentsOf: [UInt8(unit & 0xff), UInt8(unit >> 8)]) }
        var forms: [(name: String, bytes: Data)] = [
            ("UTF-8", utf8),
            ("hex", Data(hex.utf8)),
            ("HEX", Data(hex.uppercased().utf8)),
            ("UTF-16LE", utf16),
        ]
        for (offset, run) in base64Runs(of: utf8).enumerated() {
            forms.append(("base64 at byte \(offset)", Data(run.utf8)))
            let url = run.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            if url != run { forms.append(("base64url at byte \(offset)", Data(url.utf8))) }
        }
        return forms
    }

    /// What base64 always writes for `bytes`, wherever they start in a longer text: for each of
    /// the three places they can start in a group of three bytes, the characters of the groups
    /// that hold only bytes of `bytes`. Bytes before or after change only the groups at the ends,
    /// and so does padding.
    public static func base64Runs(of bytes: Data) -> [String] {
        (0..<3).map { offset in
            let encoded = (Data(repeating: 0, count: offset) + bytes).base64EncodedString()
            let firstWhole = offset == 0 ? 0 : 1
            let wholeGroups = (offset + bytes.count) / 3
            let chars = Array(encoded)
            guard wholeGroups > firstWhole else { return "" }
            return String(chars[(4 * firstWhole)..<(4 * wholeGroups)])
        }.filter { !$0.isEmpty }
    }

    /// Where `text`, in any of its `encodings`, is in a regular file under the test's folder or
    /// in `extra`, and which files were read, with something in them. A file that cannot be read
    /// fails the scan.
    public func scan(for text: String, extra: [(name: String, bytes: Data)] = []) throws -> (found: [String], filesRead: [String]) {
        let needles = Self.encodings(of: text)
        var found: [String] = []
        var read: [String] = []
        func look(_ bytes: Data, _ name: String) {
            for needle in needles where bytes.range(of: needle.bytes) != nil {
                found.append("\(name) (\(needle.name))")
            }
        }
        guard let walk = FileManager.default.enumerator(atPath: root) else { throw E2EFailure("cannot walk \(root)") }
        while let relative = walk.nextObject() as? String {
            let path = root + "/" + relative
            var info = stat()
            guard lstat(path, &info) == 0 else { throw E2EFailure("lstat \(path) failed: errno \(errno)") }
            // Folders are walked; the engine's socket holds no bytes.
            guard (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            look(bytes, relative)
            if !bytes.isEmpty { read.append(relative) }
        }
        for blob in extra { look(blob.bytes, blob.name) }
        return (found, read)
    }
}

// ---------------------------------------------------------------------------------------------
// One engine process
// ---------------------------------------------------------------------------------------------

/// The lines a pipe delivered, for a reader that waits for the next one, and every byte it
/// delivered.
final class LineCollector: @unchecked Sendable {
    private let cond = NSCondition()
    private var buffer = Data()
    private var lines: [String] = []
    private var closed = false
    private var everything = Data()

    /// Starts reading `handle` until its end.
    func read(_ handle: FileHandle) {
        handle.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard let self else { return }
            self.cond.lock()
            defer {
                self.cond.broadcast()
                self.cond.unlock()
            }
            if chunk.isEmpty {
                h.readabilityHandler = nil
                self.closed = true
                return
            }
            self.everything.append(chunk)
            self.buffer.append(chunk)
            while let newline = self.buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = self.buffer[self.buffer.startIndex..<newline]
                self.lines.append(String(decoding: line, as: UTF8.self))
                self.buffer.removeSubrange(self.buffer.startIndex...newline)
            }
        }
    }

    /// Takes the next line, waiting until `deadline`. nil once the pipe ended or the time ran out.
    func next(before deadline: Date) -> String? {
        cond.lock()
        defer { cond.unlock() }
        while lines.isEmpty {
            if closed || !cond.wait(until: deadline) { return nil }
        }
        return lines.removeFirst()
    }

    /// Waits until the pipe ended, for at most `seconds`.
    func waitClosed(seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        cond.lock()
        defer { cond.unlock() }
        while !closed, cond.wait(until: deadline) {}
    }

    /// Every byte delivered so far.
    var bytes: Data {
        cond.lock()
        defer { cond.unlock() }
        return everything
    }
}

/// One engine program run on a data directory of a test's own. It is always stopped and waited
/// for: `terminate()` sends SIGTERM and expects a clean exit, `kill()` sends SIGKILL. The test
/// engine also runs with `--exit-on-eof`, so it stops on its own if the test runner dies.
public final class EngineProcess: @unchecked Sendable {
    public let kind: EngineKind
    public let dataDirectory: String
    private let process = Process()
    private let input = Pipe()
    private let answers = LineCollector()
    private let errors = LineCollector()

    /// Starts the program and returns once its socket listens.
    public init(_ kind: EngineKind, dataDirectory: String) throws {
        self.kind = kind
        self.dataDirectory = dataDirectory
        // A write to the standard input of an engine that has exited fails with EPIPE on this
        // pipe alone, instead of raising SIGPIPE in the test runner. The process keeps SIGPIPE,
        // so a socket of `libravine_client` that would raise it still shows.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw E2EFailure("F_SETNOSIGPIPE failed: errno \(errno)")
        }
        process.executableURL = URL(fileURLWithPath: try kind.path())
        // `ravine-engine` keeps secrets' values in its memory: a test never reaches this Mac's
        // Keychain. The mock engine's are in its memory already.
        process.arguments = ["--data", dataDirectory] + (kind == .mock ? ["--exit-on-eof"] : ["--keychain-in-memory"])
        // Never `$RAVINE_DATA`, so nothing can lead the engine to other data.
        var environment = ProcessInfo.processInfo.environment
        environment["RAVINE_DATA"] = nil
        process.environment = environment
        let output = Pipe()
        let errorOutput = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errorOutput
        answers.read(output.fileHandleForReading)
        errors.read(errorOutput.fileHandleForReading)
        try process.run()

        let deadline = Date().addingTimeInterval(30)
        var said: [String] = []
        while let line = errors.next(before: deadline) {
            said.append(line)
            if line.hasPrefix(kind.readyMarker) { return }
        }
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        reap()
        throw E2EFailure("\(kind) on \(dataDirectory) did not get ready within 30 s; it said: \(said)")
    }

    public var isRunning: Bool { process.isRunning }

    /// Everything the engine wrote on its standard output and error.
    public var output: Data { answers.bytes + errors.bytes }

    /// Sends one command to the test engine and returns its answer, `ok` or `err <reason>`.
    public func command(_ line: String) throws -> String {
        guard kind == .mock else { throw E2EFailure("only \(EngineKind.mock) takes commands") }
        try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
        guard let answer = answers.next(before: Date().addingTimeInterval(30)) else {
            throw E2EFailure("\(kind) did not answer \(line.split(separator: " ").first ?? "")")
        }
        return answer
    }

    /// Stops the engine with SIGTERM, as the app does, waits for it to exit, and expects it to
    /// exit cleanly with 0 within 30 seconds. One that does not is killed, and that fails the test.
    public func terminate(sourceLocation: SourceLocation = #_sourceLocation) {
        guard process.isRunning else {
            reap()
            Issue.record("\(kind) had exited before it was stopped: \(exitText)", sourceLocation: sourceLocation)
            return
        }
        process.terminate()
        if !waitForExit(seconds: 30) {
            Issue.record("\(kind) did not exit within 30 s of SIGTERM: killed", sourceLocation: sourceLocation)
            Darwin.kill(process.processIdentifier, SIGKILL)
        }
        reap()
        #expect(
            process.terminationReason == .exit && process.terminationStatus == 0,
            "\(kind) did not exit cleanly on SIGTERM: \(exitText)", sourceLocation: sourceLocation)
    }

    /// Stops the engine where it is, its socket open and nothing answered, until `goOn`.
    public func pause() { if process.isRunning { Darwin.kill(process.processIdentifier, SIGSTOP) } }

    public func goOn() { if process.isRunning { Darwin.kill(process.processIdentifier, SIGCONT) } }

    /// Kills the engine with SIGKILL, as a crash would, and waits until it is gone.
    public func kill(sourceLocation: SourceLocation = #_sourceLocation) {
        let wasRunning = process.isRunning
        if wasRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        reap()
        #expect(wasRunning, "\(kind) had exited before it was killed: \(exitText)", sourceLocation: sourceLocation)
        #expect(
            process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL,
            "\(kind) did not end by SIGKILL: \(exitText)", sourceLocation: sourceLocation)
    }

    private var exitText: String {
        "\(process.terminationReason == .exit ? "exit" : "signal") \(process.terminationStatus)"
    }

    private func waitForExit(seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning {
            if Date() >= deadline { return false }
            usleep(1_000)
        }
        return true
    }

    /// Waits until the process has exited and been reaped, closes its standard input, and lets
    /// its output pipes drain.
    private func reap() {
        process.waitUntilExit()
        try? input.fileHandleForWriting.close()
        answers.waitClosed(seconds: 2)
        errors.waitClosed(seconds: 2)
    }

    deinit {
        // A test that lost track of its engine still leaves none running.
        if process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }
}
