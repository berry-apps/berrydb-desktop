import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import Foundation
import SQLite3
import Testing

@testable import BerryUI

/// The sample database file and the profile that opens it. Every test works
/// in a temporary data folder and store.
@MainActor
@Suite("Sample database", .serialized)
struct SampleDatabaseTests {
    private let store = TemporaryStoreFile()

    private func makeDataDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SampleDatabaseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Every row of `sql`, each column rendered as text.
    private func rows(_ sql: String, in url: URL) throws -> [[String]] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw SampleDatabase.BuildError(message: "open failed")
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SampleDatabase.BuildError(message: String(cString: sqlite3_errmsg(db)))
        }
        var result: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "NULL"
            })
        }
        return result
    }

    private func count(_ table: String, in url: URL) throws -> Int {
        Int(try rows("SELECT count(*) FROM \(table)", in: url)[0][0]) ?? -1
    }

    /// The schema and every row of every table, in a fixed order.
    private func dump(_ url: URL) throws -> [[String]] {
        var all = try rows("SELECT type, name, sql FROM sqlite_master ORDER BY type, name", in: url)
        for table in ["customers", "products", "orders", "order_items"] {
            all += try rows("SELECT * FROM \(table) ORDER BY id", in: url)
        }
        all += try rows("SELECT * FROM product_revenue ORDER BY product_id", in: url)
        return all
    }

    @Test func theBundledScriptBuildsAValidStore() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)

        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())

        #expect(url.lastPathComponent == "BerryDB Sample.sqlite")
        #expect(url.deletingLastPathComponent().lastPathComponent == "Samples")
        #expect(try rows("PRAGMA quick_check", in: url) == [["ok"]])
        #expect(try rows("PRAGMA foreign_key_check", in: url).isEmpty)
        let objects = try rows(
            "SELECT type, name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name", in: url
        )
        #expect(objects.filter { $0[0] == "table" }.map { $0[1] } == ["customers", "order_items", "orders", "products"])
        #expect(objects.filter { $0[0] == "view" }.map { $0[1] } == ["product_revenue"])
        #expect(objects.filter { $0[0] == "index" }.count >= 2)
        #expect(try count("customers", in: url) == 40)
        #expect(try count("products", in: url) == 24)
        #expect(try count("orders", in: url) == 120)
        #expect(try count("order_items", in: url) == 300)
        let statuses = try rows("SELECT DISTINCT status FROM orders ORDER BY status", in: url).map { $0[0] }
        #expect(statuses == ["cancelled", "delivered", "pending", "shipped"])
        #expect(try rows("SELECT email FROM customers WHERE email NOT LIKE '%@example.com'", in: url).isEmpty)
        #expect(try count("product_revenue", in: url) > 0)
        // Only the final file is left in the folder: no temporary build file
        // and no rollback journal.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(leftovers == ["BerryDB Sample.sqlite"])
    }

    @Test func twoBuildsHoldTheSameSchemaAndRows() throws {
        let first = try makeDataDirectory()
        let second = try makeDataDirectory()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let script = try SampleDatabase.script()
        try SampleDatabase.ensureFile(at: SampleDatabase.fileURL(in: first), script: script)
        try SampleDatabase.ensureFile(at: SampleDatabase.fileURL(in: second), script: script)

        let firstDump = try dump(SampleDatabase.fileURL(in: first))
        #expect(firstDump.count > 400)
        #expect(firstDump == (try dump(SampleDatabase.fileURL(in: second))))
    }

    @Test func anExistingFileIsKept() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let edited = Data("changed by the user".utf8)
        try edited.write(to: url)

        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())

        #expect(try Data(contentsOf: url) == edited)
    }

    @Test func aFailingScriptLeavesNoFile() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)

        #expect(throws: SampleDatabase.BuildError.self) {
            try SampleDatabase.ensureFile(at: url, script: "CREATE TABLE t (id INTEGER); INSERT INTO missing VALUES (1);")
        }

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(leftovers.isEmpty)
    }

    @Test func theProfileIsCreatedOnceAndReused() throws {
        defer { store.remove() }
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)
        let viewModel = try WorkspaceViewModel(storePath: store.path)

        let created = try #require(viewModel.sampleDatabaseProfile(at: url))
        let reused = try #require(viewModel.sampleDatabaseProfile(at: url))

        #expect(reused.id == created.id)
        #expect(viewModel.profiles.count == 1)
        #expect(created.driver == .sqlite)
        #expect(created.name == L("Sample Database"))
        #expect(created.filePath == url.path)
        #expect(created.fileBookmark == nil)
    }

    @Test func aProfileSavedWithTheResolvedPathIsReused() throws {
        defer { store.remove() }
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)
        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        let existing = ConnectionProfile(
            driverID: "sqlite", name: "Renamed by hand", filePath: url.resolvingSymlinksInPath().path
        )
        viewModel.save(profile: existing, secrets: .init())

        let found = try #require(viewModel.sampleDatabaseProfile(at: url))

        #expect(found.id == existing.id)
        #expect(viewModel.profiles.count == 1)
    }

    @Test func openingTheSampleConnectsAndSecondOpenReusesTheProfile() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try WorkspaceViewModel(storePath: store.path)

        await viewModel.openSampleDatabase(dataDirectory: directory)

        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.session != nil)
        #expect(viewModel.isConnecting == false)
        let profile = try #require(viewModel.profiles.first)
        #expect(viewModel.activeProfileID == profile.id)
        #expect(Set(viewModel.objects.map(\.name)).isSuperset(of: ["customers", "orders", "order_items", "products"]))

        viewModel.disconnect()
        await viewModel.openSampleDatabase(dataDirectory: directory)

        #expect(viewModel.profiles.count == 1)
        #expect(viewModel.activeProfileID == profile.id)
        #expect(viewModel.session != nil)
        viewModel.disconnect()
    }
}
