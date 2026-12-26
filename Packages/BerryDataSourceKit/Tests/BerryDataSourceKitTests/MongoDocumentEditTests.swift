import Foundation
import Testing

@testable import BerryDataSourceKit

@Suite("MongoDB document edit")
struct MongoDocumentEditTests {
    /// The filter and the update as text, for documents given as text.
    private func edit(_ opened: String, _ edited: String) throws -> (filter: String, update: String)? {
        let edit = try DocumentEdit(
            of: ExtendedJSON.parse(opened), to: ExtendedJSON.parse(edited), in: "c", kind: .document
        )
        guard let edit else { return nil }
        guard case .updateByFilter("c", let filter, let update, multi: false, _) = edit.command else {
            Issue.record("expected an update of one document")
            return nil
        }
        return (ExtendedJSON.text(filter), ExtendedJSON.text(update))
    }

    @Test func anUntouchedDocumentIsNotWritten() throws {
        let text = #"{"_id":1,"at":{"$date":"2026-01-31T09:30:00Z"},"n":{"$numberDouble":"NaN"}}"#
        #expect(try edit(text, text) == nil)
    }

    @Test func aChangedFieldIsSetAndMustStillHoldTheOpenedValue() throws {
        let change = try #require(try edit(
            #"{"_id":1,"name":"ann","at":{"$date":"2026-01-31T09:30:00Z"}}"#,
            #"{"_id":1,"name":"bob","at":{"$date":"2026-01-31T09:30:00Z"}}"#
        ))
        #expect(change.update == #"{"$set":{"name":"bob"}}"#)
        #expect(change.filter == #"{"_id":1,"$expr":{"$and":[{"$eq":["$name",{"$literal":"ann"}]}]}}"#)
    }

    @Test func addedAndRemovedFieldsAreSetAndUnset() throws {
        let change = try #require(try edit(#"{"_id":1,"old":1,"keep":2}"#, #"{"_id":1,"keep":2,"new":{"$numberLong":"3"}}"#))
        #expect(change.update == #"{"$set":{"new":{"$numberLong":"3"}},"$unset":{"old":""}}"#)
        #expect(change.filter == #"{"_id":1,"new":{"$exists":false},"$expr":{"$and":[{"$eq":["$old",{"$literal":1}]}]}}"#)
    }

    @Test func aNestedChangeIsAPath() throws {
        let nested = try #require(try edit(
            #"{"_id":1,"a":{"b":{"c":1,"d":2,"e":3}}}"#, #"{"_id":1,"a":{"b":{"c":1,"d":5}}}"#
        ))
        #expect(nested.update == #"{"$set":{"a.b.d":5},"$unset":{"a.b.e":""}}"#)
    }

    /// What stands beside the field in its object is not written, so it can
    /// have changed. A list in place of the object could look the same to the
    /// path.
    @Test func onlyTheReplacedPartOfAnObjectMustStillHold() throws {
        let isObject = #"{"$eq":[{"$type":"$a"},"object"]}"#
        let changed = try #require(try edit(#"{"_id":1,"a":{"b":1,"c":1}}"#, #"{"_id":1,"a":{"b":2,"c":1}}"#))
        #expect(changed.filter == #"{"_id":1,"$expr":{"$and":[\#(isObject),{"$eq":["$a.b",{"$literal":1}]}]}}"#)
        let added = try #require(try edit(#"{"_id":1,"a":{"c":1}}"#, #"{"_id":1,"a":{"c":1,"d":2}}"#))
        #expect(added.filter == #"{"_id":1,"a.d":{"$exists":false},"$expr":{"$and":[\#(isObject)]}}"#)
        // The parent is asked for once, and a list as a whole.
        let two = try #require(try edit(#"{"_id":1,"a":{"b":1,"l":[1,2]}}"#, #"{"_id":1,"a":{"b":2,"l":[8,9]}}"#))
        #expect(two.update == #"{"$set":{"a.b":2,"a.l.0":8,"a.l.1":9}}"#)
        #expect(two.filter == #"{"_id":1,"$expr":{"$and":[\#(isObject),{"$eq":["$a.b",{"$literal":1}]},"#
            + #"{"$eq":["$a.l",{"$literal":[1,2]}]}]}}"#)
    }

    /// A list further out makes a list of the path to the parent, so the
    /// parent alone tells.
    @Test func aListInPlaceOfAnOuterObjectIsNoMatch() throws {
        let opened = #"{"_id":1,"a":{"b":{"c":["x"]}}}"#, mine = #"{"_id":1,"a":{"b":{"c":["y"]}}}"#
        let change = try #require(try edit(opened, mine))
        #expect(change.filter == #"{"_id":1,"$expr":{"$and":[{"$eq":[{"$type":"$a.b"},"object"]},"#
            + #"{"$eq":["$a.b.c",{"$literal":["x"]}]}]}}"#)
        let made = try #require(try DocumentEdit(
            of: ExtendedJSON.parse(opened), to: ExtendedJSON.parse(mine), in: "c", kind: .document
        ))
        for (stored, isFree) in [(#"{"_id":1,"a":[{"b":{"c":["x"]}}]}"#, false), (#"{"_id":1,"a":{"b":{"c":["x"],"d":1}}}"#, true)] {
            let now = try ExtendedJSON.parse(stored)
            #expect(try made.replacesTheSame(in: now, as: ExtendedJSON.parse(opened), kind: .document) == isFree)
        }
    }

    /// A name that no path can say takes writes of whole fields, for the other
    /// changes of the edit as well.
    @Test func anOddNameMakesEveryChangedFieldHoldAsAWhole() throws {
        let change = try #require(try edit(
            #"{"_id":1,"a":{"b":1,"c":1},"$x":1}"#, #"{"_id":1,"a":{"b":2,"c":1},"$x":2}"#
        ))
        #expect(change.filter == #"{"_id":1,"$expr":{"$and":[{"$eq":["$a",{"$literal":{"b":1,"c":1}}]},"#
            + #"{"$eq":[{"$getField":{"$literal":"$x"}},{"$literal":1}]}]}}"#)
    }

    /// Two names that `String` takes for one are two fields to the server.
    @Test func listsWithNamesThatLookAlikeAreBothAskedFor() throws {
        let change = try #require(try edit(
            "{\"_id\":1,\"e\u{301}\":[1],\"\u{E9}\":[2]}", "{\"_id\":1,\"e\u{301}\":[3],\"\u{E9}\":[4]}"
        ))
        #expect(change.filter.contains(#"{"$literal":[1]}"#) && change.filter.contains(#"{"$literal":[2]}"#))
    }

    /// A collection that ignores case would still find "ann" where there is
    /// "ANN" by now.
    @Test func textsAreComparedExactly() throws {
        func collation(_ opened: String, _ edited: String, hasOwn: Bool = true) throws -> BerryDocument? {
            let edit = try DocumentEdit(
                of: ExtendedJSON.parse(opened), to: ExtendedJSON.parse(edited), in: "c", kind: .document, hasOwnCollation: hasOwn
            )
            guard case .updateByFilter(_, _, _, _, let collation)? = edit?.command else { return nil }
            return collation
        }
        let simple = BerryDocument.object([("locale", .string("simple"))])
        #expect(try collation(#"{"_id":1,"a":"x"}"#, #"{"_id":1,"a":"y"}"#) == simple)
        // The condition on the _id is exact, and uses its index, without that.
        #expect(try collation(#"{"_id":"1","a":1}"#, #"{"_id":"1","a":2}"#) == nil)
        #expect(try collation(#"{"_id":"1","a":1,"b":1}"#, #"{"_id":"1","b":1,"a":1}"#) == nil)
        #expect(try collation(#"{"_id":"1","a":"x"}"#, #"{"_id":"1","a":"y"}"#) == simple)
        // A collection without a collation compares like that by itself.
        #expect(try collation(#"{"_id":1,"a":"x"}"#, #"{"_id":1,"a":"y"}"#, hasOwn: false) == nil)
        #expect(try collation(#"{"_id":1,"a":"x","b":1}"#, #"{"_id":1,"b":1,"a":"x"}"#, hasOwn: false) == nil)
        #expect(try collation(#"{"_id":1,"a":[{"b":"x"}]}"#, #"{"_id":1,"a":[]}"#) == simple)
        #expect(try collation(#"{"_id":1,"a":"x","b":1}"#, #"{"_id":1,"b":1,"a":"x"}"#) == simple)
        #expect(try collation(#"{"_id":1,"a":1,"b":"x"}"#, #"{"_id":1,"a":2,"b":"x"}"#) == nil)
    }

    /// Another document can have taken the place of "ann" as "ANN", which is
    /// the same `_id` to a collection that ignores case.
    @Test func anEditIsForExactlyThisID() throws {
        func filter(_ opened: String, _ edited: String, hasOwn: Bool) throws -> String? {
            let edit = try DocumentEdit(
                of: ExtendedJSON.parse(opened), to: ExtendedJSON.parse(edited), in: "c", kind: .document, hasOwnCollation: hasOwn
            )
            guard case .updateByFilter(_, let filter, _, _, _)? = edit?.command else { return nil }
            return ExtendedJSON.text(filter)
        }
        let opened = #"{"_id":"a.n","n":1,"m":1}"#, exact = #"{"_id":{"$eq":"a.n","$regex":"\\Aa\\.n\\z"},"#
        for edited in [#"{"_id":"a.n","n":2,"m":1}"#, #"{"_id":"a.n","m":1,"n":1}"#] {
            let own = try #require(try filter(opened, edited, hasOwn: true))
            #expect(own.hasPrefix(exact))
            let plain = try #require(try filter(opened, edited, hasOwn: false))
            #expect(plain.hasPrefix(#"{"_id":"a.n","#))
        }
    }

    /// `NSRegularExpression` stands in for the server, which reads the same
    /// anchors and escapes.
    @Test(arguments: [
        ("ann", "ANN"), ("ann", "ann\n"), ("ann", "xann"), ("a\nb", "a\nB"), ("\nann", "ann"),
        ("a.b*c+(d)[e]{f}|g/h\\i^j$k?#l -m", "axb*c+(d)[e]{f}|g/h\\i^j$k?#l -m"),
        ("\u{1EC7}", "\u{1EB9}\u{302}"), ("e\u{301}", "\u{E9}"), (".\u{301}", "x\u{301}"), ("a\0b", "a"), ("a\u{0}1", "a\u{0}2"),
        ("\\Qa\\E", "a"), ("", "\n"), ("😀", "😁"),
    ]) func thePatternOfAnIDMatchesNoOther(id: String, other: String) throws {
        let exact = DocumentEdit.exactID(.string(id), hasOwnCollation: true)
        #expect(exact["$eq"] == .string(id))
        guard case .string(let pattern)? = exact["$regex"] else {
            Issue.record("expected a pattern")
            return
        }
        // The server refuses a pattern that holds one.
        #expect(!pattern.utf8.contains(0))
        let expression = try NSRegularExpression(pattern: pattern)
        func matches(_ text: String) -> Bool {
            expression.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
        }
        #expect(matches(id))
        #expect(!matches(other))
    }

    @Test func onlyATextNeedsAnExactCondition() {
        for id in [BerryDocument.int(1), .objectID("56e1fc72e0c917e9c4714161"), .null] {
            #expect(DocumentEdit.exactID(id, hasOwnCollation: true) == id)
        }
        #expect(DocumentEdit.exactID(.string("ann"), hasOwnCollation: false) == .string("ann"))
    }

    @Test func aDeleteIsForExactlyThisID() throws {
        let change = DocumentEdit.deletion(of: .string("ann"), in: "c", kind: .document)
        guard case .deleteByFilter("c", let filter, multi: false) = change else {
            Issue.record("expected a delete of one document by a filter")
            return
        }
        #expect(ExtendedJSON.text(filter) == #"{"_id":{"$eq":"ann","$regex":"\\Aann\\z"}}"#)

        // An empty text stays a delete by id, which is refused.
        let others: [DataSourceChangeSet] = [
            DocumentEdit.deletion(of: .string("ann"), in: "c", kind: .document, hasOwnCollation: false),
            DocumentEdit.deletion(of: .int(1), in: "c", kind: .document),
            DocumentEdit.deletion(of: .string("ann"), in: "c", kind: .search),
            DocumentEdit.deletion(of: .string("ann"), in: "c", kind: .vector),
            DocumentEdit.deletion(of: .string(""), in: "c", kind: .document),
        ]
        for other in others {
            guard case .delete("c", _) = other else {
                Issue.record("expected a delete by id")
                continue
            }
        }
        #expect(throws: DataSourceError.self) { try DataSourceDangerGuard.requireDocumentID(others[4]) }
    }

    /// The filter asks for the whole list, so its positions are the ones that
    /// were edited. A list that got longer or shorter is one value.
    @Test func anItemOfAListIsAPathToo() throws {
        let item = try #require(try edit(#"{"_id":1,"a":[{"b":1},2]}"#, #"{"_id":1,"a":[{"b":3},2]}"#))
        #expect(item.update == #"{"$set":{"a.0.b":3}}"#)
        #expect(item.filter == #"{"_id":1,"$expr":{"$and":[{"$eq":["$a",{"$literal":[{"b":1},2]}]}]}}"#)
        let longer = try #require(try edit(#"{"_id":1,"a":[1,2]}"#, #"{"_id":1,"a":[1,2,3]}"#))
        #expect(longer.update == #"{"$set":{"a":[1,2,3]}}"#)
    }

    /// The same number in another type is a change: the person typed it.
    @Test func aChangeOfTypeAloneIsSet() throws {
        #expect(try edit(#"{"_id":1,"n":5}"#, #"{"_id":1,"n":5.0}"#)?.update == #"{"$set":{"n":5.0}}"#)
        #expect(try edit(#"{"_id":1,"n":5}"#, #"{"_id":1,"n":{"$numberLong":"5"}}"#)?.update
            == #"{"$set":{"n":{"$numberLong":"5"}}}"#)
    }

    /// Swift compares strings by their meaning and zeros by their value; the
    /// server stores the difference. Taking these for no change would close
    /// the sheet as if the document had been saved.
    @Test(arguments: [
        ("\"e\u{301}\"", "\"\u{E9}\""), ("0.0", "-0.0"), (#"{"$symbol":"e\u0301"}"#, #"{"$symbol":"\u00e9"}"#),
    ]) func aChangeOnlyTheStoredBytesShowIsSet(old: String, new: String) throws {
        let change = try #require(try edit(#"{"_id":1,"v":\#(old)}"#, #"{"_id":1,"v":\#(new)}"#))
        let value = try ExtendedJSON.text(ExtendedJSON.parse(new))
        #expect(Array(change.update.utf8) == Array(#"{"$set":{"v":\#(value)}}"#.utf8))
        // In a list the changed item is set and the others stay.
        let item = try #require(try edit(#"{"_id":1,"v":[1,\#(old)]}"#, #"{"_id":1,"v":[1,\#(new)]}"#))
        #expect(Array(item.update.utf8) == Array(#"{"$set":{"v.1":\#(value)}}"#.utf8))
    }

    @Test func aNameInAnotherUnicodeFormIsAnotherField() throws {
        let change = try #require(try edit("{\"_id\":1,\"e\u{301}\":1}", "{\"_id\":1,\"\u{E9}\":1}"))
        #expect(Array(change.update.utf8)
            == Array("{\"$set\":{\"\u{E9}\":1},\"$unset\":{\"e\u{301}\":\"\"}}".utf8))
        #expect(change.filter.contains("$exists"))
    }

    /// `$set: {"a.b": 1}` would write into the field `a` instead. The other
    /// fields of the document are not in the update.
    @Test(arguments: [
        (#"{"_id":1,"a.b":1,"z":0}"#, #"{"_id":1,"a.b":2,"z":0}"#, "a.b", #"{"$literal":2}"#),
        (#"{"_id":1,"a.b":1,"z":0}"#, #"{"_id":1,"z":0}"#, "a.b", #""$$REMOVE""#),
        (#"{"_id":1,"$x":1}"#, #"{"_id":1,"$x":2}"#, "$x", #"{"$literal":2}"#),
        (#"{"_id":1,"in":{"$x":1,"y":3}}"#, #"{"_id":1,"in":{"$x":2,"y":3}}"#, "in", #"{"$literal":{"$x":2,"y":3}}"#),
        (#"{"_id":1}"#, #"{"_id":1,"":2}"#, "", #"{"$literal":2}"#),
    ]) func aNameNoPathCanSayIsSetByItsName(opened: String, edited: String, name: String, value: String) throws {
        let change = try #require(try edit(opened, edited))
        let field = #"{"field":{"$literal":"\#(name)"},"input":"$$ROOT","value":\#(value)}"#
        #expect(change.update == #"[{"$replaceWith":{"$setField":\#(field)}}]"#)
    }

    @Test func aNameNoPathCanSayMustStillHoldTheOpenedValue() throws {
        let changed = try #require(try edit(#"{"_id":1,"a.b":1}"#, #"{"_id":1,"a.b":2}"#))
        #expect(changed.filter
            == #"{"_id":1,"$expr":{"$and":[{"$eq":[{"$getField":{"$literal":"a.b"}},{"$literal":1}]}]}}"#)
        let added = try #require(try edit(#"{"_id":1}"#, #"{"_id":1,"a.b":2}"#))
        #expect(added.filter
            == #"{"_id":1,"$expr":{"$and":[{"$eq":[{"$type":{"$getField":{"$literal":"a.b"}}},"missing"]}]}}"#)
    }

    @Test(arguments: [
        (#"{"_id":1,"a":1,"a":2}"#, #"{"_id":1,"a":1,"a":3}"#),
        (#"{"_id":1,"a":1,"b":2}"#, #"{"_id":1,"b":2,"a":1}"#),
        (#"{"_id":1,"in":{"a":1,"b":2}}"#, #"{"_id":1,"in":{"b":2,"a":1}}"#),
    ]) func anotherOrderReplacesTheDocumentAsOpened(opened: String, edited: String) throws {
        let change = try #require(try edit(opened, edited))
        #expect(change.update == #"[{"$replaceWith":{"$literal":\#(edited)}}]"#)
        #expect(change.filter == #"{"_id":1,"$expr":{"$eq":["$$ROOT",{"$literal":\#(opened)}]}}"#)
    }

    @Test func aFieldBesideAnOddNameIsStillSetByPath() throws {
        #expect(try edit(#"{"_id":1,"a.b":1,"c":1}"#, #"{"_id":1,"a.b":1,"c":2}"#)?.update == #"{"$set":{"c":2}}"#)
    }

    @Test func theIDCannotChange() {
        for edited in [#"{"_id":2,"a":1}"#, #"{"a":1}"#] {
            #expect(throws: DocumentEdit.Problem.changedID) { try edit(#"{"_id":1,"a":1}"#, edited) }
        }
    }
}
