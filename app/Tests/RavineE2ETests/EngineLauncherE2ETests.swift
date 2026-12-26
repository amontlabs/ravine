import Darwin
import Foundation
import RavineClient
import RavineTestSupport
import Testing

@testable import RavineAppCore

extension RavineE2ETests {
    @Suite struct BundledEngineAutoStart {
        /// Launching with `EngineLauncher` starts `ravine-engine` automatically when none runs,
        /// connects live via `PresenterBridge`, leaves the detached engine running after detaching,
        /// and lets a second launch reconnect to the same history without spawning a second engine.
        @MainActor @Test func autoStartsEngineDetachedAndReusesAcrossReconnect() async throws {
            if RavineLibrary.isInitialized { try RavineLibrary.shutdown() }
            let folder = try E2EFolder()
            let enginePath = try EngineKind.local.path()
            let binDir = (enginePath as NSString).deletingLastPathComponent
            let logFile = folder.root + "/engine.log"

            let config = EngineLaunchConfig(
                dataDirectory: folder.data,
                executableDirectory: binDir,
                environment: ["HOME": ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()],
                keychainInMemory: true,
                logPath: logFile,
                startupTimeout: .seconds(10),
                pollInterval: .milliseconds(25),
                restartCooldown: .seconds(2)
            )
            let launcher = EngineLauncher(config: config)

            var spawnedPid: pid_t?
            var firstBridge: PresenterBridge?
            var secondBridge: PresenterBridge?
            var failure: (any Error)?
            do {
                try await launcher.ensureStartedAsync()
                #expect(launcher.launchCount == 1)
                let pid = try #require(launcher.runningChildPid)
                spawnedPid = pid
                // Spawned in its own session (`POSIX_SPAWN_SETSID`) so it outlives the app.
                #expect(getsid(pid) == pid)

                let bridge = try PresenterBridge(hosts: [(.local, .local(dataDirectory: folder.data))])
                firstBridge = bridge
                try await waitUntil("bridge live after auto-start") {
                    bridge.sync()
                    return bridge.connectionState(on: .local) == .live && bridge.projection != nil
                }

                let firstHistory = try #require(bridge.projection?.history)
                let secretBytes = SecretBytes(copying: Array("autostart-secret-value".utf8))
                guard case .started(let actionId) = try bridge.act(
                    .addSecret(name: "autostart-secret", allowedHosts: ["api.example.com"], value: secretBytes),
                    history: firstHistory
                ) else {
                    throw E2EFailure("addSecret was not sent")
                }
                try await waitUntil("secret added") {
                    bridge.sync()
                    if case .ended(let end)? = bridge.actions[actionId], case .done = end.end {
                        return bridge.projection?.secrets.contains { $0.name == "autostart-secret" } == true
                    }
                    return false
                }

                // Detaching the bridge leaves the detached engine running.
                try await bridge.close(quitMode: .detach, timeoutMs: 2_000)
                firstBridge = nil
                #expect(Darwin.kill(pid, 0) == 0)

                // A second app launch reconnects to the running engine without spawning another.
                let secondLauncher = EngineLauncher(config: config)
                try await secondLauncher.ensureStartedAsync()
                #expect(secondLauncher.launchCount == 0)
                let reopened = try PresenterBridge(hosts: [(.local, .local(dataDirectory: folder.data))])
                secondBridge = reopened
                try await waitUntil("second bridge live without spawn") {
                    reopened.sync()
                    return reopened.connectionState(on: .local) == .live && reopened.projection != nil
                }
                #expect(secondLauncher.launchCount == 0)
                #expect(reopened.projection?.history == firstHistory)
                #expect(reopened.projection?.secrets.map(\.name) == ["autostart-secret"])

                // Even though `secondLauncher` did not spawn the engine (`runningChildPid == nil`),
                // the engine remembers `--managed-by-app`, so an idle quit stops it cleanly and
                // releases the data-directory lock.
                #expect(secondLauncher.runningChildPid == nil)
                secondLauncher.suppressAutoStart()
                let outcome = await reopened.close(carryingOut: .stopIdleEngineAndQuit, within: .seconds(5))
                secondBridge = nil
                #expect(outcome == .allStopped)
                let exited = await secondLauncher.waitForEngineExit(timeout: .seconds(5))
                #expect(exited)
                #expect(isEngineLockFree(dataDirectory: folder.data))
                #expect(secondLauncher.launchCount == 0)
                spawnedPid = nil
            } catch {
                failure = error
            }

            if let secondBridge, !secondBridge.isClosed { try? await secondBridge.close() }
            if let firstBridge, !firstBridge.isClosed { try? await firstBridge.close() }
            if let pid = spawnedPid {
                _ = Darwin.kill(pid, SIGTERM)
                let deadline = Date().addingTimeInterval(5)
                while Darwin.kill(pid, 0) == 0 && Date() < deadline {
                    usleep(1_000)
                }
                if Darwin.kill(pid, 0) == 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
            if RavineLibrary.isInitialized {
                #expect(throws: Never.self) { try RavineLibrary.shutdown() }
            }
            #expect(throws: Never.self) { try folder.remove() }
            if let failure { throw failure }
        }

        /// Quitting as soon as the app has spawned its engine, before it is connected, leaves no
        /// engine running.
        @MainActor @Test func quittingWhileTheEngineStartsLeavesNoneRunning() async throws {
            if RavineLibrary.isInitialized { try RavineLibrary.shutdown() }
            let folder = try E2EFolder()
            let launcher = EngineLauncher(config: EngineLaunchConfig(
                dataDirectory: folder.data,
                executableDirectory: (try EngineKind.local.path() as NSString).deletingLastPathComponent,
                environment: ["HOME": ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()],
                keychainInMemory: true, logPath: folder.root + "/engine.log",
                startupTimeout: .seconds(10), pollInterval: .milliseconds(25), restartCooldown: .seconds(2)))
            let bridge = try PresenterBridge(hosts: [(.local, .local(dataDirectory: folder.data))])
            let fleet = FleetStore(
                bridge: bridge, registry: nil,
                cliLinkReader: { LocalCliLinkState(status: .absent, linkPath: "/l", targetPath: nil, dirOnPath: false) })
            let startTask = Task { try? await launcher.ensureStartedAsync() }
            try await waitUntil("the engine is spawned") { launcher.launchCount == 1 }
            let pid = launcher.runningChildPid
            launcher.suppressAutoStart()
            await QuitWork.stopUnconnectedEngine(fleet: fleet, launcher: launcher, within: .seconds(10))
            await startTask.value
            #expect(launcher.runningChildPid == nil && isEngineLockFree(dataDirectory: folder.data))
            if let pid, launcher.runningChildPid != nil { kill(pid, SIGKILL) }
            if RavineLibrary.isInitialized { #expect(throws: Never.self) { try RavineLibrary.shutdown() } }
            #expect(throws: Never.self) { try folder.remove() }
        }

        /// With `RAVINE_NO_AUTOSTART_ENGINE=1`, `EngineLauncher` never starts `ravine-engine`.
        @Test func optOutNeverSpawnsEngine() throws {
            if RavineLibrary.isInitialized { try RavineLibrary.shutdown() }
            let folder = try E2EFolder()
            defer {
                if RavineLibrary.isInitialized { try? RavineLibrary.shutdown() }
                try? folder.remove()
            }
            let binDir = (try EngineKind.local.path() as NSString).deletingLastPathComponent
            let launcher = EngineLauncher(config: EngineLaunchConfig(
                dataDirectory: folder.data,
                executableDirectory: binDir,
                environment: ["RAVINE_NO_AUTOSTART_ENGINE": "1"],
                keychainInMemory: true
            ))
            #expect(throws: RavineError.self) { try launcher.ensureStarted() }
            #expect(launcher.launchCount == 0)
        }

        @MainActor
        private func waitUntil(_ what: String, timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            var delayMs = 1
            while !condition() {
                guard clock.now < deadline else {
                    throw E2EFailure("timed out after \(timeout) waiting for \(what)")
                }
                try await Task.sleep(for: .milliseconds(delayMs))
                delayMs = min(delayMs * 2, 15)
            }
        }
    }
}
