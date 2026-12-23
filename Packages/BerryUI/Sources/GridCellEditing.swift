import AppKit

extension GridEditStaging {
    /// Stages the text of the cell being edited in `window`, if one is, and
    /// then opens the review with `review`. A shortcut and a click on a SwiftUI
    /// button leave the cell in editing, so its text would be missing from the
    /// review and be staged only after the save, when its row can be another
    /// one.
    ///
    /// When the text is refused no review opens, and `editError` says why.
    func endCellEditing(in window: NSWindow?, then review: @escaping @MainActor () -> Void) {
        guard let window, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
              // `NSTextField` is not declared as an `NSTextViewDelegate`, so the
              // compiler takes a direct cast for one that always fails.
              let cell = (editor.delegate as AnyObject?) as? EditableCellField
        else { return review() }
        var table = cell.superview
        while let view = table, !(view is NSTableView) { table = view.superview }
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
