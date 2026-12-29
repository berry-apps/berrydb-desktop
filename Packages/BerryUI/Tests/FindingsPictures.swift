import AppKit
import BerryDriverKit
import BerryDriverTestKit
import BerryStore
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

/// The screen for findings in every state, for a person to look at.
@MainActor
@Suite("Findings pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct FindingsPictures {
    private struct Refused: LocalizedError {
        var errorDescription: String? { "database is locked" }
    }

    private func write(
        _ name: String, _ model: FindingsModel = FindingsModel(), schema: StoredSchemaPanel = .checked,
        production: ProductionOffer? = nil,
        queries: InsightsReport = InsightsReport(insights: [FoundThings.query], workloadSkipped: nil, queries: 12, queriesRead: 12),
        relationships: RelationshipRowsModel = RelationshipRowsModel(), isFocused: Bool = false,
        _ load: @escaping @MainActor () async throws -> FindingsReport?
    ) async throws {
        for (suffix, width) in [("", 900.0), ("-narrow", 320)] {
            try await ViewSnapshot.write(
                "findings-\(name)\(suffix)", size: CGSize(width: width, height: 720), settle: .milliseconds(700),
                prepare: { view in if isFocused { Self.emphasize(view) } },
                FindingsView(
                    model: model, schema: schema, production: production, key: 0, load: { _ in try await load() },
                    loadQueries: { queries }, onReveal: { _ in }, onOpenSQL: { _ in }, relationships: relationships,
                    readRows: { $0.rows(in: FoundThings.shop) }, onDismissQuery: { _ in }, onBringBackQuery: { _ in }, onClose: {}
                )
            )
        }
    }

    private static let many: [Finding] = [
        FoundThings.nearLimit("orders"), FoundThings.likely("orders", "customer", to: "customers"),
        FoundThings.circle(["orders", "bills"]), FoundThings.repeated("orders_a", of: "orders", by: "orders_b"),
    ] + (1...25).map { FoundThings.withoutKey("table_\($0)") }

    @Test func notRead() async throws { try await write("not-read", schema: .showing()) { nil } }

    /// The schema for the first time, its checks, and the schema again while
    /// there is a list.
    @Test func reading() async throws {
        try await write("reading-schema", schema: .showing(isReading: true)) { nil }
        try await write("reading") {
            try await Task.sleep(for: .seconds(60))
            return nil
        }
        let schema = StoredSchemaPanel.showing(checked: FoundThings.day, objects: 3, isReading: true)
        try await write("reading-again", schema: schema) { FoundThings.report(Self.many) }
    }

    /// What people decided about relationships: what counts, and what does not.
    @Test func decided() async throws {
        let entries = [
            FoundThings.decision("orders", "customer", "customers", confirmed: false), FoundThings.decision("orders", "customer", "clients", confirmed: true),
        ]
        let decided = FoundThings.decided(entries, in: FoundThings.shop)
        for filter in [FindingsModel.Filter.open, .answered] {
            let model = FindingsModel()
            model.filter = filter
            try await write("decided-\(filter)", model) { FoundThings.report([FindingsReport.Item](), decided: 1, relationships: decided) }
        }
    }

    /// The panel in the row of a relationship: before the rows are read, while
    /// they are, and with what was counted, also once it is closed.
    @Test func checkingTheRows() async throws {
        let finding = FoundThings.likely("orders", "customer", to: "customers"), place = try #require(RelationshipPlace(finding))
        let asked = try #require(place.rows(in: FoundThings.shop)), stand = ReadingStand(), model = FindingsModel()
        let rows = RelationshipRowsModel(
            canRead: { true }, newReading: { reading, _ in stand.model(of: reading.table, reading.measures) }, dialect: { TestSQLDialect() }
        )
        model.setOpen(.check(.likelyRelationship), true)
        model.setOpen(.finding(finding.id), true)
        @MainActor func write(_ name: String) async throws {
            try await self.write("check-\(name)", model, relationships: rows) { FoundThings.report([finding]) }
        }
        try await write("button")
        rows.openCheck(place, asked, in: .finding(finding.id))
        let reading = try #require(rows.open?.reading)
        reading.load()
        await reading.settle()
        try await write("panel")
        reading.start()
        stand.give(ReadingStand.check(reading.reading, rows: 640_000, withoutParent: 2))
        try await until { await reading.result != nil }
        try await write("running")
        stand.give(ReadingStand.check(reading.reading, rows: 1_290_412, withoutParent: 3, .finished))
        await reading.settle()
        try await write("finished")
        rows.close()
        try await write("closed")
    }

    /// The relationships whose rows nobody has read: the first of many, one
    /// with a count of before, and one with its panel.
    @Test func rowsToCheck() async throws {
        let own = FoundThings.toCheck("orders", isDeclared: false), counted = FoundThings.toCheck("bills")
        let entries = [FoundThings.decision("orders", "customer", "customers", confirmed: true)]
        var report = FoundThings.report([FindingsReport.Item](), relationships: FoundThings.decided(entries, in: FoundThings.shop))
        report.rowsToCheck = RowsToCheck(
            items: [own] + (1...23).map { FoundThings.toCheck("table_\($0)", rows: Int64($0) * 4_200) } + [FoundThings.toCheck(FoundThings.longName), counted], neverCounted: 25
        )
        let stand = ReadingStand(), model = FindingsModel(), place = RelationshipPlace(own), row = FindingsModel.RowID.toCheck(place)
        let rows = RelationshipRowsModel(
            canRead: { true }, newReading: { reading, _ in stand.model(of: reading.table, reading.measures) }, dialect: { TestSQLDialect() }
        )
        let evidence = Evidence(count: .exact, source: .query, readAt: FoundThings.day, rowsRead: 12)
        rows.known.note(RelationshipCheck(key: counted.subject.key, rows: 12, withoutParent: 0, evidence: evidence), of: counted.subject)
        model.canReadRows = { true }
        @MainActor func write(_ name: String) async throws {
            let shown = report
            try await self.write("rows-\(name)", model, relationships: rows) { shown }
        }
        try await write("to-check")
        model.setOpen(row, true)
        try await write("to-check-open")
        let asked = try #require(place.rows(in: FoundThings.shop))
        rows.openCheck(place, asked, in: row)
        let reading = try #require(rows.open?.reading)
        reading.load()
        await reading.settle()
        try await write("to-check-panel")
        rows.close()
        model.setOpen(row, false)
        report.rowsToCheck = RowsToCheck(items: [FoundThings.toCheck(FoundThings.longName), counted], neverCounted: 1)
        try await write("few-to-check")
    }

    @Test func nothingFound() async throws {
        let skipped = InsightsReport(insights: [], workloadSkipped: .sessionHoldsHiddenState, queries: 0, queriesRead: 0)
        try await write("nothing-found", queries: skipped) {
            FoundThings.report([Finding]())
        }
    }

    @Test func partOfTheDatabase() async throws {
        let nothing = [FindingsReport.Item]()
        try await write("part-of-the-database") { FoundThings.report(nothing, seesEverything: false, schemas: ["audit", "shop"]) }
        let empty = StoredSchemaPanel.showing(checked: FoundThings.day, objects: 0)
        try await write("without-tables", schema: empty) {
            FindingsReport(items: [], ran: [], schemaReadAt: FoundThings.day, isWithoutTables: true, seesEverything: false)
        }
    }

    @Test func found() async throws {
        let model = FindingsModel(), items = Self.many.map { FindingsReport.Item(finding: $0) }
        let report = FoundThings.report(items, waiting: IndexesWaiting(indexes: 212, daysWatched: 3))
        try await write("many", model) { report }
        for row in [FindingsModel.RowID.finding(Self.many[0].id), .check(.indexRepeated), .finding(Self.many[3].id), .queries] {
            model.setOpen(row, true)
        }
        try await write("many-open", model) { report }
    }

    @Test func withoutARight() async throws {
        let model = FindingsModel()
        model.setOpen(.unchecked, true)
        let gaps = [
            FindingGap(check: .keyNearLimit, reason: .missingRight("USAGE ON SEQUENCE"), tables: 12),
            FindingGap(check: .indexIdle, reason: .missingRight("VIEW SERVER STATE")),
            FindingGap(check: .upkeepBehind, reason: .engineHasNone),
        ]
        try await write("without-a-right", model) { FoundThings.report(Self.many, gaps: gaps) }
    }

    @Test func sqlite() async throws {
        let model = FindingsModel()
        model.setOpen(.unchecked, true)
        let items = [FindingsReport.Item(finding: FoundThings.withoutKey("logs", in: nil))]
        try await write("sqlite", model) { FoundThings.report(items, gaps: FoundThings.sqliteGaps, statistics: nil) }
    }

    @Test func longNames() async throws {
        let name = FoundThings.longName, index = FoundThings.repeated("ix_" + name, of: name, by: "iy_" + name)
        let findings = [FoundThings.nearLimit(name), FoundThings.withoutKey(name, in: "archive_of_" + name), index]
        let model = FindingsModel()
        for check in [Finding.Check.indexRepeated, .noPrimaryKey] { model.setOpen(.check(check), true) }
        for finding in findings { model.setOpen(.finding(finding.id), true) }
        try await write("long-names", model) { FoundThings.report(findings) }
    }

    @Test func answers() async throws {
        let answered = FoundThings.withoutKey("logs"), aside = FoundThings.repeated("orders_a", of: "orders", by: "orders_b")
        let items = [
            FoundThings.answered(answered, "Rows are never changed, so nobody needs to name one.", isChanged: true),
            FoundThings.answered(aside, "The yearly report names this index.", setAside: true),
            FindingsReport.Item(finding: FoundThings.withoutKey("visits"), dismissedBefore: FoundThings.day),
        ]
        let gone = try #require(FoundThings.answered(FoundThings.withoutKey("old_logs"), "Rows are never changed.").answer)
        let report = FoundThings.report(items, noLongerFound: [(entry: gone.entry, candidate: answered)]), model = FindingsModel()
        for check in [Finding.Check.noPrimaryKey, .indexRepeated] { model.setOpen(.check(check), true) }
        for item in items { model.setOpen(.finding(item.id), true) }
        for (name, filter) in [("answered", FindingsModel.Filter.answered), ("set-aside", .setAside), ("no-longer-found", .noLongerFound)] {
            model.filter = filter
            try await write(name, model) { report }
        }
    }

    /// What a person types, in each state of the field.
    @Test func writing() async throws {
        let key = FindingsReport.Item(finding: FoundThings.nearLimit("orders", share: 0.52))
        let back = FoundThings.answered(
            FoundThings.nearLimit("bills"), "Enough for years.", setAside: true, rise: LimitRise(then: 52, now: 91)
        )
        let logs = ["logs", "visits", "events"].map { FindingsReport.Item(finding: FoundThings.withoutKey($0)) }
        let report = FoundThings.report([key, back] + logs)
        let other = try #require(FoundThings.answered(key.finding, "It is replaced in May.").answer).entry
        @MainActor func model(conflicts: [AnnotationMerge.Conflict] = []) async -> FindingsModel {
            var work = FindingAnswerEditor.Work()
            work.save = { draft in
                let steps = draft.items.map {
                    SchemaAnnotations.Reversal(place: $0.finding.place, field: .finding($0.finding.check), left: nil, former: nil)
                }
                return (conflicts, steps)
            }
            work.author = { .some("Ann") }
            let model = FindingsModel(answers: FindingAnswerEditor(work: work))
            await model.load { _ in report }
            model.setOpen(.check(.noPrimaryKey), true)
            return model
        }
        let returned = await model()
        try await write("returned", returned) { report }
        returned.setOpen(.finding(back.id), true)
        try await write("returned-open", returned) { report }

        let one = await model()
        one.write(about: [key], setsAside: true)
        one.answers.text = "The table is replaced in May."
        try await write("writing", one) { report }
        one.filter = .answered
        try await write("writing-out-of-sight", one) { report }

        let group = await model()
        group.write(about: logs, setsAside: true)
        group.answers.text = "Test data"
        try await write("writing-group", group) { report }
        group.answers.save()
        await group.answers.saving?.value
        try await write("set-aside-group", group) { report }

        let conflict = await model(conflicts: [AnnotationMerge.Conflict(mine: other, theirs: other)])
        conflict.write(about: [key], setsAside: true)
        conflict.answers.text = "The table is replaced in May, says Binh."
        conflict.answers.save()
        await conflict.answers.saving?.value
        try await write("conflict", conflict) { report }
        conflict.answers.takeOther()
        try await write("bring-back", conflict) { report }
    }

    @Test func noneIsOpen() async throws {
        let urgent = FoundThings.answered(FoundThings.nearLimit("orders", share: 0.52), "Enough for years.", setAside: true)
        try await write("none-is-open") { FoundThings.report([urgent, FindingsReport.Item(finding: FoundThings.withoutKey("logs"))]) }
    }

    /// The row that is read, on the fill of a list that has the keyboard and
    /// of one that does not.
    @Test func selected() async throws {
        let report = FoundThings.report(Self.many)
        for (name, id) in [("orders", Self.many[0].id), ("names", Self.many[1].id)] {
            let model = FindingsModel(), row = FindingsModel.RowID.finding(id)
            await model.load { _ in report }
            model.setOpen(row, true)
            model.selection = row
            try await write("selected-\(name)", model) { report }
            try await write("selected-\(name)-focused", model, isFocused: true) { report }
        }
    }

    /// Only the key window has a list with the keyboard, and a picture is taken
    /// of none.
    private static func emphasize(_ view: NSView) {
        if let table = view as? NSTableView { table.enumerateAvailableRowViews { row, _ in row.isEmphasized = true } }
        for part in view.subviews { emphasize(part) }
    }

    /// Where a finding comes from. The panel has one width in every window.
    @Test func howAFindingIsKnown() async throws {
        for (name, finding) in [("catalog", FoundThings.nearLimit("orders")), ("names", FoundThings.likely("orders", "customer", to: "customers"))] {
            try await ViewSnapshot.write(
                "findings-evidence-\(name)", size: CGSize(width: 340, height: 220),
                EvidencePanel(evidence: finding.evidence, now: FoundThings.day + 600)
            )
        }
    }

    // MARK: A production database

    /// What is said before the click, where the words differ.
    @Test func productionBeforeTheCheck() async throws {
        let copy = StoredSchemaPanel.showing(.production, checked: FoundThings.day, objects: 3)
        let kinds: [(DriverID, StoredSchemaPanel)] = [(.postgres, .showing(.production)), (.sqlserver, .showing(.production)), (.libsql, copy)]
        for (driver, schema) in kinds {
            try await write(
                "production-\(driver.rawValue)", schema: schema, production: ProductionOffer(check: ProductionCheck(), driver: driver)
            ) { nil }
        }
        let failed = ProductionCheck(), number = try failed.begin().number
        failed.end(number, with: DriverError.queryFailed(message: "permission denied for schema crm", code: nil))
        try await writeProduction("failed", failed) { nil }
    }

    @Test func productionWhileItIsRead() async throws {
        let check = ProductionCheck(), number = try check.begin().number
        try await writeProduction("listing", check) { nil }
        check.note(.init(done: 1_400, total: 12_600), of: number)
        try await writeProduction("reading", check) { nil }
    }

    @Test func productionWithTooManyTables() async throws {
        let check = ProductionCheck(), number = try check.begin().number
        let schemas: [ProductionCheck.Schema] = [
            .init(name: "public", count: 15_000), .init(name: FoundThings.longName, count: 9_000), .init(name: "audit", count: 12),
        ]
        check.end(number, with: SchemaSnapshotReader.TooMany(schemas: schemas))
        try await writeProduction("schemas", check) { nil }
        check.chosen = ["audit"]
        try await writeProduction("schemas-chosen", check) { nil }
    }

    /// The result, a second reading above it, and one that failed.
    @Test func productionChecked() async throws {
        let giga: Int64 = 1_073_741_824
        let sizes = TableSizesSamples.sizes((1...4).map { .init(name: "table_\($0)", bytes: Int64($0) * giga) })
        let report = FindingsReport(
            items: Self.many.prefix(3).map { FindingsReport.Item(finding: $0) }, ran: FoundThings.checks, sizes: sizes,
            schemaReadAt: FoundThings.day, statisticsReadAt: FoundThings.day, engine: .postgres, isOneReading: true
        )
        let check = ProductionCheck(), checked = try CheckedSchema.once(ComparedShops.snapshot([]), StatsReading(), dialect: nil)
        let number = try check.begin().number
        #expect(check.keep(checked, of: UUID(), number: number, counts: 0))
        try await writeProduction("checked", check) { report }
        let large = ProductionCheck(), first = try large.begin().number
        large.end(first, with: SchemaSnapshotReader.TooMany(schemas: [.init(name: "public", count: 15_000), .init(name: "crm", count: 9_000)]))
        large.chosen = ["crm"]
        let second = try large.begin().number
        #expect(large.keep(checked, of: UUID(), number: second, counts: 0))
        large.start()
        try await writeProduction("checked-schemas", large) { report }
        let again = try check.begin().number
        check.note(.init(done: 200, total: 12_600), of: again)
        try await writeProduction("checked-reading-again", check) { report }
        check.end(again, with: DriverError.notConnected)
        try await writeProduction("checked-failed-again", check) { report }
    }

    private func writeProduction(
        _ name: String, _ check: ProductionCheck, _ load: @escaping @MainActor () async throws -> FindingsReport?
    ) async throws {
        try await write(
            "production-\(name)", schema: .showing(.production), production: ProductionOffer(check: check, driver: .postgres), load
        )
    }

    @Test func couldNotBeRead() async throws {
        try await write("failed") { throw Refused() }
        let model = FindingsModel()
        await model.load { _ in FoundThings.report(Self.many) }
        try await write("failed-again", model) { throw Refused() }
    }
}
