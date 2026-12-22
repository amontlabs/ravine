internal import CRavineClient
import Foundation

/// Built Ravine release version and wire protocol versions spoken by this library (`ravine_version_info`).
public struct RavineVersionInfo: Equatable, Sendable, Decodable {
    public let version: String
    public let protocolVersion: UInt16
    public let minProtocol: UInt16
    public let versions: [UInt16]

    enum CodingKeys: String, CodingKey {
        case version, minProtocol, versions
        case protocolVersion = "protocol"
    }

    public init(version: String, protocolVersion: UInt16, minProtocol: UInt16, versions: [UInt16]) {
        self.version = version
        self.protocolVersion = protocolVersion
        self.minProtocol = minProtocol
        self.versions = versions
    }
}

/// Reads the built Ravine version and supported wire protocol versions (`ravine_version_info`).
public func readRavineVersionInfo() throws(RavineError) -> RavineVersionInfo {
    var out = emptyBuf
    return try decodeLooseJSON(RavineVersionInfo.self, status: ravine_version_info(&out), out: &out, failureMessage: "unreadable version info")
}

public enum ServerCheckOutcome: String, Codable, Equatable, Sendable {
    case unreachable, ready, installed
    case rootNeeded = "root_needed", olderInstalled = "older_installed", newerInstalled = "newer_installed", unsupportedPlatform = "unsupported_platform"
}

public struct ServerInstallPaths: Codable, Equatable, Sendable {
    public let libDir, binLink, serviceUnit: String
    public init(libDir: String, binLink: String, serviceUnit: String) {
        self.libDir = libDir; self.binLink = binLink; self.serviceUnit = serviceUnit
    }
}

public struct ServerCheckResult: Equatable, Sendable, Decodable {
    public let outcome: ServerCheckOutcome
    public let platform: RemotePlatform
    public let os, arch, distro, homeDir, dataDir: String
    public let kvmOk: Bool; public let kvmDetail: String
    public let cowOk: Bool; public let cowDetail: String
    public let lingerOk: Bool; public let lingerDetail: String
    public let installedVersion: String?; public let installedProtocol: UInt16?; public let installedRavinePath: String?
    public let serviceActive, libDirExists: Bool
    public let rootCommand: String?
    public let installPaths: ServerInstallPaths
    /// Whether the version is that of the engine the server runs. When nothing told which it runs,
    /// what is installed is no ground to update it: it can be a newer one.
    public let tellsRunningEngine: Bool

