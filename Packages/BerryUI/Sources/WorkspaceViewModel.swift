import AppKit
import BerryAI
import BerryAppGroup
import BerryCore
import BerryCredentials
import BerryDataSourceKit
import BerryDriverKit
import BerryGraph
import BerryKeyValueKit
import BerryLicense
import BerryStore
import BerryTunnel
import CryptoKit
import Foundation
import Observation

/// A workspace tool that opens as a tab instead of a modal.
/// The `kind` lets the tab strip and the content switch behave per type.
public enum WorkspaceToolKind: String, Sendable, CaseIterable {
    case history
    case savedQueries
 /// Artifacts library — durable, linkable
    /// references to queries/tabs the AI agent (or the user) created.
    case artifacts
    case newTable
    case importCSV
    case processes
    case statements
    case backup
    /// The findings about the database — a tab, not a modal, same as every
    /// other former-sheet tool here.
    case insights
 /// Graph Explorer + Impact Simulator — a tab, not
    /// a modal, same reasoning as `.insights`.
    case graphExplorer
 /// Time Machine Timeline — a tab, not a
    /// modal, same reasoning as `.insights`.
    case timeline
    /// The schemas of two connections side by side.
    case compareSchemas
 /// User & permission management — a tab,
    /// not a modal, same reasoning as `.insights`.
    case users

    var systemImage: String {
        switch self {
        case .history: "clock.arrow.circlepath"
        case .savedQueries: "bookmark"
        case .artifacts: "shippingbox"
        case .newTable: "tablecells.badge.ellipsis"
        case .importCSV: "square.and.arrow.down"
        case .processes: "cpu"
        case .statements: "stopwatch"
        case .backup: "externaldrive"
        case .insights: "lightbulb"
        case .graphExplorer: "point.3.connected.trianglepath.dotted"
        case .timeline: "clock.arrow.2.circlepath"
        case .compareSchemas: "square.split.2x1"
        case .users: "person.2"
        }
    }

    var title: String {
        switch self {
        case .history: L("History")
        case .savedQueries: L("Saved Queries")
        case .artifacts: L("Artifacts")
        case .newTable: L("New Table")
        case .importCSV: L("Import CSV")
        case .processes: L("Processes")
        case .statements: L("Costly Statements")
        case .backup: L("Backup")
        case .insights: L("Database Insights")
        case .graphExplorer: L("Graph Explorer")
        case .timeline: L("Schema History")
        case .compareSchemas: L("Compare Schemas")
        case .users: L("Users")
        }
    }
}

/// A Mermaid diagram opened from the AI chat into its own tab
/// — plain data, not `@Observable`: unlike the other
/// tab states, the diagram never changes after the chat rendered it, so
/// there's nothing here for a tab view to mutate in place.
public struct MermaidTabState: Identifiable, Sendable {
    public let id: UUID
    public let source: String
    public let title: String

    public init(id: UUID = UUID(), source: String, title: String) {
        self.id = id
        self.source = source
        self.title = title
    }
}

/// One tab in the workspace: a table grid, an SQL editor, or a tool
/// (History, Saved Queries, …) that used to be a modal.
@MainActor
public enum WorkspaceTab: @preconcurrency Identifiable {
    case table(TableTabState)
    case editor(EditorDocument)
    case tool(WorkspaceToolKind)
    /// One of `WorkspaceScreens`, by its id.
    case screen(String)
    /// ALTER designer for an existing table, a tab and not a modal, with what
    /// was edited in it.
    case alterTable(TableDesignDraft)
 /// A Mermaid diagram from the AI chat, opened full-size with zoom.
    case mermaidDiagram(MermaidTabState)
    /// The entity-relationship diagram of a table and those next to it.
    case diagram(DiagramTabState)
    /// What a table, view, routine or trigger is, and its definition.
    case object(ObjectTabState)
    /// A chart of the rows a result held when it was opened.
    case chart(ChartTabState)
    /// A Mongo collection / Qdrant point-collection tab.
    case collection(CollectionTabState)
    /// A Mongo shell query tab — sibling of `.editor` for the NoSQL side.
    case mongoShell(MongoShellTabState)
    /// A Qdrant query tab — the vector sibling of `.mongoShell`,
    /// hybrid Form/JSON query surface with scriptable read + upsert/delete.
    case qdrantQuery(QdrantQueryTabState)
 /// An Elasticsearch query tab — the search-engine
    /// sibling of `.mongoShell`/`.qdrantQuery`, a JSON-only Query DSL surface.
    case elasticsearchQuery(ElasticsearchQueryTabState)
    /// Requests to the item API of DynamoDB, beside the SQL editor.
    case dynamoDBQuery(DynamoDBQueryTabState)

    public var id: String {
        switch self {
        case .table(let state): Self.tableID(of: state.object)
        case .editor(let document): "editor:\(document.id.uuidString)"
        case .tool(let kind): "tool:\(kind.rawValue)"
        case .screen(let screen): "tool:\(screen)"
        case .alterTable(let draft):
            draft.windowID ?? (draft.createsTable ? "newTable:\(draft.original.id)" : Self.alterID(of: draft.original))
        case .collection(let state): "collection:\(state.ref.id)"
        case .mongoShell(let state): "mongoShell:\(state.id.uuidString)"
        case .qdrantQuery(let state): "qdrantQuery:\(state.id.uuidString)"
        case .elasticsearchQuery(let state): "elasticsearchQuery:\(state.id.uuidString)"
        case .dynamoDBQuery(let state): "dynamoDBQuery:\(state.id.uuidString)"
        case .mermaidDiagram(let state): "mermaidDiagram:\(state.id.uuidString)"
        case .diagram(let state): state.windowID ?? Self.diagramID(of: state.subject)
        case .object(let state): Self.objectID(of: state.object)
        case .chart(let state): "chart:\(state.id.uuidString)"
        }
    }

    /// Two databases can hold a table of one schema and name, and a tab opened
    /// before a USE must not stand in for the other one's.
    private static func scope(_ catalog: String?) -> String {
        catalog.map { "\($0)/" } ?? ""
    }

    static func alterID(of design: TableDesign) -> String {
        "alter:\(scope(design.catalog))\(design.database ?? "").\(design.name)"
    }

    static func diagramID(of subject: DiagramSubject) -> String {
        switch subject {
        case .table(let table): "diagram:\(scope(table.catalog))\(table.id)"
        case .schema(let schema, _, let catalog): "diagram:\(scope(catalog))schema:\(schema ?? "")"
        case .group(_, let name, let schema, let catalog): "diagram:\(scope(catalog))schema:\(schema ?? "")\u{1F}\(name)"
        case .saved(let id, _, _, _): diagramID(ofSaved: id)
        }
    }

    static func diagramID(ofSaved id: UUID) -> String { "diagram:saved:\(id.uuidString)" }

    static func tableID(of object: SchemaObject) -> String {
        "table:\(scope(object.catalog))\(object.id)"
    }

    static func objectID(of object: SchemaObject) -> String {
        "object:\(scope(object.catalog))\(object.id)"
    }

    public var title: String {
        switch self {
        case .table(let state):
            if let db = state.object.database, !db.isEmpty, db != "public" && db != "dbo" {
                "\(db).\(state.object.name)"
            } else {
                state.object.name
            }
        case .editor(let document): document.title
        case .tool(let kind): kind.title
        case .screen(let screen): WorkspaceScreens.screen(screen)?.title ?? screen
        case .alterTable(let draft) where draft.createsTable: L("New Table")
        case .alterTable(let draft):
            if let db = draft.original.database, !db.isEmpty, db != "public" && db != "dbo" {
                L("Edit Table") + ": \(db).\(draft.original.name)"
            } else {
                L("Edit Table") + ": \(draft.original.name)"
            }
        case .collection(let state): state.ref.name
        case .mongoShell(let state): state.title
        case .qdrantQuery(let state): state.title
        case .elasticsearchQuery(let state): state.title
        case .dynamoDBQuery(let state): state.title
        case .mermaidDiagram(let state): state.title
        case .diagram(let state): L("\(state.name) – Diagram")
        case .object(let state): L("\(Self.shownName(of: state.object)) – Details")
        case .chart(let state): L("\(state.source.title) – Chart")
        }
    }

    /// With its schema, unless that is the one tables are in by default.
    private static func shownName(of object: SchemaObject) -> String {
        guard let schema = object.database, !["", "public", "dbo"].contains(schema) else { return object.name }
        return "\(schema).\(object.name)"
    }

    public var systemImage: String {
        switch self {
        case .table: "tablecells"
        case .editor: "curlybraces.square"
        case .tool(let kind): kind.systemImage
        case .screen(let screen): WorkspaceScreens.screen(screen)?.systemImage ?? "macwindow"
        case .alterTable: "tablecells.badge.ellipsis"
        case .collection(let state): state.kind == .vector ? "point.3.filled.connected.trianglepath.dotted" : "tray.full"
        case .mongoShell: "curlybraces.square"
        case .qdrantQuery: "point.3.filled.connected.trianglepath.dotted"
        case .elasticsearchQuery: "magnifyingglass"
        case .dynamoDBQuery: "bolt.horizontal"
        case .mermaidDiagram: "point.3.connected.trianglepath.dotted"
        case .diagram: DiagramText.systemImage
        case .object: ObjectText.systemImage
        case .chart: "chart.bar"
        }
    }

    /// Whether the tab cannot have a window of its own.
    var staysInMainWindow: Bool {
        switch self {
        case .tool: true
        case .screen(let screen): WorkspaceScreens.screen(screen)?.staysInMainWindow == true
        default: false
        }
    }
}

/// One editor group = one pane in the split. Holds an ordered subset
/// of the open tabs and its own active tab, so groups stay independent.
public struct EditorGroup: Identifiable, Sendable {
    public let id: String
    public var tabIDs: [String]
    public var activeTabID: String?
}

/// Whether one version of an artifact could be opened, and why not.
enum OpenedResult: Sendable, Equatable {
    case opened
    /// This Mac deleted the version, or the artifact with all of them.
    case noLongerKept
    /// Nothing to open in this window: the object is not in the open
    /// database, the artifact belongs to another connection, a newer version
    /// of the app wrote it, or the store could not be read.
    case notFound
}

/// One row of the split grid: a horizontal strip of groups. Rows
/// stack vertically, so the whole layout is a rows-of-columns grid like VS Code
/// — "split right" adds a column to a row, "split down" adds a new row.
public struct EditorLayoutRow: Identifiable, Sendable {
    public let id: String
    public var groupIDs: [String]
}

/// What the plans of the recent statements show, and why there are no plans
/// when there are none.
public struct InsightsReport: Sendable {
    public let insights: [Insight]
    public let workloadSkipped: ProbeSkipReason?
    /// See `PlanHarvestResult.queries`.
    let queries: Int, queriesRead: Int
    /// Why the recent statements themselves could not be read.
    var historyFailure: String?

    /// The same reading with other insights, the most severe first.
    func with(_ insights: [Insight]) -> InsightsReport {
        InsightsReport(
            insights: Self.ordered(insights), workloadSkipped: workloadSkipped, queries: queries, queriesRead: queriesRead,
            historyFailure: historyFailure
        )
    }

    static func ordered(_ insights: [Insight]) -> [Insight] {
        insights.sorted { $0.severity != $1.severity ? $0.severity > $1.severity : $0.id < $1.id }
    }
}

/// ViewModel for one workspace (1 window)
/// Owns the saved-profile list, the single active session and the tab strip.
@MainActor
@Observable
public final class WorkspaceViewModel {
 // MARK: Saved profiles

    public private(set) var profiles: [ConnectionProfile] = []
    public private(set) var storeError: String?
    /// Set when the store did not open at launch, in which case `store` is nil
    /// for the life of this window.
    private(set) var storeOpenFailure: StoreOpenFailureMessage?

    // MARK: Active session

    public internal(set) var session: Session?
    /// The database of the open session when it is another one than the saved
    /// connection's own (`WorkspaceViewModel+Databases`).
    private(set) var databaseWorkspaceTarget: DatabaseWorkspaceTarget?
    /// What this window is for, also while it is not connected: the target of
    /// the last attempt, or of a window that macOS restored.
    var windowTarget: DatabaseWorkspaceTarget?
    /// The database of the open session, once the server no longer has it.
    var lostDatabase: String?
    /// What the last connect could not open, until it is closed or deleted.
    var unopenedTexts: UnopenedTexts?
    /// The list of databases is open in the sidebar.
    var showsDatabaseList = false
    public private(set) var activeProfileID: UUID? {
        didSet {
            lostDatabase = nil
            if activeProfileID == nil { databaseWorkspaceTarget = nil }
        }
    }
    public internal(set) var catalog: SchemaCatalog?
 /// Manual transaction control for the editor — reset per session
    /// because a transaction is scoped to one physical connection.
    public private(set) var transaction = TransactionController()
    public private(set) var objects: [SchemaObject] = [] {
        didSet {
            guard objects != oldValue else { return }
            objectsByName = nil
            nameSearch = ObjectSearch(objects, given: nameSearch.given)
            if objects.isEmpty { forgetGivenNames() }
        }
    }
    /// `objects` by their exact name, for a history that asks for each card.
    @ObservationIgnored private var objectsByName: [String: [SchemaObject]]?
    /// Finds `objects` by name for the sidebar and Quick Open.
    var nameSearch = ObjectSearch()
    @ObservationIgnored var givenNamesSource: GivenNamesSource?
    /// The latest reading, for a test to wait for.
    @ObservationIgnored var givenNamesReading: Task<Void, Never>?
    /// The database `objects` was listed in, on a connection that can change
    /// its current one; nil on any other.
    public private(set) var listedDatabase: String?
    private var listsProfileDatabase = true
    public var selectedObjectIDs: Set<String> = [] {
        didSet {
            selectedObjectID = selectedObjectIDs.first
            selectedCollectionID = selectedObjectIDs.first
            if selectedObjectIDs.isEmpty {
                selectionAnchorID = nil
                selectionLeadID = nil
            }
        }
    }
    public var selectedObjectID: SchemaObject.ID?
    public private(set) var selectionAnchorID: String?
    public private(set) var selectionLeadID: String?

    public func selectObject(
        id: String,
        isShift: Bool = false,
        isCommand: Bool = false,
        visibleIDs: [String] = []
    ) {
        if isShift {
            let anchor = selectionAnchorID ?? selectedObjectIDs.first ?? id
            selectionLeadID = id
            if let anchorIdx = visibleIDs.firstIndex(of: anchor),
               let targetIdx = visibleIDs.firstIndex(of: id) {
                let start = min(anchorIdx, targetIdx)
                let end = max(anchorIdx, targetIdx)
                selectedObjectIDs = Set(visibleIDs[start...end])
                if selectionAnchorID == nil {
                    selectionAnchorID = anchor
                }
            } else {
                selectedObjectIDs = [id]
                selectionAnchorID = id
            }
        } else if isCommand {
            if selectedObjectIDs.contains(id) {
                selectedObjectIDs.remove(id)
            } else {
                selectedObjectIDs.insert(id)
            }
            selectionAnchorID = id
            selectionLeadID = id
        } else {
            selectedObjectIDs = [id]
            selectionAnchorID = id
            selectionLeadID = id
        }
    }

    public func selectNextObject(visibleIDs: [String], isShift: Bool = false) {
        guard !visibleIDs.isEmpty else { return }
        if isShift {
            let anchor = selectionAnchorID ?? selectedObjectIDs.first ?? visibleIDs[0]
            let currentLead = selectionLeadID ?? anchor
            guard let anchorIdx = visibleIDs.firstIndex(of: anchor),
                  let leadIdx = visibleIDs.firstIndex(of: currentLead) else {
                return
            }
            if leadIdx + 1 < visibleIDs.count {
                let newLeadIdx = leadIdx + 1
                let newLead = visibleIDs[newLeadIdx]
                selectionLeadID = newLead
                let start = min(anchorIdx, newLeadIdx)
                let end = max(anchorIdx, newLeadIdx)
                selectedObjectIDs = Set(visibleIDs[start...end])
            }
        } else {
            let currentID = selectionLeadID ?? selectionAnchorID ?? selectedObjectIDs.first
            if let current = currentID, let idx = visibleIDs.firstIndex(of: current) {
                if idx + 1 < visibleIDs.count {
                    let nextID = visibleIDs[idx + 1]
                    selectedObjectIDs = [nextID]
                    selectionAnchorID = nextID
                    selectionLeadID = nextID
                }
            } else if let first = visibleIDs.first {
                selectedObjectIDs = [first]
                selectionAnchorID = first
                selectionLeadID = first
            }
        }
    }

    public func selectPreviousObject(visibleIDs: [String], isShift: Bool = false) {
        guard !visibleIDs.isEmpty else { return }
        if isShift {
            let anchor = selectionAnchorID ?? selectedObjectIDs.first ?? visibleIDs[0]
            let currentLead = selectionLeadID ?? anchor
            guard let anchorIdx = visibleIDs.firstIndex(of: anchor),
                  let leadIdx = visibleIDs.firstIndex(of: currentLead) else {
                return
            }
            if leadIdx > 0 {
                let newLeadIdx = leadIdx - 1
                let newLead = visibleIDs[newLeadIdx]
                selectionLeadID = newLead
                let start = min(anchorIdx, newLeadIdx)
                let end = max(anchorIdx, newLeadIdx)
                selectedObjectIDs = Set(visibleIDs[start...end])
            }
        } else {
            let currentID = selectionLeadID ?? selectionAnchorID ?? selectedObjectIDs.first
            if let current = currentID, let idx = visibleIDs.firstIndex(of: current) {
                if idx > 0 {
                    let prevID = visibleIDs[idx - 1]
                    selectedObjectIDs = [prevID]
                    selectionAnchorID = prevID
                    selectionLeadID = prevID
                }
            } else if let last = visibleIDs.last {
                selectedObjectIDs = [last]
                selectionAnchorID = last
                selectionLeadID = last
            }
        }
    }
    public internal(set) var errorMessage: String?
    public private(set) var isConnecting = false {
        didSet {
            if !isConnecting {
                (isUnlockingSSHKey, isWaitingForSSHAgent) = (false, false)
                // The windows were closed while this connected.
                if isWithoutWindow { closeTunnel() }
            }
        }
    }
    /// The SSH tunnel of the attempt in progress is deriving the key from
    /// its private key's passphrase, which takes a second or more
    /// (`SSHTunnelProgress`).
    public private(set) var isUnlockingSSHKey = false
    /// The person's SSH agent takes its time to sign: it may be asking them.
    public private(set) var isWaitingForSSHAgent = false
    /// Ends the wait for the servers of the attempt in progress.
    @ObservationIgnored private var stopWaiting: (() -> Void)?
    @ObservationIgnored private(set) var wasStopped = false
    /// Counts `beginConnect` calls, so a progress report that arrives after
    /// its attempt ended is recognised.
    private var connectAttempt = 0

    /// What the view shows while `isConnecting`.
    public var connectingStatus: String {
        if isWaitingForSSHAgent {
            return L("Waiting for your SSH agent. It may ask you to agree or to touch a device…")
        }
        return isUnlockingSSHKey ? L("Unlocking the SSH key…") : L("Connecting…")
    }

    /// Ends the attempt in progress, also one that waits for the person.
    public func cancelConnecting() {
        sshConversation.cancel()
        guard let stopWaiting else { return }
        wasStopped = true
        stopWaiting()
    }

    /// Runs what an attempt waits for, so that `cancelConnecting` can end it.
    /// `close` gets what was opened all the same when that came too late.
    func waiting<Value: Sendable>(
        for work: @escaping @MainActor () async throws -> Value, closing close: @MainActor (Value) async -> Void
    ) async throws -> Value {
        // Stopped between two waits, or before the first.
        if wasStopped { throw CancellationError() }
        let task = Task { try await work() }
        stopWaiting = { task.cancel() }
        defer { stopWaiting = nil }
        let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        guard wasStopped else { return value }
        await close(value)
        throw CancellationError()
    }

    /// What a failed attempt shows: nothing when the person ended it.
    private func connectFailure(_ error: any Error) -> String? {
        if wasStopped || error is CancellationError { return nil }
        return (error as? ServerQuestion)?.refusal ?? error.localizedDescription
    }

    /// License tier gating: when false, the Database
    /// Intelligence layer (DSG harvest, analyzers, Graph Explorer) stays off.
    /// The view keeps this in sync with the license entitlement; defaults on so
    /// tests and profileless quick-open aren't gated.
    public var intelligenceEntitled = true

 // MARK: Active NoSQL/vector session — mutually
    // exclusive with `session` above: connecting to one tears down the other
    // (one active connection per workspace, SQL XOR NoSQL).

    public private(set) var dataSourceSession: DataSourceSession?
    public private(set) var collections: [CollectionRef] = []
 // Key-value (Redis) — third sibling, mutually
    // exclusive with both `session` and `dataSourceSession` above.
    public private(set) var keyValueSession: KeyValueSession? {
        didSet {
            keyWorkspace?.close()
            keyWorkspace = keyValueSession.map(makeKeyWorkspace)
            keyValueDatabase = keyValueSession?.database ?? 0
        }
    }
    /// The numbered database that the key list reads and writes.
    @ObservationIgnored private var keyValueDatabase = 0
    /// What is open of `keyValueSession`, with what is typed there.
    private(set) var keyWorkspace: KeyValueWorkspace?
    /// Sidebar/tree selection for collections — kept separate from
    /// `selectedObjectID` (SQL-shaped `SchemaObject.ID`) even though both
    /// happen to be `String`, so the two session kinds' state stays distinct.
    public var selectedCollectionID: String?

 // MARK: Tabs

    /// All open tabs (the documents/grids themselves) — the source of truth.
    /// Which pane shows which tab is tracked by `groups`, not here.
    public private(set) var tabs: [WorkspaceTab] = []

 /// Editor groups (VS Code-style). Each group owns an ordered
    /// subset of `tabs` and its own active tab, so the panes are independent.
    /// `focusedGroupID` is where new tabs land. `groups` is the data store;
    /// `layoutRows` is the 2D arrangement (which group sits where in the grid).
    public private(set) var groups: [EditorGroup] = []
    public private(set) var layoutRows: [EditorLayoutRow] = []
    public var focusedGroupID: String = ""
    private var editorCounter = 0
    private var mermaidDiagramCounter = 0

    public private(set) var store: BerryStore?
    private var snapshotSink: (any SchemaSnapshotSink)?

    // MARK: Schema graph

    /// Runs the schema harvest passes of this workspace's connections, off the
    /// main actor. Nil when the store did not open.
    @ObservationIgnored private(set) var harvestCoordinator: HarvestCoordinator?
    /// One catalog connection per open session, so a pass never waits behind
    /// the user's own statements on the session's connection.
    @ObservationIgnored var metadataConnections = MetadataConnections()
    /// One read-only connection per open session, for the statements the
    /// assistant runs without a card; see `ReadOnlyConnections`. Replaced by
    /// tests.
    @ObservationIgnored var readOnlyConnections = ReadOnlyConnections()
    /// Makes the plans of this workspace's sessions, on connections apart
    /// from the user's statements and from the assistant's. Replaced by
    /// tests.
    @ObservationIgnored var planRouter = PlanRouter()
    /// One connection per open session for the Processes view, apart from
    /// the catalog connection: a pass reads in one transaction, and on
    /// PostgreSQL a session list read inside it would show the activity as
    /// of the transaction's first read
    /// (https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-STATS-VIEWS).
    let monitorConnections = MetadataConnections(purpose: .monitor)
    /// One connection per open session for the Users tab, apart from that of
    /// the Processes view: a server with many tables takes a while to list
    /// who may do what, and the session list has a time limit for its
    /// answer. Replaced by tests.
    @ObservationIgnored var accountConnections = MetadataConnections(purpose: .monitor)
    /// Makes the pool for one review of all accounts. Replaced by tests.
    @ObservationIgnored var openReviewConnections: @Sendable () -> MetadataConnections = { MetadataConnections(purpose: .monitor) }
    /// One connection per open session for its diagrams, apart from the
    /// catalog connection: a pass holds that one from its first statement to
    /// its last, and a diagram would open only after it. Replaced by tests.
    @ObservationIgnored var diagramConnections = MetadataConnections(purpose: .diagram)
    @ObservationIgnored lazy var diagramReader = DiagramReader(connections: diagramConnections)
    /// The readings of the open diagrams.
    @ObservationIgnored var diagramLoaders: [DiagramLoader] = []
    /// The last close of the connection that the diagrams share.
    @ObservationIgnored var diagramRelease: Task<Void, Never>?
    /// Those of the object tabs. Apart from the one of the diagrams, which
    /// closes with the last diagram. Replaced by tests.
    @ObservationIgnored var objectConnections = ObjectConnections()
    /// One read-only connection per open session for its routines, apart from
    /// the catalog connection: their texts can take minutes. Replaced by tests.
    @ObservationIgnored var routineConnections = MetadataConnections(isReadOnly: true, stopsAfterFailure: true)
    /// Shared with every window on the same store, so that the app reads the
    /// routines of one connection at a time.
    @ObservationIgnored private(set) var routineHarvest: RoutineHarvest?
    /// The readings of this window that are not over.
    var routineReadings: [UUID: Task<RoutineReadingOutcome, Never>] = [:]
    /// How the last one of the whole list ended that sent something. One that
    /// read it counts for every window on the connection.
    var routineOutcome: RoutineReadingOutcome?
    var routineRefresh: RoutineRefresh?
    /// Moves when a reading has ended, in any window on the connection, and
    /// when the texts were deleted.
    var routinesRevision = 0
    @ObservationIgnored var routineLoad: RoutineLoad?
    /// What `showRoutines(at:)` was asked for, until the screen has taken it.
    var routinesTable: TableRef?
    /// The one function, procedure or trigger whose changes the schema history
    /// shows. Kept like `timelineObject`; one of the two is nil.
    var routineOfHistory: RoutineID?
    /// Shared with every window on the same store; see `sharedGraphWork`.
    let embeddingDrains: SchemaEmbeddingDrains
    /// Shared with every window on the same store; see `sharedGraphWork`.
    let passGate: HarvestPassGate
    /// Identifies this workspace's drains among those of every window on the
    /// same store.
    let workspaceID = UUID()
    /// Set once the workspace's window closed; its graph work never starts
    /// again.
    @ObservationIgnored private(set) var isClosed = false
    /// Whether that window has come back since, for something that was opened
    /// in a window of a tab.
    @ObservationIgnored private(set) var isShownAgain = false
    private var isWithoutWindow: Bool { isClosed && !isShownAgain && detachedTabIDs.isEmpty }
    /// Gives memory back when the system reports pressure: the store's page
    /// and statement caches, which GRDB releases on its own only on iOS
    /// (https://github.com/groue/GRDB.swift/blob/v7.11.1/README.md#memory-management), and
    /// the full graph a graph view keeps, hundreds of megabytes for a large
    /// schema. The next read loads the graph again.
    @ObservationIgnored private(set) var storeMemory: StoreMemoryManager?
    /// Whether a profile allows its table names to leave the machine now.
    /// Without it nothing is embedded.
    @ObservationIgnored public var schemaEmbeddingAllowed: ((UUID) -> Bool)?
    /// Builds the transport one drain sends a profile's names with; the drain
    /// releases it when it ends.
    @ObservationIgnored public var makeSchemaEmbeddingTransport: (() -> SchemaEmbeddingTransport)?
    /// When the active profile's stored schema last changed. Views that show
    /// the graph reload when it moves.
    public private(set) var graphChangedAt: Date?
    /// Moves when a pass of the active profile stored rules or facts of the
    /// database, which come after the schema and leave `graphChangedAt` as it
    /// was.
    public private(set) var rulesRevision = 0
    /// Moves with every change of a name or a description, in any window, and
    /// when another one counted the rows of a relationship.
    public internal(set) var annotationsRevision = 0 {
        didSet { readGivenNames(again: true) }
    }
    /// Moves when columns or relationships of the active profile were counted in
    /// the rows, in any window, see `takeRowsCounted`.
    var measurementsRevision = 0
    /// Whether something was counted that the findings do not have yet.
    @ObservationIgnored var hasLateCount = false
    /// When the stored statistics of the active profile were read. Views that
    /// show them read them again when it moves.
    private(set) var statisticsReadAt: Date?
    /// When a later reading of them failed, nil where none did.
    private(set) var statisticsFailedAt: Date?
    /// What the checks found, kept as long as `loadedGraphs`.
    @ObservationIgnored var findingChecks: FindingChecks? {
        didSet { if oldValue?.key != findingChecks?.key { oldValue?.cancel() } }
    }
    /// How many of them are open for each table, for its page.
    var tableFindings: TableFindings?
    /// How often the checks ran, so a test can tell kept findings from new
    /// ones.
    @ObservationIgnored var findingRuns = 0
    /// Asks the person about names and descriptions; a test answers here
    /// instead.
    @ObservationIgnored var annotationQuestions = AnnotationQuestions()
    /// What the added screens show of them; a test names others here.
    @ObservationIgnored var annotationScreens = WorkspaceScreens.annotations
    /// Names of a database that the connection opened before, as long as the
    /// person has not answered.
    var formerAnnotations: FormerAnnotations?
    /// The session for which that was looked up.
    @ObservationIgnored var formerAnnotationsSession: UUID?
    /// The session in which the person has seen enough of the notice that names
    /// were written while the connection led elsewhere.
    var placeNoticeHiddenIn: UUID?
    /// The collation of a database on SQL Server, by the session and the name
    /// of the database.
    @ObservationIgnored var annotationCollations: [String: String] = [:]
    /// The open sheet about names or comments, nil while there is none.
    var annotationSheet: AnnotationSheet? {
        didSet { annotationSheetOrigin = detachedWindows.keyTabID }
    }
    /// The tab in a window of its own in which the sheet was asked for.
    private var annotationSheetOrigin: String?
    /// The tab whose window shows the sheet, or nil for the main one, which
    /// can be closed.
    var annotationSheetPlace: String? {
        if let annotationSheetOrigin, detachedTabIDs.contains(annotationSheetOrigin) { return annotationSheetOrigin }
        return isClosed ? sshPlace : nil
    }
    /// Whether a sheet about names or comments is open, which keeps another
    /// one from opening. Its window then comes to the front.
    func bringsAnnotationSheetToFront() -> Bool {
        guard annotationSheet != nil else { return false }
        if let annotationSheetPlace { showDetachedTab?(annotationSheetPlace) } else { bringWindowToFront() }
        return true
    }
    /// To be told to the names once the transaction is committed. The page of
    /// a renamed table says that it waits.
    var uncommittedChanges: [UncommittedChange] = []
    /// Tells them; a test waits for it.
    @ObservationIgnored var notingChanges: Task<Void, Never>?
    /// What the schema check of this session found, for the line above the
    /// object list. Nil while the first pass runs, and on a connection whose
    /// schema is not recorded.
    public internal(set) var schemaCheck: SchemaCheckNote?
    /// Whether that check left out the routines, which this kind of database
    /// has: they are read later and less often than the tables.
    var isSchemaCheckWithoutRoutines = false
    /// The baseline of the active profile and how its last check ended, and
    /// when the schema differed from it, the latest first.
    var pinnedSchema: SchemaBaseline?
    /// Whether it has a baseline that this version of the app cannot read.
    var isBaselineUnreadable = false
    var schemaDrifts: [SchemaDriftRecord] = []
    /// How many readings of it have begun, and which of them is shown.
    @ObservationIgnored var baselineReadings = (begun: 0, shown: 0)
    /// The stored schema of the active profile, as of the last pass.
    private var storedSchema: GraphReader.State?
    /// Passes this workspace waits for, by session.
    private var schemaReads: [UUID: Int] = [:]
    /// Calls of `harvestGraphNow` that are not over. Each starts to read the
    /// statistics before it ends.
    @ObservationIgnored private var graphHarvests = 0
    /// The session the line is about and the last check before it began,
    /// which is nil on a connection never checked before.
    @ObservationIgnored private var schemaBaseline: (sessionID: UUID, checkedAt: Date?)?
    /// When this window last asked for a pass.
    @ObservationIgnored private var schemaPassAskedAt = Date.distantPast
    /// The line can be in the making twice at once: the last time that began,
    /// and the one on screen.
    @ObservationIgnored private var schemaCheckTurns = (begun: 0, shown: 0)
    /// What the last pass of this session came to, from before the line about
    /// it is written.
    @ObservationIgnored private var lastPassOutcome: HarvestOutcome?
    /// When a statement of this window last changed the schema.
    @ObservationIgnored private var changedSchemaAt: Date?
    /// The transaction in which it did is still open, so that no other
    /// connection sees the change.
    @ObservationIgnored private var isSchemaChangeOpen = false
    /// The recorded change the schema history opens at. `serial` moves with
    /// every request, so asking for the same change twice opens it twice.
    public private(set) var timelineStart: TimelineStart?
    @ObservationIgnored private var timelineStartSerial = 0
    /// The one table or view whose changes the schema history shows, or nil
    /// for all. Kept here, so it is still there when its tab is shown again.
    var timelineObject: SchemaObjectKey?

    public struct TimelineStart: Equatable, Sendable {
        public let changeID: Int64
        let serial: Int
    }
    @ObservationIgnored private var loadedGraphs: [GraphDepth: GraphLoad] = [:]
    /// Open views that show the graph. The graph is cached only while
    /// one is open, so a large schema's graph is not held for the session.
    @ObservationIgnored private(set) var graphViewers = 0
    /// Graph loads started, so a test can tell a cached graph from a
    /// reloaded one.
    @ObservationIgnored private(set) var graphLoads = 0
    @ObservationIgnored private(set) var statisticsRefresh: Task<Void, Never>?
    /// Saved profiles whose last pass found more tables than a whole-catalog
    /// pass handles well, as far as this workspace has seen; the sidebar marks
    /// them so the user can narrow their scope.
    public private(set) var profilesNeedingSchemaScope: Set<UUID> = []
    /// The open SQL session whose graph work is live. Cleared as soon as that
    /// work stops, before its metadata connection closes, so a pass still
    /// asking for an introspector can no longer resolve the closing session.
    @ObservationIgnored private var graphSession: Session?
    /// The connection as it was when the SQL session was opened. The saved one
    /// can be edited since, so where this window reads and writes is taken from
    /// here. Nil without a session and for a connection that is not saved.
    @ObservationIgnored private(set) var openedProfile: ConnectionProfile?
    /// Where the open SQL session leads, also after its graph work stopped
    /// with the window. Nil for a connection that is not saved, and in a window
    /// on another database than the connection's own.
    @ObservationIgnored private(set) var graphPlace: String?
    /// Where `openedProfile` leads. Unlike `graphPlace` it is there in the
    /// window of another database too, so whatever is kept by it names the
    /// database beside it.
    var connectionPlace: String? { openedProfile.map { $0.placeFingerprint(database: $0.database) } }
    /// Profiles whose graph work stopped with their session and which have
    /// not been opened again.
    @ObservationIgnored private var leftGraphProfiles: Set<UUID> = []
    /// The last session close's teardown of graph work, kept so it can be
    /// awaited.
    @ObservationIgnored private(set) var closingGraphWork: Task<Void, Never>?
    /// Runs in `closeWorkspace()`'s teardown before the catalog connections
    /// close, so a test can hold the teardown open.
    @ObservationIgnored var beforeClosingConnections: (@Sendable () async -> Void)?

    /// What a reader of the graph needs from it.
    private enum GraphDepth {
        /// Names and what joins them. Read from indexes alone, so a list of
        /// thousands of tables does not wait for their definitions.
        case tables
        /// The columns, indexes and statistics too.
        case full
    }

    private struct GraphLoad {
        let profileID: UUID
        /// The stored schema's revision the graph was read at.
        let revision: Int
        let task: Task<SchemaGraph?, Never>
    }

    /// Every open workspace, so quitting can ask about their unsaved work,
    /// stop their passes and close their catalog and read-only connections.
    /// Weak, so a closed window's workspace is released.
    static let openWorkspaces = NSHashTable<WorkspaceViewModel>.weakObjects()

    /// This window and the others on the same file. Each has opened the store
    /// for itself, and they share the pass gate.
    var windowsOnTheStore: [WorkspaceViewModel] { Self.openWorkspaces.allObjects.filter { $0.passGate === passGate } }
    /// The question before quitting has been answered for a step that takes
    /// things down before it quits.
    static var quitIsApproved = false

    public init(upgrade: StoreUpgrade = .shared) {
        (embeddingDrains, passGate) = Self.sharedGraphWork(forStorePath: try? upgrade.url().path)
        seals = .shared
        do {
            store = try upgrade.open()
            profiles = try store?.allProfiles() ?? []
        } catch let error where store == nil {
            storeOpenFailure = StoreOpenFailureMessage(error)
        } catch {
            storeError = error.localizedDescription
        }
        wireSinks()
        wireHarvest()
        guard let store else { return }
        Self.eraseDeletedContent(of: store)
        Task { [weak self] in
            await self?.loadSeals()
            Self.moveSavedSecrets(of: store)
        }
    }

    private static var hasStartedErasing = false

    /// Once in a run of the app, when the first window has long been there. It
    /// gives way to every write, so it is tried again, each time after a longer
    /// pause: what it copied until then is lost.
    private static func eraseDeletedContent(of store: BerryStore) {
        guard !hasStartedErasing else { return }
        hasStartedErasing = true
        Task.detached(priority: .utility) {
            var pause = 30
            for _ in 0..<12 {
                try? await Task.sleep(for: .seconds(pause))
                guard store.eraseDeletedContent() else { return }
                pause = min(pause * 2, 3_600)
            }
        }
    }

    /// Test-only initializer with an injected store path. Its connections
    /// are sealed only when it is given a place for the key.
    public init(storePath: String, sealKeys: MCPAccessKeyStore? = nil) throws {
        seals = ConnectionSeals(keys: sealKeys)
        (embeddingDrains, passGate) = Self.sharedGraphWork(forStorePath: storePath)
        store = try BerryStore(path: storePath)
        profiles = try store?.allProfiles() ?? []
        wireSinks()
        wireHarvest()
    }

    /// See `WorkspaceViewModel+ConnectionSeals`.
    let seals: ConnectionSeals
    static var hasMovedSecrets = false
    var connectionQuestion: ConnectionQuestion?
    /// The connection the person chose to open while the Keychain is locked,
    /// as they were shown it.
    @ObservationIgnored var connectsWithoutSecrets: ConnectionProfile?
    @ObservationIgnored var serverAnswers: [UUID: ServerAnswer] = [:]
    /// The connections in `profiles` that are strict in place of a protection
    /// that changed.
    private(set) var changedProtections: Set<UUID> = []

    private static var sharedDrains: [String: SchemaEmbeddingDrains] = [:]
    private static var sharedPassGates: [String: HarvestPassGate] = [:]

    /// The drains and the pass gate of every workspace on the store at
    /// `path`. Each window has its own workspace, coordinator and catalog
    /// connections, but a profile open in two windows is harvested by one
    /// pass at a time and drained once, and the app as a whole runs no more
    /// passes at once than one coordinator would. An in-memory store, or one
    /// whose path is unknown, is a store of its own and shares nothing.
    private static func sharedGraphWork(forStorePath path: String?) -> (SchemaEmbeddingDrains, HarvestPassGate) {
        guard let path, path != ":memory:", !path.isEmpty else { return (SchemaEmbeddingDrains(), HarvestPassGate()) }
        let drains = sharedDrains[path] ?? SchemaEmbeddingDrains()
        let gate = sharedPassGates[path] ?? HarvestPassGate()
        sharedDrains[path] = drains
        sharedPassGates[path] = gate
        return (drains, gate)
    }

    /// The coordinator's passes read the catalog through the metadata
    /// connection of the profile's open session. A profile without one fails
    /// the pass as a connection failure: nothing here connects in the
    /// background.
    private func wireHarvest() {
        Self.openWorkspaces.add(self)
        guard let store else { return }
        // The pressure source calls back on a utility queue.
        storeMemory = StoreMemoryManager(store: store, onPressure: { [weak self] in
            Task { @MainActor in self?.dropLoadedGraphs() }
        })
        let connections = metadataConnections
        let introspector: HarvestCoordinator.IntrospectorProvider = { [weak self] profileID in
            let session = try await MainActor.run { () throws -> Session in
                guard let self else { throw CancellationError() }
                return try self.harvestSession(for: profileID)
            }
            // A pass cancelled while it waited, because its session is
            // closing, must not open a connection for that session.
            try Task.checkCancellation()
            return try await connections.connection(for: session).introspector
        }
        // The connection a failed pass read through may be dead; the next
        // pass connects again. Only the profile's current session is touched:
        // a session closed since then took its connection with it.
        let dropConnection: @Sendable (UUID) async -> Void = { [weak self] profileID in
            let sessionID = await MainActor.run { () -> UUID? in
                guard let session = self?.graphSession, session.profileID == profileID else { return nil }
                return session.id
            }
            if let sessionID { await connections.discard(sessionID: sessionID) }
        }
        harvestCoordinator = HarvestCoordinator(
            store: store, introspector: introspector, dropConnection: dropConnection,
            onRulesRead: { [weak self] profileID in await self?.noteRulesRead(profileID) },
            onBaselineChecked: { [weak self] profileID in await self?.noteBaselineChecked(profileID) }, passGate: passGate
        )
        routineHarvest = windowsOnTheStore.compactMap(\.routineHarvest).first ?? RoutineHarvest(store: store)
    }

    /// A pass was requested for a profile with no open session; the
    /// coordinator records it as a connection failure.
    struct NoOpenSession: Error {}

    private func noteRulesRead(_ profileID: UUID) async {
        guard activeProfileID == profileID, let session else { return }
        rulesRevision += 1
        // The pass is of this window, and the others show the same schema.
        let others = windowsOnTheStore.filter { $0 !== self && $0.schemaProfileID == profileID }
        for other in others { other.rulesRevision += 1 }
        await recountSchemaChanges(of: session, profileID: profileID)
        // The rules have what the columns lack, such as the length of a type.
        for window in [self] + others { await window.compareKeptChecks() }
    }

    /// The line about the check is written before the rules and the routines
    /// are read.
    func recountSchemaChanges(of session: Session, profileID: UUID) async {
        await reloadSchemaStatus()
        switch schemaCheck {
        case .unchanged, .changed, .recorded:
            // A pass that failed meanwhile may not have written its line yet.
            guard let lastPassOutcome else { return }
            await noteSchemaCheck(lastPassOutcome, session: session, profileID: profileID)
        case .notChecked, nil: break
        }
    }

    /// The session a pass for `profileID` reads the catalog through. A pass
    /// for a profile this workspace has left was cancelled with its session,
    /// even when the cancel has not reached the coordinator yet, so it throws
    /// `CancellationError` rather than counting as a connection failure that
    /// starts a backoff.
    func harvestSession(for profileID: UUID) throws -> Session {
        if isClosed { throw CancellationError() }
        if let graphSession, graphSession.profileID == profileID { return graphSession }
        if leftGraphProfiles.contains(profileID) { throw CancellationError() }
        throw NoOpenSession()
    }

    /// Stops this workspace's graph work for good, when its window closes:
    /// its passes, statistics refresh and embedding drains stop, its catalog,
    /// read-only and plan connections close, and the full graph it cached is
    /// dropped whatever the graph views reported. The session itself is left
    /// open; without a tab in a window of its own, its open transaction is
    /// ended by closing its connection, what the tracker recorded of the
    /// connection is forgotten, and a session with an SSH tunnel or of another
    /// database than the connection's own is closed (`closeTunnel()`). No
    /// statement can reach a read-only connection by that, since once closed
    /// the pool opens none again, for any session, so a turn still running
    /// gets the card. Nothing else stops them, because the view model is not
    /// released with its window (see `WindowCloseObserver`).
    ///
    /// The tools and screens of the window close with it, so each ends what
    /// it runs as when its tab is closed. A tab in a window of its own can
    /// open more of them, which brings the window back, so they end each time
    /// it closes, and with them what was run in its other tabs since.
    public func closeWorkspace() {
        guard !isClosed else {
            isShownAgain = false
            if isWithoutWindow { return endWithLastWindow() }
            cancelRunningWork(on: session, in: tabsOfFirstClosing.filter { stopsWithWindow($0) })
            return closeScreensOfWindow()
        }
        let ending = tabsEnding(with: .closingWindow)
        let showedSSHQuestions = sshPlace == nil
        isClosed = true
        // Nobody is left to see how a sign-in goes on. One that was started
        // from a tab in a window of its own stays with that window.
        if showedSSHQuestions {
            cancelSSHQuestion()
            connectionQuestion = nil
        }
        if detachedTabIDs.isEmpty { cancelConnecting() }
        saveEditorTexts()
        // The app quits with its last window, which would end the work in the
        // middle. While a tab in a window of its own still uses the
        // connection, only what runs in the tabs of this one stops.
        let isLast = detachedTabIDs.isEmpty
        cancelRunningWork(on: session, in: isLast ? nil : ending.filter { stopsWithWindow($0) })
        // A tab in a window of its own still reads what is stored of
        // `graphPlace`.
        graphSession = nil
        statisticsRefresh?.cancel()
        statisticsRefresh = nil
        dropLoadedGraphs()
        graphViewers = 0
        embeddingDrains.cancelAll(ownedBy: workspaceID)
        storeMemory?.stop()
        // A tab in a window of its own goes on with the session, so quitting
        // still has to ask about it.
        let end = isLast ? endOfSession() : nil
        if isLast { Self.openWorkspaces.remove(self) }
        let coordinator = harvestCoordinator
        let connections = metadataConnections
        let monitor = monitorConnections
        let accounts = accountConnections
        let operations = closeOperationMonitor()
        let diagrams = closeDiagramsOfWindow()
        let details = closeObjectsOfWindow()
        // Insights has no window of its own.
        relationshipRows.close()
        let routines = closeRoutines()
        closeScreensOfWindow()
        let readOnly = readOnlyConnections
        let plans = planRouter
        let hold = beforeClosingConnections
        startTeardown {
            await coordinator?.cancelAll()
            await hold?()
            await connections.closeAll()
            await monitor.closeAll()
            await accounts.closeAll()
            await operations?.value
            await diagrams?.closeAll()
            await details?.closeAll()
            await routines.value
            await readOnly.closeAll()
            await plans.closeAll()
            await end?()
        }
    }

    /// Ends what runs and the session with the last window, be it that of a tab
    /// or the main window that came back.
    private func endWithLastWindow() {
        cancelSSHQuestion()
        cancelConnecting()
        Self.openWorkspaces.remove(self)
        cancelRunningWork(on: session)
        // The page of an object can have opened them since the main window
        // closed.
        closeScreensOfWindow()
        startTeardown(endOfSession())
    }

    /// Shows the main window, also after it closed.
    func bringWindowToFront() {
        guard let window else { return }
        if isClosed, !isShownAgain { dropPlacesOfGoneTabs() }
        isShownAgain = isClosed
        window.makeKeyAndOrderFront(nil)
    }

    /// Closes the tools and screens that have no window of their own. The panes
    /// stay as they are: another tab would come to the front in them, and read.
    private func closeScreensOfWindow() {
        for tab in screensOfWindow { disposeTab(tab.id) }
    }

    /// Takes the tabs that ended while the main window was closed, or went to
    /// another window, out of its panes.
    private func dropPlacesOfGoneTabs() {
        let open = Set(tabs.map(\.id))
        for gi in groups.indices {
            for id in groups[gi].tabIDs where !open.contains(id) { removeTab(id, fromGroupAt: gi) }
        }
        pruneEmptyGroups()
    }

    /// Whether what runs in `tab` stops with the window while a tab in a window
    /// of its own goes on with the connection.
    private func stopsWithWindow(_ tab: WorkspaceTab) -> Bool {
        if unsavedItems(of: tab, before: .closingWindow).contains(where: \.isRunning) { return true }
        return switch tab {
        case .table, .editor: !mayLoseTransactionWithRead(of: tab)
        case .collection, .dynamoDBQuery, .mongoShell, .qdrantQuery, .elasticsearchQuery: true
        // Closed apart from this.
        case .diagram, .object, .tool, .screen: false
        case .alterTable, .mermaidDiagram, .chart: false
        }
    }

    /// Ends the open transaction, whose locks would otherwise stay until the
    /// app quits, and forgets what the tracker recorded of the connection.
    /// Without one a session that has no tunnel is left alone, but for the
    /// readings of its tables. The caller has cancelled what else runs; the
    /// backups, restores and imports get the time to undo or remove what they
    /// leave half done.
    private func endOfSession() -> @Sendable () async -> Void {
        closeTunnel()
        productionCheck.forget()
        productionRoutines.forget()
        usersModel.review.forget()
        routinesModel.forgetHits()
        guard let session else { return { [runningWork] in await runningWork.stopAndWait() } }
        // What it refreshes is off the screen, over closed connections.
        transaction.onRollback = nil
        let end: @Sendable () async -> Void = { [weak self, connectionManager] in
            await self?.stopWork(on: session)
            await connectionManager.close(session.id)
        }
        // By a BEGIN that was on its way, or a run that is approved later.
        transaction.onOpen = { Task { await end() } }
        let wasOpen = transaction.isActive
        // Neither what still waits nor what is approved later may start.
        if wasOpen { session.gate.refuseWork() }
        // Now, since the app can quit before the other connections are closed.
        let readings = Task { await BoundedReader.endAll(of: session) }
        return { [transaction, runningWork] in
            await readings.value
            await runningWork.stopAndWait()
            // Closed without a ROLLBACK, which the server does then: a save
            // or an import in the transaction refuses it, and a statement of
            // a script that comes after it would be saved on its own. The
            // transaction can also have been opened since the window closed.
            let isOpen = await transaction.isActive
            if wasOpen || isOpen { await end() }
            // Forgotten while an import runs, its own transaction would count
            // as the user's.
            if session.gate.running == nil { SessionStateTracker.shared.forget(sessionID: session.id) }
        }
    }

    /// Closes the session whose windows are gone if it has an SSH tunnel:
    /// after each drop that would sign in again, and connect to the database,
    /// where nobody can see or stop it. A session of another database than
    /// the connection's own is closed too. One such window for each database
    /// would otherwise leave as many connections on the server until the app
    /// quits. What is being saved from a grid or a designer, a write that was
    /// sent and a command-line client finish first; an import is stopped and
    /// undone first. Quitting waits for none of them.
    private func closeTunnel() {
        guard tunnelWatch != nil || databaseWorkspaceTarget != nil else { return }
        forgetTunnel()
        let work = runningWork
        if let session {
            Task { [connectionManager] in
                await work.waitUntilEnded()
                await connectionManager.closeWhenIdle(session.id)
                SessionStateTracker.shared.forget(sessionID: session.id)
            }
        } else if let old = dataSourceSession {
            Task {
                await work.waitUntilEnded()
                await old.closeWhenIdle()
            }
        } else if let old = keyValueSession {
            Task {
                await work.waitUntilEnded()
                await old.closeWhenIdle()
            }
        }
    }

    private func stopWork(on session: Session) {
        cancelRunningWork(on: session)
        // Neither what still waits nor what is approved later may start.
        session.gate.refuseWork()
    }

    /// Stops all that runs for this workspace, or only what runs in `ending`.
    /// The cancels are on their way to the server when this returns, and the
    /// close of a connection waits for them.
    private func cancelRunningWork(on session: Session?, in ending: [WorkspaceTab]? = nil) {
        if ending == nil {
            runningWork.stop()
            // A reader that leaves is noticed a moment later. A scope, such as
            // an import, ends by its own rollback, which must not be stopped.
            if let session, session.gate.running == nil { session.connection.cancelCurrentQuery() }
        }
        for tab in ending ?? tabs {
            switch tab {
            case .table(let state): state.buffer.cancel()
            case .editor(let document): document.cancel()
            case .collection(let state): state.cancel()
            case .mongoShell(let state): state.cancel()
            case .qdrantQuery(let state): state.cancel()
            case .elasticsearchQuery(let state): state.cancel()
            case .dynamoDBQuery(let state): state.close()
            case .diagram(let state): closeDiagram(state)
            case .object(let state): state.close()
            case .tool(.importCSV): csvImport?.stop()
            case .tool(.insights): relationshipRows.close()
            // A chart draws from rows it holds, without the connection.
            case .tool, .screen, .alterTable, .mermaidDiagram, .chart: break
            }
        }
    }

    /// The teardowns of closed workspaces still closing their catalog
    /// connections. A closed workspace leaves `openWorkspaces`, and closing
    /// the last window terminates the app, so the quit path awaits these too.
    private static var closingWorkspaces: [UUID: Task<Void, Never>] = [:]

    /// Runs `body` after an earlier teardown of this workspace, whose window
    /// and last tab in a window of its own close one after the other.
    private func startTeardown(_ body: @escaping @Sendable () async -> Void) {
        let id = UUID()
        let teardown = Task.detached { [earlier = closingGraphWork] in
            await earlier?.value
            await body()
            await Self.teardownFinished(id)
        }
        closingGraphWork = teardown
        Self.closingWorkspaces[id] = teardown
    }

    private static func teardownFinished(_ id: UUID) {
        closingWorkspaces[id] = nil
    }

    /// For app termination: stops the work of every workspace, closes the
    /// connections and runs `other` alongside. Returns after three seconds at
    /// the latest and leaves what is not done by then, since a close can wait
    /// for a server that does not answer, or for a statement that cannot be
    /// stopped.
    public static func shutDown(alongside other: @escaping @Sendable () async -> Void) async {
        await shutDown(openWorkspaces.allObjects, in: .shared, within: .seconds(3), alongside: other)
    }

    static func shutDown(
        _ workspaces: [WorkspaceViewModel], in manager: ConnectionManager, within limit: Duration,
        alongside other: @escaping @Sendable () async -> Void = {}
    ) async {
        _ = await boundedAnswer(within: limit) {
            async let sessions: Void = Self.stopWorkAndCloseSessions(of: workspaces, in: manager)
            async let catalogs: Void = Self.closeMetadataConnections(of: workspaces)
            async let readOnly: Void = Self.closeReadOnlyConnections(of: workspaces)
            async let others: Void = other()
            _ = await (sessions, catalogs, readOnly, others)
        }
    }

    /// Stops the harvest passes and embedding drains of `workspaces` and
    /// closes their catalog connections, once the teardowns of closed ones,
    /// which close theirs, are done.
    static func closeMetadataConnections(of workspaces: [WorkspaceViewModel]) async {
        // First, since the time is limited and a close below can take all of it.
        for workspace in workspaces { workspace.cancelRoutineReadings() }
        for teardown in Array(closingWorkspaces.values) { await teardown.value }
        for workspace in workspaces {
            workspace.statisticsRefresh?.cancel()
            workspace.embeddingDrains.cancelAll()
            await workspace.harvestCoordinator?.cancelAll()
            await workspace.metadataConnections.closeAll()
            await workspace.monitorConnections.closeAll()
            await workspace.accountConnections.closeAll()
            await workspace.closeOperationMonitor()?.value
            await workspace.diagramConnections.closeAll()
            await workspace.objectConnections.closeAll()
            await workspace.closeRoutines().value
        }
    }

    /// The backups, restores and imports get the time to undo or remove what
    /// they leave half done, two seconds for all of them together. A closed
    /// workspace has stopped its own.
    static func stopWorkAndCloseSessions(of workspaces: [WorkspaceViewModel], in manager: ConnectionManager) async {
        for workspace in workspaces { workspace.cancelRunningWork(on: workspace.session) }
        // Not after the wait below. `closeAll()` waits for their statements.
        for session in workspaces.compactMap(\.session) { Task { await BoundedReader.endAll(of: session) } }
        let end = ContinuousClock.now + .seconds(2)
        for workspace in workspaces {
            await workspace.runningWork.stopAndWait(atMost: ContinuousClock.now.duration(to: end))
        }
        await manager.closeAll()
    }

    /// The read-only and plan connections. A closed workspace closes its own
    /// in its teardown, which `closeMetadataConnections(of:)` waits for.
    private static func closeReadOnlyConnections(of workspaces: [WorkspaceViewModel]) async {
        for workspace in workspaces {
            await workspace.readOnlyConnections.closeAll()
            await workspace.planRouter.closeAll()
        }
    }

    /// Where a statement the assistant runs without a card goes for
    /// `session`. The transaction controller is read on every call: it is
    /// replaced on every connect and disconnect.
    func readOnlyRoute(for session: Session) async -> ReadOnlyRoute {
        let router = ReadOnlyRouter(connections: readOnlyConnections) { [weak self] in
            self?.transaction.isActive ?? false
        }
        return await router.route(for: session)
    }

    /// Single wiring point for the core → store sinks. The write prompter is
    /// deliberately not installed here: it is a process-wide modal alert,
    /// and tests construct view models while other tests have their own
    /// prompter installed. The app installs it once at launch
    /// (`BerryDBAppComposition.installWritePrompter`).
    private func wireSinks() {
        guard let store else { return }
        QueryService.historySink = StoreHistorySink(store: store)
        snapshotSink = StoreSnapshotSink(store: store)
        runningWork.untilEnd = { [weak self] item in self?.historyGap(of: item) }
    }

    /// The statements of a script that runs from a file are not in the
    /// history, so a change that is read later can be theirs. A command-line
    /// client outlives the app, so the gap is left open as the work starts,
    /// and what this returns closes it.
    private func historyGap(of item: UnsavedWork.Item) -> (@MainActor () async -> Void)? {
        switch item {
        case .runningBackup, .runningWork, .runningReading: return nil
        default: break
        }
        guard let store, let profileID = activeProfileID else { return nil }
        let start = Task { await Self.noteHistoryGap(of: profileID, in: store, goesOn: true) }
        return {
            await start.value
            await Self.noteHistoryGap(of: profileID, in: store)
        }
    }

    /// Off the main actor: the store can be busy with what a pass writes.
    private static func noteHistoryGap(of profileID: UUID, in store: BerryStore, goesOn: Bool = false) async {
        await Task.detached { () -> Void in try? store.noteHistoryGap(profileID: profileID, goesOn: goesOn) }.value
    }

    /// Bounded recent-actions log for the AI `get_ui_state` tool
 /// Deliberately narrow — only tab
    /// opened/closed/pane-split, not every tab/pane mutation (see
 /// See the rejected alternative for why an unbounded
    /// version of this would be a mistake).
    /// The log is one for the connection, so what was done in the window of
    /// another database says so.
    func logWorkspaceAction(_ kind: String, description: String) {
        let place = otherDatabase.map { " in the database \"\($0)\"" } ?? ""
        logWorkspaceAction(kind, description: description + place, profileID: activeProfileID)
    }

    /// For an action that can outlast the connection it began on.
    private func logWorkspaceAction(_ kind: String, description: String, profileID: UUID?) {
        guard let store else { return }
        try? store.recordWorkspaceAction(WorkspaceActionRecord(
            profileID: profileID, kind: kind, description: description
        ))
    }

    public var connectionTitle: String {
        if let session {
            return "\(session.displayName) — \(otherDatabase ?? session.driverDisplayName)"
        }
        if let dataSourceSession {
            return "\(dataSourceSession.displayName) — \(otherDatabase ?? dataSourceSession.driverDisplayName)"
        }
        if let keyValueSession { return "\(keyValueSession.displayName) — \(keyValueSession.driverDisplayName)" }
        return "BerryDB"
    }

    var openSession: (any ProtectedSession)? {
        let sessions: [(any ProtectedSession)?] = [session, dataSourceSession, keyValueSession]
        return sessions.lazy.compactMap { $0 }.first
    }

    var openProfile: ConnectionProfile? { profiles.first { $0.id == activeProfileID } }

    /// The protection of the open connection, nil without one. The sessions
    /// hold it outside of what a view observes, so what the saved connection
    /// adds to it is read from `profiles`.
    var openProtection: ConnectionProtection? {
        let open = openSession?.protection
        guard let saved = openProfile?.protection else { return open }
        return open?.tightened(by: saved)
    }

    /// Set to have the window open the editor of its connection.
    var protectionToEdit: ConnectionProfile?

    /// Set to have the window list what can be confirmed, this one first.
    var protectionToConfirm: ConnectionProfile?

    /// What opens the editor of the saved connection behind the open session
    /// `id`, in whichever window that is. Nil for a session without one.
    static func protectionEditor(ofSession id: UUID) -> (@MainActor () -> Void)? {
        for workspace in openWorkspaces.allObjects {
            let open = [workspace.session?.id, workspace.dataSourceSession?.id, workspace.keyValueSession?.id]
            guard open.contains(id), let profile = workspace.profiles.first(where: { $0.id == workspace.activeProfileID }) else { continue }
            return {
                workspace.chosenSSHPlace = nil
                workspace.protectionToEdit = profile
            }
        }
        return nil
    }

    public var isProductionSession: Bool { openProtection?.isProduction ?? false }

    public var isReadOnlySession: Bool { openProtection?.isReadOnly ?? false }

    /// The mode was turned on after this window connected, and the engine has
    /// one of its own, which it is given only when a connection opens. One
    /// lost with its SSH tunnel comes back in the mode by itself.
    var readOnlyAwaitsReconnect: Bool {
        if let tunnelWatch, tunnelWatch.state != .connected { return false }
        guard let session, session.config.driver.enforcesReadOnlyMode, !session.isConnectedReadOnly else { return false }
        return openProfile?.isReadOnly == true
    }

    /// Connects again as the connection is saved now. Work that this would
    /// drop is asked about first.
    func reconnect(from place: String? = nil) {
        guard let profile = openProfile else { return }
        confirmingConnect(.reconnecting, from: place) { [self] in await connectAgain(profile, alreadyBegun: true) }
    }

    /// What a window's title says about its connection.
    var protectionSubtitle: String {
        [openProtection?.label?.title, isReadOnlySession ? L("Read-only") : nil].compactMap { $0 }.joined(separator: " · ")
    }

    /// The tab object for a given id.
    public func tab(for id: String) -> WorkspaceTab? {
        tabs.first { $0.id == id }
    }

    /// The group (pane) with a given id.
    public func group(for id: String) -> EditorGroup? {
        groups.first { $0.id == id }
    }

    private var focusedGroup: EditorGroup? {
        groups.first { $0.id == focusedGroupID } ?? groups.first
    }

    /// (row, column) of a group in the layout grid.
    private func position(of groupID: String) -> (row: Int, col: Int)? {
        for (r, row) in layoutRows.enumerated() {
            if let c = row.groupIDs.firstIndex(of: groupID) { return (r, c) }
        }
        return nil
    }

    /// The active tab of the focused group. The setter is the single entry point
    /// every "open/focus a tab" call site already uses: it makes `id` active in
    /// whichever group holds it, or files a freshly-appended tab into the focused
    /// group (creating one when none exists yet).
    public var activeTabID: String? {
        get { focusedGroup?.activeTabID }
        set { setActiveTab(newValue) }
    }

    public var activeTab: WorkspaceTab? {
        tabs.first { $0.id == activeTabID } ?? tabs.first
    }

    private func setActiveTab(_ id: String?) {
        guard let id, !showsInWindowOfItsOwn(id) else { return }
        if let gi = groups.firstIndex(where: { $0.tabIDs.contains(id) }) {
            focusedGroupID = groups[gi].id
            groups[gi].activeTabID = id
            return
        }
        // A just-appended tab that isn't in any group yet → focused group.
        ensureFocusedGroup()
        guard let gi = groups.firstIndex(where: { $0.id == focusedGroupID }) else { return }
        groups[gi].tabIDs.append(id)
        groups[gi].activeTabID = id
    }

    /// Make `id` active inside a specific group, and focus that group. Used when
    /// the same tab is open in more than one group (VS Code duplicate split).
    public func focusTab(_ id: String, inGroup groupID: String) {
        guard let gi = groups.firstIndex(where: { $0.id == groupID }) else { return }
        focusedGroupID = groupID
        groups[gi].activeTabID = id
    }

    private func ensureFocusedGroup() {
        if groups.isEmpty {
            let group = EditorGroup(id: UUID().uuidString, tabIDs: [], activeTabID: nil)
            groups = [group]
            layoutRows = [EditorLayoutRow(id: UUID().uuidString, groupIDs: [group.id])]
            focusedGroupID = group.id
        } else if !groups.contains(where: { $0.id == focusedGroupID }) {
            focusedGroupID = groups[0].id
        }
    }

    /// Open the group's active tab in a new pane to the RIGHT (VS Code ⌘\).
    public func splitRight(_ groupID: String) {
        guard let group = makeSplitGroup(from: groupID),
              let pos = position(of: groupID) else { return }
        groups.append(group)
        layoutRows[pos.row].groupIDs.insert(group.id, at: pos.col + 1)
        focusedGroupID = group.id
        logWorkspaceAction("pane_split", description: "Split pane created (pane \(paneNumber(of: group.id) ?? 0))")
    }

    /// Open the group's active tab in a new pane BELOW (a new grid row).
    public func splitDown(_ groupID: String) {
        guard let group = makeSplitGroup(from: groupID),
              let pos = position(of: groupID) else { return }
        groups.append(group)
        layoutRows.insert(
            EditorLayoutRow(id: UUID().uuidString, groupIDs: [group.id]),
            at: pos.row + 1
        )
        focusedGroupID = group.id
        logWorkspaceAction("pane_split", description: "Split pane created (pane \(paneNumber(of: group.id) ?? 0))")
    }

    private func makeSplitGroup(from groupID: String) -> EditorGroup? {
        guard let sourceGroup = groups.first(where: { $0.id == groupID }) else { return nil }
        // A split opens a fresh, independent tab in the new pane — not a
        // second view of the same document, which would edit in lock-step
 // Drag a tab across panes to move an existing one.
        //
        // The new tab matches the pane's OWN active tab's type (Mongo shell
        // stays Mongo shell, Qdrant stays Qdrant) instead of always being a
        // SQL editor: a hardcoded SQL tab in a Mongo/Qdrant pane had no
        // session to run against and offered SQL-dialect autocomplete in a
        // script language it doesn't apply to. Any other tab type (table,
        // tool, …) falls back to a SQL editor, same as the original
        // unconditional behavior.
        let sourceTab = sourceGroup.activeTabID.flatMap { id in tabs.first { $0.id == id } }
        let tab: WorkspaceTab
        switch sourceTab {
        case .mongoShell:
            let state = MongoShellTabState(title: L("Untitled"), text: "")
            state.pendingFocus = true
            tab = .mongoShell(state)
        case .qdrantQuery:
            let state = QdrantQueryTabState(title: L("Untitled"), rawJSON: "", collection: "")
            state.pendingFocus = true
            tab = .qdrantQuery(state)
        case .elasticsearchQuery:
            let state = ElasticsearchQueryTabState(title: L("Untitled"), rawJSON: "", index: "")
            state.pendingFocus = true
            tab = .elasticsearchQuery(state)
        case .dynamoDBQuery(let source):
            tab = .dynamoDBQuery(DynamoDBQueryTabState(table: source.form.table))
        default:
            editorCounter += 1
            let document = EditorDocument(title: L("Untitled"), text: "")
 document.pendingFocus = true // caret lands in the new pane
            tab = .editor(document)
        }
        tabs.append(tab)
        if case .editor(let document) = tab { persistEditor(document) }
        return EditorGroup(id: UUID().uuidString, tabIDs: [tab.id], activeTabID: tab.id)
    }

    /// Where a tab is dropped over a pane, VS Code style: the center moves it
    /// into the pane; an edge splits a new pane off that side.
    public enum DropZone: Sendable, Equatable {
        case center, left, right, top, bottom
    }

    /// Handle a "groupID::tabID" drop payload onto `targetGroupID` in `zone`.
    public func dropTab(_ payload: String, onto targetGroupID: String, zone: DropZone) {
        let parts = payload.components(separatedBy: "::")
        guard parts.count >= 2 else { return }
        let sourceGroupID = parts[0]
        let tabID = parts.dropFirst().joined(separator: "::")
        // The tab must be a real, open tab and the target must exist.
        guard tabs.contains(where: { $0.id == tabID }),
              let pos = position(of: targetGroupID) else { return }

        if zone == .center {
            // Move into the target pane. If the source pane had only this tab, it
 // empties and closes — standard split behavior.
            moveTab(tabID, from: sourceGroupID, to: targetGroupID)
            return
        }

        // Edge split: a brand-new pane that already holds the dragged tab, so a
 // split can never show an empty artboard. Remove the tab
        // from its old pane and drop the empties.
        let newGroup = EditorGroup(id: UUID().uuidString, tabIDs: [tabID], activeTabID: tabID)
        if let si = groups.firstIndex(where: { $0.id == sourceGroupID }) {
            removeTab(tabID, fromGroupAt: si)
        }
        groups.append(newGroup)
        switch zone {
        case .left:   layoutRows[pos.row].groupIDs.insert(newGroup.id, at: pos.col)
        case .right:  layoutRows[pos.row].groupIDs.insert(newGroup.id, at: pos.col + 1)
        case .top:    layoutRows.insert(EditorLayoutRow(id: UUID().uuidString, groupIDs: [newGroup.id]), at: pos.row)
        case .bottom: layoutRows.insert(EditorLayoutRow(id: UUID().uuidString, groupIDs: [newGroup.id]), at: pos.row + 1)
        case .center: break
        }
        focusedGroupID = newGroup.id
        pruneEmptyGroups()
    }

    /// Move a tab from one pane to another (drag-drop). No-op onto the same
    /// pane. An emptied source pane is removed afterward.
    public func moveTab(_ tabID: String, from sourceGroupID: String, to targetGroupID: String) {
        guard sourceGroupID != targetGroupID,
              let si = groups.firstIndex(where: { $0.id == sourceGroupID }),
              let ti = groups.firstIndex(where: { $0.id == targetGroupID }) else { return }
        removeTab(tabID, fromGroupAt: si)
        if !groups[ti].tabIDs.contains(tabID) {
            groups[ti].tabIDs.append(tabID)
        }
        groups[ti].activeTabID = tabID
        focusedGroupID = targetGroupID
        pruneEmptyGroups()
    }

 // MARK: - Profile CRUD

    /// Saves what the connection editor holds. Taking the check of the owner
    /// away needs that check itself. False when macOS did not confirm, and
    /// nothing is saved then.
    ///
    /// The server counts only where a test in the editor found it, unlike in
    /// `opened`, the connection the editor started from: another window can
    /// have learned more since.
    func saveEdited(profile: ConnectionProfile, secrets: ConnectionSecrets, opened: ConnectionProfile? = nil) async -> Bool {
        var mayTurnOff = false, profile = profile
        let saved = savedProfile(id: profile.id)
        // Another window can have turned the texts on since the form opened.
        // They would be deleted, and nobody turned them off here.
        if opened?.keepsRoutineTexts == false, saved?.keepsRoutineTexts == true { profile.keepsRoutineTexts = true }
        if let saved, saved.asksForOwner, !profile.asksForOwner {
            // On a Mac account without a password the check cannot succeed. It
            // is on there only because the strictest protection stands in.
            let isStandIn = (try? store?.connectionProfile(id: profile.id))?.asksForOwner == false
            if !isStandIn || OwnerAuthentication.isPossible {
                // By the name the connection had, which is the one it is known by.
                let question = OwnerQuestion(connectionName: saved.name, action: .turnOff)
                guard await OwnerAuthentication.confirms(question) else { return false }
            }
            mayTurnOff = true
        }
        guard save(profile: profile, secrets: secrets, mayTurnOffOwnerCheck: mayTurnOff) else { return false }
        if profile.recognition != opened?.recognition, let saved = savedProfile(id: profile.id) {
            await remember(profile.recognition?.known, for: saved, isAnswer: true)
        }
        return true
    }

    /// As it is stored now, since another window can have saved it.
    func savedProfile(id: UUID) -> ConnectionProfile? {
        let known = profiles.first { $0.id == id }
        guard let store else { return known }
        do {
            return try store.sealedConnection(id: id, key: try seals.key(for: store))?.profile
        } catch {
            return known
        }
    }

    public func save(profile: ConnectionProfile, secrets: ConnectionSecrets) {
        save(profile: profile, secrets: secrets, mayTurnOffOwnerCheck: false)
    }

    /// False when nothing was saved because the connection has to be
    /// confirmed first.
    @discardableResult
    private func save(profile edited: ConnectionProfile, secrets: ConnectionSecrets, mayTurnOffOwnerCheck: Bool) -> Bool {
        if let reason = refusal(toSave: edited, secrets) {
            storeError = reason
            return false
        }
        var profile = edited
        do {
            let key = try sealKey()
            let before = try store?.sealedConnection(id: profile.id, key: key)
            if let before { profile.settleServer(replacing: before) }
            if !mayTurnOffOwnerCheck, before?.profile.asksForOwner == true { profile.asksForOwner = true }
            // The address before is then not one that a password was saved
            // for, so it does not tell which passwords to remove.
            let wasChanged = before?.isAddressSealed == false
            // The strictest protection stands in for one that is not
            // confirmed. The stored one stays unless the person set another.
            let standIn = before.flatMap { $0.isProtectionSealed ? nil : $0.stored.withStrictProtection }
            let keepsProtection = standIn.map { edited.hasProtection(of: $0) } ?? false
            if keepsProtection, let before { profile = profile.withProtection(of: before.stored) }
            // The store deletes the texts of the routines with the setting,
            // so that comes last: a save that is taken back keeps them.
            let endsTexts = before?.stored.keepsRoutineTexts == true && !profile.keepsRoutineTexts
            var first = profile
            if endsTexts { first.keepsRoutineTexts = true }
            try store?.save(first, sealingProtection: !keepsProtection, key: key)
            afterCopyingSecrets(of: profile.id) { [self] in
                var typed = secrets
                var leftOver: [KeychainService.SecretKind]?
                if wasChanged, let before {
                    // What is stored goes with the address that was sealed.
                    let isSameServer = before.wasSealed(at: profile)
                    typed = completed(secrets, for: profile, isSameServer: isSameServer)
                    leftOver = isSameServer ? [] : typed.missingPasswords
                }
                let known = wasChanged ? nil : before?.stored
                let isStored = storeSecrets(typed, of: profile, replacing: known, removing: leftOver)
                if !isStored { takeBack(before) } else if endsTexts { stopKeepingTexts(of: profile.id, key: key) }
            }
            reloadProfilesEverywhere()
        } catch {
            storeError = error.localizedDescription
        }
        return true
    }

    /// Nil when connections are not sealed.
    private func sealKey() throws -> SymmetricKey? { try store.flatMap { try seals.key(for: $0) } }

    /// A window that has the connection open has to hear of a stricter
    /// setting, and no window may write its older copy of the profile back
    /// when it reorders its list.
    func reloadProfilesEverywhere() {
        reloadProfiles()
        for workspace in Self.openWorkspaces.allObjects where workspace !== self { workspace.reloadProfiles() }
    }

    private func stopKeepingTexts(of id: UUID, key: SymmetricKey?) {
        do {
            try store?.updateConnection(id: id, key: key) { $0.keepsRoutineTexts = false }
            reloadProfilesEverywhere()
        } catch {
            storeError = error.localizedDescription
        }
    }

    /// Stores `before` again as it was, unless the connection was deleted
    /// meanwhile.
    private func takeBack(_ before: SealedConnection?) {
        guard let before else { return }
        do {
            try store?.restore(before)
            reloadProfilesEverywhere()
        } catch {
            storeError = error.localizedDescription
        }
    }

    /// The one place that writes a connection's secrets: those that were
    /// typed. An empty one keeps what is stored, except where `profile` no
    /// longer uses it, or where it is a password for another server or user
    /// than in `before`. False, with nothing stored, when such a password
    /// could not be removed: the connection would send it to the new server.
    /// `leftOver` is given for a connection that had to be confirmed: what is
    /// stored for its earlier server and was not typed. False also, with it,
    /// when one could not be stored, since the earlier one would then be sent
    /// in its place.
    private func storeSecrets(
        _ secrets: ConnectionSecrets, of profile: ConnectionProfile, replacing before: ConnectionProfile?,
        removing leftOver: [KeychainService.SecretKind]?
    ) -> Bool {
        var allStored = true
        var secrets = secrets
        var unused: [KeychainService.SecretKind] = []
        var misplaced: [KeychainService.SecretKind] = leftOver ?? []
        let endsTunnel = before?.sshEnabled == true && !profile.sshEnabled
        if profile.sshAsksForSecrets || endsTunnel {
            (secrets.sshPassword, secrets.sshPassphrase, secrets.sshJumpHosts) = (nil, nil, nil)
            unused = [.ssh, .sshPassphrase, .sshJumpHosts]
        } else if let before, profile.sshEnabled {
            // The SSH config file can lead to another server under the same
            // name. A connection that asked each time stores nothing, so what
            // is still there is left over, and its server is not known.
            let isLeftOver = before.sshAsksForSecrets
            let isForSameServer = profile.hasSSHHost(of: before) && profile.sshPasswordServer == before.sshPasswordServer
            if isLeftOver || !isForSameServer { misplaced.append(.ssh) }
            // All jump hosts are in one item, which is then written anew.
            if isLeftOver || profile.hasMovedJumpHost(since: before) { misplaced.append(.sshJumpHosts) }
        }
        let notChanged = L("The connection was not changed: an SSH password saved for another server could not be removed from the Keychain. BerryDB may ask for its SSH passwords again.")
        guard secretRemover(misplaced, profile.id) else {
            storeError = notChanged
            return false
        }
        let allRemoved = secretRemover(unused, profile.id)
        if let dbPassword = secrets.dbPassword {
            allStored = KeychainService.savePassword(dbPassword, kind: .database, profileID: profile.id) && allStored
        }
        if let sshPassword = secrets.sshPassword {
            allStored = KeychainService.savePassword(sshPassword, kind: .ssh, profileID: profile.id) && allStored
        }
        if let passphrase = secrets.sshPassphrase {
            allStored = KeychainService.savePassword(passphrase, kind: .sshPassphrase, profileID: profile.id) && allStored
        }
        if let apiKey = secrets.elasticsearchAPIKey {
            allStored = KeychainService.savePassword(apiKey, kind: .elasticsearchAPIKey, profileID: profile.id) && allStored
        }
        if let jumpHosts = secrets.sshJumpHosts {
            allStored = KeychainService.savePassword(jumpHosts, kind: .sshJumpHosts, profileID: profile.id) && allStored
        }
        let notConfirmed = L("The connection was not changed: its password could not be stored in the Keychain.")
        if leftOver != nil, !allStored {
            storeError = notConfirmed
            return false
        }
        let keychainMessage = L("The connection was saved, but its password could not be stored in the Keychain.")
        let notRemoved = L("The connection was saved, but an SSH password saved earlier could not be removed from the Keychain.")
        if !allStored {
            storeError = keychainMessage
        } else if !allRemoved {
            storeError = notRemoved
        } else if let shown = storeError, [keychainMessage, notRemoved, notChanged, notConfirmed].contains(shown) {
            // A later successful save retires the earlier Keychain warning.
            storeError = nil
        }
        return true
    }

    /// Runs `body` now, or after `duplicate` has copied the secrets of the
    /// profile `id`: the copies would replace or bring back what it changes.
    private func afterCopyingSecrets(of id: UUID, _ body: @escaping @MainActor () -> Void) {
        guard let clone = pendingSecretClones[id] else { return body() }
        waitForSecrets(of: id, Task {
            await clone.value
            body()
        })
    }

    /// Lets `storedSecrets(of:)` wait for `writing`.
    private func waitForSecrets(of id: UUID, _ writing: Task<Void, Never>) {
        pendingSecretClones[id] = writing
        Task { [weak self] in
            await writing.value
            if self?.pendingSecretClones[id] == writing { self?.pendingSecretClones[id] = nil }
        }
    }

    /// Deletes the connection with everything kept for it, in every window at
    /// once. The windows end first: one that is still open would write rows
    /// for it again.
    public func delete(profile: ConnectionProfile) {
        let workspaces = Self.openWorkspaces.allObjects
        for workspace in workspaces {
            // Also while the attempt does not wait for anything yet.
            if workspace.isOpening(profile) {
                workspace.wasStopped = true
                workspace.cancelConnecting()
            }
            if workspace.activeProfileID == profile.id { workspace.disconnect() }
        }
        do {
            try store?.deleteProfile(id: profile.id)
 // Never leave orphaned secrets behind.
            afterCopyingSecrets(of: profile.id) { self.eraseSecrets(of: profile.id) }
            Self.forgetSettings(of: profile.id)
            for workspace in workspaces {
                if workspace.windowTarget?.profileID == profile.id { workspace.windowTarget = nil }
                workspace.dropSSHQuestions(for: profile.id)
                workspace.forgetPlannedSchemas(of: profile.id)
            }
            reloadProfilesEverywhere()
        } catch {
            storeError = L("The connection “\(profile.name)” was kept and closed in every window, because it could not be deleted: \(error.localizedDescription)")
        }
    }

    private func eraseSecrets(of id: UUID) {
        _ = secretRemover(KeychainService.SecretKind.allCases, id)
    }

    /// Removes the settings kept outside the store under the ID of a
    /// connection, such as the accepted version of the consent and the folders
    /// chosen for its backups. The backups stay in those folders.
    static func forgetSettings(of id: UUID, in defaults: UserDefaults = .standard) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("berry.") && key.contains(id.uuidString) {
            defaults.removeObject(forKey: key)
        }
    }

 /// Clone a saved connection. Copies the config and its stored
    /// secrets so the duplicate connects without re-entering the password.
    public func duplicate(profile: ConnectionProfile) {
        var copy = profile
        do {
            let key = try sealKey()
            let original = try store?.sealedConnection(id: profile.id, key: key)
            copy = original?.stored ?? profile
            copy.id = UUID()
            copy.name = profile.name + " " + L("copy")
            copy.sortOrder = (profiles.map(\.sortOrder).max() ?? 0) + 1
            copy.createdAt = Date()
            let (address, protection) = (original?.isAddressSealed ?? true, original?.isProtectionSealed ?? true)
            try store?.save(copy, sealingAddress: address, sealingProtection: protection, key: key)
            reloadProfiles() // show the copy immediately — don't wait on Keychain
        } catch {
            storeError = error.localizedDescription
            return
        }
        // Clone the Keychain secrets off the main thread: the SecItem calls can be
        // slow or pop an access prompt, and doing them inline froze the UI. The
        // task is tracked so connecting to the copy WAITS for its secrets —
        // otherwise a quick Duplicate → Connect raced the clone and failed with
 // authMechanismRequiresPassword.
        let sourceID = profile.id
        let destID = copy.id
        let clone = Task.detached {
            for kind in KeychainService.SecretKind.allCases {
                if let secret = KeychainService.readPassword(kind: kind, profileID: sourceID) {
                    KeychainService.savePassword(secret, kind: kind, profileID: destID)
                }
            }
        }
        waitForSecrets(of: destID, clone)
    }

    /// The Keychain copies that `duplicate` is making, and what was saved
    /// meanwhile, awaited by `storedSecrets(of:)`.
    private(set) var pendingSecretClones: [UUID: Task<Void, Never>] = [:]

 /// Manually re-read the live schema — clears the per-session cache
    /// so newly created objects show up without reconnecting.
    /// `harvestReason` is `.ownDDL` after a statement of this workspace
    /// changed the schema, which ranks the graph refresh just below one the
    /// user asked for.
    public func refreshSchema(harvestReason: HarvestReason = .userAction) {
        Task { await refreshSchemaAndWait(harvestReason: harvestReason) }
    }

    /// Does what `refreshSchema(harvestReason:)` does, and returns once the
    /// pass over the stored schema is over, with the rules it reads last.
    /// `schemaStatus` then tells how the pass ended. Where the objects cannot
    /// be listed, no pass runs.
    public func refreshSchemaAndWait(harvestReason: HarvestReason = .userAction) async {
        await catalog?.invalidate()
        let pass = try? await listObjectsAndStartPass(harvestReason: harvestReason, routines: harvestReason == .ownDDL ? .changed : .asked)
        let profileID = schemaProfileID
        try? await refreshCollections()
        guard let pass else { return }
        _ = await pass.value
        if let profileID { await harvestCoordinator?.waitUntilIdle(profileID: profileID) }
    }

    public typealias ConnectionGroup = (name: String?, profiles: [ConnectionProfile])

    /// Saved connections grouped by `groupName`. Ungrouped profiles come
    /// first (nil group); within a group, order follows `sortOrder`.
    public var connectionGroups: [ConnectionGroup] {
        Dictionary(grouping: profiles) { $0.groupName }
            .map { (name: $0.key, profiles: $0.value.sorted { $0.sortOrder < $1.sortOrder }) }
            .sorted { ($0.name ?? "") < ($1.name ?? "") }
    }

 /// Reorder connections within a group (drag-to-reorder) and persist
    /// the new `sortOrder`.
    public func moveProfiles(group: String?, from source: IndexSet, to destination: Int) {
        var inGroup = profiles
            .filter { $0.groupName == group }
            .sorted { $0.sortOrder < $1.sortOrder }
        inGroup.move(fromOffsets: source, toOffset: destination)
        try? store?.setConnectionOrder(inGroup.map(\.id))
        reloadProfiles()
    }

    public func moveProfileUp(id: UUID) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        let group = profile.groupName
        let inGroup = profiles.filter { $0.groupName == group }.sorted { $0.sortOrder < $1.sortOrder }
        guard let index = inGroup.firstIndex(where: { $0.id == id }), index > 0 else { return }
        moveProfiles(group: group, from: IndexSet(integer: index), to: index - 1)
    }

    public func moveProfileDown(id: UUID) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        let group = profile.groupName
        let inGroup = profiles.filter { $0.groupName == group }.sorted { $0.sortOrder < $1.sortOrder }
        guard let index = inGroup.firstIndex(where: { $0.id == id }), index < inGroup.count - 1 else { return }
        moveProfiles(group: group, from: IndexSet(integer: index), to: index + 2)
    }

    func reloadProfiles() {
        let keptTexts = openProfile?.keepsRoutineTexts
        if let store, let saved = try? store.sealedConnections(key: seals.keyAtHand) {
            profiles = saved.map(\.profile)
            changedProtections = Set(saved.filter { !$0.isProtectionSealed }.map(\.stored.id))
        }
        if let keptTexts, let keepsTexts = openProfile?.keepsRoutineTexts, keptTexts != keepsTexts { forgetRoutineTexts() }
        tightenOpenSession()
    }

    /// Every connect path calls this once its session is there: the session
    /// was given the protection from before the Keychain, the tunnel and the
    /// login, and the connection may have been saved as a stricter one since.
    private func tightenOpenSession() {
        guard let saved = openProfile?.protection else { return }
        openSession?.tightenProtection(by: saved)
        if isSchemaReadOff { cancelRoutineReadings() }
    }

    /// A file a saved profile connects with that can no longer be opened. The
    /// user has to choose it again; `lastPath` is where it used to be.
    public struct FileChoiceRequest: Equatable, Sendable {
        let profileID: UUID
        let field: ProfileFileField
        public let lastPath: String
        /// The folder of the person's OpenSSH configuration is asked for.
        var isSSHFolder = false
    }

    /// Set when the last connect attempt stopped on a file that must be
    /// chosen again, and cleared by the next attempt.
    public private(set) var fileChoiceRequest: FileChoiceRequest?

    /// Access to the files of the connection that is open. Dropping a token
    /// stops access to its file, so these live exactly as long as the
    /// connection does.
    private var fileAccessTokens: [AccessToken] = []

    /// The profile to connect with and the access that must stay open for as
    /// long as the connection does.
    private struct OpenedFiles {
        let profile: ConnectionProfile
        /// As it is saved now, with the new path of a file that was moved.
        let stored: ConnectionProfile
        let tokens: [AccessToken]
    }

    /// Resolves the bookmarks of `profile`, starts access to its files and
    /// saves any bookmark or path that changed on the way (a renamed file is
    /// followed; a profile that predates bookmarks gets them). Returns nil
    /// after reporting that a file has to be chosen again. The caller owns
    /// the returned tokens: they replace `fileAccessTokens` only once the
    /// previous connection is closed, because closing a SQLite connection can
    /// still touch the file and its journal.
    private func openFiles(of profile: ConnectionProfile) -> OpenedFiles? {
        switch ProfileFileAccess.open(profile) {
        case let .success(access):
            var stored = access.stored
            if access.needsSaving {
                do {
                    // Another window can have saved the connection since
                    // `profile` was read, as a stricter one for example, so
                    // only the files go into what is stored now. A bookmark
                    // leads to the file that was opened before.
                    try store?.updateConnection(id: profile.id, key: try sealKey(), isSamePlace: true) { saved in
                        for field in ProfileFileField.fields(of: profile)
                        where saved[keyPath: field.path] == profile[keyPath: field.path] {
                            saved[keyPath: field.path] = access.stored[keyPath: field.path]
                            saved[keyPath: field.bookmark] = access.stored[keyPath: field.bookmark]
                        }
                    }
                    reloadProfiles()
                    let path = access.stored.filePath
                    if path != profile.filePath, profiles.first(where: { $0.id == profile.id })?.filePath == path {
                        for window in windowsOnTheStore { window.followFile(of: profile, to: path) }
                    }
                } catch {
                    storeError = error.localizedDescription
                    // What is kept for the connection stayed at the old path.
                    stored = profile
                }
            }
            if let missing = SSHConfigAccess.missing(for: access.effective) {
                disconnect()
                ask(for: missing, of: access.effective)
                return nil
            }
            return OpenedFiles(profile: access.effective, stored: stored, tokens: access.tokens)
        case let .failure(needed):
            // The error view replaces the workspace, so the connection behind
            // it goes too, as it does for any other failed connect.
            disconnect()
            fileChoiceRequest = FileChoiceRequest(profileID: profile.id, field: needed.field, lastPath: needed.lastPath)
            errorMessage = L("BerryDB needs permission to open \(needed.lastPath). Choose the file again.")
            return nil
        }
    }

    /// The file that this window has open got another path, and what is kept
    /// for it is kept for that path now.
    private func followFile(of profile: ConnectionProfile, to path: String?) {
        guard openedProfile?.id == profile.id, openedProfile?.filePath == profile.filePath else { return }
        openedProfile?.filePath = path
        if graphPlace != nil { graphPlace = openedProfile.map { $0.placeFingerprint(database: $0.database) } }
        // All three are of the path before.
        findingsModel.answers.forgetDone()
        findingChecks = nil
        annotationsRevision += 1
    }

    /// Reports what a connection linked to the SSH config file needs. A key
    /// file chosen now is used in place of the one the file names.
    private func ask(for missing: SSHConfigAccess.Missing, of profile: ConnectionProfile) {
        switch missing {
        case .folder(let path):
            fileChoiceRequest = FileChoiceRequest(
                profileID: profile.id, field: .sshKey, lastPath: path, isSSHFolder: true)
        case .key(let path):
            fileChoiceRequest = FileChoiceRequest(profileID: profile.id, field: .sshKey, lastPath: path)
        }
        errorMessage = missing.message(for: profile)
    }

    /// Number of files the open connection holds access to.
    var heldFileAccessCount: Int { fileAccessTokens.count }

    /// Stores the file the user chose in place of the one that could not be
    /// opened, then connects again.
    public func applyChosenFile(_ url: URL) async {
        guard let request = fileChoiceRequest,
              var profile = profiles.first(where: { $0.id == request.profileID }) else { return }
        if request.isSSHFolder { return await connectAgain(profile) }
        do {
            let bookmark = try FileBookmark.make(for: url)
            let choose = { (saved: inout ConnectionProfile) in
                saved[keyPath: request.field.path] = url.path
                saved[keyPath: request.field.bookmark] = bookmark
            }
            choose(&profile)
            try store?.updateConnection(id: profile.id, key: try sealKey(), choose)
            reloadProfiles()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        await connectAgain(profile)
    }

 // MARK: - Connect

    /// Must be called directly from a tap/menu handler, before creating the
    /// `Task` that awaits `connect`/`connectDataSource`/`openSQLiteFile` —
    /// setting `isConnecting` (which drives the "Connecting…" state,
    /// `WorkspaceView.swift`) from *inside* one of those `async` functions
    /// only takes effect once that Task gets its turn on a possibly-busy
    /// MainActor, which reads as "double-clicking Connect does nothing."
    /// Worse than a cosmetic delay here: with no guard at all, a second tap
    /// before that turn comes up could start a second, fully concurrent
    /// connection attempt racing the first to set `session`/
    /// `dataSourceSession`. Returns false (caller should not proceed) if a
    /// connection attempt is already in flight.
    public func beginConnect() -> Bool {
        // A sample file is not opened while it is being replaced.
        guard !isConnecting, !isResettingSample else { return false }
        isConnecting = true
        connectAttempt += 1
        wasStopped = false
        errorMessage = nil
        fileChoiceRequest = nil
        return true
    }

    /// Receives the SSH tunnel's progress for the connection attempt in
    /// progress. The tunnel reports from its own task, and the hop to the
    /// main actor can land after the attempt ended or another began, so a
    /// report applies only while the attempt that made the handler lasts.
    /// The hop goes through the main queue, which runs blocks in the order
    /// they were submitted, so the end of an unlock never overtakes its
    /// start; separate `Task`s would not keep that order.
    func sshProgressHandler() -> @Sendable (SSHTunnelProgress) -> Void {
        let attempt = connectAttempt
        return { [weak self] progress in
            guard let self else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.apply(progress, attempt: attempt) }
            }
        }
    }

    private func apply(_ progress: SSHTunnelProgress, attempt: Int) {
        guard isConnecting, connectAttempt == attempt else { return }
        switch progress {
        case .unlockingKey: isUnlockingSSHKey = true
        case .unlockingKeyEnded: isUnlockingSSHKey = false
        case .waitingForAgent: isWaitingForSSHAgent = true
        case .waitingForAgentEnded: isWaitingForSSHAgent = false
        }
    }

    /// `alreadyBegun`: true when the caller already called `beginConnect()`
    /// synchronously (see its doc comment) — skips the redundant guard so
    /// this doesn't immediately bail out seeing `isConnecting` already true.
    /// Defaults to false so every existing direct caller (every test in this
    /// package included) keeps working exactly as before, self-guarding via
    /// its own `beginConnect()` call.
    public func connect(
        profile: ConnectionProfile, alreadyBegun: Bool = false, dataDirectory: URL = DataDirectory.current()
    ) async {
        await connect(profile: profile, target: nil, alreadyBegun: alreadyBegun, dataDirectory: dataDirectory)
    }

    /// `target` names another database of the server than the saved one.
    /// `windowTarget` keeps it, for whatever connects this window again.
    func connect(
        profile chosen: ConnectionProfile, target: DatabaseWorkspaceTarget?, alreadyBegun: Bool = false,
        dataDirectory: URL = DataDirectory.current()
    ) async {
        guard alreadyBegun || beginConnect() else { return }
        connectingProfile = chosen
        defer {
            isConnecting = false
            connectingProfile = nil
        }
        if let driver = chosen.driver, driver == .mongodb || driver == .qdrant || driver == .elasticsearch {
            await connectDataSource(profile: chosen, target: target, alreadyBegun: true)
            return
        }
        if let driver = chosen.driver, driver == .redis {
            await connectKeyValue(profile: chosen, alreadyBegun: true)
            return
        }
        guard let checked = await checkedForWindow(chosen, target: target) else { return }
        let profile = checked.profile
        connectingProfile = profile
        if let path = profile.filePath {
            await Self.sampleResets.first { SampleDatabase.isFile(at: $0.key, named: path) }?.value.value
        }
        await recordSampleHistory(for: profile, in: dataDirectory)
        let secrets = await savedSecrets(for: checked)
        guard let opened = openFiles(of: profile) else { return }
        connectingProfile = opened.stored
        let previousTokens = fileAccessTokens
        let config = secrets.config(for: opened.profile.opening(target?.database))
        await open(
            config: config,
            profileID: profile.id,
            protection: profile.protection,
            recordHistory: profile.historyEnabled,
            alreadyBegun: true,
            databaseTarget: target
        )
        fileAccessTokens = session == nil ? [] : opened.tokens
        withExtendedLifetime(previousTokens) {}
    }

    /// Points the window at `target` and checks the connection. The window
    /// stays with its open connection while the person is asked.
    private func checkedForWindow(_ profile: ConnectionProfile, target: DatabaseWorkspaceTarget?) async -> CheckedConnection? {
        let earlier = windowTarget
        windowTarget = target
        let connection = await checked(profile, target: target)
        if connection == nil, openSession != nil { windowTarget = earlier }
        return connection
    }

    /// The Keychain secrets of a checked profile, for every connect path. A freshly
    /// duplicated profile may still be cloning its secrets in the
    /// background, so the read waits for that first; the data source and
    /// key-value paths start before `connect(profile:)` would have waited.
    /// The read runs off the main actor so a slow Keychain or an
    /// authorization prompt neither blocks the run loop nor reenters it.
    func storedSecrets(of profile: ConnectionProfile) async -> StoredProfileSecrets {
        if let clone = pendingSecretClones[profile.id] {
            await clone.value
        }
        let reader = secretReader
        return await Task.detached { StoredProfileSecrets.read(for: profile, using: reader) }.value
    }

    /// Where `storedSecrets(of:)` reads. A test that connects gives it items
    /// of its own and needs none in the login keychain.
    var secretReader: StoredProfileSecrets.Reader = StoredProfileSecrets.keychain

    /// Removes what a saved connection may no longer use, false when an item
    /// stays. A test gives one that refuses.
    var secretRemover: ([KeychainService.SecretKind], UUID) -> Bool = {
        KeychainService.deleteSecrets($0, profileID: $1)
    }

    /// Stores the new password of an account for a saved connection the
    /// person chose; tests replace the Keychain here too.
    var savedPasswordWriter: PasswordChangeModel.SavePassword = {
        KeychainService.savePassword($0, kind: .database, profileID: $1)
    }

    /// Opens and closes the SQL sessions. A test that tunnels gives this
    /// and `tunnelKnownHosts` a host key store of its own, so the host keys
    /// of its throwaway SSH servers are not pinned in the app's store.
    var connectionManager: ConnectionManager = .shared
    /// The driver of a data source; a test gives one that needs no server.
    @ObservationIgnored var dataSourceDriver: (DriverID) -> (any DataSourceDriver.Type)? = { DataSourceRegistry.driverType(for: $0) }

    /// The driver of a key-value store, as `dataSourceDriver`.
    @ObservationIgnored var keyValueDriver: (DriverID) -> (any KeyValueDriver.Type)? = { KeyValueRegistry.driverType(for: $0) }

    /// Where the data source and key-value tunnels pin host keys; nil is
    /// the app's store, the one `ConnectionManager.shared` uses.
    var tunnelKnownHosts: KnownHostsStore?

    /// Awaited on the SQL path once the new session's tunnel is watched and
    /// before the schema is read, while the connect still runs; a test ends
    /// the tunnel here, at a point a real end can also reach.
    @ObservationIgnored var beforeReadingNewSchema: @MainActor () async -> Void = {}

    /// Quick open for a SQLite file (⌘O) without saving a profile.
    public func openSQLiteFile(at url: URL, alreadyBegun: Bool = false) async {
        await open(config: ConnectionConfig.sqlite(path: url.path), profileID: nil, alreadyBegun: alreadyBegun)
    }

    /// Builds the sample databases that are missing, saves a profile for each
    /// unless one already points at its file, and connects with the profile
    /// of the first, the store. The later version is listed beside it under
    /// its own name. `dataDirectory` is the folder that holds the store; a
    /// test passes a temporary one so it never touches the app's real data.
    ///
    /// The profiles are saved with a path only. The files are inside the
    /// app's own data folder, which a sandboxed build reaches without a
    /// security-scoped bookmark, the same way it opens `store.sqlite` there;
    /// the first connect then adds a bookmark like for any other file.
    public func openSampleDatabase(dataDirectory: URL = DataDirectory.current(), alreadyBegun: Bool = false) async {
        guard alreadyBegun || beginConnect() else { return }
        defer { isConnecting = false }
        do {
            for edition in SampleDatabase.Edition.allCases {
                let url = SampleDatabase.fileURL(edition, in: dataDirectory)
                let script = try SampleDatabase.script(edition)
                try await Task.detached { try SampleDatabase.ensureFile(at: url, script: script) }.value
            }
        } catch {
            errorMessage = L("The sample database could not be created: \(error.localizedDescription)")
            return
        }
        let url = SampleDatabase.fileURL(in: dataDirectory)
        guard let profile = sampleDatabaseProfile(at: url) else {
            // A failed save has already set `storeError`; without a store
            // there is nothing to save into.
            if storeError == nil {
                errorMessage = L("The sample database could not be saved as a connection.")
            }
            return
        }
        _ = sampleDatabaseProfile(.later, at: SampleDatabase.fileURL(.later, in: dataDirectory))
        await connect(profile: profile, alreadyBegun: true, dataDirectory: dataDirectory)
    }

    /// The saved profile for the sample file at `url`, created and saved if
    /// none points at it yet, so opening the sample again reuses the same
    /// connection. Nil when the profile could not be saved: `save` reports
    /// that through `storeError` and leaves `profiles` unchanged.
    func sampleDatabaseProfile(_ edition: SampleDatabase.Edition = .store, at url: URL) -> ConnectionProfile? {
        if let existing = SampleDatabase.existingProfile(for: url, in: profiles) { return existing }
        let name = edition.profileName
        let profile = ConnectionProfile(
            driverID: DriverID.sqlite.rawValue,
            // An earlier sample file has the name already.
            name: profiles.contains { $0.name == name } ? name + " 2" : name,
            sortOrder: (profiles.map(\.sortOrder).max() ?? 0) + 1,
            filePath: url.path
        )
        save(profile: profile, secrets: ConnectionSecrets())
        return profiles.first { $0.id == profile.id }
    }

    /// The recordings of a sample's history in this run of the app, by
    /// profile, for every window. A window that connects while one runs
    /// waits for it: two over the same profile would each remove what the
    /// other wrote. One that is over is not started again before the next
    /// run or a reset, since a recording that fails every time would build
    /// three files and read them at every connect.
    private static var sampleRecordings: [UUID: Task<Void, Never>] = [:]
    /// The resets that are replacing a sample file, by that file, for every
    /// window: a connect to the file waits for the new one.
    private static var sampleResets: [URL: Task<Void, Never>] = [:]

    private static func isOpen(_ profileID: UUID) -> Bool {
        openWorkspaces.allObjects.contains { $0.activeProfileID == profileID }
    }

    /// Gives a connection to the first sample its recorded schema history
    /// before it connects, while its stored schema holds no change of its
    /// own: none at all, or only the record of a first check, as an earlier
    /// build left it. A history with a change of its own is never replaced.
    /// Every other connection is left alone, and so is one that a window
    /// has open, whose passes would mix with the recorded ones.
    ///
    /// Without the history the sample opens all the same, so a failure is
    /// not reported.
    private func recordSampleHistory(for profile: ConnectionProfile, in dataDirectory: URL) async {
        guard intelligenceEntitled, let store, SampleDatabase.edition(of: profile, in: dataDirectory) == .store else { return }
        if let recording = Self.sampleRecordings[profile.id] { return await recording.value }
        guard !Self.isOpen(profile.id) else { return }
        let gate = passGate
        let recording = Task {
            do {
                let marks = try store.schemaChangeMarks(profileID: profile.id)
                guard marks.count <= 1, marks.allSatisfy(\.addsOnly) else { return }
                if try store.schemaGraphState(profileID: profile.id) != nil {
                    try store.deleteSchemaGraph(profileID: profile.id)
                }
            } catch {
                return
            }
            do {
                try await SampleDatabase.recordHistory(
                    profileID: profile.id, store: store, script: try SampleDatabase.script(), endingAt: Date(),
                    beside: SampleDatabase.fileURL(in: dataDirectory), passGate: gate
                )
            } catch {
                // Half a history is removed, unless a window has the
                // connection open by now: the rows are then also those of
                // its own check, which may still be writing.
                if !Self.isOpen(profile.id) { try? store.deleteSchemaGraph(profileID: profile.id) }
            }
        }
        Self.sampleRecordings[profile.id] = recording
        await recording.value
    }

    /// A reset that has begun: what it builds again and what it closes.
    struct SampleReset {
        let profile: ConnectionProfile
        let edition: SampleDatabase.Edition
        let dataDirectory: URL
        /// This window's connection reads the sample file, so it is closed
        /// before the file is replaced.
        let closesConnection: Bool
        /// The profile of that connection, which is opened again afterwards.
        /// It is not always the one being reset: a copy of the sample's
        /// connection opens the same file.
        let reopen: ConnectionProfile?
    }

    /// Whether this window's connection reads the file at `url`, under
    /// whichever profile or none.
    func holdsFile(at url: URL) -> Bool {
        guard let config = session?.config, config.driver == .sqlite, let path = config.filePath else { return false }
        return SampleDatabase.isFile(at: url, named: path)
    }

    /// The name of this window's connection when it reads the file at
    /// `url`, or is opening it and has no session yet.
    private func connectionName(reading url: URL) -> String? {
        if holdsFile(at: url) { return session?.displayName }
        guard let profile = connectingProfile, let path = profile.filePath else { return nil }
        return SampleDatabase.isFile(at: url, named: path) ? profile.name : nil
    }

    /// Why the sample file at `url` cannot be replaced now, or nil. Another
    /// window that is connected to it, or will be in a moment, would go on
    /// reading the replaced file and write its journal beside the new one
    /// (https://www.sqlite.org/howtocorrupt.html, "Mispairing database
    /// files and hot journals"), and this window cannot close it.
    func sampleResetRefusal(for url: URL) -> String? {
        let others = Self.openWorkspaces.allObjects.filter { $0 !== self }
        guard let name = others.lazy.compactMap({ $0.connectionName(reading: url) }).first else { return nil }
        return L("Another window is connected to this sample as “\(name)”. Disconnect it there, then reset the sample.")
    }

    /// The part of a reset that runs at once, before any task: it refuses,
    /// or marks the reset as running. Only a reset that closes the open
    /// connection counts as connecting. One of a sample that is not open
    /// leaves the open connection on screen as it is.
    func beginSampleReset(of profile: ConnectionProfile, dataDirectory: URL) -> Task<Void, Never>? {
        guard !isResettingSample, let edition = SampleDatabase.edition(of: profile, in: dataDirectory) else { return nil }
        let url = SampleDatabase.fileURL(edition, in: dataDirectory)
        if let refusal = sampleResetRefusal(for: url) {
            quickActionError = refusal
            return nil
        }
        let closesConnection = holdsFile(at: url)
        guard closesConnection ? beginConnect() : !isConnecting else { return nil }
        isResettingSample = !closesConnection
        let reset = SampleReset(
            profile: profile, edition: edition, dataDirectory: dataDirectory, closesConnection: closesConnection,
            reopen: closesConnection ? profiles.first { $0.id == activeProfileID } : nil
        )
        let rest = Task { await finishSampleReset(reset) }
        Self.sampleResets[url] = rest
        return rest
    }

    /// The rest of a reset that has begun: it builds the sample file again,
    /// which takes back every change made in it, and starts its stored
    /// schema over. The profile stays, with its texts and its place in the
    /// list, and so does every other connection and file.
    private func finishSampleReset(_ reset: SampleReset) async {
        defer {
            if reset.closesConnection { isConnecting = false }
            isResettingSample = false
        }
        if reset.closesConnection, let old = session {
            disconnect()
            await connectionManager.close(old.id)
            await closingGraphWork?.value
            // A reading that has just ended keeps its numbers, which must not
            // come after the others are deleted.
            await runningWork.stopAndWait()
        }
        let url = SampleDatabase.fileURL(reset.edition, in: reset.dataDirectory)
        var failure: String?
        do {
            // Taken out before the connect below, which would wait for
            // this reset itself.
            defer { Self.sampleResets[url] = nil }
            let script = try SampleDatabase.script(reset.edition)
            try await Task.detached { try SampleDatabase.rebuildFile(at: url, script: script) }.value
            try store?.deleteSchemaGraph(profileID: reset.profile.id)
            Self.sampleRecordings[reset.profile.id] = nil
        } catch {
            failure = L("The sample database could not be reset: \(error.localizedDescription)")
        }
        // The new file takes the name only once it is complete, so after a
        // failure the old one is whole and the connection opens on it again.
        if let reopen = reset.reopen {
            await connect(profile: reopen, alreadyBegun: true, dataDirectory: reset.dataDirectory)
        }
        if let failure { quickActionError = failure }
    }

    /// A reset of a sample that is not the open connection is running. The
    /// open connection stays on screen meanwhile, so this is not
    /// `isConnecting`; it only keeps a connect and a second reset from
    /// starting.
    public private(set) var isResettingSample = false
    /// The reset a confirmation started, for a test to wait for.
    @ObservationIgnored var sampleReset: Task<Void, Never>?
    /// The saved connection that `connect` is opening, until it has a
    /// session or has failed.
    @ObservationIgnored private var connectingProfile: ConnectionProfile?

    func isOpening(_ profile: ConnectionProfile) -> Bool { connectingProfile?.id == profile.id }

    private func open(
        config: ConnectionConfig,
        profileID: UUID?,
        protection: ConnectionProtection? = nil,
        recordHistory: Bool = true,
        alreadyBegun: Bool = false,
        databaseTarget: DatabaseWorkspaceTarget? = nil
    ) async {
        guard alreadyBegun || beginConnect() else { return }
        windowTarget = databaseTarget
        defer { isConnecting = false }
        forgetTunnel()
        let profile = connectingProfile
        var opened: Session?
        do {
            cancelRunningWork(on: session)
            if let old = session {
                stopGraphWork(sessionID: old.id, profileID: activeProfileID)
                await closeConnection(of: old.id)
            }
            // One active connection per workspace, SQL XOR NoSQL XOR key-value
 //
            if let old = dataSourceSession {
                await old.connection.close()
                await old.tunnel?.close()
                dataSourceSession = nil
                collections = []
            }
            if let old = keyValueSession {
                await old.connection.close()
                await old.tunnel?.close()
                keyValueSession = nil
            }
            let (manager, progress, typed) = (connectionManager, sshProgressHandler(), sshAnswers())
            var newSession = try await waiting {
                try await manager.open(
                    config, profileID: profileID, protection: protection,
                    recordHistory: recordHistory, typed: typed, progress: progress
                )
            } closing: { await manager.close($0.id) }
            newSession.onDatabaseChanged = { [weak self] in
                Task { @MainActor in self?.refreshAfterDatabaseChange() }
            }
            opened = newSession
            try requireSaved(databaseTarget)
            if let profile { await remember(newSession.config.recognition?.known, for: profile) }
            // macOS may ask for the Keychain. "Cancel" pressed meanwhile counts.
            let key = try await waiting { await self.textKey() } closing: { _ in }
            openedNotice = ConnectionTLSText.openNotice(for: newSession.config)
            changeSession(to: newSession, of: profile)
            graphSession = databaseTarget == nil ? newSession : nil
            graphPlace = databaseTarget == nil ? connectionPlace : nil
            watchTunnel(of: newSession)
            useServer = { [newSession] in newSession.recognise($0) }
            if let profileID { leftGraphProfiles.remove(profileID) }
            dropTabs()
            activeProfileID = profileID
            databaseWorkspaceTarget = databaseTarget
            tightenOpenSession()
            catalog = SchemaCatalog(session: newSession, snapshotSink: databaseTarget == nil ? snapshotSink : nil)
            transaction = transactionController(for: newSession)
            Task { [planRouter, newSession] in await planRouter.openEarly(for: newSession) }
            editorCounter = 0
            selectedObjectID = nil
            restoreEditorSessions(profileID: profileID, key: key)
            await beforeReadingNewSchema()
            await beginSchemaCheck(for: newSession)
            try await refreshObjects()
            reopenPlannedDiagrams()
        } catch {
            // A session that failed after its tunnel was watched is gone.
            forgetTunnel()
            changeSession(to: nil)
            dropTabs()
            activeProfileID = nil
            catalog = nil
            objects = []
            listedDatabase = nil
            errorMessage = connectFailure(error)
            // The session opened before the schema read failed holds a
            // driver connection and, through SSH, a tunnel; nothing else
            // closes them once `session` is nil. The watch is already
            // cleared, so an end its tunnel reports meanwhile is dropped.
            if let opened {
                stopGraphWork(sessionID: opened.id, profileID: profileID)
                await closeConnection(of: opened.id)
            }
            // Only saved profiles have a server to ask about.
            if let profile { ask(about: error, profile: profile) }
        }
    }

    // MARK: - Database server

    /// Non-nil after a connect that only the person can decide about, before
    /// it signed in.
    private(set) var serverQuestion: ServerQuestion?
    /// The connection the question is about, as it was opened.
    @ObservationIgnored private var questionedProfile: ConnectionProfile?
    /// The connection to edit so that it goes through an SSH tunnel, once the
    /// question is gone.
    @ObservationIgnored private var tunnelToEdit: ConnectionProfile?
    /// What to say about the way to the server that is open.
    private var openedNotice: ConnectionTLSText.OpenNotice?
    var serverNotice: ConnectionTLSText.OpenNotice? { openSession == nil ? nil : openedNotice }
    /// The key that seals what agents may do; a test gives one of its own.
    @ObservationIgnored var accessKeys: MCPAccessKeyStore = .keychain

    private func ask(about error: any Error, profile: ConnectionProfile) {
        guard let question = error as? ServerQuestion else {
            askAboutSSH(error, profileID: profile.id)
            return
        }
        // The tunnel is open, so its servers have nothing more to ask.
        sshConversation.finish()
        serverQuestion = question
        questionedProfile = profile
        retryProfileID = profile.id
    }

    /// Closes `question` on the button tap's call stack, as `admitHostKey`
    /// does, and goes on with the answer.
    func answer(_ question: ServerQuestion, with answer: ServerQuestionSheet.Answer) {
        guard question == serverQuestion, let asked = questionedProfile else { return }
        serverQuestion = nil
        questionedProfile = nil
        retryProfileID = nil
        let isOpen = activeProfileID == asked.id && openSession != nil
        switch answer {
        case .trust(let server):
            Task {
                await remember(server, for: asked, isAnswer: true)
                // The open connection signs in again and keeps its tabs.
                if isOpen, let tunnelWatch, let useServer {
                    useServer(server)
                    tunnelWatch.tryNow()
                } else {
                    await connect(asked)
                }
            }
        case .caFile(let file, let mode):
            if var changed = savedProfile(id: asked.id), changed.hasServer(of: asked) {
                changed.choose(mode)
                changed.tlsCACertPath = file.path
                changed.tlsCACertBookmark = try? FileBookmark.make(for: file)
                save(profile: changed, secrets: ConnectionSecrets())
            }
            if isOpen { reconnect() } else { Task { await connect(asked) } }
        case .useTunnel:
            typedSSHSecrets = SSHTypedSecrets()
            tunnelToEdit = savedProfile(id: asked.id)?.withTunnel
        }
    }

    func takeTunnelToEdit() -> ConnectionProfile? {
        defer { tunnelToEdit = nil }
        return tunnelToEdit
    }

    func dismissServerQuestion() {
        serverQuestion = nil
        questionedProfile = nil
        retryProfileID = nil
        typedSSHSecrets = SSHTypedSecrets()
    }

    /// Connects to `asked` as it is saved now.
    private func connect(_ asked: ConnectionProfile) async {
        guard let saved = savedProfile(id: asked.id) else { return }
        await connectAgain(saved)
    }

    /// Remembers what the server of `profile` was recognised as. The keys are
    /// read off the main actor, as in `storedSecrets(of:)`. Without them
    /// nothing is written, since the connection would read as changed. An
    /// answer the person gave then counts in this window, and they are told.
    /// They know it already where they chose to go without the saved
    /// passwords; nothing about such a connection is written, also when the
    /// Keychain answers by then.
    private func remember(_ server: KnownServer?, for profile: ConnectionProfile, isAnswer: Bool = false) async {
        guard let server, let store, profile.recognition != .known(server) else { return }
        guard connectsWithoutSecrets?.id != profile.id else {
            if isAnswer { keepServerAnswer(server, for: profile) }
            return
        }
        let (keys, keeper) = (accessKeys, seals)
        do {
            let isWritten = try await Task.detached { () -> Bool in
                let sealKey = try keeper.key(for: store)
                return try store.remember(server, for: profile, sealKey: sealKey) { try keys.loadForRotation() }
            }.value
            guard isWritten else { return }
            serverAnswers[profile.id] = nil
            reloadProfilesEverywhere()
        } catch {
            guard isAnswer else { return }
            keepServerAnswer(server, for: profile)
            storeError = error.localizedDescription
        }
    }

    // MARK: - SSH host key

    /// Non-nil after a connect refused because of a new or a changed host
    /// key, which drives the question.
    public private(set) var hostKeyQuestion: SSHHostKeyQuestion? {
        didSet { hostKeyProblem = nil }
    }
    /// Why the key that the person agreed to could not be saved. The question
    /// stays open with it.
    private(set) var hostKeyProblem: String?
    private var retryProfileID: UUID?

    /// Closes the questions about a connection that is gone.
    private func dropSSHQuestions(for profileID: UUID) {
        guard retryProfileID == profileID else { return }
        dismissHostKeyQuestion()
        dismissServerQuestion()
        dismissSSHSecretQuestion()
        dismissLegacyAlgorithmRequest()
    }

    /// The connection that the open question about an SSH server is for.
    var askedConnectionName: String? { profiles.first { $0.id == retryProfileID }?.name }

    /// Non-nil after a context-menu Truncate/Drop (`runDestructiveStatements`)
    /// fails — drives a one-off alert. Separate from `errorMessage` (a whole
    /// detail-pane replacement for connection failures, not a transient
    /// action result).
    public var quickActionError: String? {
        didSet { quickActionErrorOrigin = openingTabID }
    }
    /// The tab in a window of its own in which the failed action was asked for.
    private var quickActionErrorOrigin: String?
    /// The tab whose window shows `quickActionError`, or nil for the main one,
    /// which can be behind the window of that tab or closed.
    var quickActionErrorPlace: String? {
        if let quickActionErrorOrigin, detachedTabIDs.contains(quickActionErrorOrigin) { return quickActionErrorOrigin }
        return isClosed ? sshPlace : nil
    }

    public struct LargeFileWarning: Equatable, Sendable {
        public let url: URL
        /// Nil when the system does not tell it.
        public let sizeInBytes: Int64?
        var question: String {
            guard let sizeInBytes else {
                return L("The size of this file is not known. Opening large SQL files in the interactive editor may cause sluggishness. Would you like to open it anyway?")
            }
            let text = L("This file is %.1f MB. Opening large SQL files in the interactive editor may cause sluggishness. Would you like to open it anyway?")
            return String(format: text, Double(sizeInBytes) / (1024 * 1024))
        }

        public init(url: URL, sizeInBytes: Int64?) {
            self.url = url
            self.sizeInBytes = sizeInBytes
        }
    }

    /// Non-nil when a user attempts to open an SQL file exceeding `largeSQLFileThreshold`.
    public var pendingLargeFile: LargeFileWarning?

    /// Non-nil when an SQL file open attempt throws an error.
    public var fileOpenError: String?

    /// Trusts the key of `question`, which the person saw and agreed to, and
    /// closes it on the button tap's call stack, before any `Task`, so that it
    /// does not stay open until that Task's turn. Returns the profile to
    /// connect again, nil when the key could not be saved.
    public func admitHostKey(_ question: SSHHostKeyQuestion) -> ConnectionProfile? {
        guard question == hostKeyQuestion, let profileID = retryProfileID,
              let profile = profiles.first(where: { $0.id == profileID }) else { return nil }
        if let failure = SSHTrust.trust(question, in: tunnelKnownHosts) {
            hostKeyProblem = failure.localizedDescription
            return nil
        }
        hostKeyQuestion = nil
        retryProfileID = nil
        return profile
    }

    public func dismissHostKeyQuestion() {
        hostKeyQuestion = nil
        retryProfileID = nil
        typedSSHSecrets = SSHTypedSecrets()
    }

    // MARK: - SSH password or passphrase

    /// Non-nil after a connect that needs a password or passphrase nobody
    /// saved, or another than the one it tried.
    private(set) var sshSecretQuestion: SSHSecretNeeded?
    /// What the person has typed for the connect in progress. It is kept
    /// from one question to the next, and forgotten once the connect
    /// succeeds, fails for good or is given up.
    @ObservationIgnored private var typedSSHSecrets = SSHTypedSecrets()

    /// Takes the answer to `question` and closes it as `admitHostKey` does.
    /// Returns the profile to connect again.
    func answer(_ question: SSHSecretNeeded, with secret: String) -> ConnectionProfile? {
        guard question == sshSecretQuestion, let profileID = retryProfileID,
              let profile = profiles.first(where: { $0.id == profileID }) else { return nil }
        typedSSHSecrets.set(secret, for: question)
        sshSecretQuestion = nil
        retryProfileID = nil
        return profile
    }

    func dismissSSHSecretQuestion() {
        sshSecretQuestion = nil
        retryProfileID = nil
        typedSSHSecrets = SSHTypedSecrets()
    }

    func forgetTypedSSHSecrets() {
        typedSSHSecrets = SSHTypedSecrets()
        sshConversation.finish()
    }

    // MARK: - Questions of an SSH server

    /// What a server asks during the sign-in, such as a one-time code.
    let sshConversation = SSHServerConversation()

    /// The window from which the person started to connect last.
    var chosenSSHPlace: String?

    /// Which window shows the questions about the connection: a tab with one
    /// of its own, or nil for the main window. One that is closed gives way
    /// to another that is open.
    var sshPlace: String? {
        if let chosenSSHPlace, detachedTabIDs.contains(chosenSSHPlace) { return chosenSSHPlace }
        return isClosed ? detachedTabIDs.min() : nil
    }

    func reconnectTunnel(from place: String?) {
        chosenSSHPlace = place
        tunnelWatch?.tryNow()
    }

    /// What the person gives to the sign-in that begins now. Without a
    /// window there is nobody to ask.
    func sshAnswers() -> SSHTypedSecrets {
        guard !isWithoutWindow else { return typedSSHSecrets }
        return sshConversation.attending(typedSSHSecrets)
    }

    /// Ends the sign-in that asks, or closes the sheet that says how it ended.
    func cancelSSHQuestion() {
        let isOpen = sshConversation.isOpen
        sshConversation.cancel()
        guard isOpen else { return }
        cancelConnecting()
        tunnelWatch?.stop()
    }

    // MARK: - SSH tunnel

    /// Follows the active connection's SSH tunnel; nil without one.
    var tunnelWatch: TunnelWatch?

    /// Holds the further connections of the open one to a server, which was
    /// asked about while the tunnel came back.
    @ObservationIgnored private var useServer: ((KnownServer) -> Void)?

    /// The active session and its tunnel are being replaced or closed.
    private func forgetTunnel() {
        useServer = nil
        tunnelWatch?.end()
        tunnelWatch = nil
    }

    /// Asks the person about `error`, which stopped the tries to bring the
    /// open connection back. False when there is nothing to ask.
    func askAboutReconnecting(_ error: any Error) -> Bool {
        if let question = error as? ServerQuestion {
            guard let openProfile else { return false }
            ask(about: question, profile: openProfile)
            return true
        }
        guard let activeProfileID else { return false }
        return askAboutSSH(error, profileID: activeProfileID)
    }

    /// The same questions for every kind of database.
    @discardableResult
    private func askAboutSSH(_ error: any Error, profileID: UUID) -> Bool {
        sshConversation.finish(with: error)
        if let question = SSHHostKeyQuestion(error: error) {
            hostKeyQuestion = question
        } else if let request = LegacyAlgorithmRequest(error: error) {
            legacyAlgorithmRequest = request
        } else if let needed = error as? SSHSecretNeeded {
            sshSecretQuestion = needed
        } else {
            typedSSHSecrets = SSHTypedSecrets()
            return false
        }
        retryProfileID = profileID
        return true
    }

    /// Goes on after the person agreed to what stopped `profile`'s SSH
    /// connection: the open connection signs in again and keeps its tabs, and
    /// one that never opened is opened.
    func continueSSH(_ profile: ConnectionProfile) {
        if let tunnelWatch, activeProfileID == profile.id {
            tunnelWatch.answered()
        } else {
            Task { await connectAgain(profile) }
        }
    }

    // MARK: - Failed statements

    /// The window that shows this workspace, its assistant, and what opens
    /// the panel of that and a tab's own window.
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored weak var assistant: AIPanelController?
    /// The license of that window. A tab in a window of its own needs it also
    /// when that one is closed.
    @ObservationIgnored var license: LicenseManager?
    /// The last statement the assistant put into a tab.
    @ObservationIgnored var proposal: AssistantProposal?
    @ObservationIgnored var showAssistant: (() -> Void)?
    @ObservationIgnored var showDetachedTab: ((String) -> Void)?
    /// The screen whose Ask button is to open, asked for by the menu.
    var askRequest: AskScreen?
    /// What a link of an answer leads to, until its view has selected it.
    var screenTarget: ScreenTarget?

    // MARK: - Outdated SSH algorithms

    /// An SSH server that offers only an outdated algorithm, which is used
    /// for it only once the user allows it.
    public struct LegacyAlgorithmRequest: Equatable, Sendable {
        public let host: String
        public let port: Int
        public let algorithms: [String]

        public init(host: String, port: Int, algorithms: [String]) {
            self.host = host
            self.port = port
            self.algorithms = algorithms
        }

        init?(error: any Error) {
            guard case let DriverError.sshLegacyAlgorithmsRequired(host, port, algorithms) = error else { return nil }
            self.init(host: host, port: port, algorithms: algorithms)
        }

        /// SHA-1 sign-in is not an algorithm the server offers among others
        /// but the only RSA signature it accepts, so it is asked about in
        /// its own words.
        private var isSHA1SignIn: Bool { algorithms == [DriverError.sshSHA1SignInAlgorithm] }

        public var title: String {
            isSHA1SignIn ? L("Allow SHA-1 RSA Sign-In?") : L("Allow an Outdated Algorithm?")
        }

        /// The question's text: one sentence on what allowing does, then the
        /// server and the algorithm.
        public var message: String {
            let sentence = isSHA1SignIn
                ? L("This server accepts only SHA-1 RSA signatures (ssh-rsa), which are outdated, and allowing them weakens the sign-in to this server only.")
                : L("This server only offers an outdated algorithm, and allowing it weakens the connection to this server only.")
            let server = SSHSecretNeeded.shown("\(host):\(port)")
            let label: String = L("Algorithm:"), names: String = algorithms.joined(separator: ", ")
            return "\(sentence)\n\n\(server)\n\(label) \(names)"
        }
    }

    /// Non-nil after a connect refused for an outdated algorithm, which
    /// drives the question.
    public private(set) var legacyAlgorithmRequest: LegacyAlgorithmRequest?

    /// Allows the algorithm for that server alone and closes the question
    /// on the button tap's call stack, as `admitHostKey` does.
    /// Returns the profile to reconnect to.
    public func admitLegacyAlgorithms() -> ConnectionProfile? {
        guard let request = legacyAlgorithmRequest, let profileID = retryProfileID,
              let profile = profiles.first(where: { $0.id == profileID }) else { return nil }
        let failure = SSHTrust.allowLegacyAlgorithms(request.algorithms, host: request.host, port: request.port)
        legacyAlgorithmRequest = nil
        retryProfileID = nil
        guard let failure else { return profile }
        quickActionError = failure.localizedDescription
        return nil
    }

    public func dismissLegacyAlgorithmRequest() {
        legacyAlgorithmRequest = nil
        retryProfileID = nil
        typedSSHSecrets = SSHTypedSecrets()
    }

    /// `typed` is what the person answered to an earlier report's `sshSecret`.
    public func testConnection(
        _ config: ConnectionConfig, typed: SSHTypedSecrets = SSHTypedSecrets()
    ) async -> ConnectionTestReport {
        // An attempt that was stopped is over; a test waits the same way.
        if !isConnecting { wasStopped = false }
        switch config.driver {
        case .mongodb, .qdrant, .elasticsearch:
            return await testDataSourceConnection(config, typed: typed)
        case .redis:
            return await testKeyValueConnection(config, typed: typed)
        default:
            return await connectionManager.testReport(config, typed: typed)
        }
    }

 /// `DataSourceDriver` sibling of `ConnectionManager.testReport`
    /// same tunnel → connect → ping breakdown reported through the same
    /// `ConnectionTestReport` type the sheet already renders generically.
    private func testDataSourceConnection(
        _ config: ConnectionConfig, typed: SSHTypedSecrets
    ) async -> ConnectionTestReport {
        guard let driverType = DataSourceRegistry.driverType(for: config.driver) else {
            return ConnectionTestReport(
                steps: [], errorMessage: "Driver \(config.driver.rawValue) is not registered"
            )
        }
        let clock = ContinuousClock()
        var steps: [ConnectionTestReport.StepResult] = []

        let effectiveConfig: ConnectionConfig
        let tunnel: SSHTunnel?
        if config.ssh != nil {
            let started = clock.now
            do {
                (effectiveConfig, tunnel) = try await openTunnel(config, typed: typed)
                steps.append(.init(step: .tunnel, passed: true, seconds: Self.seconds(clock.now - started)))
            } catch {
                steps.append(.init(step: .tunnel, passed: false, seconds: Self.seconds(clock.now - started)))
                return ConnectionTestReport(steps: steps, error: error)
            }
        } else {
            (effectiveConfig, tunnel) = (config, nil)
        }

        let connection: any DataSourceConnection
        let met: ConnectionConfig
        let connectStarted = clock.now
        do {
            (connection, met) = try await effectiveConfig.meetingServer { try await driverType.init().connect($0) }
            steps.append(.init(step: .connect, passed: true, seconds: Self.seconds(clock.now - connectStarted)))
        } catch {
            steps.append(.init(step: .connect, passed: false, seconds: Self.seconds(clock.now - connectStarted)))
            return ConnectionTestReport(steps: steps, error: await tunnel.close(after: error))
        }

        let pingStarted = clock.now
        let alive = await connection.ping()
        steps.append(.init(step: .ping, passed: alive, seconds: Self.seconds(clock.now - pingStarted)))
        await connection.close()
        await tunnel?.close()
        var report = ConnectionTestReport(steps: steps, errorMessage: alive ? nil : "Connection opened but ping failed")
        report.knownServer = met.recognition?.known
        return report
    }

    private static func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private func testKeyValueConnection(
        _ config: ConnectionConfig, typed: SSHTypedSecrets
    ) async -> ConnectionTestReport {
        guard let driverType = KeyValueRegistry.driverType(for: config.driver) else {
            return ConnectionTestReport(
                steps: [], errorMessage: "Driver \(config.driver.rawValue) is not registered"
            )
        }
        let clock = ContinuousClock()
        var steps: [ConnectionTestReport.StepResult] = []
        let effectiveConfig: ConnectionConfig
        let tunnel: SSHTunnel?
        if config.ssh != nil {
            let started = clock.now
            do {
                (effectiveConfig, tunnel) = try await openTunnel(config, typed: typed)
                steps.append(.init(step: .tunnel, passed: true, seconds: Self.seconds(clock.now - started)))
            } catch {
                steps.append(.init(step: .tunnel, passed: false, seconds: Self.seconds(clock.now - started)))
                return ConnectionTestReport(steps: steps, error: error)
            }
        } else {
            (effectiveConfig, tunnel) = (config, nil)
        }

        let connection: any KeyValueConnection
        let met: ConnectionConfig
        let connectStarted = clock.now
        do {
            (connection, met) = try await effectiveConfig.meetingServer { server in
                try await server.connecting { try await driverType.init().connect($0) }
            }
            steps.append(.init(step: .connect, passed: true, seconds: Self.seconds(clock.now - connectStarted)))
        } catch {
            steps.append(.init(step: .connect, passed: false, seconds: Self.seconds(clock.now - connectStarted)))
            return ConnectionTestReport(steps: steps, error: await tunnel.close(after: error))
        }

        let pingStarted = clock.now
        let alive = await connection.ping()
        steps.append(.init(step: .ping, passed: alive, seconds: Self.seconds(clock.now - pingStarted)))
        await connection.close()
        await tunnel?.close()
        var report = ConnectionTestReport(steps: steps, errorMessage: alive ? nil : "Connection opened but ping failed")
        report.knownServer = met.recognition?.known
        return report
    }

    public func disconnect() {
        // Access to the files stays open until the closes below finish.
        let tokens = fileAccessTokens
        cancelRunningWork(on: session)
        if let old = session {
            stopGraphWork(sessionID: old.id, profileID: activeProfileID)
            // An open manual transaction is rolled back before the socket
            // closes. Work that still waits must not start in between. While
            // a scope runs the rollback is refused, and closing the
            // connection makes the server undo both.
            let tx = transaction
            old.gate.endWaits()
            Task {
                if tx.isActive { _ = await tx.rollback(session: old) }
                await closeConnection(of: old.id)
                withExtendedLifetime(tokens) {}
            }
        }
        if let old = dataSourceSession {
            Task {
                await old.connection.close()
                await old.tunnel?.close()
                withExtendedLifetime(tokens) {}
            }
        }
        if let old = keyValueSession {
            Task {
                await old.connection.close()
                await old.tunnel?.close()
                withExtendedLifetime(tokens) {}
            }
        }
        changeSession(to: nil)
        dataSourceSession = nil
        keyValueSession = nil
        sshConversation.cancel()
        forgetTunnel()
        fileAccessTokens = []
        catalog = nil
        transaction = TransactionController()
        objects = []
        listedDatabase = nil
        collections = []
        dropTabs()
        activeProfileID = nil
        selectedObjectID = nil
        selectedCollectionID = nil
    }

    /// Re-reads the object list, then refreshes the stored schema graph off
    /// the UI path. `harvestReason` says who is waiting for the graph: a
    /// refresh requested from the UI, or one after a statement of this
    /// workspace changed the schema.
    public func refreshObjects(harvestReason: HarvestReason = .userAction) async throws {
        _ = try await listObjectsAndStartPass(harvestReason: harvestReason, routines: harvestReason == .ownDDL ? .changed : .opened)
    }

    /// The pass runs in the task it returns, which says whether it completed.
    /// Nil without a connection that lists objects.
    private func listObjectsAndStartPass(
        harvestReason: HarvestReason, routines: RoutineReadingReason
    ) async throws -> Task<Bool, Never>? {
        guard let catalog else { return nil }
        if harvestReason == .ownDDL {
            noteOwnSchemaChange()
            if transaction.isActive { schemaAwaitsCommit = true }
        }
        do {
            try await readObjects(of: catalog)
        } catch {
            checkForLostDatabase()
            throw error
        }
        // Never blocks or fails the refresh.
        let pass = Task { await harvestGraph(reason: harvestReason, routines: routines) }
        Task { await generateDailyReview(after: pass) }
        return pass
    }

    /// The digest is made from everything that a refresh reads: the schema,
    /// the rules that come after it, and the statistics. After a pass that did
    /// not complete there is none: the stored schema can be weeks old, and the
    /// digest would stand for today.
    private func generateDailyReview(after pass: Task<Bool, Never>) async {
        guard await pass.value else { return }
        if let profileID = schemaProfileID { await harvestCoordinator?.waitUntilIdle(profileID: profileID) }
        await statisticsRefresh?.value
        await maybeGenerateDailyReview()
    }

    /// Whether some window reads the schema of the profile, its rules or its
    /// statistics.
    func isBeingRead(_ profileID: UUID) async -> Bool {
        for window in windowsOnTheStore where window.schemaProfileID == profileID {
            if window.graphHarvests > 0 || window.statisticsRefresh != nil { return true }
            if await window.harvestCoordinator?.isIdle(profileID: profileID) == false { return true }
        }
        return false
    }

    private func readObjects(of catalog: SchemaCatalog) async throws {
        let listed = try await catalog.objects(forceRefresh: true)
        let database = await catalog.listedDatabase
        let isProfileDatabase = await catalog.listsProfileDatabase
        guard self.catalog === catalog else { return }
        noteDatabase(listed: database, isEmpty: listed.isEmpty)
        let before = Set(database == listedDatabase ? objects : [])
        if database != listedDatabase {
            // Columns kept for completion belong to the other database.
            for case .editor(let document) in tabs {
                document.tableDetails = [:]
                document.columnsByTable = [:]
            }
        }
        objects = listed
        listedDatabase = database
        listsProfileDatabase = isProfileDatabase
        readGivenNames()
        refreshSavedDiagrams()
        tellObjectTabs(listedBefore: before)
    }

    /// Lists the objects again when the connection is in another database
    /// than the one listed. The stored schema stays as it is: it is of the
    /// profile's database and read on a connection of its own.
    func refreshAfterDatabaseChange() {
        guard let catalog else { return }
        Task {
            guard await catalog.hasMoved() else { return }
            try? await readObjects(of: catalog)
        }
    }

    /// Nothing is read on a production connection, also when the open one was
    /// marked as production just now.
    var isSchemaReadOff: Bool { session?.isProduction == true || isProductionSession }

    /// What the screens that work from the stored schema say about it.
    public var schemaStatus: StoredSchemaStatus {
        guard let session else {
            let isOther = dataSourceSession != nil || keyValueSession != nil
            return StoredSchemaStatus(connection: isOther ? .notCovered : .notOpen, state: nil)
        }
        guard session.profileID != nil else { return StoredSchemaStatus(connection: .unsaved, state: nil) }
        guard schemaProfileID != nil else { return StoredSchemaStatus(connection: .otherDatabase, state: nil) }
        return StoredSchemaStatus(
            connection: isSchemaReadOff ? .production : .saved(hasSchemas: !availableSchemas.isEmpty),
            state: storedSchema, isReading: schemaReads[session.id, default: 0] > 0
        )
    }

    /// What a screen that works from the stored schema says about it and can
    /// do, for `StoredSchemaFrame`.
    public var schemaPanel: StoredSchemaPanel {
        StoredSchemaPanel(status: schemaStatus) { [weak self] action in
            guard let self else { return }
            switch action {
            case .read: Task { await self.harvestGraphNow() }
            case .chooseSchemas: self.schemaScope = self.schemaProfileID.flatMap(self.schemaScopeModel)
            case .deleteCopy: Task { await self.deleteStoredSchema() }
            }
        }
    }

    /// Reads what is stored again, for a screen that opens: another window
    /// can have read the schema since.
    func reloadSchemaStatus() async {
        guard let profileID = schemaProfileID, let store else { return }
        let state = await storedGraphState(profileID: profileID)
        let place = graphPlace
        let readAt = try? await offMainActor { try store.schemaStatsReadAt(profileID: profileID) }
        let failedAt = try? await offMainActor { try place.flatMap { try store.statisticsFailure(profileID: profileID, place: $0) }?.at }
        guard schemaProfileID == profileID else { return }
        let isOther = storedSchema != state
        if isOther { storedSchema = state }
        if statisticsReadAt != readAt { statisticsReadAt = readAt }
        if graphPlace == place, statisticsFailedAt != failedAt { statisticsFailedAt = failedAt }
        if isOther { await compareKeptChecks() }
    }

    /// Every window on this connection shows the new numbers, or that there are
    /// none. The full graph carries them, so one loaded before is stale.
    private func noteStatisticsRead(profileID: UUID, replaced: Bool) async {
        for workspace in windowsOnTheStore where workspace.schemaProfileID == profileID {
            if replaced { workspace.loadedGraphs = [:] }
            await workspace.reloadSchemaStatus()
        }
    }

    /// Deletes the stored schema of a connection that is no longer read, with
    /// its history.
    func deleteStoredSchema() async {
        guard isSchemaReadOff, let profileID = schemaProfileID, let store else { return }
        await harvestCoordinator?.cancel(profileID: profileID)
        await routineHarvest?.cancel(profileID: profileID)
        do {
            try await Task.detached(priority: .userInitiated) { try store.deleteSchemaGraph(profileID: profileID) }.value
        } catch {
            quickActionError = error.localizedDescription
        }
        await publishGraphChange(profileID: profileID)
    }

    /// Brings the active saved profile's stored schema up to date through the
    /// harvest coordinator, which reads the catalog off the main actor on the
    /// session's metadata connection. Metadata only. A no-op without the
    /// Intelligence entitlement, on a production profile or a profileless
    /// quick-open, and a failed pass never surfaces to the session.
    ///
    /// A pass that changed the schema publishes `graphChangedAt`. One that
    /// completed starts an embedding drain for any queued names, since a drain
    /// cut short by a closed connection or by quitting resumes only here, and,
    /// after a user action, a statistics refresh.
    public func harvestGraphNow(reason: HarvestReason = .userAction) async { _ = await harvestGraph(reason: reason) }

    /// Whether the pass completed, with or without a change, and its session is
    /// still open. The routines are read after it, and not waited for.
    func harvestGraph(reason: HarvestReason, routines: RoutineReadingReason = .opened) async -> Bool {
        guard intelligenceEntitled, !isClosed, let session, !isSchemaReadOff, let profileID = schemaProfileID,
              let harvestCoordinator else { return false }
        graphHarvests += 1
        defer { graphHarvests -= 1 }
        schemaReads[session.id, default: 0] += 1
        schemaPassAskedAt = Date()
        let outcome = await harvestCoordinator.request(reason, for: profileID, place: graphPlace)
        // What this reading found can have been done by statements that were
        // not logged.
        if !session.recordHistory, let store { await Self.noteHistoryGap(of: profileID, in: store) }
        await reloadSchemaStatus()
        schemaReads[session.id] = schemaReads[session.id].flatMap { $0 > 1 ? $0 - 1 : nil }
        // The session or the window may have closed while the pass ran; its
        // work stopped then.
        guard !isClosed, self.session?.id == session.id else { return false }
        lastPassOutcome = outcome
        await noteSchemaCheck(outcome, session: session, profileID: profileID)
        guard !isClosed, self.session?.id == session.id else { return false }
        readRoutines(routines, after: outcome)
        switch outcome {
        case .updated, .unchanged:
            if case .updated = outcome {
                await publishGraphChange(profileID: profileID)
            } else if let state = await storedGraphState(profileID: profileID) {
                // A pass over an unchanged catalog writes no change time, but a
                // scope saved meanwhile can have moved the hint.
                noteSchemaScopeHint(state, profileID: profileID)
            }
            guard self.session?.id == session.id else { return false }
            drainSchemaEmbeddings(profileID: profileID)
            if reason == .userAction { refreshStatistics(session: session, profileID: profileID) }
            return true
        case .partial, .failed, .backingOff:
            // Rows such a pass wrote moved the stored schema's revision, which
            // the kept graph is keyed on.
            return false
        }
    }

    /// Remembers the last check of an earlier session before this session's
    /// first pass moves it: the changes recorded after it are the ones the
    /// line above the object list counts. Read before the object list, so no
    /// pass of this session can have run yet.
    private func beginSchemaCheck(for session: Session) async {
        (schemaCheck, isSchemaCheckWithoutRoutines, lastPassOutcome) = (nil, false, nil)
        schemaBaseline = nil
        isSchemaChangeOpen = false
        await reloadSchemaBaseline()
        guard intelligenceEntitled, schemaProfileID != nil, store != nil, harvestCoordinator != nil else { return }
        await reloadSchemaStatus()
        if session.isProduction {
            schemaCheck = .notChecked(.production)
            return
        }
        schemaBaseline = (session.id, storedSchema?.checkedAt)
    }

    private func noteOwnSchemaChange() {
        changedSchemaAt = Date()
        isSchemaChangeOpen = transaction.isActive
    }

    /// Whether a check of the stored schema was made on the server of this
    /// session, and after the last change of the schema from this window. The
    /// store does not say where a schema was read, so one from before the
    /// session can be that of another server.
    func isCheckOfNow(_ checkedAt: Date) -> Bool {
        guard let session, let baseline = schemaBaseline, baseline.sessionID == session.id, !isSchemaChangeOpen else { return false }
        // A date is stored in milliseconds.
        return checkedAt > (baseline.checkedAt ?? .distantPast) && checkedAt.addingTimeInterval(0.001) >= (changedSchemaAt ?? .distantPast)
    }

    /// Says what a pass of this session found. A pass that did not complete
    /// reads as not checked with its cause, never as a schema without
    /// changes, and so does a stored schema that cannot be read.
    private func noteSchemaCheck(_ outcome: HarvestOutcome, session: Session, profileID: UUID) async {
        guard let store, let baseline = schemaBaseline, baseline.sessionID == session.id else { return }
        schemaCheckTurns.begun += 1
        let since = baseline.checkedAt, turn = schemaCheckTurns.begun
        let note: SchemaCheckNote = await Task.detached(priority: .userInitiated) {
            let reader = GraphReader(store: store)
            do {
                let state = try reader.state(profileID: profileID)
                switch outcome {
                case let .failed(code):
                    return .notChecked(.failed(code))
                case .partial, .backingOff:
                    return .notChecked(.failed(state.lastErrorCode.flatMap(HarvestErrorCode.init(rawValue:))))
                case .updated, .unchanged:
                    guard state.checkedAt != nil else { return .notChecked(.failed(nil)) }
                    guard let since else { return .recorded }
                    let recorded = try reader.changeMarks(profileID: profileID)
                    // The history a sample came with ends in a check that
                    // nobody made, so the first one after it has nothing
                    // to be compared with.
                    if let written = SampleDatabase.seededHistoryEnd(of: recorded), since < written { return .recorded }
                    let marks = recorded.filter { $0.at > since }
                    guard let firstChangeID = marks.last?.id else { return .unchanged(since: since) }
                    let count = marks.reduce(0) { $0 + $1.itemCount + $1.routineCount }
                    return .changed(count: count, since: since, firstChangeID: firstChangeID)
                }
            } catch {
                return .notChecked(.failed(nil))
            }
        }.value
        let isWithoutRoutines = await leavesOutRoutines(note, of: session, profileID: profileID)
        // One that began later has read what is stored now.
        guard self.session?.id == session.id, turn > schemaCheckTurns.shown else { return }
        schemaCheckTurns.shown = turn
        (schemaCheck, isSchemaCheckWithoutRoutines) = (note, isWithoutRoutines)
    }

    /// Whether no routines were read since this window last asked for a pass,
    /// or that reading failed.
    private func leavesOutRoutines(_ note: SchemaCheckNote, of session: Session, profileID: UUID) async -> Bool {
        guard let store, session.connection.introspector is any RoutineReading else { return false }
        let read = try? await Task.detached(priority: .userInitiated) { () throws -> (at: Date?, isCounted: Bool) in
            let readAt = try store.schemaGraphState(profileID: profileID)?.routinesCheckedAt
            guard case let .changed(_, since, _) = note else { return (readAt, false) }
            let marks = try GraphReader(store: store).changeMarks(profileID: profileID)
            return (readAt, marks.contains { $0.at > since && $0.routineCount > 0 })
        }.value
        guard let read else { return true }
        // Changes of routines in the count were found by reading them, in this
        // window or in another one.
        if read.isCounted { return false }
        // A date is stored in milliseconds.
        return hasFailedToReadRoutines || (read.at ?? .distantPast).addingTimeInterval(0.001) < schemaPassAskedAt
    }

    /// Opens the schema history at one recorded change.
    public func openSchemaHistory(at changeID: Int64) {
        openTool(.timeline)
        (timelineObject, routineOfHistory) = (nil, nil)
        timelineStartSerial += 1
        timelineStart = TimelineStart(changeID: changeID, serial: timelineStartSerial)
    }

    /// Whether the history can be that of `object`. It is recorded for saved
    /// connections, in the profile's own database. After a `USE` a list of
    /// names without their database holds other tables of the same names.
    func canHaveHistory(_ object: SchemaObject) -> Bool {
        intelligenceEntitled && session?.profileID != nil && databaseWorkspaceTarget == nil && isOfProfileDatabase(object)
    }

    func isOfProfileDatabase(_ object: SchemaObject) -> Bool { object.catalog == nil || listsProfileDatabase }

    /// Opens the schema history of one table or view.
    func openSchemaHistory(of object: SchemaObject) {
        openTool(.timeline)
        (timelineObject, routineOfHistory) = (SchemaObjectKey(object), nil)
    }

    /// Reads the profile's change time and hint off the main actor and
    /// publishes them, dropping a graph cached under the previous change time.
    /// The other windows on the profile hear of the change too: a table that
    /// was only dropped has no rules or statistics that would tell them.
    private func publishGraphChange(profileID: UUID) async {
        let state = await storedGraphState(profileID: profileID)
        if schemaProfileID == profileID {
            let isOther = storedSchema != state
            loadedGraphs = [:]
            storedSchema = state
            graphChangedAt = state?.changedAt
            if let state { noteSchemaScopeHint(state, profileID: profileID) }
            if isOther { await compareKeptChecks() }
        }
        // After this one, in which the person works.
        for other in windowsOnTheStore where other !== self && other.schemaProfileID == profileID { await other.reloadSchemaStatus() }
    }

    private func storedGraphState(profileID: UUID) async -> GraphReader.State? {
        guard let store else { return nil }
        return await Task.detached(priority: .userInitiated) {
            try? GraphReader(store: store).state(profileID: profileID)
        }.value
    }

    private func noteSchemaScopeHint(_ state: GraphReader.State, profileID: UUID) {
        if state.hint == "selectSchemas" {
            profilesNeedingSchemaScope.insert(profileID)
        } else {
            profilesNeedingSchemaScope.remove(profileID)
        }
    }

    /// Consent is asked again before every batch, so a connection whose AI is
    /// switched off, or which moves to the on-device model, stops sending
    /// names at the next batch even if nothing cancels the drain. The
    /// transport is built once per drain.
    private func drainSchemaEmbeddings(profileID: UUID) {
        guard let store else { return }
        embeddingDrains.start(
            profileID: profileID, owner: workspaceID,
            allowed: { [weak self] in self?.schemaEmbeddingAllowed?(profileID) ?? false },
            indexer: { [weak self] in
                guard let made = self?.makeSchemaEmbeddingTransport?() else { return nil }
                return DrainIndexer(SchemaEmbeddingIndexer(store: store, transport: made.transport), release: made.release)
            }
        )
    }

    /// Something that decides whether the profile's names may be embedded
    /// changed. The drain in progress stops at once, whichever window started
    /// it, and when the names may now be embedded a new one starts: a search
    /// embeds only a bounded number of names as it runs, so names queued
    /// while embedding was not allowed would otherwise wait for the next
    /// completed pass.
    public func schemaEmbeddingConsentChanged(profileID: UUID) {
        embeddingDrains.cancel(profileID: profileID)
        guard intelligenceEntitled, !isClosed, schemaEmbeddingAllowed?(profileID) == true else { return }
        drainSchemaEmbeddings(profileID: profileID)
    }

    /// Statistics take a coordinator slot at the lowest priority but one and
    /// read through the metadata connection. The task is cancelled when the
    /// session closes, which is the only way to stop a refresh.
    private func refreshStatistics(session: Session, profileID: UUID) {
        guard statisticsRefresh == nil, let store, let harvestCoordinator else { return }
        let connections = metadataConnections
        let place = graphPlace
        statisticsRefresh = Task { [weak self] in
            let selected = try? GraphReader(store: store).state(profileID: profileID).selectedSchemas
            let scope = selected.flatMap { $0 }.map(SchemaScope.schemas) ?? .allUserSchemas
            var replaced = false
            // Cancelled with its session: asking for the connection now would
            // reopen one for a session that is closing.
            if !Task.isCancelled, let connection = try? await connections.connection(for: session) {
                replaced = await harvestCoordinator.requestStatistics(
                    for: profileID, place: place, connection: connection, driver: session.config.driver, scope: scope
                )
            }
            guard !Task.isCancelled else { return }
            self?.statisticsRefresh = nil
            await self?.noteStatisticsRead(profileID: profileID, replaced: replaced)
        }
    }

    /// What the open "Schemas to Index" sheet shows, nil while it is closed.
    var schemaScope: SchemaScopeModel? {
        didSet { schemaScopeOrigin = detachedWindows.keyTabID }
    }
    /// The tab in a window of its own in which the sheet was asked for.
    private var schemaScopeOrigin: String?
    /// The tab whose window shows the sheet, or nil for the main one, which
    /// can be behind the window of that tab.
    var schemaScopePlace: String? { schemaScopeOrigin.flatMap { detachedTabIDs.contains($0) ? $0 : nil } }

    /// The schema scope sheet's model for a saved profile, or nil without a
    /// store. Saving stops the profile's passes first; for the active profile
    /// it then publishes the new change time and runs a pass over the new
    /// scope, while another profile picks the scope up when it next connects.
    func schemaScopeModel(profileID: UUID) -> SchemaScopeModel? {
        guard let store else { return nil }
        let coordinator = harvestCoordinator
        return SchemaScopeModel(
            profileID: profileID, store: store, place: schemaProfileID == profileID ? graphPlace : nil,
            stopPasses: { await coordinator?.cancel(profileID: profileID) },
            didSave: { [weak self] in await self?.schemaScopeSaved(profileID: profileID) }
        )
    }

    private func schemaScopeSaved(profileID: UUID) async {
        guard schemaProfileID == profileID else { return }
        await publishGraphChange(profileID: profileID)
        // Those of a schema that was just added are not known, however lately
        // the others were read.
        _ = await harvestGraph(reason: .userAction, routines: .changed)
    }

    /// Before a connection of another family opens.
    private func closeOpenConnection() async {
        cancelRunningWork(on: session)
        if let old = session {
            stopGraphWork(sessionID: old.id, profileID: activeProfileID)
            await closeConnection(of: old.id)
        }
        if let old = dataSourceSession {
            await old.connection.close()
            await old.tunnel?.close()
        }
        if let old = keyValueSession {
            await old.connection.close()
            await old.tunnel?.close()
        }
        changeSession(to: nil)
        dataSourceSession = nil
        keyValueSession = nil
        dropTabs()
    }

    /// Closes a session's own connection, then drops what the tracker recorded
    /// of it. Not earlier: the transaction controller reads there whether a
    /// transaction is left to roll back, and that rollback runs through
    /// `QueryService`, which would record the session again.
    private func closeConnection(of sessionID: UUID) async {
        await connectionManager.close(sessionID)
        SessionStateTracker.shared.forget(sessionID: sessionID)
    }

    /// Stops the work tied to a session that is closing: its graph passes,
    /// statistics refresh and embedding drain, and its metadata, read-only
    /// and plan connections.
    /// The closes run detached because closing waits for a connection that
    /// may still be opening, which must not hold the main actor.
    private func stopGraphWork(sessionID: UUID, profileID: UUID?) {
        (graphSession, graphPlace) = (nil, nil)
        if let profileID { leftGraphProfiles.insert(profileID) }
        statisticsRefresh?.cancel()
        statisticsRefresh = nil
        dropLoadedGraphs()
        tableFindings = nil
        productionCheck.forget()
        productionRoutines.forget()
        usersModel.review.forget()
        routinesModel.forgetHits()
        graphChangedAt = nil
        (storedSchema, statisticsReadAt, statisticsFailedAt) = (nil, nil, nil)
        (schemaCheck, isSchemaCheckWithoutRoutines, lastPassOutcome) = (nil, false, nil)
        schemaBaseline = nil
        (pinnedSchema, isBaselineUnreadable, schemaDrifts) = (nil, false, [])
        timelineStart = nil
        timelineObject = nil
        if let profileID { embeddingDrains.cancel(profileID: profileID, ownedBy: workspaceID) }
        let coordinator = harvestCoordinator
        let connections = metadataConnections
        let monitor = monitorConnections
        let accounts = accountConnections
        closeDiagramLoaders()
        let diagrams = diagramConnections
        let details = objectConnections
        let routines = closeRoutines(of: sessionID)
        let readOnly = readOnlyConnections
        let plans = planRouter
        closingGraphWork = Task.detached {
            // Started first and awaited last: an automatic run must stop
            // getting the read-only connection now, not once the passes and
            // the catalog connection have stopped.
            async let readOnlyClosed: Void = readOnly.close(sessionID: sessionID)
            async let plansClosed: Void = plans.close(sessionID: sessionID)
            if let profileID { await coordinator?.cancel(profileID: profileID) }
            await connections.close(sessionID: sessionID)
            await monitor.close(sessionID: sessionID)
            await accounts.close(sessionID: sessionID)
            await diagrams.close(sessionID: sessionID)
            await details.close(sessionID: sessionID)
            await routines.value
            await readOnlyClosed
            await plansClosed
        }
    }

    /// Generates and persists a Daily Review digest if due, on a fixed
    /// cadence the app defines. It runs only while the app is open and a
    /// profile refreshes, never in the background. Best-effort, never
    /// surfaces an error to the session.
    ///
    /// Without a report of findings, as on production and before the schema was
    /// read, nothing is stored, and neither where the account sees no table:
    /// three zeros would read as a database in which nothing was found. While
    /// the schema or its statistics are being read nothing is stored either: a
    /// digest of what was there before would stand for the whole day.
    ///
    /// When the plan probes were skipped for a reason that lasts (no EXPLAIN),
    /// the digest is stored with the findings and the reason. When they were
    /// skipped only because the session holds a transaction or other session
    /// state, or because no separate connection could be had for the plans,
    /// nothing is stored: a stored digest is not due again for 20 hours, so the
    /// full one would be lost for the day, while storing nothing lets the next
    /// refresh try again.
    ///
    /// Returns why there is no digest of today, or nil when there is one.
    @discardableResult
    public func maybeGenerateDailyReview(now: Date = Date()) async -> DailyReviewAbsence? {
        if isSchemaReadOff { return .production }
        guard intelligenceEntitled, let profileID = schemaProfileID, let store else { return .notForThisConnection } // license tier gate
        guard let place = graphPlace else { return .notForThisConnection }
        if latestDailyReview(now: now) != nil { return nil }
        // Checked before the analysis too, so a refresh inside a transaction
        // does not run the checks only to store nothing.
        if let session, case let .skip(reason) = probeDecision(for: session), reason.isTransient { return .plansNotPossible }
        if await isBeingRead(profileID) { return .beingRead }
        guard let report = try? await findings() else { return .schemaNotRead }
        guard !report.isWithoutTables else { return .noTables }
        let queries = await recentQueryInsights()
        guard schemaProfileID == profileID, graphPlace == place else { return .schemaNotRead }
        guard queries.workloadSkipped?.isTransient != true else { return .plansNotPossible }
        let summary = DailyReviewBuilder.summarize(report, queries: queries.insights, workloadSkipped: queries.workloadSkipped)
        try? store.saveDailyReview(DailyReviewRecord(
            profileID: profileID, generatedAt: now, summaryJSON: DailyReviewBuilder.encode(summary), place: place
        ))
        return nil
    }

    /// The Daily Review digest of the active profile, decoded. Nil when there is
    /// none or a new one is due, since an old one is not that of today, when it
    /// is of another server or database, and on production, where nothing keeps
    /// it up to date.
    public func latestDailyReview(now: Date = Date()) -> DailyReviewSummary? {
        guard !isSchemaReadOff, let profileID = schemaProfileID, let place = graphPlace, let store,
              let record = try? store.latestDailyReview(profileID: profileID, place: place) else { return nil }
        return DailyReviewBuilder.current(record, now: now)
    }

    /// The `graph_query` and `get_stats` executor for the AI panel, or nil
    /// without a store and on another database than the stored schema's. It
    /// reads the stored schema through `GraphReader`, the store the harvest
    /// writes and the workspace's graph views read too.
    public func graphExecutor(profileID: UUID) -> (any AIToolExecutor)? {
        guard databaseWorkspaceTarget == nil else { return nil }
        return store.map { GraphToolExecutor(reader: GraphReader(store: $0), profileID: profileID) }
    }

    /// Whether a plan probe may be sent on `session` now. A session this
    /// workspace no longer shows is skipped: the transaction toolbar
    /// describes the current session, not that one.
    func probeDecision(for session: Session) -> ProbeDecision {
        guard self.session?.id == session.id else { return .skip(.sessionHoldsHiddenState) }
        return PlanProbePolicy.decide(ProbeInput(
            driver: session.config.driver,
            profileID: session.profileID,
            isProduction: session.isProduction,
            explainSupported: session.capabilities.explain,
            sessionState: SessionStateTracker.shared.state(for: session.id),
            manualTransactionActive: transaction.isActive
        ))
    }

    /// Records that the user dismissed an insight — it won't be shown again
    /// by `recentQueryInsights()`.
    public func recordInsightDismissed(_ insightID: String) {
        guard let profileID = activeProfileID else { return }
        try? store?.recordRecommendationFeedback(
            RecommendationFeedbackRecord(profileID: profileID, insightID: feedbackID(of: insightID), action: .dismissed, ts: Date())
        )
    }

    /// Undoes `recordInsightDismissed`.
    func takeBackInsightDismissal(_ insightID: String) {
        guard let profileID = activeProfileID else { return }
        try? store?.deleteRecommendationFeedback(profileID: profileID, insightIDs: [feedbackID(of: insightID)])
    }

    /// Opens the table or view that a finding, the graph or an answer of the
    /// assistant names, or says why it cannot. Asked for in a tab with a window
    /// of its own, both happen there, since the main window can be closed.
    /// - Parameter column: what it is asked for. The details of the table open
    ///   instead of its rows, with this column in sight and marked. One that the
    ///   table does not have any more is passed over.
    public func reveal(_ key: SchemaObjectKey, column: String? = nil) {
        open(from: detachedWindows.keyTabID ?? "") { show(key, column: column) }
    }

    private func show(_ key: SchemaObjectKey, column: String?) {
        func open(_ object: SchemaObject) {
            if let column { showObject(object, at: .overview, column: column) } else { select(object) }
        }
        let named = objects.filter { $0.name == key.name && isOfProfileDatabase($0) }
        if let object = named.first(where: { $0.database == key.database }) {
            open(object)
        } else if key.database == nil, let object = named.first {
            // A query plan names its table without the schema.
            if named.count == 1 { open(object) } else {
                quickActionError = L("\(named.count) schemas have a table named “\(key.name)”, and the finding does not say which one it is about. Open it in the sidebar.")
            }
        } else {
            quickActionError = L("“\(key.qualifiedName)” is not in this database any more, or the sidebar lists another database now. Refresh the schema to look again.")
        }
    }

    /// Reveals the one table or view Graph Explorer shows, not another of
    /// the same name.
    func revealObject(_ object: GraphObject) {
        if let listed = listedObject(object.key) { select(listed) }
    }

    /// The ids of those of `shown` that `revealObject` finds.
    func listedObjects(among shown: [GraphObject]) -> Set<String> {
        let listed = Set(objects.filter(isOfProfileDatabase).map(SchemaObjectKey.init))
        return Set(shown.filter { listed.contains($0.key) }.map(\.id))
    }

    /// The tables and views of the active profile's stored schema, for the
    /// Graph Explorer picker, collected off the main actor.
    public func graphObjects() async -> [GraphObject] {
        guard let graph = await latestGraph(.tables) else { return [] }
        return await Task.detached(priority: .userInitiated) { GraphObject.all(in: graph) }.value
    }

    /// What one table or view depends on, what depends on it directly, and
    /// its full blast radius (transitive reverse reachability). Nil when the
    /// stored schema no longer has it. Computed off the main actor.
    public func graphOverview(of id: String) async -> TableGraphOverview? {
        guard let graph = await latestGraph(.tables) else { return nil }
        return await Task.detached(priority: .userInitiated) { TableGraphOverview(of: id, in: graph) }.value
    }

    /// The stored rules of a table or view of the graph; nil when they have
    /// not been read.
    func storedRules(ofNode id: String) async -> TableRules? {
        guard let profileID = schemaProfileID, let store, let node = await latestGraph(.tables)?.nodes[id] else { return nil }
        return await Task.detached(priority: .userInitiated) {
            try? GraphReader(store: store).rules(profileID: profileID, of: TableRef(database: node.database, name: node.name))
        }.value
    }

 /// Quantified impact of a hypothetical change to `table`
 /// recent, actually-executed queries (history) that
    /// touch it or anything in its blast radius, ranked by call frequency.
    /// Complements `graphOverview`'s pure topology with real workload
    /// evidence. `nil` only when the feature itself is unavailable (no
    /// entitlement, nothing harvested yet) — an unmatched table name or no
    /// matching queries still returns a real, simply-empty `Report`
    /// (`ImpactSimulator.simulate`'s own fallback). Without the Intelligence
    /// entitlement it is nil. The simulation runs off the main actor.
    public func simulateImpact(_ table: String) async -> ImpactSimulator.Report? {
        await simulateImpact { graph in
            graph.nodes.values.first { $0.kind == .table && $0.name == table }?.id ?? ""
        }
    }

    /// As `simulateImpact(_:)` for the table or view with one node id.
    func simulateImpact(ofNode id: String) async -> ImpactSimulator.Report? { await simulateImpact { _ in id } }

    private func simulateImpact(
        of nodeID: @escaping @Sendable (SchemaGraph) -> String
    ) async -> ImpactSimulator.Report? {
        // Read before the graph loads: the workspace can disconnect or change
        // its connection meanwhile.
        guard intelligenceEntitled, let profileID = schemaProfileID, let graph = await latestGraph(.tables) else { return nil }
        let workload = (try? store?.history(for: .profile(profileID), in: workloadDatabase))?
            .filter { $0.status == "success" }.map(\.sql) ?? []
        return await Task.detached(priority: .userInitiated) {
            ImpactSimulator.simulate(changing: nodeID(graph), in: graph, workload: workload)
        }.value
    }

    /// Saves the finished run of `sql` as a Query Replay snapshot, on the
    /// user's request ("Save for Replay"); the automatic `query_history` log
    /// is separate. The snapshot holds the time that run measured, and the
    /// plan of the statement where one can be had. `rowLimit` is the
    /// automatic row limit of the run, nil when it had none.
    ///
    /// The session's own connection is sent nothing, and a write is never run
    /// again: PostgreSQL's `EXPLAIN ANALYZE` carries out an `INSERT`,
    /// `UPDATE` or `DELETE` it is given
    /// (https://www.postgresql.org/docs/current/sql-explain.html).
    /// `PlanRouter.captureAside` states which connection makes the plan and
    /// when it is measured.
    public func saveQueryReplay(
        sql: String, durationMS: Double, origin: EditorResult.Origin, rowLimit: Int? = nil,
        database: StatementDatabase, note: String? = nil
    ) async -> ReplaySaveOutcome {
        let (session, connections) = (session, metadataConnections)
        return await Self.saveQueryReplay(
            sql: sql, durationMS: durationMS, origin: origin, rowLimit: rowLimit, database: database, note: note,
            entitled: intelligenceEntitled, session: session, router: planRouter, profileID: activeProfileID,
            store: store, ownDatabase: databaseWorkspaceTarget == nil ? nil : .unknown,
            isSameDatabase: { name, other in
                // Asked on another connection, so that the user's session is
                // sent nothing.
                guard let session, let side = (try? await connections.connection(for: session)) as? any DatabaseSwitching else {
                    return false
                }
                return await side.isSameDatabase(name, other)
            }
        )
    }

    /// The save itself, given the workspace state it depends on as it was
    /// when the button was pressed: the workspace can connect elsewhere while
    /// the plan is made. The plan may take `planBound`; the run is stored
    /// without one after that, as after any other failure to get it.
    /// `ownDatabase` is nil where the session opened in it.
    static func saveQueryReplay(
        sql: String, durationMS: Double, origin: EditorResult.Origin, rowLimit: Int?, database: StatementDatabase,
        note: String? = nil,
        entitled: Bool, session: Session?, router: PlanRouter, profileID: UUID?, store: BerryStore?,
        planBound: Duration = ReplayPlanCapture.bound, ownDatabase: StatementDatabase? = nil,
        isSameDatabase: (String, String) async -> Bool = { $0 == $1 }
    ) async -> ReplaySaveOutcome {
        guard origin == .run else { return .notSaved(.snapshotResult) }
        guard entitled else { return .notSaved(.featureUnavailable) }
        guard let profileID else { return .notSaved(.noProfile) }
        guard let store else { return .notSaved(.noStore) }
        // The snapshot stays in the store, so it holds no password, and
        // neither does its hash, which can be searched for a short one.
        let stored = SQLSecretRedactor.redact(sql, driver: session?.config.driver)
        let plan = await ReplayPlanCapture.plan(
            of: sql, holdsPassword: stored != sql, durationMS: durationMS, rowLimit: rowLimit,
            on: session, through: router, within: planBound
        )
        let hash = QueryReplayRecord.hash(of: stored)
        let snapshot = QueryReplaySnapshotRecord(
            profileID: profileID, queryHash: hash, sql: stored, ts: Date(), durationMS: durationMS,
            planKind: plan.kind, databaseName: database.name, isDatabaseKnown: database != .unknown,
            keptPlan: plan.text, note: note
        )
        do {
            // Read before the insert, so the newest stored snapshot is the
            // previous one. A failed read stops the save: reporting a save
            // with nothing to compare would claim a first save.
            let runs = try store.queryReplaySnapshots(profileID: profileID, queryHash: hash).filter { !$0.isPlanOnly }
            let previous = await Self.previousRun(
                in: database, among: runs, ownDatabase: ownDatabase ?? session?.openedIn ?? .unknown,
                isSameDatabase: isSameDatabase
            )
            try store.saveQueryReplaySnapshot(snapshot)
            return .saved(
                comparison: previous.map { QueryReplayComparator.compare(earlier: $0, later: snapshot) },
                plan: plan.status
            )
        } catch {
            return .failed(message: error.localizedDescription)
        }
    }

    /// The newest of `snapshots`, which are newest first, that ran in
    /// `database`. One of an earlier version does not say where it ran, and
    /// counts as one of `ownDatabase`, the one the connection opens in.
    static func previousRun(
        in database: StatementDatabase, among snapshots: [QueryReplaySnapshotRecord], ownDatabase: StatementDatabase,
        isSameDatabase: (String, String) async -> Bool
    ) async -> QueryReplaySnapshotRecord? {
        // One answer for each other spelling of the name.
        var answers: [String: Bool] = [:]
        for snapshot in snapshots {
            let other: StatementDatabase = switch snapshot.isDatabaseKnown {
            case nil: ownDatabase
            case false?: .unknown
            case true?: snapshot.databaseName.map(StatementDatabase.named) ?? .none
            }
            switch (database, other) {
            case (.none, .none): return snapshot
            case let (.named(name), .named(otherName)):
                if name == otherName { return snapshot }
                guard name.caseInsensitiveCompare(otherName) == .orderedSame else { continue }
                if answers[otherName] == nil { answers[otherName] = await isSameDatabase(name, otherName) }
                if answers[otherName] == true { return snapshot }
            default: continue
            }
        }
        return nil
    }

    /// The active profile's current graph, or nil when nothing is harvested.
    /// It is read off the main actor, and while a graph view is open it is
    /// kept while the stored schema's revision stays where it was read, so
    /// the view's reads share one load. The revision moves with every
    /// committed write to the stored schema, including one from a pass that
    /// failed afterwards or from another window, which leave the change time
    /// as it was. A load already running at the same revision is joined.
    private func latestGraph(_ depth: GraphDepth = .full) async -> SchemaGraph? {
        guard let profileID = schemaProfileID, let store else { return nil }
        let revision = await storedGraphState(profileID: profileID)?.revision ?? 0
        guard activeProfileID == profileID else { return nil }
        let load: Task<SchemaGraph?, Never>
        if let kept = loadedGraphs[depth], kept.profileID == profileID, kept.revision == revision {
            load = kept.task
        } else {
            graphLoads += 1
            load = Task.detached(priority: .userInitiated) {
                let reader = GraphReader(store: store)
                return switch depth {
                case .tables: try? reader.tableGraph(profileID: profileID)
                case .full: try? reader.fullGraph(profileID: profileID, asOf: nil)
                }
            }
            if graphViewers > 0 { loadedGraphs[depth] = GraphLoad(profileID: profileID, revision: revision, task: load) }
        }
        guard let graph = await load.value else {
            // A failed read is not kept, so the next call tries again.
            if loadedGraphs[depth]?.task == load { loadedGraphs[depth] = nil }
            return nil
        }
        return graph.nodeCount > 0 ? graph : nil
    }

    /// Called by a view that shows the graph when it appears.
    public func openGraphView() {
        graphViewers += 1
    }

    /// Called by a view that shows the graph when it disappears; the
    /// cached graph is dropped once no such view is open.
    public func closeGraphView() {
        graphViewers = max(0, graphViewers - 1)
        if graphViewers == 0 { dropLoadedGraphs() }
    }

    private func dropLoadedGraphs() {
        loadedGraphs = [:]
        findingChecks = nil
        routineLoad = nil
    }

    /// The schema history's marks: the passes that changed the stored schema,
    /// newest first, each with what it added, changed and removed. A failed
    /// read is thrown, so the screen can say so instead of showing a history
    /// without changes. Of one `object`, only those that touched it.
    public func timelineSnapshots(of object: SchemaObjectKey? = nil) async throws -> [SchemaChangeRecord] {
        guard let profileID = schemaProfileID, let store else { return [] }
        return try await Task.detached(priority: .userInitiated) {
            try GraphReader(store: store).changeMarks(profileID: profileID, of: object)
        }.value
    }

    /// The tables and views to choose from for the history of one, also those
    /// that were removed.
    func recordedObjects() async throws -> [SchemaObjectKey] {
        guard let profileID = schemaProfileID, let store else { return [] }
        return try await Task.detached(priority: .userInitiated) {
            try GraphReader(store: store).recordedObjects(profileID: profileID)
        }.value
    }

    /// One page of what the recorded change `changeID` did, read off the main
    /// actor: `cursor` is nil for the first page, then the `next` of the page
    /// before, which is nil after the last one. Definitions are read, and
    /// compared, only for the entries of the page.
    public func timelineEntries(
        of changeID: Int64, only object: SchemaObjectKey? = nil, from cursor: String?
    ) async throws -> (entries: [GraphReader.ChangeEntry], next: String?) {
        guard let profileID = schemaProfileID, let store else { return ([], nil) }
        return try await Task.detached(priority: .userInitiated) {
            let page = try GraphReader(store: store).changes(
                profileID: profileID, of: changeID, only: object, from: cursor, limit: GraphReader.maximumPageSize
            )
            return (page.entries, page.nextSince)
        }.value
    }

    /// Whether statements of the open connection can be linked to changes of
    /// its schema: both have to be recorded.
    var linksSchemaChanges: Bool { intelligenceEntitled && schemaProfileID != nil && session?.recordHistory == true }

    /// The statements that can have made the change `mark`, of which
    /// `earlier` is the one recorded before.
    func schemaChangeOrigins(
        of mark: SchemaChangeRecord, after earlier: SchemaChangeRecord?
    ) async -> SchemaChangeOrigins.Reading? {
        guard let session, let profileID = schemaProfileID, let store else { return nil }
        guard session.recordHistory else { return .notLogged }
        let driver = session.config.driver
        let database = [.postgres, .sqlserver].contains(driver) ? session.openedIn.name : nil
        let after = mark.previousCheckAt ?? earlier?.at
        let until = mark.finishedAt ?? mark.at
        return try? await Task.detached(priority: .userInitiated) { () -> SchemaChangeOrigins.Reading in
            let found = try store.statements(profileID: profileID, from: after, through: until)
            var namesakes: [String: Int]?
            if try store.schemaGraphState(profileID: profileID)?.selectedSchemas == nil {
                let names = try store.recordedSchemaObjects(profileID: profileID).map { $0.name.lowercased() }
                namesakes = Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +)
            }
            return .known(SchemaChangeOrigins(
                after: after, until: until, isComplete: found.isComplete,
                statements: found.entries.map { SchemaChangeOrigins.Statement($0, driver: driver) }.filter { !$0.changes.isEmpty },
                place: SchemaChangeOrigins.Place(driver: driver, database: database, namesakes: namesakes)
            ))
        }.value
    }

    /// Opens the schema history at the change that names `entry` as its
    /// origin, or as a possible one. False when there is none.
    func openSchemaChange(madeBy entry: QueryHistoryEntry) async -> Bool {
        guard let marks = try? await timelineSnapshots() else { return false }
        for (place, mark) in marks.enumerated().reversed() where (mark.finishedAt ?? mark.at) >= entry.startedAt {
            let earlier = marks.dropFirst(place + 1).first
            if let after = mark.previousCheckAt ?? earlier?.at, !entry.canShow(since: after) { continue }
            guard let id = mark.id, id != SchemaHistoryModel.firstRecord(in: marks),
                  case let .known(origins)? = await schemaChangeOrigins(of: mark, after: earlier) else { continue }
            var groups = SchemaChangeGroups()
            var cursor: String?
            repeat {
                guard let page = try? await timelineEntries(of: id, from: cursor) else { return false }
                groups.append(page.entries)
                cursor = page.next
            } while cursor != nil
            let changed = groups.groups
            let isNamed = await Task.detached(priority: .userInitiated) {
                changed.contains { origins.names(entry.id, in: $0) }
            }.value
            if isNamed {
                openSchemaHistory(at: id)
                return true
            }
        }
        return false
    }

    /// The object of the sidebar that a schema change is about, or nil when
    /// the database no longer lists it, or another database is listed.
    func listedObject(_ changed: SchemaObjectKey) -> SchemaObject? {
        listedObjects(named: changed.name).first { SchemaObjectKey($0) == changed }
    }

    /// The objects with exactly this name in the list, of the database that
    /// is saved in the connection.
    func listedObjects(named name: String) -> [SchemaObject] {
        // Read each time, so that a view hears of another list.
        let objects = self.objects
        let byName = objectsByName ?? Dictionary(grouping: objects, by: \.name)
        objectsByName = byName
        return (byName[name] ?? []).filter(isOfProfileDatabase)
    }

    // MARK: - Tabs

 /// Open (or focus) a table tab.
    public func select(_ object: SchemaObject) {
        guard let session else { return }
        selectedObjectID = object.id
        let tabID = WorkspaceTab.tableID(of: object)
        if tabs.contains(where: { $0.id == tabID }) {
            activeTabID = tabID
            return
        }
        let state = TableTabState(object: object)
        state.load(session: session, catalog: catalog)
        tabs.append(.table(state))
        activeTabID = tabID
    }

 // MARK: - ALTER TABLE designer

    /// The current design of an existing table, as the ALTER designer's
    /// starting point.
    public func tableDesign(of object: SchemaObject) async -> TableDesign? {
        try? await readTableDesign(of: object)
    }

    /// The same with the reason when it cannot be read. A failure does not
    /// cost the transaction that is open.
    func readTableDesign(of object: SchemaObject) async throws -> TableDesign {
        guard let catalog else { throw DriverError.notConnected }
        let ref = object.ref
        var design = try await catalog.keepingTransaction { try await catalog.tableDesign(ref) }
        design.catalog = object.catalog
        return design
    }

    /// The statements of the edits, to show and then run; nil when there are
    /// none. `onApplied` runs once they are.
    func reviewAlteration(
        original: TableDesign, edited: TableDesign, onApplied: @escaping @MainActor () -> Void
    ) -> ReviewChangesSheetModel? {
        guard let session else { return nil }
        return review(TableAlteration(original: original, edited: edited, driver: session.config.driver), onApplied: onApplied)
    }

    /// - Parameter isPlanned: for the changes that the diagrams of a database
    ///   hold. The review can be saved as a file then, and a failure names the
    ///   statement also when everything was undone.
    func review(
        _ alteration: TableAlteration, isPlanned: Bool = false, onApplied: @escaping @MainActor () -> Void
    ) -> ReviewChangesSheetModel? {
        guard let session else { return nil }
        let statements = (try? alteration.plannedStatements(dialect: session.dialect)) ?? []
        guard !statements.isEmpty else { return nil }
        let outcome = SchemaRunOutcome()
        outcome.isPlanned = isPlanned
        // It is bound to the connection it was opened on: the approval given
        // in it is worth nothing on another one.
        let bound = session.requiring(database: alteration.database)
        let content: @MainActor (Bool) -> ReviewChangesSheetModel.Content = { [weak self] isOnline in
            var shown = alteration
            shown.isOnline = isOnline
            guard let self else { return ReviewChangesSheetModel.Content(statements: []) { _ in L("No connection") } }
            return self.reviewContent(of: shown, on: bound, outcome: outcome, onApplied: onApplied)
        }
        let fileName = isPlanned ? L("schema changes") : nil
        let partialNote: @MainActor () -> String? = { outcome.note }
        let keepsPart: @MainActor () -> Bool = { outcome.isPartial }
        let step: @MainActor () -> Int? = { outcome.step }
        guard let online = OnlineSchemaChange(alteration.driver), online.suits(statements, dialect: bound.dialect) else {
            let usual = content(false)
            return ReviewChangesSheetModel(
                statements: usual.statements, notes: usual.notes, changesSchema: true, details: usual.details, session: bound,
                fileName: fileName, partialNote: partialNote, keepsPart: keepsPart, step: step, run: usual.run
            )
        }
        return ReviewChangesSheetModel(
            choice: .init(change: online, isOn: session.isProduction, content: content), session: bound, fileName: fileName,
            partialNote: partialNote, keepsPart: keepsPart, step: step
        )
    }

    /// What the review of `alteration` shows and runs: the statements are
    /// written again from the same alteration when they are applied.
    private func reviewContent(
        of alteration: TableAlteration, on bound: Session, outcome: SchemaRunOutcome, onApplied: @escaping @MainActor () -> Void
    ) -> ReviewChangesSheetModel.Content {
        let statements = (try? alteration.plannedStatements(dialect: bound.dialect)) ?? []
        var notes: [Int: String] = [:]
        if alteration.edited.tables.count + alteration.edited.dropped.count > 1 {
            for (index, statement) in statements.enumerated() { notes[index] = statement.changes.first?.table.name }
        }
        let details = schemaReviewDetails(of: statements, on: bound)
        return ReviewChangesSheetModel.Content(statements: statements, notes: notes, details: details) { [weak self] authorization in
            guard let self, self.session?.id == bound.id else { return L("No connection") }
            if let error = await self.apply(alteration, authorization: authorization, outcome: outcome) { return error }
            onApplied()
            return nil
        }
    }

    /// What decides whether the designer can apply the edits.
    func alterReview(original: TableDesign, edited: TableDesign) -> AlterationReview {
        guard let session else { return AlterationReview() }
        var review = AlterationReview(plan: TableAlteration(
            original: original, edited: edited, driver: session.config.driver
        ).plan)
        if edited.name != original.name, let state = openGrid(of: original), state.pendingCount > 0 {
            review.unsavedGrid = original.name
        }
        return review
    }

    /// Empty when a change cannot be written; `applyAlteration` then reports
    /// the error.
    func plannedAlteration(original: TableDesign, edited: TableDesign) -> [PlannedStatement] {
        guard let session else { return [] }
        let alteration = TableAlteration(original: original, edited: edited, driver: session.config.driver)
        return (try? alteration.plannedStatements(dialect: session.dialect)) ?? []
    }

 /// AI Schema Review for an in-progress edit
    /// runs the rules of `InsightEngine` against a
    /// hypothetical graph with `edited`'s columns/indexes/foreign keys, before
    /// any DDL runs. Empty when nothing is harvested yet — nothing to compare
    /// the edit against. `oldName` is the name of the table before the edit,
    /// when that is another one.
    public func migrationPreview(editing edited: TableDesign, renamedFrom oldName: String? = nil) async -> [Insight] {
        guard intelligenceEntitled, let session, let graph = await latestGraph() else { return [] }
        let dialect = session.config.driver
        return await Task.detached(priority: .userInitiated) {
            MigrationPreviewAnalyzer.preview(current: graph, editing: edited, renamedFrom: oldName, dialect: dialect)
        }.value
    }

    /// AI Schema Review for a proposed NEW column on an existing table
 /// (`preview_migration` tool) — reconstructs the
    /// table's current design via a live catalog lookup (`tableDesign(of:)`,
    /// the same starting point the ALTER designer uses), appends the
    /// proposed column, and runs the same analyzer `migrationPreview(editing:)`
    /// already exposes to the designer. Nil when the table can't be found
    /// (nothing to compare against) rather than a guess — `tableDesign(of:)`
    /// alone can't signal this: SQLite's introspection returns an empty
    /// column list for an unknown table instead of failing, so existence is
    /// checked against the already-refreshed object list first.
    public func previewNewColumn(table: String, column: ColumnDesign) async -> [Insight]? {
        guard let object = objects.first(where: {
            $0.kind == .table && $0.name.caseInsensitiveCompare(table) == .orderedSame
        }), var design = await tableDesign(of: object) else { return nil }
        design.columns.append(column)
        return await migrationPreview(editing: design)
    }

    /// Apply the diff and refresh the schema; returns an error message or nil.
    /// `authorization` approves the statements where they were shown.
    public func applyAlteration(
        original: TableDesign, edited: TableDesign, authorization: WriteAuthorization? = nil
    ) async -> String? {
        guard let session else { return nil }
        return await apply(
            TableAlteration(original: original, edited: edited, driver: session.config.driver), authorization: authorization
        )
    }

    private func apply(
        _ alteration: TableAlteration, authorization: WriteAuthorization?, outcome: SchemaRunOutcome? = nil
    ) async -> String? {
        guard let session else { return L("No connection") }
        let catalog = databaseKey(alteration.database)
        let isPlanned = outcome?.isPlanned == true
        // Looked up before the run: the connection can be closed until it
        // ends, and nothing would lead to the plan then.
        let edits = plannedSchemas[PlannedSchemaKey(profile: activeProfileID, database: catalog)]
        let names = annotationTarget(in: alteration.database)
        let all = (try? alteration.plannedStatements(dialect: session.dialect)) ?? []
        // The limits on waiting are not counted among those applied.
        let planned = all.filter { $0.online?.isSetting != true }
        // Edits can have been staged since the review was opened, in a window
        // of their own.
        if let message = unsavedGridReason(in: alteration, isPlanned: isPlanned) { return message }
        let closing = pages(endedBy: alteration.plan.changes, in: catalog)
        // What is typed from here on would go with the page.
        for case .object(let page) in closing { page.names?.hold() }
        defer { for case .object(let page) in closing { page.names?.release() } }
        guard await mayClose(closing) else {
            return L("Nothing was applied, because a page with a text that is not saved would close. Save the text or discard it first.")
        }
        guard self.session?.id == session.id else { return L("No connection") }
        // Again: a cell can have been edited in another window while the
        // question was open.
        if let message = unsavedGridReason(in: alteration, isPlanned: isPlanned) { return message }
        // Given up here, so that no page stays open for it.
        for case .object(let page) in closing { page.names?.discard() }
        var closed: [String] = []
        // Looked at before the run too: a ROLLBACK that waits behind it can be
        // done before it returns, and the connection can be closed by then.
        let transaction = self.transaction, undone = UndoneWork(on: session)
        let joinsTransaction = transaction.isActive
        func undoable(_ changes: [SchemaChange]) -> UncommittedRenames? {
            guard joinsTransaction || transaction.isActive, session.dialect.transactions.ddl == .transactional else { return nil }
            return UncommittedRenames(changes: changes, database: alteration.database, undone: undone)
        }
        do {
            outcome?.step = nil
            try await alteration.apply(on: session, authorization: authorization, namesFailure: true) { step in
                await MainActor.run { outcome?.step = step }
            }
            noteOwnSchemaChange()
            let changes = alteration.plan.changes
            // Before the tabs of a renamed table are replaced, which read its
            // names. The tables have their new names whether it is still open
            // or not.
            await followInAnnotations(changes, names, undoable: undoable(changes))
            let isOpen = self.session?.id == session.id
            if isOpen {
                followOnDiagrams(changes, of: alteration)
                closed = followRenames(among: changes, in: catalog)
            }
            let run = alteration.run(of: planned, endedBy: nil)
            if let edits {
                await followInPlans(edits, run, changes, of: alteration, isOpen: isOpen, isComplete: true, isPlanned: isPlanned)
            }
            tellClosedGrids(closed, in: isPlanned ? edits : nil)
            if alteration.original.tables.isEmpty {
                // Everything ran. An error of the list must not be taken for
                // one of the run, or Commit would offer to send it again.
                try? await refreshObjects(harvestReason: .ownDDL)
            } else {
                refreshSchema(harvestReason: .ownDDL)
            }
            return nil
        } catch {
            // Some statements stay applied on an engine that commits each
            // schema change, so the sidebar is out of date here too.
            // What a failed step left behind keeps the same statements from
            // running again too, also when it was the first one.
            let unfinished = error as? UnfinishedChangeError
            let cause = unfinished?.cause ?? error
            let run = alteration.run(of: planned, endedBy: error)
            let partial = cause as? PartialApplyError
            if !run.isNothing || unfinished != nil {
                noteOwnSchemaChange()
                let changes = run.changes
                await followInAnnotations(changes, names, undoable: undoable(changes))
                let isOpen = self.session?.id == session.id
                if isOpen {
                    followOnDiagrams(changes, of: alteration)
                    closed = followRenames(among: changes, in: catalog)
                }
                var after: PlanAfterRun?
                if let edits {
                    after = await followInPlans(
                        edits, run, changes, of: alteration, isOpen: isOpen, isComplete: false, isPlanned: isPlanned
                    )
                }
                tellClosedGrids(closed, in: isPlanned ? edits : nil)
                outcome?.isPartial = true
                if let after, isPlanned || after.isInDesigner {
                    outcome?.note = after.note(isPartial: partial != nil || Self.isKept(unfinished))
                }
                refreshSchema(harvestReason: .ownDDL)
            } else if isPlanned {
                // The run left nothing behind, and is confirmed as a whole.
                edits?.clearTicks()
            }
            if let restoring = partial?.restoring, !restoring.isEmpty {
                openRestoring(restoring, of: session)
            }
            if isPlanned, cause is TableChangedError { return reviewFailureMessage(cause) }
            // An error after which something may be applied comes in one that
            // says so, never as the bare stop.
            if isPlanned, run.isNothing, unfinished == nil, Self.isStop(error) {
                return L("The run was stopped before its changes were saved, so nothing was applied.")
            }
            let hint = SchemaReviewText.hint(after: error, at: outcome?.step, of: all, driver: alteration.driver)
            return [reviewFailureMessage(error, isDesigner: !isPlanned), hint].compactMap { $0 }.joined(separator: "\n")
        }
    }

    /// Whether what a failed step left behind is in the database for certain.
    private static func isKept(_ unfinished: UnfinishedChangeError?) -> Bool {
        switch unfinished?.remains {
        case .invalidIndex, .uncheckedConstraint, .completedStep: true
        case .possibleIndex, .possibleConstraint, nil: false
        }
    }

    private static func isStop(_ error: any Error) -> Bool {
        if case DriverError.cancelled = error { true } else { error is CancellationError }
    }

    func openGrid(of table: TableDesign) -> TableTabState? {
        for case .table(let state) in tabs where state.object.ref == TableRef(
            database: table.database, name: table.name, catalog: table.catalog
        ) { return state }
        return nil
    }

    /// The grids, diagrams and details of a renamed table go on under its new
    /// name. A window of its own finds a grid or details by the old one, so
    /// that one closes. A diagram keeps its window, with the review that is
    /// open in it: when it is the last one of its database, the changes that
    /// are still planned would go with it.
    ///
    /// The changes are followed in their order, in which each new name was
    /// free on the server. A tab that still has such a name shows a table
    /// that is gone, and closes first: two tabs with one id would stand for
    /// each other. Returns the names of the tables whose staged edits went
    /// with such a grid.
    private func followRenames(among changes: [SchemaChange], in database: String?) -> [String] {
        guard let session else { return [] }
        var closed: [String] = []
        for case .object(let state) in tabs where state.object.kind == .table && state.object.catalog == database {
            state.names?.followColumns { SchemaChange.name(of: $0, in: state.object.ref, after: changes) }
        }
        for change in changes {
            if let name = closeTabs(endedBy: change, in: database) { closed.append(name) }
            guard case .renameTable(let table, let name) = change else { continue }
            let old = TableRef(database: table.database, name: table.name, catalog: database)
            let object = SchemaObject(kind: .table, name: name, database: table.database, catalog: database)
            for tab in tabs {
                let renamed: WorkspaceTab
                switch tab {
                case .table(let state) where state.object.ref == old:
                    // Edits staged after the review was opened name the old
                    // table, and stay to be read or discarded.
                    guard state.pendingCount == 0, !state.isApplying else { continue }
                    state.buffer.cancel()
                    renamed = .table(TableTabState(
                        following: state, as: object,
                        sortColumn: state.sortColumn.flatMap { SchemaChange.name(of: $0, in: old, after: changes) }
                    ))
                case .diagram(let state):
                    guard case .table(let subject) = state.subject, subject.ref == old else { continue }
                    renamed = tab
                case .object(let state) where state.object.kind == .table && state.object.ref == old:
                    // Of a page that was opened while the statements ran. The
                    // window of its own stays with it.
                    if detachedTabIDs.contains(tab.id), state.names?.hasUnsavedText == true { continue }
                    guard let next = newObjectState(of: object, at: state.section) else { continue }
                    if let typed = state.names { next.names?.take(draftOf: typed) }
                    state.close()
                    renamed = .object(next)
                default: continue
                }
                let isDiagram = if case .diagram = renamed { true } else { false }
                let hasOwnWindow = detachedTabIDs.contains(tab.id)
                if hasOwnWindow, !isDiagram {
                    closeDetachedTab(tab.id)
                    continue
                }
                // The ID of a window stays, so there no other has to go.
                if !hasOwnWindow {
                    let taken = isDiagram ? WorkspaceTab.diagramID(of: .table(object)) : renamed.id
                    // Either diagram is read again by the name. The one with
                    // the review stays, which has the error of the run.
                    if case .diagram(let other)? = self.tab(for: taken), other.schemaReview != nil {
                        closeTab(id: tab.id)
                        continue
                    }
                    closeWherever(taken)
                }
                guard let place = tabs.firstIndex(where: { $0.id == tab.id }) else { continue }
                let oldID = tab.id
                if case .diagram(let state) = renamed { state.load(.table(object)) }
                if case .table(let grid) = renamed { grid.load(session: session, catalog: catalog) }
                tabs[place] = renamed
                renameTab(oldID, to: renamed.id)
            }
        }
        return closed
    }

    /// The designer of a new table goes on with the table that is there now.
    func moveDesigner(of draft: TableDesignDraft, to next: TableDesignDraft) {
        let (former, tab) = (WorkspaceTab.alterTable(draft).id, WorkspaceTab.alterTable(next))
        guard hasDesigner(of: draft), let place = tabs.firstIndex(where: { $0.id == former }) else { return }
        next.windowID = draft.windowID
        tabs[place] = tab
        renameTab(former, to: tab.id)
    }

    /// The panes find a tab by its id, which has the name of its table.
    func renameTab(_ id: String, to next: String) {
        for group in groups.indices {
            groups[group].tabIDs = groups[group].tabIDs.map { $0 == id ? next : $0 }
            if groups[group].activeTabID == id { groups[group].activeTabID = next }
        }
    }

 /// The CREATE DDL for an object, or nil if the driver can't produce
    /// one. Runs off the SQL path via the driver introspector.
    public func ddl(of object: SchemaObject) async -> String? {
        guard let catalog else { return nil }
        return try? await catalog.ddl(of: object)
    }

    /// Open (or focus existing) DDL editor tab for a View, Function, Procedure, or Trigger.
    public func openRoutineTab(of object: SchemaObject) async {
        selectedObjectID = object.id
        if let existingTab = tabs.first(where: {
            if case .editor(let doc) = $0, doc.title == object.name {
                return true
            }
            return false
        }) {
            activeTabID = existingTab.id
            return
        }
        if let ddl = await ddl(of: object) {
            newEditorTab(text: ddl, title: object.name)
        }
    }

 // MARK: - CSV import

    public func importableTables() -> [SchemaObject] {
        objects.filter { $0.kind == .table }
    }

    var canCreateTables: Bool { session?.config.driver.schemaChangeEmitter != nil }
    var canImportCSV: Bool { canCreateTables || !importableTables().isEmpty }

    /// The statements that make a table, as they will run.
    func creationText(of design: TableDesign) -> String {
        guard let session, design.isValid else { return "" }
        let statements = try? design.statements(driver: session.config.driver, dialect: session.dialect)
        return (statements ?? []).joined(separator: ";\n")
    }

    public func columns(of object: SchemaObject) async -> [String] {
        await columnDetails(of: object).map(\.name)
    }

    /// The columns of a table with their types, for building the import
    /// mapping. Empty when they cannot be read, so nothing can be mapped.
    func columnDetails(of object: SchemaObject) async -> [ColumnInfo] {
        guard let catalog else { return [] }
        return (try? await catalog.tableDetail(object.ref))?.columns ?? []
    }

    /// What the Import CSV tab has to know about a table.
    func importTarget(of object: SchemaObject) async -> ImportTarget {
        var target = ImportTarget(columns: await columnDetails(of: object))
        guard let session, let catalog, session.supportsTransactions, !target.columns.isEmpty else { return target }
        target.undoesRows = (try? await CSVImporter.undoesRows(of: object.ref, on: session)) ?? nil
        target.keys = (try? await catalog.uniqueKeys(of: object.ref)) ?? nil
        return target
    }

    /// The character set that a table made by an import has, nil when it is
    /// not known.
    func characterSetOfNewTables() async -> String? {
        guard let catalog else { return nil }
        return try? await catalog.characterSetOfNewTables(in: listedDatabase)
    }

    /// Columns of a table a foreign key references, for the designer's
    /// suggestions. Without a schema in `table`, the first one of its name.
    func columns(ofReferenced table: TableRef) async -> [String] {
        let sameName = objects.filter { object in
            guard object.kind == .table else { return false }
            if let schema = table.database, object.database != schema { return false }
            return object.name.caseInsensitiveCompare(table.name) == .orderedSame
        }
        guard let object = sameName.first(where: { $0.name == table.name }) ?? sameName.first else { return [] }
        return await columns(of: object)
    }

    /// The tables a foreign key can reference. A view cannot be the target
    /// of one on any engine.
    var referenceableTables: [TableRef] {
        objects.filter { $0.kind == .table }.map(\.ref)
            .sorted { ($0.database ?? "", $0.name) < ($1.database ?? "", $1.name) }
    }

    /// Distinct schemas available in the active session when driver supports schemas.
    public var availableSchemas: [String] {
        guard session?.capabilities.schemas == true else { return [] }
        return Array(Set(objects.compactMap(\.database))).sorted()
    }

    /// This workspace changed the schema inside a transaction that was still
    /// open then.
    @ObservationIgnored private var schemaAwaitsCommit = false

    /// The controller of `session`'s transaction. A rollback, also one the
    /// server made on its own, undoes edits that open grids show as applied,
    /// so those read their table again, and schema changes the sidebar
    /// already shows. After any end the schema is read again where it was
    /// changed, and the names follow what is permanent now.
    private func transactionController(for session: Session) -> TransactionController {
        let controller = TransactionController(session: session)
        controller.onRollback = { [weak self] in
            // A disconnect rolls back too, after its tabs are gone.
            guard let self, self.session?.id == session.id else { return }
            for case .table(let state) in tabs { state.transactionRolledBack(session: session) }
            if schemaAwaitsCommit {
                schemaAwaitsCommit = false
                refreshSchema(harvestReason: .ownDDL)
            }
            // After a lost connection is back, when the end of the
            // transaction could not be read.
            noteCommittedChanges()
        }
        controller.onEnd = { [weak self] in
            guard let self else { return }
            if self.session?.id == session.id {
                // A check from before saw the schema without the change.
                if isSchemaChangeOpen { noteOwnSchemaChange() }
                if schemaAwaitsCommit {
                    schemaAwaitsCommit = false
                    refreshSchema(harvestReason: .ownDDL)
                }
            }
            noteCommittedChanges()
        }
        return controller
    }

    /// The backups, restores, SQL imports and work of screens that run now.
    let runningWork = RunningWorkList()

    /// The import being set up or running in the Import CSV tab, while that
    /// tab is open.
    private(set) var csvImport: ImportCSVModel?

    /// Runs the import of the Import CSV tab as it is set up.
    func startCSVImport(presenter: (any WritePrompter)? = QueryService.writePrompter) {
        guard let model = csvImport, let rows = model.rows, let url = model.url else { return }
        var chosen = (mode: model.mode, table: model.table)
        if case .create(var design) = chosen.mode {
            design.catalog = listedDatabase
            chosen.mode = .create(design)
            chosen.table = SchemaObject(kind: .table, name: design.name, database: design.database, catalog: design.catalog)
        }
        guard let table = chosen.table else { return }
        let mapping = model.mapping, mode = chosen.mode, nullMarker = model.nullMarker, batchSize = model.batchSize
        model.run { [self] onProgress in
            await runImport(
                records: rows, from: CSVImporter.SourceFile(url: url), into: table, mapping: mapping, mode: mode,
                nullMarker: nullMarker, batchSize: batchSize, presenter: presenter,
                onProgress: onProgress
            )
        }
    }

    /// Runs a CSV import and says how it ended. `records` are the data rows,
    /// without a header. The workspace action log gets one line about the
    /// import, and the query history none of its statements.
    func runImport(
        records: some CSVRowSource,
        from file: CSVImporter.SourceFile,
        into object: SchemaObject,
        mapping: [CSVImporter.ColumnMapping],
        mode: CSVImporter.Mode = .add,
        nullMarker: String? = nil,
        batchSize: Int? = nil,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        onProgress: @Sendable (Int) -> Void = { _ in }
    ) async -> ImportOutcome {
        guard let session else { return ImportOutcome(text: L("No connection"), kind: .failed) }
        let profileID = activeProfileID
        let transaction = transaction
        let table = object.ref
        func log(_ outcome: Result<CSVImporter.Result, any Error>) {
            logWorkspaceAction(
                "csv_import",
                description: Self.importLogEntry(
                    file: file, table: table, rowCount: records.count, mode: mode, outcome: outcome,
                    isUncommitted: transaction.isActive
                ),
                profileID: profileID
            )
        }
        do {
            let result = try await CSVImporter.import(
                records: records,
                into: table,
                mapping: mapping,
                mode: mode,
                nullMarker: nullMarker,
                batchSize: batchSize,
                from: file,
                on: session,
                presenter: presenter,
                onProgress: onProgress
            )
            log(.success(result))
            // Read the table tab again if it is open, so that the rows show
            // up, also those that may have been stored.
            if result.insertedRows > 0 || result.changes != nil || result.failure?.mayHaveLeftRows == true,
               case .table(let state)? = tabs.first(where: { $0.id == WorkspaceTab.tableID(of: object) }) {
                state.readOnceNothingIsStaged(session: session)
            }
            var leftTable: SchemaObject?
            if case .create = mode {
                let made = await showNewTable(table, opens: result.failure == nil)
                if result.leavesTable { leftTable = made ?? object }
            }
            let kind: ImportOutcome.Kind = switch result.failure?.cause {
            case nil: .done
            case .stopped: .cancelled
            case .failed, .failedPartway, .unanswered: .failed
            }
            return ImportOutcome(text: Self.importMessage(for: result, mode: mode), kind: kind, leftTable: leftTable)
        } catch {
            log(.failure(error))
            var error = error, leftTable: SchemaObject?, addition = ""
            if let stays = error as? CSVImporter.CreatedTableStays {
                error = stays.cause
                let made = await showNewTable(table, opens: false)
                if stays.isCertain { leftTable = made ?? object }
                addition = "\n" + (stays.isCertain
                    ? Self.createdTableStays(berryModuleBundle)
                    : L("The server may have created the table all the same. Look for it before you import the file again."))
            } else if !error.isLostConnection, !(error is OpenTransactionLost),
                      let unchanged = Self.whatIsUnchanged(by: mode, berryModuleBundle) {
                // A transaction of the user's that is lost, also with the
                // connection, had changed the rows, too.
                addition = "\n" + unchanged
            }
            return switch error {
            case DriverError.cancelled, is CancellationError:
                ImportOutcome(text: L("Import cancelled. Nothing was imported.") + addition, kind: .cancelled, leftTable: leftTable)
            default:
                ImportOutcome(text: writeFailureMessage(error) + addition, kind: .failed, leftTable: leftTable)
            }
        }
    }

    /// Reads the objects again after an import made `table`, and shows its
    /// rows if it `opens`. Nil when it is not among them.
    private func showNewTable(_ table: TableRef, opens: Bool) async -> SchemaObject? {
        // The task of a stopped import is cancelled, and would read nothing.
        await Task { try? await refreshObjects(harvestReason: .ownDDL) }.value
        let object = listedTable(table)
        if opens, let object { selectObject(id: object.id) }
        return object
    }

    private func listedTable(_ table: TableRef) -> SchemaObject? {
        let sameName = objects.filter { object in
            object.kind == .table && object.name.caseInsensitiveCompare(table.name) == .orderedSame
                && (table.database == nil || object.database == table.database)
        }
        return sameName.first { $0.name == table.name } ?? sameName.first
    }

    /// Removes the table that a failed import left, after approval. The tab
    /// then no longer says that it is there.
    func removeTableLeftByImport(
        _ table: SchemaObject, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async {
        guard let session else { return }
        if let message = await DestructiveStatementRunner.drop([table], on: session, presenter: presenter) {
            quickActionError = message
        }
        guard (try? await refreshObjects(harvestReason: .ownDDL)) != nil, listedTable(table.ref) == nil else { return }
        csvImport?.forgetOutcome()
    }

    private nonisolated static func createdTableStays(_ bundle: Bundle) -> String {
        String(
            localized: "The new table was created and is still there, since this server saves a CREATE TABLE at once. Remove it before you import the file again.",
            bundle: bundle
        )
    }

    /// Nil for an import that only adds rows, which says so itself.
    private nonisolated static func whatIsUnchanged(by mode: CSVImporter.Mode, _ bundle: Bundle) -> String? {
        switch mode {
        case .add: nil
        case .create: String(localized: "The table was not created.", bundle: bundle)
        case .update, .skip, .replace: String(localized: "The rows that were in the table before are unchanged.", bundle: bundle)
        }
    }

    /// The action log's line about an import: the file, the table, the row
    /// count and the result. The assistant can read the log, so a failure is
    /// told by its lines alone: a server may quote a value of the file in its
    /// message. `isUncommitted` when the import joined a transaction that the
    /// user has not ended.
    nonisolated static func importLogEntry(
        file: CSVImporter.SourceFile, table: TableRef, rowCount: Int, mode: CSVImporter.Mode = .add,
        outcome: Result<CSVImporter.Result, any Error>, isUncommitted: Bool
    ) -> String {
        let result: String
        var hasChanges = false, isUncommitted = isUncommitted
        switch outcome {
        case .success(let imported):
            let insertedRows = imported.insertedRows
            hasChanges = insertedRows > 0 || imported.changes != nil
            // The rows left by a failure stay whatever becomes of the
            // transaction.
            isUncommitted = isUncommitted && imported.failure == nil && !imported.mayOutliveRollback
            if let failure = imported.failure {
                let place = switch (failure.line, failure.lastLine) {
                case (let first?, let last?) where last > first: " between lines \(first) and \(last)"
                case (let line?, _): " at line \(line)"
                case (nil, _): ""
                }
                result = switch failure.cause {
                case .failed: "failed\(place), rows imported: \(insertedRows)"
                case .failedPartway(let maximum):
                    "failed\(place), rows imported: \(insertedRows) to \(insertedRows + maximum)"
                case .stopped: "stopped\(place), rows imported: \(insertedRows)"
                case .unanswered:
                    "result unknown\(place), rows imported: " + (failure.line == nil ? "unknown" : "\(insertedRows)")
                }
            } else if let changes = imported.changes {
                let counts = [("updated", changes.updated), ("skipped", changes.skipped), ("deleted before", changes.removed)]
                let others = counts.compactMap { name, count in count.map { ", \(name): \($0)" } }.joined()
                result = changes.isCounted ? "rows added: \(insertedRows)" + others : "done, rows changed: unknown"
            } else {
                result = "rows imported: \(insertedRows)"
            }
        case .failure(let stays as CSVImporter.CreatedTableStays):
            result = "ended early, rows imported: 0, the table \(stays.isCertain ? "stays" : "may stay")"
        case .failure(DriverError.cancelled), .failure(is CancellationError):
            result = "cancelled, rows imported: 0"
        case .failure(DriverError.connectionLost), .failure(DriverError.connectionFailed), .failure(DriverError.notConnected):
            // The server may have saved the rows before the connection went.
            // libSQL reports a request of an open transaction that got no
            // answer as `connectionFailed`.
            result = "connection lost, rows imported: unknown"
        case .failure:
            result = "failed, rows imported: 0"
        }
        let name = [table.database, table.name].compactMap { $0 }.joined(separator: ".")
        let way = switch mode {
        case .add: ""
        case .update(let key): ", updating by \(key.joined(separator: ", "))"
        case .skip(let key): ", skipping by \(key.joined(separator: ", "))"
        case .replace: ", replacing its rows"
        case .create: ", creating it"
        }
        return "CSV import of \(rowCount) rows from \"\(file.name)\" into \"\(name)\"\(way): \(result)"
            + (isUncommitted && hasChanges ? " (not committed yet)" : "")
    }

    /// How an import ended, in the app's language. A row that was sent and
    /// not confirmed can be in the table, and importing the file again would
    /// then store it twice.
    nonisolated static func importMessage(
        for result: CSVImporter.Result, mode: CSVImporter.Mode = .add, bundle: Bundle = berryModuleBundle
    ) -> String {
        guard let failure = result.failure else {
            if let changes = result.changes { return message(for: changes, addedRows: result.insertedRows, bundle: bundle) }
            return String(localized: "Imported \(result.insertedRows) rows", bundle: bundle)
        }
        let reason = failure.kind == .fileChanged
            ? String(localized: "The file has changed since it was chosen. Choose it again to import it.", bundle: bundle)
            : failure.message
        var lines: [String] = []
        switch (failure.cause, failure.line, failure.lastLine) {
        case (_, let first?, let last?) where failure.kind == .duplicateKey:
            lines.append(String(
                localized: "Lines \(first) and \(last) of the file have the same key, so it is not clear which one counts. Correct the file and choose it again.",
                bundle: bundle
            ))
        case (.stopped, _, _):
            lines.append(String(localized: "Import stopped.", bundle: bundle))
        case (_, let first?, let last?) where last > first:
            lines.append(String(localized: "Import failed between lines \(first) and \(last): \(reason)", bundle: bundle))
        case (_, let line?, _):
            lines.append(String(localized: "Import failed at line \(line): \(reason)", bundle: bundle))
        case (_, nil, _):
            lines.append(String(localized: "Import failed: \(reason)", bundle: bundle))
        }
        if result.insertedRows > 0 {
            lines.append(String(localized: "Rows imported before it that stay in the table: \(result.insertedRows)", bundle: bundle))
        }
        switch (failure.cause, failure.line, failure.lastLine) {
        case (.failed, _, _), (.stopped, nil, _):
            if result.insertedRows == 0 { lines.append(String(localized: "Nothing was imported.", bundle: bundle)) }
            if !result.leavesTable, failure.kind != .endedOpenTransaction, let unchanged = whatIsUnchanged(by: mode, bundle) {
                lines.append(unchanged)
            }
        case _ where mode != .add && !result.leavesTable:
            lines.append(String(
                localized: "No answer came while the import was being saved, so either all of it was saved or nothing. Check before you import the file again.",
                bundle: bundle
            ))
        case (.failedPartway(let maximum), let first?, let last?):
            lines.append(String(
                localized: "This table's storage engine keeps the rows of a statement that fails partway, so the rows from line \(first) to line \(last) may be in the table too, at most \(maximum) of them. Check before you import the file again.",
                bundle: bundle
            ))
        case (_, let first?, let last?):
            lines.append(String(
                localized: "The rows from line \(first) to line \(last) may be in the table too. Check before you import the file again.",
                bundle: bundle
            ))
        default:
            lines.append(String(
                localized: "No answer came while the rows were being saved, so the table may hold all of them or none. Check before you import the file again.",
                bundle: bundle
            ))
        }
        if result.leavesTable { lines.append(createdTableStays(bundle)) }
        if failure.kind == .endedOpenTransaction {
            lines.append(String(
                localized: "The transaction that was open has ended, so its changes in tables that support transactions were undone.",
                bundle: bundle
            ))
        }
        return lines.joined(separator: "\n")
    }

    /// How an import that did more than add rows went, with the server's
    /// counts or none.
    private nonisolated static func message(for changes: CSVImporter.Changes, addedRows: Int, bundle: Bundle) -> String {
        guard changes.isCounted else {
            return String(localized: "The import is complete. The server did not say how many rows it changed.", bundle: bundle)
        }
        var parts: [String] = []
        if let removed = changes.removed { parts.append(String(localized: "Rows deleted: \(removed).", bundle: bundle)) }
        parts.append(String(localized: "Rows added: \(addedRows).", bundle: bundle))
        if let updated = changes.updated { parts.append(String(localized: "Rows updated: \(updated).", bundle: bundle)) }
        if let skipped = changes.skipped { parts.append(String(localized: "Rows skipped: \(skipped).", bundle: bundle)) }
        guard changes.leftOut > 0 else { return parts.joined(separator: " ") }
        return parts.joined(separator: " ") + "\n" + String(
            localized: "Rows that the server left out without an error, as a trigger or rule can make it: \(changes.leftOut).",
            bundle: bundle
        )
    }

 // MARK: - Process list

    /// What the Processes tab shows, while that tab is open. Kept here and
    /// not in the view: only the tab in front has a view, and the sessions
    /// an action was sent to are followed and remembered across a change of
    /// tabs.
    var processes: ProcessListModel?

    /// Reads and stops the operations of a server without sessions, while
    /// the Processes tab is open.
    private var operationMonitor: ServerOperationMonitor?

    private func makeOperationList(of session: DataSourceSession, openAnother: @escaping DataSourceSession.OpenAnother) -> ProcessListModel {
        let monitor = ServerOperationMonitor(sessionID: session.id, profileID: session.profileID) {
            let connection = try await openAnother()
            if let monitoring = connection as? any OperationMonitoring { return monitoring }
            await connection.close()
            throw DriverError.unsupported("operations")
        }
        operationMonitor = monitor
        return ProcessListModel(
            activity: nil, listsOperations: true, interval: .saved, load: { try await monitor.listing(following: $0) },
            send: { [weak self] _, target, listing in
                guard let self else { throw DriverError.notConnected }
                return try await self.stopOperation(target, listedIn: listing)
            },
            onIntervalChange: { RefreshInterval.saved = $0 }
        )
    }

    /// Stops the operation `target`, which `listing` showed. What it does
    /// stays out of the log, see `send`.
    func stopOperation(
        _ target: SessionSnapshot, listedIn listing: ServerActivityListing,
        presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async throws -> SessionActionOutcome {
        guard let dataSourceSession, let operationMonitor else { throw DriverError.notConnected }
        let outcome = try await operationMonitor.stop(
            target, listedIn: listing, at: DataSourceWriteGate.target(for: dataSourceSession),
            policy: { DataSourceWriteGate.policy(for: dataSourceSession) }, presenter: presenter
        )
        if outcome == .sent {
            let place = "user \(target.user), \(ProcessListText.collection(of: target))"
            logWorkspaceAction("operation_stopped", description: "Stopped the operation \(target.id.text) (\(place))")
        }
        return outcome
    }

    private func makeProcessList() -> ProcessListModel {
        if let dataSourceSession, let openAnother = dataSourceSession.openAnother {
            return makeOperationList(of: dataSourceSession, openAnother: openAnother)
        }
        var openPlan: ProcessListModel.OpenPlan?
        if let session {
            openPlan = { [weak self] target, listing in self?.plan(of: target, listedIn: listing, on: session) }
        }
        return ProcessListModel(
            activity: session?.dialect.activity, driver: session?.config.driver, interval: .saved,
            load: { [weak self] earlier in
                guard let self else { throw DriverError.notConnected }
                return try await self.serverActivity(following: earlier)
            },
            send: { [weak self] action, target, listing in
                guard let self else { throw DriverError.notConnected }
                return try await self.send(action, to: target, listedIn: listing)
            },
            openPlan: openPlan, onIntervalChange: { RefreshInterval.saved = $0 }
        )
    }

    /// The plan of what `target` runs. The statement is somebody else's, so
    /// it goes neither into the history nor into the action log, which the
    /// assistant can read.
    private func plan(of target: SessionSnapshot, listedIn listing: ServerActivityListing, on session: Session) -> SessionPlan {
        let isListed = target.database == listedDatabase ?? session.config.database
        return SessionPlan(
            of: target, result: PlanResult(statement: ProcessListText.statement(of: target), session: session),
            objects: isListed ? objects : [], driver: session.config.driver
        ) { [monitorConnections, planRouter] in
            try await ServerActivityMonitor(connections: monitorConnections)
                .plan(of: target, listedIn: listing, on: session, through: planRouter)
        }
    }

    /// Stops the looks the Processes tab takes at the server, and forgets
    /// what it showed.
    private func closeProcessList() {
        processes?.closePlan()
        processes?.close()
        processes = nil
        closeOperationMonitor()
    }

    @discardableResult
    private func closeOperationMonitor() -> Task<Void, Never>? {
        guard let monitor = operationMonitor else { return nil }
        operationMonitor = nil
        return Task { await monitor.close() }
    }

    /// The comparison of schemas, while its tab is open.
    private(set) var schemaCompare: SchemaCompareModel?

    /// Stops its readings, which are on connections of their own.
    private func closeSchemaCompare() {
        schemaCompare?.close()
        schemaCompare = nil
    }

    /// The comparison of accounts, while its tab is open.
    private(set) var accessCompare: AccessCompareModel?

    func openAccessCompare() {
        accessCompare = makeAccessCompare()
    }

    /// Stops both readings, whose connections are their own and close then.
    private func closeAccessCompare() {
        accessCompare?.close()
        accessCompare = nil
    }

    /// The baseline of the open connection, while its tab is open.
    private(set) var schemaBaselineScreen: SchemaBaselineModel?

    func openSchemaBaseline() {
        schemaBaselineScreen = makeSchemaBaselineScreen()
    }

    private func closeSchemaBaseline() {
        schemaBaselineScreen?.close()
        schemaBaselineScreen = nil
    }

    public var processListSupported: Bool {
        if let dataSourceSession {
            return dataSourceSession.openAnother != nil && dataSourceSession.connection is any OperationMonitoring
        }
        guard let session else { return false }
        return session.capabilities.processList && session.dialect.processListSQL() != nil
    }

    /// The server's sessions, read on the session's monitor connection.
    func serverActivity(following earlier: ServerActivityListing? = nil) async throws -> ServerActivityListing {
        guard let session else { throw DriverError.notConnected }
        return try await ServerActivityMonitor(connections: monitorConnections).listing(for: session, following: earlier)
    }

    // MARK: - Costly statements

    /// What the Costly Statements tab shows, while that tab is open. The
    /// texts are in no store and in no log.
    private(set) var statements: StatementListModel?

    public var statementListSupported: Bool { session?.dialect.statementStatistics != nil }

    private func makeStatementList(for session: Session) -> StatementListModel {
        let reader = CostlyStatementReader(connections: monitorConnections, router: planRouter)
        return StatementListModel(
            statistics: session.dialect.statementStatistics,
            load: { order, isAscending, limit in
                try await reader.read(order: order, isAscending: isAscending, limit: limit, on: session)
            },
            planned: { PlanResult(statement: $0, session: session) },
            makePlan: { [weak self] statement, listing in
                let plan = try await reader.plan(of: statement, in: listing, on: session)
                let isListed = statement.database == self?.listedDatabase ?? session.config.database
                let reading = await PlanResult.read(
                    plan, statement: statement.text, objects: isListed ? self?.objects ?? [] : [], driver: session.config.driver
                )
                return (plan, reading)
            }
        )
    }

    private func closeStatementList() {
        statements?.close()
        statements = nil
    }

    /// Cancels or ends `target`, which `listing` showed, after the
    /// confirmation `presenter` shows. The workspace action log gets the
    /// session's id, user and database; the statement it ran belongs to
    /// another session and stays out of the log, which the assistant can read.
    func send(
        _ action: SessionAction, to target: SessionSnapshot, listedIn listing: ServerActivityListing,
        presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async throws -> SessionActionOutcome {
        guard let session else { throw DriverError.notConnected }
        let outcome = try await ServerActivityMonitor(connections: monitorConnections)
            .send(action, to: target, listedIn: listing, on: session, presenter: presenter)
        if outcome == .sent {
            let place = "server session \(target.id.text) (user \(target.user), database \(target.database))"
            switch action {
            case .cancelStatement: logWorkspaceAction("statement_cancelled", description: "Cancelled the statement of \(place)")
            case .endSession: logWorkspaceAction("session_terminated", description: "Ended \(place)")
            }
        }
        return outcome
    }

 // MARK: - User management

    public var userManagementSupported: Bool {
        if let session { return session.capabilities.userManagement && session.dialect is any AccountReading }
        if let dataSourceSession { return dataSourceSession.capabilities.userManagement }
        return false
    }

    /// A static, read-only note shown in the Users tab in place of real
    /// management — for a connection with no in-DB user
    /// system: DynamoDB (`capabilities.userManagement == true` but no real
    /// list of accounts — access is AWS IAM) or Qdrant
    /// (`DataSourceCapabilities.userManagementInfo` — access is an API key).
    /// nil whenever `userManagementSupported` is true (real management wins)
    /// or the active connection has no user-management story at all.
    public var userManagementInfoMessage: String? {
        if let session, session.capabilities.userManagement, !(session.dialect is any AccountReading) {
            return L("Access to this table is managed via AWS IAM — manage users and permissions in the AWS Console.")
        }
        if let dataSourceSession, dataSourceSession.capabilities.userManagementInfo {
            return L("This connection authenticates with an API key — there is no separate database user system to manage.")
        }
        return nil
    }

    /// Reads the server's accounts into the Users tab, and what the chosen
    /// one can do.
    func loadUsers(into model: DatabaseUsersModel) {
        model.load(from: usersSource)
        if let session { refreshUserDesignDialect(session) }
    }

    /// The session's dialect fitted to how the session reads a quoted
    /// string, from `UserDesign.dialect(for:)`, so the user designer
    /// previews the statements `applyUserDesign` runs. Read when the Users
    /// tab loads and after each create; nil until then.
    private var userDesignDialect: (sessionID: UUID, dialect: any SQLDialect)?

    private func refreshUserDesignDialect(_ session: Session) {
        Task { [weak self] in
            let dialect = await UserDesign.dialect(for: session)
            guard let self, self.session?.id == session.id else { return }
            self.userDesignDialect = (session.id, dialect)
        }
    }

    private func userDesignDialect(for session: Session) -> any SQLDialect {
        if let cached = userDesignDialect, cached.sessionID == session.id { return cached.dialect }
        return session.dialect
    }

    /// Drops an account or a role. Returns an error message, also when the
    /// confirmation was declined, and nil on success. One that still owns
    /// objects is reported in the server's words: nothing is reassigned or
    /// dropped along with it. The connection's own account is refused.
    func dropAccount(
        _ account: AccountInfo, in listing: AccountListing? = nil, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> String? {
        if let refusal = UserAccessText.dropRefusal(account, in: listing) { return refusal }
        guard let session, let sql = (session.dialect as? any AccountReading)?.dropStatement(for: account) else {
            return L("Cannot drop this user")
        }
        do {
            try await TransactionScope.checkDrops([sql], on: session)
        } catch {
            return writeFailureMessage(error)
        }
        guard let authorization = await QueryService.authorize([sql], on: session, presenter: presenter) else {
            return DriverError.cancelled.localizedDescription
        }
        defer { authorization.finish() }
        do {
            try await TransactionScope.runDrops([sql], on: session, authorization: authorization)
            return nil
        } catch {
            return writeFailureMessage(error)
        }
    }

    /// What the user designer can grant on the connected engine.
    public var userGrantOptions: [GrantOption] {
        session?.dialect.grantOptions() ?? []
    }

    /// The statements the user designer shows, the password masked.
    public func userDesignPreview(_ design: UserDesign) -> [String] {
        guard let session else { return [] }
        return design.statements(dialect: userDesignDialect(for: session)).map(\.display)
    }

    public func userDesignRejection(_ design: UserDesign) -> String? {
        guard let session else { return nil }
        return design.rejection(dialect: userDesignDialect(for: session))
    }

    /// Creates the user, asking first on a production connection. Returns an
    /// error message, also when the confirmation was declined, and nil on
    /// success.
    public func applyUserDesign(
        _ design: UserDesign, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> String? {
        guard let session else { return L("No connection") }
        defer { refreshUserDesignDialect(session) }
        let previewed = design.statements(dialect: userDesignDialect(for: session))
        do {
            try await design.apply(on: session, previewed: previewed, presenter: presenter)
            return nil
        } catch {
            // The designer shows the message, and a server's syntax error
            // quotes the statement.
            return SQLSecretRedactor.redact(
                message: writeFailureMessage(error), of: previewed.map(\.sql), driver: session.config.driver
            )
        }
    }

    // MARK: - User management, DataSource family
    //
    // Mongo's `createUser` command takes its initial role list directly (one
    // round trip), unlike SQL's CREATE USER + N separate GRANT statements, so
    // there is no design or statement preview model here. Both writes go
    // through `DataSourceWriteGate`, like every other write to the store.

    public func loadDataSourceUsers() async throws -> [DataSourceUserInfo] {
        guard let dataSourceSession else { throw DataSourceError.notConnected }
        do {
            let users = try await dataSourceSession.live.sending(isWrite: false) { try await $0.listUsers() }
            toolScreens.accounts = ToolScreens.Accounts(list: users)
            return users
        } catch {
            toolScreens.accounts = ToolScreens.Accounts(failure: error.localizedDescription)
            throw error
        }
    }

    /// Creates a user, asking first on a production connection. Returns an
    /// error message, also when the confirmation was declined, and nil on
    /// success.
    public func createDataSourceUser(
        username: String, password: String, roles: [String],
        presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> String? {
        guard let dataSourceSession else { return L("No connection") }
        return await DataSourceWriteGate.applyCreateUser(
            username: username, password: password, roles: roles, on: dataSourceSession, presenter: presenter
        )
    }

    /// Drops a user once its name was typed, on every connection. Returns an
    /// error message, also when the confirmation was declined, and nil on
    /// success. A server error is returned as the server worded it, as the
    /// SQL side's `dropAccount(_:)` does.
    public func dropDataSourceUser(
        username: String, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> String? {
        guard let dataSourceSession else { return L("No connection") }
        return await DataSourceWriteGate.applyDropUser(username: username, on: dataSourceSession, presenter: presenter)
    }

 // MARK: - Table designer

    /// The statements of a new table, to show and then run. `onApplied` runs
    /// once they are.
    func reviewNewTable(_ design: TableDesign, onApplied: @escaping @MainActor () -> Void) -> ReviewChangesSheetModel? {
        guard let session else { return nil }
        return review(TableAlteration(
            original: SchemaDesign(tables: []), edited: SchemaDesign(tables: [placed(design)]), driver: session.config.driver
        ), onApplied: onApplied)
    }

    /// A new table is made in the database that is listed.
    func placed(_ design: TableDesign) -> TableDesign {
        var design = design
        design.catalog = design.catalog ?? listedDatabase
        return design
    }

    /// The other designers with edits that can run together with those of
    /// `draft`: on the same database, complete, and with nothing left to
    /// confirm.
    func designs(beside draft: TableDesignDraft) -> [TableDesignDraft] {
        let open = tabs.compactMap { tab -> TableDesignDraft? in
            switch tab {
            case .alterTable(let other): other
            case .tool(.newTable): newTableDraft
            default: nil
            }
        }
        return open.filter { other in
            guard other !== draft, other.hasEdits, other.design.isValid,
                  placed(other.design).catalog == placed(draft.design).catalog else { return false }
            return review(of: other).allowsApply(
                acknowledging: other.acknowledgedDrops, conversions: other.acknowledgedConversions
            )
        }
    }

    func review(of draft: TableDesignDraft) -> AlterationReview {
        draft.createsTable ? newTableReview(draft.design) : alterReview(original: draft.original, edited: draft.design)
    }

    private func alteration(of drafts: [TableDesignDraft]) -> TableAlteration? {
        guard let session else { return nil }
        return TableAlteration(
            original: SchemaDesign(tables: drafts.filter { !$0.createsTable }.map(\.original)),
            edited: SchemaDesign(tables: drafts.map { placed($0.design) }), driver: session.config.driver
        )
    }

    /// What stops the edits of `drafts` from running as one change although
    /// each could run by itself, such as tables that swap their names.
    func blockedTogether(_ drafts: [TableDesignDraft]) -> [BlockedEdit] {
        alteration(of: drafts)?.plan.blocked ?? []
    }

    /// One review for all of `drafts`. The first is the designer it was
    /// opened from, which closes itself; the others are closed here, except
    /// those edited in a window of their own while the review was open.
    func review(_ drafts: [TableDesignDraft], onApplied: @escaping @MainActor () -> Void) -> ReviewChangesSheetModel? {
        guard let together = alteration(of: drafts) else { return nil }
        let reviewed = drafts.map(\.design)
        return review(together) { [weak self] in
            guard let self else { return }
            for (draft, design) in zip(drafts, reviewed).dropFirst() where draft.design == design {
                let id = draft === newTableDraft ? WorkspaceTab.tool(.newTable).id : WorkspaceTab.alterTable(draft).id
                if detachedTabIDs.contains(id) { closeDetachedTab(id) } else { closeTab(id: id) }
            }
            onApplied()
        }
    }

    /// Another designer for a new table beside the one that is open, for
    /// tables that refer to each other.
    func openAnotherNewTable() {
        openTab(.alterTable(TableDesignDraft(startOfNewTable, createsTable: true)))
    }

    /// The tables that open designers are about to create.
    var plannedTables: [TableRef] {
        tabs.compactMap { tab -> TableRef? in
            let draft: TableDesignDraft? = switch tab {
            case .alterTable(let draft): draft.createsTable ? draft : nil
            case .tool(.newTable): newTableDraft
            default: nil
            }
            guard let design = draft?.design, !design.name.isEmpty else { return nil }
            return TableRef(database: design.database, name: design.name, catalog: design.catalog)
        } + tablesPlannedOnDiagrams
    }

    /// What keeps the statements of a new table from being reviewed.
    func newTableReview(_ design: TableDesign) -> AlterationReview {
        guard let session else { return AlterationReview() }
        return AlterationReview(plan: design.creationPlan(for: session.config.driver))
    }

    /// Applies a table design through the single SQL path, then refreshes
    /// the sidebar. Returns an error message on failure, nil on success.
    /// `authorization` approves the statements where they were shown.
    public func applyTableDesign(_ design: TableDesign, authorization: WriteAuthorization? = nil) async -> String? {
        guard let session else { return L("No connection") }
        return await apply(TableAlteration(
            original: SchemaDesign(tables: []), edited: SchemaDesign(tables: [placed(design)]), driver: session.config.driver
        ), authorization: authorization)
    }

    /// Opens the table referenced by a foreign key, filtered to the referenced
 /// row. No-op if the referenced table isn't in the object list.
    /// `source` is the table the key belongs to; the referenced one is in the
    /// same database.
    public func jumpToReference(_ fk: ForeignKeyInfo, value: BerryValue, from source: SchemaObject) {
        guard let session else { return }
        guard let object = objects.first(where: {
            $0.kind == .table && $0.catalog == source.catalog
                && (fk.referencedSchema == nil || $0.database?.caseInsensitiveCompare(fk.referencedSchema!) == .orderedSame)
                && $0.name.caseInsensitiveCompare(fk.referencedTable) == .orderedSame
        }) else { return }
        let clause = "\(session.dialect.quoteIdentifier(fk.referencedColumn)) = \(session.dialect.literal(value))"
        let tabID = WorkspaceTab.tableID(of: object)
        if let index = tabs.firstIndex(where: { $0.id == tabID }) {
            guard case .table(let state) = tabs[index] else { return }
            // The answer can come later, when nothing is opened from that tab
            // any more.
            let origin = openingTabID
            let show: @MainActor () -> Void = { [self] in
                selectedObjectID = object.id
                if let origin { open(from: origin) { activeTabID = tabID } } else { activeTabID = tabID }
            }
            // The rows stay as they are during a save.
            guard !state.isApplying else { return show() }
            // Not before the answer: behind Cancel, the rows of the other
            // table would look like those of the jump.
            confirmingReread(of: tabs[index]) { [self] in
                // It can have been closed in another window meanwhile.
                guard case .table(let open)? = tab(for: tabID), open === state else { return }
                show()
                state.setFilterAndReload(clause, session: session)
            }
            return
        }
        selectedObjectID = object.id
        let state = TableTabState(object: object)
        state.filterClause = clause
        state.load(session: session, catalog: catalog)
        tabs.append(.table(state))
        activeTabID = tabID
    }

    // MARK: - Detached tab windows

    /// Tabs currently living in their own window — still in `tabs` (their
    /// documents stay alive) but in no pane.
    public private(set) var detachedTabIDs: Set<String> = []

    /// What the diagrams and the designers of a connection plan for the tables
    /// of each of its databases. It outlives the tabs when the connection is
    /// opened again after it was lost.
    @ObservationIgnored var plannedSchemas: [PlannedSchemaKey: SchemaEdits] = [:]

    /// The tab in a window of its own that something is opened from now.
    @ObservationIgnored private var openingTabID: String?
    /// The windows of those tabs.
    @ObservationIgnored let detachedWindows = DetachedWindows()

    /// Runs `open`, which opens a tab or shows one that is open, because
    /// somebody asked for it in the tab `tabID`. When that one has a window
    /// of its own, a new tab comes to the same window: the main one can be
    /// behind it or closed. For a tab of the main window that one comes to
    /// the front.
    func open(from tabID: String, _ open: () -> Void) {
        guard detachedTabIDs.contains(tabID) else { return open() }
        if isClosed { dropTabsOfClosedWindow() }
        let earlier = openingTabID
        openingTabID = tabID
        defer { openingTabID = earlier }
        open()
    }

    /// Whether the tab that is to be shown is, or now gets, in a window of
    /// its own.
    private func showsInWindowOfItsOwn(_ id: String) -> Bool {
        if detachedTabIDs.contains(id) {
            showDetachedTab?(id)
            return true
        }
        guard let openingTabID else { return false }
        let isInMainWindow = groups.contains { $0.tabIDs.contains(id) }
        if tab(for: id)?.staysInMainWindow == true {
            bringWindowToFront()
            return false
        }
        guard isClosed || !isInMainWindow else {
            bringWindowToFront()
            return false
        }
        let detached = detachTab(id)
        detachedWindows.open(detached, beside: openingTabID)
        showDetachedTab?(detached)
        return true
    }

    /// What the closed main window showed of the database is not read any
    /// more, so it is opened anew. The other tabs stay: they can hold work.
    private func dropTabsOfClosedWindow() {
        for tab in tabs where !detachedTabIDs.contains(tab.id) {
            switch tab {
            case .diagram, .object, .chart: closeTab(id: tab.id)
            default: break
            }
        }
    }

    /// What the New Table tab holds, while it is open.
    private(set) var newTableDraft: TableDesignDraft?
    /// What the Users tab lists.
    let usersModel = DatabaseUsersModel()
    @ObservationIgnored private(set) lazy var findingsModel = newFindingsModel()
    @ObservationIgnored let relationshipChecks = RelationshipChecks()
    /// The check in Insights.
    @ObservationIgnored private(set) lazy var relationshipRows = newInsightsRows()
    /// The one reading of a production database.
    @ObservationIgnored private(set) lazy var productionCheck = ProductionCheck { [weak self] in _ = try await self?.checkOnce() }
    @ObservationIgnored private(set) lazy var routinesModel = makeRoutinesModel()
    @ObservationIgnored private(set) lazy var productionRoutines = makeProductionRoutines()
    /// What the other tools have on the screen.
    @ObservationIgnored var toolScreens = ToolScreens()
    /// Asks before unsaved work is lost; a test answers here instead.
    @ObservationIgnored var askAboutUnsavedWork: UnsavedWork.Asker = UnsavedWorkAlert.ask
    /// The step that waits until a text is saved.
    var waitingStep: WaitingStep?

    /// Move a tab out of its pane into an independent window. The caller opens
    /// the window; the document keeps running against the shared session.
    ///
    /// - Returns: the ID that the tab has from now on, for the window. That of
    ///   a diagram or a designer no longer has the name of the table in it: a
    ///   rename would otherwise take the window away, with the review that is
    ///   open in it and the changes that are still planned.
    @discardableResult
    public func detachTab(_ tabID: String) -> String {
        for gi in groups.indices {
            removeTab(tabID, fromGroupAt: gi)
        }
        pruneEmptyGroups()
        let window = "window:\(UUID().uuidString)"
        switch tab(for: tabID) {
        case .diagram(let state)?: state.windowID = window
        case .alterTable(let draft)?: draft.windowID = window
        default:
            detachedTabIDs.insert(tabID)
            return tabID
        }
        detachedTabIDs.insert(window)
        return window
    }

    /// The detached window closed → the tab is gone for real (same as closing
    /// it in a pane).
    public func closeDetachedTab(_ tabID: String) {
        guard detachedTabIDs.remove(tabID) != nil else { return }
        if !groups.contains(where: { $0.tabIDs.contains(tabID) }) {
            disposeTab(tabID)
        }
        if isWithoutWindow { endWithLastWindow() }
    }

    /// Opens the ALTER designer for a table as a tab, or focuses the open
    /// one. `design` has just been read from the server, so a designer
    /// without edits takes it: the table can have changed since.
    public func openAlterTable(_ design: TableDesign) {
        showDesigner(plannedSchema(in: design.catalog).take(design))
    }

    /// The designer of a draft, which a diagram can have changed too.
    func showDesigner(_ draft: TableDesignDraft) {
        // It can have had a window that is closed by now.
        if !hasDesigner(of: draft) { draft.windowID = nil }
        let tab = WorkspaceTab.alterTable(draft)
        if let place = tabs.firstIndex(where: { $0.id == tab.id }) {
            // Without a connection no plan keeps the drafts, so the designer
            // that is open can have another one of the same table.
            if case .alterTable(let open) = tabs[place], !open.hasEdits { tabs[place] = tab }
        } else {
            tabs.append(tab)
        }
        activeTabID = tab.id
    }

 /// Open (or focus) a tool as a tab instead of a modal.
    /// Tools are singletons — one History tab, one Processes tab, etc.
    public func openTool(_ kind: WorkspaceToolKind) {
        let tabID = "tool:\(kind.rawValue)"
        // Opened by its own button, Schema History starts at the newest
        // change, not where the line above the object list last sent it.
        if kind == .timeline { timelineStart = nil }
        if !tabs.contains(where: { $0.id == tabID }) {
            if kind == .timeline { (timelineObject, routineOfHistory) = (nil, nil) }
            if kind == .newTable { newTableDraft = TableDesignDraft(startOfNewTable, createsTable: true) }
            if kind == .importCSV { csvImport = makeCSVImport() }
            if kind == .processes { processes = makeProcessList() }
            if kind == .compareSchemas { schemaCompare = makeSchemaCompare() }
            if kind == .statements { statements = session.map(makeStatementList) }
            tabs.append(.tool(kind))
        }
        // In a pane as well, it would be two views with a selection each.
        if detachedTabIDs.contains(tabID) { showDetachedTab?(tabID) } else { activeTabID = tabID }
    }

    /// Opens one of `WorkspaceScreens`, or shows its tab when that is open.
    /// Nothing happens when no screen has that id.
    public func openScreen(_ id: String) {
        guard let screen = WorkspaceScreens.screen(id) else { return }
        let opened = WorkspaceTab.screen(id)
        if tab(for: opened.id) == nil {
            screen.onOpen(self)
            tabs.append(opened)
        }
        activeTabID = opened.id
    }

    private func makeCSVImport() -> ImportCSVModel {
        ImportCSVModel(
            driver: session?.config.driver, objects: { [weak self] in self?.objects ?? [] },
            characterSet: { [weak self] in await self?.characterSetOfNewTables() }
        )
    }

    private var startOfNewTable: TableDesign {
        TableDesign(
            database: availableSchemas.first,
            columns: [ColumnDesign(name: "id", type: "INTEGER", isNullable: false, isPrimaryKey: true)],
            catalog: listedDatabase
        )
    }

 /// Opens a chat-rendered Mermaid diagram as its own tab — the
    /// zoomable, full-size counterpart to the small inline chat block. Always
    /// creates a new tab (mirrors `newEditorTab`), since re-opening the same
    /// diagram from a different message is a distinct thing to look at.
    public func openMermaidDiagram(source: String, title: String? = nil) {
        mermaidDiagramCounter += 1
        let state = MermaidTabState(source: source, title: title ?? L("Diagram") + " \(mermaidDiagramCounter)")
        tabs.append(.mermaidDiagram(state))
        activeTabID = "mermaidDiagram:\(state.id.uuidString)"
    }

    /// Adds a tab whose ID no open tab has, and shows it.
    func openTab(_ tab: WorkspaceTab) {
        tabs.append(tab)
        activeTabID = tab.id
    }

    public func newEditorTab(text: String = "", title: String? = nil) {
        editorCounter += 1
        let resolved = SnippetPlaceholder.resolve(text)
        openEditor(EditorDocument(title: title ?? L("Untitled"), text: resolved.text), selecting: resolved.selection)
    }

    /// Opens a text that a server gave, as it is.
    func openServerStatement(_ text: String) {
        let document = EditorDocument(title: L("Untitled"), text: text)
        document.holdsServerText = true
        openEditor(document)
    }

    private func openEditor(_ document: EditorDocument, selecting selection: NSRange? = nil) {
 document.pendingFocus = true // caret lands in the new editor
 document.pendingSelection = selection // pre-select the snippet's first placeholder
        tabs.append(.editor(document))
        activeTabID = "editor:\(document.id.uuidString)"
        persistEditor(document)
        logWorkspaceAction("tab_opened", description: "Opened SQL tab \"\(document.title)\"")
    }

    /// An editor tab that leaves the one in front where it is, for a text
    /// that has to outlive the sheet which is open there.
    private func openBehind(_ text: String, title: String) {
        let document = EditorDocument(title: title, text: text)
        tabs.append(.editor(document))
        ensureFocusedGroup()
        if let place = groups.firstIndex(where: { $0.id == focusedGroupID }) {
            groups[place].tabIDs.append(WorkspaceTab.editor(document).id)
        }
        persistEditor(document)
    }

    /// A tab with the statements that bring back what a failed run on
    /// `session` removed. The connection can be closed by then, and the tab
    /// stands among those of another one, so its title says where they belong.
    func openRestoring(_ statements: [String], of session: Session) {
        let title = restoringTabTitle(for: statements)
        openBehind(
            statements.map { $0 + ";" }.joined(separator: "\n"),
            title: self.session?.id == session.id ? title : "\(title) (\(session.displayName))"
        )
    }

    /// Maximum file size (1 MB) before warning user about sluggish interactive editing.
    public static let largeSQLFileThreshold: Int64 = 1 * 1024 * 1024
    /// Buffers URLs opened before WorkspaceView mounts (cold start from Finder)
    public static var pendingOpenURLs: [URL] = []

    /// Opens a file of this Mac in an editor. An address on the network, as
    /// a link dragged from a browser has, is refused before anything is read.
    @discardableResult
    public func openSQLFile(at url: URL, bypassLargeCheck: Bool = false) async throws -> EditorDocument? {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        // If already open, focus that tab
        for tab in tabs {
            if case .editor(let doc) = tab, doc.fileURL == url {
                activeTabID = "editor:\(doc.id.uuidString)"
                return doc
            }
        }

        if !bypassLargeCheck {
            // Throws for a file that is not there. A size that is not known
            // can be any, so it is asked about like a large one.
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize.map { Int64($0) }
            if size.map({ $0 > Self.largeSQLFileThreshold }) ?? true {
                pendingLargeFile = LargeFileWarning(url: url, sizeInBytes: size)
                return nil
            }
        }

        // Offload file I/O to background cooperative thread
        let data = try await Task.detached(priority: .userInitiated) {
            try Data(contentsOf: url)
        }.value

        guard let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }

        let doc = EditorDocument(title: url.lastPathComponent, text: content)
        doc.fileURL = url
        doc.isDetached = (session == nil)
        tabs.append(.editor(doc))
        activeTabID = "editor:\(doc.id.uuidString)"
        persistEditor(doc)
        logWorkspaceAction("tab_opened", description: "Opened SQL file \"\(doc.title)\"")
        return doc
    }

    /// Close a tab. With `groupID`, closes it in that pane only (VS Code); the
    /// underlying document survives while it is still open in another pane.
    /// Without `groupID`, closes it everywhere. The document is torn down once
    /// it is no longer shown in any group.
    public func closeTab(id: String, inGroup groupID: String? = nil) {
        if let groupID, let gi = groups.firstIndex(where: { $0.id == groupID }) {
            removeTab(id, fromGroupAt: gi)
        } else {
            for gi in groups.indices { removeTab(id, fromGroupAt: gi) }
        }
        pruneEmptyGroups()
        // Fully dispose the tab only when no pane shows it anymore.
        if !groups.contains(where: { $0.tabIDs.contains(id) }) {
            disposeTab(id)
        }
    }

    public func closeAllTabs() {
        let idsToClose = tabs.map(\.id)
        for id in idsToClose {
            closeTab(id: id)
        }
    }

    private func removeTab(_ id: String, fromGroupAt gi: Int) {
        guard let ti = groups[gi].tabIDs.firstIndex(of: id) else { return }
        groups[gi].tabIDs.remove(at: ti)
        if groups[gi].activeTabID == id {
            groups[gi].activeTabID = groups[gi].tabIDs.indices.contains(ti)
                ? groups[gi].tabIDs[ti]
                : groups[gi].tabIDs.last
        }
    }

    private func pruneEmptyGroups() {
        let emptyIDs = Set(groups.filter { $0.tabIDs.isEmpty }.map(\.id))
        if !emptyIDs.isEmpty {
            groups.removeAll { emptyIDs.contains($0.id) }
            for i in layoutRows.indices {
                layoutRows[i].groupIDs.removeAll { emptyIDs.contains($0) }
            }
            layoutRows.removeAll { $0.groupIDs.isEmpty }
        }
        if !groups.isEmpty, !groups.contains(where: { $0.id == focusedGroupID }) {
            focusedGroupID = groups[0].id
        }
    }

    private func disposeTab(_ id: String) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let closed = tabs[index]
        switch closed {
        case .table(let state):
            state.buffer.cancel()
        case .editor(let document):
            document.cancel()
            // Closing an editor tab discards its persisted session — it must
 // not resurrect on the next connect.
            try? store?.deleteEditorSession(id: document.id)
            logWorkspaceAction("tab_closed", description: "Closed tab \"\(document.title)\"")
        case .tool(.newTable):
            newTableDraft = nil
        case .tool(.importCSV):
            csvImport?.stop()
            csvImport = nil
        case .tool(.processes):
            closeProcessList()
        case .tool(.compareSchemas):
            closeSchemaCompare()
        case .screen(WorkspaceScreen.schemaBaselineID):
            closeSchemaBaseline()
        case .screen(WorkspaceScreen.accessCompareID):
            closeAccessCompare()
        case .screen(WorkspaceScreen.routinesID):
            routinesModel.reset()
            // Nobody could stop it or see that it goes on.
            productionRoutines.stop()
        case .tool(.statements):
            closeStatementList()
        case .diagram(let state):
            closeDiagram(state)
        case .object(let state):
            state.close()
            releaseObjectConnections(after: id)
            logWorkspaceAction("tab_closed", description: "Closed tab \"\(tabs[index].title)\"")
        case .chart(let state):
            logWorkspaceAction("tab_closed", description: "Closed tab \"\(tabs[index].title)\"")
            state.close()
        case .alterTable(let draft):
            forgetUnlessHeld(draft)
        case .tool(let kind):
            toolScreens.forget(kind)
            // Nobody could stop them or see that they go on.
            if kind == .insights {
                productionCheck.stop()
                relationshipRows.close()
            }
            if kind == .users { usersModel.review.stop(isByPerson: false) }
        case .screen, .mermaidDiagram:
            break // no per-tab resources to tear down
        case .collection(let state):
            state.cancel()
        case .mongoShell(let state):
            state.cancel()
            logWorkspaceAction("tab_closed", description: "Closed tab \"\(state.title)\"")
        case .qdrantQuery(let state):
            state.cancel()
            logWorkspaceAction("tab_closed", description: "Closed tab \"\(state.title)\"")
        case .elasticsearchQuery(let state):
            state.cancel()
            logWorkspaceAction("tab_closed", description: "Closed tab \"\(state.title)\"")
        case .dynamoDBQuery(let state):
            state.close()
            logWorkspaceAction("tab_closed", description: "Closed tab \"\(state.title)\"")
        }
        tabs.remove(at: index)
        if case .diagram(let state) = closed { releasePlannedSchema(in: state.subject.catalog) }
    }

    /// Saves the editors' texts and then goes on with `next`. The engine of the
    /// connection they belong to decides which of them hold a password, so
    /// this runs while `session` and `activeProfileID` are still of it.
    private func changeSession(to next: Session?, of profile: ConnectionProfile? = nil) {
        saveEditorTexts()
        session = next
        openedProfile = profile
    }

    /// Closes every tab for a change of connection, after `changeSession(to:)`
    /// saved their texts.
    private func dropTabs() {
        keepPlannedSchemas()
        // Not left to the last reference: a view can hold one for a while.
        for case .chart(let state) in tabs { state.close() }
        for case .object(let state) in tabs { state.close() }
        tabs = []
        unopenedTexts = nil
        savedDiagrams = []
        groups = []
        layoutRows = []
        focusedGroupID = ""
        newTableDraft = nil
        csvImport = nil
        toolScreens = ToolScreens()
        // Until the tab loads again, it would show the accounts of the
        // connection before.
        usersModel.load(from: nil)
        findingsModel.reset()
        relationshipRows.reset()
        routinesModel.reset()
        closeProcessList()
        closeSchemaCompare()
        closeSchemaBaseline()
        closeAccessCompare()
        closeStatementList()
    }

    /// An editor saves its text 800 ms after the last change
    /// (`EditorTabView.schedulePersist`), which is too late for a step that
    /// takes the tab away.
    private func saveEditorTexts() {
        for case .editor(let document) in tabs { persistEditor(document) }
        writeDiagrams()
    }

    // MARK: - Menu-bar actions on the focused editor pane

    /// Run the focused editor from the menu bar (Query menu). `all` runs every
    /// statement; otherwise the statement at the cursor. Mirrors the editor
 /// toolbar's transaction gate so manual transactions still wrap it.
    public func runFocusedEditor(all: Bool = false) {
        guard case .editor(let document) = activeTab, let session else { return }
        // Query exec: the menu Run honors a selection when one
        // exists, otherwise runs everything.
        let mode: EditorDocument.RunMode
        if !all, document.selectedRange.length > 0 {
            mode = .current(selection: document.selectedRange)
        } else {
            mode = .all
        }
        confirmingReread(of: .editor(document)) { [transaction, objects] in
            if !transaction.autoCommit {
                Task {
                    await document.run(mode, on: session, objects: objects, within: transaction)
                }
            } else {
                document.run(mode, on: session, objects: objects)
            }
        }
    }

 /// Pretty-print the focused editor from the menu bar. The editor
    /// view does the formatting so the caret/selection is preserved.
    public func formatFocusedEditor() {
        guard case .editor(let document) = activeTab else { return }
        document.formatRequestID += 1
    }

 /// Split the focused group into a new pane (⌘\). `down` opens a
    /// new grid row; otherwise a new column to the right.
    public func splitFocusedGroup(down: Bool = false) {
        ensureFocusedGroup()
        guard let id = focusedGroup?.id else { return }
        if down { splitDown(id) } else { splitRight(id) }
    }

 /// ⌘/ — toggle line comments in the focused editor.
    public func toggleCommentFocusedEditor() {
        if case .editor(let document) = activeTab {
            document.commentToggleRequestID += 1
        }
    }

    /// Opens the Go to Line box in the focused editor.
    public func goToLineInFocusedEditor() {
        if case .editor(let document) = activeTab {
            document.goToLineRequestID += 1
        }
    }

    /// Whether the focused pane currently shows an editor (menu-item gating).
    public var focusedTabIsEditor: Bool {
        if case .editor = activeTab { return true }
        return false
    }

 // MARK: - Editor session persistence

    /// Files on disk (fileURL != nil) stay on disk and must not duplicate
    /// their content in store.sqlite, and a document over 512 KB stays out
    /// of the store so the app relaunches at once. A text from a server stays
    /// out until it was changed.
    static func storeKeepsText(of document: EditorDocument) -> Bool {
        if document.showsServerText { return false }
        return document.fileURL == nil && document.text.utf8.count <= 512 * 1024
    }

    /// Of a closed window only the tabs in windows of their own are left, until
    /// it comes back.
    private var openTabIDs: [String] {
        tabs.map(\.id).filter { !isClosed || isShownAgain || detachedTabIDs.contains($0) }
    }

    /// Whether another window can open `text`, which is stored for the editor
    /// `id` and not in `openTabIDs`. A main window that is closed gives the
    /// editor up then: it can come back, and would save its text over what was
    /// typed in the other one. The text stays stored. An editor stays here
    /// while it runs something, which can hold the open transaction, and when
    /// its own text is not the stored one, which then exists nowhere else.
    private func givesUpEditor(_ id: String, storedAs text: String) -> Bool {
        guard case .editor(let document)? = tab(for: id) else { return true }
        let isRunning = document.isRunning || document.results.contains { $0.buffer.isStatementRunning }
        guard !isRunning, document.text == text else { return false }
        // Its place in the pane stays until the window comes back: another tab
        // would come to the front there, and read.
        tabs.removeAll { $0.id == id }
        return true
    }

    /// Whether the store holds the text now. A document whose tab is gone is
    /// not saved: its view leaves the screen later and saves once more then,
    /// which would bring a closed tab back, or put the text under the
    /// connection opened next. A text with a password is stored encrypted,
    /// and not at all without a key, which the editor then says.
    @discardableResult
    public func persistEditor(_ document: EditorDocument) -> Bool {
        let isOpen = tabs.contains { $0.id == WorkspaceTab.editor(document).id }
        var lacksKey = false
        defer { if document.lacksTextKey != lacksKey { document.lacksTextKey = lacksKey } }
        guard isOpen, Self.storeKeepsText(of: document), let store else { return false }
        var record = EditorSessionRecord(
            id: document.id,
            profileID: activeProfileID,
            title: document.title,
            text: document.text,
            savedQueryID: document.savedQueryID,
            artifactID: document.artifactID,
            rowLimit: document.autoLimit ?? 0,
            databaseName: databaseWorkspaceTarget?.database
        )
        guard sealPassword(in: &record) else {
            lacksKey = true
            return false
        }
        return (try? store.saveEditorSession(record)) != nil
    }

    /// Encrypts the text of `record` if it holds a password. False when that
    /// cannot be done. An editor saves while a person types, so the Keychain
    /// is not asked here: the key is at hand since the connection was opened.
    private func sealPassword(in record: inout EditorSessionRecord) -> Bool {
        guard SQLSecretRedactor.holdsPassword(record.text, driver: session?.config.driver) else { return true }
        guard let key = seals.keyAtHand else { return false }
        return (try? record.sealText(key: key)) != nil
    }

    /// Encrypts a text with a password that an earlier version stored as it
    /// was typed.
    private func sealEarlierText(_ record: EditorSessionRecord, in store: BerryStore) {
        var sealed = record
        guard !record.text.isEmpty, sealPassword(in: &sealed), sealed.text.isEmpty else { return }
        try? store.replaceEditorText(with: sealed)
    }

    /// Two windows can be on one database, as after a `USE`. A text that is
    /// open in one of them stays there: both would save it over each other.
    private func restoreEditorSessions(profileID: UUID?, key: SymmetricKey?) {
        guard let store, let records = try? store.editorSessions(profileID: profileID).filter(isOfThisDatabase),
              !records.isEmpty else { return }
        let savedTexts = Dictionary(loadSavedQueries().map { ($0.id, $0.sql) }) { first, _ in first }
        let others = Self.openWorkspaces.allObjects.filter { $0 !== self }
        let openElsewhere = Set(others.flatMap(\.openTabIDs))
        var notOpened: [UnopenedTexts.Tab] = []
        for record in records {
            let tabID = "editor:\(record.id.uuidString)"
            guard !openElsewhere.contains(tabID) else { continue }
            // Guard against oversized sessions from past versions that freeze the UI
            if record.text.utf8.count > 512 * 1024 {
                try? store.deleteEditorSession(id: record.id)
                continue
            }
            // The row stays, since the key can be there again another time.
            guard let text = record.openedText(key: key) else {
                notOpened.append(.init(id: record.id, title: record.title))
                continue
            }
            guard others.allSatisfy({ $0.givesUpEditor(tabID, storedAs: text) }) else { continue }
            sealEarlierText(record, in: store)
            let document = EditorDocument(id: record.id, title: record.title, text: text)
            document.savedQueryID = record.savedQueryID
            document.artifactID = record.artifactID
            if let limit = record.rowLimit { document.autoLimit = limit == 0 ? nil : limit }
            // Closing the tab deletes the stored text, so what no saved query
            // and no artifact holds is unsaved.
            document.initialText = record.savedQueryID.flatMap { savedTexts[$0] }
                ?? record.artifactID.flatMap { try? store.latestArtifactVersion(artifactID: $0)?.payload }
                ?? ""
            tabs.append(.editor(document))
        }
        if !notOpened.isEmpty { unopenedTexts = UnopenedTexts(tabs: notOpened, isFinal: key != nil) }
        // Keep "SQL n" numbering monotonic after restore.
        editorCounter = records.count
        guard !tabs.isEmpty else { return }
        // Restore all tabs into a single group (the split is not persisted).
        let group = EditorGroup(
            id: UUID().uuidString,
            tabIDs: tabs.map(\.id),
            activeTabID: tabs.last?.id
        )
        groups = [group]
        layoutRows = [EditorLayoutRow(id: UUID().uuidString, groupIDs: [group.id])]
        focusedGroupID = group.id
    }

 // MARK: - Saved queries

    public private(set) var savedQueries: [SavedQuery] = []
    /// The kept diagrams of the connection.
    var savedDiagrams: [SavedDiagramItem] = []

    public func refreshSavedQueries() {
        savedQueries = loadSavedQueries()
    }

    /// Snippets visible from the active connection: profile-scoped + global.
    public func loadSavedQueries() -> [SavedQuery] {
        (try? store?.savedQueries(profileID: activeProfileID)) ?? []
    }

    /// Persists a snippet. `global == true` makes it usable from any
    /// connection (profileID nil); otherwise it is scoped to the active one.
    public func saveSavedQuery(name: String, sql: String, folder: String?, global: Bool) {
        let trimmedFolder = folder?.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = SavedQuery(
            profileID: global ? nil : activeProfileID,
            name: name,
            sql: sql,
            folder: (trimmedFolder?.isEmpty ?? true) ? nil : trimmedFolder
        )
        let isStored = write(query)
 // Link the tab to its saved query and take the saved name:
        // later ⌘S saves update the same record, like a file.
        if case .editor(let document) = activeTab, document.text == sql {
            if isStored { document.initialText = sql }
            document.title = name
            document.savedQueryID = query.id
            persistEditor(document)
        }
        if case .mongoShell(let state) = activeTab, state.text == sql {
            if isStored { state.initialText = sql }
            state.title = name
            state.savedQueryID = query.id
        }
    }

    /// ⌘S — save the active editor's SQL to saved queries under its tab name,
    /// upserting by name so repeated saves update rather than duplicate
 ///
    public func saveCurrentSQL() {
        guard case .editor(let document) = activeTab,
              !document.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let name = document.title
        let existing = ownSavedQuery(named: name)
        let query = SavedQuery(
            id: existing?.id ?? UUID(),
            profileID: existing?.profileID ?? activeProfileID,
            name: name,
            sql: document.text,
            folder: existing?.folder,
            createdAt: existing?.createdAt ?? Date(),
            updatedAt: Date()
        )
        if write(query) { document.initialText = document.text }
    }

    /// One of this connection. A query for all connections, or of a deleted
    /// one, is not overwritten because a tab has its name.
    private func ownSavedQuery(named name: String) -> SavedQuery? {
        loadSavedQueries().first { $0.name == name && $0.profileID == activeProfileID }
    }

    /// Whether the query is in the store now.
    private func write(_ query: SavedQuery) -> Bool {
        guard let store else { return false }
        do {
            try store.saveSavedQuery(query)
            return true
        } catch {
            storeError = error.localizedDescription
            return false
        }
    }

    /// A saved query or an artifact holds the text of `tab` now.
    private func markSaved(_ tab: WorkspaceTab) {
        switch tab {
        case .editor(let document): document.initialText = document.text
        case .mongoShell(let state): state.initialText = state.text
        case .qdrantQuery(let state): state.markSaved()
        case .elasticsearchQuery(let state): state.initialText = state.rawJSON
        case .table, .tool, .screen, .alterTable, .mermaidDiagram, .diagram, .object, .chart, .collection, .dynamoDBQuery: break
        }
    }

    // MARK: - Backups (feature/04)

    /// Past backups for the active connection, newest first.
    public internal(set) var backupFiles: [BackupFile] = []
    /// Folders with backups that are not in `backupFiles`.
    var unreachableBackupFolders: [UnreachableBackupFolder] = []

    /// Per-connection key for the backups directory — stable across restarts
    /// (profile id) so a connection's backups persist, falling back to its name.
    private var backupKey: String {
        session?.profileID?.uuidString
            ?? dataSourceSession?.profileID?.uuidString
            ?? session?.displayName
            ?? dataSourceSession?.displayName
            ?? "default"
    }

    var backupLocations: BackupLocations { BackupLocations(key: backupKey) }

    /// The folders of the listed backups. Holds the access to those that a
    /// person chose, for a restore, a check or a move to the Trash.
    private var listedBackupLocations: [BackupLocation] = []

    public func refreshBackups() {
        let locations = backupLocations.all
        listedBackupLocations = locations
        unreachableBackupFolders = backupLocations.unreachable
        Task {
            let files = await Task.detached {
                locations.flatMap { BackupsFolder.list(in: $0.url, onlyRecognized: $0.isChosen) }
                    .sorted { $0.modified > $1.modified }
            }.value
            self.backupFiles = files
        }
    }

    func deleteBackup(_ file: BackupFile, isConfirmed: Bool = false) throws -> BackupDeletion {
        defer { refreshBackups() }
        return try BackupsFolder.delete(file, isConfirmed: isConfirmed)
    }

    public func deleteSavedQuery(id: UUID) {
        try? store?.deleteSavedQuery(id: id)
    }

 /// Save button on a Qdrant query tab: update the linked
    /// saved query if any, otherwise create one under the tab title carrying the
    /// canonical JSON — the vector analogue of `saveCurrentSQL`.
    public func saveActiveQdrantQuery() {
        guard case .qdrantQuery(let state) = activeTab else { return }
        // The JSON follows the form only on a run or a change of mode.
        if state.mode == .form { state.syncFormToJSON() }
        guard !state.rawJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if updateLinkedSavedQuery() { return }
        let name = state.title
        let existing = ownSavedQuery(named: name)
        let query = SavedQuery(
            id: existing?.id ?? UUID(),
            profileID: existing?.profileID ?? activeProfileID,
            name: name, sql: state.rawJSON, folder: existing?.folder,
            createdAt: existing?.createdAt ?? Date(), updatedAt: Date()
        )
        state.savedQueryID = query.id
        if write(query) { state.markSaved() }
    }

    public func saveActiveElasticsearchQuery() {
        guard case .elasticsearchQuery(let state) = activeTab,
              !state.rawJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if updateLinkedSavedQuery() { return }
        let name = state.title
        let existing = ownSavedQuery(named: name)
        let query = SavedQuery(
            id: existing?.id ?? UUID(),
            profileID: existing?.profileID ?? activeProfileID,
            name: name, sql: state.rawJSON, folder: existing?.folder,
            createdAt: existing?.createdAt ?? Date(), updatedAt: Date()
        )
        state.savedQueryID = query.id
        if write(query) { state.initialText = state.rawJSON }
    }

 // MARK: - Per-connection AI settings

    public func loadAISetting(profileID: UUID) -> AIConnectionSetting? {
        guard let store else { return nil }
        switch seals.state(for: store, retrying: false) {
        case .off: return try? store.aiSetting(profileID: profileID)
        case .locked: return AIConnectionSetting.strict(profileID: profileID)
        case .on(let key):
            let mayRun = ProductionAutoRun.isChosen(for: profileID, defaults: .standard)
            return try? store.aiSetting(profileID: profileID, key: key, mayRunOnProduction: mayRun)
        }
    }

    public func saveAISetting(_ setting: AIConnectionSetting) {
        guard let store else { return }
        switch seals.state(for: store, retrying: false) {
        case .off: try? store.saveAISetting(setting)
        case .locked: break
        case .on(let key):
            let mayRun = ProductionAutoRun.isChosen(for: setting.profileID, defaults: .standard)
            try? store.saveAISetting(setting, key: key, mayRunOnProduction: mayRun)
        }
    }

    /// SQL currently in the active editor tab — used by "Save Query…".
    public var activeEditorSQL: String? {
        if case .editor(let document) = activeTab { return document.text }
        return nil
    }

    /// The text of the active tab when that is a query, for the tools of the
    /// assistant that write into it.
    public func activeTabSnapshot() -> ActiveTabSnapshot? { activeTab.flatMap { givenSnapshot(of: $0) } }

    /// Panes in the order the UI numbers them: rows top→bottom, groups within a
 /// row left→right, so pane 1 is the top(-left) one.
    private var orderedGroups: [EditorGroup] {
        layoutRows.flatMap(\.groupIDs).compactMap { id in groups.first { $0.id == id } }
    }

    /// The pane number the UI shows for a group (1 = top), or nil if not laid out.
    public func paneNumber(of groupID: String) -> Int? {
        orderedGroups.firstIndex { $0.id == groupID }.map { $0 + 1 }
    }

    /// Every open pane, numbered as the UI shows them, for the AI `get_open_tabs`
 /// tool so it can disambiguate a split before acting.
    public func openTabsSnapshot() -> OpenTabsSnapshot? {
        let ordered = orderedGroups
        guard !ordered.isEmpty else { return nil }
        let panes: [OpenTabsSnapshot.Pane] = ordered.enumerated().compactMap { index, group in
            guard let tab = tab(for: group.activeTabID ?? "") else { return nil }
            return OpenTabsSnapshot.Pane(
                id: tab.id,
                number: index + 1,
                focused: group.id == focusedGroupID,
                kind: tab.kindName,
                title: tab.title,
                sql: (givenSnapshot(of: tab)?.text).map { withoutSecrets($0) }
            )
        }
        return OpenTabsSnapshot(panes: panes)
    }

    /// Every open tab across every pane (unlike `openTabsSnapshot()`, which
    /// only carries each pane's active tab), for the AI `get_ui_state`/
 /// `query_ui_graph` tools.
    public func uiGraphSnapshot() -> UIGraphSnapshot? {
        let ordered = orderedGroups
        guard !ordered.isEmpty else { return nil }
        let panes = ordered.enumerated().map { index, group in
            UIGraphSnapshot.Pane(
                id: group.id, number: index + 1, focused: group.id == focusedGroupID,
                tabIDs: group.tabIDs
            )
        }
        let tabInfos = tabs.map { UIGraphSnapshot.Tab(id: $0.id, kind: $0.kindName, title: $0.title) }
        return UIGraphSnapshot(panes: panes, tabs: tabInfos, activeTabID: activeTabID)
    }

    /// Statements for the AI `run_tab_statements`/`explain_query` tools, mapping
 /// the tool's "all"/"selection"/"cursor" onto `EditorDocument.RunMode`.
    /// Throws when the text cannot be cut into statements, and for those that
    /// only the user can run.
    public func activeEditorStatements(for which: String) throws -> [String] {
        switch activeTab {
        case .editor(let document):
            if document.showsServerText { throw ServerStatementForUser() }
            let mode: EditorDocument.RunMode
            switch which {
            case "selection": mode = .current(selection: document.selectedRange)
            case "cursor": mode = .current(selection: nil)
            default: mode = .all
            }
            return try document.statements(for: mode, driver: session?.config.driver)
        case .mongoShell(let state):
            let text = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [text]
        case .qdrantQuery(let state):
            let text = state.rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [text]
        case .elasticsearchQuery(let state):
            let text = state.rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [text]
        default:
            return []
        }
    }

    /// The store that the text of `query` is for, nil for SQL. One of the open
    /// connection is for that one. One that every connection offers can be for
    /// another kind, which its text tells; when it does not, a query for all
    /// is taken for one of the open connection, and one of a deleted
    /// connection for SQL.
    private func kind(ofTabFor query: SavedQuery) -> DataSourceKind? {
        let open = dataSourceSession?.kind
        if query.profileID != nil, query.profileID == activeProfileID { return open }
        return ScriptKind.of(query.sql) ?? (query.profileID == nil ? open : nil)
    }

 /// The saved query the active editor is linked to, if any.
    public var activeEditorSavedQueryID: UUID? {
        switch activeTab {
        case .editor(let document): return document.savedQueryID
        case .mongoShell(let state): return state.savedQueryID
        case .qdrantQuery(let state): return state.savedQueryID
        case .elasticsearchQuery(let state): return state.savedQueryID
        default: return nil
        }
    }

    /// Open a saved query as a linked tab: re-opening focuses the
    /// existing tab; otherwise a new tab is created carrying the query's name
    /// and the link used by ⌘S. The kind of the tab is `kind(ofTabFor:)`.
    public func openSavedQuery(_ query: SavedQuery) {
        for tab in tabs {
            switch tab {
            case .editor(let document) where document.savedQueryID == query.id:
                activeTabID = tab.id
                return
            case .mongoShell(let state) where state.savedQueryID == query.id:
                activeTabID = tab.id
                return
            case .qdrantQuery(let state) where state.savedQueryID == query.id:
                activeTabID = tab.id
                return
            case .elasticsearchQuery(let state) where state.savedQueryID == query.id:
                activeTabID = tab.id
                return
            default:
                continue
            }
        }
        switch kind(ofTabFor: query) {
        case .document:
            let state = MongoShellTabState(title: query.name, text: query.sql)
            state.savedQueryID = query.id
            state.pendingFocus = true
            tabs.append(.mongoShell(state))
            activeTabID = "mongoShell:\(state.id.uuidString)"
        case .vector:
 // Qdrant saved queries persist the canonical JSON in `sql`.
            let state = QdrantQueryTabState(title: query.name, rawJSON: query.sql)
            state.savedQueryID = query.id
            state.pendingFocus = true
            tabs.append(.qdrantQuery(state))
            activeTabID = "qdrantQuery:\(state.id.uuidString)"
        case .search:
            // Elasticsearch saved queries persist the canonical JSON in `sql`
 // same as Qdrant.
            let state = ElasticsearchQueryTabState(title: query.name, rawJSON: query.sql)
            state.savedQueryID = query.id
            state.pendingFocus = true
            tabs.append(.elasticsearchQuery(state))
            activeTabID = "elasticsearchQuery:\(state.id.uuidString)"
        case nil:
            let document = EditorDocument(title: query.name, text: query.sql)
            document.savedQueryID = query.id
            document.pendingFocus = true
            tabs.append(.editor(document))
            activeTabID = "editor:\(document.id.uuidString)"
            persistEditor(document)
        }
    }

 // MARK: - Artifacts

    public private(set) var artifacts: [Artifact] = []
    /// The tabs opened for one version of an artifact, by the ID of the
    /// version.
    @ObservationIgnored private var openedVersions: [ArtifactVersion.ID: OpenedVersion] = [:]

    public func refreshArtifacts() {
        guard let profileID = activeProfileID else { artifacts = []; return }
        artifacts = (try? store?.artifacts(profileID: profileID)) ?? []
    }

    public func deleteArtifact(id: UUID) {
        try? store?.deleteArtifact(id: id)
    }

 /// Candidates for the composer's `@{...}` mention autocomplete
 /// this connection's artifacts plus its relational
    /// schema objects, filtered by `query`. Reads artifacts fresh from the
    /// store each call rather than the cached `artifacts` property (which
    /// only updates on an explicit `refreshArtifacts()`) so a mention typed
    /// right after saving/running something sees it immediately.
    public func matchingArtifactMentions(query: String) -> [ArtifactMentionItem] {
        guard let profileID = activeProfileID else { return [] }
        let artifacts = (try? store?.artifacts(profileID: profileID)) ?? []
        return ArtifactMentionItem.filter(artifacts: artifacts, objects: objects, query: query)
    }

 /// Look up the artifact linked to a tab by its `WorkspaceTab.id`
    /// — lets the AI's tool executor accumulate versions onto the same
    /// artifact across repeated tool calls against the same tab instead of
    /// creating a new one each time.
    public func artifactID(forTab tabID: String) -> UUID? {
        for tab in tabs where tab.id == tabID {
            switch tab {
            case .editor(let document): return document.artifactID
            case .mongoShell(let state): return state.artifactID
            case .qdrantQuery(let state): return state.artifactID
            case .elasticsearchQuery(let state): return state.artifactID
            default: return nil
            }
        }
        return nil
    }

 /// Links a tab to an artifact the AI's tool executor just created
    /// — mirrors how `openSavedQuery`/`saveArtifact` set the link from the UI side.
    public func setArtifactID(_ artifactID: UUID, forTab tabID: String) {
        for tab in tabs where tab.id == tabID {
            switch tab {
            case .editor(let document):
                document.artifactID = artifactID
                persistEditor(document)
            case .mongoShell(let state):
                state.artifactID = artifactID
            case .qdrantQuery(let state):
                state.artifactID = artifactID
            case .elasticsearchQuery(let state):
                state.artifactID = artifactID
            default:
                break
            }
            return
        }
    }

    /// The active tab's raw text/JSON, for any of the three query/tab kinds
    /// an artifact can be saved from — unlike `activeEditorSQL` (SQL-only,
    /// used by "Save Query…"), this also covers Mongo shell/Qdrant tabs.
    public var activeArtifactPayload: String? { activeTab.flatMap { artifactPayload(of: $0) } }

    private func artifactPayload(of tab: WorkspaceTab) -> String? {
        switch tab {
        case .editor(let document): document.text
        case .mongoShell(let state): state.text
        case .qdrantQuery(let state): state.rawJSON
        case .elasticsearchQuery(let state): state.rawJSON
        default: nil
        }
    }

    /// Open an artifact as a linked tab: re-opening focuses the existing tab
    /// if one is still open for it; otherwise loads the latest version into a
    /// new tab of the right kind and links it (mirrors `openSavedQuery`
    /// exactly). A schema-object artifact (table/view/trigger/function) has
    /// no separate linking state — it's a live pointer, so "opening" it is
    /// just opening the live object itself via `select(_:)`, the same as
    /// `TableTabState`/`CollectionTabState` already do from stable
    /// name-derived ids.
 /// Opens an artifact by id — resolves it from local storage
    /// first, since a mention and a chip in the AI panel only carry the id,
    /// not the full record. A click on a chip opens the version of its answer
    /// instead (`openArtifact(id:version:)`).
    ///
    /// `[AIARTIFACT]` tracing: the caller of a mention shows nothing of a
    /// failure, and the result does not tell no store from a throwing query,
    /// so log which.
    @discardableResult
    func openArtifact(id: UUID) -> OpenedResult {
        guard let store else {
            DiagnosticLog.default.event("artifact open failed", detail: "no store id=\(id.uuidString)")
            return .notFound
        }
        let found: Artifact?
        do {
            found = try store.artifact(id: id)
        } catch {
            DiagnosticLog.default.event(
                "artifact open failed", detail: "store threw id=\(id.uuidString) error=\(error)"
            )
            return .notFound
        }
        guard let artifact = found else {
            DiagnosticLog.default.event("artifact open failed", detail: "no row id=\(id.uuidString)")
            return .noLongerKept
        }
        DiagnosticLog.default.event(
            "artifact open",
            detail: "kind=\(artifact.kind) title=\(artifact.title) objectRef=\(artifact.objectRef ?? "nil")"
        )
        return openNewest(of: artifact)
    }

 /// Opens a table/view by its `SchemaObject.id` — a user's own
    /// chat bubble linkifies an `@{Name}` mention that resolves to a live
    /// object the same way an artifact chip does, but only ever carries the
    /// id string, not the full object.
    public func selectObject(id: String) {
        guard let object = objects.first(where: { $0.id == id }) else { return }
        select(object)
    }

    public func openArtifact(_ artifact: Artifact) { _ = openNewest(of: artifact) }

    private func openNewest(of artifact: Artifact) -> OpenedResult {
        switch artifact.kind {
        case .table, .view, .trigger, .function:
            return selectObject(of: artifact) ? .opened : .notFound
        case .other:
            DiagnosticLog.default.event(
                "artifact open failed", detail: "kind=.other not openable title=\(artifact.title)"
            )
            return .notFound
        case .unknown(let raw):
            // The buttons that open it are disabled; this covers any other
            // caller. A tab for it could write a version the newer build
            // cannot read.
            DiagnosticLog.default.event(
                "artifact open failed", detail: "kind=\(raw) is from a newer version title=\(artifact.title)"
            )
            return .notFound
        case .editorTab, .mongoShell, .qdrantQuery, .elasticsearchQuery:
            break
        }

        // An already-open tab for this artifact is only re-focused. Logged
        // because this path is otherwise indistinguishable from a no-op: if the
        // focus does not visibly land, the click looks ignored.
        if let tab = linkedTab(of: artifact) {
            DiagnosticLog.default.event("artifact refocus existing tab", detail: "tab=\(tab.id)")
            activeTabID = tab.id
            DiagnosticLog.default.event(
                "artifact refocus result",
                detail: "activeTabID=\(activeTabID ?? "nil") groups=\(groups.count)"
            )
            return .opened
        }
        DiagnosticLog.default.event(
            "artifact has no open tab yet",
            detail: "tabs=\(tabs.count) building a new one"
        )

        // No existing tab matched, so a new one must be built from the latest
        // stored version. An artifact row with no version row yet — the tool
        // recorded the artifact but its version write did not land, or landed
        // under a different id — leaves nothing to open and no visible reason.
        guard let store else {
            DiagnosticLog.default.event(
                "artifact open failed", detail: "no store for new tab title=\(artifact.title)"
            )
            return .notFound
        }
        guard let version = try? store.latestArtifactVersion(artifactID: artifact.id) else {
            DiagnosticLog.default.event(
                "artifact open failed",
                detail: "no version rows id=\(artifact.id.uuidString) title=\(artifact.title)"
            )
            return .noLongerKept
        }

        openTab(for: version, of: artifact, isLinked: true)
        return .opened
    }

    /// Opens an artifact as it was at one version, which can be older than
    /// what its tab holds now. Text and results of an open tab are never
    /// replaced: when the linked tab holds something else, the version gets a
    /// tab of its own. That one is not linked, so what the assistant runs
    /// there later is not added to this artifact.
    @discardableResult
    func openArtifact(id: UUID, version number: Int) -> OpenedResult {
        func fail(_ reason: String, _ result: OpenedResult) -> OpenedResult {
            DiagnosticLog.default.event("artifact open failed", detail: "\(reason) id=\(id.uuidString) version=\(number)")
            return result
        }
        guard let store else { return fail("no store", .notFound) }
        do {
            guard let artifact = try store.artifact(id: id) else { return fail("no row", .noLongerKept) }
            // An editor is stored under the open connection, and its text
            // would run there.
            guard activeProfileID == nil || artifact.profileID == activeProfileID else {
                return fail("belongs to another connection", .notFound)
            }
            switch artifact.kind {
            case .table, .view, .trigger, .function: return selectObject(of: artifact) ? .opened : .notFound
            case .other, .unknown: return fail("kind=\(artifact.kind.rawValue)", .notFound)
            case .editorTab, .mongoShell, .qdrantQuery, .elasticsearchQuery: break
            }
            guard let version = try store.artifactVersion(artifactID: id, versionNumber: number) else {
                return fail("no version row", .noLongerKept)
            }
            let isNewest = try store.latestArtifactVersion(artifactID: id)?.id == version.id
            let linked = linkedTab(of: artifact)
            if let tab = tabOpened(for: version) {
                activeTabID = tab.id
            } else if let linked, show(version, in: linked) {
                activeTabID = linked.id
            } else {
                openTab(for: version, of: artifact, isLinked: isNewest && linked == nil)
            }
            return .opened
        } catch {
            return fail("store threw error=\(error)", .notFound)
        }
    }

    /// What a tab showed when it was opened for a version.
    private struct OpenedVersion {
        let tabID: String
        let results: [EditorResult.ID]
    }

    /// The tab opened for `version`, while it still shows it: another run or
    /// an edit makes it a tab for something else.
    private func tabOpened(for version: ArtifactVersion) -> WorkspaceTab? {
        guard let opened = openedVersions[version.id], let tab = tabs.first(where: { $0.id == opened.tabID }),
              holdsText(of: version, in: tab), resultIDs(in: tab) == opened.results
        else { return nil }
        return tab
    }

    /// Shows `version` in the linked `tab` where that replaces nothing, and
    /// is false where it would. The assistant's rows do not go into the tab it
    /// runs in, so an editor that holds the statement and has no results yet
    /// is given them here.
    private func show(_ version: ArtifactVersion, in tab: WorkspaceTab) -> Bool {
        guard holdsText(of: version, in: tab) else { return false }
        guard case .editor(let document) = tab else { return true }
        let stored = Self.storedResults(of: version)
        guard !stored.isEmpty else { return true }
        guard document.results.isEmpty, !document.isRunning else { return false }
        document.loadSnapshotResults(stored)
        remember(tab, for: version)
        return true
    }

    /// The version of a statement with a password is kept with a mask in its
    /// place, and the tab has the statement that runs.
    private func holdsText(of version: ArtifactVersion, in tab: WorkspaceTab) -> Bool {
        guard let text = artifactPayload(of: tab) else { return false }
        if version.isOf(text) { return true }
        guard case .editor = tab else { return false }
        return version.isOf(SQLSecretRedactor.redact(text, driver: session?.config.driver))
    }

    private func resultIDs(in tab: WorkspaceTab) -> [EditorResult.ID] {
        if case .editor(let document) = tab { document.results.map(\.id) } else { [] }
    }

    private func remember(_ tab: WorkspaceTab, for version: ArtifactVersion) {
        openedVersions[version.id] = OpenedVersion(tabID: tab.id, results: resultIDs(in: tab))
    }

    private func linkedTab(of artifact: Artifact) -> WorkspaceTab? {
        tabs.first { artifactID(forTab: $0.id) == artifact.id }
    }

    /// Shows the live object that an artifact points to. False when it is not
    /// among `objects`: it was dropped or renamed, or the schema has not been
    /// read yet.
    private func selectObject(of artifact: Artifact) -> Bool {
        guard let object = objects.first(where: { $0.id == artifact.objectRef }) else {
            DiagnosticLog.default.event(
                "artifact open failed",
                detail: "kind=\(artifact.kind) objectRef=\(artifact.objectRef ?? "nil") "
                    + "not among \(objects.count) loaded objects title=\(artifact.title)"
            )
            return false
        }
        select(object)
        return true
    }

    /// Opens a new tab with `version`. What the assistant runs in a linked tab
    /// becomes the next version of the artifact. A tab that is not linked has
    /// the time of the version in its title, to tell it from the linked one.
    private func openTab(for version: ArtifactVersion, of artifact: Artifact, isLinked: Bool) {
        let title = isLinked ? artifact.title : "\(artifact.title) (\(ReadTime.text(version.createdAt)))"
        let link = isLinked ? artifact.id : nil
        let tab: WorkspaceTab
        switch artifact.kind {
        case .mongoShell:
            let state = MongoShellTabState(title: title, text: version.payload)
            state.artifactID = link
            state.pendingFocus = true
            tab = .mongoShell(state)
        case .qdrantQuery:
            let state = QdrantQueryTabState(title: title, rawJSON: version.payload)
            state.artifactID = link
            state.pendingFocus = true
            tab = .qdrantQuery(state)
        case .elasticsearchQuery:
            let state = ElasticsearchQueryTabState(title: title, rawJSON: version.payload)
            state.artifactID = link
            state.pendingFocus = true
            tab = .elasticsearchQuery(state)
        case .editorTab:
            let document = EditorDocument(title: title, text: version.payload)
            document.artifactID = link
            document.pendingFocus = true
            document.loadSnapshotResults(Self.storedResults(of: version))
            tab = .editor(document)
        case .table, .view, .trigger, .function, .other, .unknown:
            return // has no versions
        }
        openTab(tab)
        if case .editor(let document) = tab { persistEditor(document) }
        remember(tab, for: version)
        // When this reports the tab as active and nothing appears on screen,
        // the failure is in the view of the groups, not in the lookup.
        DiagnosticLog.default.event(
            "artifact opened new tab",
            detail: "tab=\(tab.id) activeTabID=\(activeTabID ?? "nil") "
                + "tabs=\(tabs.count) groups=\(groups.count) payloadBytes=\(version.payload.utf8.count)"
        )
    }

    private static func storedResults(of version: ArtifactVersion) -> [(sql: String, columns: [String], rows: [[String?]])] {
        version.resultSnapshotJSON.map { parseResultSnapshots($0, fallbackSQL: version.payload) } ?? []
    }

 /// Parses a `resultSnapshotJSON` ('s `run_sql` single-statement shape
    /// `{"columns":[...],"rows":[...]}`, or `run_tab_statements`'s
    /// `{"statements":[{"sql":...,"columns":...,"rows":...}, ...]}`) into the
    /// shape `EditorDocument.loadSnapshotResults` expects — one entry per
 /// statement,.
    private static func parseResultSnapshots(
        _ json: String, fallbackSQL: String
    ) -> [(sql: String, columns: [String], rows: [[String?]])] {
        func extract(_ dict: [String: Any], sql: String) -> (sql: String, columns: [String], rows: [[String?]])? {
            guard let columns = dict["columns"] as? [String], let rawRows = dict["rows"] as? [[Any]] else { return nil }
            return (sql, columns, rawRows.map { row in row.map { $0 as? String } })
        }
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        if let statements = object["statements"] as? [[String: Any]] {
            return statements.compactMap { extract($0, sql: $0["sql"] as? String ?? fallbackSQL) }
        }
        return extract(object, sql: fallbackSQL).map { [$0] } ?? []
    }

    /// Saves the active query/tab as a brand-new artifact — the manual entry
 /// point into the same model will wire the agent's own tools into.
    /// Links the active tab the same way `saveSavedQuery` does. The passwords
    /// of a statement are masked. The tab then has what no artifact holds, so
    /// it does not count as saved.
    @discardableResult
    public func saveArtifact(title: String) -> Artifact? {
        guard let store, let profileID = activeProfileID else { return nil }
        let kind: Artifact.Kind
        let payload: String
        var holdsWholeText = true
        switch activeTab {
        case .editor(let document):
            kind = .editorTab
            payload = SQLSecretRedactor.redact(document.text, driver: session?.config.driver)
            holdsWholeText = payload == document.text
        case .mongoShell(let state):
            kind = .mongoShell
            payload = state.text
        case .qdrantQuery(let state):
            kind = .qdrantQuery
            payload = state.rawJSON
        case .elasticsearchQuery(let state):
            kind = .elasticsearchQuery
            payload = state.rawJSON
        default:
            return nil
        }
        let artifact = Artifact(profileID: profileID, kind: kind, title: title)
        guard (try? store.saveArtifact(artifact)) != nil else { return nil }
        if (try? store.appendArtifactVersion(artifactID: artifact.id, payload: payload)) != nil, holdsWholeText, let activeTab {
            markSaved(activeTab)
        }
        switch activeTab {
        case .editor(let document):
            document.artifactID = artifact.id
            persistEditor(document)
        case .mongoShell(let state):
            state.artifactID = artifact.id
        case .qdrantQuery(let state):
            state.artifactID = artifact.id
        case .elasticsearchQuery(let state):
            state.artifactID = artifact.id
        default:
            break
        }
        return artifact
    }

    /// ⌘S on a linked tab: write the editor's SQL back into ITS saved query
 /// Returns false when the tab isn't linked yet (caller prompts
    /// for a name instead).
    @discardableResult
    public func updateLinkedSavedQuery() -> Bool {
        activeTab.map(updateLinkedSavedQuery) ?? false
    }

    @discardableResult
    func updateLinkedSavedQuery(of tab: WorkspaceTab) -> Bool {
        if case .qdrantQuery(let state) = tab, state.mode == .form { state.syncFormToJSON() }
        guard let query = linkedSavedQuery(of: tab) else { return false }
        if write(query) { markSaved(tab) }
        return true
    }

    /// The saved query `tab` is linked to, with the tab's text and title. Nil
    /// for a tab without one, and when it has been deleted.
    func linkedSavedQuery(of tab: WorkspaceTab) -> SavedQuery? {
        let linked: (text: String, title: String, savedQueryID: UUID?)
        switch tab {
        case .editor(let document):
            linked = (document.text, document.title, document.savedQueryID)
        case .mongoShell(let state):
            linked = (state.text, state.title, state.savedQueryID)
        case .qdrantQuery(let state):
            linked = (state.rawJSON, state.title, state.savedQueryID)
        case .elasticsearchQuery(let state):
            linked = (state.rawJSON, state.title, state.savedQueryID)
        case .table, .tool, .screen, .alterTable, .mermaidDiagram, .diagram, .object, .chart, .collection, .dynamoDBQuery:
            return nil
        }
        guard let linkedID = linked.savedQueryID,
              var query = loadSavedQueries().first(where: { $0.id == linkedID })
        else { return nil }
        query.sql = linked.text
        query.name = linked.title
        query.updatedAt = Date()
        return query
    }

 /// Rename a saved query; any open tab linked to it follows.
    /// `.mongoShell` tabs aren't restored across app restarts the way
    /// `.editor` tabs are via `persistEditor` — Mongo shell session
    /// persistence is out of scope here, so renaming just updates the
    /// in-memory tab title.
    public func renameSavedQuery(id: UUID, to name: String) {
        guard var query = loadSavedQueries()
            .first(where: { $0.id == id }) else { return }
        query.name = name
        query.updatedAt = Date()
        try? store?.saveSavedQuery(query)
        for tab in tabs {
            switch tab {
            case .editor(let document) where document.savedQueryID == id:
                document.title = name
                persistEditor(document)
            case .mongoShell(let state) where state.savedQueryID == id:
                state.title = name
            case .qdrantQuery(let state) where state.savedQueryID == id:
                state.title = name
            case .elasticsearchQuery(let state) where state.savedQueryID == id:
                state.title = name
            default:
                continue
            }
        }
    }

 // MARK: - Query history

    /// The loaded page(s) of history for the tab. DB-side search + keyset paging
    /// keep RAM flat and let search hit the whole table (not just a slice).
    public private(set) var historyEntries: [QueryHistoryEntry] = []
    public private(set) var hasMoreHistory = true
    public private(set) var isLoadingHistory = false
    public private(set) var historySearch = ""
    private let historyPageSize = 100
    /// The entry the history was opened at.
    private(set) var historyFocus: UUID?
    /// The history also shows what ran in the other databases of the server.
    var showsAllHistory = false
    /// The history has nothing that Clear All would delete: the list can hold
    /// statements of no known database, which stay.
    private(set) var clearsNoHistory = false
    /// How often the history was cleared, for what is worked out from it.
    private(set) var historyClears = 0

    /// Opens the history at one entry, with those that ran around it.
    func openHistory(at id: UUID) {
        historyFocus = id
        refreshHistory(search: "")
        openTool(.history)
    }

    func showNewestHistory() {
        historyFocus = nil
        refreshHistory(search: "")
    }

    /// (Re)load the first page for the current/updated search term.
    public func refreshHistory(search: String) {
        historySearch = search
        defer { clearsNoHistory = !hasHistoryToClear() }
        if let historyFocus, search.isEmpty,
           let page = try? store?.history(around: historyFocus, limit: historyPageSize) {
            historyEntries = page
            hasMoreHistory = page.count >= historyPageSize
            return
        }
        historyFocus = nil
        let page = fetchHistoryPage(before: nil)
        historyEntries = page
        hasMoreHistory = page.count >= historyPageSize
    }

    /// Append the next keyset page as the list scrolls to its end.
    public func loadMoreHistory() {
        guard hasMoreHistory, !isLoadingHistory, let last = historyEntries.last else { return }
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        let page = fetchHistoryPage(before: last)
        historyEntries.append(contentsOf: page)
        hasMoreHistory = page.count >= historyPageSize
    }

    private func fetchHistoryPage(before cursor: QueryHistoryEntry?) -> [QueryHistoryEntry] {
        (try? store?.history(
            for: activeProfileID.map(HistoryScope.profile) ?? .all,
            search: historySearch.isEmpty ? nil : historySearch,
            in: showsAllHistory || activeProfileID == nil ? nil : listedHistory,
            beforeStartedAt: cursor?.startedAt,
            beforeID: cursor?.id,
            limit: historyPageSize
        )) ?? []
    }

    /// What Clear All deletes. At one entry the list has all databases.
    var historyClearing: HistoryClearing {
        guard let activeProfileID else { return HistoryClearing() }
        let isWhole = showsAllHistory || historyFocus != nil
        return HistoryClearing(scope: .profile(activeProfileID), database: isWhole ? nil : shownDatabase)
    }

    private func hasHistoryToClear() -> Bool {
        let clearing = historyClearing
        // Only the filter by database can leave out what is listed.
        guard clearing.database != nil else { return true }
        let first = try? store?.history(for: clearing.scope, in: clearing.database, limit: 1)
        return first?.isEmpty == false
    }

    public func clearHistory() {
        let clearing = historyClearing
        try? store?.clearHistory(for: clearing.scope, in: clearing.database)
        historyFocus = nil
        historyClears += 1
        refreshHistory(search: historySearch)
    }

    /// The slowest recent successful queries (`get_slow_queries` tool
 /// bridge) — re-ranks the same `query_history` the
    /// History tab already shows by duration instead of recency. Base "ai"
    /// tier like History itself, not Intelligence-gated. Bounded to the most
    /// recent 500 entries (matching `ImpactSimulator`'s own workload window)
    /// rather than scanning the full 10k/profile cap.
    public func slowestQueries(limit: Int = 10) -> [QueryHistoryEntry] {
        guard let store, let profileID = activeProfileID else { return [] }
        let recent = (try? store.history(for: .profile(profileID), in: shownDatabase, limit: 500)) ?? []
        return Array(
            recent.filter { $0.status == "success" }
                .map(Self.oneRound)
                .sorted { $0.durationMS > $1.durationMS }
                .prefix(limit)
        )
    }

    /// The entry of a repeated batch has the time and the rows of all its
    /// rounds, and a fast INSERT before a `GO 500` is not a slow query. It
    /// counts as one round of average length.
    private nonisolated static func oneRound(of entry: QueryHistoryEntry) -> QueryHistoryEntry {
        guard let (statement, count) = RepeatedRounds.rounds(in: entry.sql) else { return entry }
        var round = entry
        round.sql = statement
        round.durationMS = entry.durationMS / count
        round.rowCount = entry.rowCount.map { $0 / count }
        return round
    }

    // MARK: - NoSQL/vector: connect

    /// Connect to a Mongo/Qdrant profile — the `DataSourceDriver` sibling of
    /// `connect(profile:)`. One active connection per workspace, SQL XOR
    /// NoSQL: tears down any active SQL session first, mirroring `open`'s
    /// reverse teardown of `dataSourceSession`.
    public func connectDataSource(profile: ConnectionProfile, alreadyBegun: Bool = false) async {
        await connectDataSource(profile: profile, target: nil, alreadyBegun: alreadyBegun)
    }

    private func connectDataSource(
        profile chosen: ConnectionProfile, target: DatabaseWorkspaceTarget?, alreadyBegun: Bool
    ) async {
        guard alreadyBegun || beginConnect() else { return }
        connectingProfile = chosen
        defer {
            isConnecting = false
            connectingProfile = nil
        }
        guard let checked = await checkedForWindow(chosen, target: target) else { return }
        let profile = checked.profile
        forgetTunnel()

        await closeOpenConnection()
        activeProfileID = nil
        catalog = nil
        objects = []
        listedDatabase = nil
        collections = []

        guard let driverType = profile.driver.flatMap({ dataSourceDriver($0) }) else {
            errorMessage = "Driver \(profile.driverID) is not registered"
            return
        }
        let secrets = await savedSecrets(for: checked)
        guard let opened = openFiles(of: profile) else { return }
        fileAccessTokens = opened.tokens
        let config = secrets.config(for: opened.profile.opening(target?.database))
        do {
            let (effectiveConfig, tunnel) = try await openTunnel(config, typed: sshAnswers())
            do {
                let (connection, met): (any DataSourceConnection, ConnectionConfig) = try await waiting {
                    try await effectiveConfig.meetingServer { try await driverType.init().connect($0) }
                } closing: { await $0.0.close() }
                let server = RecognisedServer(met)
                let openAnother: DataSourceSession.OpenAnother = {
                    try await server.connect { try await driverType.init().connect($0) }
                }
                do { try requireSaved(target) } catch {
                    await connection.close()
                    throw error
                }
                let newSession = DataSourceSession(
                    profileID: profile.id,
                    protection: profile.protection,
                    connection: connection,
                    kind: driverType.kind,
                    capabilities: driverType.capabilities,
                    driverDisplayName: driverType.displayName,
                    displayName: profile.name,
                    tunnel: tunnel,
                    openAnother: openAnother
                )
                await newSession.register(connection)
                if wasStopped {
                    await connection.close()
                    throw CancellationError()
                }
                await remember(met.recognition?.known, for: profile)
                openedNotice = ConnectionTLSText.openNotice(for: met)
                dataSourceSession = newSession
                watchTunnel(tunnel, suspend: { newSession.live.suspend(); return SessionLoss() }) { [weak self] in
                    try await newSession.reopen()
                    await self?.operationMonitor?.abandon()
                }
                useServer = { server.recognise($0) }
                activeProfileID = profile.id
                databaseWorkspaceTarget = target
                tightenOpenSession()
                selectedCollectionID = nil
                try await refreshCollections()
            } catch {
                throw await tunnel.close(after: error)
            }
        } catch {
            forgetTunnel()
            dataSourceSession = nil
            activeProfileID = nil
            collections = []
            fileAccessTokens = []
            errorMessage = connectFailure(error)
            ask(about: error, profile: profile)
        }
    }

    /// Opens the SSH tunnel of a config whose driver `ConnectionManager` does
    /// not open.
    private func openTunnel(
        _ config: ConnectionConfig, typed: SSHTypedSecrets
    ) async throws -> (ConnectionConfig, SSHTunnel?) {
        let (knownHosts, progress) = (tunnelKnownHosts, sshProgressHandler())
        return try await waiting {
            try await config.openingTunnel(knownHosts: knownHosts, typed: typed, progress: progress)
        } closing: { opened in await opened.1?.close() }
    }

    /// Read-path failure when no key-value session is active — separate from
 /// `DataSourceError` since it's a different family.
    enum KeyValueViewModelError: LocalizedError {
        case noConnection
        var errorDescription: String? { L("No connection") }
    }

 // MARK: - Key-value: connect

    /// Connect to a Redis profile — the `KeyValueDriver` sibling of
    /// `connect(profile:)`/`connectDataSource(profile:)`. One active
    /// connection per workspace, SQL XOR NoSQL XOR key-value: tears down any
    /// active SQL/NoSQL session first.
    ///
    /// A missing registry entry surfaces as the same "Driver … is not
    /// registered" error `connectDataSource` already produces, with no
    /// special-casing needed.
    public func connectKeyValue(profile chosen: ConnectionProfile, alreadyBegun: Bool = false) async {
        guard alreadyBegun || beginConnect() else { return }
        connectingProfile = chosen
        defer {
            isConnecting = false
            connectingProfile = nil
        }
        guard let checked = await checkedForWindow(chosen, target: nil) else { return }
        let profile = checked.profile
        forgetTunnel()

        await closeOpenConnection()
        activeProfileID = nil
        catalog = nil
        objects = []
        listedDatabase = nil
        collections = []

        guard let driverType = profile.driver.flatMap({ keyValueDriver($0) }) else {
            errorMessage = "Driver \(profile.driverID) is not registered"
            return
        }
        let secrets = await savedSecrets(for: checked)
        guard let opened = openFiles(of: profile) else { return }
        fileAccessTokens = opened.tokens
        let config = secrets.config(for: opened.profile)
        do {
            let (effectiveConfig, tunnel) = try await openTunnel(config, typed: sshAnswers())
            do {
                let (connection, met): (any KeyValueConnection, ConnectionConfig) = try await waiting {
                    try await effectiveConfig.meetingServer { server in
                        try await server.connecting { try await driverType.init().connect($0) }
                    }
                } closing: { await $0.0.close() }
                let server = RecognisedServer(met)
                let connect: KeyValueSession.Connect = {
                    try await server.connect { config in
                        try await config.connecting { try await driverType.init().connect($0) }
                    }
                }
                await remember(met.recognition?.known, for: profile)
                openedNotice = ConnectionTLSText.openNotice(for: met)
                let opened = KeyValueSession(
                    profileID: profile.id,
                    protection: profile.protection,
                    connection: connection,
                    capabilities: driverType.capabilities,
                    driverDisplayName: driverType.displayName,
                    displayName: profile.name,
                    database: effectiveConfig.database.flatMap(Int.init) ?? 0,
                    tunnel: tunnel,
                    connect: connect
                )
                keyValueSession = opened
                watchTunnel(tunnel, suspend: { opened.live.suspend(); return SessionLoss() }) { [weak self] in
                    try await opened.reopen()
                    self?.keyWorkspace?.server.goOnAfterLoss()
                }
                useServer = { server.recognise($0) }
                activeProfileID = profile.id
                tightenOpenSession()
            } catch {
                throw await tunnel.close(after: error)
            }
        } catch {
            forgetTunnel()
            keyValueSession = nil
            activeProfileID = nil
            fileAccessTokens = []
            errorMessage = connectFailure(error)
            ask(about: error, profile: profile)
        }
    }

    // MARK: - Key-value: browse & write

    /// Cursor-paginated key scan (never `KEYS`) — `cursor: nil` starts a
    /// fresh scan.
    public func scanKeys(pattern: String, cursor: String?) async throws -> KeyValueScanPage {
        guard let keyValueSession else { throw KeyValueViewModelError.noConnection }
        return try await keyValueSession.live.sending(isWrite: false) {
            try await $0.scan(pattern: pattern, cursor: cursor)
        }
    }

    /// The part of a value that `next` of the part before asks for; nil asks
    /// for the first.
    func keyValuePage(_ key: KeyValueBytes, after next: String? = nil) async throws -> KeyValuePage {
        guard let keyValueSession else { throw KeyValueViewModelError.noConnection }
        return try await keyValueSession.live.sending(isWrite: false) { try await $0.page(key, after: next) }
    }

    private func makeKeyWorkspace(for session: KeyValueSession) -> KeyValueWorkspace {
        KeyValueWorkspace(browser: makeKeyBrowser(for: session), channels: KeyChannelAccess(
            open: { try await session.connection.openChannel(database: $0, timeLimit: $1) },
            authorize: { await KeyValueWriteGate.authorize($0, on: session, presenter: QueryService.writePrompter) },
            send: { try await KeyValueWriteGate.send($0, through: $1, of: session, authorization: $2) },
            line: { session.live.line }
        ))
    }

    private func makeKeyBrowser(for session: KeyValueSession) -> KeyBrowserModel {
        let settings = KeyBrowserSettings(profileID: session.profileID, defaults: .standard)
        return KeyBrowserModel(capabilities: session.capabilities, database: session.database, settings: settings, access: KeyValueAccess(
            scan: { [weak self] pattern, cursor in
                guard let self else { throw KeyValueViewModelError.noConnection }
                return try await scanKeys(pattern: pattern, cursor: cursor)
            },
            page: { [weak self] key, next in
                guard let self else { throw KeyValueViewModelError.noConnection }
                return try await keyValuePage(key, after: next)
            },
            ttl: { key in try await session.live.sending(isWrite: false) { try await $0.ttl(key) } },
            memory: { keys in
                try await session.live.sending(isWrite: false) { try await $0.memoryUsage(of: keys) }
            },
            write: { [weak self] change in
                guard let self else { throw KeyValueViewModelError.noConnection }
                try await runKeyValueWrite(change, presenter: QueryService.writePrompter)
            },
            selectDatabase: { [weak self] index in await self?.selectKeyValueDatabase(index) }
        ))
    }

    /// Switches the active numbered database (Redis/Valkey: 0–15) without
    /// reconnecting — the caller (`KeyValueBrowserView`) is responsible for
    /// resetting/re-scanning its key list afterward, the key space is
    /// entirely different on success.
    public func selectKeyValueDatabase(_ index: Int) async -> String? {
        guard let keyValueSession else { return L("No connection") }
        openKeyValueSwitches += 1
        defer {
            openKeyValueSwitches -= 1
            finishedKeyValueSwitches += 1
        }
        do {
            try await keyValueSession.selectDatabase(index)
            keyValueDatabase = index
            return nil
        } catch {
            return KeyValueWriteGate.message(for: error)
        }
    }

    /// `runKeyValueWrite` with an error message, also when the confirmation
    /// was declined, and nil on success.
    public func writeKeyValue(
        _ change: KeyValueChangeSet, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> String? {
        do {
            try await runKeyValueWrite(change, presenter: presenter)
            return nil
        } catch {
            return KeyValueWriteGate.message(for: error)
        }
    }

    /// The one path a key-value write takes: `KeyValueWriteGate` asks
    /// before it where the protection policy says so, so no view confirms a
    /// write by itself.
    private func runKeyValueWrite(_ change: KeyValueChangeSet, presenter: (any WritePrompter)?) async throws {
        guard let keyValueSession else { throw KeyValueViewModelError.noConnection }
        let finished = finishedKeyValueSwitches
        let database = keyValueSession.capabilities.numberedDatabases ? keyValueDatabase : nil
        try await KeyValueWriteGate.run(change, in: database, on: keyValueSession, presenter: presenter) {
            openKeyValueSwitches == 0 && finishedKeyValueSwitches == finished
        }
    }

    /// Switches of the numbered database under way and done. A write is made
    /// for a key on screen, and the same name can stand for another key in
    /// the database chosen while the write waits for its approval.
    @ObservationIgnored private var openKeyValueSwitches = 0
    @ObservationIgnored private var finishedKeyValueSwitches = 0

    /// Re-lists collections for the active NoSQL/vector session (mirrors
    /// `refreshObjects()`).
    public func refreshCollections() async throws {
        guard let dataSourceSession else { return }
        let listed = try await dataSourceSession.live.sending(isWrite: false) {
            try await $0.listCollections()
        }
        guard self.dataSourceSession?.id == dataSourceSession.id else { return }
        noteDatabase(listed: nil, isEmpty: listed.isEmpty)
        collections = listed
    }

    // MARK: - NoSQL/vector: tabs

    /// Open (or focus) a collection tab — the `CollectionRef` sibling of
    /// `select(_:)`.
    public func openCollection(_ ref: CollectionRef) {
        guard let dataSourceSession else { return }
        selectedCollectionID = ref.id
        selectedObjectID = ref.id
        let tabID = "collection:\(ref.id)"
        if tabs.contains(where: { $0.id == tabID }) {
            activeTabID = tabID
            return
        }
        let state = CollectionTabState(ref: ref, session: dataSourceSession)
        state.run()
        tabs.append(.collection(state))
        activeTabID = tabID
    }

    /// Opens a Mongo shell tab with `text`, which runs only when the user runs
    /// it, mirroring `newEditorTab()`.
    public func newMongoShellTab(text: String = "", title: String? = nil) {
        let state = MongoShellTabState(title: title ?? L("Untitled"), text: text)
        state.pendingFocus = true
        tabs.append(.mongoShell(state))
        activeTabID = "mongoShell:\(state.id.uuidString)"
        logWorkspaceAction("tab_opened", description: "Opened Mongo shell tab \"\(state.title)\"")
    }

    /// Contextual "New Query": SQL when connected to a relational session,
    /// Mongo shell when connected to a Mongo data source, the JSON query
    /// surface for Qdrant/Elasticsearch (they get no shell language), and a
    /// no-op when nothing is connected.
    public func newQueryTab() {
        if session != nil {
            newEditorTab()
        } else {
            newQueryTab(text: "", title: nil)
        }
    }

    /// A query tab of the connected store with `text`, which runs only when
    /// the user runs it.
    func newQueryTab(text: String, title: String?) {
        switch dataSourceSession?.kind {
        case .document: newMongoShellTab(text: text, title: title)
        case .vector: newQdrantQueryTab(rawJSON: text, title: title)
        case .search: newElasticsearchQueryTab(rawJSON: text, title: title)
        case nil: break
        }
    }

 /// Blank Qdrant query tab — the "New Query" surface for a
    /// vector connection, sibling of `newMongoShellTab()`. Collection is chosen
    /// inside the query (JSON/form), so this isn't bound to one collection.
    public func newQdrantQueryTab(rawJSON: String = "", collection: String = "", title: String? = nil) {
        let state = QdrantQueryTabState(
            title: title ?? L("Untitled"), rawJSON: rawJSON, collection: collection
        )
        state.pendingFocus = true
        tabs.append(.qdrantQuery(state))
        activeTabID = "qdrantQuery:\(state.id.uuidString)"
        logWorkspaceAction("tab_opened", description: "Opened Qdrant query tab \"\(state.title)\"")
    }

 /// Blank Elasticsearch query tab — the "New Query"
    /// surface for a search connection, sibling of `newQdrantQueryTab()`. Index
    /// is chosen inside the query JSON, so this isn't bound to one index.
    public func newElasticsearchQueryTab(rawJSON: String = "", index: String = "", title: String? = nil) {
        let state = ElasticsearchQueryTabState(
            title: title ?? L("Untitled"), rawJSON: rawJSON, index: index
        )
        state.pendingFocus = true
        tabs.append(.elasticsearchQuery(state))
        activeTabID = "elasticsearchQuery:\(state.id.uuidString)"
        logWorkspaceAction("tab_opened", description: "Opened Elasticsearch query tab \"\(state.title)\"")
    }

    /// Whether the connection sends requests to the item API of DynamoDB.
    var hasItemAPI: Bool { session?.connection is any DynamoDBItemRequesting }

    var itemTables: [String] { objects.filter { $0.kind == .table }.map(\.name) }

    /// A tab for a Query, a Scan or a write of one item, on `table` or with
    /// `json`. Nothing is sent before Run.
    func newDynamoDBQueryTab(table: String = "", json: String? = nil) {
        let state = DynamoDBQueryTabState(table: table, json: json)
        state.pendingFocus = json != nil
        let tab = WorkspaceTab.dynamoDBQuery(state)
        tabs.append(tab)
        activeTabID = tab.id
        logWorkspaceAction("tab_opened", description: "Opened DynamoDB query tab \"\(state.title)\"")
    }

 /// Open a query-history entry into a *runnable* surface for the current
    /// connection — mirroring `newQueryTab()`. History always opened a SQL editor
    /// tab, which can't execute against a Mongo/Qdrant/Elasticsearch data source
    /// (no SQL session), so re-running past queries silently failed there.
    /// - SQL session: a SQL editor tab, and for a request to the item API of
    ///   DynamoDB a tab that can send it.
    /// - Mongo (`.document`): a Mongo shell tab (the entry is the verbatim script).
 /// Qdrant (`.vector`): the entry is the canonical query JSON
    ///   → a Qdrant query tab. Legacy entries were readable descriptions, not JSON;
    ///   those fall back to re-opening the referenced collection's tab by name.
    /// - Elasticsearch (`.search`): same JSON-canonical shape as Qdrant
 /// → an Elasticsearch query tab.
    public func openQueryFromHistory(_ sql: String) {
        if session != nil {
            if hasItemAPI, (try? DynamoDBItemRequest(text: sql)) != nil {
                newDynamoDBQueryTab(json: sql)
                return
            }
            newEditorTab(text: sql)
            return
        }
        switch dataSourceSession?.kind {
        case .document:
            newMongoShellTab(text: sql)
        case .vector:
            if let query = try? QdrantQueryScript.parse(sql) {
                newQdrantQueryTab(rawJSON: sql, title: query.collection)
            } else if let ref = collections.first(where: { sql.contains($0.name) }) {
                openCollection(ref) // legacy description-style history entry
            }
        case .search:
            if ESQL.startsLikeQuery(sql) {
                newElasticsearchQueryTab(rawJSON: sql, title: ESQL(sql).indexNames.first)
            } else if let query = try? ElasticsearchQueryScript.parse(sql) {
                newElasticsearchQueryTab(rawJSON: sql, title: query.index)
            } else if let ref = collections.first(where: { sql.contains($0.name) }) {
                openCollection(ref) // legacy description-style history entry
            }
        case nil:
            break
        }
    }

    // MARK: - NoSQL/vector: create collection

    /// Creates a collection or point set, asking once on a production
    /// connection: it changes the schema there like any other write. Returns
    /// an error message, also when the confirmation was declined, and nil on
    /// success.
    public func createCollection(
        _ ref: CollectionRef, options: BerryDocument, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> String? {
        guard let dataSourceSession else { return L("No connection") }
        if let error = await DataSourceWriteGate.applyCreateCollection(
            ref, options: options, on: dataSourceSession, presenter: presenter
        ) {
            return error
        }
        do {
            try await refreshCollections()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - NoSQL/vector: write funnel

    /// The path every `DataSourceChangeSet` write of the workspace takes,
    /// the counterpart of `QueryService` for SQL: `DataSourceWriteGate`
    /// classifies the changes, asks once for all of them where the
    /// protection policy says so, and applies them in order. Returns an
    /// error message on failure, nil on success or when the confirmation was
    /// declined.
    @discardableResult
    public func applyDataSourceWrite(
        _ change: DataSourceChangeSet, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> String? {
        await applyDataSourceWrite([change], presenter: presenter)
    }

    /// `applyDataSourceWrite` for several changes approved together, such
    /// as the rows selected for deletion in a grid.
    @discardableResult
    public func applyDataSourceWrite(
        _ changes: [DataSourceChangeSet], presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> String? {
        let batch = await applyCollectionWrites(changes, presenter: presenter)
        if case .failed(let message) = batch.outcome { return message }
        return nil
    }

    /// `applyDataSourceWrites` followed by a refresh of the sidebar, for a
    /// tab that shows the documents of one collection.
    func applyCollectionWrites(
        _ changes: [DataSourceChangeSet], presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> DataSourceBatchOutcome {
        let batch = await applyDataSourceWrites(changes, presenter: presenter)
        if batch.succeeded > 0 { refreshSchema() }
        return batch
    }

    /// One approval for all of `changes`, then each in order until one
    /// fails. The outcome tells a declined confirmation from a success and
    /// counts the changes that ran, so a shell reports a batch as it went.
    public func applyDataSourceWrites(
        _ changes: [DataSourceChangeSet], presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> DataSourceBatchOutcome {
        guard let dataSourceSession else {
            return DataSourceBatchOutcome(succeeded: 0, outcome: .failed(L("No connection")))
        }
        return await DataSourceWriteGate.apply(changes, on: dataSourceSession, presenter: presenter)
    }

    public func dropSelectedObjects() {
        if dataSourceSession != nil {
            let names = collections.filter { selectedObjectIDs.contains($0.id) }.map(\.name)
            guard !names.isEmpty else { return }
            Task {
                // One approval for the selection, as the SQL branch asks
                // for its statements.
                let batch = await applyDataSourceWrites(names.map { .dropCollection(collection: $0) })
                if batch.succeeded > 0 { refreshSchema() }
                if case .failed(let message) = batch.outcome { quickActionError = message }
            }
        } else if session != nil {
            let selected = objects.filter { selectedObjectIDs.contains($0.id) }
            guard !selected.isEmpty else { return }
            dropObjects(selected)
        }
    }

    /// Whether the session's dialect has a statement that drops exactly
    /// `object`.
    func canDrop(_ object: SchemaObject) -> Bool {
        guard let session else { return false }
        return session.dialect.dropObjectSQL(
            kind: object.kind, ref: object.ref
        ) != nil
    }

    /// Drops `objects` with the session's dialect after one approval for all
    /// of them. What could not be dropped, and why, goes to
    /// `quickActionError`.
    public func dropObjects(_ objects: [SchemaObject], presenter: (any WritePrompter)? = QueryService.writePrompter) {
        guard let session, !objects.isEmpty else { return }
        Task {
            if let message = await DestructiveStatementRunner.drop(objects, on: session, presenter: presenter) {
                quickActionError = message
            }
            refreshSchema(harvestReason: .ownDDL)
        }
    }

    /// Empties `object`, a table of the sidebar, after approval.
    func truncate(_ object: SchemaObject) {
        guard let session else { return }
        runDestructiveStatements([session.dialect.truncateSQL(object.ref)], in: object.catalog)
    }

    /// Runs a fixed, non-editable Truncate/Drop statement directly from a
    /// context menu instead of opening an editor tab to review first — the
    /// statement is exactly what the menu item says, so there's nothing to
 /// review. `QueryService`'s existing DangerGuard confirm still
    /// gates each one with a native alert before anything runs; more than one
    /// statement (Drop Selected Objects) gets ONE summary confirm up front,
    /// mirroring `EditorDocument.runStatements`'s batching exactly, instead of
    /// one alert per object. The actual work is `DestructiveStatementRunner`
    /// (below) — a free function over an explicit `Session`, not `self`, so
    /// it's testable without a `WorkspaceViewModel` (see its doc comment).
    /// `database` is the one the statements' objects were listed in.
    public func runDestructiveStatements(
        _ statements: [String], in database: String? = nil, onCompleted: (() -> Void)? = nil
    ) {
        guard let session, !statements.isEmpty else { return }
        Task {
            if let error = await DestructiveStatementRunner.run(statements, on: session.requiring(database: database)) {
                quickActionError = error
            }
            refreshSchema(harvestReason: .ownDDL)
            onCompleted?()
        }
    }
}

/// `WorkspaceViewModel.runDestructiveStatements`'s logic, extracted as a pure
/// function over an explicit `Session` (not `self.session`) so it's testable
/// against a bare `Session` without constructing a `WorkspaceViewModel`.
enum DestructiveStatementRunner {
    /// Drops `objects` after one approval for all of them. Returns what the
    /// user has to know: the error that stopped the run, the objects left
    /// alone because no statement names exactly them, or both. Nil when
    /// every object was dropped, and when the approval was declined or the
    /// run was cancelled before anything stayed dropped.
    static func drop(
        _ objects: [SchemaObject], on session: Session, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> String? {
        // The sidebar lists one database at a time.
        let database = objects.first?.catalog
        if let database, let other = objects.first(where: { $0.catalog != database }) {
            return DriverError.databaseChanged(expected: database, current: other.catalog).localizedDescription
        }
        let session = session.requiring(database: database)
        let plan = DropPlan(dropping: objects, dialect: session.dialect)
        guard !plan.statements.isEmpty else { return plan.unavailableMessage }
        switch await outcome(of: plan.statements, on: session, presenter: presenter) {
        case .cancelled: return nil
        case .succeeded: return plan.unavailableMessage
        case .failed(let error): return [error, plan.unavailableMessage].compactMap { $0 }.joined(separator: "\n\n")
        }
    }

    /// Returns an error message on failure, nil on success OR user cancel
    /// (same "can't distinguish, and doesn't need to" shape as
    /// `WorkspaceViewModel.applyDataSourceWrite`).
    static func run(
        _ statements: [String], on session: Session, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> String? {
        if case .failed(let error) = await outcome(of: statements, on: session, presenter: presenter) { return error }
        return nil
    }

    private static func outcome(
        of statements: [String], on session: Session, presenter: (any WritePrompter)?
    ) async -> DataSourceWriteOutcome {
        do {
            try await TransactionScope.checkDrops(statements, on: session)
            // A temporary table can hide the one with the same name, and is
            // gone with its connection.
            let connection = session.tieRun()
            defer { connection.end() }
            // One approval for the whole batch, as `EditorDocument` asks for a run.
            guard let authorization = await QueryService.authorize(statements, on: session, presenter: presenter) else {
                return .cancelled
            }
            defer { authorization.finish() }
            try connection.requirePresent()
            try await TransactionScope.runDrops(statements, on: session, authorization: authorization)
            return .succeeded
        } catch DriverError.cancelled {
            return .cancelled
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(writeFailureMessage(error))
        }
    }
}

/// Tells a declined confirmation from a success, which a `String?` cannot:
/// both would be nil. The shells need it to report a batch without counting
/// a declined write as done.
public enum DataSourceWriteOutcome: Sendable, Equatable {
    case succeeded
    case cancelled
    case failed(String)
}

/// How a batch of writes approved together ended: how many ran, and why it
/// stopped when not all did.
public struct DataSourceBatchOutcome: Sendable, Equatable {
    public let succeeded: Int
    /// The documents the changes matched. A change can succeed and match
    /// none, when another client changed or deleted the document first.
    public let affected: Int
    public let outcome: DataSourceWriteOutcome
    /// Why it failed: not because of the change.
    let isConnectionLost: Bool
    /// The change was sent and never answered. Through an SSH tunnel the
    /// connection comes back by itself, so `isConnectionLost` is false there.
    var isUnanswered = false

    public init(succeeded: Int, affected: Int = 0, outcome: DataSourceWriteOutcome, isConnectionLost: Bool = false) {
        self.succeeded = succeeded
        self.affected = affected
        self.outcome = outcome
        self.isConnectionLost = isConnectionLost
    }
}

extension Notification.Name {
    public static let berryDBOpenSQLFile = Notification.Name("BerryDBOpenSQLFile")
}

/// How far a run of schema statements is and what it left behind, for the
/// sheet that shows them.
@MainActor
@Observable
final class SchemaRunOutcome {
    /// Statements are applied although the run failed, or may be.
    var isPartial = false
    /// What became of the rest. Nil for a designer whose table no plan has.
    var note: String?
    /// The statements carry out what the diagrams hold.
    var isPlanned = false
    /// The position of the statement that runs, where that is reported.
    var step: Int?
    /// A statement ran in a transaction that the person can still roll back.
    var canBeRolledBack = false
}
