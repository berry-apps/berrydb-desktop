import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import GRDB
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryStore
@testable import BerryUI

@Suite("Origin of a schema change")
struct SchemaChangeOriginTests {
    private static let start = Date(timeIntervalSince1970: 1_797_000_000)

    private func history(
        _ driver: DriverID, database: String? = "shop", complete: Bool = true, names: [String: Int]? = ["orders": 1],
        status: String = "success", _ statements: [(sql: String, database: String?, state: QueryHistoryEntry.TransactionState?)]
    ) -> SchemaChangeOrigins {
        SchemaChangeOrigins(
            after: Self.start, until: Self.start.addingTimeInterval(600), isComplete: complete,
            statements: statements.enumerated().map { index, statement in
                SchemaChangeOrigins.Statement(QueryHistoryEntry(
                    profileID: nil, sql: statement.sql, startedAt: Self.start.addingTimeInterval(Double(index + 1)), durationMS: 1,
                    status: status, databaseName: statement.database, transactionState: statement.state
                ), driver: driver)
            },
            place: .init(driver: driver, database: driver == .mysql ? nil : database, namesakes: names)
        )
    }

    /// The origin of one row of `public.orders`, in short.
    private func origin(
        _ row: SchemaChangeRow, schema: String? = "public", in origins: SchemaChangeOrigins
    ) -> String {
        let group = SchemaChangeGroup(id: SchemaObjectKey(database: schema, name: "orders", kind: "table"), change: .changed, rows: [row])
        return text(origins.parts(of: group).first?.origin)
    }

    private func text(_ origin: SchemaChangeOrigin?) -> String {
        switch origin {
        case .made(let statement): "made \(Int(statement.at.timeIntervalSince(Self.start)))"
        case .possibly(let statements): "possibly " + statements.map { "\(Int($0.at.timeIntervalSince(Self.start)))" }.joined(separator: ",")
        case .notFound: "not found"
        case .unknown(.unread): "unread"
        case .unknown(let gap): "unknown, \(gap)"
        case nil: "none"
        }
    }

    private let noteAdded = SchemaChangeRow(kind: .added, subject: .column("note"))

    @Test func theStatementThatNamesTheTableAndTheColumnMadeIt() {
        let add = "ALTER TABLE public.orders ADD COLUMN note text"
        #expect(origin(noteAdded, in: history(.postgres, [("SELECT 1", "shop", .saved), (add, "shop", .saved)])) == "made 2")
        // Written without the schema, the one table of the name is meant.
        let short = "ALTER TABLE orders ADD note text"
        #expect(origin(noteAdded, in: history(.postgres, [(short, "shop", .saved)])) == "made 1")
        #expect(origin(noteAdded, in: history(.postgres, names: ["orders": 2], [(short, "shop", .saved)])) == "possibly 1")
        #expect(origin(noteAdded, in: history(.postgres, names: nil, [(short, "shop", .saved)])) == "possibly 1")
    }

    /// Nothing is linked by its time alone, or by the name of the table alone.
    @Test func anUnrelatedStatementIsNotNamed() {
        let others = [
            "ALTER TABLE public.orders ADD COLUMN other text", "CREATE INDEX i ON public.orders (id)", "ALTER TABLE public.orders DROP COLUMN note",
            "ALTER TABLE public.bills ADD COLUMN other text", "ALTER TABLE archive.orders ADD CONSTRAINT note CHECK (id > 0)",
            "INSERT INTO public.orders VALUES (1)", "CREATE OR REPLACE VIEW public.v AS SELECT note FROM public.orders",
        ]
        #expect(origin(noteAdded, in: history(.postgres, others.map { ($0, "shop", .saved) })) == "not found")
        let elsewhere = "ALTER TABLE public.orders ADD COLUMN note text"
        #expect(origin(noteAdded, in: history(.postgres, [(elsewhere, "shop_test", .saved)])) == "not found")
    }

    /// PostgreSQL carries a change of a column or a check on to the tables
    /// that inherit from the one that is named.
    @Test func theSameChangeOfAnotherTableCanHaveBeenInherited() {
        func found(_ row: SchemaChangeRow, _ sql: String, _ driver: DriverID = .postgres, _ schema: String = "public") -> String {
            origin(row, schema: schema, in: history(driver, [(sql, "shop", .saved)]))
        }
        #expect(found(noteAdded, "ALTER TABLE public.bills ADD COLUMN note text") == "unknown, inherited")
        #expect(found(noteAdded, "ALTER TABLE archive.orders ADD COLUMN note text") == "unknown, inherited")
        let check = SchemaChangeRow(kind: .added, subject: .constraint(.check, "positive"))
        #expect(found(check, "ALTER TABLE public.bills ADD CONSTRAINT positive CHECK (id > 0)") == "unknown, inherited")
        let unique = SchemaChangeRow(kind: .added, subject: .constraint(.unique, "u"))
        #expect(found(unique, "ALTER TABLE public.bills ADD CONSTRAINT u UNIQUE (id)") == "not found")
        #expect(found(noteAdded, "ALTER TABLE dbo.bills ADD note text", .sqlserver, "dbo") == "not found")
        #expect(found(noteAdded, "ALTER TABLE bills ADD note text", .mysql, "shop") == "not found")
    }

    @Test func whatIsNotCertainIsOnlyPossible() {
        let add = "ALTER TABLE public.orders ADD COLUMN note text"
        #expect(origin(noteAdded, in: history(.postgres, [(add, nil, .saved)])) == "possibly 1")
        #expect(origin(noteAdded, in: history(.postgres, [(add, "shop", .saved), (add, "shop", .saved)])) == "possibly 1,2")
        let maybe = "ALTER TABLE public.orders ADD COLUMN IF NOT EXISTS note text"
        #expect(origin(noteAdded, in: history(.postgres, [(maybe, "shop", .saved)])) == "possibly 1")
        // It was added here and dropped here, so it is there by another hand.
        let drop = "ALTER TABLE public.orders DROP COLUMN note"
        #expect(origin(noteAdded, in: history(.postgres, [(add, "shop", .saved), (drop, "shop", .saved)])) == "possibly 1")
    }

    @Test func aStatementThatWasNotSavedIsNeverNamed() {
        let add = "ALTER TABLE public.orders ADD COLUMN note text"
        for state in [QueryHistoryEntry.TransactionState.open, nil] {
            #expect(origin(noteAdded, in: history(.postgres, [(add, "shop", state)])) == "unknown, unsettled")
        }
        #expect(origin(noteAdded, in: history(.postgres, complete: false, [])) == "unknown, incomplete")
        #expect(origin(noteAdded, in: history(.postgres, complete: false, [(add, "shop", .saved)])) == "made 1")
    }

    /// The server can have finished what was stopped here, also when the
    /// transaction around it was saved.
    @Test func aStoppedStatementLeavesTheOriginOpen() {
        let states: [QueryHistoryEntry.TransactionState?] = [.saved, .open, nil]
        for state in states {
            let stopped = history(.postgres, status: "unconfirmed", [("ALTER TABLE public.orders ADD COLUMN note text", "shop", state)])
            #expect(origin(noteAdded, in: stopped) == "unknown, unsettled")
            #expect(origin(SchemaChangeRow(kind: .added, subject: .column("other")), in: stopped) == "not found")
        }
    }

    /// A batch that failed can have done what stands before the error, which
    /// a single statement cannot.
    @Test func aFailedTextIsNeverNamed() {
        let add = "ALTER TABLE dbo.orders ADD note text"
        func found(_ sql: String, _ state: QueryHistoryEntry.TransactionState?) -> String {
            origin(noteAdded, schema: "dbo", in: history(.sqlserver, status: "failed", [(sql, "shop", state)]))
        }
        #expect(found(add, nil) == "not found")
        #expect(found(add + " SELECT 1 / 0", nil) == "unknown, unsettled")
        #expect(found("ALTER TABLE dbo.orders ADD other text SELECT 1 / 0", nil) == "not found")
        #expect(found("EXEC tidy_up", nil) == "unread")
        // Its connection was lost.
        #expect(found(add, .open) == "unknown, unsettled")
    }

