import Foundation
import GRDB

/// Which function, procedure or trigger of a connection. `kind` is an open
/// word, so that one of a later version is kept.
///
/// Names that are nil are stored as `''`, for the reason given at
/// `SchemaObjectRecord`. Raw SQL must compare with `''`, never with `IS NULL`.
public struct SchemaRoutineKey: Sendable, Hashable {
    public let database: String?
    public let name: String
    public let kind: String
    /// The table of a trigger: two tables can each have a trigger of one name.
    public let onDatabase: String?
    public let onTable: String?

    public init(database: String? = nil, name: String, kind: String, onDatabase: String? = nil, onTable: String? = nil) {
        // An empty name reads back as nil, and both have to be one key.
        self.database = SchemaNamespace.read(SchemaNamespace.stored(database))
        self.name = name
        self.kind = kind
        self.onDatabase = SchemaNamespace.read(SchemaNamespace.stored(onDatabase))
        self.onTable = SchemaNamespace.read(SchemaNamespace.stored(onTable))
    }

    fileprivate init(row: Row) {
        self.init(
            database: row["database"], name: row["name"], kind: row["kind"], onDatabase: row["onDatabase"], onTable: row["onTable"]
        )
    }

    /// In the order of `BerryStore.currentRoutineSQL`.
    fileprivate func arguments(of profileID: UUID) -> StatementArguments {
        [
            profileID, SchemaNamespace.stored(database), name, kind, SchemaNamespace.stored(onDatabase),
            SchemaNamespace.stored(onTable),
        ]
    }
}

/// One version of a routine. The shapes of `facts`, `gap` and `uses` are those
/// of the reader; the store keeps them as text.
public struct SchemaRoutineRecord: Sendable, Equatable {
    public let id: Int64?
    public let key: SchemaRoutineKey
    /// The server's sign that the routine was altered.
    public let mark: String?
    public let facts: String
    /// With its passwords masked. Nil without a text, which `gap` explains,
    /// and in a list that leaves the texts out.
    public let text: String?
    /// Why the last reading gave no text. The text of an earlier one can still
    /// be there.
    public let gap: String?
    public let uses: String?
    /// 0 while the uses of this version are not known.
    public let usesVersion: Int
    /// The rules that masked `facts` and `text`. Nil until the first answer
    /// about the text.
    public let maskVersion: Int?
    public let firstSeen: Date
    public let removedAt: Date?
    /// When the server last gave the text, whether or not it was kept. Nil
    /// again once the connection leads to another place, whose text is not
    /// read yet.
    public let textReadAt: Date?
    /// The version before this one, which can be deleted by now. Nil for the
    /// first one.
    public let previousID: Int64?

    public init(
        id: Int64? = nil, key: SchemaRoutineKey, mark: String? = nil, facts: String, text: String? = nil, gap: String? = nil,
        uses: String? = nil, usesVersion: Int, maskVersion: Int? = nil, firstSeen: Date, removedAt: Date? = nil,
        textReadAt: Date? = nil, previousID: Int64? = nil
    ) {
        self.id = id
        self.key = key
        self.mark = mark
        self.facts = facts
        self.text = text
        self.gap = gap
        self.uses = uses
        self.usesVersion = usesVersion
        self.maskVersion = maskVersion
        self.firstSeen = firstSeen
        self.removedAt = removedAt
        self.textReadAt = textReadAt
        self.previousID = previousID
    }

    fileprivate init(row: Row) {
        self.init(
            id: row["id"], key: SchemaRoutineKey(row: row), mark: row["mark"], facts: row["facts"],
            text: StoredDefinition.fromDatabaseValue(row["text"])?.text, gap: row["gap"], uses: row["uses"],
            usesVersion: row["usesVersion"], maskVersion: row["maskVersion"], firstSeen: row["firstSeen"],
            removedAt: row["removedAt"], textReadAt: row["textReadAt"], previousID: row["previousID"]
        )
    }
}

/// What a pass learned about the text of one routine. The store cannot mask:
/// `maskedFacts` and `maskedText` come from the mask, and `maskVersion` is the
/// number of its rules.
public struct RoutineTextWrite: Sendable {
    public let key: SchemaRoutineKey
    public let mark: String?
    public let maskedFacts: String
    /// Nil when the server gave none, and `gap` says why.
    public let maskedText: String?
    public let gap: String?
    public let maskVersion: Int

    public init(
        key: SchemaRoutineKey, mark: String? = nil, maskedFacts: String, maskedText: String? = nil, gap: String? = nil,
        maskVersion: Int
    ) {
        self.key = key
        self.mark = mark
        self.maskedFacts = maskedFacts
        self.maskedText = maskedText
        self.gap = gap
        self.maskVersion = maskVersion
    }
}

/// What a routine uses, taken from its masked text.
public struct RoutineUsesWrite: Sendable {
    /// The `SchemaRoutineRecord.id` of the version with that text.
    public let id: Int64
    /// All of it, as the reader writes it.
    public let uses: String
    /// The same by target, to find the routine by what it uses.
    public let rows: [SchemaRoutineUseRecord]

    public init(id: Int64, uses: String, rows: [SchemaRoutineUseRecord]) {
        self.id = id
        self.uses = uses
        self.rows = rows
    }
}

/// One thing that the current version of a routine uses. `targetKind`,
/// `action` and `basis` are open words of the reader.
public struct SchemaRoutineUseRecord: Sendable, Hashable {
    public let routine: SchemaRoutineKey
    public let targetDatabase: String?
    public let targetName: String
    public let targetKind: String
    public let action: String
    public let basis: String

