import Foundation
import RavineClient
import Testing

@testable import RavineAppCore

/// History says only what the events show: what an event leaves uncertain makes no entry.
@Suite struct HistoryTests {
    static let h = Wire.historyHex(5)

    /// Events numbered from 1, each ending its own input.
    static func events(_ list: [(RavineEventKind, [String: Any])]) -> [EventRecord] {
        list.enumerated().map { i, e in Wire.record(UInt64(i + 1), ends: true, e.0, e.1) }
    }

    /// A computer set up, or forked from computer `from` at checkpoint `parent`.
    static func added(
        _ c: UInt64, _ name: String, parent: UInt64? = nil, from: UInt64 = 1, state: String = "setting_up"
    ) -> (RavineEventKind, [String: Any]) {
        (.computerAdded, [
            "computer": c, "name": name, "state": state, "network_mode": "open",
            "parent_computer": parent == nil ? NSNull() : from, "parent_checkpoint": Wire.null(parent), "op": NSNull(),
        ])
    }

    static func state(_ c: UInt64, _ s: String) -> (RavineEventKind, [String: Any]) {
        (.computerState, ["computer": c, "state": s])
    }

    static func checkpoint(_ c: UInt64, _ cp: UInt64, parent: UInt64?, taken: Bool, label: String? = nil) -> (RavineEventKind, [String: Any]) {
        (.computerCheckpoint, ["computer": c, "checkpoint": cp, "parent": Wire.null(parent), "taken": taken, "label": label ?? NSNull()])
    }

    static func started(_ op: UInt64, _ c: UInt64, _ kind: String) -> (RavineEventKind, [String: Any]) {
        (.operationStarted, ["op": op, "computer": c, "kind": kind, "holds_computer": true])
    }

    static func finished(_ op: UInt64, _ c: UInt64) -> (RavineEventKind, [String: Any]) {
        (.operationFinished, ["op": op, "outcome": ["kind": "done"], "computer": c])
    }

    static func build(
        _ list: [(RavineEventKind, [String: Any])], projection: FakeState? = nil, host: HostID = .local
    ) -> [HistoryEntry] {
        let records = events(list)
        let p = projection ?? FakeState(history: h, seq: UInt64(records.count))
        return HistoryBuilder.build(recordItems: [], liveEvents: records, projection: Wire.projection(p), names: [:], host: host).reversed()
    }

