import Foundation
import RavineClient
import RavineTestSupport
import Testing

@testable import RavineAppCore
@testable import RavineLegacyFFI

// ---------------------------------------------------------------------------------------------
// The MVP's flows: `ravine-e2e-engine`, the real loop and socket with a mock driver
// ---------------------------------------------------------------------------------------------

extension RavineE2ETests {
    @Suite struct MockEngine {
        /// A computer through its whole life, its network mode and its hosts; SSH says honestly
        /// that the MVP does not have it.
        @MainActor @Test func lifecycleAndNetwork() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                let main = try await env.setUp("e2e-main", mode: .limited)
                #expect(env.computer(main)?.parentComputer == nil && env.computer(main)?.parentCheckpoint == nil)
                #expect(env.computer(main)?.networkMode == .limited)

                try await env.act(.start(computer: main), "start") { env.computer(main)?.state == .running }
                try await env.act(.pause(computer: main), "pause") { env.computer(main)?.state == .paused }
                try await env.act(.resume(computer: main), "resume") { env.computer(main)?.state == .running }
                try await env.act(.stop(computer: main), "stop") { env.computer(main)?.state == .stopped }
                try await env.act(.start(computer: main), "start again") { env.computer(main)?.state == .running }

                for mode in [NetworkMode.open, .closed, .limited] {
                    try await env.act(.setNetworkMode(computer: main, mode: mode), "set the mode \(mode)") {
                        env.computer(main)?.networkMode == mode
                    }
                }

                try await env.act(.allowHost(computer: main, host: "api.example.com"), "allow a host") {
                    env.computer(main)?.hosts == ["api.example.com"]
                }
                let allowedHosts = try await env.loadKept(.hosts(computer: main)) { $0.value?.allowed == ["api.example.com"] }
                #expect(allowedHosts.value?.allowed == ["api.example.com"])
                try await env.act(.revokeHost(computer: main, host: "api.example.com"), "revoke the host") {
                    env.computer(main)?.hosts.isEmpty == true
                }
                let revokedHosts = try await env.loadKept(.hosts(computer: main)) { $0.value?.allowed == [] }
                #expect(revokedHosts.value?.allowed == [])

