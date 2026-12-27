import Darwin
import Foundation
import RavineTestSupport
import Synchronization
import Testing

@testable import RavineClient

/// The eleven functions of a presenter, from Swift: with no engine where none is needed, and against an engine
/// program on its own socket where one is.
///
/// A presenter needs no started library, so these stand beside every other suite.
@Suite(.timeLimit(.minutes(1))) struct PresenterHandleTests {
    /// A presenter of one host with nothing to reach: it answers at once, and no worker of it does anything.
    static func alone(name: String = "far") throws -> PresenterHandle {
        try PresenterHandle.open(Data(#"{"hosts":[{"name":"\#(name)"}]}"#.utf8))
    }

    static func code(_ body: () throws -> Void) -> RavineErrorCode? { FFI.code(body) }

    static func code(_ body: () async throws -> Void) async -> RavineErrorCode? {
        do {
            try await body()
            return nil
        } catch { return (error as? RavineError)?.code }
    }

    static func json(_ text: String) -> Data { Data(text.utf8) }

    /// `RAVINE_BUFFER_TOO_SMALL`, which the app has no word for.
    static let bufferTooSmall: Int32 = 1012

    // -----------------------------------------------------------------------------------------
    // Opening, and what no engine is needed for
    // -----------------------------------------------------------------------------------------

    @Suite struct WithNoEngine {
        @Test func openTakesHostsAndNothingElse() async throws {
            for bad in ["", "[]", "{}", #"{"hosts":[{"data":"/d"}]}"#, #"{"hosts":[],"later":1}"#] {
                #expect(PresenterHandleTests.code { _ = try PresenterHandle.open(PresenterHandleTests.json(bad)) } == .invalidArgument, "\(bad)")
            }
            let p = try PresenterHandle.open(hosts: [
                .local(dataDirectory: "/nonexistent/ravine-presenter"),
                .server(name: "devbox", SSHEndpoint(sshTarget: "me@devbox", remoteDataDir: "/srv/ravine", remoteRavinePath: nil)),
            ])
            let fleet = try p.fleet()
            #expect(fleet.hosts.map(\.index) == [0, 1])
            #expect(fleet.hosts.map(\.name) == [nil, "devbox"])
            #expect(fleet.hosts.filter(\.isFollowed).count == 2)
            #expect(fleet.hosts.allSatisfy { $0.history == nil && $0.computers == nil })
            try await p.close()
        }

        @Test func theVersionsSayWhatMovedOnOnce() async throws {
            let p = try PresenterHandleTests.alone()
            #expect(try p.wakeFd() >= 0)
            let opened = try p.pollVersions()
            #expect(opened.dirty == .fleet)
            #expect(opened.fleet == 1 && opened.total == 1)
            #expect(try p.pollVersions().dirty.isEmpty)

            try p.show(PresenterView(host: 0))
            let shown = try p.pollVersions()
            #expect(shown.dirty == .record)
            #expect(shown.record == opened.record + 1 && shown.fleet == opened.fleet && shown.total == 2)

            #expect(try p.act("follow_host", .members(["name": .string("other")])) == .queued(1))
            #expect(try p.pollVersions().dirty == .fleet)
            #expect(try p.fleet().hosts.map(\.name) == ["far", "other"])

            // A job of this Mac, from its asking to its end.
            guard case .queued(let job) = try p.act("local", .members([
                "op": .string("hosts_read"), "args": .members(["data_dir": .string("/nonexistent/ravine-presenter")]),
            ])) else { throw E2EFailure("the job was not queued") }
            #expect(try p.pollVersions().dirty == .jobs)
            try await PresenterHandleTests.until("the job is over") {
                try p.jobResult(job, as: HostsList.self).job.state == .ended
            }
            try await p.close()
        }

        @Test func aViewIsTakenWholeOrNotAtAll() async throws {
            let p = try PresenterHandleTests.alone()
            for bad in ["", "[]", #"{"lens":"later"}"#, #"{"later":1}"#, #"{"docks":[{"kind":"later"}]}"#] {
                #expect(PresenterHandleTests.code { try p.show(viewJSON: PresenterHandleTests.json(bad)) } == .invalidArgument, "\(bad)")
            }
            // Every member, every ask, and a receipt from the checkpoint before.
            let asks: [PresenterAsk] = [
                .checkpoints(computer: 1), .hosts(computer: 1), .sshInfo(computer: 1), .recordHead(computer: 1),
                .receipts(computer: 1, sinceNs: -5, untilNs: 9), .receipt(computer: 1, from: nil, to: 4), .receipt(computer: 1, from: 3, to: 4),
                .diff(computer: 1, from: 3, to: 4), .secrets, .extensions, .extension(id: "ollama", computer: 1), .extension(id: "ollama"),
                .panels, .panel(computer: 1, extension: "ollama", panel: "calls"),
            ]
            for lens in PresenterView.Lens.allCases {
                for scope in [nil, PresenterView.Scope(from: nil, to: 4), PresenterView.Scope(from: 3, to: 4)] {
                    try p.show(PresenterView(
                        host: 0, computer: 1, lens: lens, scope: scope,
                        record: PresenterRecordFilter(kinds: Set(RecordQueryKind.allCases), shows: .reports, search: #"a"\b"#, sinceNs: .min, untilNs: .max),
                        selected: .max, docks: asks, visiblePanels: [.init(extension: "ollama", panel: "calls")], pollsFleet: true))
                }
            }
            try await p.close()
        }

        @Test func aReadGrowsItsMemoryUpToItsLimit() async throws {
            // The first answer is longer than no memory, the second than the first memory taken, by far.
            for length in [3, 300_000] {
                let name = String(repeating: "n", count: length)
                let p = try PresenterHandleTests.alone(name: name)
                #expect(p.withReadBuffer(\.count) == 0)
                #expect(try p.fleet().hosts.first?.name == name)
                let grown = p.withReadBuffer(\.count)
                #expect(grown > length)
                // It is used again.
                #expect(try p.fleet().hosts.first?.name == name)
                #expect(p.withReadBuffer(\.count) == grown)
                try await p.close()
            }
            let p = try PresenterHandleTests.alone(name: String(repeating: "n", count: 300_000))
            p.bufferMax = 200_000
            do {
                _ = try p.fleet()
                Issue.record("an answer past the limit was read")
            } catch {
                #expect(error.code?.rawCode == 1012)
            }
            // It failed alone: the presenter goes on.
            p.bufferMax = PresenterHandle.bufferMax
            #expect(try p.fleet().hosts.count == 1)
            try await p.close()
        }

        /// Whatever an answer held, the memory it was read in holds none of it once it was decoded: also where
        /// decoding it fails, and where a longer answer took other memory meanwhile.
        @Test func aReadLeavesNothingInItsMemory() async throws {
            let mark = "MARK_OF_THIS_ANSWER"
            func holdsMark(_ bytes: UnsafeRawBufferPointer) -> Bool { bytes.withMemoryRebound(to: UInt8.self) { Data($0).range(of: Data(mark.utf8)) != nil } }
            let p = try PresenterHandleTests.alone(name: mark)
            let query = PresenterQuery.fleet.json.json()
            #expect(try p.read(queryJSON: query) { holdsMark($0) })
            #expect(p.withReadBuffer { !$0.isEmpty && $0.allSatisfy { $0 == 0 } })
            #expect(throws: RavineError.decodingFailed("it held the mark: true")) {
                try p.read(queryJSON: query) { (bytes) throws(RavineError) in throw .decodingFailed("it held the mark: \(holdsMark(bytes))") }
            }
            #expect(p.withReadBuffer { !$0.isEmpty && $0.allSatisfy { $0 == 0 } })
            try await p.close()
        }

        /// Nor does one that failed, whatever the library had written by then.
        @Test func aReadThatFailedLeavesNothingInItsMemory() async throws {
            let p = try PresenterHandleTests.alone()
            _ = try p.fleet()
            for (code, length) in [(2, 0), (PresenterHandleTests.bufferTooSmall, Int.max)] as [(Int32, Int)] {
                var held = 0
                let thrown = PresenterHandleTests.code {
                    try p.read(asking: { memory, said in
                        memory.initializeMemory(as: UInt8.self, repeating: 0xAA)
                        held = memory.count
                        said = length
                        return code
                    }) { _ in _ = Issue.record("a failure was read") }
                }
                #expect(thrown?.rawCode == code && held > 0)
                #expect(p.withReadBuffer { $0.count == held && $0.allSatisfy { $0 == 0 } }, "code \(code)")
            }
            try await p.close()
        }

        /// Its memory is never more than its limit, also where that is no power of two, or less than the first memory
        /// taken.
        @Test func aReadTakesNoMemoryPastItsLimit() async throws {
            for (limit, length) in [(300_001, 270_000), (300_001, 300_001), (5_000, 4_000)] {
                let p = try PresenterHandleTests.alone(name: String(repeating: "n", count: length - 1_000))
                p.bufferMax = limit
                #expect(try p.fleet().hosts.count == 1)
                #expect(p.withReadBuffer(\.count) <= limit, "\(length) of \(limit)")
                try await p.close()
            }
        }

        /// An answer said to have no room in memory it does have room in is a failure, and not asked for again and
        /// again; one that is longer each time is, until the limit.
        @Test func aReadEndsWhateverTheLibrarySays() async throws {
            let p = try PresenterHandleTests.alone()
            for grows in [false, true] {
                var asked = 0
                let thrown = PresenterHandleTests.code {
                    try p.read(asking: { memory, length in
                        asked += 1
                        length = grows ? memory.count + 1 : memory.count
                        return asked > 100 ? 2 : PresenterHandleTests.bufferTooSmall
                    }) { _ in _ = Issue.record("a failure was read") }
                }
                #expect(thrown?.rawCode == PresenterHandleTests.bufferTooSmall)
                #expect(asked == 1 || grows && asked < 20, "asked \(asked) times")
                #expect(p.withReadBuffer(\.count) <= PresenterHandle.bufferMax)
            }
            #expect(try p.fleet().hosts.count == 1)
            try await p.close()
        }

        @Test func theQueriesAreThoseTheLibraryReads() async throws {
            let p = try PresenterHandleTests.alone()
            let window = PresenterRecordWindow(computer: 1, scope: .init(from: nil, to: 4), first: 2, count: 3)
            let queries: [(PresenterQuery, RavineErrorCode?)] = [
                (.fleet, nil), (.projection(host: 0), .engineUnreachable), (.actions(host: 0), nil),
                (.recordRows(host: 0, window), .unknownComputer), (.recordInspector(host: 0, computer: 1, seq: 2, sub: 0), .unknownComputer),
                (.sinceCheckpoint(host: 0, computer: 1), .unknownComputer), (.grainGaps(host: 0, computer: 1), .unknownComputer),
                (.historyRows(host: 0, first: 0, count: 5, computers: [1, 2], categories: ["fork"], search: "x"), nil),
                (.diff(host: 0, computer: 1, from: 2, to: 3), nil), (.network(host: 0, computer: 1), nil), (.traffic(host: 0), nil),
                (.aux(host: 0, .receipts(computer: 1)), nil), (.jobResult(id: 7), .invalidArgument),
                (.projection(host: 9), .invalidArgument),
            ]
            for (query, code) in queries {
                #expect(PresenterHandleTests.code { try p.read(queryJSON: query.json.json()) { _ in } } == code, "\(query)")
            }
            #expect(try p.projection(host: 0) == nil)
            #expect(try p.actions(host: 0) == .none)
            #expect(try p.kept(host: 0, .secrets).isShown == false)
            for bad in ["", "{}", #"{"kind":"later"}"#, #"{"kind":"fleet","data":{}}"#] {
                #expect(PresenterHandleTests.code { try p.read(queryJSON: PresenterHandleTests.json(bad)) { _ in } } == .invalidArgument, "\(bad)")
            }
            try await p.close()
        }

        @Test func whatIsDrawnOfNoRecordIsSaidToBeNone() async throws {
            let p = try PresenterHandleTests.alone()
            #expect(PresenterHandleTests.code { _ = try p.feedMeta(host: 0, computer: 1) } == .unknownComputer)
            #expect(PresenterHandleTests.code { _ = try p.stratumCounts(host: 0, computer: 1, nowNs: 0) } == .unknownComputer)
            #expect(PresenterHandleTests.code { _ = try p.receiptAperture(host: 0, computer: 1, from: 0, to: 2) } == .unknownComputer)
            for (capacity, code) in [(-1, RavineErrorCode.invalidArgument), (0, .unknownComputer), (8, .unknownComputer)] {
                #expect(PresenterHandleTests.code {
                    _ = try p.grainProject(request: PresenterGrainRequest(computer: 1, fromNs: 0, toNs: 1), capacity: capacity)
                } == code, "\(capacity)")
            }
            try await p.close()
        }
    }

    // -----------------------------------------------------------------------------------------
    // Waking
    // -----------------------------------------------------------------------------------------

    @Suite struct Waking {
        /// Every change is told of: whatever moves on between two wakes, while one is handled or right after its
        /// versions were asked, the last wake holds it.
        @Test func noChangeGoesWithoutAWake() async throws {
            let p = try PresenterHandleTests.alone()
            let seen = Mutex(PresenterVersions())
            let wakes = Atomic<Int>(0)
            try p.watch(on: DispatchQueue(label: "wakes")) { versions in
                wakes.add(1, ordering: .relaxed)
                seen.withLock { before in
                    // Each says what moved on since the one before, and nothing else.
                    #expect(versions.total > before.total)
                    #expect(versions.dirty.contains(.record) == (versions.record > before.record))
                    #expect(versions.dirty.contains(.fleet) == (versions.fleet > before.fleet))
                    before = versions
                }
            }
            let view = PresenterView().json.json()
            for round in 1...40 {
                await withTaskGroup(of: Void.self) { group in
                    for _ in 0..<4 { group.addTask { for _ in 0..<5 { try? p.show(viewJSON: view) } } }
                }
                try await PresenterHandleTests.until("round \(round) is told of") { seen.withLock { $0.record } == UInt64(round * 20) }
            }
            let woken = wakes.load(ordering: .relaxed)
            #expect(woken >= 40)
            try await p.close()
        }

        /// What moves on while a wake is handled wakes again, and with nothing to say there is no wake.
        @Test func aChangeDuringAWakeWakesAgain() async throws {
            let p = try PresenterHandleTests.alone()
            let told = Mutex<[PresenterTopics]>([])
            let isHandling = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
            try p.watch(on: DispatchQueue(label: "wakes")) { versions in
                let count = told.withLock {
                    $0.append(versions.dirty)
                    return $0.count
                }
                guard count == 1 else { return }
                isHandling.signal()
                _ = goOn.wait(timeout: .now() + 20)
            }
            try await PresenterHandleTests.blocking { #expect(isHandling.wait(timeout: .now() + 20) == .success) }
            try p.show(PresenterView())
            goOn.signal()
            try await PresenterHandleTests.until("the change is told of") { told.withLock { $0.count } == 2 }
            #expect(told.withLock { $0 } == [.fleet, .record])
            try await Task.sleep(for: .milliseconds(50))
            #expect(told.withLock { $0.count } == 2)
            try await p.close()
        }

        @Test func aPresenterIsWatchedOnce() async throws {
            let p = try PresenterHandleTests.alone()
            try p.watch(on: .global()) { _ in }
            #expect(PresenterHandleTests.code { try p.watch(on: .global()) { _ in } } == .invalidArgument)
            try await p.close()
        }
    }

    // -----------------------------------------------------------------------------------------
    // Closing
    // -----------------------------------------------------------------------------------------

    @Suite struct Closing {
        /// The descriptor is the presenter's, which closes it: the source lets go of it first, with wakes coming
        /// all along, and none comes after. A source still on a closed descriptor ends the process, or watches
        /// whatever takes its number.
        @Test func theSourceLetsGoBeforeTheDescriptorIsClosed() async throws {
            for round in 0..<50 {
                let p = try PresenterHandleTests.alone()
                let watchedAtClose = Mutex<[Bool]>([])
                let isOver = Atomic<Bool>(false)
                p.beforeClose = { isWatched in
                    watchedAtClose.withLock { $0.append(isWatched) }
                    // The descriptor goes right after this: no wake may come from here on.
                    isOver.store(true, ordering: .releasing)
                }
                try p.watch(on: DispatchQueue(label: "wakes")) { _ in
                    let isLate = isOver.load(ordering: .acquiring)
                    #expect(!isLate, "a wake after the close")
                    // The next wake is on its way as this one ends.
                    try? p.show(PresenterView())
                }
                if round.isMultiple(of: 2) { try await Task.sleep(for: .microseconds(200)) }
                try await p.close()
                #expect(watchedAtClose.withLock { $0 } == [false])
            }
        }

        /// Nothing is asked of a presenter that is closed, and a secret handed to one is zeros all the same.
        @Test func everyFunctionRefusesAClosedPresenter() async throws {
            let p = try PresenterHandleTests.alone()
            try await p.close(quitMode: .stopIdle, timeoutMs: 10)
            #expect(p.isClosed)
            let secret = SecretBytes(copying: Array("TOPSECRET_ALPHA_9999".utf8))
            let calls: [(String, () throws -> Void)] = [
                ("wake_fd", { _ = try p.wakeFd() }), ("watch", { try p.watch(on: .global()) { _ in } }),
                ("poll_versions", { _ = try p.pollVersions() }), ("show", { try p.show(PresenterView()) }),
                ("act", { _ = try p.act("reconnect", secret: secret) }), ("read", { _ = try p.fleet() }),
                ("grain_project", { _ = try p.grainProject(request: PresenterGrainRequest(computer: 1, fromNs: 0, toNs: 1), capacity: 1) }),
                ("stratum_counts", { _ = try p.stratumCounts(host: 0, computer: 1, nowNs: 0) }),
                ("receipt_aperture", { _ = try p.receiptAperture(host: 0, computer: 1, from: 0, to: 1) }),
                ("feed_meta", { _ = try p.feedMeta(host: 0, computer: 1) }),
            ]
            for (name, call) in calls { #expect(PresenterHandleTests.code(call) == .handleClosed, "\(name)") }
            #expect(secret.isWiped && SecretBytesTests.allZero(secret))
            // A second close waits for the first, and ends as it did.
            try await p.close()
        }

        /// Many close it at once, while others read: it is closed once.
        @Test func aPresenterIsClosedOnce() async throws {
            for _ in 0..<20 {
                let p = try PresenterHandleTests.alone()
                let closes = Atomic<Int>(0)
                p.beforeClose = { _ in closes.add(1, ordering: .relaxed) }
                try p.watch(on: .global()) { _ in }
                await withTaskGroup(of: Void.self) { group in
                    for _ in 0..<4 {
                        group.addTask {
                            let code = await PresenterHandleTests.code { try await p.close() }
                            #expect(code == nil)
                        }
                        group.addTask {
                            let code = PresenterHandleTests.code { for _ in 0..<20 { _ = try p.fleet() } }
                            #expect(code == nil || code == .handleClosed)
                        }
                    }
                }
                let closed = closes.load(ordering: .relaxed)
                #expect(closed == 1)
            }
        }

        /// One that nobody closed goes with the last who held it, in the same order.
        @Test func aPresenterLetGoOfIsClosed() async throws {
            let watchedAtClose = Mutex<[Bool]>([])
            do {
                let p = try PresenterHandleTests.alone()
                p.beforeClose = { isWatched in watchedAtClose.withLock { $0.append(isWatched) } }
                try p.watch(on: .global()) { _ in }
            }
            try await PresenterHandleTests.until("it is closed") { watchedAtClose.withLock { !$0.isEmpty } }
            #expect(watchedAtClose.withLock { $0 } == [false])
        }

        /// An engine that is not there needs no stopping when it is to stop only if idle; to stop its computers it
        /// is waited for, and why they were not is said once the time is over.
        @Test func anEngineOutOfReachIsWaitedForOnlyToStopItsComputers() async throws {
            func close(_ mode: PresenterQuitMode, _ ms: UInt32) async throws -> (RavineErrorCode?, Duration) {
                let p = try PresenterHandle.open(hosts: [.local(dataDirectory: "/nonexistent/ravine-presenter-quit")])
                try await PresenterHandleTests.until("it is not reached") { try p.fleet().hosts.first?.phase == .disconnected }
                let began = ContinuousClock.now
                let code = await PresenterHandleTests.code { try await p.close(quitMode: mode, timeoutMs: ms) }
                return (code, ContinuousClock.now - began)
            }
            let (left, _) = try await close(.detach, 10_000)
            #expect(left == nil)
            let (idle, tookIdle) = try await close(.stopIdle, 30_000)
            #expect(idle == nil && tookIdle < .seconds(15))
            let (all, tookAll) = try await close(.stopAll, 300)
            #expect(all == .engineUnreachable && tookAll >= .milliseconds(290))
        }
    }

    // -----------------------------------------------------------------------------------------
    // Secrets
    // -----------------------------------------------------------------------------------------

    @Suite struct Secrets {
        static let add = JSONValue.of("secrets", .of("add", .members(["name": .string("KEY"), "allowed_hosts": .array([.string("a.dev")])])))

        /// Whatever is wrong, and wherever it is found, the value is zeros and spent.
        @Test func aSecretIsWipedWhenNothingIsSent() async throws {
            let p = try PresenterHandleTests.alone()
            let cases: [(String, Data, RavineErrorCode)] = [
                ("no engine", JSONValue.members(["do": .of("call", Self.add)]).json(), .engineUnreachable),
                ("no JSON", PresenterHandleTests.json("{"), .invalidArgument),
                ("nothing at all", Data(), .invalidArgument),
                ("no secret to add", JSONValue.members(["do": .of("reconnect")]).json(), .invalidArgument),
                ("no such host", JSONValue.members(["host": .uint(4), "do": .of("call", Self.add)]).json(), .invalidArgument),
            ]
            for (name, action, code) in cases {
                let secret = SecretBytes(copying: Array("TOPSECRET_ALPHA_9999".utf8))
                #expect(PresenterHandleTests.code { _ = try p.act(actionJSON: action, secret: secret) } == code, "\(name)")
                #expect(secret.isWiped && SecretBytesTests.allZero(secret), "\(name)")
            }
            // One spent or never filled is no secret: zeros are never handed on as one.
            for secret in [SecretBytes(count: 8), { let s = SecretBytes(copying: [1, 2]); s.wipe(); return s }()] {
                #expect(PresenterHandleTests.code { _ = try p.act("call", Self.add, secret: secret) } == .invalidArgument)
            }
            try await p.close()
        }

        /// The value reaches the engine, and no copy of it is left in this process once it did: not in the bytes
        /// handed over, not in the presenter, and not in what is read of the action.
        @Test(.disabled(if: underASanitizer, "a sanitizer's shadow memory makes the search too slow"))
        func noCopyOfASecretIsLeftOnceItIsSent() async throws {
            try await OnEngine.run { on in
                let masked = MaskedSecret(count: 48)
                let secret = masked.secretBytes()
                #expect(masked.copies() == 1)
                guard case .queued(let id) = try on.handle.act("call", Self.add, secret: secret) else { throw E2EFailure("not queued") }
                #expect(secret.isWiped && SecretBytesTests.allZero(secret))
                let ended = try await on.ended(id)
                #expect(ended.end == .done)
                #expect(ended.accepted.secretDetails?.secretName == "KEY")
                #expect(ended.call["data"]?["data"]?["value"] == .string(""), "the call says no value")
                #expect(masked.copies() == 0)
                #expect(try on.handle.projection(host: 0)?.secrets.map(\.name) == ["KEY"])
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Against an engine
    // -----------------------------------------------------------------------------------------

    @Suite struct WithAnEngine {
        /// Every query of an engine that has something to say to each.
        @Test func everyQueryIsAnswered() async throws {
            try await OnEngine.run { on in
                let p = on.handle
                let main = try await on.running("main")
                let first = try await on.checkpoint(main)
                for line in [
                    #"fact model_call {"model":"claude","host":"api.example.com"}"#, #"fact file_change {"path":"/a/b","op":"write"}"#,
                    #"report agent_note {"text":"needle in the record"}"#,
                ] { #expect(try on.engine.command("record \(main) \(line)") == "ok") }
                let second = try await on.checkpoint(main)
                try p.show(PresenterView(
                    computer: main, lens: .diff, scope: .init(from: first, to: second),
                    docks: [
                        .hosts(computer: main), .recordHead(computer: main), .receipts(computer: main), .secrets, .extensions,
                        .receipt(computer: main, from: nil, to: second), .panels,
                    ], pollsFleet: true))

                // The state, the host and what was done.
                let state = try #require(try p.projection(host: 0))
                #expect(state.computers.map(\.name) == ["main"])
                let host = try #require(try p.fleet().hosts.first)
                #expect(host.phase == .live && host.reason == .none && host.code == 0)
                #expect(host.history == state.history && host.computers?.map(\.name) == ["main"])
                #expect(host.engineVersion == 10 || host.engineVersion == nil)
                let actions = try p.actions(host: 0)
                #expect(actions.underWay.isEmpty && actions.ended.count == 4)
                #expect(actions.ended.allSatisfy { $0.end == .done })
                #expect(actions.ended.first?.accepted.computer == main)
                #expect(actions.ended.last?.accepted.checkpoint == second)

                // The record: whole, a page of it, searched, and of a receipt.
                let whole = PresenterRecordWindow(computer: main, count: 100)
                try await on.until("the record is read") { try p.recordRows(host: 0, whole).rows.contains { $0.text.contains("needle") } }
                let page = try p.recordRows(host: 0, whole)
                #expect(page.isRead && page.code == nil && !page.hasMore && !page.mayLackLines)
                #expect(page.rows.map(\.seq) == page.rows.map(\.seq).sorted(by: >))
                #expect(page.held >= page.rows.count)
                let model = try #require(page.rows.compactMap(\.line).first { $0.kind == .modelCall })
                #expect(model.is == .fact && model.fields["model"]?.stringValue == "claude")
                let some = try p.recordRows(host: 0, PresenterRecordWindow(computer: main, first: 1, count: 2))
                #expect(some.hasMore && some.rows == Array(page.rows[1...2]))
                let found = try p.recordRows(host: 0, PresenterRecordWindow(computer: main, filter: .init(shows: .reports, search: "NEEDLE"), count: 9))
                #expect(found.rows.count == 1 && found.rows.first?.line?.is == .report)
                let ofReceipt = PresenterRecordWindow(computer: main, scope: .init(from: first, to: second), count: 100)
                try await on.until("the receipt is cut") { (try? p.recordRows(host: 0, ofReceipt).rows.count) ?? 0 >= 3 }
                let cut = try p.recordRows(host: 0, ofReceipt)
                #expect(cut.rows.allSatisfy { $0.computer == main })
                #expect(cut.rows.count < page.rows.count)

                // One line of it.
                let inspected = try p.recordLine(host: 0, computer: main, seq: model.seq)
                #expect(inspected.row.line == model && inspected.opinion == nil)
                #expect(PresenterHandleTests.code { _ = try p.recordLine(host: 0, computer: main, seq: 9_999) } == .unknownReceipt)

                // History, and what takes an entry of it back.
                try await on.until("History holds the checkpoints") {
                    try p.historyRows(host: 0, count: 50, categories: ["checkpoint"]).rows.count == 2
                }
                let entries = try p.historyRows(host: 0, count: 9, computers: [main], categories: ["checkpoint"]).rows
                #expect(entries.count == 2 && entries.allSatisfy { $0.computer == main && $0.history == state.history })
                #expect(try p.historyRows(host: 0, count: 1, categories: ["checkpoint"]).hasMore)
                // The computer is at the newest, and goes back to the one before.
                #expect(entries.first?.revert == nil)
                #expect(entries.last?.revert?["kind"]?.stringValue == "checkpoints")
                #expect(entries.last?.revert?["data"]?["data"]?["checkpoint"]?.uint64Value == first)

                // What the engine answers to what is shown.
                func value<V>(_ ask: PresenterKeptAsk<V>) async throws -> V {
                    try await on.until("\(ask.ask) is answered") { () throws -> Bool in
                        let kept = try p.kept(host: 0, ask)
                        #expect(kept.isShown, "\(ask.ask)")
                        #expect(kept.code == nil, "\(ask.ask)")
                        return kept.value != nil
                    }
                    return try #require(try p.kept(host: 0, ask).value)
                }
                let checkpoints = try await value(.checkpoints(computer: main))
                #expect(checkpoints.map(\.id) == [first, second])
                // This engine has no way in: why is kept in place of an answer.
                try await on.until("the engine said that it has no way in") { try p.kept(host: 0, .sshInfo(computer: main)).code != nil }
                let ssh = try p.kept(host: 0, .sshInfo(computer: main))
                #expect(ssh.isShown && ssh.code == .notSupportedInMvp && ssh.value == nil)
                let head = try await value(.recordHead(computer: main))
                #expect(head.seq > 0)
                let receipts = try await value(.receipts(computer: main))
                #expect(receipts.map(\.id).contains(second))
                let secrets = try await value(.secrets)
                #expect(secrets.isEmpty)
                _ = try await value(.extensions)
                // From the checkpoint before, which the ask names none for.
                let receipt = try await value(.receipt(computer: main, from: nil, to: second))
                let between = try await value(.receipt(computer: main, from: first, to: second))
                #expect(receipt == between)
                // Nor does it tell what changed between two checkpoints, which the lens shown asks for by itself.
                try await on.until("the engine said that it has no diff") { try p.diff(host: 0, computer: main, from: first, to: second).code != nil }
                let diff = try p.diff(host: 0, computer: main, from: first, to: second)
                #expect(diff.isShown && diff.code == .notSupportedInMvp && diff.value == nil)
                _ = try await value(.hosts(computer: main))
                #expect(try p.network(host: 0, computer: main).value != nil)
                _ = try await value(.panels)
                #expect(try p.traffic(host: 0).value != nil)

                // What nobody shows is not read.
                #expect(try p.kept(host: 0, .recordHead(computer: 77)).isShown == false)
                #expect(p.withReadBuffer { $0.allSatisfy { $0 == 0 } })
            }
        }

        /// The bench, the aperture, a receipt's and what is held, of a record known line by line.
        @Test func whatIsDrawnIsCountedFromTheRecord() async throws {
            try await OnEngine.run { on in
                let p = on.handle
                let main = try await on.running("drawn")
                for line in [
                    #"fact model_call {"model":"claude"}"#, #"fact model_call {"model":"claude"}"#, #"fact tool_call {"tool":"bash"}"#,
                    #"fact host_reached {"host":"evil.example","way":"refused"}"#, #"report agent_note {"text":"x"}"#,
                ] { #expect(try on.engine.command("record \(main) \(line)") == "ok") }
                let cp = try await on.checkpoint(main)
                try p.show(PresenterView(computer: main, scope: .init(from: nil, to: cp), pollsFleet: true))
                let now = PresenterHandleTests.now()
                try await on.until("the record is counted") { try p.stratumCounts(host: 0, computer: main, nowNs: now).counts.ofKind[5] == 1 }

                let (counts, particles) = try p.stratumCounts(host: 0, computer: main, nowNs: now)
                #expect(counts.ofKind[0] == 2 && counts.ofKind[1] == 1 && counts.ofKind[4] == 1 && counts.ofKind[5] == 1)
                #expect(counts.total == counts.ofKind.reduce(0, +) && counts.overflow == counts.total - particles.count)
                #expect(!counts.isIdle && !counts.hasGap && counts.nextChangeNs != nil)
                // A refusal is among those that must be seen first.
                #expect(particles.first?.kind == 4 && particles.first?.summary == "Host refused · evil.example")
                #expect(particles.allSatisfy { abs($0.u) <= 1 && abs($0.v) <= 1 && $0.computer == main })

                let meta = try p.feedMeta(host: 0, computer: main)
                let head = try #require(meta.lastSeq)
                #expect(meta.lines == Int(head) && meta.reports == 1)
                #expect(!meta.isBad && !meta.isUnchecked && !meta.mayLackLines && meta.badSeq == nil)
                let began = try #require(meta.firstNs)

                let columns = try p.grainProject(
                    request: PresenterGrainRequest(computer: main, fromNs: began, toNs: now, keepsLater: true), capacity: 16)
                #expect(columns.count == 16)
                #expect(columns.reduce(0) { $0 + $1.counts.model } == 2 && columns.reduce(0) { $0 + $1.counts.report } == 1)
                #expect(!columns.filter(\.isDenied).isEmpty && !columns.filter(\.isControl).isEmpty)
                #expect(columns.filter(\.isGap).isEmpty && columns.filter(\.isUnreadable).isEmpty)
                #expect(try p.grainProject(request: PresenterGrainRequest(computer: main, fromNs: began, toNs: now), capacity: 0).isEmpty)
                #expect(PresenterHandleTests.code {
                    _ = try p.grainProject(request: PresenterGrainRequest(computer: main, fromNs: began, toNs: now), capacity: -1)
                } == .invalidArgument)

                // The receipt that ends at the one checkpoint there is, from the one before: from nothing.
                try await on.until("the receipt is cut") { (try? p.receiptAperture(host: 0, computer: main, from: 0, to: cp)) != nil }
                let (cut, slots) = try p.receiptAperture(host: 0, computer: main, from: 0, to: cp)
                #expect(cut.ofKind == counts.ofKind && slots.count == 12)
                #expect(try p.receiptAperture(host: 0, computer: main, from: 0, to: cp).slots == slots)
                let ofReceipt = try p.grainProject(
                    request: PresenterGrainRequest(computer: main, fromNs: began, toNs: now, toCheckpoint: cp, keepsLater: true), capacity: 4)
                #expect(ofReceipt.reduce(0) { $0 + $1.counts.model } == 2)
                #expect(PresenterHandleTests.code { _ = try p.receiptAperture(host: 0, computer: main, from: 0, to: 0) } == .unknownReceipt)
            }
        }

        /// A line that names no number and one that does, neither of which reads: each is in its place, with why and
        /// with what may be shown and read aloud of it.
        @Test func aLineThatDoesNotReadIsShownAsNone() throws {
            func row(_ text: String) throws -> PresenterRecordRow {
                let data = Data(text.utf8)
                return try #require(PresenterRecordRow(.object(try data.withUnsafeBytes { try RavineJSON.object($0) })))
            }
            let unnumbered = try row(#"""
                {"computer":3,"seq":41,"sub":2,"unreadable":"RecordLine: invalid JSON","text":"not\\u{1b}json","text_more":1200,
                 "spoken":"not","spoken_more":0,"raw":"not json"}
                """#)
            guard case .unreadable(let line) = unnumbered.entry else { throw E2EFailure("it was read") }
            #expect(unnumbered.computer == 3 && line.seq == nil && line.after == 41 && line.ordinal == 1)
            #expect(line.position == RecordPosition(seq: 41, sub: 2))
            #expect(line.reason == "RecordLine: invalid JSON" && line.raw == "not json")
            #expect(line.shownText == #"not\u{1b}json… (\#(1200.formatted()) more bytes)"# && line.spokenText == "not")

            // As the library's own test has it written (`presenter_test.zig`).
            let newer = try row(#"{"seq":3,"sub":0,"unreadable":"RecordLine: a version not read","v":3,"text":"{\"v\":3,\"seq\":3}","text_more":0,"spoken":"{\"v\":3,\"seq\":3}","spoken_more":4,"raw":"{\"v\":3,\"seq\":3}"}"#)
            guard case .unreadable(let line) = newer.entry else { throw E2EFailure("it was read") }
            #expect(line.seq == 3 && line.position == RecordPosition(seq: 3, sub: 0) && line.version == 3)
            #expect(line.error == .unsupportedVersion(3) && line.shownText == line.raw && line.spokenText == line.raw + "… (4 more bytes)")

            // The first line of a record, with none before it.
            let first = try row(#"{"seq":0,"sub":1,"unreadable":"w","text":"","text_more":0,"spoken":"","spoken_more":0,"raw":"x"}"#)
            #expect(first.entry.position == RecordPosition(seq: nil, sub: 1))
        }

        /// The key of a preview is handed out once, and the memory it was read in keeps none of it.
        @Test func aPreviewsKeyIsReadOnceAndLeavesNothing() async throws {
            try await OnEngine.run { on in
                let p = on.handle
                let main = try await on.running("keyed")
                guard case .queued(let sequence) = try p.act("preview", .members(["computer": .uint(main), "guest_port": .uint(3000)])) else {
                    throw E2EFailure("not queued")
                }
                try await on.until("the preview is open") {
                    let of = try p.actions(host: 0).sequences.first { $0.id == sequence }
                    #expect(of?.state != .stopped)
                    return of?.state == .done
                }
                let port = try #require(try p.projection(host: 0)?.ports.first { $0.kind == .preview })
                guard case .queued(let job) = try p.act("preview_key", .members(["port": .uint(port.id)])) else { throw E2EFailure("not queued") }
                try await on.until("the job is over") { try p.actions(host: 0).jobs.first { $0.id == job }?.state == .ended }

                let key = String(repeating: "a", count: 64)
                let query = PresenterQuery.jobResult(id: job).json.json()
                // With no room for it, nothing is taken of the job, and nothing is left.
                #expect(lengthReadWithNoRoom(try #require(p.rawForTests), query) > 64)
                let said = try p.read(queryJSON: query) { (bytes) throws(RavineError) -> PresenterJobAnswer<PreviewKey> in
                    #expect(Data(bytes).range(of: Data(key.utf8)) != nil)
                    return try RavineJSON.decode(PresenterJobAnswer<PreviewKey>.self, from: Data(bytes))
                }
                #expect(said.result == .key(try #require(PreviewKeyText(key))) && said.error == nil)
                #expect(p.withReadBuffer { !$0.isEmpty && $0.allSatisfy { $0 == 0 } })
                #expect(PresenterHandleTests.code { _ = try p.jobResult(job, as: PreviewKey.self) } == .invalidArgument)
            }
        }

        /// A detach leaves the engine and its computers; a stop of an idle engine leaves one that is not idle; a stop
        /// of all stops them.
        @Test func aCloseDoesWithTheEngineAsItIsTold() async throws {
            for (mode, state) in [(PresenterQuitMode.detach, ComputerState.running), (.stopIdle, .running), (.stopAll, .stopped)] {
                try await OnEngine.run { on in
                    _ = try await on.running("quit")
                    try await on.handle.close(quitMode: mode, timeoutMs: 20_000)
                    let after = try PresenterHandle.open(hosts: [.local(dataDirectory: on.folder.data)])
                    try await PresenterHandleTests.until("the engine is reached again") { try after.projection(host: 0) != nil }
                    #expect(try after.projection(host: 0)?.computers.map(\.state) == [state], "\(mode)")
                    try await after.close()
                }
            }
        }

        /// Decodes all Wave 0A + JudgeFixes wire additions directly from JSON payloads (including defaults when absent).
        @Test func wave0AWireAdditionsDecodeAccurately() throws {
            // 1. PresenterHost.heldAsks & PresenterComputer.waitingAsks / askRevision (present vs absent defaults).
            let withAsksJSON = Data(#"""
                {"v":10,"hosts":[{
                    "index":0,"is_followed":true,"phase":"live","reason":"none","code":0,"history":"00000000000000000000000000000001",
                    "secrets":1,
                    "computers":[
                        {"id":1,"name":"dev","state":"running","network_mode":"limited","waiting_links":1,"waiting_asks":2,"ask_revision":9},
                        {"id":2,"name":"old","state":"stopped","network_mode":"closed","waiting_links":0}
                    ],
                    "held_asks":[{
                        "computer":1,"fingerprint":"\#(String(repeating: "a", count: 64))","line":7,"host":"api.example.com","port":443,
                        "method":"POST","path":"/v1/chat","rule_version":3,"status":"held","copies":2,"revision":9,
                        "rule":"hold-api","tool":"","service":0
                    }]
                }]}
                """#.utf8)
            let fleet = try RavineJSON.decode(PresenterFleet.self, from: withAsksJSON)
            let host = try #require(fleet.hosts.first)
            #expect(host.computers?.count == 2)
            #expect(host.computers?[0].waitingAsks == 2 && host.computers?[0].askRevision == 9)
            #expect(host.computers?[1].waitingAsks == 0 && host.computers?[1].askRevision == 0)
            #expect(host.heldAsks.count == 1 && host.heldAsks[0].computer == 1 && host.heldAsks[0].line == 7 && host.heldAsks[0].revision == 9)

            let withoutAsksJSON = Data(#"""
                {"v":10,"hosts":[{"index":0,"is_followed":true,"phase":"connecting","reason":"none","code":0}]}
                """#.utf8)
            let connecting = try RavineJSON.decode(PresenterFleet.self, from: withoutAsksJSON)
            #expect(connecting.hosts.first?.heldAsks.isEmpty == true)

            // 2. PresenterHistoryRow.lineSeq / recordOf & PresenterHistoryPage.computerNames.
            let historyJSON = Data(#"""
                {"v":10,"rows":[
                    {"seq":10,"history":"h1","time_ns":1000,"line_seq":42,"record_of":1,"computer":1,"category":"checkpoint","title":"Checkpoint #1"},
                    {"seq":11,"history":"h1","time_ns":2000,"line_seq":5,"record_of":null,"computer":2,"category":"lifecycle","title":"Dropped old"},
                    {"seq":12,"history":"h1","computer":1,"category":"boundary","title":"Live event"}
                ],"has_more":false,"is_partial":false,"computer_names":{"1":"dev","2":"old"}}
                """#.utf8)
            let historyPage = PresenterHistoryPage(.object(try historyJSON.withUnsafeBytes { try RavineJSON.object($0) }))
            #expect(historyPage.computerNames == [1: "dev", 2: "old"])
            #expect(historyPage.rows.count == 3)
            #expect(historyPage.rows[0].lineSeq == 42 && historyPage.rows[0].recordOf == 1)
            #expect(historyPage.rows[1].lineSeq == 5 && historyPage.rows[1].recordOf == nil)
            #expect(historyPage.rows[2].lineSeq == nil && historyPage.rows[2].recordOf == nil)

            // 3. PresenterSinceCheckpoint (including other_counts).
            let rawFile = #"{"v":1,"seq":8,"prev":"\#(String(repeating: "0", count: 64))","time":"2025-12-01T00:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","path":"/src/a.swift","op":"write"}"#
            let rawGap = #"{"v":1,"seq":9,"prev":"\#(String(repeating: "0", count: 64))","time":"2025-12-01T00:00:01.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"disk_gap","reason":"overflow"}"#
            let sinceObj = JSONValue.members([
                "v": .int(10),
                "checkpoint": .uint(4),
                "file_changes": .array([
                    .members(["seq": .uint(8), "sub": .uint(0), "row": .members(["seq": .uint(8), "time_ns": .int(100), "shown": .string("fact"), "query": .string("file_change")]), "raw": .string(rawFile)]),
                ]),
                "file_gaps": .array([
                    .members(["seq": .uint(9), "sub": .uint(0), "row": .members(["seq": .uint(9), "time_ns": .int(200), "shown": .string("gap"), "query": .string("gap")]), "raw": .string(rawGap)]),
                ]),
                "file_gap_count": .uint(1),
                "unreadable_count": .uint(2),
                "is_cut": .bool(true),
                "other_counts": .array([.uint(7), .uint(11)]),
            ])
            let since = PresenterSinceCheckpoint(sinceObj)
            #expect(since.checkpoint == 4 && since.fileChanges.count == 1 && since.fileGaps.count == 1)
            #expect(since.fileGapCount == 1 && since.unreadableCount == 2 && since.isCut && since.otherCounts == [7, 11])

            // 4. PresenterGrainGaps.
            let gaps = try RavineJSON.decode(PresenterGrainGaps.self, from: Data(#"{"v":10,"gap_times":[1000,2500,9000]}"#.utf8))
            #expect(gaps.gapTimes == [1000, 2500, 9000])

            // 5. PresenterRecordPage receipt_status, needs_computer & segments.
            let cutPageObj = JSONValue.members([
                "v": .int(10), "rows": .array([]), "has_more": .bool(false), "is_read": .bool(true), "held": .uint(0),
                "may_lack_lines": .bool(false), "total_lines": .uint(0), "total_reports": .uint(0),
                "receipt_status": .string("cut"),
                "segments": .array([
                    .members(["computer": .uint(1), "name": .string("base"), "after": .uint(0), "through": .uint(10), "is_cut": .bool(false), "forked_at": .null]),
                    .members(["computer": .uint(2), "name": .string("fork"), "after": .uint(1), "through": .uint(25), "is_cut": .bool(true), "forked_at": .uint(3)]),
                ]),
            ])
            let cutPage = PresenterRecordPage(cutPageObj)
            #expect(cutPage.receiptStatus == .cut && cutPage.needsComputer == nil)
            #expect(cutPage.segments == [
                PresenterReceiptSegment(computer: 1, name: "base", after: 0, through: 10, isCut: false, forkedAt: nil),
                PresenterReceiptSegment(computer: 2, name: "fork", after: 1, through: 25, isCut: true, forkedAt: 3),
            ])
            #expect(cutPage.segments[0].afterSeq == nil && cutPage.segments[1].afterSeq == 1)

            let needsPage = PresenterRecordPage(.members([
                "v": .int(10), "rows": .array([]), "receipt_status": .string("needs_record"), "needs_computer": .uint(1), "segments": .array([]),
            ]))
            #expect(needsPage.receiptStatus == .needsRecord && needsPage.needsComputer == 1 && needsPage.segments.isEmpty)
            #expect(PresenterRecordPage(.members(["receipt_status": .string("not_on_the_way")])).receiptStatus == .notOnTheWay)
            #expect(PresenterRecordPage(.members(["receipt_status": .string("unknown")])).receiptStatus == .unknown)
        }

        /// Verifies all Wave 0A + JudgeFixes additions against the live C-ABI `libravine_client` and mock engine.
        @Test func wave0AQueriesAndVerifyRecordWorkAgainstAnEngine() async throws {
            try await OnEngine.run { on in
                let p = on.handle
                let base = try await on.running("base")
                let cp1 = try await on.checkpoint(base)
                #expect(try on.engine.command(#"record \#(base) fact file_change {"path":"/app/main.swift","op":"write"}"#) == "ok")
                #expect(try on.engine.command(#"record \#(base) fact gap {"reason":"buffer_overflow"}"#) == "ok")
                let cp2 = try await on.checkpoint(base)
                #expect(try on.engine.command(#"record \#(base) fact file_change {"path":"/app/after.swift","op":"write"}"#) == "ok")

                let forkAct = try await on.done(try p.act("call", .of("checkpoints", .of("fork", .members([
                    "computer": .uint(base), "checkpoint": .uint(cp1), "name": .string("child"),
                ])))))
                let child = try #require(forkAct.accepted.computer)
                _ = try await on.done(try p.act("call", .of("computers", .of("start", .members(["computer": .uint(child)])))))
                #expect(try on.engine.command(#"record \#(child) fact file_change {"path":"/app/child.swift","op":"write"}"#) == "ok")
                let childCp = try await on.checkpoint(child)

                try p.show(PresenterView(computer: base, scope: .init(from: cp1, to: cp2), pollsFleet: true))
                try await on.until("base record read through after.swift") {
                    (try? p.sinceCheckpoint(host: 0, computer: base).fileChanges.count) ?? 0 >= 1
                }

                // 1. since_checkpoint (computer 0 rejected as unknown_computer per JudgeFix).
                let since = try p.sinceCheckpoint(host: 0, computer: base)
                #expect(since.checkpoint == cp2)
                #expect(since.fileChanges.count == 1)
                #expect(since.fileChanges[0].line?.fields["path"]?.stringValue == "/app/after.swift")
                #expect(!since.isCut)
                #expect(PresenterHandleTests.code { _ = try p.sinceCheckpoint(host: 0, computer: 0) } == .unknownComputer)

                // 2. grain_gaps.
                let gaps = try p.grainGaps(host: 0, computer: base)
                #expect(gaps.gapTimes.count == 1)

                // 3. record_rows receipt_status + segments (single-computer and cross-fork, plus not_on_the_way).
                let receiptPage = try p.recordRows(host: 0, PresenterRecordWindow(computer: base, scope: .init(from: cp1, to: cp2), count: 50))
                #expect(receiptPage.receiptStatus == .cut)
                #expect(receiptPage.needsComputer == nil)
                #expect(receiptPage.segments.count == 1)
                #expect(receiptPage.segments[0].computer == base && receiptPage.segments[0].name == "base" && receiptPage.segments[0].forkedAt == nil)
                // cp2 was taken on base after child was forked at cp1 -> not_on_the_way for child.
                try p.show(PresenterView(computer: child, scope: .init(from: cp1, to: childCp), pollsFleet: true))
                try await on.until("child receipt is cut") {
                    (try? p.recordRows(host: 0, PresenterRecordWindow(computer: child, scope: .init(from: cp1, to: childCp), count: 50)).receiptStatus) == .cut
                }
                let notOnWay = try p.recordRows(host: 0, PresenterRecordWindow(computer: child, scope: .init(from: cp2, to: childCp), count: 50))
                #expect(notOnWay.receiptStatus == .notOnTheWay && notOnWay.segments.isEmpty)

                // 4. history_rows: line_seq, record_of (computer id preserved per JudgeFix), computer_names.
                try await on.until("history has checkpoints and names") {
                    let h = try p.historyRows(host: 0, count: 50)
                    return h.computerNames[base] == "base" && h.computerNames[child] == "child"
                        && h.rows.contains { $0.category == "checkpoint" && $0.computer == base && $0.lineSeq != nil }
                }
                let hist = try p.historyRows(host: 0, count: 50)
                #expect(hist.computerNames[base] == "base" && hist.computerNames[child] == "child")
                let cpRow = try #require(hist.rows.first { $0.category == "checkpoint" && $0.computer == base && $0.lineSeq != nil })
                #expect(cpRow.recordOf == base)

                // 5. fleet waiting_asks, ask_revision, held_asks.
                let fleetHost = try #require(try p.fleet().hosts.first)
                #expect(fleetHost.heldAsks.isEmpty)
                let baseSummary = try #require(fleetHost.computers?.first { $0.id == base })
                #expect(baseSummary.waitingAsks == 0 && baseSummary.askRevision == 0)

                // 6. verify_record action (computer + engine record 0 + history mismatch + unknown computer).
                let history = try #require(fleetHost.history)
                try p.verifyRecord(host: 0, history: history, computer: base)
                try p.verifyRecord(host: 0, history: history, computer: 0)
                #expect(PresenterHandleTests.code { try p.verifyRecord(host: 0, history: String(repeating: "f", count: 32), computer: base) } == .historyChanged)
                #expect(PresenterHandleTests.code { try p.verifyRecord(host: 0, history: history, computer: 999) } == .unknownComputer)
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Waiting
    // -----------------------------------------------------------------------------------------

    static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1_000_000_000) }

    static func until(_ what: String, _ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try !condition() {
            guard ContinuousClock.now < deadline else { throw E2EFailure("timed out waiting until \(what)") }
            try await Task.sleep(for: .milliseconds(3))
        }
    }

    /// Runs `body`, which holds its thread, on one that may be held.
    static func blocking(_ body: @escaping @Sendable () -> Void) async throws {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                body()
                continuation.resume()
            }
        }
    }
}

extension PresenterRecordRow {
    fileprivate var line: RecordLine? { if case .line(let line) = entry { line } else { nil } }
    fileprivate var text: String {
        switch entry {
        case .line(let line): line.raw
        case .unreadable(let line): line.raw
        }
    }
}

/// A presenter that follows an engine program of its own.
final class OnEngine {
    let folder: E2EFolder
    let engine: EngineProcess
    let handle: PresenterHandle

    private init(_ folder: E2EFolder) throws {
        self.folder = folder
        engine = try EngineProcess(.mock, dataDirectory: folder.data)
        handle = try PresenterHandle.open(hosts: [.local(dataDirectory: folder.data)])
    }

    static func run(_ body: (OnEngine) async throws -> Void) async throws {
        let folder = try E2EFolder()
        let on = try OnEngine(folder)
        var failure: (any Error)?
        do {
            try await on.until("the engine is followed") { try on.handle.fleet().hosts.first?.phase == .live }
            try await body(on)
        } catch { failure = error }
        try? await on.handle.close()
        on.engine.terminate()
        try folder.remove()
        if let failure { throw failure }
    }

    func until(_ what: String, _ condition: () throws -> Bool) async throws { try await PresenterHandleTests.until(what, condition) }

    /// The action `id`, once it ended.
    func ended(_ id: UInt64) async throws -> PresenterAction {
        try await until("action \(id) ended") { try handle.actions(host: 0).ended.contains { $0.id == id } }
        return try #require(try handle.actions(host: 0).ended.first { $0.id == id })
    }

    func done(_ asked: PresenterActed) async throws -> PresenterAction {
        guard case .queued(let id) = asked else { throw E2EFailure("not queued: \(asked)") }
        let of = try await ended(id)
        #expect(of.end == .done, "\(of.call)")
        return of
    }

    func setUp(_ name: String) async throws -> UInt64 {
        let of = try await done(try handle.act("call", .of("computers", .of("setup", .members(["name": .string(name), "network_mode": .string("limited")])))))
        return try #require(of.accepted.computer)
    }

    /// One set up and running: what a test writes in its record from outside is read on as it comes. That of one
    /// that is stopped is read again only once an event of the engine says so.
    func running(_ name: String) async throws -> UInt64 {
        let id = try await setUp(name)
        _ = try await done(try handle.act("call", .of("computers", .of("start", .members(["computer": .uint(id)])))))
        return id
    }

    func checkpoint(_ computer: UInt64) async throws -> UInt64 {
        let of = try await done(try handle.act("call", .of("checkpoints", .of("create", .members(["computer": .uint(computer)])))))
        return try #require(of.accepted.checkpoint)
    }
}
