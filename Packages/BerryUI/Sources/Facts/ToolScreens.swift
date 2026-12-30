import BerryDataSourceKit
import BerryGraph
import BerryStore
import Foundation

/// What the tools that load for themselves have on the screen. A view and its
/// state are gone while another tab of the pane is in front, so each hands
/// over what it shows, and the tab can be read at any time.
struct ToolScreens {
    /// What was found, without the answers of people: neither their words nor
    /// their names are in here, so they cannot be given away.
    struct Insights: Equatable {
        /// What the checks or the plan of a recent query found.
        enum Item: Equatable {
            case finding(Finding)
            case query(Insight)

            var title: String {
                switch self {
                case .finding(let finding): FindingWords.title(finding)
                case .query(let insight): insight.title
                }
            }

            /// Nil where a plan does not name it.
            var table: SchemaObjectKey? {
                switch self {
                case .finding(let finding): finding.table
                case .query(let insight): insight.target
                }
            }

            /// What an answer can name to lead to it.
            var names: [ScreenLinks.Name] {
                switch self {
                case .finding(let finding):
                    // An index and a constraint have names of their own. That
                    // of a column would stand for many others.
                    let part = finding.place.object == finding.table ? nil : finding.place.column
                    return [finding.table.name, part].compactMap(\.self).map {
                        ScreenLinks.Name(schema: finding.table.database, name: $0, item: .finding(finding.id))
                    }
                case .query(let insight):
                    return insight.targetName.map {
                        [ScreenLinks.Name(schema: insight.targetSchema, name: $0, item: .query(insight.place))]
                    } ?? []
                }
            }
        }

        /// Those that are open.
        var findings: [Finding] = []
        var answered = 0
        var setAside = 0
        /// Relationships that no foreign key declares.
        var confirmed = 0
        /// What the checks looked at, also when they found nothing. Nil when
        /// none ran.
        var coverage: FindingsReport.Coverage?
        var selectedFinding: Finding.ID?

        /// Of the recent queries.
        var list: [Insight] = []
        /// A `place`, since an id can stand for more than one of them.
        var selectedPlace: String?
        var workloadSkipped: ProbeSkipReason?
        /// Whether the recent queries themselves could not be read.
        var isHistoryUnread = false
        /// Recent queries without a plan that could be looked at.
        var queriesWithoutPlan = 0
        var isLoading = true

        var isEmpty: Bool { findings.isEmpty && list.isEmpty }

        var selected: Item? {
            if let selectedFinding { return findings.first { $0.id == selectedFinding }.map(Item.finding) }
            return selectedPlace.flatMap { place in list.first { $0.place == place } }.map(Item.query)
        }

        /// The selected one and those about the same table, then the others.
        /// With nothing selected all of them are others.
        var ordered: (near: [Item], others: [Item]) {
            let all = findings.map(Item.finding) + list.map(Item.query)
            guard let selected else { return ([], all) }
            let rest = all.filter { $0 != selected }
            guard let table = selected.table else { return ([selected], rest) }
            return ([selected] + rest.filter { $0.table == table }, rest.filter { $0.table != table })
        }
    }

    struct GraphExplorer: Equatable {
        /// Tables and views. Nil until they are read.
        var objects: [GraphObject]?
        /// The id of one of them.
        var selected: String?
        /// Of the object that was selected when it was asked for.
        var overview: TableGraphOverview?
        var impact: ImpactSimulator.Report?
        /// Whether functions, procedures and triggers are listed for it.
        var listsRoutines = false

        /// Nil while what depends on the selected object is being read.
        var shown: TableGraphOverview? { overview?.object.id == selected ? overview : nil }
    }

    struct SchemaHistory {
        var marks: SchemaHistoryModel.Marks = .loading
        /// Those to choose from, of one table or view or of all.
        var shown: [SchemaChangeRecord] = []
        var object: SchemaObjectKey?
        /// Which one is not said to the assistant.
        var isOfOneRoutine = false
        var detail: SchemaHistoryModel.Detail?
    }

    /// The accounts of a store that is no SQL server.
    struct Accounts {
        var list: [DataSourceUserInfo] = []
        var failure: String?
    }

    var insights: Insights?
    var graph: GraphExplorer?
    var history: SchemaHistory?
    var accounts: Accounts?

    /// The tab of `kind` was closed.
    mutating func forget(_ kind: WorkspaceToolKind) {
        switch kind {
        case .insights: insights = nil
        case .graphExplorer: graph = nil
        case .timeline: history = nil
        case .users: accounts = nil
        case .history, .savedQueries, .artifacts, .newTable, .importCSV, .processes, .statements, .compareSchemas, .backup: break
        }
    }
}

extension Insight {
    /// Tells findings of one rule about tables of one name in two schemas
    /// apart. `id` need not, and what the user dismissed is stored under it.
    var place: String { "\(id)\u{1F}\(targetNode ?? "")" }

    /// The table to open for it.
    var target: SchemaObjectKey? { targetName.map { SchemaObjectKey(database: targetSchema, name: $0, kind: "table") } }
}
