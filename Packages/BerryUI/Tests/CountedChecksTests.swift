import AppKit
import BerryCore
import BerryDriverKit
import BerryDriverPostgres
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

/// What was counted in the rows, on its way to Insights. `DriverRegistry` is
/// shared, so these run one after another.
@MainActor
@Suite("Findings from the rows that were counted", .serialized)
struct CountedChecksTests {
    private static let day = Date(timeIntervalSince1970: 1_797_000_000)

    /// The numbers are kept and looked up under the same names of the
    /// connection, of its database and of the table.
    @Test func whatWasCountedReachesTheFindings() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, profile = try await fixture.profile("shop")
            try await fixture.connect(profile)
            let session = try #require(workspace.session), table = TableRef(name: "t")
            let columns = try await session.connection.introspector.tableDetail(table).columns
            let evidence = Evidence(count: .exact, source: .query, readAt: Self.day, rowsRead: 12)
            let number = ReadingResult.Number(measure: .filled("name"), value: 0, evidence: evidence)
            let measurements = try #require(workspace.measurements(in: nil))
            let isKept = try measurements.keep(
                ReadingResult(numbers: [number], rowsRead: 12, isOver: true), of: TableReading(table: table, measures: [number.measure]),
                columns: columns
            )
            #expect(isKept)

