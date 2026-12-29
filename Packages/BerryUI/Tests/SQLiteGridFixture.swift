import BerryDriverKit
import BerryDriverSQLite
import Foundation

@testable import BerryCore
@testable import BerryUI

/// A SQLite file with a session on it, and a second connection that changes
/// or reads the rows behind the session's back.
@MainActor
struct SQLiteGridFixture {
    let session: Session
    let observer: SQLiteConnection

    /// - Parameter namesFile: the configuration names the file, so that the
    ///   app can open other connections to it.
    /// - Parameter profileID: the saved connection, or nil for a session of
    ///   one that is not saved.
    static func with(
        _ setup: [String], isProduction: Bool = false, protection: ConnectionProtection? = nil, recordHistory: Bool = false,
        namesFile: Bool = false, profileID: UUID? = UUID(), _ body: @MainActor (SQLiteGridFixture) async throws -> Void
    ) async throws {
        let path = NSTemporaryDirectory() + "berrydb-grid-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path)
        let observer = try SQLiteConnection(path: path)
        let session = Session(
            id: UUID(), profileID: profileID, isProduction: isProduction, protection: protection,
            config: ConnectionConfig(driver: .sqlite, name: "grid", filePath: namesFile ? path : nil, database: "shop"),
            connection: connection,
            capabilities: SQLiteDriver.capabilities, dialect: SQLiteDriver.dialect,
            driverDisplayName: SQLiteDriver.displayName, tunnel: nil, recordHistory: recordHistory
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let fixture = SQLiteGridFixture(session: session, observer: observer)
        for sql in setup { try await fixture.behindTheGrid(sql) }
        try await body(fixture)
        await observer.close()
        await connection.close()
    }

    @discardableResult
    func behindTheGrid(_ sql: String) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in observer.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    func openTable(_ name: String = "t") async throws -> TableTabState {
        let state = TableTabState(object: SchemaObject(kind: .table, name: name))
        state.load(session: session, catalog: SchemaCatalog(session: session))
        await state.buffer.waitUntilFinished()
        while !state.detailLoaded { try await Task.sleep(for: .milliseconds(1)) }
        return state
    }

    /// The buffer is returned as well, because the editing state holds it
    /// weakly.
    func openResult(_ sql: String, table: String = "t") async -> (state: ResultEditState, buffer: ResultBuffer) {
        let result = await openEditorResult(sql, parameters: [], table: table)
        return (result.editing, result.buffer)
    }

    func openEditorResult(_ sql: String, parameters: [TypedParameter], table: String = "t") async -> EditorResult {
        let buffer = ResultBuffer()
        buffer.consume(QueryService.execute(sql, on: session, recordHistory: false, parameters: parameters))
        let result = EditorResult(
            sql: sql, buffer: buffer, origin: .run, sessionID: session.id, rowLimit: nil, parameters: parameters
        )
        await result.resolveEditing(objects: [SchemaObject(kind: .table, name: table)], catalog: SchemaCatalog(session: session))
        return result
    }
}
