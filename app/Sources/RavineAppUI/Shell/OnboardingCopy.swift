import Foundation
import RavineAppCore
import RavineClient

enum OnboardingCopy {
    /// Said of a part of this Mac's setup that was not read yet.
    static let checkingThisMac = CopyTemplate.fill(DesignCopy.Onboarding.checkingHost, ["target": "this Mac"])

    static func cliText(_ template: String, linkPath: String) -> String {
        template.replacingOccurrences(of: "/opt/homebrew/bin/ravine", with: linkPath)
    }

    /// Said under a link in `~/.local/bin`, which macOS does not put in the PATH of Terminal. What Terminal
    /// has there is not known here, so it is said each time.
    static func pathHint(linkPath: String) -> String? {
        linkPath.hasSuffix("/.local/bin/ravine")
            ? "If Terminal does not find ravine, add ~/.local/bin to your PATH." : nil
    }

    static func systemDisplay(os: String?, arch: String?) -> String? {
        let formattedOs: String? = os.flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            switch trimmed.lowercased() {
            case "linux": return "Linux"
            case "darwin", "mac", "macos": return "macOS"
            case "freebsd": return "FreeBSD"
            case "openbsd": return "OpenBSD"
            case "netbsd": return "NetBSD"
            default: return trimmed
            }
        }
        let formattedArch: String? = arch.flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let parts = [formattedOs, formattedArch].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static func updateMacAppNote(hostName: String, localVersion: String, remoteVersion: String?) -> String {
        if let remoteVersion, !remoteVersion.isEmpty, remoteVersion != localVersion {
            return CopyTemplate.fill(
                DesignCopy.Onboarding.hostNewer,
                ["host": hostName, "remoteVersion": remoteVersion, "localVersion": localVersion])
        }
        return "Update Ravine on this Mac (\(localVersion) → newer). ssh still works."
    }

    static func noSharedProtocolNote(hostName: String, localVersion: String) -> String {
        "The Ravine on \(hostName) and the one on this Mac (\(localVersion)) share no protocol, "
            + "and which release runs there could not be read. ssh still works."
    }

    static func otherEngineNote(hostName: String, version: String) -> String {
        "Ravine on \(hostName) is of this Mac's release (\(version)), but another engine answers there. "
            + "This Mac connects once the one of \(version) runs in its place. ssh still works."
    }

    /// Why an install failed, as Add server says it; nil when the server gave no reason.
    static func installFailure(_ result: ServerInstallResult, hostName: String) -> String? {
        switch result.outcome {
        case .hashMismatch:
            CopyTemplate.fill(DesignCopy.Onboarding.failHashDetail, ["file": result.failedFile ?? "unknown", "host": hostName])
        case .failed where result.reason == nil && result.detail == nil: nil
        case .serviceStartFailed where result.reason == nil && result.detail == nil: "\(DesignCopy.Onboarding.failStartTitle)."
        case .failed, .serviceStartFailed: FleetStore.installFailureCopy(hostName: hostName, result: result).detail
        case .ok, .unreachable: nil
        }
    }

    /// Which data folder the engine of a server keeps, or what giving it another one changes; nil for one
    /// that keeps the default folder.
    static func dataFolder(_ check: ServerCheckResult, hostName: String) -> String? {
        if let left = check.leftDataDir {
            return "The engine on \(hostName) uses \(left). After this it uses \(check.dataDir), "
                + "and the computers in \(left) stay on disk but are no longer listed."
        }
        return check.keptDataDir.map { "Its data is in \($0), as before." }
    }

    /// What Add server does on a server that has an engine already. One that gets another data folder is
    /// not updated in place: its computers are no longer listed.
    static func updatePlan(_ check: ServerCheckResult, hostName: String, version: String) -> [String] {
        let inPlace = CopyTemplate.fill(
            DesignCopy.Onboarding.planOtherVersionDetail, ["host": hostName, "localVersion": version])
        return [check.leftDataDir == nil ? inPlace : nil, dataFolder(check, hostName: hostName)].compactMap { $0 }
    }

    /// What a refused uninstall is said with: the server's sentence tells what to do about it.
    static func uninstallFailure(_ result: ServerUninstallResult, hostName: String) -> String {
        let failed = "Uninstall failed on \(hostName)."
        guard let detail = result.detail, let first = detail.first else { return failed }
        let said = (first.uppercased() + detail.dropFirst()).replacingOccurrences(of: "this server", with: hostName)
        return "\(failed) \(said)\(said.hasSuffix(".") ? "" : ".")"
    }

    /// The head of a plan that waits for a change on the server: what is missing, and the command when
    /// one does all of it. Without one, nobody is told to run something as root.
    static func rootStep(_ check: ServerCheckResult, hostName: String, version: String) -> (title: String, lines: [String], command: String?) {
        let need = ServerNeed(check, hostName: hostName, version: version, hasServerFiles: true)
        let missing = [need?.missing].compactMap { $0 }.filter { !$0.isEmpty }
        guard let command = need?.command else {
            return (
                CopyTemplate.fill(DesignCopy.Onboarding.changeStepTitle, ["host": hostName]),
                missing + [DesignCopy.Onboarding.changeStepThen], nil)
        }
        return (
            CopyTemplate.fill(DesignCopy.Onboarding.rootStepTitle, ["host": hostName]),
            missing + [CopyTemplate.fill(DesignCopy.Onboarding.rootStepWhy, ["host": hostName])], command)
    }

    /// `isLive`: the server goes on with the Ravine it has, and this Mac is connected to it.
    static func updateFailedNote(
        hostName: String, from: String?, to: String, needs: ServerNeed? = nil, why: ServerInstallResult? = nil, isLive: Bool = false
    ) -> String {
        let meanwhile = isLive ? "" : " ssh still works."
        if let needs {
            let versions = "Ravine on \(hostName) needs an update (\(from ?? "older") → \(to))."
            let missing = needs.missing.isEmpty ? "" : " \(needs.missing)"
            let next = needs.command == nil ? "" : " Run this in a terminal, and Ravine updates it."
            return versions + missing + next + meanwhile
        }
        let reason = why.flatMap { installFailure($0, hostName: hostName) }.map { " \($0)" } ?? ""
        return "Ravine on \(hostName) could not be updated (\(from ?? "older") → \(to)).\(reason) It is tried again when you open Ravine again.\(meanwhile)"
    }

    static func cutUpdateNote(hostName: String) -> String {
        "An update was cut on \(hostName). Finish it to run Ravine there again."
    }

    @MainActor
    static func versionDisplay(for host: HostEntry, fleet: FleetStore) -> (text: String, isAmber: Bool)? {
        switch fleet.reachability(of: host.id) {
        case .updating(let from, let to):
            return (from.map { "\($0) → \(to)" } ?? to, true)
        case .updateFailed(let from, let to, _, _):
            return (from.map { "\($0) → \(to)" } ?? to, true)
        case .noSharedProtocol: return nil
        case .updateMacApp(let local, let remote):
            if let text = remote, !text.isEmpty, text != local {
                return (text, true)
            }
            return nil
        case .live, .connecting, .offline, .otherEngine:
            if case .newer(let remote) = fleet.serverUpdateState[host.id],
               let text = remote, !text.isEmpty, text != fleet.localVersion
            {
                return (text, true)
            }
            if let version = fleet.remoteVersions[host.id] {
                return (version, false)
            }
            return nil
        }
    }
}
