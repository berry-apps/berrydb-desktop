import BerryDriverKit
import Foundation

/// A plan apart from the session it came from: as it is saved, opened from a
/// file and compared. It holds what the server sent, so a later version of the
/// app reads it anew.
public struct KeptPlan: Codable, Sendable, Equatable {
    /// By the name the engine goes by. MySQL and MariaDB share a driver and
    /// not their plans.
    public enum Engine: String, Codable, Sendable {
        case postgres = "PostgreSQL"
        case mysql = "MySQL"
        case mariadb = "MariaDB"
        case sqlserver = "SQL Server"
        case sqlite = "SQLite"
        case libsql = "libSQL"

        /// Nil for an engine whose plans are not read.
        public init?(_ driver: DriverID, version: String?) {
            switch driver {
            case .postgres: self = .postgres
            case .mysql: self = version?.lowercased().contains("mariadb") == true ? .mariadb : .mysql
            case .sqlserver: self = .sqlserver
            case .sqlite: self = .sqlite
            case .libsql: self = .libsql
            default: return nil
            }
        }

        public var driver: DriverID {
            switch self {
            case .postgres: .postgres
            case .mysql, .mariadb: .mysql
            case .sqlserver: .sqlserver
            case .sqlite: .sqlite
            case .libsql: .libsql
            }
        }
    }

    public var engine: Engine
    /// As the user wrote it, or the query that was planned in its place. Nil
    /// for a file, which does not name it.
    public var statement: String?
    /// True when `statement` is the query of a write (`ReadOfWrite`). Nil for
    /// any other plan, and for one that was saved without this mark.
    public var standsForWrite: Bool?
    /// The row limit that running the statement added, and that the plan has.
    public var addedRowLimit: Int?
    public var serverVersion: String?
    public var database: String?
    public var takenAt: Date?
    private var columns: [String]
    private var rows: [[String?]]

    public init(
        _ plan: RawPlan, engine: Engine, statement: String?, addedRowLimit: Int? = nil, serverVersion: String? = nil,
        database: String? = nil, takenAt: Date? = nil
    ) {
        self.engine = engine
        self.statement = statement
        self.addedRowLimit = addedRowLimit
        self.serverVersion = serverVersion
        self.database = database
        self.takenAt = takenAt
        columns = plan.columns.map(\.name)
        rows = plan.rows.map { $0.map(\.displayString) }
    }

    /// Why a saved plan or a plan file cannot be shown.
    public enum Problem: Error, Sendable, Equatable {
        /// Cut off, changed, or not a plan at all.
        case damaged
        /// The save is there without its plan, or is gone.
        case missing
        /// Text that is no plan of an engine whose plans are read.
        case unknownFile
        case tooLarge
        case noSteps
    }

    /// The document of a server, as Save Original and the server's own tools
    /// write it.
    public init(file data: Data) throws(Problem) {
        guard data.count <= OrderedJSON.planSizeLimit else { throw .tooLarge }
        // SQL Server Management Studio saves its files as UTF-16.
        let isWide = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        guard let decoded = String(data: data, encoding: isWide ? .utf16 : .utf8) else { throw .unknownFile }
        var text = decoded.trimmingCharacters(in: .whitespacesAndNewlines.union(["\u{FEFF}"]))
        if text.hasPrefix("<?xml"), let end = text.range(of: "?>") {
            text = text[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let engine: Engine
        var version: String?
        if text.hasPrefix("<ShowPlanXML") {
            engine = .sqlserver
            version = text.prefix(1_000).firstMatch(of: /\bBuild="([^"]+)"/).map { String($0.1) }
        } else if text.hasPrefix("[") {
            guard text.contains("\"Plan\"") else { throw .unknownFile }
            engine = .postgres
        } else if text.hasPrefix("{") {
            if text.contains("\"query_block\"") {
                // MySQL has the costs of a step in an object of their own.
                engine = text.contains("\"cost_info\"") || text.contains("\"query_cost\"") ? .mysql : .mariadb
            } else if text.contains("\"operation\"") {
                engine = .mysql
            } else {
                throw .unknownFile
            }
        } else {
            throw .unknownFile
        }
        self.init(
            RawPlan(format: .postgresJSON, columns: [ColumnMeta(name: "", declaredType: "")], rows: [[.text(text)]]),
            engine: engine, statement: nil, serverVersion: version
        )
    }

    /// Whether the server answered with anything.
    public var hasText: Bool { rows.contains { $0.contains { $0?.contains { !$0.isWhitespace } == true } } }

    /// The version can come after the plan, and it tells MariaDB from MySQL.
    public mutating func setServer(version: String) {
        serverVersion = version
        engine = Engine(engine.driver, version: version) ?? engine
    }

    /// `text` as `stored` gave it.
    public init(stored text: String) throws(Problem) {
        guard let plan = try? JSONDecoder().decode(KeptPlan.self, from: Data(text.utf8)) else { throw .damaged }
        self = plan
    }

    /// Nil when it is too large to keep.
    public var stored: String? {
        guard let data = try? JSONEncoder().encode(self), data.count <= Self.largest else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// In bytes. SQL Server's document of a large batch goes on for
    /// megabytes.
    public static let largest = 4 << 20

    public var raw: RawPlan {
        // SQLite numbers its steps.
        let isNumbered = engine == .sqlite || engine == .libsql
        return RawPlan(
            format: PlanReader.format(of: engine.driver) ?? .postgresJSON,
            columns: columns.map { ColumnMeta(name: $0, declaredType: "") },
            rows: rows.map { row in
                row.map { cell in
                    guard let cell else { return .null }
                    return (isNumbered ? Int64(cell).map(BerryValue.int) : nil) ?? .text(cell)
                }
            }
        )
    }

    /// `objects` are the tables and views of the database, where they are
    /// known. The server is not asked for anything.
    public func read(objects: [SchemaObject] = []) throws(Problem) -> (graph: PlanGraph, summary: PlanSummary) {
        switch PlanReader.read(raw, statement: statement ?? "", objects: objects, driver: engine.driver) {
        case .plan(let graph, let summary): return (graph, summary)
        case .noSteps: throw .noSteps
        case .unreadable(.tooLarge): throw .tooLarge
        case .unreadable, nil: throw .damaged
        }
    }
}
