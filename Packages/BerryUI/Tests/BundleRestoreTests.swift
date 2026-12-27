import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// A store that keeps collections with a definition and documents. It refuses
/// the settings of `refusing`, and lets nobody read `forbidden`, or only the
/// documents of `withoutSettings`. A document with a `reject` field is refused
/// too.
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

    /// What goes wrong with a collection that is no unfinished copy.
    enum Fault {
        /// A drop is carried out after the app has given up on the answer.
        case dropIsLate
        /// It is made, and the answer does not arrive.
        case createIsNotAnswered
        /// Another program has made one by that name since the drop.
        case nameIsTaken
        /// From the first document on nothing is answered.
        case goesAwayAtInsert
        /// The user may make a collection and not write to it.
        case forbidsInserts
        /// The gate of the app does not let a document through.
        case approvalEndsAtInsert
    }

    nonisolated let id = UUID()
    private(set) var collections: [String: Collection]
    private(set) var dropped: [String] = []
    /// The documents it was asked to take.
    private(set) var inserts = 0
    private let faults: Set<Fault>
    private let refusing: Set<String>
    private let forbidden: Set<String>
    private let withoutSettings: Set<String>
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
    /// Runs when a collection that is no unfinished copy is made.
    private var whenCreated: (@Sendable () -> Void)?

    init(
        _ collections: [String: Collection] = [:], refusing: Set<String> = [], forbidden: Set<String> = [],
        createsNothing: Bool = false, losesTheAnswer: Bool = false, staysSilent: Bool = false, isStoppedAtCreate: Bool = false,
        lacking: [String: RefusedSetting] = [:], withoutSettings: Set<String> = [], faults: Set<Fault> = []
    ) {
        self.withoutSettings = withoutSettings
        self.faults = faults
        self.staysSilent = staysSilent
        self.isStoppedAtCreate = isStoppedAtCreate
        self.lacking = lacking
        self.createsNothing = createsNothing
        self.losesTheAnswer = losesTheAnswer
        self.collections = collections
        self.refusing = refusing
        self.forbidden = forbidden
    }

    func runWhenCreated(_ body: @escaping @Sendable () -> Void) { whenCreated = body }

    private func has(_ fault: Fault, at collection: String) -> Bool {
        faults.contains(fault) && !collection.contains("-berry-restore-")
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
        if forbidden.union(withoutSettings).contains(collection) {
            throw DataSourceError.notAllowed("not allowed to read \(collection)")
        }
        return collections[collection]?.definition
    }

    func gaps(of collection: String, definition: BerryDocument) async throws -> [RefusedSetting] {
        lacking[collection].map { [$0] } ?? []
    }

    func create(_ collection: String, from definition: BerryDocument) async throws -> [RefusedSetting] {
        guard collections[collection] == nil else { throw DataSourceError.queryFailed("it exists") }
        if createsNothing { throw DataSourceError.queryFailed("too many collections") }
        if isStoppedAtCreate { withUnsafeCurrentTask { $0?.cancel() } }
        if has(.nameIsTaken, at: collection) {
            collections[collection] = Collection(definition: .object([("special", .bool(false))]))
            throw DataSourceError.queryFailed("it exists")
        }
        let taken = definition.fields.filter { !refusing.contains($0.0) }
        collections[collection] = Collection(definition: .object(taken))
        if !collection.contains("-berry-restore-") { whenCreated?() }
        if has(.createIsNotAnswered, at: collection) { throw DataSourceError.connectionLost("cut") }
        return definition.fields.filter { refusing.contains($0.0) }.map { RefusedSetting(name: $0.0, reason: "no such setting") }
    }

    func complete(_ collection: String, from definition: BerryDocument) async throws -> [RefusedSetting] {
        let hasDocuments = collections[collection]?.documents.isEmpty == false
        collections[collection]?.isFinished = hasDocuments
        return []
    }

    func replace(_ collection: String, with other: String) async throws {
        if has(.dropIsLate, at: collection) { throw DataSourceError.connectionLost("cut") }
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
            inserts += 1
            if faults.contains(.goesAwayAtInsert) { isSilent = true }
            if isSilent { throw DataSourceError.connectionLost("cut") }
            if faults.contains(.forbidsInserts) { throw DataSourceError.notAllowed("not allowed to write to \(name)") }
            if faults.contains(.approvalEndsAtInsert) { throw WriteNotApprovedError() }
            if document["reject"] != nil { throw DataSourceError.queryFailed("refused") }
            collections[name, default: Collection()].documents.append(document)
        case .dropCollection(let name):
            if has(.dropIsLate, at: name) { throw DataSourceError.connectionLost("cut") }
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

    /// The approval was given before the mode was turned on, and does not
    /// hold any more. The old collection is gone by then, so it is named.
    @Test func aConnectionThatBecomesReadOnlyMeanwhileGetsNoMoreDocuments() async throws {
        let source = CollectionStore(["users": .init(definition: Self.settings, documents: [Self.ann, Self.bob])])
        try await withBundle(of: source, kind: .search) { bundle in
            let store = CollectionStore(["users": .init(documents: [Self.bob])]), prompter = GateTestPrompter(.approve)
            let session = GateTestSessions.dataSource(store, kind: .search)
            let protection = session.liveProtection
            await store.runWhenCreated { protection.tighten(by: ConnectionProtection(isReadOnly: true)) }
            let result = try await DataSourceBackupService.restore(
                session: session, from: bundle, existing: ["users": .replace], presenter: prompter
            )
            #expect(session.protection.isReadOnly)
            #expect(await store.dropped.contains("users"))
            #expect(await store.inserts == 0)
            #expect(result.lost == ["users"] && result.documents == 0 && !result.isClean)
            #expect(result.failed == 0 && result.failures.isEmpty, "\(result.failures)")
            #expect(result.stopped == L("The protection of this connection was changed and no longer allows these writes."))
        }
    }

    /// Nothing is dropped before it is known that the new collection can be
    /// made.
    @Test func aCollectionThatCannotBeMadeAgainIsKept() async throws {
        let old = CollectionStore.Collection(documents: [Self.bob])
        try await withBundle(kind: .search) { bundle in
            let full = CollectionStore(["users": old, "empty": .init()], createsNothing: true)
            let refused = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(full, isProduction: false, kind: .search), from: bundle,
                existing: ["users": .replace, "empty": .skip], presenter: GateTestPrompter(.approve)
            )
            #expect(refused.failed == 1 && refused.lost.isEmpty)
            #expect(await full.collections["users"] == old)
        }
    }

    /// The indexes and settings that would be dropped are nowhere else. A
    /// bundle of an earlier version never has them, a new one has none where
    /// the user of the backup was not allowed to read them.
    @Test(arguments: [DataSourceKind.document, .vector, .search], [true, false])
    func aBundleWithoutTheSettingsReplacesNothing(kind: DataSourceKind, isOld: Bool) async throws {
        func restore(_ bundle: URL) async throws {
            let old = CollectionStore.Collection(definition: Self.settings, documents: [Self.bob]), store = CollectionStore(["users": old])
            let prompter = GateTestPrompter(.approve)
            let session = GateTestSessions.dataSource(store, isProduction: false, kind: kind)
            var choices = try await BundleRestoreChoices(of: bundle, for: session)
            let entry = try #require(choices.entries.first)
            #expect(choices.replaceProblem(of: entry) != nil)
            choices.choose(.replace)
            #expect(choices.choices == ["users": .skip] && choices.confirmation == nil)
            let result = try await DataSourceBackupService.restore(
                session: session, from: bundle, existing: ["users": .replace], presenter: prompter
            )
            #expect(result.failed == 1 && result.collections == 0 && result.lost.isEmpty)
            #expect(await store.collections == ["users": old])
            #expect(prompter.prompts.isEmpty)
        }
        guard isOld else {
            let source = CollectionStore(["users": .init(definition: Self.settings, documents: [Self.ann])], withoutSettings: ["users"])
            return try await withBundle(of: source, kind: kind, restore)
        }
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("berry-bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bundle) }
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let manifest = #"{"kind":"\#(kind.rawValue)","driver":"Test","createdAt":"","collections":[{"name":"users","vectorSize":3}]}"#
        try Data(manifest.utf8).write(to: bundle.appendingPathComponent("manifest.json"))
        try Data("{\"_id\":1}\n".utf8).write(to: bundle.appendingPathComponent("users.ndjson"))
        try await restore(bundle)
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
            let lost = "users, " + RefusedSetting.shardKey.name
            #expect(details.state == .incomplete && details.missing.first?.name == lost)
            let store = CollectionStore(["users": .init()])
            var choices = try await BundleRestoreChoices(of: bundle, for: GateTestSessions.dataSource(store, isProduction: false))
            let entry = try #require(choices.entries.first)
            #expect(choices.replaceProblem(of: entry) == nil)
            choices.choose(.add)
            #expect(choices.confirmation?.contains(lost) == false)
            choices.choose(.replace)
            #expect(choices.confirmation?.contains(lost) == true)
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

    /// The collection is there when the app asks, and gone a moment later.
    @Test(arguments: [DataSourceKind.document, .search])
    func aDropThatCanStillHappenIsNotCalledKept(kind: DataSourceKind) async throws {
        let source = CollectionStore(["users": .init(definition: Self.settings, documents: [Self.ann])])
        try await withBundle(of: source, kind: kind) { bundle in
            let old = CollectionStore.Collection(documents: [Self.bob]), store = CollectionStore(["users": old], faults: [.dropIsLate])
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false, kind: kind), from: bundle,
                existing: ["users": .replace], presenter: GateTestPrompter(.approve)
            )
            #expect(await store.collections == ["users": old])
            #expect(result.stopped?.contains("users") == true && result.collections == 0 && result.documents == 0)
            #expect(result.failures.isEmpty, "\(result.failures)")
        }
    }

    /// After the drop its documents are in the backup only, so they are not
    /// given up because one answer is missing.
    @Test func aCollectionWhoseCreationIsNotAnsweredIsFilled() async throws {
        let source = CollectionStore(["users": .init(definition: Self.settings, documents: [Self.ann])])
        try await withBundle(of: source, kind: .search) { bundle in
            let store = CollectionStore(["users": .init(documents: [Self.bob])], faults: [.createIsNotAnswered])
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false, kind: .search), from: bundle,
                existing: ["users": .replace], presenter: GateTestPrompter(.approve)
            )
            #expect(result == DataSourceBackupService.RestoreResult(collections: 1, documents: 1))
            #expect(await store.collections["users"]?.documents.count == 1)
        }
    }

    /// Elasticsearch makes an index by itself when a program writes to a name
    /// that has none.
    @Test func aCollectionThatAnotherProgramMadeIsNotFilled() async throws {
        let source = CollectionStore(["users": .init(definition: Self.settings, documents: [Self.ann])])
        try await withBundle(of: source, kind: .search) { bundle in
            let store = CollectionStore(["users": .init(documents: [Self.bob])], faults: [.nameIsTaken])
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false, kind: .search), from: bundle,
                existing: ["users": .replace], presenter: GateTestPrompter(.approve)
            )
            #expect(result.lost == ["users"] && result.failed == 1 && result.collections == 0)
            #expect(await store.inserts == 0)
        }
    }

    /// Each document that is left would fail as well, and without a server
    /// after a wait of its own.
    @Test(arguments: [DataSourceKind.document, .search])
    func aReasonThatHoldsForTheRestIsSaidOnce(kind: DataSourceKind) async throws {
        let full = CollectionStore.Collection(definition: Self.settings, documents: [Self.ann, Self.bob])
        let faults: [CollectionStore.Fault] = [.goesAwayAtInsert, .forbidsInserts, .approvalEndsAtInsert]
        let left = 1
        try await withBundle(of: CollectionStore(["users": full, "visits": full]), kind: kind) { bundle in
            for fault in faults {
                let store = CollectionStore(faults: [fault])
                let result = try await DataSourceBackupService.restore(
                    session: GateTestSessions.dataSource(store, isProduction: false, kind: kind), from: bundle, presenter: nil
                )
                #expect(await store.inserts == 1, "\(fault)")
                #expect(await Set(store.collections.keys) == ["users"], "\(fault)")
                #expect(result.failed == 0 && result.failures.isEmpty, "\(fault): \(result.failures)")
                let stopped = try #require(result.stopped)
                #expect(stopped.contains("users") && stopped.hasSuffix(L("Collections not started: \(left).")), "\(stopped)")
                #expect(!stopped.contains(WriteNotApprovedError().localizedDescription))
            }
        }
    }

    /// The second one would be dropped and not filled either.
    @Test(arguments: [DataSourceKind.document, .search])
    func noOtherCollectionIsDroppedWhenTheFirstMayNotBeFilled(kind: DataSourceKind) async throws {
        let new = CollectionStore.Collection(definition: Self.settings, documents: [Self.ann])
        try await withBundle(of: CollectionStore(["users": new, "visits": new]), kind: kind) { bundle in
            let old = CollectionStore.Collection(documents: [Self.bob])
            let store = CollectionStore(["users": old, "visits": old], faults: [.forbidsInserts])
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false, kind: kind), from: bundle,
                existing: ["users": .replace, "visits": .replace], presenter: GateTestPrompter(.approve)
            )
            #expect(await store.inserts == 1)
            #expect(await store.collections["visits"] == old)
            #expect(result.stopped != nil && result.failures.isEmpty, "\(result.failures)")
            // MongoDB fills the new one first.
            let lost: [String] = kind == .document ? [] : ["users"]
            #expect(result.lost == lost)
            if kind == .document { #expect(await store.collections["users"] == old) }
        }
    }

    /// A role can be for single collections, so each is tried once.
    @Test func aCollectionThatMayNotBeWrittenToIsNamedOnce() async throws {
        let full = CollectionStore.Collection(definition: Self.settings, documents: [Self.ann, Self.bob])
        try await withBundle(of: CollectionStore(["users": full, "visits": full])) { bundle in
            let store = CollectionStore(["users": .init(), "visits": .init()], faults: [.forbidsInserts])
            let result = try await DataSourceBackupService.restore(
                session: GateTestSessions.dataSource(store, isProduction: false), from: bundle,
                existing: ["users": .add, "visits": .add], presenter: nil
            )
            #expect(await store.inserts == 2)
            #expect(result.failures == ["users: not allowed to write to users", "visits: not allowed to write to visits"])
            #expect(result.stopped == nil && result.collections == 0 && result.failed == 2)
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

    @Test(arguments: [true, false])
    func documentsWithAnInfiniteNumberAreNamedAsChanged(isInfinite: Bool) async throws {
        let number = BerryDocument.array([.object([("a", .double(isInfinite ? -.infinity : 1.5))])])
        let source = CollectionStore(["logs": .init(documents: [.object([("_id", .string("1")), ("n", number)])])])
        try await withBundle(of: source, kind: .search) { bundle in
            let details = try #require(DataSourceBackupService.details(of: bundle))
            #expect((details.state == .incomplete) == isInfinite && details.missingCount == (isInfinite ? 1 : 0))
            let manifest = try String(contentsOf: bundle.appendingPathComponent("manifest.json"), encoding: .utf8)
            #expect(manifest.contains("\"documents\" : 1"), "it is in the bundle all the same")
        }
    }

    @Test func aBundleWithCountsOutOfRangeIsRestored() async throws {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("berry-bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bundle) }
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let entries = ["logs", "users"].map { #"{"name":"\#($0)","documents":\#(Int.max)}"# }.joined(separator: ",")
        let manifest = #"{"kind":"search","driver":"Test","createdAt":"","collections":[\#(entries)]}"#
        try Data(manifest.utf8).write(to: bundle.appendingPathComponent("manifest.json"))
        for name in ["logs", "users"] { try Data("{\"_id\":\"1\",\"a\":1}\n".utf8).write(to: bundle.appendingPathComponent("\(name).ndjson")) }
        let result = try await DataSourceBackupService.restore(
            session: GateTestSessions.dataSource(CollectionStore(), isProduction: false, kind: .search), from: bundle, presenter: nil
        )
        #expect(result.documents == 2 && result.failed == 0)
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

    /// The box names the first five, so the sixth does not change its text.
    @Test func theTickIsForTheChoicesItWasGivenFor() {
        let names = (1...7).map { "c\($0)" }
        let entries = names.map { DataSourceBackupService.Entry(name: $0, definition: "{}") }
        var choices = BundleRestoreChoices(kind: .search, entries: entries, existing: Set(names))
        #expect(!choices.isReady && !choices.dropsFirst)
        for name in names.dropLast() { choices.choices[name] = .add }
        choices.isAgreed = true
        #expect(choices.isReady)
        let text = choices.confirmation
        choices.choices["c6"] = .skip
        choices.choices["c7"] = .add
        #expect(choices.confirmation == text && !choices.isReady)
        choices.isAgreed = true
        choices.choose(.replace)
        #expect(!choices.isReady && choices.dropsFirst)
        let documents = BundleRestoreChoices(kind: .document, entries: entries, existing: Set(names))
        #expect(!documents.dropsFirst && documents.replaceText != choices.replaceText)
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
