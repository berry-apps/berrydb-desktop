import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Schema file")
struct SchemaFileTests {
    /// One of everything that a file holds, in the order given or the other
    /// way round.
    private func shop(reversed: Bool = false, at time: Double = 0) -> SchemaSnapshot {
        func inOrder<T>(_ all: [T]) -> [T] { reversed ? all.reversed() : all }
        var total = TableRules.Column(name: "total")
        total.expression = "price / 2"
        total.generation = .stored
        total.declared = "numeric"
        total.unknown = inOrder(["collation", "comment"])
        var rules = TableRules(
            columns: inOrder([.init(name: "note"), total]),
            constraints: inOrder([
                .init(name: "orders_pkey", kind: .primaryKey, columns: ["b", "a"]), .init(name: nil, kind: .check, definition: "a > 0"),
                .init(name: nil, kind: .check, definition: "b > 0"),
            ]),
            indexes: inOrder([
                .init(name: "one", method: "btree", isUnique: false, parts: [.init("b"), .init("a")]),
                .init(name: "two", method: "btree", isUnique: true, parts: [.init("a")]),
            ]),
            foreignKeys: inOrder([Compared.key("first", to: "customers"), Compared.key("second", to: "shops")]),
            unknown: inOrder(["columns", "options"])
        )
        rules.systemNames = ["orders_pkey", "two"]
        rules.collation = "C"
        var orders = Compared.table("orders", [
            Compared.column("b", "public.money", default: "nextval('public.s'::regclass)", key: true), Compared.column("a", nullable: true),
        ], rules: rules)
        orders.listed = SchemaDefinition(
            columns: [
                Compared.column("b", "money", default: "nextval('s'::regclass)", key: true), Compared.column("a", nullable: true),
            ], indexes: []
        )
        let refused = Compared.table("secret", [], unread: .refused("permission denied for user app@db.internal"))
        let objects = inOrder([orders, refused, Compared.view("open_orders", " SELECT 1;"), Compared.table("orders", in: "archive", [])])
        return SchemaSnapshot(
            engine: .postgres, version: "17.2", readAt: Date(timeIntervalSince1970: time), schemas: inOrder(["archive", "public"]),
            objects: objects, facts: CatalogFacts(database: "shop_of_ann", collation: "C", seesEverything: true)
        )
    }

    private func text(_ snapshot: SchemaSnapshot) throws -> String { String(decoding: try SchemaFile.data(of: snapshot), as: UTF8.self) }

    private func failure(_ text: String) -> SchemaFile.Failure? {
        do {
            _ = try SchemaFile.snapshot(from: Data(text.utf8))
            return nil
        } catch {
            return error as? SchemaFile.Failure
        }
    }

    @Test("Case 10: a schema that is saved and read again has no differences to itself")
    func savedAndReadAgainItIsTheSame() throws {
        let file = try SchemaFile.snapshot(from: SchemaFile.data(of: shop()))
        #expect(file.origin == .file && file.readAt == shop().readAt && file.version == "17.2" && file.limitedTo == nil)
        let orders = try #require(file.objects.first { $0.key.name == "orders" && $0.key.database == "public" })
        let original = shop().objects[0]
        #expect(orders.definition == original.definition && orders.listed == original.listed)
        #expect(orders.rules?.systemNames == original.rules?.systemNames)
        #expect(orders.rules?.columns.first { $0.name == "total" }?.declared == "numeric")
        for (source, target) in [(shop(), file), (file, shop()), (file, file)] {
            let result = try SchemaComparison(source: source, target: target)
            #expect(result.differences == 0 && result.uncovered.isEmpty, "\(result.entries.filter { $0.outcome == .different })")
        }
        // With nothing refused the two are called the same.
        let whole = Compared.snapshot(.postgres, [Compared.table("t", [Compared.column("id")])])
        #expect(try SchemaComparison(source: whole, target: SchemaFile.snapshot(from: SchemaFile.data(of: whole))).isClean)
    }

