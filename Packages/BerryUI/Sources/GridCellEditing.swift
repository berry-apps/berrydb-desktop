import AppKit

extension GridEditStaging {
    /// Stages the text of the cell being edited in `window`, if one is, and
    /// then goes on with `next`, for a step that is about every tab. Without
    /// a cell in editing `next` runs before this returns.
    static func endAnyCellEditing(in window: NSWindow?, then next: @escaping @MainActor () -> Void) {
        guard let window, isEditingCell(in: window) else { return next() }
        if let input = openInput(in: window) {
            // A text that was refused before and not changed since is given up,
            // or the step could never be taken.
            if input.model.problem != nil {
                input.close(.cancelled)
            } else if input.model.finish() {
                input.close(.accepted)
            }
            return next()
        }
        leaveCell(in: window)
        // After the turn on which the grid stages the text, as below.
        DispatchQueue.main.async { next() }
    }

    /// True while the text of a cell is staged for a step that follows, and not
    /// because the user left the cell.
    private(set) static var isEndingCellEditing = false

    private static func leaveCell(in window: NSWindow) {
        isEndingCellEditing = true
        defer { isEndingCellEditing = false }
        window.makeFirstResponder(tableEditingCell(in: window))
    }

    private static func openInput(in window: NSWindow) -> CellInputPopover? {
        CellInputPopover.open.flatMap { $0.belongs(to: window) ? $0 : nil }
    }

    static func isEditingCell(in window: NSWindow) -> Bool { editedCell(in: window) != nil || openInput(in: window) != nil }

    /// Whether a cell of `window` is being edited and its text is not what
    /// the grid drew there.
    static func hasUnstagedCellText(in window: NSWindow) -> Bool {
        editedCell(in: window).map { $0.text != $0.cell.shownText } ?? openInput(in: window)?.model.hasChanges ?? false
    }

    /// The table whose cell is being edited in `window`.
    private static func tableEditingCell(in window: NSWindow) -> NSView? {
        var table = editedCell(in: window)?.cell.superview
        while let view = table, !(view is NSTableView) { table = view.superview }
        return table
    }

    static func cellInEditing(in window: NSWindow) -> EditableCellField? { editedCell(in: window)?.cell }

    private static func editedCell(in window: NSWindow) -> (cell: EditableCellField, text: String)? {
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
              // `NSTextField` is not declared as an `NSTextViewDelegate`, so the
              // compiler takes a direct cast for one that always fails.
              let cell = (editor.delegate as AnyObject?) as? EditableCellField
        else { return nil }
        return (cell, editor.string)
    }

    /// Stages the text of the cell being edited in `window`, if one is, and
    /// then opens the review with `review`. A shortcut and a click on a SwiftUI
    /// button leave the cell in editing, so its text would be missing from the
    /// review and be staged only after the save, when its row can be another
    /// one.
    ///
    /// When the text is refused no review opens, and `editError` says why.
    func endCellEditing(in window: NSWindow?, then review: @escaping @MainActor () -> Void) {
        guard let window, Self.isEditingCell(in: window) else { return review() }
        // An earlier refusal says nothing about this text.
        editError = nil
        if let input = Self.openInput(in: window) {
            guard input.model.finish() else { return }
            input.close(.accepted)
            return review()
        }
        Self.leaveCell(in: window)
        // The grid stages the text on the next turn of the main queue
        // (`controlTextDidEndEditing`), so this turn comes after it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.editError == nil else { return }
            review()
        }
    }
}
