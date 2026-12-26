import BerryCore
import Foundation
import Observation

/// What a table designer holds that has not been applied. It is kept with the
/// tab: a pane shows only the tab in front, and the views of the others, with
/// their state, are gone.
@MainActor
@Observable
public final class TableDesignDraft {
    /// The table as it is, or for a new table what the designer started with.
    private(set) var original: TableDesign
    let createsTable: Bool
    var design: TableDesign
    /// Whether the review also holds the edits of the other designers.
    var isReviewedTogether = false
    /// Columns whose deletion was ticked, by the name they have in the table.
    var acknowledgedDrops: Set<String> = []
    /// Columns whose conversion was ticked, by the name they get.
    var acknowledgedConversions: Set<String> = []
    /// Whether a diagram changed the design. Its edits are not lost with the
    /// designer then.
    var isHeldByDiagram = false
    /// The ID of the designer's tab in a window of its own, which finds it by
    /// that whatever the table is called later.
    @ObservationIgnored var windowID: String?

    /// Whether `original` is what the statements of the app made of the table,
    /// and not yet a reading of it.
    private(set) var isWorkedOut = false

    /// The same for as long as the draft is there, whatever the table is
    /// called.
    var id: UUID { original.id }

    init(_ original: TableDesign, createsTable: Bool = false) {
        self.original = original
        self.createsTable = createsTable
        design = original
    }

    /// Starts over from `design`, the table as it is now.
    func restart(from design: TableDesign) {
        var design = design
        design.id = id
        original = design
        self.design = design
        isWorkedOut = false
        clearTicks()
    }

    /// Goes on from a later state of the table. `design` has the edits on it.
    /// What was confirmed was confirmed for the table as it was.
    func rebase(original: TableDesign, design: TableDesign, isWorkedOut: Bool = false) {
        self.original = original
        self.design = design
        self.isWorkedOut = isWorkedOut
        clearTicks()
    }

    func clearTicks() {
        acknowledgedDrops = []
        acknowledgedConversions = []
    }

    /// The design without rows that were added and left empty.
    var planned: TableDesign { Self.withoutEmptyRows(design) }

    /// Whether something was entered. A row that was added and left empty is
    /// nothing to lose.
    var hasEdits: Bool { Self.withoutEmptyRows(design) != Self.withoutEmptyRows(original) }

    private static func withoutEmptyRows(_ design: TableDesign) -> TableDesign {
        var design = design
        design.columns.removeAll { $0 == ColumnDesign(id: $0.id) }
        design.indexes.removeAll { $0 == IndexDesign(id: $0.id) }
        design.foreignKeys.removeAll { $0 == ForeignKeyDesign(id: $0.id) }
        design.checks?.removeAll { $0 == CheckDesign(id: $0.id) }
        return design
    }
}
