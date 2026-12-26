import BerryDriverKit
import Foundation

extension PostgresIntrospector: CatalogFactsReading {
    /// PostgreSQL lists every object to every account. The columns of
    /// `pg_database` differ: `datlocprovider` came with 15, `daticurules` with
    /// 16, and 17 calls `daticulocale` `datlocale`
    /// (https://www.postgresql.org/docs/17/catalog-pg-database.html).
    public func catalogFacts(scope: SchemaScope) async throws -> CatalogFacts {
        let row = try await connection.queryAll(
            """
            SELECT d.datname::text, d.datcollate::text, d.datctype::text, to_jsonb(d)->>'datlocprovider',
                   COALESCE(to_jsonb(d)->>'datlocale', to_jsonb(d)->>'daticulocale'), to_jsonb(d)->>'daticurules',
                   current_setting('server_version')
            FROM pg_database d WHERE d.datname = current_database()
            """
        ).first
        let collation = Self.collation(
            provider: row?.text(3), collate: row?.text(1), ctype: row?.text(2), locale: row?.text(4), rules: row?.text(5)
        )
        return CatalogFacts(database: row?.text(0), collation: collation, seesEverything: true, version: row?.text(6))
    }

    /// The operating system writes the encoding of a locale in two ways,
    /// `en_US.utf8` and `en_US.UTF-8`.
    static func collation(provider: String?, collate: String?, ctype: String?, locale: String?, rules: String?) -> String? {
        guard let collate, let ctype else { return nil }
        func spelled(_ name: String) -> String {
            name.replacingOccurrences(of: #"\.utf-?8$"#, with: ".UTF-8", options: [.regularExpression, .caseInsensitive])
        }
        var parts: [String] = []
        switch provider {
        case "i": parts.append("ICU \(locale ?? "")")
        case "b": parts.append("builtin \(locale ?? "")")
        default: break
        }
        if let rules, !rules.isEmpty { parts.append(rules) }
        parts.append(spelled(collate))
        if spelled(ctype) != spelled(collate) { parts.append("LC_CTYPE \(spelled(ctype))") }
        return parts.joined(separator: ", ")
    }
}
