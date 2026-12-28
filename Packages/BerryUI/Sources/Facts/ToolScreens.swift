import BerryDataSourceKit
import BerryGraph
import BerryStore
import Foundation

/// What the tools that load for themselves have on the screen. A view and its
/// state are gone while another tab of the pane is in front, so each hands
/// over what it shows, and the tab can be read at any time.
struct ToolScreens {
    struct Insights: Equatable {
        var list: [Insight] = []
        /// A `place`, since an id can stand for more than one finding.
        var selectedPlace: String?
        var workloadSkipped: ProbeSkipReason?
        var isLoading = true

        var selected: Insight? { list.first { $0.place == selectedPlace } }

        /// The selected finding and those about the same table, then the
        /// others. With nothing selected all of them are others.
        var ordered: (near: [Insight], others: [Insight]) {
            guard let selected else { return ([], list) }
            let rest = list.filter { $0.place != selected.place }
            guard let table = selected.target else { return ([selected], rest) }
            return ([selected] + rest.filter { $0.target == table }, rest.filter { $0.target != table })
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

        /// Nil while what depends on the selected object is being read.
        var shown: TableGraphOverview? { overview?.object.id == selected ? overview : nil }
    }

    struct SchemaHistory {
        var marks: SchemaHistoryModel.Marks = .loading
        /// Those to choose from, of one table or view or of all.
        var shown: [SchemaChangeRecord] = []
        var object: SchemaObjectKey?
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
        case .history, .savedQueries, .artifacts, .newTable, .importCSV, .processes, .statements, .compareSchemas, .schemaBaseline, .backup: break
        }
    }
}

extension Insight {
    /// Tells findings of one rule about indexes of one name on two tables
    /// apart. `id` does not, and what the user dismissed is stored under it.
    var place: String { "\(id)\u{1F}\(targetNode ?? "")" }

    /// The table to open for it.
    var target: SchemaObjectKey? { targetName.map { SchemaObjectKey(database: targetSchema, name: $0, kind: "table") } }
}
