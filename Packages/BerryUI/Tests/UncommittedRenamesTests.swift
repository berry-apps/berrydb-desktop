import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

@MainActor
@Suite("Names that were given in a transaction")
struct UncommittedRenamesTests {
    /// A second one of the same session stands for a connection that was lost
    /// and is back.
    private func session(_ id: UUID) -> Session {
        Session(
            id: id, profileID: nil, protection: ConnectionProtection(isReadOnly: false),
            config: ConnectionConfig(driver: .postgres, name: "scripted"), connection: RecordedConnection(matching: .contains, replies: []),
            capabilities: Capabilities(transactions: true), dialect: PostgresDialect(), driverDisplayName: "Scripted", tunnel: nil,
            recordHistory: false
        )
    }

    private func table(_ name: String) -> TableRef { TableRef(database: "public", name: name, catalog: "shop") }

    /// Which of `runs` are kept, by the number of their changes, when the
    /// server has `tables` after the end.
    private func kept(_ runs: [[SchemaChange]], in tables: [String: Set<String>], isUndone: Bool) -> [Int] {
        let id = UUID(), before = UndoneWork(on: session(id))
        let now = isUndone ? UndoneWork(on: session(id)) : before
        let found = Dictionary(uniqueKeysWithValues: tables.map { (table($0.key), $0.value) })
        return UncommittedRenames.kept(
            of: runs.map { UncommittedRenames(changes: $0, database: "shop", undone: before) }, in: found, now: now
        ).map(\.count)
    }

    private func rename(_ old: String, _ new: String) -> SchemaChange {
        .renameTable(TableRef(database: "public", name: old), to: new)
    }

    private func column(_ old: String, _ new: String, of name: String) -> SchemaChange {
        .renameColumn(TableRef(database: "public", name: name), from: old, to: new)
    }

    @Test func aNewNameHasToBeThere() {
        let one = [[rename("orders", "purchases")]]
        #expect(kept(one, in: ["purchases": ["id"]], isUndone: false) == [1])
        #expect(kept(one, in: ["orders": ["id"]], isUndone: true) == [0])
        #expect(kept(one, in: [:], isUndone: false) == [0])
        let note = [[column("note", "remark", of: "orders")]]
        #expect(kept(note, in: ["orders": ["id", "remark"]], isUndone: false) == [1])
        #expect(kept(note, in: ["orders": ["id", "note"]], isUndone: true) == [0])
        #expect(kept(note, in: [:], isUndone: true) == [0])
    }

    /// Of several names in one transaction only the last one is there, and a
    /// ROLLBACK TO can have taken the last ones back.
    @Test func severalNamesAreFollowedBack() {
        let runs = [[rename("orders", "purchases")], [column("note", "remark", of: "purchases")], [rename("purchases", "bills")]]
        #expect(kept(runs, in: ["bills": ["id", "remark"]], isUndone: false) == [1, 1, 1])
        #expect(kept(runs, in: ["purchases": ["id", "remark"]], isUndone: true) == [1, 1, 0])
        #expect(kept(runs, in: ["purchases": ["id", "note"]], isUndone: true) == [1, 0, 0])
        #expect(kept(runs, in: ["orders": ["id", "note"]], isUndone: true) == [0, 0, 0])
    }

    /// The table that had the new name before is there again after a ROLLBACK,
    /// and so is the old name. A table that was made anew with the old name
    /// is no sign of one.
    @Test func aNameThatWasThereBeforeIsNoSign() {
        let runs = [[rename("orders_new", "orders")]], both: [String: Set<String>] = ["orders": ["id"], "orders_new": ["id"]]
        #expect(kept(runs, in: both, isUndone: true) == [0])
        #expect(kept(runs, in: both, isUndone: false) == [1])
    }

    /// The names are there with the exchange and without it, whatever columns
    /// the tables have.
    @Test(arguments: [["id"], ["id", "x"]] as [Set<String>])
    func tablesThatExchangedTheirNamesAreNotTakenForExchangedAfterARollback(columns: Set<String>) {
        let runs = [[rename("a", "c")], [rename("b", "a")], [rename("c", "b")]], both: [String: Set<String>] = ["a": ["id"], "b": columns]
        #expect(kept(runs, in: both, isUndone: true) == [0, 0, 0])
        #expect(kept(runs, in: both, isUndone: false) == [1, 1, 1])
    }

    /// As after a ROLLBACK TO that undid only the exchange.
    @Test func anotherRenameStaysWhenAnExchangeIsUndone() {
        let runs = [[rename("orders", "bills")], [rename("a", "c")], [rename("b", "a")], [rename("c", "b")]]
        #expect(kept(runs, in: ["bills": ["id"], "a": ["id"], "b": ["id", "x"]], isUndone: true) == [1, 0, 0, 0])
    }

    /// The change of the column is one of the table that has the old name
    /// now, and not of the one that was renamed.
    @Test func aTableThatWasMadeAnewWithTheOldNameKeepsItsOwnChanges() {
        let runs = [[rename("orders", "bills")], [column("note", "remark", of: "orders")]]
        #expect(kept(runs, in: ["bills": ["id"], "orders": ["remark"]], isUndone: false) == [1, 1])
    }
}
