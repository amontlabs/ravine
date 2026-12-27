import CRavineClient
import Foundation
import RavineTestSupport
import Testing

@testable import RavineAppCore
@testable import RavineClient
@testable import RavineLegacyFFI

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

    /// The JSON type of a value as the wire carries it: `null`, `bool`, `number`, `string`,
    /// `array` or `object`.
    static func typeName(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let number = value as? NSNumber { return CFGetTypeID(number) == CFBooleanGetTypeID() ? "bool" : "number" }
        if value is String { return "string" }
        if value is [String: Any] { return "object" }
        if value is [Any] { return "array" }
        return "unknown"
    }

    /// The shape of one value: every path in it with the type of what it holds, an array's
    /// elements all under `[]`.
    static func shape(_ value: Any, _ path: String = "$", into out: inout Set<String>) {
        out.insert("\(path): \(typeName(value))")
        if let object = value as? [String: Any] {
            for (key, child) in object { shape(child, "\(path).\(key)", into: &out) }
        } else if let array = value as? [Any] {
            for child in array { shape(child, path + "[]", into: &out) }
        }
    }

    static func shapeText(_ value: Any) -> String {
        var paths: Set<String> = []
        shape(value, into: &paths)
        return paths.sorted().joined(separator: ", ")
    }

    /// The records of one answer, each with the name of what it is: a line of the record by what
    /// it says it is and its kind, an event by its kind, the rest of a follow's answer as its
    /// envelope, and any other answer as one document.
    static func records(of data: Data, name: String) throws -> [(key: String, value: Any)] {
        if name.hasSuffix(".jsonl") {
            return try String(decoding: data, as: UTF8.self).split(separator: "\n").map { line in
                let value = try JSONSerialization.jsonObject(with: Data(line.utf8))
                let object = value as? [String: Any]
                return ("line \(object?["is"] ?? "?") \(object?["kind"] ?? "?")", value)
            }
        }
        let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        guard name.hasPrefix("follow_events_"), var envelope = value as? [String: Any],
              let events = envelope["events"] as? [Any] else { return [("document", value)] }
        envelope["events"] = [Any]()
        var out: [(key: String, value: Any)] = [("envelope", envelope)]
        for event in events {
            let kind = ((event as? [String: Any])?["event"] as? [String: Any])?["kind"] ?? "?"
            out.append(("event \(kind)", event))
        }
        return out
    }

    /// The schema of answers: for each kind of record, every distinct shape a record of it has.
    static func schema(_ files: [(name: String, data: Data)]) throws -> [String: Set<String>] {
        var schema: [String: Set<String>] = [:]
        for (name, data) in files {
            for record in try records(of: data, name: name) {
                schema[record.key, default: []].insert(shapeText(record.value))
            }
        }
        return schema
    }

    /// The fixtures whose name starts with `prefix`.
    static func committed(_ prefix: String) throws -> [(name: String, data: Data)] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(prefix) }.sorted()
            .map { ($0, try Data(contentsOf: directory.appendingPathComponent($0))) }
    }

    /// Where two schemas differ, kind of record by kind of record.
    static func schemaDrift(taken: [String: Set<String>], kept: [String: Set<String>]) -> [String] {
        var drift: [String] = []
        for key in Set(taken.keys).union(kept.keys).sorted() {
            let t = taken[key] ?? [], k = kept[key] ?? []
            for shape in t.subtracting(k).sorted() { drift.append("\(key): the engine answers {\(shape)}") }
            for shape in k.subtracting(t).sorted() { drift.append("\(key): the fixture holds {\(shape)}") }
        }
        return drift
    }

    /// Writes the answers over their fixtures, or checks that each kind of record in them has the
    /// fields, and the types of values, of its fixture. Follow events are checked together, since
    /// how a run splits them into answers depends on when the engine's events arrive; written,
    /// they replace every follow fixture there was.
    static func settle(_ answers: TakenAnswers, sourceLocation: SourceLocation = #_sourceLocation) throws {
        var groups: [String: [(name: String, data: Data)]] = [:]
        for (name, data) in answers.files {
            groups[name.hasPrefix("follow_events_") ? "follow_events_" : name, default: []].append((name, data))
        }
        if writing {
            for stale in try committed("follow_events_") where groups["follow_events_"] != nil {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(stale.name))
            }
            for (name, data) in answers.files {
                try data.write(to: directory.appendingPathComponent(name))
            }
            return
        }
        for (group, files) in groups.sorted(by: { $0.key < $1.key }) {
            let drift = schemaDrift(taken: try schema(files), kept: try schema(try committed(group)))
            #expect(
                drift.isEmpty,
                "\(group) differs from its fixture: \(drift.joined(separator: "; ")); write the fixtures again (WireFixtureTests.swift says how)",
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
    /// none comes for 30 seconds. Fails when no batch came, or `done` never held.
    func follow(
        until done: ([EventRecord]) -> Bool, sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> [Data] {
        let raw = try client.handle.openRaw()
        var batches: [Data] = []
        var events: [EventRecord] = []
        var quiet = 0
        while !done(events), quiet < 150 {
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
        #expect(done(events), "the events awaited never came", sourceLocation: sourceLocation)
        if batches.isEmpty { throw NoEvents() }
        return batches
    }

    struct NoEvents: Error {}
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
        /// Planted: a value of another type in one record, or a field one record lost while
        /// another record of its kind keeps it, is caught, where the fields of every record taken
        /// together are the same.
        @Test func plantedChangeOfOneRecordIsCaught() throws {
            func lines(_ texts: [String]) -> [(name: String, data: Data)] {
                [("record_query.jsonl", Data(texts.joined(separator: "\n").utf8))]
            }
            let kept = lines([
                #"{"is":"fact","kind":"host_reached","id":7,"way":"closed"}"#,
                #"{"is":"fact","kind":"host_reached","id":8,"way":"passed"}"#,
            ])
            #expect(WireFixture.schemaDrift(taken: try WireFixture.schema(kept), kept: try WireFixture.schema(kept)).isEmpty)
            let retyped = lines([
                #"{"is":"fact","kind":"host_reached","id":"7","way":"closed"}"#,
                #"{"is":"fact","kind":"host_reached","id":8,"way":"passed"}"#,
            ])
            #expect(!WireFixture.schemaDrift(taken: try WireFixture.schema(retyped), kept: try WireFixture.schema(kept)).isEmpty)
            let lost = lines([
                #"{"is":"fact","kind":"host_reached","id":7}"#,
                #"{"is":"fact","kind":"host_reached","id":8,"way":"passed"}"#,
            ])
            #expect(!WireFixture.schemaDrift(taken: try WireFixture.schema(lost), kept: try WireFixture.schema(kept)).isEmpty)
            let nulled = lines([
                #"{"is":"fact","kind":"host_reached","id":7,"way":null}"#,
                #"{"is":"fact","kind":"host_reached","id":8,"way":"passed"}"#,
            ])
            #expect(!WireFixture.schemaDrift(taken: try WireFixture.schema(nulled), kept: try WireFixture.schema(kept)).isEmpty)
            let flag = lines([#"{"is":"fact","kind":"host_reached","id":7,"way":true}"#])
            let number = lines([#"{"is":"fact","kind":"host_reached","id":7,"way":1}"#])
            #expect(!WireFixture.schemaDrift(taken: try WireFixture.schema(flag), kept: try WireFixture.schema(number)).isEmpty)
        }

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

        /// `ravine-e2e-engine`: the extensions it holds, listed and inspected; a manifest imported,
        /// and one refused; extensions installed, disabled and removed on a computer, with a tool
        /// rule added beside them; and the panels of a computer's record of model calls.
        @MainActor @Test func extensionAndPanelAnswersHaveTheFieldsOfTheFixtures() throws {
            var answers = TakenAnswers()
            try withBareEngine(.mock) { engine, client in
                let c = RawCalls(client: client)
                _ = try c.read { ravine_engine_snapshot($0, $1) }
                var batches: [Data] = []
                let setUp = try withRavineStr("main") { name in
                    try c.mutate { ravine_computers_setup($0, name, NetworkMode.limited.rawCode, $1) }
                }
                #expect(setUp.taken)
                batches += try c.follow { $0.contains { if case .operationFinished = $0.event { true } else { false } } }
                let snapshot = try RavineJSON.decode(RavineProjection.self, from: try c.read { ravine_engine_snapshot($0, $1) })
                let main = try #require(snapshot.computers.first { $0.name == "main" }?.id)

                answers.keep("extensions_list.json", try c.read { ravine_extensions_list($0, $1) })
                let inspected = try c.read { h, out in withRavineStr("anthropic") { ravine_extensions_inspect(h, $0, main, out) } }
                answers.keep("extensions_inspect.json", inspected)
                let anthropic = try ExtensionInspect.decode(inspected)
                #expect(anthropic.origin == .shipped && anthropic.plan?.computer == main && anthropic.plan?.installed == false)

                // A manifest imported, and the same id and a bad host refused, each with why and where.
                let manifest = #"{"v":1,"kind":"declarative","id":"fixture","name":"Fixture","about":"A fixture of the wire tests.","presets":{"hosts":["example.com"],"read":[],"secrets":[]},"rules":[],"decoders":[],"panels":[],"tools":[]}"#
                func importing(_ text: String) throws -> Result<Data, RavineError> {
                    do {
                        return .success(try c.read { h, out in withRavineStr(text) { ravine_extensions_import(h, $0, out) } })
                    } catch let e as RavineError {
                        return .failure(e)
                    }
                }
                let imported = try importing(manifest).get()
                answers.keep("extensions_import.json", imported)
                guard case .failure(.failed(.alreadyImported, _)) = try importing(manifest) else {
                    Issue.record("a manifest imported twice was not refused")
                    return
                }
                let bad = manifest.replacingOccurrences(of: #""id":"fixture""#, with: #""id":"refused""#)
                    .replacingOccurrences(of: #"["example.com"]"#, with: #"["example.com","not a host"]"#)
                guard case .failure(.failed(.manifestRefused, let refusal)) = try importing(bad) else {
                    Issue.record("a manifest with a bad host was not refused")
                    return
                }
                answers.keep("extensions_import_refused.json", Data(refusal.utf8))
                let fixtureDigest = try RavineJSON.decode(ExtensionImported.self, from: imported).digest
                answers.keep("extensions_inspect_imported.json", try c.read { h, out in
                    withRavineStr("fixture") { ravine_extensions_inspect(h, $0, 0, out) }
                })

                // Anthropic installed, a tool rule added by hand, and the fixture installed,
                // disabled and removed.
                #expect(try withRavineStrs(["anthropic", anthropic.digest]) { s in
                    try c.mutate { ravine_extensions_install($0, main, s[0], s[1], $1) }
                }.taken)
                batches += try c.follow { $0.contains { if case .extensionRow(let r) = $0.event { r.id == "anthropic" } else { false } } }
                #expect(try withRavineStrs(["no-code-execution", "api.anthropic.com", "code_execution_", "No running code at Anthropic"]) { s in
                    try c.mutate { ravine_network_add_tool_rule($0, main, s[0], RuleAction.deny.rawCode, s[1], ToolMatch.versionedPrefix("").rawCode, s[2], s[3], $1) }
                }.taken)
                batches += try c.follow { $0.contains { if case .ruleAdded(let r) = $0.event { r.rule.id == "no-code-execution" } else { false } } }
                #expect(try withRavineStrs(["fixture", fixtureDigest]) { s in
                    try c.mutate { ravine_extensions_install($0, main, s[0], s[1], $1) }
                }.taken)
                batches += try c.follow { $0.contains { if case .extensionRow(let r) = $0.event { r.id == "fixture" } else { false } } }
                #expect(try withRavineStr("fixture") { id in try c.mutate { ravine_extensions_disable($0, main, id, $1) } }.taken)
                batches += try c.follow { $0.contains { if case .extensionRow(let r) = $0.event { r.id == "fixture" && !r.enabled } else { false } } }
                answers.keep("snapshot_extensions.json", try c.read { ravine_engine_snapshot($0, $1) })
                #expect(try withRavineStr("fixture") { id in try c.mutate { ravine_extensions_remove($0, id, $1) } }.taken)
                batches += try c.follow { $0.contains { if case .extensionRowRemoved = $0.event { true } else { false } } }

                // The events of extensions and of rules, in the order they came.
                var kept: [Any] = []
                for batch in batches {
                    let object = try JSONSerialization.jsonObject(with: batch) as? [String: Any]
                    for event in object?["events"] as? [[String: Any]] ?? [] {
                        let kind = (event["event"] as? [String: Any])?["kind"] as? String ?? ""
                        if ["extension_row", "extension_row_removed", "rule_added"].contains(kind) { kept.append(event) }
                    }
                }
                answers.keep("extension_events.json", try JSONSerialization.data(
                    withJSONObject: ["v": RavineJSON.version, "events": kept], options: [.sortedKeys]))

                // Two model calls to Anthropic in main's record, as the boundary writes them.
                let lines: [(kind: String, payload: String)] = [
                    ("model_call", #"{"id":1,"request":1,"side":"request","format":"anthropic-messages","fact":"model_asked=claude-fable-5-2"}"#),
                    ("model_call", #"{"id":1,"request":1,"side":"request","format":"anthropic-messages","fact":"tool_declared index=0 runs=provider kind=web_search_20250305 name=web_search"}"#),
                    ("model_call", #"{"id":1,"request":1,"side":"reply","format":"anthropic-messages","fact":"model_answered=claude-fable-5-2-20261101"}"#),
                    ("model_call", #"{"id":1,"request":1,"side":"reply","format":"anthropic-messages","fact":"tokens.input=1200"}"#),
                    ("model_call", #"{"id":1,"request":1,"side":"reply","format":"anthropic-messages","fact":"tokens.output=340"}"#),
                    ("tool_call", #"{"id":1,"request":1,"side":"reply","format":"anthropic-messages","fact":"tool_call index=0 runs=provider kind=server_tool_use id=srvtoolu_01 name=web_search"}"#),
                    ("model_call", #"{"id":1,"request":1,"side":"reply","format":"anthropic-messages","fact":"stop=end_turn"}"#),
                    ("model_call", #"{"id":1,"request":2,"side":"reply","format":"anthropic-messages","fact":"model_answered=claude-sonnet-5-5"}"#),
                    ("model_call", #"{"id":1,"request":2,"side":"reply","format":"anthropic-messages","fact":"tokens.input=100"}"#),
                    ("model_call", #"{"id":1,"request":2,"side":"reply","format":"anthropic-messages","fact":"tokens.output=20"}"#),
                    ("model_call", #"{"id":1,"request":2,"side":"reply","format":"anthropic-messages","fact":"stop=tool_use"}"#),
                ]
                for line in lines {
                    #expect(try engine.command("record \(main) fact \(line.kind) \(line.payload)") == "ok", "\(line.kind)")
                }
                answers.keep("panels_list.json", try c.read { ravine_panels_list($0, 0, $1) })
                answers.keep("panels_show.json", try c.read { h, out in
                    withRavineStrs(["anthropic", "anthropic-traffic"]) { s in ravine_panels_show(h, main, s[0], s[1], out) }
                })

                // Through the client, as the app reads them.
                let list = try client.extensionsList()
                #expect(list.store.loaded && list.extensions.contains { $0.id == "anthropic" && $0.origin == .shipped })
                #expect(try client.extensionsImport(manifest: Data(bad.utf8))
                    == .refused(ExtensionImportRefusal(code: .manifestRefused, reason: "badHost", field: "presets.hosts[1]")))
                let shown = try client.panelsShow(computer: main, extension: "anthropic", panel: "anthropic-traffic")
                #expect(shown.where == .traffic && shown.rows == .calls && shown.counted == 2 && shown.skipped == 0)
                guard case .summary(let totals) = try #require(shown.widgets.first) else {
                    Issue.record("the first widget is not a summary")
                    return
                }
                #expect(totals.items.map(\.value) == [.int(2), .int(1300), .int(0), .int(0), .int(360)])
                let traffic = try client.panelsList(where: .traffic)
                #expect(traffic.panels.contains { $0.extension == "anthropic" && $0.panel == "anthropic-traffic" })
                #expect(traffic.panels.allSatisfy { $0.where == .traffic && $0.refused == nil })
                let p = try client.snapshot()
                #expect(p.rules(of: main).contains { $0.id == "no-code-execution" && $0.tool == .versionedPrefix("code_execution_") && $0.extension.isEmpty })
                #expect(p.rules(of: main).contains { $0.extension == "anthropic" && $0.tool != .none })
                #expect(p.extensions(of: main).map(\.id) == ["anthropic"])

                // A tool rule added as a rule goes as one; one that names a path is not sent.
                let tool = Rule(id: "hold-fetch-exact", action: .hold, host: "api.anthropic.com", tool: .equals("web_fetch_20250910"))
                #expect(try client.networkAddRule(computer: main, rule: tool).op != nil)
                #expect(throws: RavineError.self) {
                    try client.networkAddRule(computer: main, rule: Rule(
                        id: "with-path", action: .deny, host: "api.anthropic.com", path: "/v1", tool: .any))
                }
                _ = try c.follow { $0.contains { if case .ruleAdded(let r) = $0.event { r.rule == tool } else { false } } }
            }
            try WireFixture.settle(answers)
        }

        /// `ravine-e2e-engine`, whose mock driver completes every import with a fixed summary: a
        /// computer set up with a copy-in, then one import more, each told by its
        /// `files_imported` event; the setup's copy-in runs as a setup, a start and an import,
        /// each the follow-up of the one before.
        @MainActor @Test func importAnswersHaveTheFieldsOfTheFixtures() throws {
            var answers = TakenAnswers()
            try withBareEngine(.mock) { _, client in
                let c = RawCalls(client: client)
                _ = try c.read { ravine_engine_snapshot($0, $1) }
                func imported(_ n: Int) -> ([EventRecord]) -> Bool {
                    { $0.filter { if case .filesImported = $0.event { true } else { false } }.count >= n }
                }
                let copyIn = ImportSpec(source: "/Users/fixture/code/shop-api", dest: "shop-api", includeEnv: true)
                let setUp = try withRavineStr("main") { name in
                    try withImportSpec(copyIn) { spec in
                        try c.mutate { ravine_computers_setup_with_copy_in($0, name, NetworkMode.limited.rawCode, spec, $1) }
                    }
                }
                #expect(setUp.taken)
                var batches = try c.follow(until: imported(1))
                let snapshot = try RavineJSON.decode(RavineProjection.self, from: try c.read { ravine_engine_snapshot($0, $1) })
                let main = try #require(snapshot.computers.first { $0.name == "main" })
                #expect(main.state == .running)

                // Through the client, as the app sends it.
                let spec = ImportSpec(source: "/Users/fixture/notes/review.md", dest: "notes/review.md", httpsRemotes: true)
                let accepted = try client.computersImport(computer: main.id, spec: spec)
                #expect(accepted.op != nil)
                batches += try c.follow(until: imported(1))
                // A destination the engine refuses is refused before anything runs.
                #expect(throws: RavineError.self) {
                    try client.computersImport(computer: main.id, spec: ImportSpec(source: "/tmp/x", dest: "../x"))
                }

                var events: [EventRecord] = []
                var kept: [Any] = []
                for batch in batches {
                    events += try FollowResult.decodeEvents(batch)
                    let object = try JSONSerialization.jsonObject(with: batch) as? [String: Any]
                    for event in object?["events"] as? [[String: Any]] ?? [] {
                        let inner = event["event"] as? [String: Any]
                        let kind = inner?["kind"] as? String ?? ""
                        let opKind = (inner?["data"] as? [String: Any])?["kind"] as? String
                        if kind == "files_imported" || (kind == "operation_started" && opKind == "import_files") { kept.append(event) }
                    }
                }
                answers.keep("import_events.json", try JSONSerialization.data(
                    withJSONObject: ["v": RavineJSON.version, "events": kept], options: [.sortedKeys]))

                // The copy-in's steps, in order, and each import's end just before its operation's.
                let started = events.compactMap { if case .operationStarted(let s) = $0.event { s.kind } else { nil } }
                #expect(started == [.setup, .start, .importFiles, .importFiles])
                let ends = events.compactMap { if case .filesImported(let e) = $0.event { e } else { nil } }
                #expect(ends.map(\.spec) == [copyIn, spec])
                #expect(ends.allSatisfy { $0.outcome == .done && $0.computer == main.id && $0.summary?.files == 42 })
                for end in ends {
                    let at = try #require(events.firstIndex { if case .filesImported(let e) = $0.event { e == end } else { false } })
                    guard case .operationFinished(let op, .done, main.id) = events[at + 1].event else {
                        Issue.record("files_imported is not just before its operation's end")
                        continue
                    }
                    #expect(op == end.op)
                }
            }
            try WireFixture.settle(answers)
        }

        /// `ravine-e2e-engine`, whose mock driver completes every effect: a computer's record as
        /// its sources write it, read back through the client and shown as what Ravine knows.
        @MainActor @Test func liveRecordLinesDecodeAndAreShownAsWhatRavineKnows() throws {
            var answers = TakenAnswers()
            try withBareEngine(.mock) { engine, client in
                let c = RawCalls(client: client)
                // A follow hands out events only after a snapshot: before one it says to read one.
                _ = try c.read { ravine_engine_snapshot($0, $1) }
                let setUp = try withRavineStr("main") { name in
                    try c.mutate { ravine_computers_setup($0, name, NetworkMode.limited.rawCode, $1) }
                }
                #expect(setUp.taken)
                _ = try c.follow { $0.contains { if case .operationFinished = $0.event { true } else { false } } }
                let snapshot = try RavineJSON.decode(RavineProjection.self, from: try c.read { ravine_engine_snapshot($0, $1) })
                let main = try #require(snapshot.computers.first { $0.name == "main" }?.id)

                let boundary = RecordSource.outside("boundary"), diskTap = RecordSource.outside("disk_tap")
                let recorder = RecordSource.outside("recorder"), probe = RecordSource.inside("probe")
                let lines: [(is: String, kind: String, payload: String, shown: EpistemicKind, source: RecordSource)] = [
                    ("fact", "model_call", #"{"request":1,"side":"request","host":"api.anthropic.com","fact":"model_asked=\"claude-sonnet-4\""}"#, .fact, boundary),
                    ("fact", "tool_call", #"{"request":1,"side":"reply","fact":"tool_call index=0 runs=client name=\"bash\""}"#, .fact, boundary),
                    ("fact", "host_reached", #"{"id":7,"host":"api.anthropic.com","way":"closed","bytes_out":400,"bytes_in":900}"#, .fact, boundary),
                    ("fact", "file_change", #"{"path":"/work/a.txt","op":"write"}"#, .fact, diskTap),
                    ("fact", "disk_gap", #"{"reason":"ring_full","block":0,"commit":0,"ino":0}"#, .gap, diskTap),
                    ("fact", "silence", #"{"detail":"no_probe"}"#, .gap, recorder),
                    ("fact", "gap", #"{"dropped":2}"#, .gap, recorder),
                    ("report", "model_call", #"{"model":"report-says-model","tokens_in":1}"#, .report, probe),
                    ("report", "disk_gap", #"{"reason":"spoofed"}"#, .report, probe),
                    ("report", "agent_summary", #"{"text":"I fixed the tests."}"#, .report, probe),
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
                // Each named kind is read as its own, from the source that writes it in a real
                // computer's record.
                #expect(fromSources.map(\.source) == lines.map(\.source))
                #expect(fromSources[4].kind == .diskGap && fromSources[5].kind == .silence)
                // The engine's own lines are facts.
                for line in read where !fromSources.contains(line) {
                    #expect(EpistemicClassifier.classify(recordLine: line) == .fact, "\(line.kind)")
                }
            }
            try WireFixture.settle(answers)
        }
    }
}
