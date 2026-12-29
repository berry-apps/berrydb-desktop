import BerryDriverKit

/// A change of comments in one database: what the server says now, the
/// statements for a review, and the run.
public struct CommentPlan: Sendable {
    /// What the statements write, in their order, with the comment that is
    /// there now as `old`. An edit whose text is there already is left out.
    public let edits: [CommentEdit]
    public let refused: [(edit: CommentEdit, obstacle: CommentObstacle)]
    /// Those of `edits` for which the server has another comment than the
    /// `old` that was wanted. A review shows only the start of what goes, so
    /// what somebody has written since could be lost unseen.
    public let changed: [CommentEdit]
    public let statements: [PlannedStatement]
    /// The one all objects are in; nil where no statement can change which
    /// one a name means.
    public let database: String?
    private let steps: [Step]

    private struct Step: Sendable, Equatable {
        let statement: PlannedStatement
        /// MySQL and MariaDB: more than one for the columns of a table.
        let edits: [CommentEdit]
        /// What the login lacks when the server refuses the statement for
        /// want of a privilege.
        let right: CommentObstacle
        /// Whether the server refuses it where it would copy the table.
        let isInPlace: Bool

        /// Neither `String` nor `PlannedStatement` tells two normalization
        /// forms of a text apart.
        private var texts: [String?] { [statement.sql.spelledOut] + edits.map { $0.old?.spelledOut } }

        static func == (one: Step, other: Step) -> Bool { one.texts == other.texts && one.right == other.right }
    }

    private init(
        _ steps: [Step] = [], refused: [(edit: CommentEdit, obstacle: CommentObstacle)], changed: Set<CommentEdit> = [],
        database: String?, dialect: any SQLDialect
    ) {
        self.steps = steps
        self.refused = refused
        self.database = database
        edits = steps.flatMap(\.edits)
        self.changed = edits.filter(changed.contains)
        statements = steps.map(\.statement).markingNonTransactional(dialect)
    }

    /// Reads what the server says now: the comments, and on MySQL and MariaDB
    /// the whole definition of every column that gets one. The kind of an edit
    /// does not count, and its `old` only for `changed`. For the same place the
    /// last edit counts, and an empty text is no comment. All objects have to
    /// be in the database of the first one. Without a `catalog` that is the
    /// current one, and the plan stays with it.
    public static func read(_ wanted: [CommentEdit], on session: Session) async throws -> CommentPlan {
        let database = try await Self.database(of: wanted, on: session)
        let session = session.requiring(database: database)
        return try await SchemaCatalog(session: session).keepingTransaction { try await load(wanted, in: database, on: session) }
    }

    /// After a `USE`, the same name can mean a table of another database.
    private static func database(of wanted: [CommentEdit], on session: Session) async throws -> String? {
        if let named = wanted.first?.object.catalog { return named }
        guard let switching = session.connection as? any DatabaseSwitching, !switching.objectNamesCarryDatabase else { return nil }
        if let required = session.requiredDatabase { return required }
        // This waits for a running statement without the notice that a wait
        // for the gate has, so a caller that knows the `catalog` gives it.
        return try await switching.currentDatabase()
    }

    /// Those that the statement at `position` of `statements` writes. Every
    /// one of `edits` belongs to one statement, and a statement of MySQL or
    /// MariaDB has all the columns of its table.
    public func edits(ofStatement position: Int) -> [CommentEdit] { steps[position].edits }

    // MARK: - Running

