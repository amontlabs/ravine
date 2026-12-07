import RavineClient

public enum PrependDelta: Equatable, Sendable {
    case none
    case prepend(newCount: Int, evictedFromEnd: Int)
    case fullReload
}

/// Index arithmetic for newest-first rows over oldest-first storage. `base` is the index of
/// the first retained element and `count` is the storage count, including its evicted prefix.
public enum LatestFirstIndex: Sendable {
    public static func displayIndex(forStorageIndex index: Int, count: Int, base: Int) -> Int {
        precondition(index >= base && index < count)
        return count - 1 - index
    }

    public static func storageIndex(forDisplayRow row: Int, count: Int, base: Int) -> Int {
        precondition(row >= 0 && row < count - base)
        return count - 1 - row
    }

    public static func binarySearchDisplayRow<C: RandomAccessCollection>(
        seq: UInt64, in lines: C, base: Int? = nil
    ) -> Int? where C.Element == RecordLine, C.Index == Int {
        var low = base ?? lines.startIndex
        var high = lines.endIndex
        while low < high {
            let mid = low + (high - low) / 2
            let found = lines[mid].seq
            if found == seq { return lines.endIndex - 1 - mid }
            if found < seq { low = mid + 1 }
            else { high = mid }
        }
        return nil
    }

    /// Determines row changes for a numbered tail append, with possible prefix eviction.
    /// The caller uses a full reload for edits of existing rows or a sparse old record whose
    /// first and last numbers do not describe its count.
    public static func prependDelta<C: RandomAccessCollection>(
        oldFirstSeq: UInt64?, oldLastSeq: UInt64?, newLines: C
    ) -> PrependDelta where C.Element == RecordLine {
        guard let oldFirstSeq, let oldLastSeq, oldFirstSeq <= oldLastSeq else {
            return oldFirstSeq == nil && oldLastSeq == nil && newLines.isEmpty ? .none : .fullReload
        }
        guard let first = newLines.first?.seq, let last = newLines.last?.seq,
              first >= oldFirstSeq, first <= oldLastSeq, last >= oldLastSeq, last >= first,
              last - first == UInt64(newLines.count - 1)
        else { return .fullReload }
        let appended = last - oldLastSeq
        let evicted = first - oldFirstSeq
        guard let evictedCount = Int(exactly: evicted),
              newLines[newLines.index(newLines.endIndex, offsetBy: -1 - Int(appended))].seq == oldLastSeq
        else { return .fullReload }
        if appended == 0 && evicted == 0 { return .none }
        return .prepend(newCount: Int(appended), evictedFromEnd: evictedCount)
    }
}