    private enum CodingKeys: String, CodingKey {
        case outcome, platform, os, arch, distro, homeDir, dataDir, kvmOk, kvmDetail, cowOk, cowDetail, lingerOk
        case lingerDetail, installedVersion, installedProtocol, installedRavinePath, serviceActive, libDirExists
        case rootCommand, installPaths
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            outcome: try c.decode(ServerCheckOutcome.self, forKey: .outcome),
            platform: try c.decode(RemotePlatform.self, forKey: .platform),
            os: try c.decode(String.self, forKey: .os), arch: try c.decode(String.self, forKey: .arch),
            distro: try c.decode(String.self, forKey: .distro), homeDir: try c.decode(String.self, forKey: .homeDir),
            dataDir: try c.decode(String.self, forKey: .dataDir),
            kvmOk: try c.decode(Bool.self, forKey: .kvmOk), kvmDetail: try c.decode(String.self, forKey: .kvmDetail),
            cowOk: try c.decode(Bool.self, forKey: .cowOk), cowDetail: try c.decode(String.self, forKey: .cowDetail),
            lingerOk: try c.decode(Bool.self, forKey: .lingerOk),
            lingerDetail: try c.decode(String.self, forKey: .lingerDetail),
            installedVersion: try c.decodeIfPresent(String.self, forKey: .installedVersion),
            installedProtocol: try c.decodeIfPresent(UInt16.self, forKey: .installedProtocol),
            installedRavinePath: try c.decodeIfPresent(String.self, forKey: .installedRavinePath),
            serviceActive: try c.decode(Bool.self, forKey: .serviceActive),
            libDirExists: try c.decode(Bool.self, forKey: .libDirExists),
            rootCommand: try c.decodeIfPresent(String.self, forKey: .rootCommand),
            installPaths: try c.decode(ServerInstallPaths.self, forKey: .installPaths))
    }

    public init(
        outcome: ServerCheckOutcome, platform: RemotePlatform = .linux, os: String = "Linux", arch: String = "x86_64",
        distro: String = "", homeDir: String = "", dataDir: String = "",
        kvmOk: Bool = true, kvmDetail: String = "", cowOk: Bool = true, cowDetail: String = "",
        lingerOk: Bool = true, lingerDetail: String = "",
        installedVersion: String? = nil, installedProtocol: UInt16? = nil, installedRavinePath: String? = nil,
        serviceActive: Bool = false, libDirExists: Bool = false, rootCommand: String? = nil,
        installPaths: ServerInstallPaths = ServerInstallPaths(libDir: "~/.local/lib/ravine/", binLink: "~/.local/bin/ravine", serviceUnit: "~/.config/systemd/user/ravine-engine.service"),
        tellsRunningEngine: Bool = true
    ) {
        self.outcome = outcome; self.platform = platform; self.os = os; self.arch = arch; self.distro = distro
        self.homeDir = homeDir; self.dataDir = dataDir; self.kvmOk = kvmOk; self.kvmDetail = kvmDetail
        self.cowOk = cowOk; self.cowDetail = cowDetail; self.lingerOk = lingerOk; self.lingerDetail = lingerDetail
        self.installedVersion = installedVersion; self.installedProtocol = installedProtocol
        self.installedRavinePath = installedRavinePath; self.serviceActive = serviceActive
        self.libDirExists = libDirExists; self.rootCommand = rootCommand; self.installPaths = installPaths
        self.tellsRunningEngine = tellsRunningEngine
    }

    /// Whether an engine runs there as a service and nothing tells its release. The service can be the
    /// person's own and its engine a newer one: nothing is installed over it.
    public var hidesRunningEngine: Bool { serviceActive && !tellsRunningEngine }

    /// How a release and its protocol stand to those of `mine`; nil when the version does not read.
    static func relation(_ version: String, protocol spoken: UInt16?, to mine: RavineVersionInfo) -> ComparisonResult? {
        if let spoken, spoken > mine.protocolVersion { return .orderedDescending }
        if let spoken, spoken < mine.minProtocol { return .orderedAscending }
        guard let a = ReleaseVersion(version), let b = ReleaseVersion(mine.version) else { return nil }
        if a != b { return a < b ? .orderedAscending : .orderedDescending }
        return spoken.map { $0 < mine.protocolVersion } == true ? .orderedAscending : .orderedSame
    }

    /// Whether the server is known to run an older release than `version`, also when it needs root
    /// before it can be updated.
    public func runsOlder(than version: String) -> Bool {
        guard tellsRunningEngine else { return false }
        if outcome == .olderInstalled { return true }
        guard outcome == .rootNeeded, let installedVersion, let built = try? readRavineVersionInfo() else { return false }
        let mine = RavineVersionInfo(
            version: version, protocolVersion: built.protocolVersion, minProtocol: built.minProtocol, versions: built.versions)
        return Self.relation(installedVersion, protocol: installedProtocol, to: mine) == .orderedAscending
    }

    /// This check, by the engine the server runs instead of the first `ravine` in its path. It is
    /// newer as soon as one of the two is: an install would replace both.
    func served(by engine: ServedEngine?, mine: RavineVersionInfo) -> ServerCheckResult {
        guard let engine, let relation = Self.relation(engine.version, protocol: engine.protocolVersion, to: mine) else {
            return with(outcome, installedVersion, installedProtocol, installedRavinePath, tellsRunningEngine: false)
        }
        if outcome == .newerInstalled { return self }
        let ready = kvmOk && cowOk && lingerOk
        let shown: ServerCheckOutcome = switch (outcome, relation) {
        case (_, .orderedDescending): .newerInstalled
        case (.olderInstalled, .orderedSame), (.ready, .orderedSame): .installed
        case (.rootNeeded, .orderedSame) where serviceActive: .installed
        case (.installed, .orderedAscending): ready ? .olderInstalled : .rootNeeded
        case (.ready, .orderedAscending): .olderInstalled
        default: outcome
        }
        return with(
            shown, engine.version, engine.protocolVersion, installedRavinePath ?? engine.ravinePath, tellsRunningEngine: true)
    }

    func with(rootCommand: String?) -> ServerCheckResult {
        with(outcome, installedVersion, installedProtocol, installedRavinePath, tellsRunningEngine: tellsRunningEngine, rootCommand)
    }

    private func with(
        _ outcome: ServerCheckOutcome, _ version: String?, _ spoken: UInt16?, _ ravinePath: String?, tellsRunningEngine: Bool,
        _ command: String? = nil
    ) -> ServerCheckResult {
        ServerCheckResult(
            outcome: outcome, platform: platform, os: os, arch: arch, distro: distro, homeDir: homeDir, dataDir: dataDir,
            kvmOk: kvmOk, kvmDetail: kvmDetail, cowOk: cowOk, cowDetail: cowDetail, lingerOk: lingerOk,
            lingerDetail: lingerDetail, installedVersion: version, installedProtocol: spoken,
            installedRavinePath: ravinePath, serviceActive: serviceActive, libDirExists: libDirExists,
            rootCommand: command ?? rootCommand, installPaths: installPaths, tellsRunningEngine: tellsRunningEngine)
    }
}

