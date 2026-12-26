import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

/// A backup shows its tables as they were when it started, on a connection of
/// its own.
@Suite("Backup of one moment")
struct BackupMomentTests {
    static let shop = [
        "CREATE TABLE orders (id INTEGER PRIMARY KEY, code TEXT)",
        "CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INTEGER NOT NULL REFERENCES orders (id))",
        "INSERT INTO orders VALUES (1, 'first')", "INSERT INTO lines VALUES (1, 1)",
    ]
    static let nextOrder = ["INSERT INTO orders VALUES (2, 'second')", "INSERT INTO lines VALUES (2, 2)"]

    /// Two sessions on one file and a folder for the backup.
    private func with(
        wal: Bool = true, _ body: (_ user: Session, _ other: Session, _ folder: URL) async throws -> Void
    ) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-moment-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("shop.sqlite").path
        FileManager.default.createFile(atPath: path, contents: nil)
        let manager = ConnectionManager()
        let user = try await manager.open(.sqlite(path: path)), other = try await manager.open(.sqlite(path: path))
        if wal { _ = try await BackupRoundTrip.rows("PRAGMA journal_mode = WAL", on: user) }
        for sql in Self.shop { _ = try await BackupRoundTrip.rows(sql, on: user) }
        try await body(user, other, folder)
        await manager.closeAll()
    }

    private func texts(_ file: URL) throws -> String { try String(contentsOf: file, encoding: .utf8) }

    @Test func anOrderAddedMeanwhileIsNotInTheBackup() async throws {
        try await with { user, other, folder in
            let own = try await BackupConnection.open(for: user)
            #expect(own.reading == BackupReading())
            for sql in Self.nextOrder { _ = try await BackupRoundTrip.rows(sql, on: other) }
            let file = folder.appendingPathComponent("shop.sql")
            try await BackupService.backupSQL(session: own.session, to: file, reading: own.reading)
            await BackupConnection.end(own.session).value
            let text = try texts(file)
            #expect(text.contains("'first'") && !text.contains("'second'") && !text.contains("(2, 2)"))
            guard case .format2(let header)? = BackupFileHeader.of(file) else { return #expect(Bool(false), "no header") }
            #expect(header.consistency == .snapshot)
        }
    }

    /// The transaction of the editor is neither read from nor ended.
    @Test func theTransactionOfTheEditorStaysAsItIs() async throws {
        try await with { user, other, folder in
            _ = try await BackupRoundTrip.rows("BEGIN", on: user)
            for sql in Self.nextOrder { _ = try await BackupRoundTrip.rows(sql, on: user) }
            let file = folder.appendingPathComponent("shop.sql")
            try await BackupService.backUp(user, to: file)
            #expect(try !texts(file).contains("'second'"))
            #expect(await user.hasOpenTransaction())
            _ = try await BackupRoundTrip.rows("COMMIT", on: user)
            #expect(try await BackupRoundTrip.rows("SELECT count(*) FROM orders", on: other) == [[.int(2)]])
        }
    }

    /// Without a write-ahead log a reader keeps writers out.
    @Test func otherProgramsWaitForAFileWithoutAWriteAheadLog() async throws {
        try await with(wal: false) { user, other, _ in
            let own = try await BackupConnection.open(for: user)
            #expect(own.reading.blocksWriters)
            _ = try await BackupRoundTrip.rows("PRAGMA busy_timeout = 0", on: other)
            await #expect(throws: DriverError.self) { try await BackupRoundTrip.rows(Self.nextOrder[0], on: other) }
            await BackupConnection.end(own.session).value
            _ = try await BackupRoundTrip.rows(Self.nextOrder[0], on: other)
        }
    }

    @Test func aDatabaseInMemoryHasOneConnectionOnly() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let session = try await ConnectionManager().open(.sqlite(path: ":memory:"))
        await #expect { _ = try await BackupService.reading(of: session) } throws: {
            if case BackupConnectionError.privateDatabase = $0 { true } else { false }
        }
        _ = try await BackupRoundTrip.rows("CREATE TABLE t (id INTEGER)", on: session)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-memory-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }
        try await BackupService.backUp(session, way: .openConnection, to: file)
        #expect(try texts(file).contains("CREATE TABLE t") && texts(file).contains("consistency=none"))
    }

    @Test func aRefusedConnectionSaysWhyAndWritesNothing() async throws {
        try await with { user, _, folder in
            let refusing = ConnectionConfig.sqlite(path: folder.appendingPathComponent("gone/shop.sqlite").path)
            let session = Session(
                id: UUID(), profileID: nil, isProduction: false, config: refusing, connection: user.connection,
                capabilities: user.capabilities, dialect: user.dialect, driverDisplayName: "SQLite", tunnel: nil, recordHistory: false
            )
            let file = folder.appendingPathComponent("shop.sql")
            await #expect { try await BackupService.backUp(session, to: file) } throws: {
                if case BackupConnectionError.refused(let cause) = $0 { !cause.localizedDescription.isEmpty } else { false }
            }
            #expect(!FileManager.default.fileExists(atPath: file.path))
            // The other way is still there.
            try await BackupService.backUp(session, way: .openConnection, to: file)
            #expect(try texts(file).contains("'first'"))
        }
    }

    /// What such a transaction changes could still be undone.
    @Test func theOpenConnectionIsNotReadInsideATransaction() async throws {
        try await with { user, _, folder in
            let file = folder.appendingPathComponent("shop.sql")
            _ = try await BackupRoundTrip.rows("BEGIN", on: user)
            await #expect(throws: OpenTransactionRefusal.openedElsewhere) {
                try await BackupService.backUp(user, way: .openConnection, to: file)
            }
            _ = try await BackupRoundTrip.rows("ROLLBACK", on: user)
            // One that is opened while the tables are read.
            let busy = Session(
                id: UUID(), profileID: nil, isProduction: false, config: user.config, connection: BusyConnection(user.connection),
                capabilities: user.capabilities, dialect: user.dialect, driverDisplayName: "SQLite", tunnel: nil, recordHistory: false
            )
            await #expect(throws: OpenTransactionRefusal.openedElsewhere) {
                try await BackupService.backUp(busy, way: .openConnection, to: file)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { $0.hasPrefix("shop.sqlite") })
        }
    }
}

/// The connection of an editor in which a transaction is opened while the
/// rows of `lines` are read.
private actor BusyConnection: TransactionStateReporting {
    nonisolated let id = UUID()
    private let base: any DriverConnection
    nonisolated var introspector: any Introspector { base.introspector }

    init(_ base: any DriverConnection) { self.base = base }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        guard sql.contains("FROM \"lines\"") else { return base.execute(sql) }
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    for try await _ in base.execute("BEGIN") {}
                    for try await event in base.execute(sql) { continuation.yield(event) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
        }
    }

    nonisolated func cancelCurrentQuery() { base.cancelCurrentQuery() }
    func setDatabase(_ name: String) async throws { try await base.setDatabase(name) }
    func ping() async -> Bool { await base.ping() }
    func close() async { await base.close() }

    func serverTransactionState() async -> ServerTransactionState {
        await (base as? any TransactionStateReporting)?.serverTransactionState() ?? .unknown
    }
}
