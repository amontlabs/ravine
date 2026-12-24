import Foundation
import RavineClient

/// Which host's engine something belongs to: this Mac's, or a registered remote host's by name
/// (`multi-host-fleet`).
public enum HostID: Hashable, Sendable, Comparable {
    case local
    case remote(String)

    /// What the app calls the host.
    public var displayName: String {
        switch self {
        case .local: "This Mac"
        case .remote(let name): name
        }
    }

    /// `sentence`, which speaks of this Mac, for something of this host: a server's computer reaches
    /// the server's ports and files, so the sentence names the server. Given before any name is put
    /// in it, so that none is changed.
    public func placed(_ sentence: String) -> String {
        guard isRemote else { return sentence }
        return ["this Mac", "your Mac"].reduce(sentence) { $0.replacingOccurrences(of: $1, with: displayName) }
    }

    public var isRemote: Bool {
        if case .remote = self { return true }
        return false
    }

    /// How a computer of this host is named in `ravine` and in SSH: bare on this Mac, `name.host`
    /// on a remote host, so two hosts' computers of one name never collide.
    public func qualifiedName(_ computer: String) -> String {
        switch self {
        case .local: computer
        case .remote(let host): "\(computer).\(host)"
        }
    }

    /// This Mac first, then remote hosts by name.
    public static func < (a: HostID, b: HostID) -> Bool {
        switch (a, b) {
        case (.local, .local): false
        case (.local, .remote): true
        case (.remote, .local): false
        case (.remote(let x), .remote(let y)): x < y
        }
    }
}

/// One remote host as `{data}/hosts.json` holds it, shared with `ravine` (`engine/src/io/hosts.zig`).
public struct HostEntry: Hashable, Sendable, Codable {
    public var name: String
    public var sshTarget: String
    public var remoteDataDir: String?
    public var remoteRavinePath: String?
    public var addedAtNs: Int64?
    public var lastSeenNs: Int64?
    public var arch: String?
    public var os: String?

    public init(
        name: String,
        sshTarget: String,
        remoteDataDir: String? = nil,
        remoteRavinePath: String? = nil,
        addedAtNs: Int64? = nil,
        lastSeenNs: Int64? = nil,
        arch: String? = nil,
        os: String? = nil
    ) {
        self.name = name
        self.sshTarget = sshTarget
        self.remoteDataDir = remoteDataDir
        self.remoteRavinePath = remoteRavinePath
        self.addedAtNs = addedAtNs
        self.lastSeenNs = lastSeenNs
        self.arch = arch
        self.os = os
    }

    public var id: HostID { .remote(name) }
    public var endpoint: SSHEndpoint {
        SSHEndpoint(sshTarget: sshTarget, remoteDataDir: remoteDataDir, remoteRavinePath: remoteRavinePath)
    }

    public var cachedPlatform: RemotePlatform? {
        guard let os else { return nil }
        switch os.lowercased() {
        case "linux": return .linux
        case "darwin", "mac": return .mac
        default: return .other
        }
    }
}

/// Why a host cannot be registered.
public enum HostRegistryError: Error, Equatable, Sendable, LocalizedError {
    case invalidName(String)
    case reservedName(String)
    case invalidSSHTarget(String)
    case invalidRemoteDataDir(String)
    case duplicate(String)
    case unknown(String)
    case unreadable(String)
    case writeFailed(String)
    /// The list holds as many servers as `ravine` reads.
    case full
    /// Domains end in this name, and the server's computers would hide them from `ssh`.
    case domainEnding(String)
    /// The server's address is the name of a computer of this Mac, which `ssh` would reach instead.
    case computerHere(String)

    public var errorDescription: String? {
        switch self {
        case .invalidName: "A server name is lowercase letters, digits and -, starting with a letter."
        case .reservedName(let n): "\(n) names this Mac."
        case .invalidSSHTarget: "Not an SSH destination."
        case .invalidRemoteDataDir: "Not an absolute path."
        case .duplicate(let n): "\(n) is already added."
        case .unknown(let n): "No server \(n)."
        case .unreadable(let why): "hosts.json is unreadable: \(why)"
        case .writeFailed(let why): "hosts.json was not written: \(why)"
        case .domainEnding(let n):
            "Domains end in .\(n): ssh alice.\(n) would reach the server's computer alice, not the domain. "
                + "Give the server another name, such as \(n)-box."
        case .computerHere(let address):
            "\(address) is a computer of this Mac, and ssh would reach it instead of the server. "
                + "Give the server's full name or its IP address."
        case .full: "Ravine keeps at most \(HostRegistry.hostsMax) servers. Remove one, then try again."
        }
    }
}

/// The remote hosts the app and `ravine` share, in `{data}/hosts.json`. The engine's client library
/// reads, checks and writes the file for both (`engine/src/io/hosts.zig`).
public struct HostRegistry: Sendable {
    private let dataDirectory: String

    public init(dataDirectory: String) {
        self.dataDirectory = dataDirectory
    }

    public var fileURL: URL { URL(fileURLWithPath: dataDirectory).appendingPathComponent("hosts.json") }

    /// The longest host name, in bytes.
    private static let nameMax = 32

    /// The most servers `ravine` reads.
    static let hostsMax = 64

