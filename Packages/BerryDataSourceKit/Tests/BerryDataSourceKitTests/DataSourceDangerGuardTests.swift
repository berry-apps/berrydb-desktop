import BerryCore
import BerryDriverKit
import Foundation
import Testing

@testable import BerryDataSourceKit

@Suite("DataSourceDangerGuard")
struct DataSourceDangerGuardTests {
    private let target = WriteTarget(sessionID: UUID(), connectionName: "Orders", databaseName: nil, driver: nil)
    private let production = ProtectionPolicy(isProduction: true, softDeletionConfirms: true)
    private let unlabelled = ProtectionPolicy(isProduction: false, softDeletionConfirms: true)

    private func effect(_ change: DataSourceChangeSet) -> WriteEffect? {
        let operations = DataSourceDangerGuard.classify(change, display: "shown")
        #expect(operations.count == 1)
        #expect(operations.first?.display == "shown")
        return operations.first?.effect
    }

    private func level(_ change: DataSourceChangeSet, _ policy: ProtectionPolicy) -> DangerLevel {
        ProtectionGate.level(
            for: [DataSourceDangerGuard.classify(change, display: "shown")], policy: policy, target: target
        )
    }

    @Test func insertIsDataWrite() {
        let insert = DataSourceChangeSet.insert(collection: "points", document: .object([]))
        #expect(effect(insert) == .dataWrite(.insert, hasTopLevelWhere: true))
        #expect(level(insert, production) == .confirm(.writeOnProduction))
        #expect(level(insert, unlabelled) == .safe)

        let update = DataSourceChangeSet.update(collection: "points", id: .string("a"), patch: .object([]))
        #expect(effect(update) == .dataWrite(.update, hasTopLevelWhere: true))
        #expect(level(update, production) == .confirm(.writeOnProduction))
        #expect(level(update, unlabelled) == .safe)
    }

    @Test(arguments: [BerryDocument.null, .object([]), .string("")])
    func deleteWithoutFilterIsUnboundedWrite(_ empty: BerryDocument) {
        let change = DataSourceChangeSet.deleteByFilter(collection: "points", filter: empty, multi: true)
        #expect(DataSourceDangerGuard.isUnfiltered(change))
        #expect(effect(change) == .dataWrite(.delete, hasTopLevelWhere: false))
        #expect(level(change, production) == .confirm(.deleteWithoutWhere))
        #expect(level(change, unlabelled) == .confirm(.deleteWithoutWhere))
        #expect(throws: Never.self) { try DataSourceDangerGuard.requireDocumentID(change) }
    }

    /// A document without an id is never taken for all documents.
    @Test(arguments: [BerryDocument.null, .object([]), .string("")])
    func deleteWithoutAnIDIsRefused(_ empty: BerryDocument) {
        let change = DataSourceChangeSet.delete(collection: "points", id: empty)
        #expect(!DataSourceDangerGuard.isUnfiltered(change))
        #expect(throws: DataSourceError.self) { try DataSourceDangerGuard.requireDocumentID(change) }
    }

    @Test func updateWithoutFilterIsUnboundedWrite() {
        let change = DataSourceChangeSet.updateByFilter(
            collection: "users", filter: .object([]),
            update: .object([("$set", .object([("age", .int(1))]))]), multi: true
        )
        #expect(DataSourceDangerGuard.isUnfiltered(change))
        #expect(effect(change) == .dataWrite(.update, hasTopLevelWhere: false))
        #expect(level(change, production) == .confirm(.updateWithoutWhere))
        #expect(level(change, unlabelled) == .confirm(.updateWithoutWhere))
    }

    @Test func deleteOfOneDocumentIsABoundedDelete() {
        let byID = DataSourceChangeSet.delete(collection: "points", id: .string("abc-123"))
        let byIntID = DataSourceChangeSet.delete(collection: "points", id: .int(42))
        let byFilter = DataSourceChangeSet.deleteByFilter(
            collection: "users", filter: .object([("email", .string("a@example.com"))]), multi: false
        )
        let byExactID = DocumentEdit.deletion(of: .string("abc-123"), in: "users", kind: .document)
        for change in [byID, byIntID, byFilter, byExactID] {
            #expect(!DataSourceDangerGuard.isUnfiltered(change))
            #expect(effect(change) == .dataWrite(.delete, hasTopLevelWhere: true))
            #expect(level(change, production) == .confirm(.writeOnProduction))
            #expect(level(change, unlabelled) == .confirm(.deleteData))
        }
    }

    @Test func updateByFilterWithRealFilterIsABoundedUpdate() {
        let change = DataSourceChangeSet.updateByFilter(
            collection: "users", filter: .object([("email", .string("a@example.com"))]),
            update: .object([("$set", .object([("age", .int(29))]))]), multi: false
        )
        #expect(effect(change) == .dataWrite(.update, hasTopLevelWhere: true))
        #expect(level(change, unlabelled) == .safe)
    }