                let ssh = try await env.loadKept(.sshInfo(computer: main))
                #expect(ssh.unsupportedReason == RavineErrorCode.notSupportedInMvp.userMessage)
                #expect(ssh.value == nil)
                #expect(bridge.actions.isEmpty)
            }
        }

        /// A port of this Mac granted to a computer, a rule on it with a field and a reason, and
        /// the revoke, through the real library and loop: each comes back in the state as the app
        /// sent it, and a second grant of the port is refused.
        @MainActor @Test func aServiceItsRuleAndItsRevoke() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let main = try await env.setUp("e2e-service", mode: .closed)
                try await env.act(.grantService(computer: main, port: 11434, name: "ollama"), "grant port 11434") {
                    env.computer(main)?.services.map(\.port) == [11434]
                }
                #expect(env.computer(main)?.services.first?.name == "ollama")
                let rule = Rule(
                    id: "deny-cloud", action: .deny, host: "", method: "POST", path: "/api/chat",
                    reason: "No model that runs in the cloud.", service: 11434,
                    field: FieldMatch(key: "model", op: .suffix, values: ["-cloud", ":cloud"]))
                try await env.act(.addServiceRule(computer: main, rule: rule), "add a rule on the service") {
                    (try? env.projection.rules(of: main).contains(rule)) == true
                }
                try await env.actFails(.grantService(computer: main, port: 11434, name: "again"), with: .serviceGranted, "grant the port twice")
                try await env.act(.revokeService(computer: main, port: 11434), "revoke port 11434") {
                    env.computer(main)?.services.isEmpty == true
                }
            }
        }

        /// A preview's key comes from the engine by its own read, and by no row; a forward has none,
        /// and nor has a preview that closed.
        @MainActor @Test func aPreviewsKeyIsAskedForByItsPort() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                let main = try await env.setUp("e2e-preview")
                try await env.act(.start(computer: main), "start") { env.computer(main)?.state == .running }
                guard case .started = try bridge.preview(computer: main, guestPort: 3000) else {
                    throw E2EFailure("preview was not started")
                }
                try await env.waitUntil("what the preview needs") {
                    bridge.projection.flatMap { PortPreview.target(computer: main, guestPort: 3000, in: $0) } != nil && bridge.actions.isEmpty
                }
                let proxy = try #require(try env.projection.previewPort(of: main))
                let forward = try #require(PortPreview.forward(computer: main, guestPort: 3000, in: try env.projection))
                let key = try #require(PreviewKeyText(String(repeating: "a", count: 64)))
                #expect(try await bridge.previewKey(port: proxy.id) == .key(key))
                #expect(!String(describing: try env.projection).contains(key.text))
                do {
                    _ = try await bridge.previewKey(port: forward.id)
                    throw E2EFailure("a forward has a key")
                } catch let refused as RavineError {
                    #expect(refused.code == .unknownPort)
                }
                try await env.act(.closePort(port: proxy.id), "close the preview") { (try? env.projection.previewPort(of: main)) == .some(nil) }
                do {
                    _ = try await bridge.previewKey(port: proxy.id)
                    throw E2EFailure("a closed preview has a key")
                } catch let gone as RavineError {
                    #expect(gone.code == .unknownPort)
                }
            }
        }

        /// One action under way per key, against the real loop: two submits of one computer in
        /// one turn start one call, one of another key starts its own, and each ends `done` once
        /// the state shown holds it. A secret's value is wiped once its call returned, and the
        /// acceptance it ends with names the secret the state holds. A refusal ends `refused`.
        @MainActor @Test func oneActionPerKeyEndsOnceTheStateShowsIt() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                let main = try await env.setUp("e2e-keys")
                let start = try bridge.act(.start(computer: main))
                let stop = try bridge.act(.stop(computer: main))
                let host = try bridge.act(.allowHost(computer: main, host: "api.example.com"))
                guard case .started(let started) = start, case .started(let allowed) = host else {
                    throw E2EFailure("not started: \(start), \(host)")
                }
                #expect(stop == .notStarted(.alreadyUnderWay(started)))
                try await env.waitUntil("both actions to end") {
                    if case .ended? = bridge.actions[started], case .ended? = bridge.actions[allowed] {
                        return bridge.actions.isEmpty
                    }
                    return false
                }
                for id in [started, allowed] {
                    guard case .ended(let ended) = bridge.actions[id], case .done = ended.end else {
                        throw E2EFailure("action \(id.value) is \(String(describing: bridge.actions[id]))")
                    }
                }
                #expect(env.computer(main)?.state == .running, "the stop asked in the same turn was sent")
                #expect(env.computer(main)?.hosts == ["api.example.com"])

                let value = SecretBytes(copying: Array("e2e-keys-value-5521".utf8))
                let submitted = try bridge.act(.addSecret(name: "e2e-keys", allowedHosts: ["api.example.com"], value: value))
                guard case .started(let added) = submitted else { throw E2EFailure("not started: \(submitted)") }
                try await env.waitUntil("the secret's action to end") {
                    if case .ended? = bridge.actions[added] { return bridge.actions[.newSecret(name: "e2e-keys")] == nil }
                    return false
                }
                #expect(value.isWiped)
                guard case .ended(let ended) = bridge.actions[added], case .done(let accepted) = ended.end else {
                    throw E2EFailure("the secret's action is \(String(describing: bridge.actions[added]))")
                }
                #expect(bridge.projection?.secrets.contains { $0.id == accepted.secret } == true)
                #expect(accepted.secretDetails?.secretName == "e2e-keys")

                let unknown = try bridge.act(.start(computer: 999_999))
                guard case .started(let refused) = unknown else { throw E2EFailure("not started: \(unknown)") }
                try await env.waitUntil("the refusal") {
                    if case .ended? = bridge.actions[refused] { return bridge.actions[.computer(999_999)] == nil }
                    return false
                }
                guard case .ended(let end) = bridge.actions[refused], case .refused(let error) = end.end else {
                    throw E2EFailure("the refused action is \(String(describing: bridge.actions[refused]))")
                }
                #expect(error.code == .unknownComputer)
            }
        }

        /// A secret added, attached, detached and deleted: the computer is handed its placeholder,
        /// and its value is never on disk nor in what the engine prints, before and after a crash.
        @MainActor @Test func secretsPlaceholderAndRedaction() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                let window = env.window
                let main = try await env.setUp("e2e-main")
                let secretValue = "e2e-secret-value-xyz-7741"
                let secretName = "e2e-api-key"
                let bytes = SecretBytes(copying: Array(secretValue.utf8))
                try await env.act(.addSecret(name: secretName, allowedHosts: ["api.example.com"], value: bytes), "add a secret") {
                    bridge.projection?.secrets.contains { $0.name == secretName } == true
                }
                #expect(bytes.isWiped)
                let secret = try #require(try env.projection.secrets.first { $0.name == secretName })
                #expect(secret.hosts == ["api.example.com"])

                let before = Set(window.toasts.items.map(\.id))
                try await env.act(.attachSecret(secret: secret.id, computer: main, envVar: "API_KEY"), "attach the secret") {
                    bridge.projection?.attachments.contains { $0.secret == secret.id && $0.computer == main } == true
                }
                let attached = try #require(try env.projection.attachments.first { $0.secret == secret.id })
                #expect(attached.envVar == "API_KEY")
                let notice = try #require(window.toasts.items.first { !before.contains($0.id) && $0.detail != nil })
                #expect(notice.kind == .success)
                #expect(notice.detail?.text == String(format: "ravine-secret-%016llx", secret.id))
                for toast in window.toasts.items {
                    #expect(!toast.message.contains(secretValue))
                    #expect(toast.detail?.text.contains(secretValue) != true)
                }
                // A receipt over the attaching, exported in every format next to the data.
                let cp = try await env.checkpoint(main, label: "with-secret")
                let receipts = try await env.loadKept(.receipts(computer: main)) { state in
                    state.value?.contains { $0.to == cp } == true
                }
                let receipt = try #require(receipts.value?.first { $0.to == cp }).id
                for (format, file) in [(ExportFormat.markdown, "secret.md"), (.jsonl, "secret.jsonl"), (.bundle, "secret-bundle")] {
                    let path = env.folder.exports + "/" + file
                    try written(
                        try await bridge.exportReceipt(.receipt(receipt), format: format, includeRecord: true, includeDiffs: true, destPath: path),
                        at: path)
                }
                try env.expectSecretNowhere(value: secretValue, name: secretName, "once attached and exported", exports: true)

                // A crash writes nothing more of it.
                env.killEngine()
                try env.expectSecretNowhere(value: secretValue, name: secretName, "after SIGKILL", exports: true)
                try await env.waitUntil("the bridge to lose the engine") { !bridge.connectionState.isLive }
                try env.startEngine()
                try await env.waitLive()
                #expect(try env.projection.attachments.contains { $0.secret == secret.id && $0.computer == main })

                try await env.act(.detachSecret(secret: secret.id, computer: main), "detach the secret") {
                    bridge.projection?.attachments.isEmpty == true
                }
                try await env.act(.deleteSecret(secret: secret.id), "delete the secret") {
                    bridge.projection?.secrets.isEmpty == true
                }
                try env.expectSecretNowhere(value: secretValue, name: secretName, "at the end", exports: true)
            }
        }

        /// Checkpoints, a fork and its lineage, a restore and its revert from History, a diff
        /// the MVP does not have, a fork dropped and main kept.
        @MainActor @Test func checkpointsForksRestoresAndDrops() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                let main = try await env.setUp("e2e-main")
                let cp1 = try await env.checkpoint(main, label: "before-work")
                let cp2 = try await env.checkpoint(main, label: "after-work")
                #expect(cp2 > cp1)
                let listedState = try await env.loadKept(.checkpoints(computer: main)) { state in
                    guard let ids = state.value?.map(\.id) else { return false }
                    return Set(ids).isSuperset(of: [cp1, cp2])
                }
                let listed = try #require(listedState.value)
                #expect(Set(listed.map(\.id)).isSuperset(of: [cp1, cp2]))

                // A fork of main at the first checkpoint, and the lineage the app reads from it.
                try await env.act(.fork(computer: main, checkpoint: cp1, name: "e2e-fork"), "fork") {
                    env.computer(named: "e2e-fork")?.state == .stopped
                }
                let fork = try #require(env.computer(named: "e2e-fork"))
                #expect(fork.parentComputer == main)
                #expect(fork.parentCheckpoint == cp1)

                // Main goes back to the first checkpoint; History lists the restore, and its
                // revert goes back to where main was: the checkpoint the restore took first.
                try await env.act(.restoreCheckpoint(computer: main, checkpoint: cp1), "restore") {
                    env.computer(main)?.lastCheckpoint == cp1 && env.computer(main)?.state == .stopped
                }
                try await env.waitUntil("History to list the restore") {
                    env.historyEntries().contains { $0.category == .restore && $0.computer == main }
                }
                let entries = env.historyEntries()
                let restore = try #require(entries.first { $0.category == .restore && $0.computer == main })
                #expect(restore.kind == .fact)
                let history = try env.projection.history
                let revert = try #require(restore.revert)
                guard case .restoreCheckpoint(let reverting, let saved) = revert.call else {
                    Issue.record("a restore's revert is not a restore")
                    return
                }
                #expect(revert.history == history && reverting == main && saved > cp2)
                // The two asked for, and the save the restore took.
                let checkpointEntries = entries.filter { $0.category == .checkpoint && $0.computer == main }
                #expect(checkpointEntries.count == 3)
                guard case .started = try bridge.submitRevert(revert) else {
                    throw E2EFailure("revert was not sent")
                }
                try await env.waitUntil("the revert to bring main back to where it was before the restore") {
                    env.computer(main)?.lastCheckpoint == saved && bridge.actions.isEmpty
                }
                #expect(env.errorToasts.isEmpty)
                // A revert offered in a history the engine no longer has is refused by the presenter.
                #expect(try bridge.submitRevert(HistoryRevertAction(history: String(repeating: "0", count: 32), call: revert.call)) == .notStarted(.otherHistory))

                // Diffs come with a later feature: the app says so instead of showing none.
                let diff = try await env.loadKept(.diff(computer: main, from: cp1, to: cp2))
                #expect(diff.unsupportedReason == RavineErrorCode.notSupportedInMvp.userMessage)
                #expect(diff.value == nil)

                try await env.act(.drop(computer: fork.id), "drop the fork") { env.computer(fork.id) == nil }
                // Computers are peers: the first one set up drops as any other does.
                try await env.act(.drop(computer: main), "drop main") { env.computer(main) == nil }
                #expect(bridge.actions.isEmpty)
            }
        }

        /// A program inside asks to open links: one approved with its one-shot callback port,
        /// which is then closed, and one denied.
        @MainActor @Test func linkAsksAndCallbackPorts() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                let main = try await env.setUp("e2e-main")
                try await env.act(.start(computer: main), "start") { env.computer(main)?.state == .running }

                // The callback port is the one the link's own `redirect_uri` names.
                let oauth = "https://auth.example.com/oauth?redirect_uri=http://localhost:8484/cb"
                #expect(try env.command("link \(main) \(oauth)") == "ok")
                try await env.waitUntil("the link ask to show") { bridge.projection?.links.count == 1 }
                let link = try #require(try env.projection.links.first)
                #expect(link.computer == main)
                #expect(link.url == oauth)
                #expect(link.callbackPort == 8484)
                try await env.act(.approveLink(link: link.id), "approve the link") {
                    bridge.projection?.links.isEmpty == true
                        && bridge.projection?.ports.contains { $0.guestPort == 8484 && $0.state == .open } == true
                }
                let port = try #require(try env.projection.ports.first { $0.guestPort == 8484 })
                #expect(port.computer == main)
                #expect(port.kind == .oneshotCallback)
                #expect(port.hostPort == 8484)
                try await env.act(.closePort(port: port.id), "close the port") { bridge.projection?.ports.isEmpty == true }

                #expect(try env.command("link \(main) https://auth.example.com/second") == "ok")
                try await env.waitUntil("the second link ask to show") { bridge.projection?.links.count == 1 }
                let second = try #require(try env.projection.links.first)
                #expect(second.url == "https://auth.example.com/second")
                #expect(second.callbackPort == nil)
                try await env.act(.denyLink(link: second.id), "deny the link") { bridge.projection?.links.isEmpty == true }
                #expect(try env.projection.ports.isEmpty)

                try await env.waitUntil("History to list both answers") {
                    let entries = env.historyEntries()
                    return entries.contains { $0.title == "Approved a browser sign-in link" }
                        && entries.contains { $0.title == "Denied a browser sign-in link" }
                }
            }
        }

        /// A helper paused its computer for a full disk, and nobody asked for it: the app shows it
        /// paused with why, tells it once, and resumes it as any other.
        @MainActor @Test func aPauseForAFullDiskIsToldAndResumed() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let window = env.window
                let main = try await env.setUp("e2e-main")
                try await env.act(.start(computer: main), "start") { env.computer(main)?.state == .running }

                #expect(try env.command("pause \(main) disk_full") == "ok")
                try await env.waitUntil("the pause to show") { env.computer(main)?.state == .paused }
                #expect(env.computer(main)?.pauseCause == .diskFull)
                let told = window.toasts.items.filter { $0.about == .paused(computer: main) }
                #expect(told.map(\.message) == [UserText.paused("e2e-main", for: .diskFull, on: .local)])
                try await env.waitUntil("History to say why") {
                    env.historyEntries().contains { $0.title == "Paused e2e-main: disk full" }
                }

                try await env.act(.resume(computer: main), "resume") { env.computer(main)?.state == .running }
                #expect(env.computer(main)?.pauseCause == nil)
                #expect(!window.toasts.items.contains { $0.about == .paused(computer: main) })
            }
        }

        /// Lines from outside the engine in a computer's record: facts, a gap, and a program's
        /// reports, among them a report named as a model call and an agent's summary. Each is
        /// shown as what it is and no report is ever shown as a fact (`never-shown-as-a-fact`);
        /// the record verifies whole; receipts hold the facts alone; and every export written to
        /// a file is the text handed back, byte for byte, with the receipt's own record lines.
        @MainActor @Test func recordReceiptsAndExports() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                let main = try await env.setUp("e2e-main")
                try await env.act(.start(computer: main), "start") { env.computer(main)?.state == .running }
                let cp1 = try await env.checkpoint(main, label: "before-work")

                let outside: [(is: String, kind: String, payload: String)] = [
                    ("fact", "model_call", #"{"model":"e2e-model","tokens_in":12,"tokens_out":34}"#),
                    ("fact", "tool_call", #"{"tool":"e2e-tool","command":"ls"}"#),
                    ("fact", "file_change", #"{"path":"/work/e2e.txt","bytes":5}"#),
                    ("fact", "host_reached", #"{"host":"api.example.com","bytes_out":10,"bytes_in":20}"#),
                    ("fact", "gap", #"{"text":"e2e-gap-lost-lines"}"#),
                    ("report", "agent_note", #"{"text":"e2e-report-all-done"}"#),
                    // Reports that claim the names of facts: still reports.
                    ("report", "model_call", #"{"model":"e2e-report-fake-model","tokens_in":1}"#),
                    ("report", "agent_summary", #"{"text":"e2e-report-summary-claims"}"#),
                ]
                for line in outside {
                    #expect(try env.command("record \(main) \(line.is) \(line.kind) \(line.payload)") == "ok", "\(line.is) \(line.kind)")
                }
                let cp2 = try await env.checkpoint(main, label: "after-work")

                // The whole record, verified line for line, once the recorder has written it all.
                var lines: [RecordLine] = []
                var head: RecordHead?
                var verified: RecordVerify?
                let deadline = ContinuousClock.now + .seconds(10)
                repeat {
                    let page = try await env.loadRecordPage(computer: main)
                    lines = E2EEnvironment.linesOldestFirst(from: page)
                    head = try await env.loadKept(.recordHead(computer: main)).value
                    verified = try env.withOwnClient { try $0.recordVerify(computer: main) }
                    if verified?.checkedLines == UInt64(lines.count), head?.seq == lines.last?.seq, !lines.isEmpty { break }
                    try await Task.sleep(for: .milliseconds(5))
                } while ContinuousClock.now < deadline
                try bridge.verifyRecord(computer: main)
                #expect(bridge.verifyFailure(of: main) == nil)
                let verify = try #require(verified)
                #expect(verify.ok)
                #expect(verify.firstBadSeq == nil)
                #expect(verify.checkedLines == UInt64(lines.count))
                #expect(head?.seq == lines.last?.seq)
                #expect(head?.hash.count == 64)
                try #require(!lines.isEmpty, "the record was not read")
                #expect(lines.map(\.seq) == lines.indices.map { UInt64($0 + 1) })

                // Each line shown as what Ravine knows of it.
                // The mock engine writes a fact as the source outside the computer that writes its
                // kind sees it, and a report as a probe inside the computer tells it: the source
                // alone makes a line one or the other.
                let fromOutside = lines.filter { if case .engineEvent = $0.source { false } else { true } }
                #expect(fromOutside.allSatisfy { ($0.source == .inside("probe")) == ($0.is == .report) })
                #expect(fromOutside.count == outside.count)
                for line in fromOutside {
                    let shown = PresentedRecordLine(line)
                    switch (line.is, line.kind) {
                    case (.report, _):
                        #expect(shown.kind == .report, "\(line.kind)")
                        #expect(!shown.visual.isVerifiedFact)
                        #expect(shown.visual.usesItalicText)
                        #expect(shown.visual.badgeText == "UNVERIFIED REPORT")
                    case (.fact, .gap):
                        #expect(shown.kind == .gap)
                        #expect(!shown.visual.isVerifiedFact)
                    case (.fact, let kind):
                        #expect([RecordLineKind.modelCall, .toolCall, .fileChange, .hostReached].contains(kind))
                        #expect(shown.kind == .fact, "\(kind)")
                        #expect(shown.visual.isVerifiedFact)
                    }
                }
                #expect(fromOutside.contains { $0.is == .report && $0.kind == .modelCall })
                #expect(fromOutside.contains { $0.is == .report && $0.kind == .other("agent_summary") })

                // Receipts: what Ravine saw between the checkpoints, never a report.
                let receiptsState = try await env.loadKept(.receipts(computer: main)) { state in
                    state.value?.contains { $0.to == cp2 } == true
                }
                let receipts = try #require(receiptsState.value)
                let summary = try #require(receipts.first { $0.to == cp2 })
                #expect(summary.from == cp1)
                var facts: [PresentedFact] = []
                for fromCp in [nil as UInt64?, cp1] {
                    let detailState = try await env.loadKept(.receipt(computer: main, from: fromCp, to: cp2))
                    let detail = try #require(detailState.value, "from \(String(describing: fromCp)) to \(cp2)")
                    let shownReceipt = ReceiptPresentation(detail: detail)
                    let kinds = shownReceipt.verifiedFacts.map(\.factKind)
                    #expect(kinds.sorted { $0.rawValue < $1.rawValue } == [.fileChange, .gap, .hostReached, .modelCall, .toolCall], "\(kinds)")
                    for fact in shownReceipt.verifiedFacts {
                        #expect(fact.kind == (fact.factKind == .gap ? .gap : .fact))
                        #expect(!fact.text.contains("e2e-report-"), "a report is shown as a fact: \(fact.text)")
                    }
                    #expect(shownReceipt.verifiedFacts.contains { $0.factKind == .gap && $0.text.contains("e2e-gap-lost-lines") })
                    #expect(shownReceipt.verifiedFacts.contains { $0.factKind == .modelCall && $0.text.contains("e2e-model") })
                    facts = shownReceipt.verifiedFacts
                }

                // Markdown: every fact under Facts, the gap under its own heading, and every
                // report, the agent's summary among them, only under Reports.
                let receiptKey = ReceiptKey.receipt(summary.id)
                let markdown = try inline(try await bridge.exportReceipt(receiptKey, format: .markdown, includeRecord: true, includeDiffs: true))
                let factsSection = try section(of: markdown, from: "\n## Facts\n", to: "\n## Reports (unverified)\n")
                let reportsSection = try section(of: markdown, from: "\n## Reports (unverified)\n", to: "\n## ")
                for fact in facts {
                    if fact.factKind == .hostReached {
                        #expect(factsSection.contains("| `api.example.com` | 10 | 20 |"), "the host is not under Facts")
                    } else {
                        #expect(factsSection.contains(fact.text), "\(fact.factKind) is not under Facts: \(fact.text)")
                    }
                }
                let gaps = try section(of: String(factsSection), from: "\n### Gaps in the record\n", to: "\n### ")
                #expect(gaps.contains("e2e-gap-lost-lines"))
                #expect(!factsSection.contains("e2e-report-"), "a report is under Facts")
                for text in ["e2e-report-all-done", "e2e-report-fake-model", "e2e-report-summary-claims"] {
                    #expect(reportsSection.contains(text), "\(text) is not under Reports")
                }
                #expect(!markdown.contains("Agent summary"), "the agent's summary has a heading of its own")
                #expect(markdown.components(separatedBy: "e2e-report-summary-claims").count == 3, "the summary is shown once and kept once in the record")

                // Every file written is the text handed back.
                let mdPath = env.folder.exports + "/receipt.md"
                try written(try await bridge.exportReceipt(receiptKey, format: .markdown, includeRecord: true, includeDiffs: true, destPath: mdPath), at: mdPath)
                #expect(try Data(contentsOf: URL(fileURLWithPath: mdPath)) == Data(markdown.utf8))
                let jsonl = try inline(try await bridge.exportReceipt(receiptKey, format: .jsonl, includeRecord: true, includeDiffs: true))
                let jsonlPath = env.folder.exports + "/receipt.jsonl"
                try written(try await bridge.exportReceipt(receiptKey, format: .jsonl, includeRecord: true, includeDiffs: true, destPath: jsonlPath), at: jsonlPath)
                #expect(try Data(contentsOf: URL(fileURLWithPath: jsonlPath)) == Data(jsonl.utf8))

                // A bundle: its Markdown is the receipt's alone, and its record is a run of the
                // record's own lines, the same as the JSONL export's and the Markdown's.
                let bundlePath = env.folder.exports + "/bundle"
                try written(try await bridge.exportReceipt(receiptKey, format: .bundle, includeRecord: true, includeDiffs: true, destPath: bundlePath), at: bundlePath)
                let bareMarkdown = try inline(try await bridge.exportReceipt(receiptKey, format: .markdown, includeRecord: false, includeDiffs: false))
                #expect(try Data(contentsOf: URL(fileURLWithPath: bundlePath + "/receipt.md")) == Data(bareMarkdown.utf8))
                let bundleRecord = try String(contentsOfFile: bundlePath + "/record.jsonl", encoding: .utf8)
                #expect(bundleRecord.hasSuffix("\n"))
                let bundleLines = bundleRecord.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
                #expect(bundleLines.count >= outside.count)
                let raws = lines.map(\.raw)
                let start = try #require(raws.firstIndex(of: bundleLines.first ?? ""), "the bundle's first line is not in the record")
                #expect(Array(raws[start..<min(start + bundleLines.count, raws.count)]) == bundleLines)
                #expect(bundleLines.filter { !$0.contains(#""engine_event""#) }.count == outside.count)
                let jsonlLines = jsonl.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
                #expect(jsonl.hasSuffix("\n"))
                #expect(jsonlLines.count == bundleLines.count + 2)
                #expect(Array(jsonlLines.dropFirst().prefix(bundleLines.count)) == bundleLines)
                #expect(jsonlLines.last?.contains(#""kind":"diffs""#) == true)
                #expect(markdown.contains("\n## Record\n\n```jsonl\n" + bundleRecord + "```\n"))

                // A read that goes on from the lines held brings the line written since, after
                // the last one held, and every line stays held once, in order.
                #expect(try env.command("record \(main) report agent_note " + #"{"text":"e2e-after-held"}"#) == "ok")
                let laterPage = try await env.loadRecordPage(computer: main) { page in
                    E2EEnvironment.linesOldestFirst(from: page).contains { $0.raw.contains("e2e-after-held") }
                }
                let later = E2EEnvironment.linesOldestFirst(from: laterPage)
                #expect(later.contains { $0.raw.contains("e2e-after-held") })
                #expect(later.map(\.seq) == later.indices.map { UInt64($0 + 1) })
                #expect(Array(later.prefix(lines.count)) == lines)
                #expect(env.errorToasts.isEmpty)
            }
        }

        /// Computers are peers: several are set up, and a fork names the computer it was made
        /// from. A receipt that starts on that computer and ends on the fork reads and exports as
        /// the engine makes it, byte for byte, and the presenter cuts the same lines from the
        /// records it holds. The computer forked from drops like any other, and the receipt stays.
        @MainActor @Test func peersAndReceiptsAcrossAFork() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                let base = try await env.setUp("e2e-base", mode: .open)
                let peer = try await env.setUp("e2e-peer")
                #expect(env.computer(base)?.parentComputer == nil && env.computer(peer)?.parentComputer == nil)
                let peerCp = try await env.checkpoint(peer, label: "peer-only")

                try await env.act(.start(computer: base), "start base") { env.computer(base)?.state == .running }
                let cp0 = try await env.checkpoint(base, label: "base-start")
                #expect(try env.command(#"record \#(base) fact file_change {"path":"/work/e2e-base.txt","bytes":4}"#) == "ok")
                let cp1 = try await env.checkpoint(base, label: "base-fork-point")
                #expect(try env.command(#"record \#(base) fact file_change {"path":"/work/e2e-base-after.txt","bytes":4}"#) == "ok")
                let cpAfter = try await env.checkpoint(base, label: "base-after-fork")
                try await env.act(.stop(computer: base), "stop base") { env.computer(base)?.state == .stopped }

                try await env.act(.fork(computer: base, checkpoint: cp1, name: "e2e-fork"), "fork") {
                    env.computer(named: "e2e-fork")?.state == .stopped
                }
                let fork = try #require(env.computer(named: "e2e-fork")).id
                #expect(env.computer(fork)?.parentComputer == base)
                #expect(env.computer(fork)?.parentCheckpoint == cp1)
                // A fork of an open computer starts limited, with no host.
                #expect(env.computer(base)?.networkMode == .open)
                #expect(env.computer(fork)?.networkMode == .limited)
                #expect(env.computer(fork)?.hosts == [])
                try await env.act(.start(computer: fork), "start the fork") { env.computer(fork)?.state == .running }
                #expect(try env.command(#"record \#(fork) fact file_change {"path":"/work/e2e-fork.txt","bytes":4}"#) == "ok")
                let forkCp = try await env.checkpoint(fork, label: "fork-done")

                // The receipt from base's #cp0 to the fork's checkpoint holds what base did before
                // the fork point and what the fork did, and nothing base did after.
                let span = ReceiptSpan(from: cp0, to: forkCp)
                let scope = PresenterView.Scope(span)
                let key = ReceiptKey.between(computer: fork, from: cp0, to: forkCp)
                let receiptState = try await env.loadKept(.receipt(computer: fork, from: cp0, to: forkCp))
                let shown = ReceiptPresentation(detail: try #require(receiptState.value))
                let paths = shown.verifiedFacts.filter { $0.factKind == .fileChange }.map(\.text)
                #expect(paths.contains { $0.contains("/work/e2e-base.txt") }, "\(paths)")
                #expect(paths.contains { $0.contains("/work/e2e-fork.txt") }, "\(paths)")
                #expect(!paths.contains { $0.contains("/work/e2e-base-after.txt") }, "\(paths)")

                // Copy and Export give the engine's own bytes.
                for format in [ExportFormat.markdown, .jsonl] {
                    let fromApp = try inline(try await bridge.exportReceipt(key, format: format, includeRecord: true, includeDiffs: true))
                    let fromEngine = try env.withOwnClient { client -> String in
                        guard case .inlineText(let text) = try client.receiptsExportBetween(
                            computer: fork, from: cp0, to: forkCp, format: format, includeRecord: true, includeDiffs: true,
                            destPath: nil)
                        else { throw E2EFailure("the engine wrote the export") }
                        return text
                    }
                    #expect(fromApp == fromEngine, "\(format)")
                    let path = env.folder.exports + "/span.\(format.rawValue)"
                    try written(
                        try await bridge.exportReceipt(key, format: format, includeRecord: true, includeDiffs: true, destPath: path), at: path)
                    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data(fromApp.utf8), "\(format)")
                }

                // The presenter cuts the same lines from the records it holds: base's after #cp0 up
                // to the fork point, then the fork's.
                _ = try await env.loadRecordPage(computer: base)
                let cutPage = try await env.loadRecordPage(computer: fork, scope: scope) { $0.receiptStatus == .cut }
                #expect(cutPage.segments.map(\.computer) == [base, fork])
                let cutLines = E2EEnvironment.linesOldestFirst(from: cutPage).map(\.raw)
                let jsonl = try inline(try await bridge.exportReceipt(key, format: .jsonl, includeRecord: true, includeDiffs: true))
                let jsonlLines = jsonl.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
                #expect(Array(jsonlLines.dropFirst().dropLast()) == cutLines)

                // A checkpoint of a peer, or one base took after the fork, is on no way to the fork.
                #expect(try bridge.recordRows(PresenterRecordWindow(computer: fork, scope: .init(from: peerCp, to: forkCp), count: 50)).receiptStatus == .notOnTheWay)
                #expect(try bridge.recordRows(PresenterRecordWindow(computer: fork, scope: .init(from: cpAfter, to: forkCp), count: 50)).receiptStatus == .notOnTheWay)
                for from in [peerCp, cpAfter] {
                    let refused = try await env.loadKept(.receipt(computer: fork, from: from, to: forkCp))
                    #expect(refused.error?.code == .unknownCheckpoint, "#\(from)")
                }

                // Base drops like any computer; the fork still names it, and the receipt stays.
                try await env.act(.drop(computer: base), "drop base") { env.computer(base) == nil }
                #expect(env.computer(fork)?.parentComputer == base)
                let afterDropState = try await env.loadKept(.receipt(computer: fork, from: cp0, to: forkCp))
                #expect(ReceiptPresentation(detail: try #require(afterDropState.value)) == shown)
                let markdownAfter = try inline(try await bridge.exportReceipt(key, format: .markdown, includeRecord: true, includeDiffs: true))
                #expect(markdownAfter.contains("/work/e2e-base.txt"))
                // The engine keeps the dropped base's record: the presenter keeps it while the fork
                // is there and cuts the same lines from it.
                let afterCutPage = try await env.loadRecordPage(computer: fork, scope: scope) { $0.receiptStatus == .cut }
                #expect(afterCutPage.segments.first?.computer == base && afterCutPage.segments.first?.forkedAt == nil)
                #expect(afterCutPage.segments == cutPage.segments)
                _ = try await env.checkpoint(fork, label: "fork-later")
                #expect((try? bridge.feedMeta(computer: base)) != nil, "the dropped base's record was let go")
                #expect(env.errorToasts.isEmpty)
            }
        }

        /// The lines of a helper's sources come to the record late, twice, or after the computer went back:
        /// the presenter puts each in the receipt the engine puts it in, whatever two checkpoints it is
        /// between, and each line that says some are missing too.
        /// `RAVINE_TAP_HISTORIES` is how many histories to make, for a longer run.
        @MainActor @Test func theAppAndTheEnginePutEachLineInTheSameReceipt() async throws {
            let histories = ProcessInfo.processInfo.environment["RAVINE_TAP_HISTORIES"].flatMap(UInt64.init) ?? 3
            try await E2EEnvironment.run(.mock) { env in
                let seeds = Array(1...histories)
                for start in stride(from: 0, to: seeds.count, by: 10) {
                    // Each on computers of its own.
                    let made = seeds[start..<min(start + 10, seeds.count)].map { seed in
                        Task {
                            var history = TapHistory(seed: seed, env: env)
                            try await history.run(steps: 22)
                            try await history.compare()
                        }
                    }
                    for history in made { try await history.value }
                }
                #expect(env.errorToasts.isEmpty)
            }
        }

        /// A secret added before the app started is in History once the app starts again: the
        /// engine's own record holds its events, and History is whole.
        @MainActor @Test func historyHoldsWhatCameBeforeTheAppStarted() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let main = try await env.setUp("e2e-main")
                try await env.act(
                    .addSecret(name: "e2e-early", allowedHosts: ["api.example.com"], value: SecretBytes(copying: Array("e2e-early-value".utf8))),
                    "add a secret"
                ) { env.bridge.projection?.secrets.contains { $0.name == "e2e-early" } == true }
                try await env.bridge.close()

                // The app starts again: a presenter bridge that never saw the secret's events.
                let (bridge, fleet) = try env.newStack()
                do {
                    try await env.waitUntil("the new bridge to be live") {
                        fleet.sync()
                        return bridge.connectionState == .live && bridge.projection != nil
                    }
                    try await env.waitUntil("History to be whole") {
                        fleet.sync()
                        guard let page = try? bridge.historyRows(count: 200) else { return false }
                        return !page.isPartial && page.rows.contains { $0.title == "Added secret e2e-early" }
                    }
                    let page = try bridge.historyRows(count: 200)
                    let entries = page.rows.compactMap { $0.historyEntry(in: bridge.projection?.history) }
                    #expect(!page.isPartial)
                    #expect(entries.contains { $0.title == "Added secret e2e-early" })
                    #expect(entries.contains { $0.computer == main && $0.category == .lifecycle })

                    // Deleting it is read from the engine's own record as it happens.
                    let secret = try #require(bridge.projection?.secrets.first { $0.name == "e2e-early" })
                    guard case .started = try bridge.act(.deleteSecret(secret: secret.id)) else {
                        throw E2EFailure("deleteSecret was not sent")
                    }
                    try await env.waitUntil("History to list the delete") {
                        fleet.sync()
                        guard let next = try? bridge.historyRows(count: 200) else { return false }
                        return !next.isPartial && next.rows.contains { $0.title == "Deleted secret e2e-early" }
                    }
                } catch {
                    await fleet.firstLocalSetupRead.value
                    if !bridge.isClosed { try? await bridge.close() }
                    throw error
                }
                await fleet.firstLocalSetupRead.value
                if !bridge.isClosed { try? await bridge.close() }
            }
        }

        /// The engine killed and started again on its data: the presenter bridge comes back live with
        /// the engine's whole state, as another client reads it (`EventuallyConverges`). Then a new
        /// engine on wiped data, whose first computer reuses main's number: the bridge follows the
        /// new history and keeps nothing of the old one (`EngineRebuildNewHistory`).
        @MainActor @Test func crashRecoveryAndRebuildNewHistory() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                let window = env.window
                let main = try await env.setUp("e2e-main")
                let cp1 = try await env.checkpoint(main, label: "before-crash")
                window.openComputer(main, in: bridge.projection)
                bridge.readRecords(true, for: UUID())
                try window.syncView(to: bridge, docks: [.checkpoints(computer: main)])
                #expect(window.activeView == .computer(main))
                let history = try env.projection.history

                env.killEngine()
                try await env.waitUntil("the bridge to lose the engine") { !bridge.connectionState.isLive }
                try env.startEngine()
                try await env.waitLive()
                #expect(try env.projection.history == history)
                #expect(env.computer(main)?.name == "e2e-main")
                #expect(env.computer(main)?.lastCheckpoint == cp1)
                #expect(window.activeView == .computer(main))
                let shown = ShownStates(bridge)
                let engineState = try env.withOwnClient { try $0.snapshot() }
                try await env.waitUntil("the bridge to show the engine's whole state") {
                    bridge.projection == engineState || shown.projections.contains(engineState)
                }
                try await env.waitUntil("the checkpoints to be read again") {
                    (try? bridge.kept(.checkpoints(computer: main)).value?.contains { $0.id == cp1 }) == true
                }
                // The engine takes actions again once it is back.
                let cp2 = try await env.checkpoint(main, label: "after-crash")
                #expect(cp2 > cp1)

                // Reads of the old history, so there is something for the new one to wipe.
                let oldPage = try await env.loadRecordPage(computer: main)
                let oldReceipts = try await env.loadKept(.receipts(computer: main)) { state in
                    state.value?.isEmpty == false
                }
                let oldDetail = try await env.loadKept(.receipt(computer: main, from: nil, to: cp2))
                #expect(oldReceipts.value?.isEmpty == false)
                #expect(oldDetail.value != nil)
                #expect(!oldPage.rows.isEmpty)

                // A new history whose first computer reuses main's number and is already there
                // when the presenter, still running, reconnects on its own: it is set up on an
                // engine in a folder of its own, which then takes the wiped data's place.
                env.stopEngine()
                try await env.waitUntil("the bridge to lose the engine") { !bridge.connectionState.isLive }
                let (newHistory, rebuilt) = try env.stageNewHistory()
                #expect(newHistory != history)
                #expect(rebuilt == main, "the new history's first computer has another number")
                #expect(window.activeView == .computer(main))
                #expect(!bridge.connectionState.isLive)
                try env.startStagedHistory()

                try await env.waitUntil("the bridge to follow the new history on its own") {
                    bridge.connectionState == .live && bridge.projection?.history == newHistory
                        && env.computer(rebuilt)?.name == "e2e-rebuilt"
                }
                #expect(window.activeView == .overview)
                #expect(try bridge.historyRows(count: 100).computerNames == [rebuilt: "e2e-rebuilt"])
                let receiptsAfter = try bridge.kept(.receipts(computer: main)).value
                #expect(receiptsAfter == nil || receiptsAfter == [], "receipts of the old history are shown: \(String(describing: receiptsAfter))")
                #expect(try bridge.kept(.receipt(computer: main, from: nil, to: cp2)).value == nil)
                #expect(bridge.actions.isEmpty)
                let rebuiltCheckpoints = try await env.loadKept(.checkpoints(computer: rebuilt)) { $0.value != nil }
                #expect(rebuiltCheckpoints.value == [], "checkpoints of the old main are shown")
                let newPage = try await env.loadRecordPage(computer: rebuilt) { !$0.rows.isEmpty }
                let newLines = E2EEnvironment.linesOldestFirst(from: newPage)
                #expect(!newLines.isEmpty)
                for line in newLines {
                    #expect(!line.raw.contains("crash"), "a line of the old main is shown: \(line.raw)")
                    if case .engineEvent(_, let h) = line.source { #expect(h == newHistory) }
                }
                // History, built from the new record, holds the new computer and nothing older.
                try await env.waitUntil("History to list e2e-rebuilt") {
                    env.historyEntries().contains { $0.computer == rebuilt && $0.category == .lifecycle }
                }
                let rebuiltHistory = env.historyEntries()
                #expect(rebuiltHistory.allSatisfy { $0.id.hasPrefix(newHistory + ":") }, "History holds entries of the old history")
                #expect(!rebuiltHistory.contains { $0.title.contains("e2e-main") }, "History names the old main")

                // The new history takes actions as the first did.
                try await env.act(.start(computer: rebuilt), "start e2e-rebuilt") { env.computer(rebuilt)?.state == .running }
            }
        }

        /// One handle pinned to the history it opened on (`ClientHistoryPinning`), on the real
        /// engine and presenter library. The engine is rebuilt into a new history whose first
        /// computer reuses main's number while the second bridge still shows the old history. An
        /// action and a read asked in the old history meet the new engine: neither is carried out
        /// or answered there (`NoCrossHistoryMutation`, `NoCrossHistoryReadCommit`). The bridge
        /// clears old caches and converges to the new history (`EventuallyConverges`), where
        /// actions execute normally.
        @MainActor @Test func aPinnedHandleNeverActsOnARebuiltEngine() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let main = try await env.setUp("e2e-main")
                let (bridge, fleet) = try env.newStack()
                let window = fleet.selectedWindow
                do {
                    try await env.waitUntil("the second bridge to show main") {
                        fleet.sync()
                        return bridge.connectionState == .live && bridge.projection?.computer(main) != nil
                    }
                    let oldHistory = try #require(bridge.projection?.history)
                    window.openComputer(main, in: bridge.projection)
                    bridge.readRecords(true, for: UUID())
                    try window.syncView(to: bridge, docks: [.recordHead(computer: main)])
                    try await env.waitUntil("the second bridge to load recordHead") {
                        fleet.sync()
                        return (try? bridge.kept(.recordHead(computer: main)).value) != nil
                    }
                    let oldHead = try #require(try bridge.kept(.recordHead(computer: main)).value)

                    // Rebuild the engine into H2 reusing computer id 1 while holding the main actor
                    // so `bridge` still displays H1 when the stale calls arrive.
                    env.stopEngine()
                    let (newHistory, rebuilt) = try env.stageNewHistory()
                    #expect(newHistory != oldHistory)
                    #expect(rebuilt == main, "the new history's first computer has another number")
                    try env.startStagedHistory()

                    // Wait synchronously for the underlying presenter handle to reconnect to H2
                    // without letting the MainActor pump refresh `bridge.projection` yet.
                    _ = try bridge.handle.act("reconnect")
                    let reconnectDeadline = ContinuousClock.now + .seconds(20)
                    while try bridge.handle.projection(host: 0)?.history != newHistory {
                        guard ContinuousClock.now < reconnectDeadline else {
                            throw E2EFailure("the presenter handle never saw the new history")
                        }
                        usleep(2_000)
                    }

                    // The bridge still displays the old history while the handle holds H2.
                    #expect(bridge.connectionState == .live)
                    #expect(bridge.projection?.history == oldHistory)

                    // An action and a job asked in the old history are refused before reaching H2.
                    let staleStart = try bridge.act(.start(computer: main))
                    #expect(staleStart == .notStarted(.otherHistory), "a stale start was sent: \(staleStart)")
                    let staleExplicit = try bridge.act(.start(computer: main), history: oldHistory)
                    #expect(staleExplicit == .notStarted(.otherHistory))
                    await #expect(throws: RavineError.failed(.historyChanged, message: "history_changed")) {
                        try await bridge.previewKey(port: 1)
                    }

                    // Neither touched the new history's computer of main's number.
                    let engineNow = try env.withOwnClient { client in try client.snapshot() }
                    #expect(engineNow.history == newHistory)
                    #expect(engineNow.computer(main)?.state == .stopped, "the old history's start ran in the new one")
                    #expect(engineNow.operations.isEmpty, "the old history's start ran in the new one")

                    // The second bridge converges to H2, resets H1 UI state, and clears H1 caches.
                    try await env.waitUntil("the second bridge to converge to the new history") {
                        fleet.sync()
                        return bridge.connectionState == .live && bridge.projection?.history == newHistory
                    }
                    #expect(window.activeView == .overview)
                    #expect(bridge.actions.isEmpty)
                    #expect(try bridge.historyRows(count: 100).computerNames == [rebuilt: "e2e-rebuilt"])
                    let headAfter = try bridge.kept(.recordHead(computer: main)).value
                    #expect(headAfter == nil || headAfter?.hash != oldHead.hash, "a record head of the old history was kept")
                    #expect(bridge.projection?.computer(rebuilt)?.state == .stopped)

                    // Contrast: once converged to H2, actions execute normally against H2.
                    guard case .started = try bridge.act(.start(computer: rebuilt)) else {
                        throw E2EFailure("start on H2 was not sent")
                    }
                    try await env.waitUntil("e2e-rebuilt to run, as the second bridge shows it") {
                        fleet.sync()
                        return bridge.projection?.computer(rebuilt)?.state == .running
                    }
                    #expect(try env.withOwnClient { try $0.snapshot().history } == newHistory)
                } catch {
                    await fleet.firstLocalSetupRead.value
                    if !bridge.isClosed { try? await bridge.close() }
                    throw error
                }
                await fleet.firstLocalSetupRead.value
                if !bridge.isClosed { try? await bridge.close() }
            }
        }
    }
}

