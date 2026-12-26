import Darwin
import Foundation
import RavineTestSupport
import Testing

@testable import RavineAppCore
@testable import RavineClient
@testable import RavineLegacyFFI

// ---------------------------------------------------------------------------------------------
// Wave 3: the presenter bridge, window state and library against `ravine-e2e-engine`, attacked
// through rebuilt and killed engines and through a secret's whole way out
// ---------------------------------------------------------------------------------------------

extension RavineE2ETests {
    @Suite struct Wave3 {
        /// Rebuilds the engine on the test's data as a new history: one computer of main's number,
        /// running, with one link waiting at `url`. Returns the new history and its computer.
        @MainActor
        static func rebuild(_ env: E2EEnvironment, linkURL url: String) throws -> (history: String, computer: UInt64) {
            env.stopEngine()
            let made = try env.stageNewHistory { staging, client, id in
                _ = try client.computersStart(computer: id)
                try E2EEnvironment.spin("e2e-rebuilt runs") { try client.computersGet(computer: id).state == .running }
                guard try staging.command("link \(id) \(url)") == "ok" else { throw E2EFailure("no link in the new history") }
                try E2EEnvironment.spin("the new history's link waits") { try !client.linksListPending().isEmpty }
            }
            try env.startStagedHistory()
            return made
        }

        /// W3-1. A view draws a link and a computer in one history, and its click reaches the
        /// presenter bridge once the bridge shows the engine's next history, whose link and computer
        /// have the same numbers. The view passes the history it drew in: the bridge must refuse to
        /// send the call with `.otherHistory`, never approving the unseen link or dropping the
        /// unseen computer.
        @MainActor @Test func wave3_1_anActionAskedInAHistoryBeforeIsNotSentInTheNextOne() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                let main = try await env.setUp("e2e-main")
                try await env.act(.start(computer: main), "start") { env.computer(main)?.state == .running }
                #expect(try env.command("link \(main) https://auth.example.com/seen") == "ok")
                try await env.waitUntil("the link to show") { bridge.projection?.links.count == 1 }
                // What the row and the workspace hold when the owner clicks.
                let drawnIn = try env.projection.history
                let link = try #require(try env.projection.links.first).id

                let (newHistory, rebuilt) = try Self.rebuild(env, linkURL: "https://never-shown.example/oauth")
                #expect(rebuilt == main)
                try await env.waitUntil("the bridge to show the new history and its link") {
                    bridge.connectionState == .live && bridge.projection?.history == newHistory
                        && bridge.projection?.links.count == 1
                }
                let newLink = try #require(try env.projection.links.first)
                #expect(newLink.id == link, "the new history's link has another number")

                let approved = try bridge.act(.approveLink(link: link), history: drawnIn)
                let dropped = try bridge.act(.drop(computer: main), history: drawnIn)
                #expect(approved == .notStarted(.otherHistory), "an approval given in the history before was sent in the new one: \(approved)")
                #expect(dropped == .notStarted(.otherHistory), "a drop asked in the history before was sent in the new one: \(dropped)")

                // The engine still holds the new history's link, waiting, and its computer.
                try await Task.sleep(for: .milliseconds(50))
                let engineNow = try env.withOwnClient { try $0.snapshot() }
                #expect(engineNow.history == newHistory)
                #expect(engineNow.links.map(\.url) == ["https://never-shown.example/oauth"], "the link was answered")
                #expect(engineNow.computer(rebuilt) != nil, "the new history's computer was dropped")

