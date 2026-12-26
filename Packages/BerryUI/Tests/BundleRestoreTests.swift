import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// A store that keeps collections with a definition and documents. It refuses
/// the settings of `refusing`, and lets nobody read `forbidden`. A document
/// with a `reject` field is refused too.
private actor CollectionStore: DataSourceConnection {
    struct Collection: Equatable {
        var definition = BerryDocument.object([])
        var documents: [BerryDocument] = []
        var isFinished = false
    }

    private struct Introspector: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    nonisolated let id = UUID()
    private(set) var collections: [String: Collection]
    private(set) var dropped: [String] = []
    private let refusing: Set<String>
    private let forbidden: Set<String>
    private let createsNothing: Bool
    /// Drops a collection, and the answer does not arrive.
    private let losesTheAnswer: Bool
    /// After that it answers nothing more.
    private let staysSilent: Bool
    private var isSilent = false
    /// The person stops the restore while the server makes a collection.
    private let isStoppedAtCreate: Bool
    /// What a copy of a collection lacks.
    private let lacking: [String: RefusedSetting]

    init(
        _ collections: [String: Collection] = [:], refusing: Set<String> = [], forbidden: Set<String> = [],
        createsNothing: Bool = false, losesTheAnswer: Bool = false, staysSilent: Bool = false, isStoppedAtCreate: Bool = false,
        lacking: [String: RefusedSetting] = [:]
    ) {
        self.staysSilent = staysSilent
        self.isStoppedAtCreate = isStoppedAtCreate
        self.lacking = lacking
        self.createsNothing = createsNothing
        self.losesTheAnswer = losesTheAnswer
        self.collections = collections
        self.refusing = refusing
        self.forbidden = forbidden
    }

    func listCollections() async throws -> [CollectionRef] {
        if isSilent { throw DataSourceError.connectionLost("cut") }
        return collections.keys.sorted().map { CollectionRef(name: $0) }
    }

    /// The answer to a drop that was carried out.
    private func answerDrop(of collection: String) throws {
        dropped.append(collection)
        if staysSilent, !collection.contains("-berry-restore-") { isSilent = true }
        if isSilent || losesTheAnswer { throw DataSourceError.connectionLost("cut") }
    }

    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {
        collections[ref.name] = Collection(definition: options)
    }

    func definition(of collection: String) async throws -> BerryDocument? {
        if forbidden.contains(collection) { throw DataSourceError.notAllowed("not allowed to read \(collection)") }
        return collections[collection]?.definition
    }

    func gaps(of collection: String, definition: BerryDocument) async throws -> [RefusedSetting] {
        lacking[collection].map { [$0] } ?? []
    }

    func create(_ collection: String, from definition: BerryDocument) async throws -> [RefusedSetting] {
        guard collections[collection] == nil else { throw DataSourceError.queryFailed("it exists") }
        if createsNothing { throw DataSourceError.queryFailed("too many collections") }
        if isStoppedAtCreate { withUnsafeCurrentTask { $0?.cancel() } }
        let taken = definition.fields.filter { !refusing.contains($0.0) }
        collections[collection] = Collection(definition: .object(taken))
        return definition.fields.filter { refusing.contains($0.0) }.map { RefusedSetting(name: $0.0, reason: "no such setting") }
    }

    func complete(_ collection: String, from definition: BerryDocument) async throws -> [RefusedSetting] {
        let hasDocuments = collections[collection]?.documents.isEmpty == false
        collections[collection]?.isFinished = hasDocuments
        return []
    }

    func replace(_ collection: String, with other: String) async throws {
        guard let filled = collections.removeValue(forKey: other) else { throw DataSourceError.queryFailed("no \(other)") }
        collections[collection] = filled
        try answerDrop(of: collection)
    }

    private func documents(of collection: String) throws -> [BerryDocument] {
        if forbidden.contains(collection) { throw DataSourceError.notAllowed("not allowed to read \(collection)") }
        return collections[collection]?.documents ?? []
    }

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        let name = switch request {
        case .mongoFind(let name, _, _, _): name
        case .esScroll(let name, _, _, _): name
        default: ""
        }
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    let documents = try await self.documents(of: name)
                    continuation.yield(.items(documents))
                    continuation.yield(.complete(DataSourceStats(itemsReturned: documents.count, duration: .zero)))
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
        }
    }

    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        switch change {
        case .insert(let name, let document):
            if document["reject"] != nil { throw DataSourceError.queryFailed("refused") }
            collections[name, default: Collection()].documents.append(document)
        case .dropCollection(let name):
            collections[name] = nil
            try answerDrop(of: name)
        default: throw DataSourceError.unsupported("this change")
        }
        return DataSourceWriteResult(affectedCount: 1)
    }

    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { Introspector() }
    func ping() async -> Bool { true }
    func close() async {}
}

