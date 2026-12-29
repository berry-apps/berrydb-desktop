import AppKit
import BerryCore
import BerryDriverKit
import BerryDriverTestKit
import BerryStore
import Foundation
import SwiftUI
import Synchronization
import Testing

@testable import BerryGraph
@testable import BerryUI

/// The part of Insights that lists the relationships whose rows only a reading
/// can tell about. `DriverRegistry` is shared, so these run one after another.
@MainActor
@Suite("Rows to check in Insights", .serialized, .oneKeyboard)
struct RowsToCheckTests {
    private typealias RowID = FindingsModel.RowID

    private final class Heard: Sendable {
        private let all = Mutex<[String]>([])
        var statements: [String] { all.withLock { $0 } }
        func add(_ sql: String) { all.withLock { $0.append(sql) } }
    }

    private static let many = (1...25).map { FoundThings.toCheck("t\($0)") }

    private func report(_ items: [RowsToCheck.Item], _ findings: [Finding] = []) -> FindingsReport {
        var report = FoundThings.report(findings)
        report.rowsToCheck = RowsToCheck(items: items, neverCounted: items.count)
        return report
    }

    private func loaded(_ report: FindingsReport, canRead: Bool = true) async -> FindingsModel {
        let model = FindingsModel()
        model.canReadRows = { canRead }
        await model.load { _ in report }
        return model
    }

    private func row(_ item: RowsToCheck.Item) -> RowID { .toCheck(RelationshipPlace(item)) }

    // MARK: The list

    @Test func anEngineWithoutReadingHasNoSection() async {
        let items = [FoundThings.toCheck("orders")]
        let without = await loaded(report(items), canRead: false), with = await loaded(report(items)), empty = await loaded(report([]))
        #expect(without.toCheck.isEmpty && with.toCheck.count == 1 && empty.toCheck.isEmpty)
        #expect(!WorkspaceViewModel.canRead(.mongodb) && WorkspaceViewModel.canRead(.mysql))
    }

    @Test func theFirstTwentyLeadToAllOfThem() async {
        let model = await loaded(report(Self.many))
        #expect(model.toCheck.map(\.id) == Self.many.prefix(FindingsModel.firstRows).map { row($0) } + [.allToCheck])
        guard case .allToCheck(let count)? = model.toCheck.last else {
            Issue.record("no way to the others")
            return
        }
        #expect(count == 25)
        model.click(.allToCheck)
        // The keyboard goes on where the row was.
        #expect(model.toCheck.map(\.id) == Self.many.map { row($0) } && model.selection == row(Self.many[20]))
        model.reset()
        await model.load { [report = report(Self.many)] _ in report }
        #expect(model.toCheck.count == FindingsModel.firstRows + 1)
    }

    /// The keys would act on a row that nobody sees.
    @Test func aSearchAndAFilterHideTheRows() async {
        let model = await loaded(report([Self.many[0]], [FoundThings.withoutKey("t1")])), own = row(Self.many[0])
        for (hide, show) in [({ model.search = "t2" }, { model.search = "" }), ({ model.filter = .answered }, { model.filter = .open })] {
            model.selection = own
            hide()
            #expect(model.toCheck.isEmpty && model.selection == nil)
            show()
            #expect(model.toCheck.map(\.id) == [own])
        }
    }

    /// A table with much to check can be found among them as among the
    /// findings, also where there is no finding at all.
    @Test func aSearchFindsTheRowsOfATable() async {
        let model = await loaded(report(Self.many))
        #expect(model.sections.isEmpty && model.canSearch)
        model.search = "T2"
        #expect(model.toCheck.map(\.id) == Self.many.filter { $0.subject.table.name.hasPrefix("t2") }.map { row($0) })
        #expect(model.toCheck.count == 7 && model.canSearch)
        model.search = "nowhere"
        #expect(model.toCheck.isEmpty && model.canSearch)
        // Of what matches, too, the first twenty lead to the others.
        model.search = "t"
        #expect(model.toCheck.count == FindingsModel.firstRows + 1 && model.toCheck.last?.id == .allToCheck)
        model.search = ""
        model.filter = .answered
        #expect(!model.canSearch)
        let few = await loaded(report([Self.many[0]])), unread = await loaded(report(Self.many), canRead: false)
        #expect(!few.canSearch && !unread.canSearch)
    }

