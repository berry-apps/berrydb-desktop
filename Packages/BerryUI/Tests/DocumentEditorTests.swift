import AppKit
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import SwiftUI
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryUI

/// A store that holds one document and records what is written.
private actor OneDocumentConnection: DataSourceConnection {
    private struct NoIntrospector: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    struct Refused: LocalizedError {
        var errorDescription: String? { "Document failed validation" }
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var document: BerryDocument?

        init(_ document: BerryDocument?) { self.document = document }

        var current: BerryDocument? {
            get { lock.withLock { document } }
            set { lock.withLock { document = newValue } }
        }
    }

    nonisolated let id = UUID()
    private nonisolated let stored: Box
    /// How many documents an update finds.
    private let affected: Int
    private let refuses: Bool
    /// Whether the answer to a write is lost with an SSH tunnel.
    private let losesAnswers: Bool
    private(set) var writes: [DataSourceChangeSet] = []

    init(stored: BerryDocument?, affected: Int = 1, refuses: Bool = false, losesAnswers: Bool = false) {
        self.losesAnswers = losesAnswers
        self.stored = Box(stored)
        self.affected = affected
        self.refuses = refuses
    }

    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        let documents = stored.current.map { [$0] } ?? []
        return AsyncThrowingStream { continuation in
            if !documents.isEmpty { continuation.yield(.items(documents)) }
            continuation.yield(.complete(DataSourceStats(itemsReturned: documents.count, duration: .zero)))
            continuation.finish()
        }
    }

    /// Somebody else changes the document.
    nonisolated func put(_ document: BerryDocument?) { stored.current = document }

    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        if refuses { throw Refused() }
        if losesAnswers { throw DriverError.writeOutcomeUnknown }
        writes.append(change)
        return DataSourceWriteResult(affectedCount: affected)
    }

    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { NoIntrospector() }
    func ping() async -> Bool { true }
    func close() async {}
}

@MainActor
@Suite("Document editor")
struct DocumentEditorTests {
    private static let everyType = BerryDocument.object([
        ("_id", .objectID("56e1fc72e0c917e9c4714161")), ("name", .string("ann")), ("int", .int(5)), ("long", .int64(5)),
        ("double", .double(5)), ("price", .bson(.decimal128(Decimal128("19.90")!))), ("yes", .bool(true)),
        ("at", .date(milliseconds: 1_769_851_800_123)), ("distant", .date(milliseconds: .max)), ("nothing", .null),
        ("bytes", .binary(Data([0xFF, 0x00]))), ("pattern", .bson(.regularExpression(pattern: "^a", options: "i"))),
        ("nested", .object([("b", .int(1)), ("a.b", .int64(2)), ("$c", .null)])),
        ("list", .array([.int(1), .object([("x", .int(2))]), .string("z")])), ("last", .int(0)),
    ])

    private func makeEditor(
        _ document: BerryDocument = Self.everyType, isNew: Bool = false, canWrite: Bool = true, kind: DataSourceKind = .document,
        connection: (any DataSourceConnection)? = nil
    ) -> DocumentEditor {
        let state = CollectionTabState(
            ref: CollectionRef(database: "shop", name: "users"), kind: kind,
            connection: connection ?? OneDocumentConnection(stored: document)
        )
        return DocumentEditor(document, isNew: isNew, canWrite: canWrite, collection: state)
    }