    @Test("Case 11: the same schema gives the same lines apart from the time, whatever the order of the server")
    func theSameSchemaGivesTheSameLines() throws {
        let first = try text(shop()).split(separator: "\n", omittingEmptySubsequences: false)
        let second = try text(shop(reversed: true, at: 86_400)).split(separator: "\n", omittingEmptySubsequences: false)
        #expect(first.count == second.count)
        let changed = zip(first, second).filter { $0 != $1 }
        #expect(changed.map(\.0) == [#"  "written_at" : "1970-01-01T00:00:00Z""#])
        #expect(first.last == "")
    }

    @Test("Cases 12 to 14: what cannot be read says which of the three it is")
    func whatCannotBeReadSaysWhy() throws {
        let whole = try text(shop())
        #expect(failure(whole) == nil)
        #expect(failure(String(whole.prefix(whole.count / 2))) == .damaged)
        #expect(failure(whole.replacing(#""nullable" : true"#, with: #""nullable" : "perhaps""#)) == .damaged)
        #expect(failure(whole.replacing(#""engine" : "postgres""#, with: #""engine" : "abacus""#)) == .unknownEngine("abacus"))
        #expect(failure(whole.replacing(#""schema" : "archive""#, with: #""schema" : "public""#)) == .damaged, "one table twice")
        // Whatever else a newer version has.
        let newer = whole.replacing(#""format_version" : 1"#, with: #""format_version" : 3"#).replacing(#""objects""#, with: #""tables""#)
        #expect(failure(newer) == .newerVersion(3))
        #expect(failure(#"{"format": "berrydb-schema"}"#) == .damaged)
        for other in ["", "[]", #"{"name": "package", "version": 1}"#, "CREATE TABLE orders (id int);"] {
            #expect(failure(other) == .notSchemaFile, "\(other)")
        }
    }

    @Test("Case 15: the words of the server and the name of the database are not in the file")
    func noNamesOfAccountsAreInTheFile() throws {
        let whole = try text(shop())
        for word in ["app@", "db.internal", "permission", "shop_of_ann"] { #expect(!whole.contains(word), "\(word)") }
        let secret = try #require(try SchemaFile.snapshot(from: Data(whole.utf8)).objects.first { $0.key.name == "secret" })
        #expect(secret.unread == .refused(""))
        // The texts of SQL Server can name it, so there it has to be known.
        let server = Compared.snapshot(.sqlserver, [Compared.table("t", in: "dbo", [])], database: "shop")
        #expect(try SchemaFile.snapshot(from: SchemaFile.data(of: server)).facts?.database == "shop")
    }

    @Test("Case 12: a schema that would be too large to open again is not saved")
    func aSchemaBeyondTheLimitIsNotSaved() {
        let view = Compared.view("v", String(repeating: "x", count: SchemaFile.largest))
        #expect(throws: SchemaFile.Failure.tooLarge) { try SchemaFile.data(of: Compared.snapshot(.postgres, [view])) }
    }

    /// Every text that a person wrote passes the same reader as for a comparison.
    @Test("Case 15: passwords in definitions and comments are replaced on both sides alike")
    func passwordsAreReplaced() throws {
        let address = "postgres://app:hunter2@db1/shop"
        var column = TableRules.Column(name: "url")
        column.comment = address
        var rules = TableRules(columns: [column], constraints: [.init(name: "c", kind: .check, definition: "url <> '\(address)'")])
        rules.options = ["path='\(address)'"]
        rules.viewText = "SELECT dblink('host=db1 user=app password=hunter2')"
        let masked = rules.withoutPasswords()
        let whole = try text(Compared.snapshot(.postgres, [Compared.table("t", [Compared.column("url")], rules: masked)]))
        #expect(!whole.contains("hunter2") && whole.contains("db1"))
        // Reading what was masked before changes nothing.
        #expect(masked.withoutPasswords() == masked)
    }

    /// The columns `smtp_password` and `api_token` have a value of their own,
    /// one of them also in the form of the schema history.
    private func mail() -> SchemaSnapshot {
        var table = Compared.table("mail", [
            Compared.column("host", "text", default: "'db1'::text"), Compared.column("smtp_password", "text", default: "'x7Kq'::text"),
            Compared.column("api_token", "text", default: "'q9Zr'::text"), Compared.column("old_password", "text", default: "''::text"),
            Compared.column("password_hash", "text"),
        ])
        table.listed = SchemaDefinition(columns: [Compared.column("smtp_password", "text", default: "'x7Kq'")], indexes: [])
        table.unrecorded = ["type_length"]
        return Compared.snapshot(.postgres, [table, Compared.table("orders", [Compared.column("id")])])
    }

    @Test func theDefaultsNamedAreThoseThatAreMasked() throws {
        let (masked, columns) = mail().keepingBackSecrets()
        #expect(columns == ["public.mail.api_token", "public.mail.smtp_password"])
        let table = try #require(masked.objects.first)
        let defaults = (table.definition?.columns ?? []).map(\.defaultValue)
        #expect(defaults == ["'db1'::text", TableRules.keptBack, TableRules.keptBack, "''::text", nil])
        #expect(table.unrecorded == ["type_length"] && masked.objects.last == mail().objects.last)
        let whole = try text(masked)
        #expect(!whole.contains("x7Kq") && !whole.contains("q9Zr"))
        #expect(whole.contains("\"note\" : \"\(SchemaFile.note)\"") && whole.contains(#""format_version" : 2"#))
        #expect(try SchemaFile.snapshot(from: Data(whole.utf8)).objects.first?.definition == table.definition)
        // Nothing is left to choose.
        #expect(masked.keepingBackSecrets().columns.isEmpty)
        // Kept, the file has the values, no note and the version of any other.
        let kept = try text(mail())
        #expect(kept.contains("x7Kq") && !kept.contains("\"note\"") && kept.contains(#""format_version" : 1"#))
    }

    @Test func aNameThatOnlySpeaksOfASecretIsNotAskedAbout() {
        let table = Compared.table("logins", [
            Compared.column("auth_provider", "text", default: "'local'::text"), Compared.column("token_type", "text", default: "'bearer'::text"),
            Compared.column("failed_password_attempts", "integer", default: "0"), Compared.column("pin_order", "integer", default: "0"),
            Compared.column("pin", "integer", default: "1234"),
        ])
        #expect(Compared.snapshot(.postgres, [table]).keepingBackSecrets().columns == ["public.logins.pin"])
    }

    /// MySQL gives a default without its quotes, and the schema history has
    /// them. A word behind the secret hides neither.
    @Test func aDefaultOfMySQLIsMaskedInBothForms() throws {
        var table = Compared.table("mail", [Compared.column("api_key_prod", "varchar(80)", default: "x7Kq")])
        table.listed = SchemaDefinition(columns: [Compared.column("api_key_prod", "varchar(80)", default: "'x7Kq'")], indexes: [])
        let (masked, columns) = Compared.snapshot(.mysql, [table]).keepingBackSecrets()
        #expect(columns == ["public.mail.api_key_prod"])
        #expect(try !text(masked).contains("x7Kq"))
    }

    @Test func aMaskedDefaultIsNotComparedAndNamed() throws {
        func table(_ value: String?) -> SchemaSnapshot {
            Compared.snapshot(.postgres, [Compared.table("mail", [Compared.column("smtp_password", "text", default: value)])])
        }
        let server = table("'x7Kq'::text")
        let file = try SchemaFile.snapshot(from: SchemaFile.data(of: server.keepingBackSecrets().schema))
        for (source, target) in [(server, file), (file, server), (table("'other'::text"), file)] {
            let result = try SchemaComparison(source: source, target: target)
            #expect(result.differences == 0 && !result.isClean && result.uncomparedDefaults == ["public.mail.smtp_password"])
        }
        #expect(try SchemaComparison(source: file, target: file).isClean)
        // That there is none on the server can be told.
        #expect(try SchemaComparison(source: table(nil), target: file).differences == 1)
    }

    /// The names of the keys are part of the format.
    @Test func theDocumentedNamesAreThoseInTheFile() throws {
        let whole = try text(shop())
        let names = [
            "collation", "engine", "engine_version", "format", "format_version", "objects", "schemas", "sees_everything", "whole_database",
            "written_at", "schema", "name", "kind", "columns", "indexes", "rules", "not_read", "generated_types", "system_names", "type",
            "nullable", "default", "primary_key", "listed_type", "listed_default",
        ]
        for name in names { #expect(whole.contains("\"\(name)\" :"), "\(name)") }
    }

    /// Those below `rules` are the ones that the store keeps rules under.
    @Test func theDocumentedNamesOfRulesAreThoseInTheFile() throws {
        var column = TableRules.Column(name: "total")
        (column.collation, column.comment, column.expression, column.generation) = ("C", "in cents", "a * 2", .stored)
        (column.identity, column.onUpdate, column.isInvisible, column.unknown) = ("ALWAYS", "now()", true, ["default"])
        var check = TableRules.Constraint(name: "c", kind: .check, columns: ["a"], definition: "a > 0")
        (check.isEnforced, check.isValidated) = (true, false)
        var index = TableRules.Index(name: "i", method: "btree", isUnique: true, parts: [.init("lower(b)", isExpression: true, options: "DESC")])
        (index.included, index.filter, index.properties, index.isValid) = (["a"], "a > 0", ["NULLS NOT DISTINCT"], false)
        var rules = TableRules(
            columns: [column], constraints: [check], indexes: [index], foreignKeys: [Compared.key(to: "customers", onDelete: .cascade)],
            viewText: "SELECT 1"
        )
        (rules.options, rules.collation, rules.unknown, rules.viewRelease) = (["STRICT"], "C", ["columns"], "16")
        (rules.tableKind, rules.isBeyondLooks) = (.memoryOptimized, true)
        let whole = try text(Compared.snapshot(.postgres, [Compared.table("t", [], rules: rules)]))
        let names = [
            "comment", "expression", "generation", "identity", "on_update", "invisible", "constraints", "definition", "enforced", "validated",
            "method", "unique", "parts", "text", "options", "included", "filter", "properties", "valid", "foreign_keys", "referenced_database",
            "referenced_table", "referenced_columns", "on_delete", "view_text", "view_release", "table_kind", "collation", "unknown",
            "beyond_looks",
        ]
        for name in names { #expect(whole.contains("\"\(name)\" :"), "\(name)") }
        #expect(try SchemaFile.snapshot(from: Data(whole.utf8)).objects.first?.rules == rules)
    }

    /// An empty comment says that there is none, and one that is left out that
    /// it was not read.
    @Test func schemaFileKeepsTheTableComment() throws {
        for comment in ["Orders of the shop", "", nil] {
            var rules = TableRules()
            rules.comment = comment
            let whole = try text(Compared.snapshot(.postgres, [Compared.table("t", [], rules: rules)]))
            #expect(whole.contains(#""format_version" : 1"#) && whole.contains(#""comment" :"#) == (comment != nil))
            #expect(try SchemaFile.snapshot(from: Data(whole.utf8)).objects.first?.rules == rules)
        }
    }

    @Test("Case 14: the version in a file is shown as one short line")
    func theVersionOfAFileIsShortened() throws {
        let whole = try text(shop()).replacing(#""17.2""#, with: "\"17.2\\u202E\\n\(String(repeating: "x", count: 500))\"")
        #expect(try SchemaFile.snapshot(from: Data(whole.utf8)).version == "17.2")
        let long = try text(shop()).replacing(#""17.2""#, with: "\"\(String(repeating: "9", count: 500))\"")
        #expect(try SchemaFile.snapshot(from: Data(long.utf8)).version.count == 80)
    }
}
