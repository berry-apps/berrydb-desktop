import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Saved diagrams in the store")
struct SavedDiagramTests {
    private func store(_ profiles: ConnectionProfile...) throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        for profile in profiles { try store.save(profile) }
        return store
    }

    private func profile(_ name: String) -> ConnectionProfile { ConnectionProfile(driverID: "sqlite", name: name) }

    private func diagram(_ name: String, of profile: ConnectionProfile) -> SavedDiagram {
        SavedDiagram(profileID: profile.id, name: name, database: "shop", content: Data(name.utf8))
    }

    @Test func aConnectionHasItsOwnDiagramsByName() throws {
        let (one, two) = (profile("one"), profile("two"))
        let store = try self.store(one, two)
        for name in ["Orders 10", "Orders 9", "billing"] { try store.addDiagram(diagram(name, of: one)) }
        try store.addDiagram(diagram("other", of: two))
        #expect(try store.savedDiagrams(profileID: one.id).map(\.name) == ["billing", "Orders 9", "Orders 10"])
        #expect(try store.savedDiagrams(profileID: two.id).map(\.name) == ["other"])
    }

    @Test func aDeletedDiagramDoesNotComeBack() throws {
        let one = profile("one")
        let store = try self.store(one)
        let diagram = self.diagram("a", of: one)
        try store.addDiagram(diagram)
        try store.renameDiagram(id: diagram.id, to: "b")
        #expect(try store.updateDiagram(id: diagram.id, database: "shop 2", content: Data("new".utf8)))
        let read = try #require(try store.savedDiagram(id: diagram.id))
        #expect(read.name == "b" && read.database == "shop 2" && read.content == Data("new".utf8))
        try store.deleteDiagram(id: diagram.id)
        #expect(try !store.updateDiagram(id: diagram.id, database: "shop", content: Data()))
        #expect(try store.savedDiagram(id: diagram.id) == nil)
    }

    @Test func diagramsStayWhenTheConnectionChangesAndGoWithIt() throws {
        var one = profile("one")
        let two = profile("two")
        let store = try self.store(one, two)
        try store.addDiagram(diagram("a", of: one))
        try store.addDiagram(diagram("b", of: two))
        one.name = "renamed"
        one.host = "db.example.com"
        try store.save(one)
        #expect(try store.savedDiagrams(profileID: one.id).map(\.name) == ["a"])
        try store.deleteProfile(id: one.id)
        #expect(try store.savedDiagrams(profileID: one.id).isEmpty)
        #expect(try store.savedDiagrams(profileID: two.id).map(\.name) == ["b"])
    }

    /// A store of version 1.2.2, whose last migration this is, opens with its
    /// connections.
    @Test func aStoreOfAnEarlierVersionGetsTheTable() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(path: ":memory:", configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v38-file-bookmarks")
        let id = UUID()
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO connection_profile (id, name, driverID, createdAt) VALUES (?, 'kept', 'sqlite', ?)",
                arguments: [id, Date()]
            )
        }
        try BerryStore.migrator.migrate(queue)
        let diagram = SavedDiagram(profileID: id, name: "a", database: "shop", content: Data())
        try queue.write { try diagram.insert($0) }
        #expect(try queue.read { try String.fetchAll($0, sql: "SELECT name FROM connection_profile") } == ["kept"])
        #expect(try queue.read { try SavedDiagram.fetchCount($0) } == 1)
    }
}