/// The text of `text` after `from` and up to the next `to`.
private func section(of text: String, from: String, to: String) throws -> Substring {
    guard let begin = text.range(of: from) else { throw E2EFailure("no \(from.debugDescription) in the export") }
    let rest = text[begin.upperBound...]
    guard let end = rest.range(of: to) else { return rest }
    return rest[..<end.lowerBound]
}

/// The text of an export handed back.
private func inline(_ output: ExportOutput, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
    switch output {
    case .inlineText(let text): return text
    case .written(let path): throw E2EFailure("the export was written to \(path), not handed back")
    }
}

/// Checks an export was written where it was asked to be.
private func written(_ output: ExportOutput, at path: String) throws {
    switch output {
    case .written(let at): #expect(at == path)
    case .inlineText: throw E2EFailure("the export was handed back, not written to \(path)")
    }
}

/// A computer whose acts, checkpoints, restores and helpers are made at random, and at times a fork of
/// it. Its helpers' sources send their lines as the real ones do (`managed_record.zig`): a mark before
/// the first line after each checkpoint, each line with the newest checkpoint the disk held, some of it
/// late, and again when the recorder may not have taken it. Each source by itself.
@MainActor private struct TapHistory {
    private enum Line {
        case moment(UInt64)
        case change(UInt64, String)
    }

