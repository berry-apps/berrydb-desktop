import Foundation
import Synchronization
import Testing

@testable import BerryDriverSQLite

@Suite("SQLite related items")
struct SQLiteRelatedItemsTests {
    /// Records every call a registrar receives, by the side file the
    /// presenter stands for.
    private final class Recorder: Sendable {
        let events = Mutex<[String]>([])

        var registrar: SQLiteRelatedItems.Registrar {
            SQLiteRelatedItems.Registrar(
                add: { [self] in record("add", $0) },
                claim: { [self] in record("claim", $0) },
                remove: { [self] in record("remove", $0) })
        }

        private func record(_ call: String, _ presenter: NSFilePresenter) {
            let name = presenter.presentedItemURL?.lastPathComponent ?? "?"
            events.withLock { $0.append("\(call) \(name)") }
        }
    }

    @Test func eachSideFileIsPresentedWithTheDatabaseAsItsPrimaryItem() throws {
        let path = NSTemporaryDirectory() + "related/data.db"
        let items = try #require(SQLiteRelatedItems(databasePath: path, registrar: Recorder().registrar))

        #expect(items.presenters.map(\.presentedItemURL?.path) == [path + "-wal", path + "-shm", path + "-journal"])
        #expect(items.presenters.allSatisfy { $0.primaryPresentedItemURL?.path == path })
    }

    /// Registration alone does not let a sandboxed process create the side
    /// file; the coordinated read through each presenter does. So every
    /// presenter is registered, then claimed, before the database opens.
    @Test func everyPresenterIsRegisteredThenClaimed() throws {
        let recorder = Recorder()
        _ = try #require(SQLiteRelatedItems(databasePath: NSTemporaryDirectory() + "related/data.db", registrar: recorder.registrar))

        #expect(recorder.events.withLock { $0 } == [
            "add data.db-wal", "claim data.db-wal",
            "add data.db-shm", "claim data.db-shm",
            "add data.db-journal", "claim data.db-journal",
        ])
    }

    @Test func removingUnregistersEachPresenterOnce() throws {
        let recorder = Recorder()
        let items = try #require(SQLiteRelatedItems(databasePath: NSTemporaryDirectory() + "related/data.db", registrar: recorder.registrar))
        recorder.events.withLock { $0.removeAll() }

        items.remove()
        items.remove()

        #expect(recorder.events.withLock { $0 } == [
            "remove data.db-wal", "remove data.db-shm", "remove data.db-journal",
        ])
    }

    @Test(arguments: ["", ":memory:"])
    func aDatabaseWithoutAFileHasNoRelatedItems(path: String) {
        let recorder = Recorder()

        #expect(SQLiteRelatedItems(databasePath: path, registrar: recorder.registrar) == nil)
        #expect(recorder.events.withLock { $0 }.isEmpty)
    }

    // MARK: - With a connection

    private func presented(for path: String) -> [String] {
        NSFileCoordinator.filePresenters
            .filter { ($0.primaryPresentedItemURL ?? nil)?.path == path }
            .compactMap { $0.presentedItemURL?.lastPathComponent }
            .sorted()
    }

    @Test func aConnectionPresentsTheSideFilesUntilItCloses() async throws {
        let path = NSTemporaryDirectory() + "berrydb-related-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer {
            for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        let name = (path as NSString).lastPathComponent

        let connection = try SQLiteConnection(path: path)
        #expect(presented(for: path) == [name + "-journal", name + "-shm", name + "-wal"])

        await connection.close()
        #expect(presented(for: path).isEmpty)
    }

    @Test func aConnectionDroppedWithoutClosingUnregistersItsPresenters() throws {
        let path = NSTemporaryDirectory() + "berrydb-related-dropped-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer {
            for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }

        do {
            let connection = try SQLiteConnection(path: path)
            #expect(presented(for: path).count == 3)
            _ = connection
        }

        #expect(presented(for: path).isEmpty)
    }

    @Test func aFailedOpenLeavesNothingPresented() throws {
        let path = NSTemporaryDirectory() + "berrydb-related-missing-\(UUID().uuidString)/none.sqlite"

        #expect(throws: (any Error).self) { try SQLiteConnection(path: path) }
        #expect(presented(for: path).isEmpty)
    }
}
