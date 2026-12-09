import CRavineClient
import Foundation
import Testing

@testable import RavineAppCore
@testable import RavineClient

// ---------------------------------------------------------------------------------------------
// The wire fixtures of `RavineClientTests`, taken from the engines themselves
// ---------------------------------------------------------------------------------------------
//
// `app/Tests/RavineClientTests/Fixtures/` holds the answers of a real engine, as
// `libravine_client` hands them out, for the unit tests that read them with no engine running.
// These tests take the same answers again, from `ravine-engine` and `ravine-e2e-engine` as built
// now, and fail when the fields of one differ from its fixture's: a change of the protocol shows
// here, not in the app. With `RAVINE_WRITE_FIXTURES=1` they write the answers they took over the
// fixtures instead:
//
//     app/Scripts/build-engine-lib.sh safe
//     (cd engine && zig build e2e-engine --prefix ../app/.zig-out)
//     (cd app && RAVINE_WRITE_FIXTURES=1 swift test --filter WireFixtures)
//
// and `WireModelTests` is then brought to what they hold.

/// The answers of one engine, by the name of the fixture each is kept as.
struct TakenAnswers {
    var files: [(name: String, data: Data)] = []

    mutating func keep(_ name: String, _ data: Data) {
        files.append((name, data))
    }
}

enum WireFixture {
    static var directory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // RavineE2ETests
            .deletingLastPathComponent()  // Tests
            .appendingPathComponent("RavineClientTests/Fixtures")
    }

    static var writing: Bool { ProcessInfo.processInfo.environment["RAVINE_WRITE_FIXTURES"] == "1" }

    /// Every path of an object's key in `value`, an array's elements all under `[]`: the fields
    /// an answer has, whatever their values.
    static func keyPaths(_ value: Any, _ prefix: String = "", into paths: inout Set<String>) {
        if let object = value as? [String: Any] {
            for (key, child) in object {
                let path = prefix.isEmpty ? key : "\(prefix).\(key)"
                paths.insert(path)
                keyPaths(child, path, into: &paths)
            }
        } else if let array = value as? [Any] {
            for child in array { keyPaths(child, prefix + "[]", into: &paths) }
        }
    }

    /// The fields of a JSON document, or of each line of JSON lines, all together.
    static func keyPaths(of data: Data, lines: Bool) throws -> Set<String> {
        var paths: Set<String> = []
        let documents = lines
            ? String(decoding: data, as: UTF8.self).split(separator: "\n").map { Data($0.utf8) }
            : [data]
        for document in documents {
            keyPaths(try JSONSerialization.jsonObject(with: document, options: [.fragmentsAllowed]), into: &paths)
        }
        return paths
    }

    /// The fields of every fixture whose name starts with `prefix`, all together.
    static func committedKeyPaths(_ prefix: String) throws -> Set<String> {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(prefix) }
        var paths: Set<String> = []
        for name in names {
            paths.formUnion(try keyPaths(of: Data(contentsOf: directory.appendingPathComponent(name)), lines: name.hasSuffix(".jsonl")))
        }
        return paths
    }

    /// Writes the answers over their fixtures, or checks that each has the fields of its
    /// fixture. Follow events are checked together, since how a run splits them into answers
    /// depends on when the engine's events arrive.
    static func settle(_ answers: TakenAnswers, sourceLocation: SourceLocation = #_sourceLocation) throws {
        if writing {
            for (name, data) in answers.files {
                try data.write(to: directory.appendingPathComponent(name))
            }
            return
        }
        var groups: [String: Set<String>] = [:]
        for (name, data) in answers.files {
            let group = name.hasPrefix("follow_events_") ? "follow_events_" : name
            groups[group, default: []].formUnion(try keyPaths(of: data, lines: name.hasSuffix(".jsonl")))
        }
        for (group, taken) in groups.sorted(by: { $0.key < $1.key }) {
            let kept = try committedKeyPaths(group)
            #expect(
                taken == kept,
                "\(group): the engine's answer has \(taken.subtracting(kept).sorted()) and not \(kept.subtracting(taken).sorted()); write the fixtures again (WireFixtureTests.swift says how)",
                sourceLocation: sourceLocation)
        }
    }
}

