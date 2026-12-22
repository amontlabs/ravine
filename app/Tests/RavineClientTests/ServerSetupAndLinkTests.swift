import Foundation
import Testing

@testable import RavineClient

/// Tests for the loose-buffer client bindings added for server onboarding, SSH include
/// management, CLI linking, and version info. None of these calls start `RavineLibrary`.
@Suite struct ServerSetupAndLinkTests {
    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// How a Linux binary begins.
    private static let elf = Data([0x7F, 0x45, 0x4C, 0x46, 2, 1, 1, 0])

    private static func writeExecutable(_ url: URL, contents: String) throws {
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    // -----------------------------------------------------------------------------------------
    // Version info
    // -----------------------------------------------------------------------------------------

    @Test func versionInfoReportsBuiltReleaseAndProtocolRange() throws {
        let info = try readRavineVersionInfo()
        #expect(!info.version.isEmpty)
        #expect(info.protocolVersion == 10)
        #expect(info.minProtocol <= info.protocolVersion)
        #expect(info.versions.contains(info.protocolVersion))
        #expect(info.versions.contains(info.minProtocol))
    }

    // -----------------------------------------------------------------------------------------
    // SSH include install / state / uninstall
    // -----------------------------------------------------------------------------------------

    @Test func sshIncludeInstallAndUninstallManageSingleIncludeAndLeaveSymlinksUntouched() throws {
        let root = try Self.makeTempDir("ravine-sshinc-client")
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let userConfig = root.appendingPathComponent("ssh_config")
        try Data("Host prod\n  User me\n".utf8).write(to: userConfig)

        let initial = try readLocalSshIncludeState(dataDirectory: dataDir.path, userSshConfig: userConfig.path)
        #expect(initial.state == .absent)
        #expect(!initial.isEnabled)
        #expect(!initial.isSymlink)
        #expect(!initial.needsManualEdit)
        #expect(initial.ravineConfPath.hasSuffix("/ssh/ravine.conf"))
        #expect(initial.includeLine == "Include \"\(initial.ravineConfPath)\"")

        let installed = try installLocalSshInclude(dataDirectory: dataDir.path, userSshConfig: userConfig.path)
        #expect(installed.changed == true)
        #expect(installed.state == .first)
        #expect(installed.isEnabled)
        #expect(!installed.needsManualEdit)
        #expect(installed.error == nil)
        let textAfterInstall = try String(contentsOf: userConfig, encoding: .utf8)
        #expect(textAfterInstall.hasPrefix(installed.includeLine + "\n"))
        #expect(textAfterInstall.contains("Host prod"))

        let idempotent = try installLocalSshInclude(dataDirectory: dataDir.path, userSshConfig: userConfig.path)
        #expect(idempotent.changed == false)
        #expect(idempotent.state == .first)
        #expect(idempotent.isEnabled)

        let uninstalled = try uninstallLocalSshInclude(dataDirectory: dataDir.path, userSshConfig: userConfig.path)
        #expect(uninstalled.changed == true)
        #expect(uninstalled.state == .absent)
        #expect(!uninstalled.isEnabled)
        let textAfterUninstall = try String(contentsOf: userConfig, encoding: .utf8)
        #expect(!textAfterUninstall.contains("ravine.conf"))
        #expect(textAfterUninstall.contains("Host prod"))

        // Contrast: symlinked ~/.ssh/config is never edited and surfaces needsManualEdit.
        let dotfilesTarget = root.appendingPathComponent("dotfiles_ssh_config")
        try Data("Host work\n  User alice\n".utf8).write(to: dotfilesTarget)
        let symlinkConfig = root.appendingPathComponent("symlink_ssh_config")
        try FileManager.default.createSymbolicLink(atPath: symlinkConfig.path, withDestinationPath: dotfilesTarget.path)

        let symlinkRead = try readLocalSshIncludeState(dataDirectory: dataDir.path, userSshConfig: symlinkConfig.path)
        #expect(symlinkRead.isSymlink)
        #expect(symlinkRead.state == .absent)
        #expect(!symlinkRead.isEnabled)
        #expect(symlinkRead.needsManualEdit)

        let symlinkInstall = try installLocalSshInclude(dataDirectory: dataDir.path, userSshConfig: symlinkConfig.path)
        #expect(symlinkInstall.changed == false)
        #expect(symlinkInstall.isSymlink)
        #expect(symlinkInstall.error == "symlink")
        #expect(!symlinkInstall.isEnabled)
        #expect(symlinkInstall.needsManualEdit)
        #expect(try String(contentsOf: dotfilesTarget, encoding: .utf8) == "Host work\n  User alice\n")

        let symlinkUninstall = try uninstallLocalSshInclude(dataDirectory: dataDir.path, userSshConfig: symlinkConfig.path)
        #expect(symlinkUninstall.changed == false)
        #expect(symlinkUninstall.isSymlink)
        #expect(symlinkUninstall.error == "symlink")
    }

    // -----------------------------------------------------------------------------------------
    // CLI link state / install / remove
    // -----------------------------------------------------------------------------------------

    @Test func cliLinkInstallsRemovesAndRefusesToReplaceExistingFile() throws {
        let root = try Self.makeTempDir("ravine-clilink-client")
        defer { try? FileManager.default.removeItem(at: root) }

        let binDir = root.appendingPathComponent("bin")
        let homeDir = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)

        let appRavine = root.appendingPathComponent("Ravine.app/Contents/Helpers/ravine")
        try FileManager.default.createDirectory(at: appRavine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.writeExecutable(appRavine, contents: "#!/bin/sh\necho ravine\n")

        let initial = try readCliLinkState(
            appRavinePath: appRavine.path,
            pathEnv: binDir.path,
            homeDir: homeDir.path,
            includeMacosStandardDirs: false)
        #expect(initial.status == .absent)
        #expect(initial.linkPath == binDir.appendingPathComponent("ravine").path)
        #expect(initial.targetPath == nil)
        #expect(initial.dirOnPath)

        let linked = try installCliLink(
            appRavinePath: appRavine.path,
            pathEnv: binDir.path,
            homeDir: homeDir.path,
            includeMacosStandardDirs: false)
        #expect(linked.status == .linked)
        #expect(linked.linkPath == binDir.appendingPathComponent("ravine").path)
        #expect(linked.targetPath == appRavine.path)
        #expect(linked.dirOnPath)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: linked.linkPath) == appRavine.path)

        let removed = try removeCliLink(
            appRavinePath: appRavine.path,
            pathEnv: binDir.path,
            homeDir: homeDir.path,
            includeMacosStandardDirs: false)
        #expect(removed.status == .absent)
        #expect(!FileManager.default.fileExists(atPath: linked.linkPath))

        // Failure contrast: regular file already at target path is left untouched.
        let existing = binDir.appendingPathComponent("ravine")
        try Data("user-owned-binary".utf8).write(to: existing)

        let blockedState = try readCliLinkState(
            appRavinePath: appRavine.path,
            pathEnv: binDir.path,
            homeDir: homeDir.path,
            includeMacosStandardDirs: false)
        #expect(blockedState.status == .fileInWay)

        let installBlocked = try installCliLink(
            appRavinePath: appRavine.path,
            pathEnv: binDir.path,
            homeDir: homeDir.path,
            includeMacosStandardDirs: false)
        #expect(installBlocked.status == .fileInWay)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "user-owned-binary")

        let removeBlocked = try removeCliLink(
            appRavinePath: appRavine.path,
            pathEnv: binDir.path,
            homeDir: homeDir.path,
            includeMacosStandardDirs: false)
        #expect(removeBlocked.status == .fileInWay)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "user-owned-binary")

        // Contrast with empty PATH: falls back to ~/.local/bin/ravine with dirOnPath == false.
        let emptyPathState = try readCliLinkState(
            appRavinePath: appRavine.path,
            pathEnv: "",
            homeDir: homeDir.path,
            includeMacosStandardDirs: false)
        #expect(emptyPathState.status == .absent)
        #expect(emptyPathState.linkPath == homeDir.appendingPathComponent(".local/bin/ravine").path)
        #expect(!emptyPathState.dirOnPath)
    }

    // -----------------------------------------------------------------------------------------
    // Server check / install / uninstall
    // -----------------------------------------------------------------------------------------

    @Test func serverCheckDecodesReadyRootAndInstalledOutcomes() throws {
        let root = try Self.makeTempDir("ravine-server-check")
        defer { try? FileManager.default.removeItem(at: root) }

        let readySsh = root.appendingPathComponent("ssh-ready")
        try Self.writeExecutable(readySsh, contents: """
            #!/bin/sh
            cat >/dev/null
            printf 'RAVINE_CHECK_BEGIN\\n'
            printf 'os=Linux\\narch=x86_64\\ndistro=Ubuntu 26.04\\n'
            printf 'home=/home/me\\ndata_dir=/home/me/.local/share/ravine\\n'
            printf 'kvm_state=ok\\ncow_state=ok\\ncow_detail=XFS reflink\\nlinger_state=on\\n'
            printf 'ravine_path=\\nravine_version=\\nservice_active=no\\nlib_exists=no\\n'
            printf 'RAVINE_CHECK_END\\n'
            """)

        let ready = try checkServer(sshTarget: "me@gpu-box", localVersion: "0.2.0", sshPath: readySsh.path)
        #expect(ready.outcome == .ready)
        #expect(ready.platform == .linux)
        #expect(ready.os == "Linux")
        #expect(ready.arch == "x86_64")
        #expect(ready.distro == "Ubuntu 26.04")
        #expect(ready.kvmOk && ready.cowOk && ready.lingerOk)
        #expect(ready.rootCommand == nil)
        #expect(ready.installPaths.binLink == "~/.local/bin/ravine")

        let rootSsh = root.appendingPathComponent("ssh-root")
        try Self.writeExecutable(rootSsh, contents: """
            #!/bin/sh
            cat >/dev/null
            printf 'RAVINE_CHECK_BEGIN\\n'
            printf 'os=Linux\\narch=x86_64\\ndistro=Ubuntu 26.04\\n'
            printf 'home=/home/me\\ndata_dir=/home/me/.local/share/ravine\\n'
            printf 'kvm_state=denied\\ncow_state=ok\\ncow_detail=XFS reflink\\nlinger_state=off\\n'
            printf 'ravine_path=\\nravine_version=\\nservice_active=no\\nlib_exists=no\\n'
            printf 'RAVINE_CHECK_END\\n'
            """)

        let needsRoot = try checkServer(sshTarget: "me@gpu-box", localVersion: "0.2.0", sshPath: rootSsh.path)
        #expect(needsRoot.outcome == .rootNeeded)
        #expect(!needsRoot.kvmOk && !needsRoot.lingerOk)
        #expect(needsRoot.rootCommand?.contains("usermod") == true)
        #expect(needsRoot.rootCommand?.contains("loginctl enable-linger") == true)

        let olderSsh = root.appendingPathComponent("ssh-older")
        try Self.writeExecutable(olderSsh, contents: """
            #!/bin/sh
            cat >/dev/null
            printf 'RAVINE_CHECK_BEGIN\\n'
            printf 'os=Linux\\narch=x86_64\\ndistro=Ubuntu 26.04\\n'
            printf 'home=/home/me\\ndata_dir=/home/me/.local/share/ravine\\n'
            printf 'kvm_state=ok\\ncow_state=ok\\ncow_detail=XFS reflink\\nlinger_state=on\\n'
            printf 'ravine_path=/home/me/.local/bin/ravine\\nravine_version=ravine 0.1.4, protocol 8\\nservice_active=yes\\nlib_exists=yes\\n'
            printf 'RAVINE_CHECK_END\\n'
            """)

        let older = try checkServer(sshTarget: "me@gpu-box", localVersion: "0.2.0", sshPath: olderSsh.path)
        #expect(older.outcome == .olderInstalled)
        #expect(older.installedVersion == "0.1.4")
        #expect(older.installedProtocol == 8)
        #expect(older.installedRavinePath == "/home/me/.local/bin/ravine")
        #expect(older.serviceActive && older.libDirExists)
    }

    /// The engine a server runs is the one its service starts, whatever `ravine` is first in the
    /// path: the version of that one decides, and an install is no update when nothing tells it.
    /// The fake `ssh` runs the script it is given, by the shell Ubuntu has as `sh`, on a server whose `systemctl` is in `bin`.
    @Test func aServersVersionIsThatOfTheEngineItsServiceStarts() throws {
        let root = try Self.makeTempDir("ravine-served")
        defer { try? FileManager.default.removeItem(at: root) }
        let release = root.appendingPathComponent("home me/lib/ravine/9")
        let bin = root.appendingPathComponent("bin"), ssh = root.appendingPathComponent("ssh")
        for dir in [release, bin] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Self.elf.write(to: release.appendingPathComponent("ravine-engine"))
        try Self.writeExecutable(ssh, contents: """
            #!/bin/sh
            # `ssh -G` opens no session: it tells which options this Mac's ssh has.
            if [ "$1" != -G ]; then echo asked >> '\(root.path)/asked'; fi
            printf 'Welcome to devbox\\n'
            # What the server says of itself is replaced; what it says of its service is not.
            PATH="\(bin.path):$PATH" /bin/dash -s | grep '^served_\\|^RAVINE_CHECK_BEGIN'
            printf 'os=Linux\\narch=x86_64\\ndistro=Ubuntu 26.04\\nhome=/home/me\\ndata_dir=/d\\n'
            printf 'kvm_state=ok\\ncow_state=ok\\ncow_detail=XFS\\nlinger_state=%s\\n' "$(cat '\(root.path)/linger')"
            if [ -s '\(root.path)/in-path' ]; then printf 'ravine_path=/home/me/.local/bin/ravine\\n'; fi
            printf 'ravine_version=%s\\nservice_active=%s\\nlib_exists=yes\\n' "$(cat '\(root.path)/in-path')" "$(cat '\(root.path)/active')"
            printf 'RAVINE_CHECK_END\\n'
            """)
        func check(inPath: String, service: String?, active: Bool = true, linger: Bool = true) throws -> ServerCheckResult {
            try Data((linger ? "on" : "off").utf8).write(to: root.appendingPathComponent("linger"))
            try Data((active ? "yes" : "no").utf8).write(to: root.appendingPathComponent("active"))
            try Data(inPath.utf8).write(to: root.appendingPathComponent("in-path"))
            try Self.writeExecutable(release.appendingPathComponent("ravine"), contents: "#!/bin/sh\necho '\(service ?? "")'\n")
            try Self.writeExecutable(bin.appendingPathComponent("systemctl"), contents: service == nil
                ? "#!/bin/sh\nexit 1\n"
                : "#!/bin/sh\necho '{ path=\(release.path)/ravine-engine ; argv[]=\(release.path)/ravine-engine --driver helper ; ignore_errors=no ; pid=7 }'\n")
            // One session tells it all: each more is a sign-in the person may have to confirm.
            let asked = root.appendingPathComponent("asked")
            try Data().write(to: asked)
            let found = try checkServer(sshTarget: "me@gpu-box", localVersion: "0.2.0", sshPath: ssh.path)
            let sessions = try String(contentsOf: asked, encoding: .utf8)
            #expect(sessions == "asked\n", "\(service ?? "none"), in the path: \(inPath)")
            return found
        }
        let older = "ravine 0.1.4, protocol 8", same = "ravine 0.2.0, protocol 10"
        for (service, outcome, version) in [
            ("ravine 0.3.0, protocol 11", ServerCheckOutcome.newerInstalled, "0.3.0"),
            ("ravine 0.10.0, protocol 10", .newerInstalled, "0.10.0"),
            (same, .installed, "0.2.0"),
            ("ravine 0.2.0-beta.2, protocol 10", .olderInstalled, "0.2.0-beta.2"),
            (older, .olderInstalled, "0.1.4"),
        ] {
            let found = try check(inPath: older, service: service)
            #expect(found.outcome == outcome && found.installedVersion == version && found.tellsRunningEngine, "\(service)")
        }
        // A service whose `ravine` is not in the path is seen all the same.
        for (service, outcome, version) in [
            ("ravine 0.3.0, protocol 11", ServerCheckOutcome.newerInstalled, "0.3.0"),
            (same, .installed, "0.2.0"), (older, .olderInstalled, "0.1.4"),
        ] {
            let found = try check(inPath: "", service: service)
            #expect(found.outcome == outcome && found.installedVersion == version && !found.hidesEngine, "\(service)")
        }
        // Where its `ravine` is comes with it, also at a path no connection can name.
        #expect(try check(inPath: "", service: same).installedRavinePath?.hasSuffix("/home me/lib/ravine/9/ravine") == true)
        #expect(try check(inPath: "", service: nil).hidesEngine)
        // So is one that is stopped, or waits for its restart. One that tells nothing refuses nothing then:
        // an install that failed leaves such a service behind.
        for (service, outcome) in [
            ("ravine 0.3.0, protocol 11", ServerCheckOutcome.newerInstalled), (same, .installed), (older, .olderInstalled),
            ("ravine 99.0.0+build.2, protocol 10", .newerInstalled), (nil, .ready),
        ] {
            let found = try check(inPath: "", service: service, active: false)
            #expect(found.outcome == outcome && !found.hidesEngine, "\(service ?? "none")")
        }
        // One whose release cannot be read is there all the same.
        #expect(try check(inPath: "", service: "gibberish", active: false).hidesEngine)
        // The release in the path is replaced as well: none of the two is ever set back.
        #expect(try check(inPath: "ravine 0.3.0, protocol 11", service: older).outcome == .newerInstalled)
        #expect(try check(inPath: same, service: older).outcome == .olderInstalled)
        // An older engine that needs root first is said to, with the command, though this Mac's release
        // is the one in the path.
        let rootless = try check(inPath: same, service: older, linger: false)
        #expect(rootless.outcome == .rootNeeded && rootless.installedVersion == "0.1.4" && rootless.runsOlder && rootless.relation == .older)
        #expect(rootless.rootCommand?.contains("loginctl enable-linger") == true)
        // No service, or one whose program says no version.
        for service in [nil, "", "ravine $(evil), protocol 9", "gibberish"] {
            let found = try check(inPath: older, service: service)
            #expect(found.outcome == .olderInstalled && !found.tellsRunningEngine, "\(service ?? "none")")
        }
    }

    @Test func serverInstallReportsProgressAndDecodesOkHashMismatchAndStartFailure() throws {
        let root = try Self.makeTempDir("ravine-server-install")
        defer { try? FileManager.default.removeItem(at: root) }

        let bundleDir = root.appendingPathComponent("bundle")
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        for name in ["ravine", "ravine-engine", "ravine-helper", "libkrun.so", "gvproxy", "vmlinux"] {
            try Data("payload-\(name)".utf8).write(to: bundleDir.appendingPathComponent(name))
        }

        let okSsh = root.appendingPathComponent("ssh-install-ok")
        try Self.writeExecutable(okSsh, contents: """
            #!/bin/sh
            while IFS= read -r line; do
              if [ "$line" = "}" ]; then break; fi
            done
            printf 'RAVINE_READY\\n'
            while IFS= read -r line; do
              if [ "$line" = "END" ]; then break; fi
            done
            printf 'RAVINE_STREAM\\n'
            cat >/dev/null
            printf 'RAVINE_PHASE service\\n'
            printf 'HOME=/home/me\\n'
            printf 'DATA=/home/me/.local/share/ravine\\n'
            printf 'RAVINE_OK\\n'
            """)

        final class ProgressLog: @unchecked Sendable {
            let lock = NSLock()
            var phases: [ServerInstallPhase] = []
            func append(_ p: ServerInstallPhase) { lock.withLock { phases.append(p) } }
            var snapshot: [ServerInstallPhase] { lock.withLock { phases } }
        }
        let log = ProgressLog()
        let okResult = try installServer(
            sshTarget: "me@gpu-box",
            version: "0.2.0",
            bundleDirectory: bundleDir.path,
            sshPath: okSsh.path
        ) { progress in
            log.append(progress.phase)
        }
        #expect(okResult.outcome == .ok)
        #expect(okResult.remoteRavinePath == "/home/me/.local/bin/ravine")
        #expect(okResult.remoteDataDir == "/home/me/.local/share/ravine")
        #expect(log.snapshot.contains(.programs))
        #expect(log.snapshot.contains(.runtime))
        #expect(log.snapshot.contains(.service))

        let hashSsh = root.appendingPathComponent("ssh-install-hash")
        try Self.writeExecutable(hashSsh, contents: """
            #!/bin/sh
            while IFS= read -r line; do
              if [ "$line" = "}" ]; then break; fi
            done
            printf 'RAVINE_READY\\n'
            while IFS= read -r line; do
              if [ "$line" = "END" ]; then break; fi
            done
            printf 'RAVINE_STREAM\\n'
            cat >/dev/null
            printf 'RAVINE_HASH_MISMATCH gvproxy\\n'
            """)
        let hashResult = try installServer(
            sshTarget: "me@gpu-box",
            version: "0.2.0",
            bundleDirectory: bundleDir.path,
            sshPath: hashSsh.path)
        #expect(hashResult.outcome == .hashMismatch)
        #expect(hashResult.failedFile == "gvproxy")

        let startSsh = root.appendingPathComponent("ssh-install-start")
        try Self.writeExecutable(startSsh, contents: """
            #!/bin/sh
            while IFS= read -r line; do
              if [ "$line" = "}" ]; then break; fi
            done
            printf 'RAVINE_READY\\n'
            while IFS= read -r line; do
              if [ "$line" = "END" ]; then break; fi
            done
            printf 'RAVINE_STREAM\\n'
            cat >/dev/null
            printf 'HOME=/home/me\\n'
            printf 'DATA=/home/me/.local/share/ravine\\n'
            printf 'RAVINE_SERVICE_FAILED\\n'
            """)
        let startResult = try installServer(
            sshTarget: "me@gpu-box",
            version: "0.2.0",
            bundleDirectory: bundleDir.path,
            sshPath: startSsh.path)
        #expect(startResult.outcome == .serviceStartFailed)
        #expect(startResult.journalCommand?.contains("journalctl --user -u ravine-engine") == true)
    }

    @Test func serverUninstallDecodesKeptDataDirAndRemovedFlags() throws {
        let root = try Self.makeTempDir("ravine-server-uninstall")
        defer { try? FileManager.default.removeItem(at: root) }

        let sshScript = root.appendingPathComponent("ssh-uninstall")
        try Self.writeExecutable(sshScript, contents: """
            #!/bin/sh
            cat >/dev/null
            printf 'RAVINE_UNINSTALLED\\n'
            printf 'DATA=/home/me/.local/share/ravine\\n'
            printf 'REMOVED_SERVICE=1\\n'
            printf 'REMOVED_BIN=1\\n'
            printf 'REMOVED_LIB=1\\n'
            """)

        let result = try uninstallServer(sshTarget: "me@gpu-box", sshPath: sshScript.path)
        #expect(result.outcome == .ok)
        #expect(result.keptDataDir == "/home/me/.local/share/ravine")
        #expect(result.removedService)
        #expect(result.removedBin)
        #expect(result.removedLib)

        // A refused one comes with the server's sentence, on one line.
        try Self.writeExecutable(sshScript, contents: """
            #!/bin/sh
            cat >/dev/null
            printf 'RAVINE_WHY busy\\nRAVINE_ERR An install is still\\001 finishing on this server.\\n'
            exit 1
            """)
        let refused = try uninstallServer(sshTarget: "me@gpu-box", sshPath: sshScript.path)
        #expect(refused.outcome == .failed && refused.detail == "An install is still? finishing on this server.")
    }

    @Test func validRemoteDataDirMatchesEngineHostsRule() {
        #expect(SSHEndpoint.validRemoteDataDir("/home/me/.local/share/ravine"))
        #expect(SSHEndpoint.validRemoteDataDir("/srv/ravine_data-1.0"))
        #expect(!SSHEndpoint.validRemoteDataDir(""))
        #expect(!SSHEndpoint.validRemoteDataDir("/"))
        #expect(!SSHEndpoint.validRemoteDataDir("relative/path"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/ravine/"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/my dir"))
        #expect(!SSHEndpoint.validRemoteDataDir("/-flag"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/-flag"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/."))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/.."))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv//ravine"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/a:b"))
        #expect(!SSHEndpoint.validRemoteDataDir("/srv/café"))
        #expect(SSHEndpoint.validRemoteDataDir("/" + String(repeating: "a", count: 511)))
        #expect(!SSHEndpoint.validRemoteDataDir("/" + String(repeating: "a", count: 512)))
    }
}
