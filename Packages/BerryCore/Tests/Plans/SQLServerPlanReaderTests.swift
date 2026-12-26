import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Plans of SQL Server")
struct SQLServerPlanReaderTests {
    private func answer(_ name: String) throws -> SQLServerPlanFixture.Answer {
        try #require(try SQLServerPlanFixture.all.get().answers[name])
    }

    private func read(_ name: String) throws -> (graph: PlanGraph, summary: PlanSummary) {
        guard case .plan(let graph, let summary) = SQLServerPlanReader.read(SQLServerPlanFixture.raw(try answer(name).document))
        else { throw CocoaError(.fileReadCorruptFile, userInfo: ["plan": name]) }
        return (graph, summary)
    }

    private func finding(_ name: String) throws -> PlanStandout.Finding? {
        guard case .standsOut(let standout) = try read(name).summary.finding else { return nil }
        return standout.finding
    }

    /// One line for each step: how deep it is, what it does and with what.
    private func outline(_ name: String) throws -> [String] {
        let graph = try read(name).graph
        return graph.steps.map { step in
            let runs = graph.repeats[step.id].map { " x\(Int($0.times))" } ?? ""
            return String(repeating: "  ", count: step.depth) + step.nativeName + (step.object.map { " \($0.planName)" } ?? "") + runs
        }
    }

    // MARK: The whole workload