    private nonisolated static let sources = ["boundary", "disk_tap", "kernel_ring", "program_account"]

    private struct Source {
        /// A count is open; the lines it may not have sent, and those the recorder may not have
        /// acknowledged among those it did.
        var isOpen = false
        var waiting: [Line] = []
        var sent: [Line] = []
    }

    private struct Machine {
        let id: UInt64
        /// The newest checkpoint its disk holds.
        var newest: UInt64
        var process = 0
        var sources = Array(repeating: Source(), count: TapHistory.sources.count)
        var runs = false
        /// The checkpoints taken on it.
        var taken: [UInt64] = []
    }

    private var random: SeededNumbers
    private let env: E2EEnvironment
    private let seed: UInt64
    private var machines: [Machine] = []
    private var processes = 0
    private var files = 0
    private var labels = 0

    init(seed: UInt64, env: E2EEnvironment) {
        random = .init(state: seed &* 0x9E37_79B9)
        self.seed = seed
        self.env = env
    }

    private mutating func below(_ n: Int) -> Int { Int.random(in: 0..<n, using: &random) }

    mutating func run(steps: Int) async throws {
        machines = [Machine(id: try await env.setUp("tap-\(seed)"), newest: 0)]
        for _ in 0..<steps {
            let at = below(machines.count)
            switch below(16) {
            case 0...4: for _ in 0...below(3) { change(at) }
            case 5...7: for _ in 0..<2 { try send(at, below(4), below(6)) }
            case 8...10: try await checkpoint(at)
            case 11: try await power(at)
            case 12: try lose(at, below(4))
            case 13, 14: try await restore(at)
            default: if machines.count == 1, !machines[at].taken.isEmpty { try await fork(at) }
            }
            if !machines[at].runs, below(2) == 0 { try await power(at) }
        }
        for at in machines.indices { for source in Self.sources.indices { try send(at, source, .max) } }
    }

