import BerryDriverKit

/// The catalog of a database as a backup needs it. Every definition is the
/// text of PostgreSQL's own functions, such as `pg_get_constraintdef`
/// (https://www.postgresql.org/docs/current/functions-info.html#FUNCTIONS-INFO-CATALOG),
/// so nothing of a definition has to be understood here.
struct PostgresCatalog: Sendable {
    struct Relation: Sendable {
        var oid: Int64
        var schema: String
        var name: String
        /// `pg_class.relkind`.
        var kind: String
        var isUnlogged = false
        /// `name=value` each.
        var options: [String] = []
        var isPopulated = true
        var hasRowSecurity = false
        var forcesRowSecurity = false
        /// `pg_class.relreplident`.
        var replicaIdentity = "d"
        var partitionBound: String?
        var partitionKey: String?
        /// The tables this one inherits from or is a partition of.
        var parents: [Int64] = []
        /// A row security policy applies to the user who reads.
        var hidesRows = false
        var viewDefinition: String?

        var isTable: Bool { kind == "r" || kind == "p" }
        var isView: Bool { kind == "v" || kind == "m" }
    }

    struct Column: Sendable {
        var relation: Int64
        var number: Int64
        var name: String
        var type: String
        var isNotNull = false
        /// `a` for GENERATED ALWAYS, `d` for BY DEFAULT, empty for none.
        var identity = ""
        /// `s` for STORED, `v` for VIRTUAL, empty for none.
        var generated = ""
        /// The default, or the expression of a generated column.
        var expression: String?
        /// Only when it is not the type's own.
        var collation: String?
        /// Type oid without the domains around it.
        var baseType: Int64 = 0
        /// Only when it is not the name PostgreSQL makes up.
        var notNullName: String?
        var notNullIsNotInherited = false
        /// False for a NOT NULL that existing rows were not checked for.
        var notNullIsValid = true
    }

    struct Constraint: Sendable {
        var oid: Int64
        /// The table, or 0 for a constraint of a domain.
        var relation: Int64
        var domain: Int64 = 0
        var name: String
        /// `pg_constraint.contype`.
        var type: String
        var definition: String
        /// The table whose constraint made this one, or 0.
        var inheritedFrom: Int64 = 0
        var index: Int64 = 0
        /// Empty for a check of the whole row and for an expression.
        var columns: [String] = []
        var isEnforced = true
        var isValidated = true
    }

    struct Index: Sendable {
        var oid: Int64
        var relation: Int64
        var schema: String
        var name: String
        var definition: String
        var isClustered = false
        var isReplicaIdentity = false
        var isValid = true
        /// The index of the partitioned table this one is a part of.
        var parent: Int64?
        /// Made by a constraint, and not by a statement of its own.
        var isOfConstraint = false
    }

    struct Sequence: Sendable {
        var oid: Int64
        var schema: String
        var name: String
        var type = "bigint"
        var start: Int64 = 1
        var increment: Int64 = 1
        var minimum: Int64 = 1
        var maximum = Int64.max
        var cache: Int64 = 1
        var cycles = false
        var isUnlogged = false
        /// The column it belongs to.
        var owner: Int64?
        var ownerColumn: Int64?
        var isIdentity = false
        /// Whether this user may read the position. SELECT on a table does
        /// not include its sequences.
        var isReadable = true
    }

    struct UserType: Sendable {
        var oid: Int64
        var schema: String
        var name: String
        /// `pg_type.typtype`.
        var kind: String
        /// Set on an array type: the type of its elements.
        var arrayOf: Int64?
        /// The relation of a composite type; a table has such a type too.
        var relation: Int64 = 0
        var isOfTable = false
        var base: String?
        var isNotNull = false
        var defaultValue: String?
        var collation: String?
        /// Quoted, with commas between them.
        var labels: String?
        var rangeOptions: [String] = []
        /// The canonical function of a range takes the range itself, which
        /// makes a circle this app does not write.
        var hasCanonicalFunction = false
        var multirange: Int64 = 0
    }

    struct Routine: Sendable {
        var oid: Int64
        var schema: String
        /// With its argument types, as the object list has it.
        var signature: String
        /// `pg_proc.prokind`.
        var kind: String
        var definition: String?
    }

    struct Trigger: Sendable {
        var oid: Int64
        var relation: Int64
        var name: String
        var definition: String
        /// `pg_trigger.tgenabled`.
        var enabled = "O"
        /// The function it calls.
        var function: Int64 = 0
        var isOnForeignTable = false
    }

    /// A rule, a policy or a statistics object: a statement on a table.
    struct TableStatement: Sendable {
        var kind: String
        var relation: Int64
        var name: String
        var sql: String
    }

    struct Comment: Sendable {
        /// The object it belongs to, or that object's table.
        var owner: String
        var trigger: Int64?
        /// `type` and `identity` of `pg_identify_object`.
        var type: String
        var identity: String
        var text: String
    }

