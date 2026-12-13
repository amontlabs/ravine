internal import CRavineClient
import Foundation

/// Built Ravine release version and wire protocol versions spoken by this library (`ravine_version_info`).
public struct RavineVersionInfo: Equatable, Sendable, Decodable {
    public let version: String
    public let protocolVersion: UInt16
    public let minProtocol: UInt16
    public let versions: [UInt16]

    enum CodingKeys: String, CodingKey {
        case version
        case protocolVersion = "protocol"
        case minProtocol = "min_protocol"
        case versions
    }

    public init(version: String, protocolVersion: UInt16, minProtocol: UInt16, versions: [UInt16]) {
        self.version = version
        self.protocolVersion = protocolVersion
        self.minProtocol = minProtocol
        self.versions = versions
    }
}

/// Reads the built Ravine version and supported wire protocol versions (`ravine_version_info`).
/// Needs no engine and no started library.
public func readRavineVersionInfo() throws(RavineError) -> RavineVersionInfo {
    var out = emptyBuf
    let status = ravine_version_info(&out)
    return try decodeLooseJSON(
        RavineVersionInfo.self,
        status: status,
        out: &out,
        failureMessage: "unreadable version info")
}

/// What a read-only check of a remote server found (`ravine_server_check`).
public enum ServerCheckOutcome: String, Codable, Equatable, Sendable {
    case unreachable
    case rootNeeded = "root_needed"
    case ready
    case installed
    case olderInstalled = "older_installed"
    case newerInstalled = "newer_installed"
    case unsupportedPlatform = "unsupported_platform"
}

/// The three fixed user-owned install paths on a Linux server.
public struct ServerInstallPaths: Codable, Equatable, Sendable {
    public let libDir: String
    public let binLink: String
    public let serviceUnit: String

    enum CodingKeys: String, CodingKey {
        case libDir = "lib_dir"
        case binLink = "bin_link"
        case serviceUnit = "service_unit"
    }

    public init(libDir: String, binLink: String, serviceUnit: String) {
        self.libDir = libDir
        self.binLink = binLink
        self.serviceUnit = serviceUnit
    }
}

/// Read-only probe result for a remote server (`ravine_server_check`).
public struct ServerCheckResult: Equatable, Sendable, Decodable {
    public let outcome: ServerCheckOutcome
    public let platform: RemotePlatform
    public let os: String
    public let arch: String
    public let distro: String
    public let homeDir: String
    public let dataDir: String
    public let kvmOk: Bool
    public let kvmDetail: String
    public let cowOk: Bool
    public let cowDetail: String
    public let lingerOk: Bool
    public let lingerDetail: String
    public let installedVersion: String?
    public let installedProtocol: UInt16?
    public let installedRavinePath: String?
    public let serviceActive: Bool
    public let libDirExists: Bool
    public let rootCommand: String?
    public let installPaths: ServerInstallPaths

    enum CodingKeys: String, CodingKey {
        case outcome
        case platform
        case os
        case arch
        case distro
        case homeDir = "home_dir"
        case dataDir = "data_dir"
        case kvmOk = "kvm_ok"
        case kvmDetail = "kvm_detail"
        case cowOk = "cow_ok"
        case cowDetail = "cow_detail"
        case lingerOk = "linger_ok"
        case lingerDetail = "linger_detail"
        case installedVersion = "installed_version"
        case installedProtocol = "installed_protocol"
        case installedRavinePath = "installed_ravine_path"
        case serviceActive = "service_active"
        case libDirExists = "lib_dir_exists"
        case rootCommand = "root_command"
        case installPaths = "install_paths"
    }

