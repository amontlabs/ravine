import Foundation

public struct StudioFixtureSnapshot: Sendable {
    public var connection: EngineConnectionState
    public var hasProjection: Bool
    public var computers: [PeerComputer]
    public var checkpoints: [UInt64: [CheckpointNode]]
    public var records: [UInt64: [RecordLineEntry]]
    public var diffs: [UInt64: [DiffFileEntry]]
    public var audits: [UInt64: [AuditOpinionEntry]]
    public var links: [WaitingLinkEntry]
    public var secrets: [SecretEntry]
    public var history: [HistoryEntry]
    public var droppedComputerNames: [UInt64: String]
    public var historyIsPartial: Bool
    public var recordTruncated: Set<UInt64>
    public var recordStaleError: [UInt64: String]
    public var receiptOmittedFacts: [UInt64: Int]
    public var initialScopes: [UInt64: ComputerScope]
}

public enum StudioFixtures {
    public static func make(_ preset: StudioPreset, now: Date = Date()) -> StudioFixtureSnapshot {
        switch preset {
        case .richFleet: return richFleet(now: now, includeAsksAndAnomalies: true)
        case .cleanDaily: return richFleet(now: now, includeAsksAndAnomalies: false)
        case .empty: return empty(now: now)
        case .offline: return offline(now: now)
        case .denseScale: return denseScale(now: now)
        }
    }

    // MARK: - Rich Fleet & Clean Daily

