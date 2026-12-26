import RavineClient

/// A page of a record as it was read last, with a number that is another each time the page holds something else.
public struct RecordPageRead: Sendable {
    public let page: PresenterRecordPage
    public let generation: UInt64
}

/// The pages of records read last, each read again only once something in it changed: a page holds up to all the
/// lines the app keeps of a record, and all of a window that lists it asks for it each time it is drawn.
///
/// The records of every host move on together (`PresenterBridge.recordContentVersion`). When they did, a page is
/// asked for with none of its lines. What is then said of it, with the log versions of the records it is read
/// from, tells whether its lines are others: a log version alone does not move for older lines, which come from
/// the disk, but the count of those held does.
@MainActor
final class RecordPages {
    struct Key: Hashable {
        let host: UInt32
        let history: String?
        let window: PresenterRecordWindow
    }

    /// What tells one content of a page from another.
    private struct Mark: Equatable {
        let logs: [UInt64]
        let isRead: Bool, code: RavineErrorCode?, held: Int, mayLackLines: Bool, totalLines: UInt64, totalReports: UInt64
        let disk: PresenterRecordPage.Disk
        let receiptStatus: PresenterReceiptStatus?, needsComputer: UInt64?, segments: [PresenterReceiptSegment]

        init(_ page: PresenterRecordPage, logs: [UInt64]) {
            self.logs = logs
            (isRead, code, held, mayLackLines) = (page.isRead, page.code, page.held, page.mayLackLines)
            (totalLines, totalReports, disk) = (page.totalLines, page.totalReports, page.disk)
            (receiptStatus, needsComputer, segments) = (page.receiptStatus, page.needsComputer, page.segments)
        }
    }

    private struct Kept {
        let key: Key
        let read: RecordPageRead
        let mark: Mark
        var version: UInt64
    }

    /// The record of a computer as it goes on and what its filter leaves of it, or both of a receipt: a page can be
    /// several megabytes.
    private static let most = 4

    /// The one used last at the end.
    private var kept: [Kept] = []
    private var generation: UInt64 = 0

    func forget() { kept = [] }

    /// The page of `key`, whose records stand at `version`. `logs` are the log versions of the records of
    /// computers. One that cannot be read is not kept.
    func page(
        _ key: Key, at version: UInt64,
        read: (PresenterRecordWindow) throws(RavineError) -> PresenterRecordPage,
        logs: ([UInt64]) -> [UInt64]
    ) throws(RavineError) -> RecordPageRead {
        // The log versions are read before the lines: a line that comes in between is then taken for one not read
        // yet, and never for one already here.
        func marked(_ window: PresenterRecordWindow, _ computers: [UInt64]) throws(RavineError) -> (PresenterRecordPage, Mark) {
            let logs = logs(computers), page = try read(window)
            return (page, Mark(page, logs: logs))
        }
        let computers: [UInt64]
        if let at = kept.firstIndex(where: { $0.key == key }) {
            var found = kept.remove(at: at)
            computers = Self.computers(of: found.read.page, key)
            var isSame = found.version == version
            if !isSame {
                var alone = key.window
                alone.count = 0
                isSame = try marked(alone, computers).1 == found.mark
            }
            if isSame {
                found.version = version
                kept.append(found)
                return found.read
            }
        } else {
            computers = [key.window.computer]
        }
        var (page, mark) = try marked(key.window, computers)
        // Which records a receipt is read from is known once it is read.
        let all = Self.computers(of: page, key)
        if all != computers { (page, mark) = try marked(key.window, all) }
        generation &+= 1
        let read = RecordPageRead(page: page, generation: generation)
        kept.append(Kept(key: key, read: read, mark: mark, version: version))
        if kept.count > Self.most { kept.removeFirst() }
        return read
    }

    private static func computers(of page: PresenterRecordPage, _ key: Key) -> [UInt64] {
        page.segments.isEmpty ? [key.window.computer] : page.segments.map(\.computer)
    }
}
