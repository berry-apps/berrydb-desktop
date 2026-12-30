/// The triggers of a SQLite file, which libSQL keeps in the same catalog.
/// There is nothing else to list: SQLite has no stored functions and no stored
/// procedures (https://www.sqlite.org/lang.html).
///
/// The catalog holds each trigger as the statement that made it, without a
/// sign that tells when it changed
/// (https://www.sqlite.org/schematab.html). So the texts are read each time.
/// Reading them runs no trigger.
package struct SQLiteTriggers: Sendable {
    /// `sqlite_schema` or its older name. Without a schema in front, both are
    /// the catalog of the file itself, also when others are attached.
    private let catalog: String
    private let query: SQLiteKeys.Query

    package init(catalog: String, query: @escaping SQLiteKeys.Query) {
        self.catalog = catalog
        self.query = query
    }

    /// Those of the file itself. The caller adds a gap for triggers that its
    /// connection has elsewhere.
    package func listing() async throws -> RoutineListing {
        RoutineListing(entries: try await triggers().map { $0.entry }, gaps: [], serverIDs: [:])
    }

    package func texts(of routines: [RoutineID]) async throws -> [RoutineID: RoutineText] {
        guard !routines.isEmpty else { return [:] }
        // Two names can be equal for Swift and still be two triggers, see
        // `spelledOut`. Asked for alone, each gets its own text.
        var found: [String: RoutineText] = [:]
        for trigger in try await triggers() { found[Self.key(trigger.entry.id)] = trigger.text }
        var texts: [RoutineID: RoutineText] = [:]
        for id in routines where id.kind == .trigger && texts[id] == nil { texts[id] = found[Self.key(id)] }
        return texts
    }

    private static func key(_ id: RoutineID) -> String {
        (id.table?.spelledOut ?? "") + TableRef.separator + id.name.spelledOut
    }

    /// `tbl_name` of a trigger is the name as its statement spells it
    /// (`sqlite3FinishTrigger` in
    /// https://github.com/sqlite/sqlite/blob/master/src/trigger.c), so a
    /// trigger ON ORDERS is named here by its table `orders`, like the target
    /// of a foreign key. The written name stays when there is no such table.
    private func triggers() async throws -> [(entry: RoutineEntry, text: RoutineText)] {
        let rows = try await query(
            """
            SELECT t.name, coalesce(o.name, t.tbl_name), t.sql
            FROM \(catalog) t LEFT JOIN \(catalog) o ON o.type IN ('table', 'view') AND o.name = t.tbl_name COLLATE NOCASE
            WHERE t.type = 'trigger' ORDER BY t.name
            """
        ).requiring(columns: 3)
        return try rows.map { row in
            guard let name = row.text(0), let table = row.text(1) else { throw DriverError.incompleteCatalogAnswer }
            // No statement is empty, so an empty text is none.
            let sql = row.text(2).flatMap { $0.isEmpty ? nil : $0 }
            let text = RoutineText(text: sql, form: .statement, gap: sql == nil ? .notGiven : nil)
            let head = SQLiteSchemaDump.head(ofTrigger: sql ?? "")
            // By the rule of the check before an undo: one whose statement
            // cannot be read counts for every event.
            let events = TableTrigger.reading([[.text(name), .text(head.event)]]).first?.events ?? []
            let entry = RoutineEntry(
                id: RoutineID(kind: .trigger, name: name, table: TableRef(name: table)),
                facts: RoutineFacts(settings: [], timing: head.timing, events: Array(events)),
                textBytes: sql?.utf8.count, isRebuilt: true, gap: text.gap
            )
            return (entry, text)
        }
    }
}
