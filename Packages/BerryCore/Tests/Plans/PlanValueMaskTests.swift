import BerryDriverKit
import Testing

@testable import BerryCore

@Suite("Plans without values")
struct PlanValueMaskTests {
    private func steps(_ reading: PlanReading?) -> [String] {
        guard case .plan(let graph, _)? = reading else { return ["\(String(describing: reading))"] }
        return graph.steps.map { "\($0.operation) \($0.object?.name ?? "")" }
    }

    /// The conditions of these plans have texts in apostrophes. No name of the
    /// tables has one.
    private func masked(_ plan: RawPlan) throws -> RawPlan {
        let masked = try #require(PlanValueMask.mask(plan))
        let cells = masked.rows.flatMap { $0.map { $0.displayString ?? "" } }
        #expect(!cells.contains { $0.contains("'") }, "\(cells)")
        return masked
    }

    // MARK: MySQL

    @Test(arguments: ["mysql84", "mysql2610"])
    func aPlanOfMySQLKeepsItsSteps(server: String) throws {
        let fixture = try #require(try MySQLPlanFixture.all[server]?.get())
        #expect(!fixture.answers.isEmpty)
        for (name, answer) in fixture.answers {
            let statement = try #require(MySQLPlanWorkload.statements.first { $0.name == name })
            let before = steps(MySQLPlanWorkload.read(answer.plan, of: statement.sql))
            let after = steps(MySQLPlanWorkload.read(try masked(answer.plan), of: statement.sql))
            #expect(after == before, "\(name)")
        }
    }

    private func document(_ text: String) -> RawPlan {
        RawPlan(format: .mysqlJSON, columns: [ColumnMeta(name: "EXPLAIN", declaredType: "")], rows: [[.text(text)]])
    }

    @Test(arguments: [
        (#"{"attached_condition": "((`s`.`t`.`mail` = 'ann@example.com') and (`s`.`t`.`a1` > 1.5))"}"#, #"{"attached_condition": "((`s`.`t`.`mail` = ?) and (`s`.`t`.`a1` > ?))"}"#),
        (#"{"operation": "Filter: (t.n = 'd\\'Arc')", "estimated_rows": 12}"#, #"{"operation": "Filter: (t.n = ?)", "estimated_rows": 12}"#),
        (#"{"operation": "Index range scan on t using n over (ann <= n <= bob)", "ranges": ["(ann <= n <= bob)"]}"#, #"{"operation": "Index range scan on t using n over (?)", "ranges": ["?"]}"#),
        (#"{"limit": 10, "operation": "Limit: 10 row(s)"}"#, #"{"limit": "?", "operation": "Limit: ? row(s)"}"#),
        (#"{"condition": "(p.price > (select #2))", "index_name": "2024_a"}"#, #"{"condition": "(p.price > (select #2))", "index_name": "2024_a"}"#),
        // A member that is not known.
        (#"{"table": {"new_member": ["t.a = 'x'"], "query_cost": "1.20"}}"#, #"{"table": {"new_member": ["t.a = ?"], "query_cost": "1.20"}}"#),
        // Where a text ends is not certain.
        (#"{"attached_condition": "(t.n = 'd'Arc')"}"#, #"{"attached_condition": "?"}"#),
    ])
    func aConditionOfMySQLIsMasked(sent: String, clean: String) throws {
        #expect(PlanValueMask.mask(document(sent))?.rows == [[.text(clean)]])
    }

    // MARK: SQL Server

    @Test func aPlanOfSQLServerKeepsItsSteps() throws {
        let fixture = try SQLServerPlanFixture.all.get()
        #expect(!fixture.answers.isEmpty)
        for (name, answer) in fixture.answers {
            let plan = SQLServerPlanFixture.raw(answer.document)
            let before = steps(SQLServerPlanReader.read(plan))
            #expect(steps(SQLServerPlanReader.read(try masked(plan))) == before, "\(name)")
        }
    }

    @Test(arguments: [
        (#"StatementText="SELECT a FROM t&#xD;&#xA;WHERE b &lt; 5 AND c = N'a&amp;b'" QueryHash="0x2A""#, #"StatementText="SELECT a FROM t&#xA;&#xA;WHERE b &lt; ? AND c = ?" QueryHash="0x2A""#),
        (#"ScalarString="[s].[dbo].[t].[b1]=(5)" EstimateRows="12""#, #"ScalarString="[s].[dbo].[t].[b1]=(?)" EstimateRows="12""#),
        (#"Column="@1" ParameterCompiledValue="&apos;ann&apos;""#, #"Column="@1" ParameterCompiledValue="?""#),
        (#"New="a='x'" Table="[t2]""#, #"New="a=?" Table="[t2]""#),
        (#"ScalarString="[t].[n]=N'd'Arc'""#, #"ScalarString="?""#),
    ])
    func anAttributeOfSQLServerIsMasked(sent: String, clean: String) throws {
        let masked = PlanValueMask.mask(SQLServerPlanFixture.raw("<ShowPlanXML><A \(sent)/></ShowPlanXML>"))
        #expect(masked?.rows == [[.text("<ShowPlanXML><A \(clean)/></ShowPlanXML>")]])
    }

    // MARK: Not understood

    @Test(arguments: [
        "<ShowPlanXML><A>ann@example.com</A></ShowPlanXML>", "<ShowPlanXML><A ScalarString='5'/></ShowPlanXML>",
        "<ShowPlanXML><!-- 5 --></ShowPlanXML>", "<ShowPlanXML><A ScalarString=\"5",
    ])
    func anotherFormOfAShowplanIsNotTakenForMasked(text: String) {
        #expect(PlanValueMask.mask(SQLServerPlanFixture.raw(text)) == nil)
        #expect(ListedStatementPlan(SQLServerPlanFixture.raw(text)).mayHoldValues)
    }

    @Test func whatIsNoDocumentIsNotTakenForMasked() {
        #expect(PlanValueMask.mask(document("-> Filter: (t.a = 5)")) == nil)
        #expect(PlanValueMask.mask(document(#"{"attached_condition": "(t.a = 5)""#)) == nil)
    }

    /// PostgreSQL plans the text with its placeholders.
    @Test func aPlanOfPostgreSQLStaysAsItIs() {
        let plan = RawPlan(format: .postgresJSON, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "")], rows: [[.json(#"[{"Plan": {}}]"#)]])
        #expect(ListedStatementPlan(plan) == ListedStatementPlan(raw: plan, mayHoldValues: false))
    }
}
