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
        .typeMissing, .columnIsGenerated, .columnUnreadable, .columnHas("SPARSE"), .columnHas("sql_mode = ORACLE"), .checkNamesColumn, .columnKept(by: "sp_bindrule"),
        .primaryKeyChanged, .renameCycle(["a", "b"]), .indexRenamed, .indexHas([]), .indexHas(["NULLS NOT DISTINCT"]), .usesRemovedColumn("gone"), .referencesDroppedTable("gone"), .foreignKeyAdded,
        .foreignKeyChanged, .foreignKeyRemoved, .foreignKeyUnread, .foreignKeyHas("PERIOD"),
        .keyUnread, .keyHas(["DEFERRABLE"]), .keyReferenced(by: ["lines"]), .numbersRows("id"), .exclusionConstraint, .checkUnread,
        .checkOfColumn, .checkHas(["NOT VALID"]), .checkHas(["sql_mode = ORACLE"]),
        .tableIsVirtual, .tableUnreadable, .temporaryObject, .numbersItself("id"), .usesNewColumn("new"), .usesTakenName("lines"),
        .removedBesideCopy,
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

    /// Two ticks are missing, then one, then none.
    @Test func aMissingTickIsAskedFor() throws {
        let review = AlterationReview(droppedColumns: ["b"], convertedColumns: ["c"])
        let hint = try #require(review.missingTicks(acknowledging: [], conversions: []))
        #expect(review.missingTicks(acknowledging: ["b"], conversions: []) == hint)
        #expect(review.missingTicks(acknowledging: [], conversions: ["c"]) == hint)
        #expect(review.missingTicks(acknowledging: ["b"], conversions: ["c"]) == nil)
        let vietnamese = review.missingTicks(acknowledging: [], conversions: [], bundle: try bundle("vi"))
        #expect(vietnamese != review.missingTicks(acknowledging: [], conversions: [], bundle: try bundle("en")))
    }

    /// Review Changes would stay unavailable after the tick.
    @Test func noTickIsAskedForWhereItDoesNotHelp() {
        var blocked = AlterationReview(droppedColumns: ["b"])
        blocked.blocked = [BlockedEdit(subject: .table, name: "t", reason: .tableMoved)]
        #expect(blocked.missingTicks(acknowledging: [], conversions: []) == nil)
        var unsaved = AlterationReview(droppedColumns: ["b"])
        unsaved.unsavedGrid = "t"
        #expect(unsaved.missingTicks(acknowledging: [], conversions: []) == nil)
        #expect(AlterationReview().missingTicks(acknowledging: [], conversions: []) == nil)
    }

    /// In English a missing entry reads the same as a present one, so the
    /// messages are compared with the Vietnamese ones.
    @Test(arguments: [BlockedEdit.Subject.column(UUID()), .index(UUID()), .foreignKey(UUID()), .primaryKey, .check(UUID())])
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
        let risky = PlannedStatement(sql: "x", risks: [
            .indexRebuild, .nonTransactional, .valuesConverted(column: "a"), .valuesReplaced(column: "a"), .foreignKeyGap, .tableRenamed,
            .tableRewritten, .sequenceKept(column: "a"),
        ])
        let vietnamese = alterationWarnings(for: [risky, risky], bundle: try bundle("vi"))
        #expect(vietnamese.count == 8)
        #expect(Set(vietnamese).isDisjoint(with: alterationWarnings(for: [risky], bundle: try bundle("en"))))
        // A dropped column has its own checkbox.
        #expect(alterationWarnings(for: [PlannedStatement(sql: "x", risks: [.dataLoss(column: "a")])]).isEmpty)
    }

    @Test func rightsStayWithTheOldNameOnMySQL() throws {
        let renamed = [PlannedStatement(sql: "x", risks: [.tableRenamed])]
        let vietnamese = alterationWarnings(for: renamed, driver: .mysql, bundle: try bundle("vi"))
        #expect(vietnamese.count == 2)
        #expect(Set(vietnamese).isDisjoint(with: alterationWarnings(for: renamed, driver: .mysql, bundle: try bundle("en"))))
        for driver in [DriverID.postgres, .sqlserver, .sqlite] {
            #expect(alterationWarnings(for: renamed, driver: driver).count == 1)
        }
        #expect(alterationWarnings(for: [PlannedStatement(sql: "x", risks: [.indexRebuild])], driver: .mysql).count == 1)
    }

    /// PostgreSQL and SQLite name what uses the column, or refuse.
    @Test func viewsAreMentionedWhereTheServerDoesNotCheckThem() throws {
        let table = TableRef(name: "orders")
        let old = ColumnSpec(name: "a", type: "int"), wider = ColumnSpec(name: "a", type: "bigint")
        let renamed = ColumnSpec(name: "b", type: "bigint")
        func warnings(_ change: SchemaChange, _ driver: DriverID, _ language: String = "en") throws -> [String] {
            alterationWarnings(for: [PlannedStatement(sql: "x", changes: [change])], driver: driver, bundle: try bundle(language))
        }
        let losing: [SchemaChange] = [
            .dropColumn(table, old), .renameColumn(table, from: "a", to: "b"), .alterColumn(table, from: old, to: renamed),
        ]
        for change in losing {
            for driver in [DriverID.mysql, .sqlserver] {
                let said = try warnings(change, driver)
                let translated = try warnings(change, driver, "vi")
                #expect(said.count == 1 && said != translated)
            }
            for driver in [DriverID.postgres, .sqlite, .libsql] { #expect(try warnings(change, driver).isEmpty) }
        }
        #expect(try warnings(.alterColumn(table, from: old, to: wider), .mysql).isEmpty)
    }

    /// A unique index that goes with the column is named beside the tick and
    /// in the review, with what the table accepts without it.
    @Test func whatGoesWithAColumnIsSaid() throws {
        let kinds = ColumnDependent.Kind.allCases
        func dependents(_ outcome: ColumnDependent.Outcome, isCertain: Bool) -> [ColumnDependent] {
            kinds.map { ColumnDependent(column: "gone", kind: $0, name: "x_\($0.rawValue)", outcome: outcome, isCertain: isCertain) }
        }
        let table = TableRef(name: "orders")
        let english = try bundle("en"), vietnamese = try bundle("vi")
        func notes(_ dependents: [ColumnDependent]?, _ bundle: Bundle) -> [String] {
            removedColumnNotes(RemovedColumnUses(table: table, column: "gone", dependents: dependents), column: "gone", bundle: bundle)
        }
        for isCertain in [true, false] {
            for outcome in [ColumnDependent.Outcome.removed, .refused] {
                let some = dependents(outcome, isCertain: isCertain)
                let said = notes(some, english), translated = notes(some, vietnamese)
                #expect(said.count == (outcome == .removed ? 4 : 1))
                #expect(Set(said).isDisjoint(with: translated))
                for text in [said[0], translated[0]] {
                    let column = try #require(text.range(of: "gone"))
                    #expect(some.allSatisfy { text[column.upperBound...].contains($0.name) })
                }
            }
        }
        #expect(notes(nil, english).count == 1 && notes(nil, english) != notes(nil, vietnamese))
        for outcome in [ColumnDependent.Outcome.unsettled, .broken] {
            let some = dependents(outcome, isCertain: false)
            #expect(notes(some, english).count == 1 && notes(some, english) != notes(some, vietnamese))
        }
        // A check without a column left has nothing to refuse.
        var check = ColumnDependent(column: "gone", kind: .constraint, name: "positive", outcome: .removed)
        #expect(notes([check], english).count == 2)
        check.losesRule = false
        #expect(notes([check], english) == [#"Removed together with column "gone": constraint "positive"."#])
        let index = ColumnDependent(column: "gone", kind: .uniqueIndex, name: "one_active", outcome: .removed)
        #expect(notes([index], english) == [
            #"Removed together with column "gone": unique index "one_active"."#,
            "Without its unique index the table accepts duplicate values that it refuses now.",
        ])

        // Hundreds of partitions are summed up, and those that keep rows out
        // are named first.
        let partitions = (1...300).map { number -> ColumnDependent in
            var local = ColumnDependent(column: "gone", kind: number == 300 ? .uniqueIndex : .index, name: "i\(number)", outcome: .removed)
            local.table = "orders_\(number)"
            return local
        }
        let summed = try #require(notes([index] + partitions, english).first)
        #expect(summed == #"Removed together with column "gone": unique index "one_active", unique index "i300" (orders_300), "#
            + #"index "i1" (orders_1), index "i2" (orders_2), index "i3" (orders_3), index "i4" (orders_4), "#
            + "295 more in partitions and child tables.")
        #expect(notes(partitions, vietnamese).first?.contains("295 đối tượng khác") == true)

        let uses = RemovedColumnUses(table: table, column: "gone", dependents: [index])
        let warnings = alterationWarnings(for: [PlannedStatement(sql: "x", risks: [.dataLoss(column: "gone"), .columnUsed(uses)])], bundle: english)
        #expect(warnings.first == #"Removed together with column "orders.gone": unique index "one_active"."#)
        // The sheet tells its warnings apart by their text.
        let second = ColumnDependent(column: "code", kind: .uniqueIndex, name: "folded", outcome: .removed)
        let others = RemovedColumnUses(table: table, column: "code", dependents: [second])
        let both = alterationWarnings(for: [PlannedStatement(sql: "x", risks: [.columnUsed(uses), .columnUsed(others)])], bundle: english)
        #expect(both == [
            #"Removed together with column "orders.code": unique index "folded"."#,
            "Without its unique index the table accepts duplicate values that it refuses now.",
            #"Removed together with column "orders.gone": unique index "one_active"."#,
        ])
        let review = AlterationReview(droppedColumns: ["gone"], columnUses: [uses])
        #expect(review.notes(ofRemoving: "gone").count == 2 && review.notes(ofRemoving: "kept").isEmpty)
    }

    @Test func aCopiedTableIsExplainedFirst() throws {
        let planned = [
            PlannedStatement(sql: "INSERT", risks: [.valuesConverted(column: "a"), .rowsNumbered(column: "a")]),
            PlannedStatement(sql: "DROP", risks: [.tableCopied]),
        ]
        let english = alterationWarnings(for: planned, driver: .sqlite, bundle: try bundle("en"))
        let vietnamese = alterationWarnings(for: planned, driver: .sqlite, bundle: try bundle("vi"))
        #expect(english.count == 3 && vietnamese.count == 3 && Set(english).isDisjoint(with: vietnamese))
        #expect(english.first?.contains("backup") == true && english.first?.contains("ANALYZE") == true)
        #expect(english[1].contains("0123") && english[1].contains("last digits") && english[2].contains("rowid"))
    }

    @Test func everyReasonACopyFailedForIsTranslated() throws {
        let failures: [TableRebuildError] = [
            .transactionOpen, .settingIgnored("foreign_keys"), .nullValues(column: "a", table: "t"),
            .rowsMissing(table: "t", before: 3, after: 2), .brokenKey(table: "t", parent: "p", rows: 4), .tableRemoved("t"),
        ]
        for failure in (failures as [any Error]) + [DatabaseLockedError()] {
            let english = writeFailureMessage(failure, bundle: try bundle("en"))
            let vietnamese = writeFailureMessage(failure, bundle: try bundle("vi"))
            #expect(english != vietnamese && english.contains("Nothing was changed"), "\(failure)")
        }
        let counted = writeFailureMessage(TableRebuildError.rowsMissing(table: "t", before: 3, after: 2), bundle: try bundle("en"))
        #expect(counted.contains("has 2 rows instead of 3"))
    }

    @Test func refusalsAreTranslated() throws {
        let vietnamese = try bundle("vi")
        let changed = TableChangedError(table: TableRef(name: "orders"))
        #expect(writeFailureMessage(changed, bundle: vietnamese).contains("Bảng \"orders\""))
        let unchecked = writeFailureMessage(UncheckedObjectsError(objects: (1...30).map { "view v\($0)" }), bundle: vietnamese)
        #expect(unchecked.hasPrefix("Máy chủ này") && unchecked.hasSuffix("view v9, view v10, …"))
        let blocked = BlockedEditsError(edits: [BlockedEdit(subject: .table, name: "orders", reason: .tableMoved)])
        #expect(writeFailureMessage(blocked, bundle: vietnamese).hasPrefix("Chưa hỗ trợ"))
    }
}