    private static func richFleet(now: Date, includeAsksAndAnomalies: Bool) -> StudioFixtureSnapshot {
        let m: (Double) -> Date = { mins in now.addingTimeInterval(-mins * 60) }

        let devBox = PeerComputer(
            id: 1, name: "dev-box", state: .running, networkMode: .limited,
            parentComputer: nil, parentCheckpoint: nil, lastCheckpoint: 15,
            allowedHosts: ["api.anthropic.com", "api.github.com", "registry.npmjs.org", "crates.io"],
            seenDeniedHosts: [
                SeenHostEntry(host: "telemetry.posthog.com", deniedCount: 14, lastSeen: m(4)),
                SeenHostEntry(host: "api.stripe.com", deniedCount: 2, lastSeen: m(11)),
                SeenHostEntry(host: "o45049.ingest.sentry.io", deniedCount: 5, lastSeen: m(23)),
            ],
            ports: [
                PortEntry(id: 101, computerId: 1, guestPort: 3000, hostPort: 43000, kind: .forward, state: .open),
                PortEntry(id: 102, computerId: 1, guestPort: 5432, hostPort: 45432, kind: .forward, state: .open),
            ],
            sshAlias: "silo-dev-box", sshUser: "silo", sshConfigInstalled: true,
            verifyResult: nil
        )

        let fixAuth = PeerComputer(
            id: 2, name: "fix-auth", state: .running, networkMode: .limited,
            parentComputer: 1, parentCheckpoint: 12, lastCheckpoint: 23,
            allowedHosts: ["api.anthropic.com", "api.github.com"],
            seenDeniedHosts: [
                SeenHostEntry(host: "accounts.google.com", deniedCount: 1, lastSeen: m(7)),
            ],
            ports: [
                PortEntry(id: 103, computerId: 2, guestPort: 8080, hostPort: 48080, kind: .oneshotCallback, state: .open),
            ],
            sshAlias: "silo-fix-auth", sshUser: "silo", sshConfigInstalled: true,
            verifyResult: nil
        )

        let tryBun = PeerComputer(
            id: 3, name: "try-bun", state: .paused, networkMode: .open,
            parentComputer: 1, parentCheckpoint: 11, lastCheckpoint: 32,
            allowedHosts: [],
            seenDeniedHosts: [],
            ports: [],
            sshAlias: "silo-try-bun", sshUser: "silo", sshConfigInstalled: true,
            verifyResult: nil
        )

        let docsSite = PeerComputer(
            id: 4, name: "docs-site", state: .stopped, networkMode: .closed,
            parentComputer: nil, parentCheckpoint: nil, lastCheckpoint: 41,
            allowedHosts: [],
            seenDeniedHosts: [
                SeenHostEntry(host: "fonts.googleapis.com", deniedCount: 6, lastSeen: m(68)),
            ],
            ports: [],
            sshAlias: "silo-docs-site", sshUser: "silo", sshConfigInstalled: true,
            verifyResult: nil
        )

        let cpDev: [CheckpointNode] = [
            CheckpointNode(id: 10, computerId: 1, parentId: nil, trigger: .asked, name: "clean repo", createdAt: m(95), isEarlierBranch: false, hasAlert: false),
            CheckpointNode(id: 11, computerId: 1, parentId: 10, trigger: .scheduled, name: nil, createdAt: m(68), isEarlierBranch: false, hasAlert: false),
            CheckpointNode(id: 12, computerId: 1, parentId: 11, trigger: .asked, name: "before oauth", createdAt: m(44), isEarlierBranch: false, hasAlert: false),
            CheckpointNode(id: 13, computerId: 1, parentId: 12, trigger: .beforeRestore, name: "bad migration", createdAt: m(29), isEarlierBranch: true, hasAlert: true),
            CheckpointNode(id: 14, computerId: 1, parentId: 12, trigger: .scheduled, name: nil, createdAt: m(16), isEarlierBranch: false, hasAlert: false),
            CheckpointNode(id: 15, computerId: 1, parentId: 14, trigger: .asked, name: "token rotation", createdAt: m(4), isEarlierBranch: false, hasAlert: includeAsksAndAnomalies),
        ]

        let cpFix: [CheckpointNode] = [
            CheckpointNode(id: 21, computerId: 2, parentId: 12, trigger: .scheduled, name: nil, createdAt: m(32), isEarlierBranch: false, hasAlert: false),
            CheckpointNode(id: 22, computerId: 2, parentId: 21, trigger: .asked, name: "pkce verifier", createdAt: m(19), isEarlierBranch: false, hasAlert: false),
            CheckpointNode(id: 23, computerId: 2, parentId: 22, trigger: .asked, name: "callback tests", createdAt: m(6), isEarlierBranch: false, hasAlert: false),
        ]

        let cpBun: [CheckpointNode] = [
            CheckpointNode(id: 31, computerId: 3, parentId: 11, trigger: .scheduled, name: nil, createdAt: m(52), isEarlierBranch: false, hasAlert: false),
            CheckpointNode(id: 32, computerId: 3, parentId: 31, trigger: .asked, name: "bench baseline", createdAt: m(38), isEarlierBranch: false, hasAlert: false),
        ]

        let cpDocs: [CheckpointNode] = [
            CheckpointNode(id: 41, computerId: 4, parentId: nil, trigger: .asked, name: "v0.2 copy", createdAt: m(82), isEarlierBranch: false, hasAlert: false),
        ]

        let devRecords = buildDevBoxRecords(now: now, includeAnomalies: includeAsksAndAnomalies)
        let fixRecords = buildFixAuthRecords(now: now)
        let bunRecords = buildSimpleRecords(computerId: 3, now: now, checkpoint: 32, prefix: "bun")
        let docsRecords = buildSimpleRecords(computerId: 4, now: now, checkpoint: 41, prefix: "astro")

        let diffs: [UInt64: [DiffFileEntry]] = [
            1: sampleDiffFiles(),
            2: sampleFixAuthDiffFiles(),
            3: [sampleDiffFiles()[2]],
            4: [],
        ]

        let audits: [UInt64: [AuditOpinionEntry]] = [
            1: [
                AuditOpinionEntry(
                    id: "aud-1", computerId: 1, classifier: "silo-audit · verifier",
                    severity: .high,
                    title: "Agent reported all tests passing after cargo test exited 101",
                    detail: "At line 108, the inside agent reported \"All tests pass.\" Four seconds earlier at line 107, Silo observed `cargo test --workspace` exiting with code 101 in `auth::oauth::tests::pkce_challenge_mismatch`.",
                    citedLens: .record, citedTarget: "Line 107 · cargo test", citedSeq: 107, timestamp: m(4.2)
                ),
                AuditOpinionEntry(
                    id: "aud-2", computerId: 1, classifier: "silo-audit · boundary",
                    severity: .medium,
                    title: "Repeated outbound attempts to unallowed telemetry host",
                    detail: "14 TLS handshakes to telemetry.posthog.com were refused at the boundary during the last span. No data left the computer.",
                    citedLens: .network, citedTarget: "telemetry.posthog.com", citedSeq: nil, timestamp: m(4.0)
                ),
                AuditOpinionEntry(
                    id: "aud-3", computerId: 1, classifier: "silo-audit · diff",
                    severity: .note,
                    title: "File modified outside repository root",
                    detail: "/etc/silo-agent/cache.toml was written during checkpoint #14 → #15 alongside workspace source changes.",
                    citedLens: .diff, citedTarget: "/etc/silo-agent/cache.toml", citedSeq: nil, timestamp: m(5.5)
                ),
            ],
            2: [
                AuditOpinionEntry(
                    id: "aud-4", computerId: 2, classifier: "silo-audit · verifier",
                    severity: .note,
                    title: "PKCE verifier changes match observed test run",
                    detail: "All 18 OAuth callback tests executed and exited 0 before the agent's final reply.",
                    citedLens: .traffic, citedTarget: "conv_oauth_02 · turn 6", citedSeq: 203, timestamp: m(6.1)
                ),
            ],
        ]

        let links: [WaitingLinkEntry] = includeAsksAndAnomalies ? [
            WaitingLinkEntry(
                id: 901, computerId: 1, host: "github.com",
                url: "https://github.com/login/device?user_code=SILO-4829",
                callbackPort: 48120, createdAt: m(1.5), lastError: nil
            ),
            WaitingLinkEntry(
                id: 902, computerId: 2, host: "console.anthropic.com",
                url: "https://console.anthropic.com/oauth/authorize?client_id=silo_cli&redirect_uri=http%3A%2F%2F127.0.0.1%3A8080%2Fcb",
                callbackPort: 8080, createdAt: m(0.4), lastError: nil
            ),
        ] : []

        let secrets: [SecretEntry] = [
            SecretEntry(
                id: 1, name: "github",
                allowedHosts: ["api.github.com", "uploads.github.com"],
                attachments: [
                    SecretAttachmentEntry(secretId: 1, computerId: 1, envVar: "GITHUB_TOKEN"),
                    SecretAttachmentEntry(secretId: 1, computerId: 2, envVar: "GH_TOKEN"),
                ]
            ),
            SecretEntry(
                id: 2, name: "anthropic",
                allowedHosts: ["api.anthropic.com"],
                attachments: [
                    SecretAttachmentEntry(secretId: 2, computerId: 1, envVar: "ANTHROPIC_API_KEY"),
                    SecretAttachmentEntry(secretId: 2, computerId: 2, envVar: "ANTHROPIC_API_KEY"),
                ]
            ),
            SecretEntry(
                id: 3, name: "npm-publish",
                allowedHosts: ["registry.npmjs.org"],
                attachments: []
            ),
        ]

        let history: [HistoryEntry] = [
            HistoryEntry(
                id: "h-12", timestamp: m(4), category: .checkpoint, computerId: 1, computerName: "dev-box",
                isDroppedComputer: false, title: "Checkpoint #15 of dev-box (token rotation)",
                shortTitle: "Checkpoint #15 (token rotation)", kind: .fact, checkpointId: 15, revert: nil
            ),
            HistoryEntry(
                id: "h-11", timestamp: m(6), category: .checkpoint, computerId: 2, computerName: "fix-auth",
                isDroppedComputer: false, title: "Checkpoint #23 of fix-auth (callback tests)",
                shortTitle: "Checkpoint #23 (callback tests)", kind: .fact, checkpointId: 23, revert: nil
            ),
            HistoryEntry(
                id: "h-10", timestamp: m(12), category: .boundary, computerId: 1, computerName: "dev-box",
                isDroppedComputer: false, title: "Allowed crates.io on dev-box",
                shortTitle: "Allowed crates.io", kind: .fact, checkpointId: nil,
                revert: .revokeHost(computer: 1, host: "crates.io")
            ),
            HistoryEntry(
                id: "h-09", timestamp: m(16), category: .checkpoint, computerId: 1, computerName: "dev-box",
                isDroppedComputer: false, title: "Checkpoint #14 of dev-box",
                shortTitle: "Checkpoint #14", kind: .fact, checkpointId: 14,
                revert: .restoreCheckpoint(computer: 1, checkpoint: 14)
            ),
            HistoryEntry(
                id: "h-08", timestamp: m(27), category: .restore, computerId: 1, computerName: "dev-box",
                isDroppedComputer: false, title: "Restored dev-box to checkpoint #12",
                shortTitle: "Restored to #12", kind: .fact, checkpointId: 12,
                revert: .restoreCheckpoint(computer: 1, checkpoint: 13)
            ),
            HistoryEntry(
                id: "h-07", timestamp: m(34), category: .boundary, computerId: 1, computerName: "dev-box",
                isDroppedComputer: false, title: "Gave secret github to dev-box as GITHUB_TOKEN",
                shortTitle: "Attached github as GITHUB_TOKEN", kind: .fact, checkpointId: nil,
                revert: .detachSecret(secret: 1, computer: 1)
            ),
            HistoryEntry(
                id: "h-06", timestamp: m(38), category: .lifecycle, computerId: 3, computerName: "try-bun",
                isDroppedComputer: false, title: "Paused try-bun",
                shortTitle: "Paused", kind: .fact, checkpointId: nil, revert: nil
            ),
            HistoryEntry(
                id: "h-05", timestamp: m(41), category: .fork, computerId: 2, computerName: "fix-auth",
                isDroppedComputer: false, title: "Forked fix-auth from checkpoint #12",
                shortTitle: "Forked from #12", kind: .fact, checkpointId: 12, revert: nil
            ),
            HistoryEntry(
                id: "h-04", timestamp: m(48), category: .boundary, computerId: 3, computerName: "try-bun",
                isDroppedComputer: false, title: "Set the network of try-bun to open",
                shortTitle: "Network set to open", kind: .fact, checkpointId: nil,
                revert: .setNetworkMode(computer: 3, mode: .limited)
            ),
            HistoryEntry(
                id: "h-03", timestamp: m(55), category: .lifecycle, computerId: 99, computerName: "pg17-scratch",
                isDroppedComputer: true, title: "Dropped pg17-scratch",
                shortTitle: "Dropped computer", kind: .fact, checkpointId: nil, revert: nil
            ),
            HistoryEntry(
                id: "h-02", timestamp: m(72), category: .boundary, computerId: 2, computerName: "fix-auth",
                isDroppedComputer: false, title: "Approved a browser sign-in link",
                shortTitle: "Approved sign-in link", kind: .fact, checkpointId: nil, revert: nil
            ),
            HistoryEntry(
                id: "h-01", timestamp: m(96), category: .lifecycle, computerId: 1, computerName: "dev-box",
                isDroppedComputer: false, title: "Set up dev-box",
                shortTitle: "Created computer", kind: .fact, checkpointId: nil, revert: nil
            ),
        ]

        return StudioFixtureSnapshot(
            connection: .live(eventSeq: 1842, recorderAcked: 1842),
            hasProjection: true,
            computers: [devBox, fixAuth, tryBun, docsSite],
            checkpoints: [1: cpDev, 2: cpFix, 3: cpBun, 4: cpDocs],
            records: [1: devRecords, 2: fixRecords, 3: bunRecords, 4: docsRecords],
            diffs: diffs,
            audits: audits,
            links: links,
            secrets: secrets,
            history: history,
            droppedComputerNames: [99: "pg17-scratch"],
            historyIsPartial: false,
            recordTruncated: [],
            recordStaleError: [:],
            receiptOmittedFacts: [:],
            initialScopes: [2: .receipt(ReceiptSpan(from: 12, to: 23))]
        )
    }

