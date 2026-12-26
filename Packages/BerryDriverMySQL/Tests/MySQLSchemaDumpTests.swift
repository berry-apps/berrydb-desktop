import Foundation
import Testing

@testable import BerryDriverMySQL

@Suite("MySQL backup definitions")
struct MySQLSchemaDumpTests {
    @Test(arguments: [("InnoDB", false), ("FEDERATED", true), ("CONNECT", true), ("Spider", true), (nil, false)] as [(String?, Bool)])
    func tablesOfAnotherServerAreNamedOnly(engine: String?, isNamedOnly: Bool) {
        #expect(MySQLIntrospector.mayHoldPassword(engine: engine) == isNamedOnly)
    }

    /// A restore that stops early knows by the first statement that there is
    /// something to put back.
    @Test func openingStartsWithWhatIsKept() {
        for ansiQuotes in [true, false] {
            let opening = MySQLIntrospector.opening(ansiQuotes: ansiQuotes)
            #expect(opening.first?.contains("@@SESSION") == true)
        }
        #expect(MySQLIntrospector.opening(ansiQuotes: false, skipsKeyChecks: false, setsMode: false, setsZone: false) == [])
        let keysOnly = MySQLIntrospector.opening(ansiQuotes: false, setsMode: false, setsZone: false)
        #expect(keysOnly.last == "SET SESSION foreign_key_checks = 0")
        #expect(!MySQLIntrospector.closing(of: keysOnly).contains { $0.contains("time_zone") })
    }

    /// The old value is kept before the new one is set, and is put back.
    @Test func theTimeZoneIsKeptAndPutBack() throws {
        let opening = MySQLIntrospector.opening(ansiQuotes: false)
        let kept = try #require(opening.firstIndex(of: "SET @berry_time_zone = @@SESSION.time_zone"))
        let set = try #require(opening.firstIndex(of: "SET SESSION time_zone = '+00:00'"))
        #expect(kept < set)
        let closing = MySQLIntrospector.closing(of: opening)
        // Forgotten after that, or a later file without one would get it.
        #expect(closing.prefix(2) == ["SET SESSION time_zone = @berry_time_zone", "SET @berry_time_zone = NULL"])
        #expect(closing.last == MySQLIntrospector.closing(of: []).last)
    }

    @Test func anExportNamesTheTimeZoneOfItsValues() {
        for (session, system, set) in [("+07:00", "UTC", "+07:00"), ("Europe/Berlin", "UTC", "Europe/Berlin"), ("SYSTEM", "UTC", "+00:00")] {
            let lines = MySQLIntrospector.zoneLines(session: session, system: system)
            #expect(lines.opening.last == "SET SESSION time_zone = '\(set)';")
            #expect(lines.closing.first == "SET SESSION time_zone = @berry_time_zone;")
            // What an import goes by when it stops.
            #expect(lines.opening.first?.hasPrefix("SET @berry_foreign_key_checks = ") == true)
            #expect(lines.closing.last == "SET SESSION foreign_key_checks = @berry_foreign_key_checks;")
        }
        let unknown = MySQLIntrospector.zoneLines(session: "SYSTEM", system: "CST")
        #expect(unknown.opening.allSatisfy { $0.hasPrefix("-- ") && $0.contains("CST") } && unknown.closing.isEmpty)
    }

    /// The session was set to UTC after the rows were read.
    @Test func anExportNamesTheTimeZoneTheRowsWereReadIn() {
        func opening(_ zones: Set<String>, system: String = "CET") -> [String] {
            MySQLIntrospector.zoneLines(rowsIn: zones, session: "+00:00", system: system).opening
        }
        #expect(opening([]).last == "SET SESSION time_zone = '+00:00';")
        #expect(opening(["Europe/Berlin"]).last == "SET SESSION time_zone = 'Europe/Berlin';")
        #expect(opening(["SYSTEM"], system: "UTC").last == "SET SESSION time_zone = '+00:00';")
        let server = opening(["SYSTEM"])
        #expect(server.count == 1 && server.first?.hasSuffix(": CET.") == true, "\(server)")
        let unknown: [Set<String>] = [[""], ["Europe/Berlin", "+00:00"], ["Europe/Berlin", ""]]
        for zones in unknown {
            let lines = opening(zones)
            #expect(lines.count == 1 && lines.first?.hasSuffix(": unknown.") == true, "\(zones): \(lines)")
        }
    }

