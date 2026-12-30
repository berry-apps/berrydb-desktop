import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

extension String: @retroactive LocalizedError {
    public var errorDescription: String? { self }
}

/// How the safety chain let a statement through, which decides the
/// connection it runs on.
public enum AIApprovalDecision: Sendable, Equatable {
    /// Without a card of its own, because it is rated safe and proven
    /// read-only throughout and either the auto-run setting is on or the
    /// gate trusts it (Run All Safe). Runs on the read-only connection where
    /// the engine has one.
    case autoRun
    /// The user approved its card. Runs on the session's own connection.
    case approved
    case denied
}

/// User-facing approval for an AI-proposed statement.
/// Rendered inline in the AI panel: the SQL is shown with [Deny]/[Run]. Writes
/// and DDL ALWAYS prompt; a plain SELECT may auto-approve per setting.
/// `autoApprovable` is true only for a statement rated safe and proven
/// read-only throughout, the one kind whose card may offer Run All Safe.
@MainActor
public protocol AIApprovalGate {
    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool
    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool, timeoutSeconds: TimeInterval) async -> Bool
    /// Whether a trust the gate holds, such as Run All Safe for the rest of
    /// a turn, lets a statement through without a card. Asked only for a
    /// statement rated safe and proven read-only throughout; one it lets
    /// through is an automatic run.
    func trustsWithoutCard(sql: String, danger: DangerLevel) -> Bool
    /// The card for a statement that would have run without one but cannot
    /// run on the read-only connection, saying why. No trust skips it: once
    /// approved, the statement runs on the session's own connection.
    func approveOnSessionConnection(
        sql: String, danger: DangerLevel, reason: ReadOnlyUnavailableReason, timeoutSeconds: TimeInterval
    ) async -> Bool
    /// The card for a statement whose plan is fetched without running it,
    /// saying so. `danger` is what running it would ask for.
    func approvePlanOnly(sql: String, danger: DangerLevel, timeoutSeconds: TimeInterval) async -> Bool
    /// The card for a statement the write gate confirms only once a name is
    /// typed, which `danger` carries. Returns the text typed, or nil when
    /// the card was denied or timed out. The gate compares the text with
    /// the name it asks for, so the card decides nothing by returning it.
    func approveTyped(sql: String, danger: DangerLevel, timeoutSeconds: TimeInterval) async -> String?
}

public extension AIApprovalGate {
    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool, timeoutSeconds: TimeInterval) async -> Bool {
        await approve(sql: sql, danger: danger, autoApprovable: autoApprovable)
    }

    func trustsWithoutCard(sql: String, danger: DangerLevel) -> Bool { false }

    func approveOnSessionConnection(
        sql: String, danger: DangerLevel, reason: ReadOnlyUnavailableReason, timeoutSeconds: TimeInterval
    ) async -> Bool {
        await approve(sql: sql, danger: danger, autoApprovable: false, timeoutSeconds: timeoutSeconds)
    }

    func approvePlanOnly(sql: String, danger: DangerLevel, timeoutSeconds: TimeInterval) async -> Bool {
        await approve(sql: sql, danger: danger, autoApprovable: false, timeoutSeconds: timeoutSeconds)
    }

    /// A gate with no field to type into cannot answer a typed
    /// confirmation, so the statement is denied.
    func approveTyped(sql: String, danger: DangerLevel, timeoutSeconds: TimeInterval) async -> String? { nil }
}

/// Answers the write gate with the chat's approval card, so the card is the
/// one confirmation an assistant's statement gets. The card is shown before
/// the statement reaches the gate, with the level the gate will ask for;
/// this type hands the gate the card's answer and decides nothing itself.
///
/// A prompt is approved only when the card showed it: a statement that ran
/// without a card declines every prompt, a card that asked for a click
/// declines a prompt that asks for a typed name, and a typed prompt is
/// approved only for the name and reason the card showed, with the typed
/// text left for the gate to compare. Between two prompts that ask for a
/// click the reason may differ, since the card rates a statement with the
/// soft deletion confirmations on, to name the risk, while the gate applies
/// that switch.
public struct AIApprovalCardPrompter: WritePrompter, Equatable {
    private let shown: DangerLevel?
    private let typed: String?

    /// For a statement that ran without a card, such as one proven
    /// read-only. It declines every prompt.
    public static let noCard = AIApprovalCardPrompter(level: nil, typedText: nil)

    /// The answer of an approved card that showed `shown`, with the text
    /// typed into it when it asked for a name.
    public init(shown: DangerLevel, typed: String?) {
        self.init(level: shown, typedText: typed)
    }

    private init(level: DangerLevel?, typedText: String?) {
        shown = level
        typed = typedText
    }

    public func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        switch (shown, prompt.level) {
        case (.confirm?, .confirm):
            .approved(typed: nil)
        case (.typedConfirm?, .typedConfirm) where shown == prompt.level:
            .approved(typed: typed)
        default:
            .declined
        }
    }
}

/// Snapshot of the active SQL editor tab, handed from BerryUI (which owns the
/// editor) to be serialized for `read_current_tab`.
/// Declared here because `QueryToolExecutor` serializes it; BerryUI must not leak
/// `EditorDocument`/`WorkspaceViewModel` across the one-way module boundary.
public struct ActiveTabSnapshot: Sendable {
 /// `WorkspaceTab.id` — defaulted so existing call
    /// sites that predate tab-identity exposure keep compiling unchanged.
    public let tabID: String
    public let tabTitle: String
    public let text: String
    public let cursorLocation: Int
    public let selectedRange: NSRange
    /// The pane number the UI shows for this tab (1 = top), or nil if not laid out.
    public let pane: Int?

    public init(
        tabID: String = "", tabTitle: String, text: String, cursorLocation: Int,
        selectedRange: NSRange, pane: Int? = nil
    ) {
        self.tabID = tabID
        self.tabTitle = tabTitle
        self.text = text
        self.cursorLocation = cursorLocation
        self.selectedRange = selectedRange
        self.pane = pane
    }
}

/// The open editor/table panes for `get_open_tabs`.
/// Panes are numbered as the UI shows them (top→bottom, left→right — "1" is the
/// top pane) so the assistant can ask "which pane?" when a split is ambiguous.
public struct OpenTabsSnapshot: Sendable {
    public struct Pane: Sendable {
 /// `WorkspaceTab.id` — defaulted so existing
        /// call sites that predate tab-identity exposure keep compiling unchanged.
        public let id: String
        public let number: Int
        public let focused: Bool
        /// "editor" | "table" | "tool".
        public let kind: String
        public let title: String
        /// The editor's SQL, or nil for non-editor panes.
        public let sql: String?

        public init(id: String = "", number: Int, focused: Bool, kind: String, title: String, sql: String?) {
            self.id = id
            self.number = number
            self.focused = focused
            self.kind = kind
            self.title = title
            self.sql = sql
        }
    }

    public let panes: [Pane]
    public init(panes: [Pane]) { self.panes = panes }
}

/// Result returned by the UI-owned NoSQL execution boundary. Keeping denial
/// distinct prevents a revoked lease from being serialized as a successful
/// tool result.
public enum AIDirectStatementResult {
    case payload([String: Any])
    case denied
    /// The statement did not run, for a reason the model is told, such as a
    /// write the gate did not approve.
    case failed(String)
}

/// Runs the gateway's tool calls locally against the current `Session`, applying
/// every safety layer in: `get_schema` is metadata
/// only, `propose_sql` never runs, `run_sql` goes through `QueryService`
/// (DangerGuard + auto-LIMIT + history) behind approval and returns a ≤100-row
/// sample, and `get_sample_rows` runs only when is opted in.
@MainActor
public final class QueryToolExecutor: AIToolExecutor {
 /// Per-connection AI settings. Mutable so the panel's toggles
    /// take effect on the next tool call.
    public struct Options: Sendable {
 /// send real row data (get_sample_rows). Opt-in per connection.
        public var allowSampleRows: Bool
 /// Auto-approve plain, safe SELECTs without a prompt.
        public var autoApproveSelects: Bool

        public init(allowSampleRows: Bool = false, autoApproveSelects: Bool = true) {
            self.allowSampleRows = allowSampleRows
            self.autoApproveSelects = autoApproveSelects
        }
    }

 /// Sample of a run_sql result returned to the backend.
    package static let sampleLimit = 100
 /// Fixed cap for get_sample_rows.
    private static let sampleRowsLimit = 20
    /// Bounded list size for get_schema mode="overview" (Task 6.1/6.2): large
    /// enough for any realistic schema, small enough to keep the response —
    /// and its cache — bounded.
    private static let overviewLimit = 300
    /// Max tables per get_schema mode="ddl" call (Task 6.1) — DDL is the
    /// expensive path (one catalog.ddl(of:) round trip per table), so a
    /// single call must stay bounded even if the model asks for "everything".
    private static let ddlTableLimit = 50
    /// Max characters of DDL per get_schema mode="ddl" call. A table's text
    /// holds every constraint, index and comment, and one with hundreds of
    /// columns would otherwise fill the model's context by itself.
    nonisolated static let ddlCharacterLimit = 60_000

    private let session: Session?
    private let catalog: SchemaCatalog?
    private let gate: any AIApprovalGate
    /// Carries an optional tab title alongside the SQL. `propose_sql` has no
    /// `title` argument by design — it writes into whatever tab is already open,
    /// where renaming would be wrong — but when no tab exists the caller has to
    /// create one, and that tab was always landing as "Untitled". The derived
    /// name is the only one available on that path.
    private let onPropose: (String, String?) -> Void
    private let onProposalPart: ((String) -> Void)?
 /// Tab-aware closures. BerryUI supplies the
    /// real ones; defaults keep the DB-only tools working without a UI.
    private let readActiveTab: () -> ActiveTabSnapshot?
    /// What a tab of any kind holds, nil when no such tab is open.
    private let readAnyTab: (TabRequest) -> TabAnswer?
    /// The text of a saved version without its values, nil when the model may
    /// read it as it is.
    private let withoutValues: (String) -> String?
    private let readOpenTabs: () -> OpenTabsSnapshot?
    private let activeTabStatements: (String) throws -> [String]
    private let createDebugTab: (String, String?) -> Void
 /// follow-up: opens a diagram directly in its own zoomable tab
    /// same underlying action as the inline chat block's "Open in Tab"
    /// button. Without this the model's only tab-creation tool was
    /// `create_debug_tab`, whose tab type has no Mermaid rendering; reused
    /// for a diagram it just showed the raw source as plain text.
    private let openMermaidTab: (String, String?) -> Void
    /// UI-owned NoSQL boundary. The lease is intentionally passed through
    /// instead of checked only here: connection/query/write code must validate
    /// it after approval and immediately before each irreversible operation.
    /// The flag is true for a statement that runs without its own card, which
    /// the boundary refuses if it resolves to a write: document stores have
    /// no read-only connection to enforce that for it. The prompter carries
    /// the card's answer to the write gate the boundary asks before a write.
    private let executeStatement:
        (@MainActor (String, AIExecutionLease, Bool, AIApprovalCardPrompter) async -> AIDirectStatementResult)?
    /// What the write gate will ask for a statement that goes to
    /// `executeStatement`, so its card shows that level. Only the boundary
    /// can tell: it owns the parsers and the connection's protection policy.
    private let directStatementDanger: (@MainActor (String) -> DangerLevel)?
    /// For a connection without a SQL session: whether it is in read-only
    /// mode, and whether that mode refuses a statement.
    private let isReadOnlyStore: Bool
    private let directStatementIsRefused: @MainActor (String) -> Bool
    private let listCollections: (() -> [String])?
    /// Where a statement that runs without its own card goes. Nil leaves an
    /// engine with a read-only connection asking for a card instead, so no
    /// automatic run reaches the session's own connection there.
    private let readOnlyRoute: (@MainActor (Session) async -> ReadOnlyRoute)?
    /// Makes the estimated plans. Without it none is made, so that none ever
    /// falls back to the session's own connection.
    private let planRouter: @MainActor () -> PlanRouter?
    public var options: Options

