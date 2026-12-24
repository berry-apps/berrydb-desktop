import Foundation
import Testing

@testable import BerryDataSourceKit

@Suite("MongoDB document edit")
struct MongoDocumentEditTests {
    /// The filter and the update as text, for documents given as text.
    private func edit(_ opened: String, _ edited: String) throws -> (filter: String, update: String)? {
        let change = try MongoDocumentEdit.change(
            collection: "c", opened: ExtendedJSON.parse(opened), edited: ExtendedJSON.parse(edited)
        )
        guard let change else { return nil }
        guard case .updateByFilter("c", let filter, let update, multi: false) = change else {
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

    @Test func aNestedChangeIsAPathAndAnArrayIsOneValue() throws {
        let nested = try #require(try edit(
            #"{"_id":1,"a":{"b":{"c":1,"d":2,"e":3}}}"#, #"{"_id":1,"a":{"b":{"c":1,"d":5}}}"#
        ))
        #expect(nested.update == #"{"$set":{"a.b.d":5},"$unset":{"a.b.e":""}}"#)
        let array = try #require(try edit(#"{"_id":1,"a":[{"b":1},2]}"#, #"{"_id":1,"a":[{"b":3},2]}"#))
        #expect(array.update == #"{"$set":{"a":[{"b":3},2]}}"#)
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
        ("\"e\u{301}\"", "\"\u{E9}\""), ("0.0", "-0.0"), ("[\"e\u{301}\"]", "[\"\u{E9}\"]"),
        (#"{"$symbol":"e\u0301"}"#, #"{"$symbol":"\u00e9"}"#),
    ]) func aChangeOnlyTheStoredBytesShowIsSet(old: String, new: String) throws {
        let change = try #require(try edit(#"{"_id":1,"v":\#(old)}"#, #"{"_id":1,"v":\#(new)}"#))
        let value = try ExtendedJSON.text(ExtendedJSON.parse(new))
        #expect(Array(change.update.utf8) == Array(#"{"$set":{"v":\#(value)}}"#.utf8))
    }

    @Test func aNameInAnotherUnicodeFormIsAnotherField() throws {
        let change = try #require(try edit("{\"_id\":1,\"e\u{301}\":1}", "{\"_id\":1,\"\u{E9}\":1}"))
        #expect(Array(change.update.utf8)
            == Array("{\"$set\":{\"\u{E9}\":1},\"$unset\":{\"e\u{301}\":\"\"}}".utf8))
        #expect(change.filter.contains("$exists"))
    }

    /// `$set: {"a.b": 1}` would write into the field `a` instead.
    @Test(arguments: [
        (#"{"_id":1,"a.b":1}"#, #"{"_id":1,"a.b":2}"#),
        (#"{"_id":1,"a.b":1}"#, #"{"_id":1}"#),
        (#"{"_id":1,"$x":1}"#, #"{"_id":1,"$x":2}"#),
        (#"{"_id":1,"in":{"$x":1}}"#, #"{"_id":1,"in":{"$x":2}}"#),
        (#"{"_id":1}"#, #"{"_id":1,"":2}"#),
        (#"{"_id":1,"a":1,"a":2}"#, #"{"_id":1,"a":1,"a":3}"#),
        (#"{"_id":1,"a":1,"b":2}"#, #"{"_id":1,"b":2,"a":1}"#),
        (#"{"_id":1,"in":{"a":1,"b":2}}"#, #"{"_id":1,"in":{"b":2,"a":1}}"#),
    ]) func aChangeNoPathCanSayReplacesTheDocumentAsOpened(opened: String, edited: String) throws {
        let change = try #require(try edit(opened, edited))
        #expect(change.update == #"[{"$replaceWith":{"$literal":\#(edited)}}]"#)
        #expect(change.filter == #"{"_id":1,"$expr":{"$eq":["$$ROOT",{"$literal":\#(opened)}]}}"#)
    }

    @Test func aFieldBesideAnOddNameIsStillSetByPath() throws {
        #expect(try edit(#"{"_id":1,"a.b":1,"c":1}"#, #"{"_id":1,"a.b":1,"c":2}"#)?.update == #"{"$set":{"c":2}}"#)
    }

    @Test func theIDCannotChange() {
        for edited in [#"{"_id":2,"a":1}"#, #"{"a":1}"#] {
            #expect(throws: MongoDocumentEdit.Problem.changedID) { try edit(#"{"_id":1,"a":1}"#, edited) }
        }
    }
}
