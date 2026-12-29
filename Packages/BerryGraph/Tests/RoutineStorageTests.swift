import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Routines as they are stored")
struct RoutineStorageTests {
    @Test func theSameFactsAreTheSameText() throws {
        func facts(_ events: [TableTrigger.Event]) -> RoutineFacts {
            RoutineFacts(
                language: "SQL", signature: "(p int)", runsAs: .account("app@%"), settings: ["sql_mode=ANSI", "a=b"], timing: "AFTER",
                events: events, isDisabled: false
            )
        }
        let first = try RoutineStorage.json(RoutineStorage.masked(facts([.insert, .delete]), driver: .mysql))
        for _ in 0..<20 {
            #expect(try RoutineStorage.json(RoutineStorage.masked(facts([.delete, .insert]), driver: .mysql)) == first)
        }
        let read = try #require(RoutineStorage.facts(first))
        #expect(read.language == "SQL" && read.settings == ["sql_mode=ANSI", "a=b"] && read.isDisabled == false)
    }

    @Test func noAccountIsStored() throws {
        for runsAs in [RoutineFacts.RunsAs.account("payroll_admin"), .owner("payroll_admin")] {
            let facts = RoutineFacts(runsAs: runsAs, settings: [], events: [])
            let json = try RoutineStorage.json(RoutineStorage.masked(facts, driver: .postgres))
            #expect(!json.contains("payroll_admin"))
        }
        let caller = RoutineFacts(runsAs: .caller, settings: [], events: [])
        #expect(RoutineStorage.masked(caller, driver: .postgres).runsAs == .caller)
        let named = RoutineFacts(runsAs: .account("x"), settings: [], events: [])
        #expect(RoutineStorage.masked(named, driver: .mysql).runsAs == .account(""))
    }

    @Test func aSecretInTheSettingsIsNotStored() throws {
        let facts = RoutineFacts(signature: "p_password text DEFAULT 'sig-7Kq9'", settings: ["app.api_key=set-4Tz8"], events: [])
        let json = try RoutineStorage.json(RoutineStorage.masked(facts, driver: .postgres))
        #expect(!json.contains("7Kq9") && !json.contains("4Tz8"))
        #expect(json.contains("app.api_key"))
    }

    /// Nothing tells where the quote ends, so nothing tells what is a secret.
    @Test func aTextThatCannotBeMaskedIsNotKept() {
        let text = RoutineStorage.masked(RoutineText(text: "SELECT 'open", form: .statement), driver: .postgres)
        #expect(text.text == nil)
        #expect(text.gap == .notMasked, "the server has given all of it")
    }

    @Test func theGapThatTheStoreWritesIsRead() {
        #expect(RoutineStorage.gap(BerryStore.textNotKept) == .notKept)
        #expect(RoutineStorage.gap(nil) == nil)
        #expect(RoutineStorage.gap(#"{"ofALaterVersion":{}}"#) == .unknown)
        #expect(RoutineStorage.gaps(#"[{"ofALaterVersion":{}},{"locked":{}}]"#) == [.unknown, .locked])
        #expect(RoutineStorage.gaps("no list") == [.unknown])
    }

    @Test func aKeyIsReadBackAsItsRoutine() {
        let trigger = RoutineID(kind: .trigger, name: "stamp", database: "app", table: TableRef(database: "app", name: "orders"))
        let file = RoutineID(kind: .trigger, name: "stamp", table: TableRef(name: "orders"))
        let function = RoutineID(kind: .function, name: "total(p int)", database: "app")
        for id in [trigger, file, function] { #expect(RoutineStorage.id(RoutineStorage.key(id)) == id) }
        #expect(RoutineStorage.id(SchemaRoutineKey(name: "x", kind: "package")) == nil)
    }

    @Test func onlyWhatIsKnownByNameIsARow() {
        let key = SchemaRoutineKey(database: "app", name: "p", kind: "procedure")
        let targets: [RoutineUse.Target] = [
            .object(TableRef(database: "app", name: "a")), .oneOf([TableRef(database: "x", name: "b"), TableRef(database: "y", name: "b")]),
            .routine(RoutineID(kind: .function, name: "f", database: "app")), .notFound("c"), .elsewhere("d.e"), .temporary("#t"),
        ]
        let uses = RoutineUses(uses: targets.map { RoutineUse(target: $0, action: .reads, basis: .text) }, gaps: [])
        let rows = RoutineStorage.rows(of: uses, by: key)
        #expect(rows.map(\.targetName) == ["a", "b", "b", "f"])
        #expect(rows.map(\.targetKind) == ["object", "object", "object", "function"])
    }

    @Test func aTextOfAnotherPlaceIsNotTheText() {
        func record(readAt: Date?, removedAt: Date? = nil, gap: String? = nil) -> SchemaRoutineRecord {
            SchemaRoutineRecord(
                key: SchemaRoutineKey(name: "p", kind: "procedure"), facts: "{}", text: "SELECT 1", gap: gap, usesVersion: 0,
                firstSeen: Date(timeIntervalSince1970: 1), removedAt: removedAt, textReadAt: readAt
            )
        }
        let day = Date(timeIntervalSince1970: 2)
        #expect(RoutineStorage.text(record(readAt: nil)) == RoutineText(form: .statement, gap: .notReadYet))
        #expect(RoutineStorage.text(record(readAt: day)) == RoutineText(text: "SELECT 1", form: .statement))
        #expect(RoutineStorage.text(record(readAt: nil, removedAt: day)).text == "SELECT 1")
        #expect(RoutineStorage.text(record(readAt: day, gap: #"{"locked":{}}"#)).gap == .locked)
    }
}
