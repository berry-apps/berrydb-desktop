import BerryDriverKit
import Foundation

/// What a script or an archive is expected to do to a database, counted
/// before it runs. It is shown in the confirmation and can only raise what
/// is asked: a missing, partial or empty estimate lowers nothing. The one
/// exception is `rowImport`, which counts statements the app writes itself.
public enum WriteEstimate: Equatable, Sendable {
    case script(ScriptEstimate)
    case archive(ArchiveEstimate)
    /// Rows of a data file, such as a CSV, inserted into one table.
    case rowImport(RowImportEstimate)
    /// Documents of a backup, nil when it does not say how many, and the
    /// collections that are dropped for them, before or after the new ones
    /// are filled.
    case bundle(documents: Int?, replacing: [String], dropsFirst: Bool)

    /// Whether what was counted removes objects or rows.
    public var isDestructive: Bool {
        switch self {
        case .script(let script): script.isDestructive
        case .archive(let archive): archive.dropsObjectsFirst
        case .rowImport(let rows): rows.mode == .replace && rows.tableContents != .empty
        case .bundle(_, let replaced, _): !replaced.isEmpty
        }
    }
}

/// What an import of rows adds, and to what.
public struct RowImportEstimate: Equatable, Sendable {
    public enum TableContents: Equatable, Sendable {
        case empty
        case holdsRows
        /// The table could not be read, for example by an account that may
        /// only insert. Asked about as if it held rows.
        case unknown
    }

    /// What an import that replaces the table's rows takes away.
    public struct Removal: Equatable, Sendable {
        /// Nil when they could not be counted.
        public let rowCount: Int?
        /// The other tables that change with it, nil when the foreign keys
        /// could not be read.
        public let dependents: [DependentTable]?

        public init(rowCount: Int?, dependents: [DependentTable]?) {
            self.rowCount = rowCount
            self.dependents = dependents
        }
    }

    /// The target table as the dialog names it, not quoted for SQL.
    public let table: String
    public let rowCount: Int
    public let tableContents: TableContents
    public let mode: CSVImporter.Mode
    /// For the mode `replace`.
    public let removal: Removal?

    /// Internal to this module, as `WriteAuthorization`'s is: `.empty` lowers
    /// the question to a click, and the approval it gives covers every
    /// statement until it ends. Only `QueryService`, which looked at the
    /// table, says so.
    init(
        table: String, rowCount: Int, tableContents: TableContents, mode: CSVImporter.Mode = .add, removal: Removal? = nil
    ) {
        self.table = table
        self.rowCount = rowCount
        self.tableContents = tableContents
        self.mode = mode
        self.removal = removal
    }
}

/// The operations found in the part of a script that was read ahead.
public struct ScriptEstimate: Equatable, Sendable {
    public struct EffectCount: Equatable, Sendable {
        public let effect: WriteEffect
        public var count: Int
    }

    /// Operations by effect, in the order each effect first appeared.
    public private(set) var effects: [EffectCount] = []
    public private(set) var statementCount = 0
    /// The counts after `GO`, each once. Their batches are counted that
    /// often.
    public private(set) var batchRepeats: [Int] = []
    /// Bytes read from the start of the file.
    public internal(set) var scannedBytes: Int64 = 0
    /// False when reading stopped before the end of the file: at the byte
    /// limit, or at text that could not be read or split.
    public internal(set) var isComplete = false
    /// What was read holds a statement that moves the connection to another
    /// database.
    public internal(set) var changesDatabase = false

    public init() {}

    mutating func add(_ operations: [ClassifiedOperation], repeats: Int = 1) {
        statementCount += 1
        if repeats > 1, !batchRepeats.contains(repeats) { batchRepeats.append(repeats) }
        for operation in operations {
            if let index = effects.firstIndex(where: { $0.effect == operation.effect }) {
                effects[index].count += 1
            } else {
                effects.append(EffectCount(effect: operation.effect, count: 1))
            }
        }
    }

    public func count(of effect: WriteEffect) -> Int {
        effects.first { $0.effect == effect }?.count ?? 0
    }

    public var drops: Int { count(of: .schemaDrop(.drop)) }
    public var truncates: Int { count(of: .schemaDrop(.truncate)) }
    public var deletes: Int {
        count(of: .dataWrite(.delete, hasTopLevelWhere: true)) + count(of: .dataWrite(.delete, hasTopLevelWhere: false))
    }
    /// Statements that drop a column, a constraint, a primary key or a
    /// partition.
    public var dataLossChanges: Int { count(of: .dataLossDDL) }
    public var accountDrops: Int { count(of: .accountDrop) }

    public var isDestructive: Bool {
        drops + truncates + deletes + dataLossChanges + accountDrops > 0
    }
}

/// The entries of a `pg_dump` archive that a restore creates.
public struct ArchiveEstimate: Equatable, Sendable {
    public var tables = 0
    public var tablesWithData = 0
    public var indexes = 0
    /// Whether the restore drops each archived object before creating it,
    /// as `pg_restore --clean` does.
    public var dropsObjectsFirst = false

    public init(tables: Int = 0, tablesWithData: Int = 0, indexes: Int = 0, dropsObjectsFirst: Bool = false) {
        self.tables = tables
        self.tablesWithData = tablesWithData
        self.indexes = indexes
        self.dropsObjectsFirst = dropsObjectsFirst
    }
}

/// Reads the start of a script and counts what its statements do, so a
/// confirmation can say what a file holds before any of it runs.
public enum SQLScriptPrescan {
    /// Bytes read from the start of a script. A dump can be many gigabytes
    /// and the count is shown before the run starts, so only this much is
    /// read; the estimate then says that it covers part of the file.
    public static let defaultByteLimit = 8 * 1024 * 1024

