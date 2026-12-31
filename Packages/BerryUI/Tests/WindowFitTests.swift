import AppKit
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverTestKit
import BerryGraph
import BerryKeyValueKit
import BerryStore
import BerryTunnel
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Every kind of tab in the smallest window a workspace can have. Content
/// that needs more room than there is used to slide up under the toolbar and
/// out at the bottom of the window, with its buttons.
@MainActor
@Suite("Content fits the window", .serialized, .timeLimit(.minutes(10)))
struct WindowFitTests {
    enum Layout: CaseIterable { case onePane, twoRows, twoColumns, withAssistant }

    private static let day = Date(timeIntervalSince1970: 1_797_000_000)

    /// What lies outside the window, under its toolbar or over another pane.
    /// - Parameter hasOnlyColumns: what is shown between the sidebar and the
    ///   assistant has no tabs and no split view, so that every split view is
    ///   one of these columns.
    private func misfits(in window: NSWindow, hasOnlyColumns: Bool = false) -> [String] {
        guard let root = window.contentView else { return ["no content"] }
        let whole = root.convert(root.bounds, to: nil).insetBy(dx: -1, dy: -1)
        let free = window.contentLayoutRect.insetBy(dx: -1, dy: -1)
        var found: [String] = [], panes: [NSRect] = []
        func text(_ rect: NSRect) -> String { NSStringFromRect(rect.integral) }
        func holdsTabs(_ view: NSView) -> Bool {
            view.subviews.contains { $0 is PaneKeyboard.PaneView || $0 is NSSplitView || holdsTabs($0) }
        }
        func check(_ view: NSView, isInsideSplit: Bool) {
            // What scrolls may be larger than what shows it.
            guard !view.isHidden, !(view is NSClipView) else { return }
            let frame = view.convert(view.bounds, to: nil)
            // The split views with the sidebar and with the assistant go on
            // under the toolbar, and their parts keep clear of it themselves.
            let isSplit = view is NSSplitView
            if isSplit {
                let isOutside = !isInsideSplit || hasOnlyColumns || holdsTabs(view), room = isOutside ? whole : free
                if !room.contains(frame) {
                    found.append("\(isOutside ? "the window's columns" : "a split view") at \(text(frame)) in \(text(room))")
                }
            }
            if view is PaneKeyboard.PaneView {
                if !free.contains(frame) { found.append("a pane at \(text(frame)) in \(text(free))") }
                panes.append(frame)
            }
            if let list = view as? NSOutlineView, list.outlineTableColumn?.identifier == SessionColumn.state.identifier,
               let clip = list.enclosingScrollView?.contentView {
                let room = clip.bounds.height - clip.contentInsets.top
                let rows = 2 * (list.rowHeight + list.intercellSpacing.height)
                if room < rows { found.append("a list with room for \(room) of \(rows)") }
            }
            for child in view.subviews { check(child, isInsideSplit: isInsideSplit || isSplit) }
        }
        check(root, isInsideSplit: false)
        for (index, pane) in panes.enumerated() {
            for other in panes[(index + 1)...] where !pane.insetBy(dx: 1, dy: 1).intersection(other).isEmpty {
                found.append("a pane at \(text(pane)) over one at \(text(other))")
            }
        }
        return found
    }

    /// Lets SwiftUI and AppKit answer each other until nothing moves.
    private func settle(_ window: NSWindow, _ size: CGSize = WorkspaceView.minimumSize) async throws {
        // Not of every view: some of them turn for as long as they are there.
        func frames(_ view: NSView) -> [NSRect] {
            let isPart = view is NSSplitView || view is NSScrollView || view is PaneKeyboard.PaneView
            return (isPart ? [view.convert(view.bounds, to: nil)] : []) + view.subviews.flatMap(frames)
        }
        var last: [NSRect] = [], still = 0
        for _ in 0..<2_000 where still < 5 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            let now = window.contentView.map(frames) ?? []
            still = now == last ? still + 1 : 0
            last = now
            // The toolbar gets its height while the window is laid out.
            WorkspacePanes.resize(window, to: size)
        }
        if still < 5 { Issue.record("the window never got still") }
    }