    struct Extension: Sendable {
        var oid: Int64
        var name: String
        var schema: String
    }

    /// An object of the list the user chooses from that no statement of its
    /// own makes: it comes with an extension or a type.
    struct Member: Sendable {
        var schema: String
        /// Of a routine with its argument types, as the object list has it.
        var name: String
        var extensionID: Int64?
        /// The range type a constructor belongs to.
        var type: Int64?
    }

    /// `object` needs `needed` or something of the extension `extensionID`.
    /// Both are a letter for the catalog and an oid: `r` for a relation, `t`
    /// for a type, `f` for a routine.
    struct Dependency: Sendable, Hashable {
        var object: String
        var needed: String?
        var extensionID: Int64?
        /// The object cannot be created before the needed one is there. Not
        /// so for a constraint or an index, which is added later.
        var isForCreation = true
    }

    /// The effective search path, on which the definitions leave a schema
    /// out.
    var searchPath: [String] = []
    var dateStyle = "ISO, MDY"
    var intervalStyle = "postgres"
    /// Decides how the server prints a backslash in a definition: as it is
    /// while this is on, doubled otherwise, and never as `E'…'`.
    var standardStrings = "on"
    var schemas: [String] = []
    var extensions: [Extension] = []
    var relations: [Relation] = []
    var columns: [Column] = []
    var constraints: [Constraint] = []
    var indexes: [Index] = []
    var sequences: [Sequence] = []
    var types: [UserType] = []
    var routines: [Routine] = []
    var triggers: [Trigger] = []
    var tableStatements: [TableStatement] = []
    var comments: [Comment] = []
    var dependencies: [Dependency] = []
    /// Read only for chosen objects.
    var members: [Member] = []
    /// What this app does not write, read only for a whole database.
    var others: [SchemaDump.LeftOut] = []
}

// MARK: - Reading

/// Reads a `PostgresCatalog` over the user's connection, with queries that
/// only read and without a transaction or a setting of its own: the user may
/// have a transaction open there. A definition leaves out the schema of a
/// name that the session's `search_path` finds, so the path is read too, and
/// the backup sets it for the restore.
struct PostgresCatalogReader: Sendable {
    let connection: PostgresDriverConnection
    /// Only what belongs to these relations; nil reads the whole database.
    let relations: [Int64]?
    let version: Int64
    private let dialect = PostgresDialect()

    init(connection: PostgresDriverConnection, relations: [Int64]? = nil) async throws {
        self.connection = connection
        self.relations = relations
        let rows = try await connection.queryAll("SELECT current_setting('server_version_num')::bigint")
        version = rows.first?.integer(0) ?? 0
    }

    /// `ref` as the catalog holds it, or nil when there is none.
    static func oid(of ref: TableRef, on connection: PostgresDriverConnection) async throws -> Int64? {
        let dialect = PostgresDialect()
        return try await connection.queryAll(
            """
            SELECT c.oid::bigint FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = \(dialect.stringLiteral(ref.database ?? "public")) AND c.relname = \(dialect.stringLiteral(ref.name))
            """
        ).first?.integer(0)
    }

    /// The table and what is part of it, for `ddl(of:)`.
    func table() async throws -> PostgresCatalog {
        var catalog = PostgresCatalog()
        catalog.relations = try await relations()
        catalog.columns = try await columns()
        catalog.constraints = try await constraints()
        catalog.indexes = try await indexes()
        catalog.sequences = try await sequences()
        catalog.tableStatements = try await tableStatements()
        catalog.comments = try await comments()
        return catalog
    }

    func database(withOthers: Bool) async throws -> PostgresCatalog {
        var catalog = try await table()
        let path = try await connection.queryAll(
            """
            SELECT s.name::text, current_setting('DateStyle'), current_setting('IntervalStyle'),
                   current_setting('standard_conforming_strings')
            FROM (SELECT 1) one LEFT JOIN unnest(current_schemas(false)) WITH ORDINALITY s(name, position) ON true
            ORDER BY s.position
            """
        )
        catalog.searchPath = path.compactMap { $0.text(0) }
        catalog.dateStyle = path.first?.text(1) ?? catalog.dateStyle
        catalog.intervalStyle = path.first?.text(2) ?? catalog.intervalStyle
        catalog.standardStrings = path.first?.text(3) ?? catalog.standardStrings
        catalog.schemas = try await connection.queryAll(
            "SELECT n.nspname FROM pg_namespace n WHERE \(isOurs()) AND \(notOfExtension("pg_namespace", "n.oid")) ORDER BY 1"
        ).compactMap { $0.text(0) }
        catalog.extensions = try await connection.queryAll(
            """
            SELECT e.oid::bigint, e.extname, n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
            WHERE e.extname <> 'plpgsql' ORDER BY e.oid
            """
        ).compactMap { row in
            guard let oid = row.integer(0), let name = row.text(1), let schema = row.text(2) else { return nil }
            return PostgresCatalog.Extension(oid: oid, name: name, schema: schema)
        }
        catalog.types = try await types()
        catalog.routines = try await routines()
        catalog.triggers = try await triggers()
        catalog.dependencies = try await dependencies()
        if withOthers { catalog.others = try await others() } else { catalog.members = try await members() }
        return catalog
    }