public enum ServerInstallPhase: String, Equatable, Sendable { case programs, runtime, service }

public struct ServerInstallProgress: Equatable, Sendable {
    public let phase: ServerInstallPhase; public let bytesSent, bytesTotal: UInt64
    public init(phase: ServerInstallPhase, bytesSent: UInt64, bytesTotal: UInt64) {
        self.phase = phase; self.bytesSent = bytesSent; self.bytesTotal = bytesTotal
    }
}

public enum ServerInstallOutcome: String, Codable, Equatable, Sendable {
    case ok, unreachable, failed
    case hashMismatch = "hash_mismatch", serviceStartFailed = "service_start_failed"
}

public struct ServerInstallResult: Equatable, Sendable, Decodable {
    public let outcome: ServerInstallOutcome
    public let remoteRavinePath, remoteDataDir, failedFile, journalCommand, detail: String?

    public init(
        outcome: ServerInstallOutcome, remoteRavinePath: String? = nil, remoteDataDir: String? = nil,
        failedFile: String? = nil, journalCommand: String? = nil, detail: String? = nil
    ) {
        self.outcome = outcome; self.remoteRavinePath = remoteRavinePath; self.remoteDataDir = remoteDataDir
        self.failedFile = failedFile; self.journalCommand = journalCommand; self.detail = detail
    }
}

public enum ServerUninstallOutcome: String, Codable, Equatable, Sendable { case ok, unreachable, failed }

public struct ServerUninstallResult: Equatable, Sendable, Decodable {
    public let outcome: ServerUninstallOutcome
    public let keptDataDir: String?
    public let removedService, removedBin, removedLib: Bool

    public init(outcome: ServerUninstallOutcome, keptDataDir: String? = nil, removedService: Bool = false, removedBin: Bool = false, removedLib: Bool = false) {
        self.outcome = outcome; self.keptDataDir = keptDataDir
        self.removedService = removedService; self.removedBin = removedBin; self.removedLib = removedLib
    }
}