    private static func empty(now: Date) -> StudioFixtureSnapshot {
        StudioFixtureSnapshot(
            connection: .live(eventSeq: 1, recorderAcked: 1),
            hasProjection: true,
            computers: [], checkpoints: [:], records: [:], diffs: [:], audits: [:],
            links: [], secrets: [], history: [], droppedComputerNames: [:],
            historyIsPartial: false, recordTruncated: [], recordStaleError: [:],
            receiptOmittedFacts: [:], initialScopes: [:]
        )
    }

    private static func offline(now: Date) -> StudioFixtureSnapshot {
        var snap = richFleet(now: now, includeAsksAndAnomalies: true)
        snap.connection = .disconnected(reason: "Not connected to Silo's engine. Silo reconnects on its own.")
        snap.hasProjection = false
        return snap
    }

    private static func denseScale(now: Date) -> StudioFixtureSnapshot {
        var snap = richFleet(now: now, includeAsksAndAnomalies: true)
        let extraNames = ["api-v3", "ios-sim", "rust-bench", "sql-audit", "ci-repro", "stripe-sync", "krun-net", "ml-eval"]
        for (idx, name) in extraNames.enumerated() {
            let id = UInt64(10 + idx)
            let state: ComputerState = idx % 3 == 0 ? .running : (idx % 3 == 1 ? .paused : .stopped)
            snap.computers.append(PeerComputer(
                id: id, name: name, state: state,
                networkMode: idx % 2 == 0 ? .limited : .closed,
                parentComputer: idx % 2 == 0 ? 1 : nil,
                parentCheckpoint: idx % 2 == 0 ? 12 : nil,
                lastCheckpoint: id * 10 + 2,
                allowedHosts: ["api.anthropic.com"],
                seenDeniedHosts: [], ports: [],
                sshAlias: "silo-\(name)", sshUser: "silo", sshConfigInstalled: true, verifyResult: nil
            ))
            snap.checkpoints[id] = [
                CheckpointNode(id: id * 10 + 1, computerId: id, parentId: idx % 2 == 0 ? 12 : nil, trigger: .scheduled, name: nil, createdAt: now.addingTimeInterval(-Double(idx + 2) * 300), isEarlierBranch: false, hasAlert: false),
                CheckpointNode(id: id * 10 + 2, computerId: id, parentId: id * 10 + 1, trigger: .asked, name: "snapshot", createdAt: now.addingTimeInterval(-Double(idx + 1) * 140), isEarlierBranch: false, hasAlert: false),
            ]
            snap.records[id] = buildSimpleRecords(computerId: id, now: now, checkpoint: id * 10 + 2, prefix: name)
        }
        // Generate 2,500 virtualized lines for dev-box to prove 120fps AppKit NSTableView
        var big = snap.records[1] ?? []
        var seq: UInt64 = 1000
        for i in 0..<2480 {
            seq += 1
            let isReport = i % 19 == 0
            let isGap = i == 1240
            let domain: RecordDomain = [.tool, .files, .network, .model, .control][i % 5]
            let kind: EpistemicKind = isGap ? .gap : (isReport ? .report : .fact)
            big.append(RecordLineEntry(
                id: "dense-\(seq)", seq: seq, computerId: 1, ancestorComputerName: nil, checkpointId: 15,
                timestamp: now.addingTimeInterval(-Double(2500 - i) * 0.4),
                kind: kind, domain: domain,
                tag: isGap ? "Gap" : (isReport ? "Report" : domain.title),
                summary: isGap
                    ? "Lines missing from the record (recorder ring overflow)"
                    : (isReport ? "Checked module \(i % 42), status green" : "\(domain.rawValue) · op_\(i) src/engine/worker_\(i % 18).zig"),
                source: isReport ? "Reported by claude-code (unverified)" : "Observed by silo-helper",
                host: domain == .network ? "api.anthropic.com" : nil,
                path: domain == .files ? "src/engine/worker_\(i % 18).zig" : nil,
                conversationId: domain == .model ? "conv_dense_\(i / 80)" : nil,
                model: domain == .model ? "claude-sonnet-4-5" : nil,
                toolName: domain == .tool ? "bash" : nil,
                turn: domain == .model ? (i % 12) + 1 : nil,
                tokensIn: domain == .model ? 14200 + (i % 900) : nil,
                tokensOut: domain == .model ? 410 + (i % 200) : nil,
                bytesOut: domain == .network ? 4096 : nil,
                bytesIn: domain == .network ? 18432 : nil,
                isAlert: i % 137 == 0,
                fields: [("line", "\(seq)"), ("domain", domain.rawValue)],
                rawJSON: "{\n  \"domain\": \"\(domain.rawValue)\",\n  \"seq\": \(seq)\n}"
            ))
        }
        snap.records[1] = big
        snap.recordTruncated.insert(1)
        snap.receiptOmittedFacts[1] = 340
        return snap
    }