    /// Not a schema of the system; `pg_` is reserved for those
    /// (https://www.postgresql.org/docs/current/ddl-schemas.html#DDL-SCHEMAS-CATALOG).
    /// Relations asked for by name are read wherever they are.
    private func isOurs() -> String {
        relations == nil ? "n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'" : "true"
    }

    /// CREATE EXTENSION makes the members of an extension
    /// (https://www.postgresql.org/docs/current/extend-extensions.html).
    static func notOfExtension(_ catalog: String, _ oid: String) -> String {
        """
        NOT EXISTS (SELECT 1 FROM pg_depend member
                    WHERE member.classid = '\(catalog)'::regclass AND member.objid = \(oid) AND member.deptype = 'e')
        """
    }

    private func notOfExtension(_ catalog: String, _ oid: String) -> String {
        relations != nil ? "true" : Self.notOfExtension(catalog, oid)
    }

    /// The constructors of a range type are part of the type and made with it
    /// (https://www.postgresql.org/docs/current/rangetypes.html#RANGETYPES-CONSTRUCT).
    static let notOfType =
        "NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'i')"

    /// Leaves out the copies of a trigger on partitions, which come with the
    /// trigger of the partitioned table. Before PostgreSQL 13 those count as
    /// internal.
    static func andNotCopied(_ version: Int64) -> String { version >= 130_000 ? "AND t.tgparentid = 0" : "" }

    func only(_ column: String) -> String {
        relations.map { "\(column) IN (\($0.map(String.init).joined(separator: ", ")))" } ?? "true"
    }

    func collationName(_ oid: String) -> String {
        """
        (SELECT quote_ident(cn.nspname) || '.' || quote_ident(co.collname)
         FROM pg_collation co JOIN pg_namespace cn ON cn.oid = co.collnamespace WHERE co.oid = \(oid))
        """
    }

    func relations() async throws -> [PostgresCatalog.Relation] {
        try await connection.queryAll(
            """
            SELECT c.oid::bigint, n.nspname, c.relname, c.relkind::text, c.relpersistence = 'u',
                   array_to_string(c.reloptions, chr(1)), c.relispopulated, c.relrowsecurity, c.relforcerowsecurity,
                   c.relreplident::text, pg_get_expr(c.relpartbound, c.oid),
                   CASE WHEN c.relkind = 'p' THEN pg_get_partkeydef(c.oid) END,
                   (SELECT string_agg(i.inhparent::text, ',' ORDER BY i.inhseqno) FROM pg_inherits i WHERE i.inhrelid = c.oid),
                   row_security_active(c.oid),
                   CASE WHEN c.relkind IN ('v', 'm') THEN pg_get_viewdef(c.oid) END
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'p', 'v', 'm') AND \(isOurs()) AND \(only("c.oid")) AND \(notOfExtension("pg_class", "c.oid"))
            ORDER BY n.nspname, c.relname
            """
        ).compactMap { row in
            guard let oid = row.integer(0), let schema = row.text(1), let name = row.text(2), let kind = row.text(3) else {
                return nil
            }
            return PostgresCatalog.Relation(
                oid: oid, schema: schema, name: name, kind: kind, isUnlogged: row.flag(4),
                options: row.text(5)?.split(separator: "\u{1}").map(String.init) ?? [],
                isPopulated: row.flag(6), hasRowSecurity: row.flag(7), forcesRowSecurity: row.flag(8),
                replicaIdentity: row.text(9) ?? "d", partitionBound: row.text(10), partitionKey: row.text(11),
                parents: row.text(12)?.split(separator: ",").compactMap { Int64($0) } ?? [],
                hidesRows: row.flag(13), viewDefinition: row.text(14)
            )
        }
    }

