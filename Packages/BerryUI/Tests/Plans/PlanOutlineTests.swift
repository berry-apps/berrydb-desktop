import AppKit
import BerryDriverKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// The steps of a plan as a table.
@MainActor
@Suite("Plan steps in a table", .serialized)
struct PlanOutlineTests {
    private static let objects = ["customers", "orders"].map { SchemaObject(kind: .table, name: $0) }

    /// The outline of `details`, each with the level it stands at.
    private func outline(_ statement: String, _ details: [(Int, String)], schema: PlanSchema = PlanSchema()) throws -> PlanOutline {
        var open: [Int64] = [], rows: [[BerryValue]] = []
        for (index, (depth, detail)) in details.enumerated() {
            open = Array(open.prefix(depth))
            // Numbers as SQLite gives them, with gaps.
            let id = Int64(index * 3 + 5)
            rows.append([.int(id), .int(open.last ?? 0), .int(0), .text(detail)])
            open.append(id)
        }
        let columns = ["id", "parent", "notused", "detail"].map { ColumnMeta(name: $0, declaredType: "") }
        let raw = RawPlan(format: .sqliteQueryPlan, columns: columns, rows: rows)
        let reading = PlanReader.read(raw, statement: statement, objects: Self.objects, schema: schema, driver: .sqlite)
        guard case .plan(let graph, _) = reading else { throw CancellationError() }
        return PlanOutline(graph)
    }