    private mutating func change(_ at: Int) {
        guard machines[at].runs else { return }
        files += 1
        machines[at].sources[below(4)].waiting.append(.change(machines[at].newest, "/f\(files)"))
    }

    /// The recorder takes the next `most` lines of a source, once a count is open.
    private mutating func send(_ at: Int, _ source: Int, _ most: Int) throws {
        guard machines[at].process > 0, !machines[at].sources[source].waiting.isEmpty, most > 0 else { return }
        let tap = "tap \(machines[at].id) \(Self.sources[source])"
        if !machines[at].sources[source].isOpen {
            try tell("\(tap) open \(machines[at].process)")
            machines[at].sources[source].isOpen = true
        }
        for line in machines[at].sources[source].waiting.prefix(most) {
            switch line {
            case .moment(let since): try tell("\(tap) moment \(since)")
            case .change(let since, let path): try tell("\(tap) line \(since) \(path)")
            }
            machines[at].sources[source].sent.append(line)
        }
        machines[at].sources[source].waiting.removeFirst(min(most, machines[at].sources[source].waiting.count))
    }

    private func tell(_ line: String) throws {
        let answer = try env.command(line)
        guard answer == "ok" else { throw E2EFailure("\(line): \(answer)") }
    }

    private mutating func moment(_ at: Int, _ id: UInt64) {
        machines[at].newest = id
        machines[at].taken.append(id)
        guard machines[at].runs else { return }
        for source in Self.sources.indices { machines[at].sources[source].waiting.append(.moment(id)) }
    }