    /// Of tables, views and composite types.
    func columns() async throws -> [PostgresCatalog.Column] {
        // Named NOT NULL constraints came with PostgreSQL 18
        // (https://www.postgresql.org/docs/18/catalog-pg-constraint.html).
        let notNull = version >= 180_000
            ? """
            LEFT JOIN pg_constraint nn ON nn.conrelid = a.attrelid AND nn.contype = 'n' AND nn.conkey = ARRAY[a.attnum]
            """
            : "LEFT JOIN (SELECT NULL::name AS conname, false AS connoinherit, true AS convalidated) nn ON false"
        return try await connection.queryAll(
            """
            SELECT a.attrelid::bigint, a.attnum::bigint, a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull,
                   a.attidentity::text, \(version >= 120_000 ? "a.attgenerated::text" : "''"), pg_get_expr(d.adbin, d.adrelid),
                   CASE WHEN a.attcollation <> t.typcollation THEN \(collationName("a.attcollation")) END,
                   (WITH RECURSIVE base(oid, next) AS (
                        SELECT b.oid, b.typbasetype FROM pg_type b WHERE b.oid = a.atttypid
                        UNION ALL
                        SELECT b.oid, b.typbasetype FROM base JOIN pg_type b ON b.oid = base.next
                    ) SELECT base.oid::bigint FROM base WHERE base.next = 0),
                   NULLIF(nn.conname::text, c.relname || '_' || a.attname || '_not_null'),
                   COALESCE(nn.connoinherit, false), COALESCE(nn.convalidated, true)
            FROM pg_attribute a
            JOIN pg_class c ON c.oid = a.attrelid
            JOIN pg_namespace n ON n.oid = c.relnamespace
            JOIN pg_type t ON t.oid = a.atttypid
            LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            \(notNull)
            WHERE c.relkind IN ('r', 'p', 'c', 'v') AND a.attnum > 0 AND NOT a.attisdropped AND \(isOurs()) AND \(only("a.attrelid"))
            ORDER BY a.attrelid, a.attnum
            """
        ).compactMap { row in
            guard let relation = row.integer(0), let number = row.integer(1), let name = row.text(2), let type = row.text(3) else {
                return nil
            }
            return PostgresCatalog.Column(
                relation: relation, number: number, name: name, type: type, isNotNull: row.flag(4),
                identity: row.text(5) ?? "", generated: row.text(6) ?? "", expression: row.text(7), collation: row.text(8),
                baseType: row.integer(9) ?? 0, notNullName: row.text(10), notNullIsNotInherited: row.flag(11),
                notNullIsValid: row.flag(12)
            )
        }
    }

    /// The copies PostgreSQL makes of a foreign key to a partitioned table,
    /// one for each partition of it, are left out: they come with the key.
    func constraints() async throws -> [PostgresCatalog.Constraint] {
        // A check can be left unenforced since PostgreSQL 18
        // (https://www.postgresql.org/docs/18/catalog-pg-constraint.html).
        try await connection.queryAll(
            """
            SELECT k.oid::bigint, k.conrelid::bigint, k.contypid::bigint, k.conname, k.contype::text, pg_get_constraintdef(k.oid),
                   CASE WHEN p.oid IS NOT NULL THEN p.conrelid::bigint
                        WHEN k.contype = 'c' AND k.coninhcount > 0 AND NOT k.conislocal
                        THEN (SELECT min(i.inhparent::bigint) FROM pg_inherits i WHERE i.inhrelid = k.conrelid)
                        ELSE 0 END,
                   k.conindid::bigint,
                   (SELECT string_agg(a.attname, chr(1) ORDER BY u.position)
                    FROM unnest(k.conkey) WITH ORDINALITY u(number, position)
                    JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = u.number),
                   \(version >= 180_000 ? "k.conenforced" : "true"), k.convalidated
            FROM pg_constraint k
            JOIN pg_namespace n ON n.oid = k.connamespace
            LEFT JOIN pg_constraint p ON p.oid = k.conparentid AND k.conparentid <> 0
            WHERE k.contype IN ('p', 'u', 'x', 'c', 'f') AND \(isOurs()) AND \(only("k.conrelid"))
              AND (p.oid IS NULL OR p.conrelid <> k.conrelid)
            ORDER BY k.conrelid, k.conname
            """
        ).compactMap { row in
            guard let oid = row.integer(0), let relation = row.integer(1), let name = row.text(3), let type = row.text(4),
                  let definition = row.text(5) else { return nil }
            return PostgresCatalog.Constraint(
                oid: oid, relation: relation, domain: row.integer(2) ?? 0, name: name, type: type, definition: definition,
                inheritedFrom: row.integer(6) ?? 0, index: row.integer(7) ?? 0,
                columns: row.text(8)?.split(separator: "\u{1}").map(String.init) ?? [], isEnforced: row.flag(9), isValidated: row.flag(10)
            )
        }
    }