    /// Runs nothing, and throws `TableChangedError`, when a comment or a
    /// definition is no longer as it was read. Returns the number of
    /// statements. `onStep` gets the position of a statement about to run.
    ///
    /// MySQL and MariaDB save each statement for itself, so there the place of
    /// each further one is read again right before it. What changed by then
    /// stops the run as a refused statement does: `failedAt.error` of the
    /// `PartialApplyError` is the `TableChangedError`.
    ///
    /// An ALTER TABLE that another session is still running is not seen by
    /// that: SHOW CREATE TABLE gives the definition from before it, and the
    /// statement here waits until it is done. `inPlace` keeps the values of
    /// the column then. What the other session changed without a copy of the
    /// table, a default or whether NULL is allowed, can still be taken back.
    ///
    /// No statement waits for a lock for longer than
    /// `OnlineSchemaChange.lockWait`, since others that want the table can line
    /// up behind it, and a comment can be written again
    /// (https://dev.mysql.com/doc/refman/8.4/en/metadata-locking.html).
    public func run(
        on session: Session, authorization: WriteAuthorization? = nil, onStep: (@Sendable (Int) async -> Void)? = nil
    ) async throws -> Int {
        // There are none for an engine without such a limit.
        guard !steps.isEmpty, let online = OnlineSchemaChange(session.config.driver) else { return 0 }
        let session = session.requiring(database: database), sqls = statements.map(\.sql)
        let approval = try await QueryService.authorization(for: sqls, on: session, given: authorization)
        defer { if authorization == nil { approval.finish() } }
        return try await session.alone(for: .schemaChange) { () async throws -> Int in
            let wait = LockWaitLimit(online, on: session, isLocal: online == .postgres)
            let check: @Sendable () async throws -> Void = {
                let now = try await Self.load(edits, in: database, on: session)
                guard now.steps == steps else {
                    let changed = steps.first { !now.steps.contains($0) } ?? steps[0]
                    throw TableChangedError(table: changed.edits[0].object)
                }
                try await wait.readFormer()
            }
            let beforeEach: @Sendable (Int) async throws -> Void = { index in
                if index == 0 {
                    try await wait.set(online.limitingWait(to: OnlineSchemaChange.lockWait, isLocal: wait.isLocal))
                } else if online == .mysql {
                    // The first one was just read.
                    let step = steps[index]
                    guard try await Self.load(step.edits, in: database, on: session).steps == [step] else {
                        throw TableChangedError(table: step.edits[0].object)
                    }
                }
                await onStep?(index)
            }
            do {
                let count = try await TransactionScope.run(
                    sqls, on: session, changesSchema: true, authorization: approval, namesFailure: true, check: check, beforeEach: beforeEach
                )
                await wait.putBack()
                return count
            } catch {
                await wait.putBack()
                throw error
            }
        }
    }

    /// What a run left in the database.
    public struct Outcome: Sendable, Equatable {
        /// In a transaction that the user holds open, on PostgreSQL and SQL
        /// Server, these ran, and a ROLLBACK still takes them back.
        public let saved: [CommentEdit]
        /// No answer came, so these may be saved or not.
        public let unknown: [CommentEdit]
        /// Set when the server refused a statement for want of a privilege.
        public internal(set) var missingRight: CommentObstacle?
        /// Set when MySQL or MariaDB refused a statement because it would
        /// have had to copy the table for it.
        public internal(set) var needsCopy = false
        /// Set when nothing was saved because another session kept a lock for
        /// longer than the statement waits.
        public internal(set) var isLocked = false
    }

    /// `error` is what `run` threw; nil when it returned.
    public func outcome(endedBy error: (any Error)?) -> Outcome {
        let reach = RunReach(of: steps.count, endedBy: error)
        let failed = (error as? PartialApplyError)?.failedAt.index ?? (error as? UndoneApplyError)?.failedAt.index
        var outcome = Outcome(
            saved: (0..<reach.applied).flatMap(edits(ofStatement:)), unknown: reach.open.flatMap(edits(ofStatement:)), missingRight: nil
        )
        guard let failed, steps.indices.contains(failed), let reason = error?.ofStatement as? DriverError else { return outcome }
        if reason.isRefusal { outcome.missingRight = steps[failed].right }
        // Not supported, without and with the reason
        // (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html).
        if steps[failed].isInPlace, case .queryFailed(_, let code, _) = reason { outcome.needsCopy = code == 1845 || code == 1846 }
        if outcome.saved.isEmpty, outcome.unknown.isEmpty { outcome.isLocked = OnlineSchemaChange.isEndOfWait(reason) }
        return outcome
    }

