import BerryDriverKit
import BerryDriverSQLite
import Foundation

@testable import BerryCore

/// Runs `body` with two sessions on one SQLite file, `shop.sqlite` in a folder
/// of its own.
func onOneFile(
    wal: Bool = true, setup: [String], _ body: (_ user: Session, _ other: Session, _ folder: URL) async throws -> Void
) async throws {
    DriverRegistry.register(SQLiteDriver.self)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-file-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("shop.sqlite").path
    FileManager.default.createFile(atPath: path, contents: nil)
    let manager = ConnectionManager()
    let user = try await manager.open(.sqlite(path: path)), other = try await manager.open(.sqlite(path: path))
    if wal { _ = try await BackupRoundTrip.rows("PRAGMA journal_mode = WAL", on: user) }
    for sql in setup { _ = try await BackupRoundTrip.rows(sql, on: user) }
    try await body(user, other, folder)
    await manager.closeAll()
}

/// Does something in the transaction of a save, before its first statement.
struct BeforeTheSave: SaveObserver {
    let act: @Sendable (Session) async throws -> Void

    init(_ act: @escaping @Sendable (Session) async throws -> Void) { self.act = act }

    func willSave(_ changes: ChangeSet, on session: Session, approval: WriteAuthorization) async throws {
        try await act(session)
    }

    func didRun(_ index: Int) async throws {}
    func willCommit(_ changes: ChangeSet, on session: Session) async throws {}
}