    public init(
        routine: SchemaRoutineKey, targetDatabase: String? = nil, targetName: String, targetKind: String, action: String, basis: String
    ) {
        self.routine = routine
        self.targetDatabase = SchemaNamespace.read(SchemaNamespace.stored(targetDatabase))
        self.targetName = targetName
        self.targetKind = targetKind
        self.action = action
        self.basis = basis
    }
}

// The mask cannot find every password in a text, so none reaches a log by way
// of a value that is printed.

extension SchemaRoutineRecord: CustomStringConvertible, CustomReflectable {
    public var description: String { "SchemaRoutineRecord" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

extension RoutineTextWrite: CustomStringConvertible, CustomReflectable {
    public var description: String { "RoutineTextWrite" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

extension RoutineUsesWrite: CustomStringConvertible, CustomReflectable {
    public var description: String { "RoutineUsesWrite" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// The row in `schema_change` of one pass over the routines. It is looked up
/// or written the first time the pass changes something.
private struct RoutineChange {
    let profileID: UUID
    let now: Date
    var id: Int64?

    /// The list of changes shows none that is later than the last check of the
    /// tables, so the row has the time of that check. The check can have
    /// written one itself, and both are then one change. A row with routines
    /// of an earlier pass is not taken again: these were changed at another
    /// time.
    ///
    /// `previousCheckAt` stays empty in a new row. The history of the tables
    /// would read it as a time in which tables may have changed.
    mutating func resolve(_ db: Database) throws -> Int64 {
        if let id { return id }
        let own = try Int64.fetchOne(db, sql: """
            SELECT id FROM schema_change c
            WHERE profileID = ?1 AND at = (SELECT lastCheckedAt FROM schema_graph_state WHERE profileID = ?1)
              AND NOT EXISTS (SELECT 1 FROM schema_routine r WHERE r.profileID = ?1 AND r.changeID = c.id AND r.firstSeen <> ?2)
              AND NOT EXISTS (SELECT 1 FROM schema_routine r WHERE r.profileID = ?1 AND r.removedByChangeID = c.id AND r.removedAt <> ?2)
            ORDER BY id DESC LIMIT 1
            """, arguments: [profileID, now])
        if let own {
            id = own
            return own
        }
        try db.execute(sql: """
            INSERT INTO schema_change (profileID, at, added, changed, removed, relationsAdded, relationsRemoved, finishedAt, place)
            SELECT profileID, COALESCE(lastCheckedAt, ?2), 0, 0, 0, 0, 0, ?2, ?3 FROM schema_graph_state WHERE profileID = ?1
            """, arguments: [profileID, now, BerryStore.presentPlace(of: profileID, db)])
        let inserted = db.lastInsertedRowID
        id = inserted
        return inserted
    }
}

extension BerryStore {
    static func createRoutines(_ db: Database) throws {
        try db.create(table: "schema_routine") { t in
            t.autoIncrementedPrimaryKey("id")
            // The texts also go when only the row of the connection is deleted.
            t.column("profileID", .blob).notNull().references("connection_profile", onDelete: .cascade)
            t.column("database", .text).notNull()
            t.column("name", .text).notNull()
            t.column("kind", .text).notNull()
            t.column("onDatabase", .text).notNull()
            t.column("onTable", .text).notNull()
            t.column("mark", .text)
            t.column("maskVersion", .integer)
            t.column("isMaskedAgain", .boolean).notNull().defaults(to: false)
            t.column("usesVersion", .integer).notNull().defaults(to: 0)
            t.column("firstSeen", .datetime).notNull()
            t.column("removedAt", .datetime)
            t.column("textReadAt", .datetime)
            t.column("isOfOtherPlace", .boolean).notNull().defaults(to: false)
            t.column("previousID", .integer)
            t.column("changeID", .integer)
            t.column("removedByChangeID", .integer)
            t.column("replaced", .boolean).notNull().defaults(to: false)
            t.column("facts", .text).notNull()
            t.column("gap", .text)
            t.column("uses", .text)
            // The last one, so that a list without the texts does not read
            // the overflow pages they fill
            // (https://www.sqlite.org/fileformat2.html#payload_overflow).
            t.column("text", .blob)
        }
        try db.execute(sql: """
            CREATE UNIQUE INDEX schema_routine_current
            ON schema_routine (profileID, database, name, kind, onDatabase, onTable) WHERE removedAt IS NULL
            """)
        try db.execute(sql: "CREATE INDEX schema_routine_history ON schema_routine (profileID, removedAt)")
        try db.execute(sql: "CREATE INDEX schema_routine_name ON schema_routine (profileID, name)")
        try db.execute(sql: "CREATE INDEX schema_routine_change ON schema_routine (profileID, changeID) WHERE changeID IS NOT NULL")
        try db.execute(sql: """
            CREATE INDEX schema_routine_removed_change
            ON schema_routine (profileID, removedByChangeID) WHERE removedByChangeID IS NOT NULL
            """)
        try db.execute(sql: "CREATE INDEX schema_routine_mask ON schema_routine (profileID, maskVersion)")

        // Of current versions alone.
        try db.create(table: "schema_routine_use") { t in
            t.column("profileID", .blob).notNull()
            t.column("routineID", .integer).notNull().references("schema_routine", onDelete: .cascade)
            t.column("targetDatabase", .text).notNull()
            t.column("targetName", .text).notNull()
            t.column("targetKind", .text).notNull()
            t.column("action", .text).notNull()
            t.column("basis", .text).notNull()
        }
        try db.execute(sql: """
            CREATE UNIQUE INDEX schema_routine_use_routine
            ON schema_routine_use (routineID, targetDatabase, targetName, targetKind, action, basis)
            """)
        try db.execute(sql: """
            CREATE INDEX schema_routine_use_target ON schema_routine_use (profileID, targetDatabase, targetName)
            """)

        try db.alter(table: "schema_change") { t in
            for count in ["routinesAdded", "routinesChanged", "routinesRemoved"] {
                t.add(column: count, .integer).notNull().defaults(to: 0)
            }
            t.add(column: "routineListGaps", .text)
            t.add(column: "isAfterMove", .boolean).notNull().defaults(to: false)
        }
        try db.alter(table: "schema_graph_state") { t in
            t.add(column: "routinesFrom", .datetime)
            t.add(column: "routinesCheckedAt", .datetime)
            t.add(column: "routinesReadInFullAt", .datetime)
            t.add(column: "routineListGaps", .text)
            t.add(column: "routinesPlace", .text)
            t.add(column: "routinesListedPlace", .text)
            t.add(column: "routinesScope", .text)
            t.add(column: "routinesLeftOut", .text)
        }
        try db.alter(table: "connection_profile") { t in
            t.add(column: "keepsRoutineTexts", .boolean).notNull().defaults(to: true)
        }
        // See `eraseDeletedContent()`.
        try db.alter(table: "store_maintenance") { t in
            t.add(column: "tries", .integer).notNull().defaults(to: 0)
            t.add(column: "notBefore", .datetime)
        }
        // Several functions write the row of a connection, and each has to
        // delete the texts in its own transaction when it turns them off. One
        // that is added later cannot forget it with a trigger. The words are
        // those of `textNotKept`. Where the last reading gave no text and an
        // earlier one is deleted, its reason stays. A later start rewrites the file, so that no
        // part of a text stays in it (`eraseDeletedContent()`).
        try db.execute(sql: """
            CREATE TRIGGER connection_profile_routine_texts
            AFTER UPDATE OF keepsRoutineTexts ON connection_profile
            WHEN OLD.keepsRoutineTexts = 1 AND NEW.keepsRoutineTexts = 0
            BEGIN
                INSERT INTO store_maintenance (task) SELECT 'erase-masked-passwords'
                WHERE EXISTS (SELECT 1 FROM schema_routine WHERE profileID = NEW.id AND text IS NOT NULL)
                    AND NOT EXISTS (SELECT 1 FROM store_maintenance WHERE task = 'erase-masked-passwords');
                UPDATE schema_routine SET text = NULL, gap = COALESCE(gap, '{"notKept":{}}') WHERE profileID = NEW.id AND text IS NOT NULL;
            END
            """)
        // The same for the rows that go with a connection, a stored schema or
        // a schema out of the scope, whichever statement deletes them. The end
        // of the history deletes closed versions alone and orders nothing.
        try db.execute(sql: """
            CREATE TRIGGER schema_routine_deleted_text
            AFTER DELETE ON schema_routine
            WHEN OLD.text IS NOT NULL AND OLD.removedAt IS NULL
            BEGIN
                INSERT INTO store_maintenance (task) SELECT 'erase-masked-passwords'
                WHERE NOT EXISTS (SELECT 1 FROM store_maintenance WHERE task = 'erase-masked-passwords');
            END
            """)
    }

    /// The `gap` of a routine whose text the connection does not keep, as the
    /// reader of `gap` decodes it. It is the only one the store writes itself.
    public static let textNotKept = #"{"notKept":{}}"#

    private static let currentRoutineSQL = """
        profileID = ? AND database = ? AND name = ? AND kind = ? AND onDatabase = ? AND onTable = ? AND removedAt IS NULL
        """

    /// Every column of a record but its text.
    private static let routineColumns = """
        id, database, name, kind, onDatabase, onTable, mark, facts, gap, uses, usesVersion, maskVersion, firstSeen, removedAt, textReadAt,
        previousID
        """

    /// Nil when the connection or its stored schema was deleted while the pass
    /// ran, or was never there. Nothing is kept then.
    private static func keepsRoutineTexts(profileID: UUID, _ db: Database) throws -> Bool? {
        try Bool.fetchOne(db, sql: """
            SELECT keepsRoutineTexts FROM connection_profile
            WHERE id = ?1 AND EXISTS (SELECT 1 FROM schema_graph_state WHERE profileID = ?1)
            """, arguments: [profileID])
    }

    /// Whether a pass that started later has listed the routines. Two running
    /// apps do not wait for each other. A list from more than a day ahead was
    /// written while the clock was wrong, and does not stop later passes.
    private static func isOvertaken(profileID: UUID, now: Date, _ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM schema_graph_state WHERE profileID = ? AND routinesCheckedAt > ? AND routinesCheckedAt < ?
            )
            """, arguments: [profileID, now, now.addingTimeInterval(86_400)]) ?? false
    }

    // MARK: Writing

    /// Takes the list of one pass, which starts at `now`, and returns the
    /// routines whose text has to be read. The facts of a new routine are
    /// stored before its text is read, so they come masked.
    ///
    /// Only a list that `isWhole` tells that a routine is gone, and only after
    /// one is a routine that was not there a new one, in the schemas that the
    /// list before was for. Other facts are recorded with the answer about the
    /// text, so that both make one version.
    ///
    /// `listGaps` says why routines can be missing from the list, and is nil
    /// when none can. A change keeps it, or else that of the list before: a
    /// routine that is gone from the list was removed only when neither has
    /// one, and only then is one that is there now a new one. The schemas
    /// that were left out are no such reason and come in `leftOut`: nothing
    /// that is stored is in them.
    ///
    /// `place` is `ConnectionProfile.placeFingerprint(database:)`. A mark
    /// counts inside one server only, so in another place every text is read
    /// again.
    ///
    /// A pass that a later one has overtaken writes nothing.
    ///
    /// With `scope`, the write is refused with `ScopeChanged`, writing nothing,
    /// once the stored scope is not the one the pass started with.
    public func applyRoutineListing(
        profileID: UUID, entries: [(key: SchemaRoutineKey, mark: String?, maskedFacts: String, isRebuilt: Bool)], isWhole: Bool,
        listGaps: String?, leftOut: [String] = [], place: String, scope: PassScope?, now: Date
    ) throws -> [SchemaRoutineKey] {
        let leftOutNames = leftOut.isEmpty ? nil : String(decoding: try JSONEncoder().encode(leftOut), as: UTF8.self)
        let leftOut = Set(leftOut)
        return try write { db -> [SchemaRoutineKey] in
            try Self.requireScope(scope, profileID: profileID, db)
            guard let keepsTexts = try Self.keepsRoutineTexts(profileID: profileID, db),
                  let state = try SchemaGraphStateRecord.fetchOne(db, key: profileID),
                  try !Self.isOvertaken(profileID: profileID, now: now, db) else { return [] }
            if state.routinesFrom == nil {
                // They belong to a stored schema that was deleted.
                try db.execute(sql: "DELETE FROM schema_routine WHERE profileID = ?", arguments: [profileID])
            }
            if state.routinesPlace != place {
                try db.execute(
                    sql: "UPDATE schema_routine SET textReadAt = NULL, isOfOtherPlace = 1 WHERE profileID = ? AND removedAt IS NULL",
                    arguments: [profileID]
                )
            }
            struct Known {
                let id: Int64
                let mark: String?
                let facts: String
                let gap: String?
                /// The text was read, from the server and not only masked anew.
                let isRead: Bool
            }
            var known: [SchemaRoutineKey: Known] = [:]
            let rows = try Row.fetchCursor(db, sql: """
                SELECT id, database, name, kind, onDatabase, onTable, mark, facts, gap,
                    textReadAt IS NOT NULL AND NOT isMaskedAgain AS isRead
                FROM schema_routine INDEXED BY schema_routine_current WHERE profileID = ? AND removedAt IS NULL
                """, arguments: [profileID])
            while let row = try rows.next() {
                known[SchemaRoutineKey(row: row)] = Known(
                    id: row["id"], mark: row["mark"], facts: row["facts"], gap: row["gap"], isRead: row["isRead"]
                )
            }

            var change = RoutineChange(profileID: profileID, now: now)
            let before = state.routinesCheckedAt.map { _ in RoutineListScope(state) }
            // Until a list of this place is whole, what is new or gone is so
            // beside the list of the other one. One that was cut short there
            // has left its rows too.
            let isAfterMove = [state.routinesPlace, state.routinesListedPlace].contains { $0 != nil && $0 != place }
            var asked: [SchemaRoutineKey] = []
            var listed = Set<SchemaRoutineKey>()
            let insert = try db.cachedStatement(sql: """
                INSERT INTO schema_routine
                    (profileID, database, name, kind, onDatabase, onTable, mark, facts, firstSeen, changeID)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            for entry in entries where listed.insert(entry.key).inserted {
                guard let stored = known[entry.key] else {
                    let changeID: Int64? = try before?.has(entry.key.database) == true ? change.resolve(db) : nil
                    let rest: StatementArguments = [entry.mark, entry.maskedFacts, now, changeID]
                    try insert.execute(arguments: entry.key.arguments(of: profileID) + rest)
                    asked.append(entry.key)
                    continue
                }
                let isSame = stored.mark != nil && stored.mark == entry.mark && stored.facts == entry.maskedFacts
                let lacksText = stored.gap != nil && (keepsTexts || stored.gap != Self.textNotKept)
                if entry.isRebuilt || !isSame || !stored.isRead || lacksText { asked.append(entry.key) }
            }

            let selected = try state.selectedSchemas.map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
            var isOutsideStored = false
            for (key, stored) in known where !listed.contains(key) {
                // What was not looked at is not gone from the server.
                if let schema = key.database, selected?.contains(schema) == false || leftOut.contains(schema) {
                    isOutsideStored = true
                } else if isWhole {
                    try Self.closeRoutine(id: stored.id, now: now, changeID: change.resolve(db), replaced: false, db)
                }
            }
            if isOutsideStored {
                let outside: SQL = if let selected { "database NOT IN \(selected + [""])" } else { "database IN \(leftOut)" }
                try Self.deleteRoutines(profileID: profileID, where: outside, db)
            }
            try Self.upsertState(db, profileID: profileID) {
                $0.routinesFrom = $0.routinesFrom ?? now
                $0.routinesPlace = place
                if isWhole {
                    $0.routinesCheckedAt = now
                    $0.routinesListedPlace = place
                    $0.routinesScope = $0.selectedSchemas
                    $0.routinesLeftOut = leftOutNames
                }
                // A list that was cut short without a reason says nothing
                // about what the one before could not see.
                if isWhole || listGaps != nil { $0.routineListGaps = listGaps }
            }
            if let id = change.id {
                try Self.noteRoutineChange(id: id, profileID: profileID, db)
                try db.execute(
                    sql: "UPDATE schema_change SET routineListGaps = ?, isAfterMove = isAfterMove OR ? WHERE id = ?",
                    arguments: [listGaps ?? state.routineListGaps, isAfterMove, id]
                )
            }
            return asked
        }
    }

    /// Records that the pass which started at `startedAt` also asked for every
    /// text. Writes nothing unless its list was whole and is still the last
    /// one, so a pass that was overtaken does not put off the next full one.
    public func recordFullRoutineReading(profileID: UUID, startedAt: Date) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE schema_graph_state SET routinesReadInFullAt = ?1 WHERE profileID = ?2 AND routinesCheckedAt = ?1",
                arguments: [startedAt, profileID]
            )
        }
    }

    /// Keeps what a pass learned about the texts of current routines. Other
    /// facts or another text than before make a new version. `changeID` is nil
    /// until something changed, and goes from one part of a pass to the next.
    ///
    /// A text that cannot be read any more leaves the version as it is, with
    /// the reason. What another version of the mask gave is replaced in place,
    /// because the difference can be that of the masks. A connection that does
    /// not keep texts gets the reason in place of the text. The store asks the
    /// row of the connection and not its seal, so the caller must pass no text
    /// when the sealed profile does not keep them.
    ///
    /// Where the connection leads to another place now, the text of the place
    /// before stays in a closed version alone.
    ///
    /// With `scope`, the write is refused with `ScopeChanged`, writing nothing,
    /// once the stored scope is not the one the pass started with.
    public func applyRoutineTexts(
        profileID: UUID, _ texts: [RoutineTextWrite], scope: PassScope?, now: Date, changeID: inout Int64?
    ) throws {
        let known = changeID
        changeID = try write { db -> Int64? in
            try Self.requireScope(scope, profileID: profileID, db)
            guard let keepsTexts = try Self.keepsRoutineTexts(profileID: profileID, db),
                  try !Self.isOvertaken(profileID: profileID, now: now, db) else { return known }
            var change = RoutineChange(profileID: profileID, now: now, id: known)
            var isChanged = false, isAfterMove = false
            let current = try db.cachedStatement(sql: """
                SELECT id, mark, facts, gap, textReadAt IS NOT NULL AS isRead, isOfOtherPlace,
                    CASE WHEN isMaskedAgain THEN NULL ELSE maskVersion END AS maskVersion, text
                FROM schema_routine INDEXED BY schema_routine_current WHERE \(Self.currentRoutineSQL)
                """)
            let setGap = try db.cachedStatement(sql: "UPDATE schema_routine SET gap = ? WHERE id = ?")
            // Without a text of its own a version takes the one before along.
            // That one can be deleted long before this one. A text without a
            // date is of another place.
            let insertVersion = try db.cachedStatement(sql: """
                INSERT INTO schema_routine (
                    profileID, database, name, kind, onDatabase, onTable, mark, facts, gap, maskVersion, firstSeen, changeID,
                    textReadAt, text, previousID
                )
                SELECT profileID, database, name, kind, onDatabase, onTable, ?, ?, ?, ?, ?, ?,
                    COALESCE(?, textReadAt), COALESCE(?, CASE WHEN textReadAt IS NOT NULL THEN text END), id
                FROM schema_routine WHERE id = ?
                """)
            let update = try db.cachedStatement(sql: """
                UPDATE schema_routine SET mark = ?, facts = ?, gap = ?, maskVersion = ?, isMaskedAgain = 0, isOfOtherPlace = 0,
                    textReadAt = COALESCE(?, textReadAt), text = COALESCE(?, text)
                WHERE id = ?
                """)
            for read in texts {
                guard let row = try Row.fetchOne(current, arguments: read.key.arguments(of: profileID)) else { continue }
                let id: Int64 = row["id"], mark: String? = row["mark"], facts: String = row["facts"]
                let storedGap: String? = row["gap"], maskVersion: Int? = row["maskVersion"], isRead: Bool = row["isRead"]
                let isKept = keepsTexts || read.maskedText == nil
                let gap = isKept ? read.gap : Self.textNotKept
                if read.maskedText == nil, isRead {
                    if storedGap != gap { try setGap.execute(arguments: [gap, id]) }
                    continue
                }
                let before = StoredDefinition.fromDatabaseValue(row["text"])?.text
                let isOtherText = isKept && read.maskedText != before
                // Also of one whose text was never kept or read.
                let isOfOtherPlace: Bool = row["isOfOtherPlace"]
                let isOther = facts != read.maskedFacts || (before != nil && isOtherText)
                if read.maskedText == nil, before == nil, !isOther, !isOfOtherPlace, mark == read.mark, storedGap == gap,
                   maskVersion == read.maskVersion {
                    continue
                }
                let text = isKept && (isOtherText || !isRead) ? read.maskedText.map(StoredDefinition.init(text:)) : nil
                let readAt = read.maskedText == nil ? nil : now
                let rest: StatementArguments = [readAt, text, id]
                if isOther, maskVersion == read.maskVersion || isOfOtherPlace {
                    let changeID = try change.resolve(db)
                    try Self.closeRoutine(id: id, now: now, changeID: changeID, replaced: true, db)
                    let values: StatementArguments = [read.mark, read.maskedFacts, gap, read.maskVersion, now, changeID]
                    try insertVersion.execute(arguments: values + rest)
                    isChanged = true
                    isAfterMove = isAfterMove || isOfOtherPlace
                    continue
                }
                try update.execute(arguments: [read.mark, read.maskedFacts, gap, read.maskVersion] + rest)
                // Whether a text that is not kept is another one, only the
                // mark can tell, and only in the same place.
                let canBeOther = !isKept && (mark == nil || mark != read.mark || !isRead)
                if isOther || text != nil || canBeOther { try Self.forgetUses(id: id, db) }
            }
            if isChanged, let id = change.id { try Self.noteRoutineChange(id: id, profileID: profileID, db) }
            if isAfterMove, let id = change.id {
                try db.execute(sql: "UPDATE schema_change SET isAfterMove = 1 WHERE id = ?", arguments: [id])
            }
            return change.id
        }
    }

    /// Replaces what is known about the uses of current routines. A version
    /// that was closed since its text was read is left out. `version` is that
    /// of the reader: one that finds more has a higher number.
    public func applyRoutineUses(profileID: UUID, _ uses: [RoutineUsesWrite], version: Int) throws {
        try write { db in
            let current = try db.cachedStatement(
                sql: "SELECT EXISTS (SELECT 1 FROM schema_routine WHERE id = ? AND profileID = ? AND removedAt IS NULL)"
            )
            let clear = try db.cachedStatement(sql: "DELETE FROM schema_routine_use WHERE routineID = ?")
            let save = try db.cachedStatement(sql: "UPDATE schema_routine SET uses = ?, usesVersion = ? WHERE id = ?")
            let insert = try db.cachedStatement(sql: """
                INSERT OR IGNORE INTO schema_routine_use
                    (profileID, routineID, targetDatabase, targetName, targetKind, action, basis)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """)
            for read in uses {
                guard try Bool.fetchOne(current, arguments: [read.id, profileID]) == true else { continue }
                try clear.execute(arguments: [read.id])
                try save.execute(arguments: [read.uses, version, read.id])
                for row in read.rows {
                    try insert.execute(arguments: [
                        profileID, read.id, SchemaNamespace.stored(row.targetDatabase), row.targetName, row.targetKind, row.action, row.basis,
                    ])
                }
            }
        }
    }

    /// Applies version `version` of the mask to what an earlier version of it
    /// masked, at most `limit` versions, and returns how many there were. No
    /// new version is made of it. A current one is read from the server again by the next pass:
    /// `applyRoutineListing` returns it, and what the server gives then
    /// replaces it in place.
    ///
    /// `mask` runs outside of the transaction. A text that it cannot mask is
    /// deleted when it returns none.
    @discardableResult
    public func maskRoutinesAgain(
        profileID: UUID, version: Int, limit: Int = 200,
        _ mask: (SchemaRoutineRecord) throws -> (maskedFacts: String, maskedText: String?, gap: String?)
    ) throws -> Int {
        let outdated = try read { db in
            try Row.fetchAll(db, sql: Self.outdatedMasksSQL, arguments: [profileID, version, limit]).map(SchemaRoutineRecord.init(row:))
        }
        let masked = try outdated.map { (record: $0, result: try mask($0)) }
        try write { db in
            // A text that was deleted meanwhile does not come back.
            let save = try db.cachedStatement(sql: """
                UPDATE schema_routine SET facts = ?, maskVersion = ?, isMaskedAgain = 1,
                    gap = CASE WHEN text IS NULL THEN gap ELSE ? END, text = CASE WHEN text IS NULL THEN NULL ELSE ? END
                WHERE id = ? AND maskVersion IS ?
                """)
            for (record, result) in masked {
                try save.execute(arguments: [
                    result.maskedFacts, version, result.gap, result.maskedText.map(StoredDefinition.init(text:)), record.id,
                    record.maskVersion,
                ])
            }
            if masked.contains(where: { $0.record.text != $0.result.maskedText || $0.record.facts != $0.result.maskedFacts }) {
                try db.execute(sql: "INSERT OR IGNORE INTO store_maintenance (task) VALUES ('erase-masked-passwords')")
            }
        }
        return outdated.count
    }

    /// Two parts, because an `OR` leaves it to the planner whether the index
    /// is used. Facts whose text was never answered have no version. In no
    /// order: each part of the work gives its rows the new version, so the
    /// next one finds others.
    static let outdatedMasksSQL = """
        SELECT \(routineColumns), text FROM schema_routine INDEXED BY schema_routine_mask
        WHERE profileID = ?1 AND maskVersion IS NULL
        UNION ALL
        SELECT \(routineColumns), text FROM schema_routine INDEXED BY schema_routine_mask
        WHERE profileID = ?1 AND maskVersion < ?2
        LIMIT ?3
        """

    private static func closeRoutine(id: Int64, now: Date, changeID: Int64, replaced: Bool, _ db: Database) throws {
        try db.cachedStatement(sql: """
            UPDATE schema_routine SET removedAt = ?, removedByChangeID = ?, replaced = ? WHERE id = ?
            """).execute(arguments: [now, changeID, replaced, id])
        try db.cachedStatement(sql: "DELETE FROM schema_routine_use WHERE routineID = ?").execute(arguments: [id])
    }

    private static func forgetUses(id: Int64, _ db: Database) throws {
        try db.cachedStatement(sql: "UPDATE schema_routine SET uses = NULL, usesVersion = 0 WHERE id = ?").execute(arguments: [id])
        try db.cachedStatement(sql: "DELETE FROM schema_routine_use WHERE routineID = ?").execute(arguments: [id])
    }

    /// The counts of routines in change `?2` of profile `?1`, from the rows
    /// that carry it.
    static let routineCountsSQL = """
        routinesAdded = (SELECT COUNT(*) FROM schema_routine WHERE profileID = ?1 AND changeID = ?2 AND previousID IS NULL),
        routinesChanged = (SELECT COUNT(*) FROM schema_routine WHERE profileID = ?1 AND changeID = ?2 AND previousID IS NOT NULL),
        routinesRemoved = (SELECT COUNT(*) FROM schema_routine WHERE profileID = ?1 AND removedByChangeID = ?2 AND replaced = 0)
        """

    private static func countRoutines(ofChange id: Int64, profileID: UUID, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE schema_change SET \(routineCountsSQL) WHERE id = ?2 AND profileID = ?1", arguments: [profileID, id]
        )
    }