    @Test func aRowOpensWithReturn() async {
        let model = await loaded(report(Self.many)), own = row(Self.many[0]), place = RelationshipPlace(Self.many[0])
        #expect(model.openRow(of: place) == nil && model.activate(own) && model.isOpen(own) && model.openRow(of: place) == own)
        #expect(model.activate(own) && !model.isOpen(own))
        #expect(model.table(of: own) == nil && model.heading(of: own) == nil)
    }

    /// As for a finding about a column.
    @Test func aRelationshipOpensItsTableAtTheColumn() {
        var opened: [String] = []
        for atColumns in [true, false] {
            RelationshipTableButton(
                subject: Self.many[0].subject, onReveal: { opened.append($0.name) },
                onRevealColumn: atColumns ? { opened.append("\($0.name).\($1)") } : nil
            ).openTable()
        }
        #expect(opened == ["t1.customer", "t1"])
    }

    // MARK: After a count

    /// The person goes on where the row was, and what was found is open for
    /// whenever they come to it.
    @Test func theNextRowTakesThePlaceOfOneThatWasCounted() async {
        // The last of the first twenty, so that the next one is new in the list.
        let last = FindingsModel.firstRows - 1, cases = [(0, Self.many[1]), (last, Self.many[last + 1])]
        for (index, next) in cases {
            let model = await loaded(report(Self.many)), broken = FoundThings.broken([Self.many[index]])
            model.setOpen(row(Self.many[index]), true)
            model.selection = row(Self.many[index])
            let items = Self.many.filter { $0 != Self.many[index] }
            await model.load { [report = report(items, [broken])] _ in report }
            #expect(model.isOpen(.finding(broken.id)) && model.selection == row(next) && model.timesPushed == 1, "\(index)")
        }
        // After the last one of all there is only the one before it.
        let model = await loaded(report(Array(Self.many.prefix(2))))
        model.selection = row(Self.many[1])
        await model.load { [report = report([Self.many[0]], [FoundThings.broken([Self.many[1]])])] _ in report }
        #expect(model.selection == row(Self.many[0]))
    }

    /// No relationship is left to go on with, so the person goes on with what
    /// was found, unless they went elsewhere meanwhile.
    @Test func theFindingIsSelectedOnceNothingIsLeftToCheck() async {
        let item = Self.many[0], own = row(item), logs = FoundThings.withoutKey("logs"), broken = FoundThings.broken([item])
        let other = RowID.finding(logs.id), found = RowID.finding(broken.id), counted = report([], [logs, broken])
        for (selected, hasScrolled, expected) in [(own, false, found), (own, true, nil), (other, false, other)] as [(RowID, Bool, RowID?)] {
            let model = await loaded(report([item], [logs]))
            model.setOpen(own, true)
            model.selection = selected
            model.hasScrolled = hasScrolled
            await model.load { _ in counted }
            #expect(model.toCheck.isEmpty && model.isOpen(found) && model.selection == expected, "\(selected), \(hasScrolled)")
        }
        // Nothing was found, so there is nothing to go on with.
        let model = await loaded(report([item], [logs]))
        model.selection = own
        await model.load { [report = report([], [logs])] _ in report }
        #expect(model.selection == nil)
    }

    /// The list can be read again long after the check was closed.
    @Test func whoeverWentOnMeanwhileIsNotBroughtBack() async {
        let broken = FoundThings.broken([Self.many[0]]), counted = report(Array(Self.many.dropFirst()), [broken]), own = row(Self.many[0])
        let scrolled = await loaded(report(Self.many))
        scrolled.setOpen(own, true)
        scrolled.selection = own
        scrolled.hasScrolled = true
        await scrolled.load { _ in counted }
        #expect(scrolled.isOpen(.finding(broken.id)) && scrolled.selection == nil && scrolled.timesPushed == 0)

        let model = await loaded(report(Self.many)), other = row(Self.many[7])
        model.setOpen(own, true)
        model.selection = other
        await model.load { _ in counted }
        #expect(model.isOpen(.finding(broken.id)) && model.selection == other && model.timesPushed == 1)
        // A finding that was closed stays closed.
        model.setOpen(.finding(broken.id), false)
        await model.load { _ in counted }
        #expect(!model.isOpen(.finding(broken.id)) && model.selection == other && model.timesPushed == 1)
    }

