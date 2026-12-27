import CRavineClient
import Foundation
import RavineTestSupport
import Testing

@testable import RavineClient

/// How long the answer to `query` is, asked of the presenter `raw` with no memory to write it in.
func lengthReadWithNoRoom(_ raw: UInt64, _ query: Data) -> Int {
    var length = 0
    let code = query.withUnsafeBytes { ravine_presenter_read(raw, $0.bindMemory(to: UInt8.self).baseAddress, query.count, nil, 0, &length) }
    #expect(code == Int32(RAVINE_BUFFER_TOO_SMALL.rawValue))
    return length
}

extension PresenterHandleTests {
    @Suite struct Layouts {
        @Test func theHeaderLaysItsStructuresOutAsTheyAreRead() {
            #expect(PresenterLayout.found == PresenterLayout.expected)
            #expect(PresenterLayout.isAsExpected)
            // One that moved is told apart.
            #expect(PresenterLayout.found.first?.offsets.last == 72)
        }

        /// What the library writes at `memory`, whose every byte was 0xA5: it fills `C`, whose last bytes are
        /// reserved and zero, and goes no further.
        private func fills<C>(_: C.Type, count: Int = 1, reserved: Int, _ call: (UnsafeMutablePointer<C>) -> Int32) {
            let size = MemoryLayout<C>.stride * count
            let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: size + 256, alignment: 16)
            defer { memory.deallocate() }
            memory.initializeMemory(as: UInt8.self, repeating: 0xA5)
            #expect(call(memory.baseAddress!.assumingMemoryBound(to: C.self)) == 0, "\(C.self)")
            #expect(memory[size...].allSatisfy { $0 == 0xA5 }, "\(C.self) was written past its end")
            #expect(memory[(size - reserved)..<size].allSatisfy { $0 == 0 }, "\(C.self) was not written to its end")
        }

        @Test func theLibraryWritesEachStructureWholeAndNoFurther() async throws {
            try await OnEngine.run { on in
                let p = try #require(on.handle.rawForTests)
                let main = try await on.running("sizes")
                try on.handle.show(PresenterView(computer: main))
                try await on.until("the record is read") { ((try? on.handle.feedMeta(host: 0, computer: main))?.lines ?? 0) > 0 }
                fills(RavineVersions.self, reserved: 56) { ravine_presenter_poll_versions(p, $0) }
                fills(RavineFeedMeta.self, reserved: 1) { ravine_presenter_feed_meta(p, 0, main, $0) }
                var asked = RavineGrainReq()
                asked.computer = main
                asked.t1_ns = .max
                var length = 0
                fills(RavineGrainCol.self, count: 3, reserved: 7) { ravine_presenter_grain_project(p, &asked, $0, 3, &length) }
                #expect(length == 3)
                #expect(try on.engine.command(#"record \#(main) fact model_call {"model":"m"}"#) == "ok")
                try await on.until("the line is counted") {
                    (try? on.handle.stratumCounts(host: 0, computer: main, nowNs: PresenterHandleTests.now()).counts.ofKind[0]) == 1
                }
                fills(RavineStratumCounts.self, reserved: 6) { ravine_presenter_stratum_counts(p, 0, main, PresenterHandleTests.now(), $0, nil, 0, &length) }
                #expect(length == 1)
                var counts = RavineStratumCounts()
                // The name is short, so its memory ends in zeros.
                fills(RavineApertureParticle.self, reserved: 100) { ravine_presenter_stratum_counts(p, 0, main, PresenterHandleTests.now(), &counts, $0, 1, &length) }
                let cp = try await on.checkpoint(main)
                try await on.until("the receipt is cut") { (try? on.handle.receiptAperture(host: 0, computer: main, from: 0, to: cp).slots.count) ?? 0 > 0 }
                fills(RavineReceiptSlot.self, reserved: 4) { ravine_presenter_receipt_aperture(p, 0, main, 0, cp, &counts, $0, 1, &length) }
            }
        }

        /// The numbers this side names are those of the header.
        @Test func theNumbersAreTheHeaders() {
            let topics: [(PresenterTopics, RavineTopic)] = [
                (.fleet, RAVINE_TOPIC_FLEET), (.projection, RAVINE_TOPIC_PROJECTION), (.actions, RAVINE_TOPIC_ACTIONS),
                (.record, RAVINE_TOPIC_RECORD), (.history, RAVINE_TOPIC_HISTORY), (.aux, RAVINE_TOPIC_AUX), (.jobs, RAVINE_TOPIC_JOBS),
            ]
            for (topic, of) in topics { #expect(topic.rawValue == UInt64(of.rawValue)) }
            #expect(topics.reduce(0) { $0 | $1.0.rawValue } == 127)
            #expect(PresenterQuitMode.allCases.map(\.raw) == [0, 1, 2])
            #expect(Int(RAVINE_BUFFER_TOO_SMALL.rawValue) == 1012)
            #expect(PresenterHandle.bufferMax == 64 * 1024 * 1024)
        }
    }
}