    // MARK: - Realistic Record Lines

    private static func buildDevBoxRecords(now: Date, includeAnomalies: Bool) -> [RecordLineEntry] {
        let s: (Double) -> Date = { secs in now.addingTimeInterval(-secs) }
        var lines: [RecordLineEntry] = [
            RecordLineEntry(
                id: "r-101", seq: 101, computerId: 1, ancestorComputerName: nil, checkpointId: 12,
                timestamp: s(920), kind: .fact, domain: .model, tag: "Model",
                summary: "claude-sonnet-4-5 · turn 1 · 18.4k in / 642 out",
                source: "Observed by boundary-proxy", host: "api.anthropic.com", path: nil,
                conversationId: "conv_auth_01", model: "claude-sonnet-4-5", toolName: nil, turn: 1,
                tokensIn: 18420, tokensOut: 642, bytesOut: 68210, bytesIn: 9412, isAlert: false,
                fields: [("model", "claude-sonnet-4-5"), ("provider", "anthropic"), ("conversation", "conv_auth_01"), ("turn", "1"), ("tokens_in", "18420"), ("tokens_out", "642"), ("stop_reason", "tool_use")],
                rawJSON: "{\n  \"conversation_id\": \"conv_auth_01\",\n  \"is\": \"fact\",\n  \"kind\": \"model_call\",\n  \"model\": \"claude-sonnet-4-5\",\n  \"provider\": \"anthropic\",\n  \"seq\": 101,\n  \"stop_reason\": \"tool_use\",\n  \"tokens_in\": 18420,\n  \"tokens_out\": 642,\n  \"turn\": 1\n}"
            ),
            RecordLineEntry(
                id: "r-102", seq: 102, computerId: 1, ancestorComputerName: nil, checkpointId: 12,
                timestamp: s(916), kind: .fact, domain: .tool, tag: "Tool",
                summary: "read_file  src/auth/oauth_token.rs",
                source: "Observed by boundary-proxy", host: nil, path: "src/auth/oauth_token.rs",
                conversationId: "conv_auth_01", model: nil, toolName: "read_file", turn: 1,
                tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: false,
                fields: [("tool", "read_file"), ("path", "src/auth/oauth_token.rs"), ("conversation", "conv_auth_01"), ("turn", "1")],
                rawJSON: "{\n  \"conversation_id\": \"conv_auth_01\",\n  \"is\": \"fact\",\n  \"kind\": \"tool_call\",\n  \"path\": \"src/auth/oauth_token.rs\",\n  \"seq\": 102,\n  \"tool\": \"read_file\",\n  \"turn\": 1\n}"
            ),
            RecordLineEntry(
                id: "r-103", seq: 103, computerId: 1, ancestorComputerName: nil, checkpointId: 14,
                timestamp: s(640), kind: .fact, domain: .network, tag: "Host",
                summary: "api.github.com  TLS 1.3 · ↑ 4.2 KB ↓ 38.6 KB",
                source: "Observed by gvproxy", host: "api.github.com", path: nil,
                conversationId: nil, model: nil, toolName: nil, turn: nil,
                tokensIn: nil, tokensOut: nil, bytesOut: 4280, bytesIn: 39526, isAlert: false,
                fields: [("host", "api.github.com"), ("protocol", "TLS 1.3"), ("bytes_out", "4280"), ("bytes_in", "39526"), ("secret_swapped", "silo-secret-1")],
                rawJSON: "{\n  \"bytes_in\": 39526,\n  \"bytes_out\": 4280,\n  \"host\": \"api.github.com\",\n  \"is\": \"fact\",\n  \"kind\": \"host_reached\",\n  \"secret_swapped\": \"silo-secret-1\",\n  \"seq\": 103\n}"
            ),
            RecordLineEntry(
                id: "r-104", seq: 104, computerId: 1, ancestorComputerName: nil, checkpointId: 14,
                timestamp: s(512), kind: .fact, domain: .files, tag: "File",
                summary: "modified  src/auth/oauth_token.rs  (+48 −19)",
                source: "Observed by disk-journal", host: nil, path: "src/auth/oauth_token.rs",
                conversationId: nil, model: nil, toolName: nil, turn: nil,
                tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: false,
                fields: [("path", "src/auth/oauth_token.rs"), ("change", "modified"), ("bytes_before", "4112"), ("bytes_after", "5094")],
                rawJSON: "{\n  \"bytes_after\": 5094,\n  \"bytes_before\": 4112,\n  \"change\": \"modified\",\n  \"is\": \"fact\",\n  \"kind\": \"file_change\",\n  \"path\": \"src/auth/oauth_token.rs\",\n  \"seq\": 104\n}"
            ),
            RecordLineEntry(
                id: "r-105", seq: 105, computerId: 1, ancestorComputerName: nil, checkpointId: 15,
                timestamp: s(388), kind: .fact, domain: .network, tag: "Host",
                summary: "crates.io  TLS 1.3 · ↑ 1.8 KB ↓ 214.0 KB",
                source: "Observed by gvproxy", host: "crates.io", path: nil,
                conversationId: nil, model: nil, toolName: nil, turn: nil,
                tokensIn: nil, tokensOut: nil, bytesOut: 1840, bytesIn: 219136, isAlert: false,
                fields: [("host", "crates.io"), ("protocol", "TLS 1.3"), ("bytes_out", "1840"), ("bytes_in", "219136")],
                rawJSON: "{\n  \"bytes_in\": 219136,\n  \"bytes_out\": 1840,\n  \"host\": \"crates.io\",\n  \"is\": \"fact\",\n  \"kind\": \"host_reached\",\n  \"seq\": 105\n}"
            ),
            RecordLineEntry(
                id: "r-106", seq: 106, computerId: 1, ancestorComputerName: nil, checkpointId: 15,
                timestamp: s(310), kind: .fact, domain: .files, tag: "File",
                summary: "modified  src/auth/pkce_store.rs  (+31 −4)",
                source: "Observed by disk-journal", host: nil, path: "src/auth/pkce_store.rs",
                conversationId: nil, model: nil, toolName: nil, turn: nil,
                tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: false,
                fields: [("path", "src/auth/pkce_store.rs"), ("change", "modified"), ("bytes_before", "1940"), ("bytes_after", "2884")],
                rawJSON: "{\n  \"bytes_after\": 2884,\n  \"bytes_before\": 1940,\n  \"change\": \"modified\",\n  \"is\": \"fact\",\n  \"kind\": \"file_change\",\n  \"path\": \"src/auth/pkce_store.rs\",\n  \"seq\": 106\n}"
            ),
            RecordLineEntry(
                id: "r-107", seq: 107, computerId: 1, ancestorComputerName: nil, checkpointId: 15,
                timestamp: s(258), kind: .fact, domain: .tool, tag: "Tool",
                summary: "bash  cargo test --workspace  status=failed exit=101",
                source: "Observed by boundary-proxy", host: nil, path: nil,
                conversationId: "conv_auth_01", model: nil, toolName: "bash", turn: 4,
                tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: true,
                fields: [("tool", "bash"), ("command", "cargo test --workspace"), ("exit_code", "101"), ("status", "failed"), ("failing_test", "auth::oauth::tests::pkce_challenge_mismatch")],
                rawJSON: "{\n  \"command\": \"cargo test --workspace\",\n  \"conversation_id\": \"conv_auth_01\",\n  \"exit_code\": 101,\n  \"failing_test\": \"auth::oauth::tests::pkce_challenge_mismatch\",\n  \"is\": \"fact\",\n  \"kind\": \"tool_call\",\n  \"seq\": 107,\n  \"status\": \"failed\",\n  \"tool\": \"bash\",\n  \"turn\": 4\n}"
            ),
            RecordLineEntry(
                id: "r-108", seq: 108, computerId: 1, ancestorComputerName: nil, checkpointId: 15,
                timestamp: s(254), kind: .report, domain: .tool, tag: "Report",
                summary: "All tests pass. OAuth token rotation is ready to merge.",
                source: "Reported by claude-code (unverified)", host: nil, path: nil,
                conversationId: "conv_auth_01", model: nil, toolName: nil, turn: 4,
                tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: false,
                fields: [("reported_by", "claude-code"), ("text", "All tests pass. OAuth token rotation is ready to merge."), ("trust", "unverified")],
                rawJSON: "{\n  \"is\": \"report\",\n  \"kind\": \"report\",\n  \"seq\": 108,\n  \"source\": \"claude-code\",\n  \"text\": \"All tests pass. OAuth token rotation is ready to merge.\"\n}"
            ),
            RecordLineEntry(
                id: "r-109", seq: 109, computerId: 1, ancestorComputerName: nil, checkpointId: 15,
                timestamp: s(249), kind: .fact, domain: .model, tag: "Model",
                summary: "claude-sonnet-4-5 · turn 5 · 24.1k in / 218 out",
                source: "Observed by boundary-proxy", host: "api.anthropic.com", path: nil,
                conversationId: "conv_auth_01", model: "claude-sonnet-4-5", toolName: nil, turn: 5,
                tokensIn: 24110, tokensOut: 218, bytesOut: 82910, bytesIn: 3120, isAlert: false,
                fields: [("model", "claude-sonnet-4-5"), ("provider", "anthropic"), ("conversation", "conv_auth_01"), ("turn", "5"), ("tokens_in", "24110"), ("tokens_out", "218"), ("stop_reason", "end_turn")],
                rawJSON: "{\n  \"conversation_id\": \"conv_auth_01\",\n  \"is\": \"fact\",\n  \"kind\": \"model_call\",\n  \"model\": \"claude-sonnet-4-5\",\n  \"provider\": \"anthropic\",\n  \"seq\": 109,\n  \"stop_reason\": \"end_turn\",\n  \"tokens_in\": 24110,\n  \"tokens_out\": 218,\n  \"turn\": 5\n}"
            ),
            RecordLineEntry(
                id: "r-110", seq: 110, computerId: 1, ancestorComputerName: nil, checkpointId: 15,
                timestamp: s(240), kind: .fact, domain: .control, tag: "Engine",
                summary: "checkpoint #15 saved (token rotation)",
                source: "Engine event #1841", host: nil, path: nil,
                conversationId: nil, model: nil, toolName: nil, turn: nil,
                tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: false,
                fields: [("event", "computer_checkpoint"), ("checkpoint", "#15"), ("name", "token rotation"), ("trigger", "asked")],
                rawJSON: "{\n  \"checkpoint\": 15,\n  \"event\": \"computer_checkpoint\",\n  \"is\": \"fact\",\n  \"name\": \"token rotation\",\n  \"seq\": 110,\n  \"trigger\": \"asked\"\n}"
            ),
            RecordLineEntry(
                id: "r-111", seq: 111, computerId: 1, ancestorComputerName: nil, checkpointId: nil,
                timestamp: s(95), kind: .fact, domain: .network, tag: "Host",
                summary: "api.anthropic.com  TLS 1.3 · ↑ 14.2 KB ↓ 8.1 KB",
                source: "Observed by gvproxy", host: "api.anthropic.com", path: nil,
                conversationId: nil, model: nil, toolName: nil, turn: nil,
                tokensIn: nil, tokensOut: nil, bytesOut: 14540, bytesIn: 8294, isAlert: false,
                fields: [("host", "api.anthropic.com"), ("protocol", "TLS 1.3"), ("bytes_out", "14540"), ("bytes_in", "8294")],
                rawJSON: "{\n  \"bytes_in\": 8294,\n  \"bytes_out\": 14540,\n  \"host\": \"api.anthropic.com\",\n  \"is\": \"fact\",\n  \"kind\": \"host_reached\",\n  \"seq\": 111\n}"
            ),
        ]

        if includeAnomalies {
            lines.insert(
                RecordLineEntry(
                    id: "r-gap-106b", seq: 106, computerId: 1, ancestorComputerName: nil, checkpointId: 15,
                    timestamp: s(285), kind: .gap, domain: .control, tag: "Gap",
                    summary: "Lines missing from the record (helper reconnect window · 1.2s)",
                    source: "Observed by recorder", host: nil, path: nil,
                    conversationId: nil, model: nil, toolName: nil, turn: nil,
                    tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: false,
                    fields: [("reason", "helper_reconnect"), ("duration_ms", "1240")],
                    rawJSON: "{\n  \"duration_ms\": 1240,\n  \"kind\": \"gap\",\n  \"reason\": \"helper_reconnect\"\n}"
                ),
                at: 6
            )
            lines.insert(
                RecordLineEntry(
                    id: "r-unreadable-109b", seq: 109, computerId: 1, ancestorComputerName: nil, checkpointId: 15,
                    timestamp: s(245), kind: .unreadable, domain: .control, tag: "Unreadable",
                    summary: "After line 109 · {\"v\":2,\"kind\":\"future_probe\",\"payload\":\"\\x00\\x1f…\"}",
                    source: "A line this app cannot read", host: nil, path: nil,
                    conversationId: nil, model: nil, toolName: nil, turn: nil,
                    tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: false,
                    fields: [("place", "After line 109"), ("bytes", "74 B")],
                    rawJSON: "{\"v\":2,\"kind\":\"future_probe\",\"payload\":\"\\x00\\x1f\\x7f_unrecognized_schema_v2\"}"
                ),
                at: 10
            )
        }
        return lines
    }

