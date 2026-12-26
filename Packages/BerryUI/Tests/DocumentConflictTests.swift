import BerryDataSourceKit
import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// The choices between the versions of a document, as the screen has them.
@Suite("Conflict of document versions")
struct DocumentConflictTests {
    private func conflict(
        _ opened: String, server: String, mine: String, _ kind: DataSourceKind = .document, after earlier: DocumentConflict? = nil
    ) throws -> DocumentConflict {
        func read(_ text: String) throws -> BerryDocument {
            try ExtendedJSON.read(text, as: kind == .document ? .document : .plainJSON)
        }
        return try DocumentConflict(
            opened: read(opened), server: read(server), mine: read(mine), kind: kind, readAt: Date(timeIntervalSince1970: 0),
            earlier: earlier?.comparison
        )
    }

    /// The one field `x` in the three versions; nil where it is not there.
    private func row(
        _ opened: BerryDocument?, server: BerryDocument?, mine: BerryDocument?, _ kind: DataSourceKind = .document
    ) throws -> DocumentConflict.Row {
        func document(_ value: BerryDocument?) -> BerryDocument {
            var fields: [(String, BerryDocument)] = []
            if let value { fields.append(("x", value)) }
            guard let part = DocumentEdit.fieldsPart(of: kind) else { return .object(fields) }
            return .object([(part, .object(fields))])
        }
        let made = DocumentConflict(
            opened: document(opened), server: document(server), mine: document(mine), kind: kind,
            readAt: Date(timeIntervalSince1970: 0)
        )
        return try #require((made.decisions + made.others).first)
    }

    private func choices(_ conflict: DocumentConflict) -> [DocumentConflict.Option?] {
        conflict.decisions.map { conflict.field(of: $0).choice }
    }

    private func titles(_ row: DocumentConflict.Row, in conflict: DocumentConflict) -> [String] {
        let field = conflict.field(of: row)
        return field.options.map { DocumentConflict.title(of: $0, for: field) }
    }

    @Test func whatNeedsAChoiceComesFirstAndStaysInItsPlace() throws {
        var made = try conflict(
            #"{"a":1,"b":1,"c":1,"d":1}"#, server: #"{"a":1,"b":5,"c":5,"d":5}"#, mine: #"{"a":2,"b":1,"c":2,"d":2}"#
        )
        #expect(made.decisions.map(\.name) == ["c", "d"])
        #expect(made.others.map(\.name) == ["a", "b"])
        #expect(made.others.map { DocumentConflict.status(of: made.field(of: $0)) } == [.onlyMine, .onlyServer])
        #expect(made.openCount == 2 && made.selection == made.decisions[0].id)
        made.choose(.mine, for: made.decisions[1].id)
        #expect(made.decisions.map(\.name) == ["c", "d"])
        #expect(made.openCount == 1 && choices(made) == [nil, .mine])
    }

    // MARK: Keyboard

    @Test func aNumberChoosesAndGoesToTheNextOpenField() throws {
        var made = try conflict(
            #"{"a":1,"b":1,"c":1}"#, server: #"{"a":5,"b":5,"c":5}"#, mine: #"{"a":2,"b":2,"c":2}"#
        )
        let keys = made.decisions.map(\.id)
        made.choose(number: 1)
        #expect(made.selection == keys[1])
        made.choose(number: 3)
        #expect(made.selection == keys[1] && choices(made) == [.server, nil, nil])
        made.move(by: 1)
        made.choose(number: 2)
        // Round to the one that was passed over.
        #expect(made.selection == keys[1])
        made.choose(number: 2)
        #expect(made.selection == keys[1] && made.openCount == 0)
        #expect(choices(made) == [.server, .mine, .mine])
    }

