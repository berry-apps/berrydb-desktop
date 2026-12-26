import AppKit
import BerryAI
import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import BerryGraph
import BerryKeyValueKit
import BerryLicense
import BerryStore
import SwiftUI
import UniformTypeIdentifiers

/// Main window: saved connections + object browser in the
/// sidebar; a tab strip of table grids and SQL editors in the detail pane
/// All strings go through `L(_:)` — the app follows the
/// system language.
public struct WorkspaceView: View {
    @State private var viewModel: WorkspaceViewModel
    @State private var connectionSheetTarget: ConnectionSheetTarget?
    @State private var showLicense = false
    @State private var showAIPanel = false
    @State private var showAbout = false
    @State private var showLegacyImport = false
    @State private var showQuickOpen = false
    @State private var showCommandPalette = false
    @State private var showNewCollectionSheet = false
    @State private var showImportSQLSheet = false
    @State private var showRestoreDumpSheet = false
    @State private var importSQLInitialURL: URL?
    /// The open "Schemas to Index" sheet's model, nil while it is closed.
    @State private var schemaScope: SchemaScopeModel?
    @State private var license: LicenseManager
    @State private var aiController: AIPanelController
    /// Forwarded to `AboutSheetView`'s "Check for Updates…" button — kept as
    /// a plain closure (not the app target's own `UpdaterControlling` type)
    /// so BerryUI stays decoupled from BerryApp. Defaults to `nil`, which
    /// hides the button: call sites that construct `WorkspaceView()` without
    /// an updater, and the App Store build, show no update row.
    private let checkForUpdates: (() -> Void)?
    /// What macOS restores the window with.
    @Binding private var databaseTarget: DatabaseWorkspaceTarget?
    private let crashReports: CrashReports
    enum SidebarTab: String, CaseIterable, Identifiable {
        case connections
        case objects
        var id: String { rawValue }

        var title: String {
            switch self {
            case .connections: return L("Connections")
            case .objects: return L("Objects")
            }
        }

        var systemImage: String {
            switch self {
            case .connections: return "rectangle.stack"
            case .objects: return "cylinder.split.1x2"
            }
        }
    }