    func indexes() async throws -> [PostgresCatalog.Index] {
        try await connection.queryAll(
            """
            SELECT i.indexrelid::bigint, i.indrelid::bigint, n.nspname, c.relname, pg_get_indexdef(i.indexrelid),
                   i.indisclustered, i.indisreplident, i.indisvalid OR c.relkind = 'I',
                   (SELECT h.inhparent::bigint FROM pg_inherits h WHERE h.inhrelid = i.indexrelid),
                   EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = i.indexrelid AND k.contype IN ('p', 'u', 'x'))
            FROM pg_index i
            JOIN pg_class c ON c.oid = i.indexrelid
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE \(isOurs()) AND \(only("i.indrelid"))
            ORDER BY n.nspname, c.relname
            """
        ).compactMap { row in
            guard let oid = row.integer(0), let relation = row.integer(1), let schema = row.text(2), let name = row.text(3),
                  let definition = row.text(4) else { return nil }
            return PostgresCatalog.Index(
                oid: oid, relation: relation, schema: schema, name: name, definition: definition, isClustered: row.flag(5),
                isReplicaIdentity: row.flag(6), isValid: row.flag(7), parent: row.integer(8), isOfConstraint: row.flag(9)
            )
        }
    }

    func sequences() async throws -> [PostgresCatalog.Sequence] {
        try await connection.queryAll(
            """
            SELECT s.seqrelid::bigint, n.nspname, c.relname, format_type(s.seqtypid, NULL), s.seqstart, s.seqincrement, s.seqmin,
                   s.seqmax, s.seqcache, s.seqcycle, c.relpersistence = 'u', o.refobjid::bigint, o.refobjsubid::bigint, o.deptype = 'i',
                   has_sequence_privilege(c.oid, 'SELECT')
            FROM pg_sequence s
            JOIN pg_class c ON c.oid = s.seqrelid
            JOIN pg_namespace n ON n.oid = c.relnamespace
            LEFT JOIN pg_depend o ON o.classid = 'pg_class'::regclass AND o.objid = s.seqrelid AND o.refclassid = 'pg_class'::regclass
                                 AND o.refobjsubid > 0 AND o.deptype IN ('a', 'i')
            WHERE \(isOurs()) AND \(only("o.refobjid")) AND \(notOfExtension("pg_class", "c.oid"))
            ORDER BY n.nspname, c.relname
            """
        ).compactMap { row in
            guard let oid = row.integer(0), let schema = row.text(1), let name = row.text(2), let type = row.text(3),
                  let start = row.integer(4), let increment = row.integer(5), let minimum = row.integer(6),
                  let maximum = row.integer(7), let cache = row.integer(8) else { return nil }
            return PostgresCatalog.Sequence(
                oid: oid, schema: schema, name: name, type: type, start: start, increment: increment, minimum: minimum,
                maximum: maximum, cache: cache, cycles: row.flag(9), isUnlogged: row.flag(10), owner: row.integer(11),
                ownerColumn: row.integer(12), isIdentity: row.flag(13), isReadable: row.flag(14)
            )
        }
    }

    private func types() async throws -> [PostgresCatalog.UserType] {
        let multirange = version >= 140_000
            ? ("r.rngmultitypid::bigint", """
               (SELECT quote_ident(mn.nspname) || '.' || quote_ident(m.typname) FROM pg_type m
                JOIN pg_namespace mn ON mn.oid = m.typnamespace WHERE m.oid = r.rngmultitypid)
               """)
            : ("0::bigint", "NULL::text")
        return try await connection.queryAll(
            """
            SELECT t.oid::bigint, n.nspname, t.typname, t.typtype::text,
                   (SELECT e.oid::bigint FROM pg_type e WHERE e.typarray = t.oid),
                   t.typrelid::bigint, COALESCE(c.relkind <> 'c', false),
                   CASE WHEN t.typtype = 'd' THEN format_type(t.typbasetype, t.typtypmod) END, t.typnotnull,
                   pg_get_expr(t.typdefaultbin, 0),
                   CASE WHEN t.typtype = 'd' AND t.typcollation <> (SELECT b.typcollation FROM pg_type b WHERE b.oid = t.typbasetype)
                        THEN \(collationName("t.typcollation")) END,
                   (SELECT string_agg(quote_literal(e.enumlabel), ', ' ORDER BY e.enumsortorder) FROM pg_enum e WHERE e.enumtypid = t.oid),
                   format_type(r.rngsubtype, NULL),
                   (SELECT quote_ident(opn.nspname) || '.' || quote_ident(op.opcname) FROM pg_opclass op
                    JOIN pg_namespace opn ON opn.oid = op.opcnamespace WHERE op.oid = r.rngsubopc AND NOT op.opcdefault),
                   CASE WHEN r.rngcollation <> (SELECT b.typcollation FROM pg_type b WHERE b.oid = r.rngsubtype)
                        THEN \(collationName("r.rngcollation")) END,
                   NULLIF(r.rngsubdiff::text, '-'), \(multirange.1), \(multirange.0), COALESCE(r.rngcanonical <> 0, false)
            FROM pg_type t
            JOIN pg_namespace n ON n.oid = t.typnamespace
            LEFT JOIN pg_class c ON c.oid = t.typrelid
            LEFT JOIN pg_range r ON r.rngtypid = t.oid
            WHERE \(isOurs()) AND \(notOfExtension("pg_type", "t.oid"))
            ORDER BY n.nspname, t.typname
            """
        ).compactMap { row in
            guard let oid = row.integer(0), let schema = row.text(1), let name = row.text(2), let kind = row.text(3) else {
                return nil
            }
            let options = [
                ("subtype", 12), ("subtype_opclass", 13), ("collation", 14), ("subtype_diff", 15), ("multirange_type_name", 16),
            ].compactMap { option, index in row.text(index).map { "\(option) = \($0)" } }
            return PostgresCatalog.UserType(
                oid: oid, schema: schema, name: name, kind: kind, arrayOf: row.integer(4), relation: row.integer(5) ?? 0,
                isOfTable: row.flag(6), base: row.text(7), isNotNull: row.flag(8), defaultValue: row.text(9),
                collation: row.text(10), labels: row.text(11), rangeOptions: kind == "r" ? options : [],
                hasCanonicalFunction: row.flag(18), multirange: row.integer(17) ?? 0
            )
        }
    }

