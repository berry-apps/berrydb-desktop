import BerryDriverKit
import Testing

@testable import BerryDiagram

/// The text for a reader that cannot see the drawing.
@Suite("Diagram in plain words")
struct PlainTextWriterTests {
    private static let shop = DiagramSample("shop", [
        SampleTable("customers", ["id*", "name?"]),
        SampleTable("orders", ["id*", "customer_id"], keys: [
            .init(columns: ["customer_id"], parent: "customers", parentColumns: ["id"], onDelete: .cascade),
        ]),
    ])

    @Test func aKeyIsSaidOnBothSides() {
        #expect(PlainTextWriter.text(of: Self.shop.model, detail: .all).text == """
            Table customers
              id INTEGER, primary key
              name TEXT
              referred to by orders

            Table orders
              id INTEGER, primary key
              customer_id INTEGER, foreign key, not null
              customer_id refers to customers (id) (any number of rows here for each row there; on delete cascade)

            """)
    }

    @Test func aTableCanBeReadAlone() throws {
        let writer = PlainTextWriter(Self.shop.model, detail: .all)
        let orders = try #require(writer.tables.first { $0.ref.name == "orders" })
        #expect(writer.text(of: orders).hasPrefix("Table orders\n"))
        #expect(!writer.text(of: orders).contains("Table customers"))
        #expect(writer.omissions == nil)
    }

    @Test func whatIsLeftOutIsSaid() {
        let model = DiagramModel(tables: Self.shop.model.tables, relationships: Self.shop.model.relationships)
        let text = PlainTextWriter.text(of: model, detail: .keys, omittedTableCount: 260).text
        #expect(text.hasPrefix("Not shown: 260 tables, 1 column in no primary or foreign key.\n"))
        #expect(text.contains("  1 more column, not listed here\n"))
    }

    /// A key to a table outside the text, one to a table that may not be
    /// seen, and one over two columns, which is one relationship.
    @Test func everyStateOfAKey() {
        let lines = PlainTextWriter.text(of: DiagramSample.keyStates.model, detail: .all).text.split(separator: "\n").map(String.init)
        func key(_ columns: String) -> [String] { lines.filter { $0.hasPrefix("  \(columns) refers to ") } }
        #expect(key("hidden") == ["  hidden refers to a table that this account may not see (hidden_fk)"])
        #expect(key("elsewhere").count == 1)
        #expect(key("elsewhere").first?.contains("other.elsewhere (id)") == true)
        #expect(key("elsewhere").first?.contains("that table is not in this text") == true)
        #expect(key("part, tenant").count == 1)
        #expect(key("part, tenant").first?.contains("app.parents (id, day)") == true)
        #expect(key("off").first?.contains("not enforced") == true)
        #expect(key("unchecked").first?.contains("existing rows not checked") == true)
        #expect(lines.filter { $0 == "  referred to by app.children" }.count == 1)
    }

    /// An app that guesses says so in each line.
    @Test func aGuessIsNotAKey() {
        var model = Self.shop.model
        (model.relationships, model.guesses) = ([], model.relationships)
        let text = PlainTextWriter.text(of: model, detail: .all).text
        #expect(text.contains("  likely, not declared as a foreign key: customer_id refers to customers (id)\n"))
        #expect(!text.contains("referred to by"))
    }

    @Test func tablesOfOneNameKeepTheirSchema() {
        let writer = PlainTextWriter(DiagramSample.severalSchemas.model, detail: .names)
        let names = writer.tables.map { PlainTextWriter.name(of: $0.ref) }
        #expect(Set(names) == ["public.users", "sales.users", "\"a.b\".c", "a.\"b.c\""])
    }

    /// A name cannot add a line, which would read like one of the app.
    @Test func aNameStaysInItsPlace() {
        for name in DiagramSample.hostile {
            let written = PlainTextWriter.name(name)
            #expect(!written.contains { $0.isNewline }, "\(name)")
            #expect(!written.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x202E }, "\(name)")
        }
        #expect(PlainTextWriter.name("order_items") == "order_items")
        #expect(PlainTextWriter.name("đơn_hàng") == "đơn_hàng")
        #expect(PlainTextWriter.name("đơn hàng") == "\"đơn hàng\"")
        #expect(PlainTextWriter.name("say \"hi\"") == "\"say \"\"hi\"\"\"")
        #expect(PlainTextWriter.name("") == "\"\"")
        let tables = DiagramSample.hostileNames.model.tables.count
        let text = PlainTextWriter.text(of: DiagramSample.hostileNames.model, detail: .all).text
        #expect(text.split(separator: "\n").count { $0.hasPrefix("Table ") } == tables)
    }

    /// The labels of an ENUM are data.
    @Test func aTypeHasNoLabels() {
        #expect(PlainTextWriter.type("enum('new','paid')") == "enum(…)")
        #expect(PlainTextWriter.type("numeric(10,2)") == "numeric(10,2)")
    }
}