    private enum ObjectTypeFilter: String, CaseIterable, Identifiable {
        case all
        case table
        case view
        case function
        case trigger

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return L("All")
            case .table: return L("Tables")
            case .view: return L("Views")
            case .function: return L("Funcs")
            case .trigger: return L("Triggers")
            }
        }

        var systemImage: String {
            switch self {
            case .all: return "square.grid.2x2"
            case .table: return "tablecells"
            case .view: return "rectangle.on.rectangle"
            case .function: return "function"
            case .trigger: return "bolt"
            }
        }
    }

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var sidebarTab: SidebarTab = .connections
    @State private var objectTypeFilter: ObjectTypeFilter = .all
 /// Sidebar filter over table/view names.
    @State private var objectSearch = ""
 /// Collapsed schema-tree groups — expanded by default.
    @State private var collapsedKinds: Set<SchemaObjectKind> = []
    @State private var collapsedGroupKeys: Set<String> = []
    /// The pane a tab is currently being dragged over, for its drop highlight.
    @State private var dropTargetGroup: String?
    /// ⌘S save-query prompt.
    @State private var showSaveSQL = false
    @State private var saveSQLName = ""
    /// Label mode for the icon action buttons: show titles next to
    /// the icons in the header and exec clusters.
    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = false
    /// Opens detached-tab windows.
    @Environment(\.openWindow) private var openWindow

    /// The smallest content of a workspace window. Every tab has to fit it.
    public static let minimumSize = CGSize(width: 900, height: 560)
    /// The `id` of the window's scene, for `openWindow(id:value:)`.
    public static let windowID = "workspace"

    public init(databaseTarget: Binding<DatabaseWorkspaceTarget?> = .constant(nil), checkForUpdates: (() -> Void)? = nil) {
        // License and AI panel share ONE LicenseManager so activation updates
        // both the toolbar badge and the AI entitlement/token together.
        let license = LicenseManager.makeDefault()
        self.init(
            viewModel: WorkspaceViewModel(), license: license,
            aiController: AIPanelController(license: license, backendURL: LicenseManager.backendURL()),
            databaseTarget: databaseTarget, checkForUpdates: checkForUpdates
        )
    }

    /// Without the store and the account of whoever runs the app, for tests.
    init(
        viewModel: WorkspaceViewModel, license: LicenseManager, aiController: AIPanelController,
        databaseTarget: Binding<DatabaseWorkspaceTarget?> = .constant(nil), checkForUpdates: (() -> Void)? = nil,
        sidebarTab: SidebarTab = .connections, showsAIPanel: Bool = false, columnVisibility: NavigationSplitViewVisibility = .all,
        crashReports: CrashReports = .shared
    ) {
        _sidebarTab = State(initialValue: sidebarTab)
        _showAIPanel = State(initialValue: showsAIPanel)
        _columnVisibility = State(initialValue: columnVisibility)
        _viewModel = State(initialValue: viewModel)
        _license = State(initialValue: license)
        _aiController = State(initialValue: aiController)
        self.checkForUpdates = checkForUpdates
        _databaseTarget = databaseTarget
        self.crashReports = crashReports
    }

    // The body is split into parts because Swift 6.2 gives up on type-checking
    // it as one expression in a release build.
    public var body: some View {
        windowWithAlerts
        .task {
            // propose_sql inserts/edits the active query tab, or reuses an
 // open query tab if none is active. create_debug_tab
 // has its own, separate closure below that never reuses.
            // `title` names a tab this has to CREATE. An existing tab keeps its
            // own name — `renameOnReuse` is false for propose_sql, because
            // renaming a tab the user is working in would be wrong, and true for
            // the callers that pass a title the model chose explicitly.
            let applyQueryToTab = { (sql: String, title: String?, renameOnReuse: Bool) in
                let reuseTitle = renameOnReuse ? title : nil
                switch viewModel.activeTab {
                case .editor(let document):
                    document.text = sql
                    if let reuseTitle, !reuseTitle.isEmpty { document.title = reuseTitle }
                case .mongoShell(let state):
                    state.text = sql
                    if let reuseTitle, !reuseTitle.isEmpty { state.title = reuseTitle }
                case .qdrantQuery(let state):
                    state.rawJSON = sql
                    if let reuseTitle, !reuseTitle.isEmpty { state.title = reuseTitle }
                case .elasticsearchQuery(let state):
                    state.rawJSON = sql
                    if let reuseTitle, !reuseTitle.isEmpty { state.title = reuseTitle }
                default:
                    // If a query tab is already open in the workspace, reuse and focus it:
                    if let existing = viewModel.tabs.compactMap({ tab -> (id: String, apply: (String, String?) -> Void)? in
                        switch tab {
                        case .editor(let doc):
                            return (tab.id, { newText, newTitle in
                                doc.text = newText
                                if let t = newTitle, !t.isEmpty { doc.title = t }
                            })
                        case .mongoShell(let state):
                            return (tab.id, { newText, newTitle in
                                state.text = newText
                                if let t = newTitle, !t.isEmpty { state.title = t }
                            })
                        case .qdrantQuery(let state):
                            return (tab.id, { newText, newTitle in
                                state.rawJSON = newText
                                if let t = newTitle, !t.isEmpty { state.title = t }
                            })
                        case .elasticsearchQuery(let state):
                            return (tab.id, { newText, newTitle in
                                state.rawJSON = newText
                                if let t = newTitle, !t.isEmpty { state.title = t }
                            })
                        default:
                            return nil
                        }
                    }).first {
                        viewModel.activeTabID = existing.id
                        existing.apply(sql, reuseTitle)
                    } else {
                        // Otherwise open a single new query tab, matching this
                        // connection's native query shape. A SQL editor tab
                        // can't run Qdrant or Elasticsearch queries.
                        switch viewModel.dataSourceSession?.kind {
                        case .document: viewModel.newMongoShellTab(text: sql)
                        case .vector: viewModel.newQdrantQueryTab(rawJSON: sql, title: title)
                        case .search: viewModel.newElasticsearchQueryTab(rawJSON: sql, title: title)
                        case nil: viewModel.newEditorTab(text: sql, title: title)
                        }
                    }
                }
            }

            // The title only takes effect where `applyQueryToTab` has to CREATE a
            // tab — an already-open tab keeps its own name, since renaming a tab
            // the user is working in would be wrong. Without it, every tab
 // propose_sql opened landed as "Untitled".
            aiController.onPropose = { sql, title in
                applyQueryToTab(sql, title, false)
            }
            aiController.createDebugTab = { sql, title in
 // always a fresh
                // tab — never reuses/overwrites an existing one, unlike
                // propose_sql/applyQueryToTab above. A debug tab has no
                // stable identity to match against (not a saved query, not a
                // table/tool), so any reuse heuristic risks clobbering
                // unsaved user edits in an already-open tab.
                switch viewModel.dataSourceSession?.kind {
                case .document: viewModel.newMongoShellTab(text: sql, title: title)
                case .vector: viewModel.newQdrantQueryTab(rawJSON: sql, title: title)
                case .search: viewModel.newElasticsearchQueryTab(rawJSON: sql, title: title)
                case nil: viewModel.newEditorTab(text: sql, title: title)
                }
            }
            aiController.useFix = { viewModel.use($0) }
            aiController.openScreenItem = { viewModel.go(to: $0, from: $1) }
            viewModel.assistant = aiController
            viewModel.showAssistant = { showAIPanel = true }
            viewModel.showDetachedTabs(with: openWindow)
            aiController.onRefreshSchema = { viewModel.refreshSchema(harvestReason: .ownDDL) }
            aiController.readActiveTab = { viewModel.activeTabSnapshot() }
            aiController.readTab = { viewModel.read($0, $1) }
            aiController.readOpenTabs = { viewModel.openTabsSnapshot() }
            aiController.activeTabStatements = { which in try viewModel.activeEditorStatements(for: which) }
            aiController.readOnlyRoute = { session in await viewModel.readOnlyRoute(for: session) }
            aiController.planRouter = viewModel.planRouter
            aiController.resolveArtifactID = { tabID in viewModel.artifactID(forTab: tabID) }
            aiController.linkArtifact = { tabID, artifactID in viewModel.setArtifactID(artifactID, forTab: tabID) }
            aiController.openArtifact = { artifactID in viewModel.openArtifact(id: artifactID) }
            aiController.openObject = { objectID in viewModel.selectObject(id: objectID) }
            aiController.openTextInTab = { text in viewModel.newEditorTab(text: text) }
            aiController.openMermaidInTab = { source in viewModel.openMermaidDiagram(source: source) }
            aiController.openMermaidTab = { source, title in viewModel.openMermaidDiagram(source: source, title: title) }
            aiController.mentionCandidates = { query in viewModel.matchingArtifactMentions(query: query) }
            aiController.uiGraphSnapshot = { viewModel.uiGraphSnapshot() }
            aiController.databaseNote = { viewModel.assistantNote }
 // AI Command Palette NL routing
 // — same registry the ⌘K palette/menu bar use.
            aiController.uiActionEntries = {
                CommandPaletteEntries.build(from: menuActions).map {
                    UIActionEntry(action: $0.action, title: $0.title, isEnabled: $0.isEnabled, perform: $0.perform)
                }
            }
            aiController.previewNewColumn = { table, column in
                await viewModel.previewNewColumn(table: table, column: column)
            }
            aiController.simulateImpact = { await viewModel.simulateImpact($0) }
            viewModel.schemaEmbeddingAllowed = { aiController.allowsSchemaEmbedding(profileID: $0) }
            viewModel.makeSchemaEmbeddingTransport = { aiController.makeSchemaEmbeddingTransport() }
            aiController.onSchemaEmbeddingConsentChange = { viewModel.schemaEmbeddingConsentChanged(profileID: $0) }
            aiController.maybeGenerateDailyReview = { await viewModel.maybeGenerateDailyReview() }
            aiController.latestDailyReview = { viewModel.latestDailyReview() }
            aiController.slowestQueries = { viewModel.slowestQueries(limit: $0) }
 // Persist per-connection AI settings (+ consent).
            aiController.loadSettings = { profileID in
                viewModel.loadAISetting(profileID: profileID).map {
                    let decode = { (json: String) -> Set<String> in
                        Set((try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? [])
                    }
                    return AIPanelController.AIConnectionSettings(
                        enabled: $0.aiEnabled,
                        allowSampleRows: $0.allowSampleRows,
                        autoApproveSelects: $0.autoApproveSelects,
                        consentGiven: $0.consentGiven,
                        enabledMCPServers: decode($0.enabledMcpServers),
                        trustedMCPServers: decode($0.trustedMcpServers)
                    )
                }
            }
            aiController.saveSettings = { profileID, settings in
                let encode = { (ids: Set<String>) -> String in
                    (try? JSONEncoder().encode(Array(ids).sorted())).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                }
                viewModel.saveAISetting(AIConnectionSetting(
                    profileID: profileID,
                    aiEnabled: settings.enabled,
                    allowSampleRows: settings.allowSampleRows,
                    autoApproveSelects: settings.autoApproveSelects,
                    consentGiven: settings.consentGiven,
                    enabledMcpServers: encode(settings.enabledMCPServers),
                    trustedMcpServers: encode(settings.trustedMCPServers)
                ))
            }
            // Local graph_query tool over the persisted DSG — only when
            // the license unlocks Intelligence.
            aiController.makeGraphExecutor = { profileID in
                license.hasFeature(LicenseFeature.intelligence)
                    ? viewModel.graphExecutor(profileID: profileID) : nil
            }
            syncIntelligenceEntitlement()
            // Pull a subscription the backend already granted this device (e.g. a
            // Paddle payment whose post-checkout poll had timed out) so AI unlocks
            // on launch without reopening the license sheet.
            await license.syncFromBackend()
            // Unconditional (not gated by refreshWindow like refreshIfNeeded):
            // renews the blob early so a lapsed network keeps AI alive,
            // and — the reason this must not wait for near-expiry — catches a
            // revoked key/device promptly instead of only near the blob's own
            // (possibly months-away) natural expiry. A no-op
            // (silent, license stays as cached) for an unlicensed user (no
            // token yet) or while offline.
            await license.refreshNow()
        }
        .modifier(PreferenceEffects(onDeviceModelChanged: { aiController.onDeviceModelChanged() }))
        .onChange(of: viewModel.session?.id, initial: true) {
            bindAI()
        }
        .onChange(of: viewModel.dataSourceSession?.id, initial: true) {
            bindAI()
        }
        .onChange(of: viewModel.collections.map(\.name)) {
            bindAI()
        }
        .onChange(of: viewModel.objects.map(\.name)) {
            bindAI()
        }
        .onChange(of: license.status) {
            // Rebuild after activation so the AI session picks up the new token,
            // but never disrupt a conversation that is already running.
            if !aiController.isBuilt { bindAI() }
            syncIntelligenceEntitlement()
        }
        .task {
            if !WorkspaceViewModel.pendingOpenURLs.isEmpty {
                let pending = WorkspaceViewModel.pendingOpenURLs
                WorkspaceViewModel.pendingOpenURLs.removeAll()
                for url in pending {
                    do {
                        _ = try await viewModel.openSQLFile(at: url)
                    } catch {
                        viewModel.fileOpenError = error.localizedDescription
                    }
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            var handled = false
            for url in urls where url.pathExtension.lowercased() == "sql" {
                Task {
                    do {
                        _ = try await viewModel.openSQLFile(at: url)
                    } catch {
                        viewModel.fileOpenError = error.localizedDescription
                    }
                }
                handled = true
            }
            return handled
        }
        .onReceive(NotificationCenter.default.publisher(for: .berryDBOpenSQLFile)) { note in
            if let url = note.object as? URL {
                WorkspaceViewModel.pendingOpenURLs.removeAll(where: { $0 == url })
                Task {
                    do {
                        _ = try await viewModel.openSQLFile(at: url)
                    } catch {
                        viewModel.fileOpenError = error.localizedDescription
                    }
                }
            }
        }
    }

    private var columns: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .fitsColumnHeight()
                .navigationSplitViewColumnWidth(min: 200, ideal: 250)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            connectionSheetTarget = .new
                        } label: {
                            Image(systemName: "plus")
                        }
                        .help(L("New Connection…"))
                        .accessibilityLabel(L("New Connection…"))
                    }
                }
        } detail: {
            detailWithAssistant
        }
    }

    private var detailWithAssistant: some View {
        HStack(spacing: 0) {
            if columnVisibility == .detailOnly {
                collapsedSidebarRail
                Divider()
            }
            // `HSplitView` (not a hand-rolled DragGesture, as an earlier
            // cut of this had) so the AI panel divider is a real
            // NSSplitView drag, same as the left sidebar's
            // `NavigationSplitView` column — the resize happens at the
            // AppKit/layer level, so it doesn't re-run SwiftUI's body
            // for the chat panel on every reported drag delta the way a
            // `@State`-driven `.frame(width:)` does, which is what made
            // that first attempt visibly lag once the chat history had
            // any real content.
            if showAIPanel {
                HSplitView {
                    detail
                        .background(BerryTheme.canvas)
                        .frame(minWidth: 320)
                        .fitsColumnHeight()
                    AIPanelView(
                        controller: aiController,
                        onUpgrade: {
                            showAIPanel = false
                            showLicense = true
                        },
                        onClose: {
                            showAIPanel = false
                        }
                    )
                    .frame(minWidth: AIPanelView.minimumWidth, idealWidth: 340, maxWidth: 720)
                    .fitsColumnHeight()
                }
            } else {
                detail
                    .background(BerryTheme.canvas)
            }
        }
        .crashNotice(crashReports, in: { viewModel.window })
        .fitsColumnHeight()
        // Without it the sidebar can be dragged over the tabs. Two panes,
        // or one and the assistant, need this much.
        .navigationSplitViewColumnWidth(min: 640, ideal: 990)
    }

    private var window: some View {
        columns
        .tint(BerryTheme.accent) // macOS blue accent everywhere
        .focusEffectDisabled() // no focus outline on buttons
        // Also drives AppKit's native tab-strip label (View > Show Tab Bar) —
        // NSWindow.title is the only source that UI reads. An empty title
        // here previously left native tabs blank.
        .navigationTitle(viewModel.windowTitle)
        .environment(viewModel)
        .navigationSubtitle(viewModel.protectionSubtitle)
        .environment(\.connectionEnvironment, viewModel.openProtection?.label)
        .environment(\.isReadOnlyConnection, viewModel.isReadOnlySession)
        // Each window owns its workspace; when the window closes, its AI turn,
        // schema passes, drains and catalog connections stop with it.
        .background(WindowCloseObserver(
            mayClose: { window, close in
                viewModel.confirmingUnsavedWork(before: .closingWindow, window: window, then: close)
            },
            showsAssistant: { showAIPanel = true },
            onClose: {
                aiController.workspaceClosed()
                viewModel.closeWorkspace()
            },
            onOpen: { viewModel.window = $0 }
        ).modifier(DatabaseWindow(target: $databaseTarget, viewModel: viewModel, onConnect: showObjectsIfConnected)))
        .toolbar { toolbarContent }
        .focusedSceneValue(\.workspaceMenu, menuActions)
        .modifier(LegacyDataImportPresenter(isPresented: $showLegacyImport, viewModel: viewModel))
        // History, Saved Queries, New Table, Import, Processes, Insights and
        // Graph Explorer are tabs, not sheets: see toolTabView.
        #if APP_STORE
        // A separate modifier keeps the body's modifier chain short enough
        // for the Swift 6.1 type checker, which timed out on it inline.
        .modifier(AppStorePurchaseSync(license: license))
        #endif
    }

    private var windowWithSheets: some View {
        window
        .sheet(isPresented: $showLicense) {
            LicenseView(license: license, initialBalance: aiController.balance)
        }
        .sheet(isPresented: $showAbout) {
            AboutSheetView(checkForUpdates: checkForUpdates)
        }
        .sheet(isPresented: $showQuickOpen) {
            QuickOpenView(
                objects: viewModel.objects,
                collections: viewModel.collections,
                onSelect: { item in
                    switch item {
                    case .object(let object): open(object)
                    case .collection(let ref): viewModel.openCollection(ref)
                    }
                    showQuickOpen = false
                },
                onCancel: { showQuickOpen = false }
            )
            .frame(width: 420)
        }
        .sheet(isPresented: $showCommandPalette) {
            CommandPaletteView(
                entries: CommandPaletteEntries.build(from: menuActions),
                onCancel: { showCommandPalette = false },
                onAskAI: { query in await aiController.routeCommandPaletteQuery(query) },
                onOpenAIPanel: { showAIPanel = true }
            )
        }
        .sheet(isPresented: $showNewCollectionSheet) {
            NewCollectionSheet(
                kind: viewModel.dataSourceSession?.kind ?? .document,
                existingNames: Set(viewModel.collections.map(\.name)),
                onCreate: { ref, options in await viewModel.createCollection(ref, options: options) }
            )
        }
        .sheet(isPresented: $showImportSQLSheet) {
            if let session = viewModel.session {
                ImportSQLSheet(
                    session: session,
                    running: viewModel.runningWork,
                    transaction: viewModel.transaction,
                    initialFileURL: importSQLInitialURL,
                    onDismiss: {
                        showImportSQLSheet = false
                        importSQLInitialURL = nil
                    },
                    onSuccess: {
                        viewModel.refreshSchema(harvestReason: .ownDDL)
                    }
                )
            }
        }
        .sheet(isPresented: $showRestoreDumpSheet) {
            RestoreDumpSheet(
                session: viewModel.session,
                dataSourceSession: viewModel.dataSourceSession,
                running: viewModel.runningWork,
                onDismiss: { showRestoreDumpSheet = false },
                onSuccess: {
                    viewModel.refreshSchema(harvestReason: .ownDDL)
                }
            )
        }
        .sheet(item: $schemaScope) { model in
            SchemaScopeView(
                model: model,
                connectionName: viewModel.profiles.first { $0.id == model.id }?.name ?? "",
                onClose: { schemaScope = nil }
            )
        }
        .onChange(of: viewModel.protectionToEdit) { _, profile in
            guard let profile else { return }
            viewModel.protectionToEdit = nil
            connectionSheetTarget = .protection(profile)
        }
        .sheet(item: $connectionSheetTarget) { target in
            // Bound to an item so that editing a profile builds a fresh sheet
            // with its fields. The sheet for a new one kept its empty state.
            ConnectionSheet(
                profile: target.profile,
                // One `DriverID` covers the three driver families, so their
                // lists can be joined.
                availableDrivers: (DriverRegistry.registered + DataSourceRegistry.registered + KeyValueRegistry.registered)
                    .sorted { $0.rawValue < $1.rawValue },
                onTest: { config, typed in await viewModel.testConnection(config, typed: typed) },
                onSave: { profile, secrets in await viewModel.saveEdited(profile: profile, secrets: secrets) },
                tab: target.tab
            )
        }
        .modifier(SSHConnectionAlerts(viewModel: viewModel))
    }

    private var windowWithAlerts: some View {
        windowWithSheets
        .alert(L("Save SQL"), isPresented: $showSaveSQL) {
            TextField(L("Name"), text: $saveSQLName)
            Button(L("Save")) {
                let name = saveSQLName.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, let sql = activeQuery?.sql else { return }
                viewModel.saveSavedQuery(name: name, sql: sql, folder: nil, global: false)
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("Name this query to save it"))
        }
        .alert(
            L("Couldn't complete the action"),
            isPresented: Binding(
                get: { viewModel.quickActionError != nil },
                set: { if !$0 { viewModel.quickActionError = nil } }
            )
        ) {
            Button(L("OK"), role: .cancel) {}
        } message: {
            Text(viewModel.quickActionError ?? "")
        }
        .alert(
            L("Large SQL File"),
            isPresented: Binding(
                get: { viewModel.pendingLargeFile != nil },
                set: { if !$0 { viewModel.pendingLargeFile = nil } }
            )
        ) {
            if let warning = viewModel.pendingLargeFile {
                Button(L("Open in Editor")) {
                    let url = warning.url
                    viewModel.pendingLargeFile = nil
                    Task {
                        do {
                            _ = try await viewModel.openSQLFile(at: url, bypassLargeCheck: true)
                        } catch {
                            viewModel.fileOpenError = error.localizedDescription
                        }
                    }
                }
                if viewModel.session != nil {
                    Button(L("Import Directly")) {
                        let url = warning.url
                        viewModel.pendingLargeFile = nil
                        importSQLInitialURL = url
                        showImportSQLSheet = true
                    }
                }
                Button(L("Cancel"), role: .cancel) {
                    viewModel.pendingLargeFile = nil
                }
            }
        } message: {
            if let warning = viewModel.pendingLargeFile {
                Text(String(format: L("This file is %.1f MB. Opening large SQL files in the interactive editor may cause sluggishness. Would you like to open it anyway?"), warning.sizeInMB))
            }
        }
        .alert(
            L("Unable to Open SQL File"),
            isPresented: Binding(
                get: { viewModel.fileOpenError != nil },
                set: { if !$0 { viewModel.fileOpenError = nil } }
            )
        ) {
            Button(L("OK"), role: .cancel) { viewModel.fileOpenError = nil }
        } message: {
            Text(viewModel.fileOpenError ?? "")
        }
    }

    /// The toolbar license badges below read raw `license.status`
    /// otherwise, which shows "Unlicensed" even when Apple Intelligence
    /// bypass access is what's actually making the AI panel usable —
    /// mirrors `LicenseView`'s own `isAppleIntelligenceActive`.
    private var isAppleIntelligenceLicenseActive: Bool {
        aiController.appleIntelligenceGranted
    }

    /// SQL/script text + tab title for the active tab, when it's a kind that
    /// can be saved as a query (`.editor` or `.mongoShell`) — nil otherwise.
    /// Shared by "Save SQL" (⌘S) and the naming alert below (Mongo shell
    /// tabs save the same way SQL editor tabs do).
    private var activeQuery: (sql: String, title: String)? {
        switch viewModel.activeTab {
        case .editor(let document): return (document.text, document.title)
        case .mongoShell(let state): return (state.text, state.title)
        default: return nil
        }
    }

 /// ⌘S: a tab linked to a saved query writes back to that same
    /// record, like saving a file; an unlinked tab prompts for a name once and
    /// links from then on.
    private func beginSaveSQL() {
        if case .editor(let doc) = viewModel.activeTab, doc.fileURL != nil {
            do {
                try doc.saveToFile()
                return
            } catch {
                viewModel.fileOpenError = error.localizedDescription
                return
            }
        }
        guard let query = activeQuery,
              !query.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if viewModel.updateLinkedSavedQuery() { return }
        saveSQLName = query.title == L("Untitled") ? "" : query.title
        showSaveSQL = true
    }

    /// Opens the panel in the folder the file used to be in, so a file that
    /// was only renamed is one click away.
    private func chooseFileAgain(near lastPath: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: lastPath).deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await viewModel.applyChosenFile(url) }
    }

    /// The folder of the person's OpenSSH configuration, then connects again.
    private func chooseSSHFolder() {
        if let problem = SSHConfigAccess.choose() {
            viewModel.fileOpenError = problem
        } else if SSHConfigAccess.isAllowed() {
            Task { await viewModel.applyChosenFile(SSHConfigAccess.folder) }
        }
    }

    private func bindAI() {
        aiController.bind(
            session: viewModel.session,
            dataSourceSession: viewModel.dataSourceSession,
            collections: viewModel.collections,
            catalog: viewModel.catalog,
            objects: viewModel.objects,
            profileID: viewModel.activeProfileID,
            database: viewModel.databaseWorkspaceTarget?.database
        )
    }

    /// Keeps the DSG harvest/analyze gate in sync with the license tier.
    private func syncIntelligenceEntitlement() {
        viewModel.intelligenceEntitled = license.hasFeature(LicenseFeature.intelligence)
    }

    // MARK: - Toolbar

    // The title bar keeps only the three app-level actions (they never overflow);
    // every workspace action lives in `actionHeaderBar` inside the content so
 // macOS can't collapse them into a ">>" overflow menu. The
    // same actions also live in the menu bar, which carries the shortcuts.
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button {
                viewModel.newQueryTab()
            } label: {
                Image(systemName: "plus.square.on.square")
            }
            .disabled(viewModel.session == nil && viewModel.dataSourceSession == nil)
            .iconName(L("New SQL/Query Tab"))

            Button {
                viewModel.openTool(.history)
            } label: {
                Image(systemName: "clock.arrow.circlepath")
            }
            .disabled(viewModel.session == nil && viewModel.dataSourceSession == nil)
            .iconName(L("History"))

            Button {
                viewModel.openTool(.savedQueries)
            } label: {
                Image(systemName: "bookmark")
            }
            .disabled(viewModel.session == nil && viewModel.dataSourceSession == nil)
            .iconName(L("Saved Queries"))

            if viewModel.session != nil {
                Button {
                    viewModel.openTool(.newTable)
                } label: {
                    Image(systemName: "tablecells.badge.ellipsis")
                }
                .iconName(L("New Table…"))
                .startsWrite()
            }

            if viewModel.dataSourceSession != nil {
                Button {
                    showNewCollectionSheet = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .iconName(L("New Collection…"))
                .startsWrite()
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                showAIPanel.toggle()
            } label: {
                HStack(spacing: 4) {
                    // A one-shot effect on toggle. The indefinite
                    // `.pulse, isActive:` it replaces kept rendering frames
                    // for as long as the panel stayed open: 17 to 29% of a
                    // core in an otherwise idle app on macOS 27.2.
                    Image(systemName: "sparkles")
                        .symbolEffect(.bounce, value: showAIPanel)
                    Text(L("AI"))
                }
                .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(showAIPanel ? BerryTheme.accent : Color(nsColor: .controlColor))
            .disabled(viewModel.session == nil && viewModel.dataSourceSession == nil)
            .iconName(showAIPanel ? L("Close AI Assistant") : L("AI Assistant"))
            .accessibilityAddTraits(showAIPanel ? .isSelected : [])

            // Insights / Graph Explorer / Time Machine / Backup: previously
            // menu-bar-only entry points, added here in the AI icon cluster
            // per request. Application-menu commands (WorkspaceCommands.swift)
            // are untouched; these route through the same
            // `viewModel.openTool(_:)` calls as the menu and `actionHeaderBar`.
            if license.hasFeature(LicenseFeature.intelligence) {
                Button {
                    viewModel.openTool(.insights)
                } label: {
                    Image(systemName: "lightbulb")
                }
                .disabled(viewModel.session == nil)
                .iconName(L("Insights"))

                Button {
                    viewModel.openTool(.graphExplorer)
                } label: {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                }
                .disabled(viewModel.session == nil)
                .iconName(L("Graph Explorer"))

                Button {
                    viewModel.openTool(.timeline)
                } label: {
                    Image(systemName: "clock.arrow.2.circlepath")
                }
                .disabled(viewModel.session == nil)
                .iconName(L("Time Machine"))
            }
            baselineBadge

            Button {
                viewModel.openTool(.backup)
            } label: {
                Image(systemName: "externaldrive")
            }
            .disabled(viewModel.session == nil && viewModel.dataSourceSession == nil)
            .iconName(L("Backup"))

            Button {
                showLicense = true
            } label: {
                Label(
                    isAppleIntelligenceLicenseActive ? L("Active") : license.status.shortLabel,
                    systemImage: isAppleIntelligenceLicenseActive ? "apple.intelligence" : license.status.systemImage
                )
                .font(.system(size: 11, weight: .medium))
                .labelStyle(.titleAndIcon)
            }
        }

    }


    /// Everything the menu bar can trigger (WorkspaceCommands reads this via
    /// `.focusedSceneValue`). Rebuilt each render so the gating flags stay live.
    var menuActions: WorkspaceMenuActions {
        // Typed on their own: together with the list below they are more than
        // the compiler works out in one expression.
        let newItemQuery: (() -> Void)? = viewModel.hasItemAPI ? { viewModel.newDynamoDBQueryTab() } : nil
        let showStatements: (() -> Void)? = viewModel.statementListSupported ? { viewModel.openTool(.statements) } : nil
        let openDatabaseList: (() -> Void)? = viewModel.hasDatabaseList ? { showDatabaseList() } : nil
        let askAboutScreen: (() -> Void)? = viewModel.hasAskableTab ? { viewModel.askAboutScreen() } : nil
        let importLegacyData: (() -> Void)? = LegacyDataImportPresenter.folder == nil ? nil : { showLegacyImport = true }
        let subject: DiagramSubject? = viewModel.diagramTarget.map(DiagramSubject.table) ?? viewModel.diagramSchema
        let openDiagram: (() -> Void)? = subject.map { subject in { viewModel.openDiagram(subject) } }
        return WorkspaceMenuActions(
            hasSession: viewModel.session != nil,
            // Any SQL or data-source session: `newQueryTab()` opens the
            // matching query surface, so document, vector and search
            // connections reach it from the menu/⌘T, not just by
            // double-clicking a collection in the sidebar.
            canOpenQueryTab: viewModel.session != nil || viewModel.dataSourceSession != nil,
            // History recording and the saved-queries panel are meaningful for
            // SQL, Mongo, AND Qdrant sessions alike.
            hasAnySession: viewModel.session != nil || viewModel.dataSourceSession != nil,
            hasIntelligence: license.hasFeature(LicenseFeature.intelligence),
            canImport: viewModel.canImportCSV && !viewModel.isReadOnlySession,
            canWrite: !viewModel.isReadOnlySession,
            processListSupported: viewModel.processListSupported,
            userManagementSupported: viewModel.userManagementSupported,
            focusedTabIsEditor: viewModel.focusedTabIsEditor,
            // Run also works on `.mongoShell` tabs; Format/Toggle
            // Comment stay editor-only above — Mongo shell has no formatter or
            // comment-toggler.
            focusedTabIsQueryable: {
                switch viewModel.activeTab {
                case .editor, .mongoShell, .dynamoDBQuery: return true
                default: return false
                }
            }(),
            saveCommand: SaveCommand(activeTab: viewModel.activeTab, hasSession: viewModel.session != nil),
            newConnection: { connectionSheetTarget = .new },
            openSampleDatabase: { openSampleDatabase() },
            openFile: { openFilePanel() },
            newSQLTab: { viewModel.newQueryTab() },
            newItemQuery: newItemQuery,
            runCurrent: { viewModel.runFocusedEditor() },
            runAll: {
                // Selection or all, for SQL; Mongo shell/Qdrant have no
                // selection concept, so Run always runs every statement.
                switch viewModel.activeTab {
                case .mongoShell(let state):
                    if let dataSourceSession = viewModel.dataSourceSession {
                        state.run(session: dataSourceSession, applyWrites: { changes in
                            await viewModel.applyDataSourceWrites(changes)
                        })
                    }
                case .qdrantQuery(let state):
                    if let dataSourceSession = viewModel.dataSourceSession {
                        state.run(session: dataSourceSession, applyWrites: { changes in
                            await viewModel.applyDataSourceWrites(changes)
                        })
                    }
                case .elasticsearchQuery(let state):
                    if let dataSourceSession = viewModel.dataSourceSession {
                        state.run(session: dataSourceSession, applyWrites: { changes in
                            await viewModel.applyDataSourceWrites(changes)
                        })
                    }
                case .dynamoDBQuery(let state):
                    if let session = viewModel.session { state.run(on: session) }
                default:
                    viewModel.runFocusedEditor()
                }
            },
            format: { viewModel.formatFocusedEditor() },
            toggleComment: { viewModel.toggleCommentFocusedEditor() },
            goToLine: { viewModel.goToLineInFocusedEditor() },
            save: {
                switch viewModel.activeTab {
                case .table(let state):
                    guard let session = viewModel.session else { return }
                    state.staging.endCellEditing(in: NSApp.keyWindow) { state.openReview(session: session) }
                case .object(let state): state.saveDefinition()
                case .chart(let state): state.model.savePicture()
                default: beginSaveSQL()
                }
            },
            splitEditor: { viewModel.splitFocusedGroup() },
            showHistory: { viewModel.openTool(.history) },
            showSavedQueries: { viewModel.openTool(.savedQueries) },
            showInsights: { viewModel.openTool(.insights) },
            showGraphExplorer: { viewModel.openTool(.graphExplorer) },
            showTimeline: { viewModel.openTool(.timeline) },
            compareSchemas: { viewModel.openTool(.compareSchemas) },
            schemaBaseline: { viewModel.openTool(.schemaBaseline) },
            unlockIntelligence: { showLicense = true },
            newTable: { viewModel.openTool(.newTable) },
            importCSV: { viewModel.openTool(.importCSV) },
            importSQL: { showImportSQLSheet = true },
            showProcesses: { viewModel.openTool(.processes) },
            showStatements: showStatements,
            showUsers: { viewModel.openTool(.users) },
            refreshSchema: { viewModel.refreshSchema() },
            showAbout: { showAbout = true },
            disconnect: disconnect,
            toggleAI: { showAIPanel.toggle() },
            backup: { viewModel.openTool(.backup) },
            restoreDump: { showRestoreDumpSheet = true },
            goToTable: { showQuickOpen = true },
            openDatabaseList: openDatabaseList,
            openDiagram: openDiagram,
            showDDL: viewModel.showDDL,
            quickInfo: viewModel.quickInfo,
            visualizeResult: viewModel.visualizeResult,
            showTablesAsDiagram: viewModel.showTablesAsDiagram,
            askAboutScreen: askAboutScreen,
            printDiagram: viewModel.printDiagram,
            commandPalette: { showCommandPalette = true },
            importLegacyData: importLegacyData
        )
    }

    // MARK: - Sidebar

    private var sidebarTabHeader: some View {
        HStack(spacing: 4) {
            ForEach(SidebarTab.allCases) { tab in
                Button {
                    sidebarTab = tab
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: tab.systemImage).accessibilityHidden(true)
                            .font(.system(size: 10, weight: .medium))
                        Text(tab.title)
                            .font(.system(size: 10.5, weight: sidebarTab == tab ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 2)
                    .background(sidebarTab == tab ? Color.accentColor.opacity(0.15) : Color(nsColor: .controlBackgroundColor).opacity(0.5))
                    .foregroundStyle(sidebarTab == tab ? Color.accentColor : Color.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(sidebarTab == tab ? Color.accentColor.opacity(0.3) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(sidebarTab == tab ? .isSelected : [])
            }

            if viewModel.session != nil || viewModel.dataSourceSession != nil {
                Button {
                    viewModel.refreshSchema()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .frame(width: 22, height: 22)
                        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                        .foregroundStyle(.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help(L("Refresh schema"))
                .accessibilityLabel(L("Refresh schema"))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    private var collapsedSidebarRail: some View {
        VStack(spacing: 10) {
            ForEach(SidebarTab.allCases) { tab in
                Button {
                    sidebarTab = tab
                    withAnimation(.easeInOut(duration: 0.2)) {
                        columnVisibility = .all
                    }
                } label: {
                    Image(systemName: tab.systemImage)
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 28, height: 28)
                        .background(sidebarTab == tab ? Color.accentColor.opacity(0.15) : Color.clear)
                        .foregroundStyle(sidebarTab == tab ? Color.accentColor : Color.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(sidebarTab == tab ? Color.accentColor.opacity(0.3) : Color.clear, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .iconName(tab.title)
                .accessibilityAddTraits(sidebarTab == tab ? .isSelected : [])
            }
            Spacer()
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .frame(width: 36)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            sidebarTabHeader

            Divider()

            if sidebarTab == .connections {
                connectionList
            } else {
                objectList
            }
        }
        .font(BerryTheme.Typeface.sidebarRow)
        .overlay(alignment: .bottom) {
            if let failure = viewModel.storeOpenFailure {
                StoreOpenFailureNotice(message: failure)
            } else if let storeError = viewModel.storeError {
                Text(storeError)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(6)
            }
        }
    }

    private var connectionList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                if viewModel.profiles.isEmpty {
                    sectionHeader(L("Connections"), paddingTop: 6, onAdd: { connectionSheetTarget = .new })
                    Text(L("No connections yet — press ＋"))
                        .foregroundStyle(.secondary)
                        .font(.callout)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    Button(L("Open Sample Database")) { openSampleDatabase() }
                        .disabled(viewModel.isConnecting)
                        .padding(.horizontal, 12)
                } else {
                    let firstGroupName = viewModel.connectionGroups.first?.name
                    ForEach(viewModel.connectionGroups, id: \.name) { group in
                        let key = group.name ?? "__default__"
                        let isFirst = group.name == firstGroupName
                        let isExpanded = !collapsedGroupKeys.contains(key)
                        sectionHeader(
                            group.name ?? L("Connections"),
                            binding: groupExpanded(key),
                            paddingTop: isFirst ? 6 : 4,
                            onAdd: { connectionSheetTarget = .new }
                        )
                        if isExpanded {
                            ForEach(Array(group.profiles.enumerated()), id: \.element.id) { index, profile in
                                profileRow(profile, group: group, index: index)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
    }

    private var objectTypeFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(ObjectTypeFilter.allCases) { filter in
                    Button {
                        objectTypeFilter = filter
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: filter.systemImage).accessibilityHidden(true)
                                .font(.system(size: 10))
                            Text(filter.title)
                                .font(.system(size: 10, weight: objectTypeFilter == filter ? .semibold : .regular))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(objectTypeFilter == filter ? Color.accentColor.opacity(0.15) : Color(nsColor: .controlBackgroundColor).opacity(0.5))
                        .foregroundStyle(objectTypeFilter == filter ? Color.accentColor : Color.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(objectTypeFilter == filter ? Color.accentColor.opacity(0.3) : Color.clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(objectTypeFilter == filter ? .isSelected : [])
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
    }

    private func openDatabase(_ name: String, among databases: [DatabaseInfo]) {
        guard let target = viewModel.target(for: name, among: databases), !WorkspaceViewModel.focus(on: target) else { return }
        target.authorizeInitialConnection()
        openWindow(id: Self.windowID, value: target)
    }

    private func showDatabaseList() {
        columnVisibility = .all
        sidebarTab = .objects
        viewModel.showsDatabaseList = true
    }

    private var objectList: some View {
        Group {
            if viewModel.session == nil && viewModel.dataSourceSession == nil && viewModel.keyValueSession == nil {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "cylinder.split.1x2").accessibilityHidden(true)
                        .font(.system(size: 32))
                        .foregroundStyle(.tertiary)
                    Text(L("No Active Connection"))
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text(L("Double-click a connection in the Connections tab to view tables and objects."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                    Button(L("Go to Connections")) {
                        sidebarTab = .connections
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    Spacer()
                }
            } else {
                VStack(spacing: 0) {
                    if viewModel.hasDatabaseList { DatabaseSwitcher(viewModel: viewModel, open: openDatabase) }
                    if viewModel.session != nil {
                        if let note = viewModel.schemaCheck {
                            SchemaCheckLine(note: note) { viewModel.openSchemaHistory(at: $0) }
                        }
                        objectTypeFilterBar
                        if !viewModel.objects.isEmpty {
                            objectFilterField
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                        }
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            if viewModel.session != nil {
                                let hasSchemas = viewModel.session?.capabilities.schemas ?? false
                                let schemaGroups = SchemaTree.group(objects: viewModel.objects, hasSchemaCapability: hasSchemas)
                                if schemaGroups.count == 1 && schemaGroups[0].name == nil {
                                    flatSchemaContent(schemaGroups[0])
                                } else {
                                    ForEach(schemaGroups) { group in
                                        schemaGroupHeader(group)
                                        if schemaGroupIsExpanded(schemaID: group.id, search: objectSearch, collapsedKeys: collapsedGroupKeys) {
                                            schemaGroupContent(group)
                                                .padding(.leading, 12)
                                        }
                                    }
                                }
                                if !viewModel.savedDiagrams.isEmpty {
                                    let isExpanded = groupExpanded("__saved_diagrams__")
                                    sectionHeader(L("Diagrams (\(viewModel.savedDiagrams.count))"), binding: isExpanded)
                                    if isExpanded.wrappedValue { SavedDiagramRows(viewModel: viewModel) }
                                }
                            } else if let dataSourceSession = viewModel.dataSourceSession {
                                dataSourceContent(dataSourceSession)
                            } else if let keyValueSession = viewModel.keyValueSession {
                                keyValueSidebarContent(keyValueSession)
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                    }
                    .focusable()
                    .onKeyPress(.downArrow) {
                        #if os(macOS)
                        let isShift = NSEvent.modifierFlags.contains(.shift)
                        #else
                        let isShift = false
                        #endif
                        viewModel.selectNextObject(visibleIDs: currentVisibleObjectIDs, isShift: isShift)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        #if os(macOS)
                        let isShift = NSEvent.modifierFlags.contains(.shift)
                        #else
                        let isShift = false
                        #endif
                        viewModel.selectPreviousObject(visibleIDs: currentVisibleObjectIDs, isShift: isShift)
                        return .handled
                    }
                    .onKeyPress(.return) {
                        let targetID = returnKeyTargetID(
                            leadID: viewModel.selectionLeadID,
                            selectedIDs: viewModel.selectedObjectIDs,
                            visibleIDs: currentVisibleObjectIDs
                        )
                        if let id = targetID,
                           let object = viewModel.objects.first(where: { $0.id == id }) {
                            open(object)
                            return .handled
                        }
                        if let id = targetID,
                           let col = viewModel.collections.first(where: { $0.id == id }) {
                            viewModel.openCollection(col)
                            return .handled
                        }
                        return .ignored
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func flatSchemaContent(_ flat: SchemaTreeGroup) -> some View {
        let tables = filteredObjects(in: flat.tables, kind: .table)
        let views = filteredObjects(in: flat.views, kind: .view)
        let functions = filteredObjects(in: flat.functions, kind: .function)
        let procedures = filteredObjects(in: flat.procedures, kind: .procedure)
        let triggers = filteredObjects(in: flat.triggers, kind: .trigger)

        if objectTypeFilter == .all || objectTypeFilter == .table {
            sectionHeader(L("Tables (\(tables.count))"), binding: expanded(.table))
                .contextMenu { schemaDiagramButton(flat) }
            if expanded(.table).wrappedValue {
                ForEach(tables) { object in
                    objectRow(object, icon: "tablecells")
                }
            }
        }
        if objectTypeFilter == .all || objectTypeFilter == .view {
            if !views.isEmpty || objectTypeFilter == .view {
                sectionHeader(L("Views (\(views.count))"), binding: expanded(.view), onAdd: creating(.view))
                if expanded(.view).wrappedValue {
                    ForEach(views) { object in
                        objectRow(object, icon: "rectangle.on.rectangle")
                    }
                }
            }
        }
        if objectTypeFilter == .all || objectTypeFilter == .function {
            if !functions.isEmpty || objectTypeFilter == .function {
                sectionHeader(L("Functions (\(functions.count))"), binding: expanded(.function), onAdd: creating(.function))
                if expanded(.function).wrappedValue {
                    ForEach(functions) { object in
                        objectRow(object, icon: "function")
                    }
                }
            }
            if !procedures.isEmpty || objectTypeFilter == .function {
                sectionHeader(L("Procedures (\(procedures.count))"), binding: expanded(.procedure), onAdd: creating(.procedure))
                if expanded(.procedure).wrappedValue {
                    ForEach(procedures) { object in
                        objectRow(object, icon: "gearshape.2")
                    }
                }
            }
        }
        if objectTypeFilter == .all || objectTypeFilter == .trigger {
            if !triggers.isEmpty || objectTypeFilter == .trigger {
                sectionHeader(L("Triggers (\(triggers.count))"), binding: expanded(.trigger), onAdd: creating(.trigger))
                if expanded(.trigger).wrappedValue {
                    ForEach(triggers) { object in
                        objectRow(object, icon: "bolt")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func dataSourceContent(_ dataSourceSession: DataSourceSession) -> some View {
        ForEach(DataSourceTree.group(viewModel.collections)) { group in
            let key = group.database ?? "__default_ds__"
            let isExpanded = groupExpanded(key).wrappedValue
            sectionHeader(
                group.database.map { "\($0) (\(group.collections.count))" }
                    ?? L("Collections (\(group.collections.count))"),
                binding: groupExpanded(key)
            )
            if isExpanded {
                ForEach(group.collections) { ref in
                    collectionRow(ref, kind: dataSourceSession.kind)
                }
            }
        }
    }

    @ViewBuilder
    private func keyValueSidebarContent(_ session: KeyValueSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(session.displayName, paddingTop: 6)
            HStack {
                Text(L("Driver"))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(session.driverDisplayName)
            }
            .font(BerryTheme.Typeface.sidebarRow)
            .padding(.horizontal, 8)
            WindowEnvironmentBadge().padding(.horizontal, 8)
            Text(L("Redis has no table/collection tree — browse and search keys directly in the main panel (Scan)."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.top, 4)
        }
    }

    private func schemaGroupHeader(_ group: SchemaTreeGroup) -> some View {
        let isExpanded = schemaExpanded(group.id).wrappedValue
        return HStack(spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    schemaExpanded(group.id).wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right").accessibilityHidden(true)
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Image(systemName: "folder").accessibilityHidden(true)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(group.name ?? "")
                        .font(BerryTheme.Typeface.sidebarSection)
                    Spacer()
                    Text("(\(group.totalCount))")
                        .font(BerryTheme.Typeface.sidebarSection)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? L("Shown") : L("Hidden"))
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .contextMenu { schemaDiagramButton(group) }
    }

    /// Of all tables under the header, also of those that a filter hides.
    @ViewBuilder
    private func schemaDiagramButton(_ group: SchemaTreeGroup) -> some View {
        if let schema = group.tables.first.flatMap({ viewModel.diagramSchema(of: $0) }) {
            Button(L("Open Diagram")) { viewModel.openDiagram(schema) }
        }
    }

    private func groupExpanded(_ key: String) -> Binding<Bool> {
        Binding(
            get: { !collapsedGroupKeys.contains(key) },
            set: { isExpanded in
                if isExpanded { collapsedGroupKeys.remove(key) } else { collapsedGroupKeys.insert(key) }
            }
        )
    }

    private func sectionHeader(
        _ title: String,
        binding: Binding<Bool>? = nil,
        paddingTop: CGFloat = 0,
        onAdd: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 4) {
            if let binding {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        binding.wrappedValue.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: binding.wrappedValue ? "chevron.down" : "chevron.right").accessibilityHidden(true)
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                        Text(title)
                            .font(BerryTheme.Typeface.sidebarSection)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(binding.wrappedValue ? L("Shown") : L("Hidden"))
            } else {
                Text(title)
                    .font(BerryTheme.Typeface.sidebarSection)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            if let onAdd {
                Button {
                    onAdd()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .iconName(L("New"), spoken: L("New: \(title)"))
            }
        }
        .padding(.top, paddingTop)
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
    }

 /// Inline filter over the table/view lists.
    private var objectFilterField: some View {
        HStack(spacing: 5) {
            FilterField(prompt: L("Filter tables"), text: $objectSearch)
            Button {
                viewModel.refreshSchema()
            } label: {
                Image(systemName: "arrow.clockwise").font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(L("Refresh Schema"))
            .accessibilityLabel(L("Refresh Schema"))
        }
    }

 /// Expand/collapse binding for a schema-tree group. An active
    /// search force-expands so matches are never hidden in a collapsed group.
    private func expanded(_ kind: SchemaObjectKind) -> Binding<Bool> {
        Binding(
            get: { !objectSearch.isEmpty || !collapsedKinds.contains(kind) },
            set: { isExpanded in
                if isExpanded { collapsedKinds.remove(kind) } else { collapsedKinds.insert(kind) }
            }
        )
    }

    private func schemaExpanded(_ id: String) -> Binding<Bool> {
        let key = "schema:\(id)"
        return Binding(
            get: { schemaGroupIsExpanded(schemaID: id, search: objectSearch, collapsedKeys: collapsedGroupKeys) },
            set: { isExpanded in
                if isExpanded { collapsedGroupKeys.remove(key) } else { collapsedGroupKeys.insert(key) }
            }
        )
    }

    private func isKindExpanded(_ kind: SchemaObjectKind) -> Bool {
        !objectSearch.isEmpty || !collapsedKinds.contains(kind)
    }

    private func subgroupHeader(_ title: String, kind: SchemaObjectKind, onAdd: (() -> Void)? = nil) -> some View {
        HStack(spacing: 4) {
            Button {
                DispatchQueue.main.async {
                    if collapsedKinds.contains(kind) {
                        collapsedKinds.remove(kind)
                    } else {
                        collapsedKinds.insert(kind)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isKindExpanded(kind) ? "chevron.down" : "chevron.right").accessibilityHidden(true)
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Text(title)
                        .font(BerryTheme.Typeface.sidebarSection)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isKindExpanded(kind) ? L("Shown") : L("Hidden"))

            if let onAdd {
                Button {
                    onAdd()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .iconName(L("New"), spoken: L("New: \(title)"))
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func schemaGroupContent(_ group: SchemaTreeGroup) -> some View {
        let tables = filteredObjects(in: group.tables, kind: .table)
        let views = filteredObjects(in: group.views, kind: .view)
        let functions = filteredObjects(in: group.functions, kind: .function)
        let procedures = filteredObjects(in: group.procedures, kind: .procedure)
        let triggers = filteredObjects(in: group.triggers, kind: .trigger)
        let hasMultipleKinds = [!tables.isEmpty, !views.isEmpty, !functions.isEmpty, !procedures.isEmpty, !triggers.isEmpty].filter { $0 }.count > 1

        if objectTypeFilter == .all || objectTypeFilter == .table {
            if !tables.isEmpty {
                if hasMultipleKinds && objectTypeFilter == .all {
                    subgroupHeader(L("Tables (\(tables.count))"), kind: .table)
                }
                if isKindExpanded(.table) || objectTypeFilter == .table {
                    ForEach(tables) { object in
                        objectRow(object, icon: "tablecells")
                    }
                }
            }
        }
        if objectTypeFilter == .all || objectTypeFilter == .view {
            if !views.isEmpty || objectTypeFilter == .view {
                if hasMultipleKinds && objectTypeFilter == .all {
                    subgroupHeader(L("Views (\(views.count))"), kind: .view, onAdd: creating(.view))
                }
                if isKindExpanded(.view) || objectTypeFilter == .view {
                    ForEach(views) { object in
                        objectRow(object, icon: "rectangle.on.rectangle")
                    }
                }
            }
        }
        if objectTypeFilter == .all || objectTypeFilter == .function {
            if !functions.isEmpty || objectTypeFilter == .function {
                if hasMultipleKinds && objectTypeFilter == .all {
                    subgroupHeader(L("Functions (\(functions.count))"), kind: .function, onAdd: creating(.function))
                }
                if isKindExpanded(.function) || objectTypeFilter == .function {
                    ForEach(functions) { object in
                        objectRow(object, icon: "function")
                    }
                }
            }
            if !procedures.isEmpty || objectTypeFilter == .function {
                if hasMultipleKinds && objectTypeFilter == .all {
                    subgroupHeader(L("Procedures (\(procedures.count))"), kind: .procedure, onAdd: creating(.procedure))
                }
                if isKindExpanded(.procedure) || objectTypeFilter == .function {
                    ForEach(procedures) { object in
                        objectRow(object, icon: "gearshape.2")
                    }
                }
            }
        }
        if objectTypeFilter == .all || objectTypeFilter == .trigger {
            if !triggers.isEmpty || objectTypeFilter == .trigger {
                if hasMultipleKinds && objectTypeFilter == .all {
                    subgroupHeader(L("Triggers (\(triggers.count))"), kind: .trigger, onAdd: creating(.trigger))
                }
                if isKindExpanded(.trigger) || objectTypeFilter == .trigger {
                    ForEach(triggers) { object in
                        objectRow(object, icon: "bolt")
                    }
                }
            }
        }
    }

    private func filteredObjects(_ kind: SchemaObjectKind) -> [SchemaObject] {
        filteredObjects(in: viewModel.objects, kind: kind)
    }

    private func filteredObjects(in objects: [SchemaObject], kind: SchemaObjectKind) -> [SchemaObject] {
        let base = objects.filter { $0.kind == kind }
        let query = objectSearch.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return base }
        return base.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || ($0.database?.localizedCaseInsensitiveContains(query) ?? false)
                || "\($0.database ?? "").\($0.name)".localizedCaseInsensitiveContains(query)
        }
    }

    private var currentVisibleObjectIDs: [String] {
        if viewModel.session != nil {
            let schemaGroups = SchemaTree.group(
                objects: viewModel.objects,
                hasSchemaCapability: viewModel.session?.capabilities.schemas ?? false
            )
            var ids: [String] = []
            if schemaGroups.count == 1 && schemaGroups[0].name == nil {
                let flat = schemaGroups[0]
                if (objectTypeFilter == .all || objectTypeFilter == .table) && isKindExpanded(.table) {
                    ids.append(contentsOf: filteredObjects(in: flat.tables, kind: .table).map(\.id))
                }
                if (objectTypeFilter == .all || objectTypeFilter == .view) && isKindExpanded(.view) {
                    ids.append(contentsOf: filteredObjects(in: flat.views, kind: .view).map(\.id))
                }
                if objectTypeFilter == .all || objectTypeFilter == .function {
                    if isKindExpanded(.function) {
                        ids.append(contentsOf: filteredObjects(in: flat.functions, kind: .function).map(\.id))
                    }
                    if isKindExpanded(.procedure) {
                        ids.append(contentsOf: filteredObjects(in: flat.procedures, kind: .procedure).map(\.id))
                    }
                }
                if (objectTypeFilter == .all || objectTypeFilter == .trigger) && isKindExpanded(.trigger) {
                    ids.append(contentsOf: filteredObjects(in: flat.triggers, kind: .trigger).map(\.id))
                }
            } else {
                for group in schemaGroups {
                    if schemaGroupIsExpanded(schemaID: group.id, search: objectSearch, collapsedKeys: collapsedGroupKeys) {
                        let tables = filteredObjects(in: group.tables, kind: .table)
                        let views = filteredObjects(in: group.views, kind: .view)
                        let functions = filteredObjects(in: group.functions, kind: .function)
                        let procedures = filteredObjects(in: group.procedures, kind: .procedure)
                        let triggers = filteredObjects(in: group.triggers, kind: .trigger)

                        if objectTypeFilter == .all || objectTypeFilter == .table {
                            if !tables.isEmpty && (isKindExpanded(.table) || objectTypeFilter == .table) {
                                ids.append(contentsOf: tables.map(\.id))
                            }
                        }
                        if objectTypeFilter == .all || objectTypeFilter == .view {
                            if !views.isEmpty && (isKindExpanded(.view) || objectTypeFilter == .view) {
                                ids.append(contentsOf: views.map(\.id))
                            }
                        }
                        if objectTypeFilter == .all || objectTypeFilter == .function {
                            if !functions.isEmpty && (isKindExpanded(.function) || objectTypeFilter == .function) {
                                ids.append(contentsOf: functions.map(\.id))
                            }
                            if !procedures.isEmpty && (isKindExpanded(.procedure) || objectTypeFilter == .function) {
                                ids.append(contentsOf: procedures.map(\.id))
                            }
                        }
                        if objectTypeFilter == .all || objectTypeFilter == .trigger {
                            if !triggers.isEmpty && (isKindExpanded(.trigger) || objectTypeFilter == .trigger) {
                                ids.append(contentsOf: triggers.map(\.id))
                            }
                        }
                    }
                }
            }
            return ids
        } else if viewModel.dataSourceSession != nil {
            var ids: [String] = []
            for group in DataSourceTree.group(viewModel.collections) {
                let key = group.database ?? "__default_ds__"
                let isExpanded = groupExpanded(key).wrappedValue
                if isExpanded {
                    ids.append(contentsOf: group.collections.map(\.id))
                }
            }
            return ids
        }
        return []
    }

    private func profileRow(_ profile: ConnectionProfile, group: WorkspaceViewModel.ConnectionGroup, index: Int) -> some View {
        let isSelected = viewModel.activeProfileID == profile.id
        return HStack(spacing: 6) {
            Image(systemName: profile.driver == .sqlite ? "internaldrive" : "cylinder.split.1x2").accessibilityHidden(true)
                .foregroundStyle(isSelected ? .green : .secondary)
                .font(.system(size: 12))
                .frame(width: 18)
            Text(profile.name)
                .font(BerryTheme.Typeface.sidebarRow)
                .fontWeight(isSelected ? .semibold : .regular)
                .lineLimit(1)
                .help(profile.name)
                .accessibilityLabel(profile.environment.map { "\(profile.name), \($0.title)" } ?? profile.name)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { confirmConnect(to: profile) }
            Spacer(minLength: 4)
            if viewModel.profilesNeedingSchemaScope.contains(profile.id) {
                Button {
                    schemaScope = viewModel.schemaScopeModel(profileID: profile.id)
                } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .help(L("More than 20,000 tables — pick the schemas to index"))
                .accessibilityLabel(L("More than 20,000 tables — pick the schemas to index"))
            }
            if let label = profile.environment {
                EnvironmentBadge(label: label).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .draggable(profile.id.uuidString)
        .dropDestination(for: String.self) { (items: [String], _) -> Bool in
            guard let idStr = items.first,
                  let sourceID = UUID(uuidString: idStr),
                  sourceID != profile.id else { return false }
            guard let fromIdx = group.profiles.firstIndex(where: { $0.id == sourceID }),
                  let toIdx = group.profiles.firstIndex(where: { $0.id == profile.id }) else {
                return false
            }
            let destOffset = toIdx > fromIdx ? toIdx + 1 : toIdx
            viewModel.moveProfiles(group: group.name, from: IndexSet(integer: fromIdx), to: destOffset)
            return true
        }
        .onTapGesture(count: 2) {
            DispatchQueue.main.async { confirmConnect(to: profile) }
        }
        .contextMenu {
            Button(L("Connect")) { confirmConnect(to: profile) }
            Button(L("Edit…")) {
                connectionSheetTarget = .edit(profile)
            }
            Button(L("Duplicate")) {
                viewModel.duplicate(profile: profile)
            }
            if viewModel.intelligenceEntitled, Self.harvestsSchema(profile) {
                Button(L("Schemas to Index…")) {
                    schemaScope = viewModel.schemaScopeModel(profileID: profile.id)
                }
            }
            Divider()
            if index > 0 {
                Button(L("Move Up")) {
                    viewModel.moveProfileUp(id: profile.id)
                }
                .accessibilityLabel(L("Move Up"))
            }
            if index < group.profiles.count - 1 {
                Button(L("Move Down")) {
                    viewModel.moveProfileDown(id: profile.id)
                }
                .accessibilityLabel(L("Move Down"))
            }
            Divider()
            if SampleDatabase.edition(of: profile) != nil {
                Button(L("Reset Sample…")) {
                    viewModel.confirmingSampleReset(of: profile)
                }
                .disabled(viewModel.isConnecting || viewModel.isResettingSample)
            }
            Button(L("Delete…"), role: .destructive) {
                viewModel.confirmingDeletion(of: profile)
            }
        }
    }

    private func objectRow(_ object: SchemaObject, icon: String) -> some View {
        let isSelected = viewModel.selectedObjectIDs.contains(object.id)
        return HStack(spacing: 6) {
            Image(systemName: icon).accessibilityHidden(true)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                .frame(width: 18)
                .allowsHitTesting(false)
            Text(object.name)
                .font(BerryTheme.Typeface.sidebarRow)
                .allowsHitTesting(false)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(object.name)
        .accessibilityValue(isSelected ? L("selected") : "")
        .onTapGesture {
            #if os(macOS)
            let flags = NSEvent.modifierFlags
            let isShift = flags.contains(.shift)
            let isCommand = flags.contains(.command)
            if isShift || isCommand {
                viewModel.selectObject(id: object.id, isShift: isShift, isCommand: isCommand, visibleIDs: currentVisibleObjectIDs)
                return
            }
            #endif
            viewModel.selectObject(id: object.id, isShift: false, isCommand: false, visibleIDs: currentVisibleObjectIDs)
            open(object)
        }
        .contextMenu {
            if object.kind.isRelational {
                Button(L("Open Data")) { viewModel.select(object) }
            }
            if object.kind == .table, viewModel.hasItemAPI {
                Button(L("Query Items…")) { viewModel.newDynamoDBQueryTab(table: object.name) }
            }
            if object.kind == .table, let session = viewModel.session, WorkspaceViewModel.hasDiagrams(session.config.driver) {
                Button(L("Open Diagram")) { viewModel.openDiagram(of: object) }
            }
            if object.kind == .table {
                Button(L("Edit Table…")) {
                    Task { await viewModel.editTable(object) }
                }
                .startsWrite()
            }
            if object.kind == .view {
                Button(L("Edit View…")) {
                    Task { await viewModel.openRoutineTab(of: object) }
                }
            }
            if object.kind == .function || object.kind == .procedure {
                Button(L("Edit Function…")) {
                    Task { await viewModel.openRoutineTab(of: object) }
                }
            }
            if object.kind == .trigger {
                Button(L("Edit Trigger…")) {
                    Task { await viewModel.openRoutineTab(of: object) }
                }
            }
            Button(L("Copy Name")) {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(object.name, forType: .string)
            }
            Button(L("Copy Qualified Name")) {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(object.qualifiedName, forType: .string)
            }
            Button(L("Show DDL")) { viewModel.showObject(object, at: .definition) }
            if object.kind.isRelational {
                Button(L("Quick Info")) { viewModel.showObject(object, at: .overview) }
                if viewModel.canHaveHistory(object) {
                    Button(L("Show Changes in Time Machine")) { viewModel.openSchemaHistory(of: object) }
                }
                if viewModel.usersSource != nil, viewModel.userManagementSupported {
                    Button(L("Who Can Reach This?")) { showAccess(to: object) }
                }
            }
            Divider()
            ReadOnlyMenuNote()
            if object.kind == .table {
                Button(L("Truncate Table…"), role: .destructive) {
                    viewModel.truncate(object)
                }
                .startsWrite()
                dropButton(L("Drop Table…"), object)
            }
            if object.kind == .view {
                dropButton(L("Drop View…"), object)
            }
            if object.kind == .function {
                dropButton(L("Drop Function…"), object)
            }
            if object.kind == .procedure {
                dropButton(L("Drop Procedure…"), object)
            }
            if object.kind == .trigger {
                dropButton(L("Drop Trigger…"), object)
            }
            if viewModel.selectedObjectIDs.count > 1 {
                Divider()
                Button(L("Drop Selected Objects (\(viewModel.selectedObjectIDs.count))…"), role: .destructive) {
                    viewModel.dropSelectedObjects()
                }
                .startsWrite()
            }
        }
    }

    /// Loaded first: the first load on a connection forgets what was chosen
    /// on the one before.
    private func showAccess(to object: SchemaObject) {
        let users = viewModel.usersModel
        viewModel.loadUsers(into: users)
        users.show(.tables)
        users.select(object.ref)
        viewModel.openTool(.users)
    }

    /// The drop item of an object's context menu. An object no statement
    /// names exactly has it disabled, with the reason as the line below: a
    /// menu line is always visible, where a tooltip needs a pause over an
    /// item that looks inactive.
    @ViewBuilder
    private func dropButton(_ title: String, _ object: SchemaObject) -> some View {
        let isAvailable = viewModel.canDrop(object)
        Button(title, role: .destructive) { viewModel.dropObjects([object]) }
            .disabled(!isAvailable)
            .startsWrite()
        if !isAvailable {
            Text(DropPlan.unavailableReason(for: object.kind))
        }
    }

 /// One row in the Mongo/Qdrant collection tree
    /// — the `CollectionRef` sibling of `objectRow`.
    private func collectionRow(_ ref: CollectionRef, kind: DataSourceKind) -> some View {
        let isSelected = viewModel.selectedObjectIDs.contains(ref.id)
        return HStack(spacing: 6) {
            Image(systemName: kind == .vector ? "point.3.filled.connected.trianglepath.dotted" : "tray.full").accessibilityHidden(true)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                .frame(width: 18)
                .allowsHitTesting(false)
            Text(ref.name)
                .font(BerryTheme.Typeface.sidebarRow)
                .allowsHitTesting(false)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(ref.name)
        .accessibilityValue(isSelected ? L("selected") : "")
        .onTapGesture {
            #if os(macOS)
            let flags = NSEvent.modifierFlags
            let isShift = flags.contains(.shift)
            let isCommand = flags.contains(.command)
            if isShift || isCommand {
                viewModel.selectObject(id: ref.id, isShift: isShift, isCommand: isCommand, visibleIDs: currentVisibleObjectIDs)
                return
            }
            #endif
            viewModel.selectObject(id: ref.id, isShift: false, isCommand: false, visibleIDs: currentVisibleObjectIDs)
            viewModel.openCollection(ref)
        }
        .contextMenu {
            Button(L("Copy Name")) {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(ref.name, forType: .string)
            }
            Button(L("Open Collection")) { viewModel.openCollection(ref) }
            ReadOnlyMenuNote()
            switch viewModel.dataSourceSession?.kind {
            case .vector:
                // Qdrant has no shell syntax — its actions use the JSON query tab
 // and the point write path, not `db.x.…` scripts.
                Button(L("New Qdrant Query")) {
                    viewModel.newQdrantQueryTab(collection: ref.name, title: ref.name)
                }
                Divider()
                // Same "truncate" concept as the SQL/Mongo cases below — all
                // points removed, the collection itself (and its vector
                // config) stays — just named/labeled to match, since Qdrant
                // has no separate "drop vs. clear" pair of its own commands.
                Button(L("Truncate Collection…"), role: .destructive) {
                    Task {
                        if let error = await viewModel.applyDataSourceWrite(
                            .deleteByFilter(collection: ref.name, filter: .object([]), multi: true)
                        ) {
                            viewModel.quickActionError = error
                        }
                    }
                }
                .startsWrite()
            case .search:
                // Elasticsearch has no shell syntax either — its actions use
 // the JSON query tab, but unlike
                // Qdrant it DOES support a real truncate (delete_by_query)
                // and drop (delete index), same shape as Mongo below.
                Button(L("New Elasticsearch Query")) {
                    viewModel.newElasticsearchQueryTab(index: ref.name, title: ref.name)
                }
                Button(L("New ES|QL Query")) {
                    viewModel.newElasticsearchQueryTab(rawJSON: ESQL.query(reading: ref.name), title: ref.name)
                }
                Divider()
                Button(L("Truncate Collection…"), role: .destructive) {
                    Task {
                        if let error = await viewModel.applyDataSourceWrite(
                            .deleteByFilter(collection: ref.name, filter: .object([]), multi: true)
                        ) {
                            viewModel.quickActionError = error
                        }
                    }
                }
                .startsWrite()
                Button(L("Drop Collection…"), role: .destructive) {
                    Task {
                        if let error = await viewModel.applyDataSourceWrite(.dropCollection(collection: ref.name)) {
                            viewModel.quickActionError = error
                        }
                    }
                }
                .startsWrite()
                if viewModel.selectedObjectIDs.count > 1 {
                    Divider()
                    Button(L("Drop Selected Collections (\(viewModel.selectedObjectIDs.count))…"), role: .destructive) {
                        viewModel.dropSelectedObjects()
                    }
                    .startsWrite()
                }
            case .document, nil:
                Button(L("Mongo Shell Query")) { viewModel.newMongoShellTab(text: "\(MongoShellText.collection(ref.name)).find({})", title: ref.name) }
                Divider()
                Button(L("Truncate Collection…"), role: .destructive) {
                    Task {
                        if let error = await viewModel.applyDataSourceWrite(
                            .deleteByFilter(collection: ref.name, filter: .object([]), multi: true)
                        ) {
                            viewModel.quickActionError = error
                        }
                    }
                }
                .startsWrite()
                Button(L("Drop Collection…"), role: .destructive) {
                    Task {
                        if let error = await viewModel.applyDataSourceWrite(.dropCollection(collection: ref.name)) {
                            viewModel.quickActionError = error
                        }
                    }
                }
                .startsWrite()
                if viewModel.selectedObjectIDs.count > 1 {
                    Divider()
                    Button(L("Drop Selected Collections (\(viewModel.selectedObjectIDs.count))…"), role: .destructive) {
                        viewModel.dropSelectedObjects()
                    }
                    .startsWrite()
                }
            }
        }
    }

    /// Tables/views open a data grid; routines and triggers open a DDL Editor Tab.
    private func open(_ object: SchemaObject) {
        if object.kind == .table || object.kind == .view {
            viewModel.select(object)
        } else {
            Task {
                await viewModel.openRoutineTab(of: object)
            }
        }
    }

    /// Opens the statement that creates an object of `kind`; nil where the
    /// engine has none.
    private func creating(_ kind: SchemaObjectKind) -> (() -> Void)? {
        guard let sql = ObjectTemplate.sql(for: kind, driver: viewModel.session?.config.driver) else { return nil }
        return { viewModel.newEditorTab(text: sql, title: "new_\(kind.rawValue).sql") }
    }

    /// Whether connecting the profile opens a SQL session, the only kind whose
    /// schema is harvested.
    private static func harvestsSchema(_ profile: ConnectionProfile) -> Bool {
        switch profile.driver {
        case .mongodb, .qdrant, .elasticsearch, .redis: false
        default: true
        }
    }

    private func disconnect() {
        viewModel.confirmingUnsavedWork(before: .disconnecting) { viewModel.disconnect() }
    }

    private func confirmConnect(to profile: ConnectionProfile) {
        viewModel.confirmingConnect { await connect(profile) }
    }

    /// Routes a saved-profile connect to the SQL or NoSQL/vector path by
 /// driver — the two `DriverRegistry`/
    /// `DataSourceRegistry` families stay separate all the way up to here.
    private func connect(_ profile: ConnectionProfile) async {
        switch profile.driver {
        case .mongodb, .qdrant, .elasticsearch:
            await viewModel.connectDataSource(profile: profile, alreadyBegun: true)
        case .redis:
            await viewModel.connectKeyValue(profile: profile, alreadyBegun: true)
        default:
            await viewModel.connect(profile: profile, alreadyBegun: true)
        }
        showObjectsIfConnected()
    }

    private func showObjectsIfConnected() {
        if viewModel.session != nil || viewModel.dataSourceSession != nil || viewModel.keyValueSession != nil {
            DispatchQueue.main.async {
                sidebarTab = .objects
            }
        }
    }

    private func openSampleDatabase() {
        viewModel.confirmingConnect {
            await viewModel.openSampleDatabase(alreadyBegun: true)
            showObjectsIfConnected()
        }
    }

    // MARK: - Detail

    private var detail: some View {
        detailContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .tunnelBanner(viewModel.isConnecting ? nil : viewModel.tunnelWatch)
            .safeAreaInset(edge: .top, spacing: 0) { ReadOnlyReconnectNotice(viewModel: viewModel) }
            .safeAreaInset(edge: .top, spacing: 0) { LostDatabaseNotice(viewModel: viewModel, onChoose: showDatabaseList) }
            .connectionWaitBanner(viewModel.session)
    }

    @ViewBuilder
    private var detailContent: some View {
        if !viewModel.isConnecting, viewModel.fileChoiceRequest == nil, let target = viewModel.disconnectedTarget {
            DatabaseWindowStart(viewModel: viewModel, target: target, onConnect: showObjectsIfConnected)
        } else if let error = viewModel.errorMessage {
            ContentUnavailableView {
                Label(L("Connection Error"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                if let request = viewModel.fileChoiceRequest {
                    if request.isSSHFolder {
                        Button(L("Choose Folder…"), action: chooseSSHFolder)
                    } else {
                        Button(L("Choose File…")) { chooseFileAgain(near: request.lastPath) }
                    }
                }
            }
        } else if viewModel.isConnecting {
            VStack(spacing: 12) {
                ProgressView(viewModel.connectingStatus)
                Button(L("Cancel"), role: .cancel) { viewModel.cancelConnecting() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(L("Stop connecting"))
            }
        } else if let keyWorkspace = viewModel.keyWorkspace {
            // Redis has no tabs/collections: shown directly as the main
            // content, bypassing paneContainer entirely.
            KeyValueWorkspaceView(workspace: keyWorkspace).id(ObjectIdentifier(keyWorkspace))
        } else if !viewModel.tabs.isEmpty {
            paneContainer
        } else if viewModel.session == nil && viewModel.dataSourceSession == nil {
            ContentUnavailableView(
                L("No connection"),
                systemImage: "cylinder.split.1x2",
                description: Text(L("Create a connection (⇧⌘N) or open a SQLite file (⌘O)"))
            )
        } else {
            ContentUnavailableView {
                Label(L("Select a table"), systemImage: "tablecells")
            } description: {
                Text(viewModel.dataSourceSession != nil
                    ? L("Pick a collection from the sidebar")
                    : L("Pick a table from the sidebar, or open an SQL tab (⌘T)"))
            } actions: {
                // For the table that is still selected after its tab is closed.
                if let table = viewModel.diagramTarget {
                    Button(L("Open Diagram of \(table.name)")) { viewModel.openDiagram(of: table) }
                }
            }
        }
    }

    /// Every workspace action as a direct, always-visible icon button
 /// macOS collapses an overcrowded window toolbar into a
    /// ">>" overflow menu, so these live in the content instead — nothing is
 /// ever hidden behind an extra click. Icon-only with hover tooltips.
    private var actionHeaderBar: some View {
        HStack(spacing: 3) {
            if let watch = viewModel.tunnelWatch {
                TunnelMark(
                    state: watch.state, servers: { watch.tunnel.algorithms }, certificates: { watch.tunnel.certificates }
                )
                .padding(.trailing, 4)
            }
            WindowEnvironmentBadge(connectionName: viewModel.connectionTitle).padding(.trailing, 4)
            headerButton(L("New SQL Tab"), "plus.square.on.square",
                         // Enabled for any SQL or data-source session, mirroring
                         // `canOpenQueryTab` in `menuActions` above so this header
                         // button stays consistent with the menu-bar entry point.
                         enabled: viewModel.session != nil || viewModel.dataSourceSession != nil) { viewModel.newQueryTab() }
            headerButton(L("History"), "clock.arrow.circlepath",
                         // SQL, Mongo, or Qdrant — mirrors `hasAnySession` in
                         // `menuActions` above (history recording works for all three).
                         enabled: viewModel.session != nil || viewModel.dataSourceSession != nil,
                         isActive: isToolActive(.history)) { viewModel.openTool(.history) }
            headerButton(L("Saved Queries"), "bookmark",
                         enabled: viewModel.session != nil || viewModel.dataSourceSession != nil,
                         isActive: isToolActive(.savedQueries)) { viewModel.openTool(.savedQueries) }
            headerButton(L("Artifacts"), "shippingbox",
                         enabled: viewModel.session != nil || viewModel.dataSourceSession != nil,
                         isActive: isToolActive(.artifacts)) { viewModel.openTool(.artifacts) }

            headerDivider

            headerButton(L("New Table…"), "tablecells.badge.ellipsis",
                         enabled: viewModel.session != nil,
                         isActive: isToolActive(.newTable)) { viewModel.openTool(.newTable) }
                .startsWrite()
            headerButton(L("New Collection…"), "folder.badge.plus",
                         enabled: viewModel.dataSourceSession != nil) { showNewCollectionSheet = true }
                .startsWrite()
            headerButton(L("Import CSV…"), "square.and.arrow.down",
                         enabled: viewModel.canImportCSV,
                         isActive: isToolActive(.importCSV)) { viewModel.openTool(.importCSV) }
                .startsWrite()
 // Backup manager (feature/04) opens as a tab: a list of
            // this connection's backups with New Backup / Restore. SQL → .sql dump;
            // Mongo/Qdrant → bundle.
            headerButton(L("Backup"), "externaldrive",
                         enabled: viewModel.session != nil || viewModel.dataSourceSession != nil,
                         isActive: isToolActive(.backup)) { viewModel.openTool(.backup) }
            if viewModel.processListSupported {
                headerButton(L("Processes"), "cpu",
                             enabled: true,
                             isActive: isToolActive(.processes)) { viewModel.openTool(.processes) }
            }
            if viewModel.statementListSupported {
                headerButton(L("Costly Statements"), "stopwatch",
                             enabled: viewModel.session != nil,
                             isActive: isToolActive(.statements)) { viewModel.openTool(.statements) }
            }
            if viewModel.userManagementSupported || viewModel.userManagementInfoMessage != nil {
                headerButton(L("Users"), "person.2",
                             enabled: viewModel.session != nil || viewModel.dataSourceSession != nil,
                             isActive: isToolActive(.users)) { viewModel.openTool(.users) }
            }

            headerDivider

            if license.hasFeature(LicenseFeature.intelligence) {
                headerButton(L("Insights"), "lightbulb",
                             enabled: viewModel.session != nil,
                             isActive: isToolActive(.insights)) { viewModel.openTool(.insights) }
                headerButton(L("Graph Explorer"), "point.3.connected.trianglepath.dotted",
                             enabled: viewModel.session != nil,
                             isActive: isToolActive(.graphExplorer)) { viewModel.openTool(.graphExplorer) }
                headerButton(L("Time Machine"), "clock.arrow.2.circlepath",
                             enabled: viewModel.session != nil,
                             isActive: isToolActive(.timeline)) { viewModel.openTool(.timeline) }
            } else {
                headerButton(L("Unlock Intelligence…"), "lock", enabled: true) { showLicense = true }
            }
            baselineBadge
            headerButton(L("Disconnect"), "bolt.slash",
                         enabled: viewModel.session != nil || viewModel.dataSourceSession != nil
                             || viewModel.keyValueSession != nil, action: disconnect)

            // AI Assistant button sits on its own at the far right — independent
            // block separated by dividers so it's visually distinct from the
            // action cluster on the left and the license label on the right.
            Spacer(minLength: 8)

            headerDivider

            headerButton(L("AI Assistant"), "sparkles",
                         enabled: viewModel.session != nil || viewModel.dataSourceSession != nil,
                         isActive: showAIPanel) { showAIPanel.toggle() }

            headerDivider
            Button {
                showLicense = true
            } label: {
                Label(
                    isAppleIntelligenceLicenseActive ? L("Active") : license.status.shortLabel,
                    systemImage: isAppleIntelligenceLicenseActive ? "apple.intelligence" : license.status.systemImage
                )
                .font(.system(size: 11, weight: .medium))
                .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderless)
            .tint(isAppleIntelligenceLicenseActive ? .green : license.status.tint)
            .help(LicenseWording.sheetButtonLabel())
            .accessibilityLabel(LicenseWording.sheetButtonLabel())
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.bar)
    }

    private var headerDivider: some View {
        Divider().frame(height: 16).padding(.horizontal, 2)
    }

    private func headerButton(
        _ title: String,
        _ systemImage: String,
        enabled: Bool,
        isActive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
        }
        .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
        .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels, isActive: isActive))
        .disabled(!enabled)
        .iconName(title)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    /// Whether `kind`'s tab is the focused group's active tab — the header
    /// button that opened it stays highlighted while it's the one in view.
    private func isToolActive(_ kind: WorkspaceToolKind) -> Bool {
        viewModel.activeTabID == "tool:\(kind.rawValue)"
    }

 /// The split grid (VS Code-style): rows stack vertically, each row
    /// is a horizontal strip of panes. "Split right" adds a column; "split down"
    /// adds a row. Drag a tab onto another pane to move it there.
    var paneContainer: some View {
 // Custom resizable split: drag a divider to resize, double-
        // click it to collapse; the hairline turns macOS-blue on hover. Rows
        // stack vertically; each row splits into columns horizontally.
        ResizableSplit(axis: .vertical, ids: viewModel.layoutRows.map(\.id), minExtent: 140) { rowID in
            if let row = viewModel.layoutRows.first(where: { $0.id == rowID }) {
                ResizableSplit(axis: .horizontal, ids: row.groupIDs, minExtent: 320) { gid in
                    if let group = viewModel.group(for: gid) {
                        pane(group)
                    }
                }
            }
        }
    }

    private func pane(_ group: EditorGroup) -> some View {
        @Bindable var viewModel = viewModel
        let isFocused = group.id == viewModel.focusedGroupID && viewModel.groups.count > 1
        return GeometryReader { geo in
            VStack(spacing: 0) {
                tabStrip(group)
                Divider()
                tabContent(viewModel.tab(for: group.activeTabID ?? ""), groupID: group.id)
                    .environment(\.isInFocusedPane, isFocused || viewModel.groups.count < 2)
            }
            .background(PaneKeyboard(pane: group.id, focusedPane: $viewModel.focusedGroupID))
            // A slim accent line marks the focused pane when more than one is open.
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(BerryTheme.accent)
                    .frame(height: 2)
                    .opacity(isFocused ? 1 : 0)
            }
            // Highlight the pane while a tab is dragged over it. isTargeted
            // reliably clears — a DropDelegate can get swallowed by the editor.
            .overlay {
                if dropTargetGroup == group.id {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(BerryTheme.accent.opacity(0.16))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(BerryTheme.accent, lineWidth: 2))
                        .allowsHitTesting(false)
                }
            }
            // Clicking anywhere in the pane focuses it (VS Code) — simultaneous so
            // it doesn't swallow clicks headed for the editor/grid.
            .simultaneousGesture(TapGesture().onEnded {
                viewModel.focusedGroupID = group.id
            })
            // Drop a tab: the drop location is pane-local (verified), and
            // `dropZone(for:in:)` maps it to an edge, which splits a new pane
            // off that side, or to the center, which moves the tab into this
            // pane.
            .dropDestination(for: String.self) { items, location in
                dropTargetGroup = nil
                guard let payload = items.first else { return false }
                viewModel.dropTab(payload, onto: group.id, zone: Self.dropZone(for: location, in: geo.size))
                return true
            } isTargeted: { targeted in
                if targeted { dropTargetGroup = group.id }
                else if dropTargetGroup == group.id { dropTargetGroup = nil }
            }
        }
    }


    /// Which edge (or the center) of a pane a pane-local drop point falls in.
    /// The tab-strip band at the top ALWAYS means "move here" — dropping onto
    /// another pane's tabs must never split. Below that, a wide center moves
    /// and only the outer 12% is a split edge, so ordinary moves stay
    /// reliable.
    static func dropZone(for point: CGPoint, in size: CGSize) -> WorkspaceViewModel.DropZone {
        if point.y < 44 { return .center } // tab strip + margin
        let x = min(max(point.x / max(size.width, 1), 0), 1)
        let y = min(max(point.y / max(size.height, 1), 0), 1)
        if x < 0.12 { return .left }
        if x > 0.88 { return .right }
        if y < 0.12 { return .top }
        if y > 0.88 { return .bottom }
        return .center
    }

    private func tabStrip(_ group: EditorGroup) -> some View {
        HStack(spacing: 0) {
            // Pane number (top pane = 1) so the user and the AI can refer to the
 // same pane when a split is open (get_open_tabs).
            if viewModel.groups.count > 1, let number = viewModel.paneNumber(of: group.id) {
                Text("\(number)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(group.id == viewModel.focusedGroupID ? Color.white : .secondary)
                    .frame(width: 16, height: 16)
                    .background(
                        Circle().fill(group.id == viewModel.focusedGroupID
                            ? AnyShapeStyle(BerryTheme.accent)
                            : AnyShapeStyle(.quaternary))
                    )
                    .padding(.leading, 6)
                    .help(L("Pane \(number)"))
                    .accessibilityLabel(L("Pane \(number)"))
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(group.tabIDs, id: \.self) { id in
                        if let tab = viewModel.tab(for: id) {
                            tabChip(tab, group: group)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            // Tapping the empty strip area also focuses the pane.
            .contentShape(Rectangle())
            .onTapGesture { viewModel.focusedGroupID = group.id }

            Divider().frame(height: 18)
            Button {
                viewModel.splitRight(group.id)
            } label: {
                Image(systemName: "rectangle.split.2x1").font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .padding(.leading, 8)
            .padding(.trailing, 4)
            .help(L("Split Right"))
            .accessibilityLabel(L("Split Right"))

            Button {
                viewModel.splitDown(group.id)
            } label: {
                Image(systemName: "rectangle.split.1x2").font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            .help(L("Split Down"))
            .accessibilityLabel(L("Split Down"))

        }
        .background(.bar)
    }

    private func tabChip(_ tab: WorkspaceTab, group: EditorGroup) -> some View {
        let isActive = group.activeTabID == tab.id
        return HStack(alignment: .center, spacing: 4) {
            Image(systemName: tab.systemImage).accessibilityHidden(true)
                .font(.caption)
            Text(tab.title)
                .font(.callout)
                .lineLimit(1)
                .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { viewModel.focusTab(tab.id, inGroup: group.id) }
            Button {
                viewModel.confirmingUnsavedWork(in: [tab], before: .closingTabs) {
                    viewModel.closeTab(id: tab.id, inGroup: group.id)
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverHighlight(cornerRadius: 4)
            .opacity(isActive ? 0.85 : 0.45)
            .iconName(L("Close Tab"), spoken: L("Close tab \(tab.title)"))
        }
        .frame(height: 24)
        .padding(.leading, 9)
        .padding(.trailing, 4)
        .background(
            isActive ? AnyShapeStyle(.selection) : AnyShapeStyle(.clear),
            in: RoundedRectangle(cornerRadius: 6)
        )
 // Smooth hover for inactive chips; sits behind the active
        // selection fill, so it only shows when the chip isn't selected.
        .hoverHighlight(cornerRadius: 6)
        .contentShape(Rectangle())
        .onTapGesture { viewModel.focusTab(tab.id, inGroup: group.id) }
        .contextMenu {
            // A tab can live in its own window; tools stay in the main
            // window (singleton chrome).
            if case .tool = tab {} else {
                Button(L("Move to New Window")) {
                    let window = viewModel.detachTab(tab.id)
                    openWindow(id: "detached-tab", value: viewModel.detachedTarget(window))
                }
                Divider()
            }
            Button(L("Close Tab")) {
                viewModel.confirmingUnsavedWork(in: [tab], before: .closingTabs) {
                    viewModel.closeTab(id: tab.id, inGroup: group.id)
                }
            }
            Button(L("Close Other Tabs")) {
                let otherTabs = viewModel.tabs.filter { $0.id != tab.id }
                viewModel.confirmingUnsavedWork(in: otherTabs, before: .closingTabs) {
                    viewModel.closeOtherTabs(except: tab.id)
                }
            }
            Button(L("Close All Tabs")) {
                viewModel.confirmingUnsavedWork(in: viewModel.tabs, before: .closingTabs) {
                    viewModel.closeAllTabs()
                }
            }
        }
        // Drag a tab to another pane to move it there (VS Code).
        .draggable("\(group.id)::\(tab.id)")
    }

    @ViewBuilder
    private func tabContent(_ tab: WorkspaceTab?, groupID: String) -> some View {
        @Bindable var viewModel = viewModel
        switch tab {
        case .table(let state):
            TableTabView(
                state: state,
                session: viewModel.session,
                onOpenReference: { fk, value in viewModel.jumpToReference(fk, value: value, from: state.object) },
                references: { viewModel.referenceSource(of: $0, in: state.object) },
                confirmReread: { viewModel.confirmingReread(of: .table(state), then: $0) },
                onOpenDiagram: { viewModel.openDiagram(of: state.object) }
            )
            // Each table and collection has a grid of its own. In one that
            // tabs share, the selection and the text typed into a cell go to
            // the rows of the next tab. The editors do share theirs, which
            // keeps the caret and what it is given apart by document.
            .id(ObjectIdentifier(state))
            .openTransactionBanner(viewModel.transaction, session: viewModel.session)
        case .editor(let document):
            EditorTabView(
                document: document,
                session: viewModel.session,
                objects: viewModel.objects,
                catalog: viewModel.catalog,
                transaction: viewModel.transaction,
                planRouter: viewModel.planRouter,
                confirmReread: { viewModel.confirmingReread(of: .editor(document), then: $0) },
                onPersist: { viewModel.persistEditor(document) },
                onRefreshSchema: { viewModel.refreshSchema(harvestReason: .ownDDL) },
                onShowTables: viewModel.canShowTables ? { viewModel.showTables(of: document) } : nil,
                listedDatabase: viewModel.listedDatabase,
                onDatabaseMayHaveChanged: { viewModel.refreshAfterDatabaseChange() },
                availableProfiles: viewModel.profiles,
                onAttachProfile: { profile in
                    viewModel.confirmingConnect { await viewModel.connect(profile: profile, alreadyBegun: true) }
                },
                onSaveQueryReplay: { sql, durationMS, origin, rowLimit, database, note in
                    await viewModel.saveQueryReplay(
                        sql: sql, durationMS: durationMS, origin: origin, rowLimit: rowLimit, database: database, note: note
                    )
                },
                onVisualize: { viewModel.openChart(of: $0, in: document) },
                planLibrary: viewModel.planLibrary
            )
        case .tool(let kind):
            toolTabView(kind, groupID: groupID)
        case .alterTable(let draft):
            AlterTableTabView(viewModel: viewModel, draft: draft, onClose: {
                viewModel.closeTab(id: WorkspaceTab.alterTable(draft).id, inGroup: groupID)
            })
        case .collection(let state):
            CollectionTabView(
                state: state,
                session: viewModel.dataSourceSession,
                onWrite: { changes, prompter in await viewModel.applyCollectionWrites(changes, presenter: prompter) },
                onFindSimilar: { viewModel.findSimilar(to: $0, by: $1, in: $2) },
                onOpenQuery: { viewModel.newQueryTab(text: $0, title: state.ref.name) }
            )
            .id(ObjectIdentifier(state))
        case .mongoShell(let state):
            MongoShellTabView(
                state: state,
                session: viewModel.dataSourceSession,
                collections: viewModel.collections.map(\.name),
                onApplyWrites: { changes in await viewModel.applyDataSourceWrites(changes) },
                onRefreshSchema: { viewModel.refreshSchema() }
            )
        case .qdrantQuery(let state):
            QdrantQueryTabView(
                state: state,
                session: viewModel.dataSourceSession,
                collections: viewModel.collections.map(\.name),
                onApplyWrites: { changes in await viewModel.applyDataSourceWrites(changes) },
                onRefreshSchema: { viewModel.refreshSchema() },
                onSave: { viewModel.saveActiveQdrantQuery() },
                onFindSimilar: { viewModel.findSimilar(to: $0, by: $1, in: $2) }
            )
        case .elasticsearchQuery(let state):
            ElasticsearchQueryTabView(
                state: state,
                session: viewModel.dataSourceSession,
                collections: viewModel.collections.map(\.name),
                onApplyWrites: { changes in await viewModel.applyDataSourceWrites(changes) },
                onRefreshSchema: { viewModel.refreshSchema() },
                onSave: { viewModel.saveActiveElasticsearchQuery() }
            )
        case .dynamoDBQuery(let state):
            DynamoDBQueryTabView(state: state, session: viewModel.session, tables: viewModel.itemTables)
                .id(ObjectIdentifier(state))
        case .diagram(let state):
            WorkspaceDiagramTab(viewModel: viewModel, state: state)
        case .object(let state):
            WorkspaceObjectTab(viewModel: viewModel, state: state).id(ObjectIdentifier(state))
        case .chart(let state):
            ChartTabView(state: state).id(ObjectIdentifier(state))
        case .mermaidDiagram(let state):
            MermaidTabView(source: state.source, title: state.title)
        case nil:
            EmptyView()
        }
    }

 /// Tools that used to be modals now render as tabs. Their
    /// "Close" closes the tab in this pane.
    @ViewBuilder
    private func toolTabView(_ kind: WorkspaceToolKind, groupID: String) -> some View {
        let close = { viewModel.closeTab(id: "tool:\(kind.rawValue)", inGroup: groupID) }
        switch kind {
        case .history:
            HistoryView(
                entries: viewModel.historyEntries,
                hasMore: viewModel.hasMoreHistory,
                onSearch: { viewModel.refreshHistory(search: $0) },
                onLoadMore: { viewModel.loadMoreHistory() },
                onInsert: { sql in viewModel.openQueryFromHistory(sql) },
                onClear: { viewModel.clearHistory() },
                focus: viewModel.historyFocus,
                onShowNewest: { viewModel.showNewestHistory() },
                onShowChange: viewModel.linksSchemaChanges ? { await viewModel.openSchemaChange(madeBy: $0) } : nil,
                database: viewModel.activeProfileID == nil ? nil : viewModel.shownDatabaseName,
                listsUnknown: viewModel.listedHistory?.includesUnknown == true,
                showsAll: Binding(get: { viewModel.showsAllHistory }, set: { viewModel.showsAllHistory = $0 }),
                clearing: viewModel.historyClearing,
                clearsNothing: viewModel.clearsNoHistory,
                onClose: close
            )
        case .savedQueries:
            SavedQueriesView(
                queries: viewModel.savedQueries,
                currentSQL: viewModel.activeEditorSQL,
                onOpen: { query in viewModel.openSavedQuery(query) },
                onSave: { name, sql, folder, global in
                    viewModel.saveSavedQuery(name: name, sql: sql, folder: folder, global: global)
                },
                onDelete: { id in viewModel.deleteSavedQuery(id: id) },
                onRename: { id, name in viewModel.renameSavedQuery(id: id, to: name) },
                reload: { viewModel.refreshSavedQueries(); return viewModel.savedQueries },
                onClose: close
            )
        case .artifacts:
            ArtifactsView(
                artifacts: viewModel.artifacts,
                currentPayload: viewModel.activeArtifactPayload,
                onOpen: { artifact in viewModel.openArtifact(artifact) },
                onSave: { title in viewModel.saveArtifact(title: title) },
                onDelete: { id in viewModel.deleteArtifact(id: id) },
                reload: { viewModel.refreshArtifacts(); return viewModel.artifacts },
                onClose: close
            )
        case .newTable:
            if let draft = viewModel.newTableDraft {
                AlterTableTabView(viewModel: viewModel, draft: draft, tool: .tool(.newTable), onClose: close)
            }
        case .importCSV:
            if let model = viewModel.csvImport {
                let creation: ((TableDesign) -> String)? = viewModel.canCreateTables ? { viewModel.creationText(of: $0) } : nil
                ImportCSVSheet(
                    model: model,
                    tables: viewModel.importableTables(),
                    loadTarget: { await viewModel.importTarget(of: $0) },
                    schemas: viewModel.availableSchemas,
                    creation: creation,
                    onImport: { viewModel.startCSVImport() },
                    onRemove: { table in Task { await viewModel.removeTableLeftByImport(table) } },
                    onClose: close
                )
                .openTransactionBanner(
                    viewModel.transaction, session: viewModel.session, changesSchema: model.newTable != nil
                )
            }
        case .processes:
            if let model = viewModel.processes {
                ProcessListView(model: model, onClose: close)
            }
        case .statements:
            if let model = viewModel.statements, let session = viewModel.session {
                StatementListView(
                    model: model, driver: session.config.driver, onOpen: { viewModel.openServerStatement($0) }, onClose: close
                )
            }
        case .users:
            if viewModel.session != nil, viewModel.userManagementSupported {
                UserManagementView(
                    session: viewModel.session,
                    model: viewModel.usersModel,
                    driver: viewModel.session?.config.driver ?? .sqlite,
                    grantOptions: viewModel.userGrantOptions,
                    tables: viewModel.tablesWithPrivileges,
                    onReload: { viewModel.loadUsers(into: viewModel.usersModel) },
                    onDrop: { account in await viewModel.dropAccount(account, in: viewModel.usersModel.listing) },
                    passwordChange: { account, listing in viewModel.passwordChange(of: account, in: listing) },
                    accessChange: { account, listing in viewModel.accessChange(of: account, in: listing) },
                    designPreview: { design in viewModel.userDesignPreview(design) },
                    designRejection: { design in viewModel.userDesignRejection(design) },
                    onCreate: { design in await viewModel.applyUserDesign(design) },
                    onClose: close
                )
                .openTransactionBanner(viewModel.transaction, session: viewModel.session, changesSchema: true)
            } else if viewModel.dataSourceSession != nil, viewModel.userManagementSupported {
                DataSourceUserManagementView(
                    onLoad: { try await viewModel.loadDataSourceUsers() },
                    onDrop: { username in await viewModel.dropDataSourceUser(username: username) },
                    passwordChange: { username in viewModel.dataSourcePasswordChange(of: username) },
                    preview: { username, roles in
                        DataSourceUserCommandPreview.render(
                            username: username, roles: roles, scope: viewModel.dataSourceSession?.connection.accountScope
                        )
                    },
                    onCreate: { username, password, roles in
                        await viewModel.createDataSourceUser(username: username, password: password, roles: roles)
                    },
                    onClose: close
                )
            } else if let message = viewModel.userManagementInfoMessage {
                UserManagementInfoView(message: message, onClose: close)
            }
        case .backup:
            BackupManagerView(viewModel: viewModel, onClose: close)
        case .insights:
            InsightPanelView(
                schema: schemaPanel,
                load: { await viewModel.analyzeInsights() },
                dailyReview: { viewModel.latestDailyReview() },
                onReveal: { viewModel.reveal($0) },
                onShow: { viewModel.toolScreens.insights = $0 },
                onOpenSQL: { viewModel.newEditorTab(text: $0) },
                onApply: { viewModel.recordInsightApplied($0) },
                onDismissInsight: { viewModel.recordInsightDismissed($0) },
                target: viewModel.screenTarget, onArrive: { viewModel.arrive(isThere: $0) },
                onClose: close
            )
            .onAppear { viewModel.openGraphView() }
            .onDisappear { viewModel.closeGraphView() }
            .task { await viewModel.reloadSchemaStatus() }
        case .graphExplorer:
            GraphExplorerView(
                schema: schemaPanel, rulesRevision: viewModel.rulesRevision,
                objects: { await viewModel.graphObjects() },
                overview: { await viewModel.graphOverview(of: $0) },
                simulateImpact: { await viewModel.simulateImpact(ofNode: $0) },
                rules: { await viewModel.storedRules(ofNode: $0) },
                readsRules: viewModel.session?.readsTableRules == true,
                revealable: { viewModel.listedObjects(among: $0) },
                onReveal: { viewModel.revealObject($0) },
                onShow: { viewModel.toolScreens.graph = $0 },
                target: viewModel.screenTarget, onArrive: { viewModel.arrive(isThere: $0) },
                onClose: close
            )
            .onAppear { viewModel.openGraphView() }
            .onDisappear { viewModel.closeGraphView() }
            .task { await viewModel.reloadSchemaStatus() }
        case .compareSchemas:
            if let model = viewModel.schemaCompare {
                SchemaCompareView(model: model, onClose: close)
            }
        case .schemaBaseline:
            if let model = viewModel.schemaBaselineScreen {
                SchemaBaselineView(model: model, onClose: close)
            }
        case .timeline:
            TimeMachineView(
                schema: schemaPanel,
                start: viewModel.timelineStart,
                object: Binding(get: { viewModel.timelineObject }, set: { viewModel.timelineObject = $0 }),
                marks: { try await viewModel.timelineSnapshots(of: $0) },
                entries: { try await viewModel.timelineEntries(of: $0, only: $1, from: $2) },
                reveal: { changed in viewModel.listedObject(changed).map { object in { viewModel.select(object) } } },
                recorded: { try await viewModel.recordedObjects() },
                origins: { await viewModel.schemaChangeOrigins(of: $0, after: $1) },
                historyClears: viewModel.historyClears,
                showStatement: { viewModel.openHistory(at: $0) },
                onShow: { viewModel.toolScreens.history = $0 },
                target: viewModel.screenTarget, onArrive: { viewModel.arrive(isThere: $0) },
                drifts: viewModel.schemaDrifts, unchecked: viewModel.pinnedSchema?.check?.unchecked,
                openBaseline: { viewModel.openTool(.schemaBaseline) },
                onClose: close
            )
            .task { await viewModel.reloadSchemaStatus() }
        }
    }

    /// Beside the button of the schema history, also without one.
    @ViewBuilder private var baselineBadge: some View {
        if viewModel.session != nil {
            if viewModel.isBaselineUnreadable {
                SchemaBaselineBadge(check: nil) { viewModel.openTool(.schemaBaseline) }
            } else if let check = viewModel.pinnedSchema?.check, SchemaBaselineBadge.isShown(check) {
                SchemaBaselineBadge(check: check) { viewModel.openTool(.schemaBaseline) }
            }
        }
    }

    /// What Graph Explorer, Time Machine and Insights say about the stored
    /// schema they work from.
    private var schemaPanel: StoredSchemaPanel {
        StoredSchemaPanel(status: viewModel.schemaStatus) { action in
            switch action {
            case .read: Task { await viewModel.harvestGraphNow() }
            case .chooseSchemas: schemaScope = viewModel.schemaProfileID.flatMap(viewModel.schemaScopeModel)
            case .deleteCopy: Task { await viewModel.deleteStoredSchema() }
            }
        }
    }

    private func openFilePanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "sqlite"), UTType(filenameExtension: "db"),
            UTType(filenameExtension: "sqlite3"), UTType(filenameExtension: "db3"),
            UTType(filenameExtension: "sql")
        ].compactMap(\.self)
        panel.treatsFilePackagesAsDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            if url.pathExtension.lowercased() == "sql" {
                Task {
                    do {
                        _ = try await viewModel.openSQLFile(at: url)
                    } catch {
                        viewModel.fileOpenError = error.localizedDescription
                    }
                }
            } else {
                viewModel.confirmingConnect { await viewModel.openSQLiteFile(at: url, alreadyBegun: true) }
            }
        }
    }
}

/// What the connection sheet is editing — drives `.sheet(item:)` so New and Edit
/// each build a fresh sheet instead of reusing stale @State.
private enum ConnectionSheetTarget: Identifiable {
    case new
    case edit(ConnectionProfile)
    /// The same editor on the tab with the protection of the connection.
    case protection(ConnectionProfile)

    var id: String {
        switch self {
        case .new: return "new"
        case .edit(let profile), .protection(let profile): return profile.id.uuidString
        }
    }

    var tab: ConnectionSheet.ConfigTab {
        if case .protection = self { return .advanced }
        return .general
    }

    var profile: ConnectionProfile? {
        switch self {
        case .new: return nil
        case .edit(let profile), .protection(let profile): return profile
        }
    }
}

/// The questions about the SSH tunnel: a new or a changed host key, a
/// password or passphrase, and an outdated algorithm a server needs.
/// They are kept out of `WorkspaceView.body` so the compiler type-checks them
/// as a separate expression.
private struct SSHConnectionAlerts: ViewModifier {
    let viewModel: WorkspaceViewModel

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(
                get: { viewModel.hostKeyQuestion },
                set: { if $0 == nil { viewModel.dismissHostKeyQuestion() } }
            )) { question in
                SSHHostKeySheet(question: question, connection: viewModel.askedConnectionName) {
                    guard let profile = viewModel.admitHostKey(question) else { return }
                    viewModel.continueSSH(profile)
                }
            }
            .sheet(item: Binding(
                get: { viewModel.sshSecretQuestion },
                set: { if $0 == nil { viewModel.dismissSSHSecretQuestion() } }
            )) { question in
                SSHSecretSheet(question: question) { secret in
                    guard let profile = viewModel.answer(question, with: secret) else { return }
                    viewModel.continueSSH(profile)
                }
            }
            .alert(
                viewModel.legacyAlgorithmRequest?.title ?? L("Allow an Outdated Algorithm?"),
                isPresented: Binding(
                    get: { viewModel.legacyAlgorithmRequest != nil },
                    set: { if !$0 { viewModel.dismissLegacyAlgorithmRequest() } }
                )
            ) {
                Button(L("Cancel"), role: .cancel) { viewModel.dismissLegacyAlgorithmRequest() }
                Button(L("Allow & Reconnect")) {
                    guard let profile = viewModel.admitLegacyAlgorithms() else { return }
                    viewModel.continueSSH(profile)
                }
            } message: {
                if let request = viewModel.legacyAlgorithmRequest {
                    Text(request.message)
                }
            }
    }
}

#if APP_STORE
/// Keeps the window's license in step with App Store purchases settled
/// outside the License sheet.
private struct AppStorePurchaseSync: ViewModifier {
    let license: LicenseManager
    @ObservedObject private var purchases = AppStorePurchases.shared

    func body(content: Content) -> some View {
        content
            .onChange(of: purchases.creditCount) {
                // The shared controller has refreshed and stored the license
                // after a credit, which can land with the License sheet closed
                // (the launch sweep, an approved Ask to Buy). The manager this
                // window shares with the AI panel reads the stored copy, so one
                // credit makes one network refresh however many windows are open.
                license.reloadInstalled()
            }
            .onChange(of: license.status) {
                // A purchase kept while signed out is redeemed once signed in.
                Task { await purchases.redeemUnfinished() }
            }
    }
}
#endif

private extension View {
    /// Keeps a column of the window as high as the window. A split view asks
    /// a column how low it can get at a width of zero, where a text that may
    /// not be cut has a line for each letter: one sentence asked for more
    /// than 800 points. The split view got them, in the middle of a lower
    /// window, with its top under the toolbar and its bottom out of sight.
    func fitsColumnHeight() -> some View {
        frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
    }
}