    /// The counts are right after every part of a pass, so one that is stopped
    /// leaves no change without them.
    private static func noteRoutineChange(id: Int64, profileID: UUID, _ db: Database) throws {
        try countRoutines(ofChange: id, profileID: profileID, db)
        try db.execute(sql: """
            UPDATE schema_graph_state SET revision = revision + 1,
                lastChangedAt = MAX(COALESCE(lastChangedAt, ''), (SELECT at FROM schema_change WHERE id = ?2))
            WHERE profileID = ?1
            """, arguments: [profileID, id])
    }

    /// Deletes every version of the routines whose schema `outside` tells to
    /// be out of the scope, and counts the changes again that they were part
    /// of. A routine without a schema has an empty name there.
    static func deleteRoutines(profileID: UUID, where outside: SQL, _ db: Database) throws {
        let changes = try SQLRequest<Int64>(literal: """
            SELECT changeID FROM schema_routine
            WHERE profileID = \(profileID) AND \(literal: outside) AND changeID IS NOT NULL
            UNION SELECT removedByChangeID FROM schema_routine
            WHERE profileID = \(profileID) AND \(literal: outside) AND removedByChangeID IS NOT NULL
            """).fetchAll(db)
        try db.execute(literal: "DELETE FROM schema_routine WHERE profileID = \(profileID) AND \(literal: outside)")
        for id in changes { try countRoutines(ofChange: id, profileID: profileID, db) }
    }

