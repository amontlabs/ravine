import Foundation
@testable import RavineClient
import Testing

@testable import RavineAppCore

// History walks every event of every record held. It is built off the main actor, so a new
// event or a new line never holds the app's windows while it is built.

@MainActor
@Suite struct HistoryBuildTests {
    nonisolated static let perComputer = 10_000
    private nonisolated static let zeros64 = String(repeating: "0", count: 64)
    private nonisolated static let baseTimeNs: Int64 = {
        let sample = try! RecordLine.decode(
            line: "{\"v\":1,\"seq\":1,\"prev\":\"\(String(repeating: "0", count: 64))\",\"time\":\"2026-12-01T00:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"report\"}")
        return sample.timeNs
    }()

    /// The records of `computers` computers, each holding `perComputer` engine events, as many
    /// as one read brings. They are constructed off the main actor, which every other
    /// test of the app shares.
    @concurrent nonisolated static func records(of computers: Int) async throws -> [UInt64: [RecordLine]] {
        let history = Wire.historyHex(1)
        let zeros = zeros64
        let states = ["starting", "running", "stopping", "stopped"]
        let computerStateKind = RecordLineKind.event(.computerState)
        let reading = ReceiptCutTests.Builder.state
        var records: [UInt64: [RecordLine]] = [:]
        records.reserveCapacity(computers)
        for c in 1...computers {
            let id = UInt64(c)
            let scope = RecordScope.computer(id)
            var lines: [RecordLine] = []
            lines.reserveCapacity(perComputer)
            for i in 1...perComputer {
                let seq = UInt64((c - 1) * perComputer + i)
                let totalSecs = i / 1000
                let mins = totalSecs / 60
                let secs = totalSecs % 60
                let ms = i % 1000
                let minStr = mins < 10 ? "0\(mins)" : "\(mins)"
                let secStr = secs < 10 ? "0\(secs)" : "\(secs)"
                let msStr = ms < 10 ? "00\(ms)" : (ms < 100 ? "0\(ms)" : "\(ms)")
                let timeString = "2026-12-01T00:\(minStr):\(secStr).\(msStr)000000Z"
                let timeNs = baseTimeNs + Int64(i) * 1_000_000
                let time = Date(timeIntervalSince1970: TimeInterval(timeNs) / 1_000_000_000)
                let state = states[i % 4]
                let raw = "{\"v\":1,\"seq\":\(i),\"prev\":\"\(zeros)\",\"time\":\"\(timeString)\",\"computer\":\"c\(id)\",\"source\":{\"engine_event\":\(seq),\"history\":\"\(history)\"},\"is\":\"fact\",\"kind\":\"computer_state\",\"computer_id\":\(id),\"state\":\"\(state)\"}"
                lines.append(RecordLine(
                    v: 1, seq: UInt64(i), prev: zeros, time: time, timeString: timeString, timeNs: timeNs,
                    computer: scope, source: .engineEvent(seq: seq, history: history), is: .fact,
                    kind: computerStateKind,
                    fields: ["computer_id": .int(Int64(id)), "state": .string(state)],
                    raw: raw, reading: reading))
            }
            records[id] = lines
        }
        return records
    }

    /// A store following `computers` computers whose records it read whole.
    func storeWithRecords(of computers: Int) async throws -> Harness {
        let records = try await Self.records(of: computers)
        let engine = FakeEngine()
        engine.locked {
            for (id, lines) in records.sorted(by: { $0.key < $1.key }) {
                engine.state.computers.append(FakeState.Computer(id: id, name: "c\(id)", state: .running, networkMode: .open))
                engine.extraRecordLines[id] = lines
            }
        }
        let h = Harness(engine: engine)
        try await h.start()
        for id in records.keys.sorted() {
            #expect(await h.store.loadRecords(computer: id, full: true))
            #expect(h.store.recordsByComputer[id]?.value?.lines.count == Self.perComputer)
        }
        return h
    }

    @Test func historyIsBuiltOffTheMainActor() async throws {
        let h = try await storeWithRecords(of: 4)
        let built = h.store.historyEntries
        #expect(built.count > 19_000, "the records' events are in History")

        // Asking for a build hands the main actor back at once; the build lands later.
        let clock = ContinuousClock()
        let start = clock.now
        h.store.rebuildHistory()
        let held = clock.now - start
        await h.store.historySettled()
        let landed = clock.now - start
        #expect(held * 5 < landed, "the main actor was held \(held) of a build of \(landed)")
        #expect(h.store.historyEntries == built)
        await h.stop()
    }
}
