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

    public init(
        outcome: ServerCheckOutcome, platform: RemotePlatform = .linux, os: String = "Linux", arch: String = "x86_64",
        distro: String = "", homeDir: String = "", dataDir: String = "",
        kvmOk: Bool = true, kvmDetail: String = "", cowOk: Bool = true, cowDetail: String = "",
        lingerOk: Bool = true, lingerDetail: String = "",
        installedVersion: String? = nil, installedProtocol: UInt16? = nil, installedRavinePath: String? = nil,
        serviceActive: Bool = false, libDirExists: Bool = false, rootCommand: String? = nil,
        installPaths: ServerInstallPaths = ServerInstallPaths(libDir: "~/.local/lib/ravine/", binLink: "~/.local/bin/ravine", serviceUnit: "~/.config/systemd/user/ravine-engine.service")
    ) {
        self.outcome = outcome; self.platform = platform; self.os = os; self.arch = arch; self.distro = distro
        self.homeDir = homeDir; self.dataDir = dataDir; self.kvmOk = kvmOk; self.kvmDetail = kvmDetail
        self.cowOk = cowOk; self.cowDetail = cowDetail; self.lingerOk = lingerOk; self.lingerDetail = lingerDetail
        self.installedVersion = installedVersion; self.installedProtocol = installedProtocol
        self.installedRavinePath = installedRavinePath; self.serviceActive = serviceActive
        self.libDirExists = libDirExists; self.rootCommand = rootCommand; self.installPaths = installPaths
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

/// Probes a remote server over SSH without changing anything on it (`ravine_server_check`).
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
