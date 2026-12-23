import Darwin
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

    enum CodingKeys: String, CodingKey {
        case name
        case sshTarget = "ssh_target"
        case remoteDataDir = "remote_data_dir"
        case remoteRavinePath = "remote_ravine_path"
        case addedAtNs = "added_at_ns"
        case lastSeenNs = "last_seen_ns"
        case arch
        case os
    }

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

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(sshTarget, forKey: .sshTarget)
        try container.encode(remoteDataDir, forKey: .remoteDataDir)
        try container.encodeIfPresent(remoteRavinePath, forKey: .remoteRavinePath)
        try container.encode(addedAtNs ?? 0, forKey: .addedAtNs)
        try container.encode(lastSeenNs, forKey: .lastSeenNs)
        try container.encode(arch, forKey: .arch)
        try container.encode(os, forKey: .os)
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
        case .full: "Ravine keeps at most \(HostRegistry.hostsMax) servers. Remove one, then try again."
        }
    }
}

/// The remote hosts the app and `ravine` share, in `{data}/hosts.json`:
/// `{"v":1,"hosts":[{"name":…,"ssh_target":…,"remote_data_dir":…,"added_at_ns":…,"last_seen_ns":…}]}`.
/// Every write replaces the file whole (`rename`), mode 0600, its bytes on the disk first: a reader
/// never sees half of it, and a power cut leaves the old list or the new one.
public struct HostRegistry: Sendable {
    public let fileURL: URL

    /// Puts what was written in an open file, or the entries of an open directory, on the disk; false
    /// when it could not. A test puts one that fails in its place.
    var flush: @Sendable (Int32) -> Bool = { fd in
        // Plain `fsync` hands the bytes to the drive, which may keep them in its own cache.
        while fcntl(fd, F_FULLFSYNC) == -1 {
            if errno != EINTR { return false }
        }
        return true
    }

    public init(dataDirectory: String) {
        fileURL = URL(fileURLWithPath: dataDirectory).appendingPathComponent("hosts.json")
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// The longest host name, in bytes: as a computer's alias (`engine/src/ssh/names.zig`).
    public static let nameMax = 32

    /// A host name as `validAlias` takes an alias: 1 to 32 bytes of lowercase letters, digits and
    /// `-`, starting with a letter, so `name.host` holds exactly one dot and no wildcard. Never
    /// `local` or `localhost`, which name this Mac.
    public static func validName(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty, bytes.count <= nameMax, bytes[0] >= 0x61, bytes[0] <= 0x7A else { return false }
        return bytes.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == UInt8(ascii: "-") }
    }

    /// The most servers `ravine` reads: it refuses a file that names more.
    public static let hostsMax = 64

    public static let reservedNames: Set<String> = ["local", "localhost"]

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

    /// The entry as given when it may be registered.
    public static func validate(_ entry: HostEntry) throws(HostRegistryError) {
        if reservedNames.contains(entry.name) { throw .reservedName(entry.name) }
        guard validName(entry.name) else { throw .invalidName(entry.name) }
        guard SSHEndpoint.validTarget(entry.sshTarget) else { throw .invalidSSHTarget(entry.sshTarget) }
        if let dir = entry.remoteDataDir, !SSHEndpoint.validRemoteDataDir(dir) { throw .invalidRemoteDataDir(dir) }
        if let path = entry.remoteRavinePath, !SSHEndpoint.validRemoteDataDir(path) { throw .invalidRemoteDataDir(path) }
    }