/// Calls of `libravine_client` that keep the JSON it hands out as it is, which the client's own
/// calls decode at once.
struct RawCalls {
    let client: LiveRavineClient

    func read(_ call: (UInt64, UnsafeMutablePointer<RavineBuf>) -> RavineStatus) throws -> Data {
        let raw = try client.handle.openRaw()
        return try RavineLibrary.withActiveCall { () throws(RavineError) -> Data in
            var out = emptyBuf
            let status = call(raw, &out)
            RavineLibrary.afterCall()
            let data = consumeBuffer(&out)
            try checkStatus(status)
            return data
        }
    }

    /// A mutating call, whatever it answers: its `details_json`, and whether it was taken.
    @discardableResult
    func mutate(_ call: (UInt64, UnsafeMutablePointer<RavineAccepted>) -> RavineStatus) throws -> (taken: Bool, details: Data) {
        let raw = try client.handle.openRaw()
        return try RavineLibrary.withActiveCall { () throws(RavineError) -> (Bool, Data) in
            var out = RavineAccepted()
            let status = call(raw, &out)
            RavineLibrary.afterCall()
            let details = consumeBuffer(&out.details_json)
            // A refusal is an answer here too: its message is freed and the call goes on.
            let taken = (try? checkStatus(status)) != nil
            return (taken, details)
        }
    }

    /// Every batch of events the engine hands out until `done` holds of the events so far, or
    /// none comes for a second.
    func follow(until done: ([EventRecord]) -> Bool) throws -> [Data] {
        let raw = try client.handle.openRaw()
        var batches: [Data] = []
        var events: [EventRecord] = []
        var quiet = 0
        while !done(events), quiet < 5 {
            let (kind, data) = try RavineLibrary.withActiveCall { () throws(RavineError) -> (Int32, Data) in
                var out = RavineFollow()
                let status = ravine_engine_follow(raw, 200, &out)
                RavineLibrary.afterCall()
                let data = consumeBuffer(&out.events_json)
                try checkStatus(status)
                return (out.kind, data)
            }
            if kind == 1, !data.isEmpty {
                batches.append(data)
                events += try FollowResult.decodeEvents(data)
                quiet = 0
            } else {
                quiet += 1
            }
        }
        return batches
    }
}

/// Runs `body` against a fresh engine of `kind` with a client of its own, with no store: the
/// events it follows are those of the test's calls alone. The engine is stopped, the library
/// shut down with nothing left open, and the folder removed, whatever `body` does.
func withBareEngine(_ kind: EngineKind, _ body: (EngineProcess, LiveRavineClient) throws -> Void) throws {
    if RavineLibrary.isInitialized { try RavineLibrary.shutdown() }
    let folder = try E2EFolder()
    var failure: (any Error)?
    var engine: EngineProcess?
    do {
        engine = try EngineProcess(kind, dataDirectory: folder.data)
        let client = try LiveRavineClient.open(dataDirectory: folder.data)
        do { try body(engine!, client) } catch { failure = error }
        client.close()
    } catch {
        failure = error
    }
    engine?.terminate()
    if RavineLibrary.isInitialized {
        #expect(throws: Never.self, "the library found a handle or a buffer left open") { try RavineLibrary.shutdown() }
    }
    #expect(throws: Never.self, "the test folder was not removed") { try folder.remove() }
    if let failure { throw failure }
}