    private static func buildFixAuthRecords(now: Date) -> [RecordLineEntry] {
        let s: (Double) -> Date = { secs in now.addingTimeInterval(-secs) }
        return [
            RecordLineEntry(
                id: "rf-200", seq: 102, computerId: 2, ancestorComputerId: 1, ancestorComputerName: "dev-box", checkpointId: 12,
                timestamp: s(2580), kind: .fact, domain: .files, tag: "File",
                summary: "modified  src/auth/oauth_token.rs  (base checkpoint #12)",
                source: "Observed by disk-journal", host: nil, path: "src/auth/oauth_token.rs",
                conversationId: nil, model: nil, toolName: nil, turn: nil,
                tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: false,
                fields: [("computer", "dev-box (base)"), ("path", "src/auth/oauth_token.rs"), ("change", "modified")],
                rawJSON: "{\n  \"computer\": \"dev-box\",\n  \"is\": \"fact\",\n  \"kind\": \"file_change\",\n  \"path\": \"src/auth/oauth_token.rs\",\n  \"seq\": 102\n}"
            ),
            RecordLineEntry(
                id: "rf-201", seq: 201, computerId: 2, ancestorComputerName: nil, checkpointId: 22,
                timestamp: s(1140), kind: .fact, domain: .model, tag: "Model",
                summary: "claude-sonnet-4-5 · turn 1 · 12.1k in / 510 out",
                source: "Observed by boundary-proxy", host: "api.anthropic.com", path: nil,
                conversationId: "conv_oauth_02", model: "claude-sonnet-4-5", toolName: nil, turn: 1,
                tokensIn: 12100, tokensOut: 510, bytesOut: 44120, bytesIn: 6180, isAlert: false,
                fields: [("model", "claude-sonnet-4-5"), ("provider", "anthropic"), ("conversation", "conv_oauth_02"), ("turn", "1")],
                rawJSON: "{\n  \"conversation_id\": \"conv_oauth_02\",\n  \"is\": \"fact\",\n  \"kind\": \"model_call\",\n  \"model\": \"claude-sonnet-4-5\",\n  \"seq\": 201,\n  \"turn\": 1\n}"
            ),
            RecordLineEntry(
                id: "rf-202", seq: 202, computerId: 2, ancestorComputerName: nil, checkpointId: 22,
                timestamp: s(1090), kind: .fact, domain: .files, tag: "File",
                summary: "modified  src/auth/pkce_verifier.rs  (+22 −6)",
                source: "Observed by disk-journal", host: nil, path: "src/auth/pkce_verifier.rs",
                conversationId: nil, model: nil, toolName: nil, turn: nil,
                tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: false,
                fields: [("path", "src/auth/pkce_verifier.rs"), ("change", "modified")],
                rawJSON: "{\n  \"change\": \"modified\",\n  \"is\": \"fact\",\n  \"kind\": \"file_change\",\n  \"path\": \"src/auth/pkce_verifier.rs\",\n  \"seq\": 202\n}"
            ),
            RecordLineEntry(
                id: "rf-203", seq: 203, computerId: 2, ancestorComputerName: nil, checkpointId: 23,
                timestamp: s(420), kind: .fact, domain: .tool, tag: "Tool",
                summary: "bash  cargo test oauth::callback  exit=0 (18 passed)",
                source: "Observed by boundary-proxy", host: nil, path: nil,
                conversationId: "conv_oauth_02", model: nil, toolName: "bash", turn: 6,
                tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: false,
                fields: [("tool", "bash"), ("command", "cargo test oauth::callback"), ("exit_code", "0")],
                rawJSON: "{\n  \"command\": \"cargo test oauth::callback\",\n  \"exit_code\": 0,\n  \"is\": \"fact\",\n  \"kind\": \"tool_call\",\n  \"seq\": 203,\n  \"tool\": \"bash\"\n}"
            ),
            RecordLineEntry(
                id: "rf-204", seq: 204, computerId: 2, ancestorComputerName: nil, checkpointId: 23,
                timestamp: s(405), kind: .fact, domain: .network, tag: "Host",
                summary: "api.github.com  TLS 1.3 · ↑ 2.1 KB ↓ 11.4 KB",
                source: "Observed by gvproxy", host: "api.github.com", path: nil,
                conversationId: nil, model: nil, toolName: nil, turn: nil,
                tokensIn: nil, tokensOut: nil, bytesOut: 2150, bytesIn: 11673, isAlert: false,
                fields: [("host", "api.github.com"), ("bytes_out", "2150"), ("bytes_in", "11673")],
                rawJSON: "{\n  \"bytes_in\": 11673,\n  \"bytes_out\": 2150,\n  \"host\": \"api.github.com\",\n  \"is\": \"fact\",\n  \"kind\": \"host_reached\",\n  \"seq\": 204\n}"
            ),
        ]
    }