    // MARK: Reading

    /// The current version of every routine, without `text`.
    public func currentRoutines(profileID: UUID) throws -> [SchemaRoutineRecord] {
        try read { db in
            try Row.fetchAll(db, sql: """
                SELECT \(Self.routineColumns), NULL AS text FROM schema_routine INDEXED BY schema_routine_current
                WHERE profileID = ? AND removedAt IS NULL ORDER BY database, name, kind, onDatabase, onTable
                """, arguments: [profileID]).map(SchemaRoutineRecord.init(row:))
        }
    }

    /// The tables, views and routines of which a closed version is kept and
    /// that are not there any more. One of a schema that was taken out of the
    /// scope is not among them: its versions are deleted.
    package func formerNames(
        profileID: UUID
    ) throws -> (objects: [(database: String?, name: String)], routines: [SchemaRoutineKey]) {
        try read { db in
            let objects = try Row.fetchAll(db, sql: """
                SELECT database, name FROM schema_object WHERE profileID = ?1 AND removedAt IS NOT NULL
                EXCEPT SELECT database, name FROM schema_object WHERE profileID = ?1 AND removedAt IS NULL
                """, arguments: [profileID])
            let key = "database, name, kind, onDatabase, onTable"
            let routines = try Row.fetchAll(db, sql: """
                SELECT \(key) FROM schema_routine WHERE profileID = ?1 AND removedAt IS NOT NULL
                EXCEPT SELECT \(key) FROM schema_routine WHERE profileID = ?1 AND removedAt IS NULL
                """, arguments: [profileID])
            return (objects.map { (SchemaNamespace.read($0["database"]), $0["name"]) }, routines.map(SchemaRoutineKey.init(row:)))
        }
    }