extension RavineE2ETests {
    @Suite struct WireFixtures {
        /// `ravine-engine`, whose driver fails every effect on a Mac with no helper: its answers
        /// to a computer that cannot be set up, to calls on a computer it does not have, and to
        /// a secret added and deleted.
        @MainActor @Test func theRealEnginesAnswersHaveTheFieldsOfTheFixtures() throws {
            var answers = TakenAnswers()
            try withBareEngine(.local) { _, client in
                let c = RawCalls(client: client)
                answers.keep("engine_status.json", try c.read { ravine_engine_status($0, $1) })
                answers.keep("snapshot_empty.json", try c.read { ravine_engine_snapshot($0, $1) })
                var batches: [Data] = []

                // A computer the driver cannot set up: added, then dropped.
                let setUp = try withRavineStr("main") { name in
                    try c.mutate { ravine_computers_setup($0, name, NetworkMode.open.rawCode, $1) }
                }
                #expect(setUp.taken)
                batches += try c.follow { $0.contains { if case .operationFinished = $0.event { true } else { false } } }

                // Calls on the computer the engine no longer has.
                try c.mutate { ravine_computers_start($0, 1, $1) }
                try c.mutate { ravine_network_set_mode($0, 1, NetworkMode.limited.rawCode, $1) }
                try c.mutate { ravine_computers_start($0, 1, $1) }
                batches += try c.follow { $0.filter { if case .callRefused = $0.event { true } else { false } }.count == 3 }

                // A secret, added: what the engine holds of it, never its value.
                let added = try withRavineStr("github") { name in
                    try withRavineStrs(["api.github.com"]) { hosts in
                        var bytes = Array("ravine-fixture-value".utf8)
                        return try bytes.withUnsafeMutableBufferPointer { value in
                            try c.mutate { ravine_secrets_add($0, name, hosts.baseAddress, hosts.count, value.baseAddress, value.count, $1) }
                        }
                    }
                }
                #expect(added.taken)
                answers.keep("accepted_secrets_add.json", added.details)
                batches += try c.follow { $0.contains { if case .secretHost = $0.event { true } else { false } } }

                answers.keep("snapshot_after.json", try c.read { ravine_engine_snapshot($0, $1) })
                answers.keep("secrets_list.json", try c.read { ravine_secrets_list($0, $1) })
                answers.keep("computers_list.json", try c.read { ravine_computers_list($0, $1) })
                answers.keep("links_list_pending.json", try c.read { ravine_links_list_pending($0, $1) })
                answers.keep("ports_list.json", try c.read { ravine_ports_list($0, 0, $1) })
                answers.keep("checkpoints_list.json", try c.read { ravine_checkpoints_list($0, 1, $1) })
                let anyTime = RavineOptI64(present: false, value: 0)
                answers.keep("receipts_list.json", try c.read { ravine_receipts_list($0, 1, anyTime, anyTime, $1) })
                answers.keep("record_head.json", try c.read { ravine_record_head($0, 1, $1) })
                answers.keep("record_verify.json", try c.read { ravine_record_verify($0, 1, $1) })
                let none = RavineOptI64(present: false, value: 0)
                answers.keep("record_query.jsonl", try c.read {
                    ravine_record_query(
                        $0, 1, none, none, RavineOptU64(present: false, value: 0), RecordFilter.all.rawCode,
                        RavineOptU32(present: false, value: 0), RavineOptU64(present: false, value: 0), $1)
                })

                // The secret, deleted.
                try c.mutate { ravine_secrets_delete($0, 1, $1) }
                batches += try c.follow { $0.contains { if case .secretDeleted = $0.event { true } else { false } } }
                for (i, batch) in batches.enumerated() { answers.keep("follow_events_\(i + 1).json", batch) }

                // Each answer reads as the app reads it.
                for (name, data) in answers.files where name.hasPrefix("follow_events_") {
                    #expect(throws: Never.self, "\(name)") { try FollowResult.decodeEvents(data) }
                }
                let lines = try RecordLine.decodeLines(try #require(answers.files.first { $0.name == "record_query.jsonl" }?.data))
                #expect(!lines.isEmpty)
                for line in lines { #expect(try line.engineEvent() != nil, "\(line.kind)") }
            }
            try WireFixture.settle(answers)
        }

        /// `ravine-e2e-engine`, whose mock driver completes every effect: a computer's record as
        /// its sources write it, read back through the client and shown as what Ravine knows.
        @MainActor @Test func liveRecordLinesDecodeAndAreShownAsWhatRavineKnows() throws {
            var answers = TakenAnswers()
            try withBareEngine(.mock) { engine, client in
                let c = RawCalls(client: client)
                let setUp = try withRavineStr("main") { name in
                    try c.mutate { ravine_computers_setup($0, name, NetworkMode.limited.rawCode, $1) }
                }
                #expect(setUp.taken)
                _ = try c.follow { $0.contains { if case .operationFinished = $0.event { true } else { false } } }
                let snapshot = try RavineJSON.decode(RavineProjection.self, from: try c.read { ravine_engine_snapshot($0, $1) })
                let main = try #require(snapshot.computers.first { $0.name == "main" }?.id)

                let lines: [(is: String, kind: String, payload: String, shown: EpistemicKind)] = [
                    ("fact", "model_call", #"{"request":1,"side":"request","host":"api.anthropic.com","fact":"model_asked=\"claude-sonnet-4\""}"#, .fact),
                    ("fact", "tool_call", #"{"request":1,"side":"reply","fact":"tool_call index=0 runs=client name=\"bash\""}"#, .fact),
                    ("fact", "host_reached", #"{"id":7,"host":"api.anthropic.com","way":"closed","bytes_out":400,"bytes_in":900}"#, .fact),
                    ("fact", "file_change", #"{"path":"/work/a.txt","op":"write"}"#, .fact),
                    ("fact", "disk_gap", #"{"reason":"ring_full","block":0,"commit":0,"ino":0}"#, .gap),
                    ("fact", "silence", #"{"detail":"no_probe"}"#, .gap),
                    ("fact", "gap", #"{"dropped":2}"#, .gap),
                    ("report", "model_call", #"{"model":"report-says-model","tokens_in":1}"#, .report),
                    ("report", "disk_gap", #"{"reason":"spoofed"}"#, .report),
                    ("report", "agent_summary", #"{"text":"I fixed the tests."}"#, .report),
                ]
                for line in lines {
                    #expect(try engine.command("record \(main) \(line.is) \(line.kind) \(line.payload)") == "ok", "\(line.is) \(line.kind)")
                }

                let none = RavineOptI64(present: false, value: 0)
                let raw = try c.read {
                    ravine_record_query(
                        $0, main, none, none, RavineOptU64(present: false, value: 0), RecordFilter.all.rawCode,
                        RavineOptU32(present: false, value: 0), RavineOptU64(present: false, value: 0), $1)
                }
                answers.keep("record_query_outside.jsonl", Data(
                    String(decoding: raw, as: UTF8.self).split(separator: "\n")
                        .filter { !$0.contains(#""engine_event""#) }
                        .map { $0 + "\n" }.joined().utf8))

                // Through the client: every line read, none unreadable.
                let entries = try client.recordEntries(RecordQuery(computer: main))
                let read = entries.compactMap { if case .line(let l) = $0 { l } else { nil } }
                #expect(read.count == entries.count)
                let fromSources = read.filter { if case .engineEvent = $0.source { false } else { true } }
                #expect(fromSources.count == lines.count)
                for (line, want) in zip(fromSources, lines) {
                    #expect(line.kind.rawValue == want.kind)
                    #expect(line.is.rawValue == want.is)
                    #expect(EpistemicClassifier.classify(recordLine: line) == want.shown, "\(want.is) \(want.kind)")
                    #expect(PresentedRecordLine(line).visual.isVerifiedFact == (want.shown == .fact))
                }
                // Each named kind is read as its own, the two gaps of other sources among them.
                #expect(fromSources[4].kind == .diskGap && fromSources[4].source == .outside("disk_tap"))
                #expect(fromSources[5].kind == .silence && fromSources[5].source == .outside("recorder"))
                // The engine's own lines are facts.
                for line in read where !fromSources.contains(line) {
                    #expect(EpistemicClassifier.classify(recordLine: line) == .fact, "\(line.kind)")
                }
            }
            try WireFixture.settle(answers)
        }
    }
}
