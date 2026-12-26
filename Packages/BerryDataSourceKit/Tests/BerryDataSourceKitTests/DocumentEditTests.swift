import Foundation
import Testing

@testable import BerryDataSourceKit

@Suite("Edit of a document")
struct DocumentEditTests {
    private func read(_ text: String, _ kind: DataSourceKind) throws -> BerryDocument {
        try ExtendedJSON.read(text, as: kind == .document ? .document : .plainJSON)
    }

    private func edit(_ opened: String, _ edited: String, _ kind: DataSourceKind) throws -> DocumentEdit? {
        try DocumentEdit(of: read(opened, kind), to: read(edited, kind), in: "c", kind: kind)
    }

    /// The patch as text.
    private func patch(_ opened: String, _ edited: String, _ kind: DataSourceKind) throws -> String {
        let made = try #require(try edit(opened, edited, kind))
        guard case .update("c", _, let patch) = made.command else {
            Issue.record("expected an update by id")
            return ""
        }
        return ExtendedJSON.text(patch)
    }

    // MARK: What a person reviews

    @Test func theReviewNamesEachChangedField() throws {
        let made = try #require(try edit(
            #"{"_id":1,"a":{"b":1,"c.d":2},"list":[1,{"x":1}],"old":true}"#,
            #"{"_id":1,"a":{"b":{"$numberLong":"1"},"c.d":3},"list":[1,{"x":2}],"new":null}"#, .document
        ))
        #expect(made.changes == [
            DocumentChange(path: ["a", "b"], old: .int(1), new: .int64(1)),
            DocumentChange(path: ["a", "c.d"], old: .int(2), new: .int(3)),
            DocumentChange(path: ["list", "1", "x"], old: .int(1), new: .int(2)),
            DocumentChange(path: ["new"], old: nil, new: .null),
            DocumentChange(path: ["old"], old: .bool(true), new: nil),
        ])
        #expect(made.changes.map(\.name) == ["a.b", #"a."c.d""#, "list.1.x", "new", "old"])
        #expect(!made.isReordered)
    }

    @Test func aNewDocumentIsAddedFieldByField() throws {
        let document = BerryDocument.object([("_id", .int(1)), ("a", .null)])
        let edit = try DocumentEdit(inserting: document, into: "c", kind: .document)
        #expect(edit.changes == [
            DocumentChange(path: ["_id"], old: nil, new: .int(1)), DocumentChange(path: ["a"], old: nil, new: .null),
        ])
        guard case .insert("c", let inserted) = edit.command, inserted == document else {
            Issue.record("expected the insert of the document")
            return
        }
    }

    // MARK: Elasticsearch

    @Test func elasticsearchGetsTheChangedFieldsOnly() throws {
        let opened = #"{"_id":"1","_score":1.5,"_source":{"a":{"b":1,"c":2},"list":[1,2],"n":5}}"#
        #expect(try patch(opened, opened.replacingOccurrences(of: #""b":1"#, with: #""b":7"#), .search) == #"{"a":{"b":7}}"#)
        #expect(try patch(opened, opened.replacingOccurrences(of: "[1,2]", with: "[1,3]"), .search) == #"{"list":[1,3]}"#)
        // JSON has one kind of numbers, and no order of the fields.
        #expect(try edit(opened, #"{"_id":"1","_score":1.5,"_source":{"n":5.0,"list":[1,2],"a":{"c":2,"b":1}}}"#, .search) == nil)
    }

    @Test func aFieldElasticsearchKeepsIsSentAsAPartOfTheDocument() throws {
        let patch = BerryDocument.object([("a", .object([("b", .int(7))]))])
        #expect(DocumentEdit.elasticsearchBody(patch) == .object([("doc", patch)]))
    }

    /// A partial document cannot take a field away.
    @Test func aFieldElasticsearchRemovesTakesAScript() throws {
        let made = try #require(try edit(
            #"{"_id":"1","_source":{"a":{"b":1,"c.d":2},"n":5}}"#, #"{"_id":"1","_source":{"a":{"b":1},"n":{"x":[1]}}}"#,
            .search
        ))
        guard case .update(_, let id, let patch) = made.command, ElasticsearchDocumentID(id)?.id == "1" else {
            Issue.record("expected an update by id")
            return
        }
        let script = try #require(DocumentEdit.elasticsearchBody(patch)["script"])
        #expect(script["lang"] == .string("painless"))
        let changes = try #require(script["params"]?["changes"])
        #expect(ExtendedJSON.text(changes) == #"[{"path":["a","c.d"]},{"path":["n","x"],"value":[1]}]"#)
        // The text of the script holds nothing of the document.
        guard case .string(let source)? = script["source"] else {
            Issue.record("the script has no source")
            return
        }
        #expect(!source.contains("c.d"))
    }

    /// The version is read right before the write, and until then the command
    /// says that it has to be there.
    @Test func elasticsearchIsAskedForTheVersionThatWasRead() throws {
        let opened = #"{"_id":"1","_routing":"x","_index":"logs-1","_source":{"n":5}}"#
        let made = try #require(try edit(opened, opened.replacingOccurrences(of: "5", with: "6"), .search))
        func target(_ change: DataSourceChangeSet) -> ElasticsearchDocumentID? {
            if case .update(_, let id, _) = change { ElasticsearchDocumentID(id) } else { nil }
        }
        let unknown = ElasticsearchDocumentID(id: "1", index: "logs-1", routing: "x", condition: .version(nil))
        #expect(target(made.command) == unknown)
        #expect(unknown.parameters.map { $0.name + "=" + $0.value } == ["routing=x", "if_seq_no=…", "if_primary_term=…"])

        let stored = try read(#"{"_id":"1","_routing":"x","_source":{"n":5},"_seq_no":7,"_primary_term":2}"#, .search)
        let version = ElasticsearchDocumentID.Version(sequenceNumber: 7, primaryTerm: 2)
        var known = unknown
        known.condition = .version(version)
        #expect(target(made.command(on: stored)) == known)
        // Without a version it does not turn into a write without a condition.
        let unversioned = try read(opened, .search)
        #expect(target(made.command(on: unversioned)) == unknown)
        let plain = try read(#"{"_id":"1","_routing":"x","_source":{"n":5}}"#, .search)
        #expect(ElasticsearchDocumentID.withoutVersion(stored) == plain)
    }

    @Test func anIDOfElasticsearchComesBackFromAChangeSet() {
        let ids = [
            ElasticsearchDocumentID(id: "1"), ElasticsearchDocumentID(id: "1", routing: "a+b"),
            ElasticsearchDocumentID(id: "1", index: "i", condition: .isNew),
            ElasticsearchDocumentID(id: "1", condition: .version(nil)),
        ]
        for id in ids { #expect(ElasticsearchDocumentID(id.document) == id) }
        #expect(ids[0].document == .string("1"))
        #expect(ElasticsearchDocumentID(.string("")) == nil && ElasticsearchDocumentID(.object([])) == nil)
        #expect(ElasticsearchDocumentID(.null) == nil && ElasticsearchDocumentID(.int(1)) == nil)
    }

    // MARK: Qdrant

    private static let point = #"{"id":7,"score":0.5,"vector":[0.25,1],"payload":{"a":{"b":1},"tag":"x"}}"#

    /// A payload edit names no vector, so the point keeps the one it has.
    @Test func qdrantGetsTheChangedFieldsOfThePayload() throws {
        let edited = Self.point.replacingOccurrences(of: #""b":1"#, with: #""b":2"#)
        #expect(try patch(Self.point, edited, .vector) == #"{"payload":{"a":{"b":2}}}"#)
        let removed = Self.point.replacingOccurrences(of: #","tag":"x""#, with: "")
        #expect(try patch(Self.point, removed, .vector) == #"{"removedPayload":["tag"]}"#)
    }

    /// A line typed beside the fields would be lost, with the rest saved.
    @Test(arguments: [DataSourceKind.search, .vector])
    func whatNoRequestCanCarryIsRefused(kind: DataSourceKind) throws {
        let id = kind == .search ? "_id" : "id", part = kind == .search ? "_source" : "payload"
        let score = kind == .search ? "_score" : "score"
        func document(_ others: String, value: Int = 1) -> String {
            #"{"\#(id)":"1",\#(others)"\#(part)":{"a":\#(value)}}"#
        }
        let opened = document(#""\#(score)":1.0,"#)
        let refused: [(String, String)] = [
            ("status", document(#""\#(score)":1,"status":"paid","#, value: 2)), ("status", document(#""\#(score)":1,"status":null,"#)),
            (score, document(#""\#(score)":2,"#, value: 2)), (score, document("")),
        ]
        for (name, edited) in refused {
            #expect(throws: DocumentEdit.Problem.outsideOfFields(name, part: part)) { try self.edit(opened, edited, kind) }
        }
        #expect(try edit(opened, document(#""\#(score)":1,"#), kind) == nil)
        #expect(try edit(opened, document(#""\#(score)":1,"#, value: 2), kind) != nil)
    }

    /// A write under an `_id` that exists would replace the document there.
    @Test func aNewDocumentOfElasticsearchHasToBeNew() throws {
        func command(_ text: String) throws -> DataSourceChangeSet {
            try DocumentEdit(inserting: read(text, .search), into: "c", kind: .search).command
        }
        guard case .insert("c", let document) = try command(#"{"_id":"5","a":1}"#), let id = document["_id"] else {
            Issue.record("expected an insert")
            return
        }
        #expect(ElasticsearchDocumentID(id) == ElasticsearchDocumentID(id: "5", condition: .isNew))
        #expect(document["a"] == .int(1))
        guard case .insert("c", let unnamed) = try command(#"{"a":1}"#) else {
            Issue.record("expected an insert")
            return
        }
        #expect(unnamed == .object([("a", .int(1))]))
    }

    /// After an attempt whose answer was lost, the document is its own.
    @Test func aNewDocumentIsKnownAgain() throws {
        let hit = try DocumentEdit(inserting: read(#"{"_id":"5","a":1}"#, .search), into: "c", kind: .search)
        #expect(try hit.isApplied(to: read(#"{"_id":"5","_source":{"a":1}}"#, .search), kind: .search))
        #expect(try !hit.isApplied(to: read(#"{"_id":"5","_source":{"a":1,"b":2}}"#, .search), kind: .search))
        #expect(try !hit.isApplied(to: read(#"{"_id":"5","_source":{"a":2}}"#, .search), kind: .search))

        let text = #"{"id":1,"vector":{"image":[0.1,1],"words":{"indices":[4294967295],"values":[0.1]}},"payload":{"a":1}}"#
        let point = try DocumentEdit(inserting: read(text, .vector), into: "c", kind: .vector)
        func stored(_ first: Float, index: Int64, a: Int64) -> BerryDocument {
            let words = BerryDocument.object([("indices", .array([.int(index)])), ("values", .vector([0.1]))])
            let vector = BerryDocument.object([("image", .vector([first, 1])), ("words", words)])
            return .object([("id", .int(1)), ("payload", .object([("a", .int(a))])), ("vector", vector)])
        }
        // Qdrant gives back the nearest `Float`.
        #expect(point.isApplied(to: stored(0.1, index: 4_294_967_295, a: 1), kind: .vector))
        #expect(!point.isApplied(to: stored(0.2, index: 4_294_967_295, a: 1), kind: .vector))
        #expect(!point.isApplied(to: stored(0.1, index: 4_294_967_294, a: 1), kind: .vector))
        #expect(!point.isApplied(to: stored(0.1, index: 4_294_967_295, a: 2), kind: .vector))
    }

    @Test func aNewDocumentLeavesNothingOut() throws {
        func insert(_ text: String, _ kind: DataSourceKind) throws -> DocumentEdit {
            try DocumentEdit(inserting: read(text, kind), into: "c", kind: kind)
        }
        let refused: [(String, DataSourceKind, DocumentEdit.Problem)] = [
            (#"{"a":1,"a":2}"#, .search, .repeatedName), (#"{"a":{"b":1,"b":2}}"#, .search, .repeatedName),
            (#"{"_id":5,"a":1}"#, .search, .unusableID), (#"{"_id":"","a":1}"#, .search, .unusableID),
            (#"{"id":1,"vector":[1],"name":"x"}"#, .vector, .outsideOfFields("name", part: "payload")),
            (#"{"id":1,"vector":[1],"payload":[1]}"#, .vector, .fieldsNotAnObject("payload")),
            (#"{"id":1,"vector":[1],"payload":{"a":1,"a":2}}"#, .vector, .repeatedName),
            (#"{"id":1,"payload":{"a":1}}"#, .vector, .noVector), (#"{"id":1,"vector":"x"}"#, .vector, .noVector),
        ]
        for (text, kind, problem) in refused {
            #expect(throws: problem) { try insert(text, kind) }
        }
        #expect(try insert(#"{"_id":"5","a":1}"#, .search).changes.count == 2)
        #expect(try insert(#"{"a":1}"#, .search).changes.count == 1)
        #expect(try insert(#"{"id":1,"vector":[1,0.5],"payload":null}"#, .vector).changes.count == 3)
        // BSON can hold a name twice.
        #expect(try insert(#"{"a":1,"a":2}"#, .document).changes.count == 2)
    }

    /// The server hands vectors out as 32-bit numbers, a text gives them back
    /// as others.
    @Test func aVectorThatWasNotEditedIsNoChange() throws {
        let opened = BerryDocument.object([("id", .int(1)), ("vector", .vector([0.1, 1])), ("payload", .object([]))])
        let typed = BerryDocument(jsonObject: opened.jsonObject)
        #expect(try DocumentEdit(of: opened, to: typed, in: "c", kind: .vector) == nil)
    }

    @Test func aChangedVectorIsWrittenWithoutThePayload() throws {
        let edited = Self.point.replacingOccurrences(of: "0.25", with: "0.75")
        #expect(try patch(Self.point, edited, .vector) == #"{"vector":[0.75,1]}"#)
        #expect(try edit(Self.point, edited, .vector)?.vectors.map(\.path) == [["vector"]])
        let both = edited.replacingOccurrences(of: #""tag":"x""#, with: #""tag":"y""#)
        #expect(try patch(Self.point, both, .vector) == #"{"vector":[0.75,1],"payload":{"tag":"y"}}"#)
        for wrong in [
            "[]", #"["a"]"#, "null", #""x""#, "{}", "[[1],2]", "[[[1]]]", #"{"a":{"b":[1]}}"#, #"{"a":{"indices":[1],"values":[1,2]}}"#,
        ] {
            let edited = Self.point.replacingOccurrences(of: "[0.25,1]", with: wrong)
            #expect(throws: DocumentEdit.Problem.noVector) { try self.edit(Self.point, edited, .vector) }
        }
    }

    /// Each form that is accepted is in the patch as it was written.
    @Test(arguments: [
        "[[1,0],[0,1]]", #"{"image":[0.5,0.25]}"#, #"{"image":[0.5],"text":[[1],[2]]}"#,
        #"{"words":{"indices":[7,4294967295],"values":[0.5,1]}}"#,
    ]) func aVectorOfAnyFormIsWritten(vector: String) throws {
        let edited = Self.point.replacingOccurrences(of: "[0.25,1]", with: vector)
        let written = try read(patch(Self.point, edited, .vector), .vector)
        #expect(try written["vector"] == read(vector, .vector))
        #expect(written["payload"] == nil)
        #expect(try edit(edited, edited, .vector) == nil)
    }

    private static func named(_ vectors: String, tag: String = "x") -> String {
        #"{"id":7,"vector":{\#(vectors)},"payload":{"tag":"\#(tag)"}}"#
    }

    /// The vectors beside the edited one are in no request, so none of them
    /// can be put back to what it was.
    @Test func onlyTheNamedVectorThatWasEditedIsWritten() throws {
        let first = Self.named(#""image":[1,0],"text":[0,1]"#)
        #expect(try patch(first, Self.named(#""image":[1,2],"text":[0,1]"#), .vector) == #"{"vector":{"image":[1,2]}}"#)
        #expect(try patch(first, Self.named(#""image":[1,0]"#), .vector) == #"{"removedVectors":["text"]}"#)
        #expect(try patch(first, Self.named(#""image":[1,2],"new":[5]"#), .vector)
            == #"{"vector":{"image":[1,2],"new":[5]},"removedVectors":["text"]}"#)
        #expect(try patch(first, Self.named(#""image":[1,0],"text":[0,1]"#, tag: "y"), .vector) == #"{"payload":{"tag":"y"}}"#)
        // Without any vector the point is not one that can be read again.
        #expect(throws: DocumentEdit.Problem.noVector) { try self.edit(first, Self.named(""), .vector) }
    }

    @Test func anotherVectorOfTheServerStays() throws {
        let first = Self.named(#""image":[1,0],"text":[0,1]"#)
        let opened = try read(first, .vector)
        let made = try #require(try edit(first, Self.named(#""image":[1,2],"text":[0,1]"#), .vector))
        func merged(_ theirs: String) throws -> BerryDocument? {
            try made.applied(to: read(theirs, .vector), from: opened, kind: .vector)
        }
        let theirs = Self.named(#""image":[1,0],"text":[9,9]"#, tag: "y")
        let both = try #require(try merged(theirs))
        let vectors: BerryDocument = try #require(both["vector"])
        let (image, text): (BerryDocument, BerryDocument) = (try read("[1,2]", .vector), try read("[9,9]", .vector))
        #expect(vectors["image"] == image)
        #expect(vectors["text"] == text)
        #expect(both["payload"]?["tag"] == .string("y"))
        // What is sent then is still the own vector alone.
        let again = try #require(try DocumentEdit(of: read(theirs, .vector), to: both, in: "c", kind: .vector))
        #expect(again.vectors.map(\.path) == [["vector", "image"]] && again.changes.isEmpty)
        // The same one, changed or removed by somebody else.
        #expect(try merged(Self.named(#""image":[5,5],"text":[0,1]"#)) == nil)
        #expect(try merged(Self.named(#""text":[0,1]"#)) == nil)
        // Written by the own attempt already.
        #expect(try merged(Self.named(#""image":[1,2],"text":[9,9]"#)) != nil)
        #expect(try made.isApplied(to: read(Self.named(#""image":[1,2],"text":[9,9]"#), .vector), kind: .vector))
        #expect(try !made.isApplied(to: opened, kind: .vector))
    }

    @Test func aNameQdrantCannotReadIsRefusedBeforeItIsSent() throws {
        let opened = #"{"id":1,"payload":{"a\"b":1,"c":1}}"#
        #expect(throws: DocumentEdit.Problem.cannotRemove("a\"b")) {
            try self.edit(opened, #"{"id":1,"payload":{"c":1}}"#, .vector)
        }
        #expect(DocumentFilter.payloadKey("a_b-9") == "a_b-9")
        #expect(DocumentFilter.payloadKey("a.b") == #""a.b""#)
        #expect(DocumentFilter.payloadKey("") == #""""#)
        #expect(DocumentFilter.payloadKey(#"a\b"#) == nil)
    }

    /// JSON has whole numbers that Int64 has no room for. One that nobody
    /// touched would be written back as another number.
    @Test(arguments: [DataSourceKind.search, .vector])
    func aNumberThatWasReadRoundedIsNotWrittenBack(kind: DataSourceKind) throws {
        func document(_ fields: String) -> String {
            kind == .search ? #"{"_id":"1","_source":\#(fields)}"# : #"{"id":1,"payload":\#(fields)}"#
        }
        func edit(_ opened: String, _ edited: String) throws -> DocumentEdit? {
            try self.edit(document(opened), document(edited), kind)
        }
        let large = "12345678901234567890", line = #"{"id":\#(large),"n":1}"#
        let refused: [(String, String, String)] = [
            // Another field of the same item, another item, one that goes.
            (#"{"lines":[\#(line)]}"#, #"{"lines":[{"id":\#(large),"n":2}]}"#, "lines.0.id"),
            (#"{"lines":[1,\#(line)]}"#, #"{"lines":[2,\#(line)]}"#, "lines.1.id"),
            (#"{"lines":[1,\#(line)]}"#, #"{"lines":[\#(line)]}"#, "lines.0.id"),
            // Another name makes another field of the same value.
            (#"{"old":\#(large)}"#, #"{"new":\#(large)}"#, "new"),
            // The largest whole number that Qdrant keeps.
            (#"{"a":[18446744073709551615,1]}"#, #"{"a":[18446744073709551615,2]}"#, "a.0"),
        ]
        for (opened, edited, name) in refused {
            #expect(throws: DocumentEdit.Problem.inexactNumber(name)) { try edit(opened, edited) }
        }
        let allowed: [(String, String)] = [
            // The number itself, one that is not sent, and the largest that
            // is read exactly.
            (#"{"lines":[\#(line)]}"#, #"{"lines":[{"id":5,"n":1}]}"#), (#"{"id":\#(large),"n":1}"#, #"{"id":\#(large),"n":2}"#),
            (#"{"lines":[\#(line)],"n":1}"#, #"{"n":1}"#), (#"{"a":[9223372036854775807,1]}"#, #"{"a":[9223372036854775807,2]}"#),
            (#"{"a":[1]}"#, #"{"a":[1e20]}"#),
        ]
        for (opened, edited) in allowed { #expect(try edit(opened, edited) != nil) }
        // Qdrant keeps these as a Double, so they were read exactly.
        // Elasticsearch keeps the digits, which can be others.
        for number in ["1.7976931348623157e308", "6.022e23", "-\(large)", "100000000000000000000"] {
            let opened = #"{"a":[\#(number),1]}"#, edited = #"{"a":[\#(number),2]}"#
            if kind == .vector {
                #expect(try edit(opened, edited) != nil)
            } else {
                #expect(throws: DocumentEdit.Problem.inexactNumber("a.0")) { try edit(opened, edited) }
            }
        }
        // Elasticsearch takes a part of an object, Qdrant only the whole.
        let inside = (#"{"a":{"id":\#(large),"n":1}}"#, #"{"a":{"id":\#(large),"n":2}}"#)
        if kind == .search {
            #expect(try edit(inside.0, inside.1) != nil)
        } else {
            #expect(throws: DocumentEdit.Problem.inexactNumber("a.id")) { try edit(inside.0, inside.1) }
        }
    }

    @Test(arguments: [DataSourceKind.search, .vector])
    func aNameThatIsThereTwiceIsRefused(kind: DataSourceKind) {
        let id = kind == .search ? "_id" : "id", fields = kind == .search ? "_source" : "payload"
        #expect(throws: DocumentEdit.Problem.repeatedName) {
            try self.edit(#"{"\#(id)":"1","\#(fields)":{"a":1}}"#, #"{"\#(id)":"1","\#(fields)":{"a":1,"a":2}}"#, kind)
        }
        // Also inside of a value that is new.
        #expect(throws: DocumentEdit.Problem.repeatedName) {
            try self.edit(#"{"\#(id)":"1","\#(fields)":{}}"#, #"{"\#(id)":"1","\#(fields)":{"b":[{"a":1,"a":2}]}}"#, kind)
        }
        let changedID: DocumentEdit.Problem = kind == .search ? .changedID : .changedPointID
        #expect(throws: changedID) {
            try self.edit(#"{"\#(id)":"1","\#(fields)":{}}"#, #"{"\#(id)":"2","\#(fields)":{}}"#, kind)
        }
    }

    /// Null and a missing part stand for no fields, and nothing else than an
    /// object can hold them.
    @Test(arguments: [DataSourceKind.search, .vector])
    func thePartWithTheFieldsIsAnObject(kind: DataSourceKind) throws {
        let id = kind == .search ? "_id" : "id", part = kind == .search ? "_source" : "payload"
        let opened = #"{"\#(id)":"1","\#(part)":{"a":1}}"#
        for empty in [#"{"\#(id)":"1","\#(part)":null}"#, #"{"\#(id)":"1","\#(part)":{}}"#, #"{"\#(id)":"1"}"#] {
            let made = try #require(try edit(opened, empty, kind))
            #expect(made.changes == [DocumentChange(path: ["a"], old: .int(1), new: nil)])
            #expect(try edit(empty, empty, kind) == nil)
        }
        for wrong in ["[]", #""x""#, "1", "[{}]"] {
            #expect(throws: DocumentEdit.Problem.fieldsNotAnObject(part)) {
                try self.edit(opened, #"{"\#(id)":"1","\#(part)":\#(wrong)}"#, kind)
            }
        }
    }

    // MARK: Another version on the server

    @Test func theSameEditIsMadeToAnotherVersion() throws {
        let first = #"{"_id":1,"a":1,"b":{"c":1},"list":[1,2],"old":1}"#
        let made = try #require(try edit(first, #"{"_id":1,"a":2,"b":{"c":1,"d":3},"list":[1,5]}"#, .document))
        let opened = try read(first, .document)
        let theirs = try read(#"{"_id":1,"a":9,"b":{"c":4},"list":[7,2],"old":1,"more":true}"#, .document)
        let both = try read(#"{"_id":1,"a":2,"b":{"c":4,"d":3},"list":[7,5],"more":true}"#, .document)
        #expect(made.applied(to: theirs, from: opened, kind: .document) == both)
        #expect(!made.isApplied(to: theirs, kind: .document))
        #expect(made.isApplied(to: both, kind: .document))
    }

    /// Otherwise the own write is shown as the change of somebody else.
    @Test func aWriteOfTheWholeIsKnownAgain() throws {
        let first = #"{"_id":1,"a":1,"b":2}"#, moved = #"{"_id":1,"b":2,"a":1}"#
        let order = try #require(try edit(first, moved, .document))
        #expect(try order.isApplied(to: read(moved, .document), kind: .document))
        #expect(try !order.isApplied(to: read(first, .document), kind: .document))
        #expect(try !order.isApplied(to: read(#"{"_id":1,"b":2,"a":1,"c":3}"#, .document), kind: .document))

        let new = Self.point.replacingOccurrences(of: "[0.25,1]", with: "[0.1,2]")
        let vector = try #require(try edit(Self.point, new, .vector))
        func stored(_ floats: [Float]) -> BerryDocument {
            .object([("id", .int(1)), ("payload", .object([])), ("vector", .vector(floats))])
        }
        // The payload is no part of what was written.
        #expect(vector.isApplied(to: stored([0.1, 2]), kind: .vector))
        #expect(!vector.isApplied(to: stored([0.25, 1]), kind: .vector))
    }

    /// Another item may be at the position now.
    @Test(arguments: [#"{"_id":1,"list":[2,1]}"#, #"{"_id":1,"list":[1]}"#, #"{"_id":1,"list":3}"#, #"{"_id":1}"#])
    func anItemThatIsNoLongerThereIsNotGuessed(theirs: String) throws {
        let made = try #require(try edit(#"{"_id":1,"list":[1,2]}"#, #"{"_id":1,"list":[1,5]}"#, .document))
        let opened = try read(#"{"_id":1,"list":[1,2]}"#, .document), stored = try read(theirs, .document)
        #expect(made.applied(to: stored, from: opened, kind: .document) == nil)
    }

    struct Meanwhile: Sendable {
        let opened, edited, theirs: String
        /// Nil when the person has to decide.
        let both: String?

        init(_ opened: String, _ edited: String, _ theirs: String, _ both: String?) {
            self.opened = opened
            self.edited = edited
            self.theirs = theirs
            self.both = both
        }
    }

    static let changedByBoth: [Meanwhile] = [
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
        // The same line, changed by both.
        Meanwhile(#"[{"p":1,"q":1}]"#, #"[{"p":9,"q":1}]"#, #"[{"p":1,"q":5}]"#, nil),
        // Two lines that are alike: either can have moved.
        Meanwhile("[1,1]", "[1,9]", "[0,1,1]", nil),
        Meanwhile("[[1,2],3]", "[[1,9],3]", "[[2,1],3]", nil),
        // A whole list or object, with what somebody added to it.
        Meanwhile("[1,2]", "[1]", "[1,2,3]", nil),
        Meanwhile("[1,2]", "[1]", "[1,2]", "[1]"),
        Meanwhile(#"{"a":1}"#, "5", #"{"a":1,"b":2}"#, nil),
        Meanwhile("5", #"{"a":1}"#, "6", nil),
    ]

    @Test(arguments: changedByBoth, [DataSourceKind.document, .vector])
    func aChangeIsMadeOnlyToWhatItWasMadeTo(_ meanwhile: Meanwhile, kind: DataSourceKind) throws {
        func document(_ list: String) -> String {
            kind == .document ? #"{"_id":1,"x":\#(list)}"# : #"{"id":1,"payload":{"x":\#(list)}}"#
        }
        let made = try #require(try edit(document(meanwhile.opened), document(meanwhile.edited), kind))
        let opened = try read(document(meanwhile.opened), kind), theirs = try read(document(meanwhile.theirs), kind)
        let both = made.applied(to: theirs, from: opened, kind: kind)
        let expected = try meanwhile.both.map { try read(document($0), kind) }
        #expect(both == expected, "\(meanwhile.theirs)")
    }

    @Test func theVersionOfAPointKeepsItsVector() throws {
        let edited = Self.point.replacingOccurrences(of: #""b":1"#, with: #""b":2"#)
        let made = try #require(try edit(Self.point, edited, .vector))
        let theirs = try read(#"{"id":7,"vector":[3,4],"payload":{"a":{"b":1},"tag":"y"}}"#, .vector)
        let opened = try read(Self.point, .vector)
        let both = try #require(made.applied(to: theirs, from: opened, kind: .vector))
        #expect(both["vector"] == theirs["vector"])
        #expect(both["payload"] == (try read(#"{"a":{"b":2},"tag":"y"}"#, .vector)))
    }

    @Test func eachReasonIsTranslated() throws {
        let path = try #require(dataSourceKitModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let vietnamese = try #require(Bundle(path: path))
        let problems: [DocumentEdit.Problem] = [
            .changedID, .changedPointID, .unusableID, .cannotRemove("a"), .fieldsNotAnObject("payload"),
            .outsideOfFields("a", part: "payload"), .repeatedName, .noVector, .inexactNumber("a"),
        ]
        for problem in problems {
            #expect(problem.message(in: vietnamese) != problem.localizedDescription)
        }
    }
}

@Suite("Types of the values in a document")
struct DocumentValueTypeTests {
    private static let values: [BerryDocument] = [
        .string("a\nb"), .string(""), .int(-5), .int(5_000_000_000), .int64(5), .double(5), .double(0.1), .double(-0.0),
        .double(.infinity), .bson(.decimal128(Decimal128("19.90")!)), .bool(true), .date(milliseconds: 1_769_851_800_123),
        .date(milliseconds: -1), .date(milliseconds: 9_000_000_000_000_000), .objectID("56e1fc72e0c917e9c4714161"), .null, .object([("a", .int64(1))]),
        .array([.int(1), .double(1)]), .bson(.regularExpression(pattern: "^a", options: "i")), .bson(.minKey),
    ]

    /// What a field shows is what it is, so opening an editor and closing it
    /// again changes nothing.
    @Test(arguments: values) func aTextIsReadBackAsTheSameValue(value: BerryDocument) throws {
        let type = DocumentValueType(of: value, kind: .document)
        let read = try #require(type.value(of: DocumentValueType.text(of: value), kind: .document))
        #expect(read.isStored(like: value), "\(value)")
        // `5` as Int64 stays one, though Int32 has room for it.
        #expect(DocumentValueType(of: read, kind: .document) == type)
    }

    @Test(arguments: [
        (DocumentValueType.int32, "5000000000"), (.int32, "1.5"), (.int32, "abc"), (.int32, ""), (.int64, "9223372036854775808"),
        (.double, "abc"), (.decimal128, "1.2.3"), (.boolean, "yes"), (.date, "yesterday"), (.objectID, "56e1"),
        (.object, "[1]"), (.array, "{}"), (.object, "{"), (.null, ""),
    ]) func aTextOfAnotherKindIsRefused(type: DocumentValueType, text: String) {
        #expect(type.value(of: text, kind: .document) == nil)
    }

    @Test func aTypeChangesOnlyWhenTheValueStaysTheSame() {
        func converted(_ value: BerryDocument, _ type: DocumentValueType) -> BerryDocument? {
            type.converted(value, kind: .document)
        }
        #expect(converted(.int(5), .int64) == .int64(5))
        #expect(converted(.int(5), .double) == .double(5))
        #expect(converted(.double(5), .int32) == .int(5))
        #expect(converted(.double(2.5), .int32) == nil)
        #expect(converted(.int(5_000_000_000), .int32) == nil)
        // A double has no room for each whole number.
        #expect(converted(.int(9_007_199_254_740_993), .double) == nil)
        #expect(converted(.string("007"), .int32) == .int(7))
        #expect(converted(.string("abc"), .int32) == nil)
        #expect(converted(.string("true"), .boolean) == .bool(true))
        #expect(converted(.bool(true), .string) == .string("true"))
        #expect(converted(.string("2026-01-31T09:30:00Z"), .date) == .date(milliseconds: 1_769_851_800_000))
        #expect(converted(.object([]), .string) == nil)
        #expect(converted(.string("x"), .null) == .null)
        #expect(converted(.null, .array) == .array([]))
    }

    @Test func jsonHasOneKindOfNumbers() {
        for kind in [DataSourceKind.search, .vector] {
            #expect(DocumentValueType(of: .int(5), kind: kind) == .double)
            #expect(DocumentValueType.title(of: .int(5), kind: kind) == "Number")
            // A whole number is sent as one.
            #expect(DocumentValueType.double.value(of: "9007199254740993", kind: kind) == .int(9_007_199_254_740_993))
            #expect(DocumentValueType.double.value(of: "1.5", kind: kind) == .double(1.5))
            #expect(DocumentValueType.double.value(of: "NaN", kind: kind) == nil)
            #expect(!DocumentValueType.choices(for: kind).contains(.objectID))
        }
    }

    @Test func eachChoiceHasAValueOfItsType() {
        for kind in [DataSourceKind.document, .search, .vector] {
            for type in DocumentValueType.choices(for: kind) {
                #expect(DocumentValueType(of: type.newValue(for: kind), kind: kind) == type)
            }
        }
    }
}
