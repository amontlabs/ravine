import Foundation
import RavineAppCore
import RavineClient

/// The row of the list of computers the arrow keys are on. It names a computer by its id, so a
/// computer added or dropped while the list is open never moves it onto another row.
enum SwitcherCursor: Equatable {
    case computer(UInt64)
    case newComputer

    /// The rows in the order shown: the computers, then the row that makes one.
    static func rows(_ ids: [UInt64]) -> [SwitcherCursor] {
        ids.map(SwitcherCursor.computer) + [.newComputer]
    }

    /// `delta` rows on from `cursor`, stopping at the first and last rows. With no cursor, or one
    /// on a computer no longer listed, down goes to the first row and up to the last.
    static func move(_ cursor: SwitcherCursor?, delta: Int, in ids: [UInt64]) -> SwitcherCursor {
        let rows = rows(ids)
        guard let cursor, let index = rows.firstIndex(of: cursor) else {
            return delta > 0 ? rows[0] : rows[rows.count - 1]
        }
        return rows[min(max(index + delta, 0), rows.count - 1)]
    }

    /// This cursor once the list shows `ids`: on its computer while that computer is listed,
    /// and `nil` once it was dropped, so Return opens nothing the person did not pick.
    func reconciled(with ids: [UInt64]) -> SwitcherCursor? {
        guard case .computer(let id) = self, !ids.contains(id) else { return self }
        return nil
    }
}
