import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
import Foundation
import Testing

@testable import BerryCore

@Suite("SQL insert encoder")
struct SQLInsertEncoderTests {
    private func encoded(
        _ rows: [[BerryValue]], dialect: any SQLDialect, rules: TableInsertRules, columns: [String] = ["id", "doubled", "name"]
    ) -> String {
        var encoder = SQLInsertRowEncoder(table: TableRef(name: "t"), dialect: dialect, batchSize: 1, ddlHeader: nil, rules: rules)
        var text = Data()
        text.append(encoder.begin(columns: columns.map { ColumnMeta(name: $0, declaredType: "") }) ?? Data())
        for row in rows { text.append(encoder.encode(row: row)) }
        text.append(encoder.end() ?? Data())
        return String(decoding: text, as: UTF8.self)
    }

    private let rows: [[BerryValue]] = [[.int(1), .int(2), .text("a")], [.int(3), .int(6), .null]]

    @Test func skipsGeneratedColumns() {
        #expect(encoded(rows, dialect: PostgresDriver.dialect, rules: .init(generatedColumns: ["doubled"])) == """
            INSERT INTO "t" ("id", "name") VALUES
              (1, 'a');
            INSERT INTO "t" ("id", "name") VALUES
              (3, NULL);

            """)
    }

    @Test func postgresIdentityAlwaysUsesOverriding() {
        let rules = TableInsertRules(identity: .overridingSystemValue, identityColumn: "id")
        #expect(encoded(rows, dialect: PostgresDriver.dialect, rules: rules)
            .contains(#"INSERT INTO "t" ("id", "doubled", "name") OVERRIDING SYSTEM VALUE VALUES"#))
    }

    @Test func whatTheValuesDependOnIsAroundThem() {
        let rules = TableInsertRules(opening: ["SET A;", "SET B;"], closing: ["SET BACK;"])
        var encoder = SQLInsertRowEncoder(
            table: TableRef(name: "t"), dialect: PostgresDriver.dialect, batchSize: 1, ddlHeader: "CREATE TABLE t (id int);", rules: rules
        )
        let begin = encoder.begin(columns: [ColumnMeta(name: "id", declaredType: "")]) ?? Data()
        let row = encoder.encode(row: [.int(1)])
        let text = String(decoding: begin + row + (encoder.end() ?? Data()), as: UTF8.self)
        #expect(text == """
            SET A;
            SET B;

            CREATE TABLE t (id int);

            INSERT INTO "t" ("id") VALUES
              (1);
            SET BACK;

            """)
    }

    @Test func sqlServerIdentityWrapsIdentityInsert() {
        let rules = TableInsertRules(generatedColumns: ["doubled"], identity: .identityInsert, identityColumn: "id")
        #expect(encoded(rows, dialect: SQLServerDriver.dialect, rules: rules) == """
            SET IDENTITY_INSERT [t] ON;
            INSERT INTO [t] ([id], [name]) VALUES
              (1, 'a');
            INSERT INTO [t] ([id], [name]) VALUES
              (3, NULL);
            SET IDENTITY_INSERT [t] OFF;

            """)
        // The server refuses rows without the column while the setting is on.
        #expect(!encoded([[.text("a")]], dialect: SQLServerDriver.dialect, rules: rules, columns: ["name"]).contains("IDENTITY_INSERT"))
        #expect(encoded([], dialect: SQLServerDriver.dialect, rules: rules).isEmpty)
    }
}
