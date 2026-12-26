import AppKit

/// The table of a grid. It takes Undo and Redo of the Edit menu for the edits
/// staged on its rows.
///
/// The menu sends them to whatever has the keyboard. While a cell is being
/// edited that is the text in it, whose steps the window keeps, so the table
/// does not answer then. Neither does a grid without edits, such as a plan:
/// it would switch off the steps of whoever comes after it.
final class GridTableView: NSTableView, NSMenuItemValidation {
    weak var staging: GridEditStaging?

    private var takesUndo: Bool {
        guard staging != nil, let window else { return false }
        return !GridEditStaging.isEditingCell(in: window)
    }

    override func responds(to selector: Selector!) -> Bool {
        if selector == #selector(undo(_:)) || selector == #selector(redo(_:)) {
            // The menu asks on the main thread, which the declaration of this
            // function does not say.
            return Thread.isMainThread && MainActor.assumeIsolated { takesUndo }
        }
        return super.responds(to: selector)
    }

    /// Opens a cell for editing.
    var onOpenCell: ((_ row: Int, _ column: Int) -> Void)?
    /// The column Return opens: the one clicked or edited last. The action of
    /// the table sets it, as a table that overrides `mouseDown(with:)` falls
    /// back to tracking loops:
    /// https://developer.apple.com/documentation/technotes/tn3212-adopting-gesture-recognizers-for-sidecar-touch-support
    var lastColumn = 0

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let isPlain = event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])
        guard isReturn, isPlain, staging != nil, selectedRow >= 0, let onOpenCell else { return super.keyDown(with: event) }
        onOpenCell(selectedRow, lastColumn < numberOfColumns ? lastColumn : 0)
    }

    @objc func undo(_ sender: Any?) { staging?.undo() }
    @objc func redo(_ sender: Any?) { staging?.redo() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            item.title = staging?.undoName.map { L("Undo \($0)") } ?? L("Undo")
            return staging?.undoName != nil
        case #selector(redo(_:)):
            item.title = staging?.redoName.map { L("Redo \($0)") } ?? L("Redo")
            return staging?.redoName != nil
        default:
            return validateUserInterfaceItem(item)
        }
    }

    /// Scrolls to `place` and selects its row, so that what changed can be
    /// seen. The grid then has the keyboard, and with it Undo, unless a text
    /// is being typed somewhere.
    func show(_ place: GridEditStaging.Place) {
        guard numberOfRows > 0 else { return }
        let row = min(place.row, numberOfRows - 1)
        selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        scrollRowToVisible(row)
        if tableColumns.indices.contains(place.column) { scrollColumnToVisible(place.column) }
        if let window, !(window.firstResponder is NSText) { window.makeFirstResponder(self) }
    }
}
