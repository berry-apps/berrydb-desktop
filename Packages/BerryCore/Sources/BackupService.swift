import BerryDriverKit
import Foundation

/// Writes a `.sql` backup of a SQL connection from the introspector's
/// `SchemaDump` and the rows, which are streamed. `SQLScriptRunner` restores
/// it, and `BackupFileHeader` describes the file.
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

        // Only a database that is a level above the schemas is a catalog.
        let database = all.first?.catalog
        // A connection that moved to another database is refused here.
        let version = try await serverVersion(of: session.requiring(database: database))

        return try await PartialFile.write(to: url) { partial in
            FileManager.default.createFile(atPath: partial.path, contents: nil)
            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            let header = BackupFileHeader.Format2(engine: session.config.driver, server: version, consistency: .none)
            try write(handle, header.line + "-- Connection: \(commentText(session.displayName))\n")

            progress?(0, all.count, "")
            guard let dump = try await catalog.schemaDump(of: all, wholeDatabase: objects == nil, forBackup: true, in: database) else {
                let leftOut = try await writeEach(
                    all, of: session, catalog: catalog, options: options, to: handle, progress: progress
                )
                try write(handle, BackupFileHeader.endLine + "\n")
                return BackupResult(objectCount: all.count, leftOut: leftOut)
            }
            let leftOut = try await write(
                dump, of: session.requiring(database: database), options: options, to: handle, progress: progress
            ) { try await catalog.positions(of: dump, emptyTables: $0, in: database) }
            try write(handle, BackupFileHeader.endLine + "\n")
            return BackupResult(objectCount: all.count, leftOut: leftOut)
        }
    }

    /// Writes `dump` in its order: what the rows need, the rows, and what is
    /// checked or built from them. Returns what the file does not hold.
    static func write(
        _ dump: SchemaDump, of session: Session, options: SQLBackupOptions, to handle: FileHandle,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)? = nil,
        positions: (_ emptyTables: Set<TableRef>) async throws -> [SchemaDump.Entry]
    ) async throws -> [SchemaDump.LeftOut] {
        var leftOut = missing(from: dump, options: options)
        for item in leftOut { try write(handle, item) }
        let texts = BackupStatementText(driver: session.config.driver, opening: dump.opening)
        func add(_ entry: SchemaDump.Entry) throws {
            if let missing = try write(handle, entry, as: texts) { leftOut.append(missing) }
        }
        try write(handle, texts.text(of: dump.opening))
        if options.includeStructure {
            for entry in dump.beforeRows { try add(entry) }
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
                if count == 0 { empty.insert(rows.table) } else { try write(handle, texts.afterRows) }
            }
            // Read after the rows: a row added meanwhile may be missing, but
            // the restored database never hands out a key it already has.
            for entry in try await positions(empty) { try add(entry) }
        }
        if options.includeStructure {
            for entry in dump.afterRows { try add(entry) }
        }
        try write(handle, "\n")
        try write(handle, texts.text(of: dump.closing))
        return leftOut
    }

    /// What a file with these options should hold and does not. A file with
    /// rows only leaves the structure out by choice.
    private static func missing(from dump: SchemaDump, options: SQLBackupOptions) -> [SchemaDump.LeftOut] {
        var seen = Set<String>()
        return dump.leftOut.filter {
            let isPart = switch $0.reason {
            case .hiddenRows, .unknownPosition: options.includeData
            default: options.includeStructure
            }
            return isPart ? seen.insert(line("", $0).spelledOut).inserted : false
        }
    }

    public struct Structure: Sendable {
        public let sql: String
        /// What the statements need and do not make. It is named in them, too.
        public let leftOut: [SchemaDump.LeftOut]

        public init(sql: String, leftOut: [SchemaDump.LeftOut]) {
            self.sql = sql
            self.leftOut = leftOut
        }
    }

    /// The statements of a backup that make `tables` and what they need, for
    /// an empty database: a table comes after the ones it references, except
    /// where they reference each other.
    public static func structure(of tables: [SchemaObject], in session: Session) async throws -> Structure {
        let dump = try await SchemaCatalog(session: session)
            .schemaDump(of: tables, wholeDatabase: false, forBackup: false, in: tables.first?.catalog)
        guard let dump else { throw DriverError.unsupported("The tables of this server cannot be written as statements.") }
        let texts = BackupStatementText(driver: session.config.driver, opening: dump.opening)
        var leftOut = missing(from: dump, options: .init(includeData: false))
        var statements = texts.text(of: dump.opening)
        for entry in dump.beforeRows + dump.afterRows {
            if let text = texts.text(of: entry) { statements += text } else { leftOut.append(notWritten(entry)) }
        }
        statements += "\n" + texts.text(of: dump.closing)
        return Structure(sql: leftOut.map { line("Not in this file", $0) }.joined() + statements, leftOut: leftOut)
    }

    private static func writeEach(
        _ objects: [SchemaObject], of session: Session, catalog: SchemaCatalog, options: SQLBackupOptions, to handle: FileHandle,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)?
    ) async throws -> [SchemaDump.LeftOut] {
        let texts = BackupStatementText(driver: session.config.driver, opening: [])
        var leftOut: [SchemaDump.LeftOut] = []
        // Structure order: tables → views → routines → triggers, so a replayed
        // dump creates dependencies before things that reference them.
        let ordered = objects.sorted { orderRank($0.kind) < orderRank($1.kind) }
        for (index, object) in ordered.enumerated() {
            progress?(index, ordered.count, object.name)
            if options.includeStructure {
                let entry = SchemaDump.Entry(
                    kind: object.kind.rawValue.uppercased(), name: object.name, statements: [try await catalog.ddl(of: object)]
                )
                if let missing = try write(handle, entry, as: texts) { leftOut.append(missing) }
            }
            if options.includeData, object.kind == .table {
                let session = session.requiring(database: object.catalog)
                let sql = "SELECT * FROM \(session.dialect.qualifiedName(of: object.ref))"
                try write(handle, "\n-- Data: \(commentText(object.name))\n")
                try await ExportEngine.export(
                    stream: QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false), to: handle,
                    format: .sqlInsert(table: object.ref, dialect: session.dialect, batchSize: options.batchSize)
                )
                try write(handle, texts.afterRows + "\n")
            }
        }
        return leftOut
    }

    /// What the server calls its version, for the header. Nothing depends on
    /// it, so a server that does not say is no reason to stop. Only a
    /// connection on another database than the one asked for is.
    package static func serverVersion(of session: Session, isBackground: Bool = false) async throws -> String {
        let query: String
        switch session.config.driver {
        case .postgres: query = "SHOW server_version"
        case .mysql: query = "SELECT VERSION()"
        case .sqlite, .libsql: query = "SELECT sqlite_version()"
        case .sqlserver: query = "SELECT CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion'))"
        case .redis, .dynamodb, .mongodb, .qdrant, .elasticsearch: return "unknown"
        }
        var version = "unknown"
        do {
            for try await event in QueryService.execute(query, on: session, autoLimit: nil, recordHistory: false, isBackground: isBackground) {
                if case .rows(let rows) = event, case .text(let text)? = rows.first?.first { version = text }
            }
        } catch {
            if case .databaseChanged? = error as? DriverError { throw error }
        }
        return version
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

    /// Returns the object when the file cannot hold it, which the file says.
    private static func write(
        _ handle: FileHandle, _ entry: SchemaDump.Entry, as texts: BackupStatementText
    ) throws -> SchemaDump.LeftOut? {
        guard let text = texts.text(of: entry) else {
            let missing = notWritten(entry)
            try write(handle, missing)
            return missing
        }
        try write(handle, text)
        return nil
    }

    private static func write(_ handle: FileHandle, _ item: SchemaDump.LeftOut) throws {
        try write(handle, line("Not in this backup", item))
    }

    private static func line(_ heading: String, _ item: SchemaDump.LeftOut) -> String {
        "-- \(heading): \(commentText(item.kind)) \(commentText(item.name)) (\(reason(item)))\n"
    }

    private static func notWritten(_ entry: SchemaDump.Entry) -> SchemaDump.LeftOut {
        .init(kind: entry.kind.lowercased(), name: entry.name, reason: .notSupported)
    }

    /// A name on the line of a comment. A line break in it would end the
    /// comment, and the restore would run the rest of the name.
    static func commentText(_ name: String) -> String {
        name.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private static func reason(_ item: SchemaDump.LeftOut) -> String {
        switch item.reason {
        case .notSupported: "this app cannot write it"
        case .otherDatabase: "it is in another database, and the file is for one"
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
