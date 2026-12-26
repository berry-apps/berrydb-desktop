import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Sentences and words for plans of SQL Server.
@MainActor
@Suite("Words for SQL Server plans", .serialized)
struct SQLServerPlanWordingTests {
    /// An operator with the attributes the reader needs. `body` is the element
    /// named after the operator.
    private func step(
        _ physical: String, _ logical: String? = nil, cost: Double = 1, runs: Int = 1, _ body: String = "<Op></Op>"
    ) -> String {
        """
        <RelOp PhysicalOp="\(physical)" LogicalOp="\(logical ?? physical)" EstimateRows="500" \
        EstimatedTotalSubtreeCost="\(cost)" EstimateRebinds="\(runs - 1)" EstimateRewinds="0">\(body)</RelOp>
        """
    }

    private func object(_ table: String, _ index: String? = nil, _ kind: String = "Heap") -> String {
        "<Object Schema=\"[dbo]\" Table=\"[\(table)]\" \(index.map { "Index=\"[\($0)]\" " } ?? "")IndexKind=\"\(kind)\"></Object>"
    }

    private func read(_ steps: String) async throws -> (words: PlanSummaryText, outline: PlanOutline, document: String) {
        let document = """
            <ShowPlanXML xmlns="http://schemas.microsoft.com/sqlserver/2004/07/showplan"><BatchSequence><Batch><Statements>\
            <StmtSimple StatementText="SELECT" StatementType="SELECT"><QueryPlan>\(steps)</QueryPlan></StmtSimple>\
            </Statements></Batch></BatchSequence></ShowPlanXML>
            """
        let raw = RawPlan(
            format: .sqlServerShowplanXML, columns: [ColumnMeta(name: "plan", declaredType: "")], rows: [[.text(document)]]
        )
        guard case .plan(let summary, let outline) = await PlanResult.read(raw, statement: "SELECT", objects: [], driver: .sqlserver)
        else { throw CocoaError(.fileReadCorruptFile) }
        return (PlanSummaryText(summary, engine: "SQL Server"), outline, document)
    }

    @Test func lookupsThatTakeTheMost() async throws {
        let seek = step("Index Seek", cost: 0.01, "<IndexScan>\(object("orders", "by_customer", "NonClustered"))</IndexScan>")
        let lookup = step(
            "Clustered Index Seek", cost: 1.5, runs: 50, #"<IndexScan Lookup="1">\#(object("orders", "orders_pkey", "Clustered"))</IndexScan>"#
        )
        let (words, outline, _) = try await read(step("Nested Loops", "Inner Join", cost: 1.6, "<NestedLoops>\(seek)\(lookup)</NestedLoops>"))
        #expect(words.headline == "Fetching rows of orders about 50 times takes 94% of the estimated cost.")
        #expect(outline.items.map(\.text.action) == [
            "Joins row by row", "Finds rows by index by_customer", "50 × Fetches the matching rows",
        ])
        #expect(outline.totalCost == 1.6)
        // The rows are of one run, the cost is of all.
        let facts = PlanStepFact.facts(of: outline.items[2], basis: .cost)
        #expect(facts.map(\.name) == ["Part of the cost", "Estimated rows, each run", "Estimated runs", "Cost"])
        #expect(outline.items[2].copiedLines == [
            "Clustered Index Seek using orders_pkey on orders  (cost=\(PlanNumberText.cost(1.5)) rows=500)  94%",
        ])
    }

    @Test func aSmallCostIsNotZero() async throws {
        let insert = step("Clustered Index Insert", "Insert", cost: 0.0132, "<Update>\(object("orders", "orders_pkey", "Clustered"))\(step("Constant Scan", cost: 0.00015))</Update>")
        let (words, outline, _) = try await read(insert)
        #expect(words.headline == "The server expects this to be cheap (cost \(0.013.formatted())).")
        #expect(words.notes == ["Triggers are not part of this plan."])
        #expect(outline.items.map(\.text.action) == ["Adds rows", "Works out values without a table"])
    }

    @Test func aTemporaryIndexIsNamed() async throws {
        let scan = step("Table Scan", cost: 1, "<TableScan>\(object("orders"))</TableScan>")
        let spool = step("Index Spool", "Eager Spool", cost: 6, """
            <Spool><SeekPredicateNew><SeekKeys><Prefix ScanType="EQ"><RangeColumns><ColumnReference Table="[orders]" Column="city">\
            </ColumnReference></RangeColumns><RangeExpressions><ScalarOperator ScalarString="[@1]"></ScalarOperator>\
            </RangeExpressions></Prefix></SeekKeys></SeekPredicateNew>\(scan)</Spool>
            """)
        let (words, outline, _) = try await read(spool)
        #expect(words.headline == "Building a temporary index on orders takes 83% of the estimated cost.")
        #expect(outline.items.map(\.text.action) == ["Finds rows by orders.city = [@1] in a temporary index", "Reads every row"])
    }

    @Test func aStatementThatRunsOthers() async throws {
        let second = "</QueryPlan></StmtSimple><StmtSimple StatementText=\"DELETE\" StatementType=\"DELETE\"><QueryPlan>"
        let (words, outline, _) = try await read(step("Constant Scan") + second + step("Constant Scan"))
        #expect(words.headline == "This statement runs others. The plan does not tell which of them run, or how often.")
        #expect(outline.items.map(\.text.action) == [
            "One of the statements", "Works out values without a table", "One of the statements", "Works out values without a table",
        ])
        #expect(outline.items.map(\.text.native) == ["SELECT", "Constant Scan", "DELETE", "Constant Scan"])
        #expect(!outline.hasShares && outline.totalCost == nil)
    }

    /// What to do next, and what the numbers do not tell.
    @Test func whatTheServerWarnsAbout() async throws {
        let join = step("Nested Loops", "Inner Join", "<Warnings NoJoinPredicate=\"1\"></Warnings><NestedLoops></NestedLoops>")
        let function = "</QueryPlan><UDF><Statements><StmtSimple StatementType=\"RETURN\"></StmtSimple></Statements></UDF><QueryPlan>"
        let both = try await read(join + function).words
        #expect(both.notes == [
            "A join has no condition, so it pairs every row of one side with every row of the other.",
            "The cost leaves out the work of the functions that the statement calls.",
        ])
        #expect(both.advice == nil)
        #expect(try await words(of: "converted").notes
            == ["A value is converted before it is compared, which can keep the server from searching an index."])
        // The index that the server suggests is a finding.
        #expect(try await words(of: "scan-filter").advice == nil)
    }

    private func words(of name: String) async throws -> PlanSummaryText {
        let raw = RawPlan(
            format: .sqlServerShowplanXML, columns: [ColumnMeta(name: "plan", declaredType: "")],
            rows: [[.text(try PlanPicture.document(name, in: "mssql2022"))]]
        )
        guard case .plan(let summary, _) = await PlanResult.read(raw, statement: "SELECT", objects: [], driver: .sqlserver)
        else { throw CocoaError(.fileReadCorruptFile) }
        return PlanSummaryText(summary, engine: "SQL Server")
    }

    /// A text view takes seconds to lay out one long line.
    @Test func theOriginalIsShownInLines() {
        #expect(PlanDocumentView.lines(of: "<ShowPlanXML><a b=\"1\"/></ShowPlanXML>") == "<ShowPlanXML>\n<a b=\"1\"/>\n</ShowPlanXML>")
        #expect(PlanDocumentView.lines(of: "{\"a\": \"><\"}") == "{\"a\": \"><\"}")
    }

    /// Every operator has words of its own.
    @Test func everyStepHasWords() async throws {
        let operators = """
            Adaptive Join|Inner Join;Assert;Bitmap|Bitmap Create;Clustered Index Merge|Merge;Table Delete|Delete;\
            Clustered Update|Update;Collapse;Compute Scalar;Concatenation;Deleted Scan;Filter;Hash Match|Aggregate;\
            Hash Match|Flow Distinct;Hash Match|Inner Join;Hash Match|Union;Merge Interval;Merge Join|Concatenation;\
            Parallelism|Gather Streams;Parallelism|Repartition Streams;Remote Insert;Remote Query;Segment;Sequence;\
            Sequence Project|Compute Scalar;Sort|Distinct Sort;Sort|TopN Sort;Stream Aggregate|Aggregate;Switch;\
            Table Spool|Lazy Spool;Table-valued function;Top
            """
        var actions: [String] = []
        for names in operators.split(separator: ";").map({ $0.split(separator: "|").map(String.init) }) {
            actions.append(try await read(step(names[0], names.last)).outline.items[0].text.action)
        }
        #expect(actions == [
            "Joins, in a way chosen while it runs", "Checks the rows", "Builds a filter from its rows",
            "Adds, changes or deletes rows", "Deletes rows", "Changes rows", "Prepares the changes", "Works out values",
            "Puts several results together", "Reads the changed rows", "Keeps the rows that match", "Groups the rows",
            "Removes duplicates", "Joins in memory", "Puts several results together", "Puts overlapping ranges together",
            "Puts several results together", "Takes the rows of parallel workers", "Shares the rows out to parallel workers",
            "Writes to another server", "Reads from another server", "Marks where a new group begins",
            "Runs its steps one after the other", "Works out window functions", "Removes duplicates", "Sorts the rows",
            "Puts all rows together into one", "Takes one of its inputs", "Keeps rows to give them again", "Runs the function",
            "Stops after enough rows",
        ])
    }

    /// Measuring is named only where it is offered.
    @Test func aPlanWithoutTheValuesNamesWhatHasThem() {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlserver, name: "Shop"),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(explain: true),
            dialect: TestSQLDialect(), driverDisplayName: "SQL Server", tunnel: nil, recordHistory: false
        )
        var plan = PlanResult(statement: "SELECT * FROM t WHERE id = :id", session: session)
        #expect(plan.differencesFromRun.isEmpty && plan.valuesNote == nil)
        plan.isForAnyValue = true
        #expect(plan.differencesFromRun == ["Estimated without the parameter values"])
        #expect(plan.valuesNote?.contains("VIEW SERVER STATE") == true)
        #expect(plan.valuesNote?.contains("Run and Measure") == false)
        plan.canBeMeasured = true
        #expect(plan.valuesNote?.contains("Run and Measure") == true)
    }

    /// The tools of SQL Server open the file by its name.
    @Test func theDocumentIsSavedAsAShowplan() async throws {
        let document = try await read(step("Constant Scan")).document
        let plan = await PlanPicture.buffer(document).originalPlan
        #expect(plan.fileExtension == "sqlplan" && plan.text == document)
    }

    /// Saved only on request (`ViewSnapshot`).
    @Test func pictures() async throws {
        for (name, statement) in [
            ("join-of-three-tables", "SELECT c.name, o.id, p.name FROM orders o JOIN customers c ON c.id = o.customer_id"),
            ("apply-top", "SELECT c.name, o.id FROM customers c CROSS APPLY …"), ("procedure", "EXEC late_report 5"),
            ("converted", "SELECT * FROM visits WHERE page = :page"),
        ] {
            let document = try PlanPicture.document(name, in: "mssql2022")
            try await PlanPicture.write(
                "mssql-\(name)", document, of: statement, format: .sqlServerShowplanXML, driver: .sqlserver, engine: "SQL Server",
                leavesOutValues: name == "converted"
            )
        }
    }
}
