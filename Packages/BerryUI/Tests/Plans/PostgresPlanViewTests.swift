import AppKit
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Plans of PostgreSQL in the tab, from the documents that the server tests
/// recorded.
@MainActor
@Suite("Postgres plans in a tab", .serialized)
struct PostgresPlanViewTests {
    private static func document(_ name: String, _ server: String = "postgres16", measured: Bool = false) throws -> String {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../BerryCore/Tests/Plans/Fixtures/\(server)/\(name).txt").standardized
        let text = try String(contentsOf: file, encoding: .utf8)
        let estimated = try #require(text.range(of: "\n== estimated ==\n"))
        let actual = try #require(text.range(of: "\n== measured ==\n"))
        return measured ? String(text[actual.upperBound...]) : String(text[estimated.upperBound..<actual.lowerBound])
    }

    private func session(on connection: any DriverConnection = RecordedConnection(matching: .contains)) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .postgres, name: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true),
            dialect: PostgresDialect(), driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: false
        )
    }

    private func read(_ document: String) async throws -> (summary: PlanSummary, outline: PlanOutline) {
        let raw = RawPlan(
            format: .postgresJSON, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "json")], rows: [[.json(document)]]
        )
        guard case .plan(let summary, let outline) = await PlanResult.read(raw, statement: "", objects: [], driver: .postgres)
        else { throw CocoaError(.fileReadCorruptFile) }
        return (summary, outline)
    }

    private func sentence(_ name: String, _ server: String = "postgres16", measured: Bool = false) async throws -> String {
        let summary = try await read(Self.document(name, server, measured: measured)).summary
        return PlanSummaryText(summary, engine: "PostgreSQL").headline
    }

    // MARK: Words

    @Test func theSummaryNamesTheStep() async throws {
        for server in ["postgres16", "postgres19"] {
            #expect(try await sentence("one-step", server).hasPrefix("Reads every row of orders to return about "))
            #expect(try await sentence("one-step-by-index", server) == "Looks up orders by index orders_pkey to return about one row.")
            #expect(try await sentence("nested-loop-lookups", server).hasPrefix("Looking up "))
            #expect(try await sentence("large-sort", server).hasPrefix("Sorting about "))
            #expect(try await sentence("large-sort", server).hasSuffix(" of the estimated cost."))
            #expect(try await sentence("large-sort", server, measured: true).hasPrefix("Took "))
        }
        #expect(try await sentence("step-turned-off") == "The costs of this plan cannot be compared.")
    }

    /// Every step of the recorded plans has words, a symbol that exists and
    /// a translation.
    @Test func everyStepHasWords() async throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../BerryCore/Tests/Plans/Fixtures/postgres19").standardized
        for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) where file.hasSuffix(".txt") {
            for item in try await read(Self.document(String(file.dropLast(4)), "postgres19")).outline.items {
                #expect(!item.text.action.isEmpty)
                #expect(item.text.action != "BerryDB does not know this step", "\(item.text.native)")
                #expect(item.text.symbolName != "questionmark", "\(item.text.native)")
                #expect(NSImage(systemSymbolName: item.text.symbolName, accessibilityDescription: nil) != nil, "\(item.text.symbolName)")
            }
        }
    }

    /// What a step does is the subject of its sentence in both languages, and
    /// every sentence is translated.
    @Test func theSentencesInBothLanguages() throws {
        func bundle(_ language: String) throws -> Bundle {
            let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
            return try #require(Bundle(path: path))
        }
        func texts(_ standout: PlanStandout, _ language: String) throws -> [String] {
            let text = try PlanSummaryText(PlanSummary(finding: .standsOut(standout)), engine: "PostgreSQL", bundle: bundle(language))
            return [text.headline] + text.notes
        }
        let works: [(PlanWork, String)] = [
            (.readingAll(of: "a"), "Reading all of a"), (.reading("a"), "Reading a"), (.readingIndex("i", table: "a"), "Reading all of index i"),
            (.searching("a", index: "i"), "Looking up a by index i"),
            (.searchingAgain("a", index: "i", times: PlanRepeats(times: 40)), "Looking up a by index i about 40 times"),
            (.readingAgain("a", times: PlanRepeats(times: 40)), "Reading a about 40 times"),
            (.readingAgain("a", times: PlanRepeats(times: 40, isAtMost: true)), "Reading a up to 40 times"),
            (.fetchingAgain("a", times: PlanRepeats(times: 40)), "Fetching rows of a about 40 times"),
            (.fetchingManyTimes("a"), "Fetching rows of a again and again"),
            (.searchingManyTimes("a", index: "i"), "Looking up a by index i again and again"),
            (.readingThrough("a", index: "i"), "Reading a through index i"),
            (.readingAll(of: "a", finding: 40), "Reading all of a to find about 40 rows"),
            (.readingAll(of: "a", finding: 1), "Reading all of a to find one row"), (.joining("a", "b"), "Joining a and b"),
            (.joiningMany(3), "Joining the results of 3 tables"), (.sorting(rows: 40), "Sorting about 40 rows"),
            (.grouping(rows: 40), "Grouping about 40 rows"), (.writing(to: "a"), "Writing to a"), (.other("Gather"), "The step Gather"),
            (.readingManyTimes("a"), "Reading a again and again"), (.fetching("a"), "Fetching rows of a"),
        ]
        for (work, words) in works {
            let heavy = PlanStandout(finding: .heaviest(work, share: 0.5, isApproximate: false), basis: .cost, total: 500)
            let half = PlanNumberText.share(0.5)
            #expect(try texts(heavy, "en") == ["\(words) takes \(half) of the estimated cost."])
            let vietnamese = try texts(heavy, "vi")
            #expect(vietnamese != ["\(words) takes \(half) of the estimated cost."])
            #expect(!vietnamese[0].contains("about") && !vietnamese[0].contains(" of "))
            let one = PlanStandout(finding: .onlyStep(work, rows: 40), basis: .cost, total: 500)
            #expect(try texts(one, "en") != texts(one, "vi"))
        }
        let guess = PlanStandout(finding: .heaviest(.reading("a"), share: 0.5, isApproximate: true), basis: .time, total: 2_000)
        #expect(try texts(guess, "en")[0].hasSuffix(" Reading a took about \(PlanNumberText.share(0.5)) of it."))
        for finding in [
            PlanStandout.Finding.small, .compiling(time: 9), .stepTurnedOff, .noNumbers, .spread(.reading("a"), share: 0.1, isApproximate: false),
        ] {
            let standout = PlanStandout(finding: finding, basis: .cost, total: 8)
            for (english, vietnamese) in try zip(texts(standout, "en"), texts(standout, "vi")) { #expect(english != vietnamese) }
        }
        let small = PlanStandout(finding: .small, basis: .cost, total: 8)
        #expect(try texts(small, "en") == ["The server expects this to be cheap (cost 8)."])
    }

    @Test func numbersInTheWayOfTheRegion() {
        let english = Locale(identifier: "en_US"), german = Locale(identifier: "de_DE")
        #expect(PlanNumberText.share(0.824, locale: english) == "82%")
        #expect(PlanNumberText.share(0.824, isApproximate: true, locale: english) == "≈82%")
        #expect(PlanNumberText.share(0.004, isApproximate: true, locale: english) == "<1%")
        #expect(PlanNumberText.share(0, locale: english) == "0%")
        #expect(PlanNumberText.share(0.996, isApproximate: true, locale: english) == ">99%")
        #expect(PlanNumberText.share(1, locale: english) == "100%")
        #expect(PlanNumberText.share(1 - 1e-12, locale: english) == "100%")
        #expect(PlanNumberText.count(48_000, locale: english) == "48,000")
        #expect(PlanNumberText.cost(18_340.4, locale: german) == "18.340")
        #expect(PlanNumberText.cost(0.29, locale: english) == "0.29")
        #expect(PlanNumberText.time(0.031, locale: english) == "0.031 ms")
        #expect(PlanNumberText.time(312.4, locale: english) == "312 ms")
        #expect(PlanNumberText.time(2_412, locale: english) == "2.4 s")
        #expect(PlanNumberText.time(72_000, locale: english) == "1m 12s")
    }

    // MARK: The table

    @Test func onlyAHeavyStepIsMarked() async throws {
        for (name, isMarked) in [("one-step", false), ("small-table", false), ("large-sort", true), ("step-turned-off", false)] {
            let (_, outline) = try await read(Self.document(name))
            #expect(outline.items.contains { $0.numbers?.isHeaviest == true } == isMarked, "\(name)")
            #expect(outline.items.allSatisfy { $0.numbers?.rows != "–" }, "\(name)")
        }
        let sort = try await read(Self.document("large-sort")).outline
        let heaviest = try #require(sort.items.first { $0.numbers?.isHeaviest == true })
        #expect(sort.start === heaviest)
        #expect(heaviest.spokenText(basis: .cost).hasSuffix(" of the estimated cost, the heaviest step"))
        #expect(!(try await read(Self.document("one-step")).outline.hasShares))
    }

    private func table(_ outline: PlanOutline, width: CGFloat) throws -> (NSOutlineView, NSWindow) {
        let host = NSHostingView(rootView: PlanOutlineView(outline: outline, engineName: "PostgreSQL").frame(width: width, height: 300))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 300), styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> NSOutlineView? {
            (view as? NSOutlineView) ?? view.subviews.lazy.compactMap(find).first
        }
        return (try #require(find(host)), window)
    }

    @Test func aNarrowTableDropsWhatTheDetailsHave() async throws {
        let outline = try await read(Self.document("join-of-three-tables")).outline
        for (width, shown) in [
            (900.0, ["action", "target", "rows", "amount", "share", "native"]), (620, ["action", "target", "rows", "share", "native"]),
            (440, ["action", "target", "share"]),
        ] {
            let (table, window) = try table(outline, width: width)
            defer { window.contentView = nil }
            #expect(table.tableColumns.filter { !$0.isHidden }.map(\.identifier.rawValue) == shown, "\(width)")
            #expect(table.frame.width <= width + 1, "\(width)")
            #expect(table.selectedRow >= 0)
        }
    }

    /// A number that is cut off reads as a smaller one.
    @Test func longNumbersAreShownWhole() async throws {
        let document = #"""
        [{"Plan": {"Node Type": "Sort", "Startup Cost": 0, "Total Cost": 9876543210, "Plan Rows": 98765432101, "Plans": [
        {"Node Type": "Seq Scan", "Relation Name": "events", "Startup Cost": 0, "Total Cost": 3456789012,
        "Plan Rows": 98765432101, "Parent Relationship": "Outer"}]}}]
        """#
        let outline = try await read(document).outline
        for (width, shown) in [(900.0, ["rows", "amount"]), (620, ["rows"])] {
            let (table, window) = try table(outline, width: width)
            defer { window.contentView = nil }
            let numbers = table.tableColumns.enumerated().filter { ["rows", "amount"].contains($1.identifier.rawValue) && !$1.isHidden }
            #expect(numbers.map(\.element.identifier.rawValue) == shown, "\(width)")
            for (index, _) in numbers {
                let label = try #require((table.view(atColumn: index, row: 0, makeIfNecessary: true) as? NSTableCellView)?.textField)
                label.superview?.layoutSubtreeIfNeeded()
                #expect(label.frame.width >= label.intrinsicContentSize.width, "\(label.stringValue)")
            }
            #expect(table.frame.width <= width + 1, "\(width)")
        }
    }

    @Test func branchesThatTakeNextToNothingStartClosed() async throws {
        let scan = { (cost: Int) in
            #"{"Node Type": "Seq Scan", "Relation Name": "t", "Startup Cost": 0, "Total Cost": \#(cost), "Plan Rows": 1, "Parent Relationship": "Outer"}"#
        }
        let parts = (0..<150).map { index in
            #"""
            {"Node Type": "Sort", "Startup Cost": 0, "Total Cost": \#(index == 7 ? 9_000 : 2), "Plan Rows": 1, \#
            "Parent Relationship": "Member", "Plans": [\#(scan(index == 7 ? 8_000 : 1))]}
            """#
        }
        let outline = try await read(
            #"[{"Plan": {"Node Type": "Append", "Startup Cost": 0, "Total Cost": 9298, "Plan Rows": 1, "Plans": [\#(parts.joined(separator: ","))]}}]"#
        ).outline
        #expect(outline.items.count == 301)
        let (table, window) = try table(outline, width: 700)
        defer { window.contentView = nil }
        #expect(table.numberOfRows == 1 + 150 + 1)
        #expect((table.item(atRow: table.selectedRow) as? PlanOutline.Item)?.numbers?.isHeaviest == true)
    }

    // MARK: Details

    @Test func theDetailsHaveConditionsFirstAndTheOutputLast() throws {
        let step = PlanStep(
            id: 0, parent: nil, depth: 0, operation: .fullScan, nativeName: "Seq Scan",
            object: PlanObject(kind: .table, schema: "shop", name: "orders", planName: "o"),
            attributes: [
                PlanAttribute(name: "Output", values: ["id", "note"]), PlanAttribute(name: "Alias", values: ["o"]),
                PlanAttribute(name: "Filter", values: ["(o.id > 5)"]),
            ]
        )
        let parts = PlanStepParts(step)
        #expect(parts.object == "shop.orders")
        #expect(parts.conditions.map(\.name) == ["Filter"])
        #expect(parts.others.map(\.name) == ["Alias"])
        #expect(parts.output == ["id", "note"])
    }

    // MARK: Copy and save

    /// The columns of the table with their numbers, steps in branches that
    /// start closed, and what stands above them.
    @Test func thePlanIsCopiedAsMarkdown() async throws {
        let document = #"""
        [{"Plan": {"Node Type": "Hash Join", "Startup Cost": 1, "Total Cost": 100, "Plan Rows": 5, "Plans": [
        {"Node Type": "Seq Scan", "Relation Name": "a|b", "Alias": "a|b", "Startup Cost": 0, "Total Cost": 90, "Plan Rows": 1200, "Parent Relationship": "Outer"},
        {"Node Type": "Hash", "Startup Cost": 1, "Total Cost": 1, "Plan Rows": 9, "Parent Relationship": "Inner", "Plans": [
        {"Node Type": "Seq Scan", "Relation Name": "c", "Alias": "c", "Startup Cost": 0, "Total Cost": 1, "Parent Relationship": "Outer"}]}]}}]
        """#
        let (summary, outline) = try await read(document)
        let plan = PlanResult(statement: "SELECT 1", session: session(), missingRowLimit: 500)
        let words = PlanSummaryText(summary, engine: "PostgreSQL")
        let text = plan.markdown(summary, outline)
        let lines = text.components(separatedBy: "\n")

        #expect(lines.first == words.headline)
        #expect(text.contains("\n\nEstimated, not run · cost 100 · PostgreSQL · Run returns at most 500 rows\n\n| What it does |"))
        #expect(!text.contains("shop"))
        let table = Array(lines.drop { !$0.hasPrefix("|") }.dropLast())
        #expect(table.count == 2 + outline.items.count)
        #expect(table[0] == "| What it does | On | Est. rows | Cost | % of cost | PostgreSQL |")
        #expect(table[1] == "|---|---|---|---|---|---|")
        #expect(table[3].hasPrefix("| \u{2003}└ Reads every row | a\\|b | "))
        #expect(table[3].contains("| 90 | ▲ "))
        #expect(table[3].hasSuffix(" | Seq Scan |"))
        #expect(table[5].hasPrefix("| \u{2003}\u{2003}└ "))
        // The server left out how many rows.
        #expect(table[5].contains(" | c | – | "))
    }

    @Test func theDocumentOfTheServerIsSavedAsItCame() async throws {
        let document = "[\n  {\"Plan\": {\"Node Type\": \"Result\", \"Total Cost\": 1.10}}\n]"
        let buffer = await buffer(document)
        #expect(buffer.originalPlan.text == document)
        #expect(buffer.originalPlan.fileExtension == "json")
    }

    // MARK: In the editor

    private func finish(_ document: EditorDocument) async throws -> EditorResult {
        try await until { await !document.isRunning }
        return try #require(document.results.last)
    }

    @Test func explainAsksForAPlanWithNumbersAndRunsNothing() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("EXPLAIN", columns: ["QUERY PLAN"], rows: [[.json(try Self.document("one-step"))]]),
        ])
        let document = EditorDocument(title: "Plan", text: "SELECT * FROM orders WHERE product_id = 7")
        document.explain(on: session(on: connection))
        let result = try await finish(document)
        guard case .plan(let summary, _) = result.plan?.reading else {
            Issue.record("not read")
            return
        }
        #expect(PlanSummaryText(summary, engine: "PostgreSQL").headline.hasPrefix("Reads every row of orders"))
        let sent = connection.statements.filter { $0.contains("orders") }
        #expect(!sent.isEmpty)
        #expect(sent.allSatisfy { $0.hasPrefix("EXPLAIN (VERBOSE, FORMAT JSON) ") && !$0.contains("ANALYZE") })
    }

    /// People who type their own EXPLAIN get the tree of text as before.
    @Test func aTypedTextPlanKeepsItsTree() async throws {
        let rows: [[BerryValue]] = [[.text("Sort  (cost=1.00..2.00 rows=1 width=4) (actual time=0.1..0.2 rows=1 loops=1)")],
                                    [.text("  ->  Seq Scan on orders  (cost=0.00..1.00 rows=1 width=4)")]]
        let connection = RecordedConnection(matching: .contains, replies: [.rows("EXPLAIN", columns: ["QUERY PLAN"], rows: rows)])
        let document = EditorDocument(title: "Typed", text: "EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders ORDER BY 1")
        document.run(.all, on: session(on: connection), presenter: nil)
        let result = try await finish(document)
        #expect(result.plan == nil)
        #expect(result.buffer.rows == rows)
    }

    @Test func aTypedPlanInJSONIsRead() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("EXPLAIN", columns: ["QUERY PLAN"], rows: [[.json(try Self.document("large-sort", measured: true))]]),
        ])
        let document = EditorDocument(title: "Typed", text: "EXPLAIN (ANALYZE, FORMAT JSON) SELECT * FROM orders ORDER BY note")
        document.run(.all, on: session(on: connection), presenter: nil)
        guard case .plan(let summary, let outline) = try await finish(document).plan?.reading else {
            Issue.record("not read")
            return
        }
        #expect(PlanSummaryText(summary, engine: "PostgreSQL").headline.hasPrefix("Took "))
        #expect(outline.isMeasured)
    }

    /// Closing the tab does the same.
    @Test func stoppingEndsTheReadingOfAPlan() async throws {
        let raw = RawPlan(
            format: .postgresJSON, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "json")],
            rows: [[.json(try Self.document("one-step"))]]
        )
        let reading = Task { await PlanResult.read(raw, statement: "", objects: [], driver: .postgres) }
        reading.cancel()
        guard case .stopped = await reading.value else {
            Issue.record("read all the same")
            return
        }
    }

    @Test func aFailureSaysWhatCanBeDone() {
        func title(_ statement: String, _ message: String) -> String? {
            PlanResult(statement: statement, session: session()).failureTitle(for: message)
        }
        let unbound = "bind message supplies 0 parameters, but prepared statement \"\" requires 1"
        #expect(title("SELECT $1", unbound)?.hasPrefix("This statement has parameters such as $1.") == true)
        #expect(title("SELECT $1", "Connection lost: reset by peer") == nil)
        #expect(title("SELECT 1", unbound) == nil)
        #expect(title("explain SELECT 1", "syntax error at or near \"explain\"")?.hasPrefix("This text already starts with EXPLAIN.") == true)
        for word in ["VACUUM", "SELCT"] {
            #expect(title("\(word) a", "syntax error at or near \"\(word)\"")?.hasPrefix("Only statements such as SELECT") == true)
        }
        #expect(title("VACUUM", "Connection lost: reset by peer") == nil)
        #expect(title("SELECT 1 FORM t", "syntax error at or near \"t\"") == nil)
    }

    /// A document as PostgreSQL 16 and 19 send it for `DO INSTEAD NOTHING`.
    @Test func anEmptyListIsAStatementThatARuleTookAway() {
        #expect(PlanResult.isEmptyList("[\n]"))
        #expect(!PlanResult.isEmptyList("[\n  \"Utility Statement\"\n]"))
    }

    /// The largest plan the reader takes, and one with a long list of values.
    @Test func largePlansOpenQuickly() async throws {
        func measure(_ document: String) async throws -> (read: Duration, shown: Duration) {
            let clock = ContinuousClock()
            let start = clock.now
            let outline = try await read(document).outline
            let ready = clock.now
            let (table, window) = try table(outline, width: 900)
            defer { window.contentView = nil }
            #expect(table.numberOfRows > 0)
            return (ready - start, clock.now - ready)
        }
        let scans = (0..<4_999).map { index in
            #"{"Node Type": "Seq Scan", "Relation Name": "events_\#(index)", "Startup Cost": 0, "Total Cost": 20, "Plan Rows": 100, "Parent Relationship": "Member"}"#
        }
        let wide = try await measure(
            #"[{"Plan": {"Node Type": "Append", "Startup Cost": 0, "Total Cost": 104000, "Plan Rows": 499900, "Plans": [\#(scans.joined(separator: ","))]}}]"#
        )
        print("plan of 5,000 steps: read in \(wide.read), shown in \(wide.shown)")
        #expect(wide.shown < .seconds(2))
    }

    private func buffer(_ document: String) async -> ResultBuffer {
        let buffer = ResultBuffer()
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns([ColumnMeta(name: "QUERY PLAN", declaredType: "json")]))
            continuation.yield(.rows([[.json(document)]]))
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        return buffer
    }

    // MARK: Pictures

    private func view(
        _ statement: String, _ document: String, missingRowLimit: Int? = 1_000, original: Bool = false,
        showsDetails: Bool? = nil
    ) async throws -> PlanResultView {
        let buffer = await buffer(document)
        var plan = PlanResult(statement: statement, session: session(), missingRowLimit: missingRowLimit)
        let (summary, outline) = try await read(document)
        plan.reading = .plan(summary, outline)
        return PlanResultView(plan: plan, buffer: buffer, showsOriginal: original, showsDetails: showsDetails)
    }

    private func write(_ name: String, width: CGFloat = 700, height: CGFloat = 360, _ view: some View) async throws {
        try await ViewSnapshot.write("plan-postgres-\(name)", size: NSSize(width: width, height: height), view)
    }

    @Test func pictures() async throws {
        try await write("table", view("SELECT 1", Self.document("join-of-three-tables")))
        try await write("details", width: 1_100, view("SELECT 1", Self.document("join-of-three-tables")))
        try await write("nested-loop", width: 1_100, view("SELECT 1", Self.document("nested-loop-lookups")))
        try await write("subquery", width: 1_100, view("SELECT 1", Self.document("subquery-in-filter", "postgres19")))
        try await write("one-step", view("SELECT 1", Self.document("one-step")))
        try await write("bitmap", view("SELECT 1", Self.document("bitmap")))
        try await write("cheap", view("SELECT * FROM products ORDER BY price", """
            [{"Plan": {"Node Type": "Sort", "Startup Cost": 7.8, "Total Cost": 8.3, "Plan Rows": 40, "Plans": [
            {"Node Type": "Seq Scan", "Relation Name": "products", "Startup Cost": 0, "Total Cost": 1.4, "Plan Rows": 40,
            "Parent Relationship": "Outer"}]}}]
            """))
        try await write("narrow", width: 560, view("SELECT 1", Self.document("join-of-three-tables")))
        try await write("narrow-details", width: 560, view("SELECT 1", Self.document("join-of-three-tables"), showsDetails: true))
        try await write("measured", width: 1_100, view("SELECT 1", Self.document("large-sort", measured: true), missingRowLimit: nil))
        try await write("turned-off", view("SELECT 1", Self.document("step-turned-off")))
        try await write("original", view("SELECT 1", Self.document("one-step"), original: true))
        let steps = try await view("SELECT 1", Self.document("one-step"))
        try await write("actions", width: 360, height: 40, HStack(spacing: 6) {
            PlanActions(plan: steps.plan, buffer: steps.buffer, showsOriginal: .constant(false))
        })
        let scans = (0..<999).map { index in
            #"""
            {"Node Type": "Seq Scan", "Relation Name": "events_\#(index)", "Startup Cost": 0, "Total Cost": \#(20 + index % 7), \#
            "Plan Rows": 100, "Parent Relationship": "Member"}
            """#
        }
        try await write("1000-steps", view(
            "SELECT 1",
            #"[{"Plan": {"Node Type": "Append", "Startup Cost": 0, "Total Cost": 24000, "Plan Rows": 99900, "Plans": [\#(scans.joined(separator: ","))]}}]"#
        ))
        try await write("write", width: 1_100, view("UPDATE orders SET total = 0", """
            [{"Plan": {"Node Type": "ModifyTable", "Operation": "Update", "Relation Name": "orders", "Startup Cost": 0,
            "Total Cost": 2924, "Plan Rows": 0, "Plans": [{"Node Type": "Seq Scan", "Relation Name": "orders",
            "Startup Cost": 0, "Total Cost": 2924, "Plan Rows": 100000, "Parent Relationship": "Outer"}]}}]
            """, missingRowLimit: nil))
        try await write("trigger", width: 1_100, height: 760, view("UPDATE orders SET total = 0 WHERE customer_id = 7", """
            [{"Plan": {"Node Type": "ModifyTable", "Operation": "Update", "Relation Name": "orders", "Startup Cost": 0,
            "Total Cost": 7, "Plan Rows": 0, "Actual Rows": 0, "Actual Loops": 1, "Actual Total Time": 0.42, "Plans": [
            {"Node Type": "Seq Scan", "Relation Name": "orders", "Startup Cost": 0, "Total Cost": 7, "Plan Rows": 200,
            "Actual Rows": 200, "Actual Loops": 1, "Actual Total Time": 0.03, "Parent Relationship": "Outer"}]},
            "Settings": {"work_mem": "64MB", "random_page_cost": "1.1"}, "Planning Time": 0.1,
            "JIT": {"Functions": 4, "Options": {"Inlining": false}, "Timing": {"Total": 12.5}}, "Triggers": [{"Trigger Name": "touch", "Relation": "orders", "Time": 505.8, "Calls": 200}],
            "Execution Time": 506.3}]
            """, missingRowLimit: nil))
        for (name, statement, message) in [
            ("error-parameter", "SELECT * FROM orders WHERE id = $1",
             "bind message supplies 0 parameters, but prepared statement \"\" requires 1"),
            ("error", "SELECT * FROM nope", "relation \"nope\" does not exist"),
            ("error-explain", "EXPLAIN SELECT 1", "syntax error at or near \"EXPLAIN\""),
        ] {
            let failed = ResultBuffer()
            failed.consume(AsyncThrowingStream { $0.finish(throwing: DriverError.queryFailed(message: message, code: nil)) })
            await failed.waitUntilFinished()
            try await write(name, PlanResultView(
                plan: PlanResult(statement: statement, session: session()), buffer: failed, showsOriginal: false
            ))
        }
        for (name, reading, document) in [
            ("no-steps", PlanResult.Reading.noSteps, "[\n]"), ("unreadable", .unreadable(isTooLarge: false), "[{\"Plan\": 1}]"),
            ("stopped", .stopped, "[]"),
        ] {
            var plan = PlanResult(statement: "INSERT INTO blocked VALUES (1)", session: session(), missingRowLimit: 1_000)
            plan.reading = reading
            let buffer = ResultBuffer()
            buffer.consume(AsyncThrowingStream { continuation in
                continuation.yield(.columns([ColumnMeta(name: "QUERY PLAN", declaredType: "json")]))
                continuation.yield(.rows([[.json(document)]]))
                continuation.finish()
            })
            await buffer.waitUntilFinished()
            try await write(name, PlanResultView(plan: plan, buffer: buffer, showsOriginal: false))
        }
        try await write("waiting", PlanResultView(
            plan: PlanResult(statement: "SELECT 1", session: session(), requestedAt: Date(timeIntervalSinceNow: -12)),
            buffer: ResultBuffer(), showsOriginal: false
        ))
    }
}