    @Test func namesAreComparedAsTheEngineDoes() {
        func added(_ driver: DriverID, _ sql: String, ranIn database: String?, schema: String?) -> String {
            origin(noteAdded, schema: schema, in: history(driver, [(sql, database, .saved)]))
        }
        // The database is part of the name on MySQL.
        #expect(added(.mysql, "ALTER TABLE orders ADD note text", ranIn: "shop", schema: "shop") == "made 1")
        #expect(added(.mysql, "ALTER TABLE orders ADD note text", ranIn: "other", schema: "shop") == "not found")
        #expect(added(.mysql, "ALTER TABLE shop.orders ADD note text", ranIn: "other", schema: "shop") == "made 1")
        #expect(added(.mysql, "ALTER TABLE Orders ADD NOTE text", ranIn: "shop", schema: "shop") == "possibly 1")
        #expect(added(.sqlserver, "ALTER TABLE dbo.orders ADD note text", ranIn: "shop", schema: "dbo") == "made 1")
        #expect(added(.sqlserver, "ALTER TABLE other.dbo.orders ADD note text", ranIn: "shop", schema: "dbo") == "not found")
        #expect(added(.sqlserver, "ALTER TABLE shop.dbo.orders ADD note text", ranIn: "other", schema: "dbo") == "made 1")
        #expect(added(.sqlite, "ALTER TABLE ORDERS ADD Note text", ranIn: nil, schema: nil) == "made 1")
        #expect(added(.sqlite, "ALTER TABLE attached.orders ADD note text", ranIn: nil, schema: nil) == "not found")
        #expect(added(.postgres, "ALTER TABLE \"Orders\" ADD note text", ranIn: "shop", schema: "public") == "unknown, inherited")
    }

    /// The server finds a temporary table before the recorded one.
    @Test func aTemporaryTableOfTheSameNameLeavesADoubt() {
        func found(_ driver: DriverID, _ schema: String?, _ first: String, _ add: String) -> String {
            origin(noteAdded, schema: schema, in: history(driver, [(first, "shop", .saved), (add, "shop", .saved)]))
        }
        let (own, other) = ("CREATE TEMPORARY TABLE orders (id int)", "CREATE TEMPORARY TABLE bills (id int)")
        #expect(found(.postgres, "public", own, "ALTER TABLE orders ADD note text") == "possibly 2")
        #expect(found(.postgres, "public", other, "ALTER TABLE orders ADD note text") == "made 2")
        #expect(found(.postgres, "public", own, "ALTER TABLE public.orders ADD note text") == "made 2")
        #expect(found(.mysql, "shop", own, "ALTER TABLE shop.orders ADD note text") == "possibly 2")
        #expect(found(.sqlite, nil, own, "ALTER TABLE orders ADD note text") == "possibly 2")
        #expect(found(.postgres, "public", "ALTER TABLE orders ADD note text", own) == "made 1")
    }

    /// Another database of the server can have a schema of the same name.
    @Test func aDroppedSchemaCountsInItsOwnDatabase() {
        func found(ranIn database: String?, recorded: String? = "shop") -> String {
            let table = SchemaObjectKey(database: "sales", name: "orders", kind: "table")
            let origins = history(.postgres, database: recorded, [("DROP SCHEMA sales", database, .saved)])
            return text(origins.parts(of: SchemaChangeGroup(id: table, change: .removed)).first?.origin)
        }
        #expect(found(ranIn: "shop") == "possibly 1")
        #expect(found(ranIn: "shop_test") == "not found")
        #expect(found(ranIn: nil) == "possibly 1" && found(ranIn: "shop", recorded: nil) == "possibly 1")
        let add = "ALTER TABLE public.orders ADD COLUMN note text"
        #expect(origin(noteAdded, in: history(.postgres, database: nil, [(add, "shop", .saved)])) == "possibly 1")
    }

    /// The new table of the name can be by another hand, but the old one is
    /// gone by this one.
    @Test func whatFreedTheNameOfATableCanBeBehindItsRows() {
        for sql in ["ALTER TABLE public.orders RENAME TO orders_old", "DROP TABLE public.orders"] {
            #expect(origin(noteAdded, in: history(.postgres, [(sql, "shop", .saved)])) == "possibly 1", "\(sql)")
            let other = sql.replacingOccurrences(of: "public", with: "archive")
            #expect(origin(noteAdded, in: history(.postgres, [(other, "shop", .saved)])) == "not found", "\(other)")
        }
    }

    /// The form in which the table designer renames on SQL Server.
    @Test func aRenameByAProcedureIsLinked() {
        let sql = "EXEC sp_rename N'[dbo].[orders].[remark]', N'note', N'COLUMN'"
        let origins = history(.sqlserver, [(sql, "shop", .saved)])
        #expect(origin(noteAdded, schema: "dbo", in: origins) == "made 1")
        #expect(origin(SchemaChangeRow(kind: .removed, subject: .column("remark")), schema: "dbo", in: origins) == "made 1")
        #expect(origin(SchemaChangeRow(kind: .added, subject: .column("other")), schema: "dbo", in: origins) == "not found")
    }

    @Test func anAlteredColumnIsLinkedByWhatItSets() {
        func changed(_ names: [SchemaChangeRow.Attribute.Name]) -> SchemaChangeRow {
            SchemaChangeRow(kind: .changed, subject: .column("note"), attributes: names.map {
                .init(name: $0, before: .none, after: $0 == .type ? .text("character varying") : .flag(true))
            })
        }
        let sql = "ALTER TABLE public.orders ALTER note TYPE varchar"
        #expect(origin(changed([.type]), in: history(.postgres, [(sql, "shop", .saved)])) == "made 1")
        #expect(origin(changed([.nullable]), in: history(.postgres, [(sql, "shop", .saved)])) == "not found")
        #expect(origin(changed([.type, .nullable]), in: history(.postgres, [(sql, "shop", .saved)])) == "possibly 1")
    }

    /// An ALTER COLUMN is no proof of a change of the same column that it does
    /// not make, and one that is not understood proves nothing either way.
    @Test func aColumnChangeIsOnlyNamedForWhatTheTextSets() {
        typealias Value = SchemaChangeRow.Attribute.Value
        func changed(_ name: SchemaChangeRow.Attribute.Name, _ before: Value, _ after: Value) -> SchemaChangeRow {
            SchemaChangeRow(kind: .changed, subject: .column("note"), attributes: [.init(name: name, before: before, after: after)])
        }
        func found(_ row: SchemaChangeRow, _ clause: String, _ driver: DriverID = .postgres) -> String {
            origin(row, in: history(driver, [("ALTER TABLE public.orders ALTER COLUMN note " + clause, "shop", .saved)]))
        }
        let type = changed(.type, .text("text"), .text("character varying(20)"))
        for clause in ["SET STATISTICS 500", "SET STORAGE EXTERNAL", "SET (n_distinct = 5)", "RESET (n_distinct)", "SET NOT NULL"] {
            #expect(found(type, clause) == "not found", "\(clause)")
        }
        #expect(found(type, "ADD MASKED WITH (FUNCTION = 'default()')", .sqlserver) == "not found")
        #expect(found(type, "SET SOMETHING NEW") == "unread")
        #expect(found(type, "TYPE varchar(20)") == "made 1")
        #expect(found(type, "TYPE varchar(10)") == "possibly 1")
        let required = changed(.nullable, .flag(true), .flag(false))
        #expect(found(required, "SET NOT NULL") == "made 1" && found(required, "DROP NOT NULL") == "not found")
        let zero = changed(.defaultValue, .none, .text("0"))
        #expect(found(zero, "SET DEFAULT 0") == "made 1" && found(zero, "SET DEFAULT 1") == "possibly 1")
    }