    /// A rule on the tools a provider runs is not a rule on the provider's host.
    @Test func aRuleOnToolsNamesTheToolsAndNotTheWholeHost() {
        func title(_ rule: [String: Any], on host: HostID = .local) -> String? {
            Self.build([Self.added(1, "web"), (.ruleAdded, ["computer": 1, "rule": RecordWordsTests.rule(rule)["rule"]!])], host: host).last?.title
        }
        #expect(title(["action": "deny", "tool": ["kind": "any"]]) == "Added a rule that denies every tool api.example.com runs itself on web")
        #expect(title(["action": "hold", "tool": ["kind": "equals", "data": "web_search"]])
            == "Added a rule that holds for your answer the tool web_search api.example.com runs itself on web")
        #expect(title(["action": "deny", "tool": ["kind": "versioned_prefix", "data": "web_fetch_"]])
            == "Added a rule that denies the tool web_fetch_… api.example.com runs itself on web")
        #expect(title(["action": "deny"]) == "Added a rule that denies api.example.com on web")
        #expect(title(["action": "allow", "method": "GET", "path": "/v1"]) == "Added a rule that allows GET /v1 on api.example.com on web")
        #expect(title(["action": "allow", "host": "", "service": 11434], on: .remote("devbox"))
            == "Added a rule that allows all calls of port 11434 on devbox for web")
    }

    /// A restore to a later checkpoint is a restore, not a checkpoint taken.
    @Test func aRestoreForwardIsARestore() {
        let entries = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            Self.started(10, 1, "create_checkpoint"), Self.checkpoint(1, 1, parent: nil, taken: true), Self.finished(10, 1),
            Self.started(11, 1, "create_checkpoint"), Self.checkpoint(1, 2, parent: 1, taken: true), Self.finished(11, 1),
            Self.started(12, 1, "restore_checkpoint"), Self.state(1, "restoring"), Self.checkpoint(1, 1, parent: 2, taken: false),
            Self.state(1, "stopped"), Self.finished(12, 1),
            Self.started(13, 1, "restore_checkpoint"), Self.state(1, "restoring"), Self.checkpoint(1, 2, parent: 1, taken: false),
            Self.state(1, "stopped"), Self.finished(13, 1),
        ])
        #expect(entries.map(\.category) == [.lifecycle, .checkpoint, .checkpoint, .restore, .restore])
        #expect(entries.last?.title == "Restored dev-box to checkpoint #2")
    }

    /// The save taken before a restore is a checkpoint; the one gone back to is the restore.
    @Test func theSaveBeforeARestoreIsACheckpoint() {
        let entries = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            Self.checkpoint(1, 1, parent: nil, taken: true),
            Self.started(12, 1, "restore_checkpoint"), Self.state(1, "restoring"),
            Self.checkpoint(1, 3, parent: 1, taken: true), Self.checkpoint(1, 1, parent: 3, taken: false), Self.state(1, "stopped"), Self.finished(12, 1),
        ])
        #expect(entries.map(\.category) == [.lifecycle, .checkpoint, .checkpoint, .restore])
    }

    /// A restore forward whose operation started before the events read is still a restore: the
    /// event says the checkpoint was gone back to, whatever its number.
    @Test func aRestoreForwardWithoutItsOperationIsARestore() {
        let entries = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            Self.checkpoint(1, 2, parent: nil, taken: true),
            Self.state(1, "restoring"), Self.checkpoint(1, 5, parent: 2, taken: false), Self.state(1, "stopped"),
            Self.finished(12, 1),
        ])
        #expect(entries.map(\.category) == [.lifecycle, .checkpoint, .restore])
        #expect(entries.last?.title == "Restored dev-box to checkpoint #5")
    }

    /// A checkpoint followed live shows the label it was asked for with at once.
    @Test func aLiveCheckpointShowsItsLabel() {
        let entries = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            Self.started(10, 1, "create_checkpoint"), Self.checkpoint(1, 1, parent: nil, taken: true, label: "before tests"),
            Self.finished(10, 1),
        ])
        #expect(entries.last?.title == "Checkpoint #1 of dev-box (before tests)")
    }

    /// A link answered and a port closed are entries of their computer, followed live or read from
    /// the engine's own record, though the port's opening was never read.
    @Test func linkAndPortEntriesNameTheirComputer() {
        let live = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            (.linkResolved, ["link": 9, "outcome": "approved", "computer": 1]),
            (.portClosed, ["port": 4, "computer": 1]),
        ])
        #expect(live.map(\.computer) == [1, 1, 1])
        #expect(live.last?.title == "Closed a port of dev-box")
        let lines = [
            Wire.recordLine(seq: 1, history: Self.h, eventSeq: 1, computer: nil, timeNs: 1_764_000_000_000_000_000, kind: "link_resolved", fields: ["link": 9, "outcome": "denied", "computer_id": 2]),
            Wire.recordLine(seq: 2, history: Self.h, eventSeq: 2, computer: nil, timeNs: 1_764_000_000_000_000_001, kind: "port_closed", fields: ["port": 4, "computer_id": 2]),
        ]
        let read = HistoryBuilder.build(
            recordItems: HistoryBuilder.recordItems(lines), liveEvents: [], projection: Wire.projection(FakeState(history: Self.h, seq: 2)), names: [:])
        #expect(read.map(\.computer) == [2, 2])
    }

    /// A restore of a running or paused computer says nothing of the state it comes back in.
    @Test func aRestoreSaysNothingOfTheStateAfter() {
        let entries = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            Self.state(1, "starting"), Self.state(1, "running"),
            Self.state(1, "restoring"), Self.state(1, "running"),
            Self.state(1, "pausing"), Self.state(1, "paused"),
            Self.state(1, "restoring"), Self.state(1, "paused"),
        ])
        #expect(entries.map(\.title) == ["Set up dev-box", "Started dev-box", "Paused dev-box"])
    }

    /// A computer paused by its helper, which nobody asked for, has an entry of its own that says why.
    @Test func aPauseNobodyAskedForSaysWhy() {
        func paused(_ cause: String?) -> (RavineEventKind, [String: Any]) {
            (.computerState, ["computer": 1, "state": "paused", "pause_cause": cause ?? NSNull()])
        }
        let entries = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            Self.state(1, "starting"), Self.state(1, "running"), paused("disk_full"),
            Self.state(1, "resuming"), Self.state(1, "running"), paused("disk_failed"),
            Self.state(1, "resuming"), Self.state(1, "running"), paused(nil),
            // The cause comes after: the pause is told once.
            paused("disk_full"),
        ])
        #expect(entries.map(\.title) == [
            "Set up dev-box", "Started dev-box", "Paused dev-box: disk full", "Resumed dev-box", "Paused dev-box: disk error",
            "Resumed dev-box", "Paused dev-box",
        ])
    }

    /// A state change whose state before is not known makes no entry.
    @Test func aStateChangeWithoutItsStateBeforeSaysNothing() {
        #expect(Self.build([Self.state(1, "running")]).isEmpty)
        #expect(Self.build([Self.state(1, "stopped")]).isEmpty)
    }

    /// A computer that ran and is stopped with no stop asked has an entry, which does not say that
    /// anybody stopped it. One found stopped after Ravine lost sight of it is the same.
    @Test func aStopNobodyAskedForIsTold() {
        let run = [Self.state(1, "starting"), Self.state(1, "running")]
        func titles(_ after: [(RavineEventKind, [String: Any])]) -> [String] {
            Array(Self.build([Self.added(1, "web", state: "stopped")] + run + after).map(\.title).dropFirst(2))
        }
        #expect(titles([Self.state(1, "stopped")]) == ["web stopped"])
        #expect(titles([Self.state(1, "pausing"), Self.state(1, "paused"), Self.state(1, "stopped")]) == ["Paused web", "web stopped"])
        #expect(titles([Self.state(1, "not_observed"), Self.state(1, "stopped")]) == ["Lost sight of web", "web stopped"])
        // It went while a pause or a resume of it was under way.
        #expect(titles([Self.state(1, "pausing"), Self.state(1, "stopped")]) == ["web stopped"])
        #expect(titles([Self.state(1, "pausing"), Self.state(1, "paused"), Self.state(1, "resuming"), Self.state(1, "stopped")])
            == ["Paused web", "web stopped"])
        #expect(titles([Self.state(1, "stopping"), Self.state(1, "stopped")]) == ["Stopped web"])
        // A start that failed ran nothing, and says so where it was asked.
        #expect(Self.build([Self.added(1, "web", state: "stopped"), Self.state(1, "starting"), Self.state(1, "stopped")]).map(\.title)
            == ["Set up web"])
    }

    static func ask(_ line: Int, _ status: String, answer: String? = nil, copies: Int = 1, service: Int = 0) -> (RavineEventKind, [String: Any]) {
        (.askLine, [
            "computer": 1, "fingerprint": String(repeating: "0", count: 64), "line": line, "host": service == 0 ? "api.example.com" : "",
            "port": 0, "method": "POST", "path": "/v1", "rule_version": 0, "status": status, "answer": answer ?? NSNull(),
            "copies": copies, "revision": 1, "rule": "", "tool": "", "service": service,
        ])
    }

    /// Copies of a request that come together are told first with their count: it was held all the same,
    /// and is told held once.
    @Test func aBurstOfOneRequestIsToldHeldOnce() {
        for service in [0, 11434] {
            let entries = Self.build([
                Self.added(1, "web", state: "running"), Self.ask(1, "held", copies: 4, service: service),
                Self.ask(1, "held", copies: 5, service: service), Self.ask(1, "not_answered", copies: 5, service: service),
                Self.ask(2, "held", service: service), Self.ask(2, "held", copies: 2, service: service),
            ])
            #expect(entries.dropFirst().map(\.eventSeq) == [2, 5], "\(service)")
            #expect(entries.dropFirst().allSatisfy { $0.title.hasPrefix("Held a ") })
        }
        #expect(Wire.event(.askLine, Self.ask(1, "held", copies: 4).1).affectsHistory)
    }

    /// To use up a yes that was kept, the engine puts a Deny in its line: nobody denied anything.
    @Test func aYesTakenBackIsNotADenial() {
        func titles(_ list: [(RavineEventKind, [String: Any])]) -> [String] {
            Self.build([Self.added(1, "web", state: "running")] + list).dropFirst().map(\.title)
        }
        let held = "Held a request to api.example.com on web for your answer"
        #expect(titles([Self.ask(1, "held"), Self.ask(1, "answered", answer: "allow_once"), Self.ask(1, "answered", answer: "deny")])
            == [held, "Allow once for api.example.com on web", "Took back Allow once for api.example.com on web"])
        #expect(titles([Self.ask(1, "held"), Self.ask(1, "answered", answer: "allow_and_add"), Self.ask(1, "answered", answer: "deny")])
            == [held, "Allow & add for api.example.com on web", "Took back Allow & add for api.example.com on web"])
        // Asked again after the yes, and denied: that is an answer.
        #expect(titles([
            Self.ask(1, "held"), Self.ask(1, "answered", answer: "allow_once"), Self.ask(1, "held", copies: 2), Self.ask(1, "answered", answer: "deny", copies: 2),
        ]).last == "Deny for api.example.com on web")
        #expect(titles([Self.ask(1, "held"), Self.ask(1, "answered", answer: "deny")]).last == "Deny for api.example.com on web")
        #expect(titles([Self.ask(1, "answered", answer: "allow_once"), Self.ask(2, "answered", answer: "deny")]).last == "Deny for api.example.com on web")
        #expect(titles([
            Self.ask(1, "answered", answer: "allow_once", service: 11434), Self.ask(1, "answered", answer: "deny", service: 11434),
        ]).last == "Took back Allow once for a call to port 11434 on this Mac for web")
    }

    /// A port is said open once it is: one another program holds never was.
    @Test func aPortThatNeverOpenedIsNotSaidOpened() {
        func opening(_ id: Int, _ port: Int, kind: String = "forward") -> (RavineEventKind, [String: Any]) {
            (.portOpening, ["id": id, "computer": 1, "guest_port": port, "host_port": port, "kind": kind, "state": "opening"])
        }
        func open(_ id: Int) -> (RavineEventKind, [String: Any]) { (.portState, ["port": id, "state": "open", "computer": 1]) }
        func closed(_ id: Int) -> (RavineEventKind, [String: Any]) { (.portClosed, ["port": id, "computer": 1]) }
        let entries = Self.build([
            Self.added(1, "web", state: "running"),
            opening(4, 1455), closed(4), opening(5, 3000), open(5), closed(5), opening(6, 0, kind: "preview"), open(6), closed(6),
            opening(7, 0, kind: "preview"), closed(7), opening(8, 8080),
        ])
        #expect(entries.dropFirst().map(\.title) == [
            "Port 1455 of web did not open", "Opened port 3000 of web", "Closed port 3000 of web",
            "Opened the preview of web", "Closed the preview of web", "The preview of web did not open",
        ])
        #expect(entries.dropFirst().map(\.eventSeq) == [3, 5, 6, 8, 9, 11])
        #expect(Wire.event(.portState, open(5).1).affectsHistory)
        // Events are missing between the two: whether it opened is not known.
        let records = [
            Wire.record(1, ends: true, .computerAdded, Self.added(1, "web", state: "running").1),
            Wire.record(2, ends: true, .portOpening, opening(4, 1455).1), Wire.record(9, ends: true, .portClosed, closed(4).1),
        ]
        let gone = HistoryBuilder.build(
            recordItems: [], liveEvents: records, projection: Wire.projection(FakeState(history: Self.h, seq: 9)), names: [:])
        #expect(gone.first?.title == "Closed port 1455 of web")
    }

    /// A computer that goes before its setup finished failed to be set up; it was not dropped.
    @Test func aFailedSetupOrForkIsSaidSo() {
        let entries = Self.build([
            Self.added(1, "dev-box"), (.computerDropped, ["computer": 1]),
            Self.added(2, "try-bun", parent: 7), (.computerDropped, ["computer": 2]),
            Self.added(3, "keep", state: "stopped"), (.computerDropped, ["computer": 3]),
            Self.added(4, "ready"), Self.state(4, "stopped"),
            (.linkResolved, ["link": 9, "outcome": "expired", "computer": 4]),
        ])
        #expect(entries.map(\.title) == [
            "Set up dev-box", "Setup failed for dev-box", "Forked try-bun from checkpoint #7", "Setup failed for try-bun",
            "Set up keep", "Dropped keep", "Set up ready",
        ])
    }

    /// A fork recorded by protocol v1 names its checkpoint and not its parent computer: it is
    /// still said to be a fork (`old-records-stay-readable`).
    @Test func aFirstVersionForkInTheRecordIsAFork() {
        let legacy = Wire.recordLine(
            seq: 1, history: Self.h, eventSeq: 1, computer: 4, timeNs: 1_764_000_000_000_000_000, kind: "computer_added",
            fields: ["computer_id": 4, "name": "old", "role": "fork", "state": "setting_up", "network_mode": "open",
                     "parent_checkpoint": 11, "op": NSNull()])
        let entries = HistoryBuilder.build(
            recordItems: HistoryBuilder.recordItems([legacy]), liveEvents: [],
            projection: Wire.projection(FakeState(history: Self.h, seq: 1)), names: [:])
        #expect(entries.map(\.title) == ["Forked old from checkpoint #11"])
    }

    /// Lines of several computers' records come in the engine's order, whatever their clocks.
    @Test func recordsOfSeveralComputersFollowTheEnginesOrder() {
        func line(_ seq: UInt64, computer: UInt64, timeNs: Int64, _ kind: String, _ fields: [String: Any]) -> RecordLine {
            Wire.recordLine(seq: seq, history: Self.h, eventSeq: seq, computer: computer, timeNs: timeNs, kind: kind, fields: fields)
        }
        let base: Int64 = 1_764_000_000_000_000_000
        // Computer 2's clock is behind: its later events carry earlier times.
        let lines = [
            line(1, computer: 1, timeNs: base + 10, "computer_added", [
                "computer_id": 1, "name": "a", "state": "stopped", "network_mode": "open",
                "parent_computer": NSNull(), "parent_checkpoint": NSNull(), "op": NSNull(),
            ]),
            line(2, computer: 2, timeNs: base + 1, "computer_added", [
                "computer_id": 2, "name": "b", "state": "stopped", "network_mode": "open",
                "parent_computer": NSNull(), "parent_checkpoint": NSNull(), "op": NSNull(),
            ]),
            line(3, computer: 1, timeNs: base + 20, "network_mode", ["computer_id": 1, "mode": "closed"]),
            line(4, computer: 2, timeNs: base + 2, "network_mode", ["computer_id": 2, "mode": "limited"]),
        ]
        let p = FakeState(history: Self.h, seq: 4)
        let entries = HistoryBuilder.build(
            recordItems: HistoryBuilder.recordItems(lines), liveEvents: [], projection: Wire.projection(p), names: [:])
        #expect(entries.map(\.eventSeq) == [4, 3, 2, 1])
        #expect(entries.allSatisfy { if case .record = $0.source { $0.time != nil } else { false } })
    }

    /// Lines of the first version, which name no history, are told apart by their computer:
    /// two computers' records number their lines alike.
    @Test func firstVersionLinesOfTwoComputersAreBothKept() {
        func line(_ computer: UInt64) -> RecordLine {
            var object: [String: Any] = [
                "v": 1, "seq": 1, "prev": String(repeating: "0", count: 64), "time": Wire.rfc3339(1_764_000_000_000_000_000),
                "computer": "c\(computer)", "source": ["engine_event": 3], "is": "fact", "kind": "host_allowed",
            ]
            object["computer_id"] = computer
            object["host"] = "a.example"
            do {
                let data = try JSONSerialization.data(withJSONObject: object)
                return try RecordLine.decode(line: String(decoding: data, as: UTF8.self))
            } catch {
                preconditionFailure("\(error)")
            }
        }
        let entries = HistoryBuilder.build(
            recordItems: HistoryBuilder.recordItems([line(1), line(2)]), liveEvents: [],
            projection: Wire.projection(FakeState(history: Self.h, seq: 9)), names: [:])
        #expect(entries.count == 2)
    }

    /// After events went missing, what was known of a computer is not trusted: its drop is a
    /// drop, not a failed setup.
    @Test func whatWasKnownIsForgottenAcrossMissingEvents() {
        let records = [
            Wire.record(1, ends: true, .computerAdded, Self.added(1, "dev-box").1),
            Wire.record(5, ends: true, .computerDropped, ["computer": 1]),
        ]
        let entries = HistoryBuilder.build(
            recordItems: [], liveEvents: records, projection: Wire.projection(FakeState(history: Self.h, seq: 5)), names: [:])
        #expect(entries.map(\.title) == ["Dropped dev-box", "Set up dev-box"])
        // A computer whose record was read whole keeps what was known.
        let kept = HistoryBuilder.build(
            recordItems: [], liveEvents: records, projection: Wire.projection(FakeState(history: Self.h, seq: 5)), names: [:],
            completeComputers: [1])
        #expect(kept.first?.title == "Setup failed for dev-box")
    }

    /// A revert is offered only for a computer that exists, is settled, and would change.
    @Test func revertsAreOfferedOnlyWhenTheyApply() {
        let list = [
            Self.added(1, "dev-box", state: "stopped"),
            Self.checkpoint(1, 1, parent: nil, taken: true),
            Self.checkpoint(1, 2, parent: 1, taken: true),
            (RavineEventKind.networkMode, ["computer": 1, "mode": "closed"] as [String: Any]),
        ]
        var p = FakeState(history: Self.h, seq: 4)
        p.computers = [.init(id: 1, name: "dev-box", state: .stopped, networkMode: .closed, lastCheckpoint: 2)]
        let settled = Self.build(list, projection: p)
        #expect(settled[1].revert?.call == .restoreCheckpoint(computer: 1, checkpoint: 1))
        #expect(settled[2].revert == nil, "the computer is at #2 already")
        #expect(settled[3].revert == HistoryRevertAction(history: Self.h, call: .setNetworkMode(computer: 1, mode: .open)))

        p.computers[0].op = 9
        #expect(Self.build(list, projection: p).allSatisfy { $0.revert == nil }, "an operation holds it")
        p.computers[0].op = nil
        p.computers[0].state = .starting
        #expect(Self.build(list, projection: p).allSatisfy { $0.revert == nil }, "it is not settled")
        p.computers = []
        #expect(Self.build(list, projection: p).allSatisfy { $0.revert == nil }, "it is gone")
    }

    /// A record of an earlier history, or of the first version with no history, makes entries
    /// that offer nothing to do.
    @Test func anEarlierHistoryOffersNoRevert() {
        let old = Wire.historyHex(4)
        let line = Wire.recordLine(
            seq: 1, history: old, eventSeq: 9, computer: 1, timeNs: 1_764_000_000_000_000_000,
            kind: "host_allowed", fields: ["computer_id": 1, "host": "a.example"])
        var p = FakeState(history: Self.h, seq: 1)
        p.computers = [.init(id: 1, name: "dev-box", state: .stopped, networkMode: .open, hosts: ["a.example"])]
        let entries = HistoryBuilder.build(
            recordItems: HistoryBuilder.recordItems([line]), liveEvents: [], projection: Wire.projection(p), names: [:])
        #expect(entries.count == 1 && entries[0].revert == nil)
    }
}
