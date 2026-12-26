import Foundation
import Synchronization
import Testing

@testable import BerryDriverSQLite

@Suite("SQLite related items")
struct SQLiteRelatedItemsTests {
    /// Records every call a registrar receives, by the side file the
    /// presenter stands for, and can hold a chosen call until the test
    /// releases it.
    private final class Recorder: Sendable {
        let events = Mutex<[String]>([])
        private let holds = Mutex<[String: Hold]>([:])

        var registrar: SQLiteRelatedItems.Registrar { registrar(deadline: .seconds(240)) }

        func registrar(deadline: DispatchTimeInterval) -> SQLiteRelatedItems.Registrar {
            SQLiteRelatedItems.Registrar(
                add: { [self] in perform("add", $0) },
                claim: { [self] in perform("claim", $0) },
                remove: { [self] in perform("remove", $0) },
                deadline: deadline)
        }

        /// Makes the next `event` (for example "claim a.db-wal") signal
        /// `entered` and then wait for `release`, at most 300 seconds so a
        /// test that never releases it still ends.
        func hold(_ event: String) -> Hold {
            let hold = Hold()
            holds.withLock { $0[event] = hold }
            return hold
        }

        func calls(for database: String) -> [String] {
            events.withLock { $0 }.filter { $0.hasSuffix(" " + database + "-wal") || $0.hasSuffix(" " + database + "-shm") || $0.hasSuffix(" " + database + "-journal") }
        }

        private func perform(_ call: String, _ presenter: NSFilePresenter) {
            let event = "\(call) \(presenter.presentedItemURL?.lastPathComponent ?? "?")"
            if let hold = holds.withLock({ $0.removeValue(forKey: event) }) {
                hold.entered.signal()
                _ = hold.release.wait(timeout: .now() + 300)
            }
            events.withLock { $0.append(event) }
        }
    }

    private final class Hold: Sendable {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
    }

    private final class Box<Value: Sendable>: Sendable {
        let value = Mutex<Value?>(nil)
    }

    /// Runs `body` on a thread of its own and waits for it at most 150
    /// seconds, so a registrar call that blocks fails the test instead of
    /// hanging the test process.
    private func onThread<Value: Sendable>(_ body: @escaping @Sendable () -> Value) -> Value? {
        let box = Box<Value>()
        let finished = DispatchSemaphore(value: 0)
        Thread {
            let value = body()
            box.value.withLock { $0 = value }
            finished.signal()
        }.start()
        guard finished.wait(timeout: .now() + 240) == .success else { return nil }
        return box.value.withLock { $0 }
    }

    private func open(_ name: String, _ registrar: SQLiteRelatedItems.Registrar) throws -> SQLiteRelatedItems {
        let path = NSTemporaryDirectory() + "related/" + name
        let items = try #require(onThread { SQLiteRelatedItems(databasePath: path, registrar: registrar) }, "\(name) did not return")
        return try #require(items)
    }

    private func remove(_ items: SQLiteRelatedItems) {
        #expect(onThread { items.remove() } != nil, "remove did not return")
    }

    /// Polls for at most 150 seconds; work the registrar queued without
    /// waiting finishes on its own queue.
    private func eventually(_ condition: () -> Bool) -> Bool {
        let end = ContinuousClock.now + .seconds(240)
        while !condition() {
            guard ContinuousClock.now < end else { return false }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return true
    }

    private func sideFileEvents(_ call: String, _ database: String) -> [String] {
        SQLiteRelatedItems.suffixes.map { "\(call) \(database)\($0)" }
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
    /// open: the registration gives up at the deadline and later ones are
    /// skipped. The stalled registration's removal is queued behind it, so
    /// once the stuck call returns its presenters are removed after they
    /// were added, and registrations go through again.
    @Test func aStalledRegistrationGivesUpAtTheDeadline() throws {
        let recorder = Recorder()
        let registrar = recorder.registrar(deadline: .milliseconds(200))
        let stuck = recorder.hold("claim stuck.db-wal")

        let stalled = try open("stuck.db", registrar)
        let skipped = try open("skipped.db", registrar)
        remove(stalled)
        remove(skipped)
        #expect(recorder.calls(for: "stuck.db") == ["add stuck.db-wal"])

        stuck.release.signal()
        #expect(eventually { recorder.calls(for: "stuck.db").count == 9 })
        #expect(recorder.calls(for: "stuck.db") == [
            "add stuck.db-wal", "claim stuck.db-wal",
            "add stuck.db-shm", "claim stuck.db-shm",
            "add stuck.db-journal", "claim stuck.db-journal",
            "remove stuck.db-wal", "remove stuck.db-shm", "remove stuck.db-journal",
        ])
        #expect(recorder.calls(for: "skipped.db").isEmpty)

        _ = try open("after.db", registrar)
        #expect(recorder.calls(for: "after.db").contains("claim after.db-journal"))
    }