@Suite("Restoring collections with their settings")
struct BundleRestoreTests {
    private static let settings = BerryDocument.object([
        ("rules", .object([("z", .int(1)), ("a", .int(-1))])), ("special", .bool(true)),
    ])
    private static let ann = BerryDocument.object([("_id", .int(1)), ("name", .string("ann"))])
    private static let bob = BerryDocument.object([("_id", .int(2)), ("name", .string("bob"))])

    /// A bundle of the collections `empty` and `users`, in a folder that is
    /// removed afterwards.
    private func withBundle(
        of source: CollectionStore? = nil, kind: DataSourceKind = .document, _ body: (URL) async throws -> Void
    ) async throws {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("berry-bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let source = source ?? CollectionStore([
            "empty": .init(definition: Self.settings), "users": .init(definition: Self.settings, documents: [Self.ann]),
        ])
        let session = GateTestSessions.dataSource(source, isProduction: false, kind: kind)
        try await DataSourceBackupService.backup(session: session, to: bundle, createdAt: "")
        try await body(bundle)
    }

    @Test func collectionsComeBackWithTheirSettingsAndTheEmptyOneToo() async throws {
        try await withBundle { bundle in
            let store = CollectionStore()
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false), from: bundle, presenter: nil
            )
            #expect(result == DataSourceBackupService.RestoreResult(collections: 2, documents: 1))
            #expect(await store.collections == [
                "empty": .init(definition: Self.settings),
                "users": .init(definition: Self.settings, documents: [Self.ann], isFinished: true),
            ])
            let details = try #require(DataSourceBackupService.details(of: bundle))
            #expect(details.hasStructure == true && details.state == .complete)
        }
    }

    @Test func whatTheServerRefusesIsListedAndTheRestGoesOn() async throws {
        try await withBundle { bundle in
            let store = CollectionStore(refusing: ["special"])
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false), from: bundle, presenter: nil
            )
            #expect(result.collections == 2 && result.documents == 1 && result.failed == 0)
            #expect(result.refused == ["empty, special: no such setting", "users, special: no such setting"])
            #expect(result.refusedCount == 2)
            #expect(DataSourceBackupService.summary(of: result).contains("users, special: no such setting"))
        }
    }

    @Test(arguments: DataSourceBackupService.Existing.allCases)
    func theUserChoosesWhatHappensToACollectionThatIsThere(choice: DataSourceBackupService.Existing) async throws {
        try await withBundle { bundle in
            let store = CollectionStore(["users": .init(documents: [Self.bob])])
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false), from: bundle, existing: ["users": choice],
                presenter: nil
            )
            let users = await store.collections["users"]
            #expect(await store.collections["empty"] != nil)
            #expect(result.skipped == (choice == .skip ? 1 : 0))
            switch choice {
            case .skip: #expect(users == .init(documents: [Self.bob]))
            // Its own settings stay.
            case .add: #expect(users == .init(documents: [Self.bob, Self.ann]))
            case .replace: #expect(users == .init(definition: Self.settings, documents: [Self.ann], isFinished: true))
            }
        }
    }

    /// Replacing asks once for the whole bundle, by the rules of the
    /// connection, and says what it drops.
    @Test(arguments: [true, false])
    func replacingIsConfirmedOnce(isProduction: Bool) async throws {
        try await withBundle { bundle in
            func store() -> CollectionStore { CollectionStore(["users": .init(documents: [Self.bob]), "empty": .init()]) }
            let choices = ["users": DataSourceBackupService.Existing.replace, "empty": .replace]

            let declining = GateTestPrompter(.decline), kept = store()
            await #expect(throws: WriteNotApprovedError.self) {
                try await DataSourceBackupService.restore(
                    session: GateTestSessions.dataSource(kept, isProduction: isProduction), from: bundle, existing: choices,
                    presenter: declining
                )
            }
            #expect(declining.prompts.count == 1)
            #expect(await kept.collections["users"]?.documents == [Self.bob])

            let approving = GateTestPrompter(.approve), replaced = store()
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(replaced, isProduction: isProduction), from: bundle, existing: choices,
                presenter: approving
            )
            #expect(result.collections == 2 && result.failed == 0)
            #expect(await replaced.dropped == ["empty", "users"])
            let prompt = try #require(approving.prompts.first)
            #expect(approving.prompts.count == 1)
            if isProduction {
                #expect(prompt.expectedTypedName == GateTestSessions.connectionName)
                #expect(prompt.estimate == .bundle(documents: 1, replacing: ["empty", "users"], dropsFirst: false))
                #expect(prompt.estimate?.isDestructive == true)
                #expect(WriteEstimateText.lines(for: prompt).contains { $0.contains("empty, users") })
            } else {
                #expect(prompt.operations.count == 2)
            }
        }
    }

    /// A connection that asks before scripts names in one question what is
    /// dropped, also off production.
    @Test(arguments: [WriteConfirmation.destructive, .everyWrite])
    func theLevelOfTheConnectionAsksOnce(level: WriteConfirmation) async throws {
        try await withBundle { bundle in
            let store = CollectionStore(["users": .init(documents: [Self.bob]), "empty": .init()])
            let prompter = GateTestPrompter(.approve)
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, protection: ConnectionProtection(confirmation: level)), from: bundle,
                existing: ["users": .replace, "empty": .replace], presenter: prompter
            )
            #expect(result.collections == 2 && result.failed == 0)
            #expect(prompter.levels == [.confirm(.script(name: bundle.lastPathComponent))])
            #expect(prompter.prompts.first?.estimate == .bundle(documents: 1, replacing: ["empty", "users"], dropsFirst: false))
        }
    }

    @Test func aReadOnlyConnectionIsNotRestoredInto() async throws {
        try await withBundle { bundle in
            let store = CollectionStore(["users": .init(documents: [Self.bob])]), prompter = GateTestPrompter(.approve)
            await #expect(throws: WriteNotApprovedError.self) {
                try await DataSourceBackupService.restore(
                    session: GateTestSessions.dataSource(store, protection: ConnectionProtection(isReadOnly: true)), from: bundle,
                    existing: ["users": .replace], presenter: prompter
                )
            }
            #expect(prompter.prompts.isEmpty)
            #expect(await store.collections == ["users": .init(documents: [Self.bob])])
        }
    }

    /// Nothing is dropped before it is known that the new collection can be
    /// made.
    @Test func aCollectionThatCannotBeMadeAgainIsKept() async throws {
        let old = CollectionStore.Collection(documents: [Self.bob])
        func replace(in store: CollectionStore, kind: DataSourceKind, from bundle: URL) async throws -> DataSourceBackupService.RestoreResult {
            try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false, kind: kind), from: bundle,
                existing: ["users": .replace, "empty": .skip], presenter: GateTestPrompter(.approve)
            )
        }
        // Of an earlier version, which does not say how long the vectors are.
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("berry-bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bundle) }
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data(#"{"kind":"vector","driver":"Qdrant","createdAt":"","collections":[{"name":"users"}]}"#.utf8)
            .write(to: bundle.appendingPathComponent("manifest.json"))
        try Data().write(to: bundle.appendingPathComponent("users.ndjson"))
        let vectors = CollectionStore(["users": old])
        let withoutSize = try await replace(in: vectors, kind: .vector, from: bundle)
        #expect(withoutSize.failed == 1)
        #expect(await vectors.collections == ["users": old])

        try await withBundle(kind: .search) { bundle in
            let full = CollectionStore(["users": old, "empty": .init()], createsNothing: true)
            let refused = try await replace(in: full, kind: .search, from: bundle)
            #expect(refused.failed == 1 && refused.lost.isEmpty)
            #expect(await full.collections["users"] == old)
        }
    }

    /// A collection that had to be dropped first is named when it is not
    /// whole again, and before that the question says so.
    @Test func aCollectionThatIsNotWholeAgainIsNamed() async throws {
        let refused = BerryDocument.object([("_id", .int(3)), ("reject", .bool(true))])
        let source = CollectionStore(["users": .init(definition: Self.settings, documents: [refused, Self.ann])])
        try await withBundle(of: source, kind: .search) { bundle in
            let store = CollectionStore(["users": .init(documents: [Self.bob])]), prompter = GateTestPrompter(.approve)
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: true, kind: .search), from: bundle,
                existing: ["users": .replace], presenter: prompter
            )
            #expect(result.lost == ["users"] && !result.isClean && result.documents == 1)
            #expect(DataSourceBackupService.headline(of: result).contains("users"))
            #expect(prompter.prompts.first?.estimate == .bundle(documents: 2, replacing: ["users"], dropsFirst: true))
        }
    }

    /// What was restored until then is said, with the reason for the end.
    @Test func aStoppedRestoreSaysWhatItDid() async throws {
        try await withBundle { bundle in
            let store = CollectionStore()
            let session = GateTestSessions.dataSource(store, isProduction: false)
            let restore = Task {
                try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil) { done, _, _ in
                    if done == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            let result = try await restore.value
            #expect(result.collections == 1 && !result.isClean)
            let reason = try #require(result.stopped)
            #expect(DataSourceBackupService.headline(of: result).contains(reason))
        }
    }

    /// The documents are not in the bundle, so the old ones may not go.
    @Test func aCollectionWithoutItsDocumentsReplacesNothing() async throws {
        let source = CollectionStore(["logs": .init(definition: Self.settings, documents: [.object([("_id", .string("1"))])])])
        try await withBundle(of: source, kind: .search) { bundle in
            let old = CollectionStore.Collection(documents: [Self.bob]), store = CollectionStore(["logs": old])
            let session = GateTestSessions.dataSource(store, isProduction: false, kind: .search)
            var choices = try await BundleRestoreChoices(of: bundle, for: session)
            let entry = try #require(choices.entries.first)
            #expect(choices.replaceProblem(of: entry) != nil && choices.lacks(entry) != nil)
            choices.choose(.replace)
            #expect(choices.choices == ["logs": .skip])
            let result = try await DataSourceBackupService.restore(
                session: session, from: bundle, existing: ["logs": .replace], presenter: GateTestPrompter(.approve)
            )
            #expect(result.failed == 1)
            #expect(await store.collections == ["logs": old])
        }
    }

    @Test func whatACopyLacksIsNamed() async throws {
        let source = CollectionStore(["users": .init(definition: Self.settings, documents: [Self.ann])], lacking: ["users": .shardKey])
        try await withBundle(of: source) { bundle in
            let details = try #require(DataSourceBackupService.details(of: bundle))
            #expect(details.state == .incomplete && details.missing.first?.name == "users, " + RefusedSetting.shardKey.name)
            let store = CollectionStore(["users": .init()])
            let choices = try await BundleRestoreChoices(of: bundle, for: GateTestSessions.dataSource(store, isProduction: false))
            #expect(choices.entries.allSatisfy { choices.replaceProblem(of: $0) == nil })
        }
    }

    /// MongoDB puts the new collection in the place of the old one only when
    /// every document is there.
    @Test func aCollectionStaysWhenADocumentOfTheNewOneIsRefused() async throws {
        let refused = BerryDocument.object([("_id", .int(3)), ("reject", .bool(true))])
        try await withBundle(of: CollectionStore(["users": .init(documents: [Self.ann, refused])])) { bundle in
            let old = CollectionStore.Collection(documents: [Self.bob]), store = CollectionStore(["users": old])
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false), from: bundle, existing: ["users": .replace],
                presenter: GateTestPrompter(.approve)
            )
            #expect(result.failed > 0)
            #expect(await store.collections == ["users": old])
        }
    }

    @Test(arguments: [DataSourceKind.document, .search])
    func aDropWhoseAnswerIsLostGoesOn(kind: DataSourceKind) async throws {
        try await withBundle(kind: kind) { bundle in
            let store = CollectionStore(["users": .init(documents: [Self.bob])], losesTheAnswer: true)
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false, kind: kind), from: bundle,
                existing: ["users": .replace], presenter: GateTestPrompter(.approve)
            )
            // Without the order of the fields, which plain JSON does not keep.
            let documents = await store.collections["users"]?.documents.map { $0.jsonObject as? NSDictionary }
            #expect(documents == [Self.ann.jsonObject as? NSDictionary])
            #expect(await Set(store.collections.keys) == ["empty", "users"])
            #expect(result.lost.isEmpty && result.stopped == nil && result.collections == 2)
        }
    }

    /// With no answer at all, the report does not say that the old collection
    /// was kept.
    @Test(arguments: [DataSourceKind.document, .search])
    func aServerThatFallsSilentAtTheDropIsNotCalledUnchanged(kind: DataSourceKind) async throws {
        try await withBundle(kind: kind) { bundle in
            let store = CollectionStore(["users": .init(documents: [Self.bob])], staysSilent: true)
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false, kind: kind), from: bundle,
                existing: ["users": .replace], presenter: GateTestPrompter(.approve)
            )
            #expect(await store.dropped.contains("users"))
            #expect(!result.isClean && result.stopped?.contains("users") == true)
            #expect(!result.failures.contains { $0.hasPrefix("users:") }, "\(result.failures)")
        }
    }

    /// Stop is pressed before the old collection is dropped.
    @Test(arguments: [DataSourceKind.document, .search])
    func aRestoreStoppedBeforeTheDropDropsNothing(kind: DataSourceKind) async throws {
        let source = CollectionStore(["users": .init(definition: Self.settings, documents: [Self.ann])])
        try await withBundle(of: source, kind: kind) { bundle in
            let old = CollectionStore.Collection(documents: [Self.bob])
            let store = CollectionStore(["users": old], isStoppedAtCreate: true)
            let session = GateTestSessions.dataSource(store, isProduction: false, kind: kind)
            let restore = Task {
                try await DataSourceBackupService.restore(
                    session: session, from: bundle, existing: ["users": .replace], presenter: GateTestPrompter(.approve)
                )
            }
            let result = try await restore.value
            #expect(await store.collections == ["users": old])
            #expect(result.stopped != nil && result.lost.isEmpty && result.collections == 0)
        }
    }

    /// The question is not asked when there is nothing to do.
    @Test func skippingEverythingAsksNothing() async throws {
        try await withBundle { bundle in
            let store = CollectionStore(["users": .init(), "empty": .init()])
            let prompter = GateTestPrompter(.approve)
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: true), from: bundle,
                existing: ["users": .skip, "empty": .skip], presenter: prompter
            )
            #expect(result.skipped == 2 && result.collections == 0)
            #expect(prompter.prompts.isEmpty)
        }
    }

    @Test func aCollectionThatMayNotBeReadIsNamed() async throws {
        let source = CollectionStore(["secret": .init(documents: [Self.bob]), "users": .init(documents: [Self.ann])], forbidden: ["secret"])
        try await withBundle(of: source) { bundle in
            let details = try #require(DataSourceBackupService.details(of: bundle))
            #expect(details.state == .incomplete && details.objects == 1 && details.missingCount == 1)
            #expect(details.missing == [.init(name: "secret", reason: "not allowed to read secret")])
            #expect(try await DataSourceBackupService.check(bundle) == .whole)
            let files = try FileManager.default.contentsOfDirectory(atPath: bundle.path)
            #expect(!files.contains("secret.ndjson"))
        }
    }

    /// An index whose mapping turns `_source` off gives only the ids.
    @Test func documentsWithoutFieldsAreNamedAsMissing() async throws {
        let source = CollectionStore(["logs": .init(documents: [.object([("_id", .string("1"))])])])
        try await withBundle(of: source, kind: .search) { bundle in
            let details = try #require(DataSourceBackupService.details(of: bundle))
            #expect(details.state == .incomplete && details.missing.first?.name.contains("logs") == true)
            let store = CollectionStore()
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false, kind: .search), from: bundle, presenter: nil
            )
            #expect(result.documents == 0 && result.failed == 0)
            #expect(await store.collections["logs"]?.documents == [])
        }
    }

    /// A view has no documents of its own.
    @Test func aViewIsKeptAsOne() async throws {
        let definition = BerryDocument.object([("type", .string("view"))])
        let source = CollectionStore(["recent": .init(definition: definition, documents: [Self.ann])])
        try await withBundle(of: source) { bundle in
            let store = CollectionStore()
            try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false), from: bundle, presenter: nil
            )
            #expect(await store.collections == ["recent": .init(definition: definition)])
        }
    }

    @Test func whatIsThereIsSkippedUntilTheUserChooses() async throws {
        try await withBundle { bundle in
            let store = CollectionStore(["users": .init(), "other": .init()])
            var choices = try await BundleRestoreChoices(of: bundle, for: GateTestSessions.dataSource(store, isProduction: false))
            #expect(choices.entries.map(\.name) == ["empty", "users"])
            #expect(choices.existing == ["users"] && choices.common == .skip)
            #expect(choices.choices == ["users": .skip, "empty": .skip])
            #expect(choices.restoresAny && choices.confirmation == nil && choices.note == nil)
            choices.choose(.replace)
            let replacing = try #require(choices.confirmation)
            #expect(replacing.contains("users") && !replacing.contains("empty"))
            #expect(choices.choices == ["users": .replace, "empty": .skip])
            var search = BundleRestoreChoices(kind: .search, entries: choices.entries, existing: ["users"])
            search.choose(.replace)
            #expect(search.confirmation?.contains(replacing) == true && search.confirmation != replacing)
            choices.choose(.add)
            #expect(choices.confirmation != nil && choices.confirmation != replacing)
        }
    }

    @Test(arguments: [DataSourceKind.document, .vector, .search])
    func aBundleOfAnEarlierVersionSaysWhatItLacks(kind: DataSourceKind) {
        let old = BundleRestoreChoices(kind: kind, entries: [.init(name: "users")], existing: ["users"])
        #expect(old.note != nil && !old.restoresAny)
        #expect((old.note?.contains("named or sparse") == true) == (kind == .vector))
    }
}

