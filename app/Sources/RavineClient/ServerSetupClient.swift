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

/// How a server's release stands to this Mac's.
public enum ServerRelation: String, Codable, Equatable, Sendable { case older, same, newer }

/// A server's own words on one line of the app: what does not print is shown as `?`.
private func plain(_ said: String) -> String {
    String(String.UnicodeScalarView(said.unicodeScalars.map {
        $0.properties.generalCategory == .control || $0.properties.generalCategory == .format ? "?" : $0
    }))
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
    /// Whether an install refuses the server, as which release its service starts cannot be read. It can
    /// be stopped.
    public let engineUnknown: Bool
    /// Whether the engine the service starts has the data folder that was asked for, or with none asked
    /// for one it can keep. One that has not does not run what was asked for, though its release be this
    /// Mac's.
    public let servesDataDir: Bool
    /// The data folder of the service, when none was asked for and it is not the default one: an install
    /// keeps it, and the server is reached by it.
    public let keptDataDir: String?
    /// The data folder of the service, when another was asked for: its computers stay there, and are no
    /// longer listed once an install gave the service the other.
    public let leftDataDir: String?
    /// How the server's release stands to this Mac's; nil when it has none, or one it does not tell.
    public let relation: ServerRelation?
    /// An install was cut there. The next one ends it, or puts back what ran before: until then a
    /// server with this release or a newer one is said to be `olderInstalled`.
    public let cutInstall: Bool

    private enum CodingKeys: String, CodingKey {
        case outcome, platform, os, arch, distro, homeDir, dataDir, kvmOk, kvmDetail, cowOk, cowDetail, lingerOk
        case lingerDetail, installedVersion, installedProtocol, installedRavinePath, serviceActive, libDirExists
        case rootCommand, installPaths, tellsRunningEngine, engineUnknown, servesDataDir, keptDataDir, leftDataDir, relation, cutInstall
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
            installedRavinePath: try c.decodeIfPresent(String.self, forKey: .installedRavinePath).map(plain),
            serviceActive: try c.decode(Bool.self, forKey: .serviceActive),
            libDirExists: try c.decode(Bool.self, forKey: .libDirExists),
            rootCommand: try c.decodeIfPresent(String.self, forKey: .rootCommand),
            installPaths: try c.decode(ServerInstallPaths.self, forKey: .installPaths),
            tellsRunningEngine: try c.decodeIfPresent(Bool.self, forKey: .tellsRunningEngine) ?? true,
            engineUnknown: try c.decodeIfPresent(Bool.self, forKey: .engineUnknown) ?? false,
            servesDataDir: try c.decodeIfPresent(Bool.self, forKey: .servesDataDir) ?? true,
            keptDataDir: try c.decodeIfPresent(String.self, forKey: .keptDataDir),
            leftDataDir: try c.decodeIfPresent(String.self, forKey: .leftDataDir).map(plain),
            relation: try c.decodeIfPresent(ServerRelation.self, forKey: .relation),
            cutInstall: try c.decodeIfPresent(Bool.self, forKey: .cutInstall) ?? false)
    }

    public init(
        outcome: ServerCheckOutcome, platform: RemotePlatform = .linux, os: String = "Linux", arch: String = "x86_64",
        distro: String = "", homeDir: String = "", dataDir: String = "",
        kvmOk: Bool = true, kvmDetail: String = "", cowOk: Bool = true, cowDetail: String = "",
        lingerOk: Bool = true, lingerDetail: String = "",
        installedVersion: String? = nil, installedProtocol: UInt16? = nil, installedRavinePath: String? = nil,
        serviceActive: Bool = false, libDirExists: Bool = false, rootCommand: String? = nil,
        installPaths: ServerInstallPaths = ServerInstallPaths(libDir: "~/.local/lib/ravine/", binLink: "~/.local/bin/ravine", serviceUnit: "~/.config/systemd/user/ravine-engine.service"),
        tellsRunningEngine: Bool = true, engineUnknown: Bool = false, servesDataDir: Bool = true,
        keptDataDir: String? = nil, leftDataDir: String? = nil, relation: ServerRelation? = nil,
        cutInstall: Bool = false
    ) {
        self.outcome = outcome; self.platform = platform; self.os = os; self.arch = arch; self.distro = distro
        self.homeDir = homeDir; self.dataDir = dataDir; self.kvmOk = kvmOk; self.kvmDetail = kvmDetail
        self.cowOk = cowOk; self.cowDetail = cowDetail; self.lingerOk = lingerOk; self.lingerDetail = lingerDetail
        self.installedVersion = installedVersion; self.installedProtocol = installedProtocol
        self.installedRavinePath = installedRavinePath; self.serviceActive = serviceActive
        self.libDirExists = libDirExists; self.rootCommand = rootCommand; self.installPaths = installPaths
        self.tellsRunningEngine = tellsRunningEngine; self.engineUnknown = engineUnknown; self.servesDataDir = servesDataDir
        self.keptDataDir = keptDataDir; self.leftDataDir = leftDataDir
        self.relation = relation; self.cutInstall = cutInstall
    }

    /// Whether an engine is there as a service and nothing tells its release. The service can be the
    /// person's own and its engine a newer one: nothing is installed over it.
    public var hidesEngine: Bool { engineUnknown || (serviceActive && !tellsRunningEngine) }

    /// Whether the server runs this Mac's release with the data folder that was asked for: nothing is
    /// installed then.
    public var runsAsAsked: Bool { outcome == .installed && servesDataDir }

    /// This check, of a server that turned out to have the newer release `version`.
    public func newer(_ version: String?) -> ServerCheckResult {
        ServerCheckResult(
            outcome: .newerInstalled, platform: platform, os: os, arch: arch, distro: distro, homeDir: homeDir, dataDir: dataDir,
            kvmOk: kvmOk, kvmDetail: kvmDetail, cowOk: cowOk, cowDetail: cowDetail, lingerOk: lingerOk, lingerDetail: lingerDetail,
            installedVersion: version, installedRavinePath: installedRavinePath, serviceActive: serviceActive,
            libDirExists: libDirExists, installPaths: installPaths, relation: .newer)
    }

    /// Whether the server is known to run an older release than this Mac's, also when it needs root
    /// before it can be updated.
    public var runsOlder: Bool {
        guard tellsRunningEngine || cutInstall else { return false }
        return outcome == .olderInstalled || (outcome == .rootNeeded && relation == .older)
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

/// Why an install did not do what it was asked, as `ravine_client.h` names it. Its `detail` says it.
public enum ServerInstallReason: String, Equatable, Sendable {
    case busy, unfinished
    case newerInstalled = "newer_installed", engineUnknown = "engine_unknown", changedMeanwhile = "changed_meanwhile"
    case noFlock = "no_flock", noSystemd = "no_systemd", wrongFiles = "wrong_files"
    case fileInWay = "file_in_way", diskFull = "disk_full", tarFailed = "tar_failed", badManifest = "bad_manifest", missingArgs = "missing_args"
    case wentBack = "went_back", noneRuns = "none_runs", systemdFailed = "systemd_failed", stillStarting = "still_starting", puttingBack = "putting_back"
}

public struct ServerInstallResult: Equatable, Sendable, Decodable {
    public let outcome: ServerInstallOutcome
    public let remoteRavinePath, remoteDataDir, failedFile, journalCommand, detail: String?
    public let reason: ServerInstallReason?
    /// The release the server has instead, when the reason is about one.
    public let foundVersion: String?
    /// The data folder the service had and keeps, as none was asked for: empty for the default one, nil
    /// when it had none.
    public let keptDataDir: String?

    private enum CodingKeys: String, CodingKey {
        case keptDataDir
        case outcome, remoteRavinePath, remoteDataDir, failedFile, journalCommand, detail, reason, foundVersion
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            outcome: try c.decode(ServerInstallOutcome.self, forKey: .outcome),
            remoteRavinePath: try c.decodeIfPresent(String.self, forKey: .remoteRavinePath),
            remoteDataDir: try c.decodeIfPresent(String.self, forKey: .remoteDataDir),
            failedFile: try c.decodeIfPresent(String.self, forKey: .failedFile),
            journalCommand: try c.decodeIfPresent(String.self, forKey: .journalCommand),
            detail: try c.decodeIfPresent(String.self, forKey: .detail).map(plain),
            reason: try c.decodeIfPresent(String.self, forKey: .reason).flatMap(ServerInstallReason.init),
            foundVersion: try c.decodeIfPresent(String.self, forKey: .foundVersion),
            keptDataDir: try c.decodeIfPresent(String.self, forKey: .keptDataDir))
    }

    public init(
        outcome: ServerInstallOutcome, remoteRavinePath: String? = nil, remoteDataDir: String? = nil,
        failedFile: String? = nil, journalCommand: String? = nil, detail: String? = nil,
        reason: ServerInstallReason? = nil, foundVersion: String? = nil, keptDataDir: String? = nil
    ) {
        self.outcome = outcome; self.remoteRavinePath = remoteRavinePath; self.remoteDataDir = remoteDataDir
        self.failedFile = failedFile; self.journalCommand = journalCommand; self.detail = detail
        self.reason = reason; self.foundVersion = foundVersion; self.keptDataDir = keptDataDir
    }
}