    /// The time zone of the session can change between two tables, so it is
    /// asked in the statement that reads the values.
    @Test func eachTimestampIsConvertedByTheZoneOfItsStatement() {
        let timestamp = MySQLIntrospector.selected("`at`", type: "timestamp")
        #expect(timestamp.contains("@@SESSION.time_zone = '+00:00'") && timestamp.contains("UNIX_TIMESTAMP(`at`)"))
        #expect(timestamp.hasSuffix(" AS `at`"))
        for type in ["date", "datetime", "time", "year"] {
            #expect(MySQLIntrospector.selected("`at`", type: type) == "CAST(`at` AS CHAR) AS `at`")
        }
        #expect(MySQLIntrospector.selected("`n`", type: "int") == "`n`")
    }

    @Test func aTableIsExportedInUTC() {
        let whole = MySQLIntrospector.wholeTable(["`id`", MySQLIntrospector.selected("`at`", type: "timestamp")])
        #expect(whole.columns.hasPrefix("`id`, IF(@@SESSION.time_zone"))
        #expect(whole.opening.last == "SET SESSION time_zone = '+00:00';")
        #expect(whole.closing.first == "SET SESSION time_zone = @berry_time_zone;")
    }

    /// A zero date is no time, and what is in a comment is no default.
    @Test(arguments: [
        ("`at` timestamp NOT NULL DEFAULT '2020-01-01 10:00:00'", "2020-01-01 10:00:00"),
        ("`a``b` timestamp(3) NULL DEFAULT '2020-01-01 10:00:00.250' ON UPDATE CURRENT_TIMESTAMP(3)", "2020-01-01 10:00:00.250"),
        ("\"at\" timestamp NOT NULL DEFAULT '1970-01-01 00:00:01' COMMENT 'since'", "1970-01-01 00:00:01"),
        ("`at` timestamp NOT NULL DEFAULT '0000-00-00 00:00:00'", nil), ("`at` timestamp NULL DEFAULT CURRENT_TIMESTAMP", nil),
        ("`at` datetime DEFAULT '2020-01-01 10:00:00'", nil), ("`at` timestamp NULL COMMENT 'was DEFAULT ''2020-01-01'''", nil),
        ("`timestamp` varchar(20) DEFAULT '2020-01-01 10:00:00'", nil),
    ] as [(String, String?)])
    func theDefaultsThatDependOnTheTimeZone(column: String, expected: String?) {
        let sql = "CREATE TABLE `t` (\n  `id` int NOT NULL,\n  \(column)\n) ENGINE=InnoDB"
        let found = MySQLIntrospector.zonedDefaults(in: sql).map { (sql as NSString).substring(with: $0) }
        #expect(found == [expected].compactMap { $0 })
    }

    @Test(arguments: [
        ("`day` date DEFAULT '0000-00-00'", true), ("`at` datetime DEFAULT '2026-02-30 10:00:00'", true),
        ("`day` date DEFAULT '2026-01-01'", false), ("`code` varchar(20) DEFAULT '0000'", true),
        ("`path` text COMMENT 'C:\\\\temp'", true), ("`id` int NOT NULL", false),
    ])
    func aModeDecidesAboutADefaultOrABackslash(column: String, dependsOnMode: Bool) {
        #expect(MySQLIntrospector.dependsOnMode("CREATE TABLE `t` (\n  \(column)\n) ENGINE=InnoDB") == dependsOnMode)
    }

    @Test func onlyTheNextNumberIsTakenOut() {
        let columns = "CREATE TABLE `t` (\n  `id` int NOT NULL AUTO_INCREMENT COMMENT ') ENGINE=InnoDB AUTO_INCREMENT=5',\n"
        for (start, end) in [
            (") ENGINE=InnoDB", " DEFAULT CHARSET=utf8mb4 COMMENT='AUTO_INCREMENT=7'"), (") ENGINE=MyISAM", "\n PARTITION BY HASH (`id`)"),
            (") /*!50100 TABLESPACE `a b` */ ENGINE=InnoDB", " DEFAULT CHARSET=latin1"),
        ] {
            #expect(MySQLIntrospector.withoutNextNumber(columns + start + " AUTO_INCREMENT=12" + end) == columns + start + end)
            #expect(MySQLIntrospector.withoutNextNumber(columns + start + end) == columns + start + end)
        }
    }
}
