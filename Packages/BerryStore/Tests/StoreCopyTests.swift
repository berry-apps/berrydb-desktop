@testable import BerryStore
import Foundation
import GRDB
import Testing

/// The copy the data folder migration makes of the store. Every file is in
/// a throwaway folder.
@Suite("Store copy")
struct StoreCopyTests {
    private final class Folder {
        let url: URL

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("berrydb-store-copy-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    /// Not a read-only open: the system SQLite refuses one on a WAL-mode
    /// file with no `-shm` beside it.
    private static func rowCount(at url: URL) throws -> Int {
        let queue = try DatabaseQueue(path: url.path)
        defer { try? queue.close() }
        return try queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM item") ?? -1 }
    }

    /// Rows committed but not yet checkpointed live only in the -wal file.
    /// The copy holds them, and is one file with no sidecars, so renaming it
    /// into place moves the whole database.
    @Test func copyHoldsRowsStillInTheWriteAheadLog() throws {
        let folder = try Folder()
        let source = folder.url.appendingPathComponent("store.sqlite")
        let destination = folder.url.appendingPathComponent("copy.sqlite")
        let pool = try DatabasePool(path: source.path)
        defer { try? pool.close() }
        try pool.write { db in
            try db.execute(sql: "CREATE TABLE item(id INTEGER PRIMARY KEY, name TEXT)")
            for index in 0..<50 { try db.execute(sql: "INSERT INTO item(name) VALUES (?)", arguments: ["\(index)"]) }
        }
        let walSize = (try FileManager.default.attributesOfItem(atPath: source.path + "-wal")[.size] as? NSNumber)?.intValue
        #expect((walSize ?? 0) > 0)
        try BerryStore.copyStore(from: source, to: destination)

        for suffix in ["-wal", "-shm", "-journal"] {
            #expect(!FileManager.default.fileExists(atPath: destination.path + suffix), "\(suffix) left beside the copy")
        }
        #expect(try Self.rowCount(at: destination) == 50)
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM item") } == 50)
    }

    /// The copy reads the source and never writes to it, so an older build
    /// still finds its store as it left it.
    @Test func copyDoesNotChangeTheSource() throws {
        let folder = try Folder()
        let source = folder.url.appendingPathComponent("store.sqlite")
        let destination = folder.url.appendingPathComponent("copy.sqlite")
        let pool = try DatabasePool(path: source.path)
        try pool.write { db in
            try db.execute(sql: "CREATE TABLE item(id INTEGER PRIMARY KEY)")
            try db.execute(sql: "INSERT INTO item DEFAULT VALUES")
            try db.execute(sql: "PRAGMA user_version = 7")
        }
        try pool.close()
        let schema = try DatabaseQueue(path: source.path).read {
            try String.fetchAll($0, sql: "SELECT sql FROM sqlite_master ORDER BY name")
        }

        try BerryStore.copyStore(from: source, to: destination)

        let after = try DatabaseQueue(path: source.path)
        defer { try? after.close() }
        let (schemaAfter, version, rows) = try after.read { db in
            (
                try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master ORDER BY name"),
                try Int.fetchOne(db, sql: "PRAGMA user_version"),
                try Int.fetchOne(db, sql: "SELECT count(*) FROM item")
            )
        }
        #expect(schemaAfter == schema)
        #expect(version == 7)
        #expect(rows == 1)
    }

    @Test func copyOfAClosedStore() throws {
        let folder = try Folder()
        let source = folder.url.appendingPathComponent("store.sqlite")
        let destination = folder.url.appendingPathComponent("copy.sqlite")
        let pool = try DatabasePool(path: source.path)
        try pool.write { db in
            try db.execute(sql: "CREATE TABLE item(id INTEGER PRIMARY KEY)")
            try db.execute(sql: "INSERT INTO item DEFAULT VALUES")
        }
        try pool.close()

        try BerryStore.copyStore(from: source, to: destination)

        #expect(!FileManager.default.fileExists(atPath: destination.path + "-wal"))
        #expect(try Self.rowCount(at: destination) == 1)
    }

    /// The copy opens with the app's migrator like any store.
    @Test func copiedStoreOpens() throws {
        let folder = try Folder()
        let source = folder.url.appendingPathComponent("store.sqlite")
        let destination = folder.url.appendingPathComponent("copy.sqlite")
        _ = try BerryStore(path: source.path)

        try BerryStore.copyStore(from: source, to: destination)

        #expect(FileManager.default.fileExists(atPath: destination.path))
        _ = try BerryStore(path: destination.path)
    }
}
