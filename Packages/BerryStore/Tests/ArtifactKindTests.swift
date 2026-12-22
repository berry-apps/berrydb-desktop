import Foundation
import GRDB
import Testing

@testable import BerryStore

/// A newer build can write artifact kinds this one does not know, and the
/// user can go back to this one afterwards, so an unknown kind must neither
/// hide the rest of the list nor be lost when its artifact is saved again.
@Suite("Artifact kinds from a newer build")
struct ArtifactKindTests {
    /// Writes the row a build that knows `kind` would have written.
    private func insert(kind: String, title: String, profileID: UUID, into store: BerryStore) throws -> UUID {
        let id = UUID()
        try #require(store.dbWriter).write { db in
            try db.execute(
                sql: """
                    INSERT INTO artifact (id, profileID, kind, title, createdAt, updatedAt)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [id, profileID, kind, title, Date(), Date()]
            )
        }
        return id
    }

    /// The `kind` column as stored, without going through `Artifact`.
    private func storedKind(of id: UUID, in store: BerryStore) throws -> String? {
        try #require(store.dbWriter).read { db in
            try String.fetchOne(db, sql: "SELECT kind FROM artifact WHERE id = ?", arguments: [id])
        }
    }

    @Test func artifactListLoadsWhenOneRowHasUnknownKind() throws {
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        try store.saveArtifact(Artifact(profileID: profileID, kind: .editorTab, title: "Known"))
        let id = try insert(kind: "diagram", title: "Newer", profileID: profileID, into: store)

        let artifacts = try store.artifacts(profileID: profileID)

        #expect(Set(artifacts.map(\.title)) == ["Known", "Newer"])
        #expect(artifacts.first { $0.id == id }?.kind == .unknown("diagram"))
        #expect(try store.artifact(id: id)?.kind == .unknown("diagram"))
    }

    @Test func savingUnknownKindArtifactKeepsRawKind() throws {
        let store = try BerryStore(path: ":memory:")
        let id = try insert(kind: "diagram", title: "Newer", profileID: UUID(), into: store)

        var artifact = try #require(try store.artifact(id: id))
        artifact.title = "Renamed"
        try store.saveArtifact(artifact)

        #expect(try store.artifact(id: id)?.title == "Renamed")
        #expect(try storedKind(of: id, in: store) == "diagram")
    }

    /// Chat messages keep their artifact links as JSON with the kind as a
    /// plain string, so that form has to survive both ways too.
    @Test func unknownKindDecodesAndReencodesRawValue() throws {
        let json = Data(#"["diagram","editorTab"]"#.utf8)

        let kinds = try JSONDecoder().decode([Artifact.Kind].self, from: json)

        #expect(kinds == [.unknown("diagram"), .editorTab])
        #expect(try JSONEncoder().encode(kinds) == json)
        #expect(!kinds[0].isKnown)
        #expect(kinds[1].isKnown)
    }

    /// The stored text of every kind released so far. A kind whose text
    /// changed would come back as unknown and could no longer be opened.
    @Test(arguments: [
        ("editorTab", Artifact.Kind.editorTab), ("mongoShell", .mongoShell), ("qdrantQuery", .qdrantQuery),
        ("elasticsearchQuery", .elasticsearchQuery), ("table", .table), ("view", .view), ("trigger", .trigger),
        ("function", .function), ("other", .other),
    ])
    func knownKindsKeepTheirStoredText(raw: String, kind: Artifact.Kind) throws {
        #expect(Artifact.Kind(rawValue: raw) == kind)
        #expect(kind.rawValue == raw)
        #expect(kind.isKnown)

        let store = try BerryStore(path: ":memory:")
        let artifact = Artifact(profileID: UUID(), kind: kind, title: raw)
        try store.saveArtifact(artifact)
        #expect(try storedKind(of: artifact.id, in: store) == raw)
        #expect(try store.artifact(id: artifact.id)?.kind == kind)
    }
}