    /// The signature is the one of `objects(in:)`.
    private func routines() async throws -> [PostgresCatalog.Routine] {
        try await connection.queryAll(
            """
            SELECT p.oid::bigint, n.nspname, p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')', p.prokind::text,
                   CASE WHEN p.prokind <> 'a' THEN pg_get_functiondef(p.oid) END
            FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE \(isOurs()) AND \(notOfExtension("pg_proc", "p.oid"))
              AND \(Self.notOfType)
            ORDER BY n.nspname, p.proname, p.oid
            """
        ).compactMap { row in
            guard let oid = row.integer(0), let schema = row.text(1), let signature = row.text(2), let kind = row.text(3) else {
                return nil
            }
            return PostgresCatalog.Routine(oid: oid, schema: schema, signature: signature, kind: kind, definition: row.text(4))
        }
    }

    /// The names `objects(in:)` lists and the queries above leave out.
    private func members() async throws -> [PostgresCatalog.Member] {
        try await connection.queryAll(
            """
            SELECT n.nspname, p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
                   CASE WHEN d.deptype = 'e' THEN d.refobjid::bigint END, CASE WHEN d.deptype = 'i' THEN d.refobjid::bigint END
            FROM pg_depend d JOIN pg_proc p ON p.oid = d.objid JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE d.classid = 'pg_proc'::regclass
              AND (d.deptype = 'e' OR d.deptype = 'i' AND d.refclassid = 'pg_type'::regclass)
            UNION ALL
            SELECT n.nspname, c.relname, d.refobjid::bigint, NULL
            FROM pg_depend d JOIN pg_class c ON c.oid = d.objid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE d.classid = 'pg_class'::regclass AND d.deptype = 'e'
            """
        ).compactMap { row in
            guard let schema = row.text(0), let name = row.text(1) else { return nil }
            return PostgresCatalog.Member(schema: schema, name: name, extensionID: row.integer(2), type: row.integer(3))
        }
    }

    private func triggers() async throws -> [PostgresCatalog.Trigger] {
        try await connection.queryAll(
            """
            SELECT t.oid::bigint, t.tgrelid::bigint, t.tgname, pg_get_triggerdef(t.oid), t.tgenabled::text,
                   t.tgfoid::bigint, c.relkind = 'f'
            FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE NOT t.tgisinternal AND \(isOurs()) AND \(notOfExtension("pg_trigger", "t.oid"))
              \(Self.andNotCopied(version))
            ORDER BY n.nspname, c.relname, t.tgname
            """
        ).compactMap { row in
            guard let oid = row.integer(0), let relation = row.integer(1), let name = row.text(2), let definition = row.text(3) else {
                return nil
            }
            return PostgresCatalog.Trigger(
                oid: oid, relation: relation, name: name, definition: definition, enabled: row.text(4) ?? "O",
                function: row.integer(5) ?? 0, isOnForeignTable: row.flag(6)
            )
        }
    }