    /// What a statement changes in other tables, or does without being asked.
    @Test func whatAStatementBringsAlongIsLinkedToo() {
        func found(_ row: SchemaChangeRow, _ sql: String, _ driver: DriverID = .postgres, _ schema: String = "public") -> String {
            origin(row, schema: schema, in: history(driver, [(sql, "shop", .saved)]))
        }
        func key(_ kind: SchemaChangeKind, _ text: String) -> SchemaChangeRow { SchemaChangeRow(kind: kind, subject: .foreignKey(text)) }
        let rename = "ALTER TABLE public.customers RENAME TO clients"
        #expect(found(key(.added, "(buyer) → public.clients (id)"), rename) == "possibly 1")
        #expect(found(key(.removed, "(buyer) → public.customers (id)"), rename) == "possibly 1")
        #expect(found(key(.added, "(buyer) → public.people (id)"), rename) == "not found")
        let column = "ALTER TABLE public.orders RENAME COLUMN buyer TO buyer_id"
        #expect(found(key(.added, "(buyer_id) → public.people (id)"), column) == "possibly 1")
        let check = SchemaChangeRow(kind: .changed, subject: .constraint(.check, "known"), attributes: [
            .init(name: .rule("definition"), before: .text("(buyer > 0)"), after: .text("(buyer_id > 0)")),
        ])
        #expect(found(check, column) == "possibly 1")
        #expect(found(check, "ALTER TABLE public.orders RENAME COLUMN total TO amount") == "not found")
        let query = SchemaChangeRow(kind: .changed, subject: .viewQuery, attributes: [
            .init(name: .rule("definition"), before: .text("SELECT id FROM public.customers"), after: .text("SELECT id FROM public.clients")),
        ])
        #expect(found(query, rename) == "possibly 1")

        let unique = SchemaChangeRow(kind: .added, subject: .constraint(.unique, "u"))
        #expect(found(unique, "CREATE UNIQUE INDEX u ON orders (a)", .mysql, "shop") == "made 1")
        #expect(found(unique, "CREATE INDEX u ON orders (a)", .mysql, "shop") == "not found")
        let index = SchemaChangeRow(kind: .added, subject: .index("k"))
        #expect(found(index, "ALTER TABLE orders ADD CONSTRAINT k FOREIGN KEY (a) REFERENCES t (id)", .mysql, "shop") == "possibly 1")
        let zero = SchemaChangeRow(kind: .changed, subject: .column("c"), attributes: [
            .init(name: .defaultValue, before: .none, after: .text("((0))")),
        ])
        #expect(found(zero, "ALTER TABLE dbo.orders ADD CONSTRAINT df DEFAULT 0 FOR c", .sqlserver, "dbo") == "made 1")
        let without = SchemaChangeRow(kind: .changed, subject: .column("c"), attributes: [
            .init(name: .defaultValue, before: .text("((0))"), after: .none),
        ])
        #expect(found(without, "ALTER TABLE dbo.orders DROP CONSTRAINT df", .sqlserver, "dbo") == "possibly 1")
    }

    /// Where the columns of a view follow the tables it reads, a change of any
    /// table can be behind them.
    @Test func theColumnsOfAViewCanFollowAnotherTable() {
        func found(_ sql: String, _ driver: DriverID, _ schema: String?) -> String {
            let row = SchemaChangeRow(kind: .changed, subject: .column("note"), attributes: [
                .init(name: .type, before: .text("int"), after: .text("bigint")),
            ])
            let view = SchemaObjectKey(database: schema, name: "open_orders", kind: "view")
            let group = SchemaChangeGroup(id: view, change: .changed, rows: [row])
            return text(history(driver, [(sql, "shop", .saved)]).parts(of: group).first?.origin)
        }
        #expect(found("ALTER TABLE orders MODIFY note bigint", .mysql, "shop") == "unread")
        #expect(found("ALTER TABLE orders ADD INDEX i (note)", .mysql, "shop") == "not found")
        #expect(found("ALTER TABLE public.orders ALTER note TYPE bigint", .postgres, "public") == "not found")
        #expect(found("CREATE OR REPLACE VIEW open_orders AS SELECT 1", .mysql, "shop") == "possibly 1")
    }

    /// "Not found" is only said when every statement was understood.
    @Test func aStatementThatIsNotUnderstoodLeavesTheOriginOpen() {
        func found(_ sql: String, _ driver: DriverID = .postgres, _ schema: String = "public") -> String {
            origin(noteAdded, schema: schema, in: history(driver, [(sql, "shop", .saved)]))
        }
        for sql in ["DO $$ BEGIN ALTER TABLE orders ADD note text; END $$", "CALL migrate()", "CREATE EXTENSION postgis"] {
            #expect(found(sql) == "unread", "\(sql)")
        }
        #expect(found("EXEC sp_executesql N'ALTER TABLE dbo.orders ADD note int'", .sqlserver, "dbo") == "unread")
        #expect(found("ALTER TABLE orders SOMETHING NEW", .mysql, "shop") == "unread")
        // Of another table, too: it can have changed keys that point at it.
        #expect(found("ALTER TABLE bills SOMETHING NEW", .mysql, "shop") == "unread")
        for sql in ["VACUUM orders", "GRANT SELECT ON orders TO ada", "ALTER TABLE public.orders OWNER TO ada", "TRUNCATE orders"] {
            #expect(found(sql) == "not found", "\(sql)")
        }
    }

    @Test func changedRulesAreLinkedByTheirNameOrTheirColumns() {
        func row(_ kind: SchemaChangeKind, _ subject: SchemaChangeRow.Subject, _ attributes: [String] = []) -> SchemaChangeRow {
            SchemaChangeRow(
                kind: kind, subject: subject, attributes: attributes.map { .init(name: .rule($0), before: .none, after: .none) }
            )
        }
        func found(_ row: SchemaChangeRow, _ sql: String) -> String { origin(row, in: history(.postgres, [(sql, "shop", .saved)])) }
        let check = "ALTER TABLE public.orders ADD CONSTRAINT positive CHECK (total > 0)"
        #expect(found(row(.added, .constraint(.check, "positive")), check) == "made 1")
        #expect(found(row(.added, .constraint(.check, "other")), check) == "not found")
        #expect(found(row(.added, .constraint(.check, "positive")), "ALTER TABLE public.orders ADD CHECK (total > 0)") == "possibly 1")
        #expect(found(row(.removed, .constraint(.check, "positive")), "ALTER TABLE public.orders DROP CONSTRAINT positive") == "made 1")
        #expect(found(row(.changed, .constraint(.check, "positive"), ["definition"]), "ALTER TABLE public.orders VALIDATE CONSTRAINT positive") == "not found")

        let key = SchemaChangeRow.Subject.foreignKey("(shop_id, buyer_id) → public.buyers (shop_id, id)")
        let again = "ALTER TABLE public.orders DROP CONSTRAINT k, ADD CONSTRAINT k FOREIGN KEY (shop_id, buyer_id) REFERENCES public.buyers ON DELETE CASCADE"
        // The columns are not written, so it can be another key by now.
        #expect(found(row(.changed, key, ["on_delete"]), again) == "possibly 1")
        #expect(found(row(.added, key), "ALTER TABLE public.orders ADD FOREIGN KEY (buyer_id) REFERENCES public.people") == "not found")

        let collation = SchemaChangeRow(
            kind: .changed, subject: .column("note"), attributes: [.init(name: .rule("collation"), before: .none, after: .text("C"))]
        )
        #expect(origin(collation, in: history(.postgres, [("ALTER TABLE public.orders ALTER note TYPE text COLLATE \"C\"", "shop", .saved)])) == "possibly 1")
        #expect(origin(collation, in: history(.postgres, [("ALTER TABLE public.orders ALTER note SET NOT NULL", "shop", .saved)])) == "not found")
    }