    private func path(_ editor: DocumentEditor, _ names: String...) throws -> [Int] {
        var path: [Int] = []
        for name in names {
            let count = editor.document.value(at: path).map { value -> Int in
                switch value {
                case .object(let fields): fields.count
                case .array(let items): items.count
                default: 0
                }
            } ?? 0
            let index = (0..<count).first { editor.name(at: path + [$0]) == name }
            path.append(try #require(index, "no field \(name)"))
        }
        return path
    }

    private func value(_ editor: DocumentEditor, _ names: String...) -> BerryDocument? {
        editor.document.value(at: names)
    }

    private func names(_ editor: DocumentEditor) -> [String] { editor.rows.map(\.name) }

    // MARK: Tree

    @Test func onlyWhatIsOpenIsShown() throws {
        let editor = makeEditor()
        #expect(editor.rows.count == 15)
        #expect(!editor.hasChanges)
        let nested = try path(editor, "nested")
        editor.toggle(nested)
        #expect(Array(names(editor)[12...16]) == ["nested", "b", "a.b", "$c", "list"])
        editor.selection = nested + [1]
        #expect(editor.move(into: false))
        #expect(editor.selection == nested)
        #expect(editor.move(into: false))
        #expect(editor.rows.count == 15)
        #expect(!editor.move(into: false))
        // Looking at a document changes nothing.
        #expect(!editor.hasChanges && editor.undoName == nil)
    }

    /// Several megabytes: a list of many values, and one long text.
    @Test func aLargeDocumentCostsWhatIsShown() throws {
        let items = (0..<100_000).map { BerryDocument.object([("n", .int(Int64($0))), ("text", .string("some text"))]) }
        let long = String(repeating: "xin chào\n", count: 400_000)
        let editor = makeEditor(.object([("_id", .int(1)), ("items", .array(items)), ("long", .string(long))]))
        let list = try path(editor, "items")
        editor.toggle(list)
        #expect(editor.rows.count == 3 + DocumentEditor.childrenShown + 1)
        let rest = try #require(editor.rows.first { if case .more = $0.content { true } else { false } })
        #expect(rest.content == .more(100_000 - DocumentEditor.childrenShown))
        // The line stands for values that are not shown, not for one of them.
        editor.remove(rest.id)
        #expect(!editor.canChange(rest.id) && !editor.hasChanges)
        editor.showMore(below: rest)
        #expect(editor.rows.count == 3 + 2 * DocumentEditor.childrenShown + 1)

        let row = try #require(editor.rows.last)
        guard case .value(let text, _) = row.content else {
            Issue.record("expected the long text")
            return
        }
        #expect(text.count == DocumentEditor.longestText + 1 && !text.contains("\n"))
        // Opened, it is there as a whole.
        editor.open(row.id)
        #expect(editor.openValue?.text == long)
    }

    // MARK: Types

    @Test func theTextGivesBackEveryType() throws {
        let editor = makeEditor()
        editor.show(.text)
        #expect(editor.mode == .text)
        editor.text += "\n"
        editor.show(.fields)
        #expect(editor.mode == .fields && !editor.hasChanges)
        #expect(editor.document.isStored(like: Self.everyType))
    }

    /// What is entered in the field of a type, and the value it becomes.
    private nonisolated static let entered: [(String, String, BerryDocument)] = [
        ("int", "6", .int(6)), ("long", "6", .int64(6)), ("double", "6", .double(6)),
        ("price", "20.10", .bson(.decimal128(Decimal128("20.10")!))), ("yes", "false", .bool(false)), ("name", "5", .string("5")),
        ("at", "2026-02-01", .date(milliseconds: 1_769_904_000_000)),
        ("at", "2026-01-31T16:30:00+07:00", .date(milliseconds: 1_769_851_800_000)),
        // Null has no text of its own, so any value can be written for it.
        ("nothing", "{\"$numberLong\": \"7\"}", .int64(7)), ("nothing", "\"x\"", .string("x")),
    ]

    /// Entering a value never makes it one of another type.
    @Test(arguments: entered)
    func aValueKeepsItsType(field: String, text: String, expected: BerryDocument) throws {
        let editor = makeEditor()
        #expect(try editor.enter(text, at: path(editor, field)) == nil)
        #expect(value(editor, field)?.isStored(like: expected) == true)
        #expect(editor.undoName != nil && editor.hasChanges)
        editor.undo()
        #expect(editor.document.isStored(like: Self.everyType) && !editor.hasChanges)
        editor.redo()
        #expect(value(editor, field)?.isStored(like: expected) == true)
    }

    @Test(arguments: [
        ("int", "5000000000"), ("int", "1.5"), ("long", "abc"), ("double", ""), ("yes", "perhaps"), ("at", "yesterday"),
        ("nothing", "abc"),
    ]) func aTextOfAnotherTypeIsRefused(field: String, text: String) throws {
        let editor = makeEditor()
        let reason = try #require(try editor.enter(text, at: path(editor, field)))
        #expect(reason.contains("“\(text)”"))
        #expect(!editor.hasChanges)
    }

    /// A date outside the calendar is shown as it is typed.
    @Test(arguments: [Int64.max, .min, 253_402_300_800_000])
    func aFarDateIsShownAsItsMilliseconds(milliseconds: Int64) {
        let date = BerryDocument.date(milliseconds: milliseconds)
        #expect(date.gridCellString == ExtendedJSON.text(date))
        #expect(date.gridCellString.contains("\"\(milliseconds)\""))
    }

    /// Dates go through the input of the grid, which shows them in its form.
    @Test(arguments: ["at", "distant", "name", "int", "yes", "nothing"])
    func anInputThatIsLeftChangesNothing(field: String) throws {
        let editor = makeEditor()
        editor.open(try path(editor, field))
        let input = try #require(editor.input)
        #expect(input.part == .value)
        #expect(input.model.accept())
        editor.inputEnded(.accepted)
        #expect(!editor.hasChanges && editor.input == nil)
    }

    @Test func aTypeIsChangedOnPurpose() throws {
        let editor = makeEditor()
        let int = try path(editor, "int")
        let possible = editor.types(at: int).filter(\.isPossible).map(\.id)
        #expect(possible.contains(.int64) && possible.contains(.string) && !possible.contains(.boolean))
        #expect(editor.setType(.int64, at: int) == nil)
        #expect(value(editor, "int")?.isStored(like: .int64(5)) == true)
        #expect(editor.setType(.boolean, at: int) != nil)
        #expect(value(editor, "int")?.isStored(like: .int64(5)) == true)
    }

    // MARK: Fields

    @Test func fieldsAreAddedRenamedAndRemoved() throws {
        let editor = makeEditor()
        editor.selection = try path(editor, "nested", "b")
        editor.add(.int64)
        #expect(editor.input?.part == .name)
        #expect(value(editor, "nested", "field") == .int64(0))
        let model = try #require(editor.input?.model)
        // A name that is taken is refused where it is typed.
        model.text = "b"
        #expect(!model.accept() && model.problem != nil)
        model.text = "new"
        #expect(model.accept())
        editor.inputEnded(.accepted)
        // The value is asked for next.
        #expect(editor.input?.part == .value)
        #expect(value(editor, "nested", "new") == .int64(0))
        editor.inputEnded(.cancelled)

        editor.selection = try path(editor, "list")
        editor.add(.boolean)
        editor.inputEnded(.accepted)
        #expect(value(editor, "list", "3") == .bool(false))

        let first = try path(editor, "list", "0")
        editor.remove(first)
        #expect(value(editor, "list") == .array([.object([("x", .int(2))]), .string("z"), .bool(false)]))
        #expect(editor.selection == first)
    }

    /// What the toolbar changes is on the screen, and so is the row that the
    /// input of a new field opens at.
    @Test func aFieldIsAddedWhereItCanBeSeen() throws {
        let deep = BerryDocument.object([
            ("_id", .int(1)), ("a", .object([("b", .object([("c", .int(1)), ("d", .object([]))]))])),
        ])
        let editor = makeEditor(deep)
        let a = try path(editor, "a"), b = try path(editor, "a", "b")
        editor.toggle(a)
        editor.toggle(b)
        editor.selection = b + [0]
        editor.toggle(a)
        #expect(editor.selection == a)
        // As after an undo, which brings back what was chosen.
        editor.selection = b + [0]
        editor.add(.string)
        let input = try #require(editor.input)
        #expect(input.path == b + [2] && editor.selection == input.path)
        #expect(editor.rows.contains { $0.id == input.path })
        editor.inputEnded(.left)
        #expect(value(editor, "a", "b", "field") == .string(""))

        // Closed around it, an input ends and leaves the way free.
        editor.askForName(b + [2])
        #expect(editor.input != nil)
        editor.toggle(a)
        #expect(editor.input == nil && editor.selection == a)
        editor.selection = b + [1]
        editor.add(.boolean)
        #expect(value(editor, "a", "b", "d", "field") == .bool(false))
        #expect(editor.rows.contains { $0.id == b + [1, 0] })
    }

    @Test func anItemAddedToALongListIsShownWithoutTheOthers() throws {
        let items = (0..<100_000).map { BerryDocument.int(Int64($0)) }
        let editor = makeEditor(.object([("_id", .int(1)), ("items", .array(items))]))
        let list = try path(editor, "items")
        editor.selection = list
        editor.add(.int64)
        editor.inputEnded(.left)
        editor.selection = list
        editor.add(.object)
        #expect(editor.rows.count == 2 + DocumentEditor.childrenShown + 1 + 2)
        #expect(editor.rows.suffix(2).map(\.id) == [list + [100_000], list + [100_001]])
        let rest = try #require(editor.rows.first { if case .more = $0.content { true } else { false } })
        #expect(rest.content == .more(100_000 - DocumentEditor.childrenShown))
        // They move up with the others, and what is chosen next is shown.
        editor.remove(list + [0])
        #expect(editor.rows.last?.id == list + [100_000])
        editor.remove(list + [100_000])
        editor.remove(list + [99_999])
        #expect(editor.selection == list)
        #expect(editor.rows.count == 2 + DocumentEditor.childrenShown + 1)
    }

    /// The part for the fields can be anything while the document is text.
    @Test func addingToWhatHasNoFieldsSaysWhy() {
        let editor = makeEditor(.object([("_id", .string("1")), ("_source", .object([]))]), kind: .search)
        editor.show(.text)
        editor.text = #"{"_id":"1","_source":5}"#
        editor.show(.fields)
        editor.add(.string)
        #expect(editor.input == nil && editor.message?.contains("_source") == true)
    }

    @Test func anAddedFieldThatGetsNoNameGoesAgain() {
        let editor = makeEditor()
        editor.add(.string)
        editor.inputEnded(.cancelled)
        #expect(editor.document == Self.everyType && !editor.hasChanges)
    }

    @Test func whatIsOpenStaysOpenWhenAFieldBeforeItGoes() throws {
        let editor = makeEditor()
        editor.toggle(try path(editor, "list"))
        editor.remove(try path(editor, "name"))
        #expect(names(editor).contains("last"))
        #expect(editor.rows.first { $0.name == "list" }?.isOpen == true)
        #expect(editor.rows.first { $0.name == "last" }?.isOpen == nil)
        editor.undo()
        #expect(editor.rows.first { $0.name == "list" }?.isOpen == true)
    }

    @Test(arguments: [DataSourceKind.document, .search, .vector])
    func whatCannotChangeSaysWhy(kind: DataSourceKind) throws {
        let fields = BerryDocument.object([("a", .int(1))])
        let document: BerryDocument = switch kind {
        case .document: .object([("_id", .object([("k", .int(1))])), ("a", .int(1))])
        case .search: .object([("_id", .string("1")), ("_score", .double(1)), ("_source", fields)])
        case .vector: .object([("id", .int(1)), ("vector", .vector([1, 0])), ("payload", fields)])
        }
        let editor = makeEditor(document, kind: kind)
        for row in editor.rows where row.name != "a" && !["_source", "payload"].contains(row.name) {
            #expect(row.lock != nil, "\(row.name)")
            #expect(!editor.canChange(row.id))
            editor.remove(row.id)
            #expect(editor.enter("2", at: row.id) != nil)
        }
        #expect(!editor.hasChanges)
        // A new field goes to the others, whatever is chosen.
        editor.selection = [0]
        editor.add(.boolean)
        #expect(DocumentEdit.fields(of: editor.document, kind: kind)["field"] == .bool(false))
        editor.inputEnded(.cancelled)

        let new = makeEditor(document, isNew: true, kind: kind)
        #expect(new.mode == .text)
        new.show(.fields)
        #expect(new.rows.allSatisfy { $0.lock == nil })
    }

    @Test func nothingChangesWithoutTheRightToWrite() throws {
        let editor = makeEditor(canWrite: false)
        let name = try path(editor, "name")
        #expect(editor.enter("bob", at: name) != nil)
        editor.remove(name)
        editor.add(.string)
        #expect(!editor.hasChanges && editor.types(at: name).isEmpty)
        // It is shown as a whole instead.
        editor.open(name)
        #expect(editor.input == nil && editor.openValue?.isReadOnly == true)
        editor.closeValue()
        editor.startReview(on: GateTestSessions.dataSource(OneDocumentConnection(stored: nil)))
        #expect(editor.review == nil)
    }

    // MARK: Text

    @Test func aTextThatCannotBeReadIsMarkedAndNotReviewed() throws {
        let session = GateTestSessions.dataSource(OneDocumentConnection(stored: Self.everyType))
        let editor = makeEditor()
        editor.show(.text)
        let typed = "{\n  \"a\": 1,\n  \"b\": nope\n}"
        editor.text = typed
        editor.startReview(on: session)
        #expect(editor.review == nil && editor.mode == .text && editor.text == typed)
        let mark = try #require(editor.textProblem?.mark)
        #expect((typed as NSString).substring(with: mark.target).hasPrefix("n"))
        #expect(editor.refusals == 1)
        editor.show(.fields)
        #expect(editor.mode == .text && editor.refusals == 2)
        editor.text = "{\"_id\": {\"$oid\": \"56e1fc72e0c917e9c4714161\"}, \"a\": 1}"
        #expect(editor.textProblem == nil)
        editor.startReview(on: session)
        #expect(editor.review != nil)
    }

    /// Text that is right JSON and no document of the store: nothing is sent,
    /// and what was typed stays.
    @Test(arguments: [DataSourceKind.search, .vector])
    func aTextOfTheWrongShapeStaysWithTheReason(kind: DataSourceKind) throws {
        let id = kind == .search ? "_id" : "id", part = kind == .search ? "_source" : "payload"
        let known: BerryDocument = kind == .search ? .string("1") : .int(1), typedID = kind == .search ? "\"1\"" : "1"
        let document = BerryDocument.object([(id, known), (part, .object([("a", .int(1))]))])
        let session = GateTestSessions.dataSource(OneDocumentConnection(stored: document), kind: kind)
        for wrong in ["[]", "\"x\""] {
            let editor = makeEditor(document, kind: kind)
            editor.show(.text)
            let typed = "{\"\(id)\": \(typedID), \"\(part)\": \(wrong)}"
            editor.text = typed
            editor.startReview(on: session)
            #expect(editor.message == DocumentEdit.Problem.fieldsNotAnObject(part).localizedDescription)
            #expect(editor.review == nil && !editor.isFinished && editor.text == typed && editor.hasChanges)
        }
        let beside = makeEditor(document, kind: kind)
        beside.show(.text)
        beside.text = "{\"\(id)\": \(typedID), \"status\": \"paid\", \"\(part)\": {\"a\": 1}}"
        beside.startReview(on: session)
        #expect(beside.message == DocumentEdit.Problem.outsideOfFields("status", part: part).localizedDescription)
        #expect(!beside.isFinished && beside.text.contains("paid"))

        let emptied = makeEditor(document, kind: kind)
        emptied.show(.text)
        emptied.text = "{\"\(id)\": \"1\", \"\(part)\": null}"
        emptied.startReview(on: session)
        #expect(emptied.review?.lines.map(\.name) == ["a"])
        // The empty part has a place for new fields.
        emptied.endReview()
        emptied.show(.fields)
        emptied.add(.boolean)
        #expect(DocumentEdit.fields(of: emptied.document, kind: kind)["field"] == .bool(false))
    }

    @Test func aMarkIsNeverOutsideTheText() {
        #expect(ErrorMark(at: 0, in: "", message: "") == nil)
        for offset in [-1, 0, 2, 3, 99] {
            let mark = ErrorMark(at: offset, in: "{ a", message: "x")
            #expect(mark.map { $0.target.length > 0 && $0.target.location >= 0 && $0.target.upperBound <= 3 } == true)
        }
    }

    @Test func aValueOpenedAsTextKeepsItsType() throws {
        let editor = makeEditor()
        let nested = try path(editor, "nested")
        editor.openAsText(nested)
        editor.openValue?.text = "[1]"
        #expect(!editor.takeValue() && editor.openValue?.problem != nil)
        editor.openValue?.text = "{\"b\": 1,"
        #expect(!editor.takeValue() && editor.openValue?.problem?.mark != nil)
        editor.openValue?.text = #"{"b": {"$numberLong": "1"}}"#
        #expect(editor.takeValue() && editor.openValue == nil)
        #expect(value(editor, "nested") == .object([("b", .int64(1))]))
        #expect(editor.undoName != nil)
    }

    // MARK: Review and save

    private func save(_ editor: DocumentEditor, on session: DataSourceSession) async {
        await editor.save(on: session) { changes, prompter in
            await DataSourceWriteGate.apply(changes, on: session, presenter: prompter)
        }
    }

    @Test func theReviewShowsEachChangeAndTheCommand() async throws {
        let connection = OneDocumentConnection(stored: Self.everyType)
        let session = GateTestSessions.dataSource(connection)
        let editor = makeEditor(connection: connection)
        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        editor.remove(try path(editor, "last"))
        #expect(editor.setType(.string, at: try path(editor, "int")) == nil)
        editor.startReview(on: session)
        let review = try #require(editor.review)
        #expect(review.lines.map(\.name) == ["name", "int", "last"])
        #expect(review.lines.map(\.kind) == [.changed, .changed, .removed])
        #expect(review.lines[1].old?.type == "Int32" && review.lines[1].new?.type == "String")
        #expect(review.lines[2].new == nil)
        #expect(review.command.contains(#"{"$set":{"name":"bob","int":"5"},"$unset":{"last":""}}"#))
        #expect(await connection.writes.isEmpty)

        await save(editor, on: session)
        #expect(editor.isFinished)
        let sent = await connection.writes.map { DataSourceCommandPreview.render($0, kind: .document) }
        #expect(sent == [review.command])
    }

    @Test func nothingIsSentWhenNothingChanged() async throws {
        let connection = OneDocumentConnection(stored: Self.everyType)
        let editor = makeEditor(connection: connection)
        let name = try path(editor, "name")
        #expect(editor.enter("bob", at: name) == nil)
        #expect(editor.enter("ann", at: name) == nil)
        editor.startReview(on: GateTestSessions.dataSource(connection))
        #expect(editor.review == nil && editor.isFinished)
        #expect(await connection.writes.isEmpty)
    }

    /// The difference of two long texts can be past what a line shows.
    @Test func theReviewShowsWhereLongTextsDiffer() {
        let start = String(repeating: "a", count: 5_000)
        let change = DocumentChange(path: ["x"], old: .string(start + "OLD"), new: .string(start + "NEW"))
        let line = DocumentEditor.ReviewLine(change, kind: .document)
        #expect(line.old?.text.hasSuffix("aOLD") == true && line.new?.text.hasSuffix("aNEW") == true)
        #expect((line.old?.text.count ?? 0) < 100)
    }

    /// Two lists of the same length, or two texts that start alike, are not
    /// shown as if nothing had changed.
    @Test(arguments: [DataSourceKind.document, .vector])
    func versionsThatDifferLookDifferent(kind: DataSourceKind) {
        func list(_ last: Int64) -> BerryDocument {
            .array((0..<300).map { .object([("n", .int($0)), ("price", .int(1))]) } + [.int(last)])
        }
        let start = String(repeating: "a", count: 90)
        let cases: [[BerryDocument?]] = [
            [list(1), list(2), list(3)], [list(1), list(1), list(2)],
            [.string(start + "x"), .string(start + "y"), .string(start + "x" + start + "z")],
            [.vector([1, 0]), .vector([0, 1]), .vector([1, 1])], [.array([.int(1), .int(2)]), .array([.int(2), .int(1)]), nil],
        ]
        for versions in cases {
            let lines = DocumentEditor.compared(versions, kind: kind, room: 120, lead: 30)
            for one in 0..<3 {
                for other in 0..<one {
                    #expect((lines[one] == lines[other]) == (versions[one] == versions[other]), "\(lines)")
                }
            }
        }
        let long = DocumentEditor.compared([list(1), list(2), nil], kind: kind, room: 120, lead: 30)
        #expect(long[0]?.hasPrefix("…") == true)
        let line = DocumentEditor.ReviewLine(DocumentChange(path: ["x"], old: list(1), new: list(2)), kind: kind)
        #expect(line.old?.text.hasSuffix(",1]") == true && line.new?.text.hasSuffix(",2]") == true)
    }

    /// Plain JSON has no order of its fields to tell apart.
    @Test func theOrderOfJSONFieldsIsNoDifference() {
        let one = BerryDocument.object([("a", .int(1)), ("b", .int(2))]), other = BerryDocument.object([("b", .int(2)), ("a", .int(1))])
        let lines = DocumentEditor.compared([one, other, nil], kind: .search, room: 120, lead: 30)
        #expect(lines[0] == lines[1] && lines[2] == nil)
    }

    /// On production the question stands in the sheet, and nobody is asked a
    /// second time.
    @Test func theQuestionOfTheConnectionIsAskedInTheReview() async throws {
        let connection = OneDocumentConnection(stored: Self.everyType)
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let editor = makeEditor(connection: connection)
        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        editor.startReview(on: session)
        let level = try #require(editor.review?.level)
        #expect(level != .safe && level.question != nil)
        if let name = level.expectedName {
            editor.typedName = "another"
            #expect(!editor.canSave)
            editor.typedName = name
        }
        #expect(editor.canSave)
        await save(editor, on: session)
        #expect(editor.isFinished)
        #expect(await connection.writes.count == 1)
    }

    /// The answer counts for the question that was shown and for no other.
    @Test func aQuestionThatChangedIsShownAgain() async throws {
        let connection = OneDocumentConnection(stored: Self.everyType)
        let session = GateTestSessions.dataSource(connection)
        let editor = makeEditor(connection: connection)
        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        editor.startReview(on: session)
        #expect(editor.review?.level == .safe)
        session.liveProtection.tighten(by: ConnectionProtection(isProduction: true))
        await save(editor, on: session)
        #expect(!editor.isFinished && editor.message != nil)
        #expect(editor.review?.level != .safe)
        #expect(await connection.writes.isEmpty)
        editor.typedName = editor.review?.level.expectedName ?? ""
        await save(editor, on: session)
        #expect(editor.isFinished)
        #expect(await connection.writes.count == 1)
    }

    @Test func aReadOnlyConnectionTakesNothing() async throws {
        let connection = OneDocumentConnection(stored: Self.everyType)
        let session = GateTestSessions.dataSource(
            connection, protection: ConnectionProtection(confirmation: .never, isReadOnly: true)
        )
        let editor = makeEditor(connection: connection)
        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        #expect(!editor.isFinished && editor.message != nil)
        #expect(await connection.writes.isEmpty)
    }

    @Test func aRefusedWriteKeepsWhatWasEdited() async throws {
        let connection = OneDocumentConnection(stored: Self.everyType, refuses: true)
        let session = GateTestSessions.dataSource(connection)
        let editor = makeEditor(connection: connection)
        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        #expect(editor.message == "Document failed validation")
        #expect(!editor.isFinished)
        editor.endReview()
        #expect(value(editor, "name") == .string("bob") && editor.hasChanges && editor.message == nil)
    }

    // MARK: Conflict

    private func edited(
        _ change: (inout [(String, BerryDocument)]) -> Void
    ) -> BerryDocument {
        guard case .object(var fields) = Self.everyType else { return .null }
        change(&fields)
        return .object(fields)
    }

    /// An editor whose save found that the name was changed to `eve` and
    /// `last` to 9 meanwhile.
    private func conflicted() async throws -> (DocumentEditor, OneDocumentConnection, DataSourceSession) {
        let theirs = edited { fields in
            fields[1].1 = .string("eve")
            fields[14].1 = .int(9)
        }
        let connection = OneDocumentConnection(stored: theirs, affected: 0)
        let session = GateTestSessions.dataSource(connection)
        let editor = makeEditor(connection: connection)
        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        return (editor, connection, session)
    }

    @Test func aConflictShowsAllVersionsAndWritesNothingMore() async throws {
        let (editor, connection, session) = try await conflicted()
        let conflict = try #require(editor.conflict)
        #expect(!editor.isFinished && editor.isComparing && editor.review == nil)
        #expect(conflict.decisions.map(\.name) == ["name"] && conflict.others.map(\.name) == ["last"])
        #expect(conflict.decisions[0].texts == DocumentConflict.Texts(opened: "ann", server: "eve", mine: "bob"))
        #expect(conflict.others[0].texts.server == "9")

        // Nothing goes on before it is chosen.
        editor.reviewChoices(on: session)
        #expect(editor.review == nil)
        editor.conflict?.choose(.mine, for: conflict.decisions[0].id)
        editor.reviewChoices(on: session)
        let review = try #require(editor.review)
        #expect(review.lines.map(\.name) == ["name"])
        #expect(review.lines[0].old?.text == "eve")
        #expect(review.command.contains(#"{"$literal":"eve"}"#))
        #expect(await connection.writes.isEmpty)

        // Back to the choices, and the document is still as it was edited.
        editor.endReview()
        #expect(editor.isComparing && editor.conflict?.openCount == 0)
        #expect(value(editor, "name") == .string("bob") && value(editor, "last") == .int(0))
    }

    private func document(_ name: String, last: Int64) -> BerryDocument {
        edited { fields in
            fields[1].1 = .string(name)
            fields[14].1 = .int(last)
        }
    }

    /// `last` goes on changing. It was seen in the comparison, and the save
    /// does not write it.
    @Test func aFieldThatKeepsChangingStopsTheSaveOnce() async throws {
        let connection = OneDocumentConnection(stored: document("ann", last: 1))
        let session = GateTestSessions.dataSource(connection)
        let editor = makeEditor(connection: connection)
        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        #expect(editor.conflict?.decisions.isEmpty == true && editor.conflict?.openCount == 0)

        editor.reviewChoices(on: session)
        connection.put(document("ann", last: 2))
        await save(editor, on: session)
        #expect(editor.isFinished)
        #expect(await connection.writes.count == 1)
    }

    /// Qdrant replaces a field of the payload as a whole, so a counter beside
    /// the edit stops each save. The sheet says which one it was.
    @Test func aChangeBesideTheEditThatStopsTheSaveIsNamed() async throws {
        func point(_ note: String, views: Int64, other: Int64) -> BerryDocument {
            let stats = BerryDocument.object([("note", .string(note)), ("views", .int(views))])
            return .object([("id", .int(1)), ("payload", .object([("stats", stats), ("other", .int(other))]))])
        }
        let connection = OneDocumentConnection(stored: point("old", views: 2, other: 1))
        let session = GateTestSessions.dataSource(connection, kind: .vector)
        let editor = makeEditor(point("old", views: 1, other: 1), kind: .vector, connection: connection)
        #expect(editor.enter("new", at: try path(editor, "payload", "stats", "note")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        #expect(editor.isComparing && editor.conflict?.openCount == 0 && editor.message == nil)

        editor.reviewChoices(on: session)
        connection.put(point("old", views: 3, other: 2))
        await save(editor, on: session)
        #expect(editor.isComparing && editor.review == nil && editor.conflict?.openCount == 0)
        // `other` is not in the way.
        #expect(editor.message?.contains("stats.views") == true && editor.message?.contains("other") == false)
        #expect(await connection.writes.isEmpty)

        editor.reviewChoices(on: session)
        #expect(editor.message == nil)
        await save(editor, on: session)
        #expect(editor.isFinished)
        #expect(await connection.writes.count == 1)
    }

    /// The value that was compared is another one again at the save.
    @Test func aChosenFieldThatChangesAgainIsAskedAgain() async throws {
        let connection = OneDocumentConnection(stored: document("eve", last: 0))
        let session = GateTestSessions.dataSource(connection)
        let editor = makeEditor(connection: connection)
        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        editor.conflict?.chooseAll(.mine)
        editor.reviewChoices(on: session)
        connection.put(document("zoe", last: 0))
        await save(editor, on: session)
        #expect(await connection.writes.isEmpty)
        let again = try #require(editor.conflict)
        #expect(editor.isComparing && editor.review == nil && !editor.isSaving)
        #expect(again.decisions[0].texts.server == "zoe")
        #expect(DocumentConflict.status(of: again.field(of: again.decisions[0])) == .openAgain)

        editor.conflict?.chooseAll(.mine)
        editor.reviewChoices(on: session)
        await save(editor, on: session)
        #expect(editor.isFinished)
        #expect(await connection.writes.count == 1)
    }

    @Test func theServerIsReadAgainOnRequest() async throws {
        let (editor, connection, _) = try await conflicted()
        editor.conflict?.chooseAll(.mine)
        connection.put(document("eve", last: 10))
        await editor.readAgain()
        #expect(editor.conflict?.openCount == 0 && editor.conflict?.others.first?.texts.server == "10")
        connection.put(document("zoe", last: 10))
        await editor.readAgain()
        #expect(editor.conflict?.openCount == 1 && !editor.isReading)
        connection.put(nil)
        await editor.readAgain()
        #expect(editor.isDeleted && editor.hasChanges)
        #expect(await connection.writes.isEmpty)
    }

    /// The item at the position is another one now, so the whole list is one
    /// choice.
    @Test func aListWithAnotherItemInFrontIsLeftToThePerson() async throws {
        func lines(_ names: [String]) -> BerryDocument {
            let items = names.map { BerryDocument.object([("name", .string($0)), ("price", .int(1))]) }
            return .object([("_id", .int(1)), ("lines", .array(items))])
        }
        let connection = OneDocumentConnection(stored: lines(["new", "a", "b"]), affected: 0)
        let session = GateTestSessions.dataSource(connection)
        let editor = makeEditor(lines(["a", "b"]), connection: connection)
        #expect(editor.enter("7", at: try path(editor, "lines", "1", "price")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        let conflict = try #require(editor.conflict)
        #expect(conflict.decisions.map(\.name) == ["lines"] && conflict.decisions[0].note != nil)
        #expect(conflict.openCount == 1)
        editor.keepEditing()
        #expect(value(editor, "lines", "1", "price") == .int(7))
    }

    /// A value that is neither of the two is typed into the document.
    @Test func aThirdValueIsTypedWhileTheOtherChoicesStay() async throws {
        let connection = OneDocumentConnection(stored: document("eve", last: 9))
        let session = GateTestSessions.dataSource(connection)
        let editor = makeEditor(connection: connection)
        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        #expect(editor.enter("4", at: try path(editor, "last")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        editor.conflict?.chooseAll(.server)
        editor.keepEditing()
        #expect(!editor.isComparing && editor.review == nil && editor.hasChanges)
        #expect(editor.enter("eve and bob", at: try path(editor, "name")) == nil)

        #expect(editor.progressToSay == nil)
        let readAt = editor.conflict?.readAt
        editor.startReview(on: session)
        #expect(editor.isComparing && editor.review == nil)
        // The page is there before the comparison is, which was read at the
        // same time as the one before: only the end of the work tells it.
        #expect(editor.isReading && editor.progressToSay == nil)
        await editor.comparing?.value
        #expect(!editor.isReading && editor.conflict?.readAt == readAt)
        #expect(editor.progressToSay == "Fields still to choose: 1")
        let next = try #require(editor.conflict)
        #expect(next.decisions.map(\.name) == ["name", "last"])
        #expect(next.decisions.map { next.field(of: $0).choice } == [nil, .server])
        editor.conflict?.choose(number: 2)
        editor.reviewChoices(on: session)
        #expect(editor.review?.lines.map(\.name) == ["name"])
        #expect(editor.review?.lines.first?.new?.text == "eve and bob")
    }

    /// Nothing brings the edits back, so it is asked first.
    @Test func takingOnlyTheServerAsksBeforeTheEditsGo() async throws {
        let (editor, connection, session) = try await conflicted()
        editor.conflict?.chooseAll(.server)
        editor.reviewChoices(on: session)
        #expect(editor.asksToDiscard && editor.review == nil)
        #expect(value(editor, "name") == .string("bob"))
        editor.takeServer()
        #expect(editor.conflict == nil && !editor.isComparing && !editor.hasChanges && editor.undoName == nil)
        #expect(value(editor, "name") == .string("eve") && value(editor, "last") == .int(9))
        #expect(await connection.writes.isEmpty)
    }

    /// The filter of MongoDB asks for a list as a whole, with the order of the
    /// fields in it. There is nothing to choose, and the request is made from
    /// the new order.
    @Test func anotherOrderOnTheServerIsReviewedWithoutAComparison() async throws {
        func document(_ fields: [(String, BerryDocument)]) -> BerryDocument {
            .object([("_id", .int(1)), ("at", .array([.object(fields)]))])
        }
        let opened = document([("a", .int(1)), ("b", .int(1))]), moved = document([("b", .int(1)), ("a", .int(1))])
        let connection = OneDocumentConnection(stored: moved, affected: 0)
        let session = GateTestSessions.dataSource(connection)
        let editor = makeEditor(opened, connection: connection)
        #expect(editor.enter("2", at: try path(editor, "at", "0", "a")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        #expect(!editor.isFinished && editor.message != nil)
        #expect(editor.review?.command.contains(#"{"b":1,"a":1}"#) == true)
    }

    @Test func aDeletedDocumentIsNotMadeAgain() async throws {
        let connection = OneDocumentConnection(stored: nil, affected: 0)
        let session = GateTestSessions.dataSource(connection)
        let editor = makeEditor(connection: connection)
        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        #expect(editor.isDeleted && !editor.isFinished && editor.hasChanges)
        editor.startReview(on: session)
        await save(editor, on: session)
        #expect(await connection.writes.isEmpty)
    }

    /// Only as a step of its own, which is reviewed like any new document.
    @Test(arguments: [DataSourceKind.document, .search, .vector])
    func aDeletedDocumentIsInsertedAgainOnRequest(kind: DataSourceKind) async throws {
        let fields: [(String, BerryDocument)] = [("name", .string("ann"))]
        let document: BerryDocument = switch kind {
        case .document: .object([("_id", .int(1))] + fields)
        case .search: .object([("_id", .string("1")), ("_routing", .string("x")), ("_score", .int(1)), ("_source", .object(fields))])
        case .vector: .object([("id", .int(1)), ("score", .int(1)), ("payload", .object(fields)), ("vector", .vector([1, 0]))])
        }
        let connection = OneDocumentConnection(stored: nil)
        let session = GateTestSessions.dataSource(connection, kind: kind)
        let editor = makeEditor(document, kind: kind, connection: connection)
        editor.insertAsNew(on: session)
        #expect(!editor.isNew && editor.review == nil)
        let name = try kind == .document ? path(editor, "name") : path(editor, DocumentEdit.fieldsPart(of: kind) ?? "", "name")
        #expect(editor.enter("bob", at: name) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        #expect(editor.isDeleted)

        editor.insertAsNew(on: session)
        #expect(!editor.isDeleted && editor.isNew && editor.hasChanges && editor.review != nil)
        #expect(await connection.writes.isEmpty)
        await save(editor, on: session)
        #expect(editor.isFinished)
        guard case .insert("users", let written)? = await connection.writes.first else {
            Issue.record("expected an insert")
            return
        }
        switch kind {
        case .document: #expect(written == .object([("_id", .int(1)), ("name", .string("bob"))]))
        case .search:
            let id = written["_id"].flatMap { ElasticsearchDocumentID($0) }
            #expect(id == ElasticsearchDocumentID(id: "1", routing: "x", condition: .isNew))
            #expect(written["name"] == .string("bob") && written["_score"] == nil)
        case .vector:
            #expect(written["score"] == nil && written["vector"] == .vector([1, 0]))
            #expect(written["payload"] == .object([("name", .string("bob"))]))
        }
    }

    /// In a document the upper half of the ids is negative. A field `id` of
    /// the payload has nothing to do with them.
    @Test func theIDOfAPointIsShownAsTheServerHasIt() throws {
        let inner = BerryDocument.object([("id", .int(-1)), ("text", .string("a"))])
        let point = BerryDocument.object([("id", .int(-1)), ("payload", .object([("ref", inner), ("id", .int(-1))])), ("vector", .vector([1]))])
        let editor = makeEditor(point, kind: .vector)
        let largest = String(UInt64.max)
        let id = try path(editor, "id")
        #expect(editor.rows.first { $0.id == id }?.content == .value(text: largest, type: "Number"))
        #expect(editor.copiedText(of: .int(-1), at: id) == largest)
        #expect(editor.copiedText(of: .int(-1), at: try path(editor, "payload", "id")) == "-1")
        editor.openAsText(id)
        #expect(editor.openValue?.text == largest && editor.openValue?.isReadOnly == true)
        editor.closeValue()
        editor.openAsText(try path(editor, "payload", "ref"))
        #expect(editor.openValue?.text.contains("-1") == true && editor.openValue?.text.contains(largest) == false)
    }

    @Test func aNewPointTakesOnlyAnIDThatQdrantHas() throws {
        let editor = makeEditor(.object([("id", .int(1)), ("vector", .vector([1]))]), isNew: true, kind: .vector)
        editor.show(.fields)
        let id = try path(editor, "id")
        for wrong in ["-5", "1.5", "abc"] {
            #expect(editor.enter(wrong, at: id) == QdrantQueryError.unreadablePoint.localizedDescription)
        }
        #expect(!editor.hasChanges)
        let largest = String(UInt64.max)
        #expect(editor.enter(largest, at: id) == nil)
        #expect(editor.document["id"] == .int(-1))
        editor.openAsText(id)
        editor.openValue?.text = "18446744073709551614"
        #expect(editor.takeValue() && editor.document["id"] == .int(-2))
        editor.openAsText(id)
        editor.openValue?.text = "-5"
        #expect(!editor.takeValue() && editor.openValue?.problem != nil)
        editor.closeValue()
        editor.undo()
        let session = GateTestSessions.dataSource(OneDocumentConnection(stored: nil), kind: .vector)
        editor.startReview(on: session)
        #expect(editor.review?.lines.contains { $0.new?.text == largest } == true)
    }

    @Test func aPointKeepsItsVectorAndItsOtherFields() async throws {
        let point = BerryDocument.object([
            ("id", .int(7)), ("vector", .vector([0.1, 1])), ("payload", .object([("tag", .string("x")), ("n", .int(1))])),
        ])
        let connection = OneDocumentConnection(stored: point)
        let session = GateTestSessions.dataSource(connection, kind: .vector)
        let editor = makeEditor(point, kind: .vector, connection: connection)
        #expect(editor.enter("y", at: try path(editor, "payload", "tag")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        #expect(editor.isFinished)
        guard case .update("users", .int(7), let patch)? = await connection.writes.first else {
            Issue.record("expected an update by id")
            return
        }
        #expect(patch == .object([("payload", .object([("tag", .string("y"))]))]))
    }

    /// The vector that changed on the server is shown, and no request puts the
    /// old one back.
    @Test func aConflictOfNamedVectorsWritesOnlyTheOwnOne() async throws {
        func point(image: Float, text: Float) -> BerryDocument {
            let vectors = BerryDocument.object([("image", .vector([image, 0])), ("text", .vector([0, text]))])
            return .object([("id", .int(1)), ("vector", vectors), ("payload", .object([("tag", .string("x"))]))])
        }
        let connection = OneDocumentConnection(stored: point(image: 3, text: 9))
        let session = GateTestSessions.dataSource(connection, kind: .vector)
        let editor = makeEditor(point(image: 3, text: 2), kind: .vector, connection: connection)
        editor.show(.text)
        editor.text = editor.text.replacingOccurrences(of: "3", with: "4")
        editor.startReview(on: session)
        #expect(editor.review?.lines.map(\.name) == ["vector.image"])
        await save(editor, on: session)
        let conflict = try #require(editor.conflict)
        #expect(conflict.others.map(\.name) == ["vector.image", "vector.text"] && conflict.decisions.isEmpty)
        editor.reviewChoices(on: session)
        #expect(editor.review?.lines.map(\.name) == ["vector.image"])
        await save(editor, on: session)
        #expect(editor.isFinished)
        guard case .update("users", .int(1), let patch)? = await connection.writes.first else {
            Issue.record("expected an update by id")
            return
        }
        #expect(patch == .object([("vector", .object([("image", .array([.int(4), .int(0)]))]))]))
    }

    /// The server kept the vector and refused the payload. The next save
    /// compares, and sends what is left.
    @Test func aSaveOfWhichOnlyTheVectorArrivedIsFinished() async throws {
        func point(_ tag: String, _ vector: [Float]) -> BerryDocument {
            .object([("id", .int(1)), ("vector", .vector(vector)), ("payload", .object([("tag", .string(tag))]))])
        }
        let connection = OneDocumentConnection(stored: point("x", [3, 0]))
        let session = GateTestSessions.dataSource(connection, kind: .vector)
        let editor = makeEditor(point("x", [3, 0]), kind: .vector, connection: connection)
        #expect(editor.enter("y", at: try path(editor, "payload", "tag")) == nil)
        editor.show(.text)
        editor.text = editor.text.replacingOccurrences(of: "3", with: "4")
        editor.startReview(on: session)
        #expect(editor.review?.lines.map(\.name) == ["tag", "vector"])
        await editor.save(on: session) { _, _ in
            connection.put(point("x", [4, 0]))
            return DataSourceBatchOutcome(succeeded: 0, outcome: .failed("no"))
        }
        #expect(editor.message?.hasPrefix("no\n") == true && editor.review != nil && editor.hasChanges)

        await save(editor, on: session)
        let conflict = try #require(editor.conflict)
        #expect(conflict.openCount == 0 && conflict.others.map(\.name) == ["tag", "vector"])
        #expect(conflict.others.map { DocumentConflict.status(of: conflict.field(of: $0)) } == [.onlyMine, .same])
        editor.reviewChoices(on: session)
        #expect(editor.review?.lines.map(\.name) == ["tag"])
        await save(editor, on: session)
        #expect(editor.isFinished)
        guard case .update("users", .int(1), let patch)? = await connection.writes.first else {
            Issue.record("expected an update by id")
            return
        }
        #expect(patch == .object([("payload", .object([("tag", .string("y"))]))]))
    }

    // MARK: Delete

    /// Answers yes once `meanwhile` has passed.
    private struct SlowAnswer: WritePrompter {
        let meanwhile: @Sendable () -> Void

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            #expect(prompt.note != nil)
            meanwhile()
            return .approved(typed: prompt.expectedTypedName)
        }
    }