    @Test func everyPlanIsRead() throws {
        for statement in SQLServerPlanWorkload.statements where statement.name != "no-table" {
            let graph = try read(statement.name).graph
            #expect(!graph.steps.contains { $0.operation == .unknown }, "\(statement.name)")
            #expect(graph.steps.count == (try answer(statement.name).document.components(separatedBy: "<RelOp ").count - 1)
                + graph.steps.count { $0.value("StatementText") != nil }, "\(statement.name)")
            guard graph.weights != .severalStatements else { continue }
            let weights = try #require(graph.weights.weights, "\(statement.name)")
            #expect(abs(weights.shares.reduce(0, +) - 1) < 1e-9 && weights.shares.allSatisfy { $0 >= 0 }, "\(statement.name)")
            #expect(weights.overdrawn.isEmpty && !weights.isApproximate.contains(true), "\(statement.name)")
        }
    }

    /// The server counted the rows while it ran the statement.
    @Test func noReadIsCalledWholeThatWasNot() throws {
        let answers = try SQLServerPlanFixture.all.get().answers
        for (name, answer) in answers { #expect(answer.contradictions == [], "\(name)") }
        #expect(answers.values.reduce(0) { $0 + $1.wholeReads.count } >= 25)
    }

    // MARK: Steps

    @Test func everyStepOfAJoinHasItsParent() throws {
        #expect(try outline("join-of-three-tables") == [
            "Sort", "  Hash Match (Inner Join)", "    Clustered Index Scan p", "    Merge Join (Inner Join)",
            "      Clustered Index Scan c", "      Sort", "        Clustered Index Scan o",
        ])
        let steps = try read("join-of-three-tables").graph.steps
        #expect(steps.map(\.parent) == [nil, 0, 1, 1, 3, 3, 5])
        #expect(steps[2].role == .outer && steps[3].role == .inner)
        #expect(steps.last?.object?.name == "orders")
    }

    /// The rows are those of one run, the cost is of all of them.
    @Test func aLookupForEachRow() throws {
        let (graph, _) = try read("index-lookup")
        #expect(try outline("index-lookup") == [
            "Nested Loops (Inner Join)", "  Index Seek orders", "  Clustered Index Seek orders x50",
        ])
        let lookup = graph.steps[2]
        let estimate = try #require(lookup.estimate)
        #expect(lookup.operation == .notedRows)
        #expect(estimate.rows == 1 && estimate.runs == 50)
        #expect(estimate.costIsOfAllRuns)
        #expect(try #require(graph.weights.weights).shares[2] > 0.9)
        #expect(graph.steps[1].condition == "orders.customer_id = (5)")
        #expect(graph.steps[1].object?.index == .named("orders_customer_id", coversTheRead: true))
    }

    /// The part that a recursive query starts with is stated for less than
    /// what is below it.
    @Test func aCostThatIsLessThanTheOneBelow() throws {
        let graph = try read("recursive").graph
        let low = try #require(graph.steps.first { step in
            graph.steps.contains { $0.parent == step.id && ($0.estimate?.cost ?? 0) > (step.estimate?.cost ?? 0) * 1.01 }
        })
        #expect(try #require(graph.weights.weights).shares[low.id] == 0)
    }

    @Test func whatIsReadWhole() throws {
        func reads(_ name: String) throws -> [String] {
            try read(name).graph.steps.filter { [.fullScan, .fullIndexScan].contains($0.operation) }.map { step in
                (step.object?.planName ?? "") + (!step.mayStopEarly ? " whole" : step.isWholeUnlessEmpty ? " unless empty" : "")
            }
        }
        #expect(try reads("scan") == ["orders whole"])
        #expect(try reads("scan-top") == ["orders"])
        #expect(try reads("sort-top") == ["orders whole"])
        // The table that is searched is not read when the other has no rows.
        #expect(try reads("join-lookups") == ["o unless empty"])
        // A merge ends with the shorter input, a sort has read all of its own.
        #expect(try reads("join-of-three-tables") == ["p whole", "c", "o unless empty"])
        // The condition is met by some of the partitions.
        #expect(try reads("partitions-two") == ["events"])
        #expect(try reads("columns-scan") == ["sales"])
        #expect(try reads("delete").first == "orders whole")
    }

    /// It gives a row as soon as it is new, so a limit above ends the read
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/showplan-logical-and-physical-operators-reference).
    @Test(arguments: [("Aggregate", true), ("Flow Distinct", false)])
    func aReadBelowALimit(logical: String, isWhole: Bool) throws {
        let scan = Self.step("Table Scan", "Table Scan", Self.object)
        let limit = #"<TopExpression><ScalarOperator ScalarString="(10)"></ScalarOperator></TopExpression>"#
        let plan = Self.step("Top", "Top", limit + Self.step("Hash Match", logical, scan))
        guard case .plan(let graph, _) = read(xml: Self.document(plan)) else {
            Issue.record("not read")
            return
        }
        #expect(graph.steps.map(\.depth) == [0, 1, 2])
        #expect(graph.steps[2].isCountedWhole == isWhole)
    }

    /// The steps do not say that a part of the table is read.
    @Test func aSampleIsNotTheWholeTable() throws {
        let plan = try answer("scan").document
            .replacingOccurrences(of: "SELECT * FROM orders", with: "SELECT * FROM orders tablesample (1 percent)")
        guard case .plan(let graph, _) = read(xml: plan) else {
            Issue.record("not read")
            return
        }
        #expect(graph.steps[0].mayStopEarly)
    }

    /// The rows of a clustered index come in the order of the key.
    @Test func aReadForItsOrder() throws {
        let step = try #require(try read("key-order-top").graph.steps.last)
        #expect(step.operation == .fullIndexScan && step.object?.index == .named("orders_pkey", coversTheRead: false))
        #expect(PlanWork(of: 1, in: try read("key-order-top").graph) == .readingThrough("orders", index: "orders_pkey"))
    }

    @Test func theDetailsOfAStep() throws {
        let sort = try #require(try read("sort-top").graph.steps.first { $0.operation == .sort })
        #expect(sort.nativeName == "Sort (TopN Sort)")
        #expect(sort.attributes.first { $0.name == "OrderBy" }?.values == ["orders.total DESC", "orders.id"])
        #expect(sort.attributes.first { $0.name == "Output" }?.values.count == 6)
        #expect(sort.value("Distinct") == nil)
        // The statement could have searched an index.
        let converted = try read("converted").graph.attributes.first { $0.name == "Warnings" }?.values
        #expect(converted?.contains { $0.contains("ConvertIssue Seek Plan") && $0.contains("CONVERT_IMPLICIT") } == true)
    }

    // MARK: What stands out

    @Test func theHeaviestStep() throws {
        guard case .onlyStep(.readingAll(of: "orders", finding: let found?), _)? = try finding("scan-filter") else {
            Issue.record("\(String(describing: try finding("scan-filter")))")
            return
        }
        #expect((100...400).contains(found))
        guard case .heaviest(.readingAll(of: "orders", finding: _?), let share, false)? = try finding("join-of-three-tables")
        else {
            Issue.record("\(String(describing: try finding("join-of-three-tables")))")
            return
        }
        #expect((0.8...0.9).contains(share))
        // The cost of SQL Server is far below that of PostgreSQL.
        #expect(try finding("update-key") == .small)
        #expect(try finding("key-lookup") != .small)
    }

    /// A missing index that the server builds for every run.
    @Test func aTemporaryIndex() throws {
        let graph = try read("apply-top").graph
        let spool = try #require(graph.steps.first { $0.operation == .temporaryIndexSeek })
        #expect(PlanWork(of: spool.id, in: graph) == .indexing("orders"))
    }

    @Test func aWriteHasACostAndNoTriggers() throws {
        let summary = try read("update-trigger").summary
        #expect(summary.hidesTriggers && !summary.leavesOutWrites)
        #expect(try !read("scan").summary.hidesTriggers)
    }

    /// The costs of a procedure cannot be added up: which of its statements
    /// run is not known.
    @Test func aStatementThatRunsOthers() throws {
        for name in ["procedure", "function-scalar", "function-table"] {
            let graph = try read(name).graph
            #expect(try finding(name) == .severalStatements)
            #expect(graph.weights.weights == nil && graph.attributes.isEmpty)
            #expect(graph.steps.filter { $0.parent == nil }.allSatisfy { $0.value("StatementText") != nil })
        }
        let statements = try read("procedure").graph.steps.filter { $0.parent == nil }
        #expect(statements.map(\.nativeName) == ["SELECT", "SELECT", "SELECT"])
    }

    /// An `IF` around it can keep it from running at all.
    @Test func aProcedureWithOneQuery() throws {
        let query = Self.statement(Self.step("Table Scan", "Table Scan", Self.object))
        let plan = Self.whole("""
            <StmtSimple StatementText="EXEC p" StatementType="EXECUTE PROC"><StoredProc ProcName="p"><Statements>\
            <StmtCond StatementText="IF @a = 1" StatementType="COND"><Condition></Condition><Then><Statements>\(query)</Statements>\
            </Then></StmtCond></Statements></StoredProc></StmtSimple>
            """)
        guard case .plan(let graph, let summary) = read(xml: plan) else {
            Issue.record("not read")
            return
        }
        #expect(graph.weights == .severalStatements)
        #expect(graph.steps.map(\.depth) == [0, 1])
        #expect(graph.steps.last?.mayStopEarly == true)
        #expect(summary.cautions.isEmpty)
    }

    /// The server lists what the function does and gives no cost for it.
    @Test func aFunctionWithoutAQuery() throws {
        let plan = Self.whole("""
            <StmtSimple StatementText="SELECT dbo.f(id) FROM t" StatementType="SELECT"><QueryPlan>\
            \(Self.step("Table Scan", "Table Scan", Self.object))</QueryPlan><UDF ProcName="f"><Statements>\
            <StmtSimple StatementText="RETURN @a + 1" StatementType="RETURN"></StmtSimple></Statements></UDF></StmtSimple>
            """)
        guard case .plan(let graph, let summary) = read(xml: plan) else {
            Issue.record("not read")
            return
        }
        #expect(graph.steps.count == 1 && graph.weights.weights != nil && !graph.steps[0].mayStopEarly)
        #expect(summary.cautions == [.leavesOutFunctions])
    }

    // MARK: What the server warns about

    @Test func anIndexThatTheServerSuggests() throws {
        let graph = try read("scan-filter").graph
        #expect(graph.suggestedIndexes == [PlanSuggestedIndex(
            impact: 99.4768, table: "orders", columns: ["product_id"], included: ["customer_id", "status", "total", "note"]
        )])
        #expect(graph.attributes.first { $0.name == "MissingIndexes" }?.values
            == ["orders (product_id) INCLUDE (customer_id, status, total, note), Impact 99.4768"])
        #expect(try read("scan").graph.suggestedIndexes.isEmpty)
        // Of the statements in a procedure, which one runs is not known.
        #expect(try read("procedure").graph.suggestedIndexes.isEmpty)
    }

    @Test func aConversionAndAJoinWithoutACondition() throws {
        #expect(try read("converted").summary.cautions == [.convertsValues])
        let join = Self.step("Nested Loops", "Inner Join")
            .replacingOccurrences(of: "<Op>", with: #"<Warnings NoJoinPredicate="true"></Warnings><Op>"#)
        guard case .plan(_, let summary) = read(xml: Self.document(join)) else {
            Issue.record("not read")
            return
        }
        #expect(summary.cautions == [.joinsWithoutCondition])
        #expect(try read("join-of-three-tables").summary.cautions.isEmpty)
    }

    // MARK: Documents

    private func read(xml: String) -> PlanReading { SQLServerPlanReader.read(SQLServerPlanFixture.raw(xml)) }

    private static let object = #"<Object Schema="[dbo]" Table="[t]" IndexKind="Heap"></Object>"#

    private static func document(_ inner: String) -> String { whole(statement(inner)) }

    private static func statement(_ inner: String) -> String {
        "<StmtSimple StatementText=\"SELECT 1\" StatementType=\"SELECT\"><QueryPlan>\(inner)</QueryPlan></StmtSimple>"
    }

    private static func whole(_ statements: String) -> String {
        """
        <ShowPlanXML xmlns="http://schemas.microsoft.com/sqlserver/2004/07/showplan" Version="1.564"><BatchSequence><Batch>\
        <Statements>\(statements)</Statements></Batch></BatchSequence></ShowPlanXML>
        """
    }

    private static func step(_ physical: String, _ logical: String, _ inner: String = "") -> String {
        """
        <RelOp PhysicalOp="\(physical)" LogicalOp="\(logical)" EstimateRows="1" EstimatedTotalSubtreeCost="1" \
        EstimateRebinds="0" EstimateRewinds="0"><OutputList></OutputList><Op>\(inner)</Op></RelOp>
        """
    }

    @Test func aStatementWithoutAPlanHasNoSteps() throws {
        #expect(SQLServerPlanReader.read(SQLServerPlanFixture.raw(try answer("no-table").document)) == .noSteps)
    }

    @Test func aDocumentThatCannotBeReadIsNotShownInPart() throws {
        let whole = try answer("join-of-three-tables").document
        for length in stride(from: 0, to: whole.count - 1, by: 997) {
            #expect(read(xml: String(whole.prefix(length))) == .unreadable(.notWellFormed), "\(length)")
        }
        #expect(read(xml: whole.replacingOccurrences(of: "EstimateRebinds=", with: "Rebinds="))
            == .unreadable(.missing("EstimateRebinds")))
        #expect(read(xml: "<!DOCTYPE a [<!ENTITY b \"c\">]>" + whole) == .unreadable(.notWellFormed))
        #expect(read(xml: Self.document("<!DOCTYPE a>")) == .unreadable(.notWellFormed))
    }

    @Test func aDeepPlan() {
        func plan(_ depth: Int) -> String {
            let whole = Self.step("Filter", "Filter", "|"), halves = whole.split(separator: "|")
            return Self.document(String(repeating: String(halves[0]), count: depth) + String(repeating: String(halves[1]), count: depth))
        }
        guard case .plan(let graph, _) = read(xml: plan(900)) else {
            Issue.record("not read")
            return
        }
        #expect(graph.steps.last?.depth == 899)
        #expect(read(xml: plan(5_000)) == .unreadable(.tooLarge))
    }

    @Test func aNameWithABracket() {
        let object = #"<Object Schema="[dbo]" Table="[a]]b]" Alias="[x]" IndexKind="Heap"></Object>"#
        guard case .plan(let graph, _) = read(xml: Self.document(Self.step("Table Scan", "Table Scan", object))) else {
            Issue.record("not read")
            return
        }
        #expect(graph.steps[0].object == PlanObject(kind: .table, schema: "dbo", name: "a]b", planName: "x"))
    }

    /// `PhysicalOpType` of the schema, without the operators of Azure
    /// Synapse, which this driver does not reach
    /// (http://schemas.microsoft.com/sqlserver/2004/07/showplan/sql2022/showplanxml.xsd).
    private static let operators = """
        Adaptive Join,Assert,Batch Hash Table Build,Bitmap,Clustered Index Delete,Clustered Index Insert,Clustered Index Scan,\
        Clustered Index Seek,Clustered Index Update,Clustered Index Merge,Clustered Update,Collapse,Columnstore Index Delete,\
        Columnstore Index Insert,Columnstore Index Merge,Columnstore Index Scan,Columnstore Index Update,Compute Scalar,\
        Concatenation,Constant Scan,Delete,Deleted Scan,Filter,Foreign Key References Check,Hash Match,Index Delete,\
        Index Insert,Index Scan,Insert,Index Seek,Index Spool,Index Update,Inserted Scan,Log Row Scan,Merge Interval,\
        Merge Join,Nested Loops,Online Index Insert,Parallelism,Parameter Table Scan,Remote Delete,Remote Index Scan,\
        Remote Index Seek,Remote Insert,Remote Query,Remote Scan,Remote Update,RID Lookup,Row Count Spool,Segment,Sequence,\
        Sequence Project,Sort,Split,Stream Aggregate,Switch,Table Delete,Table Insert,Table Merge,Table Scan,Table Spool,\
        Table Update,Table-valued function,Top,UDX,Window Aggregate,Window Spool,Key Lookup
        """

    @Test func everyOperatorIsKnown() {
        for name in Self.operators.split(separator: ",").map(String.init) {
            guard case .plan(let graph, _) = read(xml: Self.document(Self.step(name, name))) else {
                Issue.record("\(name)")
                continue
            }
            #expect(graph.steps[0].operation != .unknown, "\(name)")
        }
    }

    @Test func aTypedShowplanIsAPlan() throws {
        let raw = SQLServerPlanFixture.raw(try answer("scan").document)
        #expect(PlanReader.isPlan(raw.columns, raw.rows, of: "SELECT * FROM orders", driver: .sqlserver))
        #expect(!PlanReader.isPlan(raw.columns, [[.text("SELECT")]], of: "SELECT * FROM orders", driver: .sqlserver))
        // As kept in a table, or in the cache of the server.
        #expect(!PlanReader.isPlan([ColumnMeta(name: "query_plan", declaredType: "xml")], raw.rows, of: "SELECT 1", driver: .sqlserver))
        // It ran, and the reader says that nothing did.
        let measured = Self.document("<RunTimeInformation></RunTimeInformation>")
        #expect(!PlanReader.isPlan(raw.columns, [[.text(measured)]], of: "SELECT * FROM orders", driver: .sqlserver))
    }
}
