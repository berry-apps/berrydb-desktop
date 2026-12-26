import BerryDataSourceKit
import BerryDriverKit
import BerryDriverMongo
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// Edits, backs up and restores documents on every server of
/// `TestServer.mongoFamily`. The unit tests compare what is sent; only a real
/// `mongod` says whether it takes the update and what it then stores.
@MainActor
@Suite("MongoDB value types on servers", .enabled(if: !TestServer.mongoFamily.isEmpty))
struct MongoValueTypesTests {
    /// One field of every type a collection can hold.
    private static let everyType: [(String, BerryDocument)] = [
        ("double", .double(5)), ("notANumber", .double(.nan)), ("text", .string("xin chào\u{2028}")),
        ("list", .array([.int(1), .object([("at", .date(milliseconds: 1_769_851_800_123))])])),
        ("nested", .object([("z", .objectID("56e1fc72e0c917e9c4714162")), ("a", .int64(1))])),
        ("bytes", .binary(Data([0xFF, 0x00]))),
        ("uuid", .binary(subtype: 4, Data(0..<16))), ("oldBytes", .binary(subtype: 2, Data([1, 2]))),
        ("vector", .vector([0.5, -1])), ("undefined", .bson(.undefined)),
        ("objectID", .objectID("56e1fc72e0c917e9c4714163")), ("yes", .bool(true)),
        ("at", .date(milliseconds: 1_769_851_800_123)), ("before1970", .date(milliseconds: -1)),
        ("distant", .date(milliseconds: .max)), ("nothing", .null),
        ("pattern", .bson(.regularExpression(pattern: "^a/b", options: "i"))),
        ("pointer", .bson(.dbPointer(namespace: "db.c", id: "56e1fc72e0c917e9c4714164"))),
        ("code", .bson(.code("f()", scope: nil))), ("symbol", .bson(.symbol("s"))),
        ("scoped", .bson(.code("f()", scope: .object([("x", .int(1))])))),
        ("int", .int(5)), ("timestamp", .bson(.timestamp(seconds: 1, increment: 2))),
        ("long", .int64(5)), ("bigLong", .int(9_007_199_254_740_993)),
        ("price", .bson(.decimal128(Decimal128("19.90")!))), ("min", .bson(.minKey)), ("max", .bson(.maxKey)),
    ]

    private func withConnection(
        _ server: TestServer, _ body: (any DataSourceConnection, String) async throws -> Void
    ) async throws {
        let connection = try await MongoDriver().connect(ConnectionConfig(
            driver: .mongodb, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password,
            database: server.database, tlsMode: .disable
        ))
        let name = "berry_types_\(UUID().uuidString.prefix(8))"
        let result: Result<Void, any Error>
        do { result = .success(try await body(connection, name)) } catch { result = .failure(error) }
        _ = try? await connection.write(.dropCollection(collection: name))
        await connection.close()
        try result.get()
    }

    private func documents(_ connection: any DataSourceConnection, _ name: String) async throws -> [BerryDocument] {
        var found: [BerryDocument] = []
        let all = DataSourceQuery.mongoFind(collection: name, filter: .object([]), projection: nil, limit: nil)
        for try await event in connection.query(all) {
            if case .items(let items) = event { found += items }
        }
        return found
    }

    /// Replaces `text` in the sheet of `opened` and saves.
    private func edit(
        _ opened: BerryDocument, _ text: String, _ new: String, in name: String, on connection: any DataSourceConnection,
        wasCompared: Bool = false
    ) async throws -> CollectionTabState.SaveResult? {
        let shown = DocumentCellViewerSheet.text(of: opened, kind: .document)
        #expect(shown.contains(text))
        let typed = shown.replacingOccurrences(of: text, with: new)
        let edited = try DocumentCellViewerSheet.parse(typed, kind: .document, replacing: opened)
        let state = CollectionTabState(ref: CollectionRef(name: name), kind: .document, connection: connection)
        return try await state.save(edited, opened: opened, wasCompared: wasCompared) { changes in
            do {
                var affected = 0
                for change in changes { affected += try await connection.write(change).affectedCount }
                return DataSourceBatchOutcome(succeeded: changes.count, affected: affected, outcome: .succeeded)
            } catch {
                return DataSourceBatchOutcome(succeeded: 0, outcome: .failed(error.localizedDescription))
            }
        }
    }

    @Test(arguments: TestServer.mongoFamily)
    func anEditLeavesEveryOtherValueAsItWas(server: TestServer) async throws {
        try await withConnection(server) { connection, name in
            let fields = [("_id", BerryDocument.int(1)), ("name", .string("ann"))] + Self.everyType
            _ = try await connection.write(.insert(collection: name, document: .object(fields)))
            let opened = try #require(try await documents(connection, name).first)
            #expect(opened == .object(fields))

            #expect(try await edit(opened, "\"ann\"", "\"bob\"", in: name, on: connection) == .saved)
            var expected = fields
            expected[1].1 = .string("bob")
            #expect(try await documents(connection, name) == [.object(expected)])
        }
    }

