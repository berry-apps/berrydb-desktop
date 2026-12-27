import BerryDriverKit
import BerryDriverTestKit
import Testing

@testable import BerryDriverSQLServer

@Suite("Calls of SQL Server with values")
struct SQLServerCallTests {
    private let parameters = [
        TypedParameter(name: "@id", type: .integer, value: .int(5)),
        TypedParameter(name: "@name", type: .text, value: .text("")),
        TypedParameter(name: "@price", type: .decimal, value: .text("12.50")),
        TypedParameter(name: "@at", type: .timestamp, value: .text("2026-12-31 10:00:00+07:00")),
        TypedParameter(name: "@none", type: .date, value: .null),
    ]

    @Test func eachParameterIsDeclaredWithItsType() {
        #expect(parameters.map { SQLServerCall.declaration(of: $0) } == [
            "@id bigint", "@name nvarchar(4000) = N''", "@price decimal(4, 2)", "@at datetimeoffset", "@none date",
        ])
        let long = TypedParameter(name: "@long", type: .text, value: .text(String(repeating: "a", count: 4001)))
        #expect(SQLServerCall.declaration(of: long) == "@long nvarchar(max)")
    }

    /// The server answers every batch with success, so only the driver can
    /// refuse this one. The connection is as good as before.
    @Test func aStatementWithANullCharacterIsNotSent() async throws {
        let stub = try TDSStubServer()
        defer { stub.stop() }
        let port = stub.port
        try await within {
            let connection = try await SQLServerConnection(config: ConnectionConfig(
                driver: .sqlserver, name: "stub", host: "127.0.0.1", port: port, username: "sa", password: "not-a-password",
                tlsMode: .disable
            ))
            let refused = await #expect(throws: DriverError.self) {
                for try await _ in connection.execute("DELETE FROM t\u{0} WHERE id = 1") {}
            }
            #expect(refused?.localizedDescription.contains("U+0000") == true)
            for try await _ in connection.execute("DELETE FROM t WHERE id = 1") {}
            await connection.close()
        }
    }

    @Test func aPlannedStatementHasNoValue() {
        #expect(SQLServerCall.planned("SELECT @id, @name", declaring: Array(parameters.prefix(2)))
            == "DECLARE @id bigint, @name nvarchar(4000); SELECT @id, @name")
        #expect(SQLServerCall.planned("SELECT 1", declaring: []) == "SELECT 1")
    }

    /// Nothing after the RETURN is executed, so the statement stands there and
    /// none of its values in the text.
    @Test func aStatementIsCompiledBehindAReturn() throws {
        let batch = SQLServerCall.compiled("DELETE FROM t WHERE id = @id -- last", mark: "m-1")
        let lines = batch.split(separator: "\n")
        #expect(lines.count == 3 && lines[1] == "RETURN;" && lines[2] == "DELETE FROM t WHERE id = @id -- last")
        #expect(lines[0].hasPrefix("SELECT /* m-1 */ p.query_plan") && lines[0].hasSuffix("WHERE r.session_id = @@SPID;"))
    }

    private static let asking =
        #"<StmtSimple StatementText="SELECT /* m-1 */ a -&gt; b" StatementType="SELECT"><QueryPlan><RelOp></RelOp></QueryPlan></StmtSimple>"#
    private static let ending = #"<StmtSimple StatementText="; RETURN" StatementType="RETURN NONE"/>"#
    private static let own =
        #"<StmtSimple StatementText="; SELECT '>/' &lt;a" StatementType="SELECT"><QueryPlan><RelOp/><UDF><Statements><StmtSimple/></Statements></UDF></QueryPlan></StmtSimple>"#

    private func showplan(_ statements: String...) -> String {
        "<ShowPlanXML xmlns=\"p\"><BatchSequence><Batch><Statements>\(statements.joined())</Statements></Batch></BatchSequence></ShowPlanXML>"
    }

    @Test func onlyTheStatementAskedAboutIsKept() {
        for ending in [Self.ending, #"<StmtSimple StatementText="; RETURN" StatementType="RETURN NONE"></StmtSimple>"#] {
            let answer = showplan(Self.asking, ending, Self.own)
            #expect(SQLServerCall.ownPlan(in: answer, mark: "m-1") == showplan(Self.own))
        }
    }

    @Test func anAnswerWithoutAPlanOfTheStatementIsNone() {
        let call = #"<StmtSimple StatementText="; EXEC p @id" StatementType="EXECUTE PROC"></StmtSimple>"#
        for answer in [
            showplan(Self.asking, Self.ending, call), showplan(Self.asking, Self.ending), showplan(Self.asking), showplan(),
            showplan(Self.ending, Self.asking), "<ShowPlanXML", "",
        ] {
            #expect(SQLServerCall.ownPlan(in: answer, mark: "m-1") == nil, "\(answer)")
        }
    }
}
