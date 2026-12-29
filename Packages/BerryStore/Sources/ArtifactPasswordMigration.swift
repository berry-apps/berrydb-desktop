import Foundation
import GRDB

/// Masks passwords in the versions of artifacts that were kept as they were
/// typed. With the rule for accounts this is the work of the migration
/// `v245-mask-artifact-passwords`.
///
/// `HistoryPasswordMigration` finds the passwords, and what it does for a
/// registered migration is frozen here too.
enum ArtifactPasswordMigration {
    static func maskPasswords(_ db: Database) throws { try maskPasswords(db, by: .accounts) }

    static func maskPasswords(_ db: Database, by rule: HistoryPasswordMigration.Rule) throws {
        var hasMasked = false
        // One row at a time: a version can be megabytes long.
        let candidates = try Int64.fetchAll(db, sql: "SELECT rowid FROM artifact_version WHERE \(rule.candidate("payload"))")
        for id in candidates {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT version.payload AS payload, version.resultSnapshotJSON AS result, profile.driverID AS driverID
                FROM artifact_version version
                LEFT JOIN artifact ON artifact.id = version.artifactID
                LEFT JOIN connection_profile profile ON profile.id = artifact.profileID
                WHERE version.rowid = ?
                """, arguments: [id])
            else { continue }
            let driver: String? = row["driverID"], result: String? = row["result"]
            let kept = rule.read(row["payload"], driver)
            let keptResult = kept.hasPassword || rule.readInResult != nil
                ? result.flatMap { masked(result: $0, driver: driver, by: rule.readInResult ?? rule.read) } : nil
            guard kept.hasPassword || keptResult?.hasPassword == true else { continue }
            try db.execute(
                sql: "UPDATE artifact_version SET payload = ?, resultSnapshotJSON = ? WHERE rowid = ?",
                arguments: [kept.sql, keptResult?.json, id]
            )
            hasMasked = true
        }
        if hasMasked { try orderRewrite(db) }
    }

    /// The file is rewritten later: `BerryStore.eraseDeletedContent()`.
    static func orderRewrite(_ db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO store_maintenance (task) VALUES ('erase-masked-passwords')")
    }

    /// The result of a script repeats each statement, with the error of one
    /// that failed. The result of a single statement does not. Nil for a text
    /// that cannot be read, since nothing tells what it repeats.
    private static func masked(
        result: String, driver: String?, by read: (String, String?) -> HistoryPasswordMigration.Masked
    ) -> (json: String, hasPassword: Bool)? {
        guard var object = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any] else { return nil }
        guard let statements = object["statements"] as? [[String: Any]] else { return (result, false) }
        var hasPassword = false
        object["statements"] = statements.map { statement -> [String: Any] in
            guard let sql = statement["sql"] as? String else { return statement }
            let kept = read(sql, driver)
            hasPassword = hasPassword || kept.hasPassword
            var statement = statement
            statement["sql"] = kept.sql
            if let error = statement["error"] as? String { statement["error"] = kept.message(error) }
            return statement
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return (String(decoding: data, as: UTF8.self), hasPassword)
    }
}