    /// The masked texts by the `id` of their version. One without a text is
    /// not among them, nor is a current one whose text was read in the place
    /// that the connection led to before.
    public func routineTexts(ids: [Int64]) throws -> [Int64: String] {
        try read { db in
            var texts: [Int64: String] = [:]
            let text = try db.cachedStatement(sql: """
                SELECT text FROM schema_routine WHERE id = ? AND (textReadAt IS NOT NULL OR removedAt IS NOT NULL)
                """)
            for id in ids {
                guard let row = try Row.fetchOne(text, arguments: [id]) else { continue }
                texts[id] = StoredDefinition.fromDatabaseValue(row[0])?.text
            }
            return texts
        }
    }

    /// What the current routines use, or those alone that use `target`. Names
    /// are compared as they are written, and a target without `database` is
    /// one whose schema is not known.
    public func routineUses(
        profileID: UUID, of target: (database: String?, name: String)? = nil
    ) throws -> [SchemaRoutineUseRecord] {
        var arguments: StatementArguments = [profileID]
        if let target { arguments += [SchemaNamespace.stored(target.database), target.name] }
        return try read { db in
            try Row.fetchAll(db, sql: Self.routineUsesSQL(ofOne: target != nil), arguments: arguments).map { row in
                SchemaRoutineUseRecord(
                    routine: SchemaRoutineKey(row: row), targetDatabase: row["targetDatabase"], targetName: row["targetName"],
                    targetKind: row["targetKind"], action: row["action"], basis: row["basis"]
                )
            }
        }
    }

