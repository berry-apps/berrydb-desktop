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

    /// A file coordination call that never returns must not hold up the
    /// open: the registration gives up at the deadline, later ones are
    /// skipped, and removal does not wait. Once the stuck call returns,
    /// registrations go through again.
    @Test func aStalledRegistrationGivesUpAtTheDeadline() throws {
        /// A class, so the escaping `claim` closure can share the count.
        final class Claims: Sendable {
            let count = Mutex(0)
        }
        let release = DispatchSemaphore(value: 0)
        let claims = Claims()
        let registrar = SQLiteRelatedItems.Registrar(
            add: { _ in },
            claim: { _ in
                let first = claims.count.withLock { count in
                    count += 1
                    return count == 1
                }
                if first { release.wait() }
            },
            remove: { _ in },
            deadline: .milliseconds(200))
        let clock = ContinuousClock()
        let path = NSTemporaryDirectory() + "related/data.db"

        let start = clock.now
        let stalled = try #require(SQLiteRelatedItems(databasePath: path, registrar: registrar))
        let skipped = try #require(SQLiteRelatedItems(databasePath: path, registrar: registrar))
        stalled.remove()
        skipped.remove()
        #expect(clock.now - start < .seconds(5))
        #expect(claims.count.withLock { $0 } == 1)

        // The released registration finishes on the registrar's queue, so
        // retry until a new one is claimed, bounded so a regression fails.
        release.signal()
        let recovered = clock.now + .seconds(5)
        while claims.count.withLock({ $0 }) <= SQLiteRelatedItems.suffixes.count, clock.now < recovered {
            SQLiteRelatedItems(databasePath: path, registrar: registrar)?.remove()
        }
        #expect(claims.count.withLock { $0 } > SQLiteRelatedItems.suffixes.count)
    }

    @Test(arguments: ["", ":memory:"])
    func aDatabaseWithoutAFileHasNoRelatedItems(path: String) {
        let recorder = Recorder()

        #expect(SQLiteRelatedItems(databasePath: path, registrar: recorder.registrar) == nil)
        #expect(recorder.events.withLock { $0 }.isEmpty)
    }

    /// The test process runs outside the App Sandbox, where the presenters
    /// grant nothing and are not registered.
    @Test func outsideTheSandboxNoRegistrarIsUsed() {
        #expect(SQLiteRelatedItems.Registrar.sandboxed == nil)
    }

    // MARK: - With a connection

    private func temporaryDatabase(_ label: String) -> String {
        let path = NSTemporaryDirectory() + "berrydb-related-\(label)-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        return path
    }

    private func removeDatabase(_ path: String) {
        for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: path + suffix) }
    }

    private func names(_ calls: [String], _ call: String) -> [String] {
        calls.filter { $0.hasPrefix(call + " ") }.map { String($0.dropFirst(call.count + 1)) }.sorted()
    }

    @Test func aConnectionPresentsTheSideFilesUntilItCloses() async throws {
        let path = temporaryDatabase("open")
        defer { removeDatabase(path) }
        let name = (path as NSString).lastPathComponent
        let recorder = Recorder()

        let connection = try SQLiteConnection(path: path, registrar: recorder.registrar)
        let opened = recorder.events.withLock { $0 }
        #expect(names(opened, "claim") == [name + "-journal", name + "-shm", name + "-wal"])
        #expect(names(opened, "remove").isEmpty)

        await connection.close()
        #expect(names(recorder.events.withLock { $0 }, "remove") == [name + "-journal", name + "-shm", name + "-wal"])
    }

    @Test func aConnectionDroppedWithoutClosingUnregistersItsPresenters() throws {
        let path = temporaryDatabase("dropped")
        defer { removeDatabase(path) }
        let recorder = Recorder()

        do {
            let connection = try SQLiteConnection(path: path, registrar: recorder.registrar)
            #expect(names(recorder.events.withLock { $0 }, "remove").isEmpty)
            _ = connection
        }

        #expect(names(recorder.events.withLock { $0 }, "remove").count == 3)
    }

    @Test func aFailedOpenLeavesNothingPresented() throws {
        let path = NSTemporaryDirectory() + "berrydb-related-missing-\(UUID().uuidString)/none.sqlite"
        let recorder = Recorder()

        #expect(throws: (any Error).self) { try SQLiteConnection(path: path, registrar: recorder.registrar) }
        let calls = recorder.events.withLock { $0 }
        #expect(names(calls, "add") == names(calls, "remove"))
    }

    /// Several databases presented at once through the system file
    /// coordinator must all finish, which also exercises the Foundation
    /// calls the sandboxed app makes. When every thread registered and
    /// claimed its presenters directly, this test failed in 5 of 5 runs on
    /// macOS 27.2: all eight workers were still blocked in Foundation after
    /// 30 seconds. The registrar's deadline is longer than that wait, so a
    /// stall fails the test instead of being absorbed by the deadline. The
    /// workers are plain threads, not tasks, so a hang blocks only them and
    /// the bounded wait still fails the test instead of stalling the
    /// cooperative pool.
    @Test func concurrentRegistrationsAllFinish() throws {
        let workers = 8
        let iterations = 20
        let system = SQLiteRelatedItems.Registrar.system
        let registrar = SQLiteRelatedItems.Registrar(
            add: system.add, claim: system.claim, remove: system.remove, deadline: .seconds(60))
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("berrydb-related-concurrent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let finished = DispatchSemaphore(value: 0)
        for worker in 0..<workers {
            let path = directory.appendingPathComponent("\(worker).sqlite").path
            FileManager.default.createFile(atPath: path, contents: nil)
            Thread {
                for _ in 0..<iterations {
                    SQLiteRelatedItems(databasePath: path, registrar: registrar)?.remove()
                }
                finished.signal()
            }.start()
        }

        var completed = 0
        let deadline = DispatchTime.now() + .seconds(30)
        while completed < workers, finished.wait(timeout: deadline) == .success {
            completed += 1
        }
        #expect(completed == workers, "\(workers - completed) of \(workers) workers were still blocked after 30 seconds")
    }
}
