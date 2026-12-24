import Foundation
import Testing

@testable import RavineClient

/// The files of `Fixtures/` are the answers of the engines as built, taken through
/// `libravine_client` with protocol v6 by `RavineE2ETests/WireFixtureTests.swift`, which fails when
/// the engine's answers no longer have their fields, or the types of their values, and says how to
/// take them again. Those of extensions and panels (`extension*`, `panels_*`,
/// `snapshot_extensions.json`) are answers of `ravine-e2e-engine`, read in
/// `ExtensionWireTests.swift`; the rest but one are those of `ravine-engine` (history
/// `d53d508bd0f55bbb3d64c8b871038ef2`), whose driver fails every effect a helper carries out on a
/// Mac with no helper. `record_query_outside.jsonl` is a computer's record of `ravine-e2e-engine`,
/// whose mock driver completes every effect, less the engine's own lines: no boundary, disk tap or
/// probe ran there. The test harness wrote each of its lines through the real recorder, naming the
/// source that writes its kind in a real computer's record (`engine/test/e2e_engine.zig`,
/// `factSource`). Forms neither engine gives there are written below in the form
/// `engine/src/io/json.zig` and `engine/src/recorder/recorder.zig` write.
func fixture(_ name: String) throws -> Data {
    let base = (name as NSString).deletingPathExtension
    let ext = (name as NSString).pathExtension
    guard let url = Bundle.module.url(forResource: base, withExtension: ext, subdirectory: "Fixtures") else {
        throw RavineError.decodingFailed("no fixture \(name)")
    }
    return try Data(contentsOf: url)
}

func json(_ text: String) -> Data { Data(text.utf8) }

@Suite struct ProjectionTests {
    /// Stop is offered of a computer that runs, is paused, or that the engine lost sight of: a
    /// stop is how one not observed comes back to a state the engine knows.
    @Test func stopIsOfferedOfAComputerNotObserved() {
        #expect(ComputerState.notObserved.canStop)
        let offered = Set(ComputerState.allCases.filter(\.canStop))
        #expect(offered == [.running, .paused, .notObserved])
    }

    @Test func aRealSnapshotDecodes() throws {
        let p = try RavineJSON.decode(RavineProjection.self, from: fixture("snapshot_after.json"))
        #expect(p.history == "d53d508bd0f55bbb3d64c8b871038ef2")
        #expect(p.seq == 10)
        #expect(p.secrets == [SecretRow(id: 1, name: "github", hosts: ["api.github.com"])])
        #expect(p.computers.isEmpty && p.attachments.isEmpty && p.links.isEmpty && p.ports.isEmpty && p.operations.isEmpty)
        #expect(p.historyId == HistoryId(hi: 0xd53d_508b_d0f5_5bbb, lo: 0x3d64_c8b8_7103_8ef2))
        let empty = try RavineJSON.decode(RavineProjection.self, from: fixture("snapshot_empty.json"))
        #expect(empty.seq == 1)
    }

    @Test func everyRowOfAFullStateDecodes() throws {
        let p = try RavineJSON.decode(RavineProjection.self, from: json("""
        {"v":10,"history":"0000000000000000000000000000abcd","seq":40,
         "computers":[{"id":1,"name":"main","state":"running","network_mode":"limited",
           "last_checkpoint":3,"parent_computer":null,"parent_checkpoint":null,"op":7,"hosts":["api.github.com","pypi.org"],"read_hosts":["api.github.com"],"ask_unlisted":true,"ask_revision":3,"services":[{"port":11434,"name":"ollama","grant":5},{"port":1234,"name":"lm-studio","grant":8}]},
          {"id":2,"name":"try","state":"setting_up","network_mode":"closed",
           "last_checkpoint":null,"parent_computer":1,"parent_checkpoint":3,"op":null,"hosts":[],"read_hosts":[],"ask_unlisted":false,"ask_revision":0,"services":[]}],
         "secrets":[{"id":4,"name":"github","hosts":["api.github.com"]}],
         "attachments":[{"secret":4,"computer":1,"env_var":"GITHUB_TOKEN"}],
         "links":[{"id":5,"computer":1,"url":"https://github.com/login","callback_port":50946,"requested_awake_ns":1200}],
         "ports":[{"id":6,"computer":1,"guest_port":3000,"host_port":49152,"kind":"forward","state":"open","granted_by":"pre_grant"}],
         "listeners":[{"computer":1,"port":3000,"loopback_only":true,"passed":false}],
         "port_grants":[{"computer":1,"first":3000,"last":3010}],
         "operations":[{"id":7,"computer":1,"kind":"create_checkpoint"},{"id":8,"computer":null,"kind":"delete_secret"},{"id":9,"computer":1,"kind":"answer_ask"}],
         "rules":[{"computer":1,"rule":{"id":"no-deletes","action":"deny","host":"api.github.com","method":"DELETE","path":"/repos","reason":"No deleting repositories","tool":{"kind":"none"},"extension":"","service":0,"field":null}},
           {"computer":1,"rule":{"id":"hold-anthropic-web-fetch","action":"hold","host":"api.anthropic.com","method":"","path":"","reason":"Fetch?","tool":{"kind":"versioned_prefix","data":"web_fetch_"},"extension":"anthropic","service":0,"field":null}},
           {"computer":1,"rule":{"id":"service-11434-7be40d11","action":"allow","host":"","method":"POST","path":"/api/chat","reason":"","tool":{"kind":"none"},"extension":"","service":11434,"field":{"key":"model","op":"prefix","values":["llama3:"]}}}],
         "ask_lines":[{"computer":1,"fingerprint":"abababababababababababababababababababababababababababababababab","line":2,"host":"example.com","port":0,"method":"POST","path":"/upload",
           "body_sha256":"cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd","rule_version":4,"status":"held","answer":null,"copies":3,"revision":3,
           "rule":"hold-anthropic-web-fetch","tool":"web_fetch_20250910","service":0},
          {"computer":1,"fingerprint":"babababababababababababababababababababababababababababababababa","line":3,"host":"","port":0,"method":"POST","path":"/api/chat",
           "body_sha256":null,"rule_version":5,"status":"held","answer":null,"copies":1,"revision":4,"rule":"service-11434-e19b6d02","tool":"","service":11434}],
         "extensions":[{"computer":1,"id":"anthropic","digest":"efefefefefefefefefefefefefefefefefefefefefefefefefefefefefefefef","enabled":true}]}
        """))
        #expect(p.computers[0].askUnlisted && p.computers[0].askRevision == 3)
        #expect(!p.computers[1].askUnlisted && p.computers[1].askRevision == 0)
        #expect(p.operations[2].kind == .answerAsk)
        #expect(p.rules(of: 1) == [
            Rule(id: "no-deletes", action: .deny, host: "api.github.com", method: "DELETE", path: "/repos", reason: "No deleting repositories"),
            Rule(id: "hold-anthropic-web-fetch", action: .hold, host: "api.anthropic.com", reason: "Fetch?", tool: .versionedPrefix("web_fetch_"), extension: "anthropic"),
            Rule(
                id: "service-11434-7be40d11", action: .allow, host: "", method: "POST", path: "/api/chat", service: 11434,
                field: FieldMatch(key: "model", op: .prefix, values: ["llama3:"])),
        ])
        #expect(p.rules(of: 1).map(\.isToolRule) == [false, true, false])
        #expect(p.rules(of: 1).map(\.isServiceRule) == [false, false, true])
        #expect(p.rules(of: 1).map(\.isAllCalls) == [false, false, false])
        #expect(p.rules(of: 2).isEmpty)
        #expect(p.extensions(of: 1) == [ExtensionRow(computer: 1, id: "anthropic", digest: String(repeating: "ef", count: 32), enabled: true)])
        #expect(p.extensions(of: 2).isEmpty)
        // The ports of the Mac a computer is granted, with the label and the grant's id.
        #expect(p.computers[0].services == [ServiceGrant(port: 11434, name: "ollama", grant: 5), ServiceGrant(port: 1234, name: "lm-studio", grant: 8)])
        #expect(p.computers[0].services[0].address == "127.0.0.1:11434" && p.computers[1].services.isEmpty)
        // A held call to a service names its port and no host.
        let call = try #require(p.askLines(of: 1).last)
        #expect(call.isServiceCall && call.service == 11434 && call.host.isEmpty && call.port == 0 && call.rule == "service-11434-e19b6d02")
        let line = try #require(p.askLines(of: 1).first)
        #expect(!line.isServiceCall && line.service == 0)
        #expect(line.fingerprint == "abababababababababababababababababababababababababababababababab" && line.line == 2 && line.copies == 3 && line.status == .held && line.answer == nil)
        #expect(line.rule == "hold-anthropic-web-fetch" && line.tool == "web_fetch_20250910")
        #expect(line.bodySha256 == "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd" && line.ruleVersion == 4 && line.revision == 3 && line.awaitsAnswer)
        #expect(p.computers[0].networkMode == .limited)
        #expect(p.computers[0].op == 7)
        #expect(p.computers[0].readHosts == ["api.github.com"] && p.computers[1].readHosts.isEmpty)
        #expect(p.computers[0].parentComputer == nil && p.computers[0].parentCheckpoint == nil)
        #expect(p.computers[1].state == .settingUp && p.computers[1].parentComputer == 1 && p.computers[1].parentCheckpoint == 3)
        #expect(p.attachments == [AttachmentRow(secret: 4, computer: 1, envVar: "GITHUB_TOKEN")])
        #expect(p.links[0].callbackPort == 50946)
        #expect(p.ports[0] == PortRow(id: 6, computer: 1, guestPort: 3000, hostPort: 49152, kind: .forward, state: .open, grantedBy: .preGrant))
        #expect(p.ports[0].address == "http://3000.c1.localhost:49152")
        #expect(p.listeners(of: 1) == [ListenerRow(computer: 1, port: 3000, loopbackOnly: true, passed: false)])
        #expect(p.portGrants(of: 1) == [PortRange(computer: 1, first: 3000, last: 3010)])
        #expect(p.operations[1] == OperationRow(id: 8, computer: nil, kind: .deleteSecret))
    }

    @Test func largeIdsKeepEveryBit() throws {
        let p = try RavineJSON.decode(OperationRow.self, from: json(#"{"v":10,"id":18446744073709551615,"computer":9007199254740993,"kind":"fork"}"#))
        #expect(p.id == UInt64.max)
        #expect(p.computer == 9_007_199_254_740_993)
    }
}

@Suite struct HistoryIdTests {
    @Test func hiAndLoWriteAsTheProjectionsHistory() {
        #expect(HistoryId.hex(hi: 0x53fb_ea09_739b_7b59, lo: 0x7503_424f_062f_8fc0) == "53fbea09739b7b597503424f062f8fc0")
        #expect(HistoryId(hi: 0, lo: 0xabc).hex == "00000000000000000000000000000abc")
        #expect(HistoryId(hi: 1, lo: 0).hex == "00000000000000010000000000000000")
        #expect(HistoryId(hi: .max, lo: .max).hex == String(repeating: "f", count: 32))
    }

    @Test func randomHistoriesRoundTrip() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<1000 {
            let id = HistoryId(hi: rng.next(), lo: rng.next())
            #expect(id.hex.count == 32)
            #expect(HistoryId(hex: id.hex) == id)
        }
    }

    @Test func onlyThirtyTwoLowercaseHexDigitsRead() {
        #expect(HistoryId(hex: "53FBEA09739B7B597503424F062F8FC0") == nil)
        #expect(HistoryId(hex: "53fbea09739b7b597503424f062f8fc") == nil)
        #expect(HistoryId(hex: "53fbea09739b7b597503424f062f8fc00") == nil)
        #expect(HistoryId(hex: "+3fbea09739b7b597503424f062f8fc0") == nil)
        #expect(HistoryId(hex: "") == nil)
    }
}