    static func routineUsesSQL(ofOne: Bool) -> String {
        """
        SELECT r.database, r.name, r.kind, r.onDatabase, r.onTable, u.targetDatabase, u.targetName, u.targetKind, u.action, u.basis
        FROM schema_routine_use u INDEXED BY schema_routine_use_target CROSS JOIN schema_routine r ON r.id = u.routineID
        WHERE u.profileID = ? \(ofOne ? "AND u.targetDatabase = ? AND u.targetName = ?" : "")
        ORDER BY r.database, r.name, r.kind, r.onDatabase, r.onTable, u.targetDatabase, u.targetName, u.targetKind, u.action, u.basis
        """
    }

    /// Every kept version of one routine with its text, newest first. Between
    /// two of them the routine can have been gone.
    public func routineVersions(profileID: UUID, of key: SchemaRoutineKey) throws -> [SchemaRoutineRecord] {
        try read { db in
            try Row.fetchAll(db, sql: """
                SELECT \(Self.routineColumns), text FROM schema_routine INDEXED BY schema_routine_name
                WHERE profileID = ? AND database = ? AND name = ? AND kind = ? AND onDatabase = ? AND onTable = ? ORDER BY id DESC
                """, arguments: key.arguments(of: profileID)).map(SchemaRoutineRecord.init(row:))
        }
    }

