import BerryDriverKit
import Foundation

/// A finding produced by an analyzer over the DSG
/// Deterministic and offline — no LLM, no DBMS access; it reads
/// only the harvested graph + stats. Applying a `suggestedSQL` still goes
/// through SQL preview + DangerGuard like any statement.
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
 case schema // Schema Analyzer
 case index // Index Advisor
 case query // Query Analyzer
    }

    /// Stable across runs, so the UI can track a finding and remember that it
    /// was dismissed: the rule, the schema where the database has them, and
    /// the name.
    public let id: String
    /// The id without the schema, under which earlier versions stored a
    /// dismissal. Findings about tables of one name in two schemas share it.
    /// Nil when `id` is still the same.
    public let formerID: String?
    public let severity: Severity
    public let category: Category
    public let title: String
    public let detail: String
    /// DSG node id the finding is about, for jump-to in the graph/Insight panel.
    public let targetNode: String?
    /// Human name of the table to reveal for this finding (the sidebar/tab jump
    /// target) — the owning table for index findings.
    public let targetName: String?
    /// The schema of that table, by which it is told from another one of the
    /// same name. Nil when the database has no schemas, or when nothing says
    /// which it is: a query plan names the table alone.
    public let targetSchema: String?
    /// The index it is about, which belongs to that table.
    public let targetIndex: String?
    /// A starting-point fix, or nil when the fix needs human judgement / more
 /// data (e.g. which column to index — that needs the workload).
    public let suggestedSQL: String?
    /// The statement `detail` quotes the start of. It is one the user ran, so
    /// it can hold values.
    public let exampleSQL: String?

    public init(
        id: String, formerID: String? = nil, severity: Severity, category: Category,
        title: String, detail: String,
        targetNode: String? = nil, targetName: String? = nil, targetSchema: String? = nil, targetIndex: String? = nil,
        suggestedSQL: String? = nil, exampleSQL: String? = nil
    ) {
        self.id = id
        self.formerID = formerID
        self.severity = severity
        self.category = category
        self.title = title
        self.detail = detail
        self.targetNode = targetNode
        self.targetName = targetName
        self.targetSchema = targetSchema
        self.targetIndex = targetIndex
        self.suggestedSQL = suggestedSQL
        self.exampleSQL = exampleSQL
    }

    /// What `rule` found about `name`, a table or what belongs to one, in
    /// `schema`.
    init(
        rule: String, about name: String, in schema: String?, severity: Severity, category: Category,
        title: String, detail: String,
        targetNode: String?, targetName: String?, targetIndex: String? = nil, suggestedSQL: String? = nil
    ) {
        let bare = "\(rule).\(name)"
        self.init(
            id: schema.map { "\(rule).\($0).\(name)" } ?? bare, formerID: schema == nil ? nil : bare,
            severity: severity, category: category, title: title, detail: detail,
            targetNode: targetNode, targetName: targetName, targetSchema: schema, targetIndex: targetIndex,
            suggestedSQL: suggestedSQL
        )
    }

    /// What `detail` puts before the statement it quotes.
    static let exampleMark = " Example: "

    /// `detail` without the statement it quotes.
    public var reason: String {
        guard exampleSQL != nil, let mark = detail.range(of: Self.exampleMark) else { return detail }
        return String(detail[..<mark.lowerBound])
    }
}

/// Runs every analyzer over a DSG and returns the findings, most severe first
/// (feeds the Insight Panel). Which analyzers
/// run is chosen by the dialect's `DatabasePersona`
/// — relational rules never run against a document/key-value/vector
/// dialect, so a Qdrant or Redis connection doesn't get warned for missing a
/// primary key it was never meant to have.
public enum InsightEngine {
    /// The findings that need `TableRules`. A table whose rules have not been
    /// read has none.
    public static func analyze(rules: [(ref: TableRef, rules: TableRules)], dialect: DriverID) -> [Insight] {
        guard DatabasePersona.persona(for: dialect) == .relational else { return [] }
        return IndexAdvisor.unindexedForeignKeys(rules)
    }

    /// `dialect` chooses the rules and `sql` writes the suggested statements;
    /// without `sql` there are none.
    public static func analyze(_ graph: SchemaGraph, dialect: DriverID, sql: (any SQLDialect)? = nil) -> [Insight] {
        DatabasePersona.persona(for: dialect).analyzers
            .flatMap { $0.analyze(graph, dialect: sql) }
            .sorted { $0.severity != $1.severity ? $0.severity > $1.severity : $0.id < $1.id }
    }
}
