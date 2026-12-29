import BerryDriverKit

@testable import BerryCore

extension BackupService {
    /// Read on the connection of `session`, where the app takes one of its
    /// own.
    static func structure(of tables: [SchemaObject], in session: Session) async throws -> Structure {
        let driver = session.config.driver
        return try await SchemaCatalog(session: session).read(tables.first?.catalog) {
            try await structure(of: tables, on: driver, from: $0)
        }
    }
}
