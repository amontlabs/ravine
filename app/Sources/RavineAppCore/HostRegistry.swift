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

extension HostEntry {
    public var id: HostID { .remote(name) }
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
    /// The server's address is the name of a computer of a registered server, which `ssh` would reach instead.
    case computerRemote(String)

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
        case .computerRemote(let address):
            "\(address) is a computer of a registered server, and ssh would reach it instead of the server. "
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

    /// The most servers `ravine` reads.
    static let hostsMax = 64

    /// The name offered for the server at `target` (`me@devbox.tail.ts.net` -> `devbox`), one that `add`
    /// takes; empty for none.
    public static func inferName(from target: String) -> String { inferHostName(sshTarget: target) }

    /// The servers of the file, by name, without those Ravine does not take. No file is no server.
    public func load() throws(HostRegistryError) -> [HostEntry] { try read().hosts }

    /// The servers of the file, by name, and whether they are all it names.
    func read() throws(HostRegistryError) -> (hosts: [HostEntry], whole: Bool) {
        let list: HostsList
        do { list = try readHosts(dataDirectory: dataDirectory) } catch { throw .unreadable(error.userMessage) }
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

    private func changeIfKnown(_ change: HostsChange, _ host: HostEntry) throws(HostRegistryError) -> Bool {
        do throws(HostRegistryError) {
            try self.change(change, host)
            return true
        } catch .unknown {
            return false
        }
    }

    private func change(_ change: HostsChange, _ host: HostEntry) throws(HostRegistryError) {
        let refusal: HostsRefusal?
        do { refusal = try changeHosts(change, host, dataDirectory: dataDirectory) } catch { throw .writeFailed(error.userMessage) }
        if let refusal { throw refusal.error(for: host) }
    }
}

extension HostsRefusal {
    fileprivate func error(for host: HostEntry) -> HostRegistryError {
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
        case .computerRemote: .computerRemote(host.sshTarget.split(separator: "@").last.map(String.init) ?? "")
        case .damaged: .unreadable("it is not a list of servers Ravine can read")
        case .notWhole: .unreadable("it names a server twice, or one that is not a server")
        case .readFailed: .unreadable("the file could not be read")
        case .writeFailed: .writeFailed("could not lock or write the file")
        }
    }
}