    /// Counts the statements of the script at `fileURL` by effect, reading
    /// at most `byteLimit` bytes. Statements are split with the rules of
    /// `driver` and classified with its lexer, which reads the `/*!40101 … */`
    /// comments and backslash escapes that fill a mysqldump file. Text the
    /// lexer could read in more than one way adds an operation of its own
    /// and takes nothing away from the others. Never throws: a file that
    /// cannot be read, or text that cannot be split, ends the count with
    /// `isComplete` false.
    public static func estimate(
        of fileURL: URL, driver: DriverID, byteLimit: Int = defaultByteLimit, chunkSize: Int = 65536
    ) async -> ScriptEstimate {
        var estimate = ScriptEstimate()
        guard let file = try? ScriptFile(fileURL) else { return estimate }
        let header = try? BackupFileHeader.read(from: file)
        var splitter = SQLScriptSplitter(
            syntax: .init(driver: driver), skipsClientInput: true, isFormat1Backup: header == .format1
        )
        var statements: [SQLStreamStatement] = []
        do {
            while true {
                let remaining = byteLimit - Int(estimate.scannedBytes)
                if remaining <= 0 {
                    // One more byte tells a file that ends at the limit from
                    // one that goes on. The statement cut off there is not
                    // counted.
                    guard try file.read(upToCount: 1).isEmpty else { return estimate }
                    break
                }
                let chunk = try file.read(upToCount: min(max(1, chunkSize), remaining))
                if chunk.isEmpty { break }
                estimate.scannedBytes += Int64(chunk.count)
                try splitter.feed(chunk, into: &statements)
                count(&statements, into: &estimate, driver: driver)
            }
            try splitter.finish(into: &statements)
            count(&statements, into: &estimate, driver: driver)
            estimate.isComplete = true
        } catch {
            count(&statements, into: &estimate, driver: driver)
        }
        return estimate
    }

    private static func count(_ statements: inout [SQLStreamStatement], into estimate: inout ScriptEstimate, driver: DriverID) {
        for statement in statements {
            estimate.add(DangerGuard.classify(statement.sql, driver: driver), repeats: statement.repeats)
            if !estimate.changesDatabase {
                estimate.changesDatabase = StatementDatabase.changesDatabase(statement.sql, driver: driver)
            }
        }
        statements.removeAll(keepingCapacity: true)
    }
}

/// Reads the table of contents `pg_restore --list` prints for an archive.
public enum PGRestoreListing {
    /// Counts the tables, tables with data and indexes of a listing. Each
    /// entry is one line, `dumpId; tableoid oid TYPE schema name owner`, and
    /// lines starting with `;` are comments
    /// (https://www.postgresql.org/docs/current/app-pgrestore.html, and the
    /// output of pg_restore 16.16). A type can be several words, so it is
    /// matched from the start of the text after the three numbers: `TABLE
    /// DATA` before `TABLE`, and `TABLE ATTACH` and `INDEX ATTACH`, which
    /// attach a partition and create nothing, are left out. Nil when the
    /// text holds no listing.
    public static func contents(ofListing output: String) -> ArchiveEstimate? {
        var estimate = ArchiveEstimate()
        var isListing = false
        for line in output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix(";") {
                isListing = true
                continue
            }
            guard let separator = line.firstIndex(of: ";"), Int(line[..<separator]) != nil else { continue }
            let fields = line[line.index(after: separator)...].split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, UInt(fields[0]) != nil, UInt(fields[1]) != nil else { continue }
            isListing = true
            let entry = fields[2]
            if entry.hasPrefix("TABLE DATA ") {
                estimate.tablesWithData += 1
            } else if entry.hasPrefix("TABLE ATTACH ") || entry.hasPrefix("INDEX ATTACH ") {
                continue
            } else if entry.hasPrefix("TABLE ") {
                estimate.tables += 1
            } else if entry.hasPrefix("INDEX ") {
                estimate.indexes += 1
            }
        }
        return isListing ? estimate : nil
    }

    /// The run that lists the archive at `fileURL`: `--list` and the path,
    /// nothing else. With `--list` pg_restore prints the table of contents
    /// and connects to no database
    /// (https://www.postgresql.org/docs/current/app-pgrestore.html), so the
    /// run is given no host, user or database, no password, and none of the
    /// libpq variables it inherited. A file URL's path is absolute, so it
    /// cannot be read as an option.
    static func command(
        executableURL: URL, fileURL: URL, inheritedEnvironment: [String: String]
    ) -> ExternalToolCommand {
        var environment = inheritedEnvironment.filter { !$0.key.hasPrefix("PG") }
        environment["LC_ALL"] = "C"
        return ExternalToolCommand(
            executableURL: executableURL,
            arguments: ["--list", fileURL.path(percentEncoded: false)],
            environment: environment,
            standardInput: nil,
            capturesStandardOutput: true
        )
    }

    /// The contents of the archive at `fileURL` as `executableURL` lists
    /// them. Nil when the listing fails, as it does for an archive newer
    /// than the pg_restore found.
    static func estimate(
        of fileURL: URL, executableURL: URL, dropsObjectsFirst: Bool,
        inheritedEnvironment: [String: String], launcher: any ExternalToolLauncher
    ) async -> ArchiveEstimate? {
        let listing = command(executableURL: executableURL, fileURL: fileURL, inheritedEnvironment: inheritedEnvironment)
        guard let output = try? await launcher.run(listing), output.terminationStatus == 0,
              var counted = contents(ofListing: String(decoding: output.standardOutput, as: UTF8.self)) else { return nil }
        counted.dropsObjectsFirst = dropsObjectsFirst
        return counted
    }
}
