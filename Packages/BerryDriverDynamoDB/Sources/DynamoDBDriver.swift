import BerryDriverKit
import Foundation

/// `DatabaseDriver` for DynamoDB via PartiQL
/// — the highest-reuse of the three NoSQL/vector drivers: it implements
/// the EXISTING `DatabaseDriver` contract (not `DataSourceDriver`) because
/// DynamoDB's `ExecuteStatement`/`BatchExecuteStatement` API is SQL-shaped.
public struct DynamoDBDriver: DatabaseDriver {
    public static let id: DriverID = .dynamodb
    public static let displayName = "DynamoDB"

 // Capability matrix: "DynamoDB (V2, PartiQL)" column
    // — kept in exact lockstep with that table.
    public static let capabilities = Capabilities(
        // PartiQL has no BEGIN, COMMIT or ROLLBACK. DynamoDB groups writes
        // only when all of them are sent in one ExecuteTransaction or
        // TransactWriteItems call, of at most 100 statements or items
        // (https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_ExecuteTransaction.html),
        // and this driver sends each statement on its own.
        transactions: false,
 cancelQuery: false, // client-side cancellation only — no server-side cancel API
        multipleDatabases: false,    // each table is independent, no database concept
        schemas: false,
        explain: false,
        processList: false,
        serverSideCursor: true,      // ⚠️ NextToken — sequential pagination, no seek
        keyValueBrowser: false,      // uses standard PartiQL grid
        // No real CREATE/DROP USER — DynamoDB has no in-DB user concept,
        // access is AWS IAM, outside the driver's reach. true here only
 // makes the Users tab show a static info panel (Phase D,
        // WorkspaceViewModel.userManagementInfoMessage) instead of hiding
        // entirely — the dialect is no AccountReading, so real
        // management (userManagementSupported) is still always false.
        userManagement: true
    )

    public static let dialect: any SQLDialect = PartiQLDialect()

    public init() {}

    public func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        try config.checkTLSChoice()
        return try await DynamoDBConnection(config: config)
    }
}

/// `SQLDialect` for DynamoDB PartiQL — every rule below was verified against
/// a running `dynamodb-local`, not assumed.
public struct PartiQLDialect: SQLDialect {
    public init() {}

    /// PartiQL for DynamoDB is SELECT, INSERT, UPDATE and DELETE only
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.statements.html),
    /// so app paths send each statement on its own and say so when one
    /// fails after others were written.
    public var transactions: TransactionDialect { .none }

    /// Double-quoted, `""`-escaped — confirmed valid for table names AND
    /// attribute names/WHERE targets against dynamodb-local (`"Artist"`,
    /// `"TableName"."IndexName"` in AWS's own SELECT-with-index docs).
    public func quoteIdentifier(_ identifier: String) -> String {
        SQLQuoting.quoted(identifier, open: "\"", close: "\"")
    }

    /// No-op — verified empirically: `SELECT * FROM "T" LIMIT 10` fails on
    /// dynamodb-local with `ValidationException: Unsupported clause: LIMIT`.
    /// PartiQL SELECT's grammar has no LIMIT clause at all (pagination is via
    /// `NextToken`/the request-level `Limit` field, not statement text), so
    /// the statement cannot carry the editor's row limit. `QueryService`
    /// passes the limit to `DynamoDBConnection.executePage` instead, which
    /// stops requesting pages. `execute` has no limit of its own: an export
    /// runs through it and must get every row.
    public func limitClause(_ limit: Int) -> String { "" }

    /// `'…'` with `'` doubled. DynamoDB's PartiQL escapes a quote with two
    /// consecutive single quotes, and a backslash does not escape, the rule
    /// `PartiQLDialectTests` records.
    public func stringLiteral(_ s: String) -> String {
        SQLQuoting.quoted(s, open: "'", close: "'")
    }

    public func plainQuotedString(_ s: String) -> String {
        stringLiteral(s)
    }

    /// Nil: PartiQL for DynamoDB has no `LIKE`. Its operator reference does
    /// not list it and says that operators it does not list are not
    /// supported
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-operators.html).
    /// The grid filter calls `contains` and `begins_with` instead.
    public func likePattern(_ value: String, match: LikeMatch) -> LikePattern? { nil }

    /// Nil for a list, a map and a binary value, which no literal here stores
    /// as they were read.
    public func nullSafeEquals(_ column: String, _ value: BerryValue, catalogType: String?) -> String? {
        let name = quoteIdentifier(column)
        return switch value {
        case .null: "\(name) IS NULL"
        case .int, .decimal, .text, .bool: "\(name) = \(literal(value))"
        default: nil
        }
    }

    /// PartiQL for DynamoDB has NO literal syntax for Binary — AWS's own data
    /// types reference lists it as "N/A — only supported via code" (i.e. the
    /// parameterized `?` + `Parameters` channel). `SQLDialect.literal(_:)` is
    /// a synchronous string producer with no channel for out-of-band
    /// parameters, so `.bytes`/`.unknown` BerryValues have no valid PartiQL
    /// representation here. Verified: `SET "Blob" = X'deadbeef'` (the
    /// inherited SQL-92-ish default) is rejected by dynamodb-local with
    /// `ValidationException: Statement wasn't well formed`. Kept as an
    /// explicit override (rather than silently inheriting the default) so
    /// this is documented at the call site: editing a Binary column via
    /// ChangeSet is a known, real gap — it fails loudly as a normal query
    /// error, not silent data corruption.
    public func blobLiteral(_ data: Data) -> String {
        "X'" + data.map { String(format: "%02x", $0) }.joined() + "'"
    }

    // boolLiteral: inherited default (TRUE/FALSE) already matches PartiQL's
    // documented Boolean literal exactly ("TRUE | FALSE, not case sensitive") —
    // no override needed.
    // dropObjectSQL: inherited default (nil). PartiQL for DynamoDB has only
    // SELECT, INSERT, UPDATE and DELETE; a table is deleted with the
    // DeleteTable operation
    // (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.statements.html).
    // planSupport/processListSQL/killSessionSQL: inherited defaults (none and
    // nil) already match capabilities.explain/.processList == false
 // unreachable from the UI, no override needed.
}

extension PartiQLDialect: InsertStatementWriting, UpdateStatementWriting {
    /// `INSERT INTO "T" VALUE {'a': 1}`, the only form DynamoDB takes
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.insert.html).
    /// The attribute names are strings there, not identifiers.
    public func insertStatement(into table: TableRef, values: [(column: String, value: BerryValue)]) -> String {
        let item = values.map { "\(stringLiteral($0.column)): \(literal($0.value))" }.joined(separator: ", ")
        return "INSERT INTO \(qualifiedName(of: table)) VALUE {\(item)}"
    }

    /// `SET "a" = 1 SET "b" = 2`: PartiQL repeats the keyword for each
    /// attribute
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.update.html).
    public func setClause(_ values: [(column: String, value: BerryValue)]) -> String {
        values.map { "SET \(quoteIdentifier($0.column)) = \(literal($0.value))" }.joined(separator: " ")
    }
}