    /// The routines that change `changeID` added, changed and removed, or
    /// only what it did to `key`. One that was changed has an `after` with a
    /// `previousID`, and no `before` once that version is deleted.
    ///
    /// Without their texts thousands are listed at once; `routineTexts(ids:)`
    /// has those of a few.
    public func routineChanges(
        profileID: UUID, changeID: Int64, of key: SchemaRoutineKey? = nil, withTexts: Bool = true
    ) throws -> [(before: SchemaRoutineRecord?, after: SchemaRoutineRecord?)] {
        let ofOne = key == nil ? "" : "AND database = ? AND name = ? AND kind = ? AND onDatabase = ? AND onTable = ?"
        let arguments = (key?.arguments(of: profileID) ?? [profileID]) + [changeID]
        return try read { db in
            let columns = "SELECT \(Self.routineColumns), \(withTexts ? "text" : "NULL AS text") FROM schema_routine"
            let order = "ORDER BY database, name, kind, onDatabase, onTable, id"
            let version = try db.cachedStatement(sql: "\(columns) WHERE id = ?")
            var changes: [(before: SchemaRoutineRecord?, after: SchemaRoutineRecord?)] = []
            for row in try Row.fetchAll(
                db, sql: "\(columns) WHERE profileID = ? \(ofOne) AND changeID = ? \(order)", arguments: arguments
            ) {
                let after = SchemaRoutineRecord(row: row)
                let before = try after.previousID.flatMap { try Row.fetchOne(version, arguments: [$0]) }
                changes.append((before.map(SchemaRoutineRecord.init(row:)), after))
            }
            for row in try Row.fetchAll(
                db, sql: "\(columns) WHERE profileID = ? \(ofOne) AND removedByChangeID = ? AND replaced = 0 \(order)", arguments: arguments
            ) {
                changes.append((SchemaRoutineRecord(row: row), nil))
            }
            return changes
        }
    }

