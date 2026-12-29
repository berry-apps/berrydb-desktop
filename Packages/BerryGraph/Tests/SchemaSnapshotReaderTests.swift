import BerryDriverKit
import BerryStore
import Foundation
import Synchronization
import Testing

@testable import BerryGraph

@Suite("Reading one side of a schema comparison")
struct SchemaSnapshotReaderTests {
    private func catalog(tables: Int) async -> RulesIntrospector {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: tables)
        await fake.gate.open()
        return fake
    }

    private func reader(_ fake: RulesIntrospector, chunk: Int = 200) -> SchemaSnapshotReader {
        SchemaSnapshotReader(introspector: fake, engine: .postgres, version: "17.2", chunkSize: chunk)
    }

    private func refusal(_ message: String = "permission denied") -> DriverError {
        var fields = ServerErrorFields()
        fields.isRefusal = true
        return .queryFailed(message: message, code: nil, fields: fields)
    }

    @Test func everyObjectIsReadInChunksWithTheRulesFirst() async throws {
        let fake = await catalog(tables: 5)
        fake.catalog.scopesReads = true
        let seen = Mutex<[SchemaSnapshotReader.Progress]>([])
        let snapshot = try await reader(fake, chunk: 2).read(schemas: nil, progress: { step in seen.withLock { $0.append(step) } })
        #expect(snapshot.objects.count == 5 && snapshot.objects.allSatisfy { $0.unread == nil && $0.definition != nil && $0.rules != nil })
        #expect(snapshot.schemas == ["shop"] && snapshot.version == "17.2")
        #expect(fake.catalog.calls.map(\.name) == ["summaries", "rules", "details", "rules", "details", "rules", "details"])
        #expect(seen.withLock { $0.map(\.done) } == [0, 2, 4, 5])
        // The list and each chunk, every one ended.
        #expect(fake.catalog.openedScopes.count == 4 && fake.catalog.endedScopes.map(\.commit) == [true, true, true, true])
    }

    /// However many parts the tables are read in.
    @Test func aReadingLooksAtNoMoreThanFiftyTablesOneByOne() async throws {
        let fake = await catalog(tables: 130)
        fake.asksOneByOne = true
        let snapshot = try await reader(fake, chunk: 40).read(schemas: nil)
        #expect(fake.looks == [40, 10, 0, 0])
        #expect(snapshot.objects.count { $0.rules?.isBeyondLooks == true } == 80)
        #expect(try await reader(fake, chunk: 40).read(named: nil).count == 130)
        #expect(fake.looks == [40, 10, 0, 0, 40, 10, 0, 0])
    }

    @Test func onlyTheChosenSchemasAreRead() async throws {
        let fake = await catalog(tables: 1)
        let snapshot = try await reader(fake).read(schemas: ["other"])
        #expect(snapshot.objects.isEmpty && snapshot.schemas == ["other"])
        #expect(fake.catalog.scopes == [.schemas(["other"])])
    }

    /// Nothing but the list was asked for then. With one schema there is
    /// nothing to choose, and what was chosen is read whatever its size.
    @Test func tooManyTablesAskForSchemasBeforeOneIsRead() async throws {
        let fake = await catalog(tables: 3)
        fake.catalog.summaries.append(SchemaObjectSummary(ref: TableRef(database: "audit", name: "log"), kind: .table, fingerprint: "fp"))
        let error = await #expect(throws: SchemaSnapshotReader.TooMany.self) { try await reader(fake).read(schemas: nil, most: 3) }
        #expect(error?.schemas == [.init(name: "audit", count: 1), .init(name: "shop", count: 3)])
        #expect(fake.catalog.calls.map(\.name) == ["summaries"])
        #expect(try await reader(fake).read(schemas: nil, most: 4).objects.count == 4)
        #expect(try await reader(fake).read(schemas: ["shop"], most: 1).schemas == ["shop"])
        let alone = await catalog(tables: 3)
        #expect(try await reader(alone).read(schemas: nil, most: 1).objects.count == 3)
    }

    /// Its name has the object id, so two databases of one script differ in it.
    @Test func aHistoryTableThatTheServerNamedIsLeftOut() async throws {
        let names = ["MSSQL_TemporalHistoryFor_901578250", "MSSQL_TemporalHistoryFor_901578250_9A1B2C3D", "MSSQL_TemporalHistoryFor_orders"]
        for (engine, count) in [(SchemaSnapshot.Engine.sqlserver, 2), (.postgres, 4)] {
            let fake = await catalog(tables: 1)
            fake.catalog.summaries += names.map {
                SchemaObjectSummary(ref: TableRef(database: "shop", name: $0), kind: .table, fingerprint: "fp")
            }
            let snapshot = try await SchemaSnapshotReader(introspector: fake, engine: engine, version: "1").read(schemas: nil)
            #expect(snapshot.objects.count == count && snapshot.objects.first?.key.name == "t0")
        }
    }

    /// One table without rights does not take the others of its chunk along.
    @Test func aRefusedTableIsMarkedAndTheOthersAreRead() async throws {
        let fake = await catalog(tables: 4)
        let refused = refusal()
        fake.onRules = { refs in if refs.contains(where: { $0.name == "t2" }) { throw refused } }
        let snapshot = try await reader(fake).read(schemas: nil)
        #expect(snapshot.objects.map(\.key.name) == ["t0", "t1", "t2", "t3"])
        #expect(snapshot.objects.map(\.unread) == [nil, nil, .refused("permission denied"), nil])
        #expect(snapshot.objects[2].definition == nil)
    }

    /// Reading them one by one after a time limit would take many times as
    /// long.
    @Test func aChunkThatFailsOtherwiseIsMarkedAsAWhole() async throws {
        let fake = await catalog(tables: 4)
        fake.catalog.failDetailsAfterChunk = 1
        let snapshot = try await reader(fake, chunk: 2).read(schemas: nil)
        #expect(snapshot.objects.map(\.unread) == [nil, nil, .failed("boom"), .failed("boom")])
        #expect(fake.ruleReads == [2, 2])
    }

    @Test func aTableThatIsNotDescribedIsMarked() async throws {
        let fake = await catalog(tables: 2)
        fake.catalog.details[TableRef(database: "shop", name: "t1")] = nil
        let snapshot = try await reader(fake).read(schemas: nil)
        #expect(snapshot.objects.map(\.unread) == [nil, .noAnswer])
    }

    @Test func aLostConnectionEndsTheReading() async throws {
        let fake = await catalog(tables: 4)
        fake.onRules = { refs in if refs.contains(where: { $0.name == "t2" }) { throw DriverError.connectionLost("gone") } }
        await #expect(throws: DriverError.self) { try await reader(fake, chunk: 1).read(schemas: nil) }
        #expect(fake.ruleReads == [1, 1, 1])
    }

    @Test func aCancelledReadingAsksNothingMore() async throws {
        let fake = await catalog(tables: 4)
        await fake.gate.close()
        let side = reader(fake, chunk: 1)
        let task = Task { try await side.read(schemas: nil) }
        try await waitUntil { !fake.ruleReads.isEmpty }
        task.cancel()
        await fake.gate.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(fake.ruleReads == [1])
    }

    /// The whole type where the short one leaves something out, and no
    /// password of a default.
    @Test func aDefinitionIsExactAndHoldsNoPassword() {
        let secret = "'host=db password=hunter2'::text"
        let detail = TableDetail(ref: TableRef(name: "t"), columns: [
            ColumnInfo(name: "a", declaredType: "nvarchar", isNullable: true, defaultValue: secret, isPrimaryKey: false, exactType: "nvarchar(50)"),
            ColumnInfo(name: "b", declaredType: "int", isNullable: true, defaultValue: "((0))", isPrimaryKey: false),
            ColumnInfo(name: "c", declaredType: "text", isNullable: true, defaultValue: "uuid()", isPrimaryKey: false, exactDefault: "(uuid())"),
        ], indexes: [], foreignKeys: [])
        let definition = SchemaDefinition(exactly: detail)
        #expect(definition.columns.map(\.type) == ["nvarchar(50)", "int", "text"])
        #expect(definition.columns.first?.defaultValue?.contains("hunter2") == false && definition.columns[1].defaultValue == "((0))")
        #expect(definition.columns[2].defaultValue == "(uuid())")
    }
}