 /// local artifact persistence — nil `store`/
    /// `profileID` (no store configured, or no active connection profile)
    /// makes every artifact-recording call a silent no-op, since tracking an
    /// artifact is never a reason to fail the underlying tool call.
    private let store: BerryStore?
    private let profileID: UUID?
    /// Reads/writes the artifact linked to a tab (by `WorkspaceTab.id`), so
    /// repeated tool calls against the same tab accumulate versions onto one
    /// artifact instead of creating a new one each time.
    private let resolveArtifactID: (String) -> UUID?
    private let linkArtifact: (String, UUID) -> Void
    /// Groups repeated `run_sql` calls with no open tab (e.g. the agent
    /// iterating on a fix without ever creating a debug tab) onto one
    /// traceable artifact for this executor's lifetime (one connection
    /// session), instead of each call looking like an unrelated one-off.
    private var adHocArtifactID: UUID?

    /// Task 6.2 — overview cache, keyed by a content digest of the current
    /// object list. `catalog` is `let` and AIPanelController.bind() always
    /// builds a brand-new QueryToolExecutor on a genuine connection switch
    /// (its `sameConnection` early-return leaves the existing executor, and
    /// therefore this cache, in place for schema-only refreshes on the SAME
    /// connection) — so one executor instance already scopes to exactly one
    /// connection and the digest alone is a sufficient cache key.
    private struct OverviewCache {
        let digest: String
        let entries: [[String: String]]
    }

    /// Sendable result of one overview fetch — crosses the `overviewInFlight`
    /// Task boundary, so it's a plain `[String: String]` payload rather than
    /// `[String: Any]` (which Swift can't statically prove Sendable).
    private struct OverviewFetch: Sendable {
        let digest: String
        let entries: [[String: String]]
    }

    private var overviewCache: OverviewCache?
    /// De-dupes concurrent get_schema(overview) callers onto a single
    /// `catalog.objects()` fetch + transform instead of one each.
    private var overviewInFlight: Task<OverviewFetch, Error>?
    /// Test-only visibility into cache rebuilds — proves cache-hit and
    /// invalidation behavior in QueryToolExecutorTests. Not part of the
    /// public tool-execution API.
    private(set) var overviewBuildCount = 0
    /// Test-only visibility into how many *new* fetch Tasks were started
    /// (as opposed to joining `overviewInFlight`) — proves concurrent-dedup
    /// specifically, independent of `overviewBuildCount` (which the digest
    /// cache alone could also hold at 1 even without dedup, since redundant
    /// fetches of an unchanged schema all produce the same digest).
    private(set) var overviewFetchCount = 0

    private let executionDeadlineSeconds: TimeInterval?

    /// The clock every tool deadline is measured against. Injected so a test
    /// can move time past a deadline without waiting for it.
    private let now: @Sendable () -> Date

    public init(
        session: Session? = nil,
        catalog: SchemaCatalog? = nil,
        gate: any AIApprovalGate,
        options: Options = Options(),
        onPropose: @escaping (String, String?) -> Void,
        readActiveTab: @escaping () -> ActiveTabSnapshot? = { nil },
        readAnyTab: @escaping (TabRequest) -> TabAnswer? = { _ in nil },
        readOpenTabs: @escaping () -> OpenTabsSnapshot? = { nil },
        activeTabStatements: @escaping (String) throws -> [String] = { _ in [] },
        createDebugTab: @escaping (String, String?) -> Void = { _, _ in },
        openMermaidTab: @escaping (String, String?) -> Void = { _, _ in },
        executeStatement:
            (@MainActor (String, AIExecutionLease, Bool, AIApprovalCardPrompter) async -> AIDirectStatementResult)? = nil,
        directStatementDanger: (@MainActor (String) -> DangerLevel)? = nil,
        isReadOnlyStore: Bool = false,
        directStatementIsRefused: @escaping @MainActor (String) -> Bool = { _ in false },
        listCollections: (() -> [String])? = nil,
        store: BerryStore? = nil,
        profileID: UUID? = nil,
        resolveArtifactID: @escaping (String) -> UUID? = { _ in nil },
        linkArtifact: @escaping (String, UUID) -> Void = { _, _ in },
        withoutValues: @escaping (String) -> String? = { _ in nil },
        readOnlyRoute: (@MainActor (Session) async -> ReadOnlyRoute)? = nil,
        planRouter: @escaping @MainActor () -> PlanRouter? = { nil },
        /// Test-only override for `aiQueryTimeoutSeconds`'s default — a real
        /// 90s wait isn't practical in a test.
        queryTimeoutSeconds: TimeInterval = 90,
        executionDeadlineSeconds: TimeInterval? = 110,
        now: @escaping @Sendable () -> Date = Date.init,
        /// Gets a statement while it is still being written. Without one the
        /// parts go to `onPropose`.
        onProposalPart: ((String) -> Void)? = nil
    ) {
        self.session = session
        self.catalog = catalog
        self.gate = gate
        self.options = options
        self.onPropose = onPropose
        self.onProposalPart = onProposalPart
        self.readActiveTab = readActiveTab
        self.readAnyTab = readAnyTab
        self.readOpenTabs = readOpenTabs
        self.activeTabStatements = activeTabStatements
        self.createDebugTab = createDebugTab
        self.openMermaidTab = openMermaidTab
        self.store = store
        self.profileID = profileID
        self.resolveArtifactID = resolveArtifactID
        self.linkArtifact = linkArtifact
        self.withoutValues = withoutValues
        self.executeStatement = executeStatement
        self.directStatementDanger = directStatementDanger
        self.isReadOnlyStore = isReadOnlyStore
        self.directStatementIsRefused = directStatementIsRefused
        self.listCollections = listCollections
        self.readOnlyRoute = readOnlyRoute
        self.planRouter = planRouter
        self.aiQueryTimeoutSeconds = queryTimeoutSeconds
        self.executionDeadlineSeconds = executionDeadlineSeconds
        self.now = now
    }

    /// What the model may put in a Mermaid diagram. The app draws diagrams
    /// with the Mermaid 11.17.2 it vendors (BerryUI's `mermaid-version.txt`),
    /// in strict mode, under a content security policy that refuses every
    /// remote load, with the theme, layout and label mode locked against
    /// directives. Each listed type is drawn by `MermaidCorpusTests`. The
    /// same sentence goes to the model in the gateway's system prompt and
    /// `open_mermaid_tab` description, so a model reached through either path
    /// gets one rule; change both together when the vendored Mermaid moves.
    static let mermaidGuidance = "Mermaid diagrams are drawn by Mermaid 11. "
        + "Use only these diagram types: `erDiagram`, `flowchart`, `sequenceDiagram`, `classDiagram`, "
        + "`stateDiagram-v2`, `gantt`, `pie`. "
        + "Do not use `$$` math, `%%{init}%%` directives or frontmatter `config:`, `layout: elk` or "
        + "`flowchart-elk`, `click … call`, hyperlinks (`click … href`), raw HTML in labels, `fa:` icons, "
        + "or images in labels."

    static let openMermaidTabDescription = "Open a Mermaid diagram in its own dedicated tab with zoom/pan controls — "
        + "use for a diagram too large or dense to read well inline, or when the user asks to view a diagram in "
        + "its own tab. This only opens the tab; it does not also render the diagram inline in your reply, so still "
        + "include it as a ```mermaid fenced block in your reply if you want that too. " + mermaidGuidance