    /// Two foreign keys without a name over the same columns have one finding,
    /// whichever of them was counted.
    @Test func theFindingOfSeveralRelationshipsOpensForEach() async {
        let first = FoundThings.toCheck("bills")
        let subject = RelationshipSubject(
            table: first.subject.table, columns: first.subject.columns,
            target: RelationshipTarget(table: TableRef(database: "shop", name: "clients"), columns: ["id"])
        )
        let items = [first, RowsToCheck.Item(subject, declaration: .declared)], broken = FoundThings.broken(items)
        for item in items {
            let model = await loaded(report(items))
            model.setOpen(row(item), true)
            await model.load { [report = report(items.filter { $0 != item }, [broken])] _ in report }
            #expect(model.isOpen(.finding(broken.id)), "\(item.subject)")
        }
    }

    // MARK: One panel

    /// A key that is off has a finding too, and its rows are looked at in one
    /// of the two rows.
    @Test func thePanelStandsInTheRowThatOpenedIt() async throws {
        let item = FoundThings.toCheck("orders", isDeclared: false), place = RelationshipPlace(item), own = row(item)
        let finding = FoundThings.likely("orders", "customer", to: "customers"), other = RowID.finding(finding.id)
        #expect(RelationshipPlace(finding) == place)
        let model = await loaded(report([item], [finding]))
        for row in [own, other] { model.setOpen(row, true) }
        #expect(model.openRow(of: place, in: own) == own && model.openRow(of: place, in: other) == other)

        let stand = ReadingStand(), asked = try #require(place.rows(in: FoundThings.shop))
        let rows = RelationshipRowsModel(canRead: { true }, newReading: { reading, _ in stand.model(of: reading.table, reading.measures) })
        rows.openCheck(place, asked, in: other)
        let reading = try #require(rows.open?.reading)
        #expect(rows.open?.row == other)
        // Asked for in the other row, the same reading goes on there.
        rows.openCheck(place, asked, in: own)
        #expect(rows.open?.row == own && rows.open?.reading === reading)

        // A search that hides the row leaves it open.
        model.search = "customers"
        #expect(model.openRow(of: place, in: own) == nil && model.holdsRow(of: place, in: own))
        model.search = ""
        model.setOpen(own, false)
        #expect(model.openRow(of: place, in: own) == nil && !model.holdsRow(of: place, in: own) && model.openRow(of: place) == other)
    }

    // MARK: In a workspace

    private func exec(_ statements: [String], in workspace: WorkspaceViewModel) async throws {
        let session = try #require(workspace.session)
        for sql in statements { for try await _ in session.connection.execute(sql) {} }
    }

    private func list(_ workspace: WorkspaceViewModel) async {
        await workspace.findingsModel.load { try await workspace.findings(isWhole: $0) }
    }

