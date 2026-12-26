import BerryCore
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

    init(_ original: TableDesign, createsTable: Bool = false) {
        self.original = original
        self.createsTable = createsTable
        design = original
    }

    /// Starts over from `design`, the table as it is now.
    func restart(from design: TableDesign) {
        original = design
        self.design = design
        acknowledgedDrops = []
        acknowledgedConversions = []
    }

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
