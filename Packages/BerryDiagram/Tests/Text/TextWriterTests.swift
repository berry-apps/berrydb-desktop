import BerryDriverKit
import Foundation
import Testing

@testable import BerryDiagram

private func subjects(_ kind: TextLoss.Kind, of text: WrittenDiagram) -> [String]? {
    text.losses.first { $0.kind == kind }?.subjects
}

private func lines(_ text: WrittenDiagram, with part: String) -> [String] {
    text.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains(part) }
}

@Suite("Diagram as text")
struct TextWriterTests {
    private static let writers: [@Sendable (DiagramModel, DiagramDetail) -> WrittenDiagram] = [
        { MermaidWriter.text(of: $0, detail: $1) }, { DBMLWriter.text(of: $0, detail: $1) },
    ]
    /// With the one that no other program reads.
    private static let everyWriter: [@Sendable (DiagramModel, DiagramDetail) -> WrittenDiagram] = [
        { MermaidWriter.text(of: $0, detail: $1) }, { DBMLWriter.text(of: $0, detail: $1) }, { PlainTextWriter.text(of: $0, detail: $1) },
    ]

    /// The order in which a server lists tables and keys can change from one
    /// read to the next.
    @Test(arguments: DiagramSample.texts) func theOrderOfTheInputDoesNotMatter(_ sample: DiagramSample) {
        let model = sample.model
        let reversed = DiagramModel(
            tables: model.tables.reversed().map { table in
                var table = table
                table.uniqueKeys?.reverse()
                return table
            },
            relationships: model.relationships.reversed()
        )
        for write in Self.everyWriter {
            for detail in [DiagramDetail.names, .keys, .all] { #expect(write(model, detail) == write(reversed, detail)) }
        }
    }

    /// SQLite numbers the keys of a table from the last one.
    @Test func aNewKeyLeavesTheOtherLinesAsTheyAre() {
        func model(_ columns: [String]) -> DiagramModel {
            let keys = columns.map { SampleTable.Key(columns: [$0], parent: "p", parentColumns: ["id"]) }
            return DiagramSample("keys", [
                SampleTable("p", ["id*"]), SampleTable("c", ["id*", "a_id", "b_id", "c_id"], keys: keys),
            ]).model
        }
        for write in Self.everyWriter {
            let before = write(model(["c_id", "a_id"]), .all).text, after = write(model(["b_id", "c_id", "a_id"]), .all).text
            func others(_ text: String) -> [Substring] { text.split(separator: "\n").filter { !$0.contains("b_id") } }
            #expect(others(before) == others(after))
            #expect(before != after)
        }
    }

    @Test func whatWasNotReadIsSaid() {
        let states: [DiagramTableState] = [.loading, .failed("no"), .noAccess, .missing]
        let tables = states.enumerated().map { index, state in
            DiagramTable(id: DiagramNodeID(TableRef(name: "t\(index)")), ref: TableRef(name: "t\(index)"), state: state)
        }
        let model = DiagramModel(tables: tables, relationships: [])
        for write in Self.everyWriter { #expect(subjects(.columnsNotRead, of: write(model, .all)) == ["t0", "t1", "t2", "t3"]) }
        #expect(MermaidWriter.text(of: model, detail: .all).text == """
            ---
            title: 'Not shown: the columns of 4 tables'
            ---
            erDiagram
                t0
                t1
                t2
                t3

            """)
        let dbml = DBMLWriter.text(of: model, detail: .all)
        let comments = dbml.text.split(separator: "\n")
        #expect(comments.first == "// Not shown: the columns of 4 tables.")
        #expect(comments.dropFirst().allSatisfy { $0.hasPrefix("// Table ") })
        #expect(subjects(.tablesWithoutColumns, of: dbml)?.count == 4)
    }

    /// SQLite can have a table without a name, and a key whose parent is not
    /// known has one without a name too.
    @Test func aKeyWithAnUnknownParentIsNotAKeyToATableWithoutAName() {
        let states = DiagramSample.keyStates
        let id = ColumnInfo(name: "id", declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: true)
        let unnamed = TableDetail(ref: TableRef(name: ""), columns: [id], indexes: [], foreignKeys: [], uniqueKeys: [])
        let model = DiagramModel(details: states.details + [unnamed], constraints: states.constraints)
        for write in Self.everyWriter { #expect(subjects(.parentNotKnown, of: write(model, .all)) == ["app.children.hidden"]) }
    }

    /// The keys of a table do not say which one is primary, and a server
    /// lists them by the names of their indexes.
    @Test func anotherKeyOverThePrimaryKeysColumnsIsAKeyOfItsOwn() {
        let columns = ["a", "b"].map {
            DiagramColumn(name: $0, type: "int", isNullable: false, isPrimaryKey: true, isForeignKey: false)
        }
        let keys = [
            UniqueKey(name: "turned", columns: ["b", "a"]), UniqueKey(name: "t_pkey", columns: ["a", "b"]),
            UniqueKey(name: "", columns: ["a"]), UniqueKey(name: nil, columns: ["a"]),
        ]
        func model(_ keys: [UniqueKey]) -> DiagramModel {
            let ref = TableRef(name: "t")
            return DiagramModel(
                tables: [DiagramTable(id: DiagramNodeID(ref), ref: ref, columns: columns, uniqueKeys: keys, state: .loaded)],
                relationships: []
            )
        }
        for write in Self.everyWriter { #expect(write(model(keys), .all) == write(model(keys.reversed()), .all)) }
        #expect(lines(DBMLWriter.text(of: model(keys), detail: .all), with: "(") == [
            #"("a", "b") [pk]"#, #"("b", "a") [unique, name: 'turned']"#,
        ])
        #expect(subjects(.uniqueKeys, of: MermaidWriter.text(of: model(keys), detail: .all)) == ["t.(b, a)"])
    }

    @Test func aModelWithoutTablesIsAnEmptyDiagram() {
        let model = DiagramModel(tables: [], relationships: [])
        #expect(MermaidWriter.text(of: model, detail: .all) == WrittenDiagram(text: "erDiagram\n", losses: []))
        #expect(DBMLWriter.text(of: model, detail: .all) == WrittenDiagram(text: "", losses: []))
    }

    @Test func columnsLeftOutAreSaid() {
        let model = DiagramSample.sampleDatabase.model
        #expect(subjects(.columnsLeftOut, of: DBMLWriter.text(of: model, detail: .all)) == nil)
        #expect(subjects(.columnsLeftOut, of: MermaidWriter.text(of: model, detail: .names))?.count == model.tables.map(\.columns.count).reduce(0, +))
        #expect(DBMLWriter.text(of: model, detail: .names) == DBMLWriter.text(of: model, detail: .keys))
    }

    /// Whoever reads the text or its drawing somewhere else has no other way
    /// to know that there is more.
    @Test func theTextSaysWhatItLeavesOut() {
        let model = DiagramSample("orders", [
            SampleTable("customers", ["id*", "name", "city"]),
            SampleTable("orders", ["id*", "customer_id", "note"], keys: [.init(columns: ["customer_id"], parent: "customers", parentColumns: ["id"])]),
        ]).model
        let orders: Set = [DiagramNodeID(TableRef(name: "orders"))]
        let mermaid = MermaidWriter.text(of: model, detail: .keys, expanded: orders, omittedTableCount: 260)
        #expect(mermaid.text.hasPrefix("---\ntitle: 'Not shown: 260 tables, 2 columns in no primary or foreign key'\n---\nerDiagram\n"))
        #expect(lines(mermaid, with: "more column") == ["%% 2 more columns"])
        #expect(subjects(.columnsLeftOut, of: mermaid) == ["customers.name", "customers.city"])
        #expect(lines(mermaid, with: "note").count == 1)

        let dbml = DBMLWriter.text(of: model, detail: .keys, expanded: orders, omittedTableCount: 260)
        #expect(dbml.text.hasPrefix("// Not shown: 260 tables, 2 columns in no primary or foreign key.\n"))
        #expect(lines(dbml, with: "Table \"") == ["Table \"customers\" [note: '2 more columns'] {", "Table \"orders\" {"])

        let one = MermaidWriter.text(of: model, detail: .all, omittedTableCount: 1).text
        #expect(one.hasPrefix("---\ntitle: 'Not shown: 1 table'\n---\n"))
        #expect(!one.contains("%% 2"))
    }

    /// Only the names of an unknown parent and of one on another diagram are
    /// in the texts as comments, and nothing says that a table exists which
    /// was not read.
    @Test func aKeyWithoutAParentOnTheDiagramIsAComment() {
        let model = DiagramSample.keyStates.model
        for write in Self.writers {
            let text = write(model, .all)
            #expect(subjects(.parentNotKnown, of: text) == ["children.hidden"])
            #expect(subjects(.parentNotOnDiagram, of: text) == ["children.elsewhere"])
            #expect(lines(text, with: "refers to a table that is not known").count == 1)
            #expect(lines(text, with: "is not ").allSatisfy { $0.hasPrefix("//") || $0.hasPrefix("%%") })
        }
    }

    @Test func namesThatReadTheSameStayTwoTables() {
        let model = DiagramSample.severalSchemas.model
        #expect(lines(MermaidWriter.text(of: model, detail: .all), with: "c_id\"") == [##""#34;a.b#34;.c" ||--o{ "a.#34;b.c#34;" : "c_id""##])
        #expect(lines(DBMLWriter.text(of: model, detail: .all), with: "c_fk") == [
            #"Ref "c_fk": "a.b"."c"."id" <? "a"."b.c"."c_id""#,
        ])
    }
}

@Suite("Diagram as Mermaid")
struct MermaidWriterTests {
    @Test func ordersOfTheSampleDatabase() {
        let sample = DiagramSample.sampleDatabase
        let names = ["orders", "customers", "addresses"]
        let model = DiagramModel(
            details: sample.details.filter { names.contains($0.ref.name) },
            constraints: sample.constraints.filter { $0.source.name == "orders" }
        )
        let text = MermaidWriter.text(of: model, detail: .keys)
        #expect(text.text == """
            ---
            title: 'Not shown: 11 columns in no primary or foreign key'
            ---
            erDiagram
                addresses {
                    INTEGER id PK
                    %% 5 more columns
                }
                customers {
                    INTEGER id PK
                    %% 4 more columns
                }
                orders {
                    INTEGER id PK
                    INTEGER customer_id FK
                    INTEGER shipping_address_id FK
                    INTEGER billing_address_id FK
                    %% 2 more columns
                }
                addresses |o--o{ orders : "billing_address_id"
                customers ||--o{ orders : "customer_id"
                addresses ||--o{ orders : "shipping_address_id"

            """)
        #expect(subjects(.nullability, of: text) == ["orders.billing_address_id"])
    }

    @Test func endsAndRemarksOfEveryKindOfKey() {
        let text = MermaidWriter.text(of: DiagramSample.keyStates.model, detail: .all)
        #expect(lines(text, with: "--") == [
            #"parents ||--o{ children : "code → code""#,
            #"parents |o--o{ children : "off (not enforced)""#,
            #"parents |o--o{ children : "part_fk (part, tenant) → (id, day)""#,
            #"parents }|--o{ children : "period_fk (tenant, during) → (id, day) (by period)""#,
            #"parents |o--o{ children : "unchecked (existing rows not checked)""#,
            #"parents |o--o{ children : "unknown""#,
            #"parents ||--o{ children : "vague""#,
        ])
        #expect(lines(text, with: "%%") == [
            "%% Keys as declared. Whether every row follows them is not known.",
            #"%% "children.elsewhere" refers to "elsewhere", which is not on this diagram"#,
            #"%% "children.hidden" refers to a table that is not known"#,
        ])
        #expect(text.losses == [
            TextLoss(kind: .uniqueKeysNotRead, subjects: ["children"]),
            TextLoss(kind: .parentNotKnown, subjects: ["children.hidden"]),
            TextLoss(kind: .parentNotOnDiagram, subjects: ["children.elsewhere"]),
            TextLoss(kind: .keyColumnsNotKnown, subjects: ["children.vague"]),
            TextLoss(kind: .notEnforced, subjects: ["children.off"]),
            TextLoss(kind: .notValidated, subjects: ["children.unchecked"]),
            TextLoss(kind: .enforcementNotKnown, subjects: ["children.unknown"]),
            TextLoss(kind: .periods, subjects: ["children.(tenant, during)"]),
            TextLoss(kind: .schemaName, subjects: ["app"]),
            TextLoss(kind: .nullability, subjects: ["children.unknown", "children.part"]),
            TextLoss(kind: .uniqueKeys, subjects: ["parents.(id, day)"]),
            TextLoss(kind: .keyNames, subjects: ["children.code", "children.off", "children.unchecked", "children.vague"]),
            TextLoss(kind: .actions, subjects: ["children.code", "children.off", "children.(part, tenant)", "children.unknown"]),
        ])
    }

    /// The drawing marks the columns of the primary key and not their order
    /// in it, so a reader pairs the columns from top to bottom.
    @Test func columnsThatAKeyPairsInAnotherOrderThanTheTableListsAreInTheLabel() {
        func label(_ parentColumns: [String]) -> [String] {
            let sample = DiagramSample("order", details: [
                TableDetail(
                    ref: TableRef(name: "p"),
                    columns: ["a", "b"].map {
                        ColumnInfo(name: $0, declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: true)
                    },
                    indexes: [], foreignKeys: [], uniqueKeys: [UniqueKey(name: nil, columns: ["b", "a"])]
                ),
                TableDetail(
                    ref: TableRef(name: "c"),
                    columns: ["x", "y"].map {
                        ColumnInfo(name: $0, declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: false)
                    },
                    indexes: [], foreignKeys: [], uniqueKeys: []
                ),
            ], constraints: [ForeignKeyConstraint(
                source: TableRef(name: "c"), target: TableRef(name: "p"), ordinal: 0,
                pairs: zip(["x", "y"], parentColumns).map { .init(column: $0, referencedColumn: $1) },
                isEnforced: true, isValidated: true
            )])
            return lines(MermaidWriter.text(of: sample.model, detail: .all), with: "--")
        }
        #expect(label(["b", "a"]) == [#"p ||--o{ c : "(x, y) → (b, a)""#])
        #expect(label(["a", "b"]) == [#"p ||--o{ c : "(x, y)""#])
    }

    @Test func aTypeOrColumnThatIsNoWordHasTheOriginalInItsComment() {
        #expect(MermaidText.typeWord("numeric(10,2)") == ("numeric", "numeric(10,2)"))
        #expect(MermaidText.typeWord("double precision") == ("double_precision", nil))
        #expect(MermaidText.typeWord("varchar(20)") == ("varchar(20)", nil))
        #expect(MermaidText.typeWord("int[]") == ("int[]", nil))
        #expect(MermaidText.typeWord("enum('a','b')") == ("enum", "enum('a','b')"))
        #expect(MermaidText.typeWord("") == ("untyped", nil))
        #expect(MermaidText.typeWord("_a_b_") == ("_a_b_", "_a_b_"))
        #expect(MermaidText.columnWord("first name") == ("first_name", "first name"))
        #expect(MermaidText.columnWord("2fa") == ("_2fa", "2fa"))
        #expect(MermaidText.columnWord("PK") == ("_PK", "PK"))
        #expect(MermaidText.columnWord("pk-id") == ("pk_id", "pk-id"))
        #expect(MermaidText.columnWord("__v__") == ("__v__", "__v__"))
        #expect(MermaidText.columnWord("_loaded_at") == ("_loaded_at", "_loaded_at"))
        #expect(MermaidText.columnWord("_id") == ("_id", nil))
        #expect(MermaidText.columnWord("a-__b__") == ("a-__b__", "a-__b__"))
        #expect(MermaidText.columnWord("a_b-c_d") == ("a_b-c_d", nil))
        #expect(MermaidText.columnWord("mã_đơn") == ("mã_đơn", nil))
        #expect(MermaidText.columnWord("price ($)") == ("price_", "price ($)"))
    }

    /// A control character is drawn as its code, and Mermaid takes two pairs
    /// of letters for its own placeholders of an entity code.
    @Test func whatIsDrawnInAnotherWayIsSaid() {
        let ref = TableRef(name: "a\u{FB02}\u{B0}b")
        let columns = [("x", "enum('a\nb')"), ("\u{B6}\u{DF}", "int"), ("y", ""), ("\u{B0}\u{FB02}", "int")].map { name, type in
            ColumnInfo(name: name, declaredType: type, isNullable: false, defaultValue: nil, isPrimaryKey: false)
        }
        let detail = TableDetail(ref: ref, columns: columns, indexes: [], foreignKeys: [], uniqueKeys: [])
        let key = ForeignKeyConstraint(
            source: ref, target: ref, name: "k\u{7F}", ordinal: 0,
            pairs: [.init(column: "x", referencedColumn: "y"), .init(column: "y", referencedColumn: "x")],
            isEnforced: true, isValidated: true
        )
        let text = MermaidWriter.text(of: DiagramModel(details: [detail], constraints: [key]), detail: .all)
        #expect(subjects(.names, of: text) == [ref.name, ref.name + ".x", ref.name + ".\u{B6}\u{DF}", ref.name + ".(x, y)"])
    }

    @Test func aNameIsQuotedWhereItIsNotPlain() {
        #expect(MermaidText.entity("order_items") == "order_items")
        #expect(MermaidText.entity("order items") == #""order items""#)
        #expect(MermaidText.entity("Class") == #""Class""#)
        #expect(MermaidText.entity("_x_") == ##""#95;x#95;""##)
        #expect(MermaidText.entity("a__b") == "a__b")
        #expect(MermaidText.entity("say \"hi\"") == ##""say #34;hi#34;""##)
        #expect(MermaidText.entity("direction TB") == ##""direction#32;TB""##)
        #expect(MermaidText.entity("wind_direction") == #""wind_direction""#)
        #expect(MermaidText.entity(" ") == ##""#32;""##)
        #expect(MermaidText.entity("") == #""(no name)""#)
        #expect(MermaidText.entity("a\u{7F}\u{85}") == ##""a#92;u#123;7f#125;#92;u#123;85#125;""##)
    }

    /// Nothing from the database can end the quoted text, start a directive
    /// or an entity code of its own, or add a line.
    @Test(arguments: [DiagramSample.hostileNames, .words]) func namesStayInTheirPlace(_ sample: DiagramSample) {
        let text = MermaidWriter.text(of: sample.model, detail: .all).text
        #expect(!text.contains("%%{") && !text.contains("}%%") && !text.contains("<") && !text.contains("\\"))
        for line in text.split(separator: "\n") {
            #expect(line.count { $0 == "\"" }.isMultiple(of: 2))
            #expect(line.unicodeScalars.allSatisfy { ![.control, .format, .lineSeparator].contains($0.properties.generalCategory) })
            let rest = line.replacing(/#[0-9]+;/, with: "")
            #expect(!rest.contains("#") && !rest.contains(";"))
        }
    }

    @Test func aTextTooLongForTheUsualSettingsIsSaid() {
        let short = MermaidWriter.text(of: DiagramSample.wideTable.model, detail: .keys)
        #expect(subjects(.tooLongToDraw, of: short) == nil)
        let long = MermaidWriter.text(of: DiagramSample.generated(tables: 600, keys: 900, seed: 3).model, detail: .all)
        #expect(long.text.utf16.count > 50_000)
        #expect(subjects(.tooLongToDraw, of: long) == [])
    }

    @Test func severalKeysToTheirOwnTableAreSaid() {
        let text = MermaidWriter.text(of: DiagramSample.selfReference.model, detail: .keys)
        #expect(lines(text, with: "employees |o--o{ employees").count == 2)
        #expect(subjects(.severalSelfReferences, of: text) == ["employees.manager_id", "employees.mentor_id"])
    }
}

@Suite("Diagram as DBML")
struct DBMLWriterTests {
    @Test func ordersOfTheSampleDatabase() {
        let sample = DiagramSample.sampleDatabase
        let names = ["orders", "customers", "order_items", "products"]
        let model = DiagramModel(
            details: sample.details.filter { names.contains($0.ref.name) },
            constraints: sample.constraints.filter { ["orders", "order_items"].contains($0.source.name) }
        )
        let text = DBMLWriter.text(of: model, detail: .keys)
        #expect(text.text == """
            // Not shown: 11 columns in no primary or foreign key.

            Table "customers" [note: '4 more columns'] {
              "id" INTEGER [pk, not null]
            }

            Table "order_items" [note: '2 more columns'] {
              "id" INTEGER [pk, not null]
              "order_id" INTEGER [not null]
              "product_id" INTEGER [not null]

              indexes {
                ("order_id", "product_id") [unique]
              }
            }

            Table "orders" [note: '2 more columns'] {
              "id" INTEGER [pk, not null]
              "customer_id" INTEGER [not null]
              "shipping_address_id" INTEGER [not null]
              "billing_address_id" INTEGER
            }

            Table "products" [note: '3 more columns'] {
              "id" INTEGER [pk, not null]
            }

            Ref: "orders"."id" <? "order_items"."order_id" [delete: cascade]

            Ref: "products"."id" <? "order_items"."product_id"

            // "orders"."billing_address_id" refers to "addresses"."id", which is not in this file.

            Ref: "customers"."id" <? "orders"."customer_id"

            // "orders"."shipping_address_id" refers to "addresses"."id", which is not in this file.

            """)
    }

    @Test func everyKindOfKey() {
        let text = DBMLWriter.text(of: DiagramSample.keyStates.model, detail: .all)
        #expect(lines(text, with: "Ref") == [
            #"Ref "code_fk": "app"."parents"."code" <? "app"."children"."code" [update: cascade]"#,
            #"Ref "off_fk": "app"."parents"."id" ?<? "app"."children"."off" [delete: cascade, inactive, note: 'Not enforced.']"#,
            #"Ref "part_fk": "app"."parents".("id", "day") ?<? "app"."children".("part", "tenant") [delete: set null, note: 'ON DELETE sets only part.']"#,
            #"Ref "unchecked_fk": "app"."parents"."id" ?<? "app"."children"."unchecked" [note: 'Existing rows not checked.']"#,
            #"Ref: "app"."parents"."id" ?<? "app"."children"."unknown" [delete: set null]"#,
        ])
        #expect(lines(text, with: "//") == [
            "// Keys as declared. Whether every row follows them is not known.",
            #"// "app"."children"."elsewhere" refers to "other"."elsewhere"."id", which is not in this file."#,
            #"// "app"."children"."hidden" refers to a table that is not known."#,
            #"// "app"."children".("tenant", "during") refers to "app"."parents".("id", "day") by period, which can be several rows."#,
            #"// "app"."children"."vague" refers to "app"."parents", whose columns are not all known."#,
        ])
        #expect(text.losses.map(\.kind) == [
            .uniqueKeysNotRead, .parentNotKnown, .parentNotOnDiagram, .keyColumnsNotKnown, .notEnforced, .notValidated,
            .enforcementNotKnown, .periods, .keysInComments, .actionColumns,
        ])
        #expect(subjects(.keysInComments, of: text) == ["children.(tenant, during)", "children.vague"])
    }

    /// The parser refuses a file that relates the same columns twice, in
    /// either direction and any order, or a column to itself.
    @Test func aKeyLikeAnEarlierOneIsAComment() {
        let text = DBMLWriter.text(of: DiagramSample.sameKeys.model, detail: .all)
        #expect(lines(text, with: "Ref").map { $0.prefix { $0 != ":" } } == ["Ref \"one\"", "Ref \"pair\""])
        #expect(subjects(.repeatedKeys, of: text) == ["a.id", "a.id", "a.(y, x)", "b.id"])
    }

    /// The parser refuses a file with two columns of one name in a table.
    @Test func aColumnWithoutANameHasOneOfItsOwn() {
        let ref = TableRef(name: "t")
        let columns = ["(no name)", ""].map {
            ColumnInfo(name: $0, declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: false)
        }
        let detail = TableDetail(
            ref: ref, columns: columns, indexes: [], foreignKeys: [],
            uniqueKeys: [UniqueKey(name: nil, columns: ["", "(no name)"])]
        )
        let key = ForeignKeyConstraint(
            source: ref, target: ref, ordinal: 0, pairs: [.init(column: "", referencedColumn: "(no name)")],
            isEnforced: true, isValidated: true
        )
        let text = DBMLWriter.text(of: DiagramModel(details: [detail], constraints: [key]), detail: .all)
        #expect(text.text == """
            Table "t" {
              "(no name)" int [not null]
              "(no name) (2)" int [not null]

              indexes {
                ("(no name) (2)", "(no name)") [unique]
              }
            }

            Ref: "t"."(no name)" <? "t"."(no name) (2)"

            """)
        #expect(subjects(.names, of: text) == ["t."])
    }

    @Test func oneToOneHasTheKeyOnTheRight() {
        let text = DBMLWriter.text(of: DiagramSample.sampleDatabase.model, detail: .all)
        #expect(lines(text, with: "\"payments\".\"order_id\"") == [#"Ref: "orders"."id" -? "payments"."order_id" [delete: cascade]"#])
    }

    @Test func typesAndNamesAreEscaped() {
        #expect(DBMLWriter.type("numeric(10,2)") == "numeric(10,2)")
        #expect(DBMLWriter.type("INTEGER") == "INTEGER")
        #expect(DBMLWriter.type("double precision") == #""double precision""#)
        #expect(DBMLWriter.type("numeric(10,)") == #""numeric(10,)""#)
        #expect(DBMLWriter.type("int()") == #""int()""#)
        #expect(DBMLWriter.type("2d") == #""2d""#)
        #expect(DBMLWriter.type("") == #""""#)
        #expect(DBMLWriter.quoted("say \"hi\" \\ it's") == #""say \"hi\" \\ it's""#)
        #expect(DBMLWriter.string("say \"hi\" it's") == #"'say "hi" it\'s'"#)
        #expect(DBMLWriter.quoted("a\nb\u{202E}\u{E0001}") == #""a\u000ab\u202e\udb40\udc01""#)
    }

    @Test(arguments: [DiagramSample.hostileNames, .words]) func namesStayInTheirPlace(_ sample: DiagramSample) {
        let text = DBMLWriter.text(of: sample.model, detail: .all).text
        for line in text.split(separator: "\n") {
            #expect(line.unicodeScalars.allSatisfy { ![.control, .format, .lineSeparator].contains($0.properties.generalCategory) })
            // Outside of quotes there is nothing but the writer's own text.
            let rest = line.replacing(#/"(\\.|[^"\\])*"/#, with: "").replacing(#/'(\\.|[^'\\])*'/#, with: "")
            #expect(rest.allSatisfy { $0.isASCII && !"\"'\\`#%".contains($0) })
        }
    }
}

/// The texts of the samples as files. The app's tests draw the Mermaid ones,
/// and a change to a writer shows in the review as a change to them. Run with
/// `BERRYDB_WRITE_DIAGRAM_TEXTS=1` to write them again. DBML has files of the
/// samples that somebody can read.
@Suite("Diagram text fixtures")
struct TextFixtureTests {
    private static let directory = URL(filePath: #filePath).resolvingSymlinksInPath()
        .deletingLastPathComponent().appending(path: "../../../BerryUI/Tests/Fixtures/DiagramText").standardizedFileURL

    @Test(arguments: DiagramSample.texts) func theFilesAreWhatTheWritersWrite(_ sample: DiagramSample) throws {
        let name = sample.name.replacing(" ", with: "-")
        var texts = [(MermaidWriter.text(of: sample.model, detail: .all), "mmd")]
        if sample.details.count <= 60 { texts.append((DBMLWriter.text(of: sample.model, detail: .all), "dbml")) }
        for (text, type) in texts {
            let file = Self.directory.appending(path: name).appendingPathExtension(type)
            if ProcessInfo.processInfo.environment["BERRYDB_WRITE_DIAGRAM_TEXTS"] == "1" {
                try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
                try Data(text.text.utf8).write(to: file)
            }
            let written = try Data(contentsOf: file)
            #expect(written == Data(text.text.utf8), "\(file.lastPathComponent) is not what the writer writes")
        }
    }
}
