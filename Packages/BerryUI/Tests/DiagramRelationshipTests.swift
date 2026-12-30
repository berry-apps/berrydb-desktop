import AppKit
import BerryDriverKit
import BerryDriverTestKit
import BerryStore
import Testing

@testable import BerryCore
@testable import BerryDiagram
@testable import BerryGraph
@testable import BerryUI

/// What a person says about a dashed line, from the diagram to the store.
/// `DriverRegistry` is shared, so these run one after another.
@MainActor
@Suite("Relationships on a diagram", .serialized)
struct DiagramRelationshipTests {
    /// `orders.customer_id` is likely to refer to `customers`, and nothing is
    /// decided. The diagram shows what is likely.
    /// - Parameter more: statements that make other tables.
    private func withShop(_ more: [String] = [], _ body: (WorkspaceViewModel, DiagramTabState, DiagramRelationship) async throws -> Void) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, answers = AnnotationAnswers()
            defer { answers.forget() }
            try answers.use(in: workspace)
            try await fixture.connect(try await fixture.profile("shop"))
            try await exec("CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT)", in: workspace)
            try await exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER)", in: workspace)
            for sql in more { try await exec(sql, in: workspace) }
            await workspace.refreshSchemaAndWait()
            let orders = try #require(workspace.objects.first { $0.name == "orders" })
            workspace.openDiagram(try #require(workspace.diagramSchema(of: orders)))
            guard case .diagram(let state)? = workspace.activeTab else { throw DriverError.notConnected }
            try await DiagramServer.wait { state.canChange }
            state.toggleLikely()
            try await DiagramServer.wait { state.showsLikely && state.canChange }
            let line = try #require(state.reading?.model.guesses.first { $0.constraint.source.name == "orders" })
            #expect(!line.isConfirmed)
            try await body(workspace, state, line)
        }
    }

    private func exec(_ sql: String, in workspace: WorkspaceViewModel) async throws {
        let session = try #require(workspace.session)
        for try await _ in session.connection.execute(sql) {}
    }

    private func stored(_ workspace: WorkspaceViewModel) async throws -> [SchemaAnnotation] {
        try #require(try await workspace.annotations()).all()
    }

    /// Decides as the panel does, and follows as the tab does.
    private func decide(_ decision: RelationshipDecisions.Decision, _ line: DiagramRelationship, _ state: DiagramTabState) async throws {
        state.decide(decision, on: try #require(RelationshipSubject(line.constraint)))
        try await followed(state)
    }

    private func followed(_ state: DiagramTabState) async throws {
        await state.relationships?.editor.saving?.value
        state.decideAgain()
        await state.deciding?.value
        try await DiagramServer.wait { state.canChange }
    }

    /// As the tab shows it.
    private func canvas(of state: DiagramTabState) throws -> DiagramScrollView {
        let scroll = DiagramScrollView()
        scroll.canvas.onSelect = { state.selection = $0 }
        scroll.show(try #require(state.drawing), restoring: nil)
        return scroll
    }

    private func guess(_ line: DiagramRelationship, _ state: DiagramTabState) -> DiagramRelationship? {
        state.reading?.model.guesses.first { $0.id == line.id }
    }

    @Test func confirmingKeepsTheSelection() async throws {
        try await withShop { workspace, state, line in
            let scroll = try canvas(of: state)
            scroll.canvas.select(.keys([line.id]))
            #expect(state.selectedRelationship == line)
            let id = state.drawing?.id
            try await decide(.confirm, line, state)
            #expect(state.drawing?.id != id)
            scroll.show(try #require(state.drawing), restoring: nil, selecting: state.selection)
            #expect(scroll.canvas.aids.selected == .keys([line.id]) && state.selection == .keys([line.id]))
            #expect(state.selectedRelationship?.isConfirmed == true)
            #expect(state.relationships?.editor.done.map { FindingsText.done($0) } == L("Confirmed as a relationship."))
            let entry = try #require(try await stored(workspace).first)
            #expect(entry.field == .refersTo && entry.state == .confirmed && entry.author == "An")

            state.relationships?.editor.undo()
            try await followed(state)
            #expect(try await stored(workspace).isEmpty)
            #expect(state.selectedRelationship?.isConfirmed == false)
        }
    }

    /// Whoever goes through the lines by keyboard is not sent back to the
    /// first table.
    @Test func theNextLineIsSelectedOnceOneIsGone() async throws {
        try await withShop(["CREATE TABLE bills (id INTEGER PRIMARY KEY, customer_id INTEGER)"]) { _, state, _ in
            let lines = try #require(state.reading?.model.guesses)
            #expect(lines.count == 2)
            let (first, last) = (lines[0], lines[1]), scroll = try canvas(of: state)
            scroll.canvas.select(.keys([first.id]))
            try await decide(.reject, first, state)
            #expect(state.wantsFocus)
            scroll.show(try #require(state.drawing), restoring: nil, selecting: state.selection)
            #expect(state.selection == .keys([last.id]))

            state.wantsFocus = false
            state.hideLikely([last.id])
            try await DiagramServer.wait { state.reading?.likely?.hiddenCount == 1 && state.canChange }
            #expect(state.wantsFocus)
            scroll.show(try #require(state.drawing), restoring: nil, selecting: state.selection)
            #expect(state.selection == .table(last.child))
        }
    }

    /// The diagram follows, and neither moves nor takes the keyboard.
    @Test func aDecisionOfAnotherWindowArrives() async throws {
        try await withShop { workspace, state, line in
            let other = try #require(workspace.relationships(onDiagramOf: state.subject.catalog)).editor
            let subject = try #require(RelationshipSubject(line.constraint))
            state.selection = .keys([line.id])
            state.wantsFocus = false
            other.decide(RelationshipChoice(.confirm, subject, in: state.reading?.decided?.decisions))
            await other.saving?.value
            try await followed(state)
            #expect(guess(line, state)?.isConfirmed == true && state.selection == .keys([line.id]))
            other.undo()
            await other.saving?.value
            try await followed(state)
            #expect(guess(line, state)?.isConfirmed == false)
            other.decide(RelationshipChoice(.reject, subject, in: state.reading?.decided?.decisions))
            await other.saving?.value
            try await followed(state)
            #expect(guess(line, state) == nil && state.drawing?.focus == nil && !state.wantsFocus)
        }
    }

    @Test func aDecisionShowsAfterAReloadThatWasStopped() async throws {
        try await withShop { _, state, line in
            state.load()
            #expect(state.isReading)
            state.loader.stop()
            #expect(!state.isReading && guess(line, state) != nil)
            try await decide(.confirm, line, state)
            #expect(guess(line, state)?.isConfirmed == true)
        }
    }

    /// In the order of the steps, for as long as the notice offers it.
    @Test func undoOnTheCanvasTakesADecisionBack() async throws {
        try await withShop { workspace, state, line in
            let steps = DiagramUndo(state: state, edits: nil)
            #expect(!steps.canUndo)
            try await decide(.reject, line, state)
            #expect(guess(line, state) == nil && steps.canUndo)
            steps.undo()
            try await followed(state)
            #expect(guess(line, state) != nil && !steps.canUndo)
            #expect(try await stored(workspace).isEmpty)
            try await decide(.confirm, line, state)
            state.relationships?.editor.forgetDone()
            #expect(!steps.canUndo)
        }
    }

    // MARK: What is known of the tables

    /// What a diagram asks for, and whether it gets it.
    @MainActor private final class Store {
        var asked: [Bool] = [], revision = 0, isBroken = false
    }

    /// `shop.orders.customer`, whose target is likely to be `shop.customers`.
    private func open(_ entries: [SchemaAnnotation] = [], from store: Store) async throws -> DiagramTabState {
        let tables = [
            DiagramServer.table("customers", schema: "shop", columns: ["id"]), DiagramServer.table("orders", schema: "shop", columns: ["id", "customer"]),
        ]
        let decisions = DiagramDecisions(
            decisions: RelationshipDecisions(entries, engine: .postgres, collation: nil), schema: FoundThings.shop, engine: .postgres
        )
        let join = DiagramJoin(
            .init(table: TableRef(database: "shop", name: "orders"), column: "customer"),
            .init(table: TableRef(database: "shop", name: "customers"), column: "id")
        )
        let loader = DiagramLoader(
            .schema("shop", name: "shop", catalog: nil), session: DiagramServer(tables: tables, keys: []).session(),
            reader: DiagramReader(connections: DiagramServer.connections(), limit: .seconds(600))
        )
        let state = DiagramTabState(
            loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName(),
            relationships: DiagramRelationships(
                editor: FindingAnswerEditor(work: FindingAnswerEditor.Work()), rows: RelationshipRowsModel(), revision: { store.revision },
                read: { withTables in
                    store.asked.append(withTables)
                    if store.isBroken { throw DriverError.notConnected }
                    return decisions
                },
                readRows: { place, schema in place.rows(in: schema) }
            ),
            joinReader: { DiagramServer.joinReader([[join]: [0]]) }
        )
        state.load()
        try await DiagramServer.wait { state.canChange }
        return state
    }

    @Test func theTablesAreReadOnceAndOnlyWhenTheyAreNeeded() async throws {
        let store = Store(), state = try await open(from: store)
        #expect(store.asked == [false])
        state.toggleLikely()
        try await DiagramServer.wait { state.showsLikely && state.canChange }
        #expect(store.asked == [false, true])
        let line = try #require(state.reading?.model.guesses.first), subject = try #require(RelationshipSubject(line.constraint))
        #expect(await state.rows(of: .columns(subject)) != nil)
        #expect(store.asked == [false, true])
    }

    /// The panel of a line asks for its rows at any time, also before the
    /// diagram has followed a decision.
    @Test func askingForRowsHidesNoDecision() async throws {
        let store = Store(), state = try await open(from: store)
        let place = try #require(RelationshipPlace(FoundThings.likely("orders", "customer", to: "customers")))
        store.revision = 1
        #expect(await state.rows(of: place) != nil)
        #expect(store.asked == [false])
        try await followed(state)
        #expect(store.asked == [false, false])

        (store.isBroken, store.revision) = (true, 2)
        try await followed(state)
        #expect(state.reading?.lacksDecisions == true)
        #expect(await state.rows(of: place) == nil)
        store.isBroken = false
        try await followed(state)
        #expect(state.reading?.lacksDecisions == false)
    }

    @Test func decisionsThatCannotBeReadAreSaid() async throws {
        let store = Store(), state = try await open([FoundThings.decision("orders", "customer", "customers", confirmed: true)], from: store)
        #expect(state.reading?.lacksDecisions == false && state.reading?.model.confirmedCount == 1)
        (store.isBroken, store.revision) = (true, 1)
        try await followed(state)
        #expect(state.reading?.lacksDecisions == true && state.reading?.decided == nil)
        store.isBroken = false
        try await followed(state)
        #expect(state.reading?.lacksDecisions == false && state.reading?.model.confirmedCount == 1)
    }

    /// The menu cannot name what goes, so the panel does.
    @Test func theMenuAsksBeforeItReplaces() async throws {
        let state = try await open([FoundThings.decision("orders", "customer", "clients", confirmed: true)], from: Store())
        state.toggleLikely()
        try await DiagramServer.wait { state.showsLikely && state.canChange }
        let line = try #require(state.reading?.model.guesses.first { !$0.isConfirmed })
        #expect(state.replacesAnother(line))
        let scroll = try canvas(of: state)
        scroll.canvas.decider = state
        scroll.canvas.onDecide = { _, _ in }
        let titles = scroll.canvas.menu(for: .keys([line.id])).items.map(\.title)
        #expect(titles.contains(L("It Is a Relationship") + "…") && titles.contains(L("It Is Not")))
    }

    /// What the window does not list is unknown. What it lists and does not
    /// have is gone.
    @Test func aTargetThatIsNotListedKeepsItsLine() {
        let orders = DiagramServer.table("orders", schema: "shop", columns: ["id", "customer"])
        let model = DiagramModelBuilder.model(of: [orders.ref], details: [orders], keys: [], unread: .missing)
        let entry = FoundThings.decision("orders", "customer", "customers", confirmed: true)
        func found(_ schema: SchemaSnapshot?) -> [Int] {
            let decisions = RelationshipDecisions([entry], engine: .postgres, collation: nil)
            let (decided, lines) = DiagramDecisions(decisions: decisions, schema: schema, engine: .postgres).confirmed(on: model)
            return [lines.count, decided.unsettled.count]
        }
        func listing(_ names: Set<String>, of schema: String) -> SchemaSnapshot {
            var part = SchemaSnapshot(
                engine: .postgres, version: "17", readAt: FoundThings.day, schemas: [schema],
                objects: FoundThings.shop.objects.filter { names.contains($0.key.name) }, facts: nil
            )
            part.limitedTo = [schema]
            return part
        }
        #expect(found(nil) == [1, 0])
        #expect(found(listing([], of: "crm")) == [1, 0])
        #expect(found(listing(["orders", "customers"], of: "shop")) == [1, 0])
        #expect(found(listing(["orders"], of: "shop")) == [0, 1])
        #expect(found(listing(["customers"], of: "shop")) == [0, 0])
    }

    /// No line has to be likely for that.
    @Test func aFileSaysWhatBecomesOfConfirmedLines() {
        var content = DiagramFileContent(
            picture: DiagramPicture(size: .zero) { _, _ in }, texts: [.dbml: WrittenDiagram(text: "", losses: [])],
            statements: { throw DriverError.notConnected }
        )
        @MainActor func note(_ format: DiagramFileFormat) -> String {
            let options = DiagramExportOptions([content])
            options.format = format
            return options.note ?? ""
        }
        let undeclared = "Relationships that no foreign key declares"
        for format in [DiagramFileFormat.pdf, .dbml, .sql] { #expect(!note(format).contains(undeclared)) }
        content.hasUndeclared = true
        for format in [DiagramFileFormat.pdf, .dbml, .sql] { #expect(note(format).contains(undeclared)) }
    }

    @Test func confirmedLinesShowWithoutTheToggle() async throws {
        try await withShop { _, state, line in
            try await decide(.confirm, line, state)
            state.toggleLikely()
            try await DiagramServer.wait { !state.showsLikely && state.canChange }
            #expect(state.reading?.likely == nil && state.reading?.model.guesses.map(\.id) == [line.id])
            let trunk = try #require(state.drawing?.scene.trunks.first { $0.isDashed })
            #expect(trunk.confirmations.count == 1)
            let caption = state.drawing?.picture.svg() ?? ""
            #expect(caption.contains("Dashed lines with a check mark"))
            #expect(!caption.contains("Dashed lines: likely"))

            // The same after the tables were read again.
            let id = state.drawing?.id
            state.load()
            try await DiagramServer.wait { state.drawing?.id != id && state.canChange }
            #expect(guess(line, state)?.isConfirmed == true)
        }
    }

    @Test func hidingIsNotRejecting() async throws {
        try await withShop { workspace, state, line in
            state.hideLikely([line.id])
            try await DiagramServer.wait { state.reading?.likely?.hiddenCount == 1 && state.canChange }
            #expect(guess(line, state) == nil)
            #expect(try await stored(workspace).isEmpty)

            // One that is ruled out is not hidden, and does not come back.
            try await decide(.reject, line, state)
            #expect(state.reading?.likely?.hiddenCount == 0)
            state.showHiddenLikely()
            try await DiagramServer.wait { state.canChange }
            #expect(guess(line, state) == nil)
            #expect(try await stored(workspace).map(\.field) == [.refersNotTo])
            try await decide(.takeBack, line, state)
            #expect(guess(line, state)?.isConfirmed == false)

            // What was hidden here is shown once somebody confirms it.
            state.hideLikely([line.id])
            try await DiagramServer.wait { state.reading?.likely?.hiddenCount == 1 && state.canChange }
            try await decide(.confirm, line, state)
            #expect(guess(line, state)?.isConfirmed == true && state.reading?.likely?.hiddenCount == 0)
        }
    }

    @Test func aDecisionThatLostItsTargetIsInSight() async throws {
        try await withShop { workspace, state, line in
            try await decide(.confirm, line, state)
            #expect(state.reading?.unsettled.isEmpty == true)
            try await exec("DROP TABLE customers", in: workspace)
            await workspace.refreshSchemaAndWait()
            let id = state.drawing?.id
            state.load()
            try await DiagramServer.wait { state.drawing?.id != id && state.canChange }
            #expect(guess(line, state) == nil)
            #expect(state.reading?.unsettled.map(\.problem) == [.noTarget])
            #expect(try await stored(workspace).count == 1)
        }
    }

    @Test func theMenuOffersWhatGoesWithTheLine() async throws {
        try await withShop { _, state, line in
            let scroll = DiagramScrollView()
            var asked: [RelationshipDecisions.Decision] = []
            @MainActor func titles() throws -> Set<String> {
                scroll.show(try #require(state.drawing), restoring: nil)
                scroll.canvas.onDecide = { decision, _ in asked.append(decision) }
                return Set(scroll.canvas.menu(for: .keys([line.id])).items.map(\.title))
            }
            let (yes, no, back, hide) = (L("It Is a Relationship"), L("It Is Not"), L("Take Back Decision"), L("Hide on This Diagram"))
            let before = try titles()
            #expect(before.isSuperset(of: [yes, no, hide]) && !before.contains(back))
            let item = try #require(scroll.canvas.menu(for: .keys([line.id])).items.first { $0.title == yes })
            _ = item.target?.perform(item.action)
            #expect(asked == [.confirm])
            try await decide(.confirm, line, state)
            let after = try titles()
            #expect(after.contains(back) && after.isDisjoint(with: [yes, no, hide]))
        }
    }

    /// How many there are, and not between which tables.
    @Test func theAssistantHearsTheNumberAlone() async throws {
        try await withShop { _, state, line in
            @MainActor func said() -> String { TabFacts(state, TabReader(names: ["orders", "customers"], language: .sql(.sqlite))).part(limit: 20_000).text }
            let declared = "not declared as a foreign key"
            #expect(said().contains(declared) && !said().contains("A person confirmed"))
            try await decide(.confirm, line, state)
            state.selection = .keys([line.id])
            let text = said()
            #expect(text.contains("A person confirmed 1 ") && text.contains("Between which tables is not given here."))
            #expect(!text.contains(declared))
        }
    }

    // MARK: A check of the rows

    /// Selects the line, and opens a check that the stand answers.
    private func openCheck(_ stand: ReadingStand, _ line: DiagramRelationship, _ state: DiagramTabState) async throws -> ReadingModel {
        let relationships = try #require(state.relationships), rows = relationships.rows
        rows.newReading = { reading, _ in stand.model(of: reading.table, reading.measures) }
        return try await openCheck(line, state)
    }

    private func openCheck(_ line: DiagramRelationship, _ state: DiagramTabState) async throws -> ReadingModel {
        let relationships = try #require(state.relationships), rows = relationships.rows
        let place = RelationshipPlace.columns(try #require(RelationshipSubject(line.constraint)))
        state.selection = .keys([line.id])
        let asked = try #require(await state.rows(of: place))
        #expect(rows.canRead())
        rows.openCheck(place, asked)
        let reading = try #require(rows.open?.reading)
        reading.load()
        await reading.settle()
        return reading
    }

    @Test func aCheckEndsWithItsLine() async throws {
        try await withShop { _, state, line in
            let stand = ReadingStand(), rows = try #require(state.relationships?.rows)
            _ = try await openCheck(stand, line, state)
            state.hideLikely([line.id])
            try await DiagramServer.wait { state.reading?.likely?.hiddenCount == 1 && state.canChange }
            #expect(rows.open == nil)
            state.showHiddenLikely()
            try await DiagramServer.wait { state.reading?.likely?.hiddenCount == 0 && state.canChange }

            // The line and its panel stay when it is confirmed.
            let reading = try await openCheck(stand, line, state)
            try await decide(.confirm, line, state)
            #expect(rows.open?.reading === reading)
            state.selection = .table(line.child)
            #expect(rows.open == nil)
        }
    }

    /// A click beside the line does not end what is read.
    @Test func aRunningCheckKeepsItsPanel() async throws {
        try await withShop { _, state, line in
            let stand = ReadingStand(), rows = try #require(state.relationships?.rows)
            let reading = try await openCheck(stand, line, state)
            reading.start()
            state.selection = .table(line.child)
            #expect(rows.open?.reading === reading && stand.pauses == 0)
            #expect(state.selectedRelationship == nil && state.lineInPanel?.id == line.id)

            // What it found stays until something else is selected.
            stand.give(ReadingStand.check(reading.reading, rows: 50, withoutParent: 3, .finished))
            await reading.settle()
            #expect(rows.open?.reading === reading && state.lineInPanel?.id == line.id)
            state.selection = nil
            #expect(rows.open == nil && state.lineInPanel == nil)

            // Without its line there is no panel.
            let next = try await openCheck(stand, line, state)
            stand.whenPaused = ReadingStand.check(next.reading, rows: 50, withoutParent: 3, .early(.stopped))
            next.start()
            state.hideLikely([line.id])
            try await DiagramServer.wait { state.reading?.likely?.hiddenCount == 1 && state.canChange }
            #expect(rows.open == nil && state.lineInPanel == nil)
            await next.settle()
            #expect(stand.pauses == 1)
        }
    }

    @Test func closingTheTabAsksAboutARunningCheck() async throws {
        try await withShop { workspace, state, line in
            let stand = ReadingStand(), rows = try #require(state.relationships?.rows), tab = try #require(workspace.activeTab)
            let reading = try await openCheck(stand, line, state)
            #expect(!workspace.hasUnsavedChanges(tab))
            reading.start()
            stand.give(ReadingStand.check(reading.reading, rows: 40, withoutParent: 2))
            try await until { await reading.result != nil }
            let items = [UnsavedWork.Item.runningReading(of: "orders", keepsNumbers: true)]
            #expect(workspace.unsavedItems(of: tab, before: .closingTabs) == items)
            // These go on with it, or name it with the other work.
            for step in [UnsavedWork.Step.rereading, .replacingResults, .disconnecting] {
                #expect(workspace.unsavedItems(of: tab, before: step).isEmpty, "\(step)")
            }

            stand.whenPaused = ReadingStand.check(reading.reading, rows: 50, withoutParent: 3, .early(.stopped))
            workspace.closeTab(id: tab.id)
            await reading.settle()
            #expect(stand.pauses == 1 && rows.open == nil)
        }
    }

    /// The main window can be behind the one of the diagram, or closed.
    @Test func aDiagramInAWindowOfItsOwnKeepsItsCheck() async throws {
        try await withShop { workspace, state, line in
            let stand = ReadingStand(), rows = try #require(state.relationships?.rows)
            let reading = try await openCheck(stand, line, state)
            let window = workspace.detachTab(try #require(workspace.activeTabID))
            workspace.closeWorkspace()
            #expect(rows.open?.reading === reading)

            var shown: [String] = []
            workspace.showDetachedTab = { shown.append($0) }
            rows.openStatement("SELECT 1")
            let editor = try #require(workspace.tabs.last)
            guard case .editor(let document) = editor else { throw DriverError.notConnected }
            #expect(document.text == "SELECT 1" && !document.isRunning)
            #expect(workspace.detachedTabIDs == [window, editor.id] && shown == [editor.id])

            workspace.closeDetachedTab(window)
            #expect(rows.open == nil)
            workspace.closeDetachedTab(editor.id)
        }
    }

    /// From the rows to the store and to the line, without a stand.
    @Test func aCheckIsKeptAndShown() async throws {
        try await withShop { workspace, state, line in
            try await exec("INSERT INTO customers (id) VALUES (1)", in: workspace)
            try await exec("INSERT INTO orders (customer_id) VALUES (1), (1), (9), (NULL)", in: workspace)
            let reading = try await openCheck(line, state), rows = try #require(state.relationships?.rows)
            #expect(reading.problem == nil && reading.result == nil)
            reading.way = .whole
            reading.start()
            await reading.settle()
            #expect(reading.result?.end == .finished && reading.isKept == true)
            let subject = try #require(RelationshipSubject(line.constraint)), check = try #require(rows.checks[subject])
            #expect(check.rows == 4 && check.empty == 1 && check.withoutParent == 1)
            // Insights is about the same database.
            #expect(workspace.relationshipRows.checks[subject] == check)

            let store = try #require(workspace.measurements(in: nil)), kept = try store.numbers(of: reading.reading.table)
            let missing = kept.first { if case .withoutParent = $0.measure { true } else { false } }
            #expect(missing?.value == 1 && missing?.evidence.count == .exact)
            // A count decides nothing.
            #expect(try await stored(workspace).isEmpty && guess(line, state)?.isConfirmed == false)
        }
    }

    /// After a `USE`, a table of the same name is another one.
    @Test(arguments: [false, true])
    func aCheckReadsTheDatabaseOfItsDiagram(namesCarryDatabase: Bool) throws {
        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        let server = DiagramServer(["shop": .init()], home: "shop", namesCarryDatabase: namesCarryDatabase)
        var session = server.session(driver: namesCarryDatabase ? .mysql : .sqlserver)
        session.openedIn = .named("shop")
        workspace.session = session
        let asked = TableReading(table: TableRef(database: "dbo", name: "orders"), measures: [.rows])
        let own = try #require(workspace.relationships(onDiagramOf: namesCarryDatabase ? nil : "shop")?.rows)
        let table = try #require(own.newReading(asked, nil)).reading.table
        #expect(own.canRead() && table.database == "dbo" && table.name == "orders")
        #expect(table.catalog == (namesCarryDatabase ? nil : "shop"))
        guard !namesCarryDatabase else { return }
        let other = try #require(workspace.relationships(onDiagramOf: "archive")?.rows)
        #expect(!other.canRead() && other.newReading(asked, nil) == nil)
    }

    /// Each has a row, with a picture and words of its own.
    @Test func theLegendNamesBothKinds() throws {
        func picture(of symbol: DiagramSymbol?) throws -> [UInt8] {
            let size = DiagramPainter.symbolSize, (width, height) = (Int(size.width), Int(size.height))
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            try pixels.withUnsafeMutableBytes { bytes in
                let context = try #require(CGContext(
                    data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                if let symbol { DiagramDrawing.painter.draw(symbol, in: context, palette: .light) }
            }
            return pixels
        }
        #expect(DiagramSymbol.allCases.filter { [.likely, .confirmed].contains($0) }.count == 2)
        let symbols: [DiagramSymbol?] = [nil, .likely, .confirmed, .exactlyOne]
        let pictures = try symbols.map { try picture(of: $0) }
        #expect(Set(pictures).count == pictures.count)
        #expect(Set(DiagramSymbol.allCases.map { DiagramLegend.text(for: $0) }).count == DiagramSymbol.allCases.count)
    }

    @Test func aLineSaysWhatIsKnownOfIt() throws {
        let customers = DiagramServer.table("customers"), orders = DiagramServer.table("orders", columns: ["id", "customer_id"])
        var model = DiagramModelBuilder.model(of: [customers.ref, orders.ref], details: [customers, orders], keys: [], unread: .missing)
        let key = ForeignKeyConstraint(
            source: orders.ref, target: customers.ref, ordinal: 0, pairs: [.init(column: "customer_id", referencedColumn: "id")],
            isEnforced: nil, isValidated: nil
        )
        func sentences(_ evidence: DiagramEvidence) -> [String] {
            let line = DiagramRelationship(undeclared: key, evidence: evidence)
            model.guesses = [line]
            return DiagramText.sentences(on: line, in: model)
        }
        var evidence = DiagramEvidence(matchesName: true)
        evidence.queryCount = 14
        evidence.views = ["open_orders", "late_orders"]
        #expect(sentences(evidence) == [
            "Likely relationship. No foreign key declares it.", "Name and type match the primary key of customers.",
            "Joined in 2 views and 14 queries in history.",
        ])
        (evidence.queryCount, evidence.views) = (0, ["open_orders"])
        #expect(sentences(evidence).last == "Joined in 1 view.")
        #expect(sentences(DiagramEvidence(matchesName: false, isConfirmed: true))
            == ["A person confirmed this relationship. No foreign key declares it."])
    }
}