    /// The question can stay open for long.
    @Test(arguments: [DataSourceKind.document, .vector])
    func aChangeMadeWhileTheQuestionIsOpenStopsTheDelete(kind: DataSourceKind) async {
        func document(_ name: String) -> BerryDocument {
            let fields: [(String, BerryDocument)] = [("name", .string(name))]
            if kind == .document { return .object([("_id", .int(1))] + fields) }
            return .object([("id", .int(1)), ("payload", .object(fields))])
        }
        func delete(changedTo next: BerryDocument?) async -> (writes: Int, error: String?) {
            let connection = OneDocumentConnection(stored: document("ann"))
            let session = GateTestSessions.dataSource(connection, isProduction: true, kind: kind)
            let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: kind, connection: connection)
            let answer = SlowAnswer { connection.put(next) }
            await state.delete([document("ann")], askedBy: answer) { changes, prompter in
                await DataSourceWriteGate.apply(changes, on: session, presenter: prompter)
            }
            return (await connection.writes.count, state.writeError)
        }
        let same = await delete(changedTo: document("ann"))
        #expect(same.writes == 1 && same.error == nil)
        for next in [document("eve"), nil] {
            let stopped = await delete(changedTo: next)
            #expect(stopped.writes == 0 && stopped.error != nil)
        }
    }

    /// The owner of the Mac, who confirms once `meanwhile` has passed.
    private struct SlowOwner: OwnerCheck {
        let meanwhile: @Sendable () -> Void

        func confirms(_ question: OwnerQuestion) async -> Bool {
            meanwhile()
            return true
        }
    }

    @Test(arguments: [DataSourceKind.document, .vector])
    func aChangeMadeWhileTheOwnerIsAskedStopsTheDelete(kind: DataSourceKind) async {
        func document(_ name: String) -> BerryDocument {
            let fields: [(String, BerryDocument)] = [("name", .string(name))]
            if kind == .document { return .object([("_id", .int(1))] + fields) }
            return .object([("id", .int(1)), ("payload", .object(fields))])
        }
        for (next, expected) in [("ann", 1), ("eve", 0)] {
            let connection = OneDocumentConnection(stored: document("ann"))
            let session = GateTestSessions.dataSource(connection, protection: ConnectionProtection(asksForOwner: true), kind: kind)
            let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: kind, connection: connection)
            let changed = document(next)
            await OwnerAuthentication.$standIn.withValue(SlowOwner { connection.put(changed) }) {
                await state.delete([document("ann")], askedBy: GateTestPrompter(.approve)) { changes, prompter in
                    await DataSourceWriteGate.apply(changes, on: session, presenter: prompter)
                }
            }
            #expect(await connection.writes.count == expected)
            #expect((state.writeError == nil) == (expected == 1))
        }
    }

    /// No write of Qdrant asks for the old values, so the point is read once
    /// more after the owner has confirmed.
    @Test func aPointThatChangesWhileTheOwnerIsAskedIsNotReplaced() async throws {
        func point(_ tag: String) -> BerryDocument {
            .object([("id", .int(1)), ("vector", .vector([3, 0])), ("payload", .object([("tag", .string(tag))]))])
        }
        for (next, expected) in [("ann", 1), ("eve", 0)] {
            let connection = OneDocumentConnection(stored: point("ann"))
            let session = GateTestSessions.dataSource(connection, protection: ConnectionProtection(asksForOwner: true), kind: .vector)
            let editor = makeEditor(point("ann"), kind: .vector, connection: connection)
            #expect(editor.enter("bob", at: try path(editor, "payload", "tag")) == nil)
            editor.startReview(on: session)
            let changed = point(next)
            await OwnerAuthentication.$standIn.withValue(SlowOwner { connection.put(changed) }) {
                await save(editor, on: session)
            }
            #expect(await connection.writes.count == expected)
            #expect(editor.isFinished == (expected == 1))
            #expect((editor.conflict?.openCount == 1) == (expected == 0))
        }
    }

    /// A document of Elasticsearch whose version grows with its counter.
    private nonisolated static func hit(_ name: String, count: Int64) -> BerryDocument {
        let source = BerryDocument.object([("name", .string(name)), ("count", .int(count))])
        return .object([("_id", .string("1")), ("_source", source), ("_seq_no", .int(count)), ("_primary_term", .int(1))])
    }

    /// An update of Elasticsearch asks for the version that was read. Where
    /// macOS asks for the owner before each write, one that missed is not sent
    /// again by itself, or a document with a busy counter would ask each time.
    @Test(arguments: [true, false])
    func aSaveThatMissedAsksTheOwnerOnce(asksForOwner: Bool) async throws {
        let connection = OneDocumentConnection(stored: Self.hit("eve", count: 2), affected: 0)
        let protection = ConnectionProtection(confirmation: .everyWrite, asksForOwner: asksForOwner)
        let session = GateTestSessions.dataSource(connection, protection: protection, kind: .search)
        let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: .search, connection: connection)
        let opened = Self.hit("eve", count: 1)
        let edit = try #require(try state.edit(Self.hit("bob", count: 1), of: opened))
        let count = Mutex<Int64>(2)
        let grow: @Sendable () -> Void = {
            let next = count.withLock { value -> Int64 in
                value += 1
                return value
            }
            connection.put(Self.hit("eve", count: next))
        }
        let result = await OwnerAuthentication.$standIn.withValue(SlowOwner(meanwhile: grow)) {
            await state.save(edit, of: opened, wasCompared: true, asksOwner: asksForOwner) { changes in
                if !asksForOwner { grow() }
                return await DataSourceWriteGate.apply(changes, on: session, presenter: GateTestPrompter(.approve))
            }
        }
        #expect(await connection.writes.count == (asksForOwner ? 1 : 5))
        guard case .refused(let reason) = result else {
            Issue.record("a write that missed was taken for saved")
            return
        }
        #expect(reason.contains("Touch ID") == asksForOwner)
    }

    /// Through an SSH tunnel the connection comes back by itself, and the
    /// document tells what became of the save.
    @Test func aSaveWithoutAnAnswerIsLookedForOnTheServer() async throws {
        let connection = OneDocumentConnection(stored: Self.everyType, losesAnswers: true)
        let session = GateTestSessions.dataSource(connection)
        let editor = makeEditor(connection: connection)
        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        editor.startReview(on: session)
        await save(editor, on: session)
        let expected = L("The connection was lost while saving. So far the document on the server is as it was, but the change can still arrive there. Save again: the document is compared with the server first.")
        #expect(editor.message == expected && !editor.isFinished)
    }

    /// Reads the note of the question, and answers no.
    private struct NoteReader: WritePrompter {
        let isForMany: Bool

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            #expect(prompt.note?.contains("not noticed") == true)
            #expect(prompt.note?.contains("one after the other") == isForMany)
            return .declined
        }
    }

    /// The time in which a change goes unseen grows with the selection. The
    /// menu says it too, since a connection can delete without a question.
    @Test func whatADeleteDoesNotNoticeIsSaid() async {
        let document = BerryDocument.object([("_id", .int(1))])
        for count in [1, 2] {
            let connection = OneDocumentConnection(stored: document)
            let session = GateTestSessions.dataSource(connection, isProduction: true)
            let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: .document, connection: connection)
            let selection = Array(repeating: document, count: count)
            await state.delete(selection, askedBy: NoteReader(isForMany: count > 1)) { changes, prompter in
                await DataSourceWriteGate.apply(changes, on: session, presenter: prompter)
            }
            #expect(await connection.writes.isEmpty)
        }
        #expect(DocumentGridView.Coordinator.gapOfDelete(in: .document) != nil)
        #expect(DocumentGridView.Coordinator.gapOfDelete(in: .vector) != nil)
        #expect(DocumentGridView.Coordinator.gapOfDelete(in: .search) == nil)
    }

    // MARK: Pictures

    private func sheet(_ editor: DocumentEditor, on session: DataSourceSession, canWrite: Bool = true) -> DocumentCellViewerSheet {
        DocumentCellViewerSheet(
            editor: editor, session: session, canWrite: canWrite,
            write: { await DataSourceWriteGate.apply($0, on: session, presenter: $1) }
        )
    }

    /// The comparison alone, which has to fit where the sheet would not.
    private func choices(_ editor: DocumentEditor, on session: DataSourceSession) throws -> DocumentConflictView {
        DocumentConflictView(editor: editor, conflict: try #require(editor.conflict), session: session)
    }

    /// A field of each kind: a long text, a list, a renamed and a removed
    /// field, one with a choice, and those that go together.
    private func mixedConflict(on session: DataSourceSession) async throws -> DocumentEditor {
        let long = String(repeating: "A long text about the order. ", count: 12)
        func document(_ fields: [(String, BerryDocument)]) -> BerryDocument { .object([("_id", .int(1))] + fields) }
        let opened = document([
            ("note", .string(long + "1")), ("tags", .array([.string("a")])), ("city", .string("Hue")), ("zip", .int(5)),
            ("old", .int(1)), ("status", .string("new")), ("count", .int(1)), ("same", .int(1)),
        ])
        let server = document([
            ("note", .string(long + "2")), ("tags", .array([.string("a"), .string("b")])), ("city", .string("Vinh")), ("zip", .string("7")),
            ("old", .int(2)), ("status", .string("new")), ("count", .int(8)), ("same", .int(2)),
        ])
        let mine = document([
            ("note", .string(long + "3")), ("tags", .array([])), ("city", .string("Hanoi")), ("zip", .int(7)),
            ("new", .int(1)), ("status", .string("paid")), ("count", .int(1)), ("same", .int(2)),
        ])
        let editor = makeEditor(opened, connection: OneDocumentConnection(stored: server))
        editor.show(.text)
        editor.text = DocumentCellViewerSheet.text(of: mine, kind: .document)
        editor.startReview(on: session)
        await save(editor, on: session)
        let city = try #require(editor.conflict?.decisions.first { $0.name == "city" })
        editor.conflict?.choose(.mine, for: city.id)
        return editor
    }

    @Test func picturesOfTheSheet() async throws {
        let size = CGSize(width: 720, height: 520)
        let production = GateTestSessions.dataSource(OneDocumentConnection(stored: Self.everyType), isProduction: true)
        let editor = makeEditor()
        editor.toggle(try path(editor, "nested"))
        editor.toggle(try path(editor, "list"))
        editor.selection = [0]
        try await ViewSnapshot.write("document-fields", size: size, sheet(editor, on: production))
        editor.openAsText(try path(editor, "nested"))
        editor.openValue?.text = "{\"b\": 1,"
        editor.takeValue()
        try await ViewSnapshot.write("document-value", size: size, sheet(editor, on: production))
        editor.closeValue()

        #expect(editor.enter("bob", at: try path(editor, "name")) == nil)
        editor.remove(try path(editor, "last"))
        editor.selection = try path(editor, "nested")
        editor.add(.date)
        editor.inputEnded(.left)
        editor.startReview(on: production)
        try await ViewSnapshot.write("document-review", size: size, sheet(editor, on: production))
        editor.endReview()
        editor.show(.text)
        editor.text = editor.text.replacingOccurrences(of: "\"bob\"", with: "bob")
        editor.startReview(on: production)
        try await ViewSnapshot.write("document-text-problem", size: size, sheet(editor, on: production))

        let (conflict, _, session) = try await conflicted()
        try await ViewSnapshot.write("document-conflict", size: size, sheet(conflict, on: session))
        try await ViewSnapshot.write("document-conflict-narrow", size: CGSize(width: 320, height: 640), choices(conflict, on: session))
        let mixed = try await mixedConflict(on: session)
        let shown = try #require(mixed.conflict)
        #expect(shown.decisions.map(\.name) == ["note", "tags", "city", "zip", "new"] && shown.openCount == 4)
        #expect(Set(shown.others.map(\.name)) == ["status", "same", "count"])
        try await ViewSnapshot.write("document-conflict-mixed", size: size, sheet(mixed, on: session))
        // As much as there is, without scrolling.
        try await ViewSnapshot.write("document-conflict-mixed-wide", size: CGSize(width: 720, height: 1500), choices(mixed, on: session))
        try await ViewSnapshot.write("document-conflict-mixed-narrow", size: CGSize(width: 320, height: 2600), choices(mixed, on: session))
        let readOnly = makeEditor(canWrite: false)
        try await ViewSnapshot.write("document-read-only", size: size, sheet(readOnly, on: session, canWrite: false))
        let new = makeEditor(.object([]), isNew: true)
        try await ViewSnapshot.write("document-new", size: size, sheet(new, on: session))
    }
}
