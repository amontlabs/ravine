import AppKit

/// Shows the rows of one lens at a time, over the inspector its owner places.
///
/// Each lens keeps a table of its own, with its place and its selection. Only the table of the
/// lens shown is in the view tree: the table of any other lens draws nothing, scrolls nothing
/// and reads nothing until its lens is shown again.
final class LensView: Pane {
    /// The person chose a row of the lens shown, or the selected row left its list.
    var onSelect: ((RowID?) -> Void)?
    var onActivate: ((RowID) -> Void)?
    /// A link of the inspector.
    var onOpen: ((RowID) -> Void)?

    let inspector = Inspector()
    private var shown: AnyObject?
    private var tables: [(lens: AnyObject, table: RowTable)] = []

    /// The table of the lens shown.
    var table: RowTable? { tables.first { $0.lens === shown }?.table }

    init() {
        super.init(background: .e1)
        inspector.onOpen = { [weak self] in self?.onOpen?($0) }
    }

    /// Shows the table of `lens`, whose list VoiceOver reads as `label`. The table of the lens shown before
    /// leaves the view tree, and the keyboard goes with the lens when its list had it.
    @discardableResult
    func show(_ lens: AnyObject, label: String, identifier: String? = nil) -> RowTable {
        if let table, lens === shown { return table }
        let before = table, hadKeyboard = before.map { window?.firstResponder === $0.table } ?? false
        shown = lens
        let next = table ?? make(for: lens, label: label, identifier: identifier)
        pin(next)
        if hadKeyboard { window?.makeFirstResponder(next.table) }
        before?.leaveShell()
        return next
    }

    private func make(for lens: AnyObject, label: String, identifier: String?) -> RowTable {
        let table = RowTable(label: label, identifier: identifier)
        table.onSelect = { [weak self, weak table] in if let self, table === self.table { onSelect?($0) } }
        table.onActivate = { [weak self] in self?.onActivate?($0) }
        tables.append((lens, table))
        return table
    }
}