    /// The changes that touched one routine, newest first, with the counts of
    /// that routine alone.
    public func routineChangeMarks(profileID: UUID, of key: SchemaRoutineKey) throws -> [SchemaChangeRecord] {
        try read { db in
            try SchemaChangeRecord.fetchAll(db, sql: Self.changeMarksOfOneRoutineSQL, arguments: key.arguments(of: profileID))
        }
    }

    /// From the versions of the routine to their changes, so the cost grows
    /// with these and not with all that is recorded.
    static let changeMarksOfOneRoutineSQL = """
        WITH version AS (
            SELECT changeID, removedByChangeID, previousID, replaced FROM schema_routine INDEXED BY schema_routine_name
            WHERE profileID = ?1 AND database = ?2 AND name = ?3 AND kind = ?4 AND onDatabase = ?5 AND onTable = ?6
        ), entry AS (
            SELECT changeID AS id, previousID IS NULL AS isNew, previousID IS NOT NULL AS isOther, 0 AS isGone
            FROM version WHERE changeID IS NOT NULL
            UNION ALL
            SELECT removedByChangeID, 0, 0, 1 FROM version WHERE removedByChangeID IS NOT NULL AND replaced = 0
        )
        SELECT c.id, c.profileID, c.at, c.previousCheckAt, c.finishedAt, c.place, 0 AS added, 0 AS changed, 0 AS removed,
            0 AS relationsAdded, 0 AS relationsRemoved, 0 AS rulesChanged, SUM(entry.isNew) AS routinesAdded,
            SUM(entry.isOther) AS routinesChanged, SUM(entry.isGone) AS routinesRemoved, c.routineListGaps,
            c.isAfterMove
        FROM entry CROSS JOIN schema_change c ON c.id = entry.id
        GROUP BY c.id ORDER BY c.at DESC, c.id DESC
        """

    /// Every routine that the kept history names, also those that were
    /// removed, by name.
    public func recordedRoutines(profileID: UUID) throws -> [SchemaRoutineKey] {
        try read { db in
            try Row.fetchAll(db, sql: """
                SELECT DISTINCT database, name, kind, onDatabase, onTable FROM schema_routine INDEXED BY schema_routine_name
                WHERE profileID = ? ORDER BY name, database, kind, onDatabase, onTable
                """, arguments: [profileID]).map(SchemaRoutineKey.init(row:))
        }
    }
}