    private func tableStatements() async throws -> [PostgresCatalog.TableStatement] {
        try await connection.queryAll(
            """
            SELECT * FROM (
                SELECT 'STATISTICS', s.stxrelid::bigint, s.stxname::text, pg_get_statisticsobjdef(s.oid) FROM pg_statistic_ext s
                UNION ALL
                SELECT 'RULE', r.ev_class::bigint, r.rulename::text,
                       pg_get_ruledef(r.oid) || CASE WHEN r.ev_enabled = 'D' THEN
                           E'\\nALTER TABLE ' || r.ev_class::regclass || ' DISABLE RULE ' || quote_ident(r.rulename) || ';' ELSE '' END
                FROM pg_rewrite r WHERE r.rulename <> '_RETURN'
                UNION ALL
                SELECT 'POLICY', p.polrelid::bigint, p.polname::text,
                       'CREATE POLICY ' || quote_ident(p.polname) || ' ON ' || quote_ident(pn.nspname) || '.' || quote_ident(pc.relname)
                       || CASE WHEN p.polpermissive THEN '' ELSE ' AS RESTRICTIVE' END
                       || CASE p.polcmd WHEN 'r' THEN ' FOR SELECT' WHEN 'a' THEN ' FOR INSERT' WHEN 'w' THEN ' FOR UPDATE'
                                        WHEN 'd' THEN ' FOR DELETE' ELSE '' END
                       || CASE WHEN p.polroles = '{0}' THEN '' ELSE ' TO ' || (
                              SELECT string_agg(quote_ident(a.rolname), ', ' ORDER BY a.rolname) FROM pg_roles a WHERE a.oid = ANY (p.polroles)
                          ) END
                       || COALESCE(' USING (' || pg_get_expr(p.polqual, p.polrelid) || ')', '')
                       || COALESCE(' WITH CHECK (' || pg_get_expr(p.polwithcheck, p.polrelid) || ')', '')
                FROM pg_policy p JOIN pg_class pc ON pc.oid = p.polrelid JOIN pg_namespace pn ON pn.oid = pc.relnamespace
            ) s(kind, relation, name, sql)
            WHERE relation >= 16384 AND \(only("relation"))
            ORDER BY kind, relation, name
            """
        ).compactMap { row in
            guard let kind = row.text(0), let relation = row.integer(1), let name = row.text(2), let sql = row.text(3) else {
                return nil
            }
            return PostgresCatalog.TableStatement(kind: kind, relation: relation, name: name, sql: sql)
        }
    }

    /// The object a row of `pg_depend` or `pg_description` belongs to, as
    /// `PostgresCatalog.Dependency` names it: an index, a default, a
    /// constraint, a rule or a policy counts for its table.
    private func owner(_ alias: String) -> String {
        """
        CASE \(alias).classid
            WHEN 'pg_class'::regclass THEN 'r' || COALESCE((SELECT o.indrelid FROM pg_index o WHERE o.indexrelid = \(alias).objid), \(alias).objid)
            WHEN 'pg_type'::regclass THEN 't' || \(alias).objid
            WHEN 'pg_proc'::regclass THEN 'f' || \(alias).objid
            WHEN 'pg_namespace'::regclass THEN 'n' || \(alias).objid
            WHEN 'pg_attrdef'::regclass THEN (SELECT 'r' || o.adrelid FROM pg_attrdef o WHERE o.oid = \(alias).objid)
            WHEN 'pg_rewrite'::regclass THEN (SELECT 'r' || o.ev_class FROM pg_rewrite o WHERE o.oid = \(alias).objid)
            WHEN 'pg_trigger'::regclass THEN (SELECT 'r' || o.tgrelid FROM pg_trigger o WHERE o.oid = \(alias).objid)
            WHEN 'pg_policy'::regclass THEN (SELECT 'r' || o.polrelid FROM pg_policy o WHERE o.oid = \(alias).objid)
            WHEN 'pg_statistic_ext'::regclass THEN (SELECT 'r' || o.stxrelid FROM pg_statistic_ext o WHERE o.oid = \(alias).objid)
            WHEN 'pg_constraint'::regclass THEN (
                SELECT CASE WHEN o.conrelid <> 0 THEN 'r' || o.conrelid ELSE 't' || o.contypid END
                FROM pg_constraint o WHERE o.oid = \(alias).objid)
        END
        """
    }

    /// The dependencies `pg_dump` orders by, too. Built-in objects have oids
    /// below 16384 (`FirstNormalObjectId` in PostgreSQL's
    /// `src/include/access/transam.h`) and are always there. An object
    /// depends on a member of an extension through any catalog, an index on
    /// an operator class for example.
    private func dependencies() async throws -> [PostgresCatalog.Dependency] {
        try await connection.queryAll(
            """
            SELECT DISTINCT \(owner("d")),
                   CASE d.refclassid WHEN 'pg_class'::regclass THEN 'r' || d.refobjid WHEN 'pg_type'::regclass THEN 't' || d.refobjid
                                     WHEN 'pg_proc'::regclass THEN 'f' || d.refobjid END,
                   (SELECT e.refobjid::bigint FROM pg_depend e
                    WHERE e.classid = d.refclassid AND e.objid = d.refobjid AND e.deptype = 'e' LIMIT 1),
                   CASE d.classid
                       WHEN 'pg_class'::regclass THEN NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indexrelid = d.objid)
                       WHEN 'pg_rewrite'::regclass THEN EXISTS (SELECT 1 FROM pg_rewrite r WHERE r.oid = d.objid AND r.rulename = '_RETURN')
                       WHEN 'pg_constraint'::regclass THEN EXISTS (SELECT 1 FROM pg_constraint k WHERE k.oid = d.objid AND k.conrelid = 0)
                       ELSE d.classid IN ('pg_type'::regclass, 'pg_proc'::regclass, 'pg_attrdef'::regclass)
                   END
            FROM pg_depend d
            WHERE d.deptype IN ('n', 'a', 'i') AND d.objid >= 16384 AND d.refobjid >= 16384
              AND d.classid IN ('pg_class'::regclass, 'pg_type'::regclass, 'pg_proc'::regclass, 'pg_attrdef'::regclass,
                                'pg_rewrite'::regclass, 'pg_constraint'::regclass, 'pg_policy'::regclass)
            """
        ).compactMap { row in
            guard let object = row.text(0) else { return nil }
            let needed = row.text(1), extensionID = row.integer(2)
            guard needed != nil || extensionID != nil, needed != object else { return nil }
            return PostgresCatalog.Dependency(
                object: object, needed: extensionID == nil ? needed : nil, extensionID: extensionID, isForCreation: row.flag(3)
            )
        }
    }