    /// `bills`, of whose two rows one refers to no customer, and `logs`, which
    /// has no key.
    private func withShop(_ body: (WorkspaceViewModel, RelationshipPlace) async throws -> Void) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            try await exec([
                "PRAGMA foreign_keys = OFF", "CREATE TABLE customers (id INTEGER PRIMARY KEY)", "INSERT INTO customers VALUES (1)",
                "CREATE TABLE bills (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers (id))",
                "INSERT INTO bills (customer_id) VALUES (1), (9)", "CREATE TABLE logs (msg TEXT)",
            ], in: workspace)
            await workspace.refreshSchemaAndWait()
            await workspace.statisticsRefresh?.value
            // As while the tab is there.
            workspace.openGraphView()
            try await body(workspace, .columns(FoundThings.bills))
            workspace.closeGraphView()
        }
    }

    /// Reads every row, and leaves the panel open.
    private func check(_ place: RelationshipPlace, in workspace: WorkspaceViewModel) async throws -> ReadingModel {
        let rows = workspace.relationshipRows, asked = try #require(await workspace.rows(of: place))
        rows.openCheck(place, asked, in: .toCheck(place))
        let reading = try #require(rows.open?.reading)
        reading.load()
        await reading.settle()
        reading.way = .whole
        reading.start()
        await reading.settle()
        #expect(reading.isKept == true)
        return reading
    }

    /// What runs off the main actor for the list is not heard, and cannot wait
    /// for a connection.
    @Test func openingInsightsReadsNoRow() async throws {
        try await withShop { workspace, place in
            let heard = Heard(), model = workspace.findingsModel
            try await StatementText.$listener.withValue({ heard.add($0) }) {
                await list(workspace)
                model.setOpen(.toCheck(place), true)
                let asked = await workspace.rows(of: place)
                #expect(model.toCheck.map(\.id) == [.toCheck(place)] && asked != nil)
                #expect(heard.statements.isEmpty, "\(heard.statements)")
                // The same ears hear the check itself.
                _ = try await check(place, in: workspace)
                #expect(heard.statements.contains { $0.contains("bills") }, "\(heard.statements)")
            }
            workspace.relationshipRows.close()
        }
    }

    @Test func aFinishedCheckUpdatesTheList() async throws {
        try await withShop { workspace, place in
            let model = workspace.findingsModel, rows = workspace.relationshipRows, row = RowID.toCheck(place)
            @MainActor func isFound() -> Bool { model.report?.items.contains { $0.finding.check == .rowsWithoutParent } == true }
            await list(workspace)
            let item = try #require(model.report?.rowsToCheck.items.first)
            #expect(model.report?.rowsToCheck.neverCounted == 1 && !isFound())
            model.setOpen(row, true)
            model.selection = row
            let key = workspace.findingsKey, reading = try await check(place, in: workspace)
            // The panel has the numbers, and the row by the name that it has in
            // the list.
            #expect(workspace.findingsKey == key && rows.open?.reading === reading && rows.checks[item.subject]?.withoutParent == 1)

            // While the panel was open the person looked around, and is back.
            model.hasScrolled = true
            rows.close()
            #expect(workspace.findingsKey != key && !model.hasScrolled)
            await list(workspace)
            // The finding has the same rows, so it is open, and it is selected
            // since there is no other relationship to go on with.
            #expect(model.report?.rowsToCheck.items.isEmpty == true && model.toCheck.isEmpty && isFound())
            let found = try #require(model.report?.items.first { $0.finding.check == .rowsWithoutParent }).finding.id
            #expect(model.isOpen(.finding(found)) && model.selection == .finding(found))
        }
    }

    /// One that found nothing stays where the person is.
    @Test func aCheckWithoutAHitLeavesItsRow() async throws {
        try await withShop { workspace, place in
            try await exec(["DELETE FROM bills WHERE customer_id = 9"], in: workspace)
            let model = workspace.findingsModel, row = RowID.toCheck(place)
            await list(workspace)
            model.setOpen(row, true)
            model.selection = row
            _ = try await check(place, in: workspace)
            workspace.relationshipRows.close()
            await list(workspace)
            #expect(model.report?.rowsToCheck.neverCounted == 0 && model.toCheck.map(\.id) == [row])
            #expect(model.isOpen(row) && model.selection == row)
        }
    }

    /// Insights as the window has it.
    private struct Insights: View {
        let workspace: WorkspaceViewModel

        var body: some View {
            FindingsView(
                model: workspace.findingsModel, schema: .checked, key: workspace.findingsKey, load: { try await workspace.findings(isWhole: $0) },
                loadQueries: { InsightsReport(insights: [], workloadSkipped: nil, queries: 0, queriesRead: 0) }, onReveal: { _ in },
                onOpenSQL: { _ in }, relationships: workspace.relationshipRows, readRows: { await workspace.rows(of: $0) },
                onDismissQuery: { _ in }, onBringBackQuery: { _ in }, onClose: {}
            )
        }
    }

    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<10 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Whether the whole line of the selected row can be seen.
    private func isSelectionInSight(_ window: NSWindow) throws -> Bool {
        let list = try #require(window.contentView?.table)
        return list.selectedRow >= 0 && list.visibleRect.insetBy(dx: 0, dy: -1).contains(list.rect(ofRow: list.selectedRow))
    }

    /// What was found stands above, and is long enough here to push the row
    /// that is selected out of sight: the one after the relationship that was
    /// counted, or another one that the person selected meanwhile.
    @Test func theSelectedRowStaysInSightAfterACount() async throws {
        let first = report(Self.many, [FoundThings.withoutKey("log0")]), own = row(Self.many[0]), broken = FoundThings.broken([Self.many[0]])
        let counted = report(Array(Self.many.dropFirst()), [broken] + (0...15).map { FoundThings.withoutKey("log\($0)") })
        let next = row(Self.many[1]), other = row(Self.many[3])
        for (selected, hasScrolled, expected) in [(own, false, next), (own, true, nil), (other, false, other), (other, true, other)] as [(RowID, Bool, RowID?)] {
            let model = await loaded(first)
            model.setOpen(.check(.noPrimaryKey), true)
            model.setOpen(own, true)
            let window = WorkspacePanes.openWindow(
                FindingsView(
                    model: model, schema: .checked, key: 0, load: { _ in first },
                    loadQueries: { InsightsReport(insights: [], workloadSkipped: nil, queries: 0, queriesRead: 0) }, onReveal: { _ in },
                    onOpenSQL: { _ in }, onDismissQuery: { _ in }, onBringBackQuery: { _ in }, onClose: {}
                ), size: CGSize(width: 700, height: 360)
            )
            defer { window.close() }
            try await settle(window)
            model.selection = selected
            try await settle(window)
            #expect(try isSelectionInSight(window), "\(selected), before")
            let scroll = try #require(window.contentView?.table?.enclosingScrollView), place = scroll.contentView.bounds.origin
            // A list elsewhere says nothing about this one.
            let elsewhere = NSScrollView()
            elsewhere.documentView = NSTableView()
            for scrolled in hasScrolled ? [scroll] : [elsewhere] {
                NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scrolled)
            }
            #expect(model.hasScrolled == hasScrolled, "\(selected)")
            await model.load { _ in counted }
            try await settle(window)
            #expect(model.selection == expected && model.isOpen(.finding(broken.id)), "\(selected), \(hasScrolled)")
            if hasScrolled {
                #expect(scroll.contentView.bounds.origin == place, "\(selected)")
            } else {
                #expect(try isSelectionInSight(window), "\(selected), after")
            }
        }
    }

    /// As when another window has counted, while a person types an answer.
    @Test func aCountThatEndsLeavesTheKeyboardInTheField() async throws {
        try await withShop { workspace, _ in
            let model = workspace.findingsModel, table = TableRef(name: "bills"), session = try #require(workspace.session)
            let columns = try await session.connection.introspector.tableDetail(table).columns
            await list(workspace)
            let item = try #require(model.report?.items.first { $0.finding.check == .noPrimaryKey })
            let window = WorkspacePanes.openWindow(Insights(workspace: workspace), size: CGSize(width: 700, height: 260))
            defer { window.close() }
            try await settle(window)
            model.write(about: [item], setsAside: false)
            for _ in 0..<10 where !(window.firstResponder is NSTextView) { try await settle(window) }
            let field = try #require(window.firstResponder as? NSTextView, "\(model.answers.keyboard)")
            let content = try #require(window.contentView?.table?.enclosingScrollView?.contentView)
            model.answers.text = "Only a log"
            try await settle(window)
            let place = content.bounds.origin

            let evidence = Evidence(count: .exact, source: .query, readAt: FoundThings.day, rowsRead: 2)
            let number = ReadingResult.Number(measure: .filled("customer_id"), value: 0, evidence: evidence)
            let reading = TableReading(table: table, measures: [number.measure])
            guard let keep = workspace.readingWork(for: reading).keep else { Issue.record("nothing is kept"); return }
            let isKept = await keep(ReadingResult(numbers: [number], rowsRead: 2, isOver: true), columns)
            #expect(isKept)
            // The view hears of it by its key alone.
            try await until { @MainActor in
                window.contentView?.layoutSubtreeIfNeeded()
                return model.report?.items.contains { $0.finding.check == .columnAlwaysEmpty } == true
            }
            try await settle(window)
            #expect(window.firstResponder === field && model.answers.text == "Only a log" && content.bounds.origin == place)
            model.answers.drop()
        }
    }

    // MARK: Words

    /// Small tables come first, and the row says how small.
    @Test func aRowSaysHowLargeItsTableIs() {
        #expect(FindingsText.size(of: FoundThings.toCheck("orders")) == nil)
        #expect(FindingsText.size(of: FoundThings.toCheck("orders", rows: 640))?.contains("640") == true)
        #expect(FindingsText.size(of: FoundThings.toCheck("orders", rows: 1))?.contains(ReadingText.rows(1)) == true)
    }

    @Test func theNumberIsSaidWhileThereIsOne() {
        #expect(FindingsText.neverCounted(RowsToCheck()) == nil)
        #expect(FindingsText.neverCounted(RowsToCheck(items: Self.many, neverCounted: 18))?.contains("18") == true)
    }
}