    /// Whether `ravine` reads `word` as what a server says it is, such as `x86_64` (`validMeta` in
    /// `engine/src/io/hosts.zig`): it refuses the whole file for any other.
    static func validMeta(_ word: String) -> Bool {
        (1...32).contains(word.utf8.count) && word.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-")
        }
    }

    private struct File: Codable {
        var v: Int
        var hosts: [HostEntry]
    }

    /// Every host, by name. No file is no host; an entry that is not valid is left out.
    /// The servers of the file, without those Ravine does not take.
    public func load() throws(HostRegistryError) -> [HostEntry] { try read().hosts }

    /// The servers of the file, to be written again. A file that names one Ravine does not take is
    /// refused, as `ravine` refuses it: written again without it, what was typed there would be lost.
    private func loadToChange() throws(HostRegistryError) -> [HostEntry] {
        let (hosts, whole) = try read()
        guard whole else { throw .unreadable("it names a server twice, or one that is not a server") }
        return hosts
    }

    /// The servers of the file, by name, and whether they are all it names.
    private func read() throws(HostRegistryError) -> (hosts: [HostEntry], whole: Bool) {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ([], true)
        } catch {
            throw .unreadable(error.localizedDescription)
        }
        let file: File
        do {
            file = try JSONDecoder().decode(File.self, from: data)
        } catch {
            throw .unreadable("it is not a list of servers Ravine can read")
        }
        guard file.v == 1 else { throw .unreadable("version \(file.v)") }
        var seen = Set<String>()
        let taken = file.hosts.filter { (try? Self.validate($0)) != nil && seen.insert($0.name).inserted }
        return (taken.sorted { $0.name < $1.name }, taken.count == file.hosts.count)
    }

    public func save(_ hosts: [HostEntry]) throws(HostRegistryError) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        let kept = hosts.sorted { $0.name < $1.name }.map { host in
            var host = host
            host.arch = host.arch.flatMap { Self.validMeta($0) ? $0 : nil }
            host.os = host.os.flatMap { Self.validMeta($0) ? $0 : nil }
            return host
        }
        do {
            data = try encoder.encode(File(v: 1, hosts: kept))
        } catch {
            throw .writeFailed("encode")
        }
        let dir = fileURL.deletingLastPathComponent()
        let temp = dir.appendingPathComponent(".hosts.json.\(UUID().uuidString)").path
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw .writeFailed(error.localizedDescription)
        }
        func why() -> String { String(cString: strerror(errno)) }
        let fd = Darwin.open(temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .writeFailed(why()) }
        var failure = Self.write(data, to: fd) && flush(fd) ? nil : why()
        if Darwin.close(fd) != 0, failure == nil { failure = why() }
        if failure == nil, rename(temp, fileURL.path) != 0 { failure = why() }
        if let failure {
            unlink(temp)
            throw .writeFailed(failure)
        }
        // The list is the new one from here on, for the app and for `ravine`. Its name is an entry of
        // the directory: when that cannot be put on the disk the save is done all the same, a power
        // cut can bring the old list back, and the next save flushes the directory again.
        let folder = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return }
        defer { _ = Darwin.close(folder) }
        _ = flush(folder)
    }

    private static func write(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var rest = UnsafeRawBufferPointer(rebasing: bytes[...])
            while !rest.isEmpty {
                let n = Darwin.write(fd, rest.baseAddress, rest.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                rest = UnsafeRawBufferPointer(rebasing: rest.dropFirst(n))
            }
            return true
        }
    }

    /// Holds an exclusive advisory lock on `{dir}/.hosts.json.lock`, shared with `ravine`
    /// (`engine/src/io/hosts.zig`), so concurrent load-modify-save cycles never overwrite one another.
    private func withFileLock<T>(_ body: () throws(HostRegistryError) -> T) throws(HostRegistryError) -> T {
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw .writeFailed(error.localizedDescription)
        }
        let lockPath = dir.appendingPathComponent(".hosts.json.lock").path
        let fd = Darwin.open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .writeFailed("lock open") }
        defer { _ = Darwin.close(fd) }
        while true {
            if flock(fd, LOCK_EX) == 0 { break }
            if errno == EINTR { continue }
            throw .writeFailed("lock")
        }
        return try body()
    }

    /// Whether `entry` can be registered beside `hosts`.
    private static func admit(_ entry: HostEntry, beside hosts: [HostEntry]) throws(HostRegistryError) {
        if hosts.contains(where: { $0.name == entry.name }) { throw .duplicate(entry.name) }
        guard hosts.count < hostsMax else { throw .full }
    }

    /// Throws what `add` would now, so that it is known before anything is done on the server.
    public func checkAdding(_ entry: HostEntry) throws(HostRegistryError) {
        try Self.validate(entry)
        try Self.admit(entry, beside: try loadToChange())
    }

    /// Registers `entry`, stamped `addedAtNs` when it has none.
    @discardableResult
    public func add(_ entry: HostEntry, nowNs: Int64) throws(HostRegistryError) -> [HostEntry] {
        try Self.validate(entry)
        return try withFileLock { () throws(HostRegistryError) -> [HostEntry] in
            var hosts = try loadToChange()
            try Self.admit(entry, beside: hosts)
            var stamped = entry
            if stamped.addedAtNs == nil { stamped.addedAtNs = nowNs }
            hosts.append(stamped)
            hosts.sort { $0.name < $1.name }
            try save(hosts)
            return hosts
        }
    }

    @discardableResult
    public func remove(name: String) throws(HostRegistryError) -> [HostEntry] {
        try withFileLock { () throws(HostRegistryError) -> [HostEntry] in
            var hosts = try loadToChange()
            guard let index = hosts.firstIndex(where: { $0.name == name }) else { throw .unknown(name) }
            hosts.remove(at: index)
            try save(hosts)
            return hosts
        }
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
        try withFileLock { () throws(HostRegistryError) -> Bool in
            var hosts = try loadToChange()
            guard let index = hosts.firstIndex(where: { $0.name == name && $0.sshTarget == sshTarget }) else { return false }
            hosts[index].lastSeenNs = nowNs
            if let os, Self.validMeta(os), hosts[index].os?.lowercased() != os.lowercased() { hosts[index].os = os }
            if let arch, Self.validMeta(arch) { hosts[index].arch = arch }
            try save(hosts)
            return true
        }
    }

    /// Updates `remoteRavinePath` for `name`, at `sshTarget`, in `hosts.json` under the registry
    /// lock. An unknown host, or another that has taken the name since, is left alone. Whether the
    /// file was written.
    @discardableResult
    public func updateRemoteRavinePath(name: String, sshTarget: String, path: String) throws(HostRegistryError) -> Bool {
        guard SSHEndpoint.validRemoteDataDir(path) else { throw .invalidRemoteDataDir(path) }
        return try withFileLock { () throws(HostRegistryError) -> Bool in
            var hosts = try loadToChange()
            guard let index = hosts.firstIndex(where: { $0.name == name && $0.sshTarget == sshTarget }) else { return false }
            hosts[index].remoteRavinePath = path
            try save(hosts)
            return true
        }
    }
}