    private func table(showing outline: PlanOutline) throws -> (NSOutlineView, NSWindow) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: PlanOutlineView(outline: outline, engineName: "SQLite").frame(width: 700, height: 400))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> NSOutlineView? {
            view as? NSOutlineView ?? view.subviews.lazy.compactMap(find).first
        }
        return (try #require(find(host)), window)
    }

    @Test(arguments: [
        ("SCAN c", "Reads row by row, without an index, customers"),
        ("SCAN c EXISTS", "Reads row by row, without an index, customers"),
        ("SCAN c USING INDEX i", "Reads in the order of index i, customers"),
        ("SCAN c USING COVERING INDEX i", "Reads index i, customers"),
        ("SEARCH c USING INDEX i (city=?)", "Finds rows by city=? in index i, customers"),
        ("SEARCH c USING INTEGER PRIMARY KEY (rowid>?)", "Finds rows by primary key (rowid>?), customers"),
        ("SEARCH c", "Reads rows, how many is not stated, customers"),
        ("SEARCH c USING AUTOMATIC COVERING INDEX (city=?)", "Finds rows by city=? in a temporary index, customers"),
        ("BLOOM FILTER ON c (city=?)", "Builds a filter from its rows, customers"),
        ("USING ROWID SEARCH ON TABLE c FOR IN-OPERATOR", "Finds rows by primary key, customers"),
        ("USING INDEX i FOR IN-OPERATOR", "Finds rows by index"),
        ("USE TEMP B-TREE FOR ORDER BY", "Sorts the rows"),
        ("USE TEMP B-TREE FOR GROUP BY", "Sorts rows to group them"),
        ("USE TEMP B-TREE FOR DISTINCT", "Removes duplicates"),
        ("USE TEMP B-TREE FOR count(DISTINCT)", "Removes duplicates"),
        ("SCAN CONSTANT ROW", "Takes values written in the statement"),
        ("MATERIALIZE q", "Builds the result q"),
        ("CO-ROUTINE (subquery-2)", "Builds a result that other steps read"),
        ("JUGGLE c", "BerryDB does not know this step"),
    ])
    func eachStepIsOneSentence(detail: String, spoken: String) throws {
        let outline = try outline("SELECT * FROM customers c LIMIT 9", [(0, detail)])
        // The engine's own words come last.
        #expect(outline.items.map { $0.spokenText(basis: .cost) } == ["\(spoken), \(detail)"])
    }

    /// A step without words would leave its first column empty.
    @Test(arguments: [
        "LEFT", "RIGHT", "SETUP", "RECURSIVE STEP", "COMPOUND QUERY", "LEFT-MOST SUBQUERY", "UNION ALL",
        "UNION USING TEMP B-TREE", "INTERSECT USING TEMP B-TREE", "EXCEPT USING TEMP B-TREE", "MULTI-INDEX OR",
        "CREATE BLOOM FILTER", "MERGE (UNION)", "INDEX 1", "RIGHT-JOIN orders", "LIST SUBQUERY 2", "SCALAR SUBQUERY 1",
        "REUSE LIST SUBQUERY 2", "CORRELATED LIST SUBQUERY 1", "CORRELATED SCALAR SUBQUERY 1",
    ])
    func everyGroupOfStepsHasWords(detail: String) throws {
        let step = try #require(try outline("SELECT * FROM customers c", [(0, detail)]).items.first)
        #expect(!step.text.action.isEmpty)
    }

    @Test func aRepeatedReadSaysForWhichRows() throws {
        let tables = ["customers", "orders"].map { ($0, PlanSchema.Table(columns: ["id"])) }
        let steps = try outline(
            "SELECT * FROM customers c JOIN orders o ON o.id < c.id", [(0, "SCAN c"), (0, "SCAN o")],
            schema: PlanSchema(tables: Dictionary(uniqueKeysWithValues: tables))
        ).items
        #expect(steps.map(\.text.action) == ["Reads row by row, without an index", "Reads every row for each row from customers"])
    }

    @Test func aTableReadTwiceIsShownWithItsAliases() throws {
        let twice = try outline(
            "SELECT * FROM customers a JOIN customers b ON b.id = a.id JOIN orders o",
            [(0, "SCAN a"), (0, "SEARCH b USING INTEGER PRIMARY KEY (rowid=?)"), (0, "SCAN o")]
        )
        #expect(twice.items.map(\.text.target) == ["customers (a)", "customers (b)", "orders"])
    }

    @Test func aFullReadAndASearchHaveDifferentSymbols() throws {
        let steps = try outline("SELECT * FROM customers c", [(0, "SCAN c"), (0, "SEARCH c USING INDEX i (city=?)")]).items
        #expect(steps[0].text.symbolName != steps[1].text.symbolName)
        for step in steps {
            #expect(NSImage(systemSymbolName: step.text.symbolName, accessibilityDescription: nil) != nil)
        }
    }

    @Test func everyRootAndEveryLevelIsOpen() throws {
        let plan = try outline("SELECT 1", [
            (0, "COMPOUND QUERY"), (1, "LEFT-MOST SUBQUERY"), (2, "SCAN customers"), (1, "UNION ALL"), (2, "SCAN orders"),
            (0, "USE TEMP B-TREE FOR ORDER BY"),
        ])
        #expect(plan.roots.map(\.text.native) == ["COMPOUND QUERY", "USE TEMP B-TREE FOR ORDER BY"])
        let (table, window) = try table(showing: plan)
        defer { window.contentView = nil }

        let shown = (0..<table.numberOfRows).compactMap { table.item(atRow: $0) as? PlanOutline.Item }
        #expect(shown.map(\.text.native) == plan.items.map(\.text.native))
        #expect((0..<table.numberOfRows).map(table.level(forRow:)) == [0, 1, 2, 1, 2, 0])
        #expect(table.tableColumns.map(\.title) == ["What it does", "On", "SQLite step"])
        #expect(table.rowView(atRow: 2, makeIfNecessary: true)?.accessibilityLabel() == "Reads row by row, without an index, customers, SCAN customers")
    }

    /// Of the engine's own words the first ones are enough; the rest stands
    /// in the tooltip.
    @Test func usualStepsAreNotCutOffInANarrowWindow() throws {
        let (table, window) = try table(showing: outline("SELECT * FROM customers c", [
            (0, "USE TEMP B-TREE FOR ORDER BY"), (0, "SEARCH c USING AUTOMATIC COVERING INDEX (city=?)"),
            (0, "SCAN c"), (0, "CORRELATED LIST SUBQUERY 1"), (1, "SCAN c"), (0, "UNION USING TEMP B-TREE"),
        ]))
        defer { window.contentView = nil }
        window.contentView?.layoutSubtreeIfNeeded()
        for row in 0..<table.numberOfRows {
            for column in 0..<2 {
                let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView
                cell?.layoutSubtreeIfNeeded()
                let label = try #require(cell?.textField)
                #expect(label.intrinsicContentSize.width <= label.frame.width + 1, "\(label.stringValue)")
            }
        }
        #expect(table.frame.width <= 700)
    }

    /// The name of the index can be cut off, what is searched for not.
    @Test func theConditionOfASearchIsReadableInANarrowWindow() throws {
        let (table, window) = try table(showing: outline("SELECT * FROM orders o", [
            (0, "SEARCH o USING INDEX orders_status_ordered_at (status=? AND ordered_at>?)"),
        ]))
        defer { window.contentView = nil }
        window.contentView?.layoutSubtreeIfNeeded()
        let cell = table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView
        cell?.layoutSubtreeIfNeeded()
        let label = try #require(cell?.textField), font = try #require(label.font)
        let condition = "status=? AND ordered_at>?", text = label.stringValue
        let end = try #require(text.range(of: condition)).upperBound
        #expect((String(text[..<end]) + "…").size(withAttributes: [.font: font]).width <= label.frame.width)
    }

    @Test func copyTakesTheStepsAsTheServerWroteThem() throws {
        let (table, window) = try table(showing: outline("SELECT * FROM customers c", [
            (0, "SCAN c"), (0, "USE TEMP B-TREE FOR ORDER BY"),
        ]))
        defer { window.contentView = nil }
        let copying = try #require(table as? CopyingOutlineView)
        #expect(copying.copiedText?([0, 1]) == "SCAN c\nUSE TEMP B-TREE FOR ORDER BY")
        #expect(copying.copiedText?([]) == nil)
    }

    /// Beside each other, and one below the other. What keeps a long plan fast
    /// is that only the rows in sight get views, so those are counted. The
    /// times are printed; their limits only catch a view that hangs, since a
    /// busy machine with few cores can be many times slower than this one.
    @Test(arguments: [false, true])
    func aThousandStepsOpenWithoutAStall(isNested: Bool) throws {
        let plan = try outline("SELECT 1 FROM orders", (0..<1_000).map { index in
            (isNested ? index : index % 10 == 0 ? 0 : 1, index % 10 == 0 ? "MULTI-INDEX OR" : "SCAN orders")
        })
        var opened: (NSOutlineView, NSWindow)?
        let opening = try ContinuousClock().measure { opened = try self.table(showing: plan) }
        let (table, window) = try #require(opened)
        defer { window.contentView = nil }
        #expect(table.numberOfRows == 1_000)
        func rowsWithViews() -> Int {
            var count = 0
            table.enumerateAvailableRowViews { _, _ in count += 1 }
            return count
        }
        let atFirst = rowsWithViews()
        #expect(atFirst > 0)
        #expect(atFirst < 100)

        var most = 0
        let scrolling = ContinuousClock().measure {
            for row in stride(from: 0, to: 1_000, by: 10) {
                table.scrollRowToVisible(row)
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.displayIfNeeded()
                most = max(most, rowsWithViews())
            }
        }
        #expect(most < 100)
        print("1,000 steps, nested \(isNested): opened in \(opening), 100 jumps in \(scrolling), rows with views \(most)")
        #expect(opening < .seconds(20))
        #expect(scrolling < .seconds(60))
    }
}