    private mutating func checkpoint(_ at: Int) async throws {
        labels += 1
        let id = try await env.checkpoint(machines[at].id, label: "s\(seed)-\(labels)")
        moment(at, id)
    }

    /// A helper starts, and says first where the disk is; or it is gone, with what it had not sent.
    private mutating func power(_ at: Int) async throws {
        let id = machines[at].id
        let runs = !machines[at].runs
        try await env.act(runs ? .start(computer: id) : .stop(computer: id), "power") { env.computer(id)?.state == (runs ? .running : .stopped) }
        machines[at].runs = runs
        runs ? helper(at) : gone(at)
    }

    private mutating func helper(_ at: Int) {
        processes += 1
        machines[at].process = processes
        machines[at].sources = Array(repeating: Source(waiting: [.moment(machines[at].newest)]), count: Self.sources.count)
    }

    private mutating func gone(_ at: Int) {
        machines[at].process = 0
        machines[at].sources = Array(repeating: Source(), count: Self.sources.count)
    }

    /// The link is cut: the count ends, and the lines not acknowledged come again in another.
    private mutating func lose(_ at: Int, _ source: Int) throws {
        guard machines[at].sources[source].isOpen else { return }
        try tell("tap \(machines[at].id) \(Self.sources[source]) lost")
        machines[at].sources[source].isOpen = false
        let again = machines[at].sources[source].sent.suffix(below(4))
        machines[at].sources[source].waiting.insert(contentsOf: again, at: 0)
        machines[at].sources[source].sent.removeLast(again.count)
    }

