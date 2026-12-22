import Darwin
import Foundation

/// The Ravine a Linux server's `ravine-engine.service` starts, by the version of the `ravine` beside
/// its engine. The first `ravine` in the server's path can be of another release.
struct ServedEngine: Equatable, Sendable {
    let version: String
    let protocolVersion: UInt16?
    /// That `ravine`, when its path is one a connection can name.
    let ravinePath: String?

    /// Prints the version and the path between two markers, or nothing between them when no service is set up or
    /// it does not say which engine it starts. The engine is the one program named `ravine-engine`
    /// of `ExecStart`: `nice`, `env`, `systemd-run` and the like stand before it, and a `ravine`
    /// beside one of them is of no engine. A program of another name can start any.
    static let script = """
        {
          set -f
          systemctl --user show -p ExecStart --value ravine-engine.service 2>/dev/null | {
            engine=""
            several=""
            named() {
              if [ -z "$engine" ]; then engine="$1"; elif [ "$engine" != "$1" ]; then several=1; fi
            }
            while IFS= read -r line; do
              program=${line#*path=}
              program=${program%% ;*}
              case "$program" in
                /*/ravine-engine) named "$program"; continue ;;
              esac
              words=${line#*argv\\[\\]=}
              for word in ${words%% ; ignore_errors=*}; do
                case "$word" in
                  /*/ravine-engine) named "$word" ;;
                esac
              done
            done
            printf 'RAVINE_SERVED_BEGIN\\n'
            if [ -n "$engine" ] && [ -z "$several" ]; then
              real=$(readlink -f "$engine" 2>/dev/null || true)
              case "${real:-$engine}" in
                /*/ravine-engine)
                  real=${real:-$engine}
                  printf 'ravine=%s\\n' "${real%/*}/ravine"
                  printf 'version=%s\\n' "$("${real%/*}/ravine" --version 2>/dev/null </dev/null | head -n 1)"
                  ;;
              esac
            fi
            printf 'RAVINE_SERVED_END\\n'
          }
          exit 0
        }

        """

    /// Reads what `script` printed: `ravine 0.2.0, protocol 9` between its markers. Nil when it
    /// names no version Ravine gives one.
    init?(printed: String) {
        let lines = printed.split(whereSeparator: \.isNewline)
        guard let begin = lines.firstIndex(of: "RAVINE_SERVED_BEGIN"),
              let end = lines[begin...].firstIndex(of: "RAVINE_SERVED_END"),
              let line = lines[begin..<end].first(where: { $0.hasPrefix("version=ravine ") }),
              let match = line.dropFirst("version=ravine ".count)
                .wholeMatch(of: /([0-9A-Za-z.+-]{1,64})(?:, protocol ([0-9]{1,5}))?\s*/),
              ReleaseVersion(String(match.1)) != nil
        else { return nil }
        version = String(match.1)
        protocolVersion = match.2.flatMap { UInt16($0) }
        ravinePath = lines[begin..<end].first { $0.hasPrefix("ravine=") }
            .map { String($0.dropFirst("ravine=".count)) }.flatMap { SSHEndpoint.validRemoteDataDir($0) ? $0 : nil }
    }

    /// Asks `sshTarget` over one `ssh`. Nil when no service there names a version; throws when the
    /// server did not answer. `limit` bounds it, past what `ssh` itself waits to connect.
    static func read(
        sshTarget: String, sshPath: String? = nil, limit: DispatchTimeInterval = .seconds(30)
    ) throws(RavineError) -> ServedEngine? {
        guard SSHEndpoint.validTarget(sshTarget) else { throw .failed(.invalidArgument, message: "ssh target") }
        let ssh = Process(), input = Pipe(), output = Pipe()
        ssh.executableURL = URL(fileURLWithPath: sshPath ?? "/usr/bin/ssh")
        // As every `ssh` of Ravine runs (`engine/src/io/remote.zig`): it never asks anything.
        let options = [
            "BatchMode=yes", "ExitOnForwardFailure=yes", "ServerAliveInterval=15", "ServerAliveCountMax=3",
            "ForwardAgent=no", "ClearAllForwardings=yes", "ConnectTimeout=10",
        ]
        ssh.arguments = options.flatMap { ["-o", $0] } + [sshTarget, "sh", "-s"]
        ssh.standardInput = input
        ssh.standardOutput = output
        ssh.standardError = FileHandle.nullDevice
        // An `ssh` that ended before it read the script is told by its answer, not by a signal.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try ssh.run() } catch { throw .failed(.engineUnreachable, message: "ssh") }
        let late = DispatchWorkItem { ssh.terminate() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limit, execute: late)
        defer { late.cancel() }
        try? input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        try? input.fileHandleForWriting.close()
        var printed = Data()
        while printed.count < 1 << 16, let more = try? output.fileHandleForReading.read(upToCount: 4096), !more.isEmpty {
            printed.append(more)
        }
        try? output.fileHandleForReading.close()
        ssh.waitUntilExit()
        guard ssh.terminationReason == .exit, ssh.terminationStatus == 0 else {
            throw .failed(.engineUnreachable, message: "ssh")
        }
        return ServedEngine(printed: String(decoding: printed, as: UTF8.self))
    }
}

/// A release's version, ordered as semantic versions are: `0.2.0-beta.1` before `0.2.0`.
struct ReleaseVersion: Comparable {
    private let core: [String]
    private let prerelease: [String]

    init?(_ text: String) {
        let release = text.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let parts = release.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let core = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard core.count == 3, core.allSatisfy({ Self.isNumber($0) }) else { return nil }
        self.core = core.map(String.init)
        prerelease = parts.count == 2 ? parts[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init) : []
    }

    static func < (a: ReleaseVersion, b: ReleaseVersion) -> Bool { a.order(b) == .orderedAscending }
    static func == (a: ReleaseVersion, b: ReleaseVersion) -> Bool { a.order(b) == .orderedSame }

    private func order(_ other: ReleaseVersion) -> ComparisonResult {
        for (a, b) in zip(core, other.core) where Self.order(a, b) != .orderedSame { return Self.order(a, b) }
        if prerelease.isEmpty || other.prerelease.isEmpty {
            return prerelease.isEmpty == other.prerelease.isEmpty ? .orderedSame
                : prerelease.isEmpty ? .orderedDescending : .orderedAscending
        }
        for (a, b) in zip(prerelease, other.prerelease) where Self.order(a, b) != .orderedSame { return Self.order(a, b) }
        return Self.order(prerelease.count, other.prerelease.count)
    }

    private static func isNumber(_ s: some StringProtocol) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// Two parts: numbers by their value, however long, and before any word.
    private static func order(_ a: String, _ b: String) -> ComparisonResult {
        switch (isNumber(a), isNumber(b)) {
        case (true, true):
            let x = a.drop { $0 == "0" }, y = b.drop { $0 == "0" }
            return x.count == y.count ? order(Array(x.utf8), Array(y.utf8)) : order(x.count, y.count)
        case (true, false): return .orderedAscending
        case (false, true): return .orderedDescending
        case (false, false): return order(Array(a.utf8), Array(b.utf8))
        }
    }

    private static func order<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
    }

    private static func order(_ a: [UInt8], _ b: [UInt8]) -> ComparisonResult {
        a.lexicographicallyPrecedes(b) ? .orderedAscending : b.lexicographicallyPrecedes(a) ? .orderedDescending : .orderedSame
    }
}
