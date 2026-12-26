import BerryCore
import BerryDataSourceKit
import BerryDriverElasticsearch
import BerryDriverKit
import BerryDriverMongo
import BerryDriverQdrant
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// Two connections change the same document. Only the servers say whether the
/// request made from the choices is taken, and what it leaves alone.
@MainActor
@Suite("Document conflicts on servers", .enabled(if: !(
    TestServer.mongoFamily.isEmpty && ElasticsearchTestServer.elasticsearchFamily.isEmpty && QdrantTestServer.qdrantFamily.isEmpty
)))
struct DocumentConflictServerTests {
    struct Target: Sendable, CustomTestStringConvertible {
        let kind: DataSourceKind
        let testDescription: String
        /// Where collections are removed, for Qdrant, whose driver has no
        /// write for that.
        var collections: URL?
        let connect: @Sendable () async throws -> any DataSourceConnection
    }

    nonisolated static var targets: [Target] {
        let mongo = TestServer.mongoFamily.map { server in
            Target(kind: .document, testDescription: server.label) {
                try await MongoDriver().connect(ConnectionConfig(
                    driver: .mongodb, name: "conflict", host: server.host, port: server.port, username: server.username,
                    password: server.password, database: server.database, tlsMode: .disable
                ))
            }
        }
        let elasticsearch = ElasticsearchTestServer.elasticsearchFamily.map { server in
            Target(kind: .search, testDescription: server.label) {
                try await ElasticsearchDriver().connect(ConnectionConfig(
                    driver: .elasticsearch, name: "conflict", host: server.host, port: server.port, tlsMode: .disable
                ))
            }
        }
        let qdrant = QdrantTestServer.qdrantFamily.map { server in
            Target(
                kind: .vector, testDescription: server.label,
                collections: URL(string: "http://\(server.host):\(server.port)/collections")
            ) {
                try await QdrantDriver().connect(ConnectionConfig(
                    driver: .qdrant, name: "conflict", host: server.host, port: server.port, tlsMode: .disable
                ))
            }
        }
        return mongo + elasticsearch + qdrant
    }

    /// One document, as two people have it open.
    private struct Shared {
        let kind: DataSourceKind
        let mine, other: any DataSourceConnection
        let here, there: CollectionTabState

        @MainActor
        func stored() async throws -> BerryDocument {
            let key = kind == .vector ? "id" : "_id"
            let id: BerryDocument = kind == .search ? .string("1") : .int(1)
            guard case .changedMeanwhile(let document) = await there.current(.object([(key, id)])) else {
                throw DataSourceError.queryFailed("the document is not there")
            }
            return document
        }

        /// The fields as the server has them.
        @MainActor
        func fields() async throws -> BerryDocument { DocumentEdit.fields(of: try await stored(), kind: kind) }

        /// The other person changes a field.
        @MainActor
        func change(_ name: String, to value: BerryDocument) async throws {
            let document = try await stored()
            let session = GateTestSessions.dataSource(other, kind: kind)
            let result = try await there.save(changing(document, name, to: value), opened: document) {
                await DataSourceWriteGate.apply($0, on: session, presenter: nil)
            }
            #expect(result == .saved)
        }

        private func changing(_ document: BerryDocument, _ name: String, to value: BerryDocument) -> BerryDocument {
            guard case .object(var parts) = document else { return document }
            if let part = DocumentEdit.fieldsPart(of: kind), let index = parts.firstIndex(where: { $0.0 == part }) {
                guard case .object(var fields) = parts[index].1 else { return document }
                if let field = fields.firstIndex(where: { $0.0 == name }) { fields[field].1 = value }
                parts[index].1 = .object(fields)
            } else if let field = parts.firstIndex(where: { $0.0 == name }) {
                parts[field].1 = value
            }
            return .object(parts)
        }
    }

    private func withDocument(_ target: Target, _ body: (Shared) async throws -> Void) async throws {
        let mine = try await target.connect(), other = try await target.connect()
        let ref = CollectionRef(name: "berry_conflict_\(UUID().uuidString.prefix(8).lowercased())")
        let fields: [(String, BerryDocument)] = [("name", .string("ann")), ("count", .int(1)), ("status", .string("new"))]
        let document: BerryDocument = switch target.kind {
        case .document: .object([("_id", .int(1))] + fields)
        case .search: .object([("_id", .string("1"))] + fields)
        case .vector: .object([("id", .int(1)), ("vector", .vector([3, 4])), ("payload", .object(fields))])
        }
        let shared = Shared(
            kind: target.kind, mine: mine, other: other,
            here: CollectionTabState(ref: ref, kind: target.kind, connection: mine),
            there: CollectionTabState(ref: ref, kind: target.kind, connection: other)
        )
        let result: Result<Void, any Error>
        do {
            if target.kind == .vector {
                let options = BerryDocument.object([("vectorSize", .int(2)), ("distance", .string("Dot"))])
                try await mine.createCollection(ref, options: options)
            }
            _ = try await mine.write(.insert(collection: ref.name, document: document))
            result = .success(try await body(shared))
        } catch {
            result = .failure(error)
        }
        // Each write is followed by a read of the page.
        await shared.here.buffer.waitUntilFinished()
        await shared.there.buffer.waitUntilFinished()
        if let collections = target.collections {
            var request = URLRequest(url: collections.appendingPathComponent(ref.name))
            request.httpMethod = "DELETE"
            _ = try? await URLSession.shared.data(for: request)
        } else {
            _ = try? await mine.write(.dropCollection(collection: ref.name))
        }
        await mine.close()
        await other.close()
        try result.get()
    }