            await workspace.refreshSchemaAndWait()
            await workspace.statisticsRefresh?.value
            let report = try #require(try await workspace.findings())
            let found = report.items.map(\.finding).filter { $0.check == .columnAlwaysEmpty }
            #expect(found.map(\.place.column) == ["name"] && found.first?.evidence == evidence)
            #expect(!report.gaps.contains { $0.check == .columnAlwaysEmpty }, "\(report.gaps)")
        }
    }

    /// No check looks at how many rows a table has, and the page of each table
    /// can count them.
    @Test func aCountOfTheRowsAloneIsNoReasonToCheckAgain() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, profile = try await fixture.profile("shop")
            try await fixture.connect(profile)
            let session = try #require(workspace.session), table = TableRef(name: "t")
            let columns = try await session.connection.introspector.tableDetail(table).columns
            let evidence = Evidence(count: .exact, source: .query, readAt: Self.day, rowsRead: 12)
            for (measure, moves) in [(ReadingMeasure.rows, 0), (ReadingMeasure.filled("name"), 1)] {
                let reading = TableReading(table: table, measures: [measure]), before = workspace.findingsKey.checked.measurements
                guard let keep = workspace.readingWork(for: reading).keep else { Issue.record("nothing is kept"); return }
                let number = ReadingResult.Number(measure: measure, value: 12, evidence: evidence)
                let isKept = await keep(ReadingResult(numbers: [number], rowsRead: 12, isOver: true), columns)
                #expect(isKept && workspace.findingsKey.checked.measurements == before + moves, "\(measure)")
            }
        }
    }

    /// The panel that reads the rows again opens for the same relationship.
    @Test func aFindingLeadsToItsRelationship() {
        let orders = FoundThings.table("orders")
        let subject = RelationshipSubject(
            table: orders, columns: ["customer"], target: RelationshipTarget(table: TableRef(database: "shop", name: "customers"), columns: ["id"])
        )
        let evidence = Evidence(count: .exact, source: .query, readAt: Self.day, rowsRead: 12)
        let check = RelationshipCheck(key: subject.key, rows: 12, withoutParent: 3, evidence: evidence)
        func place(_ detail: Finding.Detail, at place: SchemaAnnotation.Place) -> RelationshipPlace? {
            RelationshipPlace(Finding(place: place, detail: detail, evidence: evidence))
        }
        let key = SchemaAnnotation.Place.constraint("orders_customer", columns: ["customer"], of: orders)
        let column = SchemaAnnotation.Place(object: orders, column: "customer")
        #expect(place(.rowsWithoutParent([check], isDeclared: true), at: key) == .key(key))
        #expect(place(.rowsWithoutParent([check], isDeclared: false), at: column) == .columns(subject))
        #expect(place(.columnAlwaysEmpty(rows: 12), at: column) == nil)

        // Which number the row has below its text.
        let rows = RelationshipRowsModel()
        rows.known.note(check, of: subject)
        func beside(_ checks: [RelationshipCheck], isDeclared: Bool) -> RelationshipCheck? {
            rows.check(beside: Finding(place: column, detail: .rowsWithoutParent(checks, isDeclared: isDeclared), evidence: evidence))
        }
        #expect(beside([check], isDeclared: true) == check && beside([check, check], isDeclared: false) == check)
        #expect(beside([check, check], isDeclared: true) == check && rows.check(beside: FoundThings.withoutKey("orders")) == nil)

        // The number of a foreign key is there before its rows are, and also
        // where they cannot be read. Of a key that was made again the rows say
        // which target it has.
        let broken = Finding(place: key, detail: .rowsWithoutParent([check], isDeclared: true), evidence: evidence), own = RelationshipPlace.key(key)
        let known = RelationshipRowsModel.subject(beside: broken)
        #expect(known == subject && own.subject(of: nil, or: known) == subject && own.subject(of: nil) == nil)
        let other = RelationshipSubject(
            table: orders, columns: ["customer"], target: RelationshipTarget(table: TableRef(database: "shop", name: "clients"), columns: ["id"])
        )
        #expect(own.subject(of: RelationshipRows(other, in: FoundThings.shop), or: known) == other)
    }

    /// Only one of two keys can have rows without a match, and its finding
    /// stands at the place that both have.
    @Test func keysWithoutANameAreToldApartByTheirTarget() throws {
        let targets = ["customers", "clients"], schema = FoundThings.shopWithKeys(targets.map { (name: nil, target: $0) })
        let orders = FoundThings.table("orders"), shared = SchemaAnnotation.Place.constraint(nil, columns: ["customer"], of: orders)
        let evidence = Evidence(count: .exact, source: .query, readAt: Self.day, rowsRead: 12), stand = ReadingStand()
        let model = RelationshipRowsModel(canRead: { true }, newReading: { reading, _ in stand.model(of: reading.table, reading.measures) })
        for target in targets {
            let subject = RelationshipSubject(
                table: orders, columns: ["customer"], target: RelationshipTarget(table: TableRef(database: "shop", name: target), columns: ["id"])
            )
            let check = RelationshipCheck(key: subject.key, rows: 12, withoutParent: 3, evidence: evidence)
            let finding = Finding(place: shared, detail: .rowsWithoutParent([check], isDeclared: true), evidence: evidence)
            let place = try #require(RelationshipPlace(finding)), rows = try #require(place.rows(in: schema))
            let statement = try #require(rows.rowsWithoutParent(in: PostgresDialect()))
            #expect(rows.subject == subject && RelationshipRowsModel.subject(beside: finding) == subject, "\(target)")
            #expect(targets.filter { statement.contains($0) } == [target], "\(statement)")
            // The list has it under the same place, and a check of the other key
            // makes room for this one.
            #expect(RelationshipPlace(RowsToCheck.Item(subject, key: shared, declaration: .declared)) == place, "\(target)")
            model.openCheck(place, rows)
            #expect(model.open?.subject == subject, "\(target)")
        }
        model.close()
    }

    /// Another key of the same place can be counted while the finding is open,
    /// and comes first in it then.
    @Test func anOpenFindingReadsTheRowsOfTheKeyThatItShows() async throws {
        let orders = FoundThings.table("orders"), evidence = Evidence(count: .exact, source: .query, readAt: Self.day, rowsRead: 12)
        let checks = ["customers", "clients"].map { target in
            let target = RelationshipTarget(table: TableRef(database: "shop", name: target), columns: ["id"])
            let subject = RelationshipSubject(table: orders, columns: ["customer"], target: target)
            return RelationshipCheck(key: subject.key, rows: 12, withoutParent: 3, evidence: evidence)
        }
        final class Read { var places: [RelationshipPlace] = [] }
        let read = Read()
        func detail(_ checks: [RelationshipCheck]) -> (place: RelationshipPlace?, view: FindingDetail) {
            let finding = Finding(
                place: .constraint(nil, columns: ["customer"], of: orders), detail: .rowsWithoutParent(checks, isDeclared: true), evidence: evidence
            )
            let view = FindingDetail(
                item: FindingsReport.Item(finding: finding), model: FindingsModel(),
                readRows: { place in
                    read.places.append(place)
                    return nil
                }, onReveal: { _ in }, onOpenSQL: { _ in }, onRemove: {}
            )
            return (RelationshipPlace(finding), view)
        }
        let first = detail([checks[0]]), second = detail([checks[1], checks[0]])
        let host = NSHostingView(rootView: first.view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func settle(_ count: Int) async throws {
            for _ in 0..<250 where read.places.count < count {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await settle(1)
        host.rootView = second.view
        try await settle(2)
        #expect(first.place != second.place && read.places == [first.place, second.place].compactMap(\.self))
    }
}