                // The same calls, asked in the history shown, are sent.
                try await env.act(.denyLink(link: newLink.id), "deny the new link") { bridge.projection?.links.isEmpty == true }
                guard case .started = try bridge.act(.stop(computer: rebuilt), history: newHistory) else {
                    Issue.record("stop in the current history was not sent")
                    return
                }
            }
        }

        /// The engine is killed with SIGKILL and started again on new data, three times, while
        /// the presenter bridge follows it and another task reads records, hosts and receipts,
        /// exports and acts without pause. The process never crashes, every action resolves, the
        /// bridge ends on the engine's own state with nothing read in an older history, and the
        /// library stops with nothing left open (`E2EEnvironment.run`).
        @MainActor @Test func killedAndRebuiltWhileTheStoreWorks() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                let first = try await env.setUp("e2e-main")
                _ = try await env.checkpoint(first, label: "first")
                let histories = HistoryLog()
                histories.add(try env.projection.history)

                let work = WorkerState()
                let worker = Task { @MainActor in
                    while work.on {
                        if work.paused {
                            try? await Task.sleep(for: .milliseconds(10))
                            continue
                        }
                        work.busy = true
                        defer { work.busy = false }
                        work.rounds += 1
                        let rounds = work.rounds
                        guard let c = bridge.projection?.computers.first?.id else {
                            try? await Task.sleep(for: .milliseconds(10))
                            continue
                        }
                        let history = bridge.projection?.history
                        switch rounds % 6 {
                        case 0:
                            try? bridge.show(PresenterView(computer: c, docks: [.hosts(computer: c), .receipts(computer: c)], pollsFleet: true))
                            _ = try? bridge.recordRows(PresenterRecordWindow(computer: c, count: 200))
                        case 1:
                            _ = try? bridge.kept(.hosts(computer: c))
                        case 2:
                            _ = try? bridge.kept(.receipts(computer: c))
                        case 3:
                            if let cp = bridge.projection?.computer(c)?.lastCheckpoint {
                                _ = try? await bridge.exportReceipt(.receipt(cp), format: .jsonl, includeRecord: true, includeDiffs: true)
                            }
                        case 4:
                            _ = try? bridge.act(.createCheckpoint(computer: c, name: "w\(rounds)"), history: history)
                        default:
                            _ = try? bridge.act(.allowHost(computer: c, host: "h\(rounds).example.com"), history: history)
                        }
                        await Task.yield()
                    }
                }

                for round in 0..<3 {
                    let beforeRounds = work.rounds
                    try await env.waitUntil("the worker to run several rounds before kill \(round)") {
                        work.rounds >= beforeRounds + 8
                    }
                    env.killEngine()
                    try env.folder.wipeData()
                    try env.startEngine()
                    let before = histories.all
                    try await env.waitUntil("the bridge to follow the engine's new history \(round)") {
                        bridge.connectionState == .live
                            && bridge.projection.map { !before.contains($0.history) } == true
                    }
                    histories.add(try env.projection.history)
                    // The test's own actions check what they made: the worker waits meanwhile.
                    work.paused = true
                    try await env.waitUntil("the worker to pause") { !work.busy }
                    let c = try await env.setUp("e2e-\(round)")
                    _ = try await env.checkpoint(c, label: "r\(round)")
                    work.paused = false
                }
                work.on = false
                await worker.value
                #expect(work.rounds > 20, "the worker barely ran: \(work.rounds) rounds")

                try await env.waitUntil("every action to resolve") { bridge.actions.isEmpty }
                let engineState = try env.withOwnClient { try $0.snapshot() }
                try await env.waitUntil("the bridge to show the engine's state") {
                    bridge.projection?.history == engineState.history && bridge.projection?.seq ?? 0 >= engineState.seq
                }
                let now = try env.projection
                for c in now.computers.map(\.id) {
                    let keptCps = try await env.loadKept(.checkpoints(computer: c))
                    if let rows = keptCps.value {
                        let engineRows = try env.withOwnClient { try $0.checkpointsList(computer: c) }
                        #expect(Set(rows.map(\.id)).isSubset(of: Set(engineRows.map(\.id))), "checkpoints of another history are kept")
                    }
                    let page = try await env.loadRecordPage(computer: c)
                    for line in E2EEnvironment.linesOldestFirst(from: page) {
                        if case .engineEvent(_, let h) = line.source { #expect(h == now.history, "a line of an older history is shown") }
                    }
                }
                let historyPage = try bridge.historyRows(count: 500)
                #expect(historyPage.rows.allSatisfy { $0.history == nil || $0.history == now.history }, "History holds an older history")
                let broken = [RavineErrorCode.protocolViolation, .invalidBuffer, .invalidArgument, .leftOpen].map(\.userMessage)
                #expect(!env.window.toasts.items.contains { broken.contains($0.message) }, "\(env.window.toasts.items.map(\.message))")
            }
        }

        /// A secret sent by the presenter bridge, taken and then refused as a name already used:
        /// once each call ends, no copy of its value is left anywhere in this process's writable
        /// memory, and none is in the engine's files or output. The search first finds the value
        /// where it is.
        @MainActor @Test(.disabled(if: underASanitizer, "a sanitizer's shadow memory makes the search too slow")) func noCopyOfASecretIsLeftAfterTheStoreSendsIt() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let bridge = env.bridge
                for (n, name) in ["scan-token", "scan-token"].enumerated() {
                    // Generate printable-ASCII bytes (accepted by boundary secret validation) without
                    // leaving a plaintext copy on the Swift heap.
                    let mask = (0..<48).map { _ in UInt8.random(in: 1...255) }
                    let masked = mask.map { m in UInt8.random(in: 0x21...0x7e) ^ m }
                    let value = SecretBytes(count: 48)
                    value.withMutableBytes { out in for i in 0..<48 { out[i] = masked[i] ^ mask[i] } }
                    let held = value.withUnsafeBytes { $0 }
                    func copies(excluding extra: [UnsafeRawBufferPointer]) -> Int {
                        let needle = UnsafeMutableRawBufferPointer.allocate(byteCount: 48, alignment: 1)
                        defer {
                            memset_s(needle.baseAddress!, 48, 0, 48)
                            needle.deallocate()
                        }
                        for i in 0..<48 { needle[i] = masked[i] ^ mask[i] }
                        return copiesInOwnMemory(of: UnsafeRawBufferPointer(needle), excluding: extra + [UnsafeRawBufferPointer(needle)])
                    }
                    #expect(copies(excluding: []) == 1, "the search did not find the value where it is")
                    let submission = try bridge.act(.addSecret(name: name, allowedHosts: ["api.example.com"], value: value))
                    guard case .started(let id) = submission else {
                        throw E2EFailure("addSecret was not sent: \(submission)")
                    }
                    try await env.waitUntil("the add to resolve") {
                        if case .ended? = bridge.actions[id] { return true }
                        return false
                    }
                    #expect(value.isWiped)
                    #expect(copies(excluding: [held]) == 0, "a copy of the value is left in the process (call \(n))")
                }
                #expect(env.bridge.projection?.secrets.count == 1)
            }
        }
    }
}

/// Whether the worker of a test still runs, and how many rounds it made.
@MainActor
final class WorkerState {
    var on = true
    var paused = false
    var busy = false
    var rounds = 0
}

/// The histories a test saw, in order.
final class HistoryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func add(_ h: String) { lock.withLock { items.append(h) } }
    var all: [String] { lock.withLock { items } }
}
