import Testing

@testable import BerryDriverKit

/// The columns of a row stand for whatever has named values.
@Suite("Choices between versions")
struct VersionChoicesTests {
    private typealias Choices = VersionChoices<String, String>

    /// Numbers are the same however they are written, which `==` of the texts
    /// does not say.
    private static func isSame(_ key: String, _ one: String, _ other: String) -> Bool {
        if let number = Double(one), let twin = Double(other) { return number == twin }
        return one == other
    }

    private func choices(_ versions: Choices.Versions...) -> Choices {
        Choices(versions, isSame: Self.isSame)
    }

    private func field(_ name: String, in choices: Choices) throws -> Choices.Field {
        try #require(choices.fields.first { $0.versions.key == name })
    }

    @Test func onlyAnEditThatTheServerLeftAloneIsChosenInAdvance() throws {
        let made = choices(
            .init(key: "name", opened: "a", server: "a", mine: "b"),
            .init(key: "status", opened: "new", server: "paid", mine: "new"),
            .init(key: "city", opened: "x", server: "y", mine: "y"),
            .init(key: "note", opened: "1", server: "2", mine: "3"),
            .init(key: "same", opened: "1", server: "1", mine: "1")
        )
        #expect(made.fields.map(\.versions.key) == ["name", "status", "city", "note"])
        #expect(made.fields.map(\.state) == [.onlyMine, .onlyServer, .same, .both])
        #expect(made.fields.map(\.choice) == [.mine, nil, nil, nil])
        #expect(made.fields.map(\.isOpen) == [false, false, false, true])
        #expect(made.openCount == 1)
    }

    @Test func aRemovedValueIsAValueToChoose() {
        let made = choices(
            .init(key: "removedHere", opened: "1", server: "2", mine: nil),
            .init(key: "removedThere", opened: "1", server: nil, mine: "2"),
            .init(key: "addedByBoth", opened: nil, server: "1", mine: "2"),
            .init(key: "removedByBoth", opened: "1", server: nil, mine: nil)
        )
        #expect(made.fields.map(\.state) == [.both, .both, .both, .same])
        #expect(made.openCount == 3)
    }

    @Test func theCallerSaysWhatIsTheSame() {
        let made = choices(
            .init(key: "a", opened: "5", server: "5.0", mine: "5"), .init(key: "b", opened: "1", server: "2.0", mine: "2")
        )
        #expect(made.fields.map(\.versions.key) == ["b"])
        #expect(made.fields.map(\.state) == [.same])
    }

    @Test func aFieldTakesOnlyTheOptionsItHas() throws {
        var made = choices(
            .init(key: "status", opened: "1", server: "2", mine: "1"), .init(key: "note", opened: "1", server: "2", mine: "3")
        )
        made.choose(.mine, for: "status")
        made.choose(.serverUnderNewName, for: "note")
        made.choose(.mine, for: "unknown")
        #expect(made.fields.allSatisfy { $0.choice == nil })
        made.choose(.server, for: "note")
        #expect(made.openCount == 0)
        #expect(try field("note", in: made).choice == .server)
    }

    @Test func oneChoiceForAllLeavesOutWhatOnlyTheServerChanged() {
        var made = choices(
            .init(key: "name", opened: "a", server: "a", mine: "b"),
            .init(key: "status", opened: "new", server: "paid", mine: "new"),
            .init(key: "note", opened: "1", server: "2", mine: "3")
        )
        made.chooseAll(.server)
        #expect(made.fields.map(\.choice) == [.server, nil, .server])
        made.chooseAll(.mine)
        #expect(made.fields.map(\.choice) == [.mine, nil, .mine])
        #expect(made.openCount == 0)
    }

    @Test func aRenamedFieldCanKeepTheValueOfTheServer() {
        let made = choices(
            .init(key: "b", oldKey: "a", opened: "1", server: "2", mine: "1"),
            .init(key: "d", oldKey: "c", opened: "1", server: "1", mine: "1"),
            .init(key: "f", oldKey: "e", opened: "1", server: nil, mine: "1")
        )
        #expect(made.fields.map(\.state) == [.both, .onlyMine, .both])
        #expect(made.fields.map(\.options) == [[.server, .mine, .serverUnderNewName], [.server, .mine], [.server, .mine]])
        #expect(made.fields.map(\.choice) == [nil, .mine, nil])
    }

    @Test func anEditThatLosesSomethingIsNotChosenInAdvance() {
        let made = choices(.init(key: "a", opened: "1", server: "1", mine: nil, mustBeChosen: true))
        #expect(made.fields.map(\.state) == [.onlyMine])
        #expect(made.openCount == 1)
    }

    // MARK: After the server was read again

    private func versions(name: String, note: String, noteHere: String = "mine") -> Choices {
        choices(
            .init(key: "name", opened: "a", server: name, mine: "b"),
            .init(key: "note", opened: "1", server: note, mine: noteHere)
        )
    }

    private func reading(_ next: Choices, after earlier: Choices, name: String, note: String) -> Choices {
        var next = next
        next.keepChoices(of: earlier, serverThen: { $0 == "name" ? name : note }, isSame: Self.isSame)
        return next
    }

    @Test func aChoiceHoldsWhileBothValuesStay() throws {
        var first = versions(name: "a", note: "2")
        first.choose(.server, for: "name")
        first.choose(.mine, for: "note")
        let next = reading(versions(name: "a", note: "2.0"), after: first, name: "a", note: "2")
        #expect(next.fields.map(\.choice) == [.server, .mine])
        #expect(next.fields.map(\.changedAgain) == [false, false])
    }

    @Test func aFieldTheServerChangedAgainIsOpen() throws {
        var first = versions(name: "a", note: "2")
        first.choose(.server, for: "note")
        let next = reading(versions(name: "a", note: "3"), after: first, name: "a", note: "2")
        #expect(next.fields.map(\.choice) == [.mine, nil])
        #expect(next.fields.map(\.changedAgain) == [false, true])

        // The edit chosen in advance meets a change now.
        let other = reading(versions(name: "c", note: "2"), after: first, name: "a", note: "2")
        #expect(other.fields.map(\.choice) == [nil, .server])
        #expect(other.fields.map(\.changedAgain) == [true, false])

        // The value from before the change is back. What was chosen between
        // was another pair.
        let back = reading(versions(name: "a", note: "1"), after: first, name: "a", note: "2")
        let note = try field("note", in: back)
        #expect(note.state == .onlyMine && note.isOpen && note.changedAgain)
    }

    /// The field itself is as it was, and what happened to another one makes
    /// the edit lose something now.
    @Test func anEditThatLosesSomethingByNowIsOpen() {
        func removed(mustBeChosen: Bool) -> Choices {
            choices(.init(key: "a", opened: "1", server: "1", mine: nil, mustBeChosen: mustBeChosen))
        }
        func next(after earlier: Choices) -> Choices {
            var next = removed(mustBeChosen: true)
            next.keepChoices(of: earlier, serverThen: { _ in "1" }, isSame: Self.isSame)
            return next
        }
        #expect(next(after: removed(mustBeChosen: false)).openCount == 1)
        var chosen = removed(mustBeChosen: true)
        chosen.choose(.mine, for: "a")
        #expect(next(after: chosen).fields.map(\.choice) == [.mine])
    }

    @Test func anotherValueTypedHereIsChosenAnew() throws {
        var first = versions(name: "a", note: "2")
        first.choose(.server, for: "note")
        let next = reading(versions(name: "a", note: "2", noteHere: "third"), after: first, name: "a", note: "2")
        let note = try field("note", in: next)
        #expect(note.isOpen && !note.changedAgain)
    }
}