    // MARK: - Planning

    /// What the server has at the place of an edit.
    private struct Found {
        var kind = CommentEdit.Kind.table
        var old: String?
        var obstacle: CommentObstacle?
        /// Of a column on MySQL and MariaDB.
        var definition: ColumnDefinition?
    }

    private static func load(_ wanted: [CommentEdit], in database: String?, on session: Session) async throws -> CommentPlan {
        let driver = session.config.driver
        let catalog = wanted.first?.object.catalog
        var refused: [(edit: CommentEdit, obstacle: CommentObstacle)] = []
        var open: [CommentEdit] = []
        for edit in settled(wanted, driver: driver) {
            if let obstacle = edit.object.catalog == catalog ? edit.obstacle(on: driver) : CommentObstacle.notFound {
                refused.append((edit, obstacle))
            } else {
                open.append(edit)
            }
        }
        guard !open.isEmpty else { return CommentPlan(refused: refused, database: database, dialect: session.dialect) }

        let dialect = await UserDesign.dialect(for: session)
        let found = try await driver == .mysql
            ? definitions(of: open, on: session) : catalogFacts(of: open, on: session, dialect: dialect)
        /// Those of one statement each, with the definitions of its columns.
        var groups: [(edits: [CommentEdit], columns: [ColumnDefinition])] = []
        var changed: Set<CommentEdit> = []
        for (wanted, found) in zip(open, found) {
            guard let found else {
                refused.append((wanted, .notFound))
                continue
            }
            let edit = CommentEdit(object: wanted.object, kind: found.kind, column: wanted.column, old: found.old, new: wanted.new)
            if found.obstacle != .notRead, (edit.old ?? "").spelledOut == (edit.new ?? "").spelledOut { continue }
            if let obstacle = found.obstacle ?? edit.obstacle(on: driver) {
                refused.append((edit, obstacle))
                continue
            }
            if (edit.old ?? "").spelledOut != (wanted.old ?? "").spelledOut { changed.insert(edit) }
            guard let column = found.definition else {
                groups.append(([edit], []))
                continue
            }
            if let blocked = alteration([edit], of: [column], dialect: dialect).plan.blocked.first {
                refused.append((edit, .column(blocked.reason)))
            } else if let place = groups.firstIndex(where: { !$0.columns.isEmpty && $0.edits[0].object == edit.object }) {
                groups[place].edits.append(edit)
                groups[place].columns.append(column)
            } else {
                groups.append(([edit], [column]))
            }
        }
        var steps: [Step] = []
        for (edits, columns) in groups {
            let statement = try columns.isEmpty
                ? edits[0].statement(dialect: dialect, driver: driver).map { PlannedStatement(sql: $0) }
                : alteration(edits, of: columns, dialect: dialect).plannedStatements(dialect: dialect).first.map(inPlace)
            guard let statement else {
                refused += edits.map { (edit: $0, obstacle: CommentObstacle.notRead) }
                continue
            }
            let right: CommentObstacle = driver == .postgres ? .notOwner : missingAlter(edits[0].object, dialect: dialect)
            steps.append(Step(statement: statement, edits: edits, right: right, isInPlace: !columns.isEmpty))
        }
        return CommentPlan(steps, refused: refused, changed: changed, database: database, dialect: dialect)
    }

    private static func missingAlter(_ object: TableRef, dialect: any SQLDialect) -> CommentObstacle {
        .missingPrivilege("ALTER ON \(dialect.qualifiedName(of: object))")
    }

