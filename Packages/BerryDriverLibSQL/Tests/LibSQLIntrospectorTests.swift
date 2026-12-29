import BerryDriverKit
import BerryDriverTestKit
import Foundation
import os
import Testing

@testable import BerryDriverLibSQL

@Suite("Triggers on libSQL")
struct LibSQLIntrospectorTests {
    private static let list = """
        SELECT t.name, coalesce(o.name, t.tbl_name), t.sql
        FROM sqlite_master t LEFT JOIN sqlite_master o ON o.type IN ('table', 'view') AND o.name = t.tbl_name COLLATE NOCASE
        WHERE t.type = 'trigger' ORDER BY t.name
        """

    /// Answers a statement about triggers with `result`, any other with no
    /// rows, and gives what `body` sent. Without a `result` the answer is cut
    /// off in front of it.
    private func statements(
        answeredWith result: String?, _ body: (any RoutineReading) async throws -> Void
    ) async throws -> [String] {
        let host = "triggers-\(UUID().uuidString).test"
        let sent = OSAllocatedUnfairLock<[String]>(initialState: [])
        defer { LibSQLStubURLProtocol.unregister(host: host) }
        LibSQLStubURLProtocol.register(host: host) { request, data in
            guard let url = request.url, let data,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let requests = json["requests"] as? [[String: Any]],
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
            else { throw URLError(.cannotParseResponse) }
            var results: [String] = []
            for request in requests {
                guard let sql = (request["stmt"] as? [String: Any])?["sql"] as? String else {
                    results.append(#"{"type":"ok","response":{"type":"close"}}"#)
                    continue
                }
                sent.withLock { $0.append(sql) }
                let isAsked = sql.contains("'trigger'")
                if isAsked, result == nil { break }
                results.append(
                    isAsked ? result ?? "" : #"{"type":"ok","response":{"type":"execute","result":{"cols":[],"rows":[],"affected_row_count":0}}}"#
                )
            }
            return (response, Data(#"{"results":[\#(results.joined(separator: ","))]}"#.utf8))
        }
        let connection = try await LibSQLDriver.connect(
            .libsql(host: "https://\(host)"), sessionConfiguration: LibSQLStubURLProtocol.sessionConfiguration()
        )
        // What connecting asks is not of interest.
        sent.withLock { $0 = [] }
        do {
            try await body(try #require(connection.introspector as? any RoutineReading))
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
        return sent.withLock { $0 }
    }

    /// Nil stands for NULL.
    private func rows(_ rows: [[String?]]) throws -> String {
        let cells: [[[String: String]]] = rows.map { row in
            row.map { cell in cell.map { ["type": "text", "value": $0] } ?? ["type": "null"] }
        }
        let result: [String: Any] = ["cols": [["name": "name"], ["name": "tbl_name"], ["name": "sql"]], "rows": cells, "affected_row_count": 0]
        let data = try JSONSerialization.data(withJSONObject: ["type": "ok", "response": ["type": "execute", "result": result]])
        return String(decoding: data, as: UTF8.self)
    }

    private func id(_ name: String, on table: String) -> RoutineID {
        RoutineID(kind: .trigger, name: name, table: TableRef(name: table))
    }

    /// Its protocol has no place for the table behind a column.
    @Test func libSQLSaysTheServerDoesNotTell() async throws {
        let sent = try await statements(answeredWith: nil) { reader in
            let views = try #require(reader as? any ViewColumnReading)
            let columns = try await views.columns(ofView: TableRef(name: "v1"))
            #expect(columns == ViewColumns(gap: .notGiven))
        }
        #expect(sent.isEmpty)
    }

    @Test func triggersHaveTheirTableAndText() async throws {
        let sql = #"CREATE TRIGGER "a ""b""" INSTEAD OF UPDATE ON [open orders] BEGIN SELECT 1; END"#
        let answer = try rows([[#"a "b""#, "open orders", sql], ["bare", "orders", nil]])
        let (named, bare) = (id(#"a "b""#, on: "open orders"), id("bare", on: "orders"))
        let sent = try await statements(answeredWith: answer) { reader in
            let listing = try await reader.routines(in: .allUserSchemas)
            #expect(listing.entries.map(\.id) == [named, bare])
            #expect(listing.gaps.isEmpty && listing.serverIDs.isEmpty)
            #expect(listing.entries.map(\.gap) == [nil, .notGiven])
            #expect(listing.entries.map(\.textBytes) == [sql.utf8.count, nil])
            #expect(listing.entries.filter { !$0.isRebuilt || $0.mark != nil }.isEmpty)
            #expect(listing.entries.first?.facts == RoutineFacts(settings: [], timing: "INSTEAD OF", events: [.update]))
            let texts = try await reader.routineTexts(of: [named, bare, id("gone", on: "orders")], in: listing)
            #expect(texts == [
                named: RoutineText(text: sql, form: .statement), bare: RoutineText(form: .statement, gap: .notGiven),
            ])
        }
        #expect(sent == [Self.list, Self.list])
    }

    @Test func aRefusedOrShortAnswerIsNoEmptyList() async throws {
        let refused = #"{"type":"error","error":{"message":"SQL read operations are forbidden","code":"BLOCKED"}}"#
        for answer in try [refused, rows([["r", "t"]]), rows([[nil, "t", "CREATE TRIGGER"]])] {
            let sent = try await statements(answeredWith: answer) { reader in
                await #expect(throws: DriverError.self) { try await reader.routines(in: .allUserSchemas) }
            }
            #expect(sent == [Self.list])
        }
    }

    /// A proxy in front of the server can cut an answer short.
    @Test func anAnswerToSomethingElseIsNoEmptyList() async throws {
        let other = #"{"type":"ok","response":{"type":"get_autocommit","is_autocommit":true}}"#
        for answer in [other, #"{"type":"ok"}"#, nil] {
            _ = try await statements(answeredWith: answer) { reader in
                await #expect(throws: DriverError.self) { try await reader.routines(in: .allUserSchemas) }
                await #expect(throws: DriverError.self) { try await reader.tableDetails([TableRef(name: "'trigger'")]) }
            }
        }
    }
}

/// Runs against a real sqld from `BERRYDB_TEST_LIBSQL`; skipped when unset.
@Suite("Triggers on a libSQL server", .serialized, .enabled(if: LibSQLTestServer.libsql != nil))
struct LibSQLTriggerServerTests {
    @Test func theServerTakesTheStatement() async throws {
        let harness = DriverConformance {
            let server = LibSQLTestServer.libsql!
            return try await LibSQLDriver.connect(.libsql(
                host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
            ))
        }
        let sql = "CREATE TRIGGER berry_rt_audit AFTER DELETE ON BERRY_RT_ORDERS BEGIN SELECT 1; END"
        let drop = ["DROP TABLE IF EXISTS berry_rt_orders"]
        let connection = try await harness.makeConnection()
        do {
            try await harness.exec(connection, drop + ["CREATE TABLE berry_rt_orders (id INTEGER PRIMARY KEY)", sql])
            let reader = try #require(connection.introspector as? any RoutineReading)
            let listing = try await reader.routines(in: .allUserSchemas)
            let entry = try #require(listing.entries.first { $0.id.name == "berry_rt_audit" })
            #expect(entry.id.table == TableRef(name: "berry_rt_orders"))
            #expect(entry.facts == RoutineFacts(settings: [], timing: "AFTER", events: [.delete]))
            #expect(try await reader.routineTexts(of: [entry.id], in: listing) == [entry.id: RoutineText(text: sql, form: .statement)])
        } catch {
            try? await harness.exec(connection, drop)
            await connection.close()
            throw error
        }
        try await harness.exec(connection, drop)
        await connection.close()
    }
}
