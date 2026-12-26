import BerryDriverKit
import CoreGraphics
import Foundation
import Testing

@testable import BerryDiagram

@Suite("Diagram board")
struct DiagramBoardTests {
    private static func id(_ name: String) -> DiagramNodeID { DiagramNodeID(TableRef(name: name)) }

    private func layout(_ model: DiagramModel) throws -> DiagramLayoutResult {
        try DiagramLayout.arrange(model, measuring: FixedWidthText())
    }

    private func placed(_ board: DiagramBoard, _ model: DiagramModel, _ content: CardContent = CardContent(), beside: String? = nil) throws -> PlacedBoard {
        try board.placed(model, content: content, beside: beside.map(Self.id), measuring: FixedWidthText())
    }

    private func frame(_ name: String, _ placed: PlacedBoard) throws -> CGRect {
        try #require(placed.layout.cards.first { $0.id == Self.id(name) }?.frame)
    }

    private func overlaps(_ placed: PlacedBoard) -> Int {
        let frames = placed.layout.cards.map(\.frame)
        return frames.indices.reduce(0) { count, one in count + frames[..<one].count { $0.intersects(frames[one]) } }
    }

    /// Lines level or upright, from the parent's side to the child's.
    private func check(_ placed: PlacedBoard) {
        let cards = placed.layout.cards.map(\.frame)
        for route in placed.layout.routes {
            for (from, to) in zip(route.points, route.points.dropFirst()) { #expect(from.x == to.x || from.y == to.y) }
            for end in [route.points.first, route.points.last].compactMap({ $0 }) {
                #expect(cards.contains { (abs($0.minX - end.x) < 0.5 || abs($0.maxX - end.x) < 0.5) && $0.minY < end.y && end.y < $0.maxY })
            }
            #expect(route.points.allSatisfy { $0.x >= 0 && $0.y >= 0 })
        }
    }

    // MARK: Places

    @Test(arguments: DiagramSample.all)
    func aBoardLooksLikeTheDiagramItWasMadeOf(sample: DiagramSample) throws {
        let layout = try self.layout(sample.model)
        let placed = try self.placed(DiagramBoard(layout), sample.model)
        let shift = placed.offset
        for (card, before) in zip(placed.layout.cards, layout.cards) {
            #expect(card.frame == before.frame.offsetBy(dx: shift.dx, dy: shift.dy))
        }
        // The lines are the ones that were laid out, and none is drawn anew.
        #expect(placed.board.routes == layout.routes)
        check(placed)
    }

    @Test func aMovedTableTakesOnlyItsOwnLinesAlong() throws {
        let model = DiagramSample.shop.model
        var board = DiagramBoard(try layout(model))
        let table = try #require(model.relationships.first { $0.child != $0.parent }).child
        let before = board
        board.places[table]?.x += 300
        board.places[table]?.y -= 1000
        let placed = try self.placed(board, model)
        check(placed)
        #expect(placed.board.places == board.places)
        for (route, old) in zip(placed.board.routes, before.routes) {
            let key = try #require(model.relationships.first { $0.id == route.id })
            #expect((route == old) == (key.child != table && key.parent != table))
        }
    }

    @Test(arguments: [CGPoint(x: 900, y: 40), CGPoint(x: -900, y: 40), CGPoint(x: 20, y: 700), CGPoint(x: 0, y: 0)])
    func aLineReachesItsRowsWhereverTheTableIs(place: CGPoint) throws {
        for sample in [DiagramSample.compositeKey, .selfReference, .twoKeysToOneTable, .sharedKeyColumn] {
            var board = DiagramBoard(try layout(sample.model))
            let table = try #require(sample.model.tables.last?.id)
            board.places[table] = place
            let placed = try self.placed(board, sample.model)
            check(placed)
            #expect(placed.layout.routes.count == sample.model.relationships.count)
        }
    }

    @Test func aTableThatIsAddedCoversNoOther() throws {
        let model = DiagramSample.shop.model
        var board = DiagramBoard(try layout(model))
        let added = model.tables.prefix(12).map(\.id)
        for id in added { board.places[id] = nil }
        let kept = board.places
        let placed = try self.placed(board, model)
        #expect(overlaps(placed) == 0)
        #expect(placed.board.places.count == model.tables.count)
        for (id, place) in kept { #expect(placed.board.places[id] == place) }
        let beside = try board.placed(model, content: CardContent(), beside: model.tables.last?.id, measuring: FixedWidthText())
        #expect(overlaps(beside) == 0)
    }

    @Test func aCardThatIsOpenedMovesOthersOnlyWhileItIsOpen() throws {
        let columns = ["id*"] + (1...20).map { "field_\($0)" }
        let model = DiagramSample("open", [SampleTable("a", columns), SampleTable("b", ["id*"]), SampleTable("c", ["id*"])]).model
        var board = DiagramBoard()
        board.places = [Self.id("a"): .zero, Self.id("b"): CGPoint(x: 10, y: 120), Self.id("c"): CGPoint(x: 900, y: 120)]
        let open = try placed(board, model, CardContent(expanded: [Self.id("a")]))
        #expect(overlaps(open) == 0)
        #expect(try frame("b", open).minY > frame("a", open).maxY)
        #expect(try frame("c", open).minY == 120)
        #expect(open.board.places == board.places)
        #expect(try frame("b", placed(open.board, model)).minY == 120)
    }

    /// A long name makes the open card wider than the folded one.
    @Test func aCardThatIsOpenedCoversNoneBesideIt() throws {
        let columns = ["id*"] + (1...20).map { "a_rather_long_name_of_a_column_\($0)" }
        let model = DiagramSample("open", ["a", "b", "c", "d"].map { SampleTable($0, $0 == "a" ? columns : ["id*"]) }).model
        var board = DiagramBoard()
        let folded = try frame("a", placed(board, model, CardContent(columns: [Self.id("a"): ["id"]])))
        let beside = folded.width + DiagramBoard.gap
        board.places = [
            Self.id("a"): .zero, Self.id("b"): CGPoint(x: beside, y: 0), Self.id("c"): CGPoint(x: beside, y: -40),
            Self.id("d"): CGPoint(x: beside, y: 200),
        ]
        let open = try placed(board, model, CardContent(expanded: [Self.id("a")]))
        #expect(try frame("a", open).width > beside)
        #expect(overlaps(open) == 0)
        #expect(open.board.places == board.places)
    }

    /// Each finds a place of its own, in the order they had.
    @Test(arguments: [2, 3]) func theTablesBelowACardThatIsOpenedCoverNoneOfEachOther(count: Int) throws {
        let columns = ["id*"] + (1...40).map { "field_\($0)" }, below = ["b", "c", "d"].prefix(count)
        let model = DiagramSample("open", (["a"] + below).map { SampleTable($0, $0 == "a" ? columns : ["id*"]) }).model
        var board = DiagramBoard()
        board.places[Self.id("a")] = .zero
        for (index, name) in below.enumerated() { board.places[Self.id(name)] = CGPoint(x: 0, y: 100 * (index + 1)) }
        let open = try placed(board, model, CardContent(expanded: [Self.id("a")]))
        #expect(try frame("a", open).height > 400)
        #expect(overlaps(open) == 0)
        let heights = try below.map { try frame($0, open).minY }
        #expect(heights == heights.sorted())
    }

    // MARK: Arranging

    @Test func someTablesAreArrangedAndTheRestStays() throws {
        let model = DiagramSample.shop.model
        let start = DiagramBoard(try layout(model))
        let now = try placed(start, model)
        let frames = Dictionary(uniqueKeysWithValues: now.layout.cards.map { ($0.id, $0.frame) })
        let some = Set(model.tables.prefix(6).map(\.id))
        var board = start
        try board.arrange(some, of: model, content: CardContent(), among: frames, timeLimit: nil, measuring: FixedWidthText())
        for (id, place) in start.places where !some.contains(id) { #expect(board.places[id] == place) }
        let placed = try self.placed(board, model)
        #expect(overlaps(placed) == 0)
        check(placed)

        for id in some { board.places[id] = CGPoint(x: 5000, y: 5000) }
        try board.arrange(of: model, content: CardContent(), among: [:], timeLimit: nil, measuring: FixedWidthText())
        #expect(board.places == start.places && board.routes == start.routes)
    }

    // MARK: Areas and notes

    @Test func anAreaIsAroundItsTablesAndATableIsInOne() throws {
        let model = DiagramSample.chain.model
        var board = DiagramBoard(try layout(model))
        let ids = model.tables.map(\.id)
        board.add(.init(title: "One", color: 0, tables: [ids[0], ids[1]]))
        board.add(.init(title: "Two", color: 1, tables: [ids[1], ids[2]]))
        #expect(board.areas.map(\.tables) == [[ids[0]], [ids[1], ids[2]]])
        let placed = try self.placed(board, model)
        let scene = DiagramScene(placed, of: model, measuring: FixedWidthText())
        for (area, frame) in placed.areas {
            for card in placed.layout.cards where area.tables.contains(card.id) { #expect(frame.contains(card.frame)) }
            #expect(scene.target(at: CGPoint(x: frame.minX + 4, y: frame.minY + 4), zoom: 1) == .area(area.id))
        }
        board.remove(ids[0])
        #expect(board.areas.map(\.title) == ["Two"])
    }

    @Test func aNoteGoesWithItsTable() throws {
        let model = DiagramSample.chain.model
        var board = DiagramBoard(try layout(model))
        let table = model.tables[0].id
        board.notes = [
            .init(text: "about it", table: table, place: CGPoint(x: 0, y: -60)), .init(text: "free", table: nil, place: CGPoint(x: -500, y: 10)),
        ]
        func note(_ index: Int, _ placed: PlacedBoard) -> CGRect { placed.notes[index].frame.offsetBy(dx: -placed.offset.dx, dy: -placed.offset.dy) }
        let before = try placed(board, model)
        #expect(before.layout.cards.allSatisfy { $0.frame.minX >= 0 } && before.notes.allSatisfy { $0.frame.minX >= 0 && $0.frame.minY >= 0 })
        board.places[table]?.x += 100
        let after = try placed(board, model)
        #expect(note(0, after) == note(0, before).offsetBy(dx: 100, dy: 0) && note(1, after) == note(1, before))
        board.remove(table)
        #expect(board.notes.map(\.text) == ["free"])
    }

    /// A table got another name, or a planned one was made.
    @Test func whatAPersonMadeFollowsANewName() throws {
        let model = DiagramSample.chain.model
        var board = DiagramBoard(try layout(model))
        let (old, new) = (model.tables[0].id, Self.id("renamed"))
        let place = try #require(board.places[old])
        board.areas = [.init(title: "One", color: 0, tables: [old])]
        board.notes = [.init(text: "about it", table: old, place: .zero), .init(text: "free", table: nil, place: .zero)]
        board.columns = [old: ["id"]]
        board.follow([old: new])
        #expect(board.places[new] == place && board.places[old] == nil)
        #expect(board.places.count == model.tables.count)
        #expect(board.areas.map(\.tables) == [[new]])
        #expect(board.notes.map(\.table) == [new, nil])
        #expect(board.columns == [new: ["id"]])
    }

    @Test func aNoteIsWrittenInShortMarkdown() throws {
        let text = NoteText("**Paid** orders only, see [docs](https://example.com/a) and `status`\n- one\n- *two*", measuring: FixedWidthText())
        #expect(text.pieces.first?.text.role == .noteStrong && text.pieces.first?.text.string == "Paid")
        #expect(text.pieces.contains { $0.link?.absoluteString == "https://example.com/a" && $0.text.string == "docs" })
        #expect(text.pieces.contains { $0.text.role == .noteCode && $0.text.string == "status" })
        #expect(text.pieces.contains { $0.text.string.hasPrefix("• ") })
        #expect(text.pieces.contains { $0.text.role == .noteEmphasis && $0.text.string == "two" })
        for piece in text.pieces { #expect(piece.text.x + piece.text.width <= text.size.width - NoteText.padding + 0.5) }
        #expect(text.size.width <= NoteText.widest + 2 * NoteText.padding)
    }

    /// Nothing is fetched to draw it, and no click opens a file or a program.
    @Test(arguments: ["[a](file:///etc/passwd)", "[a](x-apple.systempreferences:)", "[a](javascript:alert)", "![a](https://example.com/a.png)"])
    func aNoteOpensNothingButPagesAndMail(markdown: String) {
        #expect(NoteText(markdown, measuring: FixedWidthText()).pieces.allSatisfy { $0.link == nil })
    }

    @Test func aVeryLongNoteEnds() {
        let text = NoteText(String(repeating: "word\n", count: 1000), measuring: FixedWidthText())
        #expect(text.pieces.count <= NoteText.lineLimit && text.pieces.last?.text.string == "word…")
        #expect(text.size.height <= NoteText.lineHeight * CGFloat(NoteText.lineLimit) + 2 * NoteText.padding)
        // Nothing is left out after the last line that fits.
        let whole = NoteText(String(repeating: "word\n", count: NoteText.lineLimit), measuring: FixedWidthText())
        #expect(whole.pieces.last?.text.string == "word")
    }

    @Test func aBoardIsTheSameAfterItWasWritten() throws {
        let model = DiagramSample.shop.model
        var board = DiagramBoard(try layout(model))
        board.add(.init(title: "Sales", color: 2, tables: [model.tables[0].id]))
        board.notes = [.init(text: "a", table: model.tables[1].id, place: .zero)]
        board.columns = [model.tables[0].id: ["id"]]
        #expect(try JSONDecoder().decode(DiagramBoard.self, from: JSONEncoder().encode(board)) == board)
    }

    @Test func onlyTheChosenColumnsAreOnACard() throws {
        let model = DiagramSample("columns", [SampleTable("a", ["id*", "x", "y"])]).model
        let layout = try DiagramBoard().placed(model, content: CardContent(columns: [Self.id("a"): ["y"]]), measuring: FixedWidthText()).layout
        #expect(layout.cards.map(\.columns) == [[2]] && layout.cards.map(\.hiddenColumnCount) == [2])
    }
}
