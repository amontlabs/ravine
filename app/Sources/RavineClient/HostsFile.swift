internal import CRavineClient
import Foundation

// The list of servers of a data directory, `hosts.json`, which `ravine` keeps too: read, checked and written
// by the engine's client library (`engine/src/io/hosts.zig`). None of it needs a started library.

/// One server as `hosts.json` holds it.
public struct HostEntry: Hashable, Sendable, Codable {
    public var name: String
    public var sshTarget: String
    public var remoteDataDir: String?
    public var remoteRavinePath: String?
    public var addedAtNs: Int64?
    public var lastSeenNs: Int64?
    public var arch: String?
    public var os: String?

    /// The keys of the file.
    private enum CodingKeys: String, CodingKey {
        case name
        case sshTarget = "ssh_target"
        case remoteDataDir = "remote_data_dir"
        case remoteRavinePath = "remote_ravine_path"
        case addedAtNs = "added_at_ns"
        case lastSeenNs = "last_seen_ns"
        case arch, os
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

/// Why the list was not read or not changed, as the library names it.
public enum HostsRefusal: String, Sendable, Decodable {
    case reservedName = "reserved_name"
    case invalidName = "invalid_name"
    case invalidSSHTarget = "invalid_ssh_target"
    case invalidRemoteDataDir = "invalid_remote_data_dir"
    case invalidRemoteRavinePath = "invalid_remote_ravine_path"
    case duplicate, full, unknown
    case domainEnding = "domain_ending"
    case computerHere = "computer_here"
    case computerRemote = "computer_remote"
    case damaged
    case notWhole = "not_whole"
    case readFailed = "read_failed"
    case writeFailed = "write_failed"
}

/// What `ravine_hosts_read` answers.
public struct HostsList: Sendable, Decodable {
    /// Whether `hosts` are all the servers the file names.
    public let whole: Bool
    public let hosts: [HostEntry]
    public let error: HostsRefusal?
}

/// What `ravine_hosts_change` is asked for.
public enum HostsChange: String, Sendable, Encodable {
    case check, add, remove, seen
    case updatePath = "update_path"
}

public func readHosts(dataDirectory: String) throws(RavineError) -> HostsList {
    var out = emptyBuf
    let status = withRavineStr(dataDirectory) { ravine_hosts_read($0, &out) }
    return try decodeLooseJSON(
        HostsList.self, status: status, out: &out, failureMessage: "unreadable list of servers", decoder: JSONDecoder())
}

/// Carries out `change` of `host`, waiting for `ravine` to be done with the list. Why it was refused; nil
/// once done.
public func changeHosts(_ change: HostsChange, _ host: HostEntry, dataDirectory: String) throws(RavineError) -> HostsRefusal? {
    struct Request: Encodable {
        let change: HostsChange
        let host: HostEntry
    }
    struct Answer: Decodable { let error: HostsRefusal? }
    let request: Data
    do { request = try JSONEncoder().encode(Request(change: change, host: host)) } catch {
        throw .failed(.invalidInput, message: "a server that is no JSON")
    }
    var out = emptyBuf
    let status = withRavineStr(dataDirectory) { data in withRavineStr(request) { ravine_hosts_change(data, $0, &out) } }
    return try decodeLooseJSON(
        Answer.self, status: status, out: &out, failureMessage: "unreadable answer to a change of the servers", decoder: JSONDecoder()).error
}

/// The name to offer for the server at `sshTarget`, as `ravine_hosts_infer_name` gives it; empty for none.
public func inferHostName(sshTarget: String) -> String {
    var out = emptyBuf
    let status = withRavineStr(sshTarget) { ravine_hosts_infer_name($0, &out) }
    var message = status.message
    _ = consumeBuffer(&message)
    return String(decoding: consumeBuffer(&out), as: UTF8.self)
}