    /// Every type can be the old and the new value of an edited field.
    @Test(arguments: TestServer.mongoFamily)
    func everyTypeCanBeReplacedAndTyped(server: TestServer) async throws {
        try await withConnection(server) { connection, name in
            for (index, (field, value)) in Self.everyType.enumerated() {
                let text = ExtendedJSON.text(.object([(field, value)]), indented: true)
                let shown = String(text.dropFirst(2).dropLast(2))
                let id = ("_id", BerryDocument.int(Int64(index)))
                for (before, after) in [(value, BerryDocument.string("new")), (.string("new"), value)] {
                    let opened = BerryDocument.object([id, (field, before)])
                    _ = try await connection.write(.insert(collection: name, document: opened))
                    let new = "  \"\(field)\": \"new\""
                    let result = try await edit(
                        opened, before == value ? shown : new, before == value ? new : shown, in: name, on: connection
                    )
                    #expect(result == .saved, "\(field)")
                    #expect(try await documents(connection, name) == [.object([id, (field, after)])], "\(field)")
                    _ = try await connection.write(.delete(collection: name, id: id.1))
                }
            }
        }
    }

    /// `opened`, a text in it, what replaces the text.
    private static let oddNames = [
        (#"{"_id": 1, "a.b": 1, "a": {"b": 9}}"#, "\"a.b\": 1", "\"a.b\": 2"),
        (#"{"_id": 1, "$price": 1, "x": 2}"#, "\"$price\": 1", "\"$price\": 2"),
        (#"{"_id": 1, "in": {"$oid": "x", "y": 1}}"#, "\"y\": 1", "\"y\": 2"),
        // A number is the name of a field here, and no position.
        (#"{"_id": 1, "years": {"2024": 1, "2025": 1}}"#, "\"2024\": 1", "\"2024\": 2"),
        (#"{"_id": 1, "": 1}"#, "\"\": 1", "\"\": 2"),
        (#"{"_id": 1, "a": 1, "b": 2}"#, "\"a\": 1,\n  \"b\": 2", "\"b\": 2,\n  \"a\": 1"),
    ]

    @Test(arguments: TestServer.mongoFamily)
    func fieldsNoPathCanNameAreEditedToo(server: TestServer) async throws {
        try await withConnection(server) { connection, name in
            for (json, old, new) in Self.oddNames {
                // Not `parse`: `{"$oid": "x", "y": 1}` is no ObjectId.
                let opened = json.contains("$oid")
                    ? BerryDocument.object([("_id", .int(1)), ("in", .object([("$oid", .string("x")), ("y", .int(1))]))])
                    : try ExtendedJSON.parse(json)
                _ = try await connection.write(.insert(collection: name, document: opened))
                let shown = DocumentCellViewerSheet.text(of: opened, kind: .document)
                let expected = try ExtendedJSON.parse(shown.replacingOccurrences(of: old, with: new))
                #expect(try await edit(opened, old, new, in: name, on: connection) == .saved, "\(json)")
                #expect(try await documents(connection, name) == [expected], "\(json)")
                _ = try await connection.write(.delete(collection: name, id: .int(1)))
            }
        }
    }

    @Test(arguments: TestServer.mongoFamily)
    func aFieldChangedOnTheServerIsNotOverwritten(server: TestServer) async throws {
        try await withConnection(server) { connection, name in
            let opened = try ExtendedJSON.parse(#"{"_id": 1, "name": "ann", "tags": ["a"], "count": 1}"#)
            _ = try await connection.write(.insert(collection: name, document: opened))
            func change(_ set: BerryDocument) async throws {
                _ = try await connection.write(.update(collection: name, id: .int(1), patch: set))
            }

            // Another field stops the save once. The edit then goes through
            // beside it, also when it changes again.
            try await change(.object([("count", .int(5))]))
            let changed = try #require(try await documents(connection, name).first)
            #expect(try await edit(opened, "ann", "bob", in: name, on: connection) == .changedMeanwhile(changed))
            #expect(try await documents(connection, name) == [changed])
            try await change(.object([("count", .int(2))]))
            #expect(try await edit(changed, "ann", "bob", in: name, on: connection, wasCompared: true) == .saved)
            let saved = try #require(try await documents(connection, name).first)
            #expect(saved["name"] == .string("bob"))
            #expect(saved["count"] == .int(2))

            // `opened` still says ann.
            #expect(try await edit(opened, "ann", "eve", in: name, on: connection) == .changedMeanwhile(saved))
            // The array that now holds the old value as an element is not
            // the old value.
            try await change(.object([("tags", .array([.array([.string("a")]), .string("b")]))]))
            guard case .changedMeanwhile? = try await edit(saved, "\"a\"", "\"c\"", in: name, on: connection) else {
                Issue.record("a list with the old value in it was taken for the old value")
                return
            }
            let after = try #require(try await documents(connection, name).first)
            #expect(after["name"] == .string("bob"))
            #expect(after["tags"] == .array([.array([.string("a")]), .string("b")]))
        }
    }

    /// The part of an object that is not edited can change until the write,
    /// and nothing is written into what took the place of the object.
    @Test(arguments: TestServer.mongoFamily)
    func aFieldBesideTheEditInItsObjectCanChange(server: TestServer) async throws {
        try await withConnection(server) { connection, name in
            let texts = [#"{"note": "old", "views": 2}"#, #"[{"note": "old"}]"#, "{}", #"{"note": "new", "views": 1}"#, "5"]
            for (index, text) in texts.enumerated() {
                let id = BerryDocument.int(Int64(index))
                let opened = try ExtendedJSON.parse(#"{"_id": \#(index), "stats": {"note": "old", "views": 1}}"#)
                let stored = try ExtendedJSON.parse(#"{"_id": \#(index), "stats": \#(text)}"#)
                _ = try await connection.write(.insert(collection: name, document: stored))
                let mine = try ExtendedJSON.parse(#"{"_id": \#(index), "stats": {"note": "mine", "views": 1}}"#)
                let edit = try #require(try DocumentEdit(of: opened, to: mine, in: name, kind: .document))
                // The filter alone decides here: nothing is read before.
                let affected = try await connection.write(edit.command).affectedCount
                let after = try #require(try await documents(connection, name).first { $0["_id"] == id })
                #expect(affected == (index == 0 ? 1 : 0), "\(text)")
                let saved = try ExtendedJSON.parse(#"{"_id": 0, "stats": {"note": "mine", "views": 2}}"#)
                #expect(after == (index == 0 ? saved : stored), "\(text)")
            }
        }
    }

    /// The path `a.b.c` finds `["x"]` in both, as the value and as the values
    /// of all items.
    @Test(arguments: TestServer.mongoFamily)
    func aListInPlaceOfAnOuterObjectIsNotWrittenInto(server: TestServer) async throws {
        try await withConnection(server) { connection, name in
            let opened = try ExtendedJSON.parse(#"{"_id": 1, "a": {"b": {"c": ["x"]}}}"#)
            let mine = try ExtendedJSON.parse(#"{"_id": 1, "a": {"b": {"c": ["y"]}}}"#)
            let stored = try ExtendedJSON.parse(#"{"_id": 1, "a": [{"b": {"c": "x"}}]}"#)
            _ = try await connection.write(.insert(collection: name, document: stored))
            let change = try #require(try DocumentEdit(of: opened, to: mine, in: name, kind: .document))
            let affected = try await connection.write(change.command).affectedCount
            #expect(affected == 0)
            #expect(try await documents(connection, name) == [stored])
        }
    }

    @Test(arguments: TestServer.mongoFamily)
    func aRestoreGivesBackTheSameDocuments(server: TestServer) async throws {
        try await withConnection(server) { connection, name in
            // More than one batch, so that the cursor is followed.
            var originals = (0..<250).map { number in
                BerryDocument.object([("_id", .int(Int64(number))), ("at", .date(milliseconds: Int64(number)))])
            }
            originals.append(.object([("_id", .objectID("56e1fc72e0c917e9c4714161"))] + Self.everyType))
            originals.append(.object([("_id", .string("odd")), ("$date", .string("x")), ("a.b", .int(1)), ("", .null)]))
            for document in originals {
                _ = try await connection.write(.insert(collection: name, document: document))
            }

            let session = DataSourceSession(
                profileID: nil, isProduction: false, connection: connection, kind: .document,
                capabilities: DataSourceCapabilities(write: true), driverDisplayName: "MongoDB", displayName: "test"
            )
            let bundle = FileManager.default.temporaryDirectory
                .appendingPathComponent("berry-bundle-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: bundle) }
            try await DataSourceBackupService.backup(
                session: session, collections: [name], to: bundle, createdAt: "2026-01-31T00:00:00Z"
            )
            _ = try await connection.write(.dropCollection(collection: name))
            let result = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)
            #expect(result.failed == 0)
            #expect(try await documents(connection, name) == originals)

            // Restoring over what is there: the server refuses each `_id`,
            // and none of them counts as restored.
            let again = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)
            #expect(again.failed == originals.count)
        }
    }
}
