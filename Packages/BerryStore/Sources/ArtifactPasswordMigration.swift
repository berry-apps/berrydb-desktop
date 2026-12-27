import Foundation
import GRDB

/// Masks the account passwords in the versions of artifacts that were kept
/// as they were typed. This is the work of the migration
/// `v245-mask-artifact-passwords`.
///
/// Frozen like `HistoryPasswordMigration`, which finds the passwords: a
/// registered migration must do the same thing in every build.
enum ArtifactPasswordMigration {
    static func maskPasswords(_ db: Database) throws {
        var hasMasked = false
        // One row at a time: a version can be megabytes long. `LIKE` ignores
        // the case of ASCII letters.
        let candidates = try Int64.fetchAll(db, sql: """
            SELECT rowid FROM artifact_version WHERE payload LIKE '%password%' OR payload LIKE '%identified%'
            """)
        for id in candidates {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT version.payload AS payload, version.resultSnapshotJSON AS result, profile.driverID AS driverID
                FROM artifact_version version
                LEFT JOIN artifact ON artifact.id = version.artifactID
                LEFT JOIN connection_profile profile ON profile.id = artifact.profileID
                WHERE version.rowid = ?
                """, arguments: [id])
            else { continue }
            let payload: String = row["payload"], driver: String? = row["driverID"], result: String? = row["result"]
            let found = HistoryPasswordMigration.passwords(in: payload, driver: driver)
            guard !found.ranges.isEmpty else { continue }
            try db.execute(
                sql: "UPDATE artifact_version SET payload = ?, resultSnapshotJSON = ? WHERE rowid = ?",
                arguments: [
                    HistoryPasswordMigration.masked(payload, found), result.flatMap { masked(result: $0, driver: driver) }, id,
                ]
            )
            hasMasked = true
        }
        guard hasMasked else { return }
        // The file is rewritten after the migrations: `eraseMaskedPasswords`.
        try db.execute(sql: "INSERT OR IGNORE INTO store_maintenance (task) VALUES ('erase-masked-passwords')")
    }

    /// The result of a script repeats each statement, with the error of one
    /// that failed. The result of a single statement does not. Nil for a text
    /// that cannot be read, since nothing tells what it repeats.
    private static func masked(result: String, driver: String?) -> String? {
        guard var object = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any] else { return nil }
        guard let statements = object["statements"] as? [[String: Any]] else { return result }
        object["statements"] = statements.map { statement -> [String: Any] in
            guard let sql = statement["sql"] as? String else { return statement }
            let found = HistoryPasswordMigration.passwords(in: sql, driver: driver)
            var statement = statement
            statement["sql"] = HistoryPasswordMigration.masked(sql, found)
            if let error = statement["error"] as? String {
                statement["error"] = HistoryPasswordMigration.masked(message: error, sql: sql, found)
            }
            return statement
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