    /// Infers a server name from an SSH destination (`me@devbox.tail.ts.net` -> `devbox`).
    public static func inferName(from target: String) -> String {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostPart = trimmed.split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let firstPart = hostPart.split(separator: ".", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let lower = firstPart.lowercased()
        let mapped = String(lower.unicodeScalars.map { scalar in
            let v = scalar.value
            let ok = (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) || v == 0x2D
            return ok ? Character(scalar) : "-"
        })
        let stripped = mapped.drop { ch in
            guard let ascii = ch.asciiValue else { return true }
            return ascii < 0x61 || ascii > 0x7A
        }
        return String(stripped.prefix(nameMax))
    }

    /// The servers of the file, by name, without those Ravine does not take. No file is no server.
    public func load() throws(HostRegistryError) -> [HostEntry] { try read().hosts }

    /// The servers of the file, by name, and whether they are all it names.
    func read() throws(HostRegistryError) -> (hosts: [HostEntry], whole: Bool) {
        let list: List
        do {
            list = try readHostsFile(List.self, dataDirectory: dataDirectory)
        } catch {
            throw .unreadable(error.userMessage)
        }
        if let refusal = list.error { throw refusal.error(for: HostEntry(name: "", sshTarget: "")) }
        return (list.hosts.sorted { $0.name < $1.name }, list.whole)
    }

    /// Throws what `add` would now, so that it is known before anything is done on the server.
    public func checkAdding(_ entry: HostEntry) throws(HostRegistryError) {
        try change(.check, entry)
    }

    /// Registers `entry`, stamped `nowNs` when it has no `addedAtNs`, and returns it as registered.
    @discardableResult
    public func add(_ entry: HostEntry, nowNs: Int64) throws(HostRegistryError) -> HostEntry {
        var stamped = entry
        stamped.addedAtNs = entry.addedAtNs ?? nowNs
        try change(.add, stamped)
        return stamped
    }

    public func remove(name: String) throws(HostRegistryError) {
        try change(.remove, HostEntry(name: name, sshTarget: ""))
    }

    /// Records that `name`, at `sshTarget`, was reached at `nowNs`, and optionally its
    /// OS/architecture. An unknown host is left alone, and so is another host that has taken the
    /// name since: this is called after the host answered, when it may have been replaced. Whether
    /// the file was written.
    @discardableResult
    public func noteSeen(
        name: String,
        sshTarget: String,
        nowNs: Int64,
        os: String? = nil,
        arch: String? = nil
    ) throws(HostRegistryError) -> Bool {
        try changeIfKnown(.seen, HostEntry(name: name, sshTarget: sshTarget, lastSeenNs: nowNs, arch: arch, os: os))
    }

    /// Keeps what an install said of `name`, at `sshTarget`: where its `ravine` is, and the data
    /// folder its service kept, "" for the default one. What is nil stays as it is. An unknown host,
    /// or another that has taken the name since, is left alone. Whether the file was written.
    @discardableResult
    public func updatePaths(
        name: String, sshTarget: String, ravinePath: String?, keptDataDir: String?
    ) throws(HostRegistryError) -> Bool {
        try changeIfKnown(
            .updatePath, HostEntry(name: name, sshTarget: sshTarget, remoteDataDir: keptDataDir, remoteRavinePath: ravinePath))
    }

    private func changeIfKnown(_ what: Change.What, _ host: HostEntry) throws(HostRegistryError) -> Bool {
        do throws(HostRegistryError) {
            try change(what, host)
            return true
        } catch .unknown {
            return false
        }
    }

    private func change(_ what: Change.What, _ host: HostEntry) throws(HostRegistryError) {
        let outcome: Outcome
        do {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            outcome = try changeHostsFile(
                Outcome.self, dataDirectory: dataDirectory, change: try encoder.encode(Change(change: what, host: host)))
        } catch {
            throw .writeFailed((error as? RavineError)?.userMessage ?? error.localizedDescription)
        }
        if let refusal = outcome.error { throw refusal.error(for: host) }
    }

    /// What `ravine_hosts_read` answers.
    private struct List: Decodable {
        let whole: Bool
        let hosts: [HostEntry]
        let error: Refusal?
    }

    /// What `ravine_hosts_change` takes, and what it answers.
    private struct Change: Encodable {
        enum What: String, Encodable {
            case check, add, remove, seen
            case updatePath = "update_path"
        }

        let change: What
        let host: HostEntry
    }

    private struct Outcome: Decodable {
        let error: Refusal?
    }

    /// Why the list was not read or not changed, as the library names it.
    private enum Refusal: String, Decodable {
        case reservedName = "reserved_name"
        case invalidName = "invalid_name"
        case invalidSSHTarget = "invalid_ssh_target"
        case invalidRemoteDataDir = "invalid_remote_data_dir"
        case invalidRemoteRavinePath = "invalid_remote_ravine_path"
        case duplicate, full, unknown
        case domainEnding = "domain_ending"
        case computerHere = "computer_here"
        case damaged
        case notWhole = "not_whole"
        case readFailed = "read_failed"
        case writeFailed = "write_failed"

        func error(for host: HostEntry) -> HostRegistryError {
            switch self {
            case .reservedName: .reservedName(host.name)
            case .invalidName: .invalidName(host.name)
            case .invalidSSHTarget: .invalidSSHTarget(host.sshTarget)
            case .invalidRemoteDataDir: .invalidRemoteDataDir(host.remoteDataDir ?? "")
            case .invalidRemoteRavinePath: .invalidRemoteDataDir(host.remoteRavinePath ?? "")
            case .duplicate: .duplicate(host.name)
            case .full: .full
            case .unknown: .unknown(host.name)
            case .domainEnding: .domainEnding(host.name)
            case .computerHere: .computerHere(host.sshTarget.split(separator: "@").last.map(String.init) ?? "")
            case .damaged: .unreadable("it is not a list of servers Ravine can read")
            case .notWhole: .unreadable("it names a server twice, or one that is not a server")
            case .readFailed: .unreadable("the file could not be opened")
            case .writeFailed: .writeFailed("the save failed")
            }
        }
    }
}