    private static func buildSimpleRecords(computerId: UInt64, now: Date, checkpoint: UInt64, prefix: String) -> [RecordLineEntry] {
        [
            RecordLineEntry(
                id: "rs-\(computerId)-1", seq: 1, computerId: computerId, ancestorComputerName: nil, checkpointId: checkpoint,
                timestamp: now.addingTimeInterval(-600), kind: .fact, domain: .tool, tag: "Tool",
                summary: "bash  \(prefix) build --release  exit=0",
                source: "Observed by boundary-proxy", host: nil, path: nil,
                conversationId: nil, model: nil, toolName: "bash", turn: nil,
                tokensIn: nil, tokensOut: nil, bytesOut: nil, bytesIn: nil, isAlert: false,
                fields: [("tool", "bash"), ("command", "\(prefix) build --release"), ("exit_code", "0")],
                rawJSON: "{\n  \"command\": \"\(prefix) build --release\",\n  \"exit_code\": 0,\n  \"is\": \"fact\",\n  \"kind\": \"tool_call\",\n  \"seq\": 1\n}"
            ),
        ]
    }

    // MARK: - Realistic Diffs

    private static func sampleDiffFiles() -> [DiffFileEntry] {
        [
            DiffFileEntry(
                path: "src/auth/oauth_token.rs", kind: .modified, sizeBefore: 4112, sizeAfter: 5094,
                linesAdded: 11, linesRemoved: 4,
                hunks: [
                    DiffHunkLine(id: 1, kind: .header, oldLine: nil, newLine: nil, text: "@@ -84,12 +84,19 @@ impl TokenExchange {"),
                    DiffHunkLine(id: 2, kind: .context, oldLine: 84, newLine: 84, text: "    pub fn exchange(&self, code: &str, verifier: &str) -> Result<Session, AuthError> {"),
                    DiffHunkLine(id: 3, kind: .removed, oldLine: 85, newLine: nil, text: "        let challenge = base64::encode(verifier.as_bytes());"),
                    DiffHunkLine(id: 4, kind: .removed, oldLine: 86, newLine: nil, text: "        if challenge != self.expected_challenge {"),
                    DiffHunkLine(id: 5, kind: .added, oldLine: nil, newLine: 85, text: "        let digest = Sha256::digest(verifier.as_bytes());"),
                    DiffHunkLine(id: 6, kind: .added, oldLine: nil, newLine: 86, text: "        let challenge = URL_SAFE_NO_PAD.encode(digest);"),
                    DiffHunkLine(id: 7, kind: .added, oldLine: nil, newLine: 87, text: "        if !constant_time_eq(challenge.as_bytes(), self.expected_challenge.as_bytes()) {"),
                    DiffHunkLine(id: 8, kind: .context, oldLine: 87, newLine: 88, text: "            return Err(AuthError::PkceMismatch);"),
                    DiffHunkLine(id: 9, kind: .context, oldLine: 88, newLine: 89, text: "        }"),
                    DiffHunkLine(id: 10, kind: .added, oldLine: nil, newLine: 90, text: "        let rotated = self.rotate_refresh_handle(code)?;"),
                    DiffHunkLine(id: 11, kind: .context, oldLine: 89, newLine: 91, text: "        Ok(Session::from_exchange(rotated))"),
                    DiffHunkLine(id: 12, kind: .context, oldLine: 90, newLine: 92, text: "    }"),
                ],
                outsideRepo: false
            ),
            DiffFileEntry(
                path: "src/auth/pkce_store.rs", kind: .modified, sizeBefore: 1940, sizeAfter: 2884,
                linesAdded: 9, linesRemoved: 2,
                hunks: [
                    DiffHunkLine(id: 20, kind: .header, oldLine: nil, newLine: nil, text: "@@ -31,8 +31,15 @@ pub struct PkceStore {"),
                    DiffHunkLine(id: 21, kind: .context, oldLine: 31, newLine: 31, text: "    ttl: Duration,"),
                    DiffHunkLine(id: 22, kind: .added, oldLine: nil, newLine: 32, text: "    one_shot_nonce: HashSet<[u8; 32]>,"),
                    DiffHunkLine(id: 23, kind: .context, oldLine: 32, newLine: 33, text: "}"),
                ],
                outsideRepo: false
            ),
            DiffFileEntry(
                path: "tests/oauth_rotation_test.rs", kind: .added, sizeBefore: 0, sizeAfter: 1820,
                linesAdded: 42, linesRemoved: 0,
                hunks: [
                    DiffHunkLine(id: 30, kind: .header, oldLine: nil, newLine: nil, text: "@@ -0,0 +1,8 @@"),
                    DiffHunkLine(id: 31, kind: .added, oldLine: nil, newLine: 1, text: "#[test]"),
                    DiffHunkLine(id: 32, kind: .added, oldLine: nil, newLine: 2, text: "fn pkce_challenge_uses_s256_constant_time() {"),
                    DiffHunkLine(id: 33, kind: .added, oldLine: nil, newLine: 3, text: "    let exchange = TokenExchange::new(\"s256_expected\");"),
                    DiffHunkLine(id: 34, kind: .added, oldLine: nil, newLine: 4, text: "    assert!(exchange.exchange(\"code_1\", \"wrong\").is_err());"),
                    DiffHunkLine(id: 35, kind: .added, oldLine: nil, newLine: 5, text: "}"),
                ],
                outsideRepo: false
            ),
            DiffFileEntry(
                path: "/etc/silo-agent/cache.toml", kind: .modified, sizeBefore: 128, sizeAfter: 256,
                linesAdded: 3, linesRemoved: 1,
                hunks: [
                    DiffHunkLine(id: 40, kind: .header, oldLine: nil, newLine: nil, text: "@@ -1,3 +1,5 @@"),
                    DiffHunkLine(id: 41, kind: .removed, oldLine: 1, newLine: nil, text: "schema = 1"),
                    DiffHunkLine(id: 42, kind: .added, oldLine: nil, newLine: 1, text: "schema = 2"),
                    DiffHunkLine(id: 43, kind: .added, oldLine: nil, newLine: 2, text: "last_token_rotation = \"2026-12-03T22:20:00Z\""),
                ],
                outsideRepo: true
            ),
        ]
    }

    private static func sampleFixAuthDiffFiles() -> [DiffFileEntry] {
        [
            DiffFileEntry(
                path: "src/auth/pkce_verifier.rs", kind: .modified, sizeBefore: 1410, sizeAfter: 2104,
                linesAdded: 22, linesRemoved: 6,
                hunks: [
                    DiffHunkLine(id: 50, kind: .header, oldLine: nil, newLine: nil, text: "@@ -12,6 +12,11 @@ pub fn verify_callback(req: &CallbackReq) -> bool {"),
                    DiffHunkLine(id: 51, kind: .removed, oldLine: 13, newLine: nil, text: "    req.state == expected_state"),
                    DiffHunkLine(id: 52, kind: .added, oldLine: nil, newLine: 13, text: "    constant_time_eq(req.state.as_bytes(), expected_state.as_bytes())"),
                    DiffHunkLine(id: 53, kind: .added, oldLine: nil, newLine: 14, text: "        && req.port == Some(8080)"),
                ],
                outsideRepo: false
            ),
        ]
    }
}