    @Test func aValueThatWasSetBackIsThereAgainByAnotherHand() {
        let required = SchemaChangeRow(
            kind: .changed, subject: .column("note"), attributes: [.init(name: .nullable, before: .flag(true), after: .flag(false))]
        )
        func found(_ clauses: [String]) -> String {
            origin(required, in: history(.postgres, clauses.map { ("ALTER TABLE public.orders ALTER COLUMN note " + $0, "shop", .saved) }))
        }
        #expect(found(["SET NOT NULL"]) == "made 1")
        #expect(found(["SET NOT NULL", "DROP NOT NULL"]) == "possibly 1")
        #expect(found(["DROP NOT NULL", "SET NOT NULL"]) == "made 2")
    }

    /// A name that fits is not enough: somebody else can have changed the
    /// same object again before it was read.
    @Test func madeHereNeedsATextThatWritesWhatTheRowShows() {
        typealias Name = SchemaChangeRow.Attribute.Name
        typealias Value = SchemaChangeRow.Attribute.Value
        func row(_ kind: SchemaChangeKind, _ subject: SchemaChangeRow.Subject, _ facts: [(Name, Value)]) -> SchemaChangeRow {
            SchemaChangeRow(kind: kind, subject: subject, attributes: facts.map { .init(name: $0.0, before: .none, after: $0.1) })
        }
        func found(_ row: SchemaChangeRow, _ sql: String, _ driver: DriverID = .postgres, _ schema: String = "public") -> String {
            origin(row, schema: schema, in: history(driver, [(sql, "shop", .saved)]))
        }

        let view = "CREATE OR REPLACE VIEW public.orders AS\n  SELECT id, \"Total\" FROM public.lines;"
        let definition = Name.rule("definition")
        #expect(found(row(.changed, .viewQuery, [(definition, .text("SELECT id, \"Total\"\n   FROM public.lines"))]), view) == "made 1")
        #expect(found(row(.changed, .viewQuery, [(definition, .text("SELECT id FROM public.lines"))]), view) == "possibly 1")
        let alter = "ALTER VIEW dbo.orders AS SELECT id FROM dbo.lines"
        let module = Value.text("CREATE VIEW dbo.orders AS SELECT id FROM dbo.lines")
        #expect(found(row(.changed, .viewQuery, [(definition, module)]), alter, .sqlserver, "dbo") == "made 1")

        let index = "CREATE INDEX i ON public.orders USING btree (a, b DESC) WHERE closed IS NULL"
        let columns = (Name.columns, Value.text("a, b DESC"))
        let filter = Name.rule("filter")
        #expect(found(row(.added, .index("i"), [columns, (filter, .text("(closed IS NULL)"))]), index) == "made 1")
        #expect(found(row(.added, .index("i"), [(.columns, .text("a"))]), index) == "possibly 1")
        #expect(found(row(.added, .index("i"), [columns, (.unique, .flag(true))]), index) == "possibly 1")
        #expect(found(row(.added, .index("i"), [columns, (filter, .text("(closed IS NOT NULL)"))]), index) == "possibly 1")
        #expect(found(row(.added, .index("i"), [columns]), "CREATE UNIQUE INDEX i ON public.orders (a, b DESC)") == "possibly 1")
        func built(by method: String) -> SchemaChangeRow {
            row(.added, .index("i"), [(.columns, .text("a")), (.rule("method"), .text(method))])
        }
        let (plain, hash) = ("CREATE INDEX i ON public.orders (a)", "CREATE INDEX i ON public.orders USING hash (a)")
        #expect(found(built(by: "btree"), plain) == "made 1" && found(built(by: "hash"), hash) == "made 1")
        #expect(found(built(by: "btree"), hash) == "possibly 1" && found(built(by: "hash"), plain) == "possibly 1")
        let clustered = "CREATE CLUSTERED INDEX i ON dbo.orders (a)"
        #expect(found(built(by: "CLUSTERED"), clustered, .sqlserver, "dbo") == "made 1")
        #expect(found(built(by: "NONCLUSTERED"), clustered, .sqlserver, "dbo") == "possibly 1")
        let onHash = row(.added, .index("i"), [(.columns, .text("hash")), (.rule("method"), .text("btree"))])
        #expect(found(onHash, "CREATE INDEX i ON public.orders (hash)") == "made 1")
        let bare = "CREATE INDEX i ON dbo.orders (a)", columnstore = "CREATE NONCLUSTERED COLUMNSTORE INDEX i ON dbo.orders (a)"
        #expect(found(built(by: "NONCLUSTERED"), bare, .sqlserver, "dbo") == "made 1")
        #expect(found(built(by: "CLUSTERED"), bare, .sqlserver, "dbo") == "possibly 1")
        #expect(found(built(by: "NONCLUSTERED COLUMNSTORE"), columnstore, .sqlserver, "dbo") == "made 1")
        #expect(found(built(by: "NONCLUSTERED"), columnstore, .sqlserver, "dbo") == "possibly 1")

        let check = "ALTER TABLE public.orders ADD CONSTRAINT positive CHECK (total > 0)"
        let positive = SchemaChangeRow.Subject.constraint(.check, "positive")
        #expect(found(row(.added, positive, [(.columns, .text("total")), (definition, .text("CHECK ((total > 0))"))]), check) == "made 1")
        #expect(found(row(.changed, positive, [(definition, .text("CHECK ((total > 10))"))]), check) == "possibly 1")
        let unique = "ALTER TABLE public.orders ADD CONSTRAINT u UNIQUE (a, b)"
        #expect(found(row(.added, .constraint(.unique, "u"), [(.columns, .text("a, b"))]), unique) == "made 1")
        #expect(found(row(.added, .constraint(.unique, "u"), [(.columns, .text("a"))]), unique) == "possibly 1")

        let key = SchemaChangeRow.Subject.foreignKey("(buyer) → public.people (id)")
        let add = "ALTER TABLE public.orders ADD FOREIGN KEY (buyer) REFERENCES "
        let (onDelete, onUpdate) = (Name.rule("on_delete"), Name.rule("on_update"))
        let shown = row(.added, key, [(onDelete, .text("CASCADE")), (onUpdate, .text("NO ACTION"))])
        #expect(found(shown, add + "public.people (id) ON DELETE CASCADE") == "made 1")
        #expect(found(shown, add + "people (id) ON DELETE CASCADE") == "made 1")
        #expect(found(shown, add + "public.people (id)") == "possibly 1")
        #expect(found(shown, add + "public.clients (id) ON DELETE CASCADE") == "possibly 1")

        let validated = [(Name.rule("validated"), Value.flag(true))]
        #expect(found(row(.changed, positive, validated), "ALTER TABLE public.orders VALIDATE CONSTRAINT positive") == "made 1")
        let enforced = [(Name.rule("enforced"), Value.flag(true))]
        #expect(found(row(.changed, positive, enforced), "ALTER TABLE orders ALTER CHECK positive ENFORCED", .mysql, "shop") == "made 1")
        #expect(found(row(.changed, positive, enforced), "ALTER TABLE orders ALTER CHECK positive NOT ENFORCED", .mysql, "shop") == "possibly 1")
        // A new name leaves the columns as they were.
        #expect(found(row(.added, .index("j"), [(.columns, .text("a"))]), "ALTER TABLE orders RENAME INDEX i TO j", .mysql, "shop") == "made 1")
    }

