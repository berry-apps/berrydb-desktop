import AppKit
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryStore
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryDiagram
@testable import BerryGraph
@testable import BerryUI

/// Every state of the diagram tab, for a person to look at.
@MainActor
@Suite("Diagram pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct DiagramPictures {
    typealias Server = DiagramServer

    private static let narrow = CGSize(width: 700, height: 460)

    private func state(_ server: Server, of table: String, driver: DriverID = .postgres) -> DiagramTabState {
        let loader = DiagramLoader(
            .table(Server.object(table)), session: server.session(driver: driver), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
        )
        let state = DiagramTabState(loader: loader, database: "shop", driver: driver, pasteboard: .withUniqueName())
        state.load()
        return state
    }

    private func finish(_ state: DiagramTabState) async throws {
        try await within { while await state.reading == nil { try await Task.sleep(for: .milliseconds(5)) } }
    }

    private func write(
        _ state: DiagramTabState, _ name: String, size: CGSize = narrow, objects: [SchemaObject] = [], isProduction: Bool = false,
        isConnectionLost: Bool = false, looks: [ViewSnapshot.Look] = ViewSnapshot.Look.allCases, prepare: (NSView) async throws -> Void = { _ in },
        onKeep: ((String) -> Void)? = nil
    ) async throws {
        try await ViewSnapshot.write(
            name, size: size, looks: looks, settle: .milliseconds(400), prepare: prepare,
            DiagramTabView(
                state: state, objects: objects, isConnectionLost: isConnectionLost, onKeep: onKeep, onTable: { _, _ in }
            )
            .environment(\.connectionEnvironment, isProduction ? .production : nil)
        )
    }

    /// Opens the sample database as the menu does.
    private func withSample(_ body: (WorkspaceViewModel) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DiagramPictures-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.openSampleDatabase(dataDirectory: folder)
        try await body(vm)
        vm.disconnect()
    }

    private func diagram(of name: String, in vm: WorkspaceViewModel) async throws -> DiagramTabState {
        vm.openDiagram(of: try #require(vm.objects.first { $0.name == name }))
        guard case .diagram(let state)? = vm.activeTab else { throw DriverError.notConnected }
        try await finish(state)
        return state
    }

    /// What is planned on the diagram and in its list, what holds it back,
    /// the three forms, the review, and a connection that is read-only.
    @Test func planned() async throws {
        try await withSample { vm in
            let state = try await diagram(of: "orders", in: vm)
            let edits = vm.plannedSchema(in: state.subject.catalog)
            func id(_ name: String) -> DiagramNodeID { DiagramNodeID(TableRef(name: name)) }
            @MainActor func write(_ name: String, size: CGSize = CGSize(width: 1100, height: 620)) async throws {
                state.show(vm.plan(for: state))
                try await ViewSnapshot.write(name, size: size, settle: .milliseconds(700), WorkspaceDiagramTab(viewModel: vm, state: state))
            }
            await vm.plan(.newTable, on: state)?.value
            guard case .table(let table)? = state.schemaForm else { Issue.record("no form"); return }
            table.design.name = "invoices"
            try await ViewSnapshot.write("diagram-form-table", size: CGSize(width: 460, height: 260), SchemaFormSheet(form: .table(table)))
            state.schemaForm = nil
            await vm.plan(.addColumn(id("orders")), on: state)?.value
            guard case .column(let column)? = state.schemaForm else { Issue.record("no form"); return }
            column.column.name = "note"
            try await ViewSnapshot.write("diagram-form-column", size: CGSize(width: 460, height: 360), SchemaFormSheet(form: .column(column)))
            column.save()
            state.schemaForm = nil
            await vm.plan(.addKey(from: id("orders"), column: "note", to: id("customers"), referencedColumn: "id"), on: state)?.value
            guard case .key(let key)? = state.schemaForm else { Issue.record("no form"); return }
            await key.loadParent()
            try await ViewSnapshot.write("diagram-form-key", size: CGSize(width: 460, height: 380), SchemaFormSheet(form: .key(key)))
            state.schemaForm = nil
            try await write("diagram-planned")
            try await write("diagram-planned-narrow", size: CGSize(width: 700, height: 520))
            await vm.reviewPlannedSchema(on: state)
            let review = try #require(state.schemaReview, "\(edits.failure ?? "no review")")
            try await ViewSnapshot.write("diagram-planned-review", size: CGSize(width: 720, height: 520), ReviewChangesSheet(model: review))
            state.schemaReview = nil
            try await partialFailure(in: vm)
            let refused = DiagramSchemaEditing(perform: { _ in }, refusal: ReadOnlyText.reason, steps: DiagramUndo(state: state, edits: nil))
            try await ViewSnapshot.write(
                "diagram-read-only", size: CGSize(width: 1100, height: 620), settle: .milliseconds(400),
                DiagramTabView(state: state, objects: vm.objects, isConnectionLost: false, schema: refused, onTable: { _, _ in })
            )

            await vm.plan(.removeTable(id("customers")), on: state)?.value
            try await write("diagram-planned-removal")
            if let draft = edits.drafts.first(where: { edits.dropped.contains($0.id) }) {
                try await ViewSnapshot.write("designer-planned-removal", size: CGSize(width: 900, height: 620), AlterTableTabView(viewModel: vm, draft: draft, onClose: {}))
            }
            if let draft = edits.drafts.first(where: { $0.design.name == "orders" }) {
                edits.conflicts = [SchemaConflict(
                    id: draft.id, name: "orders",
                    kind: .changed([DesignEdit(subject: .column(UUID()), kind: .added, name: "theirs")]), current: draft.original
                )]
            }
            try await write("diagram-planned-conflict")
        }
    }

    /// The review after its first statement stayed applied and the second was
    /// refused, with the tables read again and without. The statements
    /// and the run are made up: SQLite, which the sample is, undoes everything.
    private func partialFailure(in vm: WorkspaceViewModel) async throws {
        let session = try #require(vm.session)
        let statements = [
            PlannedStatement(sql: "ALTER TABLE `orders` ADD COLUMN `note` TEXT"),
            PlannedStatement(sql: "ALTER TABLE `orders` ADD CONSTRAINT `orders_note_fkey` FOREIGN KEY (`note`) REFERENCES `customers` (`id`)"),
        ]
        let failure = PartialApplyError(
            applied: [statements[0].sql], failedStatement: statements[1].sql, notRun: [], total: 2,
            failedAt: StatementFailure(index: 1, line: nil, error: DriverError.queryFailed(message: "Duplicate column name 'note'", code: 1060)),
            failedMayBeApplied: false
        )
        let outcomes = [
            ("diagram-planned-partial", PlanAfterRun()),
            ("diagram-planned-partial-unread", PlanAfterRun(givenUp: ["orders"], isUnread: true)),
        ]
        for (name, after) in outcomes {
            let review = ReviewChangesSheetModel(
                statements: statements, changesSchema: true, session: session, fileName: "schema changes",
                partialNote: { after.note(isPartial: true) }, keepsPart: { true }
            ) { _ in writeFailureMessage(failure, namingTheRest: true) }
            await review.commit()?.value
            try await ViewSnapshot.write(name, size: CGSize(width: 720, height: 560), ReviewChangesSheet(model: review))
        }
    }

    /// The list beside the diagram, what a search marks, a path and the map.
    @Test func finding() async throws {
        try await withSample { vm in
            func write(_ state: DiagramTabState, _ name: String, size: CGSize = CGSize(width: 1000, height: 560)) async throws {
                try await ViewSnapshot.write(
                    name, size: size, settle: .milliseconds(700),
                    DiagramTabView(state: state, objects: vm.objects, isConnectionLost: false, onTable: { _, _ in })
                )
            }
            let state = try await diagram(of: "orders", in: vm)
            let orders = DiagramNodeID(TableRef(name: "orders"))
            state.finder.open()
            state.finder.expanded = [orders]
            state.finder.showsAbsent = true
            state.selection = .table(orders)
            try await write(state, "find-list")
            state.selection = nil
            state.finder.typed = "city"
            try await write(state, "find-search")
            try await write(state, "find-search-narrow", size: CGSize(width: 560, height: 420))
            state.finder.choosePathEnd(from: orders)
            try await write(state, "find-path-end")
            state.finder.close()
            state.showPath(from: orders, to: TableRef(name: "categories"))
            try await Server.wait { state.path != nil && state.canChange }
            try await write(state, "find-path")
            state.load(state.subject, without: ["nowhere", "product_revenue"])
            try await Server.wait { state.canChange }
            try await write(state, "find-names", size: Self.narrow)
        }
        let large = DiagramTabState(
            loader: DiagramLoader(
                .schema("public", name: "public", catalog: nil), session: Server.large(tables: 150).session(),
                reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
            ),
            database: "shop", driver: .postgres, pasteboard: .withUniqueName()
        )
        large.load()
        try await finish(large)
        try await write(large, "find-overview", size: CGSize(width: 1000, height: 560))
    }

    /// The shop without a key: what is likely, one line selected, far away,
    /// nothing found, and the pictures that leave the app.
    @Test func likely() async throws {
        let join = DiagramJoin(
            .init(table: TableRef(database: "public", name: "order_items"), column: "order_id"),
            .init(table: TableRef(database: "public", name: "orders"), column: "id")
        )
        let joins: [Set<DiagramJoin>: [Int]] = [[join]: Array(0..<14)]
        func tab(_ tables: [TableDetail], _ keys: [ForeignKeyConstraint], logs: Bool = true) async throws -> DiagramTabState {
            let loader = DiagramLoader(
                .schema("public", name: "public", catalog: nil), session: Server(tables: tables, keys: keys).session(),
                reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
            )
            let state = DiagramTabState(
                loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName(), joinReader: { Server.joinReader(logs ? joins : nil) }
            )
            state.load()
            try await Server.wait { state.canChange }
            state.toggleLikely()
            try await Server.wait { state.showsLikely && state.canChange }
            return state
        }
        try await ViewSnapshot.write("legend", size: CGSize(width: 340, height: 420), DiagramLegend())
        let state = try await tab(Server.shopTables, Array(Server.shopKeys.prefix(2)))
        try await write(state, "likely", size: CGSize(width: 1000, height: 460))
        try await write(state, "likely-narrow", size: CGSize(width: 480, height: 420))
        let guess = try #require(state.reading?.model.guesses.first)
        try await write(state, "likely-selected") { view in
            @MainActor func find(_ view: NSView) -> DiagramCanvasView? {
                if let canvas = view as? DiagramCanvasView { return canvas }
                for inner in view.subviews { if let canvas = find(inner) { return canvas } }
                return nil
            }
            find(view)?.go(to: .keys([guess.id]))
        }
        state.viewport = DiagramViewport(zoom: 0.25, center: CGPoint(x: 300, y: 150))
        try await write(state, "likely-far")
        try await write(try await tab(Server.shopTables, [], logs: false), "likely-without-history")
        try await write(try await tab([Server.table("a", columns: ["id"]), Server.table("b", columns: ["id"])], []), "likely-none")
        let picture = try #require(state.drawing?.picture)
        if let folder = ViewSnapshot.folder {
            try picture.copy().png?.write(to: folder.appendingPathComponent("likely-file.png"))
            try picture.copy().pdf?.write(to: folder.appendingPathComponent("likely-file.pdf"))
            try Data((picture.svg() ?? "").utf8).write(to: folder.appendingPathComponent("likely-file.svg"))
        }
    }

    /// The panel of a dashed line: before the rows were read, with what was
    /// counted, confirmed, and beside a decision that has lost its target. Then
    /// with a check of the rows in it.
    @Test func relationships() async throws {
        let stand = ReadingStand()
        let (customers, orders) = (TableRef(database: "shop", name: "customers"), TableRef(database: "shop", name: "orders"))
        let join = DiagramJoin(.init(table: orders, column: "customer"), .init(table: customers, column: "id"))
        let joins: [Set<DiagramJoin>: [Int]] = [[join]: Array(0..<14)]
        let tables = [Server.table("customers", schema: "shop", columns: ["id"]), Server.table("orders", schema: "shop", columns: ["id", "customer"])]
        @MainActor func tab(_ entries: [SchemaAnnotation]) async throws -> (DiagramTabState, RelationshipRowsModel, DiagramRelationship) {
            let decisions = DiagramDecisions(
                decisions: RelationshipDecisions(entries, engine: .postgres, collation: nil), schema: FoundThings.shop, engine: .postgres
            )
            let rows = RelationshipRowsModel(
                canRead: { true }, newReading: { reading, _ in stand.model(of: reading.table, reading.measures) }, dialect: { TestSQLDialect() }
            )
            let loader = DiagramLoader(
                .schema("shop", name: "shop", catalog: nil), session: Server(tables: tables, keys: []).session(),
                reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
            )
            let state = DiagramTabState(
                loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName(),
                relationships: DiagramRelationships(
                    editor: FindingAnswerEditor(work: FindingAnswerEditor.Work()), rows: rows, revision: { 0 }, read: { _ in decisions },
                    readRows: { place, schema in place.rows(in: schema) }
                ),
                joinReader: { Server.joinReader(joins) }
            )
            state.load()
            try await Server.wait { state.canChange }
            state.toggleLikely()
            try await Server.wait { state.showsLikely && state.canChange }
            let line = try #require(state.reading?.model.guesses.first)
            state.selection = .keys([line.id])
            return (state, rows, line)
        }
        @MainActor func picture(_ state: DiagramTabState, _ name: String) async throws {
            try await self.write(state, name, size: CGSize(width: 1000, height: 560))
            try await self.write(state, name + "-narrow", size: CGSize(width: 480, height: 560))
        }
        @MainActor func write(_ name: String, _ entries: [SchemaAnnotation] = [], isMeasured: Bool = false) async throws {
            let (state, rows, line) = try await tab(entries), subject = try #require(RelationshipSubject(line.constraint))
            if isMeasured {
                rows.known.note(
                    RelationshipCheck(
                        key: line.constraint, rows: 9_120, empty: 210, withoutParent: 3, declaration: .notDeclared,
                        evidence: Evidence(count: .exact, source: .query, readAt: ReadingStand.day, rowsRead: 9_120)
                    ),
                    of: subject
                )
            }
            try await picture(state, name)
        }
        let confirmed = FoundThings.decision("orders", "customer", "customers", confirmed: true)
        try await write("relationship")
        try await write("relationship-measured", isMeasured: true)
        try await write("relationship-confirmed", [confirmed])
        try await write("relationship-confirmed-measured", [confirmed], isMeasured: true)
        try await write("relationship-unsettled", [FoundThings.decision("orders", "customer", "clients", confirmed: true)])

        let (state, rows, line) = try await tab([]), subject = try #require(RelationshipSubject(line.constraint))
        let place = RelationshipPlace.columns(subject)
        rows.openCheck(place, try #require(place.rows(in: FoundThings.shop)))
        let reading = try #require(rows.open?.reading)
        reading.load()
        await reading.settle()
        try await picture(state, "relationship-check-panel")
        reading.start()
        stand.give(ReadingStand.check(reading.reading, rows: 640_000, withoutParent: 2))
        try await until { await reading.result != nil }
        try await picture(state, "relationship-check-running")
        stand.give(ReadingStand.check(reading.reading, rows: 1_290_412, withoutParent: 3, .finished))
        await reading.settle()
        try await picture(state, "relationship-check-finished")
    }

    /// A diagram that is kept, with areas and notes, and what is said of it.
    @Test func kept() async throws {
        try await withSample { vm in
            let opened = try await diagram(of: "orders", in: vm)
            try await Server.wait { opened.canKeep }
            try await write(opened, "keep", size: CGSize(width: 1000, height: 460), onKeep: { _ in })
            opened.keepingHint = true
            try await write(opened, "keep-hint", size: Self.narrow, onKeep: { _ in })
            try await write(opened, "keep-hint-narrow", size: CGSize(width: 480, height: 420), onKeep: { _ in })
            vm.keepDiagram(opened, named: "Orders and shipping")
            guard case .diagram(let state)? = vm.activeTab else { throw DriverError.notConnected }
            try await Server.wait { state.canEdit }
            @MainActor func change(_ body: () -> Void) async throws {
                body()
                try await Server.wait { state.unshown == nil }
            }
            func id(_ name: String) -> DiagramNodeID { DiagramNodeID(TableRef(name: name)) }
            let names = state.reading?.model.tables.map(\.ref.name) ?? []
            let (orders, other) = (id("orders"), id(try #require(names.first { $0 != "orders" })))
            try await change { state.edit { board in
                board.add(.init(title: "Sales", color: 0, tables: [orders]))
                board.add(.init(title: "People", color: 4, tables: [other]))
            } }
            try await change { state.put(.init(
                text: "**Closed** orders are archived *yearly*, see [runbook](https://example.com/archive).\n- `status` = 9\n- kept 10 years",
                table: orders, place: CGPoint(x: 0, y: -150)
            )) }
            try await write(state, "kept", size: CGSize(width: 1000, height: 600))
            try await write(state, "kept-narrow", size: CGSize(width: 480, height: 420))
            state.viewport = DiagramViewport(zoom: 0.25, center: CGPoint(x: 400, y: 300))
            try await write(state, "kept-far")
            state.viewport = nil
            state.compare(with: vm.objects.filter { !$0.name.hasPrefix("product") && $0.name != "categories" })
            try await write(state, "kept-new-tables", objects: vm.objects)
            state.document.isDeleted = true
            try await write(state, "kept-deleted", size: CGSize(width: 1000, height: 460), onKeep: { _ in })
            try await write(state, "kept-deleted-narrow", size: CGSize(width: 480, height: 420), onKeep: { _ in })
            state.document.isDeleted = false
            if let folder = ViewSnapshot.folder, let picture = state.drawing?.picture {
                try picture.copy().png?.write(to: folder.appendingPathComponent("kept-file.png"))
                try Data((picture.svg() ?? "").utf8).write(to: folder.appendingPathComponent("kept-file.svg"))
            }
            let note = try #require(state.board?.notes.first), area = try #require(state.board?.areas.first)
            try await ViewSnapshot.write("kept-note", size: CGSize(width: 360, height: 290), DiagramDraftSheet(state: state, draft: .note(note)))
            try await ViewSnapshot.write("kept-group", size: CGSize(width: 360, height: 190), DiagramDraftSheet(state: state, draft: .area(area)))
            vm.duplicateDiagram(try #require(vm.savedDiagrams.first))
            try await ViewSnapshot.write("kept-sidebar", size: CGSize(width: 260, height: 80), VStack(spacing: 1) { SavedDiagramRows(viewModel: vm) }.padding(8))
            let left = try #require(state.kept())
            let subject = DiagramSubject.saved(UUID(), left.refs, name: "Orders and shipping", catalog: nil)
            let elsewhere = DiagramTabState(loader: try #require(vm.makeDiagramLoader(for: subject)), database: left.database, driver: .sqlite)
            elsewhere.open(DiagramDocument(id: UUID(), name: "Orders and shipping", kept: left) { _ in true }, connectedTo: "archive.sqlite")
            elsewhere.load()
            try await finish(elsewhere)
            try await write(elsewhere, "kept-other-database")
        }
    }

    /// The choices below the save panel, for each thing they can say.
    @Test func exportDialog() async throws {
        try await withSample { vm in
            let state = try await diagram(of: "orders", in: vm)
            let drawing = try #require(state.drawing), reading = try #require(state.reading)
            state.selection = .table(try #require(reading.model.tables.first { $0.ref.name == "customers" }).id)
            var contents: [DiagramFileContent] = []
            let suite = "DiagramPictures-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let exporter = DiagramExporter(defaults: defaults) { options, _ in
                contents = options.contents
                return nil
            }
            let asking = DiagramTabState(loader: state.loader, database: "", driver: .sqlite, exporter: exporter)
            asking.load()
            try await finish(asking)
            asking.selection = state.selection
            asking.export()
            try await Server.wait { !contents.isEmpty }

            @MainActor func write(_ name: String, _ contents: [DiagramFileContent], _ choose: (DiagramExportOptions) -> Void) async throws {
                let options = DiagramExportOptions(contents, defaults: defaults)
                choose(options)
                try await ViewSnapshot.write(
                    "export-\(name)", size: CGSize(width: DiagramExportChoices.width, height: 190), settle: .milliseconds(200),
                    DiagramExportChoices(options: options) { _ in }
                )
            }
            for format in contents[0].formats { try await write(format.rawValue, contents) { $0.format = format } }
            let large = DiagramFileContent(
                title: "", picture: DiagramPicture(size: CGSize(width: 60_000, height: 9_000)) { _, _ in }, texts: contents[0].texts
            )
            try await write("too-large", [large]) { $0.scale = 3 }

            let losses = TextLoss.Kind.allCases.map { TextLoss(kind: $0, subjects: ["orders", "customers"]) }
            let lossy = DiagramFileContent(picture: contents[0].picture, texts: [.mermaid: WrittenDiagram(text: "", losses: losses)])
            try await write("every-loss", [lossy]) { $0.format = .mermaid }
            let parents = (1...9).map { TableRef(name: "referenced_table_\($0)") }
            let incomplete = DiagramFileContent(picture: contents[0].picture, statements: contents[0].statements, missingParents: parents)
            try await write("many-parents", [incomplete]) { $0.format = .sql }

            // The files, to be looked at beside the tab.
            guard let folder = ViewSnapshot.folder else { return }
            for format in contents[0].formats where format != .sql {
                try contents[0].data(as: format, scale: 2).write(to: folder.appendingPathComponent("orders.\(format.fileExtension)"))
            }
            #expect(drawing.picture.size == contents[0].picture.size)
        }
    }

    @Test func sampleDatabase() async throws {
        try await withSample { vm in
            let orders = try await diagram(of: "orders", in: vm)
            try await write(orders, "orders", size: CGSize(width: 1_000, height: 640))
            try await write(orders, "orders-700")
            try await write(orders, "orders-production", isProduction: true)
            try await write(try await diagram(of: "products", in: vm), "products", size: CGSize(width: 1_000, height: 640))
            try await write(try await diagram(of: "categories", in: vm), "categories")

            vm.select(try #require(vm.objects.first { $0.name == "orders" }))
            guard case .table(let table)? = vm.activeTab else { return }
            try await Task.sleep(for: .milliseconds(500))
            for width in [700.0, 1_000] {
                try await ViewSnapshot.write(
                    "table-tab-\(Int(width))", size: CGSize(width: width, height: 300), settle: .milliseconds(400),
                    TableTabView(state: table, session: vm.session, confirmReread: { $0() })
                )
            }
        }
    }

    /// The picture is for paper also when the app is dark.
    @Test func copiedPicture() async throws {
        try await withSample { vm in
            let orders = try #require(vm.objects.first { $0.name == "orders" })
            let loader = try #require(vm.makeDiagramLoader(for: .table(orders)))
            let pasteboard = NSPasteboard.withUniqueName()
            let state = DiagramTabState(loader: loader, database: "Sample", driver: .sqlite, pasteboard: pasteboard)
            state.load()
            try await finish(state)
            try await write(state, "copied-message", looks: [.dark]) { _ in
                state.copy(as: .picture)
                try await within { while await state.message == nil { try await Task.sleep(for: .milliseconds(5)) } }
            }
            let folder = try #require(ViewSnapshot.folder)
            try #require(pasteboard.data(forType: .png)).write(to: folder.appendingPathComponent("copied.png"))
        }
    }

    /// The texts are saved too, to be pasted somewhere.
    @Test func copiedTexts() async throws {
        let folder = try #require(ViewSnapshot.folder)
        try await withSample { vm in
            for (name, state) in [("orders", try await diagram(of: "orders", in: vm)), ("hub", state(Server.hub(children: 300), of: "hub"))] {
                try await finish(state)
                // 320 is the narrowest pane.
                for (format, width) in [(DiagramCopyFormat.mermaid, 700.0), (.mermaid, 320), (.dbml, 700)] {
                    try await write(state, "copied-\(name)-\(format)-\(Int(width))", size: CGSize(width: width, height: 460)) { _ in
                        state.copy(as: format)
                        try await within { while await state.message == nil { try await Task.sleep(for: .milliseconds(5)) } }
                    }
                }
                let reading = try #require(state.reading)
                try MermaidWriter.text(of: reading.model, detail: .keys, expanded: [reading.root!], omittedTableCount: reading.omittedTableCount).text
                    .write(to: folder.appendingPathComponent("\(name).mmd"), atomically: true, encoding: .utf8)
            }
        }
    }

    /// What a person sees who points, clicks and opens cards.
    @Test func reading() async throws {
        let large = CGSize(width: 1_000, height: 640)
        func canvas(_ view: NSView) throws -> DiagramCanvasView { try #require(Self.scrollView(in: view)).canvas }
        /// Points at the line of the key that has this column.
        func point(at column: String, of table: String, on state: DiagramTabState) -> (NSView) async throws -> Void {
            { view in
                let drawing = try #require(state.drawing)
                let key = try #require(drawing.model.relationships.first {
                    $0.constraint.source.name == table && $0.constraint.pairs[0].column == column
                })
                let line = try #require(drawing.scene.links[key.id]?.line?.marks.first { if case .child = $0.kind { true } else { false } })
                try canvas(view).point(at: CGPoint(x: line.point.x + 8 * line.direction, y: line.point.y))
                try await Task.sleep(for: .milliseconds(900))
            }
        }
        try await withSample { vm in
            let orders = try await diagram(of: "orders", in: vm)
            for (name, size) in [("", large), ("-700", Self.narrow), ("-320", CGSize(width: 320, height: 460))] {
                try await write(orders, "point-line-sqlite" + name, size: size, prepare: point(at: "order_id", of: "order_items", on: orders))
            }
            let id = try #require(orders.drawing?.root)
            let customers = try #require(orders.reading?.model.tables.first { $0.ref.name == "customers" }).id
            let frame = try #require(orders.drawing?.frame(of: id))
            for (name, y) in [("card", 10.0), ("shared", 43.0)] {
                try await write(orders, "point-" + name, size: large) { view in
                    try canvas(view).point(at: CGPoint(x: frame.minX + 60, y: frame.minY + y))
                    try await Task.sleep(for: .milliseconds(900))
                }
            }
            for (name, target) in [("root", DiagramTarget.table(id)), ("customers", .table(customers))] {
                try await write(orders, "selected-" + name, size: large) { try canvas($0).select(target) }
                orders.selection = nil
            }
            // With the arrow keys, onto the line to a parent.
            for (name, size) in [("", large), ("-320", CGSize(width: 320, height: 460))] {
                try await write(orders, "followed-line" + name, size: size) { view in
                    let canvas = try canvas(view)
                    canvas.select(nil)
                    for (key, modifiers) in [(NSEvent.SpecialKey.downArrow, NSEvent.ModifierFlags()), (.leftArrow, .option), (.downArrow, [])] {
                        canvas.keyDown(with: try DiagramKeyboardTests.event(key, modifiers, in: try #require(canvas.window)))
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
                orders.selection = nil
            }
            let shown = orders.drawing?.id
            orders.toggleColumns(of: customers)
            try await within { while await orders.drawing?.id == shown { try await Task.sleep(for: .milliseconds(5)) } }
            try await write(orders, "opened-customers", size: large)
        }
        let server = Server(tables: Server.shopTables, keys: Server.shopKeys.map { key in
            ForeignKeyConstraint(
                source: key.source, target: key.target, name: key.name, ordinal: 0, pairs: key.pairs, onDelete: .cascade,
                isEnforced: key.source.name != "addresses", isValidated: true
            )
        })
        let shop = state(server, of: "orders")
        try await finish(shop)
        try await write(shop, "point-line-postgres", prepare: point(at: "order_id", of: "order_items", on: shop))
        try await write(shop, "point-not-enforced", prepare: point(at: "customer_id", of: "addresses", on: shop))
    }

    /// A person opens a whole schema: the sample database, and larger ones.
    @Test func schemas() async throws {
        let large = CGSize(width: 1_000, height: 640)
        func open(_ server: Server, driver: DriverID = .postgres) -> DiagramTabState {
            let loader = DiagramLoader(
                .schema("public", name: "public", catalog: nil), session: server.session(driver: driver),
                reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
            )
            let state = DiagramTabState(loader: loader, database: "shop", driver: driver, pasteboard: .withUniqueName())
            state.load()
            return state
        }
        func openGroup(_ id: DiagramNodeID, of state: DiagramTabState, _ server: Server) async throws -> DiagramTabState {
            let loader = DiagramLoader(try #require(state.group(id)), session: server.session(driver: .postgres), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600)))
            let group = DiagramTabState(loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName())
            group.load()
            try await finish(group)
            return group
        }
        try await withSample { vm in
            vm.openDiagram(try #require(vm.diagramSchema))
            guard case .diagram(let state)? = vm.activeTab else { return }
            try await finish(state)
            try await write(state, "schema-sample", size: large)
        }
        for count in [30, 60, 120, 200, 2_000] {
            let server = Server.large(tables: count)
            let state = open(server)
            try await finish(state)
            try await write(state, "schema-\(count)", size: large)
            guard count < 2_000 else {
                try await write(state, "groups-search", size: large, prepare: { view in
                    try ViewSnapshot.editor(in: view).insertText("bill", replacementRange: NSRange(location: 0, length: 0))
                    try await Task.sleep(for: .milliseconds(400))
                })
                try await write(state, "groups-point", size: large, prepare: { view in
                    let canvas = try #require(Self.scrollView(in: view)).canvas
                    let key = try #require(state.reading?.model.relationships.first).id
                    let line = try #require(state.drawing?.scene.place(ofKey: key)).start
                    canvas.point(at: CGPoint(x: line.x - 6, y: line.y))
                    try await Task.sleep(for: .milliseconds(900))
                })
                try await write(state, "groups-search-320", size: CGSize(width: 320, height: 400), prepare: { view in
                    try ViewSnapshot.editor(in: view).insertText("bill", replacementRange: NSRange(location: 0, length: 0))
                    try await Task.sleep(for: .milliseconds(400))
                })
                try await write(state, "groups-point-card", size: large, prepare: { view in
                    let card = try #require(state.drawing?.cards.first).frame
                    try #require(Self.scrollView(in: view)).canvas.point(at: CGPoint(x: card.midX, y: card.midY))
                    try await Task.sleep(for: .milliseconds(900))
                })
                let groups = try #require(state.reading?.model.tables)
                try await write(try await openGroup(try #require(groups.last).id, of: state, server), "groups-other", size: large)
                continue
            }
            try await write(state, "schema-\(count)-fit", size: large, looks: [.light]) { try #require(Self.scrollView(in: $0)).zoomToFit() }
        }
        let names = (0..<256).map { "orders_\(1_000 + $0)" } + ["billing", "catalog", "log"].flatMap { area in (0..<12).map { "\(area)_\($0)" } }
        let withoutKeys = open(Server(tables: names.map { Server.table($0, columns: ["id"]) }, keys: []), driver: .mysql)
        try await finish(withoutKeys)
        try await write(withoutKeys, "groups-no-keys", size: large)
        for (name, server) in [("no-keys", Server(tables: Server.shopTables, keys: [])), ("empty", Server(tables: [], keys: []))] {
            let state = open(server)
            try await finish(state)
            try await write(state, "schema-" + name, size: large)
        }
        let slow = Server.large(tables: 120)
        slow.ignore([.inScope])
        let state = open(slow)
        try await write(state, "schema-reading", size: large) { _ in try await Task.sleep(for: .milliseconds(1_300)) }
        state.loader.stop()
        try await finish(state)
        try await write(state, "schema-stopped", size: large, looks: [.light])
        slow.answer()

        let portions = Server.large(tables: 120)
        portions.ignore([.details])
        let second = open(portions)
        await portions.waitUntilIgnoring()
        portions.answerWaiting()
        await portions.waitUntilIgnoring()
        try await write(second, "schema-portion", size: large) { _ in try await Task.sleep(for: .milliseconds(1_300)) }
        second.loader.stop()
        portions.answer()
    }

    /// Before and after tables were added and taken off.
    @Test func changedDiagram() async throws {
        let large = CGSize(width: 1_000, height: 640)
        func change(_ state: DiagramTabState, _ body: () -> Void) async throws {
            let shown = state.drawing?.id
            body()
            try await within { while await state.drawing?.id == shown { try await Task.sleep(for: .milliseconds(5)) } }
        }
        func id(_ name: String, in state: DiagramTabState) throws -> DiagramNodeID {
            try #require(state.reading?.model.tables.first { $0.ref.name == name }).id
        }
        func canvas(_ view: NSView) throws -> DiagramCanvasView { try #require(Self.scrollView(in: view)).canvas }
        try await withSample { vm in
            let orders = try await diagram(of: "orders", in: vm)
            let items = try id("order_items", in: orders)
            try await write(orders, "add-point", size: large) { view in
                let (canvas, end) = (try canvas(view), try #require(orders.drawing?.scene.openEnds(of: items).first).area)
                canvas.point(at: CGPoint(x: end.midX, y: end.midY))
                try await Task.sleep(for: .milliseconds(900))
            }
            for (step, addition) in [
                ("parent", DiagramAddition.tables([TableRef(name: "products")], nextTo: items)), ("children", .children(of: try id("customers", in: orders))),
            ] {
                try await write(orders, "add-" + step, size: large, looks: [.light]) { view in
                    try await change(orders) { orders.add(addition) }
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(400))
                }
                orders.selection = nil
                try await write(orders, "add-" + step + "-then", size: large)
            }
            let customers = try id("customers", in: orders)
            try await change(orders) { orders.remove(customers) }
            try await write(orders, "removed", size: large)
            try await change(orders) { orders.add(.takenOff) }
            try await write(orders, "put-back", size: large, looks: [.light])
            try await change(orders) { orders.remove(customers) }
            try await write(orders, "removed-320", size: CGSize(width: 320, height: 460), looks: [.light])
        }
        let hub = state(Server.hub(children: 300), of: "hub")
        try await finish(hub)
        try await change(hub) { hub.add(.children(of: hub.reading!.root!)) }
        try await write(hub, "add-forty-more")
        try await write(hub, "add-forty-more-all", looks: [.light]) { try #require(Self.scrollView(in: $0)).zoomToFit() }
    }

    @Test func manyNeighbours() async throws {
        for count in [20, 300] {
            let state = state(Server.hub(children: count), of: "hub")
            try await finish(state)
            try await write(state, "neighbours-\(count)")
            state.viewport = nil
            try await write(state, "neighbours-\(count)-all") { view in
                try #require(Self.scrollView(in: view)).zoomToFit()
            }
            state.viewport = nil
        }
    }

    private static func scrollView(in view: NSView) -> DiagramScrollView? {
        if let scroll = view as? DiagramScrollView { return scroll }
        for inner in view.subviews { if let scroll = scrollView(in: inner) { return scroll } }
        return nil
    }

    @Test func unusualTables() async throws {
        let alone = DiagramServer(tables: [Server.table("settings", columns: ["id", "key", "value", "updated_at"])], keys: [])
        for (driver, name) in [(DriverID.postgres, "no-keys"), (.mysql, "no-keys-mysql")] {
            let state = state(alone, of: "settings", driver: driver)
            try await finish(state)
            try await write(state, name)
        }
        let columns = ["id", "customer_id"] + (1...198).map { "field_\($0)" }
        let wide = DiagramServer(
            tables: [Server.table("wide", columns: columns), Server.table("customers"), Server.table("wide_notes", columns: ["id", "wide_id"])],
            keys: [Server.key("wide", "customer_id", to: "customers"), Server.key("wide_notes", "wide_id", to: "wide")]
        )
        let state = state(wide, of: "wide")
        try await finish(state)
        try await write(state, "200-columns")
    }

    @Test func interruptedReadings() async throws {
        let slow = Server.shop()
        slow.ignore([.details])
        let reading = state(slow, of: "orders")
        try await within { while await !reading.showsProgress { try await Task.sleep(for: .milliseconds(5)) } }
        try await write(reading, "reading")
        reading.loader.stop()
        try await finish(reading)
        try await write(reading, "stopped")
        slow.answer()

        let broken = Server.shop()
        broken.fail(.details, with: DriverError.connectionLost("server closed the connection unexpectedly"))
        let failed = state(broken, of: "orders")
        try await finish(failed)
        try await write(failed, "failed")

        let whole = state(Server.shop(), of: "orders")
        try await finish(whole)
        try await write(whole, "connection-lost", isConnectionLost: true)

        let changed = Server.shop()
        let state = state(changed, of: "orders")
        try await finish(state)
        state.load()
        try await within { while await state.message == nil { try await Task.sleep(for: .milliseconds(5)) } }
        try await write(state, "reloaded")
        changed.fail(.touching, with: DriverError.connectionLost("server closed the connection unexpectedly"))
        state.load()
        try await within { while await state.reloadFailure == nil { try await Task.sleep(for: .milliseconds(5)) } }
        try await write(state, "reload-failed")
    }

    @Test func missingPermissions() async throws {
        let hidden = DiagramServer(tables: Server.shopTables.filter { $0.ref.name != "customers" }, keys: Server.shopKeys)
        let mysql = state(hidden, of: "orders", driver: .mysql)
        try await finish(mysql)
        try await write(mysql, "no-permission-mysql")

        let unnamed = DiagramServer(
            tables: Server.shopTables,
            keys: Server.shopKeys.filter { $0.target.name != "customers" } + [Server.key("orders", "customer_id", to: nil)]
        )
        let sqlServer = state(unnamed, of: "orders", driver: .sqlserver)
        try await finish(sqlServer)
        try await write(sqlServer, "no-permission-sqlserver")

        // MySQL gives a key without the columns that the account may not see.
        let partial = ForeignKeyConstraint(
            source: TableRef(database: "public", name: "orders"), target: TableRef(database: "public", name: "customers"),
            name: "orders_customer_fkey", ordinal: 0, pairs: [], isWhole: false, isEnforced: true, isValidated: true
        )
        let undrawn = DiagramServer(tables: Server.shopTables, keys: Array(Server.shopKeys.suffix(3)) + [partial])
        let withoutKey = state(undrawn, of: "orders", driver: .mysql)
        try await finish(withoutKey)
        #expect(withoutKey.reading?.model.tablesWithHiddenKeys.count == 1)
        try await write(withoutKey, "undrawn-keys", size: CGSize(width: 1000, height: 460))
        try await write(withoutKey, "undrawn-keys-narrow", size: CGSize(width: 480, height: 420))
    }
}
