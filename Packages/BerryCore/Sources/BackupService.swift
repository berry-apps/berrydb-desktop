import BerryDriverKit
import Foundation

/// Whole-database backup/restore — "Dump SQL File" /
/// "Execute SQL File" for SQL connections, built from existing primitives
/// (the introspector's `SchemaDump` + `ExportEngine.sqlInsert` for dump,
/// `StatementSplitter` + `QueryService` for restore). Streams row data so RAM
/// stays flat.
public enum BackupService {
    public struct SQLBackupOptions: Sendable {
        public var includeStructure: Bool
        public var includeData: Bool
        public var batchSize: Int

        public init(includeStructure: Bool = true, includeData: Bool = true, batchSize: Int = 100) {
            self.includeStructure = includeStructure
            self.includeData = includeData
            self.batchSize = batchSize
        }
    }

    public struct BackupResult: Sendable {
        public let objectCount: Int
        /// What the file does not hold. It is named in the file, too.
        public let leftOut: [SchemaDump.LeftOut]
    }

    public struct RestoreFailure: Sendable {
        public let statement: String
        public let message: String
    }

    public struct RestoreResult: Sendable {
        public let executed: Int
        public let failures: [RestoreFailure]
    }

    /// Dump `objects`, or the whole database when nil, to a `.sql` file. An
    /// introspector that describes its database for a backup says what comes
    /// before and after the rows; for another, each object's DDL is followed
    /// by its rows. The whole database is the one `session` is bound to, or
    /// an error when the connection has moved to another.
    @discardableResult
    public static func backupSQL(
        session: Session,
        objects: [SchemaObject]? = nil,
        options: SQLBackupOptions = .init(),
        to url: URL,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)? = nil
    ) async throws -> BackupResult {
        let catalog = SchemaCatalog(session: session)
        let all: [SchemaObject]
        if let objects { all = objects } else { all = try await catalog.objects() }

        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try write(handle, "-- BerryDB backup — \(commentText(session.displayName))\n")

        progress?(0, all.count, "")
        // Only a database that is a level above the schemas is a catalog.
        let database = all.first?.catalog
        guard let dump = try await catalog.schemaDump(of: all, wholeDatabase: objects == nil, in: database) else {
            try await writeEach(all, of: session, catalog: catalog, options: options, to: handle, progress: progress)
            return BackupResult(objectCount: all.count, leftOut: [])
        }
        let leftOut = try await write(
            dump, of: session.requiring(database: database), options: options, to: handle, progress: progress
        ) { try await catalog.positions(of: dump, emptyTables: $0, in: database) }
        return BackupResult(objectCount: all.count, leftOut: leftOut)
    }

    /// Writes `dump` in its order: what the rows need, the rows, and what is
    /// checked or built from them. Returns what the file does not hold.
    static func write(
        _ dump: SchemaDump, of session: Session, options: SQLBackupOptions, to handle: FileHandle,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)? = nil,
        positions: (_ emptyTables: Set<TableRef>) async throws -> [SchemaDump.Entry]
    ) async throws -> [SchemaDump.LeftOut] {
        // A file with rows only leaves the structure out by choice.
        var seen = Set<SchemaDump.LeftOut>()
        let leftOut = dump.leftOut.filter {
            let isPart = switch $0.reason {
            case .hiddenRows, .unknownPosition: options.includeData
            default: options.includeStructure
            }
            return isPart ? seen.insert($0).inserted : false
        }
        for item in leftOut {
            try write(handle, "-- Not in this backup: \(commentText(item.kind)) \(commentText(item.name)) (\(reason(item)))\n")
        }
        for statement in dump.opening { try write(handle, terminated(statement)) }
        if options.includeStructure {
            for entry in dump.beforeRows { try write(handle, entry) }
        }
        if options.includeData {
            var empty = Set<TableRef>()
            for (index, rows) in dump.rows.enumerated() {
                progress?(index, dump.rows.count, rows.name)
                let stream = QueryService.execute(rows.query, on: session, autoLimit: nil, recordHistory: false)
                try write(handle, "\n-- Data: \(commentText(rows.name))\n")
                let count = try await ExportEngine.export(
                    stream: stream, to: handle,
                    format: .sqlInsert(
                        table: rows.table, dialect: session.dialect, batchSize: options.batchSize, rules: rows.rules
                    )
                )
                if count == 0 { empty.insert(rows.table) }
            }
            // Read after the rows: a row added meanwhile may be missing, but
            // the restored database never hands out a key it already has.
            for entry in try await positions(empty) { try write(handle, entry) }
        }
        if options.includeStructure {
            for entry in dump.afterRows { try write(handle, entry) }
        }
        try write(handle, "\n")
        for statement in dump.closing { try write(handle, terminated(statement)) }
        return leftOut
    }

    private static func writeEach(
        _ objects: [SchemaObject], of session: Session, catalog: SchemaCatalog, options: SQLBackupOptions, to handle: FileHandle,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)?
    ) async throws {
        // Structure order: tables → views → routines → triggers, so a replayed
        // dump creates dependencies before things that reference them.
        let ordered = objects.sorted { orderRank($0.kind) < orderRank($1.kind) }
        for (index, object) in ordered.enumerated() {
            progress?(index, ordered.count, object.name)
            if options.includeStructure {
                try write(handle, .init(
                    kind: object.kind.rawValue.uppercased(), name: object.name, statements: [try await catalog.ddl(of: object)]
                ))
            }
            if options.includeData, object.kind == .table {
                let session = session.requiring(database: object.catalog)
                let sql = "SELECT * FROM \(session.dialect.qualifiedName(of: object.ref))"
                try write(handle, "\n-- Data: \(commentText(object.name))\n")
                try await ExportEngine.export(
                    stream: QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false), to: handle,
                    format: .sqlInsert(table: object.ref, dialect: session.dialect, batchSize: options.batchSize)
                )
                try write(handle, "\n")
            }
        }
    }

    /// Run a `.sql` file statement-by-statement. The file is approved once as a
    /// script, so DROP/DELETE inside the dump do not each re-prompt: on
    /// production by typing the database name, elsewhere with no prompt, where
    /// only an UPDATE or DELETE without WHERE still asks. Throws
    /// `DriverError.cancelled` when refused. Failures are collected (not fatal
    /// unless `stopOnError`) so one bad statement doesn't abort the whole
    /// restore. A statement the user gave up ends it, as it does an import:
    /// the ones after it may need what it was to create.
    @discardableResult
    public static func restoreSQL(
        session: Session,
        from url: URL,
        stopOnError: Bool = false,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)? = nil
    ) async throws -> RestoreResult {
        // Split off a temporary read of the whole file, then drop it before the
        // execute loop so peak memory is just the statement list, not file+list.
        // (Fully streaming the parse would need an incremental SQL lexer;
        // StatementSplitter is whole-string by design — a later refinement.)
        let statements = StatementSplitter.split(try String(contentsOf: url, encoding: .utf8))
        let byteCount = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        guard let authorization = await QueryService.authorizeScript(
            named: url.lastPathComponent, byteCount: byteCount, file: url, on: session
        ) else { throw DriverError.cancelled }
        defer { authorization.finish() }
        let total = statements.count
        // Report at most ~100 times so a huge dump doesn't spam the UI thread.
        let step = max(1, total / 100)
        var executed = 0
        var failures: [RestoreFailure] = []
        var settings = RestoredSettings(for: session)
        for (index, statement) in statements.enumerated() {
            do {
                for try await _ in QueryService.execute(
                    statement.sql, on: session, autoLimit: nil, recordHistory: false, authorization: authorization
                ) {}
                executed += 1
                settings.didRun(statement.sql)
            } catch {
                failures.append(RestoreFailure(statement: statement.sql, message: error.localizedDescription))
                if stopOnError || error.isCancellation { break }
            }
            if (index + 1) % step == 0 || index + 1 == total {
                progress?(index + 1, total, "")
            }
        }
        await settings.putBack(on: session, authorization: authorization)
        return RestoreResult(executed: executed, failures: failures)
    }

    // MARK: - Helpers

    private static func orderRank(_ kind: SchemaObjectKind) -> Int {
        switch kind {
        case .table: 0
        case .view: 1
        case .function, .procedure: 2
        case .trigger: 3
        case .index: 4
        }
    }

    private static func write(_ handle: FileHandle, _ entry: SchemaDump.Entry) throws {
        try write(handle, "\n-- \(entry.kind)\(entry.name.isEmpty ? "" : ": \(commentText(entry.name))")\n")
        for statement in entry.statements { try write(handle, terminated(statement)) }
    }

    /// The DDL as one statement ending in exactly one `;`, which goes on a
    /// line of its own where the last line may end in a comment.
    private static func terminated(_ ddl: String) -> String {
        let trimmed = ddl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let last = trimmed.split(whereSeparator: \.isNewline).last ?? ""
        if last.contains("--") || last.contains("#") { return trimmed + "\n;\n" }
        return trimmed.hasSuffix(";") ? trimmed + "\n" : trimmed + ";\n"
    }

    /// A name on the line of a comment. A line break in it would end the
    /// comment, and the restore would run the rest of the name.
    private static func commentText(_ name: String) -> String {
        name.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private static func reason(_ item: SchemaDump.LeftOut) -> String {
        switch item.reason {
        case .notSupported: "this app cannot write it"
        case .mayHoldSecret: "its definition can hold a password or a key"
        case .notFound: "it was not found, or its definition cannot be read"
        case .needs(let object): "\(commentText(object)) needs it"
        case .hiddenRows: "a row security policy may hide rows of it from the user who made the backup"
        case .unknownPosition: "the user who made the backup may not read it, so the sequence starts again"
        }
    }

    private static func write(_ handle: FileHandle, _ text: String) throws {
        try handle.write(contentsOf: Data(text.utf8))
    }
}