    /// Its options are recorded, too. A statement that gives an index a mark
    /// takes it from another one.
    @Test func whatSetsAnOptionOfAnIndexIsLinkedToIt() {
        let row = SchemaChangeRow(kind: .changed, subject: .index("i"), attributes: [.init(name: .rule("properties"), before: .none, after: .text("x"))])
        func found(_ sql: String, _ driver: DriverID, _ schema: String) -> String {
            origin(row, schema: schema, in: history(driver, [(sql, "shop", .saved)]))
        }
        for sql in [
            "ALTER INDEX public.i SET (fillfactor = 50)", "COMMENT ON INDEX i IS 'x'", "CLUSTER public.orders USING i", "CLUSTER orders USING j",
            "ALTER TABLE orders REPLICA IDENTITY USING INDEX j", "ALTER TABLE orders REPLICA IDENTITY DEFAULT",
        ] {
            #expect(found(sql, .postgres, "public") == "possibly 1", "\(sql)")
        }
        for sql in ["ALTER INDEX j SET (fillfactor = 50)", "COMMENT ON INDEX j IS 'x'", "CLUSTER people USING i", "CLUSTER orders"] {
            #expect(found(sql, .postgres, "public") == "not found", "\(sql)")
        }
        #expect(found("ALTER INDEX i ON dbo.orders REBUILD WITH (FILLFACTOR = 80)", .sqlserver, "dbo") == "possibly 1")
        #expect(found("ALTER INDEX j ON dbo.orders REBUILD WITH (FILLFACTOR = 80)", .sqlserver, "dbo") == "not found")
    }

    /// PostgreSQL checks a foreign key with triggers on both of its tables.
    @Test func switchedTriggersAreLinkedToTheKeysTheyCheck() {
        func row(_ subject: SchemaChangeRow.Subject, isEnforced: Bool) -> SchemaChangeRow {
            SchemaChangeRow(kind: .changed, subject: subject, attributes: [
                .init(name: .rule("enforced"), before: .flag(!isEnforced), after: .flag(isEnforced)),
            ])
        }
        func found(_ row: SchemaChangeRow, _ table: String, _ clause: String) -> String {
            origin(row, in: history(.postgres, [("ALTER TABLE \(table) \(clause)", "shop", .saved)]))
        }
        let key = SchemaChangeRow.Subject.foreignKey("(buyer) → public.customers (id)")
        for table in ["public.orders", "public.customers", "customers"] {
            #expect(found(row(key, isEnforced: false), table, "DISABLE TRIGGER ALL") == "possibly 1", "\(table)")
            #expect(found(row(key, isEnforced: true), table, "ENABLE TRIGGER ALL") == "possibly 1", "\(table)")
            #expect(found(row(key, isEnforced: false), table, "ENABLE TRIGGER ALL") == "not found", "\(table)")
        }
        #expect(found(row(key, isEnforced: false), "public.customers", "DISABLE TRIGGER \"RI_ConstraintTrigger_a_16401\"") == "possibly 1")
        #expect(found(row(key, isEnforced: false), "public.orders", "DISABLE TRIGGER USER") == "not found")
        for table in ["public.people", "archive.customers", "public.id"] {
            #expect(found(row(key, isEnforced: false), table, "DISABLE TRIGGER ALL") == "not found", "\(table)")
        }
        // No trigger checks this one.
        #expect(found(row(.constraint(.check, "positive"), isEnforced: false), "public.orders", "DISABLE TRIGGER ALL") == "not found")
    }

    @Test func oneStatementIsLinkedFromEachObject() {
        let origins = history(.mysql, [("RENAME TABLE a TO b, orders TO bills", "shop", .saved), ("DROP TABLE x, y", "shop", .saved)])
        func whole(_ name: String, _ change: SchemaChangeKind) -> [String] {
            origins.parts(of: SchemaChangeGroup(id: SchemaObjectKey(database: "shop", name: name, kind: "table"), change: change))
                .map { text($0.origin) }
        }
        #expect(whole("a", .removed) == ["made 1"] && whole("b", .added) == ["made 1"] && whole("bills", .added) == ["made 1"])
        #expect(whole("x", .removed) == ["made 2"] && whole("y", .removed) == ["made 2"])
        #expect(whole("x", .added) == ["not found"])
    }

    /// Rows of one table with different origins are told apart.
    @Test func partsOfATableCanHaveDifferentOrigins() {
        let origins = history(.postgres, [("ALTER TABLE public.orders ADD note text, DROP COLUMN old", "shop", .saved)])
        let rows = [
            noteAdded, SchemaChangeRow(kind: .removed, subject: .column("old")), SchemaChangeRow(kind: .added, subject: .index("i")),
        ]
        let key = SchemaObjectKey(database: "public", name: "orders", kind: "table")
        let parts = origins.parts(of: SchemaChangeGroup(id: key, change: .changed, rows: rows))
        #expect(parts.map { text($0.origin) } == ["made 1", "not found"])
        #expect(parts.map { $0.rows?.count } == [2, 1])
    }
}

@MainActor
@Suite("Schema changes and the query history", .serialized)
struct SchemaChangeHistoryTests {
    private func run(_ sql: String, on session: Session, _ store: BerryStore) async throws {
        // Every view model a suite creates replaces the sink.
        QueryService.historySink = StoreHistorySink(store: store)
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
    }