@Suite struct EventTests {
    @Test func realEventsDecode() throws {
        var all: [EventRecord] = []
        for i in 1...6 {
            all += try FollowResult.decodeEvents(fixture("follow_events_\(i).json"))
        }
        #expect(all.map(\.seq) == Array(2...13))
        #expect(all[0] == EventRecord(seq: 2, endsInput: false, event: .computerAdded(.init(
            computer: 1, name: "main", state: .settingUp, networkMode: .open, parentComputer: nil, parentCheckpoint: nil, op: nil))))
        #expect(all[1].event == .operationStarted(.init(op: 1, computer: 1, kind: .setup, holdsComputer: true)))
        #expect(all[2].event == .computerDropped(computer: 1))
        #expect(all[3].event == .operationFinished(op: 1, outcome: .failed(.driverFailed), computer: 1))
        #expect(all[4].event == .callRefused(Self.refused(1, 2, "unknown_computer")))
        if case .callRefused(let r) = all[4].event {
            #expect(r.session == 1 && r.number == 2 && r.code == .unknownComputer)
        }
        #expect(all[7].event == .secretAdded(secret: 1, name: "github"))
        #expect(all[8].event == .secretHost(secret: 1, host: "api.github.com"))
        #expect(all[9].event == .operationStarted(.init(op: 2, computer: nil, kind: .deleteSecret, holdsComputer: false)))
        #expect(all[10].event == .secretDeleted(secret: 1))
        #expect(all[11].event == .operationFinished(op: 2, outcome: .done, computer: nil))
        #expect(all.filter(\.endsInput).map(\.seq) == [3, 5, 6, 7, 8, 10, 11, 13])
    }

    /// One of each of the cases, in the engine's form.
    static let everyEvent: [(String, RavineEvent)] = [
        (#"{"kind":"session_registered","data":{"session":3}}"#, .sessionRegistered(session: 3)),
        (#"{"kind":"session_evicted","data":{"session":3}}"#, .sessionEvicted(session: 3)),
        (#"{"kind":"call_refused","data":{"session":3,"number":9,"code":"port_busy"}}"#, .callRefused(refused(3, 9, "port_busy"))),
        (#"{"kind":"computer_added","data":{"computer":2,"name":"try","state":"setting_up","network_mode":"closed","parent_computer":1,"parent_checkpoint":4,"op":8}}"#,
         .computerAdded(.init(computer: 2, name: "try", state: .settingUp, networkMode: .closed, parentComputer: 1, parentCheckpoint: 4, op: 8))),
        (#"{"kind":"computer_state","data":{"computer":2,"state":"paused","pause_cause":"disk_full"}}"#,
         .computerState(computer: 2, state: .paused, pauseCause: .diskFull)),
        (#"{"kind":"computer_dropped","data":{"computer":2}}"#, .computerDropped(computer: 2)),
        (#"{"kind":"computer_checkpoint","data":{"computer":2,"checkpoint":5,"parent":null,"taken":true,"label":"before tests"}}"#,
         .computerCheckpoint(.init(computer: 2, checkpoint: 5, parent: nil, taken: true, label: "before tests"))),
        (#"{"kind":"network_mode","data":{"computer":2,"mode":"limited"}}"#, .networkMode(computer: 2, mode: .limited)),
        (#"{"kind":"host_allowed","data":{"computer":2,"host":"pypi.org"}}"#, .hostAllowed(computer: 2, host: "pypi.org")),
        (#"{"kind":"host_revoked","data":{"computer":2,"host":"pypi.org"}}"#, .hostRevoked(computer: 2, host: "pypi.org")),
        (#"{"kind":"host_read","data":{"computer":2,"host":"pypi.org"}}"#, .hostRead(computer: 2, host: "pypi.org")),
        (#"{"kind":"host_unread","data":{"computer":2,"host":"pypi.org"}}"#, .hostUnread(computer: 2, host: "pypi.org")),
        (#"{"kind":"secret_added","data":{"secret":1,"name":"github"}}"#, .secretAdded(secret: 1, name: "github")),
        (#"{"kind":"secret_host","data":{"secret":1,"host":"api.github.com"}}"#, .secretHost(secret: 1, host: "api.github.com")),
        (#"{"kind":"secret_attached","data":{"secret":1,"computer":2,"env_var":"GITHUB_TOKEN"}}"#, .secretAttached(AttachmentRow(secret: 1, computer: 2, envVar: "GITHUB_TOKEN"))),
        (#"{"kind":"secret_detached","data":{"secret":1,"computer":2}}"#, .secretDetached(secret: 1, computer: 2)),
        (#"{"kind":"secret_deleted","data":{"secret":1}}"#, .secretDeleted(secret: 1)),
        (#"{"kind":"link_requested","data":{"id":6,"computer":2,"url":"https://github.com/login/device","callback_port":null,"requested_awake_ns":42}}"#,
         .linkRequested(LinkRow(id: 6, computer: 2, url: "https://github.com/login/device", callbackPort: nil, requestedAwakeNs: 42))),
        (#"{"kind":"link_resolved","data":{"link":6,"outcome":"expired","computer":2}}"#, .linkResolved(link: 6, outcome: .expired, computer: 2)),
        (#"{"kind":"port_opening","data":{"id":7,"computer":2,"guest_port":8080,"host_port":0,"kind":"oneshot_callback","state":"opening","granted_by":"link"}}"#,
         .portOpening(PortRow(id: 7, computer: 2, guestPort: 8080, hostPort: 0, kind: .oneshotCallback, state: .opening, grantedBy: .link))),
        (#"{"kind":"port_state","data":{"port":7,"state":"closing","computer":2}}"#, .portState(port: 7, state: .closing, computer: 2)),
        (#"{"kind":"port_closed","data":{"port":7,"computer":2}}"#, .portClosed(port: 7, computer: 2)),
        (#"{"kind":"operation_started","data":{"op":8,"computer":2,"kind":"restore_checkpoint","holds_computer":true}}"#,
         .operationStarted(.init(op: 8, computer: 2, kind: .restoreCheckpoint, holdsComputer: true))),
        (#"{"kind":"operation_finished","data":{"op":8,"outcome":{"kind":"failed","data":"disk_too_small"},"computer":2}}"#,
         .operationFinished(op: 8, outcome: .failed(.diskTooSmall), computer: 2)),
        (#"{"kind":"computer_epochs","data":{"computer":2,"helper_gen":3,"policy_epoch":5,"acked_epoch":4}}"#,
         .computerEpochs(computer: 2, helperGen: 3, policyEpoch: 5, ackedEpoch: 4)),
        (#"{"kind":"rule_added","data":{"computer":2,"rule":{"id":"ask-4","action":"allow","host":"pypi.org","method":"","path":"","reason":"","tool":{"kind":"none"},"extension":"","service":0,"field":null}}}"#,
         .ruleAdded(RuleRow(computer: 2, rule: Rule(id: "ask-4", action: .allow, host: "pypi.org")))),
        (#"{"kind":"rule_removed","data":{"computer":2,"id":"ask-4"}}"#, .ruleRemoved(computer: 2, id: "ask-4")),
        (#"{"kind":"ask_unlisted","data":{"computer":2,"on":true}}"#, .askUnlisted(computer: 2, on: true)),
        (#"{"kind":"ask_line","data":{"computer":2,"fingerprint":"efefefefefefefefefefefefefefefefefefefefefefefefefefefefefefefef","line":4,"host":"pypi.org","port":443,"method":"","path":"","body_sha256":null,"rule_version":1,"status":"answered","answer":"allow_and_add","copies":1,"revision":6,"rule":"","tool":"","service":0}}"#,
         .askLine(AskLineRow(computer: 2, fingerprint: "efefefefefefefefefefefefefefefefefefefefefefefefefefefefefefefef", line: 4, host: "pypi.org", port: 443, method: "", path: "", bodySha256: nil,
                             ruleVersion: 1, status: .answered, answer: .allowAndAdd, copies: 1, revision: 6, rule: "", tool: "", service: 0))),
        (#"{"kind":"ask_line_closed","data":{"computer":2,"fingerprint":"efefefefefefefefefefefefefefefefefefefefefefefefefefefefefefefef","line":4,"revision":7}}"#,
         .askLineClosed(AskLineRef(computer: 2, fingerprint: "efefefefefefefefefefefefefefefefefefefefefefefefefefefefefefefef", line: 4, revision: 7))),
        (#"{"kind":"extension_row","data":{"computer":2,"id":"anthropic","digest":"0101010101010101010101010101010101010101010101010101010101010101","enabled":false}}"#,
         .extensionRow(ExtensionRow(computer: 2, id: "anthropic", digest: String(repeating: "01", count: 32), enabled: false))),
        (#"{"kind":"extension_row_removed","data":{"computer":2,"id":"fixture"}}"#, .extensionRowRemoved(computer: 2, id: "fixture")),
        (#"{"kind":"files_imported","data":{"computer":2,"op":9,"spec":{"source":"/Users/ana/code/shop-api","dest":"shop-api","include_ignored":false,"include_env":true,"https_remotes":false},"outcome":{"kind":"failed","data":"destination_exists"},"summary":null}}"#,
         .filesImported(FilesImported(
            computer: 2, op: 9, spec: ImportSpec(source: "/Users/ana/code/shop-api", dest: "shop-api", includeEnv: true),
            outcome: .failed(.destinationExists), summary: nil))),
        (#"{"kind":"service_granted","data":{"computer":2,"grant":{"port":11434,"name":"ollama","grant":7}}}"#,
         .serviceGranted(computer: 2, grant: ServiceGrant(port: 11434, name: "ollama", grant: 7))),
        (#"{"kind":"service_revoked","data":{"computer":2,"port":11434}}"#, .serviceRevoked(computer: 2, port: 11434)),
        (#"{"kind":"listeners_changed","data":{"computer":2,"rows":[{"port":3000,"loopback_only":false,"passed":false},{"port":5173,"loopback_only":true,"passed":true}]}}"#,
         .listenersChanged(computer: 2, rows: [
            ListenerRow(computer: 2, port: 3000, loopbackOnly: false, passed: false),
            ListenerRow(computer: 2, port: 5173, loopbackOnly: true, passed: true),
         ])),
        (#"{"kind":"port_granted","data":{"computer":2,"first":5170,"last":5180}}"#, .portGranted(PortRange(computer: 2, first: 5170, last: 5180))),
        (#"{"kind":"port_revoked","data":{"computer":2,"first":3000,"last":3000}}"#, .portRevoked(PortRange(computer: 2, first: 3000, last: 3000))),
    ]

    static func refused(_ session: UInt64, _ number: UInt64, _ code: String) -> RavineEvent.CallRefused {
        // Made through the decoder, the type's only way in.
        let d = json(#"{"session":\#(session),"number":\#(number),"code":"\#(code)"}"#)
        guard let r = try? RavineJSON.decoder().decode(RavineEvent.CallRefused.self, from: d) else {
            preconditionFailure("the test's own JSON")
        }
        return r
    }

    /// The preview proxy's row, and a computer whose listeners were cleared.
    @Test func aPreviewRowAndClearedListenersDecode() throws {
        let cases: [(String, RavineEvent)] = [
            (#"{"kind":"port_opening","data":{"id":9,"computer":2,"guest_port":0,"host_port":49200,"kind":"preview","state":"opening","granted_by":"you"}}"#,
             .portOpening(PortRow(id: 9, computer: 2, guestPort: 0, hostPort: 49200, kind: .preview, state: .opening, grantedBy: .you))),
            (#"{"kind":"listeners_changed","data":{"computer":2,"rows":[]}}"#, .listenersChanged(computer: 2, rows: [])),
        ]
        for (text, expected) in cases {
            #expect(try RavineJSON.decoder().decode(RavineEvent.self, from: json(text)) == expected, "\(text)")
        }
    }

    /// A computer says why it is paused in its row, its summary and its event. One that says nothing,
    /// as an older record does, is paused for no cause the app knows.
    @Test func whyAComputerIsPausedDecodesAndMayBeLeftOut() throws {
        func event(_ data: String) throws -> RavineEvent {
            try RavineJSON.decoder().decode(RavineEvent.self, from: json(#"{"kind":"computer_state","data":{\#(data)}}"#))
        }
        #expect(try event(#""computer":2,"state":"restoring""#) == .computerState(computer: 2, state: .restoring))
        #expect(try event(#""computer":2,"state":"running","pause_cause":null"#) == .computerState(computer: 2, state: .running))
        #expect(try event(#""computer":2,"state":"paused","pause_cause":"disk_failed""#)
            == .computerState(computer: 2, state: .paused, pauseCause: .diskFailed))
        let row = #""id":2,"name":"b","state":"paused","network_mode":"closed","last_checkpoint":null,"parent_computer":null,"parent_checkpoint":null,"op":null,"hosts":[],"read_hosts":[],"ask_unlisted":false,"ask_revision":0,"services":[]"#
        for (more, cause) in [("", PauseCause?.none), (#","pause_cause":null"#, nil), (#","pause_cause":"disk_full""#, .diskFull)] {
            #expect(try RavineJSON.decode(ComputerRow.self, from: json(#"{"v":10,\#(row)\#(more)}"#)).pauseCause == cause)
        }
    }

    @Test func everyEventCaseDecodes() throws {
        #expect(Self.everyEvent.count == RavineEventKind.allCases.count)
        #expect(Set(Self.everyEvent.map(\.1.kind)) == Set(RavineEventKind.allCases))
        for (text, expected) in Self.everyEvent {
            let event = try RavineJSON.decoder().decode(RavineEvent.self, from: json(text))
            #expect(event == expected, "\(text)")
        }
    }

    @Test func outcomesDecode() throws {
        let d = RavineJSON.decoder()
        #expect(try d.decode(OperationOutcome.self, from: json(#"{"kind":"done"}"#)) == .done)
        #expect(try d.decode(OperationOutcome.self, from: json(#"{"kind":"failed","data":"driver_failed"}"#)) == .failed(.driverFailed))
        for bad in [#"{"kind":"failed"}"#, #"{"kind":"failed","data":"handle_closed"}"#, #"{"kind":"failed","data":"nope"}"#, #"{"kind":"maybe"}"#, #"{}"#] {
            #expect(throws: DecodingError.self, "\(bad)") { try d.decode(OperationOutcome.self, from: json(bad)) }
        }
    }

    @Test func malformedEventsAreRefusedWithoutACrash() {
        let d = RavineJSON.decoder()
        let bad = [
            #"{"kind":"computer_teleported","data":{"computer":1}}"#,
            #"{"kind":"computer_state","data":{"computer":1,"state":"flying"}}"#,
            #"{"kind":"computer_state","data":{"computer":-1,"state":"running"}}"#,
            #"{"kind":"computer_state"}"#,
            #"{"data":{"computer":1}}"#,
            #"{"kind":"call_refused","data":{"session":1,"number":2,"code":"invalid_handle"}}"#,
            // A link's or a port's event that names no computer.
            #"{"kind":"link_resolved","data":{"link":6,"outcome":"expired"}}"#,
            #"{"kind":"port_state","data":{"port":7,"state":"closing"}}"#,
            #"{"kind":"port_closed","data":{"port":7}}"#,
            // An action, a tool match or a status no protocol 6 engine writes.
            #"{"kind":"rule_added","data":{"computer":2,"rule":{"id":"r","action":"ask","host":"a.b","method":"","path":"","reason":"","tool":{"kind":"none"},"extension":""}}}"#,
            #"{"kind":"rule_added","data":{"computer":2,"rule":{"id":"r","action":"deny","host":"a.b","method":"","path":"","reason":"","tool":{"kind":"regex","data":"web"},"extension":""}}}"#,
            #"{"kind":"rule_added","data":{"computer":2,"rule":{"id":"r","action":"deny","host":"a.b","method":"","path":"","reason":"","tool":{"kind":"equals"},"extension":""}}}"#,
            // A rule of protocol 5, with no tool match and no extension.
            #"{"kind":"rule_added","data":{"computer":2,"rule":{"id":"r","action":"deny","host":"a.b","method":"","path":"","reason":""}}}"#,
            #"{"kind":"ask_line","data":{"computer":2,"fingerprint":"00","line":1,"host":"a.b","port":0,"method":"","path":"","body_sha256":null,"rule_version":1,"status":"waiting","answer":null,"copies":1,"revision":1,"rule":"","tool":""}}"#,
            #"{"kind":"extension_row","data":{"computer":2,"id":"anthropic","enabled":true}}"#,
            #"[1,2]"#, "", "{", "null",
        ]
        for text in bad {
            #expect(throws: (any Error).self, "\(text)") { try d.decode(RavineEvent.self, from: json(text)) }
        }
        #expect(throws: RavineError.self) { try FollowResult.decodeEvents(json(#"{"v":10,"events":[{"seq":1,"event":{"kind":"port_closed","data":{"port":1}}}]}"#)) }
        #expect(throws: RavineError.unsupportedVersion(1)) { try FollowResult.decodeEvents(json(#"{"v":1,"events":[]}"#)) }
    }

    /// A batch of events is never empty, and a result says where the state is only when it
    /// knows.
    @Test func aFollowResultHoldsOnlyWhatTheLibrarySaid() throws {
        #expect(EventBatch([]) == nil)
        let events = try FollowResult.decodeEvents(json(#"{"v":10,"events":[{"seq":4,"ends_input":false,"event":{"kind":"session_registered","data":{"session":1}}},{"seq":5,"ends_input":true,"event":{"kind":"session_evicted","data":{"session":1}}}]}"#))
        let batch = try #require(EventBatch(events))
        #expect(batch.records.last?.seq == 5)
        let at = FollowPosition(history: HistoryId(hi: 1, lo: 2), seq: 5)
        #expect(FollowResult.events(at: at, batch).position == at)
        #expect(FollowResult.resync(at: nil).position == nil)
    }
}

@Suite struct ReadModelTests {
    @Test func realReadsDecode() throws {
        let status = try RavineJSON.decode(EngineStatus.self, from: fixture("engine_status.json"))
        #expect(status == EngineStatus(version: 10, history: "d53d508bd0f55bbb3d64c8b871038ef2", eventSeq: 1, recorderAckedSeq: 1, recorderState: .running, computersCount: 0))
        #expect(try RavineJSON.rows(ComputerSummary.self, from: fixture("computers_list.json")).isEmpty)
        #expect(try RavineJSON.rows(CheckpointRow.self, from: fixture("checkpoints_list.json")).isEmpty)
        #expect(try RavineJSON.rows(LinkRow.self, from: fixture("links_list_pending.json")).isEmpty)
        #expect(try RavineJSON.rows(PortRow.self, from: fixture("ports_list.json")).isEmpty)
        #expect(try RavineJSON.rows(ReceiptSummary.self, from: fixture("receipts_list.json")).isEmpty)
        #expect(try RavineJSON.rows(SecretSummary.self, from: fixture("secrets_list.json"))
            == [SecretSummary(id: 1, name: "github", allowedHosts: ["api.github.com"], attachedComputers: [], valueMissing: false)])
        let head = try RavineJSON.decode(RecordHead.self, from: fixture("record_head.json"))
        #expect(head.seq == 4 && head.hash.count == 64 && head.timeNs == 1_796_930_089_415_336_000)
        #expect(try RavineJSON.decode(RecordVerify.self, from: fixture("record_verify.json")) == RecordVerify(ok: true, checkedLines: 4, firstBadSeq: nil))
    }

    /// `ok` is true exactly when no line is bad, as the engine writes it.
    @Test func aVerifyNamesABadLineExactlyWhenItFails() throws {
        let failed = try RavineJSON.decode(RecordVerify.self, from: json(#"{"v":10,"ok":false,"checked_lines":3,"first_bad_seq":4}"#))
        #expect(!failed.ok && failed.firstBadSeq == 4)
        for text in [
            #"{"v":10,"ok":true,"checked_lines":3,"first_bad_seq":4}"#,
            #"{"v":10,"ok":false,"checked_lines":3,"first_bad_seq":null}"#,
            #"{"v":10,"ok":false,"checked_lines":3}"#,
        ] {
            #expect(throws: RavineError.self, "\(text)") { try RavineJSON.decode(RecordVerify.self, from: json(text)) }
        }
    }

    /// What a preview asks for, as the engine writes it. A key of another form is refused, and
    /// neither the refusal nor the key as it prints holds any of it.
    @Test func aPreviewsKeyIsReadAndNeverPrinted() throws {
        let text = String(repeating: "0123456789abcdef", count: 4)
        func answer(_ body: String) throws -> PreviewKey { try RavineJSON.decode(PreviewKey.self, from: json("{\"v\":10,\(body)}")) }
        let key = try answer(#""kind":"key","data":"\#(text)""#)
        #expect(key == .key(try #require(PreviewKeyText(text))))
        #expect(try answer(#""kind":"none""#) == .none)
        #expect(try answer(#""kind":"forgotten""#) == .forgotten)
        for printed in ["\(key)", String(reflecting: key), "\(Optional(key) as Any)"] { #expect(!printed.contains("0123")) }
        for bad in [String(text.dropLast()), text + "0", text.uppercased(), String(text.dropLast()) + "g", String(text.dropLast()) + "é", ""] {
            do {
                _ = try answer(#""kind":"key","data":"\#(bad)""#)
                Issue.record("read a key of \(bad.utf8.count) bytes")
            } catch {
                #expect(!"\(error)".contains("0123"), "\(error)")
            }
        }
        for body in [#""kind":"key""#, #""kind":"key","data":null"#, #""kind":"other""#, #""data":"\#(text)""#] {
            #expect(throws: RavineError.self, "\(body)") { try answer(body) }
        }
    }

    /// A fork names both the computer and the checkpoint it came from, and a computer set up
    /// from nothing names neither: one without the other is refused.
    @Test func aParentIsBothFieldsOrNeither() throws {
        for (computer, checkpoint) in [("1", "null"), ("null", "4")] {
            let parent = #""parent_computer":\#(computer),"parent_checkpoint":\#(checkpoint)"#
            let row = #"{"v":10,"id":2,"name":"b","state":"stopped","network_mode":"closed","last_checkpoint":null,\#(parent),"op":null,"hosts":[],"read_hosts":[],"ask_unlisted":false,"ask_revision":0,"services":[]}"#
            #expect(throws: RavineError.self, "\(parent)") { try RavineJSON.decode(ComputerRow.self, from: json(row)) }
            let summary = #"{"v":10,"id":2,"name":"b","state":"stopped","network_mode":"closed","ssh_alias":"ravine-b","last_checkpoint":null,\#(parent),"op":null}"#
            #expect(throws: RavineError.self, "\(parent)") { try RavineJSON.decode(ComputerSummary.self, from: json(summary)) }
            let added = #"{"seq":3,"ends_input":true,"event":{"kind":"computer_added","data":{"computer":2,"name":"b","state":"setting_up","network_mode":"open",\#(parent),"op":8}}}"#
            #expect(throws: RavineError.self, "\(parent)") { try FollowResult.decodeEvents(json(#"{"v":10,"events":[\#(added)]}"#)) }
        }
        let missing = #"{"v":10,"id":2,"name":"b","state":"stopped","network_mode":"closed","ssh_alias":"ravine-b","last_checkpoint":null,"parent_computer":1,"op":null}"#
        #expect(throws: RavineError.self) { try RavineJSON.decode(ComputerSummary.self, from: json(missing)) }
    }

    /// The names the app gives to `ssh` are those the engine writes an entry for: `validAlias` here
    /// answers as the engine's own does on every name the engine's test holds it to.
    @Test func anAliasIsWhatTheEngineTakesAsOne() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: repository.appendingPathComponent("engine/src/ssh/names.zig"), encoding: .utf8)
        /// The names between the braces that follow `start`, as Zig reads them.
        func names(after start: String, in text: Substring) throws -> [String] {
            let list = try #require(text.range(of: start).map { text[$0.upperBound...] })
            let end = try #require(list.range(of: "}", range: list.range(of: "\n").map { list.startIndex..<$0.lowerBound })
                ?? list.range(of: "\n    }"))
            return try list[..<end.lowerBound].matches(of: /"((?:[^"\\]|\\.)*)"/).map { match in
                try JSONDecoder().decode(
                    String.self, from: Data("\"\(match.1.replacing("\\x", with: "\\u00").replacing("\\'", with: "'"))\"".utf8))
            }
        }
        let test = try #require(source.range(of: "test \"an alias is").map { source[$0.lowerBound...] })
        let taken = try names(after: "[_][]const u8{", in: test)
        let refused = try names(after: "const bad = [_][]const u8{", in: test)
        #expect(taken.count >= 6 && taken.contains("try-bun"))
        #expect(refused.count >= 30 && refused.contains("localhost") && refused.contains("a\\b") && refused.contains("a\0b"))
        for name in taken { #expect(SshInfo.validAlias(name), "\(name)") }
        for name in refused { #expect(!SshInfo.validAlias(name), "\(name)") }

        let longest = try #require(Int(source.firstMatch(of: /pub const alias_max = (\d+);/)?.1 ?? ""))
        #expect(SshInfo.validAlias(String(repeating: "a", count: longest)))
        #expect(!SshInfo.validAlias(String(repeating: "a", count: longest + 1)))
    }

    @Test func everyOtherReadDecodes() throws {
        let computer = try RavineJSON.decode(ComputerSummary.self, from: json("""
        {"v":10,"id":1,"name":"main","state":"paused","network_mode":"open","ssh_alias":"ravine-main",
         "last_checkpoint":4,"parent_computer":null,"parent_checkpoint":null,"op":null}
        """))
        #expect(computer.sshAlias == "ravine-main" && computer.state == .paused && computer.lastCheckpoint == 4)
        #expect(computer.parentComputer == nil)
        let list = try RavineJSON.rows(ComputerSummary.self, from: json(#"{"v":10,"rows":[{"id":2,"name":"b","state":"stopped","network_mode":"closed","ssh_alias":"ravine-b","last_checkpoint":null,"parent_computer":1,"parent_checkpoint":4,"op":9}]}"#))
        #expect(list.first?.op == 9 && list.first?.parentComputer == 1 && list.first?.parentCheckpoint == 4)

        let ssh = try RavineJSON.decode(SshInfo.self, from: json(#"{"v":10,"ssh_alias":"ravine-main","user":"agent","config_installed":false,"ssh_command":"ssh ravine-main"}"#))
        #expect(ssh == SshInfo(sshAlias: "ravine-main", user: "agent", configInstalled: false, sshCommand: "ssh ravine-main"))

        let hosts = try RavineJSON.decode(HostLists.self, from: json(#"{"v":10,"allowed":["pypi.org"],"read":["pypi.org"],"seen":["pypi.org","evil.example"],"denied":["evil.example"]}"#))
        #expect(hosts.denied == ["evil.example"] && hosts.seen.count == 2)
        #expect(hosts.read == ["pypi.org"])
        #expect(hosts.seenLeftOut == 0 && hosts.deniedLeftOut == 0)
        let cut = try RavineJSON.decode(HostLists.self, from: json(#"{"v":10,"allowed":[],"read":[],"seen":["a.example"],"denied":["b.example"],"seen_left_out":210,"denied_left_out":3,"services":[]}"#))
        #expect(cut.seenLeftOut == 210 && cut.deniedLeftOut == 3)

        let secrets = try RavineJSON.rows(SecretSummary.self, from: json(#"{"v":10,"rows":[{"id":3,"name":"npm","allowed_hosts":["registry.npmjs.org"],"attached_computers":[1,2]}]}"#))
        #expect(secrets.first?.attachedComputers == [1, 2] && secrets.first?.valueMissing == nil)
        let missing = try RavineJSON.rows(SecretSummary.self, from: json(#"{"v":10,"rows":[{"id":3,"name":"npm","allowed_hosts":[],"attached_computers":[],"value_missing":true}]}"#))
        #expect(missing.first?.valueMissing == true)

        let checkpoints = try RavineJSON.rows(CheckpointRow.self, from: json("""
        {"v":10,"rows":[{"id":1,"created_at_ns":10,"trigger":"asked","label":"before tests","parent":null},
         {"id":2,"created_at_ns":20,"trigger":"scheduled","label":null,"parent":1},
         {"id":3,"created_at_ns":30,"trigger":"before_restore","label":null,"parent":2},
         {"id":4,"created_at_ns":40,"trigger":"before_drop","label":null,"parent":3}]}
        """))
        #expect(checkpoints.map(\.trigger) == [.asked, .scheduled, .beforeRestore, .beforeDrop])
        #expect(checkpoints[0].label == "before tests" && checkpoints[1].parent == 1)

        let diffs = try RavineJSON.rows(DiffRow.self, from: json("""
        {"v":10,"rows":[{"path":"/home/agent/a.py","kind":"added","size_before":null,"size_after":12},
         {"path":"/home/agent/b.py","kind":"removed","size_before":7,"size_after":null},
         {"path":"/etc/hosts","kind":"changed","size_before":100,"size_after":120}]}
        """))
        #expect(diffs.map(\.kind) == [.added, .removed, .changed])
        #expect(diffs[0].sizeBefore == nil && diffs[0].sizeAfter == 12)

        // An engine that says what a diff is missing, and one from before it could.
        let said = try RavineJSON.decode(CheckpointDiff.self, from: json(#"""
        {"v":10,"gaps":[{"kind":"gap","text":"{\"missing\":null,\"cause\":\"not_yet_recorded\"}"},
         {"kind":"gap","text":"{\"count\":{\"id\":3},\"first\":4,\"missing\":2}"}],"omitted_gaps":5,
         "rows":[{"path":"/a","kind":"added","size_before":null,"size_after":12},{"path":"/b","kind":"removed","size_before":7,"size_after":null},
         {"path":"/a","kind":"changed","size_before":1,"size_after":2}]}
        """#))
        #expect(said.gaps?.count == 2 && said.omittedGaps == 5 && said.waits)
        #expect(said.rows.map(\.path) == ["/a", "/b"] && said.rows[0].kind == .added, "a path from two readings is listed once")
        let older = try RavineJSON.decode(CheckpointDiff.self, from: json(#"{"v":10,"rows":[]}"#))
        #expect(older.gaps == nil && !older.waits)
        let lost = try RavineJSON.decode(CheckpointDiff.self, from: json(#"{"v":10,"gaps":[{"kind":"gap","text":"{\"missing\":null,\"cause\":\"source_died\"}"}],"omitted_gaps":0,"rows":[]}"#))
        #expect(!lost.waits)

        let accentedPaths = try RavineJSON.decode(CheckpointDiff.self, from: json(#"""
        {"v":10,"rows":[{"path":"/caf\u00e9","kind":"removed"},
          {"path":"/cafe\u0301","kind":"added"},{"path":"/caf\u00e9","kind":"changed"}]}
        """#))
        #expect(accentedPaths.rows.map(\.kind) == [.removed, .added])

        let links = try RavineJSON.rows(LinkRow.self, from: json(#"{"v":10,"rows":[{"id":1,"computer":2,"url":"https://x.example/a","callback_port":8976,"requested_awake_ns":5}]}"#))
        #expect(links.first?.callbackPort == 8976)

        let ports = try RavineJSON.rows(PortRow.self, from: json(#"{"v":10,"rows":[{"id":1,"computer":2,"guest_port":8976,"host_port":50946,"kind":"oneshot_callback","state":"opening"}]}"#))
        #expect(ports.first?.kind == .oneshotCallback)

        let status = try RavineJSON.decode(EngineStatus.self, from: json(#"{"v":10,"version":1,"history":"0000000000000000000000000000abcd","event_seq":9,"recorder_acked_seq":7,"recorder_state":"behind","computers_count":2}"#))
        #expect(status.recorderState == .behind)

        let verify = try RavineJSON.decode(RecordVerify.self, from: json(#"{"v":10,"ok":false,"checked_lines":12,"first_bad_seq":7}"#))
        #expect(verify.firstBadSeq == 7 && !verify.ok)
    }

    @Test func receiptsDecodeAsTheFactsRavineSaw() throws {
        let list = try RavineJSON.rows(ReceiptSummary.self, from: json(#"{"v":10,"rows":[{"id":4,"computer":1,"from":null,"to":4,"started_ns":-5,"ended_ns":100,"title":"main #4"}]}"#))
        #expect(list == [ReceiptSummary(id: 4, computer: 1, from: nil, to: 4, startedNs: -5, endedNs: 100, title: "main #4")])

        let detail = try RavineJSON.decode(ReceiptDetail.self, from: json("""
        {"v":10,"summary":{"id":4,"computer":1,"from":3,"to":4,"started_ns":1,"ended_ns":2,"title":"main #3 to #4"},
         "facts":[{"kind":"model_call","text":"claude, 1200 tokens"},{"kind":"tool_call","text":"pytest"},
          {"kind":"file_change","text":"src/a.py"},{"kind":"host_reached","text":"pypi.org"},{"kind":"gap","text":"no record 10:01 to 10:02"}],
         "omitted_facts":7}
        """))
        #expect(detail.facts.map(\.kind) == ReceiptFactKind.allCases)
        // The facts left out are a count beside the facts, never a fact.
        #expect(detail.omittedFacts == 7)
        let none = try RavineJSON.decode(ReceiptDetail.self, from: json(#"{"v":10,"summary":{"id":4,"computer":1,"from":null,"to":null,"started_ns":1,"ended_ns":2,"title":""},"facts":[],"omitted_facts":0}"#))
        #expect(none.facts.isEmpty && none.omittedFacts == 0)
    }

    @Test func anExportIsItsTextOrWhereItWasWritten() throws {
        let markdown = "# main #4\n\n## Model calls\n"
        #expect(try ExportOutput.decode(json(markdown), wroteToPath: false) == .inlineText(markdown))
        // An export of JSON lines is text even though each line looks like an answer.
        let jsonl = #"{"v":1,"seq":1,"kind":"written","data":"x"}"# + "\n"
        #expect(try ExportOutput.decode(json(jsonl), wroteToPath: false) == .inlineText(jsonl))
        #expect(try ExportOutput.decode(json(#"{"v":10,"kind":"written","data":"/Users/me/receipt-4"}"#), wroteToPath: true) == .written(path: "/Users/me/receipt-4"))
        #expect(throws: RavineError.self) { try ExportOutput.decode(json(#"{"v":10,"kind":"text","data":"x"}"#), wroteToPath: true) }
        #expect(throws: RavineError.self) { try ExportOutput.decode(Data([0xff, 0xfe]), wroteToPath: false) }
    }

    @Test func secretDetailsDecodeWithoutAValue() throws {
        let add = try RavineJSON.decode(SecretAcceptedDetails.self, from: fixture("accepted_secrets_add.json"))
        #expect(add == SecretAcceptedDetails(op: nil, computer: nil, secret: 1, secretName: "github", allowedHosts: ["api.github.com"], placeholder: nil))
        let attach = try RavineJSON.decode(SecretAcceptedDetails.self, from: json(#"{"v":10,"op":7,"computer":2,"secret":3,"checkpoint":null,"link":null,"port":null,"host_port":null,"name":null,"allowed_hosts":null,"placeholder":"ravine-secret-3"}"#))
        #expect(attach.placeholder == "ravine-secret-3" && attach.op == 7 && attach.secretName == nil)
    }

    @Test func malformedAnswersAreRefusedWithoutACrash() {
        // Protocol v1 to v6 answers, and a later version's, are not read.
        #expect(throws: RavineError.unsupportedVersion(1)) { try RavineJSON.decode(EngineStatus.self, from: json(#"{"v":1,"version":1,"history":"0000000000000000000000000000abcd","event_seq":9,"recorder_acked_seq":7,"recorder_state":"behind","computers_count":2}"#)) }
        #expect(throws: RavineError.unsupportedVersion(2)) { try RavineJSON.decode(EngineStatus.self, from: json(#"{"v":2}"#)) }
        #expect(throws: RavineError.unsupportedVersion(3)) { try RavineJSON.decode(EngineStatus.self, from: json(#"{"v":3}"#)) }
        #expect(throws: RavineError.unsupportedVersion(4)) { try RavineJSON.decode(EngineStatus.self, from: json(#"{"v":4}"#)) }
        #expect(throws: RavineError.unsupportedVersion(5)) { try RavineJSON.decode(EngineStatus.self, from: json(#"{"v":5}"#)) }
        #expect(throws: RavineError.unsupportedVersion(6)) { try RavineJSON.decode(EngineStatus.self, from: json(#"{"v":6}"#)) }
        #expect(throws: RavineError.unsupportedVersion(8)) { try RavineJSON.decode(EngineStatus.self, from: json(#"{"v":8}"#)) }
        #expect(throws: RavineError.unsupportedVersion(9)) { try RavineJSON.decode(EngineStatus.self, from: json(#"{"v":9}"#)) }
        #expect(throws: RavineError.unsupportedVersion(11)) { try RavineJSON.decode(EngineStatus.self, from: json(#"{"v":11}"#)) }
        #expect(throws: RavineError.unsupportedVersion(0)) { try RavineJSON.rows(PortRow.self, from: json(#"{"v":0,"rows":[]}"#)) }
        let bad = [
            "", "{", "[]", "null", #"{"rows":[]}"#, #"{"v":"1","rows":[]}"#, #"{"v":10}"#,
            #"{"v":10,"rows":[{"id":1}]}"#,
            #"{"v":10,"rows":[{"id":1,"computer":2,"guest_port":70000,"host_port":1,"kind":"forward","state":"open"}]}"#,
            #"{"v":10,"rows":[{"id":1,"computer":2,"guest_port":1,"host_port":1,"kind":"tunnel","state":"open"}]}"#,
            #"{"v":10,"rows":[{"id":-1,"computer":2,"guest_port":1,"host_port":1,"kind":"forward","state":"open"}]}"#,
        ]
        for text in bad {
            #expect(throws: RavineError.self, "\(text)") { try RavineJSON.rows(PortRow.self, from: json(text)) }
        }
        do {
            _ = try RavineJSON.rows(PortRow.self, from: json(#"{"v":10,"rows":[{"id":1}]}"#))
        } catch {
            if case .decodingFailed(let why) = error { #expect(why.contains("missing key")) }
        }
    }
}

@Suite struct RecordLineTests {
    @Test func realLinesDecode() throws {
        let lines = try RecordLine.decodeLines(fixture("record_query.jsonl"))
        #expect(lines.map(\.seq) == [1, 2, 3, 4])
        let first = lines[0]
        #expect(first.v == 1)
        #expect(first.prev == String(repeating: "0", count: 64))
        #expect(first.timeString == "2026-12-10T19:14:49.379526000Z")
        #expect(first.timeNs == 1_796_930_089_379_526_000)
        #expect(first.computer == .computer(1))
        #expect(first.source == .engineEvent(seq: 2, history: "d53d508bd0f55bbb3d64c8b871038ef2"))
        #expect(first.is == .fact)
        #expect(first.kind == .event(.computerAdded))
        #expect(first.computerId == 1)
        #expect(first.fields["name"] == .string("main"))
        #expect(first.fields["parent_checkpoint"] == .null)
        #expect(first.fields["v"] == nil && first.fields["kind"] == nil)
        #expect(first.fields["parent_computer"] == .null)
        #expect(try first.engineEvent() == .computerAdded(.init(computer: 1, name: "main", state: .settingUp, networkMode: .open, parentComputer: nil, parentCheckpoint: nil, op: nil)))
        #expect(lines[1].operationKind == .setup)
        #expect(try lines[1].engineEvent() == .operationStarted(.init(op: 1, computer: 1, kind: .setup, holdsComputer: true)))
        #expect(try lines[2].engineEvent() == .computerDropped(computer: 1))
        // A line of `operation_finished` does not hold its computer: the scope it is in names it.
        #expect(try lines[3].engineEvent() == .operationFinished(op: 1, outcome: .failed(.driverFailed), computer: 1))
        // The time, to the microsecond a Date holds.
        #expect(abs(first.time.timeIntervalSince1970 - 1_796_930_089.379526) < 0.000_001)
        #expect(first.raw.hasPrefix(#"{"v":1,"seq":1,"#))
    }

    /// The lines a computer's sources wrote in a live record: facts of the boundary, the disk
    /// tap and the recorder, gaps among them, and reports from inside, each read as its kind.
    @Test func realLinesFromOutsideTheEngineDecode() throws {
        let lines = try RecordLine.decodeLines(fixture("record_query_outside.jsonl"))
        #expect(lines.map(\.kind) == [
            .modelCall, .toolCall, .hostReached, .fileChange, .diskGap, .silence, .gap, .modelCall, .diskGap, .other("agent_summary"),
        ])
        #expect(lines.map(\.is) == [.fact, .fact, .fact, .fact, .fact, .fact, .fact, .report, .report, .report])
        // Each line from the source that writes its kind in a real computer's record.
        let boundary = RecordSource.outside("boundary"), diskTap = RecordSource.outside("disk_tap")
        let recorder = RecordSource.outside("recorder"), probe = RecordSource.inside("probe")
        #expect(lines.map(\.source) == [
            boundary, boundary, boundary, diskTap, diskTap, recorder, recorder, probe, probe, probe,
        ])
        #expect(lines.suffix(3).allSatisfy { $0.v == 2 })
        #expect(lines.prefix(7).allSatisfy { $0.v == 1 })
        #expect(lines[2].fields["bytes_in"] == .int(900))
        for line in lines { #expect(try line.engineEvent() == nil) }
    }

    @Test func renamedFieldsOfPortsAndCheckpointsReadBack() throws {
        let port = try RecordLine.decode(line: #"{"v":1,"seq":5,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:00:00.000000000Z","computer":"c2","source":{"engine_event":9,"history":"0000000000000000000000000000abcd"},"is":"fact","kind":"port_opening","id":7,"computer_id":2,"guest_port":3000,"host_port":49152,"port_kind":"forward","state":"opening"}"#)
        #expect(port.portKind == .forward && port.computerId == 2)
        #expect(try port.engineEvent() == .portOpening(PortRow(id: 7, computer: 2, guestPort: 3000, hostPort: 49152, kind: .forward, state: .opening, grantedBy: .you)))

        let checkpoint = try RecordLine.decode(line: #"{"v":1,"seq":6,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:00:00.000000000Z","computer":"c2","source":{"engine_event":10,"history":"0000000000000000000000000000abcd"},"is":"fact","kind":"computer_checkpoint","computer_id":2,"checkpoint":4,"parent":3,"taken":true,"label":"before tests"}"#)
        #expect(checkpoint.taken == true && checkpoint.label == "before tests")
        #expect(try checkpoint.engineEvent() == .computerCheckpoint(.init(computer: 2, checkpoint: 4, parent: 3, taken: true, label: "before tests")))

        let engine = try RecordLine.decode(line: #"{"v":1,"seq":1,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:00:00.000000000Z","computer":"engine","source":{"engine_event":1,"history":"0000000000000000000000000000abcd"},"is":"fact","kind":"session_registered","session":1}"#)
        #expect(engine.computer == .engine)
        #expect(try engine.engineEvent() == .sessionRegistered(session: 1))
    }

    @Test func factsReportsAndGapsFromOutsideTheEngineKeepEveryField() throws {
        // As engine/src/receipts/export.zig's tests write them.
        let text = """
        {"v":1,"seq":2,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"pypi.org","bytes_out":10,"bytes_in":2000}

        {"v":1,"seq":3,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:02:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"agent_summary","text":"I fixed the tests."}
        {"v":1,"seq":4,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"progress","text":"half way","nested":{"a":[1,-2,1.5,true,null]}}
        {"v":1,"seq":5,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:04:00.000000000Z","computer":"c1","source":{"outside":"recorder"},"is":"fact","kind":"gap","from_ns":1,"to_ns":18446744073709551615}
        {"v":1,"seq":6,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:05:00.000000000Z","computer":"c1","source":{"outside":"proxy"},"is":"fact","kind":"model_call","model":"claude","tokens_in":10}
        {"v":1,"seq":7,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:06:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"tool_call","tool":"pytest"}
        {"v":1,"seq":8,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:07:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"file_change","path":"/a"}
        {"v":1,"seq":9,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:08:00.000000000Z","computer":"c1","source":{"outside":"app"},"is":"fact","kind":"control","action":"pause"}
        {"v":1,"seq":10,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:09:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"report","text":"x"}
        """
        let lines = try RecordLine.decodeLines(json(text))
        #expect(lines.count == 9)
        #expect(lines[0].source == .outside("boundary") && lines[0].is == .fact && lines[0].kind == .hostReached)
        #expect(lines[0].fields == ["host": .string("pypi.org"), "bytes_out": .int(10), "bytes_in": .int(2000)])
        // An agent's summary of itself, which only older records hold, is a report of a kind
        // this build no longer names.
        #expect(lines[1].is == .report && lines[1].kind == .other("agent_summary"))
        #expect(lines[2].kind == .other("progress") && lines[2].kind.rawValue == "progress")
        #expect(lines[2].fields["nested"] == .object(["a": .array([.int(1), .int(-2), .double(1.5), .bool(true), .null])]))
        #expect(lines[3].kind == .gap && lines[3].fields["to_ns"] == .uint(.max))
        #expect(lines.map(\.kind).suffix(5) == [.modelCall, .toolCall, .fileChange, .control, .report])
        for line in lines { #expect(try line.engineEvent() == nil) }
        // Every field outside the common ones is kept as written.
        let bytes = try JSONEncoder().encode(lines[2].fields)
        #expect(try JSONDecoder().decode([String: JSONValue].self, from: bytes) == lines[2].fields)
    }

    @Test func everyKindReadsBackAsItsName() {
        for kind in RavineEventKind.allCases {
            #expect(RecordLineKind(rawValue: kind.rawValue) == .event(kind))
        }
        for name in ["model_call", "tool_call", "file_change", "host_reached", "control", "gap", "disk_gap", "silence", "report", "agent_summary", "something_new"] {
            #expect(RecordLineKind(rawValue: name).rawValue == name)
        }
    }

    @Test func malformedLinesAreRefusedWithoutACrash() throws {
        let good = #"{"v":1,"seq":1,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"x"},"is":"fact","kind":"gap"}"#
        #expect((try? RecordLine.decode(line: good)) != nil)
        let bad: [String] = [
            "", "{", "[]", "not json",
            good.replacingOccurrences(of: #""v":1"#, with: #""v":"1""#),
            good.replacingOccurrences(of: #""seq":1"#, with: #""seq":-1"#),
            good.replacingOccurrences(of: "2026-11-28T10:00:00.000000000Z", with: "2026-11-28T10:00:00Z"),
            good.replacingOccurrences(of: "2026-11-28T10:00:00.000000000Z", with: "2026-02-30T10:00:00.000000000Z"),
            good.replacingOccurrences(of: #""c1""#, with: #""c0""#),
            good.replacingOccurrences(of: #""c1""#, with: #""c01""#),
            good.replacingOccurrences(of: #""c1""#, with: #""computer""#),
            good.replacingOccurrences(of: #""fact""#, with: #""opinion""#),
            good.replacingOccurrences(of: #"{"outside":"x"}"#, with: #"{"engine_event":1,"history":"xyz"}"#),
            good.replacingOccurrences(of: #"{"outside":"x"}"#, with: #"{"engine_event":3.0}"#),
            good.replacingOccurrences(of: #"{"outside":"x"}"#, with: #"{"engine_event":3e0}"#),
            good.replacingOccurrences(of: #"{"outside":"x"}"#, with: #"{"engine_event":3E0}"#),
            good.replacingOccurrences(of: #"{"outside":"x"}"#, with: #"{"engine_event":-0}"#),
            good.replacingOccurrences(of: #"{"outside":"x"}"#, with: #"{"engine_event":-0.0}"#),
            good.replacingOccurrences(of: #"{"outside":"x"}"#, with: #"{"\u0065ngine_event":3.0}"#),
            good.replacingOccurrences(of: #""source":{"outside":"x"}"#, with: #""sourc\u0065":{"engine_event":3.0}"#),
            good.replacingOccurrences(of: #"{"outside":"x"}"#, with: #"{"engine_event":3,"engine_event":"x"}"#),
            good.replacingOccurrences(of: #"{"outside":"x"}"#, with: #"{"engine_event":3,"x":1}"#),
            good.replacingOccurrences(of: #""source":{"outside":"x"}"#, with: #""source":{"outside":"x"},"source":{"engine_event":3}"#),
            good.replacingOccurrences(of: #""source":{"outside":"x"}"#, with: #""source":{"engine_event":3},"source":{"outside":"x"}"#),
            good.replacingOccurrences(of: #"{"outside":"x"}"#, with: #"{"outside":"x","outside":"y"}"#),
            good.replacingOccurrences(of: #","kind":"gap""#, with: ""),
            good.replacingOccurrences(of: String(repeating: "0", count: 64), with: "00"),
        ]
        for line in bad {
            #expect(throws: RavineError.self, "\(line)") { try RecordLine.decode(line: line) }
        }
        // Valid integer engine_event forms (including u64.max and nested "source" strings/objects) still decode.
        let validEngine = #"{"v":1,"seq":1,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","note":"\"source\":{\"engine_event\":3.0}","nested":{"source":{"engine_event":3.0}},"source":{"engine_event":18446744073709551615,"history":"0123456789abcdef0123456789abcdef"},"is":"fact","kind":"computer_checkpoint"}"#
        let decodedEngine = try RecordLine.decode(line: validEngine)
        #expect(decodedEngine.source == .engineEvent(seq: .max, history: "0123456789abcdef0123456789abcdef"))
        // Version 2 is read for a source inside the computer alone; a version past it is not read.
        #expect(throws: RavineError.self) { try RecordLine.decode(line: good.replacingOccurrences(of: #""v":1"#, with: #""v":2"#)) }
        #expect(throws: RavineError.unsupportedVersion(3)) { try RecordLine.decode(line: good.replacingOccurrences(of: #""v":1"#, with: #""v":3"#)) }
        #expect(throws: RavineError.self) { try RecordLine.decodeLines(Data([0xff])) }
        #expect(try RecordLine.decodeLines(Data()).isEmpty)
    }

    @Test func timesReadOnlyInTheEnginesForm() {
        func parseRFC3339(_ time: String) -> Int64? {
            let zeros = String(repeating: "0", count: 64)
            return try? RecordLine.decode(line: #"{"v":1,"seq":1,"prev":"\#(zeros)","time":"\#(time)","computer":"c1","source":{"outside":"x"},"is":"fact","kind":"gap"}"#).timeNs
        }
        #expect(parseRFC3339("1970-01-01T00:00:00.000000000Z") == 0)
        #expect(parseRFC3339("2000-02-29T00:00:00.000000000Z") == 951_782_400_000_000_000)
        #expect(parseRFC3339("2025-11-28T19:20:41.123456789Z") == 1_764_357_641_123_456_789)
        #expect(parseRFC3339("2262-04-11T23:47:16.854775807Z") == Int64.max)
        for bad in ["2262-04-11T23:47:16.854775808Z", "2555-01-01T00:00:00.000000000Z", "2025-02-29T00:00:00.000000000Z",
                    "2026-01-01T24:00:00.000000000Z", "1969-12-31T23:59:59.999999999Z", "+202-01-01T00:00:00.000000000Z",
                    "2026-01-01T00:00:00.-00000000Z", "2026-13-01T00:00:00.000000000Z", ""] {
            #expect(parseRFC3339(bad) == nil, "\(bad)")
        }
    }

    @Test func theEnginesOwnRecordIsComputerNil() {
        #expect(RecordQuery(computer: nil).computer == nil)
        #expect(RecordQuery(computer: 4).computer == 4)
    }

    @Test func queryKindsAreTheHeadersBits() {
        #expect(RecordQuery(computer: 1).kindBits == nil)
        #expect(RecordQuery(computer: 1, kinds: []).kindBits == 0)
        #expect(RecordQuery(computer: 1, kinds: Set(RecordQueryKind.allCases)).kindBits == 0x7f)
        #expect(RecordQuery(computer: 1, kinds: [.gap, .report]).kindBits == (1 << 5) | (1 << 6))
    }
}

@Suite struct JSONValueTests {
    @Test func numbersKeepTheirKind() throws {
        let v = try JSONDecoder().decode(JSONValue.self, from: json(#"[0,1,-1,9223372036854775807,9223372036854775808,0.5,true,false,"1",null]"#))
        #expect(v == .array([.int(0), .int(1), .int(-1), .int(.max), .uint(9_223_372_036_854_775_808), .double(0.5), .bool(true), .bool(false), .string("1"), .null]))
        #expect(JSONValue.uint(5).int64Value == 5 && JSONValue.int(-1).uint64Value == nil)
    }
}

@Suite struct PathTests {
    @Test func theDataDirectoryIsTheEnginesDefault() {
        #expect(RavinePaths.defaultDataDirectory(environment: ["RAVINE_DATA": "/s", "HOME": "/h"]) == "/s")
        #expect(RavinePaths.defaultDataDirectory(environment: ["RAVINE_DATA": "", "HOME": "/h"]) == "/h/Library/Application Support/Ravine")
        #expect(RavinePaths.defaultDataDirectory(environment: ["HOME": "/h"]) == "/h/Library/Application Support/Ravine")
        #expect(RavinePaths.defaultDataDirectory(environment: [:]).hasSuffix("/Library/Application Support/Ravine"))
    }
}


@Suite struct ServiceWireTests {
    private func json(_ text: String) -> Data { Data(text.utf8) }

    /// A rule that names only a service lets every call through: the one rule that needs a warning.
    @Test func allCallsIsAnAllowRuleThatNamesOnlyThePort() throws {
        let all = Rule(id: "service-8787-all", action: .allow, host: "", service: 8787)
        #expect(all.isServiceRule && all.isAllCalls)
        // Any word more, or another action, and it is not All calls.
        #expect(!Rule(id: "a", action: .allow, host: "", method: "GET", service: 8787).isAllCalls)
        #expect(!Rule(id: "a", action: .allow, host: "", path: "/x", service: 8787).isAllCalls)
        #expect(!Rule(id: "a", action: .allow, host: "", service: 8787, field: FieldMatch(key: "model", op: .equals, values: ["x"])).isAllCalls)
        #expect(!Rule(id: "a", action: .hold, host: "", service: 8787).isAllCalls)
        #expect(!Rule(id: "a", action: .deny, host: "", service: 8787).isAllCalls)
        // A rule on the network that names nothing else is not one either.
        #expect(!Rule(id: "a", action: .allow, host: "pypi.org").isAllCalls)
        let row = try RavineJSON.decoder().decode(RuleRow.self, from: json(#"{"computer":1,"rule":{"id":"service-8787-all","action":"allow","host":"","method":"","path":"","reason":"","tool":{"kind":"none"},"extension":"","service":8787,"field":null}}"#))
        #expect(row.rule == all)
    }

    @Test func aFieldNamesTheKeyTheComparisonAndTheValues() throws {
        for (op, word) in [("equals", FieldOp.equals), ("prefix", .prefix), ("suffix", .suffix)] {
            let f = try RavineJSON.decoder().decode(FieldMatch.self, from: json(#"{"key":"model","op":"\#(op)","values":["a","b"]}"#))
            #expect(f == FieldMatch(key: "model", op: word, values: ["a", "b"]))
        }
        #expect(FieldMatch(key: "model", op: .prefix, values: ["llama3:", "qwen3:"]).phrase == "model starts with llama3: or qwen3:")
        #expect(throws: (any Error).self) {
            try RavineJSON.decoder().decode(FieldMatch.self, from: json(#"{"key":"model","op":"contains","values":["a"]}"#))
        }
    }

    @Test func aServiceGrantOfTheRowIsRequiredNotGuessed() {
        // A computer row without its services is not a row of this version.
        let row = #"{"v":10,"id":2,"name":"b","state":"stopped","network_mode":"closed","last_checkpoint":null,"parent_computer":null,"parent_checkpoint":null,"op":null,"hosts":[],"read_hosts":[],"ask_unlisted":false,"ask_revision":0}"#
        #expect(throws: RavineError.self) { try RavineJSON.decode(ComputerRow.self, from: json(row)) }
        // An answer of the previous version is refused whole.
        #expect(throws: RavineError.self) { try RavineJSON.decode(ComputerRow.self, from: json(row.replacingOccurrences(of: #""v":10"#, with: #""v":6"#))) }
    }

    @Test func theFourNewRefusalsAreNamedInPlainWords() {
        for (name, raw) in [("invalid_port", 52), ("service_granted", 53), ("unknown_service", 54), ("once_only", 55)] {
            let code = RavineErrorCode(engineName: name)
            #expect(code?.rawCode == Int32(raw) && code?.isEngineCode == true, "\(name)")
            #expect(code?.userMessage.isEmpty == false)
        }
        #expect(RavineErrorCode.onceOnly.userMessage.contains("Allow once"))
    }

    @Test func aGrantAndARevokeAreOperationsOfTheirOwn() throws {
        #expect(OperationKind(rawValue: "grant_service") == .grantService && OperationKind(rawValue: "revoke_service") == .revokeService)
        let p = try RavineJSON.decoder().decode(OperationRow.self, from: json(#"{"id":4,"computer":1,"kind":"grant_service"}"#))
        #expect(p.kind == .grantService)
    }
}
