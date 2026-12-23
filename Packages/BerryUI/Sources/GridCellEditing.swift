import AppKit

extension GridEditStaging {
    /// Stages the text of the cell being edited in `window`, if one is, and
    /// then goes on with `next`, for a step that is about every tab. Without
    /// a cell in editing `next` runs before this returns.
    static func endAnyCellEditing(in window: NSWindow?, then next: @escaping @MainActor () -> Void) {
        guard let window, let table = tableEditingCell(in: window) else { return next() }
        window.makeFirstResponder(table)
        // After the turn on which the grid stages the text, as below.
        DispatchQueue.main.async { next() }
    }

    /// The table whose cell is being edited in `window`.
    private static func tableEditingCell(in window: NSWindow) -> NSView? {
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
              // `NSTextField` is not declared as an `NSTextViewDelegate`, so the
              // compiler takes a direct cast for one that always fails.
              let cell = (editor.delegate as AnyObject?) as? EditableCellField
        else { return nil }
        var table = cell.superview
        while let view = table, !(view is NSTableView) { table = view.superview }
        return table
    }

    /// Stages the text of the cell being edited in `window`, if one is, and
    /// then opens the review with `review`. A shortcut and a click on a SwiftUI
    /// button leave the cell in editing, so its text would be missing from the
    /// review and be staged only after the save, when its row can be another
    /// one.
    ///
    /// When the text is refused no review opens, and `editError` says why.
    func endCellEditing(in window: NSWindow?, then review: @escaping @MainActor () -> Void) {
        guard let window, let table = Self.tableEditingCell(in: window) else { return review() }
        // An earlier refusal says nothing about this text.
        editError = nil
        window.makeFirstResponder(table)
        // The grid stages the text on the next turn of the main queue
        // (`controlTextDidEndEditing`), so this turn comes after it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.editError == nil else { return }
            review()
        }
    }
}