    /// The session goes on with a new connection, and its next COMMIT saves
    /// nothing of what went with the old one.
    @Test func aLostTransactionIsNotSavedByTheNextCommit() async throws {
        let store = try BerryStore(path: ":memory:")
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .postgres, name: "Shop", database: "shop"),
            connection: RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)]),
            capabilities: Capabilities(transactions: true), dialect: PostgresDialect(), driverDisplayName: "PostgreSQL",
            tunnel: nil, recordHistory: true
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("BEGIN", on: session, store)
        try await run("CREATE TABLE lost (id int)", on: session, store)
        func state() throws -> QueryHistoryEntry.TransactionState? {
            try #require(try store.history(for: .all, search: "CREATE TABLE lost").first).transactionState
        }
        #expect(try state() == .open)
        QueryService.historySink = StoreHistorySink(store: store)
        #expect(session.suspend().hadTransaction)
        StoreHistorySink(store: store).transactionEnded(sessionID: session.id, isSaved: true)
        #expect(try state() == nil)
    }

    /// The origin of each part of all recorded changes, by its name.
    private func origins(in vm: WorkspaceViewModel) async throws -> [String: SchemaChangeOrigin] {
        let marks = try await vm.timelineSnapshots()
        var found: [String: SchemaChangeOrigin] = [:]
        for (place, mark) in marks.enumerated() where mark.id != SchemaHistoryModel.firstRecord(in: marks) {
            guard let id = mark.id,
                  case let .known(origins)? = await vm.schemaChangeOrigins(of: mark, after: marks.dropFirst(place + 1).first) else { continue }
            var groups = SchemaChangeGroups()
            groups.append(try await vm.timelineEntries(of: id, from: nil).entries)
            for group in groups.groups {
                for part in origins.parts(of: group) {
                    for row in part.rows ?? group.rows {
                        if let name = SchemaChangeText.name(of: row) { found["\(group.id.name).\(name)"] = part.origin }
                    }
                    if group.rows.isEmpty { found[group.id.name] = part.origin }
                }
            }
        }
        return found
    }

    /// A workspace whose database has two tables that were read once.
    private func workspace() async throws -> (vm: WorkspaceViewModel, session: Session, store: BerryStore) {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory
        let path = folder.appendingPathComponent("berry-origins-\(UUID().uuidString).sqlite").path
        FileManager.default.createFile(atPath: path, contents: nil)
        let vm = try WorkspaceViewModel(storePath: folder.appendingPathComponent("berry-origins-store-\(UUID().uuidString).sqlite").path)
        let profile = ConnectionProfile(driverID: "sqlite", name: "origins", filePath: path)
        await vm.connect(profile: profile)
        let session = try #require(vm.session, "connect failed: \(vm.errorMessage ?? "no error message")")
        let store = try #require(vm.store)
        for sql in ["CREATE TABLE first (id INTEGER PRIMARY KEY)", "CREATE TABLE second (id INTEGER PRIMARY KEY)"] {
            try await run(sql, on: session, store)
        }
        await vm.harvestGraphNow()
        return (vm, session, store)
    }

    /// Nil when another suite took the sink meanwhile, so that a statement
    /// is missing from the store.
    private func workspaceWithChanges() async throws -> (vm: WorkspaceViewModel, session: Session, store: BerryStore)? {
        let (vm, session, store) = try await workspace()
        try await run("ALTER TABLE first ADD COLUMN typed TEXT", on: session, store)
        let design = TableDesign(detail: try await session.introspector.tableDetail(TableRef(database: nil, name: "second")))
        var edited = design
        edited.columns.append(ColumnDesign(name: "designed", type: "TEXT"))
        QueryService.historySink = StoreHistorySink(store: store)
        try await TableAlteration(original: design, edited: edited, driver: .sqlite).apply(on: session)
        try await run("BEGIN", on: session, store)
        try await run("ALTER TABLE first ADD COLUMN undone TEXT", on: session, store)
        try await run("ROLLBACK", on: session, store)
        await #expect(throws: (any Error).self) {
            try await run("ALTER TABLE first ADD COLUMN elsewhere TEXT PRIMARY KEY", on: session, store)
        }
        // By another client, as far as the history knows.
        for sql in ["ALTER TABLE first ADD COLUMN elsewhere TEXT", "ALTER TABLE first ADD COLUMN undone TEXT"] {
            for try await _ in session.connection.execute(sql) {}
        }
        await vm.harvestGraphNow()

        let entries = try store.history(for: .profile(try #require(vm.activeProfileID)))
        let states = entries.filter { $0.sql.contains("ADD COLUMN") && $0.status == "success" }.map(\.transactionState)
        guard states == [.undone, .saved, .saved] else {
            vm.disconnect()
            return nil
        }
        return (vm, session, store)
    }

    @Test func aChangeIsLinkedToTheStatementOfTheEditorAndOfTheDesigner() async throws {
        for _ in 0..<10 {
            guard let (vm, _, store) = try await workspaceWithChanges() else { continue }
            defer { vm.disconnect() }
            let found = try await origins(in: vm)
            guard case .made(let typed)? = found["first.typed"], case .made(let designed)? = found["second.designed"] else {
                Issue.record("\(found)")
                return
            }
            #expect(typed.sql == "ALTER TABLE first ADD COLUMN typed TEXT")
            #expect(designed.sql.contains("designed"))
            #expect(found["first.elsewhere"] == .notFound)
            #expect(found["first.undone"] == .notFound)

            // And back from the statement.
            let entries = try store.history(for: .profile(try #require(vm.activeProfileID)))
            let entry = try #require(entries.first { $0.id == typed.id })
            #expect(await vm.openSchemaChange(madeBy: entry))
            #expect(vm.timelineStart != nil)
            let undone = try #require(entries.first { $0.transactionState == .undone && $0.sql.contains("undone") })
            #expect(await vm.openSchemaChange(madeBy: undone) == false)
            vm.openHistory(at: typed.id)
            #expect(vm.historyFocus == typed.id && vm.historyEntries.contains { $0.id == typed.id })

            // A backup and the work of a screen change nothing. A script of a
            // file can, also one that failed, and none of its statements is
            // here.
            vm.runningWork.start(.runningBackup(of: "shop")) { _ in }
            vm.startWork("Report") {}
            await vm.runningWork.stopAndWait(atMost: .seconds(240))
            #expect(try await origins(in: vm)["first.elsewhere"] == .notFound)
            vm.runningWork.start(.runningImport(of: "shop.sql", isUndone: false)) { _ in }
            await vm.runningWork.stopAndWait(atMost: .seconds(240))
            let afterScript = try await origins(in: vm)
            #expect(afterScript["first.elsewhere"] == .unknown(.incomplete))
            #expect(afterScript["first.typed"] == found["first.typed"])

            // Cleared, the changes stay and nothing of a statement does.
            let changes = try await vm.timelineSnapshots().count
            vm.clearHistory()
            #expect(try await vm.timelineSnapshots().count == changes)
            #expect(Set(try await origins(in: vm).values.map { $0 == .unknown(.incomplete) }) == [true])
            return
        }
        Issue.record("the history sink kept being replaced")
    }

    /// The schema is read while the transaction is open, and does not show
    /// the change yet. One that is rolled back is not named for the same
    /// change by another client.
    @Test(arguments: [true, false])
    func aChangeOfATransactionIsLinkedOnceItIsSaved(isSaved: Bool) async throws {
        for _ in 0..<10 {
            let (vm, session, store) = try await workspace()
            defer { vm.disconnect() }
            let sql = "ALTER TABLE first ADD COLUMN late TEXT"
            let marks = try await vm.timelineSnapshots().count
            try await run("BEGIN", on: session, store)
            try await run(sql, on: session, store)
            await vm.harvestGraphNow()
            #expect(try await vm.timelineSnapshots().count == marks)
            try await run(isSaved ? "COMMIT" : "ROLLBACK", on: session, store)
            if !isSaved {
                for try await _ in session.connection.execute(sql) {}
            }
            await vm.harvestGraphNow()

            let entries = try store.history(for: .profile(try #require(vm.activeProfileID)))
            let state: QueryHistoryEntry.TransactionState = isSaved ? .saved : .undone
            guard let entry = entries.first(where: { $0.sql == sql }), entry.transactionState == state else { continue }
            let origin = try await origins(in: vm)["first.late"]
            if isSaved {
                guard case .made(let statement)? = origin else {
                    Issue.record("\(String(describing: origin))")
                    return
                }
                #expect(statement.id == entry.id)
            } else {
                #expect(origin == .notFound)
            }
            #expect(await vm.openSchemaChange(madeBy: entry) == isSaved)

            // The period on the screen is the one that was searched.
            var mark = try #require(try await vm.timelineSnapshots().first)
            mark.finishedAt = mark.at.addingTimeInterval(60)
            guard case let .known(late)? = await vm.schemaChangeOrigins(of: mark, after: nil) else {
                Issue.record("no origins")
                return
            }
            #expect(late.until == mark.finishedAt)
            return
        }
        Issue.record("the history sink kept being replaced")
    }

    @Test func aConnectionThatLogsNothingSaysSo() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory
        let path = folder.appendingPathComponent("berry-origins-\(UUID().uuidString).sqlite").path
        FileManager.default.createFile(atPath: path, contents: nil)
        let vm = try WorkspaceViewModel(storePath: folder.appendingPathComponent("berry-origins-store-\(UUID().uuidString).sqlite").path)
        var profile = ConnectionProfile(driverID: "sqlite", name: "silent", filePath: path)
        profile.historyEnabled = false
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        for try await _ in session.connection.execute("CREATE TABLE t (id INTEGER PRIMARY KEY)") {}
        await vm.harvestGraphNow()
        let mark = try #require(try await vm.timelineSnapshots().first)
        #expect(await vm.schemaChangeOrigins(of: mark, after: nil) == .notLogged)
        #expect(!vm.linksSchemaChanges)
        #expect(session.recordHistory == false)
        // What was read meanwhile is not taken for a change nobody made here
        // once logging is on.
        let state = try #require(vm.store).schemaGraphState(profileID: profile.id)
        #expect(state?.historyFrom != nil)
        vm.disconnect()
    }
}

@Suite("Store of statement origins")
struct StatementOriginStoreTests {
    private let store: BerryStore
    private let profileID = UUID()
    private let start = Date(timeIntervalSince1970: 1_797_000_000)

    init() throws { store = try BerryStore(path: ":memory:") }

    private func record(
        _ sql: String, at offset: TimeInterval, ms: Int = 1, status: String = "success",
        session: UUID? = nil, _ state: QueryHistoryEntry.TransactionState? = .saved
    ) throws {
        try store.record(QueryHistoryEntry(
            profileID: profileID, sql: sql, startedAt: start.addingTimeInterval(offset), durationMS: ms, status: status,
            sessionID: session, transactionState: state
        ))
    }

    @Test func onlyStatementsOfThePeriodThatWereNotUndoneAreGiven() throws {
        try record("early", at: -10)
        try record("long", at: -10, ms: 20_000)
        try record("inside", at: 5)
        try record("failed", at: 6, status: "failed", nil)
        try record("undone", at: 7, .undone)
        try record("stopped", at: 8, status: "unconfirmed", nil)
        try record("stopped earlier", at: -3600, status: "unconfirmed", nil)
        try record("stopped long ago", at: -200_000, status: "unconfirmed", nil)
        try record("not sent", at: 9, status: "not_sent", nil)
        try record("lost earlier", at: -3000, status: "failed", .open)
        try record("failed earlier", at: -3000, status: "failed", nil)
        try record("late", at: 100)
        let found = try store.statements(profileID: profileID, from: start, through: start.addingTimeInterval(50))
        #expect(found.entries.map(\.sql) == ["stopped earlier", "lost earlier", "long", "inside", "failed", "stopped"])
        #expect(found.isComplete)
        #expect(try !store.statements(profileID: profileID, from: nil, through: start).isComplete)
    }

    /// Others see what a transaction did once it is saved, which can be after
    /// a reading that began when its statements had ended.
    @Test func aStatementCountsUntilItsTransactionEnds() throws {
        func ran(_ sql: String, at offset: TimeInterval) throws -> UUID {
            let session = UUID()
            try record(sql, at: offset, session: session, .open)
            return session
        }
        try store.endTransaction(sessionID: ran("saved before", at: -60), isSaved: true, at: start.addingTimeInterval(-1))
        try store.endTransaction(sessionID: ran("saved", at: -50), isSaved: true, at: start.addingTimeInterval(1))
        try store.endTransaction(sessionID: ran("undone", at: -40), isSaved: false, at: start.addingTimeInterval(1))
        // The rest of its transaction can be saved later.
        try store.leaveTransactionUnsettled(sessionID: ran("undone in part", at: -30), at: start.addingTimeInterval(-1))
        _ = try ran("open", at: -20)
        _ = try ran("open for days", at: -200_000)
        let found = try store.statements(profileID: profileID, from: start, through: start.addingTimeInterval(50)).entries
        #expect(found.map(\.sql) == ["saved", "undone in part", "open"])
        #expect(found.map(\.transactionState) == [.saved, nil, .open])
    }

    /// The rounds of `GO n` are recorded once the last one has run, after
    /// the COMMIT between them.
    @Test func aStatementThatIsRecordedAfterItsCommitCountsUntilThen() throws {
        StoreHistorySink(store: store).record(ExecutedStatement(
            profileID: profileID, sql: "EXEC p\nGO 3", startedAt: start.addingTimeInterval(-50), duration: .seconds(1),
            status: .success, rowCount: nil, errorMessage: nil, sessionID: UUID(), transaction: .saved,
            settledAt: start.addingTimeInterval(1)
        ))
        let found = try store.statements(profileID: profileID, from: start, through: start.addingTimeInterval(50)).entries
        #expect(found.map(\.sql) == ["EXEC p\nGO 3"])
    }

    /// The reading of rules can have failed while the rest was read, so a
    /// change of them can be older than the last check.
    @Test func aChangeOfRulesReachesBackToTheLastReadingOfRules() throws {
        let day = { (offset: Double) in start.addingTimeInterval(offset) }
        let object = SchemaListedObject(database: "shop", name: "orders", kind: "table", fingerprint: "f")
        _ = try store.applySchemaListing(profileID: profileID, objects: [object], relations: [], now: start)
        func read(_ rules: String, at now: Date) throws {
            _ = try store.applySchemaRules(
                profileID: profileID, rules: [SchemaRulesRecord(database: "shop", name: "orders", kind: "table", rules: rules)], scope: nil,
                history: .init(now: now, readAt: now.addingTimeInterval(5)) { $0 == $1 ? .none : .rules }
            )
        }
        try read("a", at: start)
        try store.updateSchemaGraphState(profileID: profileID) { ($0.lastCheckedAt, $0.rulesCheckedAt) = (day(100), day(50)) }
        try store.updateSchemaGraphState(profileID: profileID) { $0.lastCheckedAt = day(200) }
        try read("b", at: day(200))
        let mark = try #require(try store.schemaChangeMarks(profileID: profileID).first)
        #expect(mark.previousCheckAt == day(50) && mark.finishedAt == day(205) && mark.rulesChanged == 1)
    }

    @Test func theEndOfATransactionReachesItsStatementsOnly() throws {
        let (one, other) = (UUID(), UUID())
        try record("a", at: 1, session: one, .open)
        try record("b", at: 2, session: other, .open)
        try record("c", at: 3, session: one, .saved)
        try store.endTransaction(sessionID: one, isSaved: false)
        let entries = try store.history(for: .profile(profileID)).reversed()
        #expect(entries.map(\.transactionState) == [.undone, .open, .saved])
        try store.endTransaction(sessionID: other, isSaved: true)
        #expect(try store.history(for: .profile(profileID)).reversed().map(\.transactionState) == [.undone, .saved, .saved])
    }

    /// What ran before the savepoint is still in the transaction after a
    /// ROLLBACK TO, and is saved with it.
    @Test func aRollbackToASavepointLeavesTheStatementsBeforeItOpen() throws {
        let session = UUID()
        let sink = StoreHistorySink(store: store)
        let tracker = SessionStateTracker.shared
        defer { tracker.forget(sessionID: session) }
        func run(_ sql: String, endsSaved isSaved: Bool? = nil) {
            tracker.recordSucceeded(sql, sessionID: session, driver: .postgres)
            if let isSaved { sink.transactionEnded(sessionID: session, isSaved: isSaved) }
        }
        run("BEGIN")
        try record("before", at: 1, session: session, .open)
        run("ROLLBACK TO s", endsSaved: false)
        try record("after", at: 2, session: session, .open)
        run("COMMIT", endsSaved: true)
        run("BEGIN")
        try record("undone", at: 3, session: session, .open)
        run("ROLLBACK", endsSaved: false)
        let states = try store.history(for: .profile(profileID)).reversed().map(\.transactionState)
        #expect(states == [nil, .saved, .undone])
    }

    /// The transaction that ends is another one: that of a statement whose
    /// connection was lost is gone with it.
    @Test func aLostStatementKeepsItsUnknownEnd() throws {
        let session = UUID()
        try record("lost", at: 1, status: "failed", session: session, .open)
        try store.endTransaction(sessionID: session, isSaved: false)
        #expect(try store.history(for: .profile(profileID)).map(\.transactionState) == [.open])
    }

    /// The ROLLBACK that sets the session free again ends nothing that ran
    /// before the lost COMMIT.
    @Test func aCommitWithoutAnAnswerLeavesItsStatementsUnsettled() throws {
        let session = UUID()
        let sink = StoreHistorySink(store: store)
        try record("maybe saved", at: 1, session: session, .open)
        sink.transactionEndedUnknown(sessionID: session)
        sink.transactionEnded(sessionID: session, isSaved: false)
        let found = try store.statements(profileID: profileID, from: start, through: start.addingTimeInterval(50)).entries
        #expect(found.map(\.sql) == ["maybe saved"])
        #expect(found.allSatisfy { $0.transactionState == nil && $0.settledAt != nil })
    }

    /// The session stays the same after a lost request over HTTP, so another
    /// transaction can end in it.
    @Test func anUnconfirmedStatementIsStillGivenAfterALaterRollback() throws {
        let session = UUID()
        try record("unconfirmed", at: 1, status: "unconfirmed", session: session, nil)
        try record("undone", at: 2, session: session, .open)
        try store.endTransaction(sessionID: session, isSaved: false)
        let found = try store.statements(profileID: profileID, from: start, through: start.addingTimeInterval(50)).entries
        #expect(found.map(\.sql) == ["unconfirmed"])
        #expect(found.allSatisfy { $0.hasUnknownEnd })
    }

    @Test func clearingTheHistoryLeavesAGap() throws {
        try store.updateSchemaGraphState(profileID: profileID) { $0.lastCheckedAt = Date() }
        #expect(try store.schemaGraphState(profileID: profileID)?.historyFrom == nil)
        try store.clearHistory()
        #expect(try !store.statements(profileID: profileID, from: start, through: Date()).isComplete)
        #expect(try store.statements(profileID: profileID, from: Date().addingTimeInterval(1), through: Date()).isComplete)
    }

    /// A command-line client goes on when the app quits, and nothing tells the
    /// app later how long it ran.
    @Test func aScriptThatOutlivesTheAppLeavesTheGapOpen() throws {
        let nextHour = Date().addingTimeInterval(3_600)
        try store.updateSchemaGraphState(profileID: profileID) { $0.lastCheckedAt = Date() }
        try store.noteHistoryGap(profileID: profileID, goesOn: true)
        #expect(try !store.statements(profileID: profileID, from: nextHour, through: nextHour).isComplete)
        // It ended while the app was there.
        try store.noteHistoryGap(profileID: profileID)
        #expect(try store.statements(profileID: profileID, from: nextHour, through: nextHour).isComplete)
    }

    @Test func aPageCanBeReadAroundAnEntry() throws {
        for index in 0..<40 { try record("s\(index)", at: Double(index)) }
        let entry = try #require(try store.history(for: .profile(profileID)).first { $0.sql == "s20" })
        let page = try #require(try store.history(around: entry.id, newer: 3, limit: 6))
        #expect(page.map(\.sql) == ["s23", "s22", "s21", "s20", "s19", "s18"])
        #expect(try store.history(around: UUID()) == nil)
    }

    /// An entry of release 1.2.2 says neither where it ran nor whether it was
    /// saved, so no change before the update is called not found.
    @Test func changesOfAnEarlierVersionHaveNoKnownOrigin() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v38-file-bookmarks")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO schema_graph_state (profileID, objectCount, detailedCount, revision) VALUES (?, 1, 1, 1)", arguments: [profileID])
            try db.execute(sql: """
                INSERT INTO schema_change (profileID, at, added, changed, removed, relationsAdded, relationsRemoved) VALUES (?, ?, 1, 0, 0, 0, 0)
                """, arguments: [profileID, start])
        }
        try BerryStore.migrator.migrate(queue)
        let (state, change) = try queue.read { db in
            (try SchemaGraphStateRecord.fetchOne(db), try SchemaChangeRecord.fetchOne(db))
        }
        #expect(state?.historyFrom.map { $0 > start } == true)
        #expect(change?.at == start && change?.previousCheckAt == nil && change?.finishedAt == nil)
    }
}

