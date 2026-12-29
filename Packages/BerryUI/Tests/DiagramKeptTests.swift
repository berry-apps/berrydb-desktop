import AppKit
import BerryCredentials
import BerryDriverKit
import BerryDriverSQLite
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryDiagram
@testable import BerryStore
@testable import BerryUI

@MainActor
@Suite("Kept diagrams")
struct DiagramKeptTests {
    private typealias Server = DiagramServer

    private static func id(_ name: String) -> DiagramNodeID { DiagramNodeID(TableRef(database: "public", name: name)) }

    /// What a tab writes, in place of the store.
    @MainActor
    private final class Shelf {
        var kept: KeptDiagram?
        var writes = 0
    }

    /// A query history that is read once it is let go.
    private final class HeldHistory: Sendable {
        private let gate = DispatchSemaphore(value: 0)

        func letGo() { gate.signal() }

        func read() -> [Set<DiagramJoin>: [Int]] {
            if gate.wait(timeout: .now() + 240) == .timedOut { Issue.record("The history was never let go.") }
            gate.signal()
            return [:]
        }
    }

    /// - Parameter history: the tab stays without a picture until it is let go.
    private func open(
        _ kept: KeptDiagram = shop, on server: Server = .shop(), shelf: Shelf = Shelf(), id: UUID = UUID(), connectedTo connected: String? = nil,
        waitingFor history: HeldHistory? = nil
    ) async throws -> DiagramTabState {
        let subject = DiagramDocument.open(id)?.subject ?? .saved(id, kept.refs, name: "Shop", catalog: kept.catalog)
        let loader = DiagramLoader(subject, session: server.session(), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600)))
        let state = DiagramTabState(loader: loader, database: kept.database, driver: .postgres, pasteboard: .withUniqueName(), joinReader: {
            guard let history else { return nil }
            return { history.read() }
        })
        let document = DiagramDocument.open(id) ?? DiagramDocument(id: id, name: "Shop", kept: kept) { kept in
            // As the store does.
            shelf.kept = try JSONDecoder().decode(KeptDiagram.self, from: JSONEncoder().encode(kept))
            shelf.writes += 1
            return true
        }
        state.open(document, connectedTo: connected)
        state.load()
        try await Server.wait {
            if state.isReading { return false }
            if history != nil { return state.unshown != nil }
            return state.drawing != nil && state.unshown == nil
        }
        return state
    }

    private static let shop = KeptDiagram(
        database: "shop", tables: ["customers", "addresses", "orders"].map { .init(schema: "public", name: $0) }
    )

    /// After a change is on the screen.
    private func change(_ state: DiagramTabState, _ body: () -> Void) async throws {
        body()
        try await Server.wait { state.unshown == nil && !state.isReading }
    }

    private func places(_ state: DiagramTabState) -> [DiagramNodeID: CGPoint] { state.drawing?.frames.mapValues(\.origin) ?? [:] }

    // MARK: Keeping

    @Test func aDiagramOpensAsItWasLeft() async throws {
        let shelf = Shelf()
        let state = try await open(shelf: shelf)
        try await change(state) { state.move([.table(Self.id("orders"))], by: CGVector(dx: -700, dy: 90)) }
        try await change(state) { state.edit { $0.add(.init(title: "Sales", color: 2, tables: [Self.id("orders"), Self.id("customers")])) } }
        try await change(state) { state.put(.init(text: "Archived **yearly**", table: Self.id("orders"), place: CGPoint(x: 0, y: -60))) }
        try await change(state) { state.toggleColumn("name", of: Self.id("customers")) }
        state.viewport = DiagramViewport(zoom: 0.8, center: CGPoint(x: 300, y: 200))
        let (places, offset) = (self.places(state), try #require(state.drawing?.offset))
        // Closing the tab is enough.
        state.cancel()

        let again = try await open(try #require(shelf.kept))
        #expect(self.places(again) == places)
        #expect(again.board?.areas.map(\.title) == ["Sales"] && again.board?.notes.map(\.text) == ["Archived **yearly**"])
        #expect(again.drawing?.scene.lines(of: Self.id("customers")).columns.contains { $0.name == "name" }
            == state.drawing?.scene.lines(of: Self.id("customers")).columns.contains { $0.name == "name" })
        let shown = try #require(again.viewport), nowOffset = try #require(again.drawing?.offset)
        #expect(shown.zoom == 0.8 && shown.center.x - nowOffset.dx == 300 - offset.dx && shown.center.y - nowOffset.dy == 200 - offset.dy)
    }

    /// Neither a table that is only planned nor where it stands.
    @Test func whatIsPlannedIsNotKept() async throws {
        let shelf = Shelf(), edits = SchemaEdits(database: nil, driver: .postgres)
        let state = try await open(shelf: shelf)
        let new = TableDesign(name: "made", database: "public", columns: [ColumnDesign(name: "id", isPrimaryKey: true)])
        edits.change { edited, _ in edited.tables.append(new) }
        let card = DiagramPlan.node(ofNew: new.id)
        state.show(edits.plan?.showing([new.id]))
        try await Server.wait { state.drawing?.frame(of: card) != nil && state.unshown == nil }
        try await change(state) { state.move([.table(card)], by: CGVector(dx: 400, dy: 90)) }
        #expect(state.board?.places[card] != nil)
        state.cancel()

        let kept = try #require(shelf.kept)
        #expect(Set(kept.tables.map(\.name)) == ["customers", "addresses", "orders"])
        #expect(kept.board.places.count == 3 && kept.board.places[card] == nil)
        let again = try await open(kept)
        #expect(again.reading?.model.tables.count == 3)
    }

    @Test func aWrongGuessStaysHiddenWhenTheDiagramIsOpenedAgain() async throws {
        let shelf = Shelf(), server = Server(tables: Server.shopTables, keys: [])
        let state = try await open(on: server, shelf: shelf)
        try await change(state) { state.toggleLikely() }
        let guesses = try #require(state.reading?.model.guesses)
        let wrong = try #require(guesses.first)
        #expect(guesses.count == 3)
        try await change(state) { state.hideLikely([wrong.id]) }
        state.cancel()

        let again = try await open(try #require(shelf.kept), on: server)
        #expect(again.showsLikely && again.reading?.likely?.hiddenCount == 1)
        #expect(again.reading?.model.guesses.map(\.id) == guesses.dropFirst().map(\.id))
        #expect(again.reading?.model.relationships.isEmpty == true)
        again.write()
        #expect(shelf.kept?.showsLikely == true && shelf.kept?.hiddenLikely == [wrong.id])

        let elsewhere = try await open(try #require(shelf.kept), on: server, connectedTo: "archive")
        #expect(elsewhere.reading?.likely == nil)
        elsewhere.readFromOtherDatabase()
        try await Server.wait { elsewhere.isComplete && elsewhere.unshown == nil }
        #expect(elsewhere.showsLikely && elsewhere.reading?.likely?.hiddenCount == 1)
    }

    /// Names and the person's own texts, and nothing else of the database.
    @Test func onlyNamesPlacesAndTextsAreKept() async throws {
        let shelf = Shelf()
        let state = try await open(shelf: shelf)
        try await change(state) { state.move([.table(Self.id("orders"))], by: CGVector(dx: 10, dy: 0)) }
        state.write()
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(shelf.kept)) as? [String: Any])
        #expect(Set(json.keys).isSubset(of: [
            "format", "database", "catalog", "tables", "known", "board", "expanded", "showsLikely", "hiddenLikely", "viewport",
        ]))
        #expect(Set((json["board"] as? [String: Any] ?? [:]).keys) == ["places", "routes", "areas", "notes", "columns"])
    }

    @Test func nothingIsWrittenThatDidNotChange() async throws {
        let shelf = Shelf()
        let state = try await open(shelf: shelf)
        state.write()
        let writes = shelf.writes
        state.write()
        state.cancel()
        #expect(shelf.writes == writes)
    }

    // MARK: Two windows

    /// Two windows that show the same diagram.
    private func windows(on server: Server = .shop(), shelf: Shelf = Shelf()) async throws -> (first: DiagramTabState, second: DiagramTabState) {
        let id = UUID()
        let first = try await open(on: server, shelf: shelf, id: id)
        first.write()
        return (first, try await open(on: server, shelf: shelf, id: id))
    }

    /// After every one of them shows the last change.
    private func settle(_ states: DiagramTabState...) async throws {
        try await Server.wait { states.allSatisfy { $0.unshown == nil && !$0.isReading } }
    }

    private func names(_ state: DiagramTabState) -> Set<String> { Set(state.reading?.model.tables.map(\.ref.name) ?? []) }

    /// One moves a table and the other only looks elsewhere.
    @Test func aWindowThatScrollsKeepsWhatAnotherOneMoved() async throws {
        let shelf = Shelf(), orders = Self.id("orders")
        let (first, second) = try await windows(shelf: shelf)
        second.viewport = DiagramViewport(zoom: 0.5, center: CGPoint(x: 10, y: 20))
        first.move([.table(orders)], by: CGVector(dx: 400, dy: 300))
        let place = try #require(first.board?.places[orders])
        // It closes before the change is written, or on the screen.
        second.cancel()
        #expect(shelf.kept?.board.places[orders] == place && shelf.kept?.viewport?.zoom == 0.5)
        try await settle(first)
        first.cancel()
        #expect(shelf.kept?.board.places[orders] == place)
    }

    @Test func bothWindowsShowTheSameAndHaveOneListOfSteps() async throws {
        let shelf = Shelf()
        let (first, second) = try await windows(shelf: shelf)
        let start = places(first)
        try await change(first) { first.move([.table(Self.id("orders"))], by: CGVector(dx: 400, dy: 300)) }
        try await change(second) { second.toggleColumns(of: Self.id("customers")) }
        try await settle(first, second)
        #expect(places(second) == places(first) && places(second) != start)
        #expect(first.drawing?.scene.isExpanded(Self.id("customers")) == true)
        first.write()
        let writes = shelf.writes
        second.write()
        #expect(shelf.writes == writes)

        // One that opens later can undo what was done before.
        let third = try await open(shelf: shelf, id: try #require(first.document.id))
        try await change(third) { third.undo() }
        try await change(first) { first.undo() }
        try await settle(first, second, third)
        for state in [first, second, third] { #expect(places(state) == start && state.done.isEmpty && state.undone.count == 2) }
        try await change(second) { second.redo() }
        try await settle(first, second, third)
        #expect(places(first) == places(second) && places(first) != start)
    }

    @Test func changesOfBothWindowsAtOnceAreAllKept() async throws {
        let shelf = Shelf(), (orders, customers) = (Self.id("orders"), Self.id("customers"))
        let (first, second) = try await windows(shelf: shelf)
        let start = places(first)
        first.move([.table(orders)], by: CGVector(dx: 400, dy: 300))
        second.move([.table(customers)], by: CGVector(dx: -500, dy: 0))
        try await settle(first, second)
        let (orderPlace, customerPlace) = (try #require(start[orders]), try #require(start[customers]))
        for state in [first, second] {
            #expect(places(state)[orders] == CGPoint(x: orderPlace.x + 400, y: orderPlace.y + 300))
            #expect(places(state)[customers] == CGPoint(x: customerPlace.x - 500, y: customerPlace.y))
        }
        second.cancel()
        #expect(shelf.kept?.board.places == first.board?.places && first.done.count == 2)
    }

    /// The window that arranges them closes before it has done so.
    @Test func anArrangementIsTheSameInBothWindows() async throws {
        let shelf = Shelf()
        let (first, second) = try await windows(shelf: shelf)
        try await change(first) { first.move([.table(Self.id("orders"))], by: CGVector(dx: 900, dy: 700)) }
        try await settle(first, second)
        let moved = places(first)
        try await change(second) { second.edit(arranging: .all) }
        try await settle(first, second)
        #expect(places(first) == places(second) && places(first) != moved)

        try await change(first) { first.undo() }
        try await settle(first, second)
        #expect(places(second) == moved)
        first.edit(arranging: .all)
        first.cancel()
        try await settle(second)
        second.write()
        #expect(places(second) != moved && shelf.kept?.board.places == second.board?.places)
    }

    /// It has read the tables and not laid them out yet when another window
    /// changes the diagram, and that one may close before it is done.
    @Test(arguments: [false, true]) func aWindowThatIsOpeningShowsTheLastChange(closesOther: Bool) async throws {
        let shelf = Shelf(), id = UUID(), history = HeldHistory()
        defer { history.letGo() }
        var kept = Self.shop
        kept.showsLikely = true
        let first = try await open(kept, shelf: shelf, id: id)
        try await change(first) { first.move([.table(Self.id("orders"))], by: CGVector(dx: 900, dy: 700)) }
        let moved = places(first)
        let second = try await open(kept, shelf: shelf, id: id, waitingFor: history)
        #expect(second.drawing == nil)
        first.edit(arranging: .all)
        if closesOther { first.cancel() } else { try await settle(first) }
        history.letGo()
        try await settle(second)
        #expect(places(second) != moved && second.document.arrangement == nil)
        if !closesOther { #expect(places(second) == places(first)) }
        second.write()
        #expect(shelf.kept?.board.places == second.drawing?.board?.places)
    }

    @Test func eachWindowKeepsItsOwnSelection() async throws {
        let (first, second) = try await windows()
        let (orders, customers) = (DiagramTarget.table(Self.id("orders")), DiagramTarget.table(Self.id("customers")))
        first.selection = orders
        second.selection = customers
        try await change(first) { first.move([orders], by: CGVector(dx: 400, dy: 300)) }
        try await settle(first, second)
        #expect(first.selection == orders && second.selection == customers)
        try await change(second) { second.undo() }
        try await settle(first, second)
        #expect(first.selection == orders && second.selection == customers)
    }

    @Test func aTableIsAddedWhileTheOtherWindowChangesTheDiagram() async throws {
        let shelf = Shelf(), server = Server.shop(), orders = Self.id("orders")
        let (first, second) = try await windows(on: server, shelf: shelf)
        server.ignore([.details])
        second.add(.tables([TableRef(database: "public", name: "products")], nextTo: nil))
        #expect(second.isReading)
        try await change(first) { first.move([.table(orders)], by: CGVector(dx: 400, dy: 300)) }
        try await change(first) { first.remove(Self.id("addresses")) }
        first.write()
        let place = places(first)[orders]
        server.ignore([])
        server.answer()
        try await settle(second)
        try await settle(first, second)
        for state in [first, second] { #expect(names(state) == ["customers", "orders", "products"] && places(state)[orders] == place) }

        // One that opens then counts from the same tables.
        let third = try await open(on: server, shelf: shelf, id: try #require(first.document.id))
        #expect(names(third) == names(first))
        third.add(.tables([TableRef(database: "public", name: "order_items")], nextTo: nil))
        try await settle(third)
        try await settle(first, second, third)
        first.load()
        try await settle(first)
        try await settle(first, second, third)
        for state in [first, second, third] { #expect(names(state) == ["customers", "orders", "products", "order_items"]) }
        for _ in 1...2 { try await change(first) { first.undo() } }
        try await settle(first, second, third)
        for state in [first, second, third] { #expect(names(state) == ["customers", "orders"] && places(state)[orders] == place) }
    }

    @Test(arguments: [true, false]) func aChangeThatComesWhileATabIsReadIsShownAfterwards(isStopped: Bool) async throws {
        let shelf = Shelf(), server = Server.shop(), orders = Self.id("orders")
        let (first, second) = try await windows(on: server, shelf: shelf)
        second.viewport = DiagramViewport(zoom: 0.7, center: .zero)
        server.ignore([.details])
        second.load()
        #expect(second.isReading)
        try await change(first) { first.move([.table(orders)], by: CGVector(dx: 400, dy: 300)) }
        let place = try #require(places(first)[orders])
        first.write()
        #expect(places(second)[orders] != place)
        if isStopped { second.loader.stop() }
        server.answer()
        try await settle(second)
        try await settle(first, second)
        #expect(places(second) == places(first) && places(second)[orders] == place)
        // Where it looks is its own, and still written when it closes.
        second.cancel()
        #expect(shelf.kept?.viewport?.zoom == 0.7 && shelf.kept?.board.places[orders] == place)
    }

    @Test func aDiagramThatIsReadFromAnotherDatabaseIsOfThatOneInBothWindows() async throws {
        let shelf = Shelf(), id = UUID(), orders = Self.id("orders")
        let first = try await open(shelf: shelf, id: id, connectedTo: "shop")
        let second = try await open(shelf: shelf, id: id, connectedTo: "test")
        #expect(first.canEdit && second.otherDatabase == "test")
        second.readFromOtherDatabase()
        try await settle(second)
        #expect(second.canEdit && first.otherDatabase == "shop" && !first.canEdit)
        try await change(second) { second.move([.table(orders)], by: CGVector(dx: 40, dy: 30)) }
        first.cancel()
        #expect(shelf.kept?.database == "test" && shelf.kept?.board.places[orders] == places(second)[orders])
    }

    /// The window that wanted to read it from another one closes, or cannot.
    @Test(arguments: [true, false]) func aDiagramStaysWithItsDatabaseUntilAllIsReadFromAnother(fails: Bool) async throws {
        let shelf = Shelf(), id = UUID(), orders = Self.id("orders"), server = Server.shop()
        defer { server.answer() }
        let first = try await open(on: server, shelf: shelf, id: id, connectedTo: "shop")
        let second = try await open(on: server, shelf: shelf, id: id, connectedTo: "test")
        server.ignore([.details])
        second.readFromOtherDatabase()
        #expect(second.isReading && first.canEdit)
        if fails {
            server.fail(.details, with: DriverError.queryFailed(message: "refused", code: 1))
            server.answer()
            try await settle(second)
            #expect(second.reloadFailure?.contains("refused") == true && second.otherDatabase == "test")
        } else {
            second.cancel()
        }
        try await change(first) { first.move([.table(orders)], by: CGVector(dx: 40, dy: 30)) }
        first.write()
        #expect(first.canEdit && shelf.kept?.database == "shop" && shelf.kept?.board.places[orders] == places(first)[orders])
        guard fails else { return }
        server.fail(.details, with: nil)
        second.readFromOtherDatabase()
        try await settle(second)
        #expect(second.canEdit && second.reloadFailure == nil && first.otherDatabase == "shop" && places(second)[orders] == places(first)[orders])
    }

    // MARK: Undo

    /// The step back is taken before the new arrangement is on the screen.
    @Test func undoAtOnceTakesBackAnArrangement() async throws {
        let state = try await open()
        try await change(state) { state.move([.table(Self.id("orders"))], by: CGVector(dx: 900, dy: 700)) }
        let before = places(state)
        try await change(state) {
            state.edit(arranging: .all)
            state.undo()
        }
        #expect(places(state) == before)
        try await change(state) { state.redo() }
        #expect(places(state) != before)
    }

    /// An open card pushes it down, and it moves from where it is seen.
    @Test func aTableThatMadeRoomMovesWithThePointer() async throws {
        let (orders, customers) = (Self.id("orders"), Self.id("customers"))
        let tables = Server.shopTables.map {
            $0.ref.name == "customers" ? Server.table("customers", columns: ["id"] + (1...30).map { "field_\($0)" }) : $0
        }
        var kept = Self.shop
        kept.board.places = [customers: .zero, orders: CGPoint(x: 0, y: 240), Self.id("addresses"): CGPoint(x: 2_000, y: 0)]
        let note = DiagramBoard.Note(text: "a", table: nil, place: CGPoint(x: 0, y: 600))
        kept.board.notes = [note]
        let state = try await open(kept, on: DiagramServer(tables: tables, keys: Server.shopKeys))
        try await change(state) { state.toggleColumns(of: customers) }
        let pushed = try #require(places(state)[orders])
        #expect(pushed.y > 240)
        func corner() -> CGRect? { state.drawing.flatMap { $0.scene.frame(ofNote: note.id)?.offsetBy(dx: -$0.offset.dx, dy: -$0.offset.dy) } }
        let mark = try #require(corner())
        try await change(state) { state.move([.table(orders), .note(note.id)], by: CGVector(dx: 700, dy: 10)) }
        #expect(places(state)[orders] == CGPoint(x: pushed.x + 700, y: pushed.y + 10))
        #expect(corner()?.origin == CGPoint(x: mark.minX + 700, y: mark.minY + 10))
    }

    @Test func everyChangeCanBeUndoneAndDoneAgain() async throws {
        let server = Server.shop()
        let state = try await open(on: server)
        let orders = Self.id("orders"), customers = Self.id("customers")
        let note = DiagramBoard.Note(text: "a", table: customers, place: .zero)
        let changes: [() -> Void] = [
            { state.move([.table(orders)], by: CGVector(dx: 500, dy: 300)) },
            { state.edit { $0.add(.init(title: "A", color: 0, tables: [orders])) } },
            { state.put(note) },
            { state.move([.note(note.id)], by: CGVector(dx: 30, dy: -200)) },
            { state.toggleColumn("id", of: customers) },
            { state.toggleColumns(of: customers) },
            { state.edit(arranging: .all) },
            { state.edit(arranging: .some([orders, customers])) },
            { state.remove(customers) },
        ]
        func look() -> [String] {
            let columns = state.drawing?.cards.map { "\($0.id.rawValue) \($0.columns) \($0.frame)" } ?? []
            return columns + ["\(state.board?.areas ?? [])", "\(state.board?.notes ?? [])", "\(state.reading?.model.relationships.map(\.id).sorted() ?? [])"]
        }
        var looks = [look()]
        for body in changes {
            try await change(state, body)
            looks.append(look())
        }
        #expect(state.done.count == changes.count)
        let calls = server.calls
        for lookBefore in looks.dropLast().reversed() {
            try await change(state) { state.undo() }
            #expect(look() == lookBefore)
        }
        #expect(state.done.isEmpty)
        for lookAfter in looks.dropFirst() {
            try await change(state) { state.redo() }
            #expect(look() == lookAfter)
        }
        // The server is not needed for a step back.
        #expect(server.calls == calls)
    }

    @Test func tablesThatWereAddedGoWithUndo() async throws {
        let state = try await open()
        let before = places(state)
        state.add(.tables([TableRef(database: "public", name: "products")], nextTo: Self.id("orders")))
        try await Server.wait { state.canChange && state.reading?.model.tables.count == 4 }
        for (id, place) in before { #expect(places(state)[id] == place) }
        try await change(state) { state.undo() }
        #expect(places(state) == before)
        // The next reading does not bring it back.
        state.load()
        try await Server.wait { state.canChange }
        #expect(places(state) == before)
    }

    @Test func movesInARowAreAllKept() async throws {
        let state = try await open()
        let start = try #require(places(state)[Self.id("orders")])
        for _ in 1...5 { state.move([.table(Self.id("orders"))], by: CGVector(dx: 10, dy: 5)) }
        try await Server.wait { state.unshown == nil }
        #expect(places(state)[Self.id("orders")] == CGPoint(x: start.x + 50, y: start.y + 25))
    }

    // MARK: Changes of the database

    @Test func aTableThatIsGoneStaysWithItsNotes() async throws {
        var kept = Self.shop
        kept.tables.append(.init(schema: "public", name: "gone"))
        kept.board.notes = [.init(text: "why", table: Self.id("gone"), place: .zero)]
        let shelf = Shelf()
        let state = try await open(kept, shelf: shelf)
        #expect(state.reading?.model.tables.first { $0.id == Self.id("gone") }?.state == .missing)
        #expect(state.drawing?.scene.marks.count == 1)
        try await change(state) { state.remove(Self.id("gone")) }
        state.write()
        #expect(shelf.kept?.board.notes.isEmpty == true && shelf.kept?.tables.count == 3)
    }

    @Test func newTablesAreOfferedAndNotShown() async throws {
        let shelf = Shelf()
        let state = try await open(shelf: shelf)
        let listed = ["customers", "addresses", "orders", "order_items"].map { Server.object($0) }
        // What is there when it is looked at for the first time is not new.
        state.compare(with: listed)
        #expect(state.newTables.isEmpty)
        state.compare(with: listed + [Server.object("products")])
        #expect(state.newTables.map(\.name) == ["products"] && state.reading?.model.tables.count == 3)
        let before = places(state)
        state.addNewTables()
        try await Server.wait { state.canChange && state.reading?.model.tables.count == 4 }
        state.compare(with: listed + [Server.object("products")])
        #expect(state.newTables.isEmpty)
        for (id, place) in before { #expect(places(state)[id] == place) }

        state.compare(with: listed + ["products", "extra"].map { Server.object($0) })
        #expect(state.newTables.map(\.name) == ["extra"])
        state.dismissNewTables()
        state.write()
        let again = try await open(try #require(shelf.kept))
        again.compare(with: listed + ["products", "extra"].map { Server.object($0) })
        #expect(again.newTables.isEmpty)
    }

    @Test func nothingIsReadFromAnotherDatabase() async throws {
        let (server, shelf) = (Server.shop(), Shelf())
        let state = try await open(on: server, shelf: shelf, connectedTo: "test")
        #expect(server.calls.isEmpty)
        #expect(state.drawing?.cards.count == 3 && !state.canEdit && !state.canChange)
        let notice = DiagramText.otherDatabase("shop", now: "test")
        #expect(notice.contains("“shop”") && notice.contains("“test”"))
        state.write()
        #expect(shelf.writes == 0)
        state.readFromOtherDatabase()
        try await Server.wait { state.canChange }
        state.write()
        #expect(shelf.kept?.database == "test")
    }

    // MARK: The canvas

    /// A tab in a window that is not on the screen.
    private func canvas(of state: DiagramTabState, onKeep: ((String) -> Void)? = nil) async throws -> (NSWindow, DiagramCanvasView) {
        let size = CGSize(width: 900, height: 600)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: DiagramTabView(
            state: state, isConnectionLost: false, onKeep: onKeep, onTable: { _, _ in }
        ).frame(width: size.width, height: size.height))
        @MainActor func find(_ view: NSView) -> DiagramCanvasView? {
            if let canvas = view as? DiagramCanvasView { return canvas }
            for inner in view.subviews { if let canvas = find(inner) { return canvas } }
            return nil
        }
        try await Server.wait {
            window.contentView?.layoutSubtreeIfNeeded()
            guard let canvas = window.contentView.flatMap(find) else { return false }
            return canvas.drawing != nil && (canvas.editor != nil || !state.isKept)
        }
        return (window, try #require(window.contentView.flatMap(find)))
    }

    private func drag(_ canvas: DiagramCanvasView, from start: CGPoint, by distance: CGVector) throws {
        let steps: [(NSEvent.EventType, CGPoint)] = [
            (.leftMouseDown, start), (.leftMouseDragged, CGPoint(x: start.x + distance.dx, y: start.y + distance.dy)),
            (.leftMouseUp, CGPoint(x: start.x + distance.dx, y: start.y + distance.dy)),
        ]
        for (type, place) in steps {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: canvas.convert(place, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: canvas.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            default: canvas.mouseUp(with: event)
            }
        }
    }

    /// Its place below the table would cover the name of the group there.
    @Test func aNewNoteCoversNoTableAndNoNameOfAGroup() async throws {
        let state = try await open()
        let orders = Self.id("orders"), customers = Self.id("customers")
        try await change(state) { state.edit { $0.add(.init(title: "A", color: 0, tables: [customers])) } }
        let area = try #require(state.board?.areas.first?.id)
        let drawing = try #require(state.drawing)
        let table = try #require(drawing.frame(of: orders)), old = try #require(drawing.scene.frame(ofArea: area))
        let below = CGVector(dx: table.minX - old.minX, dy: table.maxY + DiagramBoard.noteGap + 40 - old.minY)
        try await change(state) { state.move([.area(area)], by: below) }

        let now = try #require(state.drawing), frame = try #require(now.frame(of: orders))
        let name = try #require(now.scene.frame(ofArea: area))
        func rect(_ place: CGPoint) -> CGRect { CGRect(x: frame.minX + place.x, y: frame.minY + place.y, width: 180, height: 54) }
        let under = rect(CGPoint(x: 0, y: frame.height + DiagramBoard.noteGap))
        #expect(under.intersects(name) && !now.cards.contains { $0.frame.intersects(under) })
        let note = rect(state.newNote(at: .zero, about: orders).place)
        #expect(!note.intersects(name) && !now.cards.contains { $0.frame.intersects(note) })
    }

    @Test func draggingMovesWhatIsUnderThePointer() async throws {
        let state = try await open()
        try await change(state) { state.edit { $0.add(.init(title: "A", color: 0, tables: [Self.id("orders"), Self.id("customers")])) } }
        let (window, canvas) = try await self.canvas(of: state)
        defer { window.contentView = nil }
        let area = try #require(state.board?.areas.first?.id)
        let before = places(state)
        let title = try #require(state.drawing?.scene.frame(ofArea: area))
        try drag(canvas, from: CGPoint(x: title.minX + 20, y: title.minY + 10), by: CGVector(dx: 30, dy: 20))
        try await Server.wait { state.unshown == nil }
        for (id, place) in places(state) {
            let isInside = id != Self.id("addresses"), old = try #require(before[id])
            #expect(abs(place.x - old.x - (isInside ? 30 : 0)) <= 1 && abs(place.y - old.y - (isInside ? 20 : 0)) <= 1)
        }
    }

    /// Nothing moves on a diagram without a name, and it says why once.
    @Test func draggingATableOffersToKeepTheDiagram() async throws {
        let loader = DiagramLoader(.table(Server.object("orders")), session: Server.shop().session(), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600)))
        let state = DiagramTabState(loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName())
        state.load()
        try await Server.wait { state.canKeep }
        let (window, canvas) = try await self.canvas(of: state, onKeep: { _ in })
        defer { window.contentView = nil }
        let (before, frame) = (places(state), try #require(state.drawing?.frame(of: Self.id("orders"))))
        try drag(canvas, from: CGPoint(x: 1, y: 1), by: CGVector(dx: 30, dy: 20))
        #expect(state.keepingHint == nil)
        let title = CGPoint(x: frame.minX + 20, y: frame.minY + 10)
        try drag(canvas, from: title, by: CGVector(dx: 30, dy: 20))
        #expect(state.keepingHint == true && places(state) == before)
        state.keepingHint = false
        try drag(canvas, from: title, by: CGVector(dx: 30, dy: 20))
        #expect(state.keepingHint == false)
    }

    @Test func theMenuHasWhatTheMouseDoes() async throws {
        let state = try await open()
        let (window, canvas) = try await self.canvas(of: state)
        defer { window.contentView = nil }
        let orders = DiagramTarget.table(Self.id("orders"))
        canvas.choose([Self.id("orders"), Self.id("customers")])
        let titles = canvas.menu(for: orders).items.map(\.title)
        for title in ["Columns", "Add Note…", "New Group of 2 Tables…", "Arrange Selected Tables"] { #expect(titles.contains(title)) }
        #expect(canvas.menu(for: nil).items.map(\.title).contains("Arrange All Tables"))

        canvas.select(orders)
        let before = try #require(places(state)[Self.id("orders")])
        canvas.nudge(by: CGVector(dx: 16, dy: 0))
        try await Server.wait { state.unshown == nil }
        #expect(places(state)[Self.id("orders")]?.x == before.x + 16)
        #expect(canvas.validateUserInterfaceItem(NSMenuItem(title: "", action: #selector(DiagramCanvasView.undo(_:)), keyEquivalent: "")))
    }

    @Test func aLinkOpensOnlyWithAClick() async throws {
        let state = try await open()
        try await change(state) { state.put(.init(text: "[docs](https://example.com/a)", table: nil, place: CGPoint(x: -300, y: 0))) }
        let (window, canvas) = try await self.canvas(of: state)
        defer { window.contentView = nil }
        var opened: [URL] = []
        canvas.openLink = { opened.append($0) }
        canvas.enclosingScrollView?.magnification = 1
        let note = try #require(state.board?.notes.first?.id)
        let frame = try #require(state.drawing?.scene.frame(ofNote: note))
        let place = CGPoint(x: frame.minX + NoteText.padding + 4, y: frame.minY + NoteText.padding + 8)
        canvas.point(at: place)
        canvas.go(to: .note(note))
        #expect(opened.isEmpty)
        try drag(canvas, from: place, by: .zero)
        #expect(opened.map(\.absoluteString) == ["https://example.com/a"])
    }

    @Test func voiceOverReadsNotesAndGroups() async throws {
        let state = try await open()
        try await change(state) { state.edit { board in
            board.add(.init(title: "Sales", color: 0, tables: [Self.id("orders")]))
            board.notes = [.init(text: "Archived", table: Self.id("orders"), place: .zero)]
        } }
        let (window, canvas) = try await self.canvas(of: state)
        defer { window.contentView = nil }
        let labels = (canvas.accessibilityChildren() ?? []).compactMap { ($0 as? DiagramElement)?.accessibilityLabel() }
        #expect(labels.contains("group Sales, orders") && labels.contains("note on orders, Archived"))
    }

    // MARK: The workspace

    @Test func aDiagramIsListedWithItsConnection() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DiagramKeptTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.openSampleDatabase(dataDirectory: folder)
        let object = try #require(vm.objects.first { $0.name == "orders" })
        vm.openDiagram(of: object)
        func state() throws -> DiagramTabState {
            guard case .diagram(let state)? = vm.activeTab else { throw DriverError.notConnected }
            return state
        }
        let opened = try state()
        try await Server.wait { opened.canKeep }
        vm.keepDiagram(opened, named: " Orders ")
        #expect(vm.savedDiagrams.map(\.name) == ["Orders"])
        let kept = try state()
        #expect(kept !== opened && kept.name == "Orders")
        // It takes the place of the one without a name.
        #expect(!vm.tabs.contains { $0.id == WorkspaceTab.diagram(opened).id })
        try await Server.wait { kept.canChange }
        #expect(kept.drawing?.frames == opened.drawing?.frames)
        let orders = DiagramNodeID(TableRef(name: "orders"))
        kept.move([.table(orders)], by: CGVector(dx: 40, dy: 40))
        let place = kept.board?.places[orders]

        // The change is there after a disconnect a moment later, also under
        // another name of the connection.
        let id = try #require(vm.savedDiagrams.first)
        vm.renameDiagram(id.id, to: "All orders")
        #expect(kept.name == "All orders")
        vm.disconnect()
        #expect(vm.savedDiagrams.isEmpty)
        var profile = try #require(vm.profiles.first { $0.filePath == SampleDatabase.fileURL(in: folder).path })
        profile.name = "renamed"
        vm.save(profile: profile, secrets: ConnectionSecrets())
        await vm.openSampleDatabase(dataDirectory: folder)
        #expect(vm.savedDiagrams.map(\.name) == ["All orders"])
        vm.openSavedDiagram(id.id)
        let again = try state()
        try await Server.wait { again.canChange }
        #expect(again.otherDatabase == nil && again.board?.places[orders] == place)

        vm.duplicateDiagram(try #require(vm.savedDiagrams.first))
        #expect(vm.savedDiagrams.map(\.name) == ["All orders", "All orders copy"])
        // One that a newer app wrote is not opened, and not changed.
        let copy = try #require(vm.savedDiagrams.last)
        var newer = try #require(again.kept())
        newer.format = KeptDiagram.format + 1
        try vm.store?.updateDiagram(id: copy.id, database: newer.database, content: JSONEncoder().encode(newer))
        vm.openSavedDiagram(copy.id)
        #expect(vm.quickActionError == DiagramText.unreadable(copy.name))
        #expect(!vm.tabs.contains { $0.id == WorkspaceTab.diagramID(ofSaved: copy.id) })
        vm.deleteDiagram(id.id)
        #expect(vm.savedDiagrams.map(\.name) == ["All orders copy"])
        #expect(!vm.tabs.contains { $0.id == WorkspaceTab.diagramID(ofSaved: id.id) })
        vm.disconnect()
    }

    @Test func aDiagramDeletedInOneWindowCanBeSavedAgainInTheOther() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DiagramKeptTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("store.sqlite").path
        func state(_ vm: WorkspaceViewModel) throws -> DiagramTabState {
            guard case .diagram(let state)? = vm.activeTab else { throw DriverError.notConnected }
            return state
        }
        let one = try WorkspaceViewModel(storePath: path)
        await one.openSampleDatabase(dataDirectory: folder)
        one.openDiagram(of: try #require(one.objects.first { $0.name == "orders" }))
        let opened = try state(one)
        try await Server.wait { opened.canKeep }
        one.keepDiagram(opened, named: "Orders")
        let first = try state(one), id = try #require(one.savedDiagrams.first?.id)
        try await settle(first)
        let two = try WorkspaceViewModel(storePath: path)
        await two.openSampleDatabase(dataDirectory: folder)
        two.openSavedDiagram(id)
        let second = try state(two)
        try await settle(second)
        try await settle(first, second)

        try await change(first) { first.put(.init(text: "why", table: nil, place: CGPoint(x: -300, y: 0))) }
        try await settle(first, second)
        one.renameDiagram(id, to: "All orders")
        #expect(first.name == "All orders" && second.name == "All orders" && !second.canKeep)
        #expect(two.savedDiagrams.map(\.name) == ["All orders"])
        one.deleteDiagram(id)
        #expect(one.savedDiagrams.isEmpty && two.savedDiagrams.isEmpty)
        #expect(!one.tabs.contains { $0.id == WorkspaceTab.diagramID(ofSaved: id) })
        #expect(second.document.isDeleted && second.canKeep)
        let orders = DiagramNodeID(TableRef(name: "orders"))
        try await change(second) { second.move([.table(orders)], by: CGVector(dx: 40, dy: 40)) }
        second.write()
        #expect(try two.store?.savedDiagram(id: id) == nil)

        func stored() throws -> KeptDiagram? {
            try two.store?.savedDiagram(id: id).map { try JSONDecoder().decode(KeptDiagram.self, from: $0.content) }
        }
        two.keepDiagram(second, named: "Orders again")
        #expect(one.savedDiagrams.map(\.name) == ["Orders again"] && two.savedDiagrams == one.savedDiagrams)
        #expect(second.name == "Orders again" && !second.document.isDeleted)
        let again = try #require(try stored())
        #expect(again.board.notes.map(\.text) == ["why"] && again.board.places[orders] == second.board?.places[orders])
        try await change(second) { second.undo() }
        second.write()
        #expect(try stored()?.board.places[orders] == second.board?.places[orders])

        // It goes with its connection, and cannot be saved again then.
        let profile = try #require(two.activeProfileID)
        try two.store?.deleteProfile(id: profile)
        try await change(second) { second.redo() }
        second.write()
        #expect(second.document.isDeleted)
        two.keepDiagram(second, named: "Orders")
        #expect(two.quickActionError == DiagramText.connectionDeleted && second.document.isDeleted)
        one.disconnect()
        two.disconnect()
    }
}