    private func expectFit(_ name: String, _ window: NSWindow, hasOnlyColumns: Bool = false) async throws {
        try await settle(window)
        try save(name, window)
        let found = misfits(in: window, hasOnlyColumns: hasOnlyColumns)
        #expect(found.isEmpty, "\(name): \(found.joined(separator: "; "))")
        #expect(window.contentLayoutRect.size == WorkspaceView.minimumSize)
        // Nor does a part that needs more keep the window from getting small.
        let least = window.contentMinSize
        #expect(least.width <= window.frame.width && least.height <= window.frame.height, "\(name): the window stops at \(least)")
    }

    /// Only for a person to look at, as `ViewSnapshot` does.
    private func save(_ name: String, _ window: NSWindow) throws {
        guard let folder = ViewSnapshot.folder, let view = window.contentView?.superview else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("fit-\(name).png"))
    }

    private func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentViewController = nil
        window.contentView = nil
    }

    /// Shows each of the open tabs in `layout`, in one window.
    private func expectEachTabFits(_ vm: WorkspaceViewModel, _ layout: Layout, _ names: [String: String] = [:]) async throws {
        var tabs = vm.tabs
        if layout == .twoRows || layout == .twoColumns {
            vm.newQueryTab()
            let group = try #require(vm.groups.first), below = try #require(vm.activeTabID)
            vm.dropTab("\(group.id)::\(below)", onto: group.id, zone: layout == .twoRows ? .bottom : .right)
            tabs = vm.tabs.filter { $0.id != below }
        }
        let first = try #require(vm.groups.first)
        let (_, window) = try WorkspacePanes.openSmallestWindow(vm, showsAIPanel: layout == .withAssistant)
        defer { close(window) }
        for (index, tab) in tabs.enumerated() {
            vm.focusTab(tab.id, inGroup: first.id)
            try await expectFit("\(layout)-\(names[tab.id] ?? "\(index)-\(tab.title.prefix(12))")".replacingOccurrences(of: "/", with: "-"), window)
            // The warning stays when buttons go into the overflow menu.
            if vm.tunnelWatch != nil { #expect(window.toolbar?.visibleItems?.contains { $0.label == "SSH" } == true) }
        }
    }

    /// Runs `body` while the window says that its SSH connection is lost, and
    /// `loss` with it.
    private func withLostTunnel(
        _ vm: WorkspaceViewModel, _ loss: SessionLoss = SessionLoss(hadTransaction: true), _ body: @MainActor () async throws -> Void
    ) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let server = try await LoopbackSSHServer.start()
        let ssh = SSHConfig(
            host: "127.0.0.1", port: server.port,
            username: LoopbackSSHServer.username, password: LoopbackSSHServer.password, acceptsNewHostKeys: true)
        let tunnel = try await SSHTunnel.open(
            ssh, targetHost: "db.test", targetPort: 5432, knownHosts: KnownHostsStore(fileURL: file))
        let watch = TunnelWatch(tunnel, suspend: { loss }, reopen: {}, ask: { _ in false })
        vm.tunnelWatch = watch
        await server.close()
        let result: Result<Void, any Error>
        do {
            // Of the status, which follows the connection: a stop before that
            // has no tries to end.
            try await until { !tunnel.status.isConnected }
            // Without further tries the strip stays as it is.
            watch.stop()
            try await until { @MainActor in
                guard case .down(let status) = watch.state else { return false }
                return status.phase == .stopped(.byPerson)
            }
            try await body()
            result = .success(())
        } catch {
            result = .failure(error)
        }
        watch.end()
        vm.tunnelWatch = nil
        await tunnel.close()
        try result.get()
    }

    /// Two lines instead of a letter in each: the width of a pane beside the
    /// assistant, with what an open transaction adds.
    @Test func aToolbarWrapsBetweenItsButtons() {
        let bar = QueryTabToolbar(canRun: true, isRunning: false, onRun: {}, onStop: {}, trailing: {
            ForEach(["LIMIT 1000", "Commit", "Rollback", "Auto-commit"], id: \.self) { Button($0) {}.frame(minHeight: 24) }
        })
        let host = NSHostingController(rootView: bar)
        let heights = [650.0, 322].map { host.sizeThatFits(in: CGSize(width: $0, height: 1_000)).height }
        #expect(heights[1] > heights[0])
        #expect(heights[1] < heights[0] * 2)
    }

    // MARK: SQL

    private func withSample(_ body: (WorkspaceViewModel, Session) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WindowFitTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.openSampleDatabase(dataDirectory: folder)
        defer { vm.disconnect() }
        // The check of the schema would put its own note over that of a test.
        try await until { @MainActor in vm.schemaCheck != nil }
        await vm.harvestGraphNow()
        await vm.untilRoutinesAreRead()
        try await body(vm, try #require(vm.session))
    }

    private var manyColumns: TableDesign {
        TableDesign(
            name: "customers",
            columns: (0..<40).map { ColumnDesign(name: "column_\($0)", type: "text") },
            indexes: (0..<6).map { IndexDesign(name: "index_\($0)", columns: ["column_\($0)"]) }
        )
    }

    /// What the report was about, in each state of the line above the object
    /// list. The longest one wraps to the most lines.
    @Test func theSidebarNeverMakesTheContentTallerThanTheWindow() async throws {
        try await withSample { vm, _ in
            vm.newEditorTab(text: "SELECT 1;")
            vm.openAlterTable(manyColumns)
            let notes: [SchemaCheckNote] = [
                .unchanged(since: Self.day), .changed(count: 12, since: Self.day, firstChangeID: 1), .recorded,
                .notChecked(.production), .notChecked(.failed(.connectionFailed)), .notChecked(.failed(nil)),
            ]
            let (_, window) = try WorkspacePanes.openSmallestWindow(vm)
            defer { close(window) }
            for (index, note) in notes.enumerated() {
                (vm.schemaCheck, vm.isSchemaCheckWithoutRoutines) = (note, true)
                for tab in vm.tabs {
                    vm.focusTab(tab.id, inGroup: try #require(vm.groups.first).id)
                    try await expectFit("sidebar-\(index)-\(tab.systemImage)", window)
                }
            }
        }
    }

    @Test(arguments: [WorkspaceView.SidebarTab.connections, .objects], [NavigationSplitViewVisibility.all, .detailOnly])
    func eachStateOfTheSidebarFits(tab: WorkspaceView.SidebarTab, columns: NavigationSplitViewVisibility) async throws {
        try await withSample { vm, _ in
            vm.schemaCheck = .unchanged(since: Self.day)
            vm.newEditorTab(text: "SELECT 1;")
            let (_, window) = try WorkspacePanes.openSmallestWindow(vm, sidebarTab: tab, columnVisibility: columns)
            defer { close(window) }
            try await expectFit("sidebar-\(tab.rawValue)-\(columns == .all ? "open" : "closed")", window)
        }
    }

    /// Dragged as far as it goes, it leaves a tab the least width there is.
    @Test(arguments: [false, true])
    func theWidestSidebarLeavesRoomForTheTabs(showsAssistant: Bool) async throws {
        try await withSample { vm, session in
            vm.newEditorTab(text: "SELECT * FROM orders")
            guard case .editor(let document)? = vm.activeTab else { throw DriverError.notConnected }
            document.run(.all, on: session)
            try await until { @MainActor in !document.isRunning }
            vm.openAlterTable(manyColumns)
            vm.openTool(.importCSV)
            vm.schemaCheck = .unchanged(since: Self.day)
            let (_, window) = try WorkspacePanes.openSmallestWindow(vm, showsAIPanel: showsAssistant)
            defer { close(window) }
            try await settle(window)
            @MainActor func splitView(in view: NSView) -> NSSplitView? {
                if let split = view as? NSSplitView { return split }
                for subview in view.subviews {
                    if let split = splitView(in: subview) { return split }
                }
                return nil
            }
            let columns = try #require(window.contentView.flatMap { splitView(in: $0) })
            let width = columns.arrangedSubviews[0].frame.width
            columns.setPosition(columns.bounds.width, ofDividerAt: 0)
            #expect(columns.arrangedSubviews[0].frame.width > width)
            for tab in vm.tabs {
                vm.focusTab(tab.id, inGroup: try #require(vm.groups.first).id)
                try await expectFit("widest-\(showsAssistant)-\(tab.systemImage)", window)
            }
        }
    }

    @Test(arguments: Layout.allCases)
    func eachSQLTabFits(layout: Layout) async throws {
        try await withSample { vm, session in
            var names: [String: String] = [:]
            @MainActor func open(_ name: String, _ text: String, _ act: @MainActor (EditorDocument) -> Void = { _ in }) async throws {
                vm.newEditorTab(text: text, title: name)
                guard case .editor(let document)? = vm.activeTab else { throw DriverError.notConnected }
                act(document)
                try await until { @MainActor in !document.isRunning }
                names[WorkspaceTab.editor(document).id] = name
            }
            try await open("editor", "SELECT 1;")
            try await open("results", "SELECT * FROM orders; SELECT * FROM customers") { $0.run(.all, on: session) }
            try await open("error", "SELECT nmae FROM customers") { $0.run(.all, on: session) }
            try await open("plan", "SELECT * FROM orders o JOIN customers c ON c.id = o.customer_id") {
                $0.explain(on: session, through: vm.planRouter)
            }
            let table = try #require(vm.objects.first { $0.name == "customers" })
            vm.select(table)
            guard case .table(let state)? = vm.activeTab else { throw DriverError.notConnected }
            try await until { @MainActor in state.canEdit && state.buffer.rowCount > 0 }
            state.stageEdit(row: 0, column: 1, text: "changed")
            #expect(state.pendingCount == 1)
            vm.openDiagram(of: table)
            vm.openAlterTable(manyColumns)
            // Asks for a confirmation, which the footer shows in a narrow pane.
            guard case .alterTable(let draft)? = vm.activeTab else { throw DriverError.notConnected }
            draft.design.columns.removeLast()
            vm.openMermaidDiagram(source: "graph TD; A-->B")
            vm.showObject(table, at: .overview)
            let view = try #require(vm.objects.first { $0.kind == .view })
            vm.showObject(view, at: .definition)
            let charted = try #require(vm.tabs.lazy.compactMap { tab -> EditorDocument? in
                guard case .editor(let document) = tab, document.title == "results" else { return nil }
                return document
            }.first)
            vm.openChart(of: try #require(charted.results.first), in: charted)
            // SQLite has no sessions and no users.
            for kind in WorkspaceToolKind.allCases where kind != .processes && kind != .users { vm.openTool(kind) }
            vm.openScreen("schemaBaseline")
            vm.openScreen("access-compare")
            for tab in vm.tabs {
                switch tab {
                case .table: names[tab.id] = "table"
                case .diagram: names[tab.id] = "diagram"
                case .alterTable: names[tab.id] = "alter"
                case .mermaidDiagram: names[tab.id] = "mermaid"
                case .object(let state): names[tab.id] = "object-\(state.section.rawValue)"
                case .chart: names[tab.id] = "chart"
                case .tool(let kind): names[tab.id] = "tool-\(kind.rawValue)"
                case .screen(let id): names[tab.id] = "tool-\(id)"
                default: break
                }
            }
            vm.schemaCheck = .unchanged(since: Self.day)
            // The banner of an open transaction takes room in most of them.
            #expect(await vm.transaction.begin(session: session))
            try await withLostTunnel(vm) { try await expectEachTabFits(vm, layout, names) }
        }
    }

    /// The longest notice scrolls, so that a pane keeps its place.
    @Test(arguments: Layout.allCases)
    func aNoticeOfEverythingThatWasLostFits(layout: Layout) async throws {
        try await withSample { vm, _ in
            vm.schemaCheck = .unchanged(since: Self.day)
            vm.newEditorTab(text: "SELECT 1;")
            let loss = SessionLoss(
                hadTransaction: true, settings: (1...40).map { "setting_number_\($0)" }, hadOtherState: true,
                commitUnanswered: true, databaseInDoubt: true
            )
            let names = Dictionary(uniqueKeysWithValues: vm.tabs.enumerated().map { ($1.id, "everything-lost-\($0)") })
            try await withLostTunnel(vm, loss) { try await expectEachTabFits(vm, layout, names) }
        }
    }

    /// The line above them is longest after a reading that failed, and it has
    /// a button then.
    @Test(arguments: Layout.allCases)
    func theScreensOfTheStoredSchemaFit(layout: Layout) async throws {
        try await withSample { vm, session in
            let reading = try await vm.metadataConnections.connection(for: session)
            await reading.close()
            await vm.harvestGraphNow()
            guard case .stopped = vm.schemaStatus.situation else {
                Issue.record("\(vm.schemaStatus)")
                return
            }
            #expect(vm.schemaStatus.hasCopy && vm.schemaStatus.actions == [.read])
            for kind in [WorkspaceToolKind.insights, .graphExplorer, .timeline] { vm.openTool(kind) }
            #expect(await vm.transaction.begin(session: session))
            var names: [String: String] = [:]
            for tab in vm.tabs {
                if case .tool(let kind) = tab { names[tab.id] = "failed-reading-\(kind.rawValue)" }
            }
            try await withLostTunnel(vm) { try await expectEachTabFits(vm, layout, names) }
        }
    }

    /// Names of tables are the longest thing that a finding shows.
    @Test(arguments: Layout.allCases)
    func findingsAboutLongNamesFit(layout: Layout) async throws {
        try await withSample { vm, session in
            for name in ["a", "b"].map({ "\($0)_\(FoundThings.longName)" }) {
                for sql in ["CREATE TABLE \(name) (code TEXT)", "CREATE INDEX i_\(name) ON \(name) (code)", "CREATE INDEX j_\(name) ON \(name) (code)"] {
                    for try await _ in session.connection.execute(sql) {}
                }
            }
            await vm.harvestGraphNow()
            let model = vm.findingsModel
            await model.load { try await vm.findings(isWhole: $0) }
            let found = try #require(model.report).items.map(\.finding)
            #expect(Set(found.map(\.check)).isSuperset(of: [.noPrimaryKey, .indexRepeated]))
            for finding in found {
                model.setOpen(.check(finding.check), true)
                model.setOpen(.finding(finding.id), true)
            }
            vm.openTool(.insights)
            try await expectEachTabFits(vm, layout, ["tool:insights": "long-findings"])
        }
    }

    /// PostgreSQL has what SQLite does not: sessions and users.
    @Test(arguments: Layout.allCases, [false, true])
    func theServerTabsFit(layout: Layout, showsPlan: Bool) async throws {
        let held = HeldStatement("INSERT import")
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .postgres, name: "Shop", database: "shop"),
            connection: connection,
            capabilities: Capabilities(transactions: true, schemas: true, explain: true, processList: true, userManagement: true),
            dialect: PostgresDialect(), driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.session = session
        vm.schemaCheck = .notChecked(.production)
        vm.accountConnections = UserAccessCatalog.connections(
            to: RecordedConnection(matching: .contains, replies: UserAccessCatalog.postgres), named: session.config.name
        )
        for kind in showsPlan ? [WorkspaceToolKind.processes] : [.processes, .users, .newTable] { vm.openTool(kind) }
        let listed = ProcessListStateTests.session(4242, query: Array(repeating: "SELECT pg_sleep(600)", count: 30).joined(separator: "\n"), progress: 40)
        let model = ProcessListModel(
            activity: PostgresDialect().activity, driver: .postgres,
            load: { _ in ServerActivityListing(sessions: [listed], access: ActivityAccess(login: "alice"), lockWaits: nil, connectionID: UUID()) },
            send: { _, _, _ in .sent }, openPlan: { target, _ in SessionPlanTests.plan(of: target, .success(.estimate(withoutValues: true))) },
            pause: { _ in try await Task.sleep(for: .seconds(3_600)) }
        )
        // The widest title of that menu.
        model.options.grouping = .application
        model.appear()
        await model.waitForLoad()
        model.selection = listed.key
        if showsPlan {
            model.showPlan(of: listed)
            await model.plan?.waitUntilShown()
            #expect(model.plan?.result.reading != nil)
        } else {
            // An earlier moment has a notice above the list as well.
            model.reload()
            await model.waitForLoad()
            model.show(try #require(model.history.moments.first))
            await model.waitForPast()
            #expect(model.selected != nil && model.past != nil)
        }
        vm.processes = model

        // Something waits for the connection, which a banner says.
        let running = Task {
            let options = TransactionScope.Options(recordHistory: false, work: .csvImport)
            _ = try await TransactionScope.run(on: session, options: options) { runner in
                try await runner.run("INSERT import")
                return (true, .commit)
            }
        }
        try await until { connection.statements.contains("INSERT import") }
        let waiting = Task { try await TransactionScope.run(["INSERT edit"], on: session) }
        defer {
            waiting.cancel()
            running.cancel()
            held.release()
        }
        try await until { session.gate.queuedCount == 1 }
        let names = ["tool:processes": showsPlan ? "plan" : "processes", "tool:users": "users", "tool:newTable": "newTable"]
        try await expectEachTabFits(vm, layout, names)
    }

    // MARK: Other databases

    @Test(arguments: [DataSourceKind.document, .vector, .search], Layout.allCases)
    func eachDocumentTabFits(kind: DataSourceKind, layout: Layout) async throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let driver = switch kind {
        case .document: DriverID.mongodb
        case .vector: DriverID.qdrant
        case .search: DriverID.elasticsearch
        }
        // Other suites register drivers under these names as well. The view
        // model looks it up before it waits for anything.
        switch kind {
        case .document: DataSourceRegistry.register(StubDocuments.self)
        case .vector: DataSourceRegistry.register(StubVectors.self)
        case .search: DataSourceRegistry.register(StubSearch.self)
        }
        await vm.connectDataSource(profile: ConnectionProfile(driverID: driver.rawValue, name: "shop"))
        defer { vm.disconnect() }
        let session = try #require(vm.dataSourceSession)

        vm.openCollection(CollectionRef(name: "books"))
        vm.newQueryTab()
        for case .collection(let state) in vm.tabs { await state.buffer.waitUntilFinished() }
        switch vm.activeTab {
        case .mongoShell(let state)?:
            vm.newQueryTab()
            state.text = "db.books.find({});\ndb.books.find({ a: 1 })"
            state.run(session: session, applyWrites: { await vm.applyDataSourceWrites($0) })
            try await until { @MainActor in !state.isRunning }
            #expect(state.results.count == 2)
        case .qdrantQuery(let state)?:
            state.mode = .form
            vm.newQueryTab()
            if case .qdrantQuery(let other)? = vm.activeTab { other.mode = .json }
        default: break
        }
        vm.openTool(.users)
        vm.openTool(.backup)
        vm.openTool(.history)
        if kind == .document {
            vm.openTool(.processes)
            let model = try #require(vm.processes)
            model.appear()
            await model.waitForLoad()
            model.selection = try #require(model.sessions.first).key
        }
        var names: [String: String] = [:]
        for (index, tab) in vm.tabs.enumerated() { names[tab.id] = "\(kind)-\(index)-\(tab.systemImage)" }
        try await withLostTunnel(vm) { try await expectEachTabFits(vm, layout, names) }
    }

    @Test(arguments: [false, true])
    func theRedisBrowserFits(showsAssistant: Bool) async throws {
        KeyValueRegistry.register(StubKeys.self)
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.connectKeyValue(profile: ConnectionProfile(driverID: StubKeys.id.rawValue, name: "cache"))
        defer { vm.disconnect() }
        try #require(vm.keyValueSession != nil)
        let workspace = try #require(vm.keyWorkspace)
        try await withLostTunnel(vm) {
            let (_, window) = try WorkspacePanes.openSmallestWindow(vm, showsAIPanel: showsAssistant)
            defer { close(window) }
            for part in [KeyValueWorkspace.Part.keys, .console, .server] {
                workspace.part = part
                try await expectFit("redis-\(part)-\(showsAssistant)", window, hasOnlyColumns: part != .keys)
            }
        }
    }

    // MARK: A tab in a window of its own

    @Test func aDetachedTabFitsItsWindow() async throws {
        try await withSample { vm, session in
            vm.newEditorTab(text: "SELECT nmae FROM customers")
            guard case .editor(let document)? = vm.activeTab else { throw DriverError.notConnected }
            document.run(.all, on: session)
            try await until { @MainActor in !document.isRunning }
            vm.openAlterTable(manyColumns)
            vm.select(try #require(vm.objects.first { $0.name == "customers" }))
            #expect(await vm.transaction.begin(session: session))
            for tab in vm.tabs {
                let window = WorkspacePanes.openWindow(
                    DetachedTabWindow(target: vm.detachedTarget(tab.id)), size: DetachedTabWindow.minimumSize
                )
                try await settle(window, DetachedTabWindow.minimumSize)
                try save("detached-\(tab.systemImage)", window)
                #expect(misfits(in: window).isEmpty, "\(tab.title): \(misfits(in: window))")
                close(window)
            }
        }
    }
}

// MARK: Servers that are not there

private actor StubConnection: DataSourceConnection {
    private struct Introspector: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    nonisolated let id = UUID()
    func listCollections() async throws -> [CollectionRef] { [CollectionRef(name: "books"), CollectionRef(name: "films")] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        AsyncThrowingStream {
            $0.yield(.items((0..<60).map { .object([("_id", .int(Int64($0))), ("title", .string("A book"))]) }))
            $0.yield(.complete(DataSourceStats(itemsReturned: 60, duration: .zero)))
            $0.finish()
        }
    }
    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult { DataSourceWriteResult(affectedCount: 1) }
    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { Introspector() }
    func ping() async -> Bool { true }
    func close() async {}
}

extension StubConnection: OperationMonitoring {
    nonisolated var serverSessionID: ServerSessionID? { ServerSessionID(1) }
    nonisolated func stopCommand(for id: ServerSessionID) -> String { "stop \(id.text)" }
    func stopOperation(_ id: ServerSessionID) async throws {}
    func operations(ownConnections: [ServerSessionID: OwnSessionRole], knownAccess: ActivityAccess?) async throws -> ActivitySnapshot {
        ActivitySnapshot(sessions: [OperationListTests.operation(4242)], access: ActivityAccess(missingViewPrivilege: "inprog"))
    }
}

private struct StubDocuments: DataSourceDriver {
    static let id = DriverID.mongodb, displayName = "MongoDB", kind = DataSourceKind.document
    static let capabilities = DataSourceCapabilities(write: true, userManagement: true)
    func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection { StubConnection() }
}

private struct StubVectors: DataSourceDriver {
    static let id = DriverID.qdrant, displayName = "Qdrant", kind = DataSourceKind.vector
    static let capabilities = DataSourceCapabilities(write: true, vectorSearch: true, userManagementInfo: true)
    func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection { StubConnection() }
}

private struct StubSearch: DataSourceDriver {
    static let id = DriverID.elasticsearch, displayName = "Elasticsearch", kind = DataSourceKind.search
    static let capabilities = DataSourceCapabilities(write: true, userManagementInfo: true)
    func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection { StubConnection() }
}

actor StubKeyConnection: KeyValueConnection {
    nonisolated let id = UUID()
    func selectDatabase(_ index: Int) async throws {}
    func scan(pattern: String, cursor: String?) async throws -> KeyValueScanPage {
        KeyValueScanPage(entries: (0..<60).map { KeyValueEntry(key: "session:\($0)", type: .string) }, nextCursor: "60")
    }
    func page(_ key: KeyValueBytes, after next: String?) async throws -> KeyValuePage { KeyValuePage(value: .string("value")) }
    func ttl(_ key: KeyValueBytes) async throws -> TimeInterval? { nil }
    func memoryUsage(of keys: [KeyValueBytes]) async throws -> [Int?] { keys.map { _ in nil } }
    func openChannel(database: Int, timeLimit: Duration?) async throws -> any KeyValueChannel { throw KeyValueConnectionError.lost }
    func write(_ change: KeyValueChangeSet) async throws {}
    nonisolated func cancelCurrentQuery() {}
    func ping() async -> Bool { true }
    func close() async {}
}

struct StubKeys: KeyValueDriver {
    static let id = DriverID.redis, displayName = "Redis"
    static let capabilities = KeyValueCapabilities(write: true, ttl: true, numberedDatabases: true)
    func connect(_ config: ConnectionConfig) async throws -> any KeyValueConnection { StubKeyConnection() }
}