@MainActor
@Suite("Schema change origin pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct SchemaChangeOriginPictures {
    @Test func everyOrigin() async throws {
        let start = Date(timeIntervalSince1970: 1_797_000_000)
        func entry(_ sql: String, _ offset: Double) -> QueryHistoryEntry {
            QueryHistoryEntry(
                profileID: nil, sql: sql, startedAt: start.addingTimeInterval(offset), durationMS: 4, status: "success",
                databaseName: "shop", transactionState: .saved
            )
        }
        let entries = [
            entry("ALTER TABLE public.orders ADD COLUMN note text, DROP COLUMN old_total", 60),
            entry("ALTER TABLE public.customers ADD COLUMN IF NOT EXISTS vat_id text", 90),
            entry("ALTER TABLE public.customers ADD COLUMN IF NOT EXISTS vat_id varchar(20) DEFAULT 'unknown'", 120),
        ]
        func reading(isComplete: Bool, and others: [QueryHistoryEntry] = []) -> SchemaChangeOrigins.Reading {
            .known(SchemaChangeOrigins(
                after: start, until: start.addingTimeInterval(600), isComplete: isComplete,
                statements: (entries + others).map { .init($0, driver: .postgres) }, place: .init(driver: .postgres, database: "shop", namesakes: nil)
            ))
        }
        func column(_ name: String) -> SchemaDefinition.Column {
            SchemaDefinition.Column(name: name, type: "text", nullable: true, defaultValue: nil, primaryKey: false)
        }
        func changed(_ table: String, from old: [String], to new: [String]) -> GraphReader.ChangeEntry {
            GraphReader.ChangeEntry(
                at: start, kind: .changed, database: "public", name: table, objectKind: "table",
                diff: SchemaDefinition.diff(
                    from: SchemaDefinition(columns: old.map(column), indexes: []), to: SchemaDefinition(columns: new.map(column), indexes: [])
                ), relation: nil
            )
        }
        let changes = [
            changed("orders", from: ["id", "old_total"], to: ["id", "note", "discount"]), changed("customers", from: ["id"], to: ["id", "vat_id"]),
        ]
        let marks = [
            SchemaChangeRecord(id: 2, profileID: UUID(), at: start.addingTimeInterval(600), added: 0, changed: 2, removed: 0, relationsAdded: 0, relationsRemoved: 0),
            SchemaChangeRecord(id: 1, profileID: UUID(), at: start, added: 9, changed: 0, removed: 0, relationsAdded: 0, relationsRemoved: 0),
        ]
        let states: [(String, SchemaChangeOrigins.Reading, CGFloat)] = [
            ("origins", reading(isComplete: true), 900), ("origins-narrow", reading(isComplete: true), 560),
            ("origins-unknown", reading(isComplete: false), 900), ("origins-not-logged", .notLogged, 900),
            ("origins-unread", reading(isComplete: true, and: [entry("CALL tidy_up()", 150)]), 900),
            ("origins-unread-narrow", reading(isComplete: true, and: [entry("CALL tidy_up()", 150)]), 560),
        ]
        for (name, reading, width) in states {
            try await ViewSnapshot.write(name, size: CGSize(width: width, height: 820), settle: .milliseconds(400), TimeMachineView(
                schema: .checked, marks: { _ in marks }, entries: { _, _, _ in (changes, nil) }, reveal: { _ in {} },
                origins: { _, _ in reading }, onClose: {}
            ))
        }
        for (name, width) in [("history-at-entry", 800.0), ("history-at-entry-narrow", 460.0)] {
            try await ViewSnapshot.write(name, size: CGSize(width: width, height: 360), HistoryView(
                entries: entries.reversed(), hasMore: false, onSearch: { _ in }, onLoadMore: {}, onInsert: { _ in }, onClear: {},
                focus: entries[1].id, onShowChange: { _ in true }, onClose: {}
            ))
        }
    }
}