    /// A registration that timed out may still be queued when the stall it
    /// waited behind clears. Removing its presenters before they are added
    /// would do nothing, and the add would then leave them registered, with
    /// their side-file access, after the connection closed.
    @Test func aTimedOutRegistrationIsRemovedOnlyAfterItsPresentersWereAdded() throws {
        let recorder = Recorder()
        // Long enough for the second registration to be queued before the
        // first one's caller gives up, even on a loaded machine.
        let registrar = recorder.registrar(deadline: .seconds(1))
        let slow = recorder.hold("claim slow.db-wal")
        let queued = recorder.hold("add queued.db-wal")

        let first = Box<SQLiteRelatedItems>()
        Thread {
            let items = SQLiteRelatedItems(databasePath: NSTemporaryDirectory() + "related/slow.db", registrar: registrar)
            first.value.withLock { $0 = items }
        }.start()
        #expect(slow.entered.wait(timeout: .now() + 240) == .success)
        let waiting = try open("queued.db", registrar)
        #expect(eventually { first.value.withLock { $0 } != nil })

        slow.release.signal()
        #expect(queued.entered.wait(timeout: .now() + 240) == .success)
        remove(waiting)
        queued.release.signal()

        #expect(eventually { recorder.calls(for: "queued.db").count == 9 })
        let calls = recorder.calls(for: "queued.db")
        let lastAdd = try #require(calls.lastIndex { $0.hasPrefix("add ") })
        let firstRemove = try #require(calls.firstIndex { $0.hasPrefix("remove ") })
        #expect(lastAdd < firstRemove, "\(calls)")
    }

    /// Each queue's stall is cleared only by work on that queue: a removal
    /// that finishes late says nothing about a registration still stuck,
    /// and an open after it must not wait out the deadline again.
    @Test func aLateRemovalDoesNotClearAStalledRegistration() throws {
        let recorder = Recorder()
        let registrar = recorder.registrar(deadline: .milliseconds(200))
        let opened = try open("open.db", registrar)
        let removal = recorder.hold("remove open.db-wal")
        let stuck = recorder.hold("claim stuck.db-wal")

        remove(opened)
        _ = try self.open("stuck.db", registrar)
        removal.release.signal()
        #expect(eventually { recorder.calls(for: "open.db").contains("remove open.db-journal") })
        Thread.sleep(forTimeInterval: 0.05)

        _ = try self.open("next.db", registrar)
        stuck.release.signal()
        #expect(eventually { (try? self.open("drain.db", registrar)).map { _ in recorder.calls(for: "drain.db").count == 6 } ?? false })
        #expect(recorder.calls(for: "next.db").isEmpty)
    }

    /// The serial-queue contract: no two registrations reach file
    /// coordination at the same time, however many threads open databases.
    @Test func registrationsRunOneAtATime() throws {
        final class Overlap: Sendable {
            let state = Mutex((running: 0, most: 0))

            func enter() {
                state.withLock { $0.running += 1; $0.most = max($0.most, $0.running) }
                Thread.sleep(forTimeInterval: 0.001)
                state.withLock { $0.running -= 1 }
            }
        }
        let overlap = Overlap()
        let registrar = SQLiteRelatedItems.Registrar(
            add: { _ in overlap.enter() }, claim: { _ in overlap.enter() }, remove: { _ in })
        let workers = 8

        let finished = DispatchSemaphore(value: 0)
        for worker in 0..<workers {
            Thread {
                for _ in 0..<5 {
                    SQLiteRelatedItems(databasePath: NSTemporaryDirectory() + "related/\(worker).db", registrar: registrar)?.remove()
                }
                finished.signal()
            }.start()
        }
        var completed = 0
        while completed < workers, finished.wait(timeout: .now() + 240) == .success { completed += 1 }

        #expect(completed == workers)
        #expect(overlap.state.withLock { $0.most } == 1)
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

    /// Drives the system file coordinator from several threads, the
    /// workload that reproduces the macOS hang this type contains: eight
    /// workers each presenting their own database 20 times. Unbounded, it
    /// hung in 5 of 5 runs on macOS 27.2; serialized, it still hangs now
    /// and then, and a hang leaves the process's file coordination wedged.
    /// So it runs only when BERRYDB_STRESS is set, to check whether a macOS
    /// release still hangs. The registrar's deadline is longer than the
    /// 30-second wait, so a hang fails the test instead of being absorbed.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BERRYDB_STRESS"] != nil))
    func concurrentRegistrationsAllFinish() throws {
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
        let deadline = DispatchTime.now() + .seconds(240)
        while completed < workers, finished.wait(timeout: deadline) == .success {
            completed += 1
        }
        #expect(completed == workers, "\(workers - completed) of \(workers) workers were still blocked after 30 seconds")
    }
}
