import Foundation
import Testing

@testable import BerryDataSourceKit

/// Each test names what happened to a field here and on the server.
@Suite("Comparison of document versions")
struct DocumentComparisonTests {
    private static func read(_ text: String, _ kind: DataSourceKind = .document) throws -> BerryDocument {
        try ExtendedJSON.read(text, as: kind == .document ? .document : .plainJSON)
    }

    private func compare(
        _ opened: String, server: String, mine: String, _ kind: DataSourceKind = .document
    ) throws -> DocumentComparison {
        try DocumentComparison(
            opened: Self.read(opened, kind), server: Self.read(server, kind), mine: Self.read(mine, kind), kind: kind
        )
    }

    /// Path, state and choice of each field: `?` waits for one, and `-` has
    /// nothing to choose.
    private func lines(_ comparison: DocumentComparison) -> [String] {
        comparison.choices.fields.map { field in
            let versions = field.versions
            var name = Self.name(versions.key)
            if let old = versions.oldKey { name = "\(Self.name(old))>\(name)" }
            var choice = field.isOpen ? "?" : "-"
            if let chosen = field.choice { choice = "\(chosen)" }
            return "\(name) \(field.state) \(choice)"
        }
    }

    private static func name(_ key: DocumentComparison.Key) -> String {
        let path = key.path.joined(separator: ".")
        if key.part == .vectors { return "~\(path)" }
        return key.path.isEmpty ? "all" : path
    }

    private func merged(_ comparison: DocumentComparison, _ option: DocumentComparison.Choices.Option) -> BerryDocument? {
        var comparison = comparison
        comparison.choices.chooseAll(option)
        return comparison.merged()
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let what, opened, server, mine: String
        let lines: [String]
        /// With each edit chosen.
        let saved: String

        var testDescription: String { what }

        init(_ what: String, _ opened: String, server: String, mine: String, _ lines: [String], saved: String) {
            self.what = what
            self.opened = opened
            self.server = server
            self.mine = mine
            self.lines = lines
            self.saved = saved
        }
    }