    /// The disk is saved as the helper runs, then goes back; the helper writes on until it is stopped.
    private mutating func restore(_ at: Int) async throws {
        guard let target = machines[at].taken.randomElement(using: &random), env.computer(machines[at].id)?.op == nil else { return }
        let id = machines[at].id
        try await env.act(.restoreCheckpoint(computer: id, checkpoint: target), "restore") {
            env.computer(id)?.lastCheckpoint == target && env.computer(id)?.op == nil
        }
        let maxBefore = machines[at].taken.max() ?? 0
        let listed = try await env.loadKept(.checkpoints(computer: id)) { state in
            (state.value?.map(\.id).max() ?? 0) > maxBefore
        }
        guard let saved = listed.value?.map(\.id).max(), saved > maxBefore else {
            throw E2EFailure("the restore took no save")
        }
        moment(at, saved)
        guard machines[at].runs else { return }
        for _ in 0..<below(5) { change(at) }
        for source in Self.sources.indices { try send(at, source, below(6)) }
        helper(at)
    }

    private mutating func fork(_ at: Int) async throws {
        guard let from = machines[at].taken.randomElement(using: &random) else { return }
        let name = "tap-\(seed)-fork"
        try await env.act(.fork(computer: machines[at].id, checkpoint: from, name: name), "fork") {
            env.computer(named: name)?.state == .stopped
        }
        machines.append(Machine(id: try #require(env.computer(named: name)).id, newest: from))
    }

    /// Holds the presenter's cut to the engine's export, between every two checkpoints.
    mutating func compare() async throws {
        for machine in machines {
            let headSeq = try env.withOwnClient { try $0.recordHead(computer: machine.id).seq }
            _ = try await env.loadRecordPage(computer: machine.id) { page in
                page.isRead && ((try? env.bridge.feedMeta(computer: machine.id).lastSeq) ?? 0) >= headSeq
            }
        }
        let starts = machines.flatMap(\.taken).map(Optional.some) + [nil]
        try env.withOwnClient { client in
            for machine in machines {
                for to in machine.taken {
                    for from in starts where from.map({ $0 < to }) ?? true {
                        guard let wrong = try difference(client, machine.id, from, to) else { continue }
                        Issue.record("history \(seed), computer \(machine.id) from #\(from ?? 0) to #\(to): \(wrong)")
                        return
                    }
                }
            }
        }
        // The computers of a history make room for the next.
        for at in machines.indices.reversed() {
            if machines[at].runs { try await power(at) }
            let machine = machines[at]
            try await env.act(.drop(computer: machine.id), "drop") { env.computer(machine.id) == nil }
        }
    }

    /// What one side puts in the receipt and the other does not; nil when they agree.
    private func difference(_ client: LiveRavineClient, _ computer: UInt64, _ from: UInt64?, _ to: UInt64) throws -> String? {
        let scope = PresenterView.Scope(from: from, to: to)
        let page = try env.bridge.recordRows(PresenterRecordWindow(computer: computer, scope: scope, count: 10_000))
        let mine: [String]? = if page.receiptStatus == .cut {
            page.rows.reversed().map { row in
                switch row.entry {
                case .line(let line): line.raw
                case .unreadable(let line): line.raw
                }
            }
        } else { nil }
        let its: [String]?
        do {
            let output: ExportOutput = if let from {
                try client.receiptsExportBetween(
                    computer: computer, from: from, to: to, format: .jsonl, includeRecord: true, includeDiffs: true, destPath: nil)
            } else {
                try client.receiptsExport(receipt: to, format: .jsonl, includeRecord: true, includeDiffs: true, destPath: nil)
            }
            guard case .inlineText(let text) = output else { throw E2EFailure("the engine wrote the export") }
            its = text.split(separator: "\n").dropFirst().dropLast().map(String.init)
        } catch RavineError.failed(.unknownCheckpoint, _) {
            its = nil
        }
        guard let mine, let its else { return mine == nil && its == nil ? nil : "only \(mine == nil ? "the engine" : "the app") cuts it" }
        func placed(_ lines: [String]) -> Set<String> {
            Set(lines.filter { !$0.contains(#""control":"checkpoint_moment""#) })
        }
        let more = placed(mine).subtracting(placed(its)).sorted(), less = placed(its).subtracting(placed(mine)).sorted()
        return more.isEmpty && less.isEmpty ? nil : "the app alone has \(more), the engine alone \(less)"
    }
}

/// The same numbers on each run (SplitMix64).
private struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
