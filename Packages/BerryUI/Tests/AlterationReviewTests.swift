@testable import BerryCore
import BerryDriverKit
import Foundation
import Testing
@testable import BerryUI

/// What the designer of an existing table says about edits it cannot apply,
/// and when it offers Apply.
@Suite("Alteration review")
struct AlterationReviewTests {
    private static let reasons: [BlockedEdit.Reason] = [
        .unsupportedEngine, .tableMoved, .tableRenamed, .incomplete, .typeChanged, .nullabilityChanged, .defaultChanged,
        .typeMissing, .columnIsGenerated, .columnUnreadable, .columnHas("SPARSE"), .checkNamesColumn,
        .primaryKeyChanged, .renameCycle(["a", "b"]), .indexRenamed, .indexHas([]), .indexHas(["NULLS NOT DISTINCT"]), .usesRemovedColumn("gone"), .referencesDroppedTable("gone"), .foreignKeyAdded,
        .foreignKeyChanged, .foreignKeyRemoved, .foreignKeyUnread, .foreignKeyHas("PERIOD"),
    ]

    private func bundle(_ language: String) throws -> Bundle {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        return try #require(Bundle(path: path))
    }

    @Test func aBlockedEditHoldsBackApply() {
        let original = TableDesign(name: "t", columns: [ColumnDesign(name: "a", type: "int")])
        var edited = original
        edited.columns[0].type = "text"
        edited.columns.append(ColumnDesign(name: "b", type: "int"))
        let review = AlterationReview(plan: TableAlteration(original: original, edited: edited, driver: .postgres).plan)
        #expect(review.blocked.map(\.reason) == [.columnUnreadable])
        #expect(!review.allowsApply(acknowledging: []))
    }

    @Test func everyDroppedColumnHasToBeTicked() {
        let original = TableDesign(name: "t", columns: ["a", "b", "c"].map { ColumnDesign(name: $0, type: "int") })
        var edited = original
        edited.columns.removeLast(2)
        let review = AlterationReview(plan: TableAlteration(original: original, edited: edited, driver: .postgres).plan)
        #expect(review.droppedColumns == ["b", "c"])
        #expect(!review.allowsApply(acknowledging: ["b"]))
        #expect(review.allowsApply(acknowledging: ["b", "c"]))
    }

    @Test func everyConvertedColumnHasToBeTicked() {
        var original = TableDesign(name: "t", columns: [ColumnDesign(name: "a", type: "")])
        original.take([ColumnDefinition(name: "a", type: "text", isNullable: true)])
        var edited = original
        edited.columns[0].type = "integer"
        edited.columns[0].name = "b"
        let review = AlterationReview(plan: TableAlteration(original: original, edited: edited, driver: .postgres).plan)
        #expect(review.convertedColumns == ["b"])
        #expect(!review.allowsApply(acknowledging: ["b"]))
        #expect(review.allowsApply(acknowledging: [], conversions: ["b"]))
    }

    @Test func aRemovedTableHasToBeTickedByName() {
        let table = TableDesign(name: "t", columns: [ColumnDesign(name: "a", type: "int")])
        let original = SchemaDesign(tables: [table])
        let edited = SchemaDesign(tables: [table], dropped: [table.id])
        let review = AlterationReview(plan: TableAlteration(original: original, edited: edited, driver: .postgres).plan)
        #expect(review.droppedTables == ["t"])
        #expect(!review.allowsApply(acknowledging: []))
        #expect(review.allowsApply(acknowledging: [], tables: ["t"]))
    }

    /// In English a missing entry reads the same as a present one, so the
    /// messages are compared with the Vietnamese ones.
    @Test(arguments: [BlockedEdit.Subject.column(UUID()), .index(UUID()), .foreignKey(UUID())])
    func everyReasonIsTranslated(subject: BlockedEdit.Subject) throws {
        let vietnamese = try bundle("vi")
        for reason in Self.reasons {
            let edit = BlockedEdit(subject: subject, name: "a_column", reason: reason)
            let message = blockedEditMessage(edit, bundle: vietnamese)
            #expect(message != blockedEditMessage(edit, bundle: try bundle("en")), "\(reason)")
            if case .usesRemovedColumn(let column) = reason {
                let name = try #require(message.range(of: "a_column"))
                let removed = try #require(message.range(of: column))
                #expect(name.lowerBound < removed.lowerBound)
            }
        }
    }

    @Test(arguments: TableDesign.ValidationError.allCases)
    func everyDesignErrorIsTranslated(error: TableDesign.ValidationError) throws {
        #expect(designErrorMessage(error, bundle: try bundle("vi")) != designErrorMessage(error, bundle: try bundle("en")))
    }

    @Test func warnsOnceAboutEachRisk() throws {
        let risky = PlannedStatement(sql: "x", risks: [.indexRebuild, .nonTransactional, .valuesConverted(column: "a"), .foreignKeyGap, .tableRenamed, .tableRewritten])
        let vietnamese = alterationWarnings(for: [risky, risky], bundle: try bundle("vi"))
        #expect(vietnamese.count == 6)
        #expect(Set(vietnamese).isDisjoint(with: alterationWarnings(for: [risky], bundle: try bundle("en"))))
        // A dropped column has its own checkbox.
        #expect(alterationWarnings(for: [PlannedStatement(sql: "x", risks: [.dataLoss(column: "a")])]).isEmpty)
    }

    @Test func refusalsAreTranslated() throws {
        let vietnamese = try bundle("vi")
        let changed = TableChangedError(table: TableRef(name: "orders"))
        #expect(writeFailureMessage(changed, bundle: vietnamese).contains("Bảng \"orders\""))
        let blocked = BlockedEditsError(edits: [BlockedEdit(subject: .table, name: "orders", reason: .tableMoved)])
        #expect(writeFailureMessage(blocked, bundle: vietnamese).hasPrefix("Chưa hỗ trợ"))
    }
}