    static let cases: [Case] = [
        Case("changed here only", #"{"a":1}"#, server: #"{"a":1}"#, mine: #"{"a":2}"#, ["a onlyMine mine"], saved: #"{"a":2}"#),
        Case(
            "another field changed on the server", #"{"a":1,"b":1}"#, server: #"{"a":1,"b":5}"#, mine: #"{"a":2,"b":1}"#,
            ["a onlyMine mine", "b onlyServer -"], saved: #"{"a":2,"b":5}"#
        ),
        Case("changed to the same", #"{"a":1}"#, server: #"{"a":2}"#, mine: #"{"a":2}"#, ["a same -"], saved: #"{"a":2}"#),
        Case("changed to different values", #"{"a":1}"#, server: #"{"a":2}"#, mine: #"{"a":3}"#, ["a both ?"], saved: #"{"a":3}"#),
        Case("removed here, changed there", #"{"a":1}"#, server: #"{"a":2}"#, mine: "{}", ["a both ?"], saved: "{}"),
        Case("changed here, removed there", #"{"a":1}"#, server: "{}", mine: #"{"a":2}"#, ["a both ?"], saved: #"{"a":2}"#),
        Case("added by both", "{}", server: #"{"a":1}"#, mine: #"{"a":2}"#, ["a both ?"], saved: #"{"a":2}"#),
        Case("another type only", #"{"a":5}"#, server: #"{"a":5}"#, mine: #"{"a":"5"}"#, ["a onlyMine mine"], saved: #"{"a":"5"}"#),
        Case(
            "changed inside of what the server replaced", #"{"at":{"city":"A","zip":1}}"#, server: #"{"at":"x"}"#,
            mine: #"{"at":{"city":"B","zip":1}}"#, ["at both ?"], saved: #"{"at":{"city":"B","zip":1}}"#
        ),
        Case(
            "added inside of what the server removed", #"{"at":{"city":"A"}}"#, server: "{}",
            mine: #"{"at":{"city":"A","zip":1}}"#, ["at both ?"], saved: #"{"at":{"city":"A","zip":1}}"#
        ),
        Case(
            "replaced here, changed inside there", #"{"at":{"city":"A"}}"#, server: #"{"at":{"city":"C"}}"#, mine: #"{"at":"x"}"#,
            ["at both ?"], saved: #"{"at":"x"}"#
        ),
        Case(
            "two fields of one object", #"{"at":{"city":"A","zip":1}}"#, server: #"{"at":{"city":"A","zip":2}}"#,
            mine: #"{"at":{"city":"B","zip":1}}"#, ["at.city onlyMine mine", "at.zip onlyServer -"],
            saved: #"{"at":{"city":"B","zip":2}}"#
        ),
        Case(
            "an item added behind the edited one", #"{"l":[1,2]}"#, server: #"{"l":[1,2,3]}"#, mine: #"{"l":[1,9]}"#,
            ["l.1 onlyMine mine", "l onlyServer -"], saved: #"{"l":[1,9,3]}"#
        ),
        Case(
            "an item added in front of the edited one", #"{"l":[1,2]}"#, server: #"{"l":[0,1,2]}"#, mine: #"{"l":[1,9]}"#,
            ["l both ?"], saved: #"{"l":[1,9]}"#
        ),
        Case(
            "two items of one list", #"{"l":[1,2]}"#, server: #"{"l":[7,2]}"#, mine: #"{"l":[1,9]}"#,
            ["l.1 onlyMine mine", "l.0 onlyServer -"], saved: #"{"l":[7,9]}"#
        ),
        Case(
            "one of two edited items changed there", #"{"l":[1,2]}"#, server: #"{"l":[1,5]}"#, mine: #"{"l":[8,9]}"#,
            ["l both ?"], saved: #"{"l":[8,9]}"#
        ),
        Case(
            "an item removed here, one added there", #"{"l":[1,2]}"#, server: #"{"l":[1,2,3]}"#, mine: #"{"l":[1]}"#,
            ["l both ?"], saved: #"{"l":[1]}"#
        ),
        Case(
            "an item with its fields in another order there", #"{"l":[{"p":1,"q":1}]}"#, server: #"{"l":[{"q":1,"p":1}]}"#,
            mine: #"{"l":[{"p":9,"q":1}]}"#, ["l.0.p onlyMine mine"], saved: #"{"l":[{"q":1,"p":9}]}"#
        ),
    ]

    @Test(arguments: cases) func anEditIsChosenWhereItMeetsAChange(_ test: Case) throws {
        let made = try compare(test.opened, server: test.server, mine: test.mine)
        #expect(lines(made) == test.lines)
        let isOpen = test.lines.contains { $0.hasSuffix("?") }
        #expect((made.merged() == nil) == isOpen)

        let mine = try #require(merged(made, .mine)), expected = try Self.read(test.saved)
        #expect(mine.isStored(like: expected), "\(ExtendedJSON.text(mine))")
        // Nothing chosen leaves the document on the server as it is.
        let server = try #require(merged(made, .server))
        #expect(server.isStored(like: made.server), "\(ExtendedJSON.text(server))")
    }

    /// The same edits while nobody else changed anything.
    @Test(arguments: cases) func withoutAChangeOnTheServerTheEditIsSaved(_ test: Case) throws {
        let made = try compare(test.opened, server: test.opened, mine: test.mine)
        #expect(made.choices.openCount == 0)
        let saved = try #require(made.merged())
        #expect(DocumentDifference(from: made.mine, to: saved, kind: .document).changes.isEmpty)
    }

    // MARK: Items of a list

    struct Meanwhile: Sendable {
        let opened, mine, server: String
        /// Nil when the person has to decide.
        let saved: String?

        init(_ opened: String, _ mine: String, _ server: String, _ saved: String?) {
            self.opened = opened
            self.mine = mine
            self.server = server
            self.saved = saved
        }
    }

    static let lists: [Meanwhile] = [
        // A line put in front makes another line of the same position.
        Meanwhile(
            #"[{"n":"a","p":1},{"n":"b","p":1}]"#, #"[{"n":"a","p":1},{"n":"b","p":9}]"#,
            #"[{"n":"x","p":1},{"n":"a","p":1},{"n":"b","p":1}]"#, nil
        ),
        // One put behind does not.
        Meanwhile(
            #"[{"n":"a","p":1},{"n":"b","p":1}]"#, #"[{"n":"a","p":1},{"n":"b","p":9}]"#,
            #"[{"n":"a","p":1},{"n":"b","p":1},{"n":"x","p":1}]"#, #"[{"n":"a","p":1},{"n":"b","p":9},{"n":"x","p":1}]"#
        ),
        // The same line, changed on both sides.
        Meanwhile(#"[{"p":1,"q":1}]"#, #"[{"p":9,"q":1}]"#, #"[{"p":1,"q":5}]"#, nil),
        Meanwhile("[1,2]", "[1,5]", "[2,1]", nil),
        Meanwhile("[1,2]", "[1,5]", "[1]", nil),
        Meanwhile("[1,2]", "[1,5]", "3", nil),
        // Two lines that are alike: either can have moved.
        Meanwhile("[1,1]", "[1,9]", "[0,1,1]", nil),
        Meanwhile("[[1,2],3]", "[[1,9],3]", "[[2,1],3]", nil),
        // A whole list or object, with what was added to it there.
        Meanwhile("[1,2]", "[1]", "[1,2,3]", nil),
        Meanwhile("[1,2]", "[1]", "[1,2]", "[1]"),
        Meanwhile(#"{"a":1}"#, "5", #"{"a":1,"b":2}"#, nil),
        Meanwhile("5", #"{"a":1}"#, "6", nil),
    ]

    /// An item is known by its position alone, and another one can be there.
    @Test(arguments: lists, [DataSourceKind.document, .vector])
    func anEditOfAListMeetsOnlyWhatItWasMadeTo(_ meanwhile: Meanwhile, kind: DataSourceKind) throws {
        func document(_ list: String) -> String {
            kind == .document ? #"{"_id":1,"x":\#(list)}"# : #"{"id":1,"payload":{"x":\#(list)}}"#
        }
        let made = try compare(
            document(meanwhile.opened), server: document(meanwhile.server), mine: document(meanwhile.mine), kind
        )
        let expected = try meanwhile.saved.map { try Self.read(document($0), kind) }
        #expect(made.merged() == expected, "\(meanwhile.server)")
    }

    @Test func anEditOfThePayloadKeepsTheVectorOfTheServer() throws {
        let opened = #"{"id":7,"vector":[1,2],"payload":{"a":{"b":1},"tag":"x"}}"#
        let made = try compare(
            opened, server: #"{"id":7,"vector":[3,4],"payload":{"a":{"b":1},"tag":"y"}}"#,
            mine: opened.replacingOccurrences(of: #""b":1"#, with: #""b":2"#), .vector
        )
        let saved = try #require(made.merged())
        #expect(saved["vector"] == made.server["vector"])
        #expect(saved["payload"] == (try Self.read(#"{"a":{"b":2},"tag":"y"}"#, .vector)))
    }

    // MARK: What is no change

    @Test func aNumberWrittenInAnotherWayIsAChangeOnlyInMongoDB() throws {
        #expect(try lines(compare(#"{"a":5}"#, server: #"{"a":5.0}"#, mine: #"{"a":5}"#)) == ["a onlyServer -"])
        let made = try compare(
            #"{"_id":"1","_source":{"a":5}}"#, server: #"{"_id":"1","_source":{"a":5.0}}"#, mine: #"{"_id":"1","_source":{"a":5}}"#,
            .search
        )
        #expect(made.choices.fields.isEmpty)
    }

    @Test func anotherOrderOnTheServerIsNoChange() throws {
        let made = try compare(#"{"a":1,"b":{"c":1,"d":2}}"#, server: #"{"b":{"d":2,"c":1},"a":1}"#, mine: #"{"a":1,"b":{"c":1,"d":2}}"#)
        #expect(made.choices.fields.isEmpty)
    }

    // MARK: The whole document as one choice

    @Test func anOrderThatWasEditedIsChosenForTheWholeDocument() throws {
        let opened = #"{"a":1,"b":2}"#, moved = #"{"b":2,"a":1}"#
        let made = try compare(opened, server: #"{"a":1,"b":5}"#, mine: moved)
        #expect(lines(made) == ["all both ?"])
        let saved = try #require(merged(made, .mine))
        #expect(saved.isStored(like: made.mine))

        #expect(try lines(compare(opened, server: opened, mine: moved)) == ["all onlyMine mine"])
        #expect(try lines(compare(opened, server: moved, mine: moved)) == ["all same -"])
    }

    @Test func aNameThatIsThereTwiceIsChosenForTheWholeDocument() {
        let opened = BerryDocument.object([("a", .int(1)), ("b", .int(1))])
        let mine = BerryDocument.object([("a", .int(1)), ("a", .int(2)), ("b", .int(1))])
        let server = BerryDocument.object([("a", .int(1)), ("b", .int(5))])
        let made = DocumentComparison(opened: opened, server: server, mine: mine, kind: .document)
        #expect(lines(made) == ["all both ?"])
        #expect(merged(made, .mine)?.isStored(like: mine) == true)
    }

    // MARK: Renamed fields

    @Test func aRenamedFieldThatChangedHasThreeOptions() throws {
        let made = try compare(#"{"a":1,"z":0}"#, server: #"{"a":5,"z":0}"#, mine: #"{"b":1,"z":0}"#)
        #expect(lines(made) == ["a>b both ?"])
        var saved: [String?] = []
        for option in made.choices.fields[0].options {
            saved.append(merged(made, option).map { ExtendedJSON.text($0) })
        }
        let texts = [#"{"a":5,"z":0}"#, #"{"z":0,"b":1}"#, #"{"z":0,"b":5}"#]
        let expected: [String?] = try texts.map { ExtendedJSON.text(try Self.read($0)) }
        #expect(saved == expected)
    }

    @Test func aRenameTheServerDidNotTouchIsChosenInAdvance() throws {
        #expect(try lines(compare(#"{"o":{"a":1}}"#, server: #"{"o":{"a":1}}"#, mine: #"{"o":{"b":1}}"#)) == ["o.a>o.b onlyMine mine"])
        let gone = try compare(#"{"a":1}"#, server: "{}", mine: #"{"b":1}"#)
        #expect(lines(gone) == ["a>b both ?"])
        #expect(gone.choices.fields[0].options == [.server, .mine])
    }

    /// Either of the two can have become either of the others.
    @Test func aRenameThatIsNotCertainIsNotGuessed() throws {
        let made = try compare(#"{"a":1,"b":1}"#, server: #"{"a":5,"b":1}"#, mine: #"{"c":1,"d":1}"#)
        #expect(lines(made) == ["c onlyMine mine", "d onlyMine mine", "a both ?", "b onlyMine mine"])
    }

    /// With the server's value under the new name, removing the old field
    /// would drop its value.
    @Test func removingTheOldFieldIsAskedWhenTheNewNameIsTaken() throws {
        let made = try compare(#"{"a":1}"#, server: #"{"a":1,"b":7}"#, mine: #"{"b":1}"#)
        #expect(lines(made) == ["b both ?", "a onlyMine ?"])
        // The value is there under both names, so none is lost.
        let same = try compare(#"{"a":1}"#, server: #"{"a":1,"b":1}"#, mine: #"{"b":1}"#)
        #expect(lines(same) == ["b same -", "a onlyMine mine"])
    }

    /// Too many removed fields to compare each with each. One of them can
    /// have been renamed to a name that is taken, so all are asked for.
    @Test func manyRemovedFieldsAreNotDroppedUnasked() {
        let old = (0..<200).map { ("f\($0)", BerryDocument.int(Int64($0))) }
        let opened = BerryDocument.object(old), mine = BerryDocument.object([("new", .int(7))])
        let taken = DocumentComparison(
            opened: opened, server: .object(old + [("new", .int(-1))]), mine: mine, kind: .document
        )
        #expect(taken.choices.fields.count == 201 && taken.choices.openCount == 201)
        // With the name free nothing is lost, and no pair is guessed.
        let free = DocumentComparison(opened: opened, server: opened, mine: mine, kind: .document)
        #expect(free.choices.openCount == 0)
        #expect(free.choices.fields.allSatisfy { $0.versions.oldKey == nil })
    }

    /// A rename that was chosen, and then a program that uses the new name.
    @Test func aNewNameThatIsTakenLaterIsAskedAgain() throws {
        let opened = #"{"a":1}"#, mine = #"{"b":1}"#
        var first = try compare(opened, server: #"{"a":5}"#, mine: mine)
        first.choices.choose(.mine, for: .field(["b"]))
        #expect(first.choices.openCount == 0)
        var next = try compare(opened, server: #"{"a":5,"b":7}"#, mine: mine)
        next.keepChoices(of: first)
        #expect(lines(next) == ["b both ?", "a both ?"])
        #expect(next.merged() == nil)
    }

    // MARK: Names

    /// A name can hold a dot, start with `$` or be empty. Joined into a path
    /// the first would be the field `b` of the object `a`.
    @Test func aFieldIsNotTakenForTheOneItsNameLooksLike() throws {
        let opened = BerryDocument.object([
            ("a.b", .int(1)), ("a", .object([("b", .int(1))])), ("$x", .int(1)), ("", .int(1)),
        ])
        let server = BerryDocument.object([
            ("a.b", .int(1)), ("a", .object([("b", .int(5))])), ("$x", .int(5)), ("", .int(1)),
        ])
        let mine = BerryDocument.object([
            ("a.b", .int(9)), ("a", .object([("b", .int(1))])), ("$x", .int(9)), ("", .int(9)),
        ])
        let made = DocumentComparison(opened: opened, server: server, mine: mine, kind: .document)
        #expect(made.choices.fields.map(\.versions.key.path) == [["a.b"], ["$x"], [""], ["a", "b"]])
        #expect(made.choices.fields.map(\.state) == [.onlyMine, .both, .onlyMine, .onlyServer])
        let saved = try #require(merged(made, .mine))
        let expected = BerryDocument.object([
            ("a.b", .int(9)), ("a", .object([("b", .int(5))])), ("$x", .int(9)), ("", .int(9)),
        ])
        #expect(saved.isStored(like: expected))
    }

    /// `é` as one character and as two is one text for `String`, and two
    /// fields for the server.
    @Test func fieldsAreToldApartByTheBytesOfTheirNames() throws {
        let one = "\u{e9}", two = "e\u{301}"
        #expect(DocumentComparison.Key.field([one]) != .field([two]))
        #expect(DocumentComparison.Key.field(["vector"]) != .vector("vector"))
        func document(_ first: Int64, _ second: Int64) -> BerryDocument { .object([(one, .int(first)), (two, .int(second))]) }
        let made = DocumentComparison(opened: document(1, 1), server: document(5, 1), mine: document(1, 9), kind: .document)
        #expect(made.choices.fields.map(\.state) == [.onlyMine, .onlyServer])
        #expect(made.merged()?.isStored(like: document(5, 9)) == true)
    }

    // MARK: Elasticsearch and Qdrant

    /// What stands beside the fields comes from the server, so the edit that
    /// follows can be made of the result.
    @Test func theResultIsTheDocumentOfTheServerWithTheEdits() throws {
        func hit(_ a: Int, _ b: Int, score: Double) -> String {
            #"{"_id":"1","_routing":"r","_score":\#(score),"_source":{"a":\#(a),"b":\#(b)}}"#
        }
        let made = try compare(hit(1, 1, score: 1.5), server: hit(1, 5, score: 2.5), mine: hit(9, 1, score: 1.5), .search)
        let saved = try #require(made.merged()), expected = try Self.read(hit(9, 5, score: 2.5), .search)
        #expect(saved == expected)
        let edit = try #require(try DocumentEdit(of: made.server, to: saved, in: "c", kind: .search))
        #expect(edit.changes == [DocumentChange(path: ["a"], old: .int(1), new: .int(9))])
    }

    private static func point(image: String, text: String, field: Int) -> String {
        #"{"id":7,"vector":{"image":\#(image),"text":\#(text)},"payload":{"vector":\#(field)}}"#
    }

    @Test func eachVectorIsChosenOnItsOwn() throws {
        let made = try compare(
            Self.point(image: "[1,0]", text: "[0,1]", field: 1), server: Self.point(image: "[5,5]", text: "[9,9]", field: 2),
            mine: Self.point(image: "[1,2]", text: "[0,1]", field: 3), .vector
        )
        #expect(lines(made) == ["vector both ?", "~image both ?", "~text onlyServer -"])
        var some = made
        some.choices.choose(.server, for: .field(["vector"]))
        some.choices.choose(.mine, for: .vector("image"))
        let saved = try #require(some.merged())
        let edit = try #require(try DocumentEdit(of: made.server, to: saved, in: "c", kind: .vector))
        #expect(edit.changes.isEmpty)
        #expect(edit.vectors.map(\.path) == [["vector", "image"]])
        #expect(saved["vector"]?["text"] == made.server["vector"]?["text"])
    }

    @Test func aVectorWithoutANameStaysOne() throws {
        func point(_ vector: String) -> String { #"{"id":7,"vector":\#(vector),"payload":{}}"# }
        let made = try compare(point("[1,0]"), server: point("[1,0]"), mine: point("[1,2]"), .vector)
        #expect(lines(made) == ["~ onlyMine mine"])
        #expect(made.merged()?["vector"] == .array([.int(1), .int(2)]))
    }

    @Test func aVectorIsComparedWithThePrecisionOfTheServer() {
        func point(_ vector: BerryDocument?) -> BerryDocument {
            var parts: [(String, BerryDocument)] = [("id", .int(7)), ("payload", .object([]))]
            if let vector { parts.append(("vector", vector)) }
            return .object(parts)
        }
        let stored = point(.vector([0.1])), typed = point(.array([.double(0.1)]))
        #expect(DocumentComparison(opened: stored, server: stored, mine: typed, kind: .vector).choices.fields.isEmpty)
        // Not read when the point was opened, which is no change.
        #expect(DocumentComparison(opened: point(nil), server: stored, mine: point(nil), kind: .vector).choices.fields.isEmpty)
    }

    // MARK: After the server was read again

    @Test func choicesHoldForFieldsThatDidNotChangeAgain() throws {
        let opened = #"{"a":1,"b":1,"at":{"c":1}}"#, mine = #"{"a":2,"b":2,"at":{"c":2}}"#
        var first = try compare(opened, server: #"{"a":5,"b":5,"at":{"c":1}}"#, mine: mine)
        first.choices.choose(.mine, for: .field(["a"]))
        first.choices.choose(.server, for: .field(["b"]))

        var next = try compare(opened, server: #"{"a":5,"b":6,"at":"x","n":1}"#, mine: mine)
        next.keepChoices(of: first)
        #expect(lines(next) == ["a both mine", "b both ?", "at both ?", "n onlyServer -"])
        #expect(next.choices.fields.map(\.changedAgain) == [false, true, true, true])
        #expect(next.merged() == nil)
    }

    /// Another place to choose at, because of what was typed here since.
    @Test func anEditMadeSinceIsNoChangeOnTheServer() throws {
        let opened = #"{"at":{"c":1,"d":1}}"#, server = #"{"at":{"c":5,"d":1}}"#
        let first = try compare(opened, server: server, mine: #"{"at":{"c":1,"d":2}}"#)
        #expect(lines(first) == ["at.d onlyMine mine", "at.c onlyServer -"])
        var next = try compare(opened, server: server, mine: #"{"at":"x"}"#)
        next.keepChoices(of: first)
        #expect(lines(next) == ["at both ?"])
        #expect(next.choices.fields.map(\.changedAgain) == [false])
    }
}
