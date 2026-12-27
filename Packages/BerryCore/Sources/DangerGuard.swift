import BerryDriverKit
import Foundation

/// Danger classification for a statement about to run.
public enum DangerLevel: Equatable, Sendable {
    case safe
    /// Simple confirmation dialog.
    case confirm(DangerReason)
    /// Confirmation that runs only once `objectName` is typed. The name is
    /// never empty.
    case typedConfirm(objectName: String, reason: DangerReason)
}

public enum DangerReason: Equatable, Sendable {
    case updateWithoutWhere
    case deleteWithoutWhere
    case writeOnProduction
    case dropOnProduction
    case truncateOnProduction
    /// Data-destroying statements warn on every connection: a targeted
    /// DELETE, a DROP, or a TRUNCATE outside production.
    case deleteData
    case dropObject
    case truncateTable
    /// One summary confirmation for a whole run: N data-destroying
    /// statements ask once, not N times.
    case deleteBatch(count: Int)
    /// Drops a column, constraint, primary key or partition.
    case dropColumn
    /// Ends or cancels another session on the server.
    case terminateSession
    /// Stops the server, or lets another one take over from it.
    case stopServer
    /// Drops a user, role or login.
    case dropAccount
    /// Removes every key of a key-value database.
    case emptyDatabase
    /// Removes or replaces every key of all databases of a server.
    case emptyServer
    /// Puts two databases in each other's place for every client.
    case swapDatabases
    /// Clears what the server recorded, such as its slow commands.
    case clearRecords
    /// A statement on production that could not be proven to be a read.
    case unrecognizedOnProduction
    /// A file run on production by a client tool such as psql or
    /// pg_restore, approved as a whole. `destructive` when the run drops or
    /// deletes existing objects or rows.
    case externalToolOnProduction(tool: String, destructive: Bool)
    /// Several statements on production, approved together.
    case batchOnProduction(count: Int)
    /// An account created on production with grants that give control over
    /// the server itself, such as SQL Server's `sysadmin` role.
    case highPrivilegeGrant([String])
    /// The same as the production cases above and below, on a connection that
    /// is not production and still asks before every write.
    case write
    case unrecognized
    case batch(count: Int)
    case script(name: String)
    case importRows(table: String)
    case externalTool(tool: String, destructive: Bool)
    /// A script file run on production, approved as a whole.
    case scriptOnProduction(name: String)
    /// The rows of a data file inserted into one table on production,
    /// approved as a whole.
    case importOnProduction(table: String)
    /// Every row of a table deleted and those of a data file put in their
    /// place.
    case replaceRows(table: String)
}

extension DangerReason {
    /// The soft data-deletion confirms (non-production). These are batched into
    /// one dialog per run and can be switched off by the user; the production
    /// rules are neither.
    public var isSoftDataDeletion: Bool {
        switch self {
        case .deleteData, .dropObject, .truncateTable, .deleteBatch, .dropColumn: return true
        default: return false
        }
    }
}

extension WriteEffect {
    /// Whether what it does cannot be brought back or reaches every row, or
    /// BerryDB cannot tell what it does.
    public var isFinal: Bool {
        switch self {
        case .dataWrite(.delete, _), .dataWrite(.update, hasTopLevelWhere: false), .dataLossDDL, .schemaDrop, .accountDrop,
             .sessionControl, .serverWide(.stop), .procedural, .unknown:
            true
        case .read, .statistics, .lockingRead, .dataWrite, .schemaChange, .privilege, .serverSideEffect,
             .serverWide(.swapDatabases), .transactionControl, .sessionState:
            false
        }
    }
}

/// Classifies SQL text statement by statement with the shared lexer, so a
/// write cannot hide behind a leading read, a procedure call, a wrapper such
/// as `EXPLAIN ANALYZE`, or a second statement. Deciding whether to ask is
/// left to `ProtectionGate`.
public enum DangerGuard {
    /// One operation per statement, and one more for each further write or
    /// side effect a statement carries, such as a data-modifying CTE or a
    /// call to `pg_terminate_backend`. Text that the engine could read in
    /// more than one way adds an `.unknown` operation.
    public static func classify(_ sql: String, driver: DriverID?) -> [ClassifiedOperation] {
        var classifier = SQLStatementClassifier(source: sql, driver: driver)
        return classifier.classifyText()
    }

    /// What running `sql` alone on `target` would ask for under the
    /// production rules or the off-production ones. Neither the soft deletion
    /// switch nor a connection that never asks is applied, so a card can
    /// still name the risk.
    public static func classify(
        _ sql: String, isProduction: Bool, driver: DriverID?, target: WriteTarget
    ) -> DangerLevel {
        classify(sql, protection: ConnectionProtection(isProduction: isProduction), driver: driver, target: target)
    }

    private static func classify(
        _ sql: String, protection: ConnectionProtection, driver: DriverID?, target: WriteTarget
    ) -> DangerLevel {
        ProtectionGate.level(
            for: [classify(sql, driver: driver)],
            policy: .namingRisks(of: protection),
            target: target
        )
    }

    public static func classify(_ sql: String, on session: Session) -> DangerLevel {
        classify(sql, protection: session.protection, driver: session.config.driver, target: WriteTarget(session: session, running: [sql]))
    }

    /// Scalars the lexer read plus tokens the classifier visited. Tests
    /// hold this linear in the length of the text.
    static func classificationSteps(_ sql: String, driver: DriverID?) -> Int {
        var classifier = SQLStatementClassifier(source: sql, driver: driver)
        _ = classifier.classifyText()
        return SQLLexer.scalarReads(sql, driver: driver) + classifier.steps
    }
}