@MainActor
@Suite("Pictures of a restore of collections", .enabled(if: ViewSnapshot.folder != nil))
struct BundleRestorePictures {
    @Test func sheet() async throws {
        func entry(_ name: String, _ documents: Int?, isOld: Bool = false) -> DataSourceBackupService.Entry {
            var entry = DataSourceBackupService.Entry(name: name)
            entry.documents = documents
            entry.definition = isOld ? nil : "{}"
            return entry
        }
        let names = ["customers", "orders", "order_lines", "sessions", "a_collection_with_a_rather_long_name_for_events_of_2026"]
        var mixed = BundleRestoreChoices(
            kind: .document, entries: names.enumerated().map { entry($1, 1_200 * ($0 + 1)) },
            missing: [
                .init(name: "salaries", reason: "Query failed: not authorized on shop to execute command"),
                .init(name: "customers", part: .documents, reason: "Query failed: not authorized on shop to execute command"),
            ],
            existing: ["customers", "orders", "a_collection_with_a_rather_long_name_for_events_of_2026"]
        )
        mixed.choices["orders"] = .replace
        let old = BundleRestoreChoices(kind: .vector, entries: [entry("images", nil, isOld: true)], existing: ["images"])
        let fresh = BundleRestoreChoices(kind: .search, entries: names.map { entry($0, 10) }, existing: [])
        var search = BundleRestoreChoices(
            kind: .search, entries: names.map { entry($0, 10) },
            missing: [.init(name: "orders", part: .documents, reason: L("The index does not keep the fields of its documents (_source is off)."))],
            existing: Set(names)
        )
        search.choose(.replace)
        for (name, bundle) in [("mixed", mixed), ("old", old), ("new", fresh), ("search", search)] {
            try await ViewSnapshot.write(
                "restore-collections-\(name)", size: CGSize(width: 540, height: 600),
                RestoreDumpSheet(session: nil, dataSourceSession: nil, running: RunningWorkList(), bundle: bundle, onDismiss: {})
            )
        }
    }
}