    public init(
        outcome: ServerCheckOutcome,
        platform: RemotePlatform = .linux,
        os: String = "Linux",
        arch: String = "x86_64",
        distro: String = "",
        homeDir: String = "",
        dataDir: String = "",
        kvmOk: Bool = true,
        kvmDetail: String = "",
        cowOk: Bool = true,
        cowDetail: String = "",
        lingerOk: Bool = true,
        lingerDetail: String = "",
        installedVersion: String? = nil,
        installedProtocol: UInt16? = nil,
        installedRavinePath: String? = nil,
        serviceActive: Bool = false,
        libDirExists: Bool = false,
        rootCommand: String? = nil,
        installPaths: ServerInstallPaths = ServerInstallPaths(
            libDir: "~/.local/lib/ravine/",
            binLink: "~/.local/bin/ravine",
            serviceUnit: "~/.config/systemd/user/ravine-engine.service")
    ) {
        self.outcome = outcome
        self.platform = platform
        self.os = os
        self.arch = arch
        self.distro = distro
        self.homeDir = homeDir
        self.dataDir = dataDir
        self.kvmOk = kvmOk
        self.kvmDetail = kvmDetail
        self.cowOk = cowOk
        self.cowDetail = cowDetail
        self.lingerOk = lingerOk
        self.lingerDetail = lingerDetail
        self.installedVersion = installedVersion
        self.installedProtocol = installedProtocol
        self.installedRavinePath = installedRavinePath
        self.serviceActive = serviceActive
        self.libDirExists = libDirExists
        self.rootCommand = rootCommand
        self.installPaths = installPaths
    }
}

/// Phases reported while pushing Ravine to a Linux server.
public enum ServerInstallPhase: String, Equatable, Sendable {
    case programs
    case runtime
    case service
}

/// Progress reported during `installServer`.
public struct ServerInstallProgress: Equatable, Sendable {
    public let phase: ServerInstallPhase
    public let bytesSent: UInt64
    public let bytesTotal: UInt64

    public init(phase: ServerInstallPhase, bytesSent: UInt64, bytesTotal: UInt64) {
        self.phase = phase
        self.bytesSent = bytesSent
        self.bytesTotal = bytesTotal
    }
}

/// Outcome of pushing and starting Ravine on a Linux server (`ravine_server_install`).
public enum ServerInstallOutcome: String, Codable, Equatable, Sendable {
    case ok
    case hashMismatch = "hash_mismatch"
    case serviceStartFailed = "service_start_failed"
    case unreachable
    case failed
}

/// Result of `installServer`.
public struct ServerInstallResult: Equatable, Sendable, Decodable {
    public let outcome: ServerInstallOutcome
    public let remoteRavinePath: String?
    public let remoteDataDir: String?
    public let failedFile: String?
    public let journalCommand: String?
    public let detail: String?

    enum CodingKeys: String, CodingKey {
        case outcome
        case remoteRavinePath = "remote_ravine_path"
        case remoteDataDir = "remote_data_dir"
        case failedFile = "failed_file"
        case journalCommand = "journal_command"
        case detail
    }

    public init(
        outcome: ServerInstallOutcome,
        remoteRavinePath: String? = nil,
        remoteDataDir: String? = nil,
        failedFile: String? = nil,
        journalCommand: String? = nil,
        detail: String? = nil
    ) {
        self.outcome = outcome
        self.remoteRavinePath = remoteRavinePath
        self.remoteDataDir = remoteDataDir
        self.failedFile = failedFile
        self.journalCommand = journalCommand
        self.detail = detail
    }
}

/// Outcome of uninstalling Ravine's user-owned paths from a Linux server (`ravine_server_uninstall`).
public enum ServerUninstallOutcome: String, Codable, Equatable, Sendable {
    case ok
    case unreachable
    case failed
}

/// Result of `uninstallServer`.
public struct ServerUninstallResult: Equatable, Sendable, Decodable {
    public let outcome: ServerUninstallOutcome
    public let keptDataDir: String?
    public let removedService: Bool
    public let removedBin: Bool
    public let removedLib: Bool

    enum CodingKeys: String, CodingKey {
        case outcome
        case keptDataDir = "kept_data_dir"
        case removedService = "removed_service"
        case removedBin = "removed_bin"
        case removedLib = "removed_lib"
    }

    public init(
        outcome: ServerUninstallOutcome,
        keptDataDir: String? = nil,
        removedService: Bool = false,
        removedBin: Bool = false,
        removedLib: Bool = false
    ) {
        self.outcome = outcome
        self.keptDataDir = keptDataDir
        self.removedService = removedService
        self.removedBin = removedBin
        self.removedLib = removedLib
    }
}