    static let openMermaidTabParameters: String = {
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "diagram": ["type": "string", "description": "Mermaid diagram source. " + mermaidGuidance],
                "title": ["type": "string"],
            ],
            "required": ["diagram"],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }()

    private static let readOnlyMode = "This connection is in read-only mode: only statements that read can run, "
        + "and the user cannot approve a change here."
    private static let readOnlyRefusal = "The statement was not run. " + readOnlyMode

    /// `payload`, which on a read-only connection also says so. The results
    /// carry it because the service does not take the text of a tool's
    /// description from the app.
    private func tellingMode(_ payload: [String: Any]) -> [String: Any] {
        guard session?.protection.isReadOnly ?? isReadOnlyStore else { return payload }
        return payload.merging(["connection_mode": Self.readOnlyMode]) { own, _ in own }
    }

 /// The tools this executor advertises to the gateway.
    public var toolSpecs: [AIToolSpec] {
        if session == nil {
            return [
                AIToolSpec(
                    name: "get_schema",
                    description: "Return the list of collection names in the active database.",
                    parametersJSON: #"{"type":"object","properties":{}}"#
                ),
                AIToolSpec(
                    name: "propose_query",
                    description: "Put MongoDB shell / NoSQL query script into the user's active query editor tab without executing it (automatically creates a new query tab if none is open). ALWAYS call this tool whenever writing, generating, or updating a query for the user.",
                    parametersJSON: #"{"type":"object","properties":{"query":{"type":"string","description":"The MongoDB shell query script (e.g. db.users.insertMany(...))."}},"required":["query"]}"#
                ),
                TabTool.spec,
                AIToolSpec(
                    name: "get_open_tabs",
                    description: "List the user's open panes, numbered as shown in the UI (1 = top pane), each with its kind, title, focus, and query script. Call this when the user says \"this query/tab\" and more than one editor pane is open.",
                    parametersJSON: #"{"type":"object","properties":{}}"#
                ),
                AIToolSpec(
                    name: "run_tab_statements",
                    description: "Run the statements in the open Mongo shell query tab (all, the selection, or the one under the cursor).",
                    parametersJSON: #"{"type":"object","properties":{"which":{"type":"string","enum":["all","selection","cursor"],"description":"Which statements to run."}},"required":["which"]}"#
                ),
                AIToolSpec(
                    name: "create_debug_tab",
                    description: "Open a new query tab containing the given MongoDB shell query script.",
                    parametersJSON: #"{"type":"object","properties":{"sql":{"type":"string","description":"The query script."},"query":{"type":"string","description":"The query script."},"title":{"type":"string"}}}"#
                ),
                AIToolSpec(
                    name: "open_mermaid_tab",
                    description: Self.openMermaidTabDescription,
                    parametersJSON: Self.openMermaidTabParameters
                ),
                AIToolSpec(
                    name: "get_artifact",
                    description: "Look up a durable artifact (a query/tab this agent previously created or ran) by id — its title, kind, and the payload/result of its latest run, or a specific version if requested.",
                    parametersJSON: #"{"type":"object","properties":{"artifact_id":{"type":"string"},"version_number":{"type":"integer"}},"required":["artifact_id"]}"#
                ),
                AIToolSpec(
                    name: "get_artifact_overview",
                    description: "Cheap first look at a large artifact before reading it: payload size and how many chunks read_artifact_chunk needs to cover it, without the content itself. Call this first if get_artifact might return too much (e.g. a run_tab_statements artifact with many statements).",
                    parametersJSON: #"{"type":"object","properties":{"artifact_id":{"type":"string"},"version_number":{"type":"integer"}},"required":["artifact_id"]}"#
                ),
                AIToolSpec(
                    name: "read_artifact_chunk",
                    description: "Read one bounded chunk of a large artifact's result (one chunk per statement for a multi-statement run) — loop chunk_index from 0 to total_chunks-1 to read all of it without truncation.",
                    parametersJSON: #"{"type":"object","properties":{"artifact_id":{"type":"string"},"version_number":{"type":"integer"},"chunk_index":{"type":"integer"}},"required":["artifact_id","chunk_index"]}"#
                ),
            ]
        }
        return [
            AIToolSpec(name: "get_schema", description: "Return schema metadata. Call with no arguments (or mode=\"overview\") first — it returns every known table/view's name and kind, no DDL, cheap. Only call mode=\"ddl\" for the specific tables you actually need (pass 'tables'); it returns their full CREATE statements.", parametersJSON: #"{"type":"object","properties":{"mode":{"type":"string","enum":["overview","ddl"],"description":"\"overview\" (default): names and kinds only, no DDL. \"ddl\": full CREATE statements for 'tables'."},"tables":{"type":"array","items":{"type":"string"},"description":"Table/view names to fetch DDL for. Required when mode is \"ddl\" (max 50 per call); ignored otherwise."}}}"#),
            AIToolSpec(name: "propose_sql", description: "Put SQL or NoSQL query into the user's active query editor tab without executing it (automatically creates a new query tab if none is open). Use this tool whenever writing, generating, or updating a query for the user.", parametersJSON: #"{"type":"object","properties":{"sql":{"type":"string"}},"required":["sql"]}"#),
            AIToolSpec(name: "run_sql", description: "Run one SQL statement through the approval gate and return up to 100 sampled rows.", parametersJSON: #"{"type":"object","properties":{"sql":{"type":"string"}},"required":["sql"]}"#),
            AIToolSpec(name: "get_sample_rows", description: "Return a few example rows from a table (only when the user has opted in).", parametersJSON: #"{"type":"object","properties":{"table":{"type":"string"}},"required":["table"]}"#),
            TabTool.spec,
            AIToolSpec(name: "get_open_tabs", description: "List the user's open panes, numbered as shown in the UI (1 = top pane), each with its id, kind, title, focus, and the editor's SQL. read_current_tab reads what the others show. Call this when the user says \"this query/tab\" and more than one editor pane is open, then ask which pane number they mean.", parametersJSON: #"{"type":"object","properties":{}}"#),
            AIToolSpec(name: "run_tab_statements", description: "Run the statements in the open SQL tab (all, the selection, or the one under the cursor), each through the approval gate.", parametersJSON: #"{"type":"object","properties":{"which":{"type":"string","enum":["all","selection","cursor"],"description":"Which statements to run."}},"required":["which"]}"#),
            AIToolSpec(name: "explain_query", description: "EXPLAIN the statement under the cursor and return the query plan tree.", parametersJSON: #"{"type":"object","properties":{"analyze":{"type":"boolean","description":"Use EXPLAIN ANALYZE (actually runs the statement)."}}}"#),
            AIToolSpec(name: "create_debug_tab", description: "Open a new SQL editor tab containing the given SQL.", parametersJSON: #"{"type":"object","properties":{"sql":{"type":"string"},"title":{"type":"string"}},"required":["sql"]}"#),
            AIToolSpec(name: "open_mermaid_tab", description: Self.openMermaidTabDescription, parametersJSON: Self.openMermaidTabParameters),
            AIToolSpec(name: "get_artifact", description: "Look up a durable artifact (a query/tab this agent previously created or ran) by id — its title, kind, and the payload/result of its latest run, or a specific version if requested.", parametersJSON: #"{"type":"object","properties":{"artifact_id":{"type":"string"},"version_number":{"type":"integer"}},"required":["artifact_id"]}"#),
            AIToolSpec(name: "get_artifact_overview", description: "Cheap first look at a large artifact before reading it: payload size and how many chunks read_artifact_chunk needs to cover it, without the content itself. Call this first if get_artifact might return too much (e.g. a run_tab_statements artifact with many statements).", parametersJSON: #"{"type":"object","properties":{"artifact_id":{"type":"string"},"version_number":{"type":"integer"}},"required":["artifact_id"]}"#),
            AIToolSpec(name: "read_artifact_chunk", description: "Read one bounded chunk of a large artifact's result (one chunk per statement for a multi-statement run) — loop chunk_index from 0 to total_chunks-1 to read all of it without truncation.", parametersJSON: #"{"type":"object","properties":{"artifact_id":{"type":"string"},"version_number":{"type":"integer"},"chunk_index":{"type":"integer"}},"required":["artifact_id","chunk_index"]}"#),
        ]
    }

    public func execute(_ call: AIToolCall) async -> ToolOutcome {
        await execute(call, lease: .alwaysValid())
    }

    public func execute(_ call: AIToolCall, lease: AIExecutionLease) async -> ToolOutcome {
        guard lease.isValid else { return .denied }
        return switch call.name {
        case "get_schema": await getSchema(tables: call.args["tables"], mode: call.args["mode"], lease: lease)
        case "propose_sql", "propose_query": propose(call.args["query"] ?? call.args["sql"], lease: lease)
        case "run_sql": await tied { await runSQL(call.args["sql"], lease: lease) }
        case "get_sample_rows": await sampleRows(table: call.args["table"], lease: lease)
        case "read_current_tab": readTab(TabRequest(call.args))
        case "get_open_tabs": openTabsList()
        case "run_tab_statements": await tied { await runTabStatements(which: call.args["which"], lease: lease) }
        case "explain_query": await explainQuery(analyze: call.args["analyze"] == "true", lease: lease)
        case "create_debug_tab": createDebugTabTool(sql: call.args["sql"], title: call.args["title"], lease: lease)
        case "open_mermaid_tab": openMermaidTabTool(diagram: call.args["diagram"], title: call.args["title"], lease: lease)
        case "get_artifact": getArtifact(artifactID: call.args["artifact_id"], versionNumber: call.args["version_number"])
        case "get_artifact_overview": getArtifactOverview(artifactID: call.args["artifact_id"], versionNumber: call.args["version_number"])
        case "read_artifact_chunk": readArtifactChunk(
            artifactID: call.args["artifact_id"], versionNumber: call.args["version_number"], chunkIndex: call.args["chunk_index"]
        )
        default: .failed("Unknown tool '\(call.name)'")
        }
    }

    // MARK: - get_schema (metadata only, no DB read of rows)

    /// mode="overview" (default, and any unrecognized mode — backward
    /// compatible with callers still sending the pre-Task-6.1 shape with no
    /// mode at all): bounded {name, kind} list, no DDL. mode="ddl": full
    /// CREATE statements, but only for the explicit, bounded `tables` list.
    private func getSchema(tables filter: String?, mode: String?, lease: AIExecutionLease) async -> ToolOutcome {
        guard lease.isValid else { return .denied }
        if let catalog {
            let normalizedMode = (mode ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            do {
                if normalizedMode == "ddl" {
                    return try await getSchemaDDL(tables: filter, catalog: catalog, lease: lease)
                }
                return try await getSchemaOverview(catalog: catalog, lease: lease)
            } catch {
                guard lease.isValid else { return .denied }
                return .failed(error.localizedDescription)
            }
        } else if let listCollections {
            guard lease.isValid else { return .denied }
            let cols = listCollections()
            guard lease.isValid else { return .denied }
            return .ok(Self.json(tellingMode(["collections": cols])))
        }
        return .failed("Schema catalog unavailable for this connection")
    }

    /// Task 6.2: cached by a digest of the current object list, so repeated
    /// overview calls on an unchanged schema skip rebuilding the payload. A
    /// changed digest (new/dropped table, or an explicit `catalog.invalidate()`
    /// schema refresh) always wins over the cache since the digest itself is
    /// recomputed from a fresh `catalog.objects()` fetch every call.
    private func getSchemaOverview(catalog: SchemaCatalog, lease: AIExecutionLease) async throws -> ToolOutcome {
        let fetch = try await overviewEntries(catalog: catalog)
        guard lease.isValid else { return .denied }
        let entries: [[String: String]]
        if let cache = overviewCache, cache.digest == fetch.digest {
            entries = cache.entries
        } else {
            entries = fetch.entries
            overviewCache = OverviewCache(digest: fetch.digest, entries: fetch.entries)
            overviewBuildCount += 1
        }
        return .ok(Self.json(tellingMode(["objects": entries])))
    }

    /// Fetches the current object list once and builds the bounded overview
    /// payload, shared across concurrent callers via `overviewInFlight` so N
    /// simultaneous get_schema(overview) calls cause exactly one
    /// `catalog.objects()` round trip instead of N (Task 6.2). The task body
    /// captures no MainActor-isolated state (only the Sendable `catalog`
    /// actor and a local `Int`), so it needs no isolation of its own.
    private func overviewEntries(catalog: SchemaCatalog) async throws -> OverviewFetch {
        if let inFlight = overviewInFlight {
            return try await inFlight.value
        }
        overviewFetchCount += 1
        let limit = Self.overviewLimit
        let task = Task { () async throws -> OverviewFetch in
            let objects = try await catalog.objects()
            let relational = objects
                .filter { $0.kind == .table || $0.kind == .view }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            let digest = relational.map { "\($0.kind.rawValue):\($0.database ?? "").\($0.name)" }.joined(separator: "\n")
            let bounded = relational.prefix(limit)
            let entries = bounded.map { ["name": $0.name, "kind": $0.kind.rawValue, "schema": $0.database ?? ""] }
            return OverviewFetch(digest: digest, entries: entries)
        }
        overviewInFlight = task
        defer { overviewInFlight = nil }
        return try await task.value
    }

    /// mode="ddl": full DDL, but only for the explicit `tables` list (bounded
    /// by `ddlTableLimit`) — never the whole catalog in one call. A name that
    /// matches no known table/view is skipped silently (same "no entry, no
    /// error" convention the old unfiltered path already used). DDL past
    /// `ddlCharacterLimit` is cut, and what is missing is named.
    private func getSchemaDDL(tables filter: String?, catalog: SchemaCatalog, lease: AIExecutionLease) async throws -> ToolOutcome {
        let wanted = Self.parseTableFilter(filter)
        guard !wanted.isEmpty else {
            return .failed("get_schema mode \"ddl\" requires a non-empty 'tables' list")
        }
        guard wanted.count <= Self.ddlTableLimit else {
            return .failed("get_schema mode \"ddl\" supports at most \(Self.ddlTableLimit) tables per call")
        }
        let objects = try await catalog.objects()
        guard lease.isValid else { return .denied }
        let matches = objects
            .filter {
                ($0.kind == .table || $0.kind == .view)
                    && (wanted.contains($0.name.lowercased())
                        || wanted.contains("\($0.database ?? "").\($0.name)".lowercased()))
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        var entries: [[String: Any]] = []
        var omitted: [String] = []
        var remaining = Self.ddlCharacterLimit
        for object in matches {
            guard remaining > 0 else {
                omitted.append(object.qualifiedName)
                continue
            }
            guard lease.isValid else { return .denied }
            let definition = (try? await catalog.ddl(of: object)) ?? ""
            // The query of a view can hold a connection string, and so can the
            // options and the comment of a table that stands for one on
            // another server.
            let ddl = SQLSecretRedactor.redact(Self.withoutAccounts(definition), driver: nil)
            guard lease.isValid else { return .denied }
            entries.append(["name": object.name, "kind": object.kind.rawValue, "ddl": Self.bounded(ddl, to: remaining)])
            remaining -= ddl.count
        }
        guard lease.isValid else { return .denied }
        var payload: [String: Any] = ["objects": entries]
        if !omitted.isEmpty {
            payload["omitted"] = omitted
            payload["note"] = "The DDL of the tables in 'omitted' did not fit. Ask for fewer tables per call."
        }
        return .ok(Self.json(tellingMode(payload)))
    }

    /// `ddl` up to the last whole line within `limit` characters, followed by
    /// a comment that says how much is missing.
    static func bounded(_ ddl: String, to limit: Int) -> String {
        guard ddl.count > limit else { return ddl }
        let head = ddl.prefix(limit)
        let kept = head.lastIndex(of: "\n").map { head[..<$0] } ?? head
        return "\(kept)\n-- Cut here: \(ddl.count - kept.count) more characters of DDL are not shown."
    }

    /// The engines of MySQL and MariaDB whose tables stand for one on another
    /// server. The options or the comment of the table say where it is and
    /// who signs in
    /// (https://dev.mysql.com/doc/refman/8.4/en/federated-create-connection.html,
    /// https://mariadb.com/kb/en/spider-table-parameters/,
    /// https://mariadb.com/kb/en/about-sphinxse/).
    public static let remoteEngines: Set<String> = ["FEDERATED", "CONNECT", "SPIDER", "SPHINX"]

    /// `ddl` without the accounts and hosts in it, which name a person and a
    /// computer and say nothing about the data. MySQL writes the account that
    /// defined a view or a trigger into its head, as
    /// `` DEFINER=`root`@`10.0.0.1` ``
    /// (https://dev.mysql.com/doc/refman/8.4/en/show-create-view.html).
    /// Lines of comment can stand in front. A trigger of SQL Server names the
    /// one it runs as
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/execute-as-clause-transact-sql).
    /// Of a table with one of `remoteEngines`, everything behind the engine is left
    /// out. SHOW CREATE TABLE begins a new line for it after the columns.
    public static func withoutAccounts(_ ddl: String) -> String {
        let name = #"(`([^`]|``)*`|"([^"]|"")*"|[^\s`"@]+)"#
        let head = #"^((?:--[^\n]*\n\s*)*+CREATE\s+(OR\s+REPLACE\s+)?(ALGORITHM\s*=\s*\w+\s+)?)"#
        let anonymous = ddl.replacingOccurrences(
            of: head + #"DEFINER\s*=\s*"# + name + "(@" + name + #")?\s+"#, with: "$1",
            options: [.regularExpression, .caseInsensitive]
        ).replacingOccurrences(
            of: #"\b(EXEC(UTE)?\s+AS\s+((USER|LOGIN)\s*=\s*)?N?)'([^']|'')*'"#, with: "$1'(left out)'",
            options: [.regularExpression, .caseInsensitive]
        )
        let engines = remoteEngines.sorted().joined(separator: "|")
        return anonymous.replacingOccurrences(
            of: #"(\n\)\s*ENGINE\s*=\s*("# + engines + #"))\b[\s\S]*$"#, with: "$1\n-- The options of the table are not given.",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    /// Array-shaped tool args arrive as a comma-joined string in this file's
    /// convention (see `execute`'s dispatch) — matches the pre-Task-6.1
    /// `tables` parsing exactly.
    private static func parseTableFilter(_ filter: String?) -> Set<String> {
        let filter = filter ?? ""
        // The assistant sends a list; names separated by commas are read too.
        let names = (try? JSONDecoder().decode([String].self, from: Data(filter.utf8))) ?? filter.components(separatedBy: ",")
        return Set(names.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    public static func parseTableRef(_ input: String, in objects: [SchemaObject]) -> Result<TableRef, String> {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // One list holds the objects of one database.
        let catalog = objects.first?.catalog
        if trimmed.contains(".") {
            let parts = trimmed.split(separator: ".", maxSplits: 1).map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"`;,() "))
            }
            if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty {
                return .success(TableRef(database: parts[0], name: parts[1], catalog: catalog))
            }
        }
        let cleanName = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"`;,() "))
        let matching = objects.filter {
            ($0.kind == .table || $0.kind == .view)
                && $0.name.caseInsensitiveCompare(cleanName) == .orderedSame
        }
        if matching.count == 1 {
            return .success(matching[0].ref)
        } else if matching.count > 1 {
            let schemas = matching.compactMap(\.database).sorted().joined(separator: ", ")
            return .failure("Table '\(cleanName)' is ambiguous across schemas (\(schemas)). Please specify schema qualification (e.g. '\(matching[0].database ?? "schema").\(cleanName)').")
        }
        return .success(TableRef(name: cleanName, catalog: catalog))
    }

    // MARK: - propose_sql (harmless — inserts into the editor, never runs)

    private func propose(_ sql: String?, lease: AIExecutionLease) -> ToolOutcome {
        guard let sql, !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed("propose_sql requires 'sql'")
        }
        guard lease.isValid else { return .denied }
        onPropose(sql, Self.tabTitle(explicit: nil, sql: sql))
        return .ok(Self.json(tellingMode(tabResultPayload(["proposed": true], text: sql))))
    }

 /// Folds the tab identity `readActiveTab()` now reports
 /// into a propose_sql/create_debug_tab JSON result, so the
    /// assistant can say "created query in tab {xxx}" and reference it
    /// correctly on a later turn. Best-effort: a nil snapshot (e.g. the
    /// mutation landed in a tab kind `readActiveTab()` doesn't cover, such as
    /// Qdrant) just omits these fields rather than failing the tool call.
    /// `text` is what was just written there. What `readActiveTab()` gives is
    /// for the model and can have less in it, so it is not kept as a version.
    private func tabResultPayload(_ base: [String: Any], text: String) -> [String: Any] {
        guard let snapshot = readActiveTab() else { return base }
        var payload = base
        payload["tab_id"] = snapshot.tabID
        payload["tab_title"] = given(title: snapshot.tabTitle)
        if let pane = snapshot.pane { payload["pane"] = pane }
 // the tab now holds whatever propose_sql/create_debug_tab just
        // wrote — record that as the artifact's next version so the bubble
        // can link to it and it survives a history reload.
        if let kind = Self.artifactKind(forTabID: snapshot.tabID),
           let recorded = recordArtifactVersion(
               kind: kind, title: snapshot.tabTitle, tabID: snapshot.tabID, payload: text
           ) {
            payload["artifact_id"] = recorded.artifactID.uuidString
            payload["artifact_version"] = recorded.versionNumber
        }
        return payload
    }

    /// Called with partial SQL fragments as the LLM streams the `propose_sql`
    /// argument in real-time, so the editor tab updates character-by-character.
    public func streamPropose(_ partialSQL: String) {
        guard !partialSQL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // Streaming fragments carry no title: the tab already exists by the time
        // the first fragment lands, and a half-written statement would derive a
        // misleading name from an incomplete FROM clause.
        if let onProposalPart { onProposalPart(partialSQL) } else { onPropose(partialSQL, nil) }
    }

    /// The person approves a statement for the connection of the moment its
    /// card is shown. When that is lost and replaced meanwhile, the statement
    /// is not sent and the tool answers with the reason.
    private func tied(_ run: @MainActor () async -> ToolOutcome) async -> ToolOutcome {
        guard let connection = session?.tieRun() else { return await run() }
        defer { connection.end() }
        return await connection.run { await run() }
    }

    // MARK: - run_sql (approval → QueryService → ≤100-row sample)

    private func runSQL(_ sql: String?, lease: AIExecutionLease) async -> ToolOutcome {
        guard let sql, !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed("run_sql requires 'sql'")
        }
        let startTime = now()
        let maxDuration = executionDeadlineSeconds
        let durationLabel = (maxDuration ?? 110) > 0 ? "\(Int(maxDuration ?? 110))s" : "110s"
        if let maxDuration, now().timeIntervalSince(startTime) >= maxDuration {
            return .failed("Execution stopped: tool deadline (\(durationLabel)) exceeded")
        }
        let remainingForApproval = maxDuration.map { max(0, $0 - now().timeIntervalSince(startTime)) }
        let approval = await approve(sql, timeoutSeconds: remainingForApproval)
        if approval.isRefused { return .failed(Self.readOnlyRefusal) }
        guard approval.decision != .denied else { return .denied }
        guard lease.isValid else { return .denied }

        let remainingForQuery = maxDuration.map { max(0, $0 - now().timeIntervalSince(startTime)) }
        if let remaining = remainingForQuery, remaining <= 0 {
            return .failed("Execution stopped: tool deadline (\(durationLabel)) exceeded")
        }

        do {
            guard var payload = try await run(sql, approval: approval, lease: lease, startTime: startTime) else {
                return .denied
            }
            recordRunSQLArtifact(sql: sql, into: &payload)
            return .ok(Self.json(payload))
        }
        catch is CancellationError { return .denied }
        catch {
            guard lease.isValid else { return .denied }
            return .failed(error.localizedDescription)
        }
    }

 // MARK: - get_sample_rows (opt-in; the opt-in is the consent)

    private func sampleRows(table name: String?, lease: AIExecutionLease) async -> ToolOutcome {
        guard options.allowSampleRows else { return .denied }
        guard let session else { return .failed("Sample rows unavailable for this connection") }
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed("get_sample_rows requires 'table'")
        }
        let objects = (try? await catalog?.objects()) ?? []
        guard lease.isValid else { return .denied }
        let tableRef: TableRef
        switch Self.parseTableRef(name, in: objects) {
        case .success(let ref):
            tableRef = ref
        case .failure(let error):
            return .failed(error)
        }
        let sql = session.dialect.select(
            from: tableRef, whereClause: nil, orderBy: nil, limit: Self.sampleRowsLimit
        )
        guard lease.isValid else { return .denied }
        // Built here from a quoted table name and a LIMIT, so no model text
        // reaches it: it runs without a card, on the read-only connection
        // when it can and otherwise on the session's own connection.
        let startTime = now()
        let maxDuration = executionDeadlineSeconds
        func remaining() -> TimeInterval? {
            maxDuration.map { max(0, $0 - now().timeIntervalSince(startTime)) }
        }
        do {
            let route = try await route(for: session, within: maxDuration, deadline: maxDuration ?? 110)
            if case .readOnly(let readOnly) = route {
                do {
                    return .ok(Self.json(try await drainReadOnly(
                        sql, on: readOnly, lease: lease, timeoutOverrideSeconds: remaining()
                    )))
                } catch DriverError.readOnlyUnavailable {
                    // The read-only mode did not start, so the statement did
                    // not run; it runs on the session's own connection below.
                } catch DriverError.connectionLost {
                    // The read-only connection dropped. The sample is built
                    // here, not by the model, so it runs on the session's
                    // own connection below; the pool replaces the dropped
                    // connection once its lease is handed back as failed.
                }
            }
            return .ok(Self.json(try await drainSample(
                sql, lease: lease, timeoutOverrideSeconds: remaining(), database: tableRef.catalog
            )))
        }
        catch is CancellationError { return .denied }
        catch {
            guard lease.isValid else { return .denied }
            return .failed(error.localizedDescription)
        }
    }

 // MARK: - SQL-tab tools

    /// What the app holds of a tab. Nothing is asked of the database.
    private func readTab(_ request: TabRequest) -> ToolOutcome {
        guard let tab = readAnyTab(request) else {
            return .failed(request.tabID == nil
                ? "No tab is open that can be read"
                : "No open tab has this id. get_ui_state lists the tabs that are open now.")
        }
        return .ok(Self.json(TabTool.answer(tab)))
    }

    /// List every open pane, numbered as the UI shows them, so the assistant can
 /// disambiguate a split before acting.
    private func openTabsList() -> ToolOutcome {
        let panes = readOpenTabs()?.panes ?? []
        var remaining = Self.ddlCharacterLimit
        let serialized = panes.map { pane -> [String: Any] in
            var object: [String: Any] = [
                "tab_id": pane.id,
                "pane": pane.number,
                "focused": pane.focused,
                "kind": pane.kind,
                "title": pane.title,
            ]
            if let sql = pane.sql {
                object["sql"] = TabTool.cut(sql, to: remaining)
                remaining = max(0, remaining - sql.count)
            }
            return object
        }
        return .ok(Self.json([
            "pane_count": panes.count,
            "focused_pane": panes.first(where: { $0.focused })?.number ?? 0,
            "panes": serialized,
            "note": TabTool.hint,
        ]))
    }

 /// run the tab's statements for `which` ("all"|"selection"|"cursor"),
    /// each through the same DangerGuard→approval→QueryService chain as run_sql —
    /// no shortcut past approval, and stop at the first denial or error.
    private func runTabStatements(which: String?, lease: AIExecutionLease) async -> ToolOutcome {
        let mode = which ?? "all"
        let statements: [String]
        do {
            statements = try activeTabStatements(mode)
        } catch {
            return .failed(error.localizedDescription)
        }
        guard !statements.isEmpty else {
            return .failed("No statements found for run mode '\(mode)'")
        }
        var results: [[String: Any]] = []
        var stoppedEarly = false
        let startTime = now()
        let maxDuration = executionDeadlineSeconds
        let durationLabel = (maxDuration ?? 110) > 0 ? "\(Int(maxDuration ?? 110))s" : "110s"
        for sql in statements {
            if let maxDuration, now().timeIntervalSince(startTime) >= maxDuration {
                stoppedEarly = true
                results.append(["sql": given(statement: sql), "error": "Execution stopped: tool deadline (\(durationLabel)) exceeded"])
                break
            }
            let remainingForApproval = maxDuration.map { max(0, $0 - now().timeIntervalSince(startTime)) }
            let approval = await approve(sql, timeoutSeconds: remainingForApproval)
            if approval.isRefused {
                stoppedEarly = true
                results.append(["sql": given(statement: sql), "error": Self.readOnlyRefusal])
                break
            }
            guard approval.decision != .denied else { stoppedEarly = true; break }
            if let maxDuration, now().timeIntervalSince(startTime) >= maxDuration {
                stoppedEarly = true
                results.append(["sql": given(statement: sql), "error": "Execution stopped: tool deadline (\(durationLabel)) exceeded"])
                break
            }
            guard lease.isValid else { return .denied }

            let remainingForQuery = maxDuration.map { max(0, $0 - now().timeIntervalSince(startTime)) }
            if let remaining = remainingForQuery, remaining <= 0 {
                stoppedEarly = true
                results.append(["sql": given(statement: sql), "error": "Execution stopped: tool deadline (\(durationLabel)) exceeded"])
                break
            }

            do {
                guard var payload = try await run(sql, approval: approval, lease: lease, startTime: startTime) else {
                    stoppedEarly = true
                    break
                }
                payload["sql"] = given(statement: sql)
                results.append(payload)
            } catch is CancellationError {
                return .denied
            } catch {
                guard lease.isValid else { return .denied }
                stoppedEarly = true
                results.append(["sql": given(statement: sql), "error": given(error: error.localizedDescription, of: sql)])
                break
            }
        }
        var outcome: [String: Any] = ["statements": results, "stopped_early": stoppedEarly]
        recordRunTabStatementsArtifact(statements: statements, results: results, into: &outcome)
        return .ok(Self.json(outcome))
    }

    /// EXPLAIN the statement under the cursor as a PlanNode tree, and only
    /// that: `ExplainRequest` lets no write run, whatever `analyze` asks for,
    /// and the answer then says why the plan is an estimate. Always asks,
    /// since even an estimate is work on the user's server. The card
    /// shows the level of the statement itself, so it names what is being
    /// explained; the write gate has nothing to ask about a text that
    /// `ExplainRequest` allows. Keeps raw columns/rows for the tree parser.
    private func explainQuery(analyze: Bool, lease: AIExecutionLease) async -> ToolOutcome {
        guard let session, session.capabilities.explain else {
            return .failed("EXPLAIN is not available for this connection")
        }
        let statements: [String]
        do {
            statements = try activeTabStatements("cursor")
        } catch {
            return .failed(error.localizedDescription)
        }
        guard let statement = statements.first, !statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed("No statement under the cursor to explain")
        }
        // The card and the request are about the query that is sent.
        let read: ReadOfWrite?
        do {
            read = try QueryService.readToPlan(insteadOf: statement, on: session)
        } catch {
            return .failed(error.localizedDescription)
        }
        let sql = read?.sql ?? statement
        let danger = DangerGuard.classify(sql, on: session)
        // Denied for the reason `approve(_:)` gives: typing a name to
        // confirm a destructive SQL statement stays a manual action.
        if case .typedConfirm = danger { return .denied }
        guard var request = ExplainRequest(statement: sql, analyze: analyze && read == nil, on: session) else {
            return .failed(
                "Only one statement that has a query plan, such as SELECT, INSERT, UPDATE or DELETE, can be explained. "
                    + "Explain options before it, EXECUTE parameters other than literals, a backslash before a quote, "
                    + "and on MySQL a function with side effects that planning can call are not accepted."
            )
        }

        if analyze, read != nil { request = request.estimated(because: .write) }

        // Before the card, so that nobody approves a plan that cannot be
        // made. The router looks again after it. What keeps the estimate from
        // another connection, such as a changed setting, makes a measured
        // plan there another one too.
        do {
            _ = try estimatesOnOwnConnection(request.estimate, of: session)
        } catch {
            return .failed((error as? SidePlanRefused)?.toolMessage ?? error.localizedDescription)
        }

        let startTime = now()
        let maxDuration = executionDeadlineSeconds
        let durationLabel = (maxDuration ?? 110) > 0 ? "\(Int(maxDuration ?? 110))s" : "110s"
        if let maxDuration, now().timeIntervalSince(startTime) >= maxDuration {
            return .failed("Execution stopped: tool deadline (\(durationLabel)) exceeded")
        }

        let remainingForApproval = maxDuration.map { max(0, $0 - now().timeIntervalSince(startTime)) } ?? 110
        let promisedRun = request.measured != nil
        let approved = if promisedRun {
            await gate.approve(sql: sql, danger: danger, autoApprovable: false, timeoutSeconds: remainingForApproval)
        } else {
            await gate.approvePlanOnly(sql: sql, danger: danger, timeoutSeconds: remainingForApproval)
        }
        guard approved else { return .denied }
        guard lease.isValid else { return .denied }
        // The user can open a transaction while the card waits. Only a card
        // that said the statement runs is asked again, so one that promised
        // a plan alone never leads to a run.
        if promisedRun, let current = ExplainRequest(statement: sql, analyze: analyze, on: session) {
            request = current
        }

        let remainingForQuery = maxDuration.map { max(0, $0 - now().timeIntervalSince(startTime)) }
        if let remaining = remainingForQuery, remaining <= 0 {
            return .failed("Execution stopped: tool deadline (\(durationLabel)) exceeded")
        }

        do {
            var readOnly: ReadOnlyLease?
            if request.measured != nil {
                let route = try await route(for: session, within: remainingForQuery, deadline: maxDuration ?? 110)
                switch route {
                case .readOnly(let found): readOnly = found
                case .unavailable(.sessionState): request = request.estimated(because: .sessionState)
                case .unavailable(.connectionFailed), .notSupported:
                    request = request.estimated(because: .noReadOnlyConnection)
                }
            }
            func remaining() -> TimeInterval? {
                maxDuration.map { max(0, $0 - now().timeIntervalSince(startTime)) }
            }
            var ranStatement: Bool? = request.measured != nil
            var result: [String: Any]
            do {
                result = try await drainPlan(
                    request, on: readOnly, session: session, lease: lease, timeoutOverrideSeconds: remaining()
                )
            } catch let error as DriverError where readOnly != nil && Self.isReadOnlyConnectionGone(error) {
                request = request.estimated(because: .noReadOnlyConnection)
                // It can have begun before the connection was lost.
                ranStatement = nil
                result = try await drainPlan(
                    request, on: nil, session: session, lease: lease, timeoutOverrideSeconds: remaining()
                )
            }
            if let refusal = request.analyzeRefusal { result["analyze_refused"] = refusal.message }
            if hidesTransaction(from: request, of: session) { result["plan_scope"] = Self.besideTransaction }
            if read != nil { result["plan_of"] = Self.ofQueryOnly }
            var outcome = ToolOutcome.ok(Self.json(result))
            outcome.planRanStatement = ranStatement
            return outcome
        } catch is CancellationError {
            return .denied
        } catch {
            guard lease.isValid else { return .denied }
            if let refusal = error as? SidePlanRefused { return .failed(refusal.toolMessage) }
            // A table created in the transaction is missing where the plan
            // was asked for.
            let scope = hidesTransaction(from: request, of: session) ? " The plan is \(Self.besideTransaction)." : ""
            return .failed(error.localizedDescription + scope)
        }
    }

    private static let ofQueryOnly =
        "the SELECT that finds the rows of the statement, not the statement itself: this connection is in read-only mode, "
            + "where the server plans only queries. The cost of writing or locking the rows is missing, and the server can "
            + "choose another plan for the statement"
    private static let besideTransaction =
        "made on a separate connection, which does not see uncommitted changes of the session's open transaction"

    /// Whether the plan is made beside a transaction of the session, or with
    /// autocommit off, where every statement is in one. SQL Server's session
    /// gives no plan in a transaction.
    private func hidesTransaction(from request: ExplainRequest, of session: Session) -> Bool {
        let state = SessionStateTracker.shared.state(for: session.id)
        return (state.hasOpenTransaction || state.isAutocommitOff) && !request.estimate.switchesSession
    }

    private func estimatesOnOwnConnection(_ steps: PlanSteps, of session: Session) throws -> Bool {
        guard let router = planRouter() else { throw SidePlanRefused.noConnection }
        return try router.assistantUsesOwnConnection(for: steps, on: session)
    }

    final class ResultBox: @unchecked Sendable {
        let payload: [String: Any]
        init(_ payload: [String: Any] = [:]) { self.payload = payload }
    }

    /// Races an async operation against a timeout without blocking the caller on
    /// cancellation when child tasks are stuck on wedged sockets or non-cooperative loops.
    final class UnstoppableTimeoutRace: @unchecked Sendable {
        private let lock = NSLock()
        private var isResolved = false
        private var continuation: CheckedContinuation<ResultBox, any Error>?
        private var workTask: Task<Void, Never>?
        private var timeoutTask: Task<Void, Never>?

        static func run(
            timeoutSeconds: TimeInterval,
            timeoutError: @autoclosure @escaping @Sendable () -> any Error,
            work: @escaping @MainActor () async throws -> ResultBox
        ) async throws -> ResultBox {
            try Task.checkCancellation()

            let raceBox = RaceHolder()
            let box = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ResultBox, any Error>) in
                    let race = UnstoppableTimeoutRace(continuation: continuation)
                    let shouldStart = raceBox.setRace(race)
                    guard shouldStart else {
                        race.cancel()
                        return
                    }
                    race.start(timeoutSeconds: timeoutSeconds, timeoutError: timeoutError(), work: work)
                }
            } onCancel: {
                raceBox.cancel()
            }
            return box
        }

        init(continuation: CheckedContinuation<ResultBox, any Error>) {
            self.continuation = continuation
        }

        func cancel() {
            resolve(with: .failure(CancellationError()))
        }

        func start(
            timeoutSeconds: TimeInterval,
            timeoutError: @autoclosure @escaping @Sendable () -> any Error,
            work: @escaping @MainActor () async throws -> ResultBox
        ) {
            lock.lock()
            guard !isResolved else {
                lock.unlock()
                return
            }
            let workTask = Task { @MainActor in
                do {
                    let result = try await work()
                    self.resolve(with: .success(result))
                } catch {
                    self.resolve(with: .failure(error))
                }
            }
            self.workTask = workTask

            let timeoutTask = Task {
                let nanos = UInt64(max(0, timeoutSeconds) * 1_000_000_000)
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return
                }
                // Read first: cancelling the work can change what it says.
                let error = timeoutError()
                workTask.cancel()
                self.resolve(with: .failure(error))
            }
            self.timeoutTask = timeoutTask
            lock.unlock()
        }

        private func resolve(with result: Result<ResultBox, any Error>) {
            lock.lock()
            guard !isResolved else {
                lock.unlock()
                return
            }
            isResolved = true
            let cont = continuation
            continuation = nil
            let tTask = timeoutTask
            let wTask = workTask
            lock.unlock()

            tTask?.cancel()
            if case .failure = result {
                wTask?.cancel()
            }
            cont?.resume(with: result)
        }
    }

    final class RaceHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var _race: UnstoppableTimeoutRace?
        private var _isCancelled = false

        func setRace(_ race: UnstoppableTimeoutRace) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if _isCancelled {
                return false
            }
            _race = race
            return true
        }

        func cancel() {
            lock.lock()
            _isCancelled = true
            let r = _race
            lock.unlock()
            r?.cancel()
        }
    }

    /// What a plan waits for on the connection of `gate`. A running EXPLAIN is
    /// the plan itself.
    private nonisolated static func workBlockingPlan(on gate: SessionGate?) -> SessionWork? {
        guard let running = gate?.running, running != .explain else { return nil }
        return running
    }

    /// Why a statement got no answer in time. One that waited for `work`,
    /// a scope that has the connection, was never sent, and a reconnect would
    /// end what the user is running.
    private nonisolated static func timedOut(after seconds: String, behind work: SessionWork?) -> DriverError {
        guard let work else {
            return .queryFailed(
                message: "Query timed out after \(seconds)s — the connection may be stuck; try reconnecting.", code: nil
            )
        }
        let name = switch work {
        case .statement: "another statement"
        case .edits: "edits being saved"
        case .schemaChange: "a schema change"
        case .drop: "a drop"
        case .csvImport: "a CSV import"
        case .script: "a SQL import"
        case .explain: "an EXPLAIN"
        case .transactionControl: "a BEGIN, COMMIT or ROLLBACK"
        }
        return .queryFailed(
            message: "Not run: it waited \(seconds)s for \(name) on this connection. Try again once that has ended.", code: nil
        )
    }

    /// For a plan on the separate connection. A lock can hold it up, also one
    /// of the session's own open transaction, which a reconnect would lose.
    private nonisolated static let sidePlanTimedOut = DriverError.queryFailed(
        message: "The plan timed out on the separate connection it was asked for on. It may have waited for a lock, "
            + "which this session's own open transaction can hold. Reconnecting does not help and would lose that "
            + "transaction.",
        code: nil
    )

    /// The measured plan over `readOnly`, which is handed back as
    /// `drainReadOnly` does, or the estimated one without it.
    private func drainPlan(
        _ request: ExplainRequest, on readOnly: ReadOnlyLease?, session: Session, lease: AIExecutionLease,
        timeoutOverrideSeconds: TimeInterval?
    ) async throws -> [String: Any] {
        do {
            let plan = try await drainExplain(
                readOnly == nil ? request.estimate : request.measured ?? request.estimate, readOnly: readOnly,
                session: session, lease: lease, timeoutOverrideSeconds: timeoutOverrideSeconds
            )
            if let readOnly { Task { await readOnly.finish(failed: false) } }
            return plan
        } catch {
            let failed = !Self.isCancellation(error)
            if let readOnly { Task { await readOnly.finish(failed: failed) } }
            throw error
        }
    }

    private func drainExplain(
        _ steps: PlanSteps,
        readOnly: ReadOnlyLease?,
        session: Session,
        lease: AIExecutionLease,
        timeoutOverrideSeconds: TimeInterval? = nil
    ) async throws -> [String: Any] {
        guard lease.isValid else { throw CancellationError() }
        let effectiveTimeout: TimeInterval
        if let timeoutOverrideSeconds {
            effectiveTimeout = min(aiQueryTimeoutSeconds, max(0, timeoutOverrideSeconds))
        } else {
            effectiveTimeout = aiQueryTimeoutSeconds
        }

        let timeoutLabel = effectiveTimeout < 1 && effectiveTimeout > 0 ? String(format: "%.1f", effectiveTimeout) : "\(Int(ceil(effectiveTimeout)))"
        let isAside = try readOnly == nil && !estimatesOnOwnConnection(steps, of: session)
        let ownGate = readOnly == nil && !isAside ? session.gate : nil
        let router = planRouter()
        let box = try await UnstoppableTimeoutRace.run(
            timeoutSeconds: effectiveTimeout,
            timeoutError: isAside
                ? Self.sidePlanTimedOut
                : Self.timedOut(after: timeoutLabel, behind: Self.workBlockingPlan(on: ownGate))
        ) {
            guard lease.isValid else { throw CancellationError() }
            // The gate is asked about the text that is sent, and has nothing
            // to ask about a read. The card answers for no more than that, so
            // anything else is declined. A request that switches the session
            // sends the statement itself, which the server then does not run.
            let authorization = steps.switchesSession
                ? nil : try await Self.authorizeAfterCard(steps.plan, on: session, card: .noCard)
            defer { authorization?.finish() }
            let plan: RawPlan
            if let connection = readOnly?.connection {
                let bound = Duration.seconds(effectiveTimeout)
                plan = try await QueryService.capturePlan(
                    steps, on: session, via: { connection.executeReadOnly($0, timeout: bound) },
                    authorization: authorization
                )
            } else {
                guard let router else { throw SidePlanRefused.noConnection }
                do {
                    plan = try await router.captureForAssistant(steps, on: session, authorization: authorization)
                } catch DriverError.cancelled where isAside && !Task.isCancelled {
                    // What a driver reports for a plan past the router's bound.
                    throw Self.sidePlanTimedOut
                }
            }
            guard lease.isValid else { throw CancellationError() }
            return ResultBox(PlanPayload.object(for: plan))
        }
        return box.payload
    }

 /// create a fresh debug tab with the given SQL (never reuses a tab).
    private func createDebugTabTool(sql: String?, title: String?, lease: AIExecutionLease) -> ToolOutcome {
        guard let sql, !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed("create_debug_tab requires 'sql'")
        }
        guard lease.isValid else { return .denied }
        createDebugTab(sql, Self.tabTitle(explicit: title, sql: sql))
        return .ok(Self.json(tabResultPayload(["created": true], text: sql)))
    }

 /// follow-up. No `tabResultPayload`/artifact-linking here (unlike
    /// `createDebugTabTool` above) — `readActiveTab()`/`artifactKind(forTabID:)`
    /// only understand the SQL/Mongo/Qdrant editor tab kinds, and a Mermaid
    /// tab has no query text or run result to track as an artifact version.
    private func openMermaidTabTool(diagram: String?, title: String?, lease: AIExecutionLease) -> ToolOutcome {
        guard let diagram, !diagram.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed("open_mermaid_tab requires 'diagram'")
        }
        guard lease.isValid else { return .denied }
        let resolvedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        openMermaidTab(diagram, resolvedTitle?.isEmpty == false ? resolvedTitle : nil)
        return .ok(Self.json(["created": true]))
    }

    /// The model's own title if it sent one, otherwise a name derived from the
    /// statement.
    ///
    /// Every agent-created tab was landing as "Untitled", so a turn opening
    /// several left them indistinguishable. `title` is required by the backend
    /// schema now, but a model can still omit it, and the SQL itself names its
    /// own subject — the primary table is a far better label than a generic one.
    static func tabTitle(explicit: String?, sql: String) -> String? {
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        // First identifier after FROM/INTO/UPDATE/TABLE — the statement's subject
        // in every shape that reaches this tool. Nil rather than a guess when
        // nothing matches, so the caller's own default still applies.
        let pattern = #"(?i)\b(?:from|into|update|table)\s+([a-z_][\w."]*)"#
        guard let match = sql.range(of: pattern, options: .regularExpression) else { return nil }
        let clause = sql[match]
        guard let name = clause.split(whereSeparator: \.isWhitespace).last else { return nil }
        return String(name)
            .replacingOccurrences(of: "\"", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: ";,()"))
    }

 // MARK: - Artifacts

    /// Without a session it is a store with a language of its own.
    private var language: ValueMask.Language { if let session { .sql(session.config.driver) } else { .script } }

    /// A statement as the model may see it, without the passwords in it.
    private func given(statement: String) -> String { ValueMask.withoutSecrets(statement, language) }

    /// The words of a server about `statement`, which can repeat a part of it.
    private func given(error: String, of statement: String) -> String {
        switch language {
        case .sql(let driver): SQLSecretRedactor.redact(message: error, of: [statement], driver: driver)
        case .script: ValueMask.isAboutSecrets(error, isMessage: true) ? ValueMask.withheld : error
        }
    }

    /// The stored result of a version, whose statements can be older than the
    /// masking of what is stored.
    private func given(result: [String: Any]) -> [String: Any] {
        var result = result
        if let statements = result["statements"] as? [[String: Any]] { result["statements"] = statements.map { given(result: $0) } }
        if let columns = result["columns"] as? [String] { result["columns"] = columns.map { given(statement: $0) } }
        guard let sql = result["sql"] as? String else { return result }
        result["sql"] = given(statement: sql)
        if let error = result["error"] as? String { result["error"] = given(error: error, of: sql) }
        return result
    }

    /// A statement as a version keeps it. The mask is for SQL, where a run
    /// refuses it in the place of a password. A script would run with it, so
    /// it is kept as written.
    private func kept(_ statement: String) -> String {
        guard case .sql(let driver) = language else { return statement }
        return SQLSecretRedactor.redact(statement, driver: driver)
    }

    /// The title of a query as the model may see it.
    private func given(title: String) -> String { withoutValues(title) == nil ? title : KeptTitle.text }

 /// `WorkspaceTab.id` is `"<prefix>:<uuid>"` — the prefix
    /// alone says which query/tab kind a tab is, without this package needing
    /// to see `WorkspaceTab` itself (BerryAI must not import BerryUI). Nil
    /// for every other tab kind (table/collection/tool/alterTable), which
    /// these tools never create or run into.
    private static func artifactKind(forTabID tabID: String) -> Artifact.Kind? {
        if tabID.hasPrefix("editor:") { return .editorTab }
        if tabID.hasPrefix("mongoShell:") { return .mongoShell }
        if tabID.hasPrefix("qdrantQuery:") { return .qdrantQuery }
        return nil
    }

    /// Resolves the artifact linked to `tabID` (creating and linking a new
    /// one if it isn't linked yet) and appends `payload`/`resultSnapshotJSON`
    /// as its next version. A no-op (nil) whenever `store`/`profileID` aren't
    /// configured — artifact tracking is best-effort, never a reason to fail
    /// the underlying tool call.
    private func recordArtifactVersion(
        kind: Artifact.Kind, title: String, tabID: String, payload: String, resultSnapshotJSON: String? = nil
    ) -> (artifactID: UUID, versionNumber: Int)? {
        guard let store, let profileID else { return nil }
        let artifactID: UUID
        if let linked = resolveArtifactID(tabID), let existing = ownArtifact(linked) {
            // Only a newer build knows what an artifact of an unknown kind
            // holds, and it may not be able to read a SQL version of it.
            guard existing.kind.isKnown else { return nil }
            artifactID = existing.id
        } else {
            let artifact = Artifact(profileID: profileID, kind: kind, title: title)
            guard (try? store.saveArtifact(artifact)) != nil else { return nil }
            artifactID = artifact.id
            linkArtifact(tabID, artifactID)
        }
        guard let version = try? store.appendArtifactVersion(
            artifactID: artifactID, payload: kept(payload), resultSnapshotJSON: resultSnapshotJSON
        ) else { return nil }
        return (artifactID, version.versionNumber)
    }

    /// Same as `recordArtifactVersion`, but for a run with no open tab to
    /// link to (e.g. the agent iterating on a fix without ever creating a
    /// debug tab) — groups repeated untabbed runs onto one artifact for this
    /// executor's lifetime (one connection session) instead of each looking
    /// like an unrelated one-off.
    private func recordAdHocArtifactVersion(
        sql: String, resultSnapshotJSON: String
    ) -> (artifactID: UUID, versionNumber: Int)? {
        guard let store, let profileID else { return nil }
        let artifactID: UUID
        if let existing = adHocArtifactID {
            artifactID = existing
        } else {
            let artifact = Artifact(profileID: profileID, kind: .editorTab, title: "Ad-hoc run")
            guard (try? store.saveArtifact(artifact)) != nil else { return nil }
            artifactID = artifact.id
            adHocArtifactID = artifactID
        }
        guard let version = try? store.appendArtifactVersion(
            artifactID: artifactID, payload: kept(sql), resultSnapshotJSON: resultSnapshotJSON
        ) else { return nil }
        return (artifactID, version.versionNumber)
    }

 /// records this run_sql call as a new artifact version — onto the
    /// active tab's artifact if one is open and is a query/tab kind, else a
    /// per-session ad-hoc artifact.
    private func recordRunSQLArtifact(sql: String, into payload: inout [String: Any]) {
        let resultJSON = Self.json(payload)
        let recorded: (artifactID: UUID, versionNumber: Int)?
        if let snapshot = readActiveTab(), let kind = Self.artifactKind(forTabID: snapshot.tabID) {
            recorded = recordArtifactVersion(
                kind: kind, title: snapshot.tabTitle, tabID: snapshot.tabID,
                payload: sql, resultSnapshotJSON: resultJSON
            )
        } else {
            recorded = recordAdHocArtifactVersion(sql: sql, resultSnapshotJSON: resultJSON)
        }
        guard let recorded else { return }
        payload["artifact_id"] = recorded.artifactID.uuidString
        payload["artifact_version"] = recorded.versionNumber
    }

 /// one artifact version per `run_tab_statements` call (not per
    /// individual statement) — payload is every statement joined, so a
    /// version mirrors what "run all"/"run selection" actually ran, with its
    /// passwords masked. The `;` keeps a word of one statement from being read
    /// as the password of the one before.
    /// No ad-hoc fallback: this tool inherently runs an open tab's
    /// statements, so `readActiveTab()` is expected to resolve here.
    private func recordRunTabStatementsArtifact(
        statements: [String], results: [[String: Any]], into outcome: inout [String: Any]
    ) {
        guard let snapshot = readActiveTab(), let kind = Self.artifactKind(forTabID: snapshot.tabID) else { return }
        guard let recorded = recordArtifactVersion(
            kind: kind, title: snapshot.tabTitle, tabID: snapshot.tabID,
            payload: statements.joined(separator: ";\n"),
            resultSnapshotJSON: Self.json(["statements": results])
        ) else { return }
        outcome["artifact_id"] = recorded.artifactID.uuidString
        outcome["artifact_version"] = recorded.versionNumber
    }

    /// The artifact with `id` where it belongs to the connection of this
    /// conversation. One of another connection is answered like an ID that
    /// does not exist.
    private func ownArtifact(_ id: UUID) -> Artifact? {
        guard let store, let profileID, let artifact = try? store.artifact(id: id) else { return nil }
        return artifact.profileID == profileID ? artifact : nil
    }

    /// Looks up an artifact by id — its metadata plus the latest version, or
    /// a specific `versionNumber` if requested (the "agent can recall what it
 /// wrote" half). Read-only, local metadata only.
    private func getArtifact(artifactID: String?, versionNumber: String?) -> ToolOutcome {
        guard let artifactID, let uuid = UUID(uuidString: artifactID) else {
            return .failed("get_artifact requires a valid 'artifact_id'")
        }
        guard let store else { return .failed("Artifact storage unavailable") }
        guard let artifact = ownArtifact(uuid) else {
            return .failed("No artifact found for id \(artifactID)")
        }
        var object: [String: Any] = [
            "artifact_id": artifact.id.uuidString,
            "kind": artifact.kind.rawValue,
            "title": given(title: artifact.title),
        ]
        if let objectRef = artifact.objectRef { object["object_ref"] = objectRef }
        if let version = Self.resolveVersion(store: store, artifactID: uuid, versionNumber: versionNumber) {
            object["version_number"] = version.versionNumber
            let masked = withoutValues(version.payload)
            object["payload"] = masked ?? given(statement: version.payload)
            // The result repeats the statements.
            if masked == nil, let resultSnapshotJSON = version.resultSnapshotJSON {
                let parsed = try? JSONSerialization.jsonObject(with: Data(resultSnapshotJSON.utf8)) as? [String: Any]
                object["result"] = parsed.map { given(result: $0) } ?? given(statement: resultSnapshotJSON)
            }
        }
        return .ok(Self.json(object))
    }

 /// a cheap first look at a large artifact
    /// before reading it — size/chunk-count only, no content. Mirrors
    /// `get_schema`'s overview/ddl split: this is the "overview" half,
    /// `read_artifact_chunk` is the "ddl" (detail-on-demand) half.
    private func getArtifactOverview(artifactID: String?, versionNumber: String?) -> ToolOutcome {
        guard let artifactID, let uuid = UUID(uuidString: artifactID) else {
            return .failed("get_artifact_overview requires a valid 'artifact_id'")
        }
        guard let store else { return .failed("Artifact storage unavailable") }
        guard let artifact = ownArtifact(uuid) else {
            return .failed("No artifact found for id \(artifactID)")
        }
        var object: [String: Any] = [
            "artifact_id": artifact.id.uuidString,
            "kind": artifact.kind.rawValue,
            "title": given(title: artifact.title),
        ]
        if let version = Self.resolveVersion(store: store, artifactID: uuid, versionNumber: versionNumber) {
            object["version_number"] = version.versionNumber
            object["payload_length"] = version.payload.count
            object["chunk_count"] = Self.resultChunks(version.resultSnapshotJSON).count
        }
        return .ok(Self.json(object))
    }

 /// one bounded chunk of a version's result — one chunk per
    /// statement for `run_tab_statements`'s aggregated `{"statements":[...]}`
    /// shape (the only place a single version's result can genuinely outgrow
    /// one tool-result call: each statement is already capped by
    /// `drainSample`'s 100-row limit, but that cap doesn't bound the total
    /// across many statements). Every other shape is already bounded on its
    /// own, so it's just one chunk — this never special-cases "small" vs
    /// "large" artifacts, it just reports how many chunks there are. Always
    /// reports `chunk_index`/`total_chunks` so the model never has to guess
    /// whether it's read everything.
    private func readArtifactChunk(artifactID: String?, versionNumber: String?, chunkIndex: String?) -> ToolOutcome {
        guard let artifactID, let uuid = UUID(uuidString: artifactID) else {
            return .failed("read_artifact_chunk requires a valid 'artifact_id'")
        }
        guard let index = chunkIndex.flatMap(Int.init), index >= 0 else {
            return .failed("read_artifact_chunk requires a valid non-negative 'chunk_index'")
        }
        guard let store else { return .failed("Artifact storage unavailable") }
        guard ownArtifact(uuid) != nil,
              let version = Self.resolveVersion(store: store, artifactID: uuid, versionNumber: versionNumber) else {
            return .failed("No artifact version found for id \(artifactID)")
        }
        guard withoutValues(version.payload) == nil else {
            return .failed("The result of a saved version is not read in a conversation with a question about an error or a screen")
        }
        let chunks = Self.resultChunks(version.resultSnapshotJSON)
        guard !chunks.isEmpty else {
            return .failed("Artifact version has no result to read")
        }
        guard index < chunks.count else {
            return .failed("chunk_index \(index) out of range — total_chunks is \(chunks.count)")
        }
        return .ok(Self.json([
            "chunk_index": index,
            "total_chunks": chunks.count,
            "chunk": given(result: chunks[index]),
        ]))
    }

    /// Shared by `getArtifact`/`getArtifactOverview`/`readArtifactChunk`: the
    /// requested `versionNumber`, or the latest version if nil/unparseable.
    private static func resolveVersion(
        store: BerryStore, artifactID: UUID, versionNumber: String?
    ) -> ArtifactVersion? {
        if let versionNumber, let requested = Int(versionNumber) {
            return try? store.artifactVersion(artifactID: artifactID, versionNumber: requested)
        }
        return try? store.latestArtifactVersion(artifactID: artifactID)
    }

    /// Splits a version's stored result into addressable chunks: one entry
    /// per statement for `run_tab_statements`'s `{"statements":[...]}` shape,
    /// or the whole (already-bounded) object as a single chunk otherwise.
    /// Empty for a version with no result at all.
    private static func resultChunks(_ resultSnapshotJSON: String?) -> [[String: Any]] {
        guard let resultSnapshotJSON,
              let data = resultSnapshotJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        if let statements = object["statements"] as? [[String: Any]] {
            return statements
        }
        return [object]
    }

    // MARK: - Safety chain (shared by run_sql and run_tab_statements)

    /// How `approve(_:)` let a statement through, with the card's answer for
    /// the write gate that is asked before the statement runs.
    private struct Approval {
        let decision: AIApprovalDecision
        let card: AIApprovalCardPrompter
        /// Read-only mode refused the statement, so nobody was asked.
        var isRefused = false

        static let denied = Approval(decision: .denied, card: .noCard)
        static let refused = Approval(decision: .denied, card: .noCard, isRefused: true)
    }

    /// Classification and approval for one statement. Writes and DDL always
    /// get a card; only a statement `ReadOnlyStatement` proves read-only
    /// throughout may run without one.
    ///
    /// The card is the one confirmation: it shows the level the write gate
    /// asks for, and its answer reaches the gate through
    /// `AIApprovalCardPrompter`, so no second prompt appears. A second one
    /// would be a blocking native alert the chat does not show; unnoticed,
    /// it held the main actor and every later tool call until the gateway's
    /// 120-second timeout for a pending tool gave up.
    ///
    /// A SQL statement at `.typedConfirm`, such as DROP or TRUNCATE on
    /// production, is denied outright: typing a name to confirm destructive
    /// SQL stays a manual action in the editor, and the assistant reports
    /// that the statement has to be run by hand. A statement for a
    /// document, vector or search store can reach `.typedConfirm` with
    /// ordinary writes, since several writes approved together on production
    /// ask for the connection's name, so its card has the field to type
    /// into.
    ///
    /// On a read-only connection a write gets no card: an approval could not
    /// make it run.
    private func approve(_ sql: String, timeoutSeconds: TimeInterval? = nil) async -> Approval {
        if let session {
            let isRefused = session.protection.isReadOnly
                && ReadOnlyMode.refusal(of: sql, driver: session.config.driver) != nil
            if isRefused { return .refused }
        } else if directStatementIsRefused(sql) {
            return .refused
        }
        let danger: DangerLevel
        var cardTakesTypedName = false
        if let session {
            danger = DangerGuard.classify(sql, on: session)
        } else if let directStatementDanger {
            danger = directStatementDanger(sql)
            cardTakesTypedName = true
        } else {
            // With no session and no boundary to ask, the statement cannot
            // run; the card still shows what it would do anywhere, with no
            // engine rules.
            danger = DangerGuard.classify(
                sql, isProduction: false, driver: nil,
                target: WriteTarget(sessionID: UUID(), connectionName: "", databaseName: nil, driver: nil)
            )
        }
        if case .typedConfirm = danger {
            guard cardTakesTypedName else { return .denied }
            let seconds = timeoutSeconds ?? executionDeadlineSeconds ?? 110
            guard let typed = await gate.approveTyped(sql: sql, danger: danger, timeoutSeconds: seconds) else {
                return .denied
            }
            return Approval(decision: .approved, card: AIApprovalCardPrompter(shown: danger, typed: typed))
        }
        let autoApprovable = danger == .safe && isReadOnlyThroughout(sql)
        if autoApprovable, options.autoApproveSelects || gate.trustsWithoutCard(sql: sql, danger: danger) {
            return Approval(decision: .autoRun, card: .noCard)
        }
        let approved: Bool
        if let timeoutSeconds {
            approved = await gate.approve(sql: sql, danger: danger, autoApprovable: autoApprovable, timeoutSeconds: timeoutSeconds)
        } else if let deadline = executionDeadlineSeconds {
            approved = await gate.approve(sql: sql, danger: danger, autoApprovable: autoApprovable, timeoutSeconds: deadline)
        } else {
            approved = await gate.approve(sql: sql, danger: danger, autoApprovable: autoApprovable)
        }
        guard approved else { return .denied }
        return Approval(decision: .approved, card: AIApprovalCardPrompter(shown: danger, typed: nil))
    }

    /// Runs a statement the safety chain let through. A card-approved one
    /// runs on the session's own connection. An automatic run goes to the
    /// read-only connection; on an engine that has one but cannot use it
    /// now, the statement waits for a card saying why and runs on the
    /// session's own connection only once approved, so no automatic run
    /// reaches that connection. A write the read-only connection refused is
    /// the tool's error and is never run again elsewhere. Returns nil when
    /// that card is denied.
    private func run(
        _ sql: String, approval: Approval, lease: AIExecutionLease, startTime: Date
    ) async throws -> [String: Any]? {
        let maxDuration = executionDeadlineSeconds
        func remaining() -> TimeInterval? {
            maxDuration.map { max(0, $0 - now().timeIntervalSince(startTime)) }
        }
        let decision = approval.decision
        guard decision == .autoRun, let session else {
            return try await drainSample(
                sql, lease: lease, timeoutOverrideSeconds: remaining(), autoRun: decision == .autoRun,
                card: approval.card
            )
        }
        let reason: ReadOnlyUnavailableReason
        switch try await route(for: session, within: remaining(), deadline: maxDuration ?? 110) {
        case .notSupported where ReadOnlyConnections.supports(session):
            // Wrong wiring, since the engine has a read-only connection;
            // only an engine without one runs such a statement on the
            // session's own connection without a card.
            reason = .connectionFailed(ReadOnlyUnavailableReason.notSetUpDetail)
        case .notSupported:
            return try await drainSample(sql, lease: lease, timeoutOverrideSeconds: remaining())
        case .readOnly(let readOnly):
            do {
                return try await drainReadOnly(sql, on: readOnly, lease: lease, timeoutOverrideSeconds: remaining())
            } catch DriverError.readOnlyUnavailable(let detail) {
                reason = .connectionFailed(detail)
            }
        case .unavailable(let unavailable):
            reason = unavailable
        }
        // A turn stopped while its connection opened is answered as
        // unavailable too; it gets no card, which would wait for a turn that
        // is over.
        guard lease.isValid, !Task.isCancelled else { throw CancellationError() }
        // With nothing left of the deadline the card would expire as it
        // showed, and the model would read a denial nobody made.
        if let left = remaining(), left <= 0 { throw DeadlineExceeded(seconds: maxDuration ?? 110) }
        let danger = DangerGuard.classify(sql, on: session)
        guard await gate.approveOnSessionConnection(
            sql: sql, danger: danger, reason: reason, timeoutSeconds: remaining() ?? 110
        ) else { return nil }
        guard lease.isValid else { throw CancellationError() }
        if let left = remaining(), left <= 0 { throw DeadlineExceeded(seconds: maxDuration ?? 110) }
        return try await drainSample(
            sql, lease: lease, timeoutOverrideSeconds: remaining(),
            card: AIApprovalCardPrompter(shown: danger, typed: nil)
        )
    }

    private func route(for session: Session) async -> ReadOnlyRoute {
        guard let readOnlyRoute else { return ReadOnlyRoute.withoutConnections(for: session) }
        return await readOnlyRoute(session)
    }

    /// The route, waited for no longer than `seconds` and not past a Stop:
    /// opening the read-only connection can take as long as the pool's open
    /// bound, more than a tool call may have left, and a route may not
    /// answer a cancel at all. Throws `DeadlineExceeded` (reporting
    /// `deadline`) or `CancellationError`; the route goes on, and a lease it
    /// hands out after that is given straight back.
    private func route(
        for session: Session, within seconds: TimeInterval?, deadline: TimeInterval
    ) async throws -> ReadOnlyRoute {
        let wait = RouteWait()
        let routing = Task { @MainActor in
            let route = await self.route(for: session)
            guard !wait.answer(.success(route)), case .readOnly(let late) = route else { return }
            await late.finish(failed: false)
        }
        var timer: Task<Void, Never>?
        if let seconds {
            timer = Task {
                do {
                    try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                } catch {
                    // Cancelled because the route answered first.
                    return
                }
                if wait.answer(.failure(DeadlineExceeded(seconds: deadline))) { routing.cancel() }
            }
        }
        defer { timer?.cancel() }
        return try await withTaskCancellationHandler {
            try await wait.value()
        } onCancel: {
            if wait.answer(.failure(CancellationError())) { routing.cancel() }
        }
    }

    /// The first answer to one wait for a route: the route itself, the
    /// deadline or a Stop. The losers keep running.
    private final class RouteWait: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome: Result<ReadOnlyRoute, any Error>?
        private var waiter: CheckedContinuation<ReadOnlyRoute, any Error>?

        /// False when another answer came first; a lease `result` holds is
        /// then the caller's to give back.
        func answer(_ result: Result<ReadOnlyRoute, any Error>) -> Bool {
            let answered: (first: Bool, waiter: CheckedContinuation<ReadOnlyRoute, any Error>?) = lock.withLock {
                guard outcome == nil else { return (false, nil) }
                outcome = result
                defer { waiter = nil }
                return (true, waiter)
            }
            answered.waiter?.resume(with: result)
            return answered.first
        }

        func value() async throws -> ReadOnlyRoute {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ReadOnlyRoute, any Error>) in
                let ready: Result<ReadOnlyRoute, any Error>? = lock.withLock {
                    if outcome == nil { waiter = continuation }
                    return outcome
                }
                if let ready { continuation.resume(with: ready) }
            }
        }
    }

    /// Drains `sql` on the read-only connection and hands the connection
    /// back however the drain ends, a lease that arrived after the turn was
    /// cancelled included. It goes back when the drain gives up, not when
    /// the statement ends, because a statement that timed out can stay stuck
    /// on its socket; and on a task of its own, because after a failure the
    /// pool first checks that the connection still answers, which can take
    /// seconds the tool call does not wait for.
    private func drainReadOnly(
        _ sql: String, on readOnly: ReadOnlyLease, lease: AIExecutionLease, timeoutOverrideSeconds: TimeInterval?
    ) async throws -> [String: Any] {
        do {
            let payload = try await drainSample(sql, lease: lease, timeoutOverrideSeconds: timeoutOverrideSeconds, readOnly: readOnly)
            Task { await readOnly.finish(failed: false) }
            return payload
        } catch {
            let failed = !Self.isCancellation(error)
            Task { await readOnly.finish(failed: failed) }
            throw error
        }
    }

    /// Whether the error says that the read-only connection could not be used,
    /// not that the statement failed on it.
    private static func isReadOnlyConnectionGone(_ error: DriverError) -> Bool {
        switch error {
        case .readOnlyUnavailable, .connectionLost: true
        default: false
        }
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        if case DriverError.cancelled? = error as? DriverError { return true }
        return error is CancellationError
    }

    private struct DeadlineExceeded: LocalizedError {
        let seconds: TimeInterval
        var errorDescription: String? {
            "Execution stopped: tool deadline (\(seconds > 0 ? Int(seconds) : 110)s) exceeded"
        }
    }

    /// Bounds a real database round-trip from an AI tool call — comfortably
    /// under the gateway's `pending_tool_ttl` (2 minutes), leaving headroom
    /// for the rest of the client<->backend round-trip. PostgresNIO (and the
    /// other drivers) set no query timeout of their own, so a connection
    /// that goes quietly dead mid-query (e.g. a TCP socket wedged by a
    /// network blip, server already gone) otherwise hangs indefinitely —
    /// `pg_stat_activity` on the actual server shows nothing running when
    /// this happens, confirming the stall is client-side, not a real slow
    /// query. Every later `run_sql` queues behind the same stuck connection,
    /// so the model just keeps retrying and re-hanging. Same shape of bug as
    /// the embeddings HTTP client having no timeout, fixed here
    /// by cancelling the losing side of this race: a stream whose reader has
    /// gone ends its statement (`StatementTurn`).
    private let aiQueryTimeoutSeconds: TimeInterval

    /// Drains a statement through the single SQL path into a bounded result
    /// payload. Keeps reading past the cap so history records a clean success;
    /// auto-LIMIT already bounds the total.
    private func drainSample(
        _ sql: String,
        lease: AIExecutionLease,
        timeoutOverrideSeconds: TimeInterval? = nil,
        readOnly: ReadOnlyLease? = nil,
        autoRun: Bool = false,
        card: AIApprovalCardPrompter = .noCard,
        database: String? = nil
    ) async throws -> [String: Any] {
        guard lease.isValid else { throw CancellationError() }
        let effectiveTimeout: TimeInterval
        if let timeoutOverrideSeconds {
            effectiveTimeout = min(aiQueryTimeoutSeconds, max(0, timeoutOverrideSeconds))
        } else {
            effectiveTimeout = aiQueryTimeoutSeconds
        }

        let timeoutLabel = effectiveTimeout < 1 && effectiveTimeout > 0 ? String(format: "%.1f", effectiveTimeout) : "\(Int(ceil(effectiveTimeout)))"
        let gate = session?.gate
        let box = try await UnstoppableTimeoutRace.run(
            timeoutSeconds: effectiveTimeout,
            timeoutError: Self.timedOut(after: timeoutLabel, behind: readOnly == nil ? gate?.running : nil)
        ) {
            guard let session = self.session else {
                if let executeStatement = self.executeStatement {
                    guard lease.isValid else { throw CancellationError() }
                    switch await executeStatement(sql, lease, autoRun, card) {
                    case .payload(let payload):
                        guard lease.isValid else { throw CancellationError() }
                        return ResultBox(payload)
                    case .denied:
                        throw CancellationError()
                    case .failed(let message):
                        throw DirectStatementFailure(message: message)
                    }
                }
                return ResultBox(["error": "Direct query execution unavailable for this connection"])
            }
            let result = try await self.runDatabaseQuery(
                sql, session: session.requiring(database: database), lease: lease, readOnly: readOnly, timeoutSeconds: effectiveTimeout, card: card
            )
            return ResultBox(result)
        }
        return box.payload
    }

    /// Why a statement the UI-owned boundary ran did not run, in the words
    /// the model is given.
    private struct DirectStatementFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The write gate's approval for `sql`, asked of the chat's card, never
    /// of the installed prompter: its native alert would be a second
    /// confirmation the chat does not show. Throws `DriverError.cancelled`
    /// when refused, which is what a statement that ran without a card
    /// gets if the gate asks about it after all.
    private static func authorizeAfterCard(
        _ sql: String, on session: Session, card: AIApprovalCardPrompter
    ) async throws -> WriteAuthorization {
        guard let authorization = await QueryService.authorize([sql], on: session, presenter: card) else {
            throw DriverError.cancelled
        }
        return authorization
    }

    @MainActor
    private func runDatabaseQuery(
        _ sql: String, session: Session, lease: AIExecutionLease, readOnly: ReadOnlyLease?,
        timeoutSeconds: TimeInterval, card: AIApprovalCardPrompter
    ) async throws -> [String: Any] {
        var columns: [String] = []
        var rows: [[Any]] = []
        var truncated = false
        var rowsAffected: Int64?
        // The server bounds the statement as well where it can, so one this
        // race gives up on stops on the server too.
        var runner: QueryService.StatementRunner?
        if let connection = readOnly?.connection {
            let bound = Duration.seconds(timeoutSeconds)
            runner = { connection.executeReadOnly($0, timeout: bound) }
        }
        let authorization = try await Self.authorizeAfterCard(sql, on: session, card: card)
        // macOS can have asked for the owner of the Mac, which takes as long
        // as they need.
        guard lease.isValid else { throw CancellationError() }
        // Without a card nobody decided to run it now, so it does not take the
        // refusal that is meant for the person's next statement.
        let events = QueryService.execute(
            sql, on: session, authorization: authorization, followsTransaction: card != .noCard, via: runner)
        for try await event in events {
            try Task.checkCancellation()
            guard lease.isValid else { throw CancellationError() }
            switch event {
            case let .columns(metas):
                columns = metas.map(\.name)
            case let .rows(batch):
                for row in batch {
                    if rows.count < Self.sampleLimit {
                        rows.append(row.map(Self.jsonValue))
                    } else {
                        truncated = true
                    }
                }
            case let .complete(stats):
                rowsAffected = stats.rowsAffected
                // The read can stop before its end with few rows or none,
                // which is not the same as nothing else matching.
                if stats.resume != nil { truncated = true }
            }
        }
        try Task.checkCancellation()
        guard lease.isValid else { throw CancellationError() }
        // Without an alias a column has the text of its expression for a name.
        var payload: [String: Any] = ["columns": columns.map { given(statement: $0) }, "rows": rows, "truncated": truncated]
        if let rowsAffected { payload["rows_affected"] = rowsAffected }
        return payload
    }

    // MARK: - Helpers

    /// Without a SQL session, statements go to the document, vector or search
    /// store through `executeStatement`, where only a Mongo shell read can be
    /// proven read-only.
    private func isReadOnlyThroughout(_ sql: String) -> Bool {
        guard let session else { return ReadOnlyStatement.isReadOnlyMongoShell(sql) }
        return ReadOnlyStatement.isReadOnlySQL(sql, driver: session.config.driver)
    }

    private static func jsonValue(_ value: BerryValue) -> Any {
        value.displayString ?? NSNull()
    }

    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }
}
