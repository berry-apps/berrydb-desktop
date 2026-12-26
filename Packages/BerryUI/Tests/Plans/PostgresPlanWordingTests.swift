import AppKit
import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Sentences and words for plans that PostgreSQL 16 and 19 made of real
/// statements, cut down to what the words depend on.
@MainActor
@Suite("Words for Postgres plans", .serialized)
struct PostgresPlanWordingTests {
    private func step(
        _ type: String, cost: Double, rows: Double, _ more: String = "", _ below: String...
    ) -> String {
        let more = more.isEmpty ? "" : ", " + more
        return """
            {"Node Type": "\(type)", "Startup Cost": 0, "Total Cost": \(cost), "Plan Rows": \(rows)\(more), \
            "Plans": [\(below.joined(separator: ", "))]}
            """
    }

    private func read(_ plan: String, _ rest: String = "") async throws -> (words: PlanSummaryText, outline: PlanOutline) {
        let raw = RawPlan(
            format: .postgresJSON, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "json")],
            rows: [[.json("[{\"Plan\": \(plan)\(rest)}]")]]
        )
        guard case .plan(let summary, let outline) = await PlanResult.read(raw, statement: "", objects: [], driver: .postgres)
        else { throw CocoaError(.fileReadCorruptFile) }
        return (PlanSummaryText(summary, engine: "PostgreSQL"), outline)
    }

    private let outer = #""Parent Relationship": "Outer""#
    private let inner = #""Parent Relationship": "Inner""#
    private let orders = #""Relation Name": "orders", "Alias": "orders""#
    private func number(_ value: Double) -> String { PlanNumberText.count(value) }

    /// `WHERE note LIKE '%abcd%' ORDER BY id LIMIT 5`, which goes through
    /// most of the index before it has five rows.
    @Test func aWalkThroughAnIndexNamesTableAndIndex() async throws {
        let plan = step("Limit", cost: 2_391, rows: 5, "", step(
            "Index Scan", cost: 4_781, rows: 10, outer + #", "Index Name": "orders_pkey", "Filter": "(note ~~ '%abcd%')", "# + orders
        ))
        let (words, outline) = try await read(plan)
        #expect(words.headline.hasPrefix("Reading orders through index orders_pkey takes "))
        // The step costs more than the plan it is part of.
        #expect(outline.items[1].text.explanation.contains("A step above can end this one early. Its cost is for going on to the end."))
    }

    @Test func aLimitMakesTheRunsOfAJoinAnUpperBound() async throws {
        let lookup = step("Index Scan", cost: 0.3, rows: 1, inner + #", "Relation Name": "customers", "Alias": "c", "Index Name": "pk", "Index Cond": "(id = 1)""#)
        let join = step("Nested Loop", cost: 30_000, rows: 100_000, outer, step("Seq Scan", cost: 2_924, rows: 100_000, outer + ", " + orders), lookup)
        #expect(try await read(join).outline.items[2].text.action.hasPrefix("\(number(100_000)) × "))
        #expect(try await read(join).words.headline.contains(" about \(number(100_000)) times "))
        let limited = try await read(step("Limit", cost: 15_000, rows: 50_000, "", join))
        #expect(limited.outline.items[3].text.action.hasPrefix("≤ \(number(100_000)) × "))
        #expect(limited.words.headline.contains(" up to \(number(100_000)) times "))
    }

    /// Reading all of a table is not returning all of it.
    @Test func aReadWithAConditionSaysWhatItIsFor() async throws {
        func headline(rows: Double, _ filter: String) async throws -> String {
            try await read(step("Sort", cost: 3_182, rows: rows, "", step("Seq Scan", cost: 3_174, rows: rows, outer + ", " + orders + filter))).words.headline
        }
        let filter = #", "Filter": "(product_id = 7)""#
        #expect(try await headline(rows: 199, filter).hasPrefix("Reading all of orders to find about \(number(199)) rows takes "))
        #expect(try await headline(rows: 1, filter).hasPrefix("Reading all of orders to find one row takes "))
        #expect(try await headline(rows: 199, "").hasPrefix("Reading all of orders takes "))
    }

    @Test func aPlanOfOneStepCountsItsRows() async throws {
        let scan = step("Seq Scan", cost: 3_327, rows: 209, orders + #", "Filter": "(product_id = 7)""#)
        #expect(try await read(scan).words.headline == "Reads every row of orders to return about \(number(209)) rows.")
        let index = #", "Index Name": "orders_pkey", "Index Cond": "(id = 7)""#
        func lookup(_ rows: Double) async throws -> String {
            try await read(step("Index Scan", cost: 208, rows: rows, orders + index)).words.headline
        }
        #expect(try await lookup(1) == "Looks up orders by index orders_pkey to return about one row.")
        #expect(try await lookup(40) == "Looks up orders by index orders_pkey to return about \(number(40)) rows.")
    }

    /// An extension can add steps that do not state every number.
    @Test func aNumberTheServerDidNotSendIsADash() async throws {
        let bare = #"{"Node Type": "Custom Scan", "Parent Relationship": "Outer", "Plans": []}"#
        let outline = try await read(step("Sort", cost: 3_182, rows: 199, "", step("Append", cost: 3_174, rows: 199, outer, bare))).outline
        let numbers = try #require(outline.items.last?.numbers)
        #expect(numbers.rows == "–")
        #expect(numbers.amount == "–")
        #expect(outline.items[0].numbers?.rows == number(199))
    }

    /// PostgreSQL adds no cost for the rows a statement writes.
    @Test func aWriteSaysThatWritingIsNotInTheEstimate() async throws {
        let plan = step("ModifyTable", cost: 2_924, rows: 0, #""Operation": "Update", "# + orders, step("Seq Scan", cost: 2_924, rows: 100_000, outer + ", " + orders))
        #expect(try await read(plan).words.notes == ["The estimate leaves out the work of writing the rows and of triggers."])
    }

    @Test func rowsFetchedForEveryRowOfAJoin() async throws {
        let fetch = step(
            "Bitmap Heap Scan", cost: 592, rows: 168, inner + ", " + orders,
            step("Bitmap Index Scan", cost: 6, rows: 168, outer + #", "Index Name": "i", "Index Cond": "(customer_id = c.id)""#)
        )
        let customers = step("Seq Scan", cost: 35, rows: 2_000, outer + #", "Relation Name": "customers", "Alias": "c""#)
        let words = try await read(step("Nested Loop", cost: 1_188_362, rows: 6_000, "", customers, fetch)).words
        #expect(words.headline.hasPrefix("Fetching rows of orders about \(number(2_000)) times takes "))
        // Below a LIMIT for each customer the plan does not tell how often.
        let limited = try await read(step("Nested Loop", cost: 1_188_362, rows: 6_000, "", customers, step(
            "Limit", cost: 594, rows: 3, inner, step("Sort", cost: 595, rows: 168, outer, fetch.replacingOccurrences(of: "Inner", with: "Outer"))
        )))
        #expect(limited.words.headline.hasPrefix("Fetching rows of orders again and again takes "))
    }

    @Test func aTableJoinedWithItselfIsToldApart() async throws {
        func side(_ role: String, _ alias: String) -> String {
            step("Seq Scan", cost: 35, rows: 2_000, role + #", "Relation Name": "customers", "Alias": "\#(alias)""#)
        }
        let words = try await read(step("Nested Loop", cost: 90_000, rows: 5, "", side(outer, "a"), step("Materialize", cost: 45, rows: 2_000, inner, side(outer, "b")))).words
        #expect(words.headline.hasPrefix("Joining customers (a) and customers (b) takes "))
    }

    /// Two more processes help. Each counts as a run, and what the server
    /// expects is for one of them.
    @Test func processesAreNoRepetition() async throws {
        func plan(_ gather: String, _ each: String) -> String {
            step("Gather", cost: 9_000, rows: 100, gather, step("Sort", cost: 8_000, rows: 1_000, outer + each, step(
                "Seq Scan", cost: 1_000, rows: 1_000, outer + #", "Parallel Aware": true, "# + orders + each
            )))
        }
        let measured = try await read(plan(
            #""Actual Rows": 100, "Actual Loops": 1, "Actual Total Time": 90"#, #", "Actual Rows": 33, "Actual Loops": 3, "Actual Total Time": 80"#
        ))
        #expect(measured.outline.items.map(\.text.action) == ["Takes the rows of parallel workers", "Sorts the rows", "Reads every row"])
        let expected = try await read(plan(#""Workers Planned": 2"#, ""))
        #expect(expected.words.headline.hasPrefix("Sorting about \(number(2_400)) rows takes "))

        func filtered(_ isShared: Bool) async throws -> String {
            let more = outer + #", "Filter": "(a = 1)", "Parallel Aware": \#(isShared), "# + orders
            return try await read(step("Gather", cost: 9_000, rows: 100, #""Workers Planned": 2"#, step("Seq Scan", cost: 8_900, rows: 1_000, more)))
                .words.headline
        }
        #expect(try await filtered(true).contains(" to find about \(number(2_400)) rows "))
        // Each process reads the table for itself.
        #expect(try await filtered(false).contains(" to find about \(number(1_000)) rows "))
    }

    @Test func aStepThatIsTurnedOffIsMentionedWhereTheCostDoesNotShowIt() async throws {
        let (words, outline) = try await read(step("Sort", cost: 500, rows: 5, "", step("Seq Scan", cost: 400, rows: 5, outer + #", "Disabled": true, "# + orders)))
        #expect(words.headline.hasPrefix("Reading all of orders takes "))
        #expect(words.notes == ["The plan uses a kind of step that is turned off in the settings of the server."])
        #expect(outline.items[1].text.explanation.contains("This kind of step is turned off in the settings of the server, and is used all the same."))
    }

    /// An UPDATE of 200 rows with a trigger of 2.5 ms.
    @Test func timeOutsideTheStepsIsNamed() async throws {
        func headline(steps: Double, whole: Double, triggers: Double) async throws -> String {
            let times = { (time: Double) in #""Actual Rows": 1, "Actual Loops": 1, "Actual Total Time": \#(time), "# + orders }
            let plan = step("ModifyTable", cost: 7, rows: 0, #""Operation": "Update", "# + times(steps), step("Seq Scan", cost: 7, rows: 200, outer + ", " + times(steps * 0.8)))
            return try await read(plan, #", "Triggers": [{"Trigger Name": "slow", "Time": \#(triggers), "Calls": 200}], "Execution Time": \#(whole)"#).words.headline
        }
        #expect(try await headline(steps: 0.4, whole: 506, triggers: 505) == "Took \(PlanNumberText.time(506)), \(PlanNumberText.time(505.6)) of it in triggers.")
        let half = try await headline(steps: 200, whole: 400, triggers: 0)
        #expect(half.hasPrefix("Took \(PlanNumberText.time(400)), \(PlanNumberText.time(200)) of it outside the steps. Reading all of orders took "))
        #expect(half.hasSuffix(" of the time of the steps."))
        #expect(try await headline(steps: 399, whole: 400, triggers: 0).hasSuffix(" of it."))
        // What a plain SELECT spends around its steps is not worth a look.
        let usual = try await headline(steps: 300, whole: 400, triggers: 0)
        #expect(usual.hasPrefix("Took \(PlanNumberText.time(400)). Reading all of orders took "))
        #expect(usual.hasSuffix(" of the time of the steps."))
    }

    /// PostgreSQL counts the time it compiles in the step that waits for it:
    /// 500 rows read in 96 ms, all of it compiling.
    @Test func timeSpentCompilingIsNotBlamedOnAStep() async throws {
        func read(compiling timing: String, step time: Double = 96.4) async throws -> (words: PlanSummaryText, outline: PlanOutline) {
            let times = #""Actual Rows": 500, "Actual Loops": 1, "Actual Total Time": \#(time), "# + orders
            let never = #""Parent Relationship": "SubPlan", "Actual Rows": 0, "Actual Loops": 0, "Actual Total Time": 0, "# + orders
            return try await self.read(
                step("Seq Scan", cost: 1_587_270, rows: 500, times, step("Seq Scan", cost: 3_174, rows: 200, never)),
                #", "JIT": {"Functions": 8, "Timing": {"Generation": \#(timing)}}, "Execution Time": \#(time + 0.3)"#
            )
        }
        let all = "Took \(PlanNumberText.time(96.7)), about \(PlanNumberText.time(96.6)) of it to compile the statement (JIT)."
        for timing in [#"0.3, "Total": 96.563"#, #"{"Deform": 0.1, "Total": 0.3}, "Total": 96.563"#] {
            let (words, outline) = try await read(compiling: timing)
            #expect(words.headline == all)
            #expect(outline.items.allSatisfy { $0.numbers?.isHeaviest == false })
        }
        // Without the compiling the step still has the larger part.
        #expect(try await read(compiling: #"0.3, "Total": 20"#).words.headline.contains(" Reading all of orders took "))
        #expect(try await read(compiling: #"0.3, "Total": 30"#).words.headline.contains(" Reading all of orders took "))
        #expect(try await read(compiling: "0.3").words.headline.contains(" Reading all of orders took "))
        #expect(try await read(compiling: #"0.3, "Total": 4"#, step: 5).words.headline == "Took \(PlanNumberText.time(5.3)).")

        // Three processes compile side by side.
        let below = step("Seq Scan", cost: 8_000, rows: 5, outer + #", "Actual Rows": 5, "Actual Loops": 3, "Actual Total Time": 60, "# + orders)
        let gather = step("Gather", cost: 9_000, rows: 5, #""Actual Rows": 15, "Actual Loops": 1, "Actual Total Time": 80"#, below)
        let parallel = try await self.read(gather, #", "JIT": {"Timing": {"Total": 150}}, "Execution Time": 80"#).words
        #expect(parallel.headline == "Took \(PlanNumberText.time(80)), about \(PlanNumberText.time(50)) of it to compile the statement (JIT).")
    }

    // MARK: The table and the details

    @Test func theDetailsLeaveOutWhatSaysNothing() {
        let told: [(String, String)] = [
            ("Node Type", "Seq Scan"), ("Parent Relationship", "Outer"), ("Parallel Aware", "false"), ("Async Capable", "false"),
            ("Relation Name", "orders"), ("Schema", "shop"), ("Alias", "o"), ("Startup Cost", "0.00"), ("Shared Hit Blocks", "12"),
            ("Shared Read Blocks", "0"), ("Workers Launched", "0"), ("Heap Fetches", "0"), ("Disabled", "true"),
        ]
        let step = PlanStep(
            id: 0, parent: nil, depth: 0, operation: .fullScan, nativeName: "Seq Scan",
            object: PlanObject(kind: .table, schema: "shop", name: "orders", planName: "o"),
            attributes: told.map { PlanAttribute(name: $0.0, values: [$0.1]) }
        )
        #expect(PlanStepParts(step).others.map(\.name)
            == ["Alias", "Startup Cost", "Shared Hit Blocks", "Workers Launched", "Heap Fetches", "Disabled"])
    }

    /// The table with `width` points for its columns, also where scroll bars
    /// are always shown and take room of their own.
    private func table(_ outline: PlanOutline, width: CGFloat) throws -> (NSOutlineView, NSWindow) {
        let scrollBar = NSScroller.preferredScrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let width = width + scrollBar
        let host = NSHostingView(rootView: PlanOutlineView(outline: outline, engineName: "PostgreSQL").frame(width: width, height: 300))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 300), styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> NSOutlineView? { (view as? NSOutlineView) ?? view.subviews.lazy.compactMap(find).first }
        return (try #require(find(host)), window)
    }

    private var lookups: String {
        step(
            "Nested Loop", cost: 11_420, rows: 100_000, "",
            step("Seq Scan", cost: 35, rows: 2_000, outer + #", "Relation Name": "customers", "Alias": "c""#),
            step("Index Scan", cost: 5.19, rows: 50, inner + #", "Relation Name": "orders", "Alias": "o", "Index Name": "orders_customer_id", "Index Cond": "(o.customer_id = c.id)""#)
        )
    }

    /// In a window of 1,100 points, beside the details.
    @Test func theHeaviestStepIsReadWhole() async throws {
        let outline = try await read(lookups).outline
        let (table, window) = try table(outline, width: 740)
        defer { window.contentView = nil }
        let label = try #require((table.view(atColumn: 0, row: 2, makeIfNecessary: true) as? NSTableCellView)?.textField)
        label.superview?.layoutSubtreeIfNeeded()
        #expect(label.stringValue == "\(number(2_000)) × Finds rows by index orders_customer_id")
        #expect(label.frame.width >= label.intrinsicContentSize.width)
        #expect(table.frame.width <= 741)
    }

    @Test func aCopiedPlanCanBeReadByItself() async throws {
        let outline = try await read(lookups).outline
        let (table, window) = try table(outline, width: 900)
        defer { window.contentView = nil }
        let copied = try #require((table as? CopyingOutlineView)?.copiedText?([0, 1, 2]))
        let shares = outline.items.map { $0.numbers?.shareText ?? "" }
        #expect(copied == """
            Nested Loop  (cost=0..11420.0 rows=100000.0)  \(shares[0])
                  ->  Seq Scan on customers c  (cost=0..35.0 rows=2000.0)  \(shares[1])
                  ->  Index Scan using orders_customer_id on orders o  (cost=0..5.19 rows=50.0)  \(shares[2])
                    Index Cond: (o.customer_id = c.id)
            """)
        #expect((table as? CopyingOutlineView)?.copiedText?([1])?.hasPrefix("Seq Scan on customers c  (cost=") == true)
    }
}