    private func comments() async throws -> [PostgresCatalog.Comment] {
        let ours = relations.map { "s.owner IN (\($0.map { "'r\($0)'" }.joined(separator: ", ")))" } ?? "s.owner IS NOT NULL"
        return try await connection.queryAll(
            """
            SELECT s.owner, CASE WHEN s.classid = 'pg_trigger'::regclass THEN s.objid::bigint END, i.type, i.identity, s.description
            FROM (SELECT d.*, \(owner("d")) AS owner FROM (
                      SELECT classoid::regclass AS classid, objoid AS objid, objsubid, description FROM pg_description WHERE objoid >= 16384
                  ) d) s,
                 pg_identify_object(s.classid, s.objid, s.objsubid) i
            WHERE \(ours)
            ORDER BY i.type, i.identity
            """
        ).compactMap { row in
            guard let owner = row.text(0), let type = row.text(2), let identity = row.text(3), let text = row.text(4) else {
                return nil
            }
            return PostgresCatalog.Comment(owner: owner, trigger: row.integer(1), type: type, identity: identity, text: text)
        }
    }

    /// Objects of the database this app has no statement for. The options of
    /// a server and a user mapping, and the connection of a subscription, can
    /// hold a password, so nothing but their names is read.
    private func others() async throws -> [SchemaDump.LeftOut] {
        let catalogs = [
            ("operator", "pg_operator"), ("operator class", "pg_opclass"), ("cast", "pg_cast"), ("collation", "pg_collation"),
            ("conversion", "pg_conversion"), ("language", "pg_language"), ("transform", "pg_transform"), ("access method", "pg_am"),
            ("text search configuration", "pg_ts_config"), ("text search dictionary", "pg_ts_dict"),
            ("text search parser", "pg_ts_parser"), ("text search template", "pg_ts_template"),
            ("event trigger", "pg_event_trigger"), ("publication", "pg_publication"),
        ].map { kind, catalog in
            """
            SELECT '\(kind)', (pg_identify_object('\(catalog)'::regclass, x.oid, 0)).identity, false FROM \(catalog) x
            WHERE x.oid >= 16384 AND \(notOfExtension(catalog, "x.oid"))
            """
        }
        let named = [
            """
            SELECT CASE c.relkind WHEN 'f' THEN 'foreign table' ELSE 'relation of kind ' || c.relkind::text END,
                   n.nspname || '.' || c.relname, false
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind NOT IN ('r', 'p', 'v', 'm', 'S', 'i', 'I', 't', 'c') AND \(isOurs()) AND \(notOfExtension("pg_class", "c.oid"))
            """,
            "SELECT 'large objects', count(*)::text, false FROM pg_largeobject_metadata HAVING count(*) > 0",
            "SELECT 'foreign data wrapper', w.fdwname::text, true FROM pg_foreign_data_wrapper w WHERE \(notOfExtension("pg_foreign_data_wrapper", "w.oid"))",
            "SELECT 'foreign server', s.srvname::text, true FROM pg_foreign_server s WHERE \(notOfExtension("pg_foreign_server", "s.oid"))",
            "SELECT 'user mapping', COALESCE(m.usename::text, 'public') || ' on ' || m.srvname::text, true FROM pg_user_mappings m",
            """
            SELECT 'subscription', s.subname::text, true FROM pg_subscription s
            WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())
            """,
        ]
        return try await connection.queryAll((catalogs + named).joined(separator: "\nUNION ALL\n") + "\nORDER BY 1, 2").compactMap { row in
            guard let kind = row.text(0), let name = row.text(1) else { return nil }
            return SchemaDump.LeftOut(kind: kind, name: name, reason: row.flag(2) ? .mayHoldSecret : .notSupported)
        }
    }
}