public enum ServerUninstallOutcome: String, Codable, Equatable, Sendable { case ok, unreachable, failed }

public struct ServerUninstallResult: Equatable, Sendable, Decodable {
    public let outcome: ServerUninstallOutcome
    public let keptDataDir: String?
    public let removedService, removedBin, removedLib: Bool
    /// Why it failed, in the server's sentence; nil when it said nothing of it.
    public let detail: String?

    private enum CodingKeys: String, CodingKey { case outcome, keptDataDir, removedService, removedBin, removedLib, detail }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            outcome: try c.decode(ServerUninstallOutcome.self, forKey: .outcome),
            keptDataDir: try c.decodeIfPresent(String.self, forKey: .keptDataDir),
            removedService: try c.decode(Bool.self, forKey: .removedService),
            removedBin: try c.decode(Bool.self, forKey: .removedBin), removedLib: try c.decode(Bool.self, forKey: .removedLib),
            detail: try c.decodeIfPresent(String.self, forKey: .detail).map(plain))
    }

    public init(
        outcome: ServerUninstallOutcome, keptDataDir: String? = nil, removedService: Bool = false, removedBin: Bool = false,
        removedLib: Bool = false, detail: String? = nil
    ) {
        self.outcome = outcome; self.keptDataDir = keptDataDir
        self.removedService = removedService; self.removedBin = removedBin; self.removedLib = removedLib
        self.detail = detail
    }
}

/// Probes a remote server over SSH without changing anything on it (`ravine_server_check`). Its
/// release is that of the engine its service starts, also when the service is stopped or waits for its
/// restart, or no `ravine` is in the path.
public func checkServer(sshTarget: String, remoteDataDir: String? = nil, localVersion: String? = nil, sshPath: String? = nil) throws(RavineError) -> ServerCheckResult {
    var out = emptyBuf
    let status = withRavineStr(sshTarget) { t in
        withOptionalRavineStr(remoteDataDir) { d in
            withOptionalRavineStr(localVersion) { v in withOptionalRavineStr(sshPath) { ravine_server_check(t, d, v, $0, &out) } }
        }
    }
    return try decodeLooseJSON(ServerCheckResult.self, status: status, out: &out, failureMessage: "unreadable server check answer")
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
