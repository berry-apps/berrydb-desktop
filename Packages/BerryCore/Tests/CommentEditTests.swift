import BerryDriverKit
import Testing

@testable import BerryCore

/// The statements for the comments of tables, views and columns, and what
/// keeps one from being written.
@Suite("Comment edit")
struct CommentEditTests {
    private static let orders = TableRef(database: "sales", name: "orders")
    private static let property = "@name = N'MS_Description'"
    private static let level0 = "@level0type = N'SCHEMA', @level0name = N'sales'"

    private func statement(
        _ driver: DriverID, _ kind: CommentEdit.Kind = .table, column: String? = nil, from old: String? = nil, to new: String?
    ) -> String? {
        CommentEdit(object: Self.orders, kind: kind, column: column, old: old, new: new).statement(dialect: driver.testDialect, driver: driver)
    }

    private func obstacle(
        _ driver: DriverID, _ kind: CommentEdit.Kind = .table, column: String? = nil, from old: String? = nil, to new: String?
    ) -> CommentObstacle? {
        CommentEdit(object: Self.orders, kind: kind, column: column, old: old, new: new).obstacle(on: driver)
    }

    // MARK: - Statements

    @Test func commentOnATable() {
        #expect(statement(.postgres, to: "Orders") == #"COMMENT ON TABLE "sales"."orders" IS 'Orders'"#)
        #expect(statement(.mysql, to: "Orders") == "ALTER TABLE `sales`.`orders` COMMENT = 'Orders'")
        #expect(statement(.sqlserver, to: "Orders") == """
            EXEC sys.sp_addextendedproperty \(Self.property), @value = N'Orders', \(Self.level0), @level1type = N'TABLE', @level1name = N'orders'
            """)
    }

    @Test func commentOnAMaterializedView() {
        #expect(statement(.postgres, .view, to: "Sums") == #"COMMENT ON VIEW "sales"."orders" IS 'Sums'"#)
        #expect(statement(.postgres, .materializedView, to: "Sums") == #"COMMENT ON MATERIALIZED VIEW "sales"."orders" IS 'Sums'"#)
        let column = statement(.postgres, .materializedView, column: "total", to: "Sums")
        #expect(column == #"COMMENT ON COLUMN "sales"."orders"."total" IS 'Sums'"#)
    }

    @Test func removingAComment() {
        #expect(statement(.postgres, from: "Orders", to: nil) == #"COMMENT ON TABLE "sales"."orders" IS NULL"#)
        #expect(statement(.mysql, from: "Orders", to: nil) == "ALTER TABLE `sales`.`orders` COMMENT = ''")
        #expect(statement(.sqlserver, from: "Orders", to: nil) == """
            EXEC sys.sp_dropextendedproperty \(Self.property), \(Self.level0), @level1type = N'TABLE', @level1name = N'orders'
            """)
    }

    @Test func commentWithAQuote() throws {
        for driver in [DriverID.postgres, .mysql, .sqlserver] {
            let sql = try #require(statement(driver, to: "it's"))
            #expect(sql.contains("'it''s'"), "\(sql)")
        }
    }

    /// SQL Server takes the names as texts, without brackets.
    @Test func namesWithDotsAndQuotes() {
        func statement(_ driver: DriverID, column: String? = nil) -> String? {
            CommentEdit(object: TableRef(database: "sales", name: #"a.b]c"d"#), kind: .table, column: column, new: "New")
                .statement(dialect: driver.testDialect, driver: driver)
        }
        #expect(statement(.postgres, column: #"e.f]g"h"#) == #"COMMENT ON COLUMN "sales"."a.b]c""d"."e.f]g""h" IS 'New'"#)
        #expect(statement(.mysql) == #"ALTER TABLE `sales`.`a.b]c"d` COMMENT = 'New'"#)
        #expect(statement(.sqlserver, column: #"e.f]g"h"#) == """
            EXEC sys.sp_addextendedproperty \(Self.property), @value = N'New', \(Self.level0), @level1type = N'TABLE', \
            @level1name = N'a.b]c"d', @level2type = N'COLUMN', @level2name = N'e.f]g"h'
            """)
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver])
    func commentOfSeveralLines(driver: DriverID) throws {
        let sql = try #require(statement(driver, to: "First\nSecond"))
        #expect(sql.contains("'First\nSecond'"), "\(sql)")
    }

    /// `COMMENT` takes no hexadecimal form, which `stringLiteral` would give.
    @Test func backslashInACommentOfMySQL() {
        let dialect = DriverID.mysql.testDialect.adjustedForQuotingSettings(.text(""))
        let edit = CommentEdit(object: Self.orders, kind: .table, new: #"C:\import"#)
        #expect(edit.statement(dialect: dialect, driver: .mysql) == #"ALTER TABLE `sales`.`orders` COMMENT = 'C:\\import'"#)
    }

    /// An empty property is there, so it is updated.
    @Test(arguments: [
        (nil, "sp_addextendedproperty"), ("", "sp_updateextendedproperty"), ("Old", "sp_updateextendedproperty"),
    ] as [(String?, String)])
    func sqlServerAddsOrUpdates(old: String?, procedure: String) throws {
        let sql = try #require(statement(.sqlserver, from: old, to: "New"))
        #expect(sql.hasPrefix("EXEC sys.\(procedure) \(Self.property), @value = N'New', "), "\(sql)")
    }

    /// Only where the reader cannot tell an empty one from none.
    @Test func sqlServerUpdatesAnEmptyPropertyThatReadsAsNone() throws {
        func written(_ driver: DriverID, column: String? = nil, from old: String? = nil, to new: String?) -> String? {
            CommentEdit(object: Self.orders, kind: .table, column: column, old: old, new: new)
                .statement(dialect: driver.testDialect, driver: driver, oldMayBeEmpty: true)
        }
        let sql = try #require(written(.sqlserver, to: "it's; new"))
        let lines = sql.split(separator: "\n").map(String.init)
        #expect(lines.first?.hasPrefix("IF EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 1 AND major_id = OBJECT_ID(N'") == true)
        let update = try #require(statement(.sqlserver, from: "", to: "it's; new")), add = try #require(statement(.sqlserver, to: "it's; new"))
        #expect(Array(lines.suffix(3)) == [update, "ELSE", add])
        // One statement in a saved script.
        #expect(try StatementSplitter.split("\(sql);\nSELECT 1", driver: .sqlserver).count == 2)
        #expect(try StatementSplitter.split(sql, driver: .sqlserver).map(\.sql) == [sql])
        #expect(written(.sqlserver, from: "Old", to: "New") == statement(.sqlserver, from: "Old", to: "New"))
        #expect(written(.sqlserver, from: "Old", to: nil) == statement(.sqlserver, from: "Old", to: nil))
        #expect(written(.sqlserver, column: "total", to: "New") == statement(.sqlserver, column: "total", to: "New"))
        #expect(written(.postgres, to: "New") == statement(.postgres, to: "New"))
    }

    @Test func viewOfSQLServerIsALevelOfItsOwn() {
        #expect(statement(.sqlserver, .view, column: "total", to: "Sum") == """
            EXEC sys.sp_addextendedproperty \(Self.property), @value = N'Sum', \(Self.level0), @level1type = N'VIEW', @level1name = N'orders', \
            @level2type = N'COLUMN', @level2name = N'total'
            """)
    }

    @Test func noSchemaIsDboOnSQLServer() throws {
        let edit = CommentEdit(object: TableRef(name: "orders"), kind: .table, new: "Orders")
        let sql = try #require(edit.statement(dialect: DriverID.sqlserver.testDialect, driver: .sqlserver))
        #expect(sql.contains("@level0name = N'dbo'"), "\(sql)")
    }

    @Test func noStatementOfItsOwn() {
        #expect(statement(.mysql, column: "total", to: "Sum") == nil)
        #expect(statement(.mysql, .view, to: "Sums") == nil)
        #expect(statement(.sqlite, to: "Orders") == nil && statement(.libsql, column: "total", to: "Sum") == nil)
    }

    // MARK: - Limits

    /// Each of these is one character to the server and more than one byte.
    @Test(arguments: [("total", 1_024), (nil, 2_048)] as [(String?, Int)])
    func limitsOfMySQL(column: String?, limit: Int) {
        #expect(obstacle(.mysql, column: column, to: String(repeating: "đ", count: limit)) == nil)
        #expect(obstacle(.mysql, column: column, to: String(repeating: "đ", count: limit + 1)) == .tooLong(limit: limit, isBytes: false))
        // A letter and its mark are one `Character` and two for the server.
        let marked = String(repeating: "e\u{301}", count: limit / 2)
        #expect(obstacle(.mysql, column: column, to: marked) == nil)
        #expect(obstacle(.mysql, column: column, to: marked + "e") == .tooLong(limit: limit, isBytes: false))
    }

    /// `utf8mb3` ends at U+FFFF.
    @Test(arguments: ["total", nil] as [String?])
    func charactersThatMySQLDoesNotKeep(column: String?) {
        for text in ["Paid 😀", "\u{10000}", "\u{20BB7}野家"] {
            #expect(obstacle(.mysql, column: column, to: text) == .characterNotSupported, "\(text)")
            #expect(obstacle(.postgres, column: column, to: text) == nil)
            #expect(obstacle(.sqlserver, column: column, to: text) == nil)
        }
        #expect(obstacle(.mysql, column: column, to: "Đơn hàng 注文 \u{FFFF}") == nil)
        // One that is there already is no reason to refuse a new text.
        #expect(obstacle(.mysql, column: column, from: "Paid 😀", to: nil) == nil)
    }

    @Test func limitOfSQLServerIsInBytes() {
        let tooLong = CommentObstacle.tooLong(limit: 7_500, isBytes: true)
        #expect(obstacle(.sqlserver, to: String(repeating: "a", count: 3_750)) == nil)
        #expect(obstacle(.sqlserver, to: String(repeating: "a", count: 3_751)) == tooLong)
        // Four bytes each.
        #expect(obstacle(.sqlserver, to: String(repeating: "😀", count: 1_875)) == nil)
        #expect(obstacle(.sqlserver, to: String(repeating: "😀", count: 1_876)) == tooLong)
    }

    @Test func anOldCommentThatWasCutOff() {
        #expect(obstacle(.sqlserver, from: String(repeating: "a", count: 3_999), to: "New") == nil)
        #expect(obstacle(.sqlserver, from: String(repeating: "a", count: 4_000), to: "New") == .cutOff)
        #expect(obstacle(.postgres, from: String(repeating: "a", count: 4_000), to: "New") == nil)
    }

    @Test func serversWithoutSuchComments() {
        #expect(obstacle(.mysql, .view, to: "Sums") == .notForViews)
        #expect(obstacle(.mysql, .view, column: "total", to: "Sum") == .notForViews)
        #expect(obstacle(.sqlite, to: "Orders") == .notOnThisServer && obstacle(.libsql, to: "Orders") == .notOnThisServer)
        #expect(obstacle(.postgres, .materializedView, to: String(repeating: "a", count: 10_000)) == nil)
        #expect(obstacle(.sqlserver, .view, to: "Sums") == nil)
    }
}