    /// Every place once. A name without a schema gets the usual one of the
    /// server, so that the statement names what was read.
    private static func settled(_ wanted: [CommentEdit], driver: DriverID) -> [CommentEdit] {
        let schema: String? = switch driver {
        case .postgres: "public"
        case .sqlserver: "dbo"
        default: nil
        }
        var places: [[String?]: Int] = [:]
        var edits: [CommentEdit] = []
        for edit in wanted {
            let object = TableRef(database: edit.object.database ?? schema, name: edit.object.name, catalog: edit.object.catalog)
            let new = edit.new.flatMap { $0.isEmpty ? nil : $0 }
            let settled = CommentEdit(object: object, kind: edit.kind, column: edit.column, old: edit.old, new: new)
            let place = [object.catalog, object.spelledOut, edit.column?.spelledOut]
            if let known = places[place] {
                edits[known] = settled
            } else {
                places[place] = edits.count
                edits.append(settled)
            }
        }
        return edits
    }

    // MARK: - MySQL and MariaDB

    /// The table with these columns alone, before and after.
    private static func alteration(
        _ edits: [CommentEdit], of columns: [ColumnDefinition], dialect: any SQLDialect
    ) -> TableAlteration {
        let table = edits[0].object, columns = columns.map(writingJSON)
        var original = TableDesign(
            name: table.name, database: table.database, columns: columns.map { ColumnDesign(name: $0.name) }, catalog: table.catalog
        )
        original.take(columns)
        var edited = original
        for (place, edit) in edits.enumerated() {
            // Not `stringLiteral`: a comment has to be a quoted string.
            let clause = edit.new.map { "COMMENT \(dialect.plainQuotedString($0))" }
            edited.columns[place].definition?.text?.set(.other("COMMENT"), to: clause)
        }
        return TableAlteration(original: original, edited: edited, driver: .mysql)
    }

    /// MariaDB shows a `json` column as the `longtext` with a check that it is
    /// (https://mariadb.com/docs/server/reference/data-types/string-data-types/json),
    /// and takes that text for a change of the type, which needs a copy. The
    /// type `json` sets the collation too, so a column whose text does not name
    /// that one stays as it is written.
    private static func writingJSON(_ column: ColumnDefinition) -> ColumnDefinition {
        let name = column.name.replacingOccurrences(of: "`", with: "``")
        guard var text = column.text, text.type.lowercased() == "longtext", text.value(of: .characterSet) == "utf8mb4",
              text.value(of: .collation) == "utf8mb4_bin", text.value(of: .other("CHECK")) == "(json_valid(`\(name)`))" else { return column }
        text.type = "json"
        text.removeCharacterSet()
        var column = column
        column.text = text
        return column
    }

    /// Lets the server refuse the statement where it would copy the table. A
    /// comment alone needs no copy of most tables, and going back to another
    /// type does ("Changing the column data type is only supported with ALGORITHM=COPY",
    /// https://dev.mysql.com/doc/refman/8.4/en/innodb-online-ddl-operations.html).
    ///
    /// LOCK=NONE is no replacement: MariaDB copies a table under it as well
    /// since 11.2. ALGORITHM=INSTANT is unknown to older servers
    /// (https://mariadb.com/docs/server/reference/sql-statements/data-definition/alter/alter-table).
    private static func inPlace(_ statement: PlannedStatement) -> PlannedStatement {
        PlannedStatement(sql: statement.sql(adding: "ALGORITHM=INPLACE"), risks: statement.risks, changes: statement.changes)
    }

