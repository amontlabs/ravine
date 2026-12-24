import Foundation
import RavineAppCore
import RavineClient

/// A receipt can contain several records whose sequence numbers each start at one.
struct LatestFirstRecordIndex: Sendable {
    private let slices: [RecordScope: Range<Int>]
    private let newestScopes: [RecordScope]

    init<C: RandomAccessCollection>(lines: C) where C.Element == RecordLine, C.Index == Int {
        var slices: [RecordScope: Range<Int>] = [:]
        var scopes: [RecordScope] = []
        var start = lines.startIndex
        while start < lines.endIndex {
            let scope = lines[start].computer
            var end = start + 1
            while end < lines.endIndex, lines[end].computer == scope { end += 1 }
            slices[scope] = start..<end
            scopes.append(scope)
            start = end
        }
        self.slices = slices
        newestScopes = scopes.reversed()
    }

    func displayRow<C: RandomAccessCollection>(_ id: RecordLineID, in lines: C) -> Int?
    where C.Element == RecordLine, C.Index == Int {
        guard let slice = slices[id.scope],
              let row = LatestFirstIndex.binarySearchDisplayRow(seq: id.seq, in: lines[slice])
        else { return nil }
        return LatestFirstIndex.displayIndex(
            forStorageIndex: slice.upperBound - 1 - row, count: lines.endIndex, base: lines.startIndex)
    }
}

/// Positions in one append-only run let the table compare snapshots even when the middle
/// snapshots arrived during a scroll and were never displayed.
struct LatestFirstRevision: Sendable {
    let generation: Int
    let end: Int
}
