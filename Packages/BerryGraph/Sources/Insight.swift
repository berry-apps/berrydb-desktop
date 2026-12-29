import BerryDriverKit
import Foundation

/// What an analyzer found in the plans of recent statements, or in the graph of
/// a planned change. It asks neither a server nor a model. The findings about a
/// database itself are `Finding`.
public struct Insight: Sendable, Equatable, Identifiable, Codable {
    public enum Severity: Int, Sendable, Comparable, Codable {
        case info = 0, warning = 1, critical = 2
        public static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
        public var label: String {
            switch self {
            case .info: "info"
            case .warning: "warning"
            case .critical: "critical"
            }
        }
    }

    /// Which analyzer produced the finding.
    public enum Category: String, Sendable, Codable {
        /// `SchemaAnalyzer` and `MigrationPreviewAnalyzer`.
        case schema
        /// `QueryPlanAnalyzer`.
        case query
    }

    /// Stable across runs, so the UI can track a finding and remember that it
    /// was dismissed: the rule, the schema where the database has them, and
    /// the name.
    public let id: String
    public let severity: Severity
    public let category: Category
    public let title: String
    public let detail: String
    /// ID of the node in the graph that the finding is about.
    public let targetNode: String?
    /// The name of the table to open for this finding.
    public let targetName: String?
    /// The schema of that table, by which it is told from another one of the
    /// same name. Nil when the database has no schemas, or when nothing says
    /// which it is: a query plan names the table alone.
    public let targetSchema: String?
    /// The statement `detail` quotes the start of. It is one the user ran, so
    /// it can hold values.
    public let exampleSQL: String?

    public init(
        id: String, severity: Severity, category: Category,
        title: String, detail: String,
        targetNode: String? = nil, targetName: String? = nil, targetSchema: String? = nil,
        exampleSQL: String? = nil
    ) {
        self.id = id
        self.severity = severity
        self.category = category
        self.title = title
        self.detail = detail
        self.targetNode = targetNode
        self.targetName = targetName
        self.targetSchema = targetSchema
        self.exampleSQL = exampleSQL
    }

    /// What `rule` found about `name`, a table or what belongs to one, in
    /// `schema`.
    init(
        rule: String, about name: String, in schema: String?, severity: Severity, category: Category,
        title: String, detail: String,
        targetNode: String?, targetName: String?
    ) {
        self.init(
            id: Self.ids(rule: rule, about: name, in: schema)[0], severity: severity, category: category, title: title, detail: detail,
            targetNode: targetNode, targetName: targetName, targetSchema: schema
        )
    }

    /// The id and, where there is a schema, the one without it that earlier
    /// versions had.
    static func ids(rule: String, about name: String, in schema: String?) -> [String] {
        let bare = "\(rule).\(name)"
        return schema.map { ["\(rule).\($0).\(name)", bare] } ?? [bare]
    }

    /// What `detail` puts before the statement it quotes.
    static let exampleMark = " Example: "

    /// `detail` without the statement it quotes.
    public var reason: String {
        guard exampleSQL != nil, let mark = detail.range(of: Self.exampleMark) else { return detail }
        return String(detail[..<mark.lowerBound])
    }
}

/// Finds the problems in a graph that no database has yet, for
/// `MigrationPreviewAnalyzer`, the most severe first. The findings about a
/// database itself are in `FindingsReport`.
public enum InsightEngine {
    /// None for an engine without relational tables: a document or a key of
    /// Redis has no primary key to miss.
    public static func analyze(_ graph: SchemaGraph, dialect: DriverID) -> [Insight] {
        guard DatabasePersona.persona(for: dialect) == .relational else { return [] }
        return SchemaAnalyzer.analyze(graph)
            .sorted { $0.severity != $1.severity ? $0.severity > $1.severity : $0.id < $1.id }
    }
}