    /// Nil for what is not there.
    private static func definitions(of edits: [CommentEdit], on session: Session) async throws -> [Found?] {
        guard let reader = session.introspector as? any TableRulesReading & ColumnDefinitionReading else {
            return edits.map { _ in Found(obstacle: .notRead) }
        }
        var tables: [TableRef] = []
        for edit in edits where !tables.contains(edit.object) { tables.append(edit.object) }
        let rules = try await reader.rulesWithoutKeys(of: tables)
        var definitions: [TableRef: [ColumnDefinition]] = [:]
        for table in tables where rules[table]?.comment != nil && edits.contains(where: { $0.object == table && $0.column != nil }) {
            definitions[table] = try await TableDesign.orNil { try await reader.columnDefinitions(of: table) } ?? []
        }
        let refusing = try await versionedTables(in: tables, rules: rules, on: session)
        return edits.map { edit -> Found? in
            guard let facts = rules[edit.object] else { return nil }
            if facts.viewText != nil || facts.unknown?.contains("view_text") == true { return Found(kind: .view) }
            guard let comment = facts.comment else { return Found(obstacle: .notRead) }
            guard let name = edit.column else { return Found(old: comment.isEmpty ? nil : comment) }
            let columns = definitions[edit.object] ?? []
            guard !columns.isEmpty else { return Found(obstacle: .notRead) }
            guard let column = columns.first(where: { $0.name.spelledOut == name.spelledOut }) else { return nil }
            let known = facts.columns.first { $0.name.spelledOut == name.spelledOut }
            let isReadable = column.text.map { hasComment(of: known, $0) } ?? false
            var obstacle: BlockedEdit.Reason?
            if refusing.contains(edit.object) { obstacle = .columnHas("system_versioning_alter_history = ERROR") }
            if !isReadable { obstacle = .columnUnreadable }
            return Found(old: known?.comment, obstacle: obstacle.map { .column($0) }, definition: column)
        }
    }

    /// Those of which MariaDB keeps the history, when the session lets no
    /// column of them be changed, which is the default. The comment of the
    /// table itself can be
    /// (https://mariadb.com/docs/server/reference/sql-structure/temporal-tables/system-versioned-tables).
    private static func versionedTables(
        in tables: [TableRef], rules: [TableRef: TableRules], on session: Session
    ) async throws -> Set<TableRef> {
        let versioned = tables.filter { rules[$0]?.options?.contains("WITH SYSTEM VERSIONING") == true }
        guard !versioned.isEmpty else { return [] }
        let setting = try await SavedRowReader.query("SELECT @@SESSION.system_versioning_alter_history AS setting", on: session)
        return setting.first?.value(of: "setting")?.displayString?.uppercased() == "ERROR" ? Set(versioned) : []
    }

    /// Whether the text of a column has the comment that the catalog says, as
    /// one string. Where a mode keeps something else out of the text, the
    /// definition has an obstacle.
    private static func hasComment(of known: TableRules.Column?, _ text: ColumnClauses) -> Bool {
        // Whatever stood behind the string would go with it.
        let comments = text.clauses.filter { $0.kind == .other("COMMENT") }.map { CatalogToken.all(in: $0.value, readsBackslashes: true) }
        return comments.count == (known?.comment == nil ? 0 : 1) && comments.allSatisfy { $0.count == 1 && $0[0].kind == .string }
    }

    // MARK: - PostgreSQL and SQL Server

    /// Far from the length a statement can have.
    private static let placesPerQuery = 50

    /// Nil for what is not there.
    private static func catalogFacts(
        of edits: [CommentEdit], on session: Session, dialect: any SQLDialect
    ) async throws -> [Found?] {
        let isPostgres = session.config.driver == .postgres
        var found = [Found?](repeating: nil, count: edits.count)
        for start in stride(from: 0, to: edits.count, by: placesPerQuery) {
            let places = start..<min(start + placesPerQuery, edits.count)
            let sql = places.map { isPostgres ? postgresQuery(edits[$0], at: $0, dialect: dialect) : sqlServerQuery(edits[$0], at: $0) }
            for row in try await SavedRowReader.query(sql.joined(separator: "\nUNION ALL\n"), on: session) {
                func number(_ column: String) -> Int? {
                    guard case .int(let number)? = row.value(of: column) else { return nil }
                    return Int(number)
                }
                guard let place = number("place"), places.contains(place), number("is_there") == 1 else { continue }
                let edit = edits[place]
                var facts = Found()
                switch row.value(of: "kind")?.displayString {
                case "v"?: facts.kind = .view
                case "m"?: facts.kind = .materializedView
                default: break
                }
                if number("has_comment") == 1 {
                    if case .text(let text)? = row.value(of: "comment") { facts.old = text } else { facts.old = "" }
                }
                if number("in_memory") == 1 {
                    facts.obstacle = .memoryOptimized
                } else if number("is_text") != 1 {
                    facts.obstacle = .notRead
                } else if number("may_comment") != 1 {
                    facts.obstacle = isPostgres ? .notOwner : missingAlter(edit.object, dialect: dialect)
                }
                found[place] = facts
            }
        }
        return found
    }