/// Probes a remote server over SSH without changing anything on it (`ravine_server_check`).
/// Needs no engine and no started library.
public func checkServer(
    sshTarget: String,
    remoteDataDir: String? = nil,
    localVersion: String? = nil,
    sshPath: String? = nil
) throws(RavineError) -> ServerCheckResult {
    var out = emptyBuf
    let status: RavineStatus = withRavineStr(sshTarget) { targetStr in
        withOptionalRavineStr(remoteDataDir) { dataStr in
            withOptionalRavineStr(localVersion) { verStr in
                withOptionalRavineStr(sshPath) { sshStr in
                    ravine_server_check(targetStr, dataStr, verStr, sshStr, &out)
                }
            }
        }
    }
    return try decodeLooseJSON(
        ServerCheckResult.self,
        status: status,
        out: &out,
        failureMessage: "unreadable server check answer")
}

private final class ServerInstallProgressBox: @unchecked Sendable {
    let onProgress: @Sendable (ServerInstallProgress) -> Void

    init(_ onProgress: @escaping @Sendable (ServerInstallProgress) -> Void) {
        self.onProgress = onProgress
    }
}

private let serverInstallProgressTrampoline: RavineProgressCb = { ctx, phasePtr, bytesSent, bytesTotal in
    guard let ctx, let phasePtr else { return }
    let box = Unmanaged<ServerInstallProgressBox>.fromOpaque(ctx).takeUnretainedValue()
    let rawPhase = String(cString: phasePtr)
    guard let phase = ServerInstallPhase(rawValue: rawPhase) else { return }
    box.onProgress(ServerInstallProgress(phase: phase, bytesSent: bytesSent, bytesTotal: bytesTotal))
}

/// Pushes and verifies the six bundled Linux server files over SSH, installs into the
/// user-owned fixed paths, and starts the systemd user service (`ravine_server_install`).
/// Needs no engine and no started library.
public func installServer(
    sshTarget: String,
    remoteDataDir: String? = nil,
    version: String? = nil,
    bundleDirectory: String,
    sshPath: String? = nil,
    onProgress: (@Sendable (ServerInstallProgress) -> Void)? = nil
) throws(RavineError) -> ServerInstallResult {
    var out = emptyBuf
    let box = onProgress.map(ServerInstallProgressBox.init)
    let cb: RavineProgressCb? = box != nil ? serverInstallProgressTrampoline : nil
    let ctx: UnsafeMutableRawPointer? = box.map { Unmanaged.passUnretained($0).toOpaque() }
    let status: RavineStatus = withExtendedLifetime(box) {
        withRavineStr(sshTarget) { targetStr in
            withOptionalRavineStr(remoteDataDir) { dataStr in
                withOptionalRavineStr(version) { verStr in
                    withRavineStr(bundleDirectory) { bundleStr in
                        withOptionalRavineStr(sshPath) { sshStr in
                            ravine_server_install(targetStr, dataStr, verStr, bundleStr, sshStr, cb, ctx, &out)
                        }
                    }
                }
            }
        }
    }
    return try decodeLooseJSON(
        ServerInstallResult.self,
        status: status,
        out: &out,
        failureMessage: "unreadable server install answer")
}

/// Removes Ravine's user-owned install paths on a remote Linux server over SSH without sudo,
/// leaving `remoteDataDir` untouched (`ravine_server_uninstall`).
/// Needs no engine and no started library.
public func uninstallServer(
    sshTarget: String,
    remoteDataDir: String? = nil,
    sshPath: String? = nil
) throws(RavineError) -> ServerUninstallResult {
    var out = emptyBuf
    let status: RavineStatus = withRavineStr(sshTarget) { targetStr in
        withOptionalRavineStr(remoteDataDir) { dataStr in
            withOptionalRavineStr(sshPath) { sshStr in
                ravine_server_uninstall(targetStr, dataStr, sshStr, &out)
            }
        }
    }
    return try decodeLooseJSON(
        ServerUninstallResult.self,
        status: status,
        out: &out,
        failureMessage: "unreadable server uninstall answer")
}