/// Probes a remote server over SSH without changing anything on it (`ravine_server_check`), then asks
/// a Linux server which release its service starts, also when the service is stopped or waits for its
/// restart, or no `ravine` is in the path.
public func checkServer(sshTarget: String, remoteDataDir: String? = nil, localVersion: String? = nil, sshPath: String? = nil) throws(RavineError) -> ServerCheckResult {
    func ask(_ version: String?) throws(RavineError) -> ServerCheckResult {
        var out = emptyBuf
        let status = withRavineStr(sshTarget) { t in
            withOptionalRavineStr(remoteDataDir) { d in
                withOptionalRavineStr(version) { v in withOptionalRavineStr(sshPath) { ravine_server_check(t, d, v, $0, &out) } }
            }
        }
        return try decodeLooseJSON(ServerCheckResult.self, status: status, out: &out, failureMessage: "unreadable server check answer")
    }
    let check = try ask(localVersion)
    guard check.platform == .linux, check.outcome != .unsupportedPlatform, check.outcome != .unreachable else { return check }
    let built = try readRavineVersionInfo()
    let mine = RavineVersionInfo(
        version: localVersion ?? built.version, protocolVersion: built.protocolVersion,
        minProtocol: built.minProtocol, versions: built.versions)
    let served = check.served(by: try ServedEngine.read(sshTarget: sshTarget, sshPath: sshPath), mine: mine)
    guard served.outcome == .rootNeeded, check.outcome == .installed else { return served }
    // Of a server that has this release in its path no root command is given, though the engine it runs
    // is older. It is the one given to a Mac with a release above any.
    let above = try ask("999999.0.0")
    return above.outcome == .rootNeeded ? served.with(rootCommand: above.rootCommand) : served
}

private final class ServerInstallProgressBox: @unchecked Sendable {
    let onProgress: @Sendable (ServerInstallProgress) -> Void
    init(_ onProgress: @escaping @Sendable (ServerInstallProgress) -> Void) { self.onProgress = onProgress }
}

private let serverInstallProgressTrampoline: RavineProgressCb = { ctx, phasePtr, bytesSent, bytesTotal in
    guard let ctx, let phasePtr, let phase = ServerInstallPhase(rawValue: String(cString: phasePtr)) else { return }
    Unmanaged<ServerInstallProgressBox>.fromOpaque(ctx).takeUnretainedValue()
        .onProgress(ServerInstallProgress(phase: phase, bytesSent: bytesSent, bytesTotal: bytesTotal))
}

/// Pushes and verifies the bundled Linux server files over SSH (`ravine_server_install`).
public func installServer(
    sshTarget: String, remoteDataDir: String? = nil, version: String? = nil,
    bundleDirectory: String, sshPath: String? = nil, onProgress: (@Sendable (ServerInstallProgress) -> Void)? = nil
) throws(RavineError) -> ServerInstallResult {
    var out = emptyBuf
    let box = onProgress.map(ServerInstallProgressBox.init)
    let status = withExtendedLifetime(box) {
        withRavineStrs([sshTarget, bundleDirectory]) { s in
            withOptionalRavineStr(remoteDataDir) { d in
                withOptionalRavineStr(version) { v in
                    withOptionalRavineStr(sshPath) {
                        ravine_server_install(s[0], d, v, s[1], $0, box != nil ? serverInstallProgressTrampoline : nil, box.map { Unmanaged.passUnretained($0).toOpaque() }, &out)
                    }
                }
            }
        }
    }
    return try decodeLooseJSON(ServerInstallResult.self, status: status, out: &out, failureMessage: "unreadable server install answer")
}

/// Removes Ravine's user-owned install paths on a remote Linux server (`ravine_server_uninstall`).
public func uninstallServer(sshTarget: String, remoteDataDir: String? = nil, sshPath: String? = nil) throws(RavineError) -> ServerUninstallResult {
    var out = emptyBuf
    let status = withRavineStr(sshTarget) { t in
        withOptionalRavineStr(remoteDataDir) { d in withOptionalRavineStr(sshPath) { ravine_server_uninstall(t, d, $0, &out) } }
    }
    return try decodeLooseJSON(ServerUninstallResult.self, status: status, out: &out, failureMessage: "unreadable server uninstall answer")
}