    /// The owner, and who has the rights of that role, may comment
    /// (`object_ownercheck` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/catalog/aclchk.c).
    private static func postgresQuery(_ edit: CommentEdit, at place: Int, dialect: any SQLDialect) -> String {
        let column = edit.column.map { "a.attname = \(dialect.stringLiteral($0))" } ?? "false"
        return """
            SELECT \(place) AS place, CASE c.relkind WHEN 'v' THEN 'v' WHEN 'm' THEN 'm' ELSE 't' END AS kind,
                   \(edit.column == nil ? "1" : "CASE WHEN a.attnum IS NULL THEN 0 ELSE 1 END") AS is_there,
                   CASE WHEN pg_has_role(c.relowner, 'USAGE') THEN 1 ELSE 0 END AS may_comment, 0 AS in_memory, 1 AS is_text,
                   CASE WHEN d.description IS NULL THEN 0 ELSE 1 END AS has_comment, d.description AS comment
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped AND \(column)
            LEFT JOIN pg_catalog.pg_description d ON d.classoid = 'pg_catalog.pg_class'::regclass AND d.objoid = c.oid
                 AND d.objsubid = \(edit.column == nil ? "0" : "a.attnum")
            WHERE n.nspname = \(dialect.stringLiteral(edit.object.database ?? "public"))
                  AND c.relname = \(dialect.stringLiteral(edit.object.name)) AND c.relkind IN ('r', 'p', 'v', 'm')
            """
    }

    /// Asks for the right as well: the procedures want ALTER on the object
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-addextendedproperty-transact-sql).
    /// `sys.tables.is_memory_optimized` came with SQL Server 2014, so an older
    /// one would refuse the query; a property it does not know is NULL
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/objectproperty-transact-sql).
    private static func sqlServerQuery(_ edit: CommentEdit, at place: Int) -> String {
        let column = edit.column.map { "c.name = \(SQLQuoting.unicode($0))" } ?? "1 = 0"
        return """
            SELECT \(place) AS place, CASE o.type WHEN 'V' THEN 'v' ELSE 't' END AS kind,
                   \(edit.column == nil ? "1" : "CASE WHEN c.column_id IS NULL THEN 0 ELSE 1 END") AS is_there,
                   CASE WHEN HAS_PERMS_BY_NAME(QUOTENAME(s.name) + N'.' + QUOTENAME(o.name), N'OBJECT', N'ALTER') = 1
                        THEN 1 ELSE 0 END AS may_comment,
                   CASE WHEN OBJECTPROPERTY(o.object_id, 'TableIsMemoryOptimized') = 1 THEN 1 ELSE 0 END AS in_memory,
                   CASE WHEN p.value IS NULL OR CONVERT(nvarchar(128), SQL_VARIANT_PROPERTY(p.value, 'BaseType'))
                             IN (N'nvarchar', N'varchar', N'nchar', N'char') THEN 1 ELSE 0 END AS is_text,
                   CASE WHEN p.major_id IS NULL THEN 0 ELSE 1 END AS has_comment, CONVERT(nvarchar(4000), p.value) AS comment
            FROM sys.objects o
            JOIN sys.schemas s ON s.schema_id = o.schema_id
            LEFT JOIN sys.columns c ON c.object_id = o.object_id AND \(column)
            LEFT JOIN sys.extended_properties p ON p.class = 1 AND p.name = N'MS_Description' AND p.major_id = o.object_id
                 AND p.minor_id = \(edit.column == nil ? "0" : "c.column_id")
            WHERE s.name = \(SQLQuoting.unicode(edit.object.database ?? "dbo"))
                  AND o.name = \(SQLQuoting.unicode(edit.object.name)) AND o.type IN ('U', 'V')
            """
    }
}