    @Test func dropCollectionAsksForTheCollectionNameOnProduction() {
        let change = DataSourceChangeSet.dropCollection(collection: "users")
        #expect(effect(change) == .schemaDrop(.drop))
        #expect(level(change, production) == .typedConfirm(objectName: "users", reason: .dropOnProduction))
        #expect(level(change, unlabelled) == .confirm(.dropObject))
    }

    @Test func dropIndexAsksForTheIndexNameOnProduction() {
        let change = DataSourceChangeSet.dropIndex(collection: "users", indexName: "email_1")
        #expect(effect(change) == .schemaDrop(.drop))
        #expect(level(change, production) == .typedConfirm(objectName: "email_1", reason: .dropOnProduction))
        #expect(level(change, unlabelled) == .confirm(.dropObject))
    }

    @Test func createIndexAndRenameAreSchemaChanges() {
        let createIndex = DataSourceChangeSet.createIndex(collection: "users", keys: .object([("email", .int(1))]), options: nil)
        let rename = DataSourceChangeSet.renameCollection(collection: "users", newName: "people")
        for change in [createIndex, rename] {
            #expect(effect(change) == .schemaChange)
            #expect(level(change, production) == .confirm(.writeOnProduction))
            #expect(level(change, unlabelled) == .safe)
        }
    }

    /// An aggregation whose pipeline has a `$out` or `$merge` stage writes
    /// to a collection although it is sent as a query.
    @Test func aggregationWithOutOrMergeIsAWrite() {
        func level(_ stage: BerryDocument, isProduction: Bool) -> DangerLevel {
            let query = DataSourceQuery.mongoAggregate(
                collection: "users", pipeline: [.object([("$match", .object([]))]), stage]
            )
            return ProtectionGate.level(
                for: [DataSourceDangerGuard.classify(query, display: "db.users.aggregate([...])")],
                policy: ProtectionPolicy(isProduction: isProduction, softDeletionConfirms: true),
                target: WriteTarget(sessionID: UUID(), connectionName: "orders", databaseName: nil, driver: nil)
            )
        }
        let out = BerryDocument.object([("$out", .string("copy"))])
        let outWithDatabase = BerryDocument.object([
            ("$out", .object([("db", .string("reports")), ("coll", .string("copy"))])),
        ])
        let merge = BerryDocument.object([("$merge", .object([("into", .string("copy"))]))])

        #expect(level(out, isProduction: true) == .typedConfirm(objectName: "copy", reason: .dropOnProduction))
        #expect(level(outWithDatabase, isProduction: true)
            == .typedConfirm(objectName: "copy", reason: .dropOnProduction))
        #expect(level(out, isProduction: false) == .confirm(.dropObject))
        #expect(level(merge, isProduction: true) == .confirm(.updateWithoutWhere))
        #expect(level(merge, isProduction: false) == .confirm(.updateWithoutWhere))
    }

    /// Guard for the test above: reads carry no write, whatever their
    /// documents mention.
    @Test func readsCarryNoWrite() {
        let queries: [DataSourceQuery] = [
            .mongoFind(collection: "users", filter: .object([("note", .string("$out"))]), projection: nil, limit: nil),
            .mongoAggregate(collection: "users", pipeline: [
                .object([("$match", .object([("stage", .string("$merge"))]))]),
                .object([("$count", .string("n"))]),
            ]),
            .mongoListIndexes(collection: "users"),
            .qdrantScroll(collection: "points", filter: nil, pageToken: nil),
            .esScroll(index: "logs", query: .null, pageToken: nil),
        ]
        for query in queries {
            #expect(DataSourceDangerGuard.classify(query, display: "").isEmpty)
        }
    }

    @Test func userAdministrationIsClassifiedWithoutAChangeSet() {
        let create = DataSourceDangerGuard.classifyCreateUser(display: "create")
        #expect(create.map(\.effect) == [.privilege])
        #expect(ProtectionGate.level(for: [create], policy: production, target: target) == .confirm(.writeOnProduction))
        #expect(ProtectionGate.level(for: [create], policy: unlabelled, target: target) == .safe)

        let drop = DataSourceDangerGuard.classifyDropUser(username: "reporting", display: "drop")
        #expect(drop.map(\.effect) == [.accountDrop])
        for policy in [production, unlabelled] {
            #expect(ProtectionGate.level(for: [drop], policy: policy, target: target)
                == .typedConfirm(objectName: "reporting", reason: .dropAccount))
        }

        let createCollection = DataSourceDangerGuard.classifyCreateCollection(display: "create collection")
        #expect(createCollection.map(\.effect) == [.schemaChange])
        #expect(ProtectionGate.level(for: [createCollection], policy: production, target: target) == .confirm(.writeOnProduction))
        #expect(ProtectionGate.level(for: [createCollection], policy: unlabelled, target: target) == .safe)
    }
}
