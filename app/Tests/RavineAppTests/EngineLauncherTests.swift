import Foundation
import RavineClient
import Synchronization
import Testing

@testable import RavineAppCore

@Suite("EngineLauncher")
struct EngineLauncherTests {
    private final class StubClient: RavineClientProtocol, @unchecked Sendable {
        func close() {}
        func engineStatus() throws(RavineError) -> EngineStatus { throw .failed(.notSupportedInMvp, message: "stub") }
        func snapshot() throws(RavineError) -> RavineProjection { throw .failed(.notSupportedInMvp, message: "stub") }
        func follow(timeoutMs: Int32) throws(RavineError) -> FollowResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func engineStop(force: Bool, appManagedOnly: Bool) throws(RavineError) { throw .failed(.notSupportedInMvp, message: "stub") }
        func computersSetup(name: String, networkMode: NetworkMode) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func computersSetup(name: String, networkMode: NetworkMode, copyIn: ImportSpec) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func computersImport(computer: UInt64, spec: ImportSpec) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func computersList() throws(RavineError) -> [ComputerSummary] { [] }
        func computersGet(computer: UInt64) throws(RavineError) -> ComputerSummary { throw .failed(.notSupportedInMvp, message: "stub") }
        func computersStart(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func computersStop(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func computersPause(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func computersResume(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func computersDrop(computer: UInt64) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func computersSshInfo(computer: UInt64) throws(RavineError) -> SshInfo { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkSetMode(computer: UInt64, mode: NetworkMode) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkAllowHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkRevokeHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkReadHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkUnreadHost(computer: UInt64, host: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkListHosts(computer: UInt64) throws(RavineError) -> HostLists { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkAddRule(computer: UInt64, rule: Rule) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkRemoveRule(computer: UInt64, id: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkGrantService(computer: UInt64, port: UInt16, name: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkRevokeService(computer: UInt64, port: UInt16) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkAskUnlisted(computer: UInt64, on: Bool) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkAnswerAsk(computer: UInt64, fingerprint: String, line: UInt32, action: AskAction, revision: UInt64) throws(RavineError) -> RavineAcceptedResult {
            throw .failed(.notSupportedInMvp, message: "stub")
        }
        func networkDismissAsk(computer: UInt64, fingerprint: String, line: UInt32) throws(RavineError) -> RavineAcceptedResult {
            throw .failed(.notSupportedInMvp, message: "stub")
        }
        func secretsAdd(name: String, allowedHosts: [String], value: SecretBytes) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func secretsList() throws(RavineError) -> [SecretSummary] { [] }
        func secretsAttach(secret: UInt64, computer: UInt64, envVar: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func secretsDetach(secret: UInt64, computer: UInt64) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func secretsDelete(secret: UInt64) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func checkpointsCreate(computer: UInt64, label: String?) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func checkpointsList(computer: UInt64) throws(RavineError) -> [CheckpointRow] { [] }
        func checkpointsRestore(computer: UInt64, checkpoint: UInt64) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func checkpointsFork(computer: UInt64, checkpoint: UInt64, name: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func checkpointsDiff(computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> [DiffRow] { [] }
        func linksListPending() throws(RavineError) -> [LinkRow] { [] }
        func linksApprove(link: UInt64) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func linksDeny(link: UInt64) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func portsList(computer: UInt64?) throws(RavineError) -> PortList { PortList(rows: [], listeners: [], grants: []) }
        func portsOpen(computer: UInt64, guestPort: UInt16, kind: PortKind) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func portsClose(port: UInt64) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func portsGrant(computer: UInt64, first: UInt16, last: UInt16) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func portsRevoke(computer: UInt64, first: UInt16, last: UInt16) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func recordEntries(_ query: RecordQuery) throws(RavineError) -> [RecordEntry] { [] }
        func recordHead(computer: UInt64?) throws(RavineError) -> RecordHead { throw .failed(.notSupportedInMvp, message: "stub") }
        func recordVerify(computer: UInt64?) throws(RavineError) -> RecordVerify { throw .failed(.notSupportedInMvp, message: "stub") }
        func recordOpinions(computer: UInt64, limit: UInt32?, afterLine: UInt64?) throws(RavineError) -> [MatcherOpinion] { [] }
        func receiptsList(computer: UInt64, sinceNs: Int64?, untilNs: Int64?) throws(RavineError) -> [ReceiptSummary] { [] }
        func receiptsGet(receipt: UInt64) throws(RavineError) -> ReceiptDetail { throw .failed(.notSupportedInMvp, message: "stub") }
        func receiptsGetBetween(computer: UInt64, from: UInt64, to: UInt64) throws(RavineError) -> ReceiptDetail { throw .failed(.notSupportedInMvp, message: "stub") }
        func receiptsExport(receipt: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?) throws(RavineError) -> ExportOutput { throw .failed(.notSupportedInMvp, message: "stub") }
        func receiptsExportBetween(computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?) throws(RavineError) -> ExportOutput { throw .failed(.notSupportedInMvp, message: "stub") }
        func networkAddToolRule(computer: UInt64, id: String, action: RuleAction, host: String, tool: ToolMatch, reason: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func extensionsList() throws(RavineError) -> ExtensionList { throw .failed(.notSupportedInMvp, message: "stub") }
        func extensionsInspect(id: String, computer: UInt64?) throws(RavineError) -> ExtensionInspect { throw .failed(.notSupportedInMvp, message: "stub") }
        func extensionsImport(manifest: Data) throws(RavineError) -> ExtensionImportResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func extensionsInstall(computer: UInt64, id: String, shownDigest: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func extensionsEnable(computer: UInt64, id: String, shownDigest: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func extensionsDisable(computer: UInt64, id: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func extensionsRemove(id: String) throws(RavineError) -> RavineAcceptedResult { throw .failed(.notSupportedInMvp, message: "stub") }
        func panelsList(where: PanelWhere?) throws(RavineError) -> PanelList { throw .failed(.notSupportedInMvp, message: "stub") }
        func panelsShow(computer: UInt64, extension: String, panel: String) throws(RavineError) -> PanelView { throw .failed(.notSupportedInMvp, message: "stub") }
    }

    @Test func resolvesNestedRavineEngineHelperBundleAndOuterAssets() throws {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/Users/test/Library/Application Support/Ravine",
            executableDirectory: "/Applications/Ravine.app/Contents/MacOS",
            environment: [:]
        )
        let nestedEngine = "/Applications/Ravine.app/Contents/Helpers/RavineEngine.app/Contents/MacOS/ravine-engine"
        let files: Set<String> = [
            nestedEngine,
            "/Applications/Ravine.app/Contents/MacOS/ravine-engine",
            "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
            "/Applications/Ravine.app/Contents/MacOS/gvproxy",
            "/Applications/Ravine.app/Contents/Frameworks/libkrun.dylib",
            "/Applications/Ravine.app/Contents/Resources/Image",
        ]
        let execs: Set<String> = [
            nestedEngine,
            "/Applications/Ravine.app/Contents/MacOS/ravine-engine",
            "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
            "/Applications/Ravine.app/Contents/MacOS/gvproxy",
        ]
        let plan = try #require(EngineLaunchPlan.resolve(
            config: cfg,
            fileExists: { files.contains($0) },
            isExecutable: { execs.contains($0) }
        ))
        #expect(plan.executablePath == nestedEngine)
        #expect(plan.usesHelperDriver)
        #expect(plan.arguments == [
            "--data", "/Users/test/Library/Application Support/Ravine",
            "--managed-by-app",
            "--driver", "helper",
            "--helper", "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
            "--base-disk", "/Users/test/Library/Application Support/Ravine/base/disk.raw",
            "--kernel", "/Applications/Ravine.app/Contents/Resources/Image",
            "--libkrun", "/Applications/Ravine.app/Contents/Frameworks/libkrun.dylib",
            "--gvproxy", "/Applications/Ravine.app/Contents/MacOS/gvproxy",
        ])
    }

    @Test func resolvesBundledLocalEngineWhenBaseDiskAbsent() throws {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/Users/test/Library/Application Support/Ravine",
            executableDirectory: "/Applications/Ravine.app/Contents/MacOS",
            environment: [:]
        )
        let executables: Set<String> = [
            "/Applications/Ravine.app/Contents/MacOS/ravine-engine",
            "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
        ]
        let plan = try #require(EngineLaunchPlan.resolve(
            config: cfg,
            fileExists: { executables.contains($0) },
            isExecutable: { executables.contains($0) }
        ))
        #expect(plan.executablePath == "/Applications/Ravine.app/Contents/MacOS/ravine-engine")
        #expect(plan.arguments == ["--data", "/Users/test/Library/Application Support/Ravine", "--managed-by-app"])
        #expect(!plan.usesHelperDriver)
    }

    @Test func resolvesHelperDriverWhenHelperAndBaseDiskPresent() throws {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/Users/test/Library/Application Support/Ravine",
            executableDirectory: "/Applications/Ravine.app/Contents/MacOS",
            environment: ["RAVINE_ENGINE_LAUNCHD": "1"]
        )
        let files: Set<String> = [
            "/Applications/Ravine.app/Contents/MacOS/ravine-engine",
            "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
            "/Applications/Ravine.app/Contents/MacOS/gvproxy",
            "/Applications/Ravine.app/Contents/Frameworks/libkrun.dylib",
            "/Applications/Ravine.app/Contents/Resources/Image",
            "/Users/test/Library/Application Support/Ravine/base/disk.raw",
        ]
        let execs: Set<String> = [
            "/Applications/Ravine.app/Contents/MacOS/ravine-engine",
            "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
            "/Applications/Ravine.app/Contents/MacOS/gvproxy",
        ]
        let plan = try #require(EngineLaunchPlan.resolve(
            config: cfg,
            fileExists: { files.contains($0) },
            isExecutable: { execs.contains($0) }
        ))
        #expect(plan.usesHelperDriver)
        #expect(plan.arguments == [
            "--data", "/Users/test/Library/Application Support/Ravine",
            "--managed-by-app",
            "--driver", "helper",
            "--helper", "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
            "--base-disk", "/Users/test/Library/Application Support/Ravine/base/disk.raw",
            "--kernel", "/Applications/Ravine.app/Contents/Resources/Image",
            "--libkrun", "/Applications/Ravine.app/Contents/Frameworks/libkrun.dylib",
            "--gvproxy", "/Applications/Ravine.app/Contents/MacOS/gvproxy",
            "--launchd",
        ])
    }

    @Test func resolvesHelperDriverBeforeFirstBaseDiskWhenBundledRuntimePresent() throws {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/Users/test/Library/Application Support/Ravine",
            executableDirectory: "/Applications/Ravine.app/Contents/MacOS",
            environment: [:]
        )
        let files: Set<String> = [
            "/Applications/Ravine.app/Contents/MacOS/ravine-engine",
            "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
            "/Applications/Ravine.app/Contents/MacOS/gvproxy",
            "/Applications/Ravine.app/Contents/Frameworks/libkrun.dylib",
            "/Applications/Ravine.app/Contents/Resources/Image",
        ]
        let execs: Set<String> = [
            "/Applications/Ravine.app/Contents/MacOS/ravine-engine",
            "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
            "/Applications/Ravine.app/Contents/MacOS/gvproxy",
        ]
        let plan = try #require(EngineLaunchPlan.resolve(
            config: cfg,
            fileExists: { files.contains($0) },
            isExecutable: { execs.contains($0) }
        ))
        #expect(plan.usesHelperDriver)
        #expect(plan.arguments == [
            "--data", "/Users/test/Library/Application Support/Ravine",
            "--managed-by-app",
            "--driver", "helper",
            "--helper", "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
            "--base-disk", "/Users/test/Library/Application Support/Ravine/base/disk.raw",
            "--kernel", "/Applications/Ravine.app/Contents/Resources/Image",
            "--libkrun", "/Applications/Ravine.app/Contents/Frameworks/libkrun.dylib",
            "--gvproxy", "/Applications/Ravine.app/Contents/MacOS/gvproxy",
        ])
    }

    @Test func signedBundleRuntimeBeatsDataBaseCopiesUnlessEnvOverrides() throws {
        let dataDir = "/Users/test/Library/Application Support/Ravine"
        let files: Set<String> = [
            "/Applications/Ravine.app/Contents/MacOS/ravine-engine",
            "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
            "/Applications/Ravine.app/Contents/MacOS/gvproxy",
            "/Applications/Ravine.app/Contents/Frameworks/libkrun.dylib",
            "/Applications/Ravine.app/Contents/Resources/Image",
            "\(dataDir)/base/disk.raw",
            "\(dataDir)/base/Image",
            "\(dataDir)/base/libkrun.dylib",
            "\(dataDir)/base/gvproxy",
            "/opt/dev/Image",
        ]
        let execs: Set<String> = [
            "/Applications/Ravine.app/Contents/MacOS/ravine-engine",
            "/Applications/Ravine.app/Contents/MacOS/ravine-helper",
            "/Applications/Ravine.app/Contents/MacOS/gvproxy",
            "\(dataDir)/base/gvproxy",
        ]
        let bundleFirst = try #require(EngineLaunchPlan.resolve(
            config: EngineLaunchConfig(
                dataDirectory: dataDir,
                executableDirectory: "/Applications/Ravine.app/Contents/MacOS",
                environment: [:]
            ),
            fileExists: { files.contains($0) },
            isExecutable: { execs.contains($0) }
        ))
        #expect(bundleFirst.arguments.contains("/Applications/Ravine.app/Contents/Resources/Image"))
        #expect(bundleFirst.arguments.contains("/Applications/Ravine.app/Contents/Frameworks/libkrun.dylib"))
        #expect(bundleFirst.arguments.contains("/Applications/Ravine.app/Contents/MacOS/gvproxy"))
        #expect(!bundleFirst.arguments.contains("\(dataDir)/base/Image"))
        #expect(!bundleFirst.arguments.contains("\(dataDir)/base/libkrun.dylib"))
        #expect(!bundleFirst.arguments.contains("\(dataDir)/base/gvproxy"))

        let envOverride = try #require(EngineLaunchPlan.resolve(
            config: EngineLaunchConfig(
                dataDirectory: dataDir,
                executableDirectory: "/Applications/Ravine.app/Contents/MacOS",
                environment: ["RAVINE_KERNEL": "/opt/dev/Image"]
            ),
            fileExists: { files.contains($0) },
            isExecutable: { execs.contains($0) }
        ))
        #expect(envOverride.arguments.contains("/opt/dev/Image"))
        #expect(envOverride.arguments.contains("/Applications/Ravine.app/Contents/Frameworks/libkrun.dylib"))
    }

    @Test func baseImageStatusReadsOfflineDiagnosticAndIgnoresReadyState() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ravine-status-\(UUID().uuidString)")
        let baseDir = dir.appendingPathComponent("base")
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let statusFile = baseDir.appendingPathComponent("status.json")
        try """
        {"state":"offline","downloaded_bytes":0,"total_bytes":943232000,"image":"Ubuntu 26.04 LTS arm64","message":"No internet connection. Ravine needs to download Ubuntu 26.04 LTS arm64 (~943 MB) before creating the first Linux computer."}
        """.write(to: statusFile, atomically: true, encoding: .utf8)

        let offline = try #require(BaseImageStatus.read(dataDirectory: dir.path))
        #expect(offline.state == .offline)
        #expect(offline.totalBytes == 943_232_000)
        #expect(offline.failureDiagnostic?.contains("943 MB") == true)

        try """
        {"state":"ready","downloaded_bytes":943232000,"total_bytes":943232000,"image":"Ubuntu 26.04 LTS arm64","message":"Base Linux image is ready."}
        """.write(to: statusFile, atomically: true, encoding: .utf8)

        let ready = try #require(BaseImageStatus.read(dataDirectory: dir.path))
        #expect(ready.state == .ready)
        #expect(ready.failureDiagnostic == nil)
        #expect(!ready.isActive)
        #expect(ready.compactSubtitle == nil)
    }

    @Test func baseImageStatusFormatsDownloadConversionAndPrepStages() {
        let downloading = BaseImageStatus(
            state: .downloading,
            downloadedBytes: 412_000_000,
            totalBytes: 928_380_928,
            image: "Ubuntu 26.04 LTS arm64 cloud image",
            message: "Downloading Ubuntu 26.04 arm64 cloud image."
        )
        #expect(downloading.isActive)
        #expect(downloading.shortImageName == "Ubuntu 26.04")
        #expect(downloading.phaseTitle == "Downloading Ubuntu 26.04")
        #expect(downloading.percent == 44)
        #expect(downloading.detailText == "412 / 928 MB · 44%")
        #expect(downloading.captionText == "One-time setup for Linux computers.")
        #expect(downloading.compactSubtitle == "Downloading · 44%")

        let converting = BaseImageStatus(
            state: .converting,
            downloadedBytes: 1_200_000_000,
            totalBytes: 2_684_354_560,
            image: "Ubuntu 26.04 LTS arm64",
            message: "Converting Ubuntu image to whole-disk ext4."
        )
        #expect(converting.isActive)
        #expect(converting.phaseTitle == "Converting disk image")
        #expect(converting.percent == 45)
        #expect(converting.detailText == "1.2 / 2.7 GB · 45%")
        #expect(converting.compactSubtitle == "Converting · 45%")

        let convertingStart = BaseImageStatus(
            state: .converting,
            downloadedBytes: 0,
            totalBytes: 0,
            image: "Ubuntu 26.04 LTS arm64",
            message: "Converting Ubuntu image to whole-disk ext4."
        )
        #expect(convertingStart.isActive)
        #expect(convertingStart.fraction == nil)
        #expect(convertingStart.detailText == "Starting…")
        #expect(convertingStart.compactSubtitle == "Converting…")

        let preparing = BaseImageStatus(
            state: .preparing,
            downloadedBytes: 1,
            totalBytes: 3,
            image: "Ubuntu 26.04 LTS arm64",
            message: "Shutting down offline setup VM."
        )
        #expect(preparing.isActive)
        #expect(preparing.fraction == nil)
        #expect(preparing.phaseTitle == "Preparing Linux image")
        #expect(preparing.detailText == "Step 2 of 3")
        #expect(preparing.captionText == "Shutting down offline setup VM.")
        #expect(preparing.compactSubtitle == "Preparing · 2/3")
    }

    @Test func respectsOptOutAndRejectsMissingOrFlagLikePaths() {
        let disabled = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: ["RAVINE_NO_AUTOSTART_ENGINE": "1"]
        )
        #expect(EngineLaunchPlan.resolve(config: disabled, fileExists: { _ in true }, isExecutable: { _ in true }) == nil)

        let flagData = EngineLaunchConfig(
            dataDirectory: "--keychain-in-memory",
            executableDirectory: "/app/MacOS",
            environment: [:]
        )
        #expect(EngineLaunchPlan.resolve(config: flagData, fileExists: { _ in true }, isExecutable: { _ in true }) == nil)

        let missingBin = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:]
        )
        #expect(EngineLaunchPlan.resolve(config: missingBin, fileExists: { _ in false }, isExecutable: { _ in false }) == nil)
    }

    @Test func bundledConfigNeverPlacesLogInsideDataDirectory() {
        let inside = EngineLaunchConfig.bundledApp(
            environment: ["HOME": "/Users/test", "RAVINE_DATA": "/Users/test/Library/Logs/Ravine"],
            executableDirectory: "/Applications/Ravine.app/Contents/MacOS"
        )
        #expect(inside.logPath == nil)

        let separate = EngineLaunchConfig.bundledApp(
            environment: ["HOME": "/Users/test"],
            executableDirectory: "/Applications/Ravine.app/Contents/MacOS"
        )
        #expect(separate.logPath == "/Users/test/Library/Logs/Ravine/engine.log")
    }

    @Test func childEnvironmentStripsRavineDataAndTracingVars() {
        let env = EngineLauncher.childEnvironment(from: [
            "HOME": "/Users/test",
            "PATH": "/usr/bin:/bin",
            "RAVINE_DATA": "/tmp/other",
            "RAVINE_TRACE": "full",
            "RAVINE_TRACE_FILE": "/tmp/trace.jsonl",
            "RAVINE_KERNEL": "/opt/Image",
            "RAVINE_BASE_IMAGE_URL": "https://example.test/ubuntu.img",
            "RAVINE_BASE_IMAGE_SHA256": "0123456789abcdef",
        ])
        #expect(env.contains("HOME=/Users/test"))
        #expect(env.contains("PATH=/usr/bin:/bin"))
        #expect(env.contains("RAVINE_KERNEL=/opt/Image"))
        #expect(env.contains("RAVINE_BASE_IMAGE_URL=https://example.test/ubuntu.img"))
        #expect(env.contains("RAVINE_BASE_IMAGE_SHA256=0123456789abcdef"))
        #expect(!env.contains { $0.hasPrefix("RAVINE_DATA=") })
        #expect(!env.contains { $0.hasPrefix("RAVINE_TRACE") })
    }

    @Test func connectsWithoutSpawningWhenEngineAlreadyListening() throws {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:]
        )
        let launcher = EngineLauncher(
            config: cfg,
            openClient: { _ in StubClient() },
            spawnProcess: { _, _ in Issue.record("must not spawn when already listening"); return SpawnedEngine() },
            fileExists: { _ in true },
            isExecutable: { _ in true }
        )
        _ = try launcher.open()
        #expect(launcher.launchCount == 0)
    }

    @Test func spawnsOnceOnUnreachableAndConnectsOnceReady() throws {
        let attempts = Mutex(0)
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:],
            startupTimeout: .seconds(1),
            pollInterval: .milliseconds(5),
            restartCooldown: .seconds(5)
        )
        let launcher = EngineLauncher(
            config: cfg,
            openClient: { _ throws(RavineError) in
                let n = attempts.withLock { v -> Int in v += 1; return v }
                if n < 3 { throw .failed(.engineUnreachable, message: "not up yet") }
                return StubClient()
            },
            spawnProcess: { _, _ in SpawnedEngine(syntheticExited: false) },
            fileExists: { _ in true },
            isExecutable: { _ in true }
        )
        _ = try launcher.open()
        #expect(launcher.launchCount == 1)
        #expect(attempts.withLock { $0 } == 3)
    }

    @Test func stopsWaitingOnEarlyExitAndEnforcesCooldown() {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:],
            startupTimeout: .seconds(5),
            pollInterval: .milliseconds(5),
            restartCooldown: .seconds(30)
        )
        let launcher = EngineLauncher(
            config: cfg,
            openClient: { _ throws(RavineError) in throw .failed(.engineUnreachable, message: "still down") },
            spawnProcess: { _, _ in SpawnedEngine(syntheticExited: true) },
            fileExists: { _ in true },
            isExecutable: { _ in true }
        )

        #expect(throws: RavineError.self) { _ = try launcher.open() }
        #expect(launcher.launchCount == 1)

        // Second attempt inside cooldown must not spawn again.
        #expect(throws: RavineError.self) { _ = try launcher.open() }
        #expect(launcher.launchCount == 1)
    }

    @Test func connectsToWinnerWhenChildExitsDueToLockRace() throws {
        let attempts = Mutex(0)
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:],
            startupTimeout: .seconds(1),
            pollInterval: .milliseconds(5),
            restartCooldown: .seconds(5)
        )
        let launcher = EngineLauncher(
            config: cfg,
            openClient: { _ throws(RavineError) in
                let n = attempts.withLock { v -> Int in v += 1; return v }
                // Attempt 1 fails (triggers spawn), child exits immediately (lost flock race),
                // attempt 2 connects to the winning engine.
                if n == 1 { throw .failed(.engineUnreachable, message: "racing") }
                return StubClient()
            },
            spawnProcess: { _, _ in SpawnedEngine(syntheticExited: true) },
            fileExists: { _ in true },
            isExecutable: { _ in true }
        )
        _ = try launcher.open()
        #expect(launcher.launchCount == 1)
    }

    @Test func suppressAutoStartPreventsRespawnDuringQuit() {
        let cfg = EngineLaunchConfig(
            dataDirectory: "/tmp/d",
            executableDirectory: "/app/MacOS",
            environment: [:],
            startupTimeout: .seconds(1),
            pollInterval: .milliseconds(5),
            restartCooldown: .seconds(5)
        )
        let launcher = EngineLauncher(
            config: cfg,
            openClient: { _ throws(RavineError) in
                throw .failed(.engineUnreachable, message: "stopped")
            },
            spawnProcess: { _, _ in SpawnedEngine() },
            fileExists: { _ in true },
            isExecutable: { _ in true }
        )
        launcher.suppressAutoStart()
        #expect(throws: RavineError.self) {
            _ = try launcher.open()
        }
        #expect(launcher.launchCount == 0)
    }
}