    @Test(arguments: targets) func whatWasChosenIsSavedAndTheRestIsLeftAlone(_ target: Target) async throws {
        try await withDocument(target) { shared in
            let session = GateTestSessions.dataSource(shared.mine, kind: target.kind)
            let editor = DocumentEditor(try await shared.stored(), isNew: false, canWrite: true, collection: shared.here)
            @MainActor func save() async {
                await editor.save(on: session) { await DataSourceWriteGate.apply($0, on: session, presenter: $1) }
            }
            try enter("bob", for: "name", in: editor)
            try enter("paid", for: "status", in: editor)
            try await shared.change("name", to: .string("eve"))
            try await shared.change("count", to: .int(2))

            editor.startReview(on: session)
            await save()
            let conflict = try #require(editor.conflict)
            #expect(conflict.decisions.map(\.name) == ["name"])
            #expect(Set(conflict.others.map(\.name)) == ["count", "status"])
            editor.conflict?.choose(.mine, for: conflict.decisions[0].id)
            editor.reviewChoices(on: session)
            // Seen in the comparison, and not a part of the save.
            try await shared.change("count", to: .int(3))
            await save()
            #expect(editor.isFinished, "\(editor.message ?? "")")
            let saved = try await shared.fields()
            #expect(saved["name"] == .string("bob") && saved["status"] == .string("paid") && saved["count"] == .int(3))
        }
    }

    @Test(arguments: targets) func aFieldThatChangesAfterItWasChosenIsNotReplaced(_ target: Target) async throws {
        try await withDocument(target) { shared in
            let session = GateTestSessions.dataSource(shared.mine, kind: target.kind)
            let editor = DocumentEditor(try await shared.stored(), isNew: false, canWrite: true, collection: shared.here)
            try enter("bob", for: "name", in: editor)
            for name in ["eve", "zoe"] {
                if editor.conflict == nil { editor.startReview(on: session) } else {
                    editor.conflict?.chooseAll(.mine)
                    editor.reviewChoices(on: session)
                }
                try await shared.change("name", to: .string(name))
                await editor.save(on: session) { await DataSourceWriteGate.apply($0, on: session, presenter: $1) }
                #expect(editor.conflict?.openCount == 1 && !editor.isFinished)
                #expect(editor.conflict?.decisions.first?.texts.server == name)
            }
            #expect(try await shared.fields()["name"] == .string("zoe"))
        }
    }

    /// Answers yes after the other person has changed the document.
    private struct SlowAnswer: WritePrompter {
        let meanwhile: @MainActor @Sendable () async -> Void

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            await meanwhile()
            return .approved(typed: prompt.expectedTypedName)
        }
    }

    @Test(arguments: targets) func aDocumentThatChangesDuringTheQuestionIsNotDeleted(_ target: Target) async throws {
        try await withDocument(target) { shared in
            let session = GateTestSessions.dataSource(shared.mine, isProduction: true, kind: target.kind)
            @MainActor func delete(_ document: BerryDocument, meanwhile: @escaping @MainActor @Sendable () async -> Void) async {
                await shared.here.delete([document], askedBy: SlowAnswer(meanwhile: meanwhile)) {
                    await DataSourceWriteGate.apply($0, on: session, presenter: $1)
                }
            }
            let first = try await shared.stored()
            await delete(first) {
                do { try await shared.change("name", to: .string("eve")) } catch { Issue.record(error) }
            }
            #expect(shared.here.writeError != nil)
            #expect(try await shared.fields()["name"] == .string("eve"))

            let last = try await shared.stored()
            await delete(last) {}
            #expect(shared.here.writeError == nil)
            #expect(await shared.there.current(last) == .deletedMeanwhile)
        }
    }

    private func enter(_ text: String, for name: String, in editor: DocumentEditor) throws {
        var path: [Int] = []
        if let part = DocumentEdit.fieldsPart(of: editor.kind) { path = [try index(of: part, in: editor, at: [])] }
        path.append(try index(of: name, in: editor, at: path))
        #expect(editor.enter(text, at: path) == nil)
    }

    /// Where a field stands in the object at `path`.
    private func index(of name: String, in editor: DocumentEditor, at path: [Int]) throws -> Int {
        guard case .object(let fields)? = editor.document.value(at: path) else {
            throw DataSourceError.queryFailed("no object holds \(name)")
        }
        return try #require(fields.firstIndex { $0.0 == name }, "no field \(name)")
    }
}