    /// The focus of VoiceOver does not follow the selection.
    @Test func eachStepIsSpoken() throws {
        var made = try conflict(#"{"a":1,"b":1}"#, server: #"{"a":5,"b":5}"#, mine: #"{"a":2,"b":2}"#)
        #expect(made.spoken.isEmpty && made.progress == "Fields still to choose: 2")
        made.choose(number: 2)
        #expect(made.spoken == "a: Save your value\nFields still to choose: 1\nb")
        made.move(by: -1)
        #expect(made.spoken == "a")
        // Another choice for the same field changes no count.
        made.choose(.server, for: made.decisions[0].id)
        #expect(made.spoken == "a: Keep the server’s value\nFields still to choose: 1")
        made.chooseAll(.mine)
        #expect(made.spoken == "Everything is chosen." && made.spoken == made.progress)
    }

    @Test func theArrowsStopAtBothEndsAndOpenWhatIsFolded() throws {
        let names = (1...12).map { "f\($0)" }
        let fields = names.map { #""\#($0)":1"# }.joined(separator: ",")
        let changed = names.map { #""\#($0)":2"# }.joined(separator: ",")
        var made = try conflict("{\"a\":1,\(fields)}", server: "{\"a\":5,\(changed)}", mine: "{\"a\":2,\(fields)}")
        #expect(made.others.count == 12 && !made.showsOthers)
        made.move(by: -1)
        #expect(made.selection == made.decisions[0].id)
        made.move(by: 1)
        #expect(made.showsOthers && made.selection == made.others[0].id)
        // Nothing can be chosen where only the server changed something.
        made.choose(number: 2)
        #expect(made.selection == made.others[0].id && made.openCount == 1)
        made.move(by: 100)
        #expect(made.selection == made.others[11].id)
        #expect(try conflict(#"{"a":1}"#, server: #"{"a":1}"#, mine: #"{"a":2}"#).showsOthers)
    }

    // MARK: Texts

    @Test func eachOptionSaysWhatItDoes() throws {
        let removed = try conflict(#"{"a":1}"#, server: #"{"a":5}"#, mine: "{}")
        #expect(titles(removed.decisions[0], in: removed) == ["Keep the server’s value", "Remove the field"])
        let gone = try conflict(#"{"a":1}"#, server: "{}", mine: #"{"a":2}"#)
        #expect(titles(gone.decisions[0], in: gone) == ["Leave the field removed", "Save your value"])
        let added = try conflict("{}", server: "{}", mine: #"{"a":2}"#)
        #expect(titles(added.others[0], in: added) == ["Do not add the field", "Save your value"])

        let renamed = try conflict(#"{"a":1}"#, server: #"{"a":5}"#, mine: #"{"b":1}"#)
        let row = renamed.decisions[0]
        #expect(row.oldName == "a" && row.name == "b")
        #expect(titles(row, in: renamed) == [
            "Keep the old name and the server’s value", "Save your new name and your value",
            "Save your new name with the server’s value",
        ])
        #expect(row.texts.value(of: .mine) == "1" && row.texts.value(of: .serverUnderNewName) == "5")
    }

    @Test func aValueThatIsReplacedWithMoreThanItShowsIsExplained() throws {
        let plain = try conflict(#"{"a":1}"#, server: #"{"a":5}"#, mine: #"{"a":2}"#)
        #expect(plain.decisions[0].note == nil)
        let list = try conflict(#"{"l":[1]}"#, server: #"{"l":[1,2]}"#, mine: #"{"l":[]}"#)
        let order = try conflict(#"{"a":1,"b":1}"#, server: #"{"a":5,"b":1}"#, mine: #"{"b":1,"a":1}"#)
        let losing = try conflict(#"{"a":1}"#, server: #"{"a":1,"b":7}"#, mine: #"{"b":1}"#)
        #expect(order.decisions.map(\.name) == ["The whole document"])
        let lost = try #require(losing.decisions.first { $0.name == "a" })
        let notes = [list.decisions[0].note, order.decisions[0].note, lost.note].compactMap { $0 }
        #expect(Set(notes).count == 3)
        // What is added later is not promised to go.
        #expect(list.decisions[0].note?.contains("shown here") == true)
    }

    @Test func valuesThatLookAlikeShowTheirTypes() throws {
        let made = try conflict(#"{"a":1}"#, server: #"{"a":5}"#, mine: #"{"a":"5"}"#)
        let texts = made.decisions[0].texts
        #expect(texts.server != texts.mine && texts.server?.hasPrefix("5 (") == true && texts.mine?.hasPrefix("5 (") == true)
        #expect(made.decisions[0].whole == nil)
    }

    @Test func aTypeStandsOnlyWhereItSaysMoreThanTheValue() throws {
        func texts(_ opened: BerryDocument, _ server: BerryDocument) throws -> DocumentConflict.Texts {
            try row(opened, server: server, mine: nil, .search).texts
        }
        #expect(try texts(.int(5), .int(6)) == DocumentConflict.Texts(opened: "5", server: "6", mine: nil))
        #expect(try texts(.int(5), .string("6")) == DocumentConflict.Texts(opened: "5", server: "6", mine: nil))
        #expect(try texts(.int(5), .string("5")).opened?.hasPrefix("5 (") == true)
        // One read from the server and one from a text.
        let vectors = try texts(.vector([1, 2]), .array([.int(1), .int(2)]))
        #expect(vectors.opened == vectors.server && vectors.opened?.contains("(") == false)

        // To choose between the two is to choose a type as well.
        let types = try row(.int(4), server: .int(6), mine: .string("5"), .search).texts
        #expect(types == DocumentConflict.Texts(opened: "4 (Number)", server: "6 (Number)", mine: "5 (String)"))

        let alike: [(BerryDocument, BerryDocument)] = [(.bool(true), .string("true")), (.array([.int(1)]), .string("[1]"))]
        for (server, mine) in alike {
            let shown = try row(.int(1), server: server, mine: mine).texts
            #expect(shown.server != shown.mine, "\(shown)")
        }
    }

    @Test func anAccentStoredInAnotherWayIsExplained() throws {
        let made = try row(.string("e"), server: .string("\u{e9}"), mine: .string("e\u{301}"))
        #expect(made.texts.server == made.texts.mine && made.note != nil)
        #expect(try row(.string("e"), server: .string("\u{e9}"), mine: .string("a")).note == nil)
    }

    @Test func aLongValueStartsWhereItDiffersAndCanBeSeenWhole() throws {
        let start = String(repeating: "x", count: 500)
        var made = try conflict("{\"a\":\"\(start)1\"}", server: "{\"a\":\"\(start)2\"}", mine: "{\"a\":\"\(start)3\"}")
        let row = made.decisions[0]
        #expect(row.texts.server?.hasSuffix("x2") == true && (row.texts.server?.count ?? 0) < 100)
        #expect(row.whole?.mine == start + "3")
        made.toggleWholeOfSelection()
        #expect(made.shownWhole == [row.id])
        made.toggleWhole(row.id)
        #expect(made.shownWhole.isEmpty)
    }

    /// The first eight bytes of each PNG file are the same.
    @Test func filesThatStartAlikeLookDifferent() throws {
        let start = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        func file(_ rest: UInt8...) -> BerryDocument { .binary(start + Data(rest)) }
        let short = try row(file(1), server: file(2), mine: file(3, 4))
        #expect(short.texts.server == "Bytes: 9 · 0x89504e470d0a1a0a02")
        #expect(short.texts.mine == "Bytes: 10 · 0x89504e470d0a1a0a0304")
        #expect(short.whole == nil)

        // Of the same bytes under another subtype only one is a plain file.
        let subtype = try row(file(1), server: .binary(Data([1])), mine: .binary(subtype: 5, Data([1])))
        #expect(subtype.texts.server == "0x01" && subtype.texts.mine == "Bytes: 1 · Subtype: 5 · 0x01")
    }

    /// Only where the versions differ is written, whatever the size.
    @Test func largeFilesStayShortAndStartWhereTheyDiffer() throws {
        func file(_ last: UInt8) -> BerryDocument { .binary(Data(count: 1_000_000) + Data([last])) }
        let made = try row(file(1), server: file(2), mine: file(3))
        for (text, end) in [(made.texts.opened, "0001"), (made.texts.server, "0002"), (made.texts.mine, "0003")] {
            #expect(text?.contains("…00") == true && text?.hasSuffix(end) == true)
            #expect((text?.count ?? 0) < 100)
        }
        let whole = try #require(made.whole?.server)
        #expect(whole.contains("0x00") && whole.hasSuffix("…"))
        #expect(whole.count <= ReviewedStatementText.longest + 1)

        // The second one is like the first for longer than the third is.
        let twins = try row(file(1), server: file(2), mine: .binary(Data([7]) + Data(count: 1_000_000))).texts
        #expect(twins.opened != twins.server)

        // The field held no file when it was opened.
        let filled = try row(.null, server: file(2), mine: file(3)).texts
        #expect(filled.opened?.hasPrefix("NULL") == true)
        #expect(filled.server?.hasSuffix("0002") == true && filled.mine?.hasSuffix("0003") == true)
        let single = try row(.null, server: file(2), mine: .string("a"))
        #expect(single.texts.server?.contains("0x00") == true && single.whole != nil)

        let change = DocumentChange(path: ["x"], old: file(1), new: file(2))
        let line = DocumentEditor.ReviewLine(change, kind: .document)
        #expect(line.old?.text.hasSuffix("0001") == true && line.new?.text.hasSuffix("0002") == true)
    }

    // MARK: All at once

    @Test func droppingEveryEditIsToldApartFromDroppingSome() throws {
        var made = try conflict(#"{"a":1,"b":1}"#, server: #"{"a":5,"b":1}"#, mine: #"{"a":2,"b":2}"#)
        #expect(!made.takesOnlyServer && !made.dropsEdits)
        made.choose(.server, for: made.decisions[0].id)
        #expect(made.dropsEdits && !made.takesOnlyServer)
        made.chooseAll(.server)
        #expect(made.takesOnlyServer)
        made.chooseAll(.mine)
        #expect(!made.dropsEdits && made.openCount == 0)
    }

    @Test func choicesAreTakenOverAfterAnotherRead() throws {
        let opened = #"{"a":1,"b":1}"#, mine = #"{"a":2,"b":2}"#
        var first = try conflict(opened, server: #"{"a":5,"b":5}"#, mine: mine)
        first.chooseAll(.mine)
        let next = try conflict(opened, server: #"{"a":5,"b":6}"#, mine: mine, after: first)
        // The open one stands first.
        #expect(next.decisions.map(\.name) == ["b", "a"])
        #expect(choices(next) == [nil, .mine])
        #expect(DocumentConflict.status(of: next.field(of: next.decisions[0])) == .openAgain)
    }
}
